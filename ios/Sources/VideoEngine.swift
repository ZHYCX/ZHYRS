import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import CoreGraphics
import UIKit
import os

struct EngineMeta {
    let width: Int
    let height: Int
    let fps: Double
    let duration: Double
    let outWidth: Int
    let outHeight: Int
    let totalFrames: Int
    let modelLabel: String
    let hasAudio: Bool
    let tilesPerFrame: Int
}

struct SRProgress {
    let frame: Int
    let total: Int
    let fps: Double
    let frameMs: Double
    let percent: Double
    let eta: Double
    let elapsed: Double
}

struct PreviewImages {
    let origFull: UIImage
    let srFull: UIImage
    let cropOrig: UIImage
    let cropSr: UIImage
}

/// 视频超分管线：AVAssetReader 解码 -> CoreML 瓦片超分 -> AVAssetWriter H.264 编码（原音频透传）
final class VideoEngine {
    private let lock = NSLock()
    private var _cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _cancelled
    }

    func cancel() {
        lock.lock(); _cancelled = true; lock.unlock()
    }

    func run(
        input: URL,
        output: URL,
        spec: SRModelSpec,
        maxDuration: Double,
        forceCPU: Bool = false,
        targetShortEdge: Int,
        softening: Float = 0,
        onMeta: @escaping (EngineMeta) -> Void,
        onStage: @escaping (String) -> Void,
        onLog: @escaping (String) -> Void,
        onProgress: @escaping (SRProgress) -> Void,
        onPreview: @escaping (PreviewImages) -> Void
    ) async throws {
        let tStart = Date()

        onStage("读取视频信息")
        let asset = AVURLAsset(url: input)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let vTrack = videoTracks.first else { throw VideoSRError.noVideoTrack }
        let naturalSize = try await vTrack.load(.naturalSize)
        let transform = try await vTrack.load(.preferredTransform)
        var fps = Double(try await vTrack.load(.nominalFrameRate))
        if fps <= 0 || fps > 240 { fps = 30 }
        let duration = try await asset.load(.duration).seconds
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        // 保证宽高为偶数（H.264 要求）
        let w = max(2, Int(naturalSize.width) & ~1)
        let h = max(2, Int(naturalSize.height) & ~1)
        let scale = spec.scale
        var sw = w * scale
        var sh = h * scale
        if targetShortEdge > 0 {
            let minSide = Double(max(1, min(w, h)))
            let f = Double(targetShortEdge) / minSide
            sw = Int((Double(w) * f).rounded()) & ~1
            sh = Int((Double(h) * f).rounded()) & ~1
        }

        var effDuration = duration
        if maxDuration > 0 && (effDuration <= 0 || maxDuration < effDuration) {
            effDuration = maxDuration
        }
        let totalFrames = max(1, Int((effDuration * fps).rounded()))

        // 加载 CoreML 模型（内置或外部导入）
        onStage("加载 CoreML 模型到苹果神经网络引擎")
        guard let modelURL = spec.modelURL else {
            throw VideoSRError.modelMissing(spec.customFileName ?? spec.resource)
        }
        let availGB = Double(os_proc_available_memory()) / 1_000_000_000.0
        onLog(String(format: "[内存] 模型加载前当前可用内存约 %.2f GB", availGB))
        let tiler = try SRTiler(modelURL: modelURL, scale: scale, width: w, height: h, targetW: sw, targetH: sh, tile: spec.tileSize, preferGPU: spec.preferGPU, forceCPU: forceCPU)
        onLog(forceCPU ? "[推理模式] 已启用稳定 CPU 推理（规避 ANE/GPU 驱动异常）" : "[推理模式] 硬件加速模式")
        onLog("[模型加载] \(spec.title) 已就绪（权重 \(spec.weightMB)），每帧切分为 \(tiler.tileCount) 个 \(tiler.tileSizeForLog)×\(tiler.tileSizeForLog) 瓦片推理")

        let meta = EngineMeta(
            width: w, height: h, fps: fps, duration: duration,
            outWidth: sw, outHeight: sh, totalFrames: totalFrames,
            modelLabel: spec.title, hasAudio: !audioTracks.isEmpty,
            tilesPerFrame: tiler.tileCount
        )
        onMeta(meta)
        onLog("[初始化] 原始 \(w)×\(h) @ \(String(format: "%.2f", fps))fps，时长 \(String(format: "%.1f", duration)) 秒 → 输出 \(sw)×\(sh)")

        // 输出目录
        try? FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: output.path) {
            try? FileManager.default.removeItem(at: output)
        }

        // 解码器
        let reader = try AVAssetReader(asset: asset)
        if maxDuration > 0 {
            reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: maxDuration, preferredTimescale: 600))
        }
        let videoOutput = AVAssetReaderTrackOutput(
            track: vTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        videoOutput.alwaysCopiesSampleData = false
        reader.add(videoOutput)

        // 编码器：超过 4K / 60fps 优先硬件 HEVC，H.264 启动失败自动回退 HEVC
        let bitrate = max(8_000_000, min(60_000_000, Int(Double(sw * sh) * Double(fps) * 0.16)))
        var audioHint: CMFormatDescription? = nil
        if let aTrack = audioTracks.first {
            audioHint = try? (await aTrack.load(.formatDescriptions)).first
        }
        var preferHEVC = (sw > 2560 || sh > 2560 || Double(sw * sh) > 5_500_000 || fps > 60.0)
        var audioFormatHint = audioHint

        func setupWriter(hevc: Bool) -> (AVAssetWriter, AVAssetWriterInput, AVAssetWriterInputPixelBufferAdaptor, AVAssetWriterInput?) {
            if FileManager.default.fileExists(atPath: output.path) { try? FileManager.default.removeItem(at: output) }
            let w = try! AVAssetWriter(outputURL: output, fileType: .mp4)
            let codec = hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264
            var comp: [String: Any] = [AVVideoAverageBitRateKey: bitrate]
            if !hevc { comp[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
            let settings: [String: Any] = [
                AVVideoCodecKey: codec,
                AVVideoWidthKey: sw,
                AVVideoHeightKey: sh,
                AVVideoCompressionPropertiesKey: comp,
            ]
            let vi = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            vi.expectsMediaDataInRealTime = false
            vi.transform = transform
            let ad = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: vi,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: sw,
                    kCVPixelBufferHeightKey as String: sh,
                ]
            )
            if w.canAdd(vi) { w.add(vi) }
            var ai: AVAssetWriterInput? = nil
            if let fmt = audioFormatHint {
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: fmt)
                a.expectsMediaDataInRealTime = false
                if w.canAdd(a) { w.add(a); ai = a }
            }
            return (w, vi, ad, ai)
        }

        var (writer, vInput, adaptor, aInput) = setupWriter(hevc: preferHEVC)
        onLog("[编码] 尝试使用 \(preferHEVC ? "HEVC (H.265)" : "H.264") 编码，目标分辨率 \(sw)×\(sh) @ \(Int(fps))fps")
        var startedOK = false
        let wGuardErr = ZHYRSRunGuarded("视频编码器初始化") { startedOK = writer.startWriting() }
        if !startedOK {
            let firstErr = wGuardErr ?? (writer.error?.localizedDescription ?? "未知原因")
            writer.cancelWriting()
            if !preferHEVC {
                preferHEVC = true
                onLog("[编码] H.264 启动失败（\(firstErr)），自动改用 HEVC 重试")
                (writer, vInput, adaptor, aInput) = setupWriter(hevc: true)
            }
            guard writer.startWriting() else {
                throw VideoSRError.writerFailed(writer.error?.localizedDescription ?? firstErr)
            }
        }
        audioFormatHint = nil
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else {
            writer.cancelWriting()
            throw VideoSRError.writerFailed(reader.error?.localizedDescription ?? "无法开始解码")
        }

        let stage = "AI 超分推理中"
        onStage(stage)

        var idx = 0
        var lastPreview = -100
        let previewInterval = 8

        // 每帧在独立 autoreleasepool 中处理：解码器 CMSampleBuffer / CVPixelBuffer 即时释放，绝不跨帧堆积
        while !isCancelled && reader.status == .reading {
            let shouldStop: Bool = try autoreleasepool {
                guard let sample = videoOutput.copyNextSampleBuffer() else { return true }
                guard let pb = CMSampleBufferGetImageBuffer(sample) else { return false }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                let tFrame = Date()

                CVPixelBufferLockBaseAddress(pb, .readOnly)
                guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else {
                    CVPixelBufferUnlockBaseAddress(pb, .readOnly)
                    return false
                }
                let bpr = CVPixelBufferGetBytesPerRow(pb)
                let srBytes = tiler.upscale(bgra: base, bytesPerRow: bpr, softening: softening)
                idx += 1

                // 预览图（首帧 + 每 8 帧，直接采样小图生成，避免复制全尺寸大图）
                if idx == 1 || idx - lastPreview >= previewInterval {
                    lastPreview = idx
                    if let preview = Self.makePreviews(
                        origBase: base, origW: w, origH: h, origBpr: bpr,
                        srBytes: srBytes, srW: sw, srH: sh
                    ) {
                        onPreview(preview)
                    }
                }
                CVPixelBufferUnlockBaseAddress(pb, .readOnly)

                // 写入编码器
                while !vInput.isReadyForMoreMediaData && writer.status == .writing {
                    usleep(2000)
                }
                guard writer.status == .writing, let pool = adaptor.pixelBufferPool else {
                    throw VideoSRError.writerFailed(writer.error?.localizedDescription ?? "编码器异常退出")
                }
                var outPB: CVPixelBuffer?
                let poolRet = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPB)
                guard poolRet == kCVReturnSuccess, let opb = outPB else {
                    throw VideoSRError.writerFailed("无法分配输出像素缓冲（状态码 \(poolRet)）")
                }
                CVPixelBufferLockBaseAddress(opb, [])
                if let dst = CVPixelBufferGetBaseAddress(opb)?.assumingMemoryBound(to: UInt8.self) {
                    let dstBpr = CVPixelBufferGetBytesPerRow(opb)
                    srBytes.withUnsafeBufferPointer { src in
                        guard let sb = src.baseAddress else { return }
                        let rowBytes = min(sw * 4, dstBpr)
                        for r in 0..<sh {
                            memcpy(dst + r * dstBpr, sb + r * rowBytes, rowBytes)
                        }
                    }
                }
                CVPixelBufferUnlockBaseAddress(opb, [])
                var appendOK = false
                let appErr = ZHYRSRunGuarded("视频编码帧写入") { appendOK = adaptor.append(opb, withPresentationTime: pts) }
                if let appErr { throw VideoSRError.writerFailed("写入编码器被系统拒绝：\(appErr)") }
                if !appendOK && writer.status != .writing {
                    throw VideoSRError.writerFailed(writer.error?.localizedDescription ?? "编码器写入状态异常")
                }

                let elapsed = Date().timeIntervalSince(tStart)
                let avgFps = elapsed > 0 ? Double(idx) / elapsed : 0
                let eta = (totalFrames > idx && avgFps > 0) ? Double(totalFrames - idx) / avgFps : 0
                let frameMs = Date().timeIntervalSince(tFrame) * 1000
                if idx == 1 || idx % 2 == 0 {
                    onProgress(SRProgress(
                        frame: idx, total: totalFrames,
                        fps: avgFps, frameMs: frameMs,
                        percent: min(99.9, Double(idx) * 100.0 / Double(totalFrames)),
                        eta: eta, elapsed: elapsed
                    ))
                }
                if idx == 1 || idx % 15 == 0 {
                    let freeGB = Double(os_proc_available_memory()) / 1_000_000_000.0
                    onLog(String(format: "[AI 推理] 第 %d/%@ 帧完成 | 本帧 %.0fms（%d 瓦片）| 平均 %.2f 帧/秒 | 剩余可用内存额度约 %.2fGB",
                                 idx, totalFrames > 0 ? "\(totalFrames)" : "?", frameMs, tiler.tileCount, avgFps, freeGB))
                }
                return false
            }
            if shouldStop { break }
        }
        let remainGB = Double(os_proc_available_memory()) / 1_000_000_000.0
        onLog(String(format: "[内存] 推理结束时进程剩余可用额度约 %.2f GB", remainGB))

        if isCancelled {
            reader.cancelReading()
            writer.cancelWriting()
            throw VideoSRError.cancelled
        }

        vInput.markAsFinished()

        // 透传原音频
        if let aIn = aInput, let aTrack = audioTracks.first {
            onLog("[音频] 正在复用原视频音轨（不重新编码）")
            let aReader = try AVAssetReader(asset: asset)
            if maxDuration > 0 {
                aReader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: maxDuration, preferredTimescale: 600))
            }
            let aOut = AVAssetReaderTrackOutput(track: aTrack, outputSettings: nil)
            aReader.add(aOut)
            aReader.startReading()
            while aReader.status == .reading && !isCancelled {
                guard let s = aOut.copyNextSampleBuffer() else { break }
                while !aIn.isReadyForMoreMediaData && writer.status == .writing {
                    usleep(2000)
                }
                aIn.append(s)
            }
            aReader.cancelReading()
        }
        aInput?.markAsFinished()

        await writer.finishWriting()
        guard writer.status == .completed else {
            throw VideoSRError.writerFailed(writer.error?.localizedDescription ?? "写入未完成")
        }

        onProgress(SRProgress(
            frame: idx, total: totalFrames, fps: 0, frameMs: 0,
            percent: 100, eta: 0, elapsed: Date().timeIntervalSince(tStart)
        ))
        onLog("[完成] 已处理 \(idx) 帧，输出文件：\(output.lastPathComponent)（\(String(format: "%.1f", Date().timeIntervalSince(tStart))) 秒）")
    }

    // MARK: - 预览图生成（直接从像素采样缩略图，零全尺寸大图副本）

    private static func makeSampledImage(
        base: UnsafePointer<UInt8>, bpr: Int, sx: Int, sy: Int, sw: Int, sh: Int, outW: Int, outH: Int
    ) -> CGImage? {
        guard outW > 0, outH > 0, sw > 0, sh > 0 else { return nil }
        var pixels = [UInt8](repeating: 255, count: outW * outH * 4)
        let stepX = Double(sw) / Double(outW)
        let stepY = Double(sh) / Double(outH)
        pixels.withUnsafeMutableBufferPointer { buf in
            let dst = buf.baseAddress!
            for y in 0..<outH {
                let fy = Double(sy) + (Double(y) + 0.5) * stepY - 0.5
                let y0 = max(0, min(sy + sh - 1, Int(floor(fy))))
                let y1 = min(sy + sh - 1, y0 + 1)
                let wy = max(0, min(1, fy - Double(y0)))
                let r0 = base + y0 * bpr, r1 = base + y1 * bpr
                for x in 0..<outW {
                    let fx = Double(sx) + (Double(x) + 0.5) * stepX - 0.5
                    let x0 = max(0, min(sx + sw - 1, Int(floor(fx))))
                    let x1 = min(sx + sw - 1, x0 + 1)
                    let wx = max(0, min(1, fx - Double(x0)))
                    let p00 = r0 + x0 * 4, p01 = r0 + x1 * 4
                    let p10 = r1 + x0 * 4, p11 = r1 + x1 * 4
                    let di = (y * outW + x) * 4
                    for c in 0..<3 {
                        let top = Double(p00[c]) * (1 - wx) + Double(p01[c]) * wx
                        let bot = Double(p10[c]) * (1 - wx) + Double(p11[c]) * wx
                        let v = top * (1 - wy) + bot * wy
                        dst[di + c] = UInt8(max(0, min(255, v + 0.5)))
                    }
                    dst[di + 3] = 255
                }
            }
        }
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(
            width: outW, height: outH, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: outW * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: info, provider: provider, decode: nil,
            shouldInterpolate: true, intent: .defaultIntent
        )
    }

    private static func makePreviews(
        origBase: UnsafePointer<UInt8>, origW: Int, origH: Int, origBpr: Int,
        srBytes: [UInt8], srW: Int, srH: Int
    ) -> PreviewImages? {
        autoreleasepool {
            let thumbW = 560
            let thumbH = max(2, Int(Double(origH) * Double(thumbW) / Double(origW)))
            guard let origThumb = makeSampledImage(base: origBase, bpr: origBpr, sx: 0, sy: 0, sw: origW, sh: origH, outW: thumbW, outH: thumbH) else { return nil }

            return srBytes.withUnsafeBufferPointer { sbuf -> PreviewImages? in
                guard let sb = sbuf.baseAddress else { return nil }
                guard let srThumb = makeSampledImage(base: sb, bpr: srW * 4, sx: 0, sy: 0, sw: srW, sh: srH, outW: thumbW, outH: thumbH) else { return nil }

                // 1:1 细节裁切：左右两张生成完全相同的尺寸，滑块对比严丝合缝
                let cw = max(32, min(200, origW / 2))
                let ch = max(32, min(160, origH / 2))
                let cx = (origW - cw) / 2
                let cy = max(0, (origH - ch) / 2 - origH / 10)
                let rw = Double(srW) / Double(origW), rh = Double(srH) / Double(origH)
                let outCW = max(64, min(360, cw))
                let outCH = max(64, min(270, ch))
                let sCropW = max(16, min(srW, Int(Double(cw) * rw)))
                let sCropH = max(16, min(srH, Int(Double(ch) * rh)))
                let sx = max(0, min(srW - sCropW, Int(Double(cx) * rw)))
                let sy = max(0, min(srH - sCropH, Int(Double(cy) * rh)))

                let co = makeSampledImage(base: origBase, bpr: origBpr, sx: cx, sy: cy, sw: cw, sh: ch, outW: outCW, outH: outCH)
                let cs = makeSampledImage(base: sb, bpr: srW * 4, sx: sx, sy: sy, sw: sCropW, sh: sCropH, outW: outCW, outH: outCH)

                return PreviewImages(
                    origFull: UIImage(cgImage: origThumb),
                    srFull: UIImage(cgImage: srThumb),
                    cropOrig: co.map(UIImage.init) ?? UIImage(cgImage: origThumb),
                    cropSr: cs.map(UIImage.init) ?? UIImage(cgImage: srThumb)
                )
            }
        }
    }
}

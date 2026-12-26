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
        targetShortEdge: Int,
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
        let tiler = try SRTiler(modelURL: modelURL, scale: scale, width: w, height: h, targetW: sw, targetH: sh, tile: spec.tileSize, preferGPU: spec.preferGPU)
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

        // 编码器
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        let bitrate = max(8_000_000, min(60_000_000, Int(Double(sw * sh) * Double(fps) * 0.16)))
        let vSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: sw,
            AVVideoHeightKey: sh,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
        vInput.expectsMediaDataInRealTime = false
        vInput.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: sw,
                kCVPixelBufferHeightKey as String: sh,
            ]
        )
        writer.add(vInput)

        // 音频透传（不重新编码，直接复用原音轨）
        var aInput: AVAssetWriterInput? = nil
        if let aTrack = audioTracks.first {
            let fmts = try await aTrack.load(.formatDescriptions)
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: fmts.first)
            aIn.expectsMediaDataInRealTime = false
            if writer.canAdd(aIn) {
                writer.add(aIn)
                aInput = aIn
            }
        }

        guard writer.startWriting() else {
            throw VideoSRError.writerFailed(writer.error?.localizedDescription ?? "无法开始写入")
        }
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else {
            writer.cancelWriting()
            throw VideoSRError.writerFailed(reader.error?.localizedDescription ?? "无法开始解码")
        }

        let stage = "AI 超分推理中"
        onStage(stage)

        var idx = 0
        var lastPreview = -100
        let previewInterval = 6

        while !isCancelled && reader.status == .reading {
            guard let sample = videoOutput.copyNextSampleBuffer() else { break }
            guard let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let tFrame = Date()

            CVPixelBufferLockBaseAddress(pb, .readOnly)
            guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else {
                CVPixelBufferUnlockBaseAddress(pb, .readOnly)
                continue
            }
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            let srBytes = tiler.upscale(bgra: base, bytesPerRow: bpr)
            idx += 1

            // 预览图（每 6 帧或首帧生成一次）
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
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPB)
            guard let opb = outPB else {
                throw VideoSRError.writerFailed("无法分配输出像素缓冲")
            }
            CVPixelBufferLockBaseAddress(opb, [])
            if let dst = CVPixelBufferGetBaseAddress(opb)?.assumingMemoryBound(to: UInt8.self) {
                let dstBpr = CVPixelBufferGetBytesPerRow(opb)
                srBytes.withUnsafeBufferPointer { src in
                    guard let sb = src.baseAddress else { return }
                    let rowBytes = sw * 4
                    for r in 0..<sh {
                        memcpy(dst + r * dstBpr, sb + r * rowBytes, rowBytes)
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(opb, [])
            adaptor.append(opb, withPresentationTime: pts)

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
                onLog(String(format: "[AI 推理] 第 %d/%@ 帧完成 | 本帧 %.0fms（%d 瓦片）| 平均 %.2f 帧/秒 | 预计剩余 %.0f 秒",
                             idx, totalFrames > 0 ? "\(totalFrames)" : "?", frameMs, tiler.tileCount, avgFps, eta))
            }
        }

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

    // MARK: - 预览图生成

    private static func bgraImage(base: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int) -> CGImage? {
        let data = Data(bytes: base, count: bytesPerRow * height)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: info, provider: provider, decode: nil,
            shouldInterpolate: true, intent: .defaultIntent
        )
    }

    private static func bgraImage(bytes: [UInt8], width: Int, height: Int) -> CGImage? {
        return bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return nil }
            return bgraImage(base: base, width: width, height: height, bytesPerRow: width * 4)
        }
    }

    private static func resized(_ img: CGImage, to w: Int, to h: Int, nearest: Bool = false) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        ctx.interpolationQuality = nearest ? .none : .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private static func cropped(_ img: CGImage, rect: CGRect) -> CGImage? {
        img.cropping(to: rect)
    }

    private static func makePreviews(
        origBase: UnsafePointer<UInt8>, origW: Int, origH: Int, origBpr: Int,
        srBytes: [UInt8], srW: Int, srH: Int
    ) -> PreviewImages? {
        guard let origImg = bgraImage(base: origBase, width: origW, height: origH, bytesPerRow: origBpr),
              let srImg = bgraImage(bytes: srBytes, width: srW, height: srH) else { return nil }

        // 整帧缩略图（宽 720 展示）
        let thumbW = 720
        let thumbH = max(2, Int(Double(origH) * Double(thumbW) / Double(origW)))
        let origThumb = resized(origImg, to: thumbW, to: thumbH) ?? origImg
        let srThumb = resized(srImg, to: thumbW, to: thumbH) ?? srImg

        // 局部细节对比：取中心区域，原图最近邻放大到与 SR 同尺寸
        let cw = max(32, min(240, origW / 2))
        let ch = max(32, min(180, origH / 2))
        let cx = (origW - cw) / 2
        let cy = max(0, (origH - ch) / 2 - origH / 10)
        let rw = Double(srW) / Double(origW), rh = Double(srH) / Double(origH)
        let dW = max(16, Int(Double(cw) * rw))
        let dH = max(16, Int(Double(ch) * rh))
        var cropOrigImg: CGImage? = nil
        var cropSrImg: CGImage? = nil
        if let oc = origImg.cropping(to: CGRect(x: cx, y: cy, width: cw, height: ch)) {
            cropOrigImg = resized(oc, to: dW, to: dH, nearest: true)
        }
        let sx = Int(Double(cx) * rw)
        let sy = Int(Double(cy) * rh)
        let sCropW = max(16, min(dW, srW - sx))
        let sCropH = max(16, min(dH, srH - sy))
        if let sc = srImg.cropping(to: CGRect(x: sx, y: sy, width: sCropW, height: sCropH)) {
            cropSrImg = resized(sc, to: min(480, sCropW), to: min(480, sCropH)) ?? sc
        }
        let cropOrigFinal = cropOrigImg.flatMap { resized($0, to: min(480, dW), to: min(480, dH), nearest: true) }

        return PreviewImages(
            origFull: UIImage(cgImage: origThumb),
            srFull: UIImage(cgImage: srThumb),
            cropOrig: UIImage(cgImage: cropOrigFinal ?? origThumb),
            cropSr: UIImage(cgImage: cropSrImg ?? srThumb)
        )
    }
}

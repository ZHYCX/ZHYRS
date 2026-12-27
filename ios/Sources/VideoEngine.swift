import Foundation
import Accelerate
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

private final class AudioVideoPaceBox {
    let lock = NSLock()
    var lastVideoPts: Double = 0
    var videoDone: Bool = false
}

private final class FinishOnceBox {
    let lock = NSLock()
    var resumed = false
    var timeoutItem: DispatchWorkItem? = nil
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

    /// 计算模型输入尺寸与最终输出尺寸：原生尺度映射（目标短边/模型倍率作为模型输入短边，模型原生输出即目标分辨率）
    static func resolveSizing(sourceW: Int, sourceH: Int, scale: Int, targetShortEdge: Int) -> (inW: Int, inH: Int, outW: Int, outH: Int) {
        let w = max(2, sourceW), h = max(2, sourceH), scale = max(1, scale)
        if targetShortEdge > 0 {
            var inSE = max(8, Int((Double(targetShortEdge) / Double(scale)).rounded()))
            func computeDims(_ se: Int) -> (inW: Int, inH: Int, outW: Int, outH: Int) {
                let idealInW: Int, idealInH: Int
                if w >= h {
                    idealInH = se
                    idealInW = max(8, Int((Double(w) * Double(se) / Double(h)).rounded()))
                } else {
                    idealInW = se
                    idealInH = max(8, Int((Double(h) * Double(se) / Double(w)).rounded()))
                }
                let iw = min(w, idealInW)
                let ih = min(h, idealInH)
                var ow = iw * scale, oh = ih * scale
                if !(iw == idealInW && ih == idealInH) {
                    let reqSE = Double(targetShortEdge)
                    if w >= h {
                        oh = max(2, Int(reqSE.rounded()) & ~1)
                        ow = max(2, Int((Double(w) * Double(oh) / Double(h)).rounded()) & ~1)
                    } else {
                        ow = max(2, Int(reqSE.rounded()) & ~1)
                        oh = max(2, Int((Double(h) * Double(ow) / Double(w)).rounded()) & ~1)
                    }
                }
                return (iw, ih, ow & ~1, oh & ~1)
            }
            var d = computeDims(inSE)
            var guardN = 0
            while d.outW * d.outH > 16_000_000 && guardN < 60 {
                inSE = max(8, Int(Double(inSE) * 0.95))
                d = computeDims(inSE)
                guardN += 1
            }
            return (d.inW, d.inH, max(2, d.outW & ~1), max(2, d.outH & ~1))
        } else {
            var se = min(min(w, h), 720)
            func nativeDims(_ s: Int) -> (Int, Int) {
                if w >= h { return (max(8, Int((Double(w) * Double(s) / Double(h)).rounded())), s) }
                return (s, max(8, Int((Double(h) * Double(s) / Double(w)).rounded())))
            }
            var dd = nativeDims(se)
            while dd.0 * dd.1 > 1_000_000 || (dd.0 * scale) * (dd.1 * scale) > 16_000_000 {
                se = max(16, Int(Double(se) * 0.92))
                dd = nativeDims(se)
            }
            var iw = min(w, dd.0), ih = min(h, dd.1)
            var ow = (iw * scale) & ~1, oh = (ih * scale) & ~1
            while ow * oh > 16_000_000 {
                iw = max(8, Int(Double(iw) * 0.92)); ih = max(8, Int(Double(ih) * 0.92))
                ow = (iw * scale) & ~1; oh = (ih * scale) & ~1
            }
            return (iw, ih, max(2, ow), max(2, oh))
        }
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
        let rawDuration = (try? await asset.load(.duration).seconds) ?? 0
        let duration: Double = (rawDuration.isFinite && rawDuration > 0) ? rawDuration : 0
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        // 保证宽高为偶数（H.264 要求）
        let w = max(2, Int(naturalSize.width) & ~1)
        let h = max(2, Int(naturalSize.height) & ~1)
        let scale = max(1, spec.scale)
        let sizing = Self.resolveSizing(sourceW: w, sourceH: h, scale: scale, targetShortEdge: targetShortEdge)
        let inW = sizing.inW, inH = sizing.inH, sw = sizing.outW, sh = sizing.outH

        let vTrackDurRaw = vTrack.timeRange.duration.seconds
        let vTrackDur = (vTrackDurRaw.isFinite && vTrackDurRaw > 0) ? vTrackDurRaw : duration
        var effDuration = vTrackDur > 0 ? vTrackDur : duration
        if maxDuration > 0 && (effDuration <= 0 || maxDuration < effDuration) {
            effDuration = maxDuration
        }
        let totalFrames = max(1, Int((effDuration * fps).rounded(.up)))
        let audioEndLimit = effDuration > 0 ? effDuration : duration

        // 加载 CoreML 模型（内置或外部导入）
        onStage("加载 CoreML 模型到苹果神经网络引擎")
        guard let modelURL = spec.modelURL else {
            throw VideoSRError.modelMissing(spec.customFileName ?? spec.resource)
        }
        let availGB = Double(os_proc_available_memory()) / 1_000_000_000.0
        onLog(String(format: "[内存] 模型加载前当前可用内存约 %.2f GB", availGB))
        let tiler = try SRTiler(modelURL: modelURL, scale: scale, width: inW, height: inH, targetW: sw, targetH: sh, tile: spec.tileSize, preferGPU: spec.preferGPU, forceCPU: forceCPU)
        onLog(forceCPU ? "[推理模式] 已启用稳定 CPU 推理（规避 ANE/GPU 驱动异常）" : "[推理模式] 硬件加速模式")
        onLog("[模型加载] \(spec.title) 已就绪（权重 \(spec.weightMB)），模型输入 \(inW)×\(inH) → 原生超分拼接 \(sw)×\(sh)，每帧 \(tiler.tileCount) 个 \(tiler.tileSizeForLog)×\(tiler.tileSizeForLog) 瓦片")
        if inW != w || inH != h {
            onLog("[原生尺度提速] 按目标分辨率等比设置模型输入 \(inW)×\(inH)，避免大分辨率无效重复推理，输出 \(maxDuration > 0 && maxDuration < duration ? "（片段）" : "（完整视频）")")
        }

        let meta = EngineMeta(
            width: w, height: h, fps: fps, duration: duration,
            outWidth: sw, outHeight: sh, totalFrames: totalFrames,
            modelLabel: spec.title, hasAudio: !audioTracks.isEmpty,
            tilesPerFrame: tiler.tileCount
        )
        onMeta(meta)
        onLog("[初始化] 原始 \(w)×\(h) @ \(String(format: "%.2f", fps))fps，时长 \(String(format: "%.1f", duration)) 秒 → 输出 \(sw)×\(sh)")

        // 输出目录：先写同目录 .part 临时文件，完整成功后再原子改名到 output，失败自动清理绝不留下 0 字节文件
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partURL = output.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).part.mp4")
        defer { try? FileManager.default.removeItem(at: partURL) }
        if FileManager.default.fileExists(atPath: partURL.path) {
            try? FileManager.default.removeItem(at: partURL)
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

        func setupWriter(hevc: Bool) throws -> (AVAssetWriter, AVAssetWriterInput, AVAssetWriterInputPixelBufferAdaptor, AVAssetWriterInput?) {
            if FileManager.default.fileExists(atPath: partURL.path) { try? FileManager.default.removeItem(at: partURL) }
            let w = try AVAssetWriter(outputURL: partURL, fileType: .mp4)
            let codec = hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264
            var comp: [String: Any] = [AVVideoAverageBitRateKey: bitrate]
            if !hevc {
                comp[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
                // 关闭 B 帧重排前瞻：避免编码器缓冲约 2 秒帧才吐出码流导致的 isReadyForMoreMediaData 长周期反压（真机与模拟器均显著更顺畅）
                comp[AVVideoAllowFrameReorderingKey] = false
            }
            comp[AVVideoMaxKeyFrameIntervalKey] = Int(min(120.0, max(24.0, (fps * 2.0).rounded())))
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
            var ai: AVAssetWriterInput? = nil // 纯视频编码，收尾后无损 Passthrough 合音轨，消除音频泵卡死
            if false, let fmt = audioFormatHint {
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: fmt)
                a.expectsMediaDataInRealTime = false
                if w.canAdd(a) { w.add(a); ai = a }
            }
            return (w, vi, ad, ai)
        }

        var (writer, vInput, adaptor, aInput) = try setupWriter(hevc: preferHEVC)
        var sessionStarted = false
        var sessionStartPTS: CMTime? = nil
        onLog("[编码] 尝试使用 \(preferHEVC ? "HEVC (H.265)" : "H.264") 编码，目标分辨率 \(sw)×\(sh) @ \(Int(fps))fps")
        var startedOK = false
        let wGuardErr = ZHYRSRunGuarded("视频编码器初始化") { startedOK = writer.startWriting() }
        if !startedOK {
            let firstErr = wGuardErr ?? (writer.error?.localizedDescription ?? "未知原因")
            writer.cancelWriting()
            if !preferHEVC {
                preferHEVC = true
                onLog("[编码] H.264 启动失败（\(firstErr)），自动改用 HEVC 重试")
                (writer, vInput, adaptor, aInput) = try setupWriter(hevc: true)
            }
            guard writer.startWriting() else {
                throw VideoSRError.writerFailed(writer.error?.localizedDescription ?? firstErr)
            }
        }
        audioFormatHint = nil
        writer.startSession(atSourceTime: .zero)
        sessionStarted = true
        sessionStartPTS = CMTime.zero
        guard reader.startReading() else {
            writer.cancelWriting()
            throw VideoSRError.writerFailed(reader.error?.localizedDescription ?? "无法开始解码")
        }

        let stage = "AI 超分推理中"
        onStage(stage)

        let appendQueue = DispatchQueue(label: "zhyrs.sr.append")
        var idx = 0
        var lastReportedPct: Double = 0
        var lastPreview = -100
        let previewInterval = 12

        // 音轨与画面并发交错写入：MP4 复用器要求音视频时间戳交错推进，若等视频全写完再补音轨，
        // 画面超过约 1.5~2 秒就会被编码输入反压卡死（真机与模拟器均会出现 isReadyForMoreMediaData 长时不可用）。
        let paceBox = AudioVideoPaceBox()
        var audioTask: Task<Void, Never>? = nil
        if let aIn = aInput, let aTrack = audioTracks.first {
            let aReader = try AVAssetReader(asset: asset)
            if audioEndLimit > 0 {
                aReader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: audioEndLimit, preferredTimescale: 600))
            }
            let aOut = AVAssetReaderTrackOutput(track: aTrack, outputSettings: nil)
            aReader.add(aOut)
            if aReader.startReading() {
                onLog("[音频] 并发复用原视频音轨（不重新编码，完整保留）")
                audioTask = Task.detached(priority: .utility) { [weak self, paceBox] in
                    var pendingSample: CMSampleBuffer? = nil
                    var audioFlushDeadline: Date? = nil
                    while aReader.status == .reading && !Task.isCancelled {
                        if let self, self.isCancelled { break }
                        if writer.status != .writing { break }
                        paceBox.lock.lock()
                        let vDone = paceBox.videoDone
                        let vPts = paceBox.lastVideoPts
                        paceBox.lock.unlock()
                        if vDone {
                            if audioFlushDeadline == nil { audioFlushDeadline = Date().addingTimeInterval(6) }
                            if let dl = audioFlushDeadline, Date() > dl { break }
                        }
                        if pendingSample == nil { pendingSample = aOut.copyNextSampleBuffer() }
                        guard let sBuf = pendingSample else { break }
                        let sPts = CMSampleBufferGetPresentationTimeStamp(sBuf).seconds
                        if sPts.isFinite && audioEndLimit > 0 && sPts > audioEndLimit + 0.02 { break }
                        if !vDone && sPts.isFinite && sPts > vPts + 2.0 {
                            usleep(10000)
                            continue
                        }
                        var audioWaitUs = 0
                        while !aIn.isReadyForMoreMediaData && writer.status == .writing && !Task.isCancelled {
                            if let self, self.isCancelled { break }
                            usleep(2000)
                            audioWaitUs += 2000
                            if audioWaitUs > 15_000_000 { break }
                        }
                        if Task.isCancelled { break }
                        if let self, self.isCancelled { break }
                        if !aIn.isReadyForMoreMediaData && !vDone { continue }
                        let aOK = aIn.append(sBuf)
                        pendingSample = nil
                        if !aOK { break }
                    }
                    aReader.cancelReading()
                }
            }
        }

        // 每帧在独立 autoreleasepool 中处理：解码器 CMSampleBuffer / CVPixelBuffer 即时释放，绝不跨帧堆积
        var lastTilePush = Date.distantPast
        var inBuf = [UInt8](repeating: 0, count: (inW != w || inH != h) ? inW * inH * 4 : 0)
        let runTilePass: (UnsafePointer<UInt8>, Int) throws -> [UInt8] = { [weak self] feedPtr, bpr in
            guard let self else { throw CancellationError() }
            let curIdx = idx
            let srBytes = try tiler.upscale(bgra: feedPtr, bytesPerRow: bpr, softening: softening,
                isCancelled: { [weak self] in self?.isCancelled ?? false },
                onLog: { line in onLog(line) },
                onProgress: { ratio in
                    let now = Date()
                    if now.timeIntervalSince(lastTilePush) >= 0.3 || ratio >= 0.999 {
                        lastTilePush = now
                        let subPct = (Double(curIdx) + ratio) * 100.0 / Double(max(1, totalFrames))
                        let pctNow = max(lastReportedPct, min(99.2, subPct))
                        lastReportedPct = pctNow
                        onProgress(SRProgress(frame: curIdx, total: totalFrames, fps: 0, frameMs: 0,
                                              percent: pctNow, eta: 0, elapsed: Date().timeIntervalSince(tStart)))
                    }
                })
            if self.isCancelled { throw VideoSRError.cancelled }
            return srBytes
        }
        do {
        while !isCancelled && reader.status == .reading {
            let shouldStop: Bool = try autoreleasepool {
                guard let sample = videoOutput.copyNextSampleBuffer() else { return true }
                guard let pb = CMSampleBufferGetImageBuffer(sample) else { return false }
                var pts = CMSampleBufferGetPresentationTimeStamp(sample)
                if !pts.isValid || pts.seconds.isNaN { pts = CMTime(seconds: Double(idx) / max(1, fps), preferredTimescale: 600) }
                if !sessionStarted {
                    writer.startSession(atSourceTime: pts)
                    sessionStarted = true
                    sessionStartPTS = pts
                }
                let tFrame = Date()

                CVPixelBufferLockBaseAddress(pb, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
                guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else {
                    throw VideoSRError.writerFailed("解码帧像素缓冲不可读")
                }
                let rawBpr = CVPixelBufferGetBytesPerRow(pb)
                let srBytes: [UInt8]
                if inW != w || inH != h {
                    Self.downscaleBGRA(src: base, srcW: w, srcH: h, srcBpr: rawBpr, dst: &inBuf, dstW: inW, dstH: inH)
                    srBytes = try inBuf.withUnsafeBufferPointer { ib -> [UInt8] in
                        guard let ip = ib.baseAddress else { throw VideoSRError.writerFailed("推理缓冲为空") }
                        return try runTilePass(ip, inW * 4)
                    }
                } else {
                    srBytes = try runTilePass(base, rawBpr)
                }
                idx += 1
                if idx == 1 || idx - lastPreview >= previewInterval {
                    lastPreview = idx
                    if let pv = Self.makePreviews(origBase: base, origW: w, origH: h, origBpr: rawBpr,
                                                  srBytes: srBytes, srW: sw, srH: sh,
                                                  orientation: Self.uiOrientation(for: transform)) {
                        onPreview(pv)
                    }
                }

                // 写入编码器（带超时保护，避免极端异常下永久自旋）
                let tEncWaitStart = Date()
                var encodeWaitUs = 0
                while !vInput.isReadyForMoreMediaData && writer.status == .writing && !isCancelled {
                    usleep(2000)
                    encodeWaitUs += 2000
                    if encodeWaitUs > 20_000_000 {
                        audioTask?.cancel()
                        throw VideoSRError.writerFailed("视频编码器持续繁忙超过 20 秒，已自动中止防止假死；可降低输出分辨率重试")
                    }
                }
                let encWaitMs = Date().timeIntervalSince(tEncWaitStart) * 1000
                if encWaitMs > 2000 {
                    NSLog("[VideoEngine] 编码反压等待 %.0fms（第 %d 帧）", encWaitMs, idx)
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
                            memcpy(dst + r * dstBpr, sb + r * sw * 4, rowBytes)
                        }
                    }
                }
                CVPixelBufferUnlockBaseAddress(opb, [])
                let appendRes = zhyrsRunWithTimeout(seconds: 20.0, queue: appendQueue) { () -> (Bool, String?) in
                    var okFlag = false
                    let errStr = ZHYRSRunGuarded("视频编码帧写入") { okFlag = adaptor.append(opb, withPresentationTime: pts) }
                    return (okFlag, errStr)
                }
                if appendRes.timedOut {
                    throw VideoSRError.writerFailed("编码器写入阻塞超过 20 秒，已自动中止防止进度卡死")
                }
                let appendTuple = appendRes.value ?? (false, "编码写入异常")
                let appendOK = appendTuple.0, appErr = appendTuple.1
                if let appErr { throw VideoSRError.writerFailed("写入编码器被系统拒绝：\(appErr)") }
                if !appendOK {
                    throw VideoSRError.writerFailed(writer.error?.localizedDescription ?? "编码器写入状态异常")
                }
                paceBox.lock.lock()
                if pts.seconds.isFinite { paceBox.lastVideoPts = pts.seconds }
                paceBox.lock.unlock()

                let elapsed = Date().timeIntervalSince(tStart)
                let avgFps = elapsed > 0 ? Double(idx) / elapsed : 0
                let eta = (totalFrames > idx && avgFps > 0) ? Double(totalFrames - idx) / avgFps : 0
                let frameMs = Date().timeIntervalSince(tFrame) * 1000
                lastReportedPct = max(lastReportedPct, min(99.4, Double(idx) * 100.0 / Double(totalFrames)))
                if idx == 1 || idx % 2 == 0 {
                    onProgress(SRProgress(
                        frame: idx, total: totalFrames,
                        fps: avgFps, frameMs: frameMs,
                        percent: max(lastReportedPct, min(99.4, Double(idx) * 100.0 / Double(totalFrames))),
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
        } catch {
            audioTask?.cancel()
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
        let remainGB = Double(os_proc_available_memory()) / 1_000_000_000.0
        onLog(String(format: "[内存] 推理结束时进程剩余可用额度约 %.2f GB", remainGB))

        if isCancelled {
            audioTask?.cancel()
            reader.cancelReading()
            writer.cancelWriting()
            throw VideoSRError.cancelled
        }
        if reader.status == .failed {
            audioTask?.cancel()
            reader.cancelReading()
            writer.cancelWriting()
            throw VideoSRError.writerFailed("源视频解码中断：\(reader.error?.localizedDescription ?? "解码器异常退出")，已拒绝发布残缺成片")
        }
        guard idx > 0 else {
            audioTask?.cancel()
            writer.cancelWriting()
            throw VideoSRError.writerFailed("未解码出任何有效视频帧，已中止")
        }

        paceBox.lock.lock(); paceBox.videoDone = true; paceBox.lock.unlock()
        onStage("正在封装音视频并收尾…")
        let finPct = max(99.6, lastReportedPct)
        onProgress(SRProgress(frame: idx, total: max(idx, totalFrames), fps: 0, frameMs: 0, percent: finPct, eta: 0, elapsed: Date().timeIntervalSince(tStart)))
        onLog("[收尾] 画面共处理 \(idx) 帧（源片估算 \(totalFrames) 帧），正在封装 MP4 与音轨…")
        vInput.markAsFinished()

        if let audioTask {
            // 限时等待音轨收尾（15s）：杜绝内部同步 copyNextSampleBuffer 卡住导致永久停在 99.6%
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let abox = FinishOnceBox()
                let tw = DispatchWorkItem {
                    abox.lock.lock()
                    let once = !abox.resumed
                    abox.resumed = true
                    abox.lock.unlock()
                    guard once else { return }
                    audioTask.cancel()
                    onLog("[音频] 音轨收尾等待超时，已取消音轨等待并继续完成封装（画面完整保留）")
                    cont.resume(returning: ())
                }
                abox.lock.lock(); abox.timeoutItem = tw; abox.lock.unlock()
                Task.detached {
                    await audioTask.value
                    abox.lock.lock()
                    let once = !abox.resumed
                    abox.resumed = true
                    abox.lock.unlock()
                    guard once else { return }
                    abox.timeoutItem?.cancel()
                    cont.resume(returning: ())
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: tw)
            }
        }
        aInput?.markAsFinished()

        onLog("[收尾] 音轨写入结束，等待编码器 flush…")
        let finBox = FinishOnceBox()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let tw = DispatchWorkItem {
                finBox.lock.lock()
                let once = !finBox.resumed
                finBox.resumed = true
                finBox.lock.unlock()
                guard once else { return }
                if writer.status == .writing { writer.cancelWriting() }
                cont.resume(throwing: VideoSRError.writerFailed("成片收尾封装超过 90 秒未完成，已自动中止（可重试或改用较短时长）"))
            }
            finBox.lock.lock()
            finBox.timeoutItem = tw
            finBox.lock.unlock()
            writer.finishWriting {
                finBox.lock.lock()
                let once = !finBox.resumed
                finBox.resumed = true
                finBox.lock.unlock()
                guard once else { return }
                finBox.timeoutItem?.cancel()
                cont.resume(returning: ())
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: tw)
        }
        guard writer.status == .completed else {
            throw VideoSRError.writerFailed(writer.error?.localizedDescription ?? "写入未完成")
        }
        // 完整写入成功后再原子替换正式文件；任何中途失败/取消都不会留下 0 字节成品
        if FileManager.default.fileExists(atPath: output.path) {
            try? FileManager.default.removeItem(at: output)
        }
        onStage("正在无损合并原音轨…")
        try await ZHYRSFinalMux.mergeAudio(videoPart: partURL, sourceAsset: asset, output: output, audioEndLimit: audioEndLimit)
        let finalSize = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int64) ?? 0
        guard finalSize > 0 else { throw VideoSRError.writerFailed("输出文件为空") }

        onProgress(SRProgress(
            frame: idx, total: totalFrames, fps: 0, frameMs: 0,
            percent: 100, eta: 0, elapsed: Date().timeIntervalSince(tStart)
        ))
        onLog("[完成] 已处理 \(idx) 帧，输出文件：\(output.lastPathComponent)（\(String(format: "%.1f", Date().timeIntervalSince(tStart))) 秒）")
    }

    // MARK: - 预览图生成（vImage SIMD 缩放，直接生成正向小图，零全尺寸大图副本）

    private static func uiOrientation(for t: CGAffineTransform) -> UIImage.Orientation {
        if abs(t.b) > 0.5 { return t.b > 0 ? .right : .left }
        if t.a < 0 { return .down }
        return .up
    }

    private static func uprightUIImage(_ cg: CGImage, orientation: UIImage.Orientation) -> UIImage {
        guard orientation != .up else { return UIImage(cgImage: cg) }
        let oriented = UIImage(cgImage: cg, scale: 1, orientation: orientation)
        let sz = oriented.size
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        let rendered = UIGraphicsImageRenderer(size: sz, format: fmt).image { _ in
            oriented.draw(in: CGRect(origin: .zero, size: sz))
        }
        return rendered
    }

    private static func makeSampledImage(
        base: UnsafePointer<UInt8>, bpr: Int, sx: Int, sy: Int, sw: Int, sh: Int, outW: Int, outH: Int
    ) -> CGImage? {
        guard outW > 0, outH > 0, sw > 0, sh > 0 else { return nil }
        let count = outW * outH * 4
        let raw = UnsafeMutablePointer<UInt8>.allocate(capacity: count)
        raw.initialize(repeating: 255, count: count)
        var srcV = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: base + sy * bpr + sx * 4), height: vImagePixelCount(sh), width: vImagePixelCount(sw), rowBytes: bpr)
        var dstV = vImage_Buffer(data: raw, height: vImagePixelCount(outH), width: vImagePixelCount(outW), rowBytes: outW * 4)
        let err = vImageScale_ARGB8888(&srcV, &dstV, nil, vImage_Flags(kvImageDoNotTile))
        guard err == kvImageNoError else { raw.deallocate(); return nil }
        let data = Data(bytesNoCopy: raw, count: count, deallocator: .custom { ptr, _ in
            ptr.assumingMemoryBound(to: UInt8.self).deallocate()
        })
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(
            width: outW, height: outH, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: outW * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: info, provider: provider, decode: nil,
            shouldInterpolate: true, intent: .defaultIntent
        )
    }

    /// 多核并行双线性缩小 BGRA 帧（预计算列采样表，内层零除法零 floor）
    static func downscaleBGRA(src: UnsafePointer<UInt8>, srcW: Int, srcH: Int, srcBpr: Int,
                                      dst: inout [UInt8], dstW: Int, dstH: Int) {
        guard dstW > 0, dstH > 0 else { return }
        var x0Tab = [Int](repeating: 0, count: dstW)
        var x1Tab = [Int](repeating: 0, count: dstW)
        var wxTab = [Float](repeating: 0, count: dstW)
        for x in 0..<dstW {
            let fx = (Float(x) + 0.5) * Float(srcW) / Float(dstW) - 0.5
            let ix = Int(floor(fx))
            x0Tab[x] = max(0, min(srcW - 1, ix)) * 4
            x1Tab[x] = max(0, min(srcW - 1, ix + 1)) * 4
            wxTab[x] = max(0, min(1, fx - Float(ix)))
        }
        dst.withUnsafeMutableBufferPointer { dstPtr in
            guard let dBase = dstPtr.baseAddress else { return }
            DispatchQueue.concurrentPerform(iterations: dstH) { y in
                let fy = (Float(y) + 0.5) * Float(srcH) / Float(dstH) - 0.5
                let iy = Int(floor(fy))
                let y0 = max(0, min(srcH - 1, iy))
                let y1 = max(0, min(srcH - 1, iy + 1))
                let wy = max(0, min(1, fy - Float(iy)))
                let invY = 1 - wy
                let row0 = src + y0 * srcBpr
                let row1 = src + y1 * srcBpr
                let outRow = dBase + y * dstW * 4
                for x in 0..<dstW {
                    let ix0 = x0Tab[x], ix1 = x1Tab[x]
                    let wx = wxTab[x], invX = 1 - wx
                    let w00 = invX * invY, w01 = wx * invY, w10 = invX * wy, w11 = wx * wy
                    let p00 = row0 + ix0, p01 = row0 + ix1, p10 = row1 + ix0, p11 = row1 + ix1
                    let o = x * 4
                    outRow[o] = UInt8(max(0, min(255, Float(p00[0]) * w00 + Float(p01[0]) * w01 + Float(p10[0]) * w10 + Float(p11[0]) * w11)))
                    outRow[o + 1] = UInt8(max(0, min(255, Float(p00[1]) * w00 + Float(p01[1]) * w01 + Float(p10[1]) * w10 + Float(p11[1]) * w11)))
                    outRow[o + 2] = UInt8(max(0, min(255, Float(p00[2]) * w00 + Float(p01[2]) * w01 + Float(p10[2]) * w10 + Float(p11[2]) * w11)))
                    outRow[o + 3] = 255
                }
            }
        }
    }

    private static func makePreviews(
        origBase: UnsafePointer<UInt8>, origW: Int, origH: Int, origBpr: Int,
        srBytes: [UInt8], srW: Int, srH: Int, orientation: UIImage.Orientation = .up
    ) -> PreviewImages? {
        autoreleasepool {
            // 更高的 720p 缩略图分辨率，在大屏上查看细节不发虚
            let thumbW = min(720, max(320, origW))
            let thumbH = max(2, Int(Double(origH) * Double(thumbW) / Double(origW)))
            guard let origThumb = makeSampledImage(base: origBase, bpr: origBpr, sx: 0, sy: 0, sw: origW, sh: origH, outW: thumbW, outH: thumbH) else { return nil }

            return srBytes.withUnsafeBufferPointer { sbuf -> PreviewImages? in
                guard let sb = sbuf.baseAddress else { return nil }
                guard let srThumb = makeSampledImage(base: sb, bpr: srW * 4, sx: 0, sy: 0, sw: srW, sh: srH, outW: thumbW, outH: thumbH) else { return nil }

                // 局部细节同步裁切：按输出超分比例裁取同一视野，输出等大高清小图
                let cw = max(32, min(280, origW / 2))
                let ch = max(32, min(200, origH / 2))
                let cx = (origW - cw) / 2
                let cy = max(0, (origH - ch) / 2 - origH / 10)
                let rw = Double(srW) / Double(origW), rh = Double(srH) / Double(origH)
                let outCW = 420
                let outCH = max(120, Int((Double(outCW) * Double(ch) / Double(cw)).rounded()))
                let sCropW = max(16, min(srW, Int(Double(cw) * rw)))
                let sCropH = max(16, min(srH, Int(Double(ch) * rh)))
                let sx = max(0, min(srW - sCropW, Int(Double(cx) * rw)))
                let sy = max(0, min(srH - sCropH, Int(Double(cy) * rh)))

                let co = makeSampledImage(base: origBase, bpr: origBpr, sx: cx, sy: cy, sw: cw, sh: ch, outW: outCW, outH: outCH)
                let cs = makeSampledImage(base: sb, bpr: srW * 4, sx: sx, sy: sy, sw: sCropW, sh: sCropH, outW: outCW, outH: outCH)

                let oFull = uprightUIImage(origThumb, orientation: orientation)
                let sFull = uprightUIImage(srThumb, orientation: orientation)
                return PreviewImages(
                    origFull: oFull,
                    srFull: sFull,
                    cropOrig: co.map { uprightUIImage($0, orientation: orientation) } ?? oFull,
                    cropSr: cs.map { uprightUIImage($0, orientation: orientation) } ?? sFull
                )
            }
        }
    }
}

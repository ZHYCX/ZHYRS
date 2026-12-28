import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import CoreGraphics
import Vision
import UIKit
import Accelerate

private final class InterpFinishOnceBox {
    let lock = NSLock()
    var resumed = false
    var timeoutItem: DispatchWorkItem? = nil
}

enum FrameInterpError: LocalizedError {
    case noVideoTrack
    case writerFailed(String)
    case readerFailed(String)
    case cancelled
    var errorDescription: String? {
        switch self {
        case .noVideoTrack: return "未找到视频轨道"
        case .writerFailed(let s): return "补帧编码失败：\(s)"
        case .readerFailed(let s): return "视频解码失败：\(s)"
        case .cancelled: return "已取消补帧"
        }
    }
}

/// 可选前置帧变换器（如一键补帧超分：解码源帧后先做 AI 超分，再进入光流补帧队列）。
/// 约定：transform(pb:) 每次必须返回独立持有的 CVPixelBuffer（尺寸为 prepare 返回的 outW×outH），不可复用同一对象。
protocol ZHYRSFrameTransformer: AnyObject {
    func prepare(srcW: Int, srcH: Int) throws -> (outW: Int, outH: Int)
    func transform(pb: CVPixelBuffer) throws -> CVPixelBuffer?
}

/// 视频补帧引擎：Vision 光流（硬件加速）+ 双向运动补偿扭曲混合插值 + 硬件编码
final class FrameInterpolator {
    private var cancelled = false
    private(set) var lastDupFramesRemoved = 0
    func cancel() { cancelled = true }

    struct Meta {
        let srcW: Int, srcH: Int
        let sourceFPS: Double, targetFPS: Double
        let estFrames: Int
        let factor: Int
    }

    func run(input: URL,
             output: URL,
             factor: Int,
             maxDuration: Double,
             flowAccuracy: VNGenerateOpticalFlowRequest.ComputationAccuracy = .medium,
             motionStrength: Double = 1.0,
             targetFPSOverride: Double? = nil,
             targetShortEdge: Int = 0,
             onMeta: (Meta) -> Void,
             onStage: (String) -> Void,
             onLog: @escaping (String) -> Void,
             onProgress: (Int, Int, Double, Double) -> Void,
             onPreview: (UIImage) -> Void,
             frameTransformer: ZHYRSFrameTransformer? = nil,
             onOutputStats: ((Double, Int) -> Void)? = nil) async throws {
        cancelled = false
        let factor = max(1, min(4, factor))
        let asset = AVURLAsset(url: input)
        guard let vTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw FrameInterpError.noVideoTrack
        }
        let nSize = try await vTrack.load(.naturalSize)
        let transform = try await vTrack.load(.preferredTransform)
        let nominal = try await vTrack.load(.nominalFrameRate)
        let sourceFPS = nominal >= 1 ? Double(nominal) : 30.0
        let baseW = max(2, Int(nSize.width) & ~1), baseH = max(2, Int(nSize.height) & ~1)
        var scaleOut = 1.0
        if targetShortEdge > 0, min(baseW, baseH) > targetShortEdge {
            scaleOut = Double(targetShortEdge) / Double(min(baseW, baseH))
        }
        var w = max(2, (Int((Double(baseW) * scaleOut).rounded())) & ~1)
        var h = max(2, (Int((Double(baseH) * scaleOut).rounded())) & ~1)
        if let ft = frameTransformer {
            onStage("正在加载 AI 超分模型…")
            let dims = try ft.prepare(srcW: baseW, srcH: baseH)
            w = max(2, dims.outW & ~1); h = max(2, dims.outH & ~1)
        }
        var targetFPS = targetFPSOverride != nil ? max(1.0, min(240.0, targetFPSOverride!)) : (factor == 1 ? sourceFPS : min(240.0, sourceFPS * Double(factor)))
        if targetFPS <= sourceFPS + 0.4, targetFPSOverride == nil {
            let boosted = min(240.0, max(sourceFPS * 2.0, targetFPS * 2.0))
            targetFPS = boosted
            onLog("[补帧] 目标帧率不高于源帧率（\(String(format: "%.1f", sourceFPS))fps），已自动提升到 \(String(format: "%.1f", targetFPS))fps 做真实光流补帧")
        }
        let rawDur = (try? await asset.load(.duration).seconds) ?? 0
        let duration = (rawDur.isFinite && rawDur > 0) ? rawDur : 0
        let effDur = maxDuration > 0 ? (duration > 0 ? min(maxDuration, duration) : maxDuration) : duration
        let estSrcFrames = effDur > 0 ? max(1, Int((effDur * sourceFPS).rounded())) : 0
        let estFrames = effDur > 0 ? max(1, Int((effDur * targetFPS).rounded())) : max(1, estSrcFrames)

        onMeta(Meta(srcW: w, srcH: h, sourceFPS: sourceFPS, targetFPS: targetFPS, estFrames: estFrames, factor: factor))
        onLog("[补帧] 原始 \(w)×\(h) @ \(String(format: "%.2f", sourceFPS))fps → \(factor)× 目标 \(String(format: "%.1f", targetFPS))fps（基于 Vision 光流运动插值）")

        let reader = try AVAssetReader(asset: asset)
        if maxDuration > 0 {
            reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: maxDuration, preferredTimescale: 600))
        }
        let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        vOut.alwaysCopiesSampleData = false
        reader.add(vOut)

        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        var audioHint: CMFormatDescription? = nil
        if let at = audioTracks.first { audioHint = try? (await at.load(.formatDescriptions)).first }
        let bitrate = max(8_000_000, min(60_000_000, Int(Double(w * h) * targetFPS * 0.14)))
        var preferHEVC = targetFPS > 60.0 || Double(w * h) > 5_500_000

        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partURL = output.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).part.mp4")
        defer { try? FileManager.default.removeItem(at: partURL) }

        func makeWriter(hevc: Bool) throws -> (AVAssetWriter, AVAssetWriterInput, AVAssetWriterInputPixelBufferAdaptor, AVAssetWriterInput?) {
            if FileManager.default.fileExists(atPath: partURL.path) { try? FileManager.default.removeItem(at: partURL) }
            let wr = try AVAssetWriter(outputURL: partURL, fileType: .mp4)
            var comp: [String: Any] = [AVVideoAverageBitRateKey: bitrate, AVVideoExpectedSourceFrameRateKey: max(1, Int(targetFPS.rounded()))]
            if !hevc { comp[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
            let s: [String: Any] = [
                AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
                AVVideoWidthKey: w, AVVideoHeightKey: h,
                AVVideoCompressionPropertiesKey: comp,
            ]
            let vi = AVAssetWriterInput(mediaType: .video, outputSettings: s)
            vi.expectsMediaDataInRealTime = false
            vi.transform = transform
            let ad = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: vi,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: w,
                    kCVPixelBufferHeightKey as String: h,
                ])
            if wr.canAdd(vi) { wr.add(vi) }
            var ai: AVAssetWriterInput? = nil // 纯视频编码：音轨后期无损 Passthrough 合并，根除交错反压死锁
            if false, let fmt = audioHint {
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: fmt)
                a.expectsMediaDataInRealTime = false
                if wr.canAdd(a) { wr.add(a); ai = a }
            }
            return (wr, vi, ad, ai)
        }

        var (writer, vInput, adaptor, aInput) = try makeWriter(hevc: preferHEVC)
        var okStart = false
        let wErr = ZHYRSRunGuarded("补帧编码器启动") { okStart = writer.startWriting() }
        if !okStart {
            writer.cancelWriting()
            if !preferHEVC {
                preferHEVC = true
                (writer, vInput, adaptor, aInput) = try makeWriter(hevc: true)
            }
            guard writer.startWriting() else {
                throw FrameInterpError.writerFailed(writer.error?.localizedDescription ?? wErr ?? "无法启动编码")
            }
        }
        onLog("[编码] 使用 \(preferHEVC ? "HEVC" : "H.264") 硬件编码 @ \(String(format: "%.1f", targetFPS))fps")
        var sessionStarted = false
        var sessionStartPTS = CMTime.zero
        guard reader.startReading() else { throw FrameInterpError.readerFailed(reader.error?.localizedDescription ?? "解码启动失败") }

        // 补帧不再按容器帧率直通（容器 60fps 可能只有 24fps 有效内容）；始终进入内置抽帧与运动插值管线
        let isPassthrough = false
        if isPassthrough {
            onStage("原帧率直通编码中（1× 不空算光流）")
        } else {
            onStage("光流插值计算中")
        }
        let tStart = Date()
        var outIdx = 0
        var lastPreviewIdx = -100
        var flowWarned = false
            var flowLoggedOK = false
        var lastPtsSec = -Double.greatestFiniteMagnitude
        var pairStatic = false
        var pairSceneCut = false

        var frameBuf = [UInt8](repeating: 255, count: w * h * 4)
        let appendQueue = DispatchQueue(label: "zhyrs.interp.append")

        func copyFrameToBuf(_ srcPB: CVPixelBuffer) {
            CVPixelBufferLockBaseAddress(srcPB, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(srcPB, .readOnly) }
            let swp = CVPixelBufferGetWidth(srcPB), shp = CVPixelBufferGetHeight(srcPB)
            let br = CVPixelBufferGetBytesPerRow(srcPB)
            guard let base = CVPixelBufferGetBaseAddress(srcPB) else { return }
            frameBuf.withUnsafeMutableBufferPointer { dst in
                guard let d = dst.baseAddress else { return }
                if swp == w && shp == h {
                    let rb = min(w * 4, br)
                    for r in 0..<h { memcpy(d + r * w * 4, base.assumingMemoryBound(to: UInt8.self) + r * br, rb) }
                } else {
                    var srcV = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: base), height: vImagePixelCount(shp), width: vImagePixelCount(swp), rowBytes: br)
                    var dstV = vImage_Buffer(data: d, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                    vImageScale_ARGB8888(&srcV, &dstV, nil, vImage_Flags(kvImageHighQualityResampling))
                }
            }
        }

        func appendCurrentBuf(at pts: CMTime) throws {
            if !sessionStarted {
                let startPts = (pts.isValid && !pts.seconds.isNaN) ? pts : CMTime(seconds: Double(outIdx) / max(1, targetFPS), preferredTimescale: 600)
                writer.startSession(atSourceTime: startPts)
                sessionStartPTS = startPts
                sessionStarted = true
            }
            var waitUs = 0
            while !vInput.isReadyForMoreMediaData && writer.status == .writing {
                if cancelled { throw FrameInterpError.cancelled }
                usleep(2000)
                waitUs += 2000
                if waitUs > 20_000_000 {
                    throw FrameInterpError.writerFailed("编码器繁忙超过 20 秒（已写 \(outIdx) 帧，尺寸 \(w)×\(h)），已自动中止防止假死；建议输出分辨率选 1080P")
                }
            }
            guard writer.status == .writing, let pool = adaptor.pixelBufferPool else {
                throw FrameInterpError.writerFailed(writer.error?.localizedDescription ?? "编码器已退出")
            }
            var outPB: CVPixelBuffer? = nil
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPB) == kCVReturnSuccess, let opb = outPB else {
                throw FrameInterpError.writerFailed("像素缓冲分配失败")
            }
            CVPixelBufferLockBaseAddress(opb, [])
            if let d = CVPixelBufferGetBaseAddress(opb)?.assumingMemoryBound(to: UInt8.self) {
                let dBpr = CVPixelBufferGetBytesPerRow(opb)
                frameBuf.withUnsafeBufferPointer { sb in
                    if let base = sb.baseAddress {
                        let rb = min(w * 4, dBpr)
                        for r in 0..<h { memcpy(d + r * dBpr, base + r * w * 4, rb) }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(opb, [])
            var outPTS = pts
            if pts.seconds.isFinite {
                if pts.seconds <= lastPtsSec { let stepTicks = max(1, Int64((600000.0 / max(1.0, targetFPS)).rounded())); outPTS = CMTimeAdd(CMTime(seconds: lastPtsSec, preferredTimescale: 600000), CMTime(value: stepTicks, timescale: 600000)) }
                lastPtsSec = outPTS.seconds
            }
            let appRes = zhyrsRunWithTimeout(seconds: 20.0, queue: appendQueue) { () -> (Bool, String?) in
                var ok = false
                let err = ZHYRSRunGuarded("补帧帧写入") { ok = adaptor.append(opb, withPresentationTime: outPTS) }
                return (ok, err)
            }
            if appRes.timedOut { throw FrameInterpError.writerFailed("编码写入阻塞超时，已自动中止防卡死") }
            let tuple = appRes.value ?? (false, "写入异常")
            if let e = tuple.1 { throw FrameInterpError.writerFailed(e) }
            if !tuple.0 { throw FrameInterpError.writerFailed("编码器拒绝写入帧") }

            outIdx += 1
            if outIdx == 1 || outIdx - lastPreviewIdx >= 6 {
                lastPreviewIdx = outIdx
                if let img = Self.sampledThumb(from: frameBuf, w: w, h: h, maxW: 640) {
                    onPreview(img)
                }
            }
            if outIdx % 3 == 0 || outIdx == 1 {
                let el = Date().timeIntervalSince(tStart)
                let fpsOut = el > 0 ? Double(outIdx) / el : 0
                onProgress(outIdx, max(1, estFrames), fpsOut, estFrames > outIdx && fpsOut > 0 ? Double(estFrames - outIdx) / fpsOut : 0)
            }
        }

        if isPassthrough {
            while !cancelled && reader.status == .reading {
                let stopOuter: Bool = try autoreleasepool {
                    guard let sample = vOut.copyNextSampleBuffer() else { return true }
                    guard let pb = CMSampleBufferGetImageBuffer(sample) else { return false }
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                    if let ft = frameTransformer {
                        guard let tpb = try ft.transform(pb: pb) else { return false }
                        copyFrameToBuf(tpb)
                    } else {
                        copyFrameToBuf(pb)
                    }
                    try appendCurrentBuf(at: pts)
                    return false
                }
                if stopOuter { break }
            }
        } else {
            let flowInScale = min(1.0, 960.0 / Double(max(w, h)))
            let flowInW = max(32, Int((Double(w) * flowInScale).rounded()) & ~1)
            let flowInH = max(32, Int((Double(h) * flowInScale).rounded()) & ~1)
            func makeSmallBuf() -> CVPixelBuffer? {
                var b: CVPixelBuffer?
                CVPixelBufferCreate(kCFAllocatorDefault, flowInW, flowInH, kCVPixelFormatType_32BGRA,
                                    [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &b)
                return b
            }
            let smallA = makeSmallBuf(), smallB = makeSmallBuf()
            let flowQueue = DispatchQueue(label: "zhyrs.vision.flow")
            var flowBroken = false
            var flowTimeoutCount = 0
            func fillSmall(_ src: CVPixelBuffer, into dst: CVPixelBuffer) {
                CVPixelBufferLockBaseAddress(src, .readOnly)
                CVPixelBufferLockBaseAddress(dst, [])
                defer { CVPixelBufferUnlockBaseAddress(src, .readOnly); CVPixelBufferUnlockBaseAddress(dst, []) }
                guard let sBase = CVPixelBufferGetBaseAddress(src), let dBase = CVPixelBufferGetBaseAddress(dst) else { return }
                var srcV = vImage_Buffer(data: sBase, height: vImagePixelCount(CVPixelBufferGetHeight(src)), width: vImagePixelCount(CVPixelBufferGetWidth(src)), rowBytes: CVPixelBufferGetBytesPerRow(src))
                var dstV = vImage_Buffer(data: dBase, height: vImagePixelCount(flowInH), width: vImagePixelCount(flowInW), rowBytes: CVPixelBufferGetBytesPerRow(dst))
                vImageScale_ARGB8888(&srcV, &dstV, nil, vImage_Flags(kvImageHighQualityResampling))
            }
            func tinyMeanDiff() -> Float {
                guard let sa = smallA, let sb = smallB else { return 100 }
                CVPixelBufferLockBaseAddress(sa, .readOnly); CVPixelBufferLockBaseAddress(sb, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(sa, .readOnly); CVPixelBufferUnlockBaseAddress(sb, .readOnly) }
                guard let pa = CVPixelBufferGetBaseAddress(sa)?.assumingMemoryBound(to: UInt8.self),
                      let pb = CVPixelBufferGetBaseAddress(sb)?.assumingMemoryBound(to: UInt8.self) else { return 100 }
                let ba = CVPixelBufferGetBytesPerRow(sa), bb = CVPixelBufferGetBytesPerRow(sb)
                var sum: Float = 0, cnt: Float = 0
                let stepY = max(1, flowInH / 90), stepX = max(1, flowInW / 120)
                for y in stride(from: 0, to: flowInH, by: stepY) {
                    for x in stride(from: 0, to: flowInW, by: stepX) {
                        let ia = y * ba + x * 4, ib = y * bb + x * 4
                        let la = Float(pa[ia]) * 0.114 + Float(pa[ia+1]) * 0.587 + Float(pa[ia+2]) * 0.299
                        let lb = Float(pb[ib]) * 0.114 + Float(pb[ib+1]) * 0.587 + Float(pb[ib+2]) * 0.299
                        sum += abs(la - lb); cnt += 1
                    }
                }
                return cnt > 0 ? sum / cnt : 100
            }
            func estimateBlockFlow(_ pA: CVPixelBuffer, _ pB: CVPixelBuffer) -> ([Float], Int, Int)? {
                // 纯 CPU 块匹配运动矢量（不依赖 Neural Engine；模拟器与光流异常设备同样输出真实位移插值）
                CVPixelBufferLockBaseAddress(pA, .readOnly); CVPixelBufferLockBaseAddress(pB, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(pA, .readOnly); CVPixelBufferUnlockBaseAddress(pB, .readOnly) }
                guard let pa = CVPixelBufferGetBaseAddress(pA)?.assumingMemoryBound(to: UInt8.self),
                      let pb = CVPixelBufferGetBaseAddress(pB)?.assumingMemoryBound(to: UInt8.self) else { return nil }
                let bra = CVPixelBufferGetBytesPerRow(pA), brb = CVPixelBufferGetBytesPerRow(pB)
                let fw = flowInW, fh = flowInH
                var la = [Float](repeating: 0, count: fw * fh)
                var lb = [Float](repeating: 0, count: fw * fh)
                for y in 0..<fh {
                    let ra = y * bra, rb = y * brb, ro = y * fw
                    for x in 0..<fw {
                        la[ro + x] = Float(pa[ra + x * 4]) * 0.114 + Float(pa[ra + x * 4 + 1]) * 0.587 + Float(pa[ra + x * 4 + 2]) * 0.299
                        lb[ro + x] = Float(pb[rb + x * 4]) * 0.114 + Float(pb[rb + x * 4 + 1]) * 0.587 + Float(pb[rb + x * 4 + 2]) * 0.299
                    }
                }
                let gs = 8
                let gw = max(1, (fw + gs - 1) / gs), gh = max(1, (fh + gs - 1) / gs)
                var rawX = [Float](repeating: 0, count: gw * gh)
                var rawY = [Float](repeating: 0, count: gw * gh)
                let maxSX = min(fw / 4, 24), maxSY = min(fh / 4, 16)
                rawX.withUnsafeMutableBufferPointer { xb in
                    rawY.withUnsafeMutableBufferPointer { yb in
                        la.withUnsafeBufferPointer { ab in
                            lb.withUnsafeBufferPointer { bb in
                                let xaBits = UInt(bitPattern: xb.baseAddress!), yaBits = UInt(bitPattern: yb.baseAddress!)
                                let abBits = UInt(bitPattern: ab.baseAddress!), bbBits = UInt(bitPattern: bb.baseAddress!)
                                DispatchQueue.concurrentPerform(iterations: gh) { gy in
                                    let xp = UnsafeMutablePointer<Float>(bitPattern: xaBits)!
                                    let yp = UnsafeMutablePointer<Float>(bitPattern: yaBits)!
                                    let laP = UnsafePointer<Float>(bitPattern: abBits)!
                                    let lbP = UnsafePointer<Float>(bitPattern: bbBits)!
                                    let cy0 = min(fh - 1, gy * gs + gs / 2)
                                    for gx in 0..<gw {
                                        let cx0 = min(fw - 1, gx * gs + gs / 2)
                                        func sad(_ dx: Int, _ dy: Int) -> Float {
                                            var sum: Float = 0
                                            for oy in stride(from: -8, through: 8, by: 2) {
                                                let yy0 = max(0, min(fh - 1, cy0 + oy))
                                                let yy1 = max(0, min(fh - 1, cy0 + oy + dy))
                                                for ox in stride(from: -8, through: 8, by: 2) {
                                                    let xx0 = max(0, min(fw - 1, cx0 + ox))
                                                    let xx1 = max(0, min(fw - 1, cx0 + ox + dx))
                                                    sum += abs(laP[yy0 * fw + xx0] - lbP[yy1 * fw + xx1])
                                                }
                                            }
                                            return sum
                                        }
                                        let zeroSad = sad(0, 0)
                                        var bestDx = 0, bestDy = 0
                                        var bestCost = zeroSad
                                        var dx = -maxSX
                                        while dx <= maxSX {
                                            if dx % 2 == 0 {
                                                var dy = -maxSY
                                                while dy <= maxSY {
                                                    if dx != 0 || dy != 0 {
                                                        let c = sad(dx, dy) + Float(dx * dx + dy * dy) * 0.35
                                                        if c < bestCost - 0.5 { bestCost = c; bestDx = dx; bestDy = dy }
                                                    }
                                                    dy += 2
                                                }
                                            }
                                            dx += 1
                                        }
                                        for rdy in (bestDy - 1)...(bestDy + 1) {
                                            for rdx in (bestDx - 1)...(bestDx + 1) {
                                                if (rdx != bestDx || rdy != bestDy) && rdx >= -maxSX && rdx <= maxSX && rdy >= -maxSY && rdy <= maxSY {
                                                    let c = sad(rdx, rdy) + Float(rdx * rdx + rdy * rdy) * 0.35
                                                    if c < bestCost { bestCost = c; bestDx = rdx; bestDy = rdy }
                                                }
                                            }
                                        }
                                        xp[gy * gw + gx] = Float(bestDx)
                                        yp[gy * gw + gx] = Float(bestDy)
                                    }
                                }
                            }
                        }
                    }
                }
                // 平滑矢量场，抑制同色块内部孔径歧义，让边界运动传播到块内
                var smX = rawX, smY = rawY
                for gy in 0..<gh {
                    for gx in 0..<gw {
                        var sx: Float = 0, sy: Float = 0, cnt: Float = 0
                        for ny in max(0, gy - 2)...min(gh - 1, gy + 2) {
                            for nx in max(0, gx - 2)...min(gw - 1, gx + 2) {
                                sx += rawX[ny * gw + nx]; sy += rawY[ny * gw + nx]; cnt += 1
                            }
                        }
                        if cnt > 0 { smX[gy * gw + gx] = sx / cnt; smY[gy * gw + gx] = sy / cnt }
                    }
                }
                var flow = [Float](repeating: 0, count: gw * gh * 2)
                for i in 0..<(gw * gh) { flow[i * 2] = smX[i]; flow[i * 2 + 1] = smY[i] }
                return (flow, gw, gh)
            }

            var visionFailCount = 0
            func estimateFlow(_ pA: CVPixelBuffer, _ pB: CVPixelBuffer) -> ([Float], Int, Int)? {
                if flowBroken || visionFailCount >= 3 {
                    return estimateBlockFlow(pA, pB)
                }
                let res = zhyrsRunWithTimeout(seconds: 12.0, queue: flowQueue) { () -> ([Float], Int, Int)? in
                    autoreleasepool {
                        let req = VNGenerateOpticalFlowRequest(targetedCVPixelBuffer: pB, options: [:])
                        req.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float
                        req.computationAccuracy = flowAccuracy
                        let handler = VNImageRequestHandler(cvPixelBuffer: pA, options: [:])
                        do { try handler.perform([req]) } catch { return nil }
                        guard let fp = req.results?.first?.pixelBuffer else { return nil }
                        CVPixelBufferLockBaseAddress(fp, .readOnly)
                        defer { CVPixelBufferUnlockBaseAddress(fp, .readOnly) }
                        let fw = CVPixelBufferGetWidth(fp), fh = CVPixelBufferGetHeight(fp)
                        guard fw > 0, fh > 0, let base = CVPixelBufferGetBaseAddress(fp) else { return nil }
                        let bpr = CVPixelBufferGetBytesPerRow(fp)
                        var tmp = [Float](repeating: 0, count: fw * fh * 2)
                        tmp.withUnsafeMutableBufferPointer { dst in
                            if let d = dst.baseAddress {
                                for row in 0..<fh { memcpy(d + row * fw * 2, base.assumingMemoryBound(to: UInt8.self) + row * bpr, fw * 2 * MemoryLayout<Float>.size) }
                            }
                        }
                        return (tmp, fw, fh)
                    }
                }
                if let okFlow = res.value as? ([Float], Int, Int), !res.timedOut {
                    visionFailCount = 0
                    return okFlow
                }
                if res.timedOut {
                    flowTimeoutCount += 1
                    if flowTimeoutCount >= 2 { flowBroken = true }
                } else {
                    visionFailCount += 1
                    if visionFailCount >= 3 {
                        onLog("[补帧] 当前环境 Vision 神经光流不可用，已自动切换内置块匹配运动补偿（真实位移插值，非叠化）")
                    }
                }
                return estimateBlockFlow(pA, pB)
            }

            // 内置抽帧去重：对源解码帧（超分前）做小图亮度 + 微位移对齐检测，剔除编码重复的帧
            let dedupRefSmall = makeSmallBuf(), dedupCandSmall = makeSmallBuf()
            var dedupRefValid = false, dedupRefPts: Double = 0, firstUniqueT: Double = 0, lastUniqueT: Double = 0
            var dedupAcceptedCount = 0, dedupRemovedCount = 0, consecDupSkipped = 0
            let maxConsecSkips = max(6, Int((sourceFPS * 0.22).rounded())) // 长静止画面每 ~0.22s 留一张锚点帧，保证停顿时长与音画同步

            func fillLuma(_ p: CVPixelBuffer, into luma: inout [Float]) {
                CVPixelBufferLockBaseAddress(p, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
                guard let base = CVPixelBufferGetBaseAddress(p)?.assumingMemoryBound(to: UInt8.self) else { return }
                let bpr = CVPixelBufferGetBytesPerRow(p)
                luma.withUnsafeMutableBufferPointer { lp in
                    let lbase = lp.baseAddress!
                    for y in 0..<flowInH {
                        let row = base + y * bpr
                        var off = y * flowInW
                        for x in 0..<flowInW {
                            let i = x * 4
                            lbase[off] = Float(row[i]) * 0.114 + Float(row[i + 1]) * 0.587 + Float(row[i + 2]) * 0.299
                            off += 1
                        }
                    }
                }
            }
            var lumaA = [Float](repeating: 0, count: flowInW * flowInH)
            var lumaB = [Float](repeating: 0, count: flowInW * flowInH)
            func isDupSmall(_ sa: CVPixelBuffer, _ sb: CVPixelBuffer) -> Bool {
                fillLuma(sa, into: &lumaA); fillLuma(sb, into: &lumaB)
                let stepY = max(1, flowInH / 90), stepX = max(1, flowInW / 160)
                let sh = max(1, Int((Double(flowInW) / 480.0).rounded()))
                var d0: Double = 0, chg: Double = 0, cnt: Double = 0
                lumaA.withUnsafeBufferPointer { pa in
                    lumaB.withUnsafeBufferPointer { pb in
                        let aP = pa.baseAddress!, bP = pb.baseAddress!
                        var y = 0
                        while y < flowInH {
                            var x = 0
                            while x < flowInW {
                                let d = abs(aP[y * flowInW + x] - bP[y * flowInW + x])
                                d0 += Double(d); if d > 12 { chg += 1 }; cnt += 1
                                x += stepX
                            }
                            y += stepY
                        }
                    }
                }
                guard cnt > 0 else { return false }
                let mean0 = d0 / cnt
                if mean0 >= 3.2 || (chg / cnt) >= 0.06 { return false }
                if mean0 < 1.25 && (chg / cnt) < 0.025 { return true }
                // 微位移对齐测试：若平移 1~2 像素后差异显著变小，说明是真实缓慢运动而非重帧
                var bestShift = Double.greatestFiniteMagnitude
                let dirs = [(-sh, 0), (sh, 0), (0, -sh), (0, sh)]
                for (dx, dy) in dirs {
                    var sd: Double = 0, sc: Double = 0
                    lumaA.withUnsafeBufferPointer { pa in
                        lumaB.withUnsafeBufferPointer { pb in
                            let aP = pa.baseAddress!, bP = pb.baseAddress!
                            var y = 0
                            while y < flowInH {
                                let yy = max(0, min(flowInH - 1, y + dy))
                                var x = 0
                                while x < flowInW {
                                    let xx = max(0, min(flowInW - 1, x + dx))
                                    sd += Double(abs(aP[y * flowInW + x] - bP[yy * flowInW + xx])); sc += 1
                                    x += stepX
                                }
                                y += stepY
                            }
                        }
                    }
                    if sc > 0 { bestShift = min(bestShift, sd / sc) }
                }
                return bestShift > mean0 * 0.86
            }

            var q: [(t: Double, pb: CVPixelBuffer)] = []
            var eof = false
            var lastDecodedT: Double = 0
            var firstT: Double? = nil
            var nextOut = 0
            var lastFlowKey = ""
            var cachedFlow: [Float]? = nil
            var cachedFW = 0, cachedFH = 0
            var dupSkipped = 0
            let maxOutGuard = max(estFrames + Int(targetFPS * 5), 1200)

            while !cancelled && reader.status == .reading {
                pairStatic = false; pairSceneCut = false
                let cont: Bool = try autoreleasepool {
                    while !eof && q.count < 2 {
                        let item: (t: Double, pb: CVPixelBuffer)? = try autoreleasepool { () -> (t: Double, pb: CVPixelBuffer)? in
                            guard let sample = vOut.copyNextSampleBuffer() else { eof = true; return nil }
                            guard let rawPB = CMSampleBufferGetImageBuffer(sample) else { return nil }
                            let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                            let tv = t.isFinite ? t : (dedupRefValid ? dedupRefPts + 1.0 / sourceFPS : 0)
                            if tv > lastDecodedT { lastDecodedT = tv }
                            if dedupRefValid && (tv - dedupRefPts) < 0.30 && consecDupSkipped < maxConsecSkips,
                               let refS = dedupRefSmall, let candS = dedupCandSmall {
                                fillSmall(rawPB, into: candS)
                                if isDupSmall(refS, candS) {
                                    dedupRemovedCount += 1
                                    consecDupSkipped += 1
                                    return nil
                                }
                            }
                            if let refS = dedupRefSmall { fillSmall(rawPB, into: refS) }
                            dedupRefValid = true; dedupRefPts = tv; consecDupSkipped = 0
                            if dedupAcceptedCount == 0 { firstUniqueT = tv }
                            dedupAcceptedCount += 1; lastUniqueT = tv
                            let pb: CVPixelBuffer
                            if let ft = frameTransformer {
                                guard let tpb = try ft.transform(pb: rawPB) else { return nil }
                                pb = tpb
                            } else {
                                pb = rawPB
                            }
                            return (tv, pb)
                        }
                        if let it = item {
                            if firstT == nil { firstT = it.t }
                            q.append(it)
                        }
                    }
                    guard let f0 = firstT, !q.isEmpty else { return true }
                    let relT = Double(nextOut) / targetFPS
                    if maxDuration > 0, relT >= maxDuration { return true }
                    let targetAbs = f0 + relT
                    let tailEndT = q.count == 1 ? max(lastDecodedT, q.last?.t ?? f0) + 1.0 / sourceFPS : (q.last?.t ?? f0) + 1e-4
                    if eof && targetAbs > tailEndT { return true }

                    while q.count >= 2 && q[1].t <= targetAbs { q.removeFirst() }
                    let fa = q[0]
                    let fb: CVPixelBuffer? = q.count >= 2 ? q[1].pb : nil
                    var alpha: Double = 0
                    if let fbq = q.count >= 2 ? q[1] : nil {
                        let dt = max(1e-4, fbq.t - fa.t)
                        alpha = max(0.0, min(1.0, (targetAbs - fa.t) / dt))
                    }

                    let pairHoldSec = (fb != nil && q.count >= 2) ? (q[1].t - fa.t) : 0
                    if alpha <= 0.001 || (pairHoldSec > 0.22 && pairHoldSec.isFinite) {
                        // 超过 0.22s 的静止保持段：保持原画面直到下一有效帧时间点，不做跨静止长段形变
                        copyFrameToBuf(fa.pb)
                    } else if alpha >= 0.999, let fbn = fb {
                        copyFrameToBuf(fbn)
                    } else if let fbn = fb {
                        if let sa = smallA, let sb = smallB { fillSmall(fa.pb, into: sa); fillSmall(fbn, into: sb) }
                        let flowKey = String(format: "%.6f|%.6f", fa.t, q.count >= 2 ? q[1].t : 0)
                        if flowKey != lastFlowKey {
                            lastFlowKey = flowKey
                            let md = tinyMeanDiff()
                            if md < 0.2 {
                                cachedFlow = nil; pairStatic = true; dupSkipped += 1
                            } else if md > 48.0 {
                                cachedFlow = nil; pairSceneCut = true
                            } else if let sa = smallA, let sb = smallB, let fl = estimateFlow(sa, sb) {
                                cachedFlow = fl.0; cachedFW = fl.1; cachedFH = fl.2
                                if !flowLoggedOK { flowLoggedOK = true; onLog("[补帧] 光流运动补偿已启用") }
                            } else {
                                if !flowWarned { flowWarned = true; onLog("[补帧] 本段使用平滑补间保底") }
                                cachedFlow = nil
                            }
                        }
                        if pairStatic {
                            copyFrameToBuf(fa.pb)
                        } else if pairSceneCut {
                            copyFrameToBuf(alpha < 0.5 ? fa.pb : (fb ?? fa.pb))
                        } else {
                        CVPixelBufferLockBaseAddress(fa.pb, .readOnly)
                        CVPixelBufferLockBaseAddress(fbn, .readOnly)
                        if let b0 = CVPixelBufferGetBaseAddress(fa.pb)?.assumingMemoryBound(to: UInt8.self),
                           let b1 = CVPixelBufferGetBaseAddress(fbn)?.assumingMemoryBound(to: UInt8.self) {
                            Self.blendWarp(alpha: alpha, b0: b0, br0: CVPixelBufferGetBytesPerRow(fa.pb), srcW: w, srcH: h,
                                           b1: b1, br1: CVPixelBufferGetBytesPerRow(fbn), flow: cachedFlow, flowW: cachedFW, flowH: cachedFH,
                                           flowVecScale: 1.0 / flowInScale, maxDisp: max(40.0, 80.0 / flowInScale),
                                           motionScale: motionStrength, into: &frameBuf)
                        }
                        CVPixelBufferUnlockBaseAddress(fa.pb, .readOnly)
                        CVPixelBufferUnlockBaseAddress(fbn, .readOnly)
                        }
                    } else {
                        copyFrameToBuf(fa.pb)
                    }
                    let startTick = Int64((f0 * 600000.0).rounded())
                    let tick = Int64((Double(nextOut) * 600000.0 / targetFPS).rounded())
                    try appendCurrentBuf(at: CMTime(value: startTick + tick, timescale: 600000))
                    nextOut += 1
                    return nextOut <= maxOutGuard
                }
                if !cont { break }
            }
            if dupSkipped > 0 { onLog("[补帧] 已智能跳过 \(dupSkipped) 次重复/近似帧光流计算") }
            lastDupFramesRemoved = dedupRemovedCount
            if dedupRemovedCount > 0 {
                let effFps = lastUniqueT > firstUniqueT && dedupAcceptedCount > 1 ? Double(dedupAcceptedCount - 1) / (lastUniqueT - firstUniqueT) : sourceFPS
                onLog("[内置抽帧] 已自动抽取并剔除重复帧 \(dedupRemovedCount) 张（保留 \(q.count) 个独立画面节点，原约 \(q.count + dedupRemovedCount) 帧），按原始时间轴直接衔接有效画面插值")
            } else {
                onLog("[内置抽帧] 已自动扫描全片，未发现明显重复帧，直接进入运动补偿插值")
            }
        }

        if reader.status == .failed {
            reader.cancelReading(); writer.cancelWriting()
            throw FrameInterpError.readerFailed(reader.error?.localizedDescription ?? "解码器异常退出")
        }
        if cancelled {
            reader.cancelReading(); writer.cancelWriting()
            throw FrameInterpError.cancelled
        }

        onStage("正在封装补帧成片与音轨…")
        onProgress(estFrames, max(1, estFrames), 0, 0)
        vInput.markAsFinished()
        if let aIn = aInput, let aTrack = audioTracks.first {
            onLog("[音频] 正在无损封装原音轨")
            let aReader = try AVAssetReader(asset: asset)
            let vTrackDurSec = vTrack.timeRange.duration.seconds
            let aEndSec = maxDuration > 0 ? maxDuration : (vTrackDurSec.isFinite && vTrackDurSec > 0 ? vTrackDurSec : 0)
            if aEndSec > 0 {
                aReader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: aEndSec, preferredTimescale: 600))
            }
            let aOut = AVAssetReaderTrackOutput(track: aTrack, outputSettings: nil)
            aReader.add(aOut)
            if aReader.startReading() {
                let audioLoopDeadline = Date().addingTimeInterval(25)
                while aReader.status == .reading && !cancelled {
                    if writer.status != .writing { break }
                    if Date() > audioLoopDeadline {
                        onLog("[音频] 音轨读取耗时过长，已停止继续读取音轨以优先保证成片完整输出")
                        break
                    }
                    let shouldBreak: Bool = autoreleasepool {
                        guard let s = aOut.copyNextSampleBuffer() else { return true }
                        if sessionStarted && CMSampleBufferGetPresentationTimeStamp(s) < sessionStartPTS { return false }
                        var awUs = 0
                        while !aIn.isReadyForMoreMediaData && writer.status == .writing && !cancelled {
                            usleep(2000)
                            awUs += 2000
                            if awUs > 15_000_000 { break }
                        }
                        if writer.status != .writing || cancelled { return true }
                        if !aIn.isReadyForMoreMediaData { return true }
                        var aOK = false
                        let aErr = ZHYRSRunGuarded("补帧音轨写入") { aOK = aIn.append(s) }
                        if aErr != nil || !aOK {
                            onLog("[音频] 部分音轨片段跳过，不影响视频画面")
                            return true
                        }
                        return false
                    }
                    if shouldBreak { break }
                }
            }
            aReader.cancelReading()
        }
        aInput?.markAsFinished()

        onLog("[收尾] 音轨封装结束，正在生成最终 MP4…")
        let finBox = InterpFinishOnceBox()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let tw = DispatchWorkItem {
                finBox.lock.lock()
                let once = !finBox.resumed
                finBox.resumed = true
                finBox.lock.unlock()
                guard once else { return }
                if writer.status == .writing { writer.cancelWriting() }
                cont.resume(throwing: FrameInterpError.writerFailed("补帧收尾封装超过 90 秒未完成，已自动中止"))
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
            throw FrameInterpError.writerFailed(writer.error?.localizedDescription ?? "编码未正常完成")
        }
        if FileManager.default.fileExists(atPath: output.path) {
            try? FileManager.default.removeItem(at: output)
        }
        onStage("正在无损合并原音轨…")
        try await ZHYRSFinalMux.mergeAudio(videoPart: partURL, sourceAsset: asset, output: output,
                                           audioEndLimit: effDur > 0 ? effDur : 0,
                                           audioStartSec: sessionStartPTS.seconds.isFinite ? max(0, sessionStartPTS.seconds) : 0)
        let outBytes = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int64) ?? 0
        var measuredFPS = 0.0
        if let outTrack = try? await AVURLAsset(url: output).loadTracks(withMediaType: .video).first,
           let nf = try? await outTrack.load(.nominalFrameRate), nf > 0 {
            measuredFPS = Double(nf)
        }
        if measuredFPS > 0 {
            onLog(String(format: "[验证] 成片轨道实测帧率 %.2f fps（源 %.2f fps），共写入 %d 帧", measuredFPS, sourceFPS, outIdx) + (lastDupFramesRemoved > 0 ? "，已抽除重复帧 \(lastDupFramesRemoved) 张" : ""))
            onOutputStats?(measuredFPS, outIdx)
        }
        onLog("[完成] 补帧完成，共输出 \(outIdx) 帧，文件大小 \(String(format: "%.1f", Double(outBytes) / 1048576.0)) MB")
    }

    private static func blendWarp(alpha: Double, b0: UnsafePointer<UInt8>, br0: Int, srcW: Int, srcH: Int,
                                  b1: UnsafePointer<UInt8>, br1: Int, flow: [Float]?, flowW: Int, flowH: Int,
                                  flowVecScale: Double, maxDisp: Double, motionScale: Double, into dst: inout [UInt8]) {
        dst.withUnsafeMutableBufferPointer { dstBuf in
            guard let dp = dstBuf.baseAddress else { return }
            let dpBits = UInt(bitPattern: dp), b0Bits = UInt(bitPattern: b0), b1Bits = UInt(bitPattern: b1)
            let fallbackFlow: [Float] = []
            (flow ?? fallbackFlow).withUnsafeBufferPointer { fbuf in
                let fpBits = flow != nil ? (fbuf.baseAddress.map { UInt(bitPattern: $0) } ?? 0) : 0
                let chunks = max(1, min(16, srcH / 16))
                DispatchQueue.concurrentPerform(iterations: chunks) { c in
                    let dp = UnsafeMutablePointer<UInt8>(bitPattern: dpBits)!
                    let b0p = UnsafePointer<UInt8>(bitPattern: b0Bits)!
                    let b1p = UnsafePointer<UInt8>(bitPattern: b1Bits)!
                    let y0 = c * srcH / chunks, y1 = (c + 1) * srcH / chunks
                    let invA = 1.0 - alpha
                    let sxRatio = flowW > 0 ? Double(flowW) / Double(srcW) : 0
                    let syRatio = flowH > 0 ? Double(flowH) / Double(srcH) : 0
                    for y in y0..<y1 {
                        let outRow = y * srcW * 4
                        let fyPos = Double(y)
                        for x in 0..<srcW {
                            var fx = 0.0, fy = 0.0
                            if fpBits != 0, flowW > 0 {
                                let gxF = Double(x) * sxRatio - 0.5
                                let gyF = fyPos * syRatio - 0.5
                                let ix0 = max(0, min(flowW - 1, Int(floor(gxF))))
                                let iy0 = max(0, min(flowH - 1, Int(floor(gyF))))
                                let ix1 = min(flowW - 1, ix0 + 1)
                                let iy1 = min(flowH - 1, iy0 + 1)
                                let wx = max(0.0, min(1.0, gxF - Double(ix0)))
                                let wy = max(0.0, min(1.0, gyF - Double(iy0)))
                                let fp = UnsafePointer<Float>(bitPattern: fpBits)!
                                let i00 = (iy0 * flowW + ix0) * 2, i10 = (iy0 * flowW + ix1) * 2
                                let i01 = (iy1 * flowW + ix0) * 2, i11 = (iy1 * flowW + ix1) * 2
                                let vxTop = Double(fp[i00]) * (1 - wx) + Double(fp[i10]) * wx
                                let vxBot = Double(fp[i01]) * (1 - wx) + Double(fp[i11]) * wx
                                let vyTop = Double(fp[i00 + 1]) * (1 - wx) + Double(fp[i10 + 1]) * wx
                                let vyBot = Double(fp[i01 + 1]) * (1 - wx) + Double(fp[i11 + 1]) * wx
                                let vxs = (vxTop * (1 - wy) + vxBot * wy) * motionScale * flowVecScale
                                let vys = (vyTop * (1 - wy) + vyBot * wy) * motionScale * flowVecScale
                                fx = max(-maxDisp, min(maxDisp, vxs))
                                fy = max(-maxDisp, min(maxDisp, vys))
                            }
                            let fx0 = min(Double(srcW - 1), max(0, Double(x) - alpha * fx))
                            let fy0 = min(Double(srcH - 1), max(0, fyPos - alpha * fy))
                            let fx1 = min(Double(srcW - 1), max(0, Double(x) + invA * fx))
                            let fy1 = min(Double(srcH - 1), max(0, fyPos + invA * fy))
                            let c0 = bilinear(b0p, br: br0, maxX: srcW - 1, maxY: srcH - 1, x: fx0, y: fy0)
                            let c1 = bilinear(b1p, br: br1, maxX: srcW - 1, maxY: srcH - 1, x: fx1, y: fy1)
                            let di = outRow + x * 4
                            dp[di]     = UInt8(max(0, min(255, (c0.0 * invA + c1.0 * alpha) + 0.5)))
                            dp[di + 1] = UInt8(max(0, min(255, (c0.1 * invA + c1.1 * alpha) + 0.5)))
                            dp[di + 2] = UInt8(max(0, min(255, (c0.2 * invA + c1.2 * alpha) + 0.5)))
                            dp[di + 3] = 255
                        }
                    }
                }
            }
        }
    }

    @inline(__always)
    private static func bilinear(_ src: UnsafePointer<UInt8>, br: Int, maxX: Int, maxY: Int, x: Double, y: Double) -> (Double, Double, Double) {
        let xi = Int(floor(x)), yi = Int(floor(y))
        let x0 = max(0, min(maxX, xi)), y0 = max(0, min(maxY, yi))
        let x1 = min(maxX, x0 + 1), y1 = min(maxY, y0 + 1)
        let wx = max(0.0, min(1.0, x - Double(xi))), wy = max(0.0, min(1.0, y - Double(yi)))
        let p00 = src + y0 * br + x0 * 4
        let p01 = src + y0 * br + x1 * 4
        let p10 = src + y1 * br + x0 * 4
        let p11 = src + y1 * br + x1 * 4
        let b = Double(p00[0]) * (1 - wx) + Double(p01[0]) * wx
        let g = Double(p00[1]) * (1 - wx) + Double(p01[1]) * wx
        let r = Double(p00[2]) * (1 - wx) + Double(p01[2]) * wx
        let bt = b * (1 - wy) + (Double(p10[0]) * (1 - wx) + Double(p11[0]) * wx) * wy
        let gt = g * (1 - wy) + (Double(p10[1]) * (1 - wx) + Double(p11[1]) * wx) * wy
        let rt = r * (1 - wy) + (Double(p10[2]) * (1 - wx) + Double(p11[2]) * wx) * wy
        return (bt, gt, rt)
    }
    private static func sampledThumb(from bgra: [UInt8], w: Int, h: Int, maxW: Int) -> UIImage? {
        let outW = min(maxW, w)
        let outH = max(2, Int(Double(h) * Double(outW) / Double(w)))
        var pix = [UInt8](repeating: 255, count: outW * outH * 4)
        bgra.withUnsafeBufferPointer { src in
            guard let s = src.baseAddress else { return }
            pix.withUnsafeMutableBufferPointer { dst in
                guard let d = dst.baseAddress else { return }
                let sxStep = Double(w) / Double(outW), syStep = Double(h) / Double(outH)
                for y in 0..<outH {
                    let sy = min(h - 1, Int(Double(y) * syStep))
                    for x in 0..<outW {
                        let sx = min(w - 1, Int(Double(x) * sxStep))
                        let si = sy * w * 4 + sx * 4, di = (y * outW + x) * 4
                        d[di] = s[si]; d[di + 1] = s[si + 1]; d[di + 2] = s[si + 2]; d[di + 3] = 255
                    }
                }
            }
        }
        let data = Data(pix)
        guard let prov = CGDataProvider(data: data as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let cg = CGImage(width: outW, height: outH, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: outW * 4,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: prov, decode: nil,
                               shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// 两阶段封装：第一阶段编码器只写视频轨，彻底避免音视频复用器因音轨未交错而反压死锁；
/// 视频完成后再用 Passthrough 原码无损合并原音轨（不重编码画面），音轨格式异常时保底保留纯画面成片。
enum ZHYRSFinalMux {
    static func mergeAudio(videoPart: URL, sourceAsset: AVURLAsset, output: URL,
                           audioEndLimit: Double, audioStartSec: Double = 0) async throws {
        let fm = FileManager.default
        let vidAsset = AVURLAsset(url: videoPart)
        let vidDurCM = (try? await vidAsset.load(.duration)) ?? CMTime.zero
        let vidDurSec = max(0.01, vidDurCM.seconds)
        guard let aTrack = try? await sourceAsset.loadTracks(withMediaType: .audio).first else {
            if fm.fileExists(atPath: output.path) { try? fm.removeItem(at: output) }
            try fm.moveItem(at: videoPart, to: output)
            return
        }
        let comp = AVMutableComposition()
        guard let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw FrameInterpError.writerFailed("无法创建合成视频轨")
        }
        guard let srcV = try? await vidAsset.loadTracks(withMediaType: .video).first else {
            throw FrameInterpError.writerFailed("临时纯视频文件缺少视频轨")
        }
        try cv.insertTimeRange(CMTimeRange(start: .zero, duration: vidDurCM), of: srcV, at: .zero)
        cv.preferredTransform = (try? await srcV.load(.preferredTransform)) ?? .identity
        let aDurSec = (try? await sourceAsset.load(.duration).seconds) ?? vidDurSec
        let aStart = max(0.0, min(audioStartSec, max(0.0, aDurSec - 0.05)))
        let capSec = audioEndLimit > 0 ? audioEndLimit : vidDurSec
        let aDur = max(0.01, min(min(vidDurSec, capSec), max(0.0, aDurSec - aStart)))
        if let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try? ca.insertTimeRange(CMTimeRange(start: CMTime(seconds: aStart, preferredTimescale: 600),
                                               duration: CMTime(seconds: aDur, preferredTimescale: 600)), of: aTrack, at: .zero)
        }
        if fm.fileExists(atPath: output.path) { try? fm.removeItem(at: output) }
        guard let session = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
            if fm.fileExists(atPath: output.path) { try? fm.removeItem(at: output) }
            try fm.moveItem(at: videoPart, to: output)
            return
        }
        session.outputURL = output
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        let onceLock = NSLock()
        var resumed = false
        let expStatus: AVAssetExportSession.Status = await withCheckedContinuation { cont in
            session.exportAsynchronously {
                onceLock.lock()
                let first = !resumed
                if first { resumed = true }
                onceLock.unlock()
                if first { cont.resume(returning: session.status) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
                onceLock.lock()
                let first = !resumed
                if first { resumed = true }
                onceLock.unlock()
                if first {
                    session.cancelExport()
                    cont.resume(returning: .failed)
                }
            }
        }
        if expStatus == .completed, fm.fileExists(atPath: output.path),
           ((try? fm.attributesOfItem(atPath: output.path)[.size] as? Int64) ?? 0) > 0 {
            // 只有确认音画合成后的成片已成功落盘，才删除临时纯视频文件
            try? fm.removeItem(at: videoPart)
            return
        }
        // Passthrough 对个别非标准音轨不兼容或超时：保留纯画面 MP4 落盘，避免整段计算白跑
        try? fm.removeItem(at: output)
        if fm.fileExists(atPath: videoPart.path) {
            try fm.moveItem(at: videoPart, to: output)
        } else if !fm.fileExists(atPath: output.path) {
            throw FrameInterpError.writerFailed("音轨合并未完成且临时纯视频文件缺失，已拒绝返回不存在的输出")
        }
    }
}


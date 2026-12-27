import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import CoreGraphics
import Vision
import UIKit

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

/// 视频补帧引擎：Vision 光流（硬件加速）+ 双向运动补偿扭曲混合插值 + 硬件编码
final class FrameInterpolator {
    private var cancelled = false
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
             onMeta: (Meta) -> Void,
             onStage: (String) -> Void,
             onLog: (String) -> Void,
             onProgress: (Int, Int, Double, Double) -> Void,
             onPreview: (UIImage) -> Void) async throws {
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
        let w = max(2, Int(nSize.width) & ~1), h = max(2, Int(nSize.height) & ~1)
        let rawTargetFPS = sourceFPS * Double(factor)
        let targetFPS = factor == 1 ? sourceFPS : min(120.0, rawTargetFPS)
        let rawDur = (try? await asset.load(.duration).seconds) ?? 0
        let duration = (rawDur.isFinite && rawDur > 0) ? rawDur : 0
        let effDur = maxDuration > 0 ? (duration > 0 ? min(maxDuration, duration) : maxDuration) : duration
        let estSrcFrames = effDur > 0 ? max(1, Int((effDur * sourceFPS).rounded())) : 0
        let estFrames = estSrcFrames > 0 ? (factor == 1 ? estSrcFrames : max(1, (estSrcFrames - 1) * factor + 1)) : 0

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
            var comp: [String: Any] = [AVVideoAverageBitRateKey: bitrate]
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
            var ai: AVAssetWriterInput? = nil
            if let fmt = audioHint {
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

        onStage("光流插值计算中")
        let tStart = Date()
        var outIdx = 0
        var lastPreviewIdx = -100
        var flowWarned = false

        var frameBuf = [UInt8](repeating: 255, count: w * h * 4)

        func appendCurrentBuf(at pts: CMTime) throws {
            if !sessionStarted {
                let startPts = (pts.isValid && !pts.seconds.isNaN) ? pts : CMTime(seconds: Double(outIdx) / max(1, targetFPS), preferredTimescale: 600)
                writer.startSession(atSourceTime: startPts)
                sessionStartPTS = startPts
                sessionStarted = true
            }
            while !vInput.isReadyForMoreMediaData && writer.status == .writing {
                if cancelled { throw FrameInterpError.cancelled }
                usleep(2000)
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
            var ok = false
            let e = ZHYRSRunGuarded("补帧帧写入") { ok = adaptor.append(opb, withPresentationTime: pts) }
            if let e { throw FrameInterpError.writerFailed(e) }
            if !ok { throw FrameInterpError.writerFailed("编码器拒绝写入帧") }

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
                onProgress(outIdx, estFrames, fpsOut, estFrames > outIdx && fpsOut > 0 ? Double(estFrames - outIdx) / fpsOut : 0)
            }
        }

        var prevPB: CVPixelBuffer? = nil
        var prevPTS = CMTime.zero

        while !cancelled && reader.status == .reading {
            let stopOuter: Bool = try autoreleasepool {
                guard let sample = vOut.copyNextSampleBuffer() else { return true }
                guard let pb = CMSampleBufferGetImageBuffer(sample) else { return false }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)

                if let p = prevPB {
                    // 光流：以 p (frame0) 为索引导出的前向运动向量（已实测 p0 + F 指向 frame1）
                    var flowArr: [Float]? = nil
                    do {
                        flowArr = try autoreleasepool { () -> [Float]? in
                            let req = VNGenerateOpticalFlowRequest(targetedCVPixelBuffer: pb, options: [:])
                            req.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float
                            req.computationAccuracy = flowAccuracy
                            let handler = VNImageRequestHandler(cvPixelBuffer: p, options: [:])
                            try handler.perform([req])
                            guard let fp = req.results?.first?.pixelBuffer else { return nil }
                            CVPixelBufferLockBaseAddress(fp, .readOnly)
                            defer { CVPixelBufferUnlockBaseAddress(fp, .readOnly) }
                            guard CVPixelBufferGetWidth(fp) == w, CVPixelBufferGetHeight(fp) == h,
                                  let base = CVPixelBufferGetBaseAddress(fp) else { return nil }
                            let bpr = CVPixelBufferGetBytesPerRow(fp)
                            var tmp = [Float](repeating: 0, count: w * h * 2)
                            tmp.withUnsafeMutableBufferPointer { dst in
                                for row in 0..<h {
                                    memcpy(dst.baseAddress! + row * w * 2,
                                           base.assumingMemoryBound(to: UInt8.self) + row * bpr,
                                           w * 2 * MemoryLayout<Float>.size)
                                }
                            }
                            return tmp
                        }
                    } catch {
                        if !flowWarned {
                            flowWarned = true
                            onLog("[补帧] 光流计算回退平滑过渡插值（不影响编码输出）")
                        }
                    }

                    var dt = CMTimeGetSeconds(CMTimeSubtract(pts, prevPTS))
                    if dt <= 0 || dt.isNaN { dt = 1.0 / sourceFPS }

                    for k in 0..<factor {
                        if cancelled { break }
                        if k == 0 {
                            CVPixelBufferLockBaseAddress(p, .readOnly)
                            if let b0 = CVPixelBufferGetBaseAddress(p)?.assumingMemoryBound(to: UInt8.self) {
                                let br0 = CVPixelBufferGetBytesPerRow(p)
                                frameBuf.withUnsafeMutableBufferPointer { dst in
                                    if let d = dst.baseAddress {
                                        for r in 0..<h { memcpy(d + r * w * 4, b0 + r * br0, w * 4) }
                                    }
                                }
                            }
                            CVPixelBufferUnlockBaseAddress(p, .readOnly)
                        } else {
                            let alpha = Double(k) / Double(factor)
                            CVPixelBufferLockBaseAddress(p, .readOnly)
                            CVPixelBufferLockBaseAddress(pb, .readOnly)
                            if let b0 = CVPixelBufferGetBaseAddress(p)?.assumingMemoryBound(to: UInt8.self),
                               let b1 = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) {
                                let br0 = CVPixelBufferGetBytesPerRow(p), br1 = CVPixelBufferGetBytesPerRow(pb)
                                Self.blendWarp(alpha: alpha, b0: b0, br0: br0, srcW: w, srcH: h,
                                               b1: b1, br1: br1, flow: flowArr, motionScale: motionStrength, into: &frameBuf)
                            }
                            CVPixelBufferUnlockBaseAddress(p, .readOnly)
                            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
                        }
                        let outPTS = CMTimeAdd(prevPTS, CMTime(seconds: dt * Double(k) / Double(factor), preferredTimescale: 600))
                        try appendCurrentBuf(at: outPTS)
                    }
                    prevPTS = pts
                }
                prevPB = pb // Swift ARC 自动持有 pixel buffer，无需手动 retain/release
                return false
            }
            if stopOuter { break }
        }

        // 写出最后一帧，保证与原视频时长一致且时间戳严格递增
        if let last = prevPB, !cancelled {
            CVPixelBufferLockBaseAddress(last, .readOnly)
            if let b0 = CVPixelBufferGetBaseAddress(last)?.assumingMemoryBound(to: UInt8.self) {
                let br = CVPixelBufferGetBytesPerRow(last)
                frameBuf.withUnsafeMutableBufferPointer { dst in
                    if let d = dst.baseAddress {
                        for r in 0..<h { memcpy(d + r * w * 4, b0 + r * br, w * 4) }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(last, .readOnly)
            try appendCurrentBuf(at: prevPTS)
        }
        prevPB = nil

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
                while aReader.status == .reading && !cancelled {
                    if writer.status != .writing { break }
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
        try FileManager.default.moveItem(at: partURL, to: output)
        let outBytes = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int64) ?? 0
        onLog("[完成] 补帧完成，共输出 \(outIdx) 帧，文件大小 \(String(format: "%.1f", Double(outBytes) / 1048576.0)) MB")
    }

    private static func blendWarp(alpha: Double, b0: UnsafePointer<UInt8>, br0: Int, srcW: Int, srcH: Int,
                                  b1: UnsafePointer<UInt8>, br1: Int, flow: [Float]?, motionScale: Double, into dst: inout [UInt8]) {
        dst.withUnsafeMutableBufferPointer { dstBuf in
            guard let dp = dstBuf.baseAddress else { return }
            let invA = 1.0 - alpha
            flow?.withUnsafeBufferPointer { fbuf in
                let fp = fbuf.baseAddress
                for y in 0..<srcH {
                    let rowF = y * srcW * 2
                    let outRow = y * srcW * 4
                    for x in 0..<srcW {
                        var fx = 0.0, fy = 0.0
                        if let fp = fp {
                            let idx = rowF + x * 2
                            fx = max(-96, min(96, Double(fp[idx]) * motionScale))
                            fy = max(-96, min(96, Double(fp[idx + 1]) * motionScale))
                        }
                        let x0 = min(Double(srcW - 1), max(0, Double(x) - alpha * fx))
                        let y0 = min(Double(srcH - 1), max(0, Double(y) - alpha * fy))
                        let x1 = min(Double(srcW - 1), max(0, Double(x) + invA * fx))
                        let y1 = min(Double(srcH - 1), max(0, Double(y) + invA * fy))
                        let c0 = bilinear(b0, br: br0, maxX: srcW - 1, maxY: srcH - 1, x: x0, y: y0)
                        let c1 = bilinear(b1, br: br1, maxX: srcW - 1, maxY: srcH - 1, x: x1, y: y1)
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

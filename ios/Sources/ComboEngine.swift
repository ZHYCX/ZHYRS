import Foundation
import CoreVideo
import UIKit

/// 一键补帧超分的前置 AI 超分变换器：
/// 在 FrameInterpolator 解码出每一帧源 BGRA 后，先经 SRTiler CoreML 模型超分到目标尺寸，
/// 输出独立的新 CVPixelBuffer 供后续 Vision 光流补帧队列使用。
/// - 每个源帧只推理一次；无中间 MP4、无二次有损编码；
/// - 输出尺寸只按用户设定计算（只提示不限制，绝不自动缩小）；
/// - 自带模型卡顿保护（SRTiler 内部内置超时与后端回退），外部取消立即中断瓦片循环。
final class ComboSRTransformer: ZHYRSFrameTransformer {
    let spec: SRModelSpec
    let targetShortEdge: Int
    let softening: Float
    let forceCPU: Bool
    let onLog: (String) -> Void
    /// 参数：(已超分源帧序号, 单帧内瓦片进度0~1, 当前帧超分后缩略图)
    let onFrameUpscaled: (Int, Double, UIImage?) -> Void

    private var tiler: SRTiler? = nil
    private var inW = 0, inH = 0, outW = 0, outH = 0
    private var srcFrameCount = 0
    private var cancelled = false
    private let cancelLock = NSLock()

    var isCancelled: Bool {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return cancelled
    }

    func cancel() {
        cancelLock.lock(); cancelled = true; cancelLock.unlock()
    }

    init(spec: SRModelSpec, targetShortEdge: Int, softening: Float, forceCPU: Bool,
         onLog: @escaping (String) -> Void,
         onFrameUpscaled: @escaping (Int, Double, UIImage?) -> Void) {
        self.spec = spec
        self.targetShortEdge = targetShortEdge
        self.softening = softening
        self.forceCPU = forceCPU
        self.onLog = onLog
        self.onFrameUpscaled = onFrameUpscaled
    }

    func prepare(srcW: Int, srcH: Int) throws -> (outW: Int, outH: Int) {
        let scale = max(1, spec.scale)
        let w = max(2, srcW), h = max(2, srcH)
        let dims = Self.computeDims(w: w, h: h, scale: scale, targetShortEdge: targetShortEdge)
        inW = dims.inW; inH = dims.inH; outW = dims.outW; outH = dims.outH
        if outW * outH > 8_800_000 {
            onLog(String(format: "[提示] 目标输出分辨率较大（%d×%d），处理耗时与内存占用会增加，按你的设定继续执行", outW, outH))
        }
        guard let modelURL = spec.modelURL else {
            throw VideoSRError.modelMissing(spec.customFileName ?? spec.resource)
        }
        onLog("[补帧超分] 原始 \(w)×\(h) → 模型输入 \(inW)×\(inH) → AI 超分 \(outW)×\(outH)，随后光流补帧")
        let t = try SRTiler(modelURL: modelURL, scale: scale, width: inW, height: inH,
                            targetW: outW, targetH: outH, tile: spec.tileSize,
                            preferGPU: spec.preferGPU, forceCPU: forceCPU)
        self.tiler = t
        onLog("[模型就绪] \(spec.title)（每帧 \(t.tileCount) 个 \(t.tileSizeForLog)×\(t.tileSizeForLog) 瓦片）")
        return (outW, outH)
    }

    func transform(pb: CVPixelBuffer) throws -> CVPixelBuffer? {
        guard let tiler = tiler, !isCancelled else { return nil }
        let pw = CVPixelBufferGetWidth(pb), ph = CVPixelBufferGetHeight(pb)
        guard pw > 1, ph > 1 else { return nil }

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(pb)

        let srBytes: [UInt8]
        var inBuf = [UInt8](repeating: 0, count: (inW != pw || inH != ph) ? inW * inH * 4 : 0)
        if inW != pw || inH != ph {
            VideoEngine.downscaleBGRA(src: base, srcW: pw, srcH: ph, srcBpr: bpr, dst: &inBuf, dstW: inW, dstH: inH)
            srBytes = try inBuf.withUnsafeBufferPointer { ib in
                guard let ip = ib.baseAddress else { throw VideoSRError.writerFailed("推理缓冲为空") }
                return try tiler.upscale(bgra: ip, bytesPerRow: inW * 4, softening: softening,
                                         isCancelled: { [weak self] in self?.isCancelled ?? true },
                                         onLog: { [weak self] l in self?.onLog(l) },
                                         onProgress: nil)
            }
        } else {
            srBytes = try tiler.upscale(bgra: base, bytesPerRow: bpr, softening: softening,
                                        isCancelled: { [weak self] in self?.isCancelled ?? true },
                                        onLog: { [weak self] l in self?.onLog(l) },
                                        onProgress: nil)
        }
        if isCancelled { return nil }

        // 关键：每次新建独立 CVPixelBuffer，避免光流队列中相邻两帧引用同一块像素内存
        var outPB: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, outW, outH, kCVPixelFormatType_32BGRA,
                                  attrs as CFDictionary, &outPB) == kCVReturnSuccess, let dstPB = outPB else {
            throw FrameInterpError.writerFailed("超分帧像素缓冲分配失败")
        }
        CVPixelBufferLockBaseAddress(dstPB, [])
        defer { CVPixelBufferUnlockBaseAddress(dstPB, []) }
        guard let dBase = CVPixelBufferGetBaseAddress(dstPB) else {
            throw FrameInterpError.writerFailed("超分帧像素缓冲地址为空")
        }
        let dstBpr = CVPixelBufferGetBytesPerRow(dstPB)
        srBytes.withUnsafeBytes { raw in
            guard let sPtr = raw.baseAddress else { return }
            for y in 0..<outH {
                memcpy(dBase.advanced(by: y * dstBpr), sPtr.advanced(by: y * outW * 4), outW * 4)
            }
        }

        srcFrameCount += 1
        var thumb: UIImage? = nil
        if srcFrameCount == 1 || srcFrameCount % 2 == 0 {
            // 生成轻量缩略图用于实时预览对比
            let thumbMax = 640
            if let cg = Self.makeImage(from: dBase, width: outW, height: outH, bytesPerRow: dstBpr)?.cgImage {
                thumb = Self.resizedThumb(cg, maxSide: thumbMax)
            }
        }
        let cur = srcFrameCount
        DispatchQueue.main.async { [weak self] in self?.onFrameUpscaled(cur, 1.0, thumb) }
        return dstPB
    }

    private static func makeImage(from ptr: UnsafeMutableRawPointer, width: Int, height: Int, bytesPerRow: Int) -> UIImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let ctx = CGContext(data: ptr, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: info.rawValue),
              let cg = ctx.makeImage() else { return nil }
        return UIImage(cgImage: cg)
    }

    private static func resizedThumb(_ cg: CGImage, maxSide: Int) -> UIImage {
        let w = cg.width, h = cg.height
        let m = min(w, h)
        guard m > maxSide else { return UIImage(cgImage: cg) }
        let s = CGFloat(maxSide) / CGFloat(m)
        let size = CGSize(width: CGFloat(w) * s, height: CGFloat(h) * s)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            UIImage(cgImage: cg).draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// 原生尺度映射：模型输入短边 = 目标短边 / 模型倍率，不超原片；输出短边严格等于用户目标短边（无任何上限自动缩小）。
    static func computeDims(w: Int, h: Int, scale: Int, targetShortEdge: Int) -> (inW: Int, inH: Int, outW: Int, outH: Int) {
        let scale = max(1, scale)
        if targetShortEdge > 0 {
            let targetSE = max(2, targetShortEdge) & ~1
            var ow: Int, oh: Int
            if w >= h {
                oh = targetSE
                ow = max(2, Int((Double(w) * Double(oh) / Double(h)).rounded())) & ~1
            } else {
                ow = targetSE
                oh = max(2, Int((Double(h) * Double(ow) / Double(w)).rounded())) & ~1
            }
            let idealInSE = max(8, Int((Double(targetSE) / Double(scale)).rounded()))
            let inSE = min(min(w, h), idealInSE)
            let fi = Double(inSE) / Double(min(w, h))
            let iw = max(8, Int((Double(w) * fi).rounded())) & ~1
            let ih = max(8, Int((Double(h) * fi).rounded())) & ~1
            return (iw, ih, max(2, ow), max(2, oh))
        } else {
            return (w & ~1, h & ~1, max(2, (w * scale) & ~1), max(2, (h * scale) & ~1))
        }
    }
}

import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import UIKit

enum ImageUpscaleError: LocalizedError {
    case notImage
    case loadFailed
    case encodeFailed
    var errorDescription: String? {
        switch self {
        case .notImage: return "图片超分仅支持图片文件（JPG/PNG/HEIC/WebP 等），不支持视频。处理视频请前往「超分辨率」或「补帧」。"
        case .loadFailed: return "无法解码这张图片，文件可能已损坏或格式不受支持"
        case .encodeFailed: return "无损 PNG 图片保存失败"
        }
    }
}

final class ImageUpscaler {
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "webp", "tif", "tiff", "bmp"]

    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "webm", "3gp", "mts", "m2ts"]

    /// 严格校验并加载图片（禁止视频；通过 ImageIO 内容类型识别，兼容相册导出后的临时扩展名）
    static func loadImage(from url: URL, maxPixel: Int = 2048) throws -> (cg: CGImage, origSize: CGSize) {
        let ext = url.pathExtension.lowercased()
        if videoExtensions.contains(ext) {
            throw ImageUpscaleError.notImage
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let uti = CGImageSourceGetType(src),
              let type = UTType(uti as String), type.conforms(to: .image),
              !type.conforms(to: .movie), !type.conforms(to: .video) else {
            throw ImageUpscaleError.notImage
        }
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            throw ImageUpscaleError.loadFailed
        }
        let pw = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let ph = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let maxDim = max(pw, ph)
        let cap = max(128, maxPixel)
        let thumbMax: Int = maxDim > cap ? cap : (maxDim > 0 ? maxDim : cap)
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbMax,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw ImageUpscaleError.loadFailed
        }
        return (cg, CGSize(width: cg.width, height: cg.height))
    }

    struct Result {
        let outputURL: URL
        let outW: Int, outH: Int
        let origPreview: UIImage
        let srPreview: UIImage
    }

    func upscale(imageURL: URL, spec: SRModelSpec, mult: Double, forceCPU: Bool,
                 softening: Float = 0,
                 cancelToken: CancelToken? = nil, onProgress: ((Double) -> Void)? = nil) async throws -> Result {
        try Task.checkCancellation()
        if cancelToken?.isCancelled == true { throw CancellationError() }
        let origSz = Self.originalOrientedSize(of: imageURL)
        let origW = max(2, Int(origSz.width)), origH = max(2, Int(origSz.height))
        let outScale = max(0.05, mult)
        // 严格按原图真实像素 × 倍率计算输出尺寸（不自动缩小用户设定，超大尺寸仅记录提示）
        let outW = max(2, Int((Double(origW) * outScale).rounded()) & ~1)
        let outH = max(2, Int((Double(origH) * outScale).rounded()) & ~1)
        if Double(outW) * Double(outH) > 16_000_000 {
            print("[ZHYRS 提示] 图片超分输出约 \(Double(outW * outH) / 1e6)MP，尺寸较大，按用户原设定输出")
        }
        // 模型输入按「目标长边 / 模型原生倍率」解码，既保留真实细节又控制推理内存
        let modelNeed = max(Double(outW) / Double(max(1, spec.scale)), Double(outH) / Double(max(1, spec.scale)))
        let decodeCap = max(256, Int(min(Double(max(origW, origH)), modelNeed)))
        let loaded = try Self.loadImage(from: imageURL, maxPixel: decodeCap)
        onProgress?(0.04)
        let cg = loaded.cg
        let w = cg.width, h = cg.height

        // 原图绘制为 BGRA 缓冲
        var bgra = [UInt8](repeating: 0, count: w * h * 4)
        bgra.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }

        let outURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ImageUpscale", isDirectory: true)
            .appendingPathComponent("img_lossless_\(Int(outScale.rounded()))x_\(UUID().uuidString.prefix(6)).png")
        try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let scaleInt = max(2, Int((outScale).rounded()))
        guard let mURL = spec.modelURL else { throw ImageUpscaleError.loadFailed }
        let tiler = try SRTiler(modelURL: mURL, scale: scaleInt, width: w, height: h,
                                targetW: outW, targetH: outH, tile: spec.tileSize,
                                preferGPU: spec.preferGPU, forceCPU: forceCPU)
        let srBGRA = try bgra.withUnsafeBufferPointer { srcBuf -> [UInt8] in
            guard let base = srcBuf.baseAddress else { return [] }
            return try tiler.upscale(
                bgra: base, bytesPerRow: w * 4, softening: softening,
                isCancelled: { [weak cancelToken] in cancelToken?.isCancelled ?? false },
                onProgress: { ratio in
                    onProgress?(0.05 + ratio * 0.88)
                }
            )
        }
        if cancelToken?.isCancelled == true || Task.isCancelled { throw CancellationError() }
        guard srBGRA.count == outW * outH * 4 else { throw ImageUpscaleError.loadFailed }

        // 无损 PNG 直接流式写盘
        onProgress?(0.95)
        let data = Data(srBGRA)
        guard let provider = CGDataProvider(data: data as CFData) else { throw ImageUpscaleError.encodeFailed }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let srCG = CGImage(width: outW, height: outH, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: outW * 4,
                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider, decode: nil,
                                 shouldInterpolate: true, intent: .defaultIntent) else { throw ImageUpscaleError.encodeFailed }

        guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ImageUpscaleError.encodeFailed
        }
        CGImageDestinationAddImage(dest, srCG, nil)
        guard CGImageDestinationFinalize(dest) else { throw ImageUpscaleError.encodeFailed }
        if cancelToken?.isCancelled == true { try? FileManager.default.removeItem(at: outURL); throw CancellationError() }
        onProgress?(1.0)

        // 界面预览缩略图（避免大图常驻 UI 内存）
        let origThumb = Self.downsampleCG(cg, maxW: 900)
        let srThumb = Self.downsampleCG(srCG, maxW: 900)
        return Result(outputURL: outURL, outW: outW, outH: outH,
                      origPreview: UIImage(cgImage: origThumb ?? cg),
                      srPreview: UIImage(cgImage: srThumb ?? srCG))
    }

    /// 读取 EXIF 方向矫正后的真实原图像素尺寸（只读元数据，不解码位图）
    static func originalOrientedSize(of url: URL) -> CGSize {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let pw = props[kCGImagePropertyPixelWidth] as? Double,
              let ph = props[kCGImagePropertyPixelHeight] as? Double, pw > 0, ph > 0 else {
            return CGSize(width: 1080, height: 1920)
        }
        let orient = props[kCGImagePropertyOrientation] as? Int ?? 1
        if orient >= 5 && orient <= 8 { return CGSize(width: ph, height: pw) }
        return CGSize(width: pw, height: ph)
    }

    private static func downsampleCG(_ img: CGImage, maxW: Int) -> CGImage? {
        let w = img.width, h = img.height
        if w <= maxW { return img }
        let tw = maxW, th = max(2, Int(Double(h) * Double(tw) / Double(w)))
        guard let ctx = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: tw * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: tw, height: th))
        return ctx.makeImage()
    }
}

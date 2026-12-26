import Foundation
import CoreML

/// 单个超分模型的描述（与 Mac 端 CoreML 模型完全同款）
struct SRModelSpec: Identifiable, Hashable {
    let id: String
    let title: String
    let badge: String
    let detail: String
    let scale: Int
    let resource: String     // 编译后的 .mlmodelc 资源名（不含扩展名）
    let weightMB: String

    static let all: [SRModelSpec] = [
        SRModelSpec(
            id: "general-4x",
            title: "通用高画质增强",
            badge: "推荐 · 最快",
            detail: "RealESR-general-x4v3 · 4 倍放大 · 专为真实画面降噪锐化训练，速度最快",
            scale: 4,
            resource: "realesr-general-x4v3_256",
            weightMB: "4.9 MB"
        ),
        SRModelSpec(
            id: "x2plus-2x",
            title: "官方完整版 x2plus",
            badge: "2 倍 · 画质优",
            detail: "RealESRGAN_x2plus · 完整 23 层残差网络 · 2 倍放大，细节自然、速度均衡",
            scale: 2,
            resource: "RealESRGAN_x2plus_256",
            weightMB: "67 MB"
        ),
        SRModelSpec(
            id: "x4plus-4x",
            title: "官方极致画质 x4plus",
            badge: "4 倍 · 最慢",
            detail: "RealESRGAN_x4plus · 完整 23 层残差网络 · 4 倍放大，细节最强但耗时最长",
            scale: 4,
            resource: "RealESRGAN_x4plus_256",
            weightMB: "67 MB"
        ),
    ]
}

enum VideoSRError: LocalizedError {
    case modelMissing(String)
    case noVideoTrack
    case outputTooLarge(Int, Int)
    case writerFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .modelMissing(let name):
            return "找不到内置模型：\(name)"
        case .noVideoTrack:
            return "这个文件里没有找到视频轨道"
        case .outputTooLarge(let w, let h):
            return "输出分辨率 \(w)×\(h) 过大（超过 1200 万像素），请改用 2 倍模型或先裁剪视频"
        case .writerFailed(let msg):
            return "视频编码失败：\(msg)"
        case .cancelled:
            return "任务已停止"
        }
    }
}

/// 固定输入特征提供者，复用同一块 MLMultiArray，避免每块瓦片重复分配内存
private final class SRInputProvider: MLFeatureProvider {
    let arr: MLMultiArray
    let name: String
    init(name: String, arr: MLMultiArray) {
        self.name = name
        self.arr = arr
    }
    var featureNames: Set<String> { [name] }
    func featureValue(for featureName: String) -> MLFeatureValue? {
        guard featureName == name else { return nil }
        return MLFeatureValue(multiArray: arr)
    }
}

/// 将任意尺寸帧切分为 256×256 瓦片送 CoreML（ANE / GPU）推理，再带羽化权重无缝拼贴
final class SRTiler {
    private let model: MLModel
    private let inputName: String
    private let outputName: String
    private let provider: SRInputProvider
    private let inputArr: MLMultiArray

    let scale: Int
    let width: Int
    let height: Int
    let outWidth: Int
    let outHeight: Int
    let tileCount: Int

    private let tile: Int
    private let pW: Int
    private let pH: Int
    private let oh: Int
    private let ow: Int
    private let coords: [(Int, Int)]
    private let win: [Float]
    private var padded: [Float]
    private var acc: [Float]
    private var wsum: [Float]
    private var outBGRA: [UInt8]

    init(modelURL: URL, scale: Int, width: Int, height: Int, tile: Int = 256, stride: Int = 224) throws {
        let cfg = MLModelConfiguration()
        #if targetEnvironment(simulator)
        // iOS 模拟器没有 ANE / Metal 后端，走 CPU；真机自动使用神经网络引擎
        cfg.computeUnits = .cpuOnly
        #else
        cfg.computeUnits = .all
        #endif
        let m = try MLModel(contentsOf: modelURL, configuration: cfg)
        self.model = m
        let desc = m.modelDescription
        self.inputName = desc.inputDescriptionsByName.keys.sorted().first ?? "input"
        self.outputName = desc.outputDescriptionsByName.keys.sorted().first ?? "output"

        self.scale = scale
        self.width = width
        self.height = height
        self.outWidth = width * scale
        self.outHeight = height * scale
        self.tile = tile
        self.pW = max(width, tile)
        self.pH = max(height, tile)

        if self.outWidth * self.outHeight > 12_000_000 {
            throw VideoSRError.outputTooLarge(self.outWidth, self.outHeight)
        }

        func positions(_ length: Int) -> [Int] {
            if length <= tile { return [0] }
            var xs = Array(Swift.stride(from: 0, through: length - tile, by: stride))
            if xs.last != length - tile { xs.append(length - tile) }
            return xs
        }
        let xs = positions(width)
        let ys = positions(height)
        var c: [(Int, Int)] = []
        for y in ys { for x in xs { c.append((x, y)) } }
        self.coords = c
        self.tileCount = c.count

        let o = tile * scale
        self.oh = o
        self.ow = o
        let ov = max(1, (tile - stride) * scale)
        var wx = [Float](repeating: 1.0, count: o)
        if ov > 1 {
            for i in 0..<ov {
                let t = Float(i) / Float(ov - 1)
                let v = 0.05 + (1.0 - 0.05) * t
                wx[i] = v
                wx[o - ov + i] = 1.0 - (v - 0.05)
            }
        }
        var w = [Float](repeating: 1.0, count: o * o)
        for r in 0..<o {
            for col in 0..<o {
                w[r * o + col] = wx[col] * wx[r]
            }
        }
        self.win = w

        self.padded = [Float](repeating: 0, count: 3 * self.pW * self.pH)
        self.acc = [Float](repeating: 0, count: self.outWidth * self.outHeight * 3)
        self.wsum = [Float](repeating: 0, count: self.outWidth * self.outHeight)
        self.outBGRA = [UInt8](repeating: 255, count: self.outWidth * self.outHeight * 4)

        let arr = try MLMultiArray(shape: [1, 3, NSNumber(value: tile), NSNumber(value: tile)], dataType: .float32)
        self.inputArr = arr
        self.provider = SRInputProvider(name: self.inputName, arr: arr)
    }

    @inline(__always)
    private func reflectIndex(_ i: Int, _ n: Int) -> Int {
        if n <= 1 { return 0 }
        let period = 2 * (n - 1)
        var x = i % period
        if x < 0 { x += period }
        return x < n ? x : period - x
    }

    /// 输入一帧 BGRA 像素缓冲，返回超分后的 BGRA 字节（outWidth × outHeight × 4）
    func upscale(bgra: UnsafePointer<UInt8>, bytesPerRow: Int) -> [UInt8] {
        let w = width, h = height, s = scale, T = tile, pW = pW, pH = pH
        let planeP = pW * pH

        // 1) BGRA -> 归一化 RGB 平面（必要时按 tile 尺寸反射填充）
        padded.withUnsafeMutableBufferPointer { p in
            let base = p.baseAddress!
            for y in 0..<pH {
                let sy = y < h ? y : reflectIndex(y, h)
                let srcRow = bgra + sy * bytesPerRow
                let dstRow = y * pW
                for x in 0..<pW {
                    let sx = x < w ? x : reflectIndex(x, w)
                    let px = srcRow + sx * 4
                    let di = dstRow + x
                    base[di] = Float(px[2]) * (1.0 / 255.0)
                    base[planeP + di] = Float(px[1]) * (1.0 / 255.0)
                    base[2 * planeP + di] = Float(px[0]) * (1.0 / 255.0)
                }
            }
        }

        // 2) 清零累加缓冲
        let outPixels = outWidth * outHeight
        acc.withUnsafeMutableBufferPointer { $0.baseAddress!.update(repeating: 0, count: outPixels * 3) }
        wsum.withUnsafeMutableBufferPointer { $0.baseAddress!.update(repeating: 0, count: outPixels) }

        // 3) 逐瓦片推理并羽化累加
        let inPtr = inputArr.dataPointer.bindMemory(to: Float32.self, capacity: 3 * T * T)
        let planeT = T * T
        padded.withUnsafeBufferPointer { pBuf in
            let pBase = pBuf.baseAddress!
            win.withUnsafeBufferPointer { wPtr in
                acc.withUnsafeMutableBufferPointer { accBuf in
                    wsum.withUnsafeMutableBufferPointer { wsumBuf in
                        let accBase = accBuf.baseAddress!
                        let wsumBase = wsumBuf.baseAddress!
                        for (x0, y0) in coords {
                            // 拷贝瓦片到模型输入
                            for ch in 0..<3 {
                                let srcPlane = pBase + ch * planeP
                                let dstPlane = inPtr + ch * planeT
                                for r in 0..<T {
                                    memcpy(dstPlane + r * T, srcPlane + (y0 + r) * pW + x0, T * MemoryLayout<Float>.size)
                                }
                            }
                            // CoreML 推理
                            guard let out = try? model.prediction(from: provider),
                                  let outArr = out.featureValue(for: outputName)?.multiArrayValue else {
                                continue
                            }
                            let outPtr = outArr.dataPointer.bindMemory(to: Float32.self, capacity: 3 * oh * ow)
                            let outPlane = oh * ow
                            let yy0 = y0 * s
                            let xx0 = x0 * s
                            // 瓦片输出可能超出真实画面（输入小于 tile 时做了反射填充），裁剪到有效区域
                            let rMax = min(oh, outHeight - yy0)
                            let cMax = min(ow, outWidth - xx0)
                            for r in 0..<rMax {
                                let yy = yy0 + r
                                let accRow = (yy * outWidth + xx0) * 3
                                let wRow = yy * outWidth + xx0
                                let winRow = r * ow
                                let outRow = r * ow
                                for col in 0..<cMax {
                                    let wt = wPtr[winRow + col]
                                    let oi = outRow + col
                                    let ai = accRow + col * 3
                                    accBase[ai] += outPtr[oi] * wt
                                    accBase[ai + 1] += outPtr[outPlane + oi] * wt
                                    accBase[ai + 2] += outPtr[2 * outPlane + oi] * wt
                                    wsumBase[wRow + col] += wt
                                }
                            }
                        }
                    }
                }
            }
        }

        // 4) 归一化并转成 BGRA 输出
        acc.withUnsafeBufferPointer { accBuf in
            wsum.withUnsafeBufferPointer { wsumBuf in
                outBGRA.withUnsafeMutableBufferPointer { outBuf in
                    let a = accBuf.baseAddress!
                    let ws = wsumBuf.baseAddress!
                    let o = outBuf.baseAddress!
                    for i in 0..<outPixels {
                        let inv = 1.0 / max(ws[i], 1e-6)
                        var r = a[i * 3] * inv
                        var g = a[i * 3 + 1] * inv
                        var b = a[i * 3 + 2] * inv
                        if r < 0 { r = 0 } else if r > 1 { r = 1 }
                        if g < 0 { g = 0 } else if g > 1 { g = 1 }
                        if b < 0 { b = 0 } else if b > 1 { b = 1 }
                        let oi = i * 4
                        o[oi] = UInt8(b * 255.0 + 0.5)
                        o[oi + 1] = UInt8(g * 255.0 + 0.5)
                        o[oi + 2] = UInt8(r * 255.0 + 0.5)
                        o[oi + 3] = 255
                    }
                }
            }
        }
        return outBGRA
    }
}

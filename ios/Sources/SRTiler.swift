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
            title: "通用高清（推荐）",
            badge: "推荐",
            detail: "适合真人、风景和日常视频，细节清晰、速度最快",
            scale: 4,
            resource: "realesr-general-x4v3_256",
            weightMB: "4.9 MB"
        ),
        SRModelSpec(
            id: "x2plus-2x",
            title: "高画质均衡",
            badge: "均衡",
            detail: "完整 23 层残差网络，细节自然，适合中长视频",
            scale: 2,
            resource: "RealESRGAN_x2plus_256",
            weightMB: "67 MB"
        ),
        SRModelSpec(
            id: "x4plus-4x",
            title: "极致精修",
            badge: "最慢",
            detail: "官方最高画质模型，细节最强但速度慢，适合短片精修",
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
            return "输出分辨率 \(w)×\(h) 过大（超过 3600 万像素），请改用 2 倍模型或先裁剪视频"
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

/// 将任意尺寸帧切分为 256×256 瓦片送 CoreML 推理，羽化后直接拼贴到用户指定的目标分辨率
final class SRTiler {
    private struct TilePlan {
        let x0: Int, y0: Int          // 输入坐标
        let tx0: Int, ty0: Int        // 目标输出坐标
        let tw: Int, th: Int          // 目标区域宽高
        let win: [Float]              // tw * th 权重
    }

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
    private let plans: [TilePlan]
    private var padded: [Float]
    private var acc: [Float]
    private var wsum: [Float]
    private var outBGRA: [UInt8]

    init(modelURL: URL, scale: Int, width: Int, height: Int, targetW: Int, targetH: Int, tile: Int = 256, stride: Int = 224) throws {
        let cfg = MLModelConfiguration()
        #if targetEnvironment(simulator)
        cfg.computeUnits = .cpuOnly   // 模拟器没有 ANE，走 CPU
        #else
        cfg.computeUnits = .all       // 真机使用苹果神经网络引擎
        #endif
        let m = try MLModel(contentsOf: modelURL, configuration: cfg)
        self.model = m
        let desc = m.modelDescription
        self.inputName = desc.inputDescriptionsByName.keys.sorted().first ?? "input"
        self.outputName = desc.outputDescriptionsByName.keys.sorted().first ?? "output"

        self.scale = scale
        self.width = width
        self.height = height
        self.outWidth = targetW
        self.outHeight = targetH
        self.tile = tile
        self.pW = max(width, tile)
        self.pH = max(height, tile)

        if targetW * targetH > 36_000_000 {
            throw VideoSRError.outputTooLarge(targetW, targetH)
        }

        func positions(_ length: Int) -> [Int] {
            if length <= tile { return [0] }
            var xs = Array(Swift.stride(from: 0, through: length - tile, by: stride))
            if xs.last != length - tile { xs.append(length - tile) }
            return xs
        }
        let xs = positions(width)
        let ys = positions(height)
        var list: [TilePlan] = []
        for y0 in ys {
            for x0 in xs {
                let tx0 = min(targetW - 1, Int((Double(x0) * Double(targetW) / Double(width)).rounded()))
                let ty0 = min(targetH - 1, Int((Double(y0) * Double(targetH) / Double(height)).rounded()))
                let tx1 = max(tx0 + 1, min(targetW, Int((Double(x0 + tile) * Double(targetW) / Double(width)).rounded())))
                let ty1 = max(ty0 + 1, min(targetH, Int((Double(y0 + tile) * Double(targetH) / Double(height)).rounded())))
                let tw = tx1 - tx0, th = ty1 - ty0
                // 边缘羽化：边界处渐变，消除接缝
                let ramp = max(1, Int(Double(min(tw, th)) * 0.14))
                var wx = [Float](repeating: 1.0, count: tw)
                for i in 0..<min(ramp, tw) {
                    let t = Float(i + 1) / Float(ramp + 1)
                    let v = 0.2 + 0.8 * t
                    wx[i] = min(wx[i], v)
                    wx[tw - 1 - i] = min(wx[tw - 1 - i], v)
                }
                var wy = [Float](repeating: 1.0, count: th)
                for i in 0..<min(ramp, th) {
                    let t = Float(i + 1) / Float(ramp + 1)
                    let v = 0.2 + 0.8 * t
                    wy[i] = min(wy[i], v)
                    wy[th - 1 - i] = min(wy[th - 1 - i], v)
                }
                var win = [Float](repeating: 1, count: tw * th)
                for r in 0..<th { for c in 0..<tw { win[r * tw + c] = wx[c] * wy[r] } }
                list.append(TilePlan(x0: x0, y0: y0, tx0: tx0, ty0: ty0, tw: tw, th: th, win: win))
            }
        }
        self.plans = list
        self.tileCount = list.count

        self.padded = [Float](repeating: 0, count: 3 * self.pW * self.pH)
        self.acc = [Float](repeating: 0, count: targetW * targetH * 3)
        self.wsum = [Float](repeating: 0, count: targetW * targetH)
        self.outBGRA = [UInt8](repeating: 255, count: targetW * targetH * 4)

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

    /// 双线性从模型输出平面取一个像素
    @inline(__always)
    private func sample(_ src: UnsafePointer<Float32>, plane: Int, w: Int, h: Int, fx: Float, fy: Float, _ ch: Int) -> Float {
        let x0 = max(0, min(w - 1, Int(floor(fx))))
        let y0 = max(0, min(h - 1, Int(floor(fy))))
        let x1 = min(w - 1, x0 + 1)
        let y1 = min(h - 1, y0 + 1)
        let wx = max(0, min(1, fx - Float(floor(fx))))
        let wy = max(0, min(1, fy - Float(floor(fy))))
        let o = ch * plane
        let top = src[o + y0 * w + x0] * (1 - wx) + src[o + y0 * w + x1] * wx
        let bot = src[o + y1 * w + x0] * (1 - wx) + src[o + y1 * w + x1] * wx
        return top * (1 - wy) + bot * wy
    }

    func upscale(bgra: UnsafePointer<UInt8>, bytesPerRow: Int) -> [UInt8] {
        let w = width, h = height, T = tile, pW = pW, pH = pH
        let planeP = pW * pH

        // 1) BGRA -> RGB 平面（必要时反射填充到至少 256×256）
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

        let outPixels = outWidth * outHeight
        acc.withUnsafeMutableBufferPointer { $0.baseAddress!.update(repeating: 0, count: outPixels * 3) }
        wsum.withUnsafeMutableBufferPointer { $0.baseAddress!.update(repeating: 0, count: outPixels) }

        let inPtr = inputArr.dataPointer.bindMemory(to: Float32.self, capacity: 3 * T * T)
        let planeT = T * T

        padded.withUnsafeBufferPointer { pBuf in
            let pBase = pBuf.baseAddress!
            acc.withUnsafeMutableBufferPointer { accBuf in
                wsum.withUnsafeMutableBufferPointer { wsumBuf in
                    let accBase = accBuf.baseAddress!
                    let wsumBase = wsumBuf.baseAddress!
                    for plan in plans {
                        for ch in 0..<3 {
                            let srcPlane = pBase + ch * planeP
                            let dstPlane = inPtr + ch * planeT
                            for r in 0..<T {
                                memcpy(dstPlane + r * T, srcPlane + (plan.y0 + r) * pW + plan.x0, T * MemoryLayout<Float>.size)
                            }
                        }
                        guard let out = try? model.prediction(from: provider),
                              let outArr = out.featureValue(for: outputName)?.multiArrayValue else { continue }
                        let totalElems = outArr.count
                        let outSide = Int((Double(totalElems / 3)).squareRoot())
                        let realPlane = outSide * outSide
                        let outPtr = outArr.dataPointer.bindMemory(to: Float32.self, capacity: totalElems)
                        let sxStep = Float(outSide) / Float(plan.tw)
                        let syStep = Float(outSide) / Float(plan.th)
                        for r in 0..<plan.th {
                            let fy = (Float(r) + 0.5) * syStep - 0.5
                            let rowIdx = (plan.ty0 + r) * outWidth + plan.tx0
                            for c in 0..<plan.tw {
                                let fx = (Float(c) + 0.5) * sxStep - 0.5
                                let wt = plan.win[r * plan.tw + c]
                                let ai = (rowIdx + c) * 3
                                accBase[ai] += sample(outPtr, plane: realPlane, w: outSide, h: outSide, fx: fx, fy: fy, 0) * wt
                                accBase[ai + 1] += sample(outPtr, plane: realPlane, w: outSide, h: outSide, fx: fx, fy: fy, 1) * wt
                                accBase[ai + 2] += sample(outPtr, plane: realPlane, w: outSide, h: outSide, fx: fx, fy: fy, 2) * wt
                                wsumBase[rowIdx + c] += wt
                            }
                        }
                    }
                }
            }
        }

        // 输出 BGRA
        acc.withUnsafeBufferPointer { accBuf in
            wsum.withUnsafeBufferPointer { wsumBuf in
                outBGRA.withUnsafeMutableBufferPointer { outBuf in
                    let a = accBuf.baseAddress!, ws = wsumBuf.baseAddress!, o = outBuf.baseAddress!
                    for i in 0..<outPixels {
                        let inv = 1.0 / max(ws[i], 1e-6)
                        var r = a[i * 3] * inv, g = a[i * 3 + 1] * inv, b = a[i * 3 + 2] * inv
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

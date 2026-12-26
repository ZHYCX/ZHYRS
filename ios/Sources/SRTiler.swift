import Foundation
import CoreML

/// 单个超分模型的描述（内置模型或外部导入模型）
struct SRModelSpec: Identifiable, Hashable {
    let id: String
    let title: String
    let badge: String
    let detail: String
    let scale: Int
    let resource: String     // 内置编译后的 .mlmodelc 资源名（不含扩展名）；外部模型为空
    let weightMB: String
    let customFileName: String?  // 外部模型在 Documents/CustomModels/ 下的文件名
    let tileSize: Int            // 模型输入瓦片边长
    let preferGPU: Bool          // 大模型或自定义模型优先走 Metal GPU，避免 ANE 拓扑不兼容

    init(id: String, title: String, badge: String, detail: String, scale: Int, resource: String, weightMB: String, customFileName: String? = nil, tileSize: Int = 256, preferGPU: Bool = false) {
        self.id = id
        self.title = title
        self.badge = badge
        self.detail = detail
        self.scale = scale
        self.resource = resource
        self.weightMB = weightMB
        self.customFileName = customFileName
        self.tileSize = tileSize
        self.preferGPU = preferGPU
    }

    var modelURL: URL? {
        if let fn = customFileName {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let url = docs.appendingPathComponent("CustomModels", isDirectory: true).appendingPathComponent(fn)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        return Bundle.main.url(forResource: resource, withExtension: "mlmodelc")
    }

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
            weightMB: "67 MB",
            preferGPU: true
        ),
        SRModelSpec(
            id: "drct-webphoto-4x",
            title: "DRCT-L 写实精修（大模型）",
            badge: "大模型",
            detail: "2700 万参数 DRCT-L 网络，擅长真实照片纹理，GPU 推理内存更稳",
            scale: 4,
            resource: "drct_l_webphoto_128",
            weightMB: "87 MB",
            tileSize: 128,
            preferGPU: true
        ),
    ]
}

/// 锐度风格：抑制 GAN 模型的边缘白边与颗粒过冲
enum SharpnessStyle: String {
    case natural = "natural"
    case balanced = "balanced"
    case sharp = "sharp"

    var softening: Float {
        switch self {
        case .natural: return 0.65
        case .balanced: return 0.35
        case .sharp: return 0.0
        }
    }

    static func softening(forRaw raw: String?) -> Float {
        (SharpnessStyle(rawValue: raw ?? "") ?? .balanced).softening
    }
}

enum VideoSRError: LocalizedError {
    case modelMissing(String)
    case noVideoTrack
    case outputTooLarge(Int, Int)
    case writerFailed(String)
    case modelIncompatible(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .modelMissing(let name):
            return "找不到模型文件：\(name)"
        case .noVideoTrack:
            return "这个文件里没有找到视频轨道"
        case .outputTooLarge(let w, let h):
            return "输出分辨率 \(w)×\(h) 过大（超过 1600 万像素），请改用 4K 或更低分辨率档位"
        case .writerFailed(let msg):
            return "视频编码失败：\(msg)"
        case .modelIncompatible(let msg):
            return "模型不兼容：\(msg)"
        case .cancelled:
            return "任务已停止"
        }
    }
}

/// 固定输入特征提供者，复用同一块 MLMultiArray，避免每块瓦片重复分配内存
final class SRInputProvider: MLFeatureProvider {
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
    private let inDataType: MLMultiArrayDataType

    let scale: Int
    let width: Int
    let height: Int
    let outWidth: Int
    let outHeight: Int
    let tileCount: Int
    var tileSizeForLog: Int { tile }

    private let tile: Int
    private let strideLen: Int
    private let pW: Int
    private let pH: Int
    private let plans: [TilePlan]
    private var padded: [Float]
    private var inputF32: [Float]
    private var acc: [Float]
    private var wsum: [Float]
    private var outBGRA: [UInt8]

    init(modelURL: URL, scale: Int, width: Int, height: Int, targetW: Int, targetH: Int, tile: Int = 256, stride: Int? = nil, preferGPU: Bool = false, forceCPU: Bool = false) throws {
        // 大模型/自定义模型优先 GPU（避免部分网络在 ANE 编译失败或 FP16 CPU 溢出）；
        // 若指定后端加载失败，按顺序自动回退 GPU -> CPU
        let order: [MLComputeUnits]
        if forceCPU {
            order = [.cpuOnly]
        } else {
            #if targetEnvironment(simulator)
            order = [.cpuOnly]
            #else
            if preferGPU {
                order = [.cpuAndGPU, .all, .cpuOnly]
            } else {
                order = [.all, .cpuAndGPU, .cpuOnly]
            }
            #endif
        }
        var loadedModel: MLModel? = nil
        var lastErr: Error? = nil
        for unit in order {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = unit
            var candidate: MLModel? = nil
            let objcErr = ZHYRSRunGuarded("CoreML 模型加载") {
                candidate = try? MLModel(contentsOf: modelURL, configuration: cfg)
            }
            if let e = objcErr { lastErr = VideoSRError.modelIncompatible(e); continue }
            if let candidate { loadedModel = candidate; break }
            lastErr = VideoSRError.modelIncompatible("后端加载失败")
        }
        guard let m = loadedModel else {
            throw lastErr ?? VideoSRError.modelIncompatible("模型加载失败")
        }
        self.model = m
        let desc = m.modelDescription
        guard let (inKey, inDesc) = desc.inputDescriptionsByName.sorted(by: { $0.key < $1.key })
            .first(where: { $0.value.multiArrayConstraint != nil }),
              let inConstraint = inDesc.multiArrayConstraint else {
            throw VideoSRError.modelIncompatible("模型输入必须是 RGB 张量（MLMultiArray）")
        }
        let inShape = inConstraint.shape.map { $0.intValue }
        guard inShape.count == 4, inShape[1] == 3 else {
            throw VideoSRError.modelIncompatible("仅支持 [1,3,H,W] 输入模型，检测到维度 \(inShape)")
        }
        self.inputName = inKey
        self.outputName = desc.outputDescriptionsByName.keys.sorted().first ?? "output"
        self.inDataType = (inConstraint.dataType == .float16) ? .float16 : .float32

        // 若模型是固定输入形状，必须以模型原生尺寸喂入
        let fixedTile = (inShape[2] > 0 && inShape[3] > 0) ? inShape[2] : tile
        self.tile = fixedTile
        self.strideLen = stride ?? max(16, fixedTile * 7 / 8)

        self.scale = scale
        self.width = width
        self.height = height
        self.outWidth = targetW
        self.outHeight = targetH
        self.pW = max(width, fixedTile)
        self.pH = max(height, fixedTile)

        if targetW * targetH > 16_000_000 {
            throw VideoSRError.outputTooLarge(targetW, targetH)
        }

        let st = self.strideLen
        func positions(_ length: Int) -> [Int] {
            if length <= fixedTile { return [0] }
            var xs = Array(Swift.stride(from: 0, through: length - fixedTile, by: st))
            if xs.last != length - fixedTile { xs.append(length - fixedTile) }
            return xs
        }
        let xs = positions(width)
        let ys = positions(height)
        var list: [TilePlan] = []
        for y0 in ys {
            for x0 in xs {
                let tx0 = min(targetW - 1, Int((Double(x0) * Double(targetW) / Double(width)).rounded()))
                let ty0 = min(targetH - 1, Int((Double(y0) * Double(targetH) / Double(height)).rounded()))
                let tx1 = max(tx0 + 1, min(targetW, Int((Double(x0 + fixedTile) * Double(targetW) / Double(width)).rounded())))
                let ty1 = max(ty0 + 1, min(targetH, Int((Double(y0 + fixedTile) * Double(targetH) / Double(height)).rounded())))
                let tw = max(1, tx1 - tx0), th = max(1, ty1 - ty0)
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
        self.inputF32 = [Float](repeating: 0, count: 3 * fixedTile * fixedTile)
        self.acc = [Float](repeating: 0, count: targetW * targetH * 3)
        self.wsum = [Float](repeating: 0, count: targetW * targetH)
        self.outBGRA = [UInt8](repeating: 255, count: targetW * targetH * 4)

        let arr = try MLMultiArray(shape: [1, 3, NSNumber(value: fixedTile), NSNumber(value: fixedTile)], dataType: self.inDataType)
        self.inputArr = arr
        self.provider = SRInputProvider(name: self.inputName, arr: arr)
    }

    @inline(__always)
    private static func toByte(_ v: Float) -> UInt8 {
        if !v.isFinite || v <= 0 { return 0 }
        if v >= 1 { return 255 }
        return UInt8(v * 255.0 + 0.5)
    }

    @inline(__always)
    private func reflectIndex(_ i: Int, _ n: Int) -> Int {
        if n <= 1 { return 0 }
        let period = 2 * (n - 1)
        var x = i % period
        if x < 0 { x += period }
        return x < n ? x : period - x
    }

    /// 双线性从模型输出取一个像素（兼容任意内存步长布局与 float32 / float16）
    @inline(__always)
    private func sample<T: BinaryFloatingPoint>(_ src: UnsafePointer<T>, sC: Int, sH: Int, sW: Int, w: Int, h: Int, fx: Float, fy: Float, _ ch: Int) -> Float {
        let x0 = max(0, min(w - 1, Int(floor(fx))))
        let y0 = max(0, min(h - 1, Int(floor(fy))))
        let x1 = min(w - 1, x0 + 1)
        let y1 = min(h - 1, y0 + 1)
        let wx = max(0, min(1, fx - Float(floor(fx))))
        let wy = max(0, min(1, fy - Float(floor(fy))))
        let o = ch * sC
        let top = Float(src[o + y0 * sH + x0]) * (1 - wx) + Float(src[o + y0 * sH + x1]) * wx
        let bot = Float(src[o + y1 * sH + x0]) * (1 - wx) + Float(src[o + y1 * sH + x1]) * wx
        return top * (1 - wy) + bot * wy
    }

    func upscale(bgra: UnsafePointer<UInt8>, bytesPerRow: Int, softening: Float = 0, isCancelled: (() -> Bool)? = nil, onProgress: ((Double) -> Void)? = nil) -> [UInt8] {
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

        let planeT = T * T

        padded.withUnsafeBufferPointer { pBuf in
            let pBase = pBuf.baseAddress!
            inputF32.withUnsafeMutableBufferPointer { inF32Buf in
                let inF32 = inF32Buf.baseAddress!
                acc.withUnsafeMutableBufferPointer { accBuf in
                    wsum.withUnsafeMutableBufferPointer { wsumBuf in
                        let accBase = accBuf.baseAddress!
                        let wsumBase = wsumBuf.baseAddress!
                        for (tileIdx, plan) in plans.enumerated() where isCancelled?() != true {
                            // 拷贝输入瓦片到临时 Float32 平面缓冲
                            for ch in 0..<3 {
                                let srcPlane = pBase + ch * planeP
                                let dstPlane = inF32 + ch * planeT
                                for r in 0..<T {
                                    memcpy(dstPlane + r * T, srcPlane + (plan.y0 + r) * pW + plan.x0, T * MemoryLayout<Float>.size)
                                }
                            }
                            // 按模型要求的数据类型写入输入 MLMultiArray
                            if inDataType == .float16 {
                                let dst16 = inputArr.dataPointer.bindMemory(to: Float16.self, capacity: 3 * T * T)
                                for i in 0..<(3 * T * T) { dst16[i] = Float16(inF32[i]) }
                            } else {
                                let dst32 = inputArr.dataPointer.bindMemory(to: Float32.self, capacity: 3 * T * T)
                                memcpy(dst32, inF32, 3 * T * T * MemoryLayout<Float>.size)
                            }

                            var predResult: MLFeatureProvider? = nil
                            let predGuardErr = ZHYRSRunGuarded("CoreML 模型推理") {
                                predResult = try? model.prediction(from: provider)
                            }
                            guard predGuardErr == nil, let out = predResult,
                                  let outArr = out.featureValue(for: outputName)?.multiArrayValue else { continue }
                            let oShape = outArr.shape.map { $0.intValue }
                            let oStrides = outArr.strides.map { $0.intValue }
                            let outW = oShape.count >= 4 ? oShape[3] : Int((Double(outArr.count / 3)).squareRoot())
                            let outH = oShape.count >= 4 ? oShape[2] : outW
                            guard outW > 0, outH > 0 else { continue }
                            let sC = oStrides.count >= 4 ? oStrides[1] : outW * outH
                            let sH = oStrides.count >= 4 ? oStrides[2] : outW
                            let sW = oStrides.count >= 4 ? oStrides[3] : 1
                            let sxStep = Float(outW) / Float(plan.tw)
                            let syStep = Float(outH) / Float(plan.th)
                            let isF16 = outArr.dataType == .float16
                            let ptrF16 = isF16 ? outArr.dataPointer.bindMemory(to: Float16.self, capacity: outArr.count) : nil
                            let ptrF32 = isF16 ? nil : outArr.dataPointer.bindMemory(to: Float32.self, capacity: outArr.count)

                            for r in 0..<plan.th {
                                let fy = (Float(r) + 0.5) * syStep - 0.5
                                let rowIdx = (plan.ty0 + r) * outWidth + plan.tx0
                                for c in 0..<plan.tw {
                                    let fx = (Float(c) + 0.5) * sxStep - 0.5
                                    let wt = plan.win[r * plan.tw + c]
                                    let ai = (rowIdx + c) * 3
                                    if let p16 = ptrF16 {
                                        accBase[ai] += sample(p16, sC: sC, sH: sH, sW: sW, w: outW, h: outH, fx: fx, fy: fy, 0) * wt
                                        accBase[ai + 1] += sample(p16, sC: sC, sH: sH, sW: sW, w: outW, h: outH, fx: fx, fy: fy, 1) * wt
                                        accBase[ai + 2] += sample(p16, sC: sC, sH: sH, sW: sW, w: outW, h: outH, fx: fx, fy: fy, 2) * wt
                                    } else if let p32 = ptrF32 {
                                        accBase[ai] += sample(p32, sC: sC, sH: sH, sW: sW, w: outW, h: outH, fx: fx, fy: fy, 0) * wt
                                        accBase[ai + 1] += sample(p32, sC: sC, sH: sH, sW: sW, w: outW, h: outH, fx: fx, fy: fy, 1) * wt
                                        accBase[ai + 2] += sample(p32, sC: sC, sH: sH, sW: sW, w: outW, h: outH, fx: fx, fy: fy, 2) * wt
                                    }
                                    wsumBase[rowIdx + c] += wt
                                }
                            }
                            if onProgress != nil, tileIdx % 2 == 0 || tileIdx + 1 == plans.count {
                                onProgress?(Double(tileIdx + 1) / Double(max(1, plans.count)))
                            }
                        }
                    }
                }
            }
        }

        // 若在中途被取消，直接返回（调用方会检查取消标记并抛出 cancelled，不会编码这份数据）
        if isCancelled?() == true { return outBGRA }

        // 输出 BGRA（softening > 0 时做高斯去光晕 + 原图平滑参考回混，消除锐化过冲）
        let s = min(0.85, max(0, softening))
        if s <= 0.001 {
            acc.withUnsafeBufferPointer { accBuf in
                wsum.withUnsafeBufferPointer { wsumBuf in
                    outBGRA.withUnsafeMutableBufferPointer { outBuf in
                        let a = accBuf.baseAddress!, ws = wsumBuf.baseAddress!, o = outBuf.baseAddress!
                        for i in 0..<outPixels {
                            let w0 = ws[i]
                            let inv = (w0.isFinite && w0 > 1e-6) ? (1.0 / w0) : 0
                            let r = Self.toByte(a[i * 3] * inv)
                            let g = Self.toByte(a[i * 3 + 1] * inv)
                            let b = Self.toByte(a[i * 3 + 2] * inv)
                            let oi = i * 4
                            o[oi] = b
                            o[oi + 1] = g
                            o[oi + 2] = r
                            o[oi + 3] = 255
                        }
                    }
                }
            }
            return outBGRA
        }

        // 归一化并夹取到 0..1 写入 acc（覆盖累加值），减少边缘振铃
        for i in 0..<outPixels {
            let w0 = wsum[i]
            let inv = (w0.isFinite && w0 > 1e-6) ? (1.0 / w0) : 0
            for c in 0..<3 {
                let v = acc[i * 3 + c] * inv
                acc[i * 3 + c] = v < 0 ? 0 : (v > 1 ? 1 : v)
            }
        }
        // 7-tap 可分离高斯（sigma = 1.05 输出像素），压制 GAN 边缘白边/颗粒
        let sigma: Float = 1.05
        var rawW = [Float](repeating: 0, count: 7)
        var sumW: Float = 0
        for k in 0..<7 {
            let d = Float(k - 3)
            let wk = exp(-(d * d) / (2 * sigma * sigma))
            rawW[k] = wk
            sumW += wk
        }
        let kw = rawW.map { $0 / sumW }
        var scratch = [Float](repeating: 0, count: outPixels * 3)
        let strideF = outWidth * 3
        // 水平滤波 → scratch
        acc.withUnsafeBufferPointer { aBuf in
            scratch.withUnsafeMutableBufferPointer { tBuf in
                kw.withUnsafeBufferPointer { kBuf in
                    let a = aBuf.baseAddress!, t = tBuf.baseAddress!, kp = kBuf.baseAddress!
                    for y in 0..<outHeight {
                        let row = y * strideF
                        for x in 0..<outWidth {
                            let o = row + x * 3
                            var s0: Float = 0, s1: Float = 0, s2: Float = 0
                            for k in 0..<7 {
                                let xx = min(outWidth - 1, max(0, x + k - 3))
                                let io = row + xx * 3
                                let wk = kp[k]
                                s0 += a[io] * wk; s1 += a[io + 1] * wk; s2 += a[io + 2] * wk
                            }
                            t[o] = s0; t[o + 1] = s1; t[o + 2] = s2
                        }
                    }
                }
            }
        }
        // 垂直滤波 + 原图双线性参考 + 三路加权合成
        let wb = 0.8 * s, wo = 0.35 * s, wr = max(0, 1 - wb - wo)
        let stepX = Float(w) / Float(outWidth), stepY = Float(h) / Float(outHeight)
        acc.withUnsafeBufferPointer { aBuf in
            scratch.withUnsafeBufferPointer { tBuf in
                outBGRA.withUnsafeMutableBufferPointer { outBuf in
                    let a = aBuf.baseAddress!, t = tBuf.baseAddress!, o = outBuf.baseAddress!
                    for y in 0..<outHeight {
                        let fy = (Float(y) + 0.5) * stepY - 0.5
                        let sy0 = max(0, min(h - 1, Int(floor(fy))))
                        let sy1 = min(h - 1, sy0 + 1)
                        let wy = max(0, min(1, fy - Float(floor(fy))))
                        let r0Ptr = bgra + sy0 * bytesPerRow
                        let r1Ptr = bgra + sy1 * bytesPerRow
                        for x in 0..<outWidth {
                            let ci = (y * outWidth + x) * 3
                            var bR: Float = 0, bG: Float = 0, bB: Float = 0
                            for k in 0..<7 {
                                let yy = min(outHeight - 1, max(0, y + k - 3))
                                let io = yy * strideF + x * 3
                                let wk = kw[k]
                                bR += t[io] * wk; bG += t[io + 1] * wk; bB += t[io + 2] * wk
                            }
                            let fx = (Float(x) + 0.5) * stepX - 0.5
                            let sx0 = max(0, min(w - 1, Int(floor(fx))))
                            let sx1 = min(w - 1, sx0 + 1)
                            let wx = max(0, min(1, fx - Float(floor(fx))))
                            let p00 = r0Ptr + sx0 * 4, p01 = r0Ptr + sx1 * 4
                            let p10 = r1Ptr + sx0 * 4, p11 = r1Ptr + sx1 * 4
                            let sR = ((Float(p00[2]) * (1 - wx) + Float(p01[2]) * wx) * (1 - wy) + (Float(p10[2]) * (1 - wx) + Float(p11[2]) * wx) * wy) / 255.0
                            let sG = ((Float(p00[1]) * (1 - wx) + Float(p01[1]) * wx) * (1 - wy) + (Float(p10[1]) * (1 - wx) + Float(p11[1]) * wx) * wy) / 255.0
                            let sB = ((Float(p00[0]) * (1 - wx) + Float(p01[0]) * wx) * (1 - wy) + (Float(p10[0]) * (1 - wx) + Float(p11[0]) * wx) * wy) / 255.0

                            let r = wr * a[ci] + wb * bR + wo * sR
                            let g = wr * a[ci + 1] + wb * bG + wo * sG
                            let bl = wr * a[ci + 2] + wb * bB + wo * sB
                            let oi = (y * outWidth + x) * 4
                            o[oi] = Self.toByte(bl)
                            o[oi + 1] = Self.toByte(g)
                            o[oi + 2] = Self.toByte(r)
                            o[oi + 3] = 255
                        }
                    }
                }
            }
        }
        return outBGRA
    }
}

import Foundation
import CoreML
import Accelerate

final class ZHYRSTimeoutBox<T>: @unchecked Sendable { var v: T? }

/// 将不可控的系统同步阻塞调用放入独立串行队列并限时返回；超时后原阻塞任务不再拖住调用方。
func zhyrsRunWithTimeout<T>(seconds: Double, queue: DispatchQueue, work: @escaping () -> T) -> (value: T?, timedOut: Bool) {
    let sem = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var done = false
    var result: T?
    queue.async {
        let r = work()
        lock.lock()
        let first = !done
        if first { done = true; result = r }
        lock.unlock()
        if first { sem.signal() }
    }
    if sem.wait(timeout: .now() + seconds) == .timedOut { return (nil, true) }
    lock.lock(); defer { lock.unlock() }
    return (result, false)
}


/// 单个超分模型的描述（内置模型或外部导入模型）
struct SRModelSpec: Identifiable, Hashable {
    let id: String
    let title: String
    let badge: String
    let detail: String
    let scale: Int
    let resource: String
    let weightMB: String
    let customFileName: String?
    let tileSize: Int
    let preferGPU: Bool

    init(id: String, title: String, badge: String, detail: String, scale: Int, resource: String, weightMB: String, customFileName: String? = nil, tileSize: Int = 256, preferGPU: Bool = false) {
        self.id = id; self.title = title; self.badge = badge; self.detail = detail
        self.scale = scale; self.resource = resource; self.weightMB = weightMB
        self.customFileName = customFileName; self.tileSize = tileSize; self.preferGPU = preferGPU
    }

    var modelURL: URL? {
        if let fn = customFileName {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let url = docs.appendingPathComponent("CustomModels", isDirectory: true).appendingPathComponent(fn)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        return Bundle.main.url(forResource: resource, withExtension: "mlmodelc")
    }

    static let defaultModelID = "general-4x"
    static var defaultModel: SRModelSpec { all.first(where: { $0.id == defaultModelID }) ?? all[0] }

    static let all: [SRModelSpec] = [
        SRModelSpec(id: "general-4x", title: "轻量通用小模型", badge: "视频专属·默认", detail: "视频超分专属推荐：体积最小、内存占用最低、后台运行最稳定", scale: 4, resource: "realesr-general-x4v3_256", weightMB: "4.9 MB"),
        SRModelSpec(id: "swinir-m-4x", title: "SwinIR-M 照片纹理专属", badge: "图片专属", detail: "图片放大专属推荐：Transformer 局部纹理重建，照片质感与边缘细节自然", scale: 4, resource: "swinir_m_rw_256", weightMB: "32 MB"),
        SRModelSpec(id: "x4plus-anime-4x", title: "动漫线条专属 6B", badge: "动漫专属", detail: "二次元动画与插画专属：RealESRGAN anime 6B 残差网络，色块干净、线条锐利", scale: 4, resource: "RealESRGAN_x4plus_anime_6B_256", weightMB: "8.7 MB"),
        SRModelSpec(id: "x2plus-2x", title: "高画质均衡", badge: "均衡", detail: "完整 23 层残差网络，细节自然，适合中长视频", scale: 2, resource: "RealESRGAN_x2plus_256", weightMB: "67 MB"),
        SRModelSpec(id: "x4plus-4x", title: "极致精修", badge: "最慢", detail: "官方最高画质模型，细节最强但速度慢，适合短片精修", scale: 4, resource: "RealESRGAN_x4plus_256", weightMB: "67 MB", preferGPU: true),
        SRModelSpec(id: "drct-webphoto-4x", title: "DRCT-L 写实精修（大模型）", badge: "大模型", detail: "2700 万参数 DRCT-L 网络，擅长真实照片纹理，GPU 推理内存更稳", scale: 4, resource: "drct_l_webphoto_128", weightMB: "87 MB", tileSize: 128, preferGPU: true),
    ]
}

enum SharpnessStyle: String {
    case natural = "natural", balanced = "balanced", sharp = "sharp"
    var softening: Float { switch self { case .natural: return 0.65; case .balanced: return 0.35; case .sharp: return 0.0 } }
    static func softening(forRaw raw: String?) -> Float { (SharpnessStyle(rawValue: raw ?? "") ?? .balanced).softening }
}

enum VideoSRError: LocalizedError {
    case modelMissing(String), noVideoTrack, outputTooLarge(Int, Int), writerFailed(String), modelIncompatible(String), cancelled
    var errorDescription: String? {
        switch self {
        case .modelMissing(let name): return "找不到模型文件：\(name)"
        case .noVideoTrack: return "这个文件里没有找到视频轨道"
        case .outputTooLarge(let w, let h): return "输出分辨率 \(w)×\(h) 过大（超过 1600 万像素），请降低分辨率滑块"
        case .writerFailed(let msg): return "视频编码失败：\(msg)"
        case .modelIncompatible(let msg): return "模型不兼容：\(msg)"
        case .cancelled: return "任务已停止"
        }
    }
}

final class SRInputProvider: MLFeatureProvider {
    let arr: MLMultiArray
    let name: String
    init(name: String, arr: MLMultiArray) { self.name = name; self.arr = arr }
    var featureNames: Set<String> { [name] }
    func featureValue(for featureName: String) -> MLFeatureValue? {
        guard featureName == name else { return nil }
        return MLFeatureValue(multiArray: arr)
    }
}

/// 高速 CoreML 超分分块器：原生尺度映射 + 无重叠直接裁切拼接 + Accelerate SIMD 前后处理
final class SRTiler {
    private struct TilePlan {
        let x0: Int, y0: Int
        let mapX: [Int], mapY: [Int]
        let contiguousX: Bool
        let tx0: Int, ty0: Int, tw: Int, th: Int
        let colMap: [Int], rowMap: [Int]
        let unitCopy: Bool
    }

    private static let modelCacheLock = NSLock()
    private static var modelCache: [String: MLModel] = [:]

    private let model: MLModel
    private let modelFileURL: URL
    private var cpuFallbackModel: MLModel?
    private var gpuFallbackModel: MLModel?
    private var predBackendBroken = false
    private let predLock = NSLock()
    private let predQueue = DispatchQueue(label: "zhyrs.sr.pred")
    private let fbQueue = DispatchQueue(label: "zhyrs.sr.fallback")
    private let inputName: String
    private let outputName: String
    private let provider: SRInputProvider
    private let inputArr: MLMultiArray
    private let inDataType: MLMultiArrayDataType
    private let inStrides: [Int]

    let scale: Int
    let width: Int
    let height: Int
    let outWidth: Int
    let outHeight: Int
    let tileCount: Int
    var tileSizeForLog: Int { tile }

    private let tile: Int
    private let plans: [TilePlan]

    // 复用原生内存缓冲（SRTiler 实例在单条流水线内串行使用）
    private let tileBGRA: UnsafeMutablePointer<UInt8>
    private let u8Planes: UnsafeMutablePointer<UInt8>
    private let compactF: UnsafeMutablePointer<Float>
    private let maxPlanPixels: Int
    private var blurBGRA: UnsafeMutablePointer<UInt8>?
    private var srcBGRA: UnsafeMutablePointer<UInt8>?

    init(modelURL: URL, scale: Int, width: Int, height: Int, targetW: Int, targetH: Int, tile: Int = 256, stride: Int? = nil, preferGPU: Bool = false, forceCPU: Bool = false) throws {
        let order: [MLComputeUnits]
        if forceCPU {
            order = [.cpuOnly]
        } else {
            #if targetEnvironment(simulator)
            order = [.cpuOnly]
            #else
            if preferGPU { order = [.cpuAndGPU, .all, .cpuOnly] }
            else { order = [.all, .cpuAndGPU, .cpuOnly] }
            #endif
        }
        var loadedModel: MLModel? = nil
        var lastErr: Error? = nil
        for unit in order {
            let key = modelURL.path + "|unit=\(unit.rawValue)"
            Self.modelCacheLock.lock()
            let cached = Self.modelCache[key]
            Self.modelCacheLock.unlock()
            if let cached { loadedModel = cached; break }

            let cfg = MLModelConfiguration()
            cfg.computeUnits = unit
            var candidate: MLModel? = nil
            let objcErr = ZHYRSRunGuarded("CoreML 模型加载") { candidate = try? MLModel(contentsOf: modelURL, configuration: cfg) }
            if let e = objcErr { lastErr = VideoSRError.modelIncompatible(e); continue }
            if let candidate {
                Self.modelCacheLock.lock()
                // 最多保留 3 个模型实例，防止大模型常驻过多内存
                if Self.modelCache.count >= 3 { Self.modelCache.removeAll() }
                Self.modelCache[key] = candidate
                Self.modelCacheLock.unlock()
                loadedModel = candidate
                break
            }
            lastErr = VideoSRError.modelIncompatible("后端加载失败")
        }
        guard let m = loadedModel else { throw lastErr ?? VideoSRError.modelIncompatible("模型加载失败") }
        self.model = m
        self.modelFileURL = modelURL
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

        let fixedTile = (inShape[2] > 0 && inShape[3] > 0) ? inShape[2] : tile
        self.tile = fixedTile
        let oShape = desc.outputDescriptionsByName[self.outputName]?.multiArrayConstraint?.shape.map { $0.intValue }
        let expW = (oShape != nil && oShape!.count >= 4 && oShape![3] > 0) ? oShape![3] : fixedTile * max(1, scale)
        let expH = (oShape != nil && oShape!.count >= 4 && oShape![2] > 0) ? oShape![2] : fixedTile * max(1, scale)

        self.scale = scale
        self.width = width
        self.height = height
        self.outWidth = targetW
        self.outHeight = targetH
        if targetW <= 0 || targetH <= 0 {
            throw VideoSRError.outputTooLarge(targetW, targetH)
        }
        if Double(targetW) * Double(targetH) > 16_000_000 {
            print("[ZHYRS 提示] 输出尺寸 \(targetW)×\(targetH) 较大，按用户设定继续执行")
        }

        // 非重叠输出分区 + 感受野边缘裁切（只保留每块瓦片内部区域，每像素只计算一次，无重叠羽化累加）
        // 最少瓦片数分区：n = ceil(L / T)，窗口居中覆盖非重叠内部区间，同时保证内部接缝远离模型边缘
        func axisPlans(_ length: Int, _ targetLength: Int) -> [(x0: Int, a: Int, b: Int, map: [Int])] {
            let n = max(1, Int(ceil(Double(max(1, length)) / Double(fixedTile))))
            var out: [(Int, Int, Int, [Int])] = []
            for i in 0..<n {
                let a = min(max(0, Int((Double(i) * Double(targetLength) / Double(n)).rounded())), max(0, targetLength - 1))
                let b = max(a + 1, min(targetLength, Int((Double(i + 1) * Double(targetLength) / Double(n)).rounded())))
                let inA = Double(a) * Double(length) / Double(targetLength)
                let inB = Double(b) * Double(length) / Double(targetLength)
                let span = max(1.0, inB - inA)
                let ideal = Int((inA - max(0, (Double(fixedTile) - span) / 2.0)).rounded())
                var x0 = max(0, ideal)
                if length > fixedTile { x0 = min(x0, length - fixedTile) } else { x0 = 0 }
                var map: [Int] = []
                map.reserveCapacity(fixedTile)
                for k in 0..<fixedTile { map.append(Self.reflectIndex(x0 + k, length)) }
                out.append((x0, a, b, map))
            }
            return out
        }

        let xPlans = axisPlans(width, targetW)
        let yPlans = axisPlans(height, targetH)
        var list: [TilePlan] = []
        list.reserveCapacity(xPlans.count * yPlans.count)
        for yp in yPlans {
            for xp in xPlans {
                let tw = xp.b - xp.a, th = yp.b - yp.a
                var colMap: [Int] = []
                colMap.reserveCapacity(tw)
                var unit = true
                for c in 0..<tw {
                    let u = Double(xp.a + c) * Double(width) / Double(targetW)
                    let localIn = u - Double(xp.x0)
                    let localOut = localIn * Double(expW) / Double(fixedTile)
                    let v = max(0, min(expW - 1, Int(localOut.rounded())))
                    colMap.append(v)
                    if c > 0 && v != colMap[c - 1] + 1 { unit = false }
                }
                var rowMap: [Int] = []
                rowMap.reserveCapacity(th)
                for r in 0..<th {
                    let u = Double(yp.a + r) * Double(height) / Double(targetH)
                    let localIn = u - Double(yp.x0)
                    let localOut = localIn * Double(expH) / Double(fixedTile)
                    let v = max(0, min(expH - 1, Int(localOut.rounded())))
                    rowMap.append(v)
                    if r > 0 && v != rowMap[r - 1] + 1 { unit = false }
                }
                list.append(TilePlan(x0: xp.x0, y0: yp.x0, mapX: xp.map, mapY: yp.map, contiguousX: false, tx0: xp.a, ty0: yp.a, tw: tw, th: th, colMap: colMap, rowMap: rowMap, unitCopy: unit))
            }
        }
        // contiguousX 按 mapX 是否连续修正
        self.plans = list.map { p in
            var cx = true
            for k in 0..<fixedTile where p.mapX[k] != p.x0 + k { cx = false; break }
            return TilePlan(x0: p.x0, y0: p.y0, mapX: p.mapX, mapY: p.mapY, contiguousX: cx, tx0: p.tx0, ty0: p.ty0, tw: p.tw, th: p.th, colMap: p.colMap, rowMap: p.rowMap, unitCopy: p.unitCopy)
        }
        self.tileCount = self.plans.count
        self.maxPlanPixels = self.plans.map { $0.tw * $0.th }.max() ?? (fixedTile * fixedTile)

        let arr = try MLMultiArray(shape: [1, 3, NSNumber(value: fixedTile), NSNumber(value: fixedTile)], dataType: self.inDataType)
        self.inputArr = arr
        self.inStrides = arr.strides.map { $0.intValue }
        self.provider = SRInputProvider(name: self.inputName, arr: arr)

        self.tileBGRA = UnsafeMutablePointer<UInt8>.allocate(capacity: fixedTile * fixedTile * 4)
        self.u8Planes = UnsafeMutablePointer<UInt8>.allocate(capacity: fixedTile * fixedTile * 4)
        self.compactF = UnsafeMutablePointer<Float>.allocate(capacity: max(3 * maxPlanPixels, 16))
    }

    deinit {
        tileBGRA.deallocate()
        u8Planes.deallocate()
        compactF.deallocate()
        blurBGRA?.deallocate()
        srcBGRA?.deallocate()
    }

    @inline(__always)
    private static func reflectIndex(_ i: Int, _ n: Int) -> Int {
        if n <= 1 { return 0 }
        let period = 2 * (n - 1)
        var x = i % period
        if x < 0 { x += period }
        return x < n ? x : period - x
    }

    private func loadGPUBackend() -> MLModel? {
        if let m = gpuFallbackModel { return m }
        let cfgGPU = MLModelConfiguration()
        cfgGPU.computeUnits = .cpuAndGPU
        if let m = try? MLModel(contentsOf: modelFileURL, configuration: cfgGPU) {
            gpuFallbackModel = m
            return m
        }
        let cfgCPU = MLModelConfiguration()
        cfgCPU.computeUnits = .cpuOnly
        let m = try? MLModel(contentsOf: modelFileURL, configuration: cfgCPU)
        gpuFallbackModel = m
        return m
    }

    private func predictTile(provider: SRInputProvider) -> (arr: MLMultiArray?, msg: String) {
        // 主推理：最多等 20 秒。若 ANE/驱动内部挂死不返回，切到独立队列上的 GPU/CPU 备用模型继续跑完剩余帧。
        predLock.lock()
        let broken = predBackendBroken
        predLock.unlock()

        if !broken {
            let (res, timedOut) = zhyrsRunWithTimeout(seconds: 20.0, queue: predQueue) { () -> (MLMultiArray?, String) in
                var tmpOut: MLMultiArray? = nil
                var swiftErr: Error? = nil
                let objcErr = ZHYRSRunGuarded("CoreML 模型推理") {
                    do { tmpOut = try self.model.prediction(from: provider).featureValue(for: self.outputName)?.multiArrayValue }
                    catch { swiftErr = error }
                }
                if objcErr == nil, swiftErr == nil, let o = tmpOut { return (o, "") }
                return (nil, objcErr ?? swiftErr?.localizedDescription ?? "模型未返回输出")
            }
            if !timedOut, let val = res, let arr = val.0 { return (arr, "") }
            predLock.lock()
            predBackendBroken = true
            predLock.unlock()
            NSLog("[SRTiler] 主推理后端%@，已切换独立 GPU/CPU 备用通道", timedOut ? "20秒超时未返回" : "异常")
        }

        // 备用通道在独立 fbQueue 执行（主 predQueue 即使残留挂死线程也不会阻塞这里）
        let (fbRes, fbTimeout) = zhyrsRunWithTimeout(seconds: 45.0, queue: fbQueue) { () -> (MLMultiArray?, String) in
            guard let m = self.loadGPUBackend() else { return (nil, "备用模型加载失败") }
            var out: MLMultiArray? = nil
            var err: Error? = nil
            let oErr = ZHYRSRunGuarded("备用通道推理") {
                do { out = try m.prediction(from: provider).featureValue(for: self.outputName)?.multiArrayValue }
                catch { err = error }
            }
            if oErr == nil, err == nil, let o = out { return (o, "fallback_gpu") }
            return (nil, oErr ?? err?.localizedDescription ?? "备用推理失败")
        }
        if !fbTimeout, let val = fbRes, let arr = val.0 { return (arr, val.1) }
        if let cm = cpuFallbackModel, let o = try? cm.prediction(from: provider).featureValue(for: outputName)?.multiArrayValue {
            return (o, "fallback_cpu")
        }
        return (nil, fbRes?.1 ?? "推理超时或失败")
    }

    @inline(__always)
    private func swiftErr2OK(_ e: Error?) -> Bool { e == nil }

    func upscale(bgra: UnsafePointer<UInt8>, bytesPerRow: Int, softening: Float = 0,
                 isCancelled: (() -> Bool)? = nil,
                 onLog: ((String) -> Void)? = nil,
                 onProgress: ((Double) -> Void)? = nil) throws -> [UInt8] {
        let T = tile, w = width, h = height
        let planeT = T * T
        let u8B = u8Planes
        let u8G = u8B + planeT
        let u8R = u8B + 2 * planeT
        let u8A = u8B + 3 * planeT
        let inPtr = inputArr.dataPointer
        let inPlaneStride = inStrides.count >= 2 ? inStrides[1] : planeT
        let inRowStride = inStrides.count >= 3 ? inStrides[2] : T
        let inIsF16 = (inDataType == .float16)
        var maxFloat1: [Float] = [1, 1, 1, 1]
        var minFloat0: [Float] = [0, 0, 0, 0]

        var outBGRA = [UInt8](repeating: 255, count: outWidth * outHeight * 4)
        var cpuFallbackLogged = false
        let progressStep = max(1, plans.count / 20)

        // 复用缓冲区在外层作用域固定指针，避免每块瓦片创建闭包
        try outBGRA.withUnsafeMutableBufferPointer { outBufPtr in
            guard let outBase = outBufPtr.baseAddress else { return }
            for (tileIdx, plan) in plans.enumerated() {
                if isCancelled?() == true { throw CancellationError() }

                // 1) 从 BGRA 源帧抽取当前输入瓦片（内部区域直接整行 memcpy，边缘反射填充）
                tileBGRA.withMemoryRebound(to: UInt8.self, capacity: T * T * 4) { tb in
                    for r in 0..<T {
                        let sy = plan.mapY[r]
                        let srcRow = bgra + sy * bytesPerRow
                        let dstRow = tb + r * T * 4
                        if plan.contiguousX && plan.x0 >= 0 && plan.x0 + T <= w {
                            memcpy(dstRow, srcRow + plan.x0 * 4, T * 4)
                        } else {
                            for c in 0..<T {
                                let sx = plan.mapX[c]
                                let p = srcRow + sx * 4
                                let d = dstRow + c * 4
                                d[0] = p[0]; d[1] = p[1]; d[2] = p[2]; d[3] = 255
                            }
                        }
                    }
                }

                // 2) SIMD BGRA -> Planar U8 -> Planar Float32/Float16 写入 MLMultiArray
                var srcV = vImage_Buffer(data: tileBGRA, height: vImagePixelCount(T), width: vImagePixelCount(T), rowBytes: T * 4)
                var vbB = vImage_Buffer(data: u8B, height: vImagePixelCount(T), width: vImagePixelCount(T), rowBytes: T)
                var vbG = vImage_Buffer(data: u8G, height: vImagePixelCount(T), width: vImagePixelCount(T), rowBytes: T)
                var vbR = vImage_Buffer(data: u8R, height: vImagePixelCount(T), width: vImagePixelCount(T), rowBytes: T)
                var vbA = vImage_Buffer(data: u8A, height: vImagePixelCount(T), width: vImagePixelCount(T), rowBytes: T)
                // 内存 BGRA: byte0->u8B, byte1->u8G, byte2->u8R, byte3->u8A
                vImageConvert_ARGB8888toPlanar8(&srcV, &vbB, &vbG, &vbR, &vbA, vImage_Flags(kvImageDoNotTile))

                let chanU8: [UnsafeMutablePointer<UInt8>] = [u8R, u8G, u8B]
                for ch in 0..<3 {
                    var s8 = vImage_Buffer(data: chanU8[ch], height: vImagePixelCount(T), width: vImagePixelCount(T), rowBytes: T)
                    let dstRaw = inPtr.advanced(by: ch * inPlaneStride * (inIsF16 ? 2 : 4))
                    var df = vImage_Buffer(data: dstRaw, height: vImagePixelCount(T), width: vImagePixelCount(T), rowBytes: inRowStride * (inIsF16 ? 2 : 4))
                    if inIsF16 {
                        vImageConvert_Planar8toPlanar16F(&s8, &df, vImage_Flags(kvImageDoNotTile))
                    } else {
                        vImageConvert_Planar8toPlanarF(&s8, &df, 1.0, 0.0, vImage_Flags(kvImageDoNotTile))
                    }
                }

                // 3) CoreML 推理
                let (outOpt, predMsg) = predictTile(provider: provider)
                guard let outArr = outOpt else {
                    throw VideoSRError.modelIncompatible("第 \(tileIdx + 1) 块瓦片推理失败：\(predMsg)")
                }
                if predMsg.hasPrefix("fallback"), !cpuFallbackLogged {
                    cpuFallbackLogged = true
                    onLog?("[推理] 硬件推理后端超时/异常，已自动切换 GPU/CPU 备用加速通道，继续跑完剩余帧不卡死")
                }

                let oShape = outArr.shape.map { $0.intValue }
                let oStrides = outArr.strides.map { $0.intValue }
                let outW = oShape.count >= 4 ? oShape[3] : Int((Double(outArr.count / 3)).squareRoot())
                let outH = oShape.count >= 4 ? oShape[2] : outW
                let sC = oStrides.count >= 4 ? oStrides[1] : outW * outH
                let sH = oStrides.count >= 4 ? oStrides[2] : outW
                let sW = oStrides.count >= 4 ? oStrides[3] : 1
                guard outW > 0, outH > 0 else { throw VideoSRError.modelIncompatible("模型输出尺寸异常") }

                let rawOutPtr = outArr.dataPointer
                let destPtr = outBase + (plan.ty0 * outWidth + plan.tx0) * 4
                let destRowBytes = outWidth * 4

                // 4) 非重叠区域直接拼接：Float32 连续 1:1 映射走 vImage SIMD ROI 直写 BGRA；其他映射一次最近邻取样
                if outArr.dataType == .float32 && sW == 1 && plan.unitCopy && !plan.colMap.isEmpty {
                    // 确认实际输出尺寸下映射仍连续
                    var stillUnit = true
                    if plan.tw > 1 {
                        let span = plan.colMap.last! - plan.colMap.first!
                        if span != plan.tw - 1 { stillUnit = false }
                    }
                    if plan.th > 1 && (plan.rowMap.last! - plan.rowMap.first!) != plan.th - 1 { stillUnit = false }
                    if stillUnit {
                        let sy0 = plan.rowMap[0], sx0 = plan.colMap[0]
                        guard sy0 + plan.th <= outH, sx0 + plan.tw <= outW else {
                            // 越界保护：走下面的通用取样
                            gatherCopy(outArr: outArr, rawPtr: rawOutPtr, plan: plan, outW: outW, outH: outH, sC: sC, sH: sH, sW: sW, destPtr: destPtr, destRowBytes: destRowBytes)
                            continueTileProgress(tileIdx: tileIdx, progressStep: progressStep, total: plans.count, onProgress: onProgress)
                            continue
                        }
                        let baseBytes = rawOutPtr
                        var vr = vImage_Buffer(data: baseBytes.advanced(by: (0 * sC + sy0 * sH + sx0) * 4), height: vImagePixelCount(plan.th), width: vImagePixelCount(plan.tw), rowBytes: sH * 4)
                        var vg = vImage_Buffer(data: baseBytes.advanced(by: (1 * sC + sy0 * sH + sx0) * 4), height: vImagePixelCount(plan.th), width: vImagePixelCount(plan.tw), rowBytes: sH * 4)
                        var vb = vImage_Buffer(data: baseBytes.advanced(by: (2 * sC + sy0 * sH + sx0) * 4), height: vImagePixelCount(plan.th), width: vImagePixelCount(plan.tw), rowBytes: sH * 4)
                        var vd = vImage_Buffer(data: destPtr, height: vImagePixelCount(plan.th), width: vImagePixelCount(plan.tw), rowBytes: destRowBytes)
                        _ = maxFloat1.withUnsafeMutableBufferPointer { mp in
                            minFloat0.withUnsafeMutableBufferPointer { np in
                                vImageConvert_PlanarFToBGRX8888(&vb, &vg, &vr, 255, &vd, mp.baseAddress!, np.baseAddress!, vImage_Flags(kvImageDoNotTile))
                            }
                        }
                    } else {
                        gatherCopy(outArr: outArr, rawPtr: rawOutPtr, plan: plan, outW: outW, outH: outH, sC: sC, sH: sH, sW: sW, destPtr: destPtr, destRowBytes: destRowBytes)
                    }
                } else {
                    gatherCopy(outArr: outArr, rawPtr: rawOutPtr, plan: plan, outW: outW, outH: outH, sC: sC, sH: sH, sW: sW, destPtr: destPtr, destRowBytes: destRowBytes)
                }

                continueTileProgress(tileIdx: tileIdx, progressStep: progressStep, total: plans.count, onProgress: onProgress)
            }
        }

        if isCancelled?() == true { throw CancellationError() }

        // 5) 锐度风格柔化（Accelerate SIMD 5x5 高斯 + 原图参考回混）
        let s = min(0.85, max(0, softening))
        if s > 0.001 {
            let need = outWidth * outHeight * 4
            if blurBGRA == nil { blurBGRA = UnsafeMutablePointer<UInt8>.allocate(capacity: need) }
            if srcBGRA == nil { srcBGRA = UnsafeMutablePointer<UInt8>.allocate(capacity: need) }
            if let bb = blurBGRA, let sb = srcBGRA {
                let kernel: [Int16] = [1,4,6,4,1, 4,16,24,16,4, 6,24,36,24,6, 4,16,24,16,4, 1,4,6,4,1]
                outBGRA.withUnsafeMutableBufferPointer { rawP in
                    var srcV = vImage_Buffer(data: rawP.baseAddress, height: vImagePixelCount(outHeight), width: vImagePixelCount(outWidth), rowBytes: outWidth * 4)
                    var blurV = vImage_Buffer(data: bb, height: vImagePixelCount(outHeight), width: vImagePixelCount(outWidth), rowBytes: outWidth * 4)
                    _ = vImageConvolve_ARGB8888(&srcV, &blurV, nil, 0, 0, kernel, 5, 5, 256, nil, vImage_Flags(kvImageDoNotTile | kvImageEdgeExtend))
                }
                bgra.withMemoryRebound(to: UInt8.self, capacity: bytesPerRow * h) { _ in
                    var inV = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: bgra), height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: bytesPerRow)
                    var sV = vImage_Buffer(data: sb, height: vImagePixelCount(outHeight), width: vImagePixelCount(outWidth), rowBytes: outWidth * 4)
                    _ = vImageScale_ARGB8888(&inV, &sV, nil, vImage_Flags(kvImageDoNotTile))
                }
                let wb = Float(0.8 * s), wo = Float(0.35 * s), wr = max(0, 1 - wb - wo)
                outBGRA.withUnsafeMutableBufferPointer { rawP in
                    let rPtr = rawP.baseAddress!
                    DispatchQueue.concurrentPerform(iterations: outHeight) { y in
                        let row = rPtr + y * outWidth * 4
                        let br = bb + y * outWidth * 4
                        let sr = sb + y * outWidth * 4
                        for i in 0..<(outWidth * 4) {
                            let v = wr * Float(row[i]) + wb * Float(br[i]) + wo * Float(sr[i])
                            row[i] = UInt8(min(255, max(0, v + 0.5)))
                        }
                    }
                }
            }
        }

        return outBGRA
    }

    @inline(__always)
    private func continueTileProgress(tileIdx: Int, progressStep: Int, total: Int, onProgress: ((Double) -> Void)?) {
        if tileIdx % progressStep == 0 || tileIdx + 1 == total {
            onProgress?(Double(tileIdx + 1) / Double(max(1, total)))
        }
    }

    private func gatherCopy(outArr: MLMultiArray, rawPtr: UnsafeMutableRawPointer, plan: TilePlan, outW: Int, outH: Int, sC: Int, sH: Int, sW: Int, destPtr: UnsafeMutablePointer<UInt8>, destRowBytes: Int) {
        let tw = plan.tw, th = plan.th
        // 先用 compactF 存放紧凑的 3 平面 Float32 输出块，再统一 SIMD 转 BGRA
        let dstPlanes = compactF

        if outArr.dataType == .float32 {
            let base = rawPtr.bindMemory(to: Float.self, capacity: outArr.count)
            for ch in 0..<3 {
                let plane = dstPlanes + ch * tw * th
                let srcCh = base + ch * sC
                for r in 0..<th {
                    let sy = min(outH - 1, max(0, plan.rowMap[r]))
                    let row = srcCh + sy * sH
                    let outRow = plane + r * tw
                    for c in 0..<tw { outRow[c] = row[min(outW - 1, max(0, plan.colMap[c])) * sW] }
                }
            }
        } else {
            let base = rawPtr.bindMemory(to: Float16.self, capacity: outArr.count)
            for ch in 0..<3 {
                let plane = dstPlanes + ch * tw * th
                let srcCh = base + ch * sC
                for r in 0..<th {
                    let sy = min(outH - 1, max(0, plan.rowMap[r]))
                    let row = srcCh + sy * sH
                    let outRow = plane + r * tw
                    for c in 0..<tw { outRow[c] = Float(row[min(outW - 1, max(0, plan.colMap[c])) * sW]) }
                }
            }
        }

        let pr = dstPlanes
        let pg = dstPlanes + tw * th
        let pb = dstPlanes + 2 * tw * th
        var vr = vImage_Buffer(data: pr, height: vImagePixelCount(th), width: vImagePixelCount(tw), rowBytes: tw * 4)
        var vg = vImage_Buffer(data: pg, height: vImagePixelCount(th), width: vImagePixelCount(tw), rowBytes: tw * 4)
        var vb = vImage_Buffer(data: pb, height: vImagePixelCount(th), width: vImagePixelCount(tw), rowBytes: tw * 4)
        var vd = vImage_Buffer(data: destPtr, height: vImagePixelCount(th), width: vImagePixelCount(tw), rowBytes: destRowBytes)
        var mx: [Float] = [1, 1, 1, 1]
        var mn: [Float] = [0, 0, 0, 0]
        _ = mx.withUnsafeMutableBufferPointer { mp in
            mn.withUnsafeMutableBufferPointer { np in
                vImageConvert_PlanarFToBGRX8888(&vb, &vg, &vr, 255, &vd, mp.baseAddress!, np.baseAddress!, vImage_Flags(kvImageDoNotTile))
            }
        }
    }
}

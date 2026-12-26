import Foundation
import CoreML
import Compression
import os

/// 外部导入模型的持久化记录
struct CustomModelRecord: Codable, Hashable {
    let id: String            // 文件夹内标识（uuid 字符串）
    var title: String
    let fileName: String      // <uuid>.mlmodelc
    let scale: Int
    let tileSize: Int
    let sizeBytes: Int64
    let addedAt: Date
}

enum CustomModelError: LocalizedError {
    case fileTooLarge(Int64)
    case unsupportedFile(String)
    case invalidModel(String)
    case insufficientMemory(Int)
    case zipFailed(String)
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .fileTooLarge(let bytes):
            return "模型体积 \(Self.gb(bytes)) 超过 2GB 上限，无法导入。请选择不超过 2GB 的模型。"
        case .unsupportedFile(let ext):
            return "不支持的模型格式（.\(ext)）。请导入 .mlmodelc、.mlpackage 或包含它们的 .zip 压缩包。"
        case .invalidModel(let reason):
            return "模型无法使用：\(reason)"
        case .insufficientMemory(let availGB):
            return "当前可用内存不足（约 \(availGB)GB），加载这个大模型可能闪退。请关闭后台其他 App 后重试，或换用较小模型。"
        case .zipFailed(let msg):
            return "解压模型包失败：\(msg)"
        case .downloadFailed(let msg):
            return "模型下载失败：\(msg)"
        }
    }

    static func gb(_ bytes: Int64) -> String {
        String(format: "%.2fGB", Double(bytes) / 1_000_000_000.0)
    }
}

/// 外部模型管理：保存到 Documents/CustomModels（可用「文件」App 直接访问，开启文件共享）
final class ModelStore: @unchecked Sendable {
    static let shared = ModelStore()

    /// 2GB 体积上限（十进制 2,000,000,000 字节）
    static let maxModelBytes: Int64 = 2_000_000_000
    private let defaultsKey = "videosr_custom_models_v1"
    private let lock = NSLock()

    private init() {}

    static func formatSize(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1_000_000.0
        if mb >= 1000 { return String(format: "%.2f GB", mb / 1000.0) }
        if mb >= 1 { return String(format: "%.1f MB", mb) }
        return String(format: "%.0f KB", Double(bytes) / 1000.0)
    }

    // MARK: 目录与记录持久化

    var customModelsDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("CustomModels", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    func loadRecords() -> [CustomModelRecord] {
        lock.lock(); defer { lock.unlock() }
        return readRecordsLocked()
    }

    private func readRecordsLocked() -> [CustomModelRecord] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let list = try? JSONDecoder().decode([CustomModelRecord].self, from: data) else { return [] }
        // 过滤磁盘上已被外部删除的模型
        return list.filter { FileManager.default.fileExists(atPath: customModelsDir.appendingPathComponent($0.fileName).path) }
    }

    private func saveRecordsLocked(_ list: [CustomModelRecord]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    func specs() -> [SRModelSpec] {
        loadRecords().map { rec in
            SRModelSpec(
                id: "custom-" + rec.id,
                title: rec.title,
                badge: "自定义",
                detail: "自定义模型 · 倍率 \(rec.scale)× · 瓦片 \(rec.tileSize) · \(Self.formatSize(rec.sizeBytes))",
                scale: rec.scale,
                resource: "",
                weightMB: Self.formatSize(rec.sizeBytes),
                customFileName: rec.fileName,
                tileSize: rec.tileSize,
                preferGPU: true
            )
        }
    }

    // MARK: 导入入口（在后台线程调用）

    /// 从文件 URL 导入（支持 .mlmodelc 目录、.mlpackage 目录、.mlmodel 单文件、.zip 压缩包）
    func importFromFile(_ src: URL) throws -> SRModelSpec {
        lock.lock(); defer { lock.unlock() }
        let accessing = src.startAccessingSecurityScopedResource()
        defer { if accessing { src.stopAccessingSecurityScopedResource() } }

        let ext = src.pathExtension.lowercased()
        let staging = customModelsDir.appendingPathComponent("_import_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.removeItem(at: staging)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        var sourceModel: URL? = nil

        switch ext {
        case "mlmodelc", "mlpackage", "mlmodel":
            let srcSize = Self.directorySize(src)
            guard srcSize <= Self.maxModelBytes else { throw CustomModelError.fileTooLarge(srcSize) }
            let dst = staging.appendingPathComponent("model." + ext)
            try copyItemSafely(src, to: dst)
            sourceModel = dst
        case "zip":
            let extracted = try ZipExtractor.extract(zipURL: src, to: staging, maxBytes: Self.maxModelBytes)
            _ = extracted
            if let found = Self.findModelBundle(in: staging) {
                sourceModel = found
            } else {
                throw CustomModelError.unsupportedFile("zip（包内未找到 .mlmodelc 或 .mlpackage）")
            }
        default:
            // 部分文件管理器可能把包当文件夹导出，若内部含 .mlmodelc 也尝试识别
            if src.hasDirectoryPath || (try? src.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                if let found = Self.findModelBundle(in: src) {
                    sourceModel = found
                }
            }
            if sourceModel == nil {
                throw CustomModelError.unsupportedFile(ext.isEmpty ? "未知" : ext)
            }
        }

        guard let modelSrc = sourceModel else {
            throw CustomModelError.unsupportedFile(ext)
        }

        // 如果是 .mlpackage 或 .mlmodel，先编译成 .mlmodelc
        let compiledBundle: URL
        if modelSrc.pathExtension.lowercased() == "mlmodelc" {
            compiledBundle = modelSrc
        } else {
            do {
                let compiledURL = try MLModel.compileModel(at: modelSrc)
                let localCopy = staging.appendingPathComponent("compiled_\(UUID().uuidString).mlmodelc")
                if FileManager.default.fileExists(atPath: localCopy.path) {
                    try FileManager.default.removeItem(at: localCopy)
                }
                try FileManager.default.copyItem(at: compiledURL, to: localCopy)
                compiledBundle = localCopy
            } catch {
                throw CustomModelError.invalidModel("模型编译失败（\(error.localizedDescription)）。若模型要求较新系统，请升级 iOS 或在 Mac 上重新导出兼容版本。")
            }
        }

        let totalBytes = Self.directorySize(compiledBundle)
        guard totalBytes <= Self.maxModelBytes else { throw CustomModelError.fileTooLarge(totalBytes) }

        // 解析输入输出形状与数据类型，计算放大倍率
        let probed = try Self.probeModel(compiledBundle, totalBytes: totalBytes)

        // 正式落入 CustomModels 目录
        let uuid = UUID().uuidString
        let finalName = "\(uuid).mlmodelc"
        let finalURL = customModelsDir.appendingPathComponent(finalName)
        if FileManager.default.fileExists(atPath: finalURL.path) {
            try FileManager.default.removeItem(at: finalURL)
        }
        try FileManager.default.moveItem(at: compiledBundle, to: finalURL)

        let rawTitle = src.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "_256", with: "")
        let title = String(rawTitle.prefix(28)).isEmpty ? "自定义模型" : String(rawTitle.prefix(28))
        let detailScale = probed.scale
        let detailStr = "自定义模型 · \(detailScale)× · 瓦片 \(probed.tileSize) · \(Self.formatSize(totalBytes))"

        let rec = CustomModelRecord(
            id: uuid,
            title: title,
            fileName: finalName,
            scale: detailScale,
            tileSize: probed.tileSize,
            sizeBytes: totalBytes,
            addedAt: Date()
        )
        var list = readRecordsLocked()
        list.append(rec)
        saveRecordsLocked(list)

        return SRModelSpec(
            id: "custom-" + uuid,
            title: rec.title,
            badge: "自定义",
            detail: detailStr,
            scale: rec.scale,
            resource: "",
            weightMB: Self.formatSize(totalBytes),
            customFileName: finalName,
            tileSize: rec.tileSize,
            preferGPU: true
        )
    }

    /// 从 URL 链接下载模型并导入（限制 2GB）
    func importFromURLString(_ urlText: String) async throws -> SRModelSpec {
        guard let url = URL(string: urlText.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw CustomModelError.downloadFailed("请输入有效的 http(s) 下载链接")
        }

        // 先用 HEAD/响应头预判 Content-Length（部分服务器不支持 HEAD，仅作提前拦截）
        let downloadURL: URL = try await withCheckedThrowingContinuation { cont in
            let task = URLSession.shared.downloadTask(with: url) { tmpURL, response, err in
                if let err = err {
                    cont.resume(throwing: CustomModelError.downloadFailed(err.localizedDescription))
                    return
                }
                guard let tmpURL = tmpURL else {
                    cont.resume(throwing: CustomModelError.downloadFailed("未获取到文件内容"))
                    return
                }
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    cont.resume(throwing: CustomModelError.downloadFailed("服务器返回 HTTP \(http.statusCode)"))
                    return
                }
                let expected = response?.expectedContentLength ?? -1
                if expected > Self.maxModelBytes {
                    cont.resume(throwing: CustomModelError.fileTooLarge(expected))
                    return
                }
                // 保留原扩展名以便后续识别（URLSession 下载文件默认无后缀）
                var dstName = url.lastPathComponent
                if dstName.isEmpty || !dstName.contains(".") {
                    dstName = "model_\(String(UUID().uuidString.prefix(8))).zip"
                }
                let dst = FileManager.default.temporaryDirectory.appendingPathComponent("dl_\(UUID().uuidString)_\(dstName)")
                do {
                    if FileManager.default.fileExists(atPath: dst.path) {
                        try FileManager.default.removeItem(at: dst)
                    }
                    try FileManager.default.moveItem(at: tmpURL, to: dst)
                    cont.resume(returning: dst)
                } catch {
                    cont.resume(throwing: CustomModelError.downloadFailed(error.localizedDescription))
                }
            }
            task.resume()
        }

        defer { try? FileManager.default.removeItem(at: downloadURL) }
        let size = Self.directorySize(downloadURL)
        guard size <= Self.maxModelBytes else { throw CustomModelError.fileTooLarge(size) }

        // downloadTask 默认文件名编码可能导致中文/特殊字符，确保后缀正确
        return try await Task.detached(priority: .userInitiated) { [self] in
            try importFromFile(downloadURL)
        }.value
    }

    func delete(spec: SRModelSpec) {
        guard let fileName = spec.customFileName else { return }
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: customModelsDir.appendingPathComponent(fileName))
        var list = readRecordsLocked()
        list.removeAll { $0.fileName == fileName }
        saveRecordsLocked(list)
    }

    /// 扫描 Documents/CustomModels 下用户通过「文件」App 手动放入但未登记的 .mlmodelc
    func discoverUnlistedFiles() -> [SRModelSpec] {
        lock.lock(); defer { lock.unlock() }
        var list = readRecordsLocked()
        guard let contents = try? FileManager.default.contentsOfDirectory(at: customModelsDir, includingPropertiesForKeys: nil) else { return [] }
        var changed = false
        for item in contents where item.pathExtension.lowercased() == "mlmodelc" {
            let name = item.lastPathComponent
            if list.contains(where: { $0.fileName == name }) { continue }
            let size = Self.directorySize(item)
            guard size <= Self.maxModelBytes else { continue }
            let uuid = (item.deletingPathExtension().lastPathComponent as NSString).lastPathComponent
            guard let probed = try? Self.probeModel(item, totalBytes: size) else { continue }
            let rec = CustomModelRecord(
                id: uuid,
                title: item.deletingPathExtension().lastPathComponent,
                fileName: name,
                scale: probed.scale,
                tileSize: probed.tileSize,
                sizeBytes: size,
                addedAt: Date()
            )
            list.append(rec)
            changed = true
        }
        if changed { saveRecordsLocked(list) }
        return list.map { rec in
            SRModelSpec(
                id: "custom-" + rec.id,
                title: rec.title,
                badge: "自定义",
                detail: "自定义模型 · \(rec.scale)× · 瓦片 \(rec.tileSize) · \(Self.formatSize(rec.sizeBytes))",
                scale: rec.scale,
                resource: "",
                weightMB: Self.formatSize(rec.sizeBytes),
                customFileName: rec.fileName,
                tileSize: rec.tileSize,
                preferGPU: true
            )
        }
    }

    // MARK: 模型探测与内存安全检查

    private struct ProbedInfo {
        let scale: Int
        let tileSize: Int
    }

    private static func probeModel(_ bundleURL: URL, totalBytes: Int64) throws -> ProbedInfo {
        // 大模型预检查当前进程可用内存（iOS 会根据内存压力杀 App）
        let avail = os_proc_available_memory()
        let availGB = Int(avail / 1_000_000_000)
        // 经验阈值：文件 >600MB 的模型运行时通常需要额外激活内存，若可用内存过低提前拦截
        if totalBytes > 600_000_000 && avail > 0 && avail < 1_500_000_000 {
            throw CustomModelError.insufficientMemory(availGB)
        }

        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuOnly   // 探测只用 CPU，避免导入大模型时触发长时间 ANE 编译
        let model: MLModel
        do {
            model = try MLModel(contentsOf: bundleURL, configuration: cfg)
        } catch {
            throw CustomModelError.invalidModel(error.localizedDescription)
        }
        let desc = model.modelDescription

        // 找三维/四维张量输入
        guard let (_, inDesc) = desc.inputDescriptionsByName
            .sorted(by: { $0.key < $1.key })
            .first(where: { $0.value.multiArrayConstraint != nil }),
              let inConstraint = inDesc.multiArrayConstraint else {
            throw CustomModelError.invalidModel("仅支持 MLMultiArray 张量输入的超分模型（暂不支持图片输入型模型）")
        }
        let shape = inConstraint.shape.map { $0.intValue }
        guard shape.count == 4, shape[1] == 3 else {
            throw CustomModelError.invalidModel("输入维度需为 [1,3,H,W] 的 RGB 图像张量（检测到 \(shape)）")
        }
        if shape[2] <= 0 || shape[3] <= 0 {
            // 动态输入尺寸：大模型默认用较小瓦片降低内存峰值
            return ProbedInfo(scale: 4, tileSize: totalBytes > 150_000_000 ? 128 : 256)
        }
        let tile = shape[2]
        guard tile >= 16, tile <= 1024, shape[2] == shape[3] else {
            throw CustomModelError.invalidModel("仅支持正方形瓦片输入模型，当前输入为 \(shape[2])×\(shape[3])")
        }

        // 从输出声明 shape 直接推断倍率（无需跑一次慢速 dummy 推理）
        if let (_, outDesc) = desc.outputDescriptionsByName.sorted(by: { $0.key < $1.key })
            .first(where: { $0.value.multiArrayConstraint != nil }),
           let outShape = outDesc.multiArrayConstraint?.shape.map({ $0.intValue }),
           outShape.count == 4, outShape[2] > 0, outShape[3] > 0 {
            let ratio = Double(outShape[3]) / Double(tile)
            let scale = max(1, Int(ratio.rounded()))
            if abs(ratio - Double(scale)) > 0.05 {
                // 非整数放大倍率：原生输出仍按比例走 targetShortEdge，给一个提示性倍率值
                return ProbedInfo(scale: scale, tileSize: tile)
            }
            return ProbedInfo(scale: scale, tileSize: tile)
        }

        return ProbedInfo(scale: 4, tileSize: tile)
    }

    // MARK: 文件工具

    static func directorySize(_ url: URL) -> Int64 {
        var total: Int64 = 0
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        }
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey]) {
            for case let fileURL as URL in enumerator {
                let rv = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
                if rv?.isDirectory == false {
                    total += Int64(rv?.fileSize ?? 0)
                }
            }
        }
        return total
    }

    private func copyItemSafely(_ src: URL, to dst: URL) throws {
        if FileManager.default.fileExists(atPath: dst.path) {
            try FileManager.default.removeItem(at: dst)
        }
        try FileManager.default.copyItem(at: src, to: dst)
    }

    private static func findModelBundle(in root: URL) -> URL? {
        let fm = FileManager.default
        // 优先 .mlmodelc，其次 .mlpackage；跳过隐藏目录
        for ext in ["mlmodelc", "mlpackage"] {
            if let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) {
                for case let item as URL in enumerator {
                    let comps = item.pathComponents
                    if comps.contains("__MACOSX") || item.lastPathComponent.hasPrefix(".") { continue }
                    if item.pathExtension.lowercased() == ext {
                        enumerator.skipDescendants()
                        return item
                    }
                }
            }
        }
        return nil
    }
}

// MARK: - 零依赖 ZIP 解压（支持 Stored 0 / Deflate 8，防目录穿越，带 2GB 炸弹保护）

enum ZipExtractor {
    private static func u16(_ d: UnsafePointer<UInt8>, _ o: Int) -> UInt16 {
        UInt16(d[o]) | (UInt16(d[o + 1]) << 8)
    }
    private static func u32(_ d: UnsafePointer<UInt8>, _ o: Int) -> UInt32 {
        UInt32(d[o]) | (UInt32(d[o + 1]) << 8) | (UInt32(d[o + 2]) << 16) | (UInt32(d[o + 3]) << 24)
    }

    static func extract(zipURL: URL, to destDir: URL, maxBytes: Int64) throws -> [URL] {
        guard let mapped = try? Data(contentsOf: zipURL, options: [.mappedIfSafe]),
              mapped.count >= 22 else {
            throw CustomModelError.zipFailed("无法读取 zip 文件")
        }
        return try mapped.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [URL] in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                throw CustomModelError.zipFailed("zip 数据为空")
            }
            let count = mapped.count
            // 从尾部搜索 End of Central Directory
            let searchStart = max(0, count - 65_557)
            var eocd: Int = -1
            if count >= 22 {
                var i = count - 22
                while i >= searchStart {
                    if u32(base, i) == 0x06054b50 {
                        eocd = i
                        break
                    }
                    i -= 1
                }
            }
            guard eocd >= 0 else { throw CustomModelError.zipFailed("不是有效的 ZIP 文件（未找到目录结尾记录）") }

            let entryCount = Int(u16(base, eocd + 10))
            let cdSize = Int(u32(base, eocd + 12))
            let cdOffset = Int(u32(base, eocd + 16))
            if entryCount == 0xFFFF || cdOffset < 0 || cdOffset + cdSize > count {
                throw CustomModelError.zipFailed("暂不支持 ZIP64 或目录损坏的包")
            }

            struct Entry {
                let name: String
                let method: UInt16
                let compSize: Int
                let uncompSize: Int
                let localOffset: Int
            }
            var entries: [Entry] = []
            var totalUncomp: Int64 = 0
            var pos = cdOffset
            for _ in 0..<entryCount {
                guard pos + 46 <= count, u32(base, pos) == 0x02014b50 else {
                    throw CustomModelError.zipFailed("ZIP 目录项损坏")
                }
                let method = u16(base, pos + 10)
                let compSize = Int(u32(base, pos + 20))
                let uncompSize = Int(u32(base, pos + 24))
                let nameLen = Int(u16(base, pos + 28))
                let extraLen = Int(u16(base, pos + 30))
                let commentLen = Int(u16(base, pos + 32))
                let localOff = Int(u32(base, pos + 42))
                guard pos + 46 + nameLen <= count else { throw CustomModelError.zipFailed("文件名越界") }
                let nameData = Data(bytes: base + pos + 46, count: nameLen)
                let name = String(data: nameData, encoding: .utf8)
                    ?? String(data: nameData, encoding: .isoLatin1) ?? "file"
                pos += 46 + nameLen + extraLen + commentLen

                // 过滤 macOS 资源叉垃圾文件与目录
                if name.hasSuffix("/") || name.hasPrefix("__MACOSX/") || name.contains("/.") || name.hasPrefix(".") { continue }
                if name.split(separator: "/").contains("..") {
                    throw CustomModelError.zipFailed("压缩包包含非法路径（疑似目录穿越），已拒绝解压")
                }
                totalUncomp += Int64(uncompSize)
                guard totalUncomp <= maxBytes else { throw CustomModelError.fileTooLarge(totalUncomp) }
                entries.append(Entry(name: name, method: method, compSize: compSize, uncompSize: uncompSize, localOffset: localOff))
            }

            var writtenURLs: [URL] = []
            let fm = FileManager.default
            for e in entries {
                guard e.localOffset >= 0, e.localOffset + 30 <= count, u32(base, e.localOffset) == 0x04034b50 else {
                    throw CustomModelError.zipFailed("本地文件头损坏")
                }
                let lNameLen = Int(u16(base, e.localOffset + 26))
                let lExtraLen = Int(u16(base, e.localOffset + 28))
                let dataStart = e.localOffset + 30 + lNameLen + lExtraLen
                guard dataStart + e.compSize <= count else { throw CustomModelError.zipFailed("文件数据越界") }

                let outURL = destDir.appendingPathComponent(e.name)
                try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard fm.createFile(atPath: outURL.path, contents: nil) else {
                    throw CustomModelError.zipFailed("无法创建目标文件 \(e.name)")
                }
                let handle = try FileHandle(forWritingTo: outURL)
                defer { try? handle.close() }

                if e.method == 0 {
                    try handle.write(contentsOf: Data(bytes: base + dataStart, count: e.compSize))
                } else if e.method == 8 {
                    try inflateRaw(src: base + dataStart, srcSize: e.compSize, expectedSize: e.uncompSize, handle: handle)
                } else {
                    throw CustomModelError.zipFailed("暂不支持的压缩算法 method=\(e.method)")
                }
                writtenURLs.append(outURL)
            }
            return writtenURLs
        }
    }

    private static func inflateRaw(src: UnsafePointer<UInt8>, srcSize: Int, expectedSize: Int, handle: FileHandle) throws {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer {
            compression_stream_destroy(stream)
            stream.deallocate()
        }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) != COMPRESSION_STATUS_ERROR else {
            throw CustomModelError.zipFailed("解压器初始化失败")
        }
        stream.pointee.src_ptr = src
        stream.pointee.src_size = srcSize

        let outCap = 262_144
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: outCap)
        defer { outBuf.deallocate() }

        var producedTotal = 0
        while true {
            stream.pointee.dst_ptr = outBuf
            stream.pointee.dst_size = outCap
            let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            let produced = outCap - Int(stream.pointee.dst_size)
            if produced > 0 {
                try handle.write(contentsOf: Data(bytes: outBuf, count: produced))
                producedTotal += produced
            }
            if status == COMPRESSION_STATUS_END { break }
            if status == COMPRESSION_STATUS_ERROR {
                throw CustomModelError.zipFailed("Deflate 解压数据损坏")
            }
            if produced == 0 && stream.pointee.src_size == 0 {
                break
            }
            if producedTotal > expectedSize + 65_536 && expectedSize > 0 {
                throw CustomModelError.zipFailed("解压后大小异常")
            }
        }
    }
}

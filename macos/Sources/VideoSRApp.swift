import SwiftUI
import AppKit
import UniformTypeIdentifiers
import CoreML
import AVKit

// MARK: - 模型与分辨率选项

struct SRModelOption: Identifiable, Hashable {
    let id: String
    let title: String
    let scaleLabel: String
    let badge: String
    let detail: String
    let scale: Int
    var customPath: String? = nil
    var tile: Int = 256
    var inKey: String = ""
    var outKey: String = ""

    static let all: [SRModelOption] = [
        SRModelOption(id: "general-4x", title: "通用高清（视频专属）", scaleLabel: "4x", badge: "视频专属", detail: "视频超分专属推荐：适合真人、风景和日常视频，速度与画质均衡", scale: 4),
        SRModelOption(id: "swinir-m-4x", title: "SwinIR-M 照片纹理专属", scaleLabel: "4x", badge: "图片专属", detail: "Transformer 局部纹理精修，人像/实景照片质感与细节放大专属模型（精修较慢）", scale: 4),
        SRModelOption(id: "x4plus-anime-4x", title: "动漫线条专属 6B", scaleLabel: "4x", badge: "动漫专属", detail: "二次元动画与插画专属：色块干净、线条锐利，体积仅 8.7MB", scale: 4),
        SRModelOption(id: "x2plus-2x", title: "高画质均衡", scaleLabel: "2x", badge: "", detail: "23 层完整残差网络，细节自然，适合中长视频", scale: 2),
        SRModelOption(id: "x4plus-4x", title: "极致精修", scaleLabel: "4x", badge: "", detail: "官方最高画质模型，细节最丰富，速度较慢（适合短片精修）", scale: 4),
        SRModelOption(id: "drct-webphoto-4x", title: "DRCT-L 写实精修（大模型）", scaleLabel: "4x", badge: "大模型", detail: "2700 万参数 Transformer，真实纹理出色，走 GPU 加速", scale: 4, tile: 128),
    ]
}

struct CustomModelMeta: Codable {
    let id: String
    let title: String
    let scale: Int
    let tile: Int
    let fileName: String
    let bytes: Int64
    var inKey: String? = nil
    var outKey: String? = nil
}

struct ResolutionOption: Identifiable, Hashable {
    let id: String
    let title: String
    let shortEdge: Int   // 输出短边像素；0 表示模型原生输出
    static let all: [ResolutionOption] = [
        ResolutionOption(id: "720", title: "720P", shortEdge: 720),
        ResolutionOption(id: "1080", title: "1080P", shortEdge: 1080),
        ResolutionOption(id: "2k", title: "2K", shortEdge: 1440),
        ResolutionOption(id: "4k", title: "4K", shortEdge: 2160),
        ResolutionOption(id: "native", title: "模型原生", shortEdge: 0),
    ]
}

struct DurationOption: Identifiable, Hashable {
    let id: String
    let title: String
    let seconds: Double
    static let all: [DurationOption] = [
        DurationOption(id: "0", title: "完整视频", seconds: 0),
        DurationOption(id: "3", title: "前 3 秒", seconds: 3),
        DurationOption(id: "5", title: "前 5 秒", seconds: 5),
        DurationOption(id: "10", title: "前 10 秒", seconds: 10),
    ]
}

// MARK: - 视图模型

final class VideoSRViewModel: ObservableObject {
    @Published var inputURL: URL? = nil
    @Published var inputFileSize: String = ""
    @Published var videoThumb: NSImage? = nil

    @Published var selectedModel: SRModelOption = SRModelOption.all[0]
    @Published var customModels: [SRModelOption] = []
    @Published var isImportingModel: Bool = false
    var allModels: [SRModelOption] { SRModelOption.all + customModels }

    static let maxCustomBytes: Int64 = 2_000_000_000 // 2GB

    var customModelsDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VideoSR/CustomModels", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    func loadCustomModels() {
        guard let data = UserDefaults.standard.data(forKey: "mac_custom_models_v1"),
              let list = try? JSONDecoder().decode([CustomModelMeta].self, from: data) else {
            customModels = []
            return
        }
        customModels = list.compactMap { m in
            let url = customModelsDir.appendingPathComponent(m.fileName)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let detail = "自定义模型 · 倍率 \(m.scale)× · 瓦片 \(m.tile) · \(formatBytes(m.bytes))"
            return SRModelOption(id: "custom-" + m.id, title: m.title, scaleLabel: "\(m.scale)x", badge: "自定义",
                                 detail: detail, scale: m.scale, customPath: url.path, tile: m.tile,
                                 inKey: m.inKey ?? "", outKey: m.outKey ?? "")
        }
    }

    private func saveCustomMetas(_ list: [CustomModelMeta]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: "mac_custom_models_v1")
        }
    }

    private func formatBytes(_ b: Int64) -> String {
        if b >= 1_000_000_000 { return String(format: "%.2f GB", Double(b)/1e9) }
        return String(format: "%.1f MB", Double(b)/1e6)
    }

    private static func folderSize(_ url: URL) -> Int64 {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        var total: Int64 = 0
        if let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey]) {
            for case let u as URL in en {
                let rv = try? u.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
                if rv?.isDirectory == false { total += Int64(rv?.fileSize ?? 0) }
            }
        }
        return total
    }

    func importModelPanel() {
        guard !isImportingModel else { return }
        showModelImporter = true
    }

    func importCustomModel(from src: URL) {
        guard !isImportingModel else { return }
        isImportingModel = true
        appendLog("开始导入外部模型：\(src.lastPathComponent)")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let opt = try self.performImport(src: src)
                DispatchQueue.main.async {
                    self.isImportingModel = false
                    self.loadCustomModels()
                    if let found = self.customModels.first(where: { $0.id == opt.id }) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) { self.selectedModel = found }
                    }
                    self.appendLog("外部模型导入成功：\(opt.title)")
                    self.showBanner("模型导入成功：\(opt.title)", isError: false)
                }
            } catch {
                DispatchQueue.main.async {
                    self.isImportingModel = false
                    self.appendLog("外部模型导入失败：\(error.localizedDescription)")
                    self.showBanner("模型导入失败：\(error.localizedDescription)", isError: true)
                }
            }
        }
    }

    private func performImport(src: URL) throws -> SRModelOption {
        let fm = FileManager.default
        let srcBytes = Self.folderSize(src)
        guard srcBytes <= Self.maxCustomBytes else {
            throw NSError(domain: "VideoSR", code: 2, userInfo: [NSLocalizedDescriptionKey: "模型体积 \(formatBytes(srcBytes)) 超过 2GB 上限"])
        }
        let stage = customModelsDir.appendingPathComponent("_import_\(UUID().uuidString)", isDirectory: true)
        try? fm.removeItem(at: stage)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }

        var modelBundle: URL? = nil
        let ext = src.pathExtension.lowercased()
        if ext == "zip" {
            let unzipDir = stage.appendingPathComponent("unzipped", isDirectory: true)
            try fm.createDirectory(at: unzipDir, withIntermediateDirectories: true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = ["-x", "-k", src.path, unzipDir.path]
            try p.run(); p.waitUntilExit()
            guard p.terminationStatus == 0 else {
                throw NSError(domain: "VideoSR", code: 3, userInfo: [NSLocalizedDescriptionKey: "解压 zip 失败"])
            }
            modelBundle = findBundle(in: unzipDir)
            if modelBundle == nil {
                throw NSError(domain: "VideoSR", code: 4, userInfo: [NSLocalizedDescriptionKey: "zip 内未找到 .mlmodelc 或 .mlpackage"])
            }
        } else {
            let dst = stage.appendingPathComponent(src.lastPathComponent)
            try fm.copyItem(at: src, to: dst)
            modelBundle = dst
        }

        guard let mb = modelBundle else { throw NSError(domain: "VideoSR", code: 5, userInfo: [NSLocalizedDescriptionKey: "未找到有效模型文件"]) }
        let finalBundle: URL
        if mb.pathExtension.lowercased() == "mlmodelc" {
            finalBundle = mb
        } else {
            let compDir = stage.appendingPathComponent("compiled", isDirectory: true)
            try fm.createDirectory(at: compDir, withIntermediateDirectories: true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            p.arguments = ["coremlcompiler", "compile", mb.path, compDir.path, "--platform", "macOS", "--deployment-target", "14.0"]
            let errPipe = Pipe(); p.standardError = errPipe
            try p.run(); p.waitUntilExit()
            guard p.terminationStatus == 0, let found = findBundle(in: compDir) else {
                throw NSError(domain: "VideoSR", code: 6, userInfo: [NSLocalizedDescriptionKey: "CoreML 模型编译失败"])
            }
            finalBundle = found
        }

        let totalBytes = Self.folderSize(finalBundle)
        guard totalBytes <= Self.maxCustomBytes else {
            throw NSError(domain: "VideoSR", code: 7, userInfo: [NSLocalizedDescriptionKey: "模型体积 \(formatBytes(totalBytes)) 超过 2GB 上限"])
        }

        // 用 CoreML 读取模型结构自动识别输入瓦片与放大倍率
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuAndGPU
        let m = try MLModel(contentsOf: finalBundle, configuration: cfg)
        let desc = m.modelDescription
        let sortedIns = desc.inputDescriptionsByName.sorted(by: { $0.key < $1.key })
        guard let (inNameKey, inDesc) = sortedIns.first(where: { $0.value.multiArrayConstraint != nil }),
              let inC = inDesc.multiArrayConstraint else {
            throw NSError(domain: "VideoSR", code: 8, userInfo: [NSLocalizedDescriptionKey: "仅支持张量输入的 CoreML 超分模型"])
        }
        let sh = inC.shape.map { $0.intValue }
        guard sh.count == 4, sh[1] == 3 else {
            throw NSError(domain: "VideoSR", code: 9, userInfo: [NSLocalizedDescriptionKey: "输入需为 [1,3,H,W] RGB 张量"])
        }
        let tile = sh[2] > 0 ? sh[2] : (totalBytes > 150_000_000 ? 128 : 256)
        var scale = 4
        let sortedOuts = desc.outputDescriptionsByName.sorted(by: { $0.key < $1.key })
        let outNameKey = sortedOuts.first(where: { $0.value.multiArrayConstraint != nil })?.key ?? desc.outputDescriptionsByName.keys.sorted().first ?? ""
        if let (_, outDesc) = sortedOuts.first(where: { $0.value.multiArrayConstraint != nil }),
           let osh = outDesc.multiArrayConstraint?.shape.map({ $0.intValue }), osh.count == 4, osh[3] > 0, tile > 0 {
            scale = max(1, Int((Double(osh[3]) / Double(tile)).rounded()))
        }

        let uuid = UUID().uuidString
        let fileName = "\(uuid).mlmodelc"
        let finalDest = customModelsDir.appendingPathComponent(fileName)
        try fm.moveItem(at: finalBundle, to: finalDest)

        let rawTitle = src.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_256", with: "")
        let title = String(rawTitle.prefix(30))
        let meta = CustomModelMeta(id: uuid, title: title.isEmpty ? "自定义模型" : title, scale: scale, tile: tile, fileName: fileName, bytes: totalBytes, inKey: inNameKey, outKey: outNameKey)
        var list: [CustomModelMeta] = []
        if let data = UserDefaults.standard.data(forKey: "mac_custom_models_v1") {
            list = (try? JSONDecoder().decode([CustomModelMeta].self, from: data)) ?? []
        }
        list.append(meta)
        saveCustomMetas(list)
        return SRModelOption(id: "custom-" + uuid, title: meta.title, scaleLabel: "\(scale)x", badge: "自定义", detail: "", scale: scale, customPath: finalDest.path, tile: tile, inKey: inNameKey, outKey: outNameKey)
    }

    private func findBundle(in root: URL) -> URL? {
        for ext in ["mlmodelc", "mlpackage"] {
            if let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
                for case let u as URL in en {
                    if u.pathComponents.contains("__MACOSX") || u.lastPathComponent.hasPrefix(".") { continue }
                    if u.pathExtension.lowercased() == ext { en.skipDescendants(); return u }
                }
            }
        }
        return nil
    }

    func deleteCustomModel(_ opt: SRModelOption) {
        guard let path = opt.customPath else { return }
        try? FileManager.default.removeItem(atPath: path)
        let uuid = String(opt.id.dropFirst("custom-".count))
        var list: [CustomModelMeta] = []
        if let data = UserDefaults.standard.data(forKey: "mac_custom_models_v1") {
            list = (try? JSONDecoder().decode([CustomModelMeta].self, from: data)) ?? []
        }
        list.removeAll { $0.id == uuid }
        saveCustomMetas(list)
        loadCustomModels()
        if selectedModel.id == opt.id { selectedModel = SRModelOption.all[0] }
    }
    @Published var selectedDuration: DurationOption = DurationOption.all[0]
    @Published var shortEdge: Int = 1080 { didSet { UserDefaults.standard.set(shortEdge, forKey: "mac_short_edge_v124") } }
    var selectedRes: ResolutionOption {
        get {
            if shortEdge == 0 { return ResolutionOption.all.first(where: { $0.id == "native" })! }
            if let p = ResolutionOption.all.first(where: { $0.shortEdge == shortEdge && $0.id != "native" }) { return p }
            return ResolutionOption(id: "custom_\(shortEdge)", title: "\(shortEdge)P", shortEdge: shortEdge)
        }
        set { shortEdge = newValue.shortEdge }
    }
    @Published var sharpnessIdx: Int = (UserDefaults.standard.object(forKey: "mac_sharpness_idx") as? Int) ?? 1 {
        didSet { UserDefaults.standard.set(sharpnessIdx, forKey: "mac_sharpness_idx") }
    }
    @Published var sourceW: Int = 1920
    @Published var sourceH: Int = 1080
    @Published var showLog: Bool = false
    private var lastResTag: String = "1080P"

    var estimatedOut: (Int, Int) {
        if selectedRes.shortEdge == 0 { return (sourceW * selectedModel.scale, sourceH * selectedModel.scale) }
        let minSide = Double(max(1, min(sourceW, sourceH)))
        let f = Double(selectedRes.shortEdge) / minSide
        return (Int((Double(sourceW) * f).rounded()) & ~1, Int((Double(sourceH) * f).rounded()) & ~1)
    }

    @Published var isRunning: Bool = false
    @Published var isTargeted: Bool = false
    @Published var progress: Double = 0.0
    @Published var stage: String = "等待视频"
    @Published var frameCurrent: Int = 0
    @Published var frameTotal: Int = 0
    @Published var fps: Double = 0.0
    @Published var frameMs: Double = 0.0
    @Published var eta: Double = 0.0
    @Published var elapsed: Double = 0.0
    @Published var outRes: String = "-"
    @Published var modelLabel: String = ""

    @Published var origImage: NSImage? = nil
    @Published var srImage: NSImage? = nil
    @Published var cropOrigImage: NSImage? = nil
    @Published var cropSrImage: NSImage? = nil
    @Published var previewFrame: Int = 0
    @Published var previewMode: Int = 0 // 0 = 滑块对比, 1 = 1:1 细节, 2 = 双图并排, 3 = 视频预览

    @Published var logs: [String] = []
    @Published var statusBanner: String = ""
    @Published var bannerIsError: Bool = false
    @Published var desktopOutputURL: URL? = nil

    private var process: Process?
    private var outPipeRef: Pipe?
    private var errPipeRef: Pipe?
    private var tempDir: URL?
    private var workPreviewDir: URL?
    private var rawOutputURL: URL?
    private var stdoutBuffer = Data()
    private var stderrBuffer = Data()
    private var didReceiveDone = false
    private var cancelledByUser = false
    private var lastPreviewApplyTime: CFAbsoluteTime = 0
    private var pendingPreview: [String: Any]? = nil
    private let lock = NSLock()
    private var lastActivityAt = Date()
    private var activityWatchdog: DispatchSourceTimer? = nil
    private var processExited = false
    private var stdoutEOF = false
    private var stderrEOF = false
    private var finalExitCode: Int32 = 0

    private var ffmpegPath: String { MacEngineSupport.resolveFFmpeg() }

    func appendLog(_ text: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let stamp = formatter.string(from: Date())
        DispatchQueue.main.async {
            for line in text.components(separatedBy: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                self.logs.append("[\(stamp)] \(line)")
            }
            if self.logs.count > 1200 {
                self.logs.removeFirst(self.logs.count - 1200)
            }
        }
    }

    @Published var showVideoImporter = false
    @Published var showModelImporter = false

    func selectVideoPanel() {
        // 使用 SwiftUI .fileImporter（系统托管非阻塞面板），避免 NSOpenPanel.runModal 在 SwiftUI 中的模态冲突崩溃
        showVideoImporter = true
    }

    func restoreLastSession() {
        let ud = UserDefaults.standard
        if let mid = ud.string(forKey: "mac_last_model_id"), let m = allModels.first(where: { $0.id == mid }) {
            selectedModel = m
        }
        if !ud.bool(forKey: "mac_defaults_v124") {
            ud.set(true, forKey: "mac_defaults_v124")
            shortEdge = 1080
            selectedDuration = DurationOption.all.first(where: { $0.seconds == 0 })!
            ud.set(0.0, forKey: "mac_last_dur_sec")
        } else {
            if ud.object(forKey: "mac_short_edge_v124") != nil {
                shortEdge = ud.integer(forKey: "mac_short_edge_v124")
            }
            if ud.object(forKey: "mac_last_dur_sec") != nil {
                let sec = ud.double(forKey: "mac_last_dur_sec")
                if let d = DurationOption.all.first(where: { $0.seconds == sec }) { selectedDuration = d }
            }
        }
        if inputURL == nil, let p = ud.string(forKey: "mac_last_input_path"),
           FileManager.default.fileExists(atPath: p) {
            setInput(URL(fileURLWithPath: p))
        }
    }

    func setInput(_ url: URL) {
        guard !isRunning else { return }
        let validExts = ["mp4", "mov", "mkv", "avi", "m4v", "webm", "mts", "m2ts", "ts", "flv", "wmv", "3gp"]
        guard validExts.contains(url.pathExtension.lowercased()) else {
            showBanner("请拖入视频文件（mp4 / mov / mkv / avi 等）", isError: true)
            return
        }
        inputURL = url
        UserDefaults.standard.set(url.path, forKey: "mac_last_input_path")
        statusBanner = ""
        desktopOutputURL = nil
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int64 {
            inputFileSize = String(format: "%.1f MB", Double(size) / 1024.0 / 1024.0)
        } else {
            inputFileSize = ""
        }
        stage = "已就绪，点击开始超分"
        appendLog("已选择视频：\(url.path)")
        extractThumbnail(url)
        probeInputSize(url)
    }

    private func probeInputSize(_ url: URL) {
        let fp = ffmpegPath
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: fp)
            p.arguments = ["-hide_banner", "-i", url.path]
            let pipe = Pipe(); p.standardError = pipe; p.standardOutput = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
            let txt = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            if let range = txt.range(of: "Video:[^\\n]*?([0-9]{2,5})x([0-9]{2,5})", options: .regularExpression) {
                let nums = String(txt[range]).components(separatedBy: CharacterSet.decimalDigits.inverted).filter { !$0.isEmpty }
                if nums.count >= 2, let w = Int(nums[nums.count - 2]), let h = Int(nums[nums.count - 1]) {
                    DispatchQueue.main.async { self?.sourceW = w; self?.sourceH = h }
                }
            }
        }
    }

    private func extractThumbnail(_ url: URL) {
        videoThumb = nil
        guard FileManager.default.fileExists(atPath: ffmpegPath) else { return }
        let thumbURL = FileManager.default.temporaryDirectory.appendingPathComponent("videosr_thumb_\(UUID().uuidString).jpg")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: self?.ffmpegPath ?? "/Users/zhy/.local/bin/ffmpeg")
            p.arguments = ["-y", "-v", "error", "-i", url.path, "-frames:v", "1", "-vf", "scale=640:-2", thumbURL.path]
            try? p.run()
            p.waitUntilExit()
            if let img = NSImage(contentsOfFile: thumbURL.path) {
                DispatchQueue.main.async {
                    if self?.inputURL == url {
                        self?.videoThumb = img
                    }
                }
            }
            try? FileManager.default.removeItem(at: thumbURL)
        }
    }

    func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard !isRunning else { return false }
        for provider in providers {
            if provider.canLoadObject(ofClass: URL.self) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url = url {
                        DispatchQueue.main.async { self.setInput(url) }
                    }
                }
                return true
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    var url: URL? = nil
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else if let str = item as? String {
                        url = URL(string: str) ?? URL(fileURLWithPath: str)
                    } else if let u = item as? URL {
                        url = u
                    }
                    if let u = url {
                        DispatchQueue.main.async { self.setInput(u) }
                    }
                }
                return true
            }
        }
        return false
    }

    func start() {
        guard let input = inputURL, !isRunning else { return }
        cancelledByUser = false
        didReceiveDone = false
        processExited = false
        stdoutEOF = false
        stderrEOF = false
        finalExitCode = 0
        stdoutBuffer = Data()
        stderrBuffer = Data()
        lastActivityAt = Date()
        desktopOutputURL = nil
        statusBanner = ""
        progress = 0
        frameCurrent = 0
        frameTotal = 0
        fps = 0
        eta = 0
        elapsed = 0
        origImage = nil; srImage = nil; cropOrigImage = nil; cropSrImage = nil
        previewFrame = 0

        guard let resources = Bundle.main.resourceURL else {
            showBanner("找不到 App 资源目录", isError: true)
            return
        }
        let runtimeDir = resources.appendingPathComponent("runtime")
        let pythonBin = runtimeDir.appendingPathComponent("bin/python3")
        let scriptURL = resources.appendingPathComponent("engine/sr_worker.py")
        guard FileManager.default.fileExists(atPath: pythonBin.path) else {
            showBanner("内置 Python 运行时不存在：\(pythonBin.path)", isError: true)
            return
        }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("VideoSR_\(UUID().uuidString)")
        let prev = tmp.appendingPathComponent("preview")
        try? FileManager.default.createDirectory(at: prev, withIntermediateDirectories: true)
        let baseName = input.deletingPathExtension().lastPathComponent
        lastResTag = selectedRes.shortEdge == 0 ? selectedModel.scaleLabel : "\(selectedRes.shortEdge)P"
        let rawOut = tmp.appendingPathComponent("\(baseName)_AI超分_\(lastResTag).mp4")
        tempDir = tmp
        workPreviewDir = prev
        rawOutputURL = rawOut

        stage = "正在加载模型…"
        UserDefaults.standard.set(selectedModel.id, forKey: "mac_last_model_id")
        UserDefaults.standard.set(shortEdge, forKey: "mac_short_edge_v124")
        UserDefaults.standard.set(selectedDuration.seconds, forKey: "mac_last_dur_sec")
        isRunning = true
        appendLog("========== 开始任务 ==========")
        appendLog("模型：\(selectedModel.title)，输出分辨率：\(selectedRes.title)，处理范围：\(selectedDuration.title)")

        let p = Process()
        p.executableURL = pythonBin
        var pArgs = [
            scriptURL.path,
            "--input", input.path,
            "--output", rawOut.path,
            "--workdir", prev.path,
            "--model", selectedModel.id,
            "--max-duration", String(selectedDuration.seconds),
            "--preview-interval", "8",
            "--out-short-edge", String(selectedRes.shortEdge),
            "--softening", String([0.65, 0.35, 0.0][max(0, min(2, sharpnessIdx))]),
        ]
        if let cPath = selectedModel.customPath {
            pArgs += ["--model-path", cPath, "--model-scale", String(selectedModel.scale),
                      "--model-tile", String(selectedModel.tile), "--model-label", selectedModel.title]
            if !selectedModel.inKey.isEmpty { pArgs += ["--in-key", selectedModel.inKey] }
            if !selectedModel.outKey.isEmpty { pArgs += ["--out-key", selectedModel.outKey] }
        }
        if UserDefaults.standard.bool(forKey: "mac_cpu_only") { pArgs.append("--cpu-only") }
        p.arguments = pArgs
        var env = ProcessInfo.processInfo.environment
        env["PYTHONHOME"] = runtimeDir.path
        env["PYTHONNOUSERSITE"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        env["VIDEOSR_FFMPEG"] = ffmpegPath
        p.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        self.outPipeRef = outPipe
        self.errPipeRef = errPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        process = p

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            guard let self = self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            if data.isEmpty {
                self.stdoutEOF = true
                self.finishIfReady()
                return
            }
            self.lastActivityAt = Date()
            self.stdoutBuffer.append(data)
            if self.stdoutBuffer.count > 4_194_304 { self.stdoutBuffer.removeFirst(self.stdoutBuffer.count - 1_048_576) }
            while let range = self.stdoutBuffer.range(of: Data([0x0A])) {
                let lineData = self.stdoutBuffer.subdata(in: 0..<range.lowerBound)
                self.stdoutBuffer.removeSubrange(0...range.lowerBound)
                if let line = String(data: lineData, encoding: .utf8) {
                    self.handleStdoutLine(line)
                }
            }
        }

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            guard let self = self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            if data.isEmpty {
                self.stderrEOF = true
                self.finishIfReady()
                return
            }
            self.stderrBuffer.append(data)
            self.lastActivityAt = Date()
            if self.stderrBuffer.count > 4_194_304 { self.stderrBuffer.removeFirst(self.stderrBuffer.count - 1_048_576) }
            while let range = self.stderrBuffer.range(of: Data([0x0A])) {
                let lineData = self.stderrBuffer.subdata(in: 0..<range.lowerBound)
                self.stderrBuffer.removeSubrange(0...range.lowerBound)
                if let line = String(data: lineData, encoding: .utf8) {
                    self.appendLog(line)
                }
            }
        }

        p.terminationHandler = { [weak self] proc in
            guard let self = self else { return }
            self.lock.lock()
            self.processExited = true
            self.finalExitCode = proc.terminationStatus
            self.lock.unlock()
            // 给管道读取回调极短时间排空剩余数据
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                self.lock.lock()
                self.stdoutEOF = true
                self.stderrEOF = true
                self.lock.unlock()
            }
            self.finishIfReady()
        }

        do {
            try p.run()
            startActivityWatchdog()
            appendLog("Python 推理进程已启动 (PID: \(p.processIdentifier))，设备：\(UserDefaults.standard.bool(forKey: "mac_cpu_only") ? "稳定 CPU 模式" : "Apple 神经网络引擎 (CoreML ANE)")，ffmpeg：\(ffmpegPath)")
        } catch {
            isRunning = false
            showBanner("启动推理进程失败：\(error.localizedDescription)", isError: true)
            appendLog("启动失败：\(error.localizedDescription)")
        }
    }

    private func finishIfReady() {
        guard processExited, stdoutEOF, stderrEOF else { return }
        DispatchQueue.main.async {
            guard self.isRunning else { return }
            self.isRunning = false
            self.stopActivityWatchdog()
            self.outPipeRef?.fileHandleForReading.readabilityHandler = nil
            self.errPipeRef?.fileHandleForReading.readabilityHandler = nil
            self.outPipeRef = nil
            self.errPipeRef = nil
            self.process = nil
            if self.cancelledByUser {
                self.stage = "已取消"
                self.showBanner("已取消任务，临时文件已清理", isError: false)
            } else if self.didReceiveDone, self.finalExitCode == 0 {
                self.progress = 100
                self.copyResultToDesktop()
            } else {
                self.stage = "出错停止 (退出码 \(self.finalExitCode))"
                self.showBanner("处理失败，请查看下方实时日志中的报错信息", isError: true)
            }
        }
    }

    private func startActivityWatchdog() {
        stopActivityWatchdog()
        lastActivityAt = Date()
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 5.0, repeating: 5.0, leeway: .seconds(1))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = self.isRunning && !self.processExited
            let idleSec = Date().timeIntervalSince(self.lastActivityAt)
            self.lock.unlock()
            if active && idleSec > 150.0 {
                self.stopActivityWatchdog()
                self.appendLog("稳定性看门狗：子进程超过 150 秒无任何进展输出，已自动终止防止永久卡死（可重试或开启稳定 CPU 模式）")
                self.lock.lock()
                let p = self.process
                self.lock.unlock()
                if let p, p.isRunning {
                    let pid = p.processIdentifier
                    p.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) { [weak p] in
                        if let p, p.isRunning { kill(pid, SIGKILL) }
                    }
                }
            }
        }
        t.resume()
        activityWatchdog = t
    }

    private func stopActivityWatchdog() {
        activityWatchdog?.cancel()
        activityWatchdog = nil
    }

    func cancel() {
        guard isRunning else { return }
        cancelledByUser = true
        stopActivityWatchdog()
        appendLog("用户请求取消任务，正在终止子进程…")
        if let p = process {
            let pid = p.processIdentifier
            p.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) { [weak p] in
                if let p, p.isRunning { kill(pid, SIGKILL) }
            }
        }
    }

    private func handleStdoutLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return
        }
        switch type {
        case "meta":
            let w = obj["width"] as? Int ?? 0
            let h = obj["height"] as? Int ?? 0
            let ow = obj["outWidth"] as? Int ?? 0
            let oh = obj["outHeight"] as? Int ?? 0
            let tot = obj["totalFrames"] as? Int ?? 0
            let label = obj["modelLabel"] as? String ?? ""
            DispatchQueue.main.async {
                self.outRes = "\(ow)×\(oh)"
                self.frameTotal = tot
                self.modelLabel = label
            }
            appendLog("视频信息：\(w)×\(h) → \(ow)×\(oh)，总帧数预计 \(tot)，模型：\(label)")
        case "stage":
            if let s = obj["stage"] as? String {
                DispatchQueue.main.async { self.stage = s }
            }
        case "progress":
            let frame = obj["frame"] as? Int ?? 0
            let tot = obj["total"] as? Int ?? 0
            let pct = (obj["percent"] as? Double) ?? 0
            let fpsV = (obj["fps"] as? Double) ?? 0
            let msV = (obj["frameMs"] as? Double) ?? 0
            let etaV = (obj["eta"] as? Double) ?? 0
            let elV = (obj["elapsed"] as? Double) ?? 0
            DispatchQueue.main.async {
                self.frameCurrent = frame
                if tot > 0 { self.frameTotal = tot }
                self.progress = pct
                self.fps = fpsV
                self.frameMs = msV
                self.eta = etaV
                self.elapsed = elV
            }
        case "preview":
            let now = CFAbsoluteTimeGetCurrent()
            // 节流：预览图最多每秒刷新 2.5 次，保证界面流畅
            if now - lastPreviewApplyTime < 0.4 && frameCurrent < frameTotal {
                pendingPreview = obj
                return
            }
            lastPreviewApplyTime = now
            applyPreview(obj)
        case "done":
            didReceiveDone = true
        default:
            break
        }
    }

    private func applyPreview(_ obj: [String: Any]) {
        let origPath = obj["orig"] as? String
        let srPath = obj["sr"] as? String
        let coPath = obj["cropOrig"] as? String
        let csPath = obj["cropSr"] as? String
        let f = obj["frame"] as? Int ?? 0
        DispatchQueue.main.async {
            if let p = origPath { self.origImage = NSImage(contentsOfFile: p) }
            if let p = srPath { self.srImage = NSImage(contentsOfFile: p) }
            if let p = coPath { self.cropOrigImage = NSImage(contentsOfFile: p) }
            if let p = csPath { self.cropSrImage = NSImage(contentsOfFile: p) }
            self.previewFrame = f
        }
    }

    private func copyResultToDesktop() {
        guard let src = rawOutputURL, let input = inputURL else { return }
        stage = "正在拷贝到桌面…"
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
        let baseName = input.deletingPathExtension().lastPathComponent
        var dest = desktop.appendingPathComponent("\(baseName)_AI超分_\(lastResTag).mp4")
        var idx = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = desktop.appendingPathComponent("\(baseName)_AI超分_\(lastResTag)_\(idx).mp4")
            idx += 1
        }
        do {
            try FileManager.default.copyItem(at: src, to: dest)
            let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path)
            let sizeMB = ((attrs?[.size] as? Double) ?? 0) / 1024.0 / 1024.0
            desktopOutputURL = dest
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { self.previewMode = 3 }
            stage = "完成 · 已放到桌面"
            showBanner("已拷贝到桌面：\(dest.lastPathComponent)（\(String(format: "%.1f", sizeMB)) MB）", isError: false)
            appendLog("任务成功！成品已复制到桌面：\(dest.path)")
            NSSound(named: "Glass")?.play()
            // 清理临时目录释放磁盘
            if let tmp = tempDir { try? FileManager.default.removeItem(at: tmp) }
        } catch {
            showBanner("拷贝到桌面失败：\(error.localizedDescription)（原文件：\(src.path)）", isError: true)
        }
    }

    func revealInFinder() {
        if let url = desktopOutputURL {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func playOutput() {
        if let url = desktopOutputURL {
            NSWorkspace.shared.open(url)
        }
    }

    private func showBanner(_ text: String, isError: Bool) {
        DispatchQueue.main.async {
            self.statusBanner = text
            self.bannerIsError = isError
        }
    }
}

// MARK: - SwiftUI 界面（简洁黑白 · 深色模式跟随系统）

private struct PrimaryButtonStyle: ButtonStyle {
    var isEnabled: Bool = true
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(Color(NSColor.windowBackgroundColor))
            .padding(.horizontal, 22)
            .padding(.vertical, 11)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.35)))
    }
}

private struct OutlineButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(.primary)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.clear).overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.35), lineWidth: 1)))
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}


// MARK: - macOS 26 Liquid Glass 兼容样式

private extension View {
    @ViewBuilder
    func macGlassCard(cornerRadius: CGFloat = 16) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            self.background(RoundedRectangle(cornerRadius: cornerRadius).fill(Color(NSColor.textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius).stroke(Color.secondary.opacity(0.2), lineWidth: 1))
        }
    }
}

private struct MacGlassBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ZStack {
            Color(NSColor.windowBackgroundColor)
            RadialGradient(
                colors: scheme == .dark
                    ? [Color(white: 0.30, opacity: 0.30), Color.clear]
                    : [Color.white, Color.clear],
                center: .topLeading, startRadius: 0, endRadius: 620
            )
            RadialGradient(
                colors: scheme == .dark
                    ? [Color(white: 0.26, opacity: 0.22), Color.clear]
                    : [Color(white: 0.80, opacity: 0.35), Color.clear],
                center: .bottomTrailing, startRadius: 0, endRadius: 680
            )
        }
        .ignoresSafeArea()
    }
}

private struct ResChipGlassModifier: ViewModifier {
    let selected: Bool
    let ns: Namespace.ID
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if selected {
                content
                    .glassEffect(.regular.tint(Color.primary).interactive(), in: Capsule())
                    .glassEffectID("mac.activeResolution", in: ns)
            } else {
                content
                    .glassEffect(.regular.interactive(), in: Capsule())
            }
        } else {
            content
                .background(Capsule().fill(selected ? Color.primary : Color.clear))
                .overlay(Capsule().stroke(Color.secondary.opacity(0.3), lineWidth: 1))
        }
    }
}

private struct ModelGlassModifier: ViewModifier {
    let selected: Bool
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if selected {
                content.glassEffect(.regular.tint(Color.primary.opacity(0.14)).interactive(), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                content.glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        } else {
            content
                .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Color(NSColor.textBackgroundColor) : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? Color.primary : Color.secondary.opacity(0.25), lineWidth: 1))
        }
    }
}

private struct ImportGlassBtnStyle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular.tint(Color.primary.opacity(0.12)).interactive(), in: Capsule())
        } else {
            content.background(Capsule().stroke(Color.secondary.opacity(0.4), lineWidth: 1))
        }
    }
}

struct MacVideoSRView: View {
    @Namespace private var resNS
    @AppStorage("mac_appearance_mode") private var appearanceMode: Int = 0
    private func testArgVal(_ key: String, _ def: CGFloat) -> CGFloat {
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: key), i + 1 < a.count, let v = Double(a[i + 1]) { return CGFloat(v) }
        return def
    }
    @ObservedObject var vm: VideoSRViewModel

    private var cardBg: Color { Color(NSColor.textBackgroundColor) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                // 标题（紧凑 + 外观切换）
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        MacBrandText()
                        Text("本地 AI 视频超分 · 完成后自动复制到桌面").font(.subheadline).foregroundColor(.secondary)
                    }
                    Spacer()
                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { appearanceMode = (appearanceMode + 1) % 3 }
                    } label: {
                        Label(appearanceMode == 1 ? "浅色" : (appearanceMode == 2 ? "深色" : "跟随系统"),
                              systemImage: appearanceMode == 1 ? "sun.max.fill" : (appearanceMode == 2 ? "moon.fill" : "circle.lefthalf.filled"))
                            .font(.caption.weight(.medium))
                    }
                    .modifier(ImportGlassBtnStyle())
                }

                // 1. 视频
                VStack(alignment: .leading, spacing: 10) {
                    Text("选择视频").font(.headline)
                    DropZoneView(vm: vm)
                }

                // 2. 输出分辨率
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("输出分辨率").font(.headline)
                        Spacer()
                        Text(resHintText).font(.caption).foregroundColor(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(shortEdgeLabel).font(.subheadline.weight(.semibold)).monospacedDigit()
                            Spacer()
                            Button("重置 1080P") {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { vm.shortEdge = 1080 }
                            }
                            .buttonStyle(.link).font(.caption).disabled(vm.isRunning || vm.shortEdge == 1080)
                        }
                        GlassRangeSlider(
                            value: Binding(
                                get: { Double(vm.shortEdge == 0 ? 1080 : vm.shortEdge) },
                                set: { v in vm.shortEdge = (Int(v.rounded()) / 2) * 2 }
                            ),
                            range: 360...2160,
                            step: 2
                        )
                        .disabled(vm.isRunning)
                        Group {
                            if #available(macOS 26.0, *) {
                                GlassEffectContainer(spacing: 10) { resChipsRow }
                            } else {
                                resChipsRow
                            }
                        }
                    }
                }

                // 3. 模型与时长（并排两列，简洁）
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("AI 模型").font(.headline)
                            Spacer()
                            Text("支持 ≤2GB 模型").font(.caption2).foregroundColor(.secondary)
                        }
                        ForEach(vm.allModels) { m in
                            HStack(spacing: 6) {
                                Button {
                                    if !vm.isRunning && !vm.isImportingModel {
                                        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) { vm.selectedModel = m }
                                    }
                                } label: {
                                    HStack(alignment: .top, spacing: 8) {
                                        Text(vm.selectedModel.id == m.id ? "●" : "○").font(.system(size: 11))
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 5) {
                                                Text(m.title).font(.system(size: 13, weight: .semibold))
                                                if !m.badge.isEmpty {
                                                    Text(m.badge).font(.caption2.weight(.semibold)).padding(.horizontal, 5).padding(.vertical, 1)
                                                        .background(Capsule().fill(Color.primary.opacity(0.09)))
                                                }
                                            }
                                            Text(m.detail).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                                        }
                                        Spacer()
                                    }
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(RoundedRectangle(cornerRadius: 14))
                                }
                                .buttonStyle(.plain)
                                if m.customPath != nil {
                                    Button { vm.deleteCustomModel(m) } label: {
                                        Image(systemName: "trash").font(.system(size: 12)).foregroundColor(.secondary)
                                    }.buttonStyle(.plain).padding(.trailing, 8).disabled(vm.isRunning)
                                }
                            }
                            .modifier(ModelGlassModifier(selected: vm.selectedModel.id == m.id))
                            .padding(.bottom, 6)
                            .opacity(vm.isRunning && vm.selectedModel.id != m.id ? 0.7 : 1)
                        }

                        Button {
                            vm.importModelPanel()
                        } label: {
                            HStack(spacing: 6) {
                                if vm.isImportingModel { ProgressView().scaleEffect(0.7) }
                                Label(vm.isImportingModel ? "正在导入编译模型…" : "导入外部模型（≤2GB）", systemImage: "plus.square.on.square")
                            }
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 12).padding(.vertical, 8)
                        }
                        .buttonStyle(.plain)
                        .modifier(ImportGlassBtnStyle())
                        .disabled(vm.isImportingModel || vm.isRunning)
                        Text("支持 .mlmodelc / .mlpackage / .zip，自动识别倍率与瓦片尺寸").font(.caption2).foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("处理范围").font(.headline)
                        MacGlassSegBar(
                            options: [
                                MacSegOption(id: "all", title: "完整", value: DurationOption.all[0]),
                                MacSegOption(id: "3", title: "3秒", value: DurationOption.all[1]),
                                MacSegOption(id: "5", title: "5秒", value: DurationOption.all[2]),
                                MacSegOption(id: "10", title: "10秒", value: DurationOption.all[3])
                            ],
                            selection: $vm.selectedDuration
                        )
                        .disabled(vm.isRunning)
                        Text("完整读取全片并输出完整音轨；切到秒数仅处理前段片段").font(.caption2).foregroundColor(.secondary)

                        Text("锐度").font(.headline).padding(.top, 4)
                        MacGlassSegBar(
                            options: [
                                MacSegOption(id: "0", title: "自然", value: 0),
                                MacSegOption(id: "1", title: "均衡", value: 1),
                                MacSegOption(id: "2", title: "高锐", value: 2)
                            ],
                            selection: $vm.sharpnessIdx
                        )
                        .disabled(vm.isRunning)

                        Spacer(minLength: 8)

                        HStack(spacing: 12) {
                            Button("开始超分") { vm.start() }
                                .buttonStyle(PrimaryButtonStyle(isEnabled: vm.inputURL != nil && !vm.isRunning))
                                .disabled(vm.inputURL == nil || vm.isRunning)
                            if vm.isRunning {
                                Button("停止") { vm.cancel() }.buttonStyle(OutlineButtonStyle())
                            }
                        }
                    }
                    .frame(width: 240, alignment: .leading)
                }

                // 4. 进度与画面
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(vm.stage).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Spacer()
                        Text(String(format: "%.1f%%", vm.progress)).font(.system(size: 18, weight: .bold)).monospacedDigit()
                    }
                    ProgressView(value: vm.progress, total: 100).tint(.primary)
                    HStack {
                        Text(statsText).font(.caption).foregroundColor(.secondary)
                        Spacer()
                        if !vm.outRes.isEmpty && vm.outRes != "-" {
                            Text("输出：\(vm.outRes)").font(.caption).foregroundColor(.secondary)
                        }
                    }

                    if !vm.statusBanner.isEmpty {
                        Text(vm.statusBanner)
                            .font(.caption).foregroundColor(vm.bannerIsError ? .red : .primary)
                    }

                    HStack(spacing: 12) {
                        Button { withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) { vm.previewMode = 0 } } label: {
                            Text("滑块对比").font(.system(size: 12, weight: vm.previewMode == 0 ? .semibold : .regular))
                                .foregroundColor(vm.previewMode == 0 ? .primary : .secondary)
                        }.buttonStyle(.plain)
                        Button { withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) { vm.previewMode = 1 } } label: {
                            Text("1:1 滑块").font(.system(size: 12, weight: vm.previewMode == 1 ? .semibold : .regular))
                                .foregroundColor(vm.previewMode == 1 ? .primary : .secondary)
                        }.buttonStyle(.plain)
                        Button { withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) { vm.previewMode = 2 } } label: {
                            Text("双图并排").font(.system(size: 12, weight: vm.previewMode == 2 ? .semibold : .regular))
                                .foregroundColor(vm.previewMode == 2 ? .primary : .secondary)
                        }.buttonStyle(.plain)
                        Button { withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) { vm.previewMode = 3 } } label: {
                            Text("视频预览").font(.system(size: 12, weight: vm.previewMode == 3 ? .semibold : .regular))
                                .foregroundColor(vm.previewMode == 3 ? .primary : .secondary)
                        }.buttonStyle(.plain)
                        Spacer()
                        if vm.desktopOutputURL != nil {
                            Button("在访达中显示") { vm.revealInFinder() }.buttonStyle(OutlineButtonStyle())
                            Button("播放视频") { vm.playOutput() }.buttonStyle(PrimaryButtonStyle())
                        }
                    }

                    Group {
                        if vm.previewMode == 0 {
                            BeforeAfterCompareView(orig: vm.origImage, sr: vm.srImage, leftTitle: "原图", rightTitle: "AI 超分",
                                                   height: 280, initialDivider: testArgVal("-initDivider", 0.5), initialZoom: testArgVal("-initZoom", 1.0))
                        } else if vm.previewMode == 1 {
                            BeforeAfterCompareView(orig: vm.cropOrigImage, sr: vm.cropSrImage, leftTitle: "原图 1:1", rightTitle: "AI 细节 1:1",
                                                   height: 280, initialDivider: testArgVal("-initDivider", 0.5), initialZoom: testArgVal("-initZoom", 1.0))
                        } else if vm.previewMode == 2 {
                            HStack(spacing: 12) {
                                PreviewImageCard(title: "原图", image: vm.origImage, nearest: false)
                                PreviewImageCard(title: "超分后（实时）", image: vm.srImage, isActive: vm.isRunning)
                            }
                            .frame(minHeight: 280)
                        } else {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(vm.desktopOutputURL != nil ? "超分成片实时预览（可拖动进度 / 声音播放）" : "原片视频预览（超分完成后自动切换为成片）")
                                    .font(.caption).foregroundColor(.secondary)
                                VideoPlayerRepresentable(url: vm.desktopOutputURL ?? vm.inputURL)
                                    .frame(height: 300)
                                    .background(Color.black)
                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                        }
                    }
                    .id(vm.previewMode)
                    .transition(.opacity.combined(with: .scale(scale: 0.99)))
                    .animation(.easeOut(duration: 0.22), value: vm.previewMode)
                }
                .padding(12)
                .macGlassCard(cornerRadius: 18)

                // 可折叠日志
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("运行日志").font(.headline)
                        Spacer()
                        Button(vm.showLog ? "收起" : "展开") { vm.showLog.toggle() }.buttonStyle(.link)
                        if vm.showLog {
                            Button("复制") {
                                let pb = NSPasteboard.general
                                pb.clearContents()
                                pb.setString(vm.logs.joined(separator: "\n"), forType: .string)
                            }.buttonStyle(.link)
                            Button("清空") { vm.logs.removeAll() }.buttonStyle(.link)
                        }
                    }
                    if vm.showLog {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 2) {
                                    ForEach(Array(vm.logs.enumerated()), id: \.offset) { idx, line in
                                        Text(line).font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(.secondary)
                                            .textSelection(.enabled)
                                            .id(idx)
                                    }
                                }.padding(8)
                            }
                            .background(RoundedRectangle(cornerRadius: 10).fill(cardBg))
                            .frame(height: 150)
                            .onChange(of: vm.logs.count) {
                                if let last = vm.logs.indices.last { proxy.scrollTo(last, anchor: .bottom) }
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
        .frame(minWidth: 860, minHeight: 620)
        .background(MacGlassBackdrop())
        .animation(.spring(response: 0.35, dampingFraction: 0.82), value: vm.selectedRes)
        .animation(.spring(response: 0.35, dampingFraction: 0.82), value: vm.selectedModel)
        .onAppear {
            AppDelegate.sharedVM = vm
            vm.loadCustomModels()
            let launchArgs = ProcessInfo.processInfo.arguments
            if !launchArgs.contains("-autotest") { vm.restoreLastSession() }
            vm.appendLog("ZHYRS 已启动 · 本地 CoreML 神经网络引擎 · 自动跟随系统深浅色模式")
            handleArgs()
        }
        .navigationTitle("")
        .onOpenURL { url in vm.setInput(url) }
        .fileImporter(isPresented: $vm.showVideoImporter, allowedContentTypes: Self.videoImportTypes, allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let u = urls.first { vm.setInput(u) }
        }
        .fileImporter(isPresented: $vm.showModelImporter, allowedContentTypes: Self.modelImportTypes, allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let u = urls.first { vm.importCustomModel(from: u) }
        }
    }

    static let videoImportTypes: [UTType] = [UTType.movie, UTType.video,
        UTType(filenameExtension: "mkv") ?? .data, UTType(filenameExtension: "avi") ?? .data,
        UTType(filenameExtension: "webm") ?? .data].compactMap { $0 }
    static let modelImportTypes: [UTType] = [
        UTType(filenameExtension: "mlmodelc") ?? .bundle,
        UTType(filenameExtension: "mlpackage") ?? .package,
        UTType(filenameExtension: "mlmodel") ?? .data, .zip]

    private var resChipsRow: some View {
        HStack(spacing: 10) {
            ForEach(ResolutionOption.all) { opt in
                Button {
                    if !vm.isRunning {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) { vm.selectedRes = opt }
                    }
                } label: {
                    Text(opt.title)
                        .font(.system(size: 13, weight: .medium))
                        .frame(minWidth: 74, minHeight: 32)
                        .foregroundColor(vm.selectedRes == opt ? Color(NSColor.windowBackgroundColor) : .primary)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .modifier(ResChipGlassModifier(selected: opt.id == "native" ? vm.shortEdge == 0 : (opt.shortEdge != 0 && vm.shortEdge == opt.shortEdge), ns: resNS))
            }
        }
    }

    private var shortEdgeLabel: String {
        vm.shortEdge == 0 ? "模型原生倍率" : "输出短边 \(vm.shortEdge)P"
    }

    private var resHintText: String {
        if vm.selectedRes.shortEdge == 0 { return "按模型原生倍率输出（\(vm.sourceW * vm.selectedModel.scale)×\(vm.sourceH * vm.selectedModel.scale)）" }
        let est = vm.estimatedOut
        return "预计输出 \(est.0) × \(est.1)"
    }

    private var statsText: String {
        if vm.frameCurrent == 0 { return "已处理 0 帧" }
        return String(format: "已处理 %d/%d 帧 · %.1f 帧/秒 · 预计剩余 %.0f 秒 · 已用时 %.0f 秒",
                      vm.frameCurrent, vm.frameTotal, vm.fps, vm.eta, vm.elapsed)
    }

    private func handleArgs() {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-testpanel") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                vm.selectVideoPanel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    (NSApp.windows.compactMap { $0 as? NSOpenPanel }).forEach { $0.cancel(nil) }
                    try? "ok".write(toFile: "/tmp/videosr_panel_ok.flag", atomically: true, encoding: .utf8)
                }
            }
            return
        }
        if let ii = args.firstIndex(of: "-importModel"), ii + 1 < args.count {
            let path = args[ii + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                vm.importCustomModel(from: URL(fileURLWithPath: path))
            }
        }
        if let idx = args.firstIndex(of: "-autotest"), idx + 1 < args.count {
            let url = URL(fileURLWithPath: args[idx + 1])
            if let mi = args.firstIndex(of: "-model"), mi + 1 < args.count {
                let mid = args[mi + 1]
                if let m = vm.allModels.first(where: { $0.id == mid }) { vm.selectedModel = m }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    if let m = vm.allModels.first(where: { $0.id == mid }) { vm.selectedModel = m }
                }
            }
            if let ri = args.firstIndex(of: "-res"), ri + 1 < args.count,
               let opt = ResolutionOption.all.first(where: { $0.id == args[ri + 1] }) {
                vm.selectedRes = opt
            }
            if let si = args.firstIndex(of: "-shortEdge"), si + 1 < args.count, let se = Int(args[si + 1]) {
                vm.shortEdge = max(0, se)
            }
            if let pi = args.firstIndex(of: "-previewMode"), pi + 1 < args.count, let pm = Int(args[pi + 1]) {
                vm.previewMode = pm
            }
            if let di = args.firstIndex(of: "-sec"), di + 1 < args.count, let sec = Double(args[di + 1]),
               let d = DurationOption.all.first(where: { $0.seconds == sec }) {
                vm.selectedDuration = d
            }
            vm.setInput(url)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { vm.start() }
        }
    }
}

private struct VideoPlayerRepresentable: NSViewRepresentable {
    let url: URL?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .default
        v.videoGravity = .resizeAspect
        v.wantsLayer = true
        v.layer?.cornerRadius = 14
        v.layer?.masksToBounds = true
        v.layer?.backgroundColor = NSColor.black.cgColor
        return v
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if context.coordinator.url != url {
            context.coordinator.url = url
            context.coordinator.player?.pause()
            if let url = url {
                let item = AVPlayerItem(url: url)
                let p = AVPlayer(playerItem: item)
                context.coordinator.player = p
                nsView.player = p
                context.coordinator.startLooping(p: p, item: item)
                p.play()
            } else {
                nsView.player = nil
            }
        }
    }

    final class Coordinator {
        var url: URL? = nil
        var player: AVPlayer? = nil
        private var observer: NSObjectProtocol? = nil

        func startLooping(p: AVPlayer, item: AVPlayerItem) {
            if let old = observer { NotificationCenter.default.removeObserver(old) }
            observer = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
            ) { [weak p] _ in
                p?.seek(to: .zero)
                p?.play()
            }
        }

        deinit {
            if let o = observer { NotificationCenter.default.removeObserver(o) }
        }
    }
}

struct DropZoneView: View {
    @ObservedObject var vm: VideoSRViewModel

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(NSColor.textBackgroundColor))
                .overlay(RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                    .foregroundColor(vm.isTargeted ? Color.primary : Color.secondary.opacity(0.4)))

            if let url = vm.inputURL {
                HStack(spacing: 14) {
                    Group {
                        if let thumb = vm.videoThumb {
                            Image(nsImage: thumb).resizable().scaledToFill()
                        } else {
                            Image(systemName: "film").font(.title2).foregroundColor(.secondary)
                        }
                    }
                    .frame(width: 108, height: 64)
                    .background(Color.gray.opacity(0.15))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    VStack(alignment: .leading, spacing: 4) {
                        Text(url.lastPathComponent).font(.headline).lineLimit(1)
                        Text("\(vm.sourceW)×\(vm.sourceH)" + (vm.inputFileSize.isEmpty ? "" : " · \(vm.inputFileSize)"))
                            .font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("更换") { vm.selectVideoPanel() }.buttonStyle(OutlineButtonStyle()).disabled(vm.isRunning)
                }
                .padding(14)
            } else {
                VStack(spacing: 8) {
                    Text("把视频拖到这里，或点击选择").font(.headline)
                    Text("支持 MP4 / MOV / MKV / AVI 等格式").font(.caption).foregroundColor(.secondary)
                    Button("选择视频") { vm.selectVideoPanel() }.buttonStyle(OutlineButtonStyle()).padding(.top, 4)
                }
                .padding(.vertical, 22)
            }
        }
        .frame(minHeight: 96)
        .onTapGesture { if !vm.isRunning { vm.selectVideoPanel() } }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $vm.isTargeted) { providers in
            vm.handleDrop(providers: providers)
        }
    }
}

struct PreviewImageCard: View {
    let title: String
    let image: NSImage?
    var nearest: Bool = false
    var isActive: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundColor(.secondary)
            ZStack {
                Color.black
                if let img = image {
                    Image(nsImage: img)
                        .interpolation(nearest ? .none : .high)
                        .resizable().scaledToFit()
                } else {
                    Text(isActive ? "AI 正在处理首帧…" : "开始超分后显示实时对比画面")
                        .font(.caption).foregroundColor(.gray)
                }
            }
            .frame(height: 190)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .frame(maxWidth: .infinity)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var sharedVM: VideoSRViewModel?

    func application(_ application: NSApplication, openFiles filenames: [String]) {
        if let first = filenames.first {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: NSNotification.Name("MacOpenMediaFile"), object: URL(fileURLWithPath: first))
            }
        }
        application.reply(toOpenOrPrint: .success)
    }

    func application(_ application: NSApplication, openFile filename: String) -> Bool {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: NSNotification.Name("MacOpenMediaFile"), object: URL(fileURLWithPath: filename))
        }
        return true
    }
}

@main
struct VideoSRApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1100, height: 900)
    }
}

import SwiftUI
import PhotosUI
import Photos
import UniformTypeIdentifiers
import AVFoundation
import UIKit

// MARK: - 相册视频读取

struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            // 直接移动到 LastInput（同卷 rename 零拷贝），不再先拷到 tmp 再拷一次
            let dst = try MediaStorage.storeTransferredFile(
                received.file, folderName: "LastInput", prefix: "picked", defaultExt: "mov"
            )
            return PickedMovie(url: dst)
        }
    }
}

struct ResPreset: Identifiable, Hashable {
    let id: String
    let title: String
    let shortEdge: Int

    static let all: [ResPreset] = [
        ResPreset(id: "720", title: "720P", shortEdge: 720),
        ResPreset(id: "1080", title: "1080P", shortEdge: 1080),
        ResPreset(id: "2k", title: "2K", shortEdge: 1440),
        ResPreset(id: "4k", title: "4K", shortEdge: 2160),
        ResPreset(id: "native", title: "模型原生", shortEdge: 0),
    ]
}

// MARK: - ViewModel

@MainActor
final class VideoSRViewModel: ObservableObject {
    @Published var inputURL: URL?
    @Published var inputTitle: String = ""
    @Published var inputDetail: String = ""
    @Published var srcW: Int = 1920
    @Published var srcH: Int = 1080
    @Published var selectedRes: ResPreset = ResPreset.all[1]      // 默认 1080P
    @Published var selectedModel: SRModelSpec = SRModelSpec.defaultModel
    @Published var durationIndex: Int = 3                         // 默认 3:完整（0:3秒 1:5秒 2:10秒）
    @Published var overrideMaxDuration: Double? = nil
    @Published var overrideTargetShortEdge: Int? = nil

    @Published var isRunning = false
    @Published var percent: Double = 0
    @Published var stage: String = "待开始"
    @Published var statsLine: String = "尚未开始处理"
    @Published var outSizeLine: String = ""
    @Published var logs: [String] = []
    @Published var showLogs = false

    @Published var origImage: UIImage?
    @Published var srImage: UIImage?
    @Published var cropOrigImage: UIImage?
    @Published var cropSrImage: UIImage?
    @Published var previewMode: Int = 0

    @Published var outputURL: URL?
    @Published var errorMessage: String?
    @Published var savedToPhotos = false

    @Published var customModels: [SRModelSpec] = []
    @Published var isImportingModel = false
    @Published var modelImportStatus: String = ""

    var allModels: [SRModelSpec] { SRModelSpec.all + customModels }

    private var isScanningCustomModels = false

    /// 启动只读取已登记记录（不探测/编译未登记模型，避免拖慢首屏）；管理弹窗打开时再后台扫描未登记文件
    func loadCustomModels(scanUnlisted: Bool = false) {
        if scanUnlisted && isScanningCustomModels { return }
        if scanUnlisted { isScanningCustomModels = true }
        Task.detached(priority: .utility) {
            if scanUnlisted { _ = ModelStore.shared.discoverUnlistedFiles() }
            let specs = ModelStore.shared.specs()
            await MainActor.run {
                self.customModels = specs
                if scanUnlisted { self.isScanningCustomModels = false }
            }
        }
    }

    /// 启动初始化：先异步载入自定义模型索引，再一次性恢复素材与参数
    func restoreOnLaunch() async {
        if didRestoreSession { return }
        let custom = await Task.detached(priority: .utility) { ModelStore.shared.specs() }.value
        if didRestoreSession { return }
        customModels = custom
        cleanupZeroByteOutputs()
        restoreLastSession()
        LiveActivityManager.shared.cleanupOrphanedActivities()
    }

    private func cleanupZeroByteOutputs() {
        Task.detached(priority: .utility) {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("VideoSR", isDirectory: true)
            guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return }
            for item in items {
                let name = item.lastPathComponent
                let size = (try? FileManager.default.attributesOfItem(atPath: item.path)[.size] as? Int64) ?? 0
                if name.hasSuffix(".part.mp4") || name.hasSuffix(".partial.mp4") || (name.lowercased().hasSuffix(".mp4") && size == 0) {
                    try? FileManager.default.removeItem(at: item)
                }
            }
        }
    }

    func importModelFiles(_ urls: [URL]) {
        guard !urls.isEmpty, !isImportingModel else { return }
        isImportingModel = true
        modelImportStatus = "正在导入并解析模型…"
        Task.detached(priority: .userInitiated) { [self] in
            var added: [SRModelSpec] = []
            var firstError: Error? = nil
            for (idx, url) in urls.enumerated() {
                await MainActor.run {
                    self.modelImportStatus = urls.count > 1
                        ? "正在处理第 \(idx + 1)/\(urls.count) 个模型…（大模型编译需耐心等候）"
                        : "正在编译/解析模型…（大模型可能需要 1–3 分钟）"
                }
                do {
                    let spec = try ModelStore.shared.importFromFile(url)
                    added.append(spec)
                } catch {
                    firstError = error
                    let msg = error.localizedDescription
                    await MainActor.run { self.appendLog("模型导入失败：\(msg)") }
                    break
                }
            }
            let addedCopy = added
            let errText = firstError?.localizedDescription
            let finalSpecs = ModelStore.shared.specs()
            await MainActor.run {
                self.customModels = finalSpecs
                self.isImportingModel = false
                self.modelImportStatus = ""
                if let last = addedCopy.last {
                    withAnimation(VSRAnim.morph) { self.selectedModel = last }
                    self.appendLog("成功导入模型：\(last.title)（\(last.weightMB)，倍率 \(last.scale)×）")
                }
                if let msg = errText {
                    self.errorMessage = msg
                }
            }
        }
    }

    func importModelFromURLString(_ urlText: String) {
        guard !isImportingModel else { return }
        isImportingModel = true
        modelImportStatus = "正在从链接下载模型（上限 2GB）…"
        Task.detached(priority: .userInitiated) { [self] in
            do {
                let spec = try await ModelStore.shared.importFromURLString(urlText)
                let finalSpecs = ModelStore.shared.specs()
                await MainActor.run {
                    self.customModels = finalSpecs
                    self.isImportingModel = false
                    self.modelImportStatus = ""
                    withAnimation(VSRAnim.morph) { self.selectedModel = spec }
                    self.appendLog("下载并导入成功：\(spec.title)")
                }
            } catch {
                await MainActor.run {
                    self.isImportingModel = false
                    self.modelImportStatus = ""
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func deleteCustomModel(_ spec: SRModelSpec) {
        ModelStore.shared.delete(spec: spec)
        customModels = ModelStore.shared.specs()
        if selectedModel.id == spec.id {
            selectedModel = SRModelSpec.defaultModel
        }
    }


    private var engine: VideoEngine?
    let durationTitles = ["前 3 秒", "前 5 秒", "前 10 秒", "完整"]
    let durationValues: [Double] = [3, 5, 10, 0]

    @Published var scaleChoice: String = "auto"
    @Published var targetShortEdgeValue: Int = UserDefaults.standard.object(forKey: "vsr_target_short_edge_v124") as? Int ?? 1080
    @Published var forceCPUStable: Bool = UserDefaults.standard.bool(forKey: "vsr_force_cpu_stable")
    @Published var showResumeBanner: Bool = false
    @Published var isImportingMedia = false
    @Published var mediaImportStatus = ""

    private var didRestoreSession = false
    private var metadataTask: Task<Void, Never>?
    private var mediaImportTask: Task<Void, Never>?
    private var inputGeneration: Int = 0
    private var mediaImportGeneration: Int = 0
    private var runID: UUID?
    private var lastProgressUIUpdate = Date.distantPast
    private var pendingProgressUI: SRProgress? = nil
    private var progressFlushScheduled = false

    @MainActor
    private func applyProgressUI(_ p: SRProgress) {
        lastProgressUIUpdate = Date()
        percent = p.percent
        if p.percent >= 99.5 && p.fps == 0 {
            statsLine = "画面处理完成（\(p.frame) 帧）· 正在封装音轨与 MP4（\(String(format: "%.1f%%", p.percent))）"
        } else if p.fps > 0 {
            statsLine = String(format: "已处理 %d/%d 帧 · %.2f 帧/秒 · 预计剩余 %.0f 秒", p.frame, max(p.frame, p.total), p.fps, p.eta)
        } else {
            statsLine = String(format: "AI 超分中 · %d/%d 帧（%.1f%%）", p.frame, max(p.frame, p.total), p.percent)
        }
    }
    private var lastPreviewUIUpdate = Date.distantPast

    var effectiveTargetShortEdge: Int {
        switch scaleChoice {
        case "1":
            return scaledShortEdge(mult: 1.0)
        case "2":
            return scaledShortEdge(mult: 2.0)
        case "4":
            return scaledShortEdge(mult: 4.0)
        case "native":
            return 0
        default:
            return overrideTargetShortEdge ?? targetShortEdgeValue
        }
    }

    /// 分辨率滑块回调：连续调节短边输出分辨率（360...2160）
    func setTargetShortEdge(_ raw: Int) {
        let v = min(2160, max(360, (raw / 2) * 2))
        if targetShortEdgeValue != v { targetShortEdgeValue = v }
        if scaleChoice != "auto" { scaleChoice = "auto" }
        if overrideTargetShortEdge != nil { overrideTargetShortEdge = nil }
        if let hit = ResPreset.all.first(where: { $0.shortEdge > 0 && abs($0.shortEdge - v) <= 4 }) {
            if selectedRes.id != hit.id { selectedRes = hit }
        }
        UserDefaults.standard.set(v, forKey: "vsr_target_short_edge_v124")
    }

    /// 模型原生输出模式（滑块拖动后自动切回固定短边）
    func useNativeModelScale() {
        scaleChoice = "native"
        if let nr = ResPreset.all.first(where: { $0.id == "native" }) { selectedRes = nr }
        overrideTargetShortEdge = nil
    }

    private func scaledShortEdge(mult: Double) -> Int {
        var w = Double(srcW) * mult, h = Double(srcH) * mult
        if w * h > 16_000_000 {
            let k = (16_000_000.0 / (w * h)).squareRoot()
            w *= k; h *= k
        }
        let shortEdge = Int((min(w, h)).rounded()) & ~1
        return max(2, shortEdge)
    }

    var estOutputSize: (Int, Int) {
        let d = VideoEngine.resolveSizing(sourceW: srcW, sourceH: srcH, scale: selectedModel.scale, targetShortEdge: effectiveTargetShortEdge)
        return (d.outW, d.outH)
    }

    var estOutputText: String {
        let d = VideoEngine.resolveSizing(sourceW: srcW, sourceH: srcH, scale: selectedModel.scale, targetShortEdge: effectiveTargetShortEdge)
        if scaleChoice == "native" { return "预计输出 \(d.outW)×\(d.outH)（模型原生）" }
        return "预计输出 \(d.outW)×\(d.outH)"
    }

    var activeResKey: String {
        if overrideTargetShortEdge != nil { return "custom" }
        return selectedRes.id
    }

    private var lastInputDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let d = docs.appendingPathComponent("LastInput", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func clearStaleFlagOnly() {
        if FileManager.default.fileExists(atPath: runFlagURL.path) {
            try? FileManager.default.removeItem(at: runFlagURL)
        }
    }

    private var runFlagURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("vsr_task_running.flag")
    }

    func persistInput(_ url: URL, copyToLocal: Bool) {
        if copyToLocal { UserDefaults.standard.set(url.lastPathComponent, forKey: "vsr_last_display_name") }
        guard copyToLocal else {
            UserDefaults.standard.set(url.lastPathComponent, forKey: "vsr_last_input_name")
            UserDefaults.standard.set(url.path, forKey: "vsr_last_input_abs")
            return
        }
        let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension.lowercased()
        let dir = lastInputDir
        let dst = dir.appendingPathComponent("last_input.\(ext)")
        let srcURL = url
        Task.detached(priority: .utility) {
            let srcAccessing = srcURL.startAccessingSecurityScopedResource()
            defer { if srcAccessing { srcURL.stopAccessingSecurityScopedResource() } }
            let srcPath = srcURL.path
            let fm = FileManager.default
            if srcPath != dst.path {
                try? fm.removeItem(at: dst)
                if let list = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                    for old in list where old.lastPathComponent.hasPrefix("last_input") && old != dst {
                        try? fm.removeItem(at: old)
                    }
                }
                // APFS 本地文件克隆极快，跨沙盒文件也可安全复制
                try? fm.copyItem(at: URL(fileURLWithPath: srcPath), to: dst)
            }
            await MainActor.run {
                UserDefaults.standard.set(dst.lastPathComponent, forKey: "vsr_last_input_name")
                UserDefaults.standard.set(dst.path, forKey: "vsr_last_input_abs")
            }
        }
    }

    func restoreLastSession() {
        guard !didRestoreSession else { return }
        didRestoreSession = true
        // 恢复上次使用的模型、倍率、分辨率
        // 首次升级到本版本时统一回到默认小模型保证稳定性；之后用户手动选择的模型正常记忆
        let smallDefaultKey = "vsr_small_model_default_applied_v122"
        if !UserDefaults.standard.bool(forKey: smallDefaultKey) {
            UserDefaults.standard.set(true, forKey: smallDefaultKey)
            selectedModel = SRModelSpec.defaultModel
            UserDefaults.standard.set(SRModelSpec.defaultModel.id, forKey: "vsr_last_model_id")
        } else {
            let lastMid = UserDefaults.standard.string(forKey: "vsr_last_model_id")
            if let mid = lastMid, let m = allModels.first(where: { $0.id == mid }) {
                selectedModel = m
            }
        }
        if let sc = UserDefaults.standard.string(forKey: "vsr_last_scale_choice") {
            scaleChoice = sc
        }
        if let rid = UserDefaults.standard.string(forKey: "vsr_last_res_id"), let r = ResPreset.all.first(where: { $0.id == rid }) {
            selectedRes = r
        }
        if !UserDefaults.standard.bool(forKey: "vsr_full_video_default_124") {
            UserDefaults.standard.set(true, forKey: "vsr_full_video_default_124")
            durationIndex = 3
            scaleChoice = "auto"
            let se = selectedRes.shortEdge > 0 ? selectedRes.shortEdge : 1080
            targetShortEdgeValue = se
            UserDefaults.standard.set(se, forKey: "vsr_target_short_edge_v124")
        }

        let interrupted = FileManager.default.fileExists(atPath: runFlagURL.path)
        try? FileManager.default.removeItem(at: runFlagURL)
        let snap = TaskLifecycleCenter.shared.readSnapshot()
        let restoredPercent: Double? = (snap?.kind == "sr") ? snap?.percent : nil

        // 只恢复素材与显示信息，不启动新任务，也不把 percent/stage 盲目清零
        if inputURL == nil {
            if let absP = UserDefaults.standard.string(forKey: "vsr_last_input_abs"),
               FileManager.default.fileExists(atPath: absP),
               ((try? FileManager.default.attributesOfItem(atPath: absP)[.size] as? Int64) ?? 1) > 0 {
                let u = URL(fileURLWithPath: absP)
                setInput(u, copyToLocal: false, displayName: u.lastPathComponent, restoredPercent: restoredPercent)
                appendLog("已恢复上次素材：\(u.lastPathComponent)")
            } else if let fn = UserDefaults.standard.string(forKey: "vsr_last_input_name") {
                let local = lastInputDir.appendingPathComponent(fn)
                if FileManager.default.fileExists(atPath: local.path) {
                    let origName = UserDefaults.standard.string(forKey: "vsr_last_display_name")
                    setInput(local, copyToLocal: false, displayName: origName, restoredPercent: restoredPercent)
                    appendLog("已恢复上次素材：\(origName ?? local.lastPathComponent)")
                }
            }
        }
        if interrupted || restoredPercent != nil {
            showResumeBanner = true
            if let p = restoredPercent {
                stage = "上次任务未完成"
                statsLine = String(format: "素材与参数已恢复（上次记录至 %.0f%%），可点击开始", p)
            }
            appendLog("上次任务未在当前进程内继续（可能被系统回收）。已恢复素材与参数，不会自动重跑")
        }
    }

    private static let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func appendLog(_ msg: String) {
        logs.append("[\(Self.logTimeFormatter.string(from: Date()))] \(msg)")
        if logs.count > 300 { logs.removeFirst(logs.count - 300) }
    }

    func importPickedVideo(_ item: PhotosPickerItem) {
        guard !isRunning else { return }
        mediaImportTask?.cancel()
        mediaImportGeneration &+= 1
        let genToken = mediaImportGeneration
        isImportingMedia = true
        mediaImportStatus = "正在从相册读取视频…"
        errorMessage = nil

        mediaImportTask = Task { [weak self] in
            do {
                guard let mv = try await item.loadTransferable(type: PickedMovie.self) else {
                    throw VideoSRError.noVideoTrack
                }
                guard let self, self.mediaImportGeneration == genToken, !Task.isCancelled else { return }
                self.isImportingMedia = false
                self.mediaImportStatus = ""
                self.setInput(mv.url, copyToLocal: false, displayName: mv.url.lastPathComponent)
            } catch {
                guard let self, self.mediaImportGeneration == genToken else { return }
                self.isImportingMedia = false
                self.mediaImportStatus = ""
                let nsErr = error as NSError
                if !Task.isCancelled && !(nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSUserCancelledError) {
                    self.stage = self.inputURL != nil ? "已选择视频" : "待开始"
                    self.errorMessage = "读取视频失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func startPickedVideoImport() {
        mediaImportTask?.cancel()
        mediaImportGeneration &+= 1
        isImportingMedia = true
        mediaImportStatus = "正在从相册读取视频…"
        errorMessage = nil
    }

    func updatePickedVideoImportProgress(_ fraction: Double) {
        guard isImportingMedia else { return }
        let pct = Int((fraction * 100).rounded())
        let text = pct >= 1 ? "正在读取/下载视频 \(min(99, pct))%…" : "正在从相册读取视频…"
        if mediaImportStatus != text { mediaImportStatus = text }
    }

    func updatePickedVideoImportNote(_ text: String) {
        guard isImportingMedia else { return }
        mediaImportStatus = text
    }

    func finishPickedVideoImport(_ result: Result<AlbumPickedFile, Error>) {
        isImportingMedia = false
        mediaImportStatus = ""
        switch result {
        case .success(let picked):
            let url = picked.url
            MediaStorage.cleanupOldPickedFiles(folderName: "LastInput", keeping: url)
            setInput(url, copyToLocal: false, displayName: picked.originalName)
        case .failure(let error):
            if error is CancellationError { return }
            let nsErr = error as NSError
            if nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSUserCancelledError { return }
            stage = inputURL != nil ? "已选择视频" : "待开始"
            errorMessage = "读取视频失败：\(error.localizedDescription)"
        }
    }

    func importExternalVideo(_ url: URL) {
        guard !isRunning else { return }
        mediaImportTask?.cancel()
        mediaImportGeneration &+= 1
        let genToken = mediaImportGeneration
        isImportingMedia = true
        mediaImportStatus = "正在导入视频到本机沙盒…"
        errorMessage = nil

        mediaImportTask = Task { [weak self] in
            do {
                let dst = try await MediaStorage.importExternalFile(url, folderName: "LastInput", stableBaseName: nil)
                guard let self, self.mediaImportGeneration == genToken, !Task.isCancelled else { return }
                self.isImportingMedia = false
                self.mediaImportStatus = ""
                self.setInput(dst, copyToLocal: false, displayName: url.lastPathComponent)
            } catch {
                guard let self, self.mediaImportGeneration == genToken else { return }
                self.isImportingMedia = false
                self.mediaImportStatus = ""
                self.stage = self.inputURL != nil ? "已选择视频" : "待开始"
                self.errorMessage = "导入视频失败：\(error.localizedDescription)"
            }
        }
    }

    func cancelMediaImport() {
        AlbumMediaPicker.cancelActive()
        mediaImportGeneration &+= 1
        mediaImportTask?.cancel()
        mediaImportTask = nil
        isImportingMedia = false
        mediaImportStatus = ""
        if !isRunning { stage = inputURL != nil ? "已选择视频" : "待开始" }
    }

    func setInput(_ url: URL, copyToLocal: Bool = false, displayName: String? = nil, restoredPercent: Double? = nil) {
        guard !isRunning else { return }
        inputGeneration &+= 1
        let genToken = inputGeneration
        metadataTask?.cancel()

        inputURL = url
        if let name = displayName, !name.isEmpty {
            inputTitle = name
        } else if let disp = UserDefaults.standard.string(forKey: "vsr_pending_display_name") {
            inputTitle = disp
            UserDefaults.standard.removeObject(forKey: "vsr_pending_display_name")
        } else {
            inputTitle = url.lastPathComponent
        }
        UserDefaults.standard.set(inputTitle, forKey: "vsr_last_display_name")

        UserDefaults.standard.set(url.lastPathComponent, forKey: "vsr_last_input_name")
        UserDefaults.standard.set(url.path, forKey: "vsr_last_input_abs")
        if copyToLocal && !MediaStorage.isInside(url, folder: lastInputDir) {
            persistInput(url, copyToLocal: true)
        }

        outputURL = nil
        errorMessage = nil
        savedToPhotos = false
        srImage = nil; cropOrigImage = nil; cropSrImage = nil
        outSizeLine = ""
        if let rp = restoredPercent {
            percent = rp
            stage = "素材已恢复"
            statsLine = String(format: "上次记录至 %.0f%%，准备好后可开始", rp)
        } else {
            percent = 0
            stage = "已选择视频"
            statsLine = "正在读取预览…"
        }
        inputDetail = "正在读取视频信息…"

        let asset = AVURLAsset(url: url)
        metadataTask = Task { [weak self] in
            guard let self else { return }
            var detail = "可直接开始超分"
            var w = self.srcW, h = self.srcH
            if let track = try? await asset.loadTracks(withMediaType: .video).first {
                let size = (try? await track.load(.naturalSize)) ?? .zero
                let trans = (try? await track.load(.preferredTransform)) ?? .identity
                w = abs(Int(size.width)); h = abs(Int(size.height))
                if abs(trans.a) < 0.5 { swap(&w, &h) }
                let dur = (try? await asset.load(.duration).seconds) ?? 0
                detail = "\(max(1, w))×\(max(1, h)) · \(String(format: "%.1f 秒", dur))"
            }
            if Task.isCancelled || self.inputGeneration != genToken { return }
            self.srcW = max(1, w)
            self.srcH = max(1, h)
            self.inputDetail = detail
            self.statsLine = "准备好后可以开始超分"

            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            // 首屏海报限 960px + 就近关键帧容差：大幅缩短解码时间并避免 4K 全尺寸位图内存峰值
            gen.maximumSize = CGSize(width: 960, height: 960)
            let tol = CMTime(seconds: 1.0, preferredTimescale: 600)
            gen.requestedTimeToleranceBefore = tol
            gen.requestedTimeToleranceAfter = tol
            if let result = try? await gen.image(at: CMTime(seconds: 0.05, preferredTimescale: 600)) {
                guard !Task.isCancelled, self.inputGeneration == genToken else { return }
                self.origImage = UIImage(cgImage: result.image)
            }
        }
        appendLog("已添加素材：\(inputTitle)")
        MediaStorage.cleanupOldPickedFiles(folderName: "LastInput", keeping: url)
    }

    /// 仅供模拟器自动化验收（-cleanAutoTest 启动参数）直接调用引擎，绕开模拟器 60 秒 continued task 限制
    func runCleanVerification(input: URL) async {
        isRunning = true
        percent = 0
        outputURL = nil
        stage = "AI 超分推理中"
        let t0 = Date()
        let maxDur = overrideMaxDuration ?? durationValues[min(durationIndex, durationValues.count - 1)]
        let targetSE = effectiveTargetShortEdge
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("VideoSR", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let outURL = dir.appendingPathComponent("sim_verify_out.mp4")
        try? FileManager.default.removeItem(at: outURL)
        let eng = VideoEngine()
        do {
            try await eng.run(input: input, output: outURL, spec: selectedModel,
                              maxDuration: maxDur, forceCPU: true, targetShortEdge: targetSE, softening: SharpnessStyle.softening(forRaw: UserDefaults.standard.string(forKey: "vsr_sharpness_style")),
                              onMeta: { _ in },
                              onStage: { st in Task { @MainActor in self.stage = st } },
                              onLog: { l in Task { @MainActor in self.logs.append(l) } },
                              onProgress: { pr in
                                  Task { @MainActor in
                                      self.percent = pr.percent
                                      self.statsLine = String(format: "AI 超分中 · %d/%d 帧 (%.1f%%)", pr.frame, pr.total, pr.percent)
                                  }
                              },
                              onPreview: { pv in
                                  Task { @MainActor in
                                      self.origImage = pv.origFull
                                      self.srImage = pv.srFull
                                      self.cropOrigImage = pv.cropOrig
                                      self.cropSrImage = pv.cropSr
                                  }
                              })
            let attrs = try? FileManager.default.attributesOfItem(atPath: outURL.path)
            let sz = (attrs?[.size] as? Int64) ?? 0
            let asset = AVURLAsset(url: outURL)
            let dur = (try? await asset.load(.duration).seconds) ?? 0
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let ns = (try? await tracks.first?.load(.naturalSize)) ?? .zero
            let aTracks = try await asset.loadTracks(withMediaType: .audio)
            let rep: [String: Any] = [
                "ok": true, "bytes": sz, "durationSec": dur, "width": Int(ns.width), "height": Int(ns.height),
                "hasAudio": !aTracks.isEmpty, "audioTracks": aTracks.count,
                "elapsedSec": Date().timeIntervalSince(t0), "requestedMaxDur": maxDur, "targetShortEdge": targetSE
            ]
            if let d = try? JSONSerialization.data(withJSONObject: rep, options: .prettyPrinted) {
                try? d.write(to: docs.appendingPathComponent("clean_autotest.json"))
            }
            percent = 100
            statsLine = "完成 · 输出 \(Int(ns.width))×\(Int(ns.height)) · \(String(format: "%.2f", dur)) 秒"
            stage = "超分完成"
            outputURL = outURL
        } catch {
            let rep: [String: Any] = ["ok": false, "error": error.localizedDescription, "elapsedSec": Date().timeIntervalSince(t0)]
            if let d = try? JSONSerialization.data(withJSONObject: rep) {
                try? d.write(to: docs.appendingPathComponent("clean_autotest.json"))
            }
            stage = "已中断"
            logs.append("超分失败：\(error.localizedDescription)")
        }
        isRunning = false
    }

    func start() {
        guard !isRunning else { return }
        guard !TaskLifecycleCenter.shared.isBusy else {
            errorMessage = TaskLifecycleError.concurrentTask.localizedDescription
            return
        }
        guard let input = inputURL else {
            errorMessage = "请先选择视频"
            return
        }
        let spec = selectedModel
        let maxDur: Double = overrideMaxDuration ?? durationValues[min(durationIndex, 3)]
        let targetSE: Int = effectiveTargetShortEdge

        isRunning = true
        showResumeBanner = false
        UserDefaults.standard.set(selectedModel.id, forKey: "vsr_last_model_id")
        UserDefaults.standard.set(scaleChoice, forKey: "vsr_last_scale_choice")
        UserDefaults.standard.set(selectedRes.id, forKey: "vsr_last_res_id")
        try? "running".write(to: runFlagURL, atomically: true, encoding: .utf8)
        percent = 0
        outputURL = nil
        errorMessage = nil
        savedToPhotos = false
        srImage = nil; cropOrigImage = nil; cropSrImage = nil
        stage = "准备中…"
        statsLine = "正在启动任务…"
        outSizeLine = ""
        logs.removeAll()

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let outDir = docs.appendingPathComponent("VideoSR", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let base = input.deletingPathExtension().lastPathComponent
        let tag = targetSE == 0 ? "原生\(spec.scale)x" : "\(targetSE)P"
        let outURL = outDir.appendingPathComponent("\(base)_AI超分_\(tag).mp4")
        let runToken = UUID()
        runID = runToken

        appendLog("目标输出分辨率：\(targetSE == 0 ? "模型原生" : "\(targetSE)P")，模型：\(spec.title)")
        LiveActivityManager.shared.onLog = { [weak self] s in self?.appendLog(s) }

        let forceCPU = forceCPUStable
        let engine = VideoEngine()
        self.engine = engine
        let resLabel = targetSE == 0 ? "原生\(spec.scale)x" : "\(targetSE)P"

        let started = TaskLifecycleCenter.shared.start(
            kind: "sr",
            title: "ZHYRS 超分辨率",
            subtitle: "准备模型…",
            modelTitle: "ZHYRS · \(spec.title)",
            resolutionLabel: resLabel,
            finishedLabel: "超分完成",
            onCancel: { [weak engine] in engine?.cancel() },
            completion: { [weak self] result in
                guard let self, self.runID == runToken else { return }
                self.runID = nil
                self.isRunning = false
                self.engine = nil
                try? FileManager.default.removeItem(at: self.runFlagURL)
                switch result {
                case .success:
                    self.percent = 100
                    self.stage = "完成"
                    if self.statsLine.isEmpty { self.statsLine = "超分完成" } else { self.statsLine = "超分完成 · " + self.statsLine }
                    self.outputURL = outURL
                    self.appendLog("全部完成，成品已生成")
                case .failure(let error):
                    if TaskLifecycleCenter.isUserCancellation(error) {
                        self.stage = "已停止"
                        self.statsLine = String(format: "已停在 %.0f%%，点击开始可重新运行", self.percent)
                        self.appendLog("任务已停止")
                    } else {
                        self.stage = "已中断"
                        self.errorMessage = error.localizedDescription
                        self.appendLog("处理出错：\(error.localizedDescription)")
                    }
                }
            },
            operation: { progress in
                try await engine.run(
                    input: input,
                    output: outURL,
                    spec: spec,
                    maxDuration: maxDur,
                    forceCPU: forceCPU,
                    targetShortEdge: targetSE,
                    softening: SharpnessStyle.softening(forRaw: UserDefaults.standard.string(forKey: "vsr_sharpness_style")),
                    onMeta: { meta in
                        Task { @MainActor in
                            if self.isRunning {
                                self.outSizeLine = "目标输出 \(meta.outWidth)×\(meta.outHeight) · 共约 \(meta.totalFrames) 帧 · 每帧 \(meta.tilesPerFrame) 瓦片"
                            }
                        }
                    },
                    onStage: { st in
                        Task { @MainActor in
                            if self.isRunning && self.stage != st { self.stage = st }
                            TaskLifecycleCenter.shared.updateStatus(st)
                        }
                    },
                    onLog: { line in
                        DispatchQueue.main.async { self.appendLog(line) }
                    },
                    onProgress: { p in
                        progress(percent: p.percent, frame: p.frame, total: p.total, fps: p.fps, eta: p.eta)
                        Task { @MainActor in
                            let now = Date()
                            guard self.isRunning else { return }
                            if now.timeIntervalSince(self.lastProgressUIUpdate) >= 0.2 || p.percent >= 99.5 {
                                self.pendingProgressUI = nil
                                self.applyProgressUI(p)
                            } else {
                                self.pendingProgressUI = p
                                if !self.progressFlushScheduled {
                                    self.progressFlushScheduled = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                        Task { @MainActor in
                                            self.progressFlushScheduled = false
                                            if let pend = self.pendingProgressUI, self.isRunning {
                                                self.pendingProgressUI = nil
                                                self.applyProgressUI(pend)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    },
                    onPreview: { pv in
                        Task { @MainActor in
                            let now = Date()
                            guard self.isRunning else { return }
                            guard now.timeIntervalSince(self.lastPreviewUIUpdate) >= 0.45 || self.srImage == nil else { return }
                            self.lastPreviewUIUpdate = now
                            self.origImage = pv.origFull
                            self.srImage = pv.srFull
                            self.cropOrigImage = pv.cropOrig
                            self.cropSrImage = pv.cropSr
                        }
                    }
                )
            }
        )
        if !started {
            isRunning = false
            runID = nil
            self.engine = nil
            try? FileManager.default.removeItem(at: runFlagURL)
        }
    }

    func stop() {
        engine?.cancel()
        TaskLifecycleCenter.shared.cancelCurrent()
    }

    func saveToPhotos() {
        guard let url = outputURL else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { self.errorMessage = "没有相册写入权限" }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } completionHandler: { ok, err in
                DispatchQueue.main.async {
                    if ok { self.savedToPhotos = true }
                    else { self.errorMessage = err?.localizedDescription ?? "保存失败" }
                }
            }
        }
    }
}

// MARK: - Liquid Glass 通用样式（iOS 26+ 原生液态玻璃，iOS 17–25 降级毛玻璃）

enum VSRAnim {
    static let press = Animation.spring(response: 0.22, dampingFraction: 0.88, blendDuration: 0)
    static let morph = Animation.spring(response: 0.34, dampingFraction: 0.90, blendDuration: 0)
    static let snappy = Animation.spring(response: 0.28, dampingFraction: 0.91, blendDuration: 0)
    static let gentle = Animation.spring(response: 0.42, dampingFraction: 0.94, blendDuration: 0)
    static let bouncy = Animation.spring(response: 0.34, dampingFraction: 0.56, blendDuration: 0)
    static let tabSwitch = Animation.spring(response: 0.40, dampingFraction: 0.66, blendDuration: 0)
}


private struct VSRGlassLiteKey: EnvironmentKey {
    static let defaultValue: Bool = false
}
extension EnvironmentValues {
    var vsrGlassLite: Bool {
        get { self[VSRGlassLiteKey.self] }
        set { self[VSRGlassLiteKey.self] = newValue }
    }
}

private struct VSRCardGlassMod: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color?
    let liteCard: Bool
    @Environment(\.vsrGlassLite) private var lowPower
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), !lowPower, !liteCard {
            if let tint = tint {
                content.glassEffect(.regular.tint(tint), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
        } else {
            // 省电/轻量模式：无实时背景折射采样，GPU 开销极低
            content
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.8))
        }
    }
}

private struct VSRCapsuleGlassMod: ViewModifier {
    let tint: Color?
    @Environment(\.vsrGlassLite) private var lowPower
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), !lowPower {
            if let tint = tint {
                content.glassEffect(.regular.tint(tint).interactive(), in: Capsule())
            } else {
                content.glassEffect(.regular.interactive(), in: Capsule())
            }
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.8))
        }
    }
}

extension View {
    /// 普通液态玻璃容器（卡片用）
    @ViewBuilder
    func vsrGlassCard(cornerRadius: CGFloat = 28, tint: Color? = nil, lite: Bool = false) -> some View {
        self.modifier(VSRCardGlassMod(cornerRadius: cornerRadius, tint: tint, liteCard: lite))
    }

    /// 可交互按压形变的液态玻璃胶囊
    @ViewBuilder
    func vsrInteractiveCapsule(tint: Color? = nil) -> some View {
        self.modifier(VSRCapsuleGlassMod(tint: tint))
    }

    @ViewBuilder
    func vsrSoftScrollEdge() -> some View {
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }
}

private struct LegacyPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.965 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(VSRAnim.snappy, value: configuration.isPressed)
    }
}

/// 分辨率玻璃胶囊：选中项共享 glassEffectID，切换时液态形变滑过去
private struct ResolutionCapsuleModifier: ViewModifier {
    let isSelected: Bool
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if isSelected {
                content
                    .glassEffect(.regular.tint(Color.primary).interactive(), in: Capsule())
                    .glassEffectID("vsr.activeResolution", in: namespace)
            } else {
                content
                    .glassEffect(.regular.interactive(), in: Capsule())
                    .glassEffectTransition(.materialize)
            }
        } else {
            content
                .background(Capsule().fill(isSelected ? AnyShapeStyle(Color.primary) : AnyShapeStyle(.ultraThinMaterial)))
                .overlay(Capsule().strokeBorder(Color.primary.opacity(isSelected ? 0 : 0.08), lineWidth: 0.5))
                .scaleEffect(isSelected ? 1.03 : 1)
        }
    }
}

/// 时长分段选择：玻璃滑块液态移动
private struct DurationThumbModifier: ViewModifier {
    let namespace: Namespace.ID
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular.tint(Color.primary).interactive(), in: Capsule())
                .glassEffectID("vsr.activeDuration", in: namespace)
        } else {
            content
                .background(Capsule().fill(Color(.systemBackground)))
                .shadow(color: .black.opacity(0.08), radius: 6, x: 0, y: 2)
        }
    }
}

private struct ModelCardGlassModifier: ViewModifier {
    let isSelected: Bool
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if isSelected {
                content
                    .glassEffect(.regular.tint(Color.primary.opacity(0.14)).interactive(), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            } else {
                content
                    .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
        } else {
            content
                .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.ultraThinMaterial))
                .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(isSelected ? Color.primary.opacity(0.06) : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(isSelected ? Color.primary.opacity(0.85) : Color.primary.opacity(0.06), lineWidth: isSelected ? 1.5 : 0.6))
                .scaleEffect(isSelected ? 1.0 : 0.995)
        }
    }
}

/// 黑白流光玻璃底衬：给液态玻璃提供柔和可折射的光影（纯黑白，不破坏配色）
struct GlassBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("vsr_bg_anim_enabled") private var bgAnimEnabled = true
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false
    @Environment(\.scenePhase) private var scenePhase
    let isRunning: Bool
    @State private var drift = false

    private var animating: Bool { drift && !reduceMotion && bgAnimEnabled && !lowPowerUI && !isRunning && scenePhase == .active }

    var body: some View {
        ZStack {
            (scheme == .dark ? Color.black : Color(white: 0.955))
                .ignoresSafeArea()

            if !lowPowerUI {
            // 左上珍珠高光
            RadialGradient(
                colors: scheme == .dark
                    ? [Color(white: 0.32, opacity: 0.42), Color.clear]
                    : [Color.white, Color.clear],
                center: .center, startRadius: 0, endRadius: 260
            )
            .frame(width: 540, height: 540)
            .offset(x: animating ? -90 : -130, y: animating ? -260 : -310)
            .scaleEffect(animating ? 1.08 : 0.96)

            // 中右银灰雾带
            RadialGradient(
                colors: scheme == .dark
                    ? [Color(white: 0.26, opacity: 0.34), Color.clear]
                    : [Color(white: 0.80, opacity: 0.50), Color.clear],
                center: .center, startRadius: 0, endRadius: 240
            )
            .frame(width: 480, height: 620)
            .offset(x: animating ? 125 : 90, y: animating ? 40 : 120)
            .scaleEffect(animating ? 0.95 : 1.06)

            // 下方柔光斑
            RadialGradient(
                colors: scheme == .dark
                    ? [Color(white: 0.30, opacity: 0.28), Color.clear]
                    : [Color.white.opacity(0.95), Color.clear],
                center: .center, startRadius: 0, endRadius: 250
            )
            .frame(width: 500, height: 520)
            .offset(x: animating ? -70 : -30, y: animating ? 320 : 370)
            .scaleEffect(animating ? 1.05 : 0.94)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .animation(
            animating
                ? .easeInOut(duration: isRunning ? 20 : 12).repeatForever(autoreverses: true)
                : .easeOut(duration: 0.6),
            value: animating
        )
        .onAppear { drift = true }
    }
}

private struct GlassProgressBar: View {
    let percent: Double
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10))
                Capsule()
                    .fill(LinearGradient(
                        colors: [Color.primary.opacity(0.95), Color.primary.opacity(0.72)],
                        startPoint: .leading, endPoint: .trailing
                    ))
                    .frame(width: max(0, min(1, percent / 100)) * geo.size.width)
            }
        }
        .frame(height: 8)
        .animation(VSRAnim.gentle, value: percent)
    }
}

// MARK: - 黑白 Liquid Glass 界面（颜色用语义色，自动跟随系统深浅色模式）

struct ContentView: View {
    @ObservedObject var vm: VideoSRViewModel
    init(vm: VideoSRViewModel) { self.vm = vm }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showFileImporter = false
    @State private var showModelImporter = false
    @State private var showURLImport = false
    @State private var modelURLText = ""
    @State private var modelToDelete: SRModelSpec?
    @State private var photoItem: PhotosPickerItem?
    @Namespace private var scaleNS
    @AppStorage("vsr_appearance_mode") private var appearanceMode: Int = 0
    private var preferredScheme: ColorScheme? {
        appearanceMode == 1 ? .light : (appearanceMode == 2 ? .dark : nil)
    }
    private var testInitDivider: CGFloat {
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: "-initDivider"), i + 1 < a.count, let v = Double(a[i + 1]) { return CGFloat(v) }
        return 0.5
    }
    private var testInitZoom: CGFloat {
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: "-initZoom"), i + 1 < a.count, let v = Double(a[i + 1]) { return CGFloat(v) }
        return 1.0
    }
    @State private var autoTested = false
    @Namespace private var resNS
    @Namespace private var durNS
    @Namespace private var previewNS

    private var canStart: Bool { !vm.isRunning && vm.inputURL != nil }
    private var activeResKey: String { vm.activeResKey }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    headerSection
                    sourceSection
                    resumeBannerContent
                    resolutionSection
                    modelSection.id("modelSection")
                    durationSection
                    actionButtons
                    statusSection.id("statusCard")
                    logsSection
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 32)
            }
            .onAppear {
                let args = ProcessInfo.processInfo.arguments
                if args.contains("-showStatus") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                        withAnimation { scrollProxy.scrollTo("statusCard", anchor: .top) }
                    }
                }
                if args.contains("-showModels") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        withAnimation { scrollProxy.scrollTo("modelSection", anchor: .top) }
                    }
                }
            }
            }
            .vsrSoftScrollEdge()
            .scrollContentBackground(.hidden)
            .background(GlassBackdrop(isRunning: vm.isRunning).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 6) {
                        Image(systemName: "drop.fill").font(.caption)
                        Text("ZHYRS").font(.headline)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .preferredColorScheme(preferredScheme)
        .animation(VSRAnim.morph, value: vm.selectedRes)
        .animation(VSRAnim.morph, value: vm.selectedModel)
        .animation(VSRAnim.morph, value: vm.durationIndex)
        .animation(VSRAnim.morph, value: vm.isRunning)
        .animation(VSRAnim.snappy, value: vm.previewMode)
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first { vm.importExternalVideo(url) }
        }
        .fileImporter(isPresented: $showModelImporter, allowedContentTypes: Self.modelImportTypes, allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { vm.importModelFiles(urls) }
        }
        .alert("删除自定义模型？", isPresented: Binding(get: { modelToDelete != nil }, set: { if !$0 { modelToDelete = nil } })) {
            Button("取消", role: .cancel) { modelToDelete = nil }
            Button("删除", role: .destructive) {
                if let m = modelToDelete { withAnimation(VSRAnim.morph) { vm.deleteCustomModel(m) } }
                modelToDelete = nil
            }
        } message: {
            Text("将从本机移除「\(modelToDelete?.title ?? "")」（\(modelToDelete?.weightMB ?? "")），不影响其他文件。")
        }
        .onChange(of: photoItem) { _, newItem in
            guard let newItem = newItem else { return }
            vm.importPickedVideo(newItem)
            photoItem = nil
        }
        .alert("提示", isPresented: Binding(get: { vm.errorMessage != nil }, set: { if !$0 { vm.errorMessage = nil } })) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(vm.errorMessage ?? "")
        }
        .onAppear {
            vm.loadCustomModels()
            let launchArgs = ProcessInfo.processInfo.arguments
            if !launchArgs.contains("-autotest") {
                vm.restoreLastSession()
            } else {
                // 测试模式也清理遗留 flag
                vm.clearStaleFlagOnly()
            }
            vm.appendLog("ZHYRS 已启动 · Liquid Glass · 支持最大 2GB 外部模型导入")
            let args = ProcessInfo.processInfo.arguments
            if let ii = args.firstIndex(of: "-importModel"), ii + 1 < args.count {
                let importPath = args[ii + 1]
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    vm.importModelFiles([URL(fileURLWithPath: importPath)])
                }
            }
            runAutoTestIfNeeded()
        }
    }

    // MARK: 子视图

    private var appearanceButton: some View {
        Button {
            withAnimation(VSRAnim.snappy) { appearanceMode = (appearanceMode + 1) % 3 }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: appearanceMode == 1 ? "sun.max.fill" : (appearanceMode == 2 ? "moon.fill" : "circle.lefthalf.filled"))
                    .font(.caption)
                Text(appearanceMode == 1 ? "浅色" : (appearanceMode == 2 ? "深色" : "外观"))
                    .font(.caption.weight(.medium))
            }
            .foregroundColor(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .modifier(AppearanceGlassButtonStyle())
        .accessibilityLabel("切换外观深浅色模式")
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                Text("ZHYRS")
                    .font(.system(size: 27, weight: .bold, design: .rounded))
                Spacer()
                appearanceButton
            }
            HStack(spacing: 8) {
                Text("本地 AI 超分 · 不上传任何数据")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Text("Liquid Glass")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .modifier(PillBadgeStyle())
            }
        }
        .padding(.horizontal, 2)
        .padding(.top, 4)
    }

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("选择视频", systemImage: "film")
                .font(.headline)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    ZStack {
                        Circle().fill(Color.primary.opacity(0.08)).frame(width: 44, height: 44)
                        Image(systemName: vm.inputURL == nil ? "video.badge.plus" : "checkmark.circle.fill")
                            .font(.title3)
                            .contentTransition(.symbolEffect(.replace))
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(vm.inputURL == nil ? "点击选择视频" : vm.inputTitle)
                            .font(.headline)
                            .lineLimit(1)
                        Text(vm.inputURL == nil ? "支持相册与文件导入，也可直接分享视频" : vm.inputDetail)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 10) {
                    let hasInput = vm.inputURL != nil
                    PhotosPicker(selection: $photoItem, matching: .videos) {
                        Label(hasInput ? "更换视频" : "从相册选择", systemImage: "photo.on.rectangle")
                            .font(.footnote.weight(.medium))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(LegacyPressStyle())
                    .modifier(SourceChipStyle(tinted: true))

                    Button {
                        showFileImporter = true
                    } label: {
                        Label("从文件选择", systemImage: "folder")
                            .font(.footnote.weight(.medium))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(LegacyPressStyle())
                    .modifier(SourceChipStyle(tinted: false))
                    Spacer(minLength: 0)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .vsrGlassCard(cornerRadius: 26)
        }
    }

    @ViewBuilder
    private var resumeBannerContent: some View {
        if vm.showResumeBanner {
            HStack(spacing: 10) {
                Image(systemName: "arrow.clockwise.circle.fill").font(.subheadline)
                Text("上次超分未完成，素材已恢复并开启稳定CPU，点击下方「开始超分」继续")
                    .font(.caption)
                Spacer(minLength: 4)
                Button { withAnimation { vm.showResumeBanner = false } } label: {
                    Image(systemName: "xmark").font(.caption2)
                }.buttonStyle(.plain)
            }
            .padding(12)
            .vsrGlassCard(cornerRadius: 20)
            .transition(.opacity)
        }
    }

    private func scalePill(title: String, key: String) -> some View {
        let sel = vm.scaleChoice == key
        return Button {
            withAnimation(reduceMotion ? nil : VSRAnim.morph) {
                vm.scaleChoice = key
                if key != "auto" { vm.overrideTargetShortEdge = nil }
            }
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundColor(sel ? .primary : .secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .modifier(PillGlassIfSelected(selected: sel, id: "vsr.scaleChoice", ns: scaleNS))
    }

    private var resolutionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Label("输出分辨率", systemImage: "rectangle.expand.vertical")
                    .font(.headline)
                Spacer()
                Text(vm.estOutputText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .contentTransition(.opacity)
            }

            if #available(iOS 26.0, *) {
                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        ForEach(ResPreset.all) { opt in
                            resolutionButton(opt)
                        }
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 4)
            } else {
                HStack(spacing: 8) {
                    ForEach(ResPreset.all) { opt in
                        resolutionButton(opt)
                    }
                }
            }
        }
    }

    private func resolutionButton(_ opt: ResPreset) -> some View {
        let isSelected = vm.scaleChoice == "auto" && activeResKey == opt.id
        return Button {
            withAnimation(reduceMotion ? nil : VSRAnim.morph) {
                vm.selectedRes = opt
                vm.overrideTargetShortEdge = nil
                vm.scaleChoice = "auto"
            }
        } label: {
            Text(opt.title)
                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                .foregroundColor(isSelected ? Color(.systemBackground) : .primary)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .modifier(ResolutionCapsuleModifier(isSelected: isSelected, namespace: resNS))
        .disabled(vm.isRunning)
        .opacity(vm.isRunning && !isSelected ? 0.72 : 1)
    }

    static let modelImportTypes: [UTType] = [
        UTType(filenameExtension: "mlmodelc") ?? .item,
        UTType(filenameExtension: "mlpackage") ?? .item,
        UTType(filenameExtension: "mlmodel") ?? .item,
        .zip,
        .item,
    ]

    private var modelSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("AI 模型", systemImage: "cpu")
                    .font(.headline)
                Spacer()
                Text("支持 ≤ 2GB 模型")
                    .font(.caption2.weight(.medium))
                    .foregroundColor(.secondary)
            }

            VStack(spacing: 6) {
                ForEach(vm.allModels) { spec in
                    modelRow(spec)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    Text("放大倍率").font(.subheadline.weight(.semibold))
                    Button {
                        withAnimation(VSRAnim.snappy) {
                            vm.forceCPUStable.toggle()
                            UserDefaults.standard.set(vm.forceCPUStable, forKey: "vsr_force_cpu_stable")
                        }
                    } label: {
                        Text(vm.forceCPUStable ? "稳定CPU·开" : "稳定CPU")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(vm.forceCPUStable ? Color.white : .primary)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(vm.forceCPUStable ? Color.gray.opacity(0.8) : Color.primary.opacity(0.07)))
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 4)
                    Text(vm.estOutputText).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                }
                HStack(spacing: 5) {
                    scalePill(title: "自动", key: "auto")
                    scalePill(title: "1×", key: "1")
                    scalePill(title: "2×", key: "2")
                    scalePill(title: "4×", key: "4")
                    scalePill(title: "原生", key: "native")
                }
            }
            .disabled(vm.isRunning)
            .opacity(vm.isRunning ? 0.75 : 1)

            HStack(spacing: 10) {
                Button {
                    guard !vm.isImportingModel else { return }
                    showModelImporter = true
                } label: {
                    Label("导入模型", systemImage: "plus.square.on.square")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .contentShape(Capsule())
                }
                .buttonStyle(LegacyPressStyle())
                .vsrInteractiveCapsule(tint: Color.primary.opacity(0.10))
                .disabled(vm.isImportingModel || vm.isRunning)

                Button {
                    withAnimation(reduceMotion ? nil : VSRAnim.morph) { showURLImport.toggle() }
                } label: {
                    Label("链接下载", systemImage: "link")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .contentShape(Capsule())
                }
                .buttonStyle(LegacyPressStyle())
                .vsrInteractiveCapsule(tint: nil)
                .disabled(vm.isImportingModel || vm.isRunning)
            }

            if showURLImport {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("粘贴模型下载链接（.zip / .mlpackage / .mlmodelc）", text: $modelURLText)
                        .font(.footnote)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.06)))
                    HStack {
                        Text("支持 zip 压缩包或已编译模型，上限 2GB")
                            .font(.caption2).foregroundColor(.secondary)
                        Spacer()
                        Button("下载并导入") {
                            let urlText = modelURLText
                            modelURLText = ""
                            withAnimation(VSRAnim.snappy) { showURLImport = false }
                            vm.importModelFromURLString(urlText)
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.primary)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .vsrInteractiveCapsule(tint: Color.primary.opacity(0.12))
                        .buttonStyle(.plain)
                        .disabled(vm.isImportingModel || modelURLText.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                .padding(14)
                .vsrGlassCard(cornerRadius: 22)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if vm.isImportingModel {
                HStack(spacing: 10) {
                    ProgressView().scaleEffect(0.85)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(vm.modelImportStatus).font(.footnote.weight(.medium))
                        Text("大模型首次编译和加载会占用较多内存，请稍候")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                    Spacer()
                }
                .padding(14)
                .vsrGlassCard(cornerRadius: 22)
                .transition(.opacity)
            }

            Text("支持 zip / .mlmodelc / .mlpackage，保存在本机")
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .animation(VSRAnim.morph, value: vm.customModels.count)
        .animation(VSRAnim.morph, value: vm.isImportingModel)
    }

    private func modelRow(_ spec: SRModelSpec) -> some View {
        let selected = vm.selectedModel.id == spec.id
        let isCustom = spec.customFileName != nil
        return HStack(spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : VSRAnim.morph) {
                    vm.selectedModel = spec
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundColor(selected ? .primary : .secondary)
                        .contentTransition(.symbolEffect(.replace))
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(spec.title).font(.subheadline.weight(.semibold)).foregroundColor(.primary).lineLimit(1)
                            Text("\(spec.scale)×")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.primary.opacity(0.09)))
                                .foregroundColor(.primary)
                        }
                        Text(spec.detail).font(.caption).foregroundColor(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isCustom {
                Button {
                    modelToDelete = spec
                } label: {
                    Image(systemName: "trash")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .padding(10)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(vm.isRunning)
            }
        }
        .padding(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: isCustom ? 4 : 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(ModelCardGlassModifier(isSelected: selected))
        .disabled(vm.isRunning && !isCustom)
        .opacity(vm.isRunning && !selected ? 0.78 : 1)
    }

    private var durationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("处理范围", systemImage: "clock")
                .font(.headline)
            if #available(iOS 26.0, *) {
                GlassEffectContainer(spacing: 6) {
                    HStack(spacing: 4) {
                        ForEach(0..<4, id: \.self) { i in
                            durationButton(i)
                        }
                    }
                    .padding(4)
                    .glassEffect(.regular, in: Capsule())
                }
            } else {
                HStack(spacing: 4) {
                    ForEach(0..<4, id: \.self) { i in
                        durationButton(i)
                    }
                }
                .padding(4)
                .background(Capsule().fill(Color.primary.opacity(0.06)))
            }
        }
    }

    private func durationButton(_ i: Int) -> some View {
        let selected = vm.durationIndex == i
        return Button {
            withAnimation(reduceMotion ? nil : VSRAnim.morph) {
                vm.durationIndex = i
                vm.overrideMaxDuration = nil
            }
        } label: {
            Text(vm.durationTitles[i])
                .font(.subheadline.weight(selected ? .semibold : .medium))
                .foregroundColor(selected ? Color(.systemBackground) : .primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .modifier(SelectedOnlyThumb(selected: selected, modifier: DurationThumbModifier(namespace: durNS)))
        .disabled(vm.isRunning)
    }

    private var actionButtons: some View {
        VStack(spacing: 10) {
            Button {
                vm.start()
            } label: {
                HStack(spacing: 8) {
                    if vm.isRunning {
                        ProgressView().tint(Color(.systemBackground)).scaleEffect(0.85)
                    } else {
                        Image(systemName: "sparkles")
                            .contentTransition(.symbolEffect(.replace))
                    }
                    Text(vm.isRunning ? "正在超分…" : "开始超分")
                        .font(.system(size: 17, weight: .semibold))
                }
                .foregroundColor(canStart || vm.isRunning ? Color(.systemBackground) : Color.secondary)
                .frame(maxWidth: .infinity)
                .frame(height: 56)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .vsrInteractiveCapsule(tint: canStart || vm.isRunning ? Color.primary : nil)
            .scaleEffect(vm.isRunning ? 0.99 : 1)
            .allowsHitTesting(canStart)
            .accessibilityAddTraits(canStart ? .isButton : [])
            .opacity(!canStart && !vm.isRunning ? 0.75 : 1)

            if vm.isRunning {
                Button {
                    vm.stop()
                } label: {
                    Label("停止任务", systemImage: "stop.circle")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .contentShape(Capsule())
                }
                .buttonStyle(LegacyPressStyle())
                .vsrInteractiveCapsule(tint: nil)
                .transition(.asymmetric(
                    insertion: .move(edge: .top).combined(with: .opacity),
                    removal: .opacity.combined(with: .scale(scale: 0.96))
                ))
            }
        }
    }

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Circle()
                    .fill(vm.isRunning ? Color.primary : (vm.percent >= 100 ? Color.primary : Color.secondary.opacity(0.4)))
                    .frame(width: 7, height: 7)
                    .scaleEffect(vm.isRunning ? 1.25 : 1)
                Text(vm.stage).font(.subheadline.weight(.semibold)).lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .layoutPriority(1)
                Spacer()
                Text("\(Int(vm.percent.rounded()))%")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .contentTransition(.numericText())
            }

            GlassProgressBar(percent: vm.percent)

            Text(vm.statsLine).font(.caption).foregroundColor(.secondary)
                .animation(VSRAnim.snappy, value: vm.statsLine)
            if !vm.outSizeLine.isEmpty {
                Text(vm.outSizeLine).font(.caption2).foregroundColor(.secondary)
            }

            HStack(spacing: 6) {
                previewTab(title: "滑块对比", icon: "slider.horizontal.below.rectangle", index: 0)
                previewTab(title: "1:1 滑块", icon: "magnifyingglass", index: 1)
                previewTab(title: "双图并排", icon: "rectangle.split.2x1", index: 2)
                Spacer(minLength: 0)
            }
            .padding(.top, 2)

            if vm.previewMode == 0 {
                BeforeAfterCompareView(orig: vm.origImage, sr: vm.srImage, leftTitle: "原图", rightTitle: "AI 超分",
                                       height: 205, initialDivider: testInitDivider, initialZoom: testInitZoom)
                    .transition(.opacity)
            } else if vm.previewMode == 1 {
                BeforeAfterCompareView(orig: vm.cropOrigImage, sr: vm.cropSrImage, leftTitle: "原图 1:1", rightTitle: "AI 细节 1:1",
                                       height: 195, initialDivider: testInitDivider, initialZoom: testInitZoom)
                    .transition(.opacity)
            } else {
                HStack(spacing: 10) {
                    previewBox("原图", vm.origImage)
                    previewBox("超分后", vm.srImage)
                }
                .transition(.opacity)
            }

            if let out = vm.outputURL {
                Divider().overlay(Color.primary.opacity(0.08))
                Text("成品：\(out.lastPathComponent)").font(.caption).foregroundColor(.secondary)
                HStack(spacing: 12) {
                    Button {
                        vm.saveToPhotos()
                    } label: {
                        Label(vm.savedToPhotos ? "已存入相册" : "保存到相册", systemImage: vm.savedToPhotos ? "checkmark" : "square.and.arrow.down")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(LegacyPressStyle())
                    .vsrInteractiveCapsule(tint: nil)
                    .disabled(vm.savedToPhotos)

                    ShareLink(item: out) {
                        Label("分享 / 导出", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(LegacyPressStyle())
                    .modifier(ShareGlassChip())
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vsrGlassCard(cornerRadius: 24, lite: true)
    }

    private func previewTab(title: String, icon: String, index: Int) -> some View {
        let selected = vm.previewMode == index
        return Button {
            withAnimation(reduceMotion ? nil : VSRAnim.snappy) { vm.previewMode = index }
        } label: {
            Label(title, systemImage: icon)
                .font(.footnote.weight(selected ? .semibold : .medium))
                .foregroundColor(selected ? .primary : .secondary)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .modifier(PillGlassIfSelected(selected: selected, id: "vsr.previewMode", ns: previewNS))
    }

    private var logsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(reduceMotion ? nil : VSRAnim.morph) { vm.showLogs.toggle() }
            } label: {
                HStack {
                    Label("运行日志", systemImage: "terminal")
                        .font(.headline).foregroundColor(.primary)
                    Spacer()
                    Text(vm.showLogs ? "收起" : "展开")
                        .font(.caption).foregroundColor(.secondary)
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                        .rotationEffect(.degrees(vm.showLogs ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if vm.showLogs {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(vm.logs.enumerated()), id: \.offset) { idx, line in
                                Text(line).font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(.secondary).frame(maxWidth: .infinity, alignment: .leading).id(idx)
                            }
                        }.padding(10)
                    }
                    .frame(height: 150)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.primary.opacity(0.04)))
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    .onChange(of: vm.logs.count) { _, n in
                        if n > 0 { proxy.scrollTo(n - 1, anchor: .bottom) }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vsrGlassCard(cornerRadius: 26)
    }

    private func previewBox(_ title: String, _ img: UIImage?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundColor(.secondary)
            ZStack {
                Color.black
                if let img = img {
                    Image(uiImage: img).resizable().scaledToFit()
                } else {
                    Text("等待输出").font(.caption2).foregroundColor(.gray)
                }
            }
            .frame(height: 118)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .frame(maxWidth: .infinity)
    }

    private func runAutoTestIfNeeded() {
        guard !autoTested else { return }
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-autotest"), i + 1 < args.count else { return }
        autoTested = true
        let url = URL(fileURLWithPath: args[i + 1])
        if let mi = args.firstIndex(of: "-model"), mi + 1 < args.count {
            // 优先匹配内置或已加载的自定义模型
            if let spec = vm.allModels.first(where: { $0.id == args[mi + 1] }) {
                vm.selectedModel = spec
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    if let spec = vm.allModels.first(where: { $0.id == args[mi + 1] }) {
                        vm.selectedModel = spec
                    }
                }
            }
        }
        if let di = args.firstIndex(of: "-maxdur"), di + 1 < args.count, let d = Double(args[di + 1]) {
            vm.overrideMaxDuration = d
        }
        if let sci = args.firstIndex(of: "-scaleChoice"), sci + 1 < args.count {
            vm.scaleChoice = args[sci + 1]
        }
        if let ri = args.firstIndex(of: "-resShort"), ri + 1 < args.count, let r = Int(args[ri + 1]) {
            vm.overrideTargetShortEdge = r
        }
        vm.setInput(url)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { vm.start() }
    }
}

// MARK: - 小型样式辅助

private struct PillBadgeStyle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.tint(Color.primary.opacity(0.06)), in: Capsule())
        } else {
            content.background(Capsule().fill(Color.primary.opacity(0.07)))
        }
    }
}

private struct SourceChipStyle: ViewModifier {
    let tinted: Bool
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if tinted {
                content.glassEffect(.regular.tint(Color.primary.opacity(0.10)).interactive(), in: Capsule())
            } else {
                content.glassEffect(.regular.interactive(), in: Capsule())
            }
        } else {
            content
                .background(Capsule().fill(tinted ? Color.primary.opacity(0.08) : Color.clear))
                .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.3), lineWidth: 0.8))
        }
    }
}

private struct ShareGlassChip: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content.background(Capsule().fill(Color.primary.opacity(0.06)))
        }
    }
}

private struct SelectedOnlyThumb<M: ViewModifier>: ViewModifier {
    let selected: Bool
    let modifier: M
    func body(content: Content) -> some View {
        if selected {
            content.modifier(modifier)
        } else {
            content
        }
    }
}

private struct AppearanceGlassButtonStyle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content.background(Capsule().fill(Color.primary.opacity(0.08)))
        }
    }
}

private struct PillGlassIfSelected: ViewModifier {
    let selected: Bool
    let id: String
    let ns: Namespace.ID
    @Environment(\.vsrGlassLite) private var lowPower
    func body(content: Content) -> some View {
        if selected {
            if lowPower {
                content.background(Capsule().fill(Color.primary.opacity(0.10)))
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.8))
            } else {
            if #available(iOS 26.0, *) {
                content.glassEffect(.regular.tint(Color.primary.opacity(0.12)), in: Capsule()).glassEffectID(id, in: ns)
            } else {
                content.background(Capsule().fill(Color.primary.opacity(0.08)))
            }
            }
        } else {
            content
        }
    }
}

@main
struct VideoSRiOSApp: App {
    var body: some Scene {
        WindowGroup {
            MainTabView()
        }
    }
}

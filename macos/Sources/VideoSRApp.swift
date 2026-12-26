import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - 模型与分辨率选项

struct SRModelOption: Identifiable, Hashable {
    let id: String
    let title: String
    let scaleLabel: String
    let badge: String
    let detail: String
    let scale: Int

    static let all: [SRModelOption] = [
        SRModelOption(id: "general-4x", title: "通用高清（推荐）", scaleLabel: "4x", badge: "", detail: "适合真人、风景和日常视频，速度与画质均衡", scale: 4),
        SRModelOption(id: "x2plus-2x", title: "高画质均衡", scaleLabel: "2x", badge: "", detail: "23 层完整残差网络，细节自然，适合中长视频", scale: 2),
        SRModelOption(id: "x4plus-4x", title: "极致精修", scaleLabel: "4x", badge: "", detail: "官方最高画质模型，细节最丰富，速度较慢（适合短片精修）", scale: 4),
    ]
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
        DurationOption(id: "3", title: "前 3 秒", seconds: 3),
        DurationOption(id: "5", title: "前 5 秒", seconds: 5),
        DurationOption(id: "10", title: "前 10 秒", seconds: 10),
        DurationOption(id: "0", title: "完整视频", seconds: 0),
    ]
}

// MARK: - 视图模型

final class VideoSRViewModel: ObservableObject {
    @Published var inputURL: URL? = nil
    @Published var inputFileSize: String = ""
    @Published var videoThumb: NSImage? = nil

    @Published var selectedModel: SRModelOption = SRModelOption.all[0]
    @Published var selectedDuration: DurationOption = DurationOption.all[0]
    @Published var selectedRes: ResolutionOption = ResolutionOption.all[1]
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
    @Published var previewMode: Int = 0 // 0 = 整帧对比, 1 = 1:1 细节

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
    private var processExited = false
    private var stdoutEOF = false
    private var stderrEOF = false
    private var finalExitCode: Int32 = 0

    private let ffmpegPath = "/Users/zhy/.local/bin/ffmpeg"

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

    func selectVideoPanel() {
        let panel = NSOpenPanel()
        panel.title = "选择要超分的视频"
        let optionalTypes: [UTType?] = [
            UTType("public.matroska"),
            UTType(filenameExtension: "mkv"),
            UTType(filenameExtension: "avi"),
            UTType(filenameExtension: "webm"),
            UTType(filenameExtension: "flv"),
        ]
        panel.allowedContentTypes = [UTType.movie, UTType.video] + optionalTypes.compactMap { $0 }
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            setInput(url)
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
        lastResTag = selectedRes.shortEdge == 0 ? selectedModel.scaleLabel : selectedRes.title
        let rawOut = tmp.appendingPathComponent("\(baseName)_AI超分_\(lastResTag).mp4")
        tempDir = tmp
        workPreviewDir = prev
        rawOutputURL = rawOut

        stage = "正在加载模型…"
        isRunning = true
        appendLog("========== 开始任务 ==========")
        appendLog("模型：\(selectedModel.title)，输出分辨率：\(selectedRes.title)，处理范围：\(selectedDuration.title)")

        let p = Process()
        p.executableURL = pythonBin
        p.arguments = [
            scriptURL.path,
            "--input", input.path,
            "--output", rawOut.path,
            "--workdir", prev.path,
            "--model", selectedModel.id,
            "--max-duration", String(selectedDuration.seconds),
            "--preview-interval", "8",
            "--out-short-edge", String(selectedRes.shortEdge),
        ]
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
            self.stdoutBuffer.append(data)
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
            appendLog("Python 推理进程已启动 (PID: \(p.processIdentifier))，设备：Apple 神经网络引擎 (CoreML ANE)")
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

    func cancel() {
        guard isRunning else { return }
        cancelledByUser = true
        appendLog("用户请求取消任务，正在终止子进程…")
        process?.terminate()
        // 同时杀掉孙进程（python 内部 SIGTERM 会清理 ffmpeg）
        DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) { [weak self] in
            if let p = self?.process, p.isRunning {
                kill(p.processIdentifier, SIGKILL)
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

struct ContentView: View {
    @StateObject private var vm = VideoSRViewModel()

    private var cardBg: Color { Color(NSColor.textBackgroundColor) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                // 标题
                VStack(alignment: .leading, spacing: 4) {
                    Text("VideoSR").font(.system(size: 28, weight: .bold))
                    Text("本地 AI 视频超分 · 不联网不上传 · 完成后自动复制到桌面")
                        .font(.subheadline).foregroundColor(.secondary)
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
                    HStack(spacing: 10) {
                        ForEach(ResolutionOption.all) { opt in
                            Button {
                                if !vm.isRunning { vm.selectedRes = opt }
                            } label: {
                                Text(opt.title)
                                    .font(.system(size: 13, weight: .medium))
                                    .frame(minWidth: 74, minHeight: 32)
                                    .foregroundColor(vm.selectedRes == opt ? Color(NSColor.windowBackgroundColor) : .primary)
                                    .background(RoundedRectangle(cornerRadius: 18).fill(vm.selectedRes == opt ? Color.primary : Color.clear))
                                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.secondary.opacity(0.3), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // 3. 模型与时长（并排两列，简洁）
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("AI 模型").font(.headline)
                        ForEach(SRModelOption.all) { m in
                            Button {
                                if !vm.isRunning { vm.selectedModel = m }
                            } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Text(vm.selectedModel == m ? "●" : "○").font(.system(size: 11))
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(m.title).font(.system(size: 13, weight: .semibold))
                                        Text(m.detail).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer()
                                }
                                .padding(10)
                                .background(RoundedRectangle(cornerRadius: 10).fill(vm.selectedModel == m ? cardBg : Color.clear))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(vm.selectedModel == m ? Color.primary : Color.secondary.opacity(0.25), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("处理范围").font(.headline)
                        Picker("", selection: $vm.selectedDuration) {
                            ForEach(DurationOption.all) { d in Text(d.title).tag(d) }
                        }
                        .labelsHidden()
                        .pickerStyle(.radioGroup)
                        .tint(.primary)
                        .tint(.primary)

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
                VStack(alignment: .leading, spacing: 12) {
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

                    HStack {
                        Button { vm.previewMode = 0 } label: {
                            Text("整帧对比").font(.system(size: 13, weight: vm.previewMode == 0 ? .bold : .regular))
                                .foregroundColor(vm.previewMode == 0 ? .primary : .secondary)
                        }.buttonStyle(.plain)
                        Button { vm.previewMode = 1 } label: {
                            Text("1:1 细节").font(.system(size: 13, weight: vm.previewMode == 1 ? .bold : .regular))
                                .foregroundColor(vm.previewMode == 1 ? .primary : .secondary)
                        }.buttonStyle(.plain)
                        Spacer()
                        if vm.desktopOutputURL != nil {
                            Button("在访达中显示") { vm.revealInFinder() }.buttonStyle(OutlineButtonStyle())
                            Button("播放视频") { vm.playOutput() }.buttonStyle(PrimaryButtonStyle())
                        }
                    }

                    HStack(spacing: 14) {
                        PreviewImageCard(title: vm.previewMode == 0 ? "原图" : "原图放大细节", image: vm.previewMode == 0 ? vm.origImage : vm.cropOrigImage, nearest: vm.previewMode == 1)
                        PreviewImageCard(title: vm.previewMode == 0 ? "超分后（实时）" : "AI 重建细节", image: vm.previewMode == 0 ? vm.srImage : vm.cropSrImage, isActive: vm.isRunning)
                    }
                }
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 14).fill(cardBg))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.2), lineWidth: 1))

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
        .frame(minWidth: 860, minHeight: 760)
        .background(Color(NSColor.windowBackgroundColor))
        .onAppear {
            AppDelegate.sharedVM = vm
            vm.appendLog("VideoSR 已启动 · 本地 CoreML 神经网络引擎 · 自动跟随系统深浅色模式")
            handleArgs()
        }
        .onOpenURL { url in vm.setInput(url) }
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
        if let idx = args.firstIndex(of: "-autotest"), idx + 1 < args.count {
            let url = URL(fileURLWithPath: args[idx + 1])
            if let ri = args.firstIndex(of: "-res"), ri + 1 < args.count,
               let opt = ResolutionOption.all.first(where: { $0.id == args[ri + 1] }) {
                vm.selectedRes = opt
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
                AppDelegate.sharedVM?.setInput(URL(fileURLWithPath: first))
            }
        }
        application.reply(toOpenOrPrint: .success)
    }

    func application(_ application: NSApplication, openFile filename: String) -> Bool {
        DispatchQueue.main.async {
            AppDelegate.sharedVM?.setInput(URL(fileURLWithPath: filename))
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

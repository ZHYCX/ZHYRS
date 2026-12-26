import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - 模型与试跑选项

struct SRModelOption: Identifiable, Hashable {
    let id: String
    let title: String
    let scaleLabel: String
    let badge: String
    let detail: String
    let scale: Int

    static let all: [SRModelOption] = [
        SRModelOption(id: "general-4x", title: "通用高画质增强 · 4倍", scaleLabel: "4x", badge: "新模型推荐", detail: "CoreML 苹果神经网络引擎加速，专为真实视频降噪增强设计，画质与速度双优", scale: 4),
        SRModelOption(id: "x2plus-2x", title: "官方经典 x2plus · 2倍", scaleLabel: "2x", badge: "67MB 大模型", detail: "权重 67 MB（远小于 500MB），23 层完整残差网络细节更锐利，CoreML ANE 加速", scale: 2),
        SRModelOption(id: "x4plus-4x", title: "官方极致 x4plus · 4倍", scaleLabel: "4x", badge: "精修慢速", detail: "权重 67 MB，官方最高画质档位 4 倍输出，适合短片精修（约 1 帧/秒）", scale: 4),
    ]
}

struct DurationOption: Identifiable, Hashable {
    let id: String
    let title: String
    let seconds: Double
    static let all: [DurationOption] = [
        DurationOption(id: "3", title: "仅试跑前 3 秒（极速看效果）", seconds: 3),
        DurationOption(id: "5", title: "仅试跑前 5 秒", seconds: 5),
        DurationOption(id: "10", title: "仅试跑前 10 秒", seconds: 10),
        DurationOption(id: "30", title: "仅试跑前 30 秒", seconds: 30),
        DurationOption(id: "0", title: "处理完整视频", seconds: 0),
    ]
}

// MARK: - 视图模型

final class VideoSRViewModel: ObservableObject {
    @Published var inputURL: URL? = nil
    @Published var inputFileSize: String = ""
    @Published var videoThumb: NSImage? = nil

    @Published var selectedModel: SRModelOption = SRModelOption.all[0]
    @Published var selectedDuration: DurationOption = DurationOption.all[0]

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
        let rawOut = tmp.appendingPathComponent("\(baseName)_AI超分_\(selectedModel.scaleLabel).mp4")
        tempDir = tmp
        workPreviewDir = prev
        rawOutputURL = rawOut

        stage = "正在加载模型…"
        isRunning = true
        appendLog("========== 开始任务 ==========")
        appendLog("模型：\(selectedModel.title)，试跑时长：\(selectedDuration.title)")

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
        var dest = desktop.appendingPathComponent("\(baseName)_AI超分_\(selectedModel.scaleLabel).mp4")
        var idx = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = desktop.appendingPathComponent("\(baseName)_AI超分_\(selectedModel.scaleLabel)_\(idx).mp4")
            idx += 1
        }
        do {
            try FileManager.default.copyItem(at: src, to: dest)
            let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path)
            let sizeMB = ((attrs?[.size] as? Double) ?? 0) / 1024.0 / 1024.0
            desktopOutputURL = dest
            stage = "完成 · 已放到桌面"
            showBanner("✅ 已拷贝到桌面：\(dest.lastPathComponent)（\(String(format: "%.2f", sizeMB)) MB）", isError: false)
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

// MARK: - SwiftUI 界面

struct DropZoneView: View {
    @ObservedObject var vm: VideoSRViewModel

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(vm.isTargeted ? Color.accentColor.opacity(0.16) : Color(NSColor.controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                        .foregroundColor(vm.isTargeted ? Color.accentColor : Color.secondary.opacity(0.45))
                )

            if let url = vm.inputURL {
                HStack(spacing: 14) {
                    Group {
                        if let thumb = vm.videoThumb {
                            Image(nsImage: thumb)
                                .resizable()
                                .scaledToFill()
                        } else {
                            ZStack {
                                Color.secondary.opacity(0.15)
                                Image(systemName: "film")
                                    .font(.system(size: 28))
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .frame(width: 112, height: 68)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .clipped()

                    VStack(alignment: .leading, spacing: 5) {
                        Text(url.lastPathComponent)
                            .font(.headline)
                            .lineLimit(1)
                        Text(url.deletingLastPathComponent().path)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(vm.inputFileSize.isEmpty ? "点击右侧按钮可更换视频" : "\(vm.inputFileSize) · 点击右侧按钮可更换视频")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if !vm.isRunning {
                        Button("更换") { vm.selectVideoPanel() }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(14)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "arrow.down.doc.fill")
                        .font(.system(size: 34))
                        .foregroundColor(.accentColor)
                    Text("把视频拖到这里")
                        .font(.title3.bold())
                    Text("支持 MP4 / MOV / MKV / AVI 等，或点击选择文件")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button("选择视频文件…") { vm.selectVideoPanel() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(vm.isRunning)
                }
                .padding(.vertical, 20)
            }
        }
        .frame(minHeight: 130)
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $vm.isTargeted) { providers in
            vm.handleDrop(providers: providers)
        }
    }
}

struct PreviewImageCard: View {
    let title: String
    let subtitle: String
    let image: NSImage?
    var nearest: Bool = false
    var accent: Color = .secondary
    var isActive: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle().fill(accent).frame(width: 7, height: 7)
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                Text(subtitle).font(.caption2).foregroundColor(.secondary)
            }
            ZStack {
                Color.black.opacity(0.85)
                if let img = image {
                    if nearest {
                        Image(nsImage: img).interpolation(.none).resizable().scaledToFit()
                    } else {
                        Image(nsImage: img).resizable().scaledToFit()
                    }
                } else {
                    VStack(spacing: 8) {
                        if isActive {
                            ProgressView().scaleEffect(0.8)
                            Text("AI 正在推理首帧…").font(.caption).foregroundColor(.gray)
                        } else {
                            Image(systemName: "photo.on.rectangle.angled").font(.title2).foregroundColor(.gray)
                            Text("开始超分后，这里将实时显示 AI 处理画面").font(.caption).foregroundColor(.gray)
                        }
                    }
                }
            }
            .frame(minHeight: 170, maxHeight: 250)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}

struct LogConsoleView: View {
    @ObservedObject var vm: VideoSRViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("AI 实时日志 · 查看 AI 正在做什么", systemImage: "terminal.fill")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("复制日志") {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(vm.logs.joined(separator: "\n"), forType: .string)
                }
                .buttonStyle(.link)
                .font(.caption)
                Button("清空") { vm.logs.removeAll() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(vm.logs.enumerated()), id: \.offset) { idx, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(line.contains("失败") || line.contains("错误") || line.contains("Error") ? Color.red.opacity(0.9) : Color(NSColor.labelColor).opacity(0.85))
                                .textSelection(.enabled)
                                .id(idx)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Color(NSColor.textBackgroundColor).opacity(0.7))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .frame(minHeight: 130, maxHeight: 180)
                .onChange(of: vm.logs.count) {
                    if let last = vm.logs.indices.last {
                        withAnimation(.easeOut(duration: 0.1)) {
                            proxy.scrollTo(last, anchor: .bottom)
                        }
                    }
                }
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var vm = VideoSRViewModel()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // 标题栏
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11).fill(LinearGradient(colors: [.indigo, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                        Image(systemName: "sparkles.tv.fill").font(.system(size: 22)).foregroundColor(.white)
                    }
                    .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("VideoSR · 本地 AI 视频超分辨率").font(.title2.bold())
                        Text("Real-ESRGAN 500MB 内高画质模型 · CoreML 苹果神经网络引擎(ANE)加速 · 完成后自动复制到桌面")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    if vm.isRunning {
                        HStack(spacing: 6) {
                            ProgressView().scaleEffect(0.7)
                            Text("本地 GPU 工作中")
                                .font(.caption.weight(.medium))
                                .foregroundColor(.green)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Color.green.opacity(0.12)).clipShape(Capsule())
                    }
                }

                DropZoneView(vm: vm)
                settingsCard
                progressCard
                LogConsoleView(vm: vm)
            }
            .padding(20)
        }
        .frame(minWidth: 980, minHeight: 760)
        .background(Color(NSColor.underPageBackgroundColor))
        .onAppear {
            AppDelegate.sharedVM = vm
            vm.appendLog("VideoSR 已启动，引擎：CoreML Apple 神经网络引擎(ANE)，编码：VideoToolbox H.264 硬件加速")
            vm.appendLog("提示：直接把视频拖进虚线框，点「开始 AI 超分」即可，成品会自动放到桌面。")
            let args = ProcessInfo.processInfo.arguments
            if args.contains("-testpanel") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    vm.selectVideoPanel()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                    if let openPanel = NSApp.windows.first(where: { (w: NSWindow) -> Bool in w is NSOpenPanel }) as? NSOpenPanel {
                        openPanel.cancel(nil)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        FileManager.default.createFile(atPath: "/tmp/videosr_panel_ok.flag", contents: Data("ok".utf8))
                    }
                }
            }
            if let idx = args.firstIndex(of: "-autotest"), idx + 1 < args.count {
                let url = URL(fileURLWithPath: args[idx + 1])
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    vm.setInput(url)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        vm.start()
                    }
                }
            }
        }
        .onOpenURL { url in
            vm.setInput(url)
        }
    }

    private var settingsCard: some View {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top, spacing: 18) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("AI 超分模型").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                            Picker("", selection: $vm.selectedModel) {
                                ForEach(SRModelOption.all) { m in
                                    Text("\(m.title)  [\(m.badge)]").tag(m)
                                }
                            }
                            .labelsHidden()
                            .disabled(vm.isRunning)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text(vm.selectedModel.detail)
                                .font(.caption2).foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        VStack(alignment: .leading, spacing: 5) {
                            Text("试跑范围").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                            Picker("", selection: $vm.selectedDuration) {
                                ForEach(DurationOption.all) { d in
                                    Text(d.title).tag(d)
                                }
                            }
                            .labelsHidden()
                            .disabled(vm.isRunning)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text("测试效果建议先跑 3~5 秒，确认满意再跑完整视频")
                                .font(.caption2).foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    HStack(spacing: 12) {
                        if vm.isRunning {
                            Button(role: .destructive) { vm.cancel() } label: {
                                Label("停止任务", systemImage: "stop.circle.fill")
                            }
                            .controlSize(.large)
                            .keyboardShortcut(.escape, modifiers: [])
                        } else {
                            Button { vm.start() } label: {
                                Label(vm.desktopOutputURL == nil ? "开始 AI 超分" : "再次超分", systemImage: "wand.and.stars")
                                    .frame(minWidth: 130)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(vm.inputURL == nil)
                            .keyboardShortcut(.return, modifiers: [.command])
                        }
                        Text("输出位置：桌面（自动命名：<原名>_AI超分_倍数.mp4）")
                            .font(.caption).foregroundColor(.secondary)
                        Spacer()
                    }
                }
                .padding(14)
                .background(Color(NSColor.windowBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.15)))
    }

    private var progressCard: some View {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        Label(vm.stage, systemImage: "cpu")
                            .font(.headline)
                        Spacer()
                        Text("\(Int(vm.progress))%")
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(.accentColor)
                    }
                    ProgressView(value: vm.progress, total: 100)
                        .progressViewStyle(.linear)
                        .tint(.accentColor)

                    HStack(spacing: 0) {
                        statCell("已处理帧", value: vm.frameTotal > 0 ? "\(vm.frameCurrent) / \(vm.frameTotal)" : "\(vm.frameCurrent)")
                        Divider().frame(height: 28)
                        statCell("推理速度", value: String(format: "%.1f 帧/秒", vm.fps))
                        Divider().frame(height: 28)
                        statCell("预计剩余", value: vm.eta > 0 ? String(format: "%.0f 秒", vm.eta) : "—")
                        Divider().frame(height: 28)
                        statCell("已用时间", value: String(format: "%.1f 秒", vm.elapsed))
                        Divider().frame(height: 28)
                        statCell("输出分辨率", value: vm.outRes)
                    }

                    if let out = vm.desktopOutputURL, !vm.isRunning {
                        HStack {
                            Image(systemName: "checkmark.seal.fill").foregroundColor(.green)
                            Text(out.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("在访达中显示") { vm.revealInFinder() }
                                .buttonStyle(.bordered).controlSize(.small)
                            Button("播放视频") { vm.playOutput() }
                                .buttonStyle(.borderedProminent).controlSize(.small)
                        }
                        .padding(10)
                        .background(Color.green.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }

                    if !vm.statusBanner.isEmpty {
                        Text(vm.statusBanner)
                            .font(.caption.weight(.medium))
                            .foregroundColor(vm.bannerIsError ? .red : .primary)
                            .textSelection(.enabled)
                    }

                    // 实时预览区
                    HStack {
                        Text("AI 实时画面监控")
                            .font(.subheadline.weight(.semibold))
                        if vm.previewFrame > 0 {
                            Text("当前展示第 \(vm.previewFrame) 帧 AI 输出")
                                .font(.caption).foregroundColor(.secondary)
                        }
                        Spacer()
                        Picker("", selection: $vm.previewMode) {
                            Text("整帧画面对比").tag(0)
                            Text("1:1 像素细节对比").tag(1)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 270)
                    }

                    if vm.previewMode == 0 {
                        HStack(spacing: 14) {
                            PreviewImageCard(title: "原始画面（AI 处理前）", subtitle: "输入帧", image: vm.origImage, accent: .orange, isActive: vm.isRunning)
                            PreviewImageCard(title: "AI 超分后（实时输出）", subtitle: vm.outRes, image: vm.srImage, accent: .green, isActive: vm.isRunning)
                        }
                    } else {
                        HStack(spacing: 14) {
                            PreviewImageCard(title: "局部细节 · 原图普通放大", subtitle: "最近邻放大看像素", image: vm.cropOrigImage, nearest: true, accent: .orange, isActive: vm.isRunning)
                            PreviewImageCard(title: "局部细节 · AI 超分重建", subtitle: "1:1 原生超分像素", image: vm.cropSrImage, accent: .green, isActive: vm.isRunning)
                        }
                    }
                }
                .padding(14)
                .background(Color(NSColor.windowBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.15)))
    }

    private func statCell(_ title: String, value: String) -> some View {
        VStack(spacing: 3) {
            Text(value).font(.system(size: 14, weight: .semibold, design: .rounded)).monospacedDigit()
            Text(title).font(.caption2).foregroundColor(.secondary)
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

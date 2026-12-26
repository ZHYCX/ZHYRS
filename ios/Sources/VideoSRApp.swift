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
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dst = URL.temporaryDirectory.appendingPathComponent("picked_\(UUID().uuidString).\(ext)")
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.copyItem(at: received.file, to: dst)
            return PickedMovie(url: dst)
        }
    }
}

// MARK: - ViewModel

@MainActor
final class VideoSRViewModel: ObservableObject {
    @Published var inputURL: URL?
    @Published var inputSummary: String = ""
    @Published var selectedModel: SRModelSpec = SRModelSpec.all[0]
    @Published var durationMode: Int = 0            // 0: 3秒 1: 5秒 2: 10秒 3: 完整
    @Published var overrideMaxDuration: Double? = nil

    @Published var isRunning = false
    @Published var percent: Double = 0
    @Published var stage: String = "等待添加素材"
    @Published var statsLine: String = "已处理 0 帧"
    @Published var metaLine: String = ""
    @Published var logs: [String] = []

    @Published var origImage: UIImage?
    @Published var srImage: UIImage?
    @Published var cropOrigImage: UIImage?
    @Published var cropSrImage: UIImage?
    @Published var previewMode: Int = 0

    @Published var outputURL: URL?
    @Published var errorMessage: String?
    @Published var savedToPhotos = false

    private var engine: VideoEngine?

    let durationLabels = ["前 3 秒", "前 5 秒", "前 10 秒", "完整视频"]
    let durationValues: [Double] = [3, 5, 10, 0]

    func appendLog(_ msg: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        logs.append("[\(f.string(from: Date()))] \(msg)")
        if logs.count > 300 { logs.removeFirst(logs.count - 300) }
    }

    func setInput(_ url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        inputURL = url
        outputURL = nil
        errorMessage = nil
        origImage = nil; srImage = nil; cropOrigImage = nil; cropSrImage = nil
        percent = 0
        stage = "已选择素材，点击开始 AI 超分"
        savedToPhotos = false

        let asset = AVURLAsset(url: url)
        Task {
            var summary = url.lastPathComponent
            if let track = try? await asset.loadTracks(withMediaType: .video).first {
                let size = (try? await track.load(.naturalSize)) ?? .zero
                let dur = (try? await asset.load(.duration).seconds) ?? 0
                let fps = (try? await track.load(.nominalFrameRate)) ?? 0
                let f = ByteCountFormatter.string(fromByteCount: Int64((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0), countStyle: .file)
                summary = "\(url.lastPathComponent)\n\(Int(size.width))×\(Int(size.height)) · \(String(format: "%.1f", dur)) 秒 · \(String(format: "%.0f", fps)) fps · \(f)"
            }
            self.inputSummary = summary
            self.metaLine = "模型：\(self.selectedModel.title)（\(self.selectedModel.weightMB)）"
        }
        appendLog("已添加素材：\(url.lastPathComponent)")
    }

    func start() {
        guard !isRunning else { return }
        guard let input = inputURL else {
            errorMessage = "请先添加一个视频文件"
            return
        }
        let spec = selectedModel
        let maxDur: Double = overrideMaxDuration ?? durationValues[min(durationMode, durationValues.count - 1)]

        isRunning = true
        percent = 0
        outputURL = nil
        errorMessage = nil
        savedToPhotos = false
        origImage = nil; srImage = nil; cropOrigImage = nil; cropSrImage = nil
        stage = "准备中…"
        statsLine = "正在启动…"
        logs.removeAll()

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let outDir = docs.appendingPathComponent("VideoSR", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let base = input.deletingPathExtension().lastPathComponent
        let outURL = outDir.appendingPathComponent("\(base)_AI超分_\(spec.scale)x.mp4")

        appendLog("VideoSR iOS 启动：本地 CoreML 神经网络引擎 + AVFoundation 硬件编解码")
        appendLog("输入：\(input.lastPathComponent) · 模型：\(spec.title)（\(spec.weightMB)）")

        let engine = VideoEngine()
        self.engine = engine

        Task.detached(priority: .userInitiated) {
            do {
                try await engine.run(
                    input: input,
                    output: outURL,
                    spec: spec,
                    maxDuration: maxDur,
                    onMeta: { meta in
                        DispatchQueue.main.async {
                            self.metaLine = "\(meta.width)×\(meta.height) → \(meta.outWidth)×\(meta.outHeight) · \(String(format: "%.1f", meta.fps)) fps · 共 \(meta.totalFrames) 帧 · 每帧 \(meta.tilesPerFrame) 瓦片"
                        }
                    },
                    onStage: { st in
                        DispatchQueue.main.async { self.stage = st }
                    },
                    onLog: { line in
                        DispatchQueue.main.async { self.appendLog(line) }
                    },
                    onProgress: { p in
                        DispatchQueue.main.async {
                            self.percent = p.percent
                            self.statsLine = String(format: "已处理 %d/%d 帧 · %.1f 帧/秒 · 本帧 %.0f ms · 预计剩余 %.0f 秒", p.frame, p.total, p.fps, p.frameMs, p.eta)
                        }
                    },
                    onPreview: { pv in
                        DispatchQueue.main.async {
                            self.origImage = pv.origFull
                            self.srImage = pv.srFull
                            self.cropOrigImage = pv.cropOrig
                            self.cropSrImage = pv.cropSr
                        }
                    }
                )
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.percent = 100
                    self.stage = "完成 · 已保存到 App 文档目录"
                    self.outputURL = outURL
                    self.appendLog("全部完成，成品已生成")
                }
            } catch {
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.stage = "已停止"
                    if let e = error as? VideoSRError, case .cancelled = e {
                        self.appendLog("任务已被手动停止")
                    } else {
                        self.errorMessage = error.localizedDescription
                        self.appendLog("处理出错：\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    func stop() {
        engine?.cancel()
        appendLog("正在停止任务…")
    }

    func saveToPhotos() {
        guard let url = outputURL else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self.errorMessage = "没有相册写入权限，请在系统设置中允许访问照片"
                }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } completionHandler: { ok, err in
                DispatchQueue.main.async {
                    if ok {
                        self.savedToPhotos = true
                        self.appendLog("已保存到系统相册")
                    } else {
                        self.errorMessage = err?.localizedDescription ?? "保存到相册失败"
                    }
                }
            }
        }
    }
}

// MARK: - 界面

struct ContentView: View {
    @StateObject private var vm = VideoSRViewModel()
    @State private var showFileImporter = false
    @State private var photoItem: PhotosPickerItem?
    @State private var autoTested = false

    private let accent = Color(red: 0.20, green: 0.50, blue: 1.0)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    inputCard
                    modelCard
                    durationCard
                    actionRow
                    progressCard
                    previewCard
                    logCard
                    if let out = vm.outputURL { resultCard(out) }
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("VideoSR · AI 视频超分")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Text("本地推理").font(.caption).foregroundColor(.secondary)
                }
            }
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                vm.setInput(url)
            }
        }
        .onChange(of: photoItem) { _, newItem in
            guard let newItem = newItem else { return }
            Task {
                if let movie = try? await newItem.loadTransferable(type: PickedMovie.self) {
                    await MainActor.run { vm.setInput(movie.url) }
                }
            }
        }
        .alert("提示", isPresented: Binding(get: { vm.errorMessage != nil }, set: { if !$0 { vm.errorMessage = nil } })) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(vm.errorMessage ?? "")
        }
        .onAppear {
            vm.appendLog("VideoSR iOS 已启动 · CoreML 神经网络引擎 · 模型均小于 500 MB · 全程离线")
            runAutoTestIfNeeded()
        }
    }

    // MARK: 卡片

    private var inputCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "film.stack").foregroundColor(accent)
                Text("1. 添加素材").font(.headline)
                Spacer()
            }
            if vm.inputURL != nil {
                Text(vm.inputSummary)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 10) {
                PhotosPicker(selection: $photoItem, matching: .videos) {
                    Label("从相册选择", systemImage: "photo.on.rectangle")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(accent.opacity(0.12))
                        .foregroundColor(accent)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                Button {
                    showFileImporter = true
                } label: {
                    Label("从文件选择", systemImage: "folder")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color(.secondarySystemBackground))
                        .foregroundColor(.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
        }
        .padding(14)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private var modelCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "cpu").foregroundColor(accent)
                Text("2. 选择模型（500 MB 内 · 本地运行）").font(.headline)
                Spacer()
            }
            ForEach(SRModelSpec.all) { spec in
                Button {
                    vm.selectedModel = spec
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: vm.selectedModel == spec ? "largecircle.fill.circle" : "circle")
                            .foregroundColor(vm.selectedModel == spec ? accent : .secondary)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(spec.title).font(.subheadline.bold()).foregroundColor(.primary)
                                Text(spec.badge)
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(accent.opacity(0.12))
                                    .foregroundColor(accent)
                                    .clipShape(Capsule())
                                Spacer()
                                Text(spec.weightMB).font(.caption2).foregroundColor(.secondary)
                            }
                            Text(spec.detail)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(10)
                    .background(vm.selectedModel == spec ? accent.opacity(0.07) : Color(.secondarySystemBackground))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(vm.selectedModel == spec ? accent.opacity(0.5) : Color.clear, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private var durationCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "timer").foregroundColor(accent)
                Text("3. 试跑时长").font(.headline)
                Spacer()
            }
            Picker("试跑时长", selection: $vm.durationMode) {
                ForEach(0..<vm.durationLabels.count, id: \.self) { i in
                    Text(vm.durationLabels[i]).tag(i)
                }
            }
            .pickerStyle(.segmented)
            Text(vm.durationMode == 3 ? "处理完整视频：耗时取决于视频长度和分辨率" : "先试跑前面一小段快速看效果，满意后切到「完整视频」")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(14)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private var actionRow: some View {
        HStack(spacing: 12) {
            Button {
                vm.start()
            } label: {
                Label(vm.isRunning ? "AI 超分中…" : "开始 AI 超分", systemImage: "sparkles")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(vm.isRunning || vm.inputURL == nil ? Color.gray.opacity(0.35) : accent)
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .disabled(vm.isRunning || vm.inputURL == nil)

            if vm.isRunning {
                Button {
                    vm.stop()
                } label: {
                    Label("停止", systemImage: "stop.fill")
                        .font(.headline)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                        .background(Color.red.opacity(0.12))
                        .foregroundColor(.red)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }
            }
        }
    }

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "chart.bar.fill").foregroundColor(accent)
                Text("实时进度").font(.headline)
                Spacer()
                Text(String(format: "%.1f%%", vm.percent))
                    .font(.subheadline.monospacedDigit().bold())
                    .foregroundColor(accent)
            }
            ProgressView(value: vm.percent, total: 100)
                .tint(accent)
            Text(vm.stage).font(.footnote).foregroundColor(.primary)
            Text(vm.statsLine).font(.caption).foregroundColor(.secondary)
            if !vm.metaLine.isEmpty {
                Text(vm.metaLine).font(.caption2).foregroundColor(.secondary)
            }
        }
        .padding(14)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "eye").foregroundColor(accent)
                Text("实时查看 AI 在做什么").font(.headline)
                Spacer()
            }
            Picker("预览模式", selection: $vm.previewMode) {
                Text("整帧对比").tag(0)
                Text("1:1 细节").tag(1)
            }
            .pickerStyle(.segmented)

            if vm.previewMode == 0 {
                HStack(spacing: 10) {
                    ImageCard(title: "原始画面", subtitle: "AI 处理前", image: vm.origImage, accent: .orange)
                    ImageCard(title: "AI 超分后", subtitle: "实时输出", image: vm.srImage, accent: .green)
                }
            } else {
                HStack(spacing: 10) {
                    ImageCard(title: "原图普通放大", subtitle: "最近邻像素", image: vm.cropOrigImage, accent: .orange)
                    ImageCard(title: "AI 超分重建", subtitle: "1:1 细节", image: vm.cropSrImage, accent: .green)
                }
            }
        }
        .padding(14)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private var logCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "terminal").foregroundColor(accent)
                Text("AI 实时日志").font(.headline)
                Spacer()
                Text("\(vm.logs.count) 条").font(.caption2).foregroundColor(.secondary)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(vm.logs.enumerated()), id: \.offset) { idx, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(idx)
                        }
                    }
                }
                .frame(height: 150)
                .onChange(of: vm.logs.count) { _, newCount in
                    if newCount > 0 {
                        withAnimation { proxy.scrollTo(newCount - 1, anchor: .bottom) }
                    }
                }
            }
        }
        .padding(14)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func resultCard(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "checkmark.seal.fill").foregroundColor(.green)
                Text("完成 · 已保存").font(.headline)
                Spacer()
            }
            Text(url.lastPathComponent)
                .font(.footnote)
                .foregroundColor(.secondary)
                .lineLimit(2)
            HStack(spacing: 10) {
                Button {
                    vm.saveToPhotos()
                } label: {
                    Label(vm.savedToPhotos ? "已存入相册" : "保存到相册", systemImage: "square.and.arrow.down")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color.green.opacity(0.14))
                        .foregroundColor(.green)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .disabled(vm.savedToPhotos)

                ShareLink(item: url) {
                    Label("分享/导出", systemImage: "square.and.arrow.up")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(accent.opacity(0.12))
                        .foregroundColor(accent)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
        }
        .padding(14)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: 自动化测试入口（-autotest <path> [-model id] [-maxdur sec]）

    private func runAutoTestIfNeeded() {
        guard !autoTested else { return }
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-autotest"), i + 1 < args.count else { return }
        autoTested = true
        let url = URL(fileURLWithPath: args[i + 1])
        if let mi = args.firstIndex(of: "-model"), mi + 1 < args.count,
           let spec = SRModelSpec.all.first(where: { $0.id == args[mi + 1] }) {
            vm.selectedModel = spec
        }
        if let di = args.firstIndex(of: "-maxdur"), di + 1 < args.count, let d = Double(args[di + 1]) {
            vm.overrideMaxDuration = d
        }
        vm.setInput(url)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            vm.start()
        }
    }
}

struct ImageCard: View {
    let title: String
    let subtitle: String
    let image: UIImage?
    let accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(title).font(.caption2.bold()).foregroundColor(accent).lineLimit(1)
                Spacer(minLength: 2)
                Text(subtitle).font(.caption2).foregroundColor(.secondary).lineLimit(1)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemBackground))
                if let img = image {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    VStack(spacing: 4) {
                        Image(systemName: "sparkles").foregroundColor(.secondary)
                        Text("等待 AI 输出首帧…").font(.caption2).foregroundColor(.secondary)
                    }
                }
            }
            .frame(height: 130)
        }
        .padding(8)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(accent.opacity(0.25)))
    }
}

@main
struct VideoSRiOSApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

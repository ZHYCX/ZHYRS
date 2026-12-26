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
    @Published var selectedModel: SRModelSpec = SRModelSpec.all[0]
    @Published var durationIndex: Int = 0                         // 0:3秒 1:5秒 2:10秒 3:完整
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

    private var engine: VideoEngine?
    let durationTitles = ["前 3 秒", "前 5 秒", "前 10 秒", "完整"]
    let durationValues: [Double] = [3, 5, 10, 0]

    var estOutputText: String {
        let se = overrideTargetShortEdge ?? selectedRes.shortEdge
        if se == 0 { return "模型原生输出（\(srcW * selectedModel.scale) × \(srcH * selectedModel.scale)）" }
        let f = Double(se) / Double(max(1, min(srcW, srcH)))
        let w = Int((Double(srcW) * f).rounded()) & ~1
        let h = Int((Double(srcH) * f).rounded()) & ~1
        return "预计输出 \(w) × \(h)（按原比例）"
    }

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
        inputTitle = url.lastPathComponent
        inputDetail = "正在读取视频信息…"
        outputURL = nil
        errorMessage = nil
        savedToPhotos = false
        origImage = nil; srImage = nil; cropOrigImage = nil; cropSrImage = nil
        percent = 0
        stage = "已选择视频"
        statsLine = "准备好后可以开始超分"
        outSizeLine = ""

        let asset = AVURLAsset(url: url)
        Task {
            var detail = "可直接开始超分"
            if let track = try? await asset.loadTracks(withMediaType: .video).first {
                let size = (try? await track.load(.naturalSize)) ?? .zero
                let trans = (try? await track.load(.preferredTransform)) ?? .identity
                var w = abs(Int(size.width)), h = abs(Int(size.height))
                if abs(trans.a) < 0.5 { swap(&w, &h) }
                self.srcW = max(1, w)
                self.srcH = max(1, h)
                let dur = (try? await asset.load(.duration).seconds) ?? 0
                detail = "\(self.srcW)×\(self.srcH) · \(String(format: "%.1f 秒", dur))"
            }
            self.inputDetail = detail
        }
        appendLog("已添加素材：\(url.lastPathComponent)")
    }

    func start() {
        guard !isRunning else { return }
        guard let input = inputURL else {
            errorMessage = "请先选择视频"
            return
        }
        let spec = selectedModel
        let maxDur: Double = overrideMaxDuration ?? durationValues[min(durationIndex, 3)]
        let targetSE: Int = overrideTargetShortEdge ?? selectedRes.shortEdge

        isRunning = true
        percent = 0
        outputURL = nil
        errorMessage = nil
        savedToPhotos = false
        origImage = nil; srImage = nil; cropOrigImage = nil; cropSrImage = nil
        stage = "准备中…"
        statsLine = "正在启动…"
        outSizeLine = ""
        logs.removeAll()

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let outDir = docs.appendingPathComponent("VideoSR", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let base = input.deletingPathExtension().lastPathComponent
        let tag = targetSE == 0 ? "原生\(spec.scale)x" : "\(targetSE)P"
        let outURL = outDir.appendingPathComponent("\(base)_AI超分_\(tag).mp4")

        appendLog("目标输出分辨率：\(targetSE == 0 ? "模型原生" : "\(targetSE)P")，模型：\(spec.title)")

        let engine = VideoEngine()
        self.engine = engine

        Task.detached(priority: .userInitiated) {
            do {
                try await engine.run(
                    input: input,
                    output: outURL,
                    spec: spec,
                    maxDuration: maxDur,
                    targetShortEdge: targetSE,
                    onMeta: { meta in
                        DispatchQueue.main.async {
                            self.outSizeLine = "目标输出 \(meta.outWidth)×\(meta.outHeight) · 共约 \(meta.totalFrames) 帧 · 每帧 \(meta.tilesPerFrame) 瓦片"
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
                            self.statsLine = String(format: "已处理 %d/%d 帧 · %.1f 帧/秒 · 预计剩余 %.0f 秒", p.frame, p.total, p.fps, p.eta)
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
                    self.stage = "完成"
                    self.outputURL = outURL
                    self.appendLog("全部完成，成品已生成")
                }
            } catch {
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.stage = "已停止"
                    if let e = error as? VideoSRError, case .cancelled = e {
                        self.appendLog("任务已停止")
                    } else {
                        self.errorMessage = error.localizedDescription
                        self.appendLog("处理出错：\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    func stop() { engine?.cancel() }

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

// MARK: - 黑白简洁界面（颜色用语义色，自动跟随系统深浅色模式）

private struct BWPrimaryStyle: ButtonStyle {
    var disabled: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundColor(Color(.systemBackground))
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.primary.opacity(disabled ? 0.35 : 1)))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

struct ContentView: View {
    @StateObject private var vm = VideoSRViewModel()
    @State private var showFileImporter = false
    @State private var photoItem: PhotosPickerItem?
    @State private var autoTested = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    // 头部
                    VStack(alignment: .leading, spacing: 4) {
                        Text("VideoSR").font(.system(size: 30, weight: .bold))
                        Text("本地 AI 超分 · 不上传任何数据").font(.subheadline).foregroundColor(.secondary)
                    }

                    // 选择视频
                    VStack(alignment: .leading, spacing: 10) {
                        Text("选择视频").font(.headline)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(vm.inputURL == nil ? "点击选择视频" : vm.inputTitle).font(.headline)
                            Text(vm.inputURL == nil ? "支持相册与文件导入，也可直接分享视频" : vm.inputDetail)
                                .font(.footnote).foregroundColor(.secondary)
                            HStack(spacing: 12) {
                                PhotosPicker(selection: $photoItem, matching: .videos) {
                                    Text(vm.inputURL == nil ? "从相册选择" : "更换")
                                        .font(.footnote.weight(.medium))
                                        .padding(.horizontal, 12).padding(.vertical, 6)
                                        .background(Capsule().stroke(Color.secondary.opacity(0.4)))
                                }
                                .buttonStyle(.plain)
                                Button("从文件选择") { showFileImporter = true }
                                    .font(.footnote.weight(.medium))
                                    .padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(Capsule().stroke(Color.secondary.opacity(0.4)))
                                    .foregroundColor(.primary)
                            }
                            .padding(.top, 4)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
                    }

                    // 输出分辨率
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("输出分辨率").font(.headline)
                            Spacer()
                            Text(vm.estOutputText).font(.caption).foregroundColor(.secondary)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(ResPreset.all) { opt in
                                    Button {
                                        if !vm.isRunning { vm.selectedRes = opt; vm.overrideTargetShortEdge = nil }
                                    } label: {
                                        Text(opt.title)
                                            .font(.subheadline.weight(.medium))
                                            .padding(.horizontal, 14).padding(.vertical, 9)
                                            .foregroundColor(vm.selectedRes == opt && vm.overrideTargetShortEdge == nil ? Color(.systemBackground) : .primary)
                                            .background(Capsule().fill(vm.selectedRes == opt && vm.overrideTargetShortEdge == nil ? Color.primary : Color(.secondarySystemBackground)))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    // AI 模型
                    VStack(alignment: .leading, spacing: 10) {
                        Text("AI 模型").font(.headline)
                        ForEach(SRModelSpec.all) { spec in
                            Button {
                                if !vm.isRunning { vm.selectedModel = spec }
                            } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: vm.selectedModel == spec ? "checkmark.circle.fill" : "circle")
                                        .foregroundColor(vm.selectedModel == spec ? .primary : .secondary)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(spec.title).font(.subheadline.weight(.semibold)).foregroundColor(.primary)
                                        Text(spec.detail).font(.caption).foregroundColor(.secondary)
                                    }
                                    Spacer()
                                }
                                .padding(12)
                                .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(vm.selectedModel == spec ? Color.primary : Color.clear, lineWidth: 1.2))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    // 处理范围
                    VStack(alignment: .leading, spacing: 10) {
                        Text("处理范围").font(.headline)
                        Picker("", selection: $vm.durationIndex) {
                            ForEach(0..<4, id: \.self) { i in Text(vm.durationTitles[i]).tag(i) }
                        }
                        .pickerStyle(.segmented)
                        .tint(.primary)
                    }

                    // 开始按钮
                    Button(vm.isRunning ? "超分中…" : "开始超分") { vm.start() }
                        .buttonStyle(BWPrimaryStyle(disabled: vm.isRunning || vm.inputURL == nil))
                        .disabled(vm.isRunning || vm.inputURL == nil)

                    if vm.isRunning {
                        Button("停止任务") { vm.stop() }
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .background(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.4)))
                    }

                    // 进度与画面
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(vm.stage).font(.subheadline.weight(.semibold)).lineLimit(1)
                            Spacer()
                            Text(String(format: "%.0f%%", vm.percent)).font(.title3.bold()).monospacedDigit()
                        }
                        ProgressView(value: vm.percent, total: 100).tint(.primary)
                        Text(vm.statsLine).font(.caption).foregroundColor(.secondary)
                        if !vm.outSizeLine.isEmpty { Text(vm.outSizeLine).font(.caption2).foregroundColor(.secondary) }

                        HStack(spacing: 20) {
                            Button("整帧对比") { vm.previewMode = 0 }
                                .font(.subheadline.weight(vm.previewMode == 0 ? .bold : .regular))
                                .foregroundColor(vm.previewMode == 0 ? .primary : .secondary)
                            Button("1:1 细节") { vm.previewMode = 1 }
                                .font(.subheadline.weight(vm.previewMode == 1 ? .bold : .regular))
                                .foregroundColor(vm.previewMode == 1 ? .primary : .secondary)
                            Spacer()
                        }
                        .padding(.top, 6)
                        .buttonStyle(.plain)

                        HStack(spacing: 10) {
                            previewBox(vm.previewMode == 0 ? "原图" : "原图放大", vm.previewMode == 0 ? vm.origImage : vm.cropOrigImage)
                            previewBox(vm.previewMode == 0 ? "超分后" : "AI 细节", vm.previewMode == 0 ? vm.srImage : vm.cropSrImage)
                        }

                        if let out = vm.outputURL {
                            Text("成品：\(out.lastPathComponent)").font(.caption).foregroundColor(.secondary)
                            HStack(spacing: 12) {
                                Button(vm.savedToPhotos ? "已存入相册" : "保存到相册") { vm.saveToPhotos() }
                                    .font(.subheadline.weight(.medium)).disabled(vm.savedToPhotos)
                                    .padding(.horizontal, 14).padding(.vertical, 8)
                                    .background(RoundedRectangle(cornerRadius: 10).fill(Color(.tertiarySystemBackground)))
                                    .foregroundColor(.primary)
                                ShareLink(item: out) {
                                    Text("分享 / 导出").font(.subheadline.weight(.medium))
                                        .padding(.horizontal, 14).padding(.vertical, 8)
                                        .background(RoundedRectangle(cornerRadius: 10).fill(Color(.tertiarySystemBackground)))
                                        .foregroundColor(.primary)
                                }
                            }
                        }
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemBackground)))

                    // 可折叠日志
                    VStack(alignment: .leading, spacing: 8) {
                        Button {
                            withAnimation { vm.showLogs.toggle() }
                        } label: {
                            HStack {
                                Text("运行日志").font(.headline).foregroundColor(.primary)
                                Spacer()
                                Text(vm.showLogs ? "收起" : "展开").font(.caption).foregroundColor(.secondary)
                            }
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
                                    }.padding(8)
                                }
                                .frame(height: 150)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemBackground)))
                                .onChange(of: vm.logs.count) { _, n in
                                    if n > 0 { proxy.scrollTo(n - 1, anchor: .bottom) }
                                }
                            }
                        }
                    }
                }
                .padding(20)
            }
            .background(Color(.systemBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("VideoSR").font(.headline)
                }
            }
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first { vm.setInput(url) }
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
            vm.appendLog("VideoSR iOS 已启动 · 黑白界面自动跟随系统深浅色")
            runAutoTestIfNeeded()
        }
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
            .frame(height: 120)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .frame(maxWidth: .infinity)
    }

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
        if let ri = args.firstIndex(of: "-resShort"), ri + 1 < args.count, let r = Int(args[ri + 1]) {
            vm.overrideTargetShortEdge = r
        }
        vm.setInput(url)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { vm.start() }
    }
}

@main
struct VideoSRiOSApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

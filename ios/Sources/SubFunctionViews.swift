import SwiftUI
import PhotosUI
import Photos
import AVFoundation
import UniformTypeIdentifiers

// MARK: - 相册图片导入（严格图片类型）

struct PickedPhoto: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { img in
            SentTransferredFile(img.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "png" : received.file.pathExtension.lowercased()
            guard ImageUpscaler.imageExtensions.contains(ext) else { throw ImageUpscaleError.notImage }
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("ImageInput", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dst = dir.appendingPathComponent("picked_\(UUID().uuidString.prefix(8)).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: dst)
            return PickedPhoto(url: dst)
        }
    }
}

// MARK: - 图片大图预览 Sheet（可捏合缩放）

struct MaterialZoomSheet: View {
    let image: UIImage?
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1.0
    @State private var baseScale: CGFloat = 1.0

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image = image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .gesture(MagnificationGesture()
                            .onChanged { v in scale = min(8, max(1, baseScale * v)) }
                            .onEnded { _ in baseScale = scale; if scale <= 1.01 { scale = 1; baseScale = 1 } })
                        .onTapGesture(count: 2) {
                            withAnimation { scale = scale > 1.05 ? 1 : 2.5; baseScale = scale }
                        }
                } else {
                    Text("暂无预览图").foregroundColor(.gray)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }.tint(.white)
                }
            }
            .toolbarBackground(Color.black, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
    }
}

// MARK: - 底部四菜单主框架

struct MainTabView: View {
    @StateObject private var sharedVM = VideoSRViewModel()
    @State private var selectedTab: Int = {
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: "-tab"), i + 1 < a.count, let v = Int(a[i + 1]) { return v }
        return 0
    }()
    @AppStorage("vsr_appearance_mode") private var appearanceMode: Int = 0
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false

    private var scheme: ColorScheme? { appearanceMode == 1 ? .light : (appearanceMode == 2 ? .dark : nil) }

    var body: some View {
        TabView(selection: $selectedTab) {
            ContentView(vm: sharedVM)
                .tabItem { Label("超分辨率", systemImage: "sparkles") }
                .tag(0)
            InterpolationTabView(sharedVM: sharedVM, selectedTab: $selectedTab)
                .tabItem { Label("补帧", systemImage: "play.rectangle.badge.plus") }
                .tag(1)
            ImageUpscaleTabView(sharedVM: sharedVM)
                .tabItem { Label("图片放大", systemImage: "photo.badge.plus") }
                .tag(2)
            SettingsTabView(sharedVM: sharedVM, selectedTab: $selectedTab)
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(3)
        }
        .tint(.primary)
        .preferredColorScheme(scheme)
        .environment(\.vsrGlassLite, lowPowerUI)
        .onAppear {
            let args = ProcessInfo.processInfo.arguments
            guard args.contains("-selfTestNew") else { return }
            Task.detached(priority: .userInitiated) {
                var result: [String: String] = [:]
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                try? FileManager.default.createDirectory(at: docs.appendingPathComponent("VideoSR"), withIntermediateDirectories: true)
                // 1) 验证图片放大拒绝视频
                if let vi = args.firstIndex(of: "-selfTestVideo"), vi + 1 < args.count {
                    let vURL = URL(fileURLWithPath: args[vi + 1])
                    do {
                        _ = try ImageUpscaler.loadImage(from: vURL)
                        result["videoRejectedByImage"] = "NO"
                    } catch {
                        result["videoRejectedByImage"] = "YES"
                        result["rejectMsg"] = error.localizedDescription
                    }
                    // 2) 跑 2× 补帧（限 0.5 秒）
                    let interpOut = docs.appendingPathComponent("VideoSR/selftest_interp_2x.mp4")
                    do {
                        let eng = FrameInterpolator()
                        try await eng.run(input: vURL, output: interpOut, factor: 2, maxDuration: 0.5,
                            onMeta: { m in result["targetFPS"] = String(format: "%.1f", m.targetFPS) },
                            onStage: { _ in }, onLog: { _ in },
                            onProgress: { _, _, _, _ in }, onPreview: { _ in })
                        result["interpCreated"] = FileManager.default.fileExists(atPath: interpOut.path) ? "YES" : "NO"
                    } catch {
                        result["interpCreated"] = "ERR: \(error.localizedDescription)"
                    }
                }
                // 3) 跑图片无损放大
                if let ii = args.firstIndex(of: "-selfTestImage"), ii + 1 < args.count {
                    let iURL = URL(fileURLWithPath: args[ii + 1])
                    do {
                        let spec = SRModelSpec.all[0]
                        let r = try await ImageUpscaler().upscale(imageURL: iURL, spec: spec, mult: 2.0, forceCPU: true)
                        result["pngCreated"] = FileManager.default.fileExists(atPath: r.outputURL.path) ? "YES" : "NO"
                        result["pngSize"] = "\(r.outW)x\(r.outH)"
                    } catch {
                        result["pngCreated"] = "ERR: \(error.localizedDescription)"
                    }
                }
                let outData = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted])
                try? outData?.write(to: docs.appendingPathComponent("selftest_result.json"))
            }
        }
    }
}

// MARK: - 补帧标签页（1–4 倍补帧，素材预览）

struct InterpolationTabView: View {
    @Environment(\.colorScheme) private var cs
    private var selFg: Color { cs == .dark ? Color.black : Color.white }
    private var selBg: Color { cs == .dark ? Color.white : Color.black }
    @ObservedObject var sharedVM: VideoSRViewModel
    @Binding var selectedTab: Int

    @State private var inputURL: URL?
    @State private var inputName = ""
    @State private var infoText = "支持 mp4 / mov，仅处理视频"
    @State private var sourceFPS: Double = 30
    @State private var thumb: UIImage?
    @State private var factor: Int = 2
    @State private var durIndex: Int = 1
    @State private var isRunning = false
    @State private var percent: Double = 0
    @State private var stage = "等待选择视频"
    @State private var statsLine = "支持 1×–4× 帧率补帧"
    @State private var preview: UIImage?
    @State private var outputURL: URL?
    @State private var saved = false
    @State private var errorMsg: String?
    @State private var showImporter = false
    @State private var photoItem: PhotosPickerItem?
    @State private var showFullPreview = false
    @State private var showLog = false
    @State private var logs: [String] = []

    private let durLabels = ["前 3 秒", "前 5 秒", "前 10 秒", "完整"]
    private let durValues: [Double] = [3, 5, 10, 0]
    @State private var interp: FrameInterpolator?

    private var factorHint: String {
        if factor == 1 { return "1× 不插值，保持原帧率重新输出" }
        return "\(factor)× 补帧：每相邻两帧间智能生成 \(factor - 1) 个过渡帧"
    }

    private var targetFPSLabel: String {
        let t = factor == 1 ? sourceFPS : min(120, sourceFPS * Double(factor))
        return String(format: "%.1f fps", t)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("视频补帧").font(.system(size: 27, weight: .bold, design: .rounded))
                            Text("基于光流运动补偿插值，让画面更丝滑").font(.subheadline).foregroundColor(.secondary)
                        }

                        // 1. 素材选择与预览
                        VStack(alignment: .leading, spacing: 10) {
                            Label("素材预览", systemImage: "film").font(.headline)
                            Button { if !isRunning { showFullPreview = true } } label: {
                                ZStack {
                                    if let thumb = thumb {
                                        Image(uiImage: thumb).resizable().scaledToFit()
                                            .frame(maxWidth: .infinity).frame(height: 170)
                                            .background(Color.black)
                                            .clipShape(RoundedRectangle(cornerRadius: 16))
                                        VStack {
                                            Spacer()
                                            HStack {
                                                Spacer()
                                                Text("点击预览").font(.caption2).foregroundColor(.black)
                                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                                    .background(Capsule().fill(Color.white.opacity(0.85)))
                                            }.padding(8)
                                        }
                                    } else {
                                        RoundedRectangle(cornerRadius: 16).fill(Color.primary.opacity(0.06)).frame(height: 110)
                                        Text(inputName.isEmpty ? "选择视频后在此预览素材" : inputName).font(.caption).foregroundColor(.secondary)
                                    }
                                }
                            }.buttonStyle(.plain)
                            if inputURL != nil {
                                Text(inputName).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Text(infoText).font(.caption).foregroundColor(.secondary)
                            }
                            HStack(spacing: 10) {
                                PhotosPicker(selection: $photoItem, matching: .videos) {
                                    Label("相册选视频", systemImage: "photo.on.rectangle")
                                        .font(.footnote.weight(.medium)).frame(maxWidth: .infinity)
                                        .padding(.vertical, 9).contentShape(Capsule())
                                }
                                .buttonStyle(.plain).vsrInteractiveCapsule(tint: nil).disabled(isRunning)

                                Button { showImporter = true } label: {
                                    Label("文件选视频", systemImage: "folder")
                                        .font(.footnote.weight(.medium)).frame(maxWidth: .infinity)
                                        .padding(.vertical, 9).contentShape(Capsule())
                                }
                                .buttonStyle(.plain).vsrInteractiveCapsule(tint: nil).disabled(isRunning)
                            }
                            if let u = sharedVM.inputURL {
                                Button {
                                    adoptVideo(u, copyLocal: true)
                                } label: {
                                    Text("使用超分辨率页的素材").font(.caption).foregroundColor(.secondary)
                                }.disabled(isRunning)
                            }
                        }
                        .padding(14).vsrGlassCard(cornerRadius: 24)

                        // 2. 补帧倍率与范围
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label("补帧倍率", systemImage: "speedometer").font(.headline)
                                Spacer()
                                Text("目标 \(targetFPSLabel)").font(.caption).foregroundColor(.secondary)
                            }
                            HStack(spacing: 8) {
                                ForEach([1, 2, 3, 4], id: \.self) { f in
                                    Button {
                                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { factor = f }
                                    } label: {
                                        Text("\(f)×")
                                            .font(.subheadline.weight(.semibold))
                                            .frame(maxWidth: .infinity).padding(.vertical, 9)
                                            .foregroundColor(factor == f ? selFg : .primary)
                                            .background(Capsule().fill(factor == f ? selBg : Color.primary.opacity(0.06)))
                                    }.buttonStyle(.plain)
                                }
                            }
                            Text(factorHint).font(.caption2).foregroundColor(.secondary)

                            Label("处理范围", systemImage: "timer").font(.subheadline.weight(.semibold)).padding(.top, 2)
                            HStack(spacing: 6) {
                                ForEach(durLabels.indices, id: \.self) { i in
                                    Button {
                                        withAnimation { durIndex = i }
                                    } label: {
                                        Text(durLabels[i]).font(.caption)
                                            .frame(maxWidth: .infinity).padding(.vertical, 7)
                                            .foregroundColor(durIndex == i ? selFg : .primary)
                                            .background(Capsule().fill(durIndex == i ? selBg : Color.primary.opacity(0.06)))
                                    }.buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(14).vsrGlassCard(cornerRadius: 24)

                        // 3. 开始/停止按钮
                        HStack(spacing: 10) {
                            Button {
                                if isRunning {
                                    interp?.cancel()
                                } else {
                                    startInterp()
                                }
                            } label: {
                                Text(isRunning ? "停止补帧" : (outputURL != nil ? "重新补帧" : "开始补帧"))
                                    .font(.headline)
                                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                            }
                            .buttonStyle(.plain)
                            .foregroundColor((inputURL == nil || isRunning) ? .secondary : selFg)
                            .background(Capsule().fill((inputURL == nil || isRunning) ? Color.primary.opacity(0.08) : Color.primary))
                            .disabled(!isRunning && inputURL == nil)
                            .opacity(!isRunning && inputURL == nil ? 0.45 : 1)
                        }

                        // 4. 进度与实时预览
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text(stage).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Spacer()
                                Text("\(Int(percent.rounded()))%").font(.title3.weight(.bold)).monospacedDigit()
                            }
                            ProgressView(value: min(100, percent), total: 100).tint(.primary)
                            Text(statsLine).font(.caption).foregroundColor(.secondary)

                            if let preview = preview {
                                Image(uiImage: preview).resizable().scaledToFit()
                                    .frame(maxHeight: 220)
                                    .clipShape(RoundedRectangle(cornerRadius: 16))
                                    .onTapGesture { showFullPreview = true }
                            }

                            if outputURL != nil && !isRunning {
                                HStack(spacing: 10) {
                                    Button {
                                        saveToPhotos()
                                    } label: {
                                        Label(saved ? "已保存到相册" : "保存到相册", systemImage: saved ? "checkmark" : "square.and.arrow.down")
                                            .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 11)
                                    }
                                    .buttonStyle(.plain).vsrInteractiveCapsule(tint: nil)
                                    if let outputURL = outputURL {
                                        ShareLink(item: outputURL) {
                                            Label("分享", systemImage: "square.and.arrow.up")
                                                .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 11)
                                        }
                                        .buttonStyle(.plain).vsrInteractiveCapsule(tint: nil)
                                    }
                                }
                            }
                        }
                        .padding(14).vsrGlassCard(cornerRadius: 24)

                        Button { withAnimation { showLog.toggle() } } label: {
                            Label(showLog ? "收起补帧日志" : "查看补帧日志", systemImage: "text.alignleft").font(.footnote)
                        }.buttonStyle(.plain)
                        if showLog {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(logs.suffix(25).enumerated()), id: \.offset) { _, line in
                                    Text(line).font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
                                }
                            }
                            .padding(10).frame(maxWidth: .infinity, alignment: .leading).vsrGlassCard(cornerRadius: 18)
                        }
                    }
                    .padding(18)
                    .padding(.bottom, 78)
                }
                .background(GlassBackdrop(isRunning: isRunning))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .principal) { Text("ZHYRS · 补帧").font(.headline) } }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [UTType.movie, UTType.video], allowsMultipleSelection: false) { res in
                if case .success(let urls) = res, let u = urls.first { adoptVideo(u, copyLocal: true) }
            }
            .onChange(of: photoItem) { _, item in
                guard let item = item else { return }
                Task {
                    if let mv = try? await item.loadTransferable(type: PickedMovie.self) {
                        await MainActor.run { adoptVideo(mv.url, copyLocal: true) }
                    }
                }
            }
            .onAppear {
                if inputURL == nil { restoreLast() }
            }
            .sheet(isPresented: $showFullPreview) {
                MaterialZoomSheet(image: preview ?? thumb, title: preview != nil ? "补帧输出预览" : inputName)
            }
            .alert("提示", isPresented: Binding(get: { errorMsg != nil }, set: { if !$0 { errorMsg = nil } })) {
                Button("知道了", role: .cancel) {}
            } message: { Text(errorMsg ?? "") }
        }
    }

    private func appendLog(_ s: String) {
        logs.append(s)
        if logs.count > 120 { logs.removeFirst(logs.count - 120) }
    }

    private func persistInterpInput(_ url: URL, copyLocal: Bool) {
        let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension.lowercased()
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("LastInput", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent("interp_last.\(ext)")
        let src = url
        Task.detached(priority: .utility) {
            let acc = src.startAccessingSecurityScopedResource()
            defer { if acc { src.stopAccessingSecurityScopedResource() } }
            let fm = FileManager.default
            if src.path != dst.path {
                try? fm.removeItem(at: dst)
                try? fm.copyItem(at: src, to: dst)
            }
            await MainActor.run {
                UserDefaults.standard.set(dst.lastPathComponent, forKey: "vsr_interp_last_file")
                UserDefaults.standard.set(src.lastPathComponent, forKey: "vsr_interp_last_disp")
            }
        }
    }

    private func restoreLast() {
        if let fn = UserDefaults.standard.string(forKey: "vsr_interp_last_file") {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("LastInput", isDirectory: true)
            let local = dir.appendingPathComponent(fn)
            if FileManager.default.fileExists(atPath: local.path) {
                adoptVideo(local, copyLocal: false, displayName: UserDefaults.standard.string(forKey: "vsr_interp_last_disp") ?? local.lastPathComponent)
            }
        }
    }

    private func adoptVideo(_ url: URL, copyLocal: Bool, displayName: String? = nil) {
        inputURL = url
        inputName = displayName ?? url.lastPathComponent
        if copyLocal { persistInterpInput(url, copyLocal: true) } else {
            UserDefaults.standard.set(url.lastPathComponent, forKey: "vsr_interp_last_file")
        }
        outputURL = nil; saved = false; percent = 0; preview = nil
        stage = "已就绪，点击开始补帧"
        let asset = AVURLAsset(url: url)
        Task {
            var w = 0, h = 0
            var fps: Double = 30, dur: Double = 0
            if let t = try? await asset.loadTracks(withMediaType: .video).first {
                let ns = (try? await t.load(.naturalSize)) ?? .zero
                let tr = (try? await t.load(.preferredTransform)) ?? .identity
                w = abs(Int(ns.width)); h = abs(Int(ns.height))
                if abs(tr.a) < 0.5 { swap(&w, &h) }
                let nf = (try? await t.load(.nominalFrameRate)) ?? 30
                fps = nf >= 1 ? Double(nf) : 30
            }
            dur = (try? await asset.load(.duration).seconds) ?? 0
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            if let r = try? await gen.image(at: CMTime(seconds: 0.05, preferredTimescale: 600)) {
                await MainActor.run { thumb = UIImage(cgImage: r.image) }
            }
            await MainActor.run {
                sourceFPS = fps
                infoText = "\(w)×\(h) · 原帧率 \(String(format: "%.1f", fps)) fps · 时长 \(String(format: "%.1f", dur)) 秒"
            }
        }
    }

    private func saveToPhotos() {
        guard let url = outputURL else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { st in
            guard st == .authorized || st == .limited else {
                DispatchQueue.main.async { self.errorMsg = "没有相册写入权限，请在设置中允许访问照片" }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } completionHandler: { ok, err in
                DispatchQueue.main.async {
                    if ok { self.saved = true } else { self.errorMsg = err?.localizedDescription ?? "保存失败" }
                }
            }
        }
    }

    private func startInterp() {
        guard let input = inputURL, !isRunning else { return }
        isRunning = true; saved = false; percent = 0; outputURL = nil
        let factor = self.factor
        let maxDur = durValues[durIndex]
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let outDir = docs.appendingPathComponent("VideoSR", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let out = outDir.appendingPathComponent("\(input.deletingPathExtension().lastPathComponent)_补帧\(factor)x_\(Int(Date().timeIntervalSince1970)).mp4")
        let engine = FrameInterpolator()
        interp = engine
        LiveActivityManager.shared.start(modelTitle: "补帧 \(factor)×", resolutionLabel: targetFPSLabel)
        Task.detached(priority: .userInitiated) {
            do {
                try await engine.run(
                    input: input, output: out, factor: factor, maxDuration: maxDur,
                    onMeta: { m in
                        DispatchQueue.main.async {
                            self.statsLine = "原 \(String(format: "%.1f", m.sourceFPS)) fps → 目标 \(String(format: "%.1f", m.targetFPS)) fps · 预计 \(m.estFrames) 帧"
                        }
                    },
                    onStage: { s in DispatchQueue.main.async { self.stage = s } },
                    onLog: { l in DispatchQueue.main.async { self.appendLog(l) } },
                    onProgress: { done, total, fps, _ in
                        DispatchQueue.main.async {
                            if total > 0 { self.percent = min(99.5, Double(done) * 100 / Double(total)) }
                            self.statsLine = "已输出 \(done)\(total > 0 ? "/\(total)" : "") 帧 · \(String(format: "%.2f", fps)) 输出帧/秒"
                            LiveActivityManager.shared.update(percent: self.percent, frame: done, total: total, fps: fps, eta: 0, stage: self.stage)
                        }
                    },
                    onPreview: { img in DispatchQueue.main.async { self.preview = img } }
                )
                DispatchQueue.main.async {
                    self.isRunning = false; self.percent = 100; self.stage = "补帧完成"; self.outputURL = out
                    LiveActivityManager.shared.finish(percent: 100, frame: 0, total: 0, statusText: "补帧完成")
                }
            } catch {
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.stage = "已停止"
                    let msg = error.localizedDescription
                    if msg != "已取消补帧" { self.errorMsg = msg }
                    LiveActivityManager.shared.finish(percent: self.percent, frame: 0, total: 0, statusText: "已停止")
                }
            }
        }
    }
}

// MARK: - 图片无损放大标签页（仅图片，禁止视频，可选倍率）

struct ImageUpscaleTabView: View {
    @Environment(\.colorScheme) private var cs
    private var selFg: Color { cs == .dark ? Color.black : Color.white }
    private var selBg: Color { cs == .dark ? Color.white : Color.black }
    @ObservedObject var sharedVM: VideoSRViewModel

    @State private var inputURL: URL?
    @State private var origPreview: UIImage?
    @State private var srPreview: UIImage?
    @State private var outputURL: URL?
    @State private var resultInfo = ""
    @State private var scaleKey: String = "4" // "2" / "4" / "native"
    @State private var modelId: String = SRModelSpec.all[0].id
    @State private var isRunning = false
    @State private var stage = "请先选择图片（仅支持图片，不支持视频）"
    @State private var saved = false
    @State private var errorMsg: String?
    @State private var showFileImporter = false
    @State private var photoItem: PhotosPickerItem?
    @State private var showFull = false

    private var models: [SRModelSpec] { sharedVM.allModels }

    var body: some View {
        NavigationStack {
            ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("图片无损放大").font(.system(size: 27, weight: .bold, design: .rounded))
                            Text("AI 超分重建成倍放大 · 无损 PNG 输出 · 仅支持图片").font(.subheadline).foregroundColor(.secondary)
                        }

                        // 1. 图片选择与预览
                        VStack(alignment: .leading, spacing: 10) {
                            Label("图片素材", systemImage: "photo").font(.headline)
                            if let op = origPreview {
                                Button { showFull = true } label: {
                                    Image(uiImage: op).resizable().scaledToFit()
                                        .frame(maxWidth: .infinity).frame(maxHeight: 220)
                                        .background(Color.black.opacity(0.06))
                                        .clipShape(RoundedRectangle(cornerRadius: 16))
                                }.buttonStyle(.plain)
                                if inputURL != nil {
                                    Text(inputURL?.lastPathComponent ?? "").font(.caption).foregroundColor(.secondary).lineLimit(1)
                                }
                            } else {
                                RoundedRectangle(cornerRadius: 16).fill(Color.primary.opacity(0.06)).frame(height: 120)
                                    .overlay(Text("放入一张图片，立即查看效果").font(.caption).foregroundColor(.secondary))
                            }
                            HStack(spacing: 10) {
                                PhotosPicker(selection: $photoItem, matching: .images) {
                                    Label("相册选图", systemImage: "photo.on.rectangle")
                                        .font(.footnote.weight(.medium)).frame(maxWidth: .infinity).padding(.vertical, 9).contentShape(Capsule())
                                }.buttonStyle(.plain).vsrInteractiveCapsule(tint: nil).disabled(isRunning)

                                Button { showFileImporter = true } label: {
                                    Label("文件选图", systemImage: "folder")
                                        .font(.footnote.weight(.medium)).frame(maxWidth: .infinity).padding(.vertical, 9).contentShape(Capsule())
                                }.buttonStyle(.plain).vsrInteractiveCapsule(tint: nil).disabled(isRunning)
                            }
                            Text("限制：这里只能放入图片；拖入或选择视频会被直接拒绝并提示。").font(.caption2).foregroundColor(.secondary)
                        }
                        .padding(14).vsrGlassCard(cornerRadius: 24)

                        // 2. 倍率与模型选择
                        VStack(alignment: .leading, spacing: 10) {
                            Label("放大倍率与模型", systemImage: "slider.horizontal.3").font(.headline)
                            HStack(spacing: 8) {
                                scaleBtn("2×", key: "2")
                                scaleBtn("4×", key: "4")
                                scaleBtn("原生", key: "native")
                            }
                            HStack {
                                Text("超分模型").font(.subheadline)
                                Spacer()
                                Picker("", selection: $modelId) {
                                    ForEach(models) { m in Text(m.title).tag(m.id) }
                                }
                                .pickerStyle(.menu)
                                .labelsHidden()
                                .tint(.primary)
                            }
                            Text("无损 PNG 输出（最大不超过 1600 万像素，超出会自动等比缩放保护）").font(.caption2).foregroundColor(.secondary)
                        }
                        .padding(14).vsrGlassCard(cornerRadius: 24)

                        // 3. 执行按钮
                        Button {
                            if isRunning { return }
                            startImageUpscale()
                        } label: {
                            Text(isRunning ? "正在无损放大…" : (outputURL != nil ? "重新放大" : "开始无损放大"))
                                .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 14)
                        }
                        .buttonStyle(.plain)
                        .foregroundColor((inputURL == nil || isRunning) ? .secondary : selFg)
                        .background(Capsule().fill((inputURL == nil || isRunning) ? Color.primary.opacity(0.08) : Color.primary))
                        .disabled(inputURL == nil || isRunning)
                        .opacity((inputURL == nil || isRunning) ? 0.45 : 1)

                        // 4. 拉杆对比结果
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text(stage).font(.subheadline.weight(.semibold)).lineLimit(1)
                                if isRunning { ProgressView().scaleEffect(0.8) }
                            }
                            if !resultInfo.isEmpty {
                                Text(resultInfo).font(.caption).foregroundColor(.secondary)
                            }
                            BeforeAfterCompareView(orig: origPreview, sr: srPreview, leftTitle: "原图", rightTitle: "无损放大后", height: 205)
                            if outputURL != nil && !isRunning {
                                HStack(spacing: 10) {
                                    Button { saveImageToPhotos() } label: {
                                        Label(saved ? "已存入相册" : "存入相册", systemImage: saved ? "checkmark" : "square.and.arrow.down")
                                            .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 11)
                                    }
                                    .buttonStyle(.plain).vsrInteractiveCapsule(tint: nil)
                                    if let u = outputURL {
                                        ShareLink(item: u) {
                                            Label("导出 PNG", systemImage: "square.and.arrow.up")
                                                .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 11)
                                        }
                                        .buttonStyle(.plain).vsrInteractiveCapsule(tint: nil)
                                    }
                                }
                            }
                        }
                        .padding(14).vsrGlassCard(cornerRadius: 24)
                    }
                    .padding(18)
                    .padding(.bottom, 78)
                }
                .background(GlassBackdrop(isRunning: isRunning))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .principal) { Text("ZHYRS · 图片放大").font(.headline) } }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [UTType.image], allowsMultipleSelection: false) { res in
                if case .success(let urls) = res, let u = urls.first { adoptImage(u) }
            }
            .onChange(of: photoItem) { _, item in
                guard let item = item else { return }
                Task {
                    if let ph = try? await item.loadTransferable(type: PickedPhoto.self) {
                        await MainActor.run { adoptImage(ph.url) }
                    } else {
                        await MainActor.run { errorMsg = ImageUpscaleError.notImage.localizedDescription }
                    }
                }
            }
            .onAppear {
                if modelId.isEmpty || !models.contains(where: { $0.id == modelId }) {
                    modelId = models.first?.id ?? SRModelSpec.all[0].id
                }
                if inputURL == nil, let p = UserDefaults.standard.string(forKey: "vsr_img_last_path"),
                   FileManager.default.fileExists(atPath: p) {
                    adoptImage(URL(fileURLWithPath: p), copyLocal: false)
                }
            }
            .sheet(isPresented: $showFull) {
                MaterialZoomSheet(image: srPreview ?? origPreview, title: "图片放大预览")
            }
            .alert("无法处理该文件", isPresented: Binding(get: { errorMsg != nil }, set: { if !$0 { errorMsg = nil } })) {
                Button("知道了", role: .cancel) {}
            } message: { Text(errorMsg ?? "") }
        }
    }

    private func scaleBtn(_ title: String, key: String) -> some View {
        let sel = scaleKey == key
        return Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { scaleKey = key }
        } label: {
            Text(title).font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity).padding(.vertical, 9)
                .foregroundColor(sel ? selFg : .primary)
                .background(Capsule().fill(sel ? selBg : Color.primary.opacity(0.06)))
        }.buttonStyle(.plain).disabled(isRunning)
    }

    private func adoptImage(_ url: URL, copyLocal: Bool = true) {
        do {
            _ = try ImageUpscaler.loadImage(from: url) // 先严格验证是图片（拒绝视频）
        } catch {
            errorMsg = (error as? ImageUpscaleError)?.localizedDescription ?? error.localizedDescription
            return
        }
        inputURL = url
        srPreview = nil; outputURL = nil; saved = false; resultInfo = ""
        stage = "图片已就绪，选择倍率后开始放大"
        var destURL: URL
        if copyLocal {
            let ext = url.pathExtension.lowercased()
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("ImageInput", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            destURL = dir.appendingPathComponent("last_image.\(ext)")
            try? FileManager.default.removeItem(at: destURL)
            do { try FileManager.default.copyItem(at: url, to: destURL) } catch { destURL = url }
        } else {
            destURL = url
        }
        UserDefaults.standard.set(destURL.path, forKey: "vsr_img_last_path")
        inputURL = destURL
        if let l = try? ImageUpscaler.loadImage(from: destURL) {
            origPreview = UIImage(cgImage: l.cg)
        }
    }

    private func startImageUpscale() {
        guard let input = inputURL, !isRunning else { return }
        guard let spec = models.first(where: { $0.id == modelId }) ?? models.first else { return }
        let mult: Double = scaleKey == "native" ? Double(spec.scale) : Double(scaleKey) ?? 4
        isRunning = true; saved = false
        stage = "AI 模型推理与无损重建中…"
        LiveActivityManager.shared.start(modelTitle: "图片无损放大", resolutionLabel: scaleKey == "native" ? "模型原生" : "\(Int(mult))×")
        Task.detached(priority: .userInitiated) {
            do {
                let r = try await ImageUpscaler().upscale(imageURL: input, spec: spec, mult: mult, forceCPU: sharedVM.forceCPUStable)
                let attrs = try? FileManager.default.attributesOfItem(atPath: r.outputURL.path)
                let mb = Double(((attrs?[.size] as? Int64) ?? 0)) / 1048576.0
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.srPreview = r.srPreview
                    self.outputURL = r.outputURL
                    self.stage = "无损放大完成"
                    self.resultInfo = "输出 PNG：\(r.outW) × \(r.outH) · 文件大小 \(String(format: "%.2f", Double(mb))) MB"
                    LiveActivityManager.shared.finish(percent: 100, frame: 0, total: 0, statusText: "图片放大完成")
                }
            } catch {
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.stage = "已停止"
                    self.errorMsg = error.localizedDescription
                    LiveActivityManager.shared.finish(percent: 0, frame: 0, total: 0, statusText: "已停止")
                }
            }
        }
    }

    private func saveImageToPhotos() {
        guard let url = outputURL else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { st in
            guard st == .authorized || st == .limited else {
                DispatchQueue.main.async { self.errorMsg = "没有相册写入权限" }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
            } completionHandler: { ok, err in
                DispatchQueue.main.async {
                    if ok { self.saved = true } else { self.errorMsg = err?.localizedDescription ?? "保存失败" }
                }
            }
        }
    }
}

// MARK: - 设置标签页（模式调整 + 素材预览）

struct SettingsTabView: View {
    @Environment(\.colorScheme) private var cs
    private var selFg: Color { cs == .dark ? Color.black : Color.white }
    private var selBg: Color { cs == .dark ? Color.white : Color.black }
    @ObservedObject var sharedVM: VideoSRViewModel
    @Binding var selectedTab: Int
    @AppStorage("vsr_appearance_mode") private var appearanceMode: Int = 0
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false
    @AppStorage("vsr_bg_anim_enabled") private var bgAnimEnabled: Bool = true
    @State private var showMatPreview = false

    var body: some View {
        NavigationStack {
            ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("设置").font(.system(size: 27, weight: .bold, design: .rounded))
                            Text("调整推理与界面模式，预览当前素材").font(.subheadline).foregroundColor(.secondary)
                        }

                        // 1. 推理模式
                        VStack(alignment: .leading, spacing: 10) {
                            Label("推理模式", systemImage: "cpu").font(.headline)
                            HStack(spacing: 8) {
                                modePill("硬件自动加速", on: !sharedVM.forceCPUStable) {
                                    sharedVM.forceCPUStable = false
                                    UserDefaults.standard.set(false, forKey: "vsr_force_cpu_stable")
                                }
                                modePill("稳定 CPU 防闪退", on: sharedVM.forceCPUStable) {
                                    sharedVM.forceCPUStable = true
                                    UserDefaults.standard.set(true, forKey: "vsr_force_cpu_stable")
                                }
                            }
                            Text(sharedVM.forceCPUStable
                                 ? "当前为稳定 CPU 模式：速度慢一些，但能避开不稳定的 ANE/GPU 驱动路径，超分与图片放大均生效。"
                                 : "当前为硬件加速模式：优先神经网络引擎 / Metal GPU 推理，速度最快。")
                                .font(.caption).foregroundColor(.secondary)
                        }
                        .padding(14).vsrGlassCard(cornerRadius: 24)

                        // 2. 外观与动效模式
                        VStack(alignment: .leading, spacing: 10) {
                            Label("界面外观模式", systemImage: "paintpalette").font(.headline)
                            HStack(spacing: 8) {
                                modePill("跟随系统", on: appearanceMode == 0) { withAnimation { appearanceMode = 0 } }
                                modePill("浅色", on: appearanceMode == 1) { withAnimation { appearanceMode = 1 } }
                                modePill("深色", on: appearanceMode == 2) { withAnimation { appearanceMode = 2 } }
                            }
                            Toggle(isOn: $bgAnimEnabled) {
                                Text("背景流光动效").font(.subheadline)
                            }.tint(.primary)
                            Toggle(isOn: $lowPowerUI) {
                                Text("液态玻璃省电模式").font(.subheadline)
                            }.tint(.primary)
                            Text("省电模式会关闭卡片玻璃的实时折射采样（换为轻量毛玻璃），超分期间也会自动静止背景光效。").font(.caption2).foregroundColor(.secondary)
                        }
                        .padding(14).vsrGlassCard(cornerRadius: 24)

                        // 3. 素材预览
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label("当前素材预览", systemImage: "eye").font(.headline)
                                Spacer()
                                if sharedVM.inputURL != nil {
                                    Button("去处理") { selectedTab = 0 }.font(.caption)
                                }
                            }
                            if let img = sharedVM.origImage {
                                Image(uiImage: img).resizable().scaledToFit()
                                    .frame(maxHeight: 210)
                                    .clipShape(RoundedRectangle(cornerRadius: 14))
                            }
                            if sharedVM.inputURL != nil {
                                Text(sharedVM.inputTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Text(sharedVM.inputDetail).font(.caption).foregroundColor(.secondary)
                                HStack(spacing: 10) {
                                    Button { showMatPreview = true } label: {
                                        Label("放大预览素材", systemImage: "arrow.up.left.and.arrow.down.right")
                                            .font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 9)
                                    }.buttonStyle(.plain).vsrInteractiveCapsule(tint: nil)
                                }
                            } else {
                                Text("尚未选择超分辨率素材。也可以在超分辨率或补帧页选择素材后回到这里预览。")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                        }
                        .padding(14).vsrGlassCard(cornerRadius: 24)

                        // 4. 关于与存储
                        VStack(alignment: .leading, spacing: 6) {
                            Label("关于 ZHYRS", systemImage: "info.circle").font(.headline)
                            Text("版本 1.0 · Liquid Glass 液态玻璃界面").font(.caption).foregroundColor(.secondary)
                            Text("支持超分辨率、1–4× 视频补帧、图片无损放大与外部模型导入（≤2GB）。所有处理均在本地完成，不上传任何数据。").font(.caption2).foregroundColor(.secondary)
                        }
                        .padding(14).vsrGlassCard(cornerRadius: 24)
                    }
                    .padding(18)
                    .padding(.bottom, 78)
                }
                .background(GlassBackdrop(isRunning: sharedVM.isRunning))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .principal) { Text("ZHYRS · 设置").font(.headline) } }
            .sheet(isPresented: $showMatPreview) {
                MaterialZoomSheet(image: sharedVM.origImage, title: sharedVM.inputTitle)
            }
        }
    }

    private func modePill(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity).padding(.vertical, 9)
                .foregroundColor(on ? selFg : .primary)
                .background(Capsule().fill(on ? selBg : Color.primary.opacity(0.06)))
        }.buttonStyle(.plain)
    }
}

import SwiftUI
import PhotosUI
import Photos
import AVFoundation
import UniformTypeIdentifiers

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
                        .resizable().scaledToFit()
                        .scaleEffect(scale)
                        .gesture(MagnificationGesture()
                            .onChanged { v in scale = min(8, max(1, baseScale * v)) }
                            .onEnded { _ in baseScale = scale; if scale <= 1.01 { scale = 1; baseScale = 1 } })
                        .onTapGesture(count: 2) { withAnimation { scale = scale > 1.05 ? 1 : 2.5; baseScale = scale } }
                } else {
                    Text("暂无预览图").foregroundColor(.gray)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() }.tint(.white) } }
            .toolbarBackground(Color.black, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
    }
}

struct MainTabView: View {
    @StateObject private var sharedVM = VideoSRViewModel()
    @AppStorage("vsr_appearance_mode") private var appearanceMode: Int = 0
    @State private var selectedTab: Int = {
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: "-tab"), i + 1 < a.count, let v = Int(a[i + 1]) { return v }
        return 0
    }()

    private var scheme: ColorScheme? { appearanceMode == 1 ? .light : (appearanceMode == 2 ? .dark : nil) }

    var body: some View {
        TabView(selection: $selectedTab) {
            CleanSRView(vm: sharedVM)
                .tabItem { Label("超分辨率", systemImage: "sparkles") }.tag(0)
            InterpolationTabView(sharedVM: sharedVM, selectedTab: $selectedTab)
                .tabItem { Label("补帧", systemImage: "forward.frame") }.tag(1)
            ImageUpscaleTabView(sharedVM: sharedVM)
                .tabItem { Label("图片放大", systemImage: "photo") }.tag(2)
            SettingsTabView(sharedVM: sharedVM, selectedTab: $selectedTab)
                .tabItem { Label("设置", systemImage: "gearshape") }.tag(3)
        }
        .tint(.primary)
        .preferredColorScheme(scheme)
        .onAppear {
            if sharedVM.inputURL == nil { sharedVM.restoreLastSession() }
        }
    }
}

// MARK: - 补帧（与安卓布局一致）

struct InterpolationTabView: View {
    @Environment(\.colorScheme) private var cs
    @ObservedObject var sharedVM: VideoSRViewModel
    @Binding var selectedTab: Int

    @State private var inputURL: URL?
    @State private var inputName = ""
    @State private var infoText = "选择视频后可在此预览"
    @State private var sourceFPS: Double = 30
    @State private var thumb: UIImage?
    @State private var factor: Int = 2
    @State private var durIndex: Int = 1
    @State private var isRunning = false
    @State private var percent: Double = 0
    @State private var stage = "待开始"
    @State private var statsLine = "支持 1–4 倍帧率补帧"
    @State private var preview: UIImage?
    @State private var outputURL: URL?
    @State private var saved = false
    @State private var errorMsg: String?
    @State private var showImporter = false
    @State private var photoItem: PhotosPickerItem?
    @State private var showFullPreview = false
    @State private var interp: FrameInterpolator?

    private var targetFPSLabel: String {
        let t = factor == 1 ? sourceFPS : min(120, sourceFPS * Double(factor))
        return String(format: "%.1f fps", t)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("ZHYRS").font(.system(size: 25, weight: .bold, design: .rounded))
                            Spacer()
                            Text("补帧").font(.subheadline).foregroundColor(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                if let thumb = thumb {
                                    Button { showFullPreview = true } label: {
                                        Image(uiImage: thumb).resizable().scaledToFill()
                                            .frame(width: 68, height: 52).clipped().clipShape(RoundedRectangle(cornerRadius: 10))
                                    }.buttonStyle(.plain)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(inputURL != nil ? inputName : "未选择视频").font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text(inputURL != nil ? infoText : "选择视频后可预览素材").font(.caption).foregroundColor(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            HStack(spacing: 8) {
                                PhotosPicker(selection: $photoItem, matching: .videos) {
                                    Text("相册").font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 7)
                                }.buttonStyle(.plain).background(Capsule().fill(Color.primary.opacity(0.08))).disabled(isRunning)
                                Button { showImporter = true } label: {
                                    Text("文件").font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 7)
                                }.buttonStyle(.plain).background(Capsule().fill(Color.primary.opacity(0.08))).disabled(isRunning)
                            }
                            if let u = sharedVM.inputURL {
                                Button { adoptVideo(u, copyLocal: true) } label: {
                                    Text("使用超分辨率页的素材").font(.caption2).foregroundColor(.secondary)
                                }.buttonStyle(.plain).disabled(isRunning)
                            }
                        }.cleanCard()

                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                Text("倍率").font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                HStack(spacing: 5) {
                                    ForEach([1, 2, 3, 4], id: \.self) { f in
                                        CleanChip(title: "\(f)×", selected: factor == f) { factor = f }
                                    }
                                }
                            }
                            HStack(spacing: 8) {
                                Text("范围").font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                HStack(spacing: 5) {
                                    CleanChip(title: "3秒", selected: durIndex == 0) { durIndex = 0 }
                                    CleanChip(title: "5秒", selected: durIndex == 1) { durIndex = 1 }
                                    CleanChip(title: "10秒", selected: durIndex == 2) { durIndex = 2 }
                                    CleanChip(title: "完整", selected: durIndex == 3) { durIndex = 3 }
                                }
                            }
                            Text("目标帧率 \(targetFPSLabel)").font(.caption2).foregroundColor(.secondary)
                        }.cleanCard()
                        .disabled(isRunning).opacity(isRunning ? 0.75 : 1)

                        Button { if isRunning { interp?.cancel() } else { startInterp() } } label: {
                            Text(isRunning ? "停止补帧" : "开始补帧")
                                .font(.subheadline.weight(.bold)).frame(maxWidth: .infinity).padding(.vertical, 13)
                                .foregroundColor(inputURL == nil && !isRunning ? .secondary : (isRunning ? .primary : (cs == .dark ? Color.black : Color.white)))
                                .background(Capsule().fill(isRunning ? Color.primary.opacity(0.12) : (inputURL == nil ? Color.primary.opacity(0.08) : (cs == .dark ? Color.white : Color.black))))
                        }
                        .buttonStyle(.plain).disabled(inputURL == nil && !isRunning)

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(stage).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Spacer()
                                Text("\(Int(percent.rounded()))%").font(.subheadline.weight(.bold)).monospacedDigit()
                            }
                            ProgressView(value: min(100, max(0, percent)), total: 100).tint(.primary)
                            Text(statsLine).font(.caption2).foregroundColor(.secondary)
                            if let preview = preview {
                                Image(uiImage: preview).resizable().scaledToFit()
                                    .frame(maxHeight: 200).clipShape(RoundedRectangle(cornerRadius: 12))
                                    .onTapGesture { showFullPreview = true }
                            }
                            if outputURL != nil && !isRunning {
                                HStack(spacing: 8) {
                                    Button { saveToPhotos() } label: {
                                        Text(saved ? "已保存相册" : "保存到相册")
                                            .font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 9)
                                            .background(Capsule().fill(Color.primary.opacity(0.09)))
                                    }.buttonStyle(.plain)
                                    if let u = outputURL { ShareLink(item: u) { Text("分享").font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 9).background(Capsule().fill(Color.primary.opacity(0.09))) } }
                                }
                            }
                        }.cleanCard()
                    }
                    .padding(14).padding(.bottom, 72)
            }
            .background(GlassBackdrop(isRunning: isRunning))
            .navigationBarTitleDisplayMode(.inline)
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
            .onAppear { if inputURL == nil { restoreLast() } }
            .sheet(isPresented: $showFullPreview) {
                MaterialZoomSheet(image: preview ?? thumb, title: preview != nil ? "补帧输出预览" : inputName)
            }
            .alert("提示", isPresented: Binding(get: { errorMsg != nil }, set: { if !$0 { errorMsg = nil } })) {
                Button("知道了", role: .cancel) {}
            } message: { Text(errorMsg ?? "") }
        }
    }

    private func persistInterpInput(_ url: URL) {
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
        if copyLocal { persistInterpInput(url) }
        outputURL = nil; saved = false; percent = 0; preview = nil
        stage = "已就绪，点击开始补帧"
        let asset = AVURLAsset(url: url)
        Task {
            var w = 0, h = 0, fps: Double = 30, dur: Double = 0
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
                infoText = "\(w)×\(h) · \(String(format: "%.1f", fps))fps · \(String(format: "%.1f", dur))秒"
            }
        }
    }

    private func saveToPhotos() {
        guard let url = outputURL else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { st in
            guard st == .authorized || st == .limited else { DispatchQueue.main.async { self.errorMsg = "没有相册写入权限" }; return }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } completionHandler: { ok, err in
                DispatchQueue.main.async { if ok { self.saved = true } else { self.errorMsg = err?.localizedDescription ?? "保存失败" } }
            }
        }
    }

    private func startInterp() {
        guard let input = inputURL, !isRunning else { return }
        isRunning = true; saved = false; percent = 0; outputURL = nil
        let factor = self.factor
        let maxDur: [Double] = [3, 5, 10, 0]
        let maxDuration = maxDur[min(max(0, durIndex), 3)]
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
                    input: input, output: out, factor: factor, maxDuration: maxDuration,
                    onMeta: { m in
                        DispatchQueue.main.async { self.statsLine = "原 \(String(format: "%.1f", m.sourceFPS)) → 目标 \(String(format: "%.1f", m.targetFPS)) fps · 约 \(m.estFrames) 帧" }
                    },
                    onStage: { s in DispatchQueue.main.async { self.stage = s } },
                    onLog: { _ in },
                    onProgress: { done, total, fps, _ in
                        DispatchQueue.main.async {
                            if total > 0 { self.percent = min(99.5, Double(done) * 100 / Double(total)) }
                            self.statsLine = "已输出 \(done)\(total > 0 ? "/\(total)" : "") 帧 · \(String(format: "%.2f", fps)) 帧/秒"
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
                    self.isRunning = false; self.stage = "已停止"
                    if error.localizedDescription != "已取消补帧" { self.errorMsg = error.localizedDescription }
                    LiveActivityManager.shared.finish(percent: self.percent, frame: 0, total: 0, statusText: "已停止")
                }
            }
        }
    }
}

// MARK: - 图片无损放大（仅图片、倍率可选，与安卓布局一致）

struct ImageUpscaleTabView: View {
    @Environment(\.colorScheme) private var cs
    @ObservedObject var sharedVM: VideoSRViewModel

    @State private var inputURL: URL?
    @State private var origPreview: UIImage?
    @State private var srPreview: UIImage?
    @State private var outputURL: URL?
    @State private var resultInfo = ""
    @State private var scaleKey: String = "4"
    @State private var modelId: String = SRModelSpec.all[0].id
    @State private var isRunning = false
    @State private var stage = "待开始"
    @State private var saved = false
    @State private var errorMsg: String?
    @State private var showFileImporter = false
    @State private var photoItem: PhotosPickerItem?
    @State private var showFull = false

    private var models: [SRModelSpec] { sharedVM.allModels }

    var body: some View {
        NavigationStack {
            ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("ZHYRS").font(.system(size: 25, weight: .bold, design: .rounded))
                            Spacer()
                            Text("图片放大").font(.subheadline).foregroundColor(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            if let op = origPreview {
                                Button { showFull = true } label: {
                                    Image(uiImage: op).resizable().scaledToFit()
                                        .frame(maxWidth: .infinity).frame(maxHeight: 170)
                                        .background(Color.black.opacity(0.05)).clipShape(RoundedRectangle(cornerRadius: 12))
                                }.buttonStyle(.plain)
                                if let u = inputURL { Text(u.lastPathComponent).font(.caption).foregroundColor(.secondary).lineLimit(1) }
                            } else {
                                RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.06)).frame(height: 90)
                                    .overlay(Text("放入图片（不支持视频）").font(.caption).foregroundColor(.secondary))
                            }
                            HStack(spacing: 8) {
                                PhotosPicker(selection: $photoItem, matching: .images) {
                                    Text("相册选图").font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 7)
                                }.buttonStyle(.plain).background(Capsule().fill(Color.primary.opacity(0.08))).disabled(isRunning)
                                Button { showFileImporter = true } label: {
                                    Text("文件选图").font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 7)
                                }.buttonStyle(.plain).background(Capsule().fill(Color.primary.opacity(0.08))).disabled(isRunning)
                            }
                        }.cleanCard()

                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                Text("倍率").font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                HStack(spacing: 5) {
                                    CleanChip(title: "2×", selected: scaleKey == "2") { scaleKey = "2" }
                                    CleanChip(title: "4×", selected: scaleKey == "4") { scaleKey = "4" }
                                    CleanChip(title: "原生", selected: scaleKey == "native") { scaleKey = "native" }
                                }
                            }
                            HStack(spacing: 8) {
                                Text("模型").font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                Menu {
                                    ForEach(models) { m in Button(m.title) { modelId = m.id } }
                                } label: {
                                    HStack {
                                        Text(models.first(where: { $0.id == modelId })?.title ?? "选择模型").font(.caption.weight(.semibold)).lineLimit(1)
                                        Spacer()
                                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 10)).foregroundColor(.secondary)
                                    }.padding(.horizontal, 10).padding(.vertical, 7).background(Capsule().fill(Color.primary.opacity(0.07)))
                                }
                            }
                        }.cleanCard()
                        .disabled(isRunning)

                        Button { if !isRunning { startImageUpscale() } } label: {
                            Text(isRunning ? "正在放大…" : "开始无损放大")
                                .font(.subheadline.weight(.bold)).frame(maxWidth: .infinity).padding(.vertical, 13)
                                .foregroundColor(inputURL == nil && !isRunning ? .secondary : (isRunning ? .primary : (cs == .dark ? Color.black : Color.white)))
                                .background(Capsule().fill(isRunning ? Color.primary.opacity(0.12) : (inputURL == nil ? Color.primary.opacity(0.08) : (cs == .dark ? Color.white : Color.black))))
                        }
                        .buttonStyle(.plain).disabled(inputURL == nil || isRunning)

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(stage).font(.subheadline.weight(.semibold)).lineLimit(1)
                                if isRunning { ProgressView().scaleEffect(0.8) }
                            }
                            if !resultInfo.isEmpty { Text(resultInfo).font(.caption2).foregroundColor(.secondary) }
                            BeforeAfterCompareView(orig: origPreview, sr: srPreview, leftTitle: "原图", rightTitle: "放大后", height: 205)
                            if outputURL != nil && !isRunning {
                                HStack(spacing: 8) {
                                    Button { saveImageToPhotos() } label: {
                                        Text(saved ? "已存相册" : "存无损 PNG 到相册")
                                            .font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 9)
                                            .background(Capsule().fill(Color.primary.opacity(0.09)))
                                    }.buttonStyle(.plain)
                                    if let u = outputURL { ShareLink(item: u) { Text("导出").font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 9).background(Capsule().fill(Color.primary.opacity(0.09))) } }
                                }
                            }
                        }.cleanCard()
                    }
                    .padding(14).padding(.bottom, 72)
            }
            .background(GlassBackdrop(isRunning: isRunning))
            .navigationBarTitleDisplayMode(.inline)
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
                if !models.contains(where: { $0.id == modelId }) { modelId = models.first?.id ?? SRModelSpec.all[0].id }
                if inputURL == nil, let p = UserDefaults.standard.string(forKey: "vsr_img_last_path"), FileManager.default.fileExists(atPath: p) {
                    adoptImage(URL(fileURLWithPath: p), copyLocal: false)
                }
            }
            .sheet(isPresented: $showFull) { MaterialZoomSheet(image: srPreview ?? origPreview, title: "图片放大预览") }
            .alert("无法处理该文件", isPresented: Binding(get: { errorMsg != nil }, set: { if !$0 { errorMsg = nil } })) {
                Button("知道了", role: .cancel) {}
            } message: { Text(errorMsg ?? "") }
        }
    }

    private func adoptImage(_ url: URL, copyLocal: Bool = true) {
        do { _ = try ImageUpscaler.loadImage(from: url) } catch {
            errorMsg = (error as? ImageUpscaleError)?.localizedDescription ?? error.localizedDescription
            return
        }
        srPreview = nil; outputURL = nil; saved = false; resultInfo = ""
        stage = "已就绪"
        var destURL = url
        if copyLocal {
            let ext = url.pathExtension.lowercased()
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("ImageInput", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            destURL = dir.appendingPathComponent("last_image.\(ext)")
            try? FileManager.default.removeItem(at: destURL)
            if (try? FileManager.default.copyItem(at: url, to: destURL)) == nil { destURL = url }
        }
        UserDefaults.standard.set(destURL.path, forKey: "vsr_img_last_path")
        inputURL = destURL
        if let l = try? ImageUpscaler.loadImage(from: destURL) { origPreview = UIImage(cgImage: l.cg) }
    }

    private func startImageUpscale() {
        guard let input = inputURL, !isRunning else { return }
        guard let spec = models.first(where: { $0.id == modelId }) ?? models.first else { return }
        let mult: Double = scaleKey == "native" ? Double(spec.scale) : Double(scaleKey) ?? 4
        isRunning = true; saved = false; stage = "AI 推理放大中…"
        LiveActivityManager.shared.start(modelTitle: "图片无损放大", resolutionLabel: scaleKey == "native" ? "原生" : "\(Int(mult))×")
        Task.detached(priority: .userInitiated) {
            do {
                let r = try await ImageUpscaler().upscale(imageURL: input, spec: spec, mult: mult, forceCPU: sharedVM.forceCPUStable)
                let mb = Double(((try? FileManager.default.attributesOfItem(atPath: r.outputURL.path)[.size] as? Int64) ?? 0)) / 1048576.0
                DispatchQueue.main.async {
                    self.isRunning = false; self.srPreview = r.srPreview; self.outputURL = r.outputURL; self.stage = "无损放大完成"
                    self.resultInfo = "\(r.outW)×\(r.outH) · \(String(format: "%.2f", mb)) MB（无损 PNG）"
                    LiveActivityManager.shared.finish(percent: 100, frame: 0, total: 0, statusText: "图片放大完成")
                }
            } catch {
                DispatchQueue.main.async {
                    self.isRunning = false; self.stage = "已停止"; self.errorMsg = error.localizedDescription
                    LiveActivityManager.shared.finish(percent: 0, frame: 0, total: 0, statusText: "已停止")
                }
            }
        }
    }

    private func saveImageToPhotos() {
        guard let url = outputURL else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { st in
            guard st == .authorized || st == .limited else { DispatchQueue.main.async { self.errorMsg = "没有相册写入权限" }; return }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
            } completionHandler: { ok, err in
                DispatchQueue.main.async { if ok { self.saved = true } else { self.errorMsg = err?.localizedDescription ?? "保存失败" } }
            }
        }
    }
}

// MARK: - 设置（推理模式、外观、玻璃省电、素材预览）

struct SettingsTabView: View {
    @Environment(\.colorScheme) private var cs
    @ObservedObject var sharedVM: VideoSRViewModel
    @Binding var selectedTab: Int
    @AppStorage("vsr_appearance_mode") private var appearanceMode: Int = 0
    @AppStorage("vsr_bg_anim_enabled") private var bgAnimEnabled: Bool = true
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false
    @State private var showMatPreview = false

    var body: some View {
        NavigationStack {
            ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("ZHYRS").font(.system(size: 25, weight: .bold, design: .rounded))
                            Spacer()
                            Text("设置").font(.subheadline).foregroundColor(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("推理模式").font(.caption).foregroundColor(.secondary)
                            HStack(spacing: 6) {
                                CleanChip(title: "硬件加速", selected: !sharedVM.forceCPUStable) {
                                    sharedVM.forceCPUStable = false; UserDefaults.standard.set(false, forKey: "vsr_force_cpu_stable")
                                }
                                CleanChip(title: "稳定 CPU", selected: sharedVM.forceCPUStable) {
                                    sharedVM.forceCPUStable = true; UserDefaults.standard.set(true, forKey: "vsr_force_cpu_stable")
                                }
                            }
                        }.cleanCard()

                        VStack(alignment: .leading, spacing: 8) {
                            Text("外观模式").font(.caption).foregroundColor(.secondary)
                            HStack(spacing: 6) {
                                CleanChip(title: "跟随系统", selected: appearanceMode == 0) { appearanceMode = 0 }
                                CleanChip(title: "浅色", selected: appearanceMode == 1) { appearanceMode = 1 }
                                CleanChip(title: "深色", selected: appearanceMode == 2) { appearanceMode = 2 }
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                Toggle("背景流光动效", isOn: $bgAnimEnabled).font(.caption).tint(.primary)
                                Toggle("液态玻璃省电模式", isOn: $lowPowerUI).font(.caption).tint(.primary)
                            }.padding(.top, 4)
                        }.cleanCard()

                        VStack(alignment: .leading, spacing: 8) {
                            Text("当前素材预览").font(.caption).foregroundColor(.secondary)
                            HStack(spacing: 10) {
                                if let img = sharedVM.origImage {
                                    Image(uiImage: img).resizable().scaledToFill()
                                        .frame(width: 64, height: 48).clipped().clipShape(RoundedRectangle(cornerRadius: 8))
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(sharedVM.inputURL != nil ? sharedVM.inputTitle : "暂无素材").font(.caption.weight(.semibold)).lineLimit(1)
                                    Text(sharedVM.inputURL != nil ? sharedVM.inputDetail : "在超分辨率页选择素材后可预览").font(.caption2).foregroundColor(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            if sharedVM.inputURL != nil {
                                HStack(spacing: 6) {
                                    CleanChip(title: "放大预览素材", selected: false) { showMatPreview = true }
                                    CleanChip(title: "去超分处理", selected: true) { selectedTab = 0 }
                                }
                            }
                        }.cleanCard()
                    }
                    .padding(14).padding(.bottom, 72)
            }
            .background(GlassBackdrop(isRunning: sharedVM.isRunning))
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showMatPreview) { MaterialZoomSheet(image: sharedVM.origImage, title: sharedVM.inputTitle) }
        }
    }
}

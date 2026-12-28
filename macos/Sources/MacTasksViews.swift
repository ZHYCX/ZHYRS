import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AVFoundation
import AVKit

enum MacImportTypes {
    static let video: [UTType] = [UTType.movie, UTType.video,
        UTType(filenameExtension: "mkv") ?? .data, UTType(filenameExtension: "avi") ?? .data,
        UTType(filenameExtension: "webm") ?? .data].compactMap { $0 }
    static let image: [UTType] = [UTType.image,
        UTType(filenameExtension: "webp") ?? .data,
        UTType(filenameExtension: "heic") ?? .data].compactMap { $0 }
}

private struct MacPageHeader: View {
    let subtitle: String
    @AppStorage("mac_appearance_mode") private var appearanceMode: Int = 0

    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                MacBrandText()
                Text(subtitle).font(.subheadline).foregroundColor(.secondary)
            }
            Spacer()
            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) { appearanceMode = (appearanceMode + 1) % 3 }
            } label: {
                Label(appearanceMode == 1 ? "浅色" : (appearanceMode == 2 ? "深色" : "跟随系统"),
                      systemImage: appearanceMode == 1 ? "sun.max.fill" : (appearanceMode == 2 ? "moon.fill" : "circle.lefthalf.filled"))
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(MacPressStyle())
            .macGlassBtn()
        }
    }
}

private struct MacParamRow<Content: View>: View {
    let title: String
    var labelWidth: CGFloat = 56
    @ViewBuilder let content: Content
    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(.caption).foregroundColor(.secondary).frame(width: labelWidth, alignment: .leading)
            content
        }
    }
}

private struct MacLogPanel: View {
    @ObservedObject var runner: MacPythonTaskRunner
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { runner.showLog.toggle() }
            } label: {
                Text(runner.showLog ? "收起日志 ▴" : "展开日志 ▾").font(.caption).foregroundColor(.secondary)
            }
            .buttonStyle(MacPressStyle())
            if runner.showLog {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(runner.logs.enumerated()), id: \.offset) { idx, line in
                                Text(line).font(.system(size: 11, design: .monospaced)).foregroundColor(.secondary)
                                    .textSelection(.enabled).id(idx)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 150)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
                    .onChange(of: runner.logs.count) { _, _ in
                        if let last = runner.logs.indices.last {
                            withAnimation { proxy.scrollTo(last, anchor: .bottom) }
                        }
                    }
                }
            }
        }
    }
}

private struct MacRunnerProgressCard: View {
    @ObservedObject var runner: MacPythonTaskRunner
    var origPlaceholder: NSImage? = nil
    var leftTitle: String = "原图"
    var rightTitle: String = "AI 超分"
    @State private var compareMode: String = "compare"
    @State private var resultPlayTab: String = "out"

    private var isVideoDone: Bool {
        guard let u = runner.outputURL, !runner.isRunning, u.pathExtension.lowercased() != "png" else { return false }
        return true
    }

    private var statsText: String {
        if runner.outRes.isEmpty { return "准备就绪后即可开始" }
        if isVideoDone && runner.outputFPS > 0 {
            return "输出 \(runner.outRes) · 实测 \(String(format: "%.1f", runner.outputFPS)) fps · 共 \(runner.outputFrames) 帧 · 耗时 \(String(format: "%.1f", runner.elapsed)) 秒" + (runner.dupFramesRemoved > 0 ? " · 抽除重帧 \(runner.dupFramesRemoved)" : "")
        }
        if runner.modeIsImageLike {
            return "输出 \(runner.outRes) · 已用时 \(String(format: "%.1f", runner.elapsed)) 秒"
        }
        return "输出 \(runner.outRes) · 已用 \(String(format: "%.0f", runner.elapsed)) 秒 · 剩余约 \(Int(runner.eta.rounded())) 秒"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(runner.stage).font(.headline).lineLimit(1)
                Spacer()
                Text("\(Int(runner.progress.rounded()))%").font(.headline.monospacedDigit())
            }
            ProgressView(value: min(100, max(0, runner.progress)), total: 100).tint(.primary)
            HStack {
                Text(statsText).font(.caption).foregroundColor(.secondary)
                Spacer()
            }
            if !runner.banner.isEmpty {
                Text(runner.banner)
                    .font(.caption.weight(.medium))
                    .foregroundColor(runner.bannerIsError ? Color.red : Color.green)
                    .textSelection(.enabled)
            }

            if isVideoDone {
                MacGlassSegBar(options: [MacSegOption(id: "out", title: "补帧后成片", value: "out"),
                                         MacSegOption(id: "orig", title: "原片", value: "orig"),
                                         MacSegOption(id: "compare", title: "静帧对比", value: "compare")],
                               selection: $resultPlayTab, minHeight: 26, fontSize: 12)
                    .frame(maxWidth: 340)

                if resultPlayTab == "out", let outU = runner.outputURL {
                    ZStack(alignment: .topLeading) {
                        MacLoopPlayerView(url: outU)
                        Text(String(format: "自动循环播放 · %.1f fps", runner.outputFPS))
                            .font(.caption2.weight(.semibold)).foregroundColor(.white)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Capsule().fill(Color.black.opacity(0.55)))
                            .padding(10)
                    }
                    .frame(height: 270)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else if resultPlayTab == "orig", let inU = runner.inputURL {
                    MacLoopPlayerView(url: inU)
                        .frame(height: 270)
                        .background(Color.black)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else {
                    BeforeAfterCompareView(orig: runner.origImage ?? origPlaceholder ?? runner.thumb,
                                           sr: runner.srImage, leftTitle: leftTitle, rightTitle: rightTitle, height: 240)
                }
            } else {
                MacGlassSegBar(options: [MacSegOption(id: "compare", title: "滑块对比", value: "compare"),
                                         MacSegOption(id: "detail", title: "局部细节", value: "detail")],
                               selection: $compareMode, minHeight: 26, fontSize: 12)
                    .frame(maxWidth: 280)

                BeforeAfterCompareView(orig: runner.origImage ?? origPlaceholder ?? runner.thumb,
                                       sr: runner.srImage,
                                       leftTitle: leftTitle, rightTitle: rightTitle,
                                       height: 240,
                                       initialZoom: compareMode == "detail" ? 2.0 : 1.0)
                    .id(compareMode)
            }

            if runner.outputURL != nil && !runner.isRunning {
                HStack(spacing: 10) {
                    Button("在访达中显示") { runner.revealInFinder() }.buttonStyle(MacPressStyle()).macGlassBtn(prominent: true)
                    Button("打开成品") { runner.openOutput() }.buttonStyle(MacPressStyle()).macGlassBtn()
                    Spacer()
                }
            }

            MacLogPanel(runner: runner)
        }
        .macGlassPanel()
        .onChange(of: runner.outputURL) { newVal in
            if newVal != nil { resultPlayTab = "out" }
        }
        .onChange(of: runner.inputURL) { _ in
            resultPlayTab = "compare"
        }
    }
}

private struct MacLoopPlayerView: NSViewRepresentable {
    let url: URL
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .none
        v.videoGravity = .resizeAspect
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.black.cgColor
        return v
    }
    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if context.coordinator.currentURL != url {
            context.coordinator.currentURL = url
            context.coordinator.play(url: url, on: nsView)
        }
    }
    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: Coordinator) {
        coordinator.stop()
    }
    final class Coordinator {
        var currentURL: URL? = nil
        private var player: AVPlayer? = nil
        private var obs: NSObjectProtocol? = nil
        func play(url: URL, on view: AVPlayerView) {
            stop()
            let item = AVPlayerItem(url: url)
            let p = AVPlayer(playerItem: item)
            p.actionAtItemEnd = .none
            view.player = p
            player = p
            obs = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak p] _ in
                p?.seek(to: .zero)
                p?.play()
            }
            p.play()
        }
        func stop() {
            if let o = obs { NotificationCenter.default.removeObserver(o); obs = nil }
            player?.pause()
            player = nil
        }
        deinit { stop() }
    }
}

private extension MacPythonTaskRunner {
    var modeIsImageLike: Bool { fps == 0 }
}

// MARK: - 补帧页（与 Android / iOS 补帧菜单对齐）

struct MacInterpView: View {
    @ObservedObject var videoVM: VideoSRViewModel
    @StateObject private var runner = MacPythonTaskRunner()

    @AppStorage("mac_int_mode") private var intMode: String = "fps"
    @AppStorage("mac_int_factor") private var factor: Int = 2
    @AppStorage("mac_int_target_fps") private var targetFPS: Double = 60
    @AppStorage("mac_int_motion") private var motionStrength: Double = 1.0
    @AppStorage("mac_int_profile") private var profile: Int = 1
    @AppStorage("mac_int_short_edge") private var shortEdgeOpt: Int = 0
    @AppStorage("mac_int_dur") private var durSec: Double = 0

    @State private var showFileImporter = false

    private let fpsChips = [60, 90, 120, 144, 240]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                MacPageHeader(subtitle: "补帧 · 光流运动补偿，支持 24–240fps 定帧率与 2–4× 倍率，成片内嵌循环播放")

                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("选择视频").font(.headline)
                        Spacer()
                        Text("完成后自动复制到桌面").font(.caption).foregroundColor(.secondary)
                    }
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.primary.opacity(0.04))
                            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(style: StrokeStyle(lineWidth: 1.2, dash: [6, 5])).foregroundColor(Color.primary.opacity(0.2)))
                        if let thumb = runner.thumb, runner.inputURL != nil {
                            HStack(spacing: 16) {
                                Image(nsImage: thumb).resizable().scaledToFit().frame(width: 150, height: 92).clipShape(RoundedRectangle(cornerRadius: 10))
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(runner.inputURL?.lastPathComponent ?? "").font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text(runner.inputFileSize).font(.caption).foregroundColor(.secondary)
                                    Text("支持 mp4 / mov / mkv / avi 等，也可直接拖入此处").font(.caption2).foregroundColor(.secondary)
                                }
                                Spacer()
                            }.padding(14)
                        } else {
                            VStack(spacing: 6) {
                                Image(systemName: "film.stack").font(.title2).foregroundColor(.secondary)
                                Text(runner.inputURL?.lastPathComponent ?? "拖入视频文件，或点击下方按钮选择").font(.subheadline).foregroundColor(.secondary)
                            }
                        }
                    }
                    .frame(minHeight: 118)
                    .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
                        guard let p = providers.first else { return false }
                        p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                            var u: URL? = nil
                            if let d = item as? Data { u = URL(dataRepresentation: d, relativeTo: nil) }
                            else if let s = item as? String { u = URL(string: s) }
                            if let url = u {
                                DispatchQueue.main.async { adoptVideo(url) }
                            }
                        }
                        return true
                    }

                    HStack(spacing: 10) {
                        Button(runner.inputURL == nil ? "选择视频" : "更换视频") { showFileImporter = true }
                            .buttonStyle(MacPressStyle()).macGlassBtn(prominent: true).disabled(runner.isRunning)
                        Spacer()
                    }
                }
                .macGlassPanel()

                MacRunnerProgressCard(runner: runner, leftTitle: "原片", rightTitle: "补帧后")

                VStack(alignment: .leading, spacing: 14) {
                    MacParamRow(title: "模式") {
                        MacGlassSegBar(options: [MacSegOption(id: "mult", title: "按倍率", value: "mult"),
                                                 MacSegOption(id: "fps", title: "定帧率", value: "fps")],
                                       selection: $intMode).disabled(runner.isRunning)
                    }

                    if intMode == "mult" {
                        MacParamRow(title: "倍率") {
                            MacGlassSegBar(options: [2, 3, 4].map { MacSegOption(id: String($0), title: "\($0)×", value: $0) },
                                           selection: $factor).disabled(runner.isRunning)
                        }
                    } else {
                        MacParamRow(title: "帧率") {
                            VStack(spacing: 6) {
                                GlassRangeSlider(value: $targetFPS, range: 24...240, step: 1).disabled(runner.isRunning)
                                MacGlassSegBar(options: fpsChips.map { MacSegOption(id: String($0), title: "\($0)fps", value: Double($0)) },
                                               selection: Binding(get: { (targetFPS / 1).rounded() == targetFPS ? Double(Int(targetFPS.rounded())) : -1 },
                                                                  set: { targetFPS = $0 }),
                                               minHeight: 24, fontSize: 11.5).disabled(runner.isRunning)
                            }
                        }
                    }

                    MacParamRow(title: "补偿") {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                GlassRangeSlider(value: $motionStrength, range: 0...1.5, step: 0.05).disabled(runner.isRunning)
                                Text("\(Int((motionStrength * 100).rounded()))%").font(.caption.weight(.semibold)).monospacedDigit().frame(width: 42, alignment: .trailing)
                            }
                            Text("0% 纯叠化防变形 · 100% 标准物理轨迹 · 150% 强化跟随").font(.caption2).foregroundColor(.secondary)
                        }
                    }

                    MacParamRow(title: "精度") {
                        MacGlassSegBar(options: [MacSegOption(id: "0", title: "极速", value: 0),
                                                 MacSegOption(id: "1", title: "均衡", value: 1),
                                                 MacSegOption(id: "2", title: "精细", value: 2)],
                                       selection: $profile).disabled(runner.isRunning)
                    }

                    MacParamRow(title: "画质") {
                        MacGlassSegBar(options: [MacSegOption(id: "0", title: "原生", value: 0),
                                                 MacSegOption(id: "720", title: "720P", value: 720),
                                                 MacSegOption(id: "1080", title: "1080P", value: 1080)],
                                       selection: $shortEdgeOpt).disabled(runner.isRunning)
                    }

                    MacParamRow(title: "范围") {
                        MacGlassSegBar(options: DurationOption.all.map { MacSegOption(id: $0.id, title: $0.title, value: $0.seconds) },
                                       selection: $durSec).disabled(runner.isRunning)
                    }
                }
                .macGlassPanel()

                HStack(spacing: 12) {
                    Button(runner.isRunning ? "停止补帧" : "开始补帧") {
                        if runner.isRunning { runner.cancel() } else { startInterp() }
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .buttonStyle(MacPressStyle())
                    .macGlassBtn(prominent: runner.inputURL != nil || runner.isRunning)
                    .disabled((runner.inputURL == nil) && !runner.isRunning)
                    .keyboardShortcut(.defaultAction)
                    Spacer()
                    Text("无损重封装原 AAC 音轨").font(.caption).foregroundColor(.secondary)
                }

            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(MacPageBackground())
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: MacImportTypes.video, allowsMultipleSelection: false) { res in
            if case .success(let urls) = res, let u = urls.first { adoptVideo(u) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .init("MacImportVideoURL"))) { note in
            if let u = note.object as? URL { adoptVideo(u) }
        }
        .onAppear { handleQA() }
    }

    private func adoptVideo(_ url: URL) {
        guard !runner.isRunning else { return }
        guard MacEngineSupport.videoExts.contains(url.pathExtension.lowercased()) else {
            runner.banner = "请拖入视频文件（mp4 / mov / mkv / avi 等）"; runner.bannerIsError = true
            return
        }
        runner.inputURL = url
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path), let sz = attrs[.size] as? Int64 {
            runner.inputFileSize = String(format: "%.1f MB", Double(sz) / 1024.0 / 1024.0)
        }
        runner.stage = "已就绪，点击开始补帧"
        runner.banner = ""
        runner.thumb = nil
        let urlCopy = url
        DispatchQueue.global(qos: .userInitiated).async {
            // AVFoundation 读取尺寸与帧率
            let asset = AVURLAsset(url: urlCopy)
            let dur = CMTimeGetSeconds(asset.duration)
            if let tr = asset.tracks(withMediaType: .video).first {
                let sz = tr.naturalSize.applying(tr.preferredTransform)
                let w = Int(abs(sz.width)), h = Int(abs(sz.height))
                let fps = tr.nominalFrameRate
                DispatchQueue.main.async {
                    self.runner.inputFileSize += String(format: " · %d×%d · %.1f fps · %.1f 秒", w, h, fps, dur)
                    self.runner.sourceW = w; self.runner.sourceH = h
                }
            }
            // 抽一帧做缩略图
            let thumbPath = FileManager.default.temporaryDirectory.appendingPathComponent("interp_thumb_\(UUID().uuidString.prefix(6)).jpg").path
            let task = Process()
            task.executableURL = URL(fileURLWithPath: MacEngineSupport.resolveFFmpeg())
            task.arguments = ["-y", "-v", "error", "-ss", "0.2", "-i", urlCopy.path, "-frames:v", "1", "-vf", "scale='min(640,iw)':-2", thumbPath]
            try? task.run(); task.waitUntilExit()
            if let img = NSImage(contentsOfFile: thumbPath) {
                DispatchQueue.main.async { self.runner.thumb = img }
            }
            try? FileManager.default.removeItem(atPath: thumbPath)
        }
    }

    private func modelArgs() -> [String] {
        // 补帧不加载 CoreML 模型，保持默认参数即可
        []
    }

    private func startInterp() {
        guard let input = runner.inputURL, !runner.isRunning else { return }
        var extra: [String] = ["--max-duration", String(durSec), "--motion-pct", String(motionStrength <= 0.01 ? 0.0 : motionStrength * 100.0), "--model-profile", String(profile)]
        var fpsTag = ""
        if intMode == "fps" {
            let tf = min(240, max(24, Int(targetFPS.rounded())))
            extra += ["--target-fps", String(tf), "--factor", "2"]
            fpsTag = "\(tf)"
        } else {
            extra += ["--target-fps", "0", "--factor", String(max(2, min(4, factor)))]
            fpsTag = "\(max(2, min(4, factor)))x"
        }
        extra += ["--out-short-edge", String(shortEdgeOpt)]
        runner.run(input: input, mode: "interp", extraArgs: extra, modelArgs: modelArgs(),
                   outSuffix: "补帧_\(fpsTag)", ext: "mp4")
    }

    private func handleQA() {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-testInterp"), i + 1 < args.count else { return }
        let u = URL(fileURLWithPath: args[i + 1])
        adoptVideo(u)
        if let fi = args.firstIndex(of: "-intFps"), fi + 1 < args.count, let v = Double(args[fi + 1]) { targetFPS = v; intMode = "fps" }
        if let di = args.firstIndex(of: "-intDur"), di + 1 < args.count, let v = Double(args[di + 1]) { durSec = v }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { startInterp() }
    }
}

// MARK: - 图片超分页（模型 + 倍率 + 画质档 + 锐度 + 无损 PNG）

struct MacImageSRView: View {
    @ObservedObject var videoVM: VideoSRViewModel
    @StateObject private var runner = MacPythonTaskRunner()

    @AppStorage("mac_img_scale_key") private var scaleKey: String = "2"
    @AppStorage("mac_img_custom_mult") private var customMult: Double = 1.5
    @AppStorage("mac_img_quality") private var imgQuality: String = "0"
    @AppStorage("mac_img_sharpness") private var sharpnessIdx: Int = 1
    @AppStorage("mac_img_model_id") private var modelId: String = "swinir-m-4x"

    @State private var showFileImporter = false
    @State private var origPreview: NSImage? = nil

    private var allModels: [SRModelOption] { videoVM.allModels }
    private var selectedModel: SRModelOption {
        allModels.first(where: { $0.id == modelId }) ?? allModels.first(where: { $0.id == "swinir-m-4x" }) ?? allModels[0]
    }

    private var currentMult: Double {
        if scaleKey == "custom" { return customMult }
        if scaleKey == "native" { return Double(selectedModel.scale) }
        return Double(scaleKey) ?? 2
    }

    private var footnoteText: String {
        let base: String
        if imgQuality != "0" {
            base = "画质档：输出短边 \(imgQuality)P（按目标短边换算倍率，模型超分后高质量缩放）"
        } else {
            base = scaleKey == "custom" ? "已启用自定义倍率：原图尺寸 × \(String(format: "%.2f", customMult))" : "拖动滑块即启用 1.0–4.0× 任意倍率（模型超分后高质量缩放）"
        }
        if let u = runner.inputURL {
            let sz = MacEngineSupport.originalImageSize(of: u)
            let m = imgQuality != "0" ? (Double(imgQuality) ?? 1080) / max(1, Double(min(sz.width, sz.height))) : currentMult
            let mp = (Double(sz.width) * m) * (Double(sz.height) * m) / 1e6
            if mp > 12 { return base + String(format: " · 提示：预计输出约 %.0fMP，大图超分耗时较长，按原设定输出", mp) }
        }
        return base
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                MacPageHeader(subtitle: "图片超分 · 原生尺寸 AI 超分 · 无损 PNG 输出")

                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("选择图片").font(.headline)
                        Spacer()
                        Text("支持 JPG / PNG / HEIC / WebP").font(.caption).foregroundColor(.secondary)
                    }
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.primary.opacity(0.04))
                            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(style: StrokeStyle(lineWidth: 1.2, dash: [6, 5])).foregroundColor(Color.primary.opacity(0.2)))
                        if let img = origPreview {
                            HStack(spacing: 16) {
                                Image(nsImage: img).resizable().scaledToFit().frame(maxWidth: 200, maxHeight: 120).clipShape(RoundedRectangle(cornerRadius: 10))
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(runner.inputURL?.lastPathComponent ?? "").font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text(runner.inputFileSize).font(.caption).foregroundColor(.secondary)
                                    Text("点「更换图片」或直接拖入新图片替换").font(.caption2).foregroundColor(.secondary)
                                }
                                Spacer()
                            }.padding(14)
                        } else {
                            VStack(spacing: 6) {
                                Image(systemName: "photo.on.rectangle.angled").font(.title2).foregroundColor(.secondary)
                                Text("拖入图片到此处，或点击下方按钮选择图片").font(.subheadline).foregroundColor(.secondary)
                            }
                        }
                    }
                    .frame(minHeight: 140)
                    .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
                        guard let p = providers.first else { return false }
                        p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                            var u: URL? = nil
                            if let d = item as? Data { u = URL(dataRepresentation: d, relativeTo: nil) }
                            else if let s = item as? String { u = URL(string: s) }
                            if let url = u { DispatchQueue.main.async { adoptImage(url) } }
                        }
                        return true
                    }
                    HStack(spacing: 10) {
                        Button(runner.inputURL == nil ? "选择图片" : "更换图片") { showFileImporter = true }
                            .buttonStyle(MacPressStyle()).macGlassBtn(prominent: true).disabled(runner.isRunning)
                        Spacer()
                    }
                }
                .macGlassPanel()

                MacRunnerProgressCard(runner: runner, origPlaceholder: origPreview, leftTitle: "原图", rightTitle: "AI 超分")

                VStack(alignment: .leading, spacing: 14) {
                    MacParamRow(title: "倍率") {
                        MacGlassSegBar(options: [MacSegOption(id: "2", title: "2×", value: "2"),
                                                 MacSegOption(id: "4", title: "4×", value: "4"),
                                                 MacSegOption(id: "custom", title: "自定义", value: "custom"),
                                                 MacSegOption(id: "native", title: "原生", value: "native")],
                                       selection: Binding(get: { scaleKey }, set: { scaleKey = $0; imgQuality = "0" })).disabled(runner.isRunning)
                    }

                    MacParamRow(title: "微调") {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                GlassRangeSlider(value: $customMult, range: 1.0...4.0, step: 0.05, onUserChange: {
                                    scaleKey = "custom"; imgQuality = "0"
                                }).disabled(runner.isRunning)
                                Text(String(format: "%.2f×", customMult)).font(.caption.weight(.semibold)).monospacedDigit().frame(width: 46, alignment: .trailing)
                            }
                            Text(footnoteText).font(.caption2).foregroundColor(.secondary)
                        }
                    }

                    MacParamRow(title: "画质") {
                        MacGlassSegBar(options: [MacSegOption(id: "0", title: "原生", value: "0"),
                                                 MacSegOption(id: "720", title: "720P", value: "720"),
                                                 MacSegOption(id: "1080", title: "1080P", value: "1080"),
                                                 MacSegOption(id: "1440", title: "2K", value: "1440"),
                                                 MacSegOption(id: "2160", title: "4K", value: "2160")],
                                       selection: $imgQuality).disabled(runner.isRunning)
                    }

                    MacParamRow(title: "锐度") {
                        MacGlassSegBar(options: [MacSegOption(id: "0", title: "自然", value: 0),
                                                 MacSegOption(id: "1", title: "均衡", value: 1),
                                                 MacSegOption(id: "2", title: "高锐", value: 2)],
                                       selection: $sharpnessIdx).disabled(runner.isRunning)
                    }

                    MacParamRow(title: "模型") {
                        HStack(spacing: 8) {
                            Menu {
                                ForEach(allModels) { m in
                                    Button {
                                        modelId = m.id
                                    } label: {
                                        Text("\(m.title)（\(m.scaleLabel)）")
                                    }
                                }
                            } label: {
                                HStack {
                                    Text(selectedModel.title).font(.caption.weight(.semibold)).lineLimit(1)
                                    Spacer()
                                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 10)).foregroundColor(.secondary)
                                }
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(Capsule().fill(Color.primary.opacity(0.06)))
                                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.8))
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .disabled(runner.isRunning)
                            Text(selectedModel.badge).font(.caption2).foregroundColor(.secondary)
                        }
                    }
                    Text(selectedModel.detail).font(.caption2).foregroundColor(.secondary)
                }
                .macGlassPanel()

                HStack(spacing: 12) {
                    Button(runner.isRunning ? "停止超分" : "开始图片超分") {
                        if runner.isRunning { runner.cancel() } else { startImageSR() }
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .buttonStyle(MacPressStyle())
                    .macGlassBtn(prominent: runner.inputURL != nil || runner.isRunning)
                    .disabled(runner.inputURL == nil && !runner.isRunning)
                    Spacer()
                    Text("输出无损 PNG · 自动存桌面").font(.caption).foregroundColor(.secondary)
                }

            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(MacPageBackground())
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: MacImportTypes.image, allowsMultipleSelection: false) { res in
            if case .success(let urls) = res, let u = urls.first { adoptImage(u) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .init("MacImportImageURL"))) { note in
            if let u = note.object as? URL { adoptImage(u) }
        }
        .onAppear {
            if videoVM.customModels.isEmpty { videoVM.loadCustomModels() }
            handleQA()
        }
    }

    private func adoptImage(_ url: URL) {
        guard !runner.isRunning else { return }
        let ext = url.pathExtension.lowercased()
        guard MacEngineSupport.imageExts.contains(ext) || NSImage(contentsOf: url) != nil else {
            runner.banner = "图片超分仅支持图片文件（JPG / PNG / HEIC / WebP 等），不支持视频"
            runner.bannerIsError = true
            return
        }
        if MacEngineSupport.videoExts.contains(ext) {
            runner.banner = "请拖入图片（视频请前往「超分辨率」或「补帧」菜单）"
            runner.bannerIsError = true
            return
        }
        runner.inputURL = url
        UserDefaults.standard.set(url.deletingPathExtension().lastPathComponent, forKey: "mac_last_img_name")
        UserDefaults.standard.set(url.path, forKey: "mac_last_image_path")
        let sz = MacEngineSupport.originalImageSize(of: url)
        runner.sourceW = Int(sz.width); runner.sourceH = Int(sz.height)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path), let b = attrs[.size] as? Int64 {
            runner.inputFileSize = "\(Int(sz.width))×\(Int(sz.height)) · \(String(format: "%.2f", Double(b) / 1024.0 / 1024.0)) MB"
        } else {
            runner.inputFileSize = "\(Int(sz.width))×\(Int(sz.height))"
        }
        origPreview = MacEngineSupport.loadThumb(of: url, maxSide: 1000)
        runner.thumb = origPreview
        runner.stage = "已就绪，点击开始图片超分"
        runner.banner = ""
        runner.srImage = nil
        runner.outputURL = nil
    }

    private func startImageSR() {
        guard let input = runner.inputURL, !runner.isRunning else { return }
        UserDefaults.standard.set(input.deletingPathExtension().lastPathComponent, forKey: "mac_last_img_name")
        let spec = selectedModel
        var modelArgs = ["--model", spec.id]
        if let cp = spec.customPath {
            modelArgs += ["--model-path", cp, "--model-scale", String(spec.scale),
                          "--model-tile", String(spec.tile), "--model-label", spec.title]
            if !spec.inKey.isEmpty { modelArgs += ["--in-key", spec.inKey] }
            if !spec.outKey.isEmpty { modelArgs += ["--out-key", spec.outKey] }
        }
        let soft = [0.65, 0.35, 0.0][max(0, min(2, sharpnessIdx))]
        var extra: [String] = ["--softening", String(soft), "--preview-interval", "4"]
        var tag = ""
        if imgQuality != "0", let q = Int(imgQuality), q > 0 {
            extra += ["--out-short-edge", String(q), "--out-mult", "0"]
            tag = "图片超分_短边\(q)P"
        } else if scaleKey == "native" {
            extra += ["--out-short-edge", "0", "--out-mult", "0"]
            tag = "图片超分_原生"
        } else {
            let m = currentMult
            extra += ["--out-short-edge", "0", "--out-mult", String(m)]
            tag = "图片超分_\(String(format: "%.2g", m))x"
        }

        // AppKit 原生解码并矫正 EXIF 方向导出标准 PNG（兼容 HEIC/WebP 与手机旋转照片）
        DispatchQueue.global(qos: .userInitiated).async {
            let norm = MacEngineSupport.normalizedPNG(from: input) ?? input
            DispatchQueue.main.async {
                if norm != input { runner.registerTempInput(norm) }
                runner.run(input: norm, mode: "image", extraArgs: extra, modelArgs: modelArgs, outSuffix: tag, ext: "png")
            }
        }
    }

    private func handleQA() {
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-testImage"), i + 1 < args.count {
            let u = URL(fileURLWithPath: args[i + 1])
            adoptImage(u)
            if let si = args.firstIndex(of: "-scaleKey"), si + 1 < args.count { scaleKey = args[si + 1]; imgQuality = "0" }
            if let ci = args.firstIndex(of: "-customMult"), ci + 1 < args.count, let cm = Double(args[ci + 1]) { customMult = cm; scaleKey = "custom"; imgQuality = "0" }
            if let qi = args.firstIndex(of: "-imgQuality"), qi + 1 < args.count { imgQuality = args[qi + 1] }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { startImageSR() }
        }
    }
}

// MARK: - 设置页（外观、推理模式、模型、解锁 Pro 彩蛋、关于）

struct MacSettingsView: View {
    @ObservedObject var videoVM: VideoSRViewModel
    @AppStorage("mac_appearance_mode") private var appearanceMode: Int = 0
    @AppStorage("mac_low_power_ui") private var lowPowerUI: Bool = false
    @AppStorage("pro_unlocked") private var proUnlocked: Bool = false
    @AppStorage("mac_cpu_only") private var cpuOnly: Bool = false

    @State private var showProSheet = false

    private var versionDisplayText: String {
        let name = proUnlocked ? "ZHYRsPro" : "ZHYRS"
        let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.3.4"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "10"
        return name + " " + ver + " (" + build + ")"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                MacPageHeader(subtitle: "设置 · 外观、推理模式与版本信息")

                VStack(alignment: .leading, spacing: 12) {
                    Text("外观模式").font(.headline)
                    MacGlassSegBar(options: [MacSegOption(id: "0", title: "跟随系统", value: 0),
                                             MacSegOption(id: "1", title: "浅色", value: 1),
                                             MacSegOption(id: "2", title: "深色", value: 2)],
                                   selection: $appearanceMode)
                    Toggle("液态玻璃省电模式（关闭折射动效以减少 GPU 开销）", isOn: $lowPowerUI).font(.caption).tint(.primary)
                }.macGlassPanel()

                VStack(alignment: .leading, spacing: 12) {
                    Text("推理模式").font(.headline)
                    MacGlassSegBar(options: [MacSegOption(id: "0", title: "硬件加速（ANE / GPU）", value: false),
                                             MacSegOption(id: "1", title: "稳定 CPU", value: true)],
                                   selection: $cpuOnly)
                    Text(cpuOnly ? "已开启稳定 CPU 模式：遇到个别设备 CoreML 编译异常时可保持稳定运行。" : "默认使用 Apple 神经网络引擎（ANE）/ GPU 加速推理，速度最快。")
                        .font(.caption2).foregroundColor(.secondary)
                }.macGlassPanel()

                VStack(alignment: .leading, spacing: 10) {
                    Text("自定义模型").font(.headline)
                    Text("已导入 \(videoVM.customModels.count) 个外部模型（支持 .mlpackage / .mlmodelc / .zip）").font(.caption).foregroundColor(.secondary)
                    HStack(spacing: 10) {
                        Button("导入外部模型") { videoVM.importModelPanel() }.buttonStyle(MacPressStyle()).macGlassBtn().disabled(videoVM.isImportingModel)
                        Button("打开模型目录") { NSWorkspace.shared.open(videoVM.customModelsDir) }.buttonStyle(MacPressStyle()).macGlassBtn()
                    }
                }.macGlassPanel()

                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(proUnlocked ? "ZHYRsPro 会员已解锁 ✨" : "ZHYRS Pro 会员").font(.headline)
                            Text(proUnlocked ? "尊贵的 Pro 用户，感谢白嫖！软件名与品牌字均已变为 ZHYRsPro。" : "解锁更强画质（心理作用）与更尊贵的名字").font(.caption).foregroundColor(.secondary)
                        }
                        Spacer()
                        Button(proUnlocked ? "重播彩蛋" : "解锁 Pro") { showProSheet = true }
                            .buttonStyle(MacPressStyle())
                            .macGlassBtn(prominent: !proUnlocked)
                    }
                }.macGlassPanel()

                VStack(alignment: .leading, spacing: 8) {
                    HStack { Text("版本").foregroundColor(.secondary); Spacer(); Text(versionDisplayText).monospacedDigit() }
                    HStack { Text("推理引擎").foregroundColor(.secondary); Spacer(); Text("CoreML + Apple Neural Engine（完全本地离线）") }
                    HStack { Text("媒体封装").foregroundColor(.secondary); Spacer(); Text("内置便携 ffmpeg").lineLimit(1) }
                    HStack { Text("输出位置").foregroundColor(.secondary); Spacer(); Text("完成后自动复制到桌面") }
                }
                .font(.caption)
                .macGlassPanel()

                Spacer(minLength: 10)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(MacPageBackground())
        .onAppear { videoVM.loadCustomModels() }
        .sheet(isPresented: $showProSheet) { MacProPrankSheet() }
    }
}

struct MacProPrankSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("pro_unlocked") private var proUnlocked: Bool = false
    @State private var phase = 0
    @State private var payStep = 0
    @State private var progress = 0.08

    private let payMessages = [
        "正在连接收银台…",
        "正在核对你的钱包余额…",
        "余额查询结果：¥0.00",
        "正在尝试刷老板的脸…",
        "刷脸失败，老板正在开会…"
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if phase == 0 {
                Text("开通 ZHYRS Pro").font(.title3.weight(.bold))
                VStack(alignment: .leading, spacing: 5) {
                    Text("· 超分画质肉眼可见地变强").font(.subheadline)
                    Text("· 补帧丝滑到隔壁小孩馋哭").font(.subheadline)
                    Text("· 专属尊贵感（心理作用为主）").font(.subheadline)
                }
                HStack {
                    Text("原价 ¥648.00/年").strikethrough().foregroundColor(.secondary).font(.subheadline)
                    Spacer()
                    Text("限时 ¥0.00").font(.headline).foregroundColor(.primary)
                }
                HStack(spacing: 10) {
                    Button("再看看") { dismiss() }.buttonStyle(MacPressStyle()).macGlassBtn().frame(maxWidth: .infinity)
                    Button("立即开通（¥0）") { startFakePay() }.buttonStyle(MacPressStyle()).macGlassBtn(prominent: true).frame(maxWidth: .infinity)
                }
            } else if phase == 1 {
                Text("正在安全支付…").font(.title3.weight(.bold))
                Text(payMessages[min(payStep, payMessages.count - 1)]).font(.subheadline)
                ProgressView(value: progress).tint(.primary)
            } else {
                Text("😜 哈哈，骗你的！").font(.title3.weight(.bold))
                Text("其实根本不用付钱，PRO 已经悄悄帮你自动解锁啦！\n软件名也已升级为 ZHYRsPro，尽情白嫖吧 ✨")
                    .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                Button("老板大气！") { dismiss() }.buttonStyle(MacPressStyle()).macGlassBtn(prominent: true).frame(maxWidth: .infinity)
            }
        }
        .padding(24)
        .frame(width: 420)
    }

    private func startFakePay() {
        phase = 1
        payStep = 0
        progress = 0.1
        Task { @MainActor in
            for i in 0..<payMessages.count {
                try? await Task.sleep(nanoseconds: 460_000_000)
                if Task.isCancelled { return }
                payStep = i + 1
                progress = Double(15 + i * 20) / 100.0
            }
            proUnlocked = true
            UserDefaults.standard.synchronize()
            for w in NSApp.windows { w.title = "ZHYRsPro" }
            phase = 2
        }
    }
}


struct MacComboSRView: View {
    @ObservedObject var videoVM: VideoSRViewModel
    @StateObject private var runner = MacPythonTaskRunner()
    @AppStorage("mac_combo_model") private var modelID = "general-4x"
    @AppStorage("mac_combo_shortedge") private var shortEdgeOpt = 1080
    @AppStorage("mac_combo_fpsmode") private var intMode = "fps"

    @State private var sharpnessIdx = 1
    @State private var factor = 2
    @State private var targetFPS: Double = 60
    @State private var motionStrength: Double = 1.0
    @State private var profile = 1
    @State private var durSec: Double = 3
    @State private var showFileImporter = false
    @State private var dropTargeted = false

    private var models: [SRModelOption] { videoVM.allModels.isEmpty ? SRModelOption.all : videoVM.allModels }
    private var selectedModel: SRModelOption {
        models.first(where: { $0.id == modelID }) ?? SRModelOption.all.first(where: { $0.id == "general-4x" }) ?? models[0]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                MacPageHeader(subtitle: "补帧超分辨率：先逐帧 AI 超分到目标分辨率，再光流补帧；单次编码，原音轨无损保留")

                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        Button("选择视频…") { showFileImporter = true }
                            .buttonStyle(MacPressStyle())
                            .macGlassBtn(prominent: false)
                        Text(runner.inputURL?.lastPathComponent ?? "拖拽或选择视频文件（支持 mp4 / mov / mkv 等）")
                            .font(.system(size: 12)).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if let input = runner.inputURL {
                            Text("目标超分 " + (shortEdgeOpt > 0 ? "\(shortEdgeOpt)P" : "原生倍率"))
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(style: StrokeStyle(lineWidth: 1.2, dash: [6, 4]))
                            .foregroundColor(dropTargeted ? Color.primary : Color.primary.opacity(0.12))
                    )
                    .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                        guard let p = providers.first else { return false }
                        _ = p.loadObject(ofClass: NSURL.self) { obj, _ in
                            if let url = obj as? URL { DispatchQueue.main.async { adoptVideo(url) } }
                        }
                        return true
                    }
                }
                .macGlassPanel()

                MacRunnerProgressCard(runner: runner, leftTitle: "原片", rightTitle: "超分后")

                VStack(alignment: .leading, spacing: 10) {
                    MacParamRow(title: "超分模型") {
                        Picker("", selection: $modelID) {
                            ForEach(models, id: \.id) { m in Text(m.title).tag(m.id) }
                        }
                        .labelsHidden().frame(maxWidth: 300).disabled(runner.isRunning)
                        Spacer()
                    }
                    MacParamRow(title: "输出画质") {
                        MacGlassSegBar(options: [MacSegOption(id: "native", title: "原生倍率", value: 0),
                                                 MacSegOption(id: "720", title: "720P", value: 720),
                                                 MacSegOption(id: "1080", title: "1080P", value: 1080),
                                                 MacSegOption(id: "1440", title: "2K", value: 1440),
                                                 MacSegOption(id: "2160", title: "4K", value: 2160)],
                                       selection: $shortEdgeOpt).disabled(runner.isRunning)
                    }
                    MacParamRow(title: "锐度") {
                        MacGlassSegBar(options: [MacSegOption(id: "n", title: "自然", value: 0),
                                                 MacSegOption(id: "b", title: "均衡", value: 1),
                                                 MacSegOption(id: "h", title: "高锐", value: 2)],
                                       selection: $sharpnessIdx).disabled(runner.isRunning)
                    }
                }
                .macGlassPanel()

                VStack(alignment: .leading, spacing: 10) {
                    MacParamRow(title: "补帧方式") {
                        MacGlassSegBar(options: [MacSegOption(id: "mult", title: "按倍率", value: "mult"),
                                                 MacSegOption(id: "fps", title: "定帧率", value: "fps")],
                                       selection: $intMode).disabled(runner.isRunning)
                    }
                    if intMode == "mult" {
                        MacParamRow(title: "补帧倍率") {
                            MacGlassSegBar(options: [2, 3, 4].map { MacSegOption(id: "\($0)x", title: "\($0)×", value: $0) },
                                           selection: $factor).disabled(runner.isRunning)
                        }
                    } else {
                        MacParamRow(title: "目标帧率") {
                            HStack {
                                GlassRangeSlider(value: $targetFPS, range: 24...240, step: 1).disabled(runner.isRunning)
                                Text("\(Int(targetFPS)) fps").font(.system(size: 12, design: .rounded).weight(.semibold)).frame(width: 58)
                            }
                        }
                        MacParamRow(title: "快捷") {
                            MacGlassSegBar(options: [60, 90, 120, 144, 240].map { MacSegOption(id: "\($0)", title: "\($0)fps", value: Double($0)) },
                                           selection: Binding(get: { targetFPS }, set: { targetFPS = $0 })).disabled(runner.isRunning)
                        }
                    }
                    MacParamRow(title: "补偿强度") {
                        HStack {
                            GlassRangeSlider(value: $motionStrength, range: 0...1.5, step: 0.05).disabled(runner.isRunning)
                            Text("\(Int((motionStrength * 100).rounded()))%").font(.system(size: 12, design: .rounded)).frame(width: 46)
                        }
                    }
                    MacParamRow(title: "光流精度") {
                        MacGlassSegBar(options: [MacSegOption(id: "0", title: "极速", value: 0),
                                                 MacSegOption(id: "1", title: "均衡", value: 1),
                                                 MacSegOption(id: "2", title: "精细", value: 2)],
                                       selection: $profile).disabled(runner.isRunning)
                    }
                    MacParamRow(title: "处理范围") {
                        MacGlassSegBar(options: DurationOption.all.map { MacSegOption(id: $0.id, title: $0.title, value: $0.seconds) },
                                       selection: $durSec).disabled(runner.isRunning)
                    }
                }
                .macGlassPanel()

                HStack(spacing: 12) {
                    Button(runner.isRunning ? "停止补帧超分" : "开始一键补帧超分") {
                        if runner.isRunning { runner.cancel() } else { startCombo() }
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .buttonStyle(MacPressStyle())
                    .macGlassBtn(prominent: runner.inputURL != nil || runner.isRunning)
                    .disabled((runner.inputURL == nil) && !runner.isRunning)
                    .keyboardShortcut(.defaultAction)
                    Spacer()
                    Text("AI 超分 + 光流补帧一次完成").font(.caption).foregroundColor(.secondary)
                }

            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(MacPageBackground())
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: MacImportTypes.video, allowsMultipleSelection: false) { res in
            if case .success(let urls) = res, let u = urls.first { adoptVideo(u) }
        }
        .onAppear { handleQA() }
    }

    private func adoptVideo(_ url: URL) {
        guard !runner.isRunning else { return }
        guard MacEngineSupport.videoExts.contains(url.pathExtension.lowercased()) else {
            runner.banner = "请拖入视频文件（mp4 / mov / mkv / avi 等）"; runner.bannerIsError = true
            return
        }
        runner.inputURL = url
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path), let sz = attrs[.size] as? Int64 {
            runner.inputFileSize = String(format: "%.1f MB", Double(sz) / 1024.0 / 1024.0)
        }
        runner.stage = "已就绪，点击开始补帧超分"
        runner.banner = ""; runner.thumb = nil; runner.origImage = nil; runner.srImage = nil; runner.outputURL = nil
        let urlCopy = url
        DispatchQueue.global(qos: .userInitiated).async {
            let asset = AVURLAsset(url: urlCopy)
            let dur = CMTimeGetSeconds(asset.duration)
            if let tr = asset.tracks(withMediaType: .video).first {
                let sz = tr.naturalSize.applying(tr.preferredTransform)
                let w = Int(abs(sz.width)), h = Int(abs(sz.height))
                let fps = tr.nominalFrameRate
                DispatchQueue.main.async {
                    self.runner.inputFileSize += String(format: " · %d×%d · %.1f fps · %.1f 秒", w, h, fps, dur)
                    self.runner.sourceW = w; self.runner.sourceH = h
                }
            }
            let thumbPath = FileManager.default.temporaryDirectory.appendingPathComponent("combo_thumb_\(UUID().uuidString.prefix(6)).jpg").path
            let task = Process()
            task.executableURL = URL(fileURLWithPath: MacEngineSupport.resolveFFmpeg())
            task.arguments = ["-y", "-v", "error", "-ss", "0.2", "-i", urlCopy.path, "-frames:v", "1", "-vf", "scale='min(640,iw)':-2", thumbPath]
            try? task.run(); task.waitUntilExit()
            if let img = NSImage(contentsOfFile: thumbPath) { DispatchQueue.main.async { self.runner.thumb = img } }
            try? FileManager.default.removeItem(atPath: thumbPath)
        }
    }

    private func modelArgs() -> [String] {
        let spec = selectedModel
        var modelArgs = ["--model", spec.id]
        if let cp = spec.customPath {
            modelArgs += ["--model-path", cp, "--model-scale", String(spec.scale),
                          "--model-tile", String(spec.tile), "--model-label", spec.title]
            if !spec.inKey.isEmpty { modelArgs += ["--in-key", spec.inKey] }
            if !spec.outKey.isEmpty { modelArgs += ["--out-key", spec.outKey] }
        }
        return modelArgs
    }

    private func startCombo() {
        guard let input = runner.inputURL, !runner.isRunning else { return }
        let soft = [0.65, 0.35, 0.0][max(0, min(2, sharpnessIdx))]
        var extra: [String] = ["--max-duration", String(durSec), "--motion-pct", String(motionStrength <= 0.01 ? 0.0 : motionStrength * 100.0),
                               "--model-profile", String(profile), "--out-short-edge", String(shortEdgeOpt), "--softening", String(soft)]
        var fpsTag = ""
        if intMode == "fps" {
            let tf = min(240, max(24, Int(targetFPS.rounded())))
            extra += ["--target-fps", String(tf), "--factor", "2"]
            fpsTag = "\(tf)fps"
        } else {
            extra += ["--target-fps", "0", "--factor", String(max(2, min(4, factor)))]
            fpsTag = "\(max(2, min(4, factor)))x"
        }
        runner.run(input: input, mode: "combo", extraArgs: extra, modelArgs: modelArgs(),
                   outSuffix: "补帧超分_\(fpsTag)", ext: "mp4")
    }

    private func handleQA() {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-testCombo"), i + 1 < args.count else { return }
        let u = URL(fileURLWithPath: args[i + 1])
        adoptVideo(u)
        if let si = args.firstIndex(of: "-comboShortEdge"), si + 1 < args.count, let v = Int(args[si + 1]) { shortEdgeOpt = v }
        if let fi = args.firstIndex(of: "-comboFps"), fi + 1 < args.count, let v = Double(args[fi + 1]) { targetFPS = v; intMode = "fps" }
        if let di = args.firstIndex(of: "-comboDur"), di + 1 < args.count, let v = Double(args[di + 1]) { durSec = v }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { if !runner.isRunning { startCombo() } }
    }
}

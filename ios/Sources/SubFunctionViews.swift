import SwiftUI
import Vision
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
            let ext = received.file.pathExtension.lowercased()
            let videoExts: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "webm", "3gp"]
            if videoExts.contains(ext) { throw ImageUpscaleError.notImage }
            // 先移动（而非复制）到持久目录；真正的图片内容校验在后台解码预览时做一次
            let dst = try MediaStorage.storeTransferredFile(
                received.file, folderName: "ImageInput", prefix: "picked", defaultExt: ext.isEmpty ? "png" : ext
            )
            return PickedPhoto(url: dst)
        }
    }
}

struct MaterialZoomSheet: View {
    let image: UIImage?
    private func clampedSheetOffset(_ off: CGSize, in size: CGSize, imageSize: CGSize, at zoom: CGFloat) -> CGSize {
        guard size.width > 1, size.height > 1, imageSize.width > 1 else { return .zero }
        let a = imageSize.width / imageSize.height, ba = size.width / size.height
        let f: CGSize = a > ba ? CGSize(width: size.width, height: size.width / a) : CGSize(width: size.height * a, height: size.height)
        let mx = max(0, (f.width * zoom - size.width) / 2), my = max(0, (f.height * zoom - size.height) / 2)
        return CGSize(width: min(mx, max(-mx, off.width)), height: min(my, max(-my, off.height)))
    }
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1.0
    @State private var baseScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image = image {
                    GeometryReader { geo in
                        Image(uiImage: image)
                            .resizable().scaledToFit()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .scaleEffect(scale)
                            .offset(offset)
                            .onChange(of: scale) { _, ns in
                                offset = clampedSheetOffset(offset, in: geo.size, imageSize: image.size, at: ns)
                                baseOffset = offset
                            }
                            .simultaneousGesture(
                                MagnificationGesture()
                                    .onChanged { v in
                                        let ns = min(8, max(1, baseScale * v))
                                        scale = ns
                                    }
                                    .onEnded { _ in
                                        withAnimation(VSRAnim.snappy) {
                                            if scale <= 1.02 { scale = 1; baseScale = 1; offset = .zero; baseOffset = .zero }
                                            else {
                                                baseScale = scale
                                                offset = clampedSheetOffset(offset, in: geo.size, imageSize: image.size, at: scale)
                                                baseOffset = offset
                                            }
                                        }
                                    }
                            )
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 2)
                                    .onChanged { v in
                                        guard scale > 1.01 else { return }
                                        let raw = CGSize(width: baseOffset.width + v.translation.width, height: baseOffset.height + v.translation.height)
                                        offset = clampedSheetOffset(raw, in: geo.size, imageSize: image.size, at: scale)
                                    }
                                    .onEnded { _ in baseOffset = offset }
                            )
                            .onTapGesture(count: 2) {
                                withAnimation(VSRAnim.snappy) {
                                    if scale > 1.05 { scale = 1; baseScale = 1; offset = .zero; baseOffset = .zero }
                                    else { scale = 2.5; baseScale = 2.5; offset = .zero; baseOffset = .zero }
                                }
                            }
                    }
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

private struct MainTabLiquidGlassMod: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        } else {
            content
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6))
        }
    }
}

struct MainTabView: View {
    @StateObject private var sharedVM = VideoSRViewModel()
    @AppStorage("vsr_appearance_mode") private var appearanceMode: Int = 0
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab: Int = {
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: "-tab"), i + 1 < a.count, let v = Int(a[i + 1]) { return v }
        return 0
    }()

    private var scheme: ColorScheme? { appearanceMode == 1 ? .light : (appearanceMode == 2 ? .dark : nil) }
    @Namespace private var mainTabNS
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false
    @State private var barDragCenterX: CGFloat? = nil
    @available(iOS 26.0, *)
    private var liquidTabBarHStack: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width - 28)
            let stride = (w - 8) / 5 + 4
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 4) {
                    ForEach(0..<5, id: \.self) { idx in
                        let sel = selectedTab == idx
                        Button {
                            withAnimation(.spring(response: 0.44, dampingFraction: 0.68)) { selectedTab = idx }
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: tabSpecs[idx].1)
                                    .font(.system(size: 16, weight: .semibold))
                                Text(tabSpecs[idx].0).font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundColor(sel ? Color.primary : Color.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .padding(.horizontal, 2)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(CleanPressStyle())
                        .modifier(IOSLiquidLensMod(selected: sel && barDragCenterX == nil, ns: mainTabNS, lensID: "iosBottomLiquidLens"))
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if let dx = barDragCenterX {
                    GlassLensView()
                        .frame(width: stride - 6, height: 52)
                        .offset(x: dx - (stride - 6) / 2, y: 5)
                        .allowsHitTesting(false)
                }
            }
            .simultaneousGesture(bottomLongPressDrag(stride: stride))
            .highPriorityGesture(bottomDirectDrag(stride: stride))
        }
        .frame(height: 68)
        .padding(5)
        .modifier(MainTabLiquidGlassMod())
        .shadow(color: Color.black.opacity(0.08), radius: 14, y: 4)
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
    }

    private var tabBarBody: some View {
        Group {
            if #available(iOS 26.0, *), !lowPowerUI {
                liquidTabBarHStack
            } else {
                tabBarHStack
            }
        }
    }

    private var tabBarHStack: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width - 28)
            let stride = (w - 12) / 5 + 4
            HStack(spacing: 4) {
                ForEach(0..<5, id: \.self) { idx in
                    let sel = selectedTab == idx
                    Button {
                        withAnimation(VSRAnim.bouncy) { selectedTab = idx }
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: tabSpecs[idx].1)
                                .font(.system(size: 16, weight: .semibold))
                            Text(tabSpecs[idx].0).font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundColor(sel ? .primary : .secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(CleanPressStyle())
                }
            }
            .overlay(alignment: .topLeading) {
                if let dx = barDragCenterX {
                    GlassLensView()
                        .frame(width: stride - 4, height: 54)
                        .offset(x: dx - (stride - 4) / 2, y: 6)
                        .allowsHitTesting(false)
                } else {
                    GlassLensView()
                        .frame(width: stride - 4, height: 54)
                        .offset(x: 6 + CGFloat(selectedTab) * stride, y: 6)
                        .allowsHitTesting(false)
                        .animation(VSRAnim.bouncy, value: selectedTab)
                }
            }
            .simultaneousGesture(bottomLongPressDrag(stride: stride))
            .highPriorityGesture(bottomDirectDrag(stride: stride))
        }
        .frame(height: 68)
        .padding(6)
        .modifier(MainTabLiquidGlassMod())
        .shadow(color: Color.black.opacity(0.08), radius: 14, y: 4)
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
    }

    private func updateBottomDrag(x: CGFloat, stride: CGFloat) {
        let cx0 = 6 + (stride - 4) / 2
        barDragCenterX = max(cx0, min(cx0 + 4 * stride, x))
        let idx = max(0, min(4, Int(((x - 6) / max(1, stride)).rounded(.down))))
        if idx != selectedTab {
            withAnimation(VSRAnim.bouncy) { selectedTab = idx }
        }
    }

    private func finishBottomDrag() {
        guard barDragCenterX != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            withAnimation(VSRAnim.bouncy) { barDragCenterX = nil }
        }
    }

    private func bottomLongPressDrag(stride: CGFloat) -> some Gesture {
        LongPressGesture(minimumDuration: 0.2).sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .local))
            .onChanged { val in
                if case .second(true, let opt) = val, let d = opt {
                    updateBottomDrag(x: d.location.x, stride: stride)
                }
            }
            .onEnded { _ in finishBottomDrag() }
    }

    private func bottomDirectDrag(stride: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 14, coordinateSpace: .local)
            .onChanged { g in
                if abs(g.translation.width) > 8 { updateBottomDrag(x: g.location.x, stride: stride) }
            }
            .onEnded { _ in finishBottomDrag() }
    }

    private let tabSpecs: [(String, String)] = [
        ("超分辨率", "sparkles"), ("补帧", "forward.frame"), ("图片超分", "photo"), ("补帧超分", "wand.and.stars"), ("设置", "gearshape")
    ]

    @ViewBuilder private func tabPage<C: View>(_ tag: Int, @ViewBuilder content: () -> C) -> some View {
        let active = selectedTab == tag
        content()
            .opacity(active ? 1 : 0)
            .scaleEffect(active ? 1.0 : 0.93)
            .offset(y: active ? 0 : 22)
            .allowsHitTesting(active)
            .accessibilityHidden(!active)
            .zIndex(active ? 1 : 0)
            .animation(VSRAnim.tabSwitch, value: selectedTab)
    }

    var body: some View {
        ZStack {
            tabPage(0) { CleanSRView(vm: sharedVM) }
            tabPage(1) { InterpolationTabView(sharedVM: sharedVM, selectedTab: $selectedTab) }
            tabPage(2) { ImageUpscaleTabView(sharedVM: sharedVM) }
            tabPage(3) { ComboTabView(sharedVM: sharedVM) }
            tabPage(4) { SettingsTabView(sharedVM: sharedVM, selectedTab: $selectedTab) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { tabBarBody }
        .tint(.primary)
        .preferredColorScheme(scheme)
        .task {
            // 异步准备自定义模型索引后恢复素材；只执行一次，切页/回前台绝不重新覆盖运行中的状态
            await sharedVM.restoreOnLaunch()
            if await VSRReleaseSelfTest.runIfRequested() { return }
            // 调试/验收参数：-cleanImport <视频路径> 仅导入素材；-cleanAutoTest <视频路径> 自动跑超分并验证完整视频与滑块输出
            let launchArgs = ProcessInfo.processInfo.arguments
            let importFlag = launchArgs.contains("-cleanImport") ? "-cleanImport" : (launchArgs.contains("-cleanAutoTest") ? "-cleanAutoTest" : nil)
            if let flag = importFlag, let fi = launchArgs.firstIndex(of: flag), fi + 1 < launchArgs.count {
                let u = URL(fileURLWithPath: launchArgs[fi + 1])
                if let ri = launchArgs.firstIndex(of: "-resShort"), ri + 1 < launchArgs.count, let r = Int(launchArgs[ri + 1]) {
                    sharedVM.setTargetShortEdge(r)
                }
                sharedVM.setInput(u)
                if flag == "-cleanAutoTest" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        if !sharedVM.isRunning { Task { await sharedVM.runCleanVerification(input: u) } }
                    }
                }
            }
            // 自动化测试参数（与 -tab 一致）：显式传入 -autostart 时自动开始超分
            if ProcessInfo.processInfo.arguments.contains("-autostart"), sharedVM.inputURL != nil, !sharedVM.isRunning {
                sharedVM.start()
            }
        }
        .onOpenURL { url in
            guard url.scheme == "zhyrs" else { return }
            var kind = url.lastPathComponent
            if url.host == "task" {
                kind = url.lastPathComponent.isEmpty ? (TaskLifecycleCenter.shared.activeKind ?? "sr") : url.lastPathComponent
            }
            let idx = TaskLifecycleCenter.shared.tabIndex(for: kind)
            withAnimation(VSRAnim.bouncy) { selectedTab = idx }
        }
        .onChange(of: scenePhase) { _, phase in
            // 点灵动岛/切后台再回来只恢复界面，不重置任务、不重设素材、不重开任务
            if phase == .active { return }
        }
    }
}

// MARK: - 补帧（与安卓布局一致）

struct InterpolationTabView: View {
    @Environment(\.colorScheme) private var cs
    @ObservedObject var sharedVM: VideoSRViewModel
    @Binding var selectedTab: Int
    @ObservedObject private var lifecycle = TaskLifecycleCenter.shared

    @State private var inputURL: URL?
    @State private var inputName = ""
    @State private var infoText = "选择视频后可在此预览"
    @State private var sourceFPS: Double = 30
    @State private var thumb: UIImage?
    @State private var factor: Int = 2
    @AppStorage("vsr_interp_flow_model") private var flowModelId: String = "medium"
    @AppStorage("vsr_interp_motion_strength") private var motionStrength: Double = 1.0
    @AppStorage("vsr_interp_fps_mode") private var fpsMode: String = "mult"
    @AppStorage("vsr_interp_target_fps") private var targetFPSVal: Double = 120
    @AppStorage("vsr_interp_short_edge") private var shortEdgeOpt: Int = 0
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
    @State private var showFullPreview = false
    @State private var interp: FrameInterpolator?
    @State private var isImportingVideo = false
    @State private var showAlbumPicker = false
    @State private var albumLoadStarted = false
    @State private var importStatusText = ""
    @State private var importTask: Task<Void, Never>?
    @State private var importToken = 0
    @State private var interpRunToken: UUID?

    private let factorOptions = [1, 2, 3, 4].map { CleanChipOption(id: String($0), title: "\($0)×") }
    private var flowAccuracy: VNGenerateOpticalFlowRequest.ComputationAccuracy {
        switch flowModelId { case "fast": return .low; case "high": return .high; case "ultra": return .veryHigh; default: return .medium }
    }
    private var flowModelTitle: String {
        switch flowModelId { case "fast": return "极速光流模型（最快）"; case "high": return "高精度光流模型"; case "ultra": return "极致光流模型（最慢）"; default: return "均衡光流模型（补帧专属）" }
    }
    private let durOptions = [
        CleanChipOption(id: "0", title: "3秒"), CleanChipOption(id: "1", title: "5秒"),
        CleanChipOption(id: "2", title: "10秒"), CleanChipOption(id: "3", title: "完整")
    ]

    private var targetFPSLabel: String {
        let t = fpsMode == "fps" ? targetFPSVal : (factor == 1 ? sourceFPS : min(240, sourceFPS * Double(factor)))
        return String(format: "%.1f fps", t)
    }

    private var otherTaskRunning: Bool { lifecycle.isBusy && !isRunning }




    var body: some View {
        NavigationStack {
            ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            ZhyrsBrandText()
                            Spacer()
                            Text("补帧").font(.subheadline).foregroundColor(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                if let thumb = thumb {
                                    Button { showFullPreview = true } label: {
                                        Image(uiImage: thumb).resizable().scaledToFill()
                                            .frame(width: 68, height: 52).clipped().clipShape(RoundedRectangle(cornerRadius: 10))
                                    }.buttonStyle(CleanPressStyle())
                                } else if isImportingVideo {
                                    RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06))
                                        .frame(width: 68, height: 52).overlay(ProgressView().scaleEffect(0.85))
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(inputURL != nil ? inputName : (isImportingVideo ? "正在导入视频…" : "未选择视频")).font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text(inputURL != nil ? infoText : (importStatusText.isEmpty ? "选择视频后可预览素材" : importStatusText)).font(.caption).foregroundColor(.secondary).lineLimit(1)
                                }
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        if !isRunning {
                                            albumLoadStarted = false
                                            showAlbumPicker = true
                                        }
                                    }
                                Spacer(minLength: 0)
                            }
                            UploadMediaButtons(
                                kind: .video,
                                hasInput: inputURL != nil,
                                isImporting: isImportingVideo,
                                isDisabled: isRunning,
                                albumAction: {
                                    albumLoadStarted = false
                                    showAlbumPicker = true
                                },
                                fileAction: { showImporter = true }
                            )
                            if isImportingVideo {
                                HStack(spacing: 8) {
                                    ProgressView().scaleEffect(0.75)
                                    Text(importStatusText).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                                    Spacer()
                                    Button("取消") { cancelImport() }.font(.caption2).buttonStyle(.plain)
                                }
                                .transition(.opacity)
                            } else if let u = sharedVM.inputURL {
                                Button { adoptVideo(u, copyLocal: false) } label: {
                                    Text("使用超分辨率页的素材").font(.caption2).foregroundColor(.secondary)
                                }.buttonStyle(.plain).disabled(isRunning)
                            }
                        }.cleanCard()

                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                Text("方式").font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                CleanChipGroup(options: [CleanChipOption(id: "mult", title: "按倍率"), CleanChipOption(id: "fps", title: "定帧率")], selection: $fpsMode)
                            }
                            if fpsMode == "mult" {
                                HStack(spacing: 8) {
                                    Text("倍率").font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                    CleanChipGroup(options: factorOptions, selection: Binding(get: { String(factor) }, set: { factor = Int($0) ?? 2 }))
                                }
                            } else {
                                HStack(spacing: 8) {
                                    Text("帧率").font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                    CleanChipGroup(options: [60, 90, 120, 144, 240].map { CleanChipOption(id: String($0), title: "\($0)") }, selection: Binding(get: { String(Int(targetFPSVal.rounded())) }, set: { targetFPSVal = Double(Int($0) ?? 120) }))
                                }
                                HStack(spacing: 8) {
                                    Text("微调").font(.caption2).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                    GlassRangeSlider(value: $targetFPSVal, range: 24...240, step: 1)
                                    Text("\(Int(targetFPSVal.rounded()))fps").font(.caption.weight(.semibold)).monospacedDigit().frame(width: 44, alignment: .trailing)
                                }
                            }
                            HStack(spacing: 8) {
                                Text("模型").font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                Menu {
                                    Button("极速光流模型（最快）") { flowModelId = "fast" }
                                    Button("均衡光流模型（补帧专属）") { flowModelId = "medium" }
                                    Button("高精度光流模型") { flowModelId = "high" }
                                    Button("极致光流模型（最慢）") { flowModelId = "ultra" }
                                } label: {
                                    HStack {
                                        Text(flowModelTitle).font(.caption.weight(.semibold)).lineLimit(1)
                                        Spacer()
                                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 10)).foregroundColor(.secondary)
                                    }.padding(.horizontal, 10).padding(.vertical, 7).cleanLiquidButton()
                                }
                            }
                            HStack(spacing: 8) {
                                Text("范围").font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                CleanChipGroup(options: durOptions, selection: Binding(get: { String(durIndex) }, set: { durIndex = Int($0) ?? 1 }))
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    Text("补偿").font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                    GlassRangeSlider(value: $motionStrength, range: 0...1.5, step: 0.05).disabled(isRunning)
                                    Text("\(Int((motionStrength * 100).rounded()))%").font(.caption.weight(.semibold)).monospacedDigit().frame(width: 38, alignment: .trailing)
                                }
                                Text("运动补偿强度：0% 纯叠化防变形 · 100% 标准物理轨迹 · 150% 强化跟随").font(.caption2).foregroundColor(.secondary).padding(.leading, 46)
                            }
                            HStack(spacing: 8) {
                                Text("画质").font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                CleanChipGroup(options: [CleanChipOption(id: "0", title: "原生"), CleanChipOption(id: "1080", title: "1080P"), CleanChipOption(id: "720", title: "720P")], selection: Binding(get: { String(shortEdgeOpt) }, set: { shortEdgeOpt = Int($0) ?? 0 }))
                            }
                            Text("目标帧率 \(targetFPSLabel)\(fpsMode == "fps" ? " · 按时间戳插值，24/30 源也能补到 60/120" : " · 1× 原帧直通最快")").font(.caption2).foregroundColor(.secondary)
                            Text("大尺寸视频（如 2560×1916）选 1080P 输出更流畅不易拥塞；重复/近似帧自动跳算光流提速").font(.caption2).foregroundColor(.secondary)
                        }.cleanCard()
                        .disabled(isRunning).opacity(isRunning ? 0.75 : 1)

                        Button {
                            if isRunning { interp?.cancel(); lifecycle.cancelCurrent() } else { startInterp() }
                        } label: {
                            Text(isRunning ? "停止补帧" : (otherTaskRunning ? "其他任务进行中…" : "开始补帧"))
                                .font(.subheadline.weight(.bold)).frame(maxWidth: .infinity).padding(.vertical, 13)
                                .foregroundColor(inputURL == nil && !isRunning ? .secondary : (isRunning || otherTaskRunning ? .primary : (cs == .dark ? Color.black : Color.white)))
                                .background(Capsule().fill(isRunning ? Color.primary.opacity(0.12) : ((inputURL == nil || otherTaskRunning) ? Color.primary.opacity(0.08) : (cs == .dark ? Color.white : Color.black))))
                        }
                        .buttonStyle(CleanPressStyle()).disabled((inputURL == nil || otherTaskRunning) && !isRunning)

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(stage).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Spacer()
                                Text("\(Int(percent.rounded()))%").font(.subheadline.weight(.bold)).monospacedDigit()
                                    .contentTransition(.numericText())
                            }
                            ProgressView(value: min(100, max(0, percent)), total: 100).tint(.primary)
                                .animation(.easeOut(duration: 0.35), value: percent)
                            Text(statsLine).font(.caption2).foregroundColor(.secondary)
                            if let preview = preview {
                                Image(uiImage: preview).resizable().scaledToFit()
                                    .frame(maxHeight: 200).clipShape(RoundedRectangle(cornerRadius: 12))
                                    .onTapGesture { showFullPreview = true }
                                    .transition(.opacity)
                            }
                            if outputURL != nil && !isRunning {
                                HStack(spacing: 8) {
                                    Button { saveToPhotos() } label: {
                                        Text(saved ? "已保存相册" : "保存到相册")
                                            .font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 9)
                                            .background(Capsule().fill(Color.primary.opacity(0.09)))
                                    }.buttonStyle(CleanPressStyle())
                                    if let u = outputURL { ShareLink(item: u) { Text("分享").font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 9).background(Capsule().fill(Color.primary.opacity(0.09))) } }
                                }
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                            }
                        }.cleanCard()
                        .animation(VSRAnim.snappy, value: outputURL != nil)
                    }
                    .padding(14).padding(.bottom, 96)
            }
            .background(GlassBackdrop(isRunning: isRunning || otherTaskRunning))
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showAlbumPicker, onDismiss: {
                if !albumLoadStarted {
                    isImportingVideo = false
                    importStatusText = ""
                }
            }) {
                AlbumPickerSheet(
                    kind: .video,
                    isPresented: $showAlbumPicker,
                    onStart: {
                        albumLoadStarted = true
                        importToken &+= 1
                        isImportingVideo = true
                        importStatusText = "正在从相册读取视频…"
                    },
                    onProgress: { frac in
                        guard isImportingVideo, frac > 0.01 else { return }
                        importStatusText = "正在读取/下载视频 \(min(99, Int(frac * 100)))%…"
                    },
                    onNote: { note in if isImportingVideo { importStatusText = note } },
                    onResult: { res in
                        albumLoadStarted = false
                        isImportingVideo = false
                        importStatusText = ""
                        switch res {
                        case .success(let picked):
                            MediaStorage.cleanupOldPickedFiles(folderName: "LastInput", keeping: picked.url)
                            adoptVideo(picked.url, copyLocal: false, displayName: picked.originalName)
                        case .failure(let e):
                            if !(e is CancellationError) { errorMsg = "读取视频失败：\(e.localizedDescription)" }
                        }
                    }
                )
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [UTType.movie, UTType.video], allowsMultipleSelection: false) { res in
                if case .success(let urls) = res, let u = urls.first { importExternalVideo(u) }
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

    private func importExternalVideo(_ url: URL) {
        importTask?.cancel()
        importToken &+= 1
        let token = importToken
        isImportingVideo = true
        importStatusText = "正在导入视频…"
        importTask = Task {
            do {
                let dst = try await MediaStorage.importExternalFile(url, folderName: "LastInput", stableBaseName: nil)
                guard token == importToken, !Task.isCancelled else { return }
                isImportingVideo = false; importStatusText = ""
                adoptVideo(dst, copyLocal: false, displayName: url.lastPathComponent)
            } catch {
                guard token == importToken else { return }
                isImportingVideo = false; importStatusText = ""
                errorMsg = "导入视频失败：\(error.localizedDescription)"
            }
        }
    }

    private func cancelImport() {
        AlbumMediaPicker.cancelActive()
        importToken &+= 1
        importTask?.cancel()
        importTask = nil
        isImportingVideo = false
        importStatusText = ""
    }

    private func persistInterpInput(_ url: URL) {
        let dir = MediaStorage.folder("LastInput")
        if MediaStorage.isInside(url, folder: dir) {
            UserDefaults.standard.set(url.lastPathComponent, forKey: "vsr_interp_last_file")
            UserDefaults.standard.set(inputName, forKey: "vsr_interp_last_disp")
            return
        }
        let dst = dir.appendingPathComponent("interp_last.\(url.pathExtension.isEmpty ? "mp4" : url.pathExtension.lowercased())")
        let src = url
        Task.detached(priority: .utility) {
            let acc = src.startAccessingSecurityScopedResource()
            defer { if acc { src.stopAccessingSecurityScopedResource() } }
            let fm = FileManager.default
            if src.path != dst.path {
                let tmp = dir.appendingPathComponent(".\(UUID().uuidString).partial.mp4")
                try? fm.removeItem(at: tmp)
                if (try? fm.copyItem(at: src, to: tmp)) != nil {
                    try? fm.removeItem(at: dst)
                    try? fm.moveItem(at: tmp, to: dst)
                }
                try? fm.removeItem(at: tmp)
            }
            await MainActor.run {
                UserDefaults.standard.set(dst.lastPathComponent, forKey: "vsr_interp_last_file")
                UserDefaults.standard.set(src.lastPathComponent, forKey: "vsr_interp_last_disp")
            }
        }
    }

    private func restoreLast() {
        if let fn = UserDefaults.standard.string(forKey: "vsr_interp_last_file") {
            let local = MediaStorage.folder("LastInput").appendingPathComponent(fn)
            if FileManager.default.fileExists(atPath: local.path) {
                adoptVideo(local, copyLocal: false, displayName: UserDefaults.standard.string(forKey: "vsr_interp_last_disp") ?? local.lastPathComponent)
            }
        }
    }

    private func adoptVideo(_ url: URL, copyLocal: Bool, displayName: String? = nil) {
        guard !isRunning else { return }
        inputURL = url
        inputName = displayName ?? url.lastPathComponent
        if copyLocal { persistInterpInput(url) }
        else if MediaStorage.isInside(url, folder: MediaStorage.folder("LastInput")) {
            UserDefaults.standard.set(url.lastPathComponent, forKey: "vsr_interp_last_file")
            UserDefaults.standard.set(inputName, forKey: "vsr_interp_last_disp")
        }
        outputURL = nil; saved = false; percent = 0; preview = nil
        stage = "正在读取素材信息…"
        infoText = "正在读取视频信息…"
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
            if Task.isCancelled || inputURL != url { return }
            sourceFPS = fps
            infoText = "\(w)×\(h) · \(String(format: "%.1f", fps))fps · \(String(format: "%.1f", dur))秒"
            stage = "已就绪，点击开始补帧"

            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 720, height: 720)
            let tol = CMTime(seconds: 1.0, preferredTimescale: 600)
            gen.requestedTimeToleranceBefore = tol
            gen.requestedTimeToleranceAfter = tol
            if let r = try? await gen.image(at: CMTime(seconds: 0.05, preferredTimescale: 600)) {
                guard !Task.isCancelled, inputURL == url else { return }
                thumb = UIImage(cgImage: r.image)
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
        guard !lifecycle.isBusy else { errorMsg = TaskLifecycleError.concurrentTask.localizedDescription; return }
        isRunning = true; saved = false; percent = 0; outputURL = nil
        let factor = self.factor
        let maxDur: [Double] = [3, 5, 10, 0]
        let maxDuration = maxDur[min(max(0, durIndex), 3)]
        let outDir = MediaStorage.documentsDir().appendingPathComponent("VideoSR", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let fpsModeSnapshot = fpsMode, targetFPSSnapshot = targetFPSVal, shortEdgeSnapshot = shortEdgeOpt
        let tagSuffix = fpsModeSnapshot == "fps" ? "补帧\(Int(targetFPSSnapshot.rounded()))fps" : "补帧\(factor)x"
        let out = outDir.appendingPathComponent("\(input.deletingPathExtension().lastPathComponent)_\(tagSuffix)_\(Int(Date().timeIntervalSince1970)).mp4")
        let engine = FrameInterpolator()
        interp = engine
        let runToken = UUID()
        interpRunToken = runToken
        let fpsLabel = targetFPSLabel

        let started = lifecycle.start(
            kind: "interp",
            title: "ZHYRS 补帧",
            subtitle: "准备补帧模型…",
            modelTitle: "ZHYRS · 补帧 \(factor)×",
            resolutionLabel: fpsLabel,
            finishedLabel: "补帧完成",
            onCancel: { [weak engine] in engine?.cancel() },
            completion: { result in
                guard interpRunToken == runToken else { return }
                interpRunToken = nil
                isRunning = false
                interp = nil
                switch result {
                case .success:
                    percent = 100; stage = "补帧完成"; outputURL = out
                    statsLine = "补帧完成，可保存到相册或分享"
                case .failure(let error):
                    if TaskLifecycleCenter.isUserCancellation(error) || error.localizedDescription != "已取消补帧" && error.localizedDescription == "已取消" {
                        stage = "已停止"
                    } else if error.localizedDescription == "已取消补帧" {
                        stage = "已停止"
                    } else {
                        stage = "已中断"
                        errorMsg = error.localizedDescription
                    }
                }
            },
            operation: { progress in
                try await engine.run(
                    input: input, output: out, factor: factor, maxDuration: maxDuration, flowAccuracy: flowAccuracy, motionStrength: motionStrength,
                    targetFPSOverride: fpsModeSnapshot == "fps" ? targetFPSSnapshot : nil, targetShortEdge: shortEdgeSnapshot,
                    onMeta: { m in
                        Task { @MainActor in
                            if isRunning { statsLine = "原 \(String(format: "%.1f", m.sourceFPS)) → 目标 \(String(format: "%.1f", m.targetFPS)) fps · 约 \(m.estFrames) 帧" }
                        }
                    },
                    onStage: { s in
                        Task { @MainActor in
                            if isRunning {
                                stage = s
                                if s.contains("封装") { percent = max(percent, 99.6) }
                            }
                            lifecycle.updateStatus(s)
                        }
                    },
                    onLog: { _ in },
                    onProgress: { done, total, fps, _ in
                        let p = total > 0 ? min(99.5, Double(done) * 100 / Double(total)) : 0
                        progress(percent: p, frame: done, total: total, fps: fps, eta: 0)
                        Task { @MainActor in
                            if isRunning {
                                percent = p
                                statsLine = "已输出 \(done)\(total > 0 ? "/\(total)" : "") 帧 · \(String(format: "%.2f", fps)) 帧/秒"
                            }
                        }
                    },
                    onPreview: { img in Task { @MainActor in if isRunning { preview = img } } }
                )
            }
        )
        if !started { isRunning = false; interpRunToken = nil; interp = nil }
    }
}

// MARK: - 图片无损放大（仅图片、倍率可选，与安卓布局一致）

struct ImageUpscaleTabView: View {
    @Environment(\.colorScheme) private var cs
    @ObservedObject var sharedVM: VideoSRViewModel
    @ObservedObject private var lifecycle = TaskLifecycleCenter.shared

    @State private var inputURL: URL?
    @State private var inputDisplayName = ""
    @State private var origPreview: UIImage?
    @State private var srPreview: UIImage?
    @State private var outputURL: URL?
    @State private var resultInfo = ""
    @State private var scaleKey: String = "4"
    @AppStorage("vsr_sharpness_style") private var sharpnessRaw: String = "balanced"
    @AppStorage("vsr_img_model_id") private var modelId: String = "swinir-m-4x"
    @State private var isRunning = false
    @State private var percent: Double = 0
    @State private var stage = "待开始"
    @State private var saved = false
    @State private var errorMsg: String?
    @State private var showFileImporter = false
    @State private var showFull = false
    @State private var isImportingImage = false
    @State private var showAlbumPicker = false
    @State private var albumLoadStarted = false
    @State private var importStatusText = ""
    @State private var importTask: Task<Void, Never>?
    @State private var importToken = 0
    @State private var didRestoreImage = false
    @State private var cancelToken: CancelToken?
    @State private var imageRunToken: UUID?

    private let scaleOptions = [
        CleanChipOption(id: "2", title: "2×"), CleanChipOption(id: "4", title: "4×"),
        CleanChipOption(id: "custom", title: "自定义"), CleanChipOption(id: "native", title: "原生")
    ]
    @AppStorage("vsr_img_custom_mult") private var customMult: Double = 1.5
    private let sharpnessOptions = [
        CleanChipOption(id: "natural", title: "自然"),
        CleanChipOption(id: "balanced", title: "均衡"),
        CleanChipOption(id: "sharp", title: "高锐")
    ]
    private var models: [SRModelSpec] { sharedVM.allModels }
    private var otherTaskRunning: Bool { lifecycle.isBusy && !isRunning }


    @AppStorage("vsr_img_quality_short") private var imgQuality: String = "0"
    private let imgQualityOptions = [
        CleanChipOption(id: "0", title: "原生"), CleanChipOption(id: "720", title: "720P"),
        CleanChipOption(id: "1080", title: "1080P"), CleanChipOption(id: "1440", title: "2K"), CleanChipOption(id: "2160", title: "4K")
    ]

    private var effectiveMultForHint: Double {
        let spec = models.first(where: { $0.id == modelId }) ?? models.first
        let mScale = Double(spec?.scale ?? 4)
        if let q = Int(imgQuality), q > 0, let input = inputURL {
            let sz = ImageUpscaler.originalOrientedSize(of: input)
            let short = max(1.0, Double(min(sz.width, sz.height)))
            return Double(q) / short
        }
        return scaleKey == "custom" ? customMult : (scaleKey == "native" ? mScale : Double(scaleKey) ?? 4)
    }

    private var multFootnoteText: String {
        let base = scaleKey == "custom" ? "已启用自定义倍率：原图尺寸 × \(String(format: "%.2g", customMult))" : "拖动滑块即启用 1.0–4.0× 任意倍率（模型超分后高质量缩放）"
        if let input = inputURL {
            let sz = ImageUpscaler.originalOrientedSize(of: input)
            let m = effectiveMultForHint
            let mp = (Double(sz.width) * m) * (Double(sz.height) * m) / 1e6
            if mp > 12 { return base + String(format: " · 提示：预计约 %.0fMP，耗时较长", mp) }
        }
        return base
    }

    private var qualityHintText: String {
        if let q = Int(imgQuality), q > 0 {
            let m = effectiveMultForHint
            var t = String(format: "画质档：输出短边 %dP（约 %.2g× 倍率，模型超分后高质量缩放）", q, m)
            if let input = inputURL {
                let sz = ImageUpscaler.originalOrientedSize(of: input)
                let mp = (Double(sz.width) * m) * (Double(sz.height) * m) / 1e6
                if mp > 12 { t += String(format: " · 提示：预计约 %.0fMP，大图超分耗时较长", mp) }
            }
            return t
        }
        return ""
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            ZhyrsBrandText()
                            Spacer()
                            Text("图片超分").font(.subheadline).foregroundColor(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            ZStack {
                                if let op = origPreview {
                                    Button { showFull = true } label: {
                                        Image(uiImage: op).resizable().scaledToFit()
                                            .frame(maxWidth: .infinity).frame(maxHeight: 170)
                                            .background(Color.black.opacity(0.05)).clipShape(RoundedRectangle(cornerRadius: 12))
                                    }.buttonStyle(CleanPressStyle())
                                    .transition(.opacity)
                                } else {
                                    RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.06)).frame(height: 90)
                                        .overlay(
                                            Group {
                                                if isImportingImage { ProgressView(importStatusText.isEmpty ? "正在读取…" : "正在读取…") }
                                                else { Text("还没有照片，点击下方「上传照片」").font(.caption).foregroundColor(.secondary) }
                                            }
                                        )
                                        .contentShape(RoundedRectangle(cornerRadius: 12))
                                        .onTapGesture {
                                            if !isRunning {
                                                albumLoadStarted = false
                                                showAlbumPicker = true
                                            }
                                        }
                                }
                                if isImportingImage && origPreview != nil {
                                    RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.28))
                                        .frame(height: 90).overlay(ProgressView().tint(.white))
                                }
                            }
                            .animation(VSRAnim.snappy, value: origPreview != nil)
                            .animation(VSRAnim.snappy, value: isImportingImage)

                            if let u = inputURL, !isImportingImage {
                                HStack {
                                    Text(inputDisplayName.isEmpty ? u.lastPathComponent : inputDisplayName).font(.caption).foregroundColor(.secondary).lineLimit(1)
                                    Spacer()
                                    Text("点「更换照片」可换一张").font(.caption2).foregroundColor(.secondary.opacity(0.8))
                                }
                            }
                            UploadMediaButtons(
                                kind: .image,
                                hasInput: inputURL != nil,
                                isImporting: isImportingImage,
                                isDisabled: isRunning,
                                albumAction: {
                                    albumLoadStarted = false
                                    showAlbumPicker = true
                                },
                                fileAction: { showFileImporter = true }
                            )
                            if isImportingImage {
                                HStack(spacing: 8) {
                                    ProgressView().scaleEffect(0.75)
                                    Text(importStatusText).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                                    Spacer()
                                    Button("取消") { cancelImageImport() }.font(.caption2).buttonStyle(.plain)
                                }
                                .transition(.opacity.combined(with: .move(edge: .top)))
                            }
                        }.cleanCard()

                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                Text("倍率").font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                CleanChipGroup(options: scaleOptions, selection: Binding(
                                    get: { scaleKey },
                                    set: { scaleKey = $0; imgQuality = "0" }
                                ))
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    Text("微调").font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                    GlassRangeSlider(value: $customMult, range: 1.0...4.0, step: 0.25).disabled(isRunning)
                                        .onChange(of: customMult) { _, _ in if scaleKey != "custom" { scaleKey = "custom" }; if imgQuality != "0" { imgQuality = "0" } }
                                    Text(String(format: "%.2g×", customMult)).font(.caption.weight(.semibold)).monospacedDigit().frame(width: 38, alignment: .trailing)
                                }
                                Text(multFootnoteText).font(.caption2).foregroundColor(.secondary).padding(.leading, 46)
                            }
                            HStack(spacing: 8) {
                                Text("画质").font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                CleanChipGroup(options: imgQualityOptions, selection: $imgQuality)
                            }
                            if !qualityHintText.isEmpty { Text(qualityHintText).font(.caption2).foregroundColor(.secondary) }
                            HStack(spacing: 8) {
                                Text("锐度").font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
                                CleanChipGroup(options: sharpnessOptions, selection: $sharpnessRaw)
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
                                    }.padding(.horizontal, 10).padding(.vertical, 7).cleanLiquidButton()
                                }
                            }
                        }.cleanCard()
                        .disabled(isRunning)

                        Button { if isRunning { cancelToken?.cancel(); lifecycle.cancelCurrent() } else { startImageUpscale() } } label: {
                            Text(isRunning ? "停止超分" : (otherTaskRunning ? "其他任务进行中…" : "开始图片超分"))
                                .font(.subheadline.weight(.bold)).frame(maxWidth: .infinity).padding(.vertical, 13)
                                .foregroundColor(inputURL == nil && !isRunning ? .secondary : (isRunning || otherTaskRunning ? .primary : (cs == .dark ? Color.black : Color.white)))
                                .background(Capsule().fill(isRunning ? Color.primary.opacity(0.12) : ((inputURL == nil || otherTaskRunning) ? Color.primary.opacity(0.08) : (cs == .dark ? Color.white : Color.black))))
                        }
                        .buttonStyle(CleanPressStyle())
                        .disabled((inputURL == nil || isImportingImage || otherTaskRunning) && !isRunning)

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(stage).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Spacer()
                                if isRunning {
                                    Text("\(Int(percent.rounded()))%").font(.subheadline.weight(.bold)).monospacedDigit()
                                        .contentTransition(.numericText())
                                }
                            }
                            if isRunning || percent > 0 {
                                ProgressView(value: min(100, max(0, percent)), total: 100).tint(.primary)
                                    .animation(.easeOut(duration: 0.35), value: percent)
                            }
                            if !resultInfo.isEmpty { Text(resultInfo).font(.caption2).foregroundColor(.secondary) }
                            BeforeAfterCompareView(orig: origPreview, sr: srPreview, leftTitle: "原图", rightTitle: "超分后", height: 205)
                            if outputURL != nil && !isRunning {
                                HStack(spacing: 8) {
                                    Button { saveImageToPhotos() } label: {
                                        Text(saved ? "已存相册" : "存无损 PNG 到相册")
                                            .font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 9)
                                    }.buttonStyle(CleanPressStyle()).cleanLiquidButton()
                                    if let u = outputURL { ShareLink(item: u) { Text("导出").font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 9).cleanLiquidButton() } }
                                }
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                            }
                        }.cleanCard()
                        .animation(VSRAnim.snappy, value: outputURL != nil)
                    }
                    .padding(14).padding(.bottom, 96)
            }
            .background(GlassBackdrop(isRunning: isRunning || otherTaskRunning))
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showAlbumPicker, onDismiss: {
                if !albumLoadStarted {
                    isImportingImage = false
                    importStatusText = ""
                }
            }) {
                AlbumPickerSheet(
                    kind: .image,
                    isPresented: $showAlbumPicker,
                    onStart: {
                        albumLoadStarted = true
                        importToken &+= 1
                        isImportingImage = true
                        importStatusText = "正在从相册读取原图…"
                    },
                    onProgress: { frac in
                        guard isImportingImage, frac > 0.01 else { return }
                        importStatusText = "正在读取/下载原图 \(min(99, Int(frac * 100)))%…"
                    },
                    onNote: { note in if isImportingImage { importStatusText = note } },
                    onResult: { res in
                        albumLoadStarted = false
                        isImportingImage = false
                        importStatusText = ""
                        switch res {
                        case .success(let picked):
                            adoptImageAsync(picked.url, copyLocal: false, displayName: picked.originalName)
                        case .failure(let e):
                            if !(e is CancellationError) { errorMsg = "读取照片失败：\(e.localizedDescription)" }
                        }
                    }
                )
            }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [UTType.image], allowsMultipleSelection: false) { res in
                if case .success(let urls) = res, let u = urls.first { adoptImageAsync(u, copyLocal: true, displayName: u.lastPathComponent) }
            }
            .onAppear {
                if !models.contains(where: { $0.id == modelId }) { modelId = models.first?.id ?? SRModelSpec.defaultModel.id }
                let qaArgs = ProcessInfo.processInfo.arguments
                if let ti = qaArgs.firstIndex(of: "-testImage"), ti + 1 < qaArgs.count {
                    let tu = URL(fileURLWithPath: qaArgs[ti + 1])
                    adoptImageAsync(tu, copyLocal: true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                        guard !isRunning, inputURL != nil else { return }
                        scaleKey = "2"; imgQuality = "0"
                        if let qi = qaArgs.firstIndex(of: "-imgQuality"), qi + 1 < qaArgs.count {
                            imgQuality = qaArgs[qi + 1]
                        }
                        startImageUpscale()
                    }
                    return
                }
                if !didRestoreImage {
                    didRestoreImage = true
                    if inputURL == nil, let p = UserDefaults.standard.string(forKey: "vsr_img_last_path"), FileManager.default.fileExists(atPath: p) {
                        adoptImageAsync(URL(fileURLWithPath: p), copyLocal: false, displayName: UserDefaults.standard.string(forKey: "vsr_img_last_name"))
                    }
                }
            }
            .sheet(isPresented: $showFull) { MaterialZoomSheet(image: srPreview ?? origPreview, title: "图片超分预览") }
            .alert("无法处理该文件", isPresented: Binding(get: { errorMsg != nil }, set: { if !$0 { errorMsg = nil } })) {
                Button("知道了", role: .cancel) {}
            } message: { Text(errorMsg ?? "") }
        }
    }

    private func imageImportTaskStore(task: Task<Void, Never>) {
        importTask = task
    }

    private func cancelImageImport() {
        AlbumMediaPicker.cancelActive()
        importToken &+= 1
        importTask?.cancel()
        importTask = nil
        isImportingImage = false
        importStatusText = ""
        stage = inputURL != nil ? "已就绪" : "待开始"
    }

    /// 全流程异步：后台线程 ImageIO 缩略解码（只做一次），不在主线程反复 loadImage / 同步 copy
    private func adoptImageAsync(_ url: URL, copyLocal: Bool, displayName: String? = nil) {
        importTask?.cancel()
        importToken &+= 1
        let token = importToken
        isImportingImage = true
        importStatusText = "正在解码图片预览…"
        if inputURL == nil { stage = "正在读取图片…" }

        importTask = Task {
            do {
                let decoded = try await Task.detached(priority: .userInitiated) {
                    try ImageUpscaler.loadImage(from: url, maxPixel: 1200)
                }.value
                var destURL = url
                if copyLocal {
                    destURL = try await MediaStorage.importExternalFile(url, folderName: "ImageInput", stableBaseName: nil)
                }
                guard token == importToken, !Task.isCancelled else { return }
                inputURL = destURL
                inputDisplayName = (displayName != nil && !displayName!.isEmpty) ? displayName! : destURL.lastPathComponent
                origPreview = UIImage(cgImage: decoded.cg)
                srPreview = nil; outputURL = nil; saved = false; resultInfo = ""; percent = 0
                stage = "已就绪"
                UserDefaults.standard.set(destURL.path, forKey: "vsr_img_last_path")
                UserDefaults.standard.set(inputDisplayName, forKey: "vsr_img_last_name")
                MediaStorage.cleanupOldPickedFiles(folderName: "ImageInput", keeping: destURL)
                isImportingImage = false
                importStatusText = ""
            } catch {
                guard token == importToken, !Task.isCancelled else { return }
                isImportingImage = false
                importStatusText = ""
                stage = inputURL != nil ? "已就绪" : "待开始"
                errorMsg = (error as? ImageUpscaleError)?.localizedDescription ?? "无法读取图片：\(error.localizedDescription)"
            }
        }
    }

    private func startImageUpscale() {
        guard let input = inputURL, !isRunning, !isImportingImage else { return }
        guard !lifecycle.isBusy else { errorMsg = TaskLifecycleError.concurrentTask.localizedDescription; return }
        guard let spec = models.first(where: { $0.id == modelId }) ?? models.first else { return }
        let mult: Double = {
            if let q = Int(imgQuality), q > 0 {
                let sz = ImageUpscaler.originalOrientedSize(of: input)
                let short = max(1.0, Double(min(sz.width, sz.height)))
                return Double(q) / short
            }
            return scaleKey == "custom" ? customMult : (scaleKey == "native" ? Double(spec.scale) : Double(scaleKey) ?? 4)
        }()
        let token = CancelToken()
        cancelToken = token
        isRunning = true; saved = false; percent = 0; stage = "准备 AI 模型…"; resultInfo = ""
        let runUUID = UUID()
        imageRunToken = runUUID
        let scaleLabel = (imgQuality != "0") ? "短边\(imgQuality)P" : (scaleKey == "native" ? "原生" : String(format: "%.2g×", mult))

        let started = lifecycle.start(
            kind: "image",
            title: "ZHYRS 图片超分",
            subtitle: "准备模型…",
            modelTitle: "ZHYRS · 图片超分",
            resolutionLabel: scaleLabel,
            finishedLabel: "图片超分完成",
            onCancel: { token.cancel() },
            completion: { result in
                guard imageRunToken == runUUID else { return }
                imageRunToken = nil
                isRunning = false
                cancelToken = nil
                switch result {
                case .success(let r):
                    let mb = Double(((try? FileManager.default.attributesOfItem(atPath: r.outputURL.path)[.size] as? Int64) ?? 0)) / 1048576.0
                    percent = 100
                    origPreview = r.origPreview
                    srPreview = r.srPreview
                    outputURL = r.outputURL
                    stage = "图片超分完成"
                    resultInfo = "\(r.outW)×\(r.outH) · \(String(format: "%.2f", mb)) MB（无损 PNG）"
                case .failure(let error):
                    if TaskLifecycleCenter.isUserCancellation(error) {
                        stage = "已停止"
                        resultInfo = "已手动停止，可重新点击开始"
                    } else {
                        stage = "图片超分失败"
                        errorMsg = error.localizedDescription
                    }
                }
            },
            operation: { progress in
                try await ImageUpscaler().upscale(
                    imageURL: input, spec: spec, mult: mult, forceCPU: sharedVM.forceCPUStable,
                    softening: SharpnessStyle.softening(forRaw: sharpnessRaw),
                    cancelToken: token,
                    onProgress: { ratio in
                        progress(percent: ratio * 100, stage: ratio < 0.94 ? "AI 超分推理中" : "正在写入无损 PNG")
                        Task { @MainActor in if isRunning { percent = min(99.5, ratio * 100) } }
                    }
                )
            }
        )
        if !started { isRunning = false; imageRunToken = nil; cancelToken = nil }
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
    @AppStorage("pro_unlocked") private var proUnlocked = false
    @State private var showProSheet = false

    var body: some View {
        NavigationStack {
            ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            ZhyrsBrandText()
                            Spacer()
                            Text("设置").font(.subheadline).foregroundColor(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("ZHYRS Pro").font(.caption).foregroundColor(.secondary)
                            Text(proUnlocked ? "已永久解锁 · 朋友内部价 ¥0（免费）" : "专业画质加速 · 至尊会员专属特权（大概）").font(.caption2).foregroundColor(.secondary)
                            Button {
                                showProSheet = true
                            } label: {
                                Text(proUnlocked ? "已解锁 Pro ✨" : "解锁 Pro")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(proUnlocked ? .primary : .white)
                                    .frame(maxWidth: .infinity).frame(height: 36)
                                    .background(proUnlocked ? Color.primary.opacity(0.08) : Color.primary, in: RoundedRectangle(cornerRadius: 18))
                            }
                            .buttonStyle(.plain)
                        }
                        .cleanCard()
                        .sheet(isPresented: $showProSheet) { ProPrankSheet() }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("推理模式").font(.caption).foregroundColor(.secondary)
                            CleanChipGroup(options: [CleanChipOption(id: "0", title: "硬件加速"), CleanChipOption(id: "1", title: "稳定 CPU")], selection: Binding(
                                get: { sharedVM.forceCPUStable ? "1" : "0" },
                                set: { id in let v = (id == "1"); sharedVM.forceCPUStable = v; UserDefaults.standard.set(v, forKey: "vsr_force_cpu_stable") }
                            ))
                        }.cleanCard()

                        VStack(alignment: .leading, spacing: 8) {
                            Text("外观模式").font(.caption).foregroundColor(.secondary)
                            CleanChipGroup(options: [CleanChipOption(id: "0", title: "跟随系统"), CleanChipOption(id: "1", title: "浅色"), CleanChipOption(id: "2", title: "深色")], selection: Binding(
                                get: { String(appearanceMode) },
                                set: { appearanceMode = Int($0) ?? 0 }
                            ))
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
                    .padding(14).padding(.bottom, 96)
            }
            .background(GlassBackdrop(isRunning: sharedVM.isRunning))
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showMatPreview) { MaterialZoomSheet(image: sharedVM.origImage, title: sharedVM.inputTitle) }
        }
    }
}

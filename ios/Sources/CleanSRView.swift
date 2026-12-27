import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// 统一轻量按压反馈（只变换 transform/opacity，不触发大面积毛玻璃重采样）
struct CleanPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        // 轻量缩放+透明度变换（不使用 .interactive() 玻璃形变，不会双重形变）
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.965 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(configuration.isPressed
                ? Animation.spring(response: 0.20, dampingFraction: 0.86, blendDuration: 0)
                : Animation.spring(response: 0.34, dampingFraction: 0.78, blendDuration: 0), value: configuration.isPressed)
    }
}

/// 极简黑白高对比胶囊按钮（无重玻璃折射开销，浅色深底/深色浅底纯对比，跨端视觉一致）
struct CleanChip: View {
    let title: String
    let selected: Bool
    var action: () -> Void
    @Environment(\.colorScheme) private var cs

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundColor(selected ? Color(uiColor: .systemBackground) : .primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .contentShape(Capsule())
        }
        .buttonStyle(CleanPressStyle())
        .background(Capsule().fill(selected ? Color.primary : Color.primary.opacity(0.07)))
        .animation(VSRAnim.snappy, value: selected)
    }
}

struct CleanChipOption: Identifiable, Hashable {
    let id: String
    let title: String
}

/// 与底部 TabView 同源的液态玻璃按钮：iOS 26+ 且非省电模式时启用原生折射与按压形变
private struct CleanLiquidButtonMod: ViewModifier {
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), !lowPowerUI {
            content.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content
                .background(Capsule().fill(.ultraThinMaterial))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.7))
        }
    }
}

extension View {
    func cleanLiquidButton() -> some View { modifier(CleanLiquidButtonMod()) }
}

private struct OpenSettingsSheetKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}
extension EnvironmentValues {
    var openSettingsSheet: () -> Void {
        get { self[OpenSettingsSheetKey.self] }
        set { self[OpenSettingsSheetKey.self] = newValue }
    }
}

/// 直白模型说明行：第一行名字+倍率，第二行一句话告诉用户适合什么
struct PlainModelRow: View {
    let model: SRModelSpec
    let selected: Bool
    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.menuTitle).font(.subheadline.weight(.semibold))
                Text(model.detail).font(.caption2).foregroundColor(.secondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            if selected { Image(systemName: "checkmark").font(.caption.weight(.bold)) }
        }
        .padding(.vertical, 2)
    }
}

/// 主上传入口按钮组：高对比主按钮（上传照片/更换照片、上传视频/更换视频）+ 次按钮（文件）
struct UploadMediaButtons: View {
    let kind: AlbumMediaKind
    let hasInput: Bool
    let isImporting: Bool
    let isDisabled: Bool
    let albumAction: () -> Void
    let fileAction: () -> Void
    @Environment(\.colorScheme) private var cs

    private var primaryTitle: String {
        if isImporting { return kind == .image ? "正在读取照片…" : "正在读取视频…" }
        if kind == .image { return hasInput ? "更换照片" : "上传照片" }
        return hasInput ? "更换视频" : "上传视频"
    }

    private var primaryIcon: String {
        if kind == .image { return hasInput ? "arrow.triangle.2.circlepath" : "photo.badge.plus" }
        return hasInput ? "arrow.triangle.2.circlepath" : "video.badge.plus"
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: albumAction) {
                HStack(spacing: 7) {
                    if isImporting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: primaryIcon)
                            .font(.system(size: 14, weight: .semibold))
                            .contentTransition(.symbolEffect(.replace))
                    }
                    Text(primaryTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .contentShape(Capsule())
                .vsrApplePrimaryGlass(enabled: !isDisabled)
            }
            .buttonStyle(CleanPressStyle())
            .disabled(isDisabled)
            .animation(.easeInOut(duration: 0.2), value: isImporting)
            .animation(VSRAnim.snappy, value: hasInput)

            Button(action: fileAction) {
                HStack(spacing: 5) {
                    Image(systemName: "folder").font(.system(size: 13, weight: .medium))
                    Text("文件").font(.subheadline.weight(.semibold))
                }
                .frame(width: 96)
                .frame(height: 48)
                .contentShape(Capsule())
            }
            .buttonStyle(CleanPressStyle())
            .cleanLiquidButton()
            .disabled(isDisabled)
        }
    }
}


/// 分段选项：单一选中胶囊通过 matchedGeometryEffect 连续滑动，文字色统一避免滑移途中黑白跳变
private struct CleanChipGlassMod: ViewModifier {
    @Environment(\.colorScheme) private var cs
    func body(content: Content) -> some View {
        content.background(Capsule().fill(Color.primary.opacity(cs == .dark ? 0.13 : 0.065)))
    }
}

struct CleanChipGroup: View {
    let options: [CleanChipOption]
    @Binding var selection: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var cs
    @StateObject private var lensPhysics = LiquidLensPhysics()
    @State private var draggingLens = false

    private var lensSpring: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .interpolatingSpring(mass: 0.86, stiffness: 330, damping: 24, initialVelocity: 0)
    }

    var body: some View {
        GeometryReader { geo in
            let n = max(1, options.count)
            let pad: CGFloat = 3
            let spacing: CGFloat = 2
            let innerW = max(1, geo.size.width - pad * 2)
            let slotW = max(12, (innerW - CGFloat(n - 1) * spacing) / CGFloat(n))
            let strideW = slotW + spacing
            let selIdxOpt = options.firstIndex(where: { $0.id == selection })
            let selIdx = max(0, selIdxOpt ?? 0)
            let slotCenter = pad + slotW * 0.5 + CGFloat(selIdx) * strideW
            let lensW = max(12, slotW)
            let b = lensPhysics.bounds

            ZStack(alignment: .topLeading) {
                GlassLensView()
                    .modifier(LiquidPhysicsLensFrame(left: b.x, right: b.y, baseW: lensW, centerY: 20, height: 32))
                    .allowsHitTesting(false)
                    .opacity(options.isEmpty || selIdxOpt == nil ? 0 : 1)
                    .animation(reduceMotion ? .easeOut(duration: 0.12) : .easeOut(duration: 0.16), value: selIdxOpt == nil)

                HStack(spacing: spacing) {
                    ForEach(options) { opt in
                        let isSelected = selection == opt.id
                        Button {
                            selection = opt.id
                        } label: {
                            Text(opt.title)
                                .font(.caption.weight(isSelected ? .semibold : .medium))
                                .foregroundColor(isSelected ? Color.primary : Color.secondary)
                                .animation(VSRAnim.snappy, value: selection)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity)
                                .frame(height: 34)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(ChipPressStyle())
                    }
                }
                .padding(.horizontal, pad)
                .frame(width: geo.size.width, height: 40)
            }
            .frame(width: geo.size.width, height: 40)
            .contentShape(Capsule())
            .onAppear {
                if !lensPhysics.isRunning { lensPhysics.placeImmediately(center: slotCenter, width: lensW) }
            }
            .onChange(of: slotCenter) { _, newCenter in
                if !draggingLens {
                    if reduceMotion { lensPhysics.placeImmediately(center: newCenter, width: lensW) }
                    else { lensPhysics.moveTarget(center: newCenter, width: lensW) }
                }
            }
            .onChange(of: lensW) { _, newW in
                lensPhysics.placeImmediately(center: slotCenter, width: newW)
            }
            .onChange(of: draggingLens) { _, isDrag in
                guard !isDrag else { return }
                lensPhysics.moveTarget(center: slotCenter, width: lensW)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .local)
                    .onChanged { g in
                        guard abs(g.translation.width) >= abs(g.translation.height) * 0.7, !options.isEmpty else { return }
                        let minX = pad + lensW * 0.5
                        let maxX = max(minX, geo.size.width - pad - lensW * 0.5)
                        let fx = min(maxX, max(minX, g.location.x))
                        if !draggingLens { draggingLens = true }
                        if reduceMotion { lensPhysics.placeImmediately(center: fx, width: lensW) }
                        else { lensPhysics.moveTarget(center: fx, width: lensW) }
                        let rawIdx = Int(((fx - pad - slotW * 0.5) / max(1, strideW)).rounded())
                        let idx = min(n - 1, max(0, rawIdx))
                        if idx < options.count && options[idx].id != selection {
                            selection = options[idx].id
                        }
                    }
                    .onEnded { _ in draggingLens = false }
            )
        }
        .frame(height: 40)
        .background(Capsule().fill(Color.primary.opacity(cs == .dark ? 0.10 : 0.055)))
    }
}

/// 主参数卡片样式（省电模式用实色卡片，避免流光背景穿透多层毛玻璃采样）
private struct CleanCardMod: ViewModifier {
    @Environment(\.colorScheme) private var cs
    func body(content: Content) -> some View {
        content
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(cs == .dark ? Color.black : Color.white))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.primary.opacity(cs == .dark ? 0.14 : 0.09), lineWidth: 1))
    }
}
extension View { func cleanCard() -> some View { self.modifier(CleanCardMod()) } }

struct CleanSRView: View {
    @Environment(\.openSettingsSheet) private var openSettingsSheet
    @Environment(\.colorScheme) private var cs
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var vm: VideoSRViewModel
    @ObservedObject private var lifecycle = TaskLifecycleCenter.shared
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false

    @State private var showFilePicker = false
    @State private var showModelSheet = false
    @State private var showPreviewSheet = false
    @State private var showFullPreview = false
    @State private var showAlbumPicker = false
    @State private var albumLoadStarted = false
    @Namespace private var previewSegNS

    @AppStorage("vsr_sharpness_style") private var sharpnessRaw: String = "balanced"
    private let sharpnessOptions = [
        CleanChipOption(id: "natural", title: "自然"),
        CleanChipOption(id: "balanced", title: "均衡"),
        CleanChipOption(id: "sharp", title: "高锐")
    ]

    private let quickResChipOptions = [
        CleanChipOption(id: "720", title: "720P"), CleanChipOption(id: "1080", title: "1080P"),
        CleanChipOption(id: "1440", title: "2K"), CleanChipOption(id: "2160", title: "4K"),
        CleanChipOption(id: "native", title: "原生")
    ]
    private let quickResOptions: [(title: String, value: Int?, native: Bool)] = [
        ("720P", 720, false),
        ("1080P", 1080, false),
        ("2K", 1440, false),
        ("4K", 2160, false),
        ("原生", nil, true)
    ]

    // 完整视频放在第一位并作为默认选中项：直接读取并输出完整视频
    private let durOptions = [
        CleanChipOption(id: "3", title: "完整"),
        CleanChipOption(id: "0", title: "3秒"),
        CleanChipOption(id: "1", title: "5秒"),
        CleanChipOption(id: "2", title: "10秒")
    ]

    private var durBinding: Binding<String> {
        Binding(
            get: { vm.overrideMaxDuration == nil ? String(vm.durationIndex) : "" },
            set: { if let i = Int($0) { vm.durationIndex = i; vm.overrideMaxDuration = nil } }
        )
    }

    private var otherTaskRunning: Bool { lifecycle.isBusy && !vm.isRunning }
    private var uiSpring: Animation { reduceMotion ? .easeOut(duration: 0.15) : VSRAnim.snappy }

    /// 根据素材横竖屏比例自适应预览框高度，避免固定 205pt 导致竖屏被压得又小又窄
    private var previewBoxHeight: CGFloat {
        let innerW = UIScreen.main.bounds.width - 52
        let aspect = CGFloat(max(1, vm.srcW)) / CGFloat(max(1, vm.srcH))
        if aspect >= 1.3 { return min(230, max(178, innerW / aspect)) }
        if aspect >= 0.9 { return min(270, max(210, innerW / aspect)) }
        return 280
    }

    private var currentVideoPreviewURL: URL? {
        vm.outputURL ?? vm.inputURL
    }

    private var currentVideoBadge: String {
        if vm.outputURL != nil { return "AI 超分成片 · \(vm.estOutputSize.0)×\(vm.estOutputSize.1)" }
        return vm.inputURL != nil ? "原始素材预览" : "视频预览"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        ZhyrsBrandText()
                        Spacer()
                        Button { openSettingsSheet() } label: {
                            Image(systemName: "gearshape")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 34, height: 34)
                                .contentShape(Circle())
                                .cleanLiquidButton()
                        }
                        .buttonStyle(CleanPressStyle())
                        .accessibilityLabel("设置")
                    }

                    // 1. 素材卡片
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            if let img = vm.origImage {
                                Button { showPreviewSheet = true } label: {
                                    Image(uiImage: img).resizable().scaledToFill()
                                        .frame(width: 68, height: 52).clipped()
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                }.buttonStyle(CleanPressStyle())
                                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                            } else if vm.isImportingMedia {
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(Color.primary.opacity(0.06))
                                    .frame(width: 68, height: 52)
                                    .overlay(ProgressView().scaleEffect(0.85))
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(vm.inputURL != nil ? vm.inputTitle : (vm.isImportingMedia ? "正在导入视频…" : "未选择视频"))
                                    .font(.subheadline.weight(.semibold)).lineLimit(1)
                                Text(vm.inputURL != nil ? vm.inputDetail : (vm.mediaImportStatus.isEmpty ? "从相册或文件添加视频素材" : vm.mediaImportStatus))
                                    .font(.caption).foregroundColor(.secondary).lineLimit(1)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if !vm.isRunning {
                                    albumLoadStarted = false
                                    showAlbumPicker = true
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .animation(reduceMotion ? .easeOut(duration: 0.12) : VSRAnim.snappy, value: vm.isImportingMedia)

                        UploadMediaButtons(
                            kind: .video,
                            hasInput: vm.inputURL != nil,
                            isImporting: vm.isImportingMedia,
                            isDisabled: vm.isRunning,
                            albumAction: {
                                albumLoadStarted = false
                                showAlbumPicker = true
                            },
                            fileAction: { showFilePicker = true }
                        )
                        if vm.isImportingMedia {
                            HStack(spacing: 8) {
                                ProgressView().scaleEffect(0.75)
                                Text(vm.mediaImportStatus).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                                Spacer()
                                Button("取消") { vm.cancelMediaImport() }.font(.caption2).buttonStyle(CleanPressStyle())
                            }
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                    .cleanCard()

                    if vm.showResumeBanner {
                        Text("上次任务未完成：素材与参数已恢复（保留原推理设置，不会自动重跑），点击「开始超分」继续")
                            .font(.caption2).foregroundColor(.secondary).padding(.horizontal, 4)
                            .transition(.opacity)
                    }

                    // 4. 进度与预览框
                    VStack(alignment: .leading, spacing: 9) {
                        HStack {
                            Text(vm.stage).font(.subheadline.weight(.semibold)).lineLimit(1)
                            Spacer()
                            Text("\(Int(vm.percent.rounded()))%")
                                .font(.subheadline.weight(.semibold)).monospacedDigit()
                        }
                        ProgressView(value: min(100, max(0, vm.percent)), total: 100)
                            .tint(LiquidGlassTheme.accent)
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: vm.percent)
                        Text(vm.statsLine).font(.caption2).foregroundColor(.secondary).lineLimit(1)

                        HStack(spacing: 8) {
                            previewSegmented
                            Button { showFullPreview = true } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(.primary)
                                    .frame(width: 34, height: 32)
                                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(CleanPressStyle())
                            .accessibilityLabel("全屏预览")
                        }

                        previewContainer
                            .frame(height: previewBoxHeight + (vm.previewMode == 2 ? 0 : 68))
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .animation(uiSpring, value: previewBoxHeight)
                            .animation(reduceMotion ? .easeOut(duration: 0.12) : .easeInOut(duration: 0.2), value: vm.previewMode)

                        HStack {
                            Text(previewHint).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                            Spacer(minLength: 0)
                        }

                        if let out = vm.outputURL, !vm.isRunning {
                            HStack(spacing: 8) {
                                Button { vm.saveToPhotos() } label: {
                                    Text(vm.savedToPhotos ? "已保存相册" : "保存到相册")
                                        .font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 9)
                                }.buttonStyle(CleanPressStyle())
                                .cleanLiquidButton()

                                if vm.previewMode != 2 {
                                    Button {
                                        withAnimation(uiSpring) { vm.previewMode = 2 }
                                    } label: {
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 12, weight: .semibold))
                                            .frame(width: 42)
                                            .padding(.vertical, 9)
                                            .contentShape(Capsule())
                                    }
                                    .buttonStyle(CleanPressStyle())
                                    .cleanLiquidButton()
                                    .accessibilityLabel("播放超分成片")
                                }

                                ShareLink(item: out) {
                                    Text("分享").font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 9)
                                        .cleanLiquidButton()
                                }
                            }
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }

                        Button {
                            withAnimation(reduceMotion ? .easeOut(duration: 0.15) : VSRAnim.snappy) { vm.showLogs.toggle() }
                        } label: {
                            Text(vm.showLogs ? "收起日志 ▴" : "运行日志 ▾").font(.caption2).foregroundColor(.secondary)
                        }.buttonStyle(CleanPressStyle())

                        if vm.showLogs {
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 2) {
                                    ForEach(Array(vm.logs.suffix(40).enumerated()), id: \.offset) { _, l in
                                        Text(l).font(.system(size: 9, design: .monospaced)).foregroundColor(.secondary)
                                    }
                                }
                            }
                            .frame(height: 110)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                    .cleanCard()
                    .animation(.easeOut(duration: 0.2), value: vm.outputURL != nil)

                    // 2. 参数卡片：分辨率改为滑块连续调节，范围默认「完整」
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Text("分辨率").font(.caption).foregroundColor(.secondary)
                                Spacer()
                                Text(vm.scaleChoice == "native" ? ("模型原生 ×" + String(vm.selectedModel.scale)) : ("短边 " + String(vm.targetShortEdgeValue) + "P"))
                                    .font(.caption.weight(.semibold)).monospacedDigit()
                                    .foregroundColor(.primary)
                            }

                            GlassRangeSlider(
                                value: Binding(
                                    get: { Double(vm.targetShortEdgeValue) },
                                    set: { vm.setTargetShortEdge(Int($0.rounded())) }
                                ),
                                range: 360...2160,
                                step: 2
                            )
                            .accessibilityLabel("输出分辨率滑块")

                            CleanChipGroup(options: quickResChipOptions, selection: Binding(
                                get: { vm.scaleChoice == "native" ? "native" : String(vm.targetShortEdgeValue) },
                                set: { id in
                                    withAnimation(VSRAnim.snappy) {
                                        if id == "native" { vm.useNativeModelScale() }
                                        else if let v = Int(id) { vm.setTargetShortEdge(v) }
                                    }
                                }
                            ))

                            HStack {
                                Text(vm.estOutputText).font(.caption2).foregroundColor(.secondary)
                                Spacer()
                                Text("360P – 4K").font(.caption2).foregroundColor(.secondary)
                            }
                        }

                        paramRow("模型") {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(spacing: 8) {
                                        Menu {
                                            ForEach(vm.allModels) { m in
                                                Button {
                                                    withAnimation(uiSpring) { vm.selectedModel = m }
                                                } label: {
                                                    PlainModelRow(model: m, selected: vm.selectedModel.id == m.id)
                                                }
                                            }
                                        } label: {
                                            HStack {
                                                Text(vm.selectedModel.menuTitle).font(.caption.weight(.semibold)).lineLimit(1).foregroundColor(.primary)
                                                Spacer()
                                                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10)).foregroundColor(.secondary)
                                            }
                                            .padding(.horizontal, 10).padding(.vertical, 8)
                                            .cleanLiquidButton()
                                        }
                                        .disabled(vm.isRunning)
                                        Button { showModelSheet = true } label: {
                                            Text("管理").font(.caption).foregroundColor(.secondary)
                                        }.disabled(vm.isRunning)
                                    }
                                    Text(vm.selectedModel.detail).font(.caption2).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }

                        paramRow("范围") {
                            CleanChipGroup(options: durOptions, selection: durBinding)
                        }
                        paramRow("锐度") {
                            CleanChipGroup(options: sharpnessOptions, selection: $sharpnessRaw)
                        }

                        Text(vm.durationIndex == 3 && vm.overrideMaxDuration == nil
                             ? "直接读取完整视频并输出完整音轨 · 原生尺度推理提速"
                             : "当前仅输出视频前段片段 · 切回「完整」即可处理整段视频")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                    .cleanCard()
                    .disabled(vm.isRunning)
                    .opacity(vm.isRunning ? 0.78 : 1)
                    .animation(uiSpring, value: vm.isRunning)

                    // 3. 开始/停止合一主按钮
                    Button {
                        if vm.isRunning { vm.stop() } else { vm.start() }
                    } label: {
                        let canStart = vm.inputURL != nil && !otherTaskRunning
                        Text(vm.isRunning ? "停止超分" : (otherTaskRunning ? "其他任务进行中…" : "开始超分"))
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity).frame(height: 48)
                            .contentShape(Capsule())
                            .vsrApplePrimaryGlass(enabled: canStart)
                    }
                    .buttonStyle(CleanPressStyle())
                    .disabled((vm.inputURL == nil || otherTaskRunning) && !vm.isRunning)
                    .animation(uiSpring, value: vm.isRunning)
                    .animation(uiSpring, value: otherTaskRunning)


                }
                .padding(.horizontal, 14).padding(.top, 6).padding(.bottom, 96)
            }
            .background(GlassBackdrop(isRunning: vm.isRunning || otherTaskRunning))
            .vsrBottomSoftEdge()
            .navigationBarHidden(true)
            .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [UTType.movie, UTType.video], allowsMultipleSelection: false) { res in
                if case .success(let urls) = res, let u = urls.first { vm.importExternalVideo(u) }
            }
            .sheet(isPresented: $showModelSheet) {
                ModelManagerSheet(vm: vm)
            }
            .sheet(isPresented: $showPreviewSheet) {
                MaterialZoomSheet(image: vm.origImage, title: vm.inputTitle)
            }
            .sheet(isPresented: $showFullPreview) {
                PreviewFullScreenSheet(
                    mode: vm.previewMode,
                    videoURL: currentVideoPreviewURL,
                    videoBadge: currentVideoBadge,
                    orig: vm.previewMode == 1 ? vm.cropOrigImage : vm.origImage,
                    sr: vm.previewMode == 1 ? vm.cropSrImage : vm.srImage,
                    leftTitle: "原图",
                    rightTitle: "AI 超分",
                    title: vm.previewMode == 2 ? currentVideoBadge : (vm.previewMode == 1 ? "局部细节对比" : "滑块对比")
                )
            }
            .onChange(of: vm.outputURL) { _, newURL in
                // 成片生成后自动切到视频预览，直接在预览框里播放结果
                if newURL != nil, !vm.isRunning {
                    withAnimation(uiSpring) { vm.previewMode = 2 }
                }
            }
            .sheet(isPresented: $showAlbumPicker, onDismiss: {
                if !albumLoadStarted {
                    vm.finishPickedVideoImport(.failure(CancellationError()))
                }
            }) {
                AlbumPickerSheet(
                    kind: .video,
                    isPresented: $showAlbumPicker,
                    onStart: {
                        albumLoadStarted = true
                        vm.startPickedVideoImport()
                    },
                    onProgress: { vm.updatePickedVideoImportProgress($0) },
                    onNote: { vm.updatePickedVideoImportNote($0) },
                    onResult: { res in
                        albumLoadStarted = false
                        vm.finishPickedVideoImport(res)
                    }
                )
            }
        }
    }

    // MARK: - 预览框子组件

    private var previewSegmented: some View {
        HStack(spacing: 2) {
            ForEach(Array([(0, "滑块对比"), (1, "局部细节"), (2, "视频预览")].enumerated()), id: \.offset) { _, item in
                let selected = vm.previewMode == item.0
                Button {
                    withAnimation(reduceMotion ? .easeOut(duration: 0.15) : VSRAnim.morph) {
                        vm.previewMode = item.0
                    }
                } label: {
                    Text(item.1)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(selected ? .primary : .secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .contentShape(Capsule())
                        .background {
                            if selected {
                                GlassLensView()
                                    .matchedGeometryEffect(id: "previewSegActive", in: previewSegNS)
                            }
                        }
                }
                .buttonStyle(CleanPressStyle())
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(0.05)))
    }

    @ViewBuilder
    private var previewContainer: some View {
        Group {
            if vm.previewMode == 1 {
                BeforeAfterCompareView(
                    orig: vm.cropOrigImage, sr: vm.cropSrImage,
                    leftTitle: "原图局部", rightTitle: "AI 局部",
                    height: previewBoxHeight
                )
            } else if vm.previewMode == 2 {
                VideoPreviewPanel(
                    url: currentVideoPreviewURL,
                    badge: currentVideoBadge,
                    height: previewBoxHeight,
                    onExpand: { showFullPreview = true }
                )
            } else {
                BeforeAfterCompareView(
                    orig: vm.origImage, sr: vm.srImage,
                    leftTitle: "原图", rightTitle: "AI 超分",
                    height: previewBoxHeight
                )
            }
        }
        .id(vm.previewMode)
        .transition(.opacity)
    }

    private var previewHint: String {
        switch vm.previewMode {
        case 1: return "局部放大对比 · 支持 1–8× 缩放并拖动调整查看位置"
        case 2: return vm.outputURL != nil ? "可直接播放超分成片，点击右上角按钮全屏" : "尚未生成成片，当前可预览原始视频"
        default: return "拖动对比线对比 · 双指放大后单指拖动调位置（最高 8×）"
        }
    }

    @ViewBuilder
    private func quickPresetChip(title: String, value: Int?, native: Bool) -> some View {
        let selected: Bool = native
            ? (vm.scaleChoice == "native")
            : (vm.scaleChoice == "auto" && value != nil && abs(vm.targetShortEdgeValue - (value ?? -100)) <= 4)
        Button {
            withAnimation(reduceMotion ? .easeOut(duration: 0.15) : VSRAnim.snappy) {
                if native { vm.useNativeModelScale() }
                else if let value = value { vm.setTargetShortEdge(value) }
            }
        } label: {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundColor(selected ? .primary : .secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(Capsule().fill(selected ? Color.primary.opacity(0.14) : Color.primary.opacity(0.05)))
                .overlay(Capsule().strokeBorder(Color.primary.opacity(selected ? 0.16 : 0.04), lineWidth: 0.6))
                .contentShape(Capsule())
        }
        .buttonStyle(CleanPressStyle())
    }

    private func paramRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.caption).foregroundColor(.secondary).frame(width: 38, alignment: .leading)
            content()
        }
    }
}

/// 模型库小弹窗（导入外部模型、删除自定义模型都收在这里，不堆主界面）
struct ModelManagerSheet: View {
    @ObservedObject var vm: VideoSRViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var showImport = false

    var body: some View {
        NavigationStack {
            List {
                Section("导入外部模型（最大 2GB）") {
                    Button {
                        showImport = true
                    } label: {
                        Label(vm.isImportingModel ? "正在导入解析…" : "从文件导入模型（.zip / .mlpackage 等）", systemImage: "square.and.arrow.down")
                    }
                    .disabled(vm.isImportingModel)
                    if !vm.modelImportStatus.isEmpty {
                        Text(vm.modelImportStatus).font(.caption).foregroundColor(.secondary)
                    }
                }
                let custom = vm.customModels
                if !custom.isEmpty {
                    Section("已导入的自定义模型（左滑删除）") {
                        ForEach(custom) { m in
                            Text(m.title)
                        }
                        .onDelete { idx in
                            for i in idx { vm.deleteCustomModel(custom[i]) }
                        }
                    }
                }
            }
            .navigationTitle("模型库管理")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { vm.loadCustomModels(scanUnlisted: true) }
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } } }
            .fileImporter(isPresented: $showImport, allowedContentTypes: [UTType.zip, UTType(filenameExtension: "mlpackage") ?? .package, UTType(filenameExtension: "mlmodelc") ?? .bundle, UTType(filenameExtension: "mlmodel") ?? .data], allowsMultipleSelection: true) { res in
                if case .success(let urls) = res {
                    vm.importModelFiles(urls)
                }
            }
        }
    }
}

import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// 统一轻量按压反馈（只变换 transform/opacity，不触发大面积毛玻璃重采样）
struct CleanPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.965 : 1)
            .opacity(configuration.isPressed ? 0.86 : 1)
            .animation(VSRAnim.snappy, value: configuration.isPressed)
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
                .foregroundColor(selected ? (cs == .dark ? Color.black : Color.white) : .primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .contentShape(Capsule())
        }
        .buttonStyle(CleanPressStyle())
        .background(Capsule().fill(selected ? (cs == .dark ? Color.white : Color.black) : Color.primary.opacity(0.06)))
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
            content.glassEffect(.regular.tint(Color.primary.opacity(0.05)).interactive(), in: Capsule())
        } else {
            content
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.6))
        }
    }
}

extension View {
    func cleanLiquidButton() -> some View { modifier(CleanLiquidButtonMod()) }
}

/// 带滑动选中胶囊的分段选项：iOS 26+ 用 GlassEffectContainer + glassEffectID 做液态形变滑动（同底部 TabView 透镜原理）
struct CleanChipGroup: View {
    let options: [CleanChipOption]
    @Binding var selection: String
    @Environment(\.colorScheme) private var cs
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false
    @Namespace private var pillNS

    private var liquidGlassEnabled: Bool {
        if #available(iOS 26.0, *) { return !lowPowerUI }
        return false
    }

    var body: some View {
        Group {
            if liquidGlassEnabled {
                if #available(iOS 26.0, *) {
                    GlassEffectContainer(spacing: 8) { chipRow }
                } else {
                    chipRow
                }
            } else {
                chipRow
            }
        }
    }

    private var chipRow: some View {
        HStack(spacing: 5) {
            ForEach(options) { opt in
                let isSelected = selection == opt.id
                Button {
                    withAnimation(reduceMotion ? nil : VSRAnim.snappy) {
                        selection = opt.id
                    }
                } label: {
                    Text(opt.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(textColor(isSelected: isSelected))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .contentShape(Capsule())
                        .modifier(ChipSelectionMod(isSelected: isSelected, liquid: liquidGlassEnabled, cs: cs, ns: pillNS))
                }
                .buttonStyle(CleanPressStyle())
            }
        }
        .background {
            if !liquidGlassEnabled {
                Capsule().fill(Color.primary.opacity(0.04))
            }
        }
    }

    private func textColor(isSelected: Bool) -> Color {
        if !isSelected { return .primary }
        return liquidGlassEnabled ? .primary : (cs == .dark ? .black : .white)
    }
}

/// 直接作用在标签上的选中背景：液态玻璃必须挂在内容视图本身，文字才不会被玻璃层盖住
private struct ChipSelectionMod: ViewModifier {
    let isSelected: Bool
    let liquid: Bool
    let cs: ColorScheme
    let ns: Namespace.ID

    func body(content: Content) -> some View {
        if liquid {
            if #available(iOS 26.0, *) {
                if isSelected {
                    content
                        .glassEffect(.regular.tint(Color.primary.opacity(0.14)).interactive(), in: Capsule())
                        .glassEffectID("activePill", in: ns)
                } else {
                    content.background(Capsule().fill(Color.primary.opacity(0.045)))
                }
            } else {
                legacy(content)
            }
        } else {
            legacy(content)
        }
    }

    @ViewBuilder
    private func legacy(_ content: Content) -> some View {
        if isSelected {
            content
                .background(Capsule().fill(cs == .dark ? Color.white : Color.black))
                .matchedGeometryEffect(id: "activePill", in: ns)
        } else {
            content.background(Capsule().fill(Color.primary.opacity(0.05)))
        }
    }
}

/// 主参数卡片样式（省电模式用实色卡片，避免流光背景穿透多层毛玻璃采样）
private struct CleanCardMod: ViewModifier {
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false
    @Environment(\.colorScheme) private var cs

    func body(content: Content) -> some View {
        content
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(lowPowerUI ? (cs == .dark ? Color(white: 0.11) : Color.white) : Color.clear)
            )
            .background {
                if !lowPowerUI {
                    RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.ultraThinMaterial)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7))
    }
}
extension View { func cleanCard() -> some View { self.modifier(CleanCardMod()) } }

struct CleanSRView: View {
    @Environment(\.colorScheme) private var cs
    @ObservedObject var vm: VideoSRViewModel
    @ObservedObject private var lifecycle = TaskLifecycleCenter.shared
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false

    @State private var photoItem: PhotosPickerItem?
    @State private var showFilePicker = false
    @State private var showModelSheet = false
    @State private var showPreviewSheet = false

    @AppStorage("vsr_sharpness_style") private var sharpnessRaw: String = "balanced"
    private let sharpnessOptions = [
        CleanChipOption(id: "natural", title: "自然"),
        CleanChipOption(id: "balanced", title: "均衡"),
        CleanChipOption(id: "sharp", title: "高锐")
    ]

    private let resOptions = [
        CleanChipOption(id: "720", title: "720P"),
        CleanChipOption(id: "1080", title: "1080P"),
        CleanChipOption(id: "2k", title: "2K"),
        CleanChipOption(id: "4k", title: "4K"),
        CleanChipOption(id: "native", title: "原生")
    ]
    private let scaleOptions = [
        CleanChipOption(id: "auto", title: "自动"),
        CleanChipOption(id: "1", title: "1×"),
        CleanChipOption(id: "2", title: "2×"),
        CleanChipOption(id: "4", title: "4×"),
        CleanChipOption(id: "native", title: "原生")
    ]
    private let durOptions = [
        CleanChipOption(id: "0", title: "3秒"),
        CleanChipOption(id: "1", title: "5秒"),
        CleanChipOption(id: "2", title: "10秒"),
        CleanChipOption(id: "3", title: "完整")
    ]

    private var resBinding: Binding<String> {
        Binding(
            get: { vm.scaleChoice == "auto" ? vm.selectedRes.id : "" },
            set: { id in
                if let r = ResPreset.all.first(where: { $0.id == id }) { vm.selectedRes = r }
                vm.overrideTargetShortEdge = nil
                vm.scaleChoice = "auto"
            }
        )
    }

    private var scaleBinding: Binding<String> {
        Binding(get: { vm.scaleChoice }, set: { vm.scaleChoice = $0 })
    }

    private var durBinding: Binding<String> {
        Binding(
            get: { vm.overrideMaxDuration == nil ? String(vm.durationIndex) : "" },
            set: { if let i = Int($0) { vm.durationIndex = i; vm.overrideMaxDuration = nil } }
        )
    }

    private var otherTaskRunning: Bool { lifecycle.isBusy && !vm.isRunning }

    var body: some View {
        NavigationStack {
            ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("ZHYRS").font(.system(size: 25, weight: .bold, design: .rounded))
                            Spacer()
                            Text("超分辨率").font(.subheadline).foregroundColor(.secondary)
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
                                Spacer(minLength: 0)
                            }
                            .animation(VSRAnim.snappy, value: vm.origImage != nil)
                            .animation(VSRAnim.snappy, value: vm.isImportingMedia)

                            HStack(spacing: 8) {
                                PhotosPicker(selection: $photoItem, matching: .videos) {
                                    Text("相册").font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 7)
                                }
                                .buttonStyle(CleanPressStyle())
                                .cleanLiquidButton()
                                .disabled(vm.isRunning || vm.isImportingMedia)

                                Button { showFilePicker = true } label: {
                                    Text("文件").font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 7)
                                }
                                .buttonStyle(CleanPressStyle())
                                .cleanLiquidButton()
                                .disabled(vm.isRunning || vm.isImportingMedia)
                            }
                            if vm.isImportingMedia {
                                HStack(spacing: 8) {
                                    ProgressView().scaleEffect(0.75)
                                    Text(vm.mediaImportStatus).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                                    Spacer()
                                    Button("取消") { vm.cancelMediaImport() }.font(.caption2).buttonStyle(.plain)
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

                        // 2. 四行精简参数
                        VStack(alignment: .leading, spacing: 10) {
                            paramRow("分辨率") {
                                CleanChipGroup(options: resOptions, selection: resBinding)
                            }
                            paramRow("模型") {
                                HStack(spacing: 8) {
                                    Menu {
                                        ForEach(vm.allModels) { m in
                                            Button {
                                                vm.selectedModel = m
                                            } label: {
                                                Label("\(m.title)（\(m.scale)×）", systemImage: vm.selectedModel.id == m.id ? "checkmark" : "circle")
                                            }
                                        }
                                    } label: {
                                        HStack {
                                            Text(vm.selectedModel.title).font(.caption.weight(.semibold)).lineLimit(1)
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
                            }
                            paramRow("倍率") {
                                CleanChipGroup(options: scaleOptions, selection: scaleBinding)
                            }
                            paramRow("范围") {
                                CleanChipGroup(options: durOptions, selection: durBinding)
                            }
                            paramRow("锐度") {
                                CleanChipGroup(options: sharpnessOptions, selection: $sharpnessRaw)
                            }
                        }
                        .cleanCard()
                        .disabled(vm.isRunning)
                        .opacity(vm.isRunning ? 0.78 : 1)
                        .animation(VSRAnim.snappy, value: vm.isRunning)

                        // 3. 开始/停止合一主按钮
                        Button {
                            if vm.isRunning { vm.stop() } else { vm.start() }
                        } label: {
                            Text(vm.isRunning ? "停止超分" : (otherTaskRunning ? "其他任务进行中…" : "开始超分"))
                                .font(.subheadline.weight(.bold))
                                .frame(maxWidth: .infinity).padding(.vertical, 13)
                                .foregroundColor(vm.inputURL == nil && !vm.isRunning ? .secondary : (vm.isRunning || otherTaskRunning ? .primary : (cs == .dark ? Color.black : Color.white)))
                                .background(Capsule().fill(vm.isRunning ? Color.primary.opacity(0.12) : ((vm.inputURL == nil || otherTaskRunning) ? Color.primary.opacity(0.08) : (cs == .dark ? Color.white : Color.black))))
                        }
                        .buttonStyle(CleanPressStyle())
                        .disabled((vm.inputURL == nil || otherTaskRunning) && !vm.isRunning)
                        .animation(VSRAnim.snappy, value: vm.isRunning)
                        .animation(VSRAnim.snappy, value: otherTaskRunning)

                        // 4. 进度与拉杆对比
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(vm.stage).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Spacer()
                                Text("\(Int(vm.percent.rounded()))%")
                                    .font(.subheadline.weight(.bold)).monospacedDigit()
                                    .contentTransition(.numericText())
                                    .animation(VSRAnim.snappy, value: Int(vm.percent.rounded()))
                            }
                            ProgressView(value: min(100, max(0, vm.percent)), total: 100)
                                .tint(.primary)
                                .animation(VSRAnim.gentle, value: vm.percent)
                            Text(vm.statsLine).font(.caption2).foregroundColor(.secondary).lineLimit(1)

                            HStack {
                                Button { withAnimation(VSRAnim.snappy) { vm.previewMode = 0 } } label: {
                                    Text("滑块对比").font(.caption.weight(vm.previewMode == 0 ? .bold : .regular))
                                        .foregroundColor(vm.previewMode == 0 ? .primary : .secondary)
                                }.buttonStyle(.plain)
                                Button { withAnimation(VSRAnim.snappy) { vm.previewMode = 1 } } label: {
                                    Text("1:1 细节").font(.caption.weight(vm.previewMode == 1 ? .bold : .regular))
                                        .foregroundColor(vm.previewMode == 1 ? .primary : .secondary)
                                }.buttonStyle(.plain)
                                Spacer()
                                Text(vm.estOutputText).font(.caption2).foregroundColor(.secondary)
                            }

                            Group {
                                if vm.previewMode == 1 {
                                    BeforeAfterCompareView(orig: vm.cropOrigImage, sr: vm.cropSrImage, leftTitle: "原图 1:1", rightTitle: "AI 1:1", height: 195)
                                        .transition(.opacity)
                                } else {
                                    BeforeAfterCompareView(orig: vm.origImage, sr: vm.srImage, leftTitle: "原图", rightTitle: "AI 超分", height: 205)
                                        .transition(.opacity)
                                }
                            }
                            .frame(height: 205)
                            .animation(VSRAnim.snappy, value: vm.previewMode)

                            if let out = vm.outputURL, !vm.isRunning {
                                HStack(spacing: 8) {
                                    Button { vm.saveToPhotos() } label: {
                                        Text(vm.savedToPhotos ? "已保存相册" : "保存到相册")
                                            .font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 9)
                                    }.buttonStyle(CleanPressStyle())
                                    .cleanLiquidButton()
                                    ShareLink(item: out) {
                                        Text("分享").font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 9)
                                            .cleanLiquidButton()
                                    }
                                }
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                            }

                            Button { withAnimation(VSRAnim.snappy) { vm.showLogs.toggle() } } label: {
                                Text(vm.showLogs ? "收起日志 ▴" : "运行日志 ▾").font(.caption2).foregroundColor(.secondary)
                            }.buttonStyle(.plain)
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
                        .animation(VSRAnim.snappy, value: vm.outputURL != nil)
                    }
                    .padding(14)
                    .padding(.bottom, 96)
            }
            .background(GlassBackdrop(isRunning: vm.isRunning || otherTaskRunning))
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [UTType.movie, UTType.video], allowsMultipleSelection: false) { res in
                if case .success(let urls) = res, let u = urls.first { vm.importExternalVideo(u) }
            }
            .onChange(of: photoItem) { _, item in
                guard let item = item else { return }
                // 立即清空 selection，保证下次重选同一张/同一条素材仍会触发 onChange
                photoItem = nil
                vm.importPickedVideo(item)
            }
            .sheet(isPresented: $showModelSheet) {
                ModelManagerSheet(vm: vm)
            }
            .sheet(isPresented: $showPreviewSheet) {
                MaterialZoomSheet(image: vm.origImage, title: vm.inputTitle)
            }
        }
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

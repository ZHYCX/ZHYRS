import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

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
        .buttonStyle(.plain)
        .background(Capsule().fill(selected ? (cs == .dark ? Color.white : Color.black) : Color.primary.opacity(0.06)))
    }
}

/// 主参数卡片样式（轻量、无多层折射）
private struct CleanCardMod: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(12)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7))
    }
}
extension View { func cleanCard() -> some View { self.modifier(CleanCardMod()) } }

struct CleanSRView: View {
    @Environment(\.colorScheme) private var cs
    @ObservedObject var vm: VideoSRViewModel
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false

    @State private var photoItem: PhotosPickerItem?
    @State private var showFilePicker = false
    @State private var showModelSheet = false
    @State private var showPreviewSheet = false

    private let resShortNames = ["720P", "1080P", "2K", "4K", "原生"]
    private let durShortNames = ["3秒", "5秒", "10秒", "完整"]

    var body: some View {
        NavigationStack {
            ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        // 顶部简洁标题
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
                                    }.buttonStyle(.plain)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(vm.inputURL != nil ? vm.inputTitle : "未选择视频").font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text(vm.inputURL != nil ? vm.inputDetail : "从相册或文件添加视频素材").font(.caption).foregroundColor(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            HStack(spacing: 8) {
                                PhotosPicker(selection: $photoItem, matching: .videos) {
                                    Text("相册").font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 7)
                                }
                                .buttonStyle(.plain)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                                .disabled(vm.isRunning)

                                Button { showFilePicker = true } label: {
                                    Text("文件").font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 7)
                                }
                                .buttonStyle(.plain)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                                .disabled(vm.isRunning)
                            }
                        }
                        .cleanCard()

                        if vm.showResumeBanner {
                            Text("上次未跑完：素材已恢复（当前已自动切稳定CPU），可直接点开始超分继续")
                                .font(.caption2).foregroundColor(.secondary).padding(.horizontal, 4)
                        }

                        // 2. 四行精简参数
                        VStack(alignment: .leading, spacing: 10) {
                            paramRow("分辨率") {
                                HStack(spacing: 5) {
                                    ForEach(ResPreset.all.indices, id: \.self) { i in
                                        CleanChip(title: resShortNames[i], selected: vm.scaleChoice == "auto" && vm.selectedRes.id == ResPreset.all[i].id) {
                                            vm.selectedRes = ResPreset.all[i]
                                            vm.overrideTargetShortEdge = nil
                                            vm.scaleChoice = "auto"
                                        }
                                    }
                                }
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
                                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                                    }
                                    .disabled(vm.isRunning)
                                    Button { showModelSheet = true } label: {
                                        Text("管理").font(.caption).foregroundColor(.secondary)
                                    }.disabled(vm.isRunning)
                                }
                            }
                            paramRow("倍率") {
                                HStack(spacing: 5) {
                                    CleanChip(title: "自动", selected: vm.scaleChoice == "auto") { vm.scaleChoice = "auto" }
                                    CleanChip(title: "1×", selected: vm.scaleChoice == "1") { vm.scaleChoice = "1" }
                                    CleanChip(title: "2×", selected: vm.scaleChoice == "2") { vm.scaleChoice = "2" }
                                    CleanChip(title: "4×", selected: vm.scaleChoice == "4") { vm.scaleChoice = "4" }
                                    CleanChip(title: "原生", selected: vm.scaleChoice == "native") { vm.scaleChoice = "native" }
                                }
                            }
                            paramRow("范围") {
                                HStack(spacing: 5) {
                                    ForEach(0..<4, id: \.self) { i in
                                        CleanChip(title: durShortNames[i], selected: vm.durationIndex == i && vm.overrideMaxDuration == nil) {
                                            vm.durationIndex = i
                                            vm.overrideMaxDuration = nil
                                        }
                                    }
                                }
                            }
                        }
                        .cleanCard()
                        .disabled(vm.isRunning)
                        .opacity(vm.isRunning ? 0.75 : 1)

                        // 3. 开始/停止合一主按钮
                        Button {
                            if vm.isRunning { vm.stop() } else { vm.start() }
                        } label: {
                            Text(vm.isRunning ? "停止超分" : "开始超分")
                                .font(.subheadline.weight(.bold))
                                .frame(maxWidth: .infinity).padding(.vertical, 13)
                                .foregroundColor(vm.inputURL == nil && !vm.isRunning ? .secondary : (vm.isRunning ? .primary : (cs == .dark ? Color.black : Color.white)))
                                .background(Capsule().fill(vm.isRunning ? Color.primary.opacity(0.12) : (vm.inputURL == nil ? Color.primary.opacity(0.08) : (cs == .dark ? Color.white : Color.black))))
                        }
                        .buttonStyle(.plain)
                        .disabled(vm.inputURL == nil && !vm.isRunning)

                        // 4. 进度与拉杆对比
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(vm.stage).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Spacer()
                                Text("\(Int(vm.percent.rounded()))%").font(.subheadline.weight(.bold)).monospacedDigit()
                            }
                            ProgressView(value: min(100, max(0, vm.percent)), total: 100).tint(.primary)
                            Text(vm.statsLine).font(.caption2).foregroundColor(.secondary).lineLimit(1)

                            HStack {
                                Button { withAnimation { vm.previewMode = 0 } } label: {
                                    Text("滑块对比").font(.caption.weight(vm.previewMode == 0 ? .bold : .regular))
                                        .foregroundColor(vm.previewMode == 0 ? .primary : .secondary)
                                }.buttonStyle(.plain)
                                Button { withAnimation { vm.previewMode = 1 } } label: {
                                    Text("1:1 细节").font(.caption.weight(vm.previewMode == 1 ? .bold : .regular))
                                        .foregroundColor(vm.previewMode == 1 ? .primary : .secondary)
                                }.buttonStyle(.plain)
                                Spacer()
                                Text(vm.estOutputText).font(.caption2).foregroundColor(.secondary)
                            }

                            if vm.previewMode == 1 {
                                BeforeAfterCompareView(orig: vm.cropOrigImage, sr: vm.cropSrImage, leftTitle: "原图 1:1", rightTitle: "AI 1:1", height: 195)
                            } else {
                                BeforeAfterCompareView(orig: vm.origImage, sr: vm.srImage, leftTitle: "原图", rightTitle: "AI 超分", height: 205)
                            }

                            if let out = vm.outputURL, !vm.isRunning {
                                HStack(spacing: 8) {
                                    Button { vm.saveToPhotos() } label: {
                                        Text(vm.savedToPhotos ? "已保存相册" : "保存到相册")
                                            .font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 9)
                                            .background(Capsule().fill(Color.primary.opacity(0.09)))
                                    }.buttonStyle(.plain)
                                    ShareLink(item: out) {
                                        Text("分享").font(.caption.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 9)
                                            .background(Capsule().fill(Color.primary.opacity(0.09)))
                                    }
                                }
                            }

                            Button { withAnimation { vm.showLogs.toggle() } } label: {
                                Text(vm.showLogs ? "收起日志 ▴" : "运行日志 ▾").font(.caption2).foregroundColor(.secondary)
                            }.buttonStyle(.plain)
                            if vm.showLogs {
                                ScrollView {
                                    LazyVStack(alignment: .leading, spacing: 2) {
                                        ForEach(Array(vm.logs.suffix(40).enumerated()), id: \.offset) { _, l in
                                            Text(l).font(.system(size: 9, design: .monospaced)).foregroundColor(.secondary)
                                        }
                                    }
                                }.frame(height: 110)
                            }
                        }
                        .cleanCard()
                    }
                    .padding(14)
                    .padding(.bottom, 72)
            }
            .background(GlassBackdrop(isRunning: vm.isRunning))
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [UTType.movie, UTType.video], allowsMultipleSelection: false) { res in
                if case .success(let urls) = res, let u = urls.first { vm.setInput(u) }
            }
            .onChange(of: photoItem) { _, item in
                guard let item = item else { return }
                Task {
                    if let mv = try? await item.loadTransferable(type: PickedMovie.self) {
                        await MainActor.run { vm.setInput(mv.url) }
                    }
                }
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
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } } }
            .fileImporter(isPresented: $showImport, allowedContentTypes: [UTType.zip, UTType(filenameExtension: "mlpackage") ?? .package, UTType(filenameExtension: "mlmodelc") ?? .bundle, UTType(filenameExtension: "mlmodel") ?? .data], allowsMultipleSelection: true) { res in
                if case .success(let urls) = res {
                    let scoped = urls.map { u -> URL in
                        let acc = u.startAccessingSecurityScopedResource()
                        _ = acc
                        return u
                    }
                    vm.importModelFiles(scoped)
                }
            }
        }
    }
}

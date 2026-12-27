import SwiftUI
import AppKit

/// macOS 根视图：四菜单底部玻璃栏（超分辨率 / 补帧 / 图片超分 / 设置）与全局液态玻璃风格
struct ContentView: View {
    @StateObject private var videoVM = VideoSRViewModel()
    @AppStorage("mac_appearance_mode") private var appearanceMode: Int = 0
    @AppStorage("pro_unlocked") private var proUnlocked: Bool = false
    @AppStorage("mac_low_power_ui") private var lowPowerUI: Bool = false

    private let initialTab: Int
    @State private var selectedTab: Int = 0
    @Namespace private var bottomNS

    private let tabItems: [(title: String, icon: String)] = [
        ("超分辨率", "sparkles"),
        ("补帧", "forward.frame"),
        ("图片超分", "photo"),
        ("设置", "gearshape")
    ]

    init() {
        let a = ProcessInfo.processInfo.arguments
        var t = 0
        if let i = a.firstIndex(of: "-tab"), i + 1 < a.count, let v = Int(a[i + 1]), (0...3).contains(v) { t = v }
        initialTab = t
        _selectedTab = State(initialValue: t)
    }

    private var preferredScheme: ColorScheme? { appearanceMode == 1 ? .light : (appearanceMode == 2 ? .dark : nil) }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                page(0) { MacVideoSRView(vm: videoVM) }
                page(1) { MacInterpView(videoVM: videoVM) }
                page(2) { MacImageSRView(videoVM: videoVM) }
                page(3) { MacSettingsView(videoVM: videoVM) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            bottomBar
                .padding(.horizontal, 20)
                .padding(.bottom, 10)
                .padding(.top, 4)
        }
        .preferredColorScheme(preferredScheme)
        .frame(minWidth: 900, minHeight: 720)
        .background(MacPageBackground())
        .navigationTitle(proUnlocked ? "ZHYRsPro" : "ZHYRS")
        .onAppear {
            AppDelegate.sharedVM = videoVM
            selectedTab = initialTab
            if ProcessInfo.processInfo.arguments.contains("-qaLog") {
                let line = "ARGS: \(ProcessInfo.processInfo.arguments.joined(separator: " "))\nINIT_TAB: \(initialTab)\n"
                if let u = ProcessInfo.processInfo.arguments.firstIndex(of: "-qaLog"), u + 1 < ProcessInfo.processInfo.arguments.count {
                    let p = ProcessInfo.processInfo.arguments[u + 1]
                    if !FileManager.default.fileExists(atPath: p) { try? "".write(toFile: p, atomically: true, encoding: .utf8) }
                    if let fh = FileHandle(forWritingAtPath: p) { fh.seekToEndOfFile(); fh.write(line.data(using: .utf8)!); try? fh.close() }
                }
            }
            DispatchQueue.main.async {
                for w in NSApp.windows { w.title = self.proUnlocked ? "ZHYRsPro" : "ZHYRS" }
            }
        }
        .onChange(of: proUnlocked) { _, v in
            for w in NSApp.windows { w.title = v ? "ZHYRsPro" : "ZHYRS" }
        }
        .onOpenURL { url in routeOpen(url) }
        .onReceive(NotificationCenter.default.publisher(for: .init("MacOpenMediaFile"))) { note in
            if let u = note.object as? URL { routeOpen(u) }
        }
    }

    private func routeOpen(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        if MacEngineSupport.imageExts.contains(ext) {
            selectedTab = 2
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                NotificationCenter.default.post(name: .init("MacImportImageURL"), object: url)
            }
        } else {
            selectedTab = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { videoVM.setInput(url) }
        }
    }

    @ViewBuilder
    private func page<C: View>(_ tag: Int, @ViewBuilder content: () -> C) -> some View {
        let active = selectedTab == tag
        content()
            .opacity(active ? 1 : 0)
            .scaleEffect(active ? 1 : 0.985)
            .offset(y: active ? 0 : 8)
            .allowsHitTesting(active)
            .accessibilityHidden(!active)
            .zIndex(active ? 1 : 0)
            .animation(.spring(response: 0.32, dampingFraction: 0.84), value: selectedTab)
    }

    private var bottomBarBody: some View {
        GeometryReader { geo in
            let stepW = (max(1, geo.size.width) - 10) / 4
            HStack(spacing: 6) {
            ForEach(0..<4, id: \.self) { idx in
                let sel = selectedTab == idx
                Button {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.72)) { selectedTab = idx }
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: tabItems[idx].icon)
                            .font(.system(size: 15, weight: .semibold))
                            .symbolRenderingMode(.hierarchical)
                        Text(tabItems[idx].title)
                            .font(.system(size: 10.5, weight: sel ? .semibold : .medium))
                    }
                    .foregroundColor(sel ? Color.primary : Color.primary.opacity(0.65))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .padding(.vertical, 4)
                    .contentShape(Capsule())
                    .background {
                        if sel {
                            MacLensCapsule()
                                .matchedGeometryEffect(id: "bottomTabLens", in: bottomNS)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(5)
        .background(
            Capsule()
                .fill(.ultraThinMaterial)
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.8))
        )
        .shadow(color: Color.black.opacity(0.10), radius: 12, x: 0, y: 4)
        .contentShape(Capsule())
        .highPriorityGesture(
            DragGesture(minimumDistance: 8)
                .onChanged { g in
                    let raw = (g.location.x - 5) / max(1, stepW)
                    let idx = min(3, max(0, Int(raw.rounded(.down))))
                    if idx != selectedTab {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.72)) { selectedTab = idx }
                    }
                }
        )
        }
        .frame(height: 58)
        .frame(maxWidth: 560)
    }

    @available(macOS 26.0, *)
    private var liquidBottomHStack: some View {
        HStack(spacing: 8) {
            ForEach(0..<4, id: \.self) { idx in
                let sel = selectedTab == idx
                Button {
                    withAnimation(.spring(response: 0.44, dampingFraction: 0.68)) { selectedTab = idx }
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: tabItems[idx].icon)
                            .font(.system(size: 15, weight: .semibold))
                            .symbolRenderingMode(.hierarchical)
                        Text(tabItems[idx].title)
                            .font(.system(size: 10.5, weight: sel ? .semibold : .medium))
                    }
                    .foregroundColor(sel ? Color.primary : Color.primary.opacity(0.78))
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .padding(.vertical, 5)
                    .padding(.horizontal, 10)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .modifier(MacLiquidLensMod(selected: sel, ns: bottomNS, lensID: "macBottomLiquid"))
            }
        }
    }

    private var bottomBar: some View {
        HStack {
            Spacer(minLength: 0)
            Group {
                if #available(macOS 26.0, *), !lowPowerUI {
                    GlassEffectContainer(spacing: 10) { liquidBottomHStack }
                        .padding(.horizontal, 14)
                        .frame(maxWidth: 560)
                } else {
                    bottomBarBody
                }
            }
            Spacer(minLength: 0)
        }
    }
}

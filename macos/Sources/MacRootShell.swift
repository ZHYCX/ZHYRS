import SwiftUI
import AppKit

/// macOS 根视图：五菜单底部玻璃栏（超分辨率 / 补帧 / 图片超分 / 补帧超分 / 设置）与全局液态玻璃风格
struct ContentView: View {
    @StateObject private var videoVM = VideoSRViewModel()
    @AppStorage("mac_appearance_mode") private var appearanceMode: Int = 0
    @AppStorage("pro_unlocked") private var proUnlocked: Bool = false
    @AppStorage("mac_low_power_ui") private var lowPowerUI: Bool = false

    private let initialTab: Int
    @State private var selectedTab: Int = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let tabItems: [(title: String, icon: String)] = [
        ("超分辨率", "sparkles"),
        ("补帧", "forward.frame"),
        ("图片超分", "photo"),
        ("补帧超分", "wand.and.stars"),
        ("设置", "gearshape")
    ]

    init() {
        let a = ProcessInfo.processInfo.arguments
        var t = 0
        if let i = a.firstIndex(of: "-tab"), i + 1 < a.count, let v = Int(a[i + 1]), (0...4).contains(v) { t = v }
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
                page(3) { MacComboSRView(videoVM: videoVM) }
                page(4) { MacSettingsView(videoVM: videoVM) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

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
        let rel = max(-1, min(1, tag - selectedTab))
        content()
            .opacity(active ? 1 : 0)
            .offset(x: reduceMotion ? 0 : CGFloat(rel) * 20, y: 0)
            .zIndex(active ? 1 : 0)
            .allowsHitTesting(active)
            .accessibilityHidden(!active)
            .animation(reduceMotion ? .easeOut(duration: 0.14) : .interpolatingSpring(mass: 0.88, stiffness: 300, damping: 27, initialVelocity: 0), value: selectedTab)
    }

    @StateObject private var tabLensPhysics = LiquidLensPhysics()
    @State private var lensDraggingNow = false
    @Environment(\.colorScheme) private var shellCS

    private var bottomBarBody: some View {
        GeometryReader { geo in
            let innerW = max(1, geo.size.width)
            let slotW = innerW / 5
            let lensW = max(40, slotW - 6)
            let selCenter = slotW * (CGFloat(selectedTab) + 0.5)
            let barH: CGFloat = 52
            let b = tabLensPhysics.bounds
            ZStack(alignment: .topLeading) {
                MacLensCapsule()
                    .modifier(MacLiquidPhysicsLensFrame(left: b.x, right: b.y, baseW: lensW, centerY: barH * 0.5, height: 44))
                    .allowsHitTesting(false)

                HStack(spacing: 0) {
                    ForEach(0..<5, id: \.self) { idx in
                        let sel = selectedTab == idx
                        Button {
                            selectedTab = idx
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: tabItems[idx].icon)
                                    .font(.system(size: 15, weight: sel ? .semibold : .medium))
                                    .symbolRenderingMode(.hierarchical)
                                    .contentTransition(.symbolEffect(.replace))
                                Text(tabItems[idx].title)
                                    .font(.system(size: 10.5, weight: sel ? .semibold : .medium))
                            }
                            .foregroundColor(sel ? Color.primary : Color.secondary)
                            .frame(width: slotW, height: barH)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(MacChipPressStyle())
                    }
                }
                .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.28, dampingFraction: 0.9), value: selectedTab)
            }
            .frame(width: innerW, height: barH)
            .contentShape(Capsule())
            .onAppear {
                if !tabLensPhysics.isRunning { tabLensPhysics.placeImmediately(center: selCenter, width: lensW) }
            }
            .onChange(of: selCenter) { _, nc in
                guard !lensDraggingNow else { return }
                if reduceMotion { tabLensPhysics.placeImmediately(center: nc, width: lensW) }
                else { tabLensPhysics.moveTarget(center: nc, width: lensW) }
            }
            .onChange(of: innerW) { _, _ in
                tabLensPhysics.placeImmediately(center: selCenter, width: lensW)
            }
            .onChange(of: lensDraggingNow) { _, dragging in
                guard !dragging else { return }
                if reduceMotion { tabLensPhysics.placeImmediately(center: selCenter, width: lensW) }
                else { tabLensPhysics.moveTarget(center: selCenter, width: lensW) }
            }
            .highPriorityGesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .local)
                    .onChanged { g in
                        let minX = slotW * 0.5 + 3
                        let maxX = max(minX, innerW - slotW * 0.5 - 3)
                        let fx = min(maxX, max(minX, g.location.x))
                        if !lensDraggingNow { lensDraggingNow = true }
                        if reduceMotion { tabLensPhysics.placeImmediately(center: fx, width: lensW) }
                        else { tabLensPhysics.moveTarget(center: fx, width: lensW) }
                        let idx = max(0, min(4, Int((fx / max(1, slotW)).rounded(.down))))
                        if idx != selectedTab { selectedTab = idx }
                    }
                    .onEnded { _ in lensDraggingNow = false }
            )
        }
        .padding(4)
        .background(
            Capsule()
                .fill(shellCS == .dark ? Color(white: 0.10) : Color(white: 0.945))
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.6))
        )
        .shadow(color: Color.black.opacity(shellCS == .dark ? 0.4 : 0.08), radius: 18, x: 0, y: 6)
        .frame(height: 60)
        .frame(maxWidth: 580)
    }

    private var bottomBar: some View {
        HStack {
            Spacer(minLength: 0)
            bottomBarBody
            Spacer(minLength: 0)
        }
    }
}

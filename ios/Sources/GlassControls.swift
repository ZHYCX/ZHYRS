import SwiftUI
import QuartzCore

/// 官方黑白极简 Liquid Glass 主题：纯白底黑字 / 纯黑底白字，accent 语义为黑白主色。
enum LiquidGlassTheme {
    static var accent: Color { Color.primary }
    static func onPrimary(_ cs: ColorScheme) -> Color { cs == .dark ? Color.black : Color.white }
}

/// 速度驱动形变透镜：根据相邻帧位移计算横向拉伸与纵向压缩，松手或点按随弹簧插值自动回弹。
struct LiquidStretchLens: ViewModifier {
    var x: CGFloat
    var y: CGFloat
    var w: CGFloat
    var h: CGFloat
    var stretchCap: CGFloat = 0.24
    var stretch: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .frame(width: w, height: h)
            .scaleEffect(x: 1 + min(stretchCap, stretch), y: max(0.85, 1 - stretch * 0.45), anchor: .center)
            .position(x: x, y: y)
    }
}

// MARK: - 单层无色玻璃透镜（外轨道不使用 glassEffect，避免玻璃套玻璃发灰）
struct GlassLensView: View {
    var prism: CGFloat = 0.16
    var sheen: CGFloat = 0
    @Environment(\.colorScheme) private var cs
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false

    private var rimColors: [Color] {
        let a = min(1.0, max(0.35, 0.48 + prism * 0.5))
        return [
            .clear,
            Color(red: 0.32, green: 0.86, blue: 1.0).opacity(a),
            Color(red: 0.66, green: 0.44, blue: 1.0).opacity(a),
            Color(red: 1.0, green: 0.42, blue: 0.70).opacity(a * 0.9),
            .clear, .clear,
            Color(red: 1.0, green: 0.80, blue: 0.32).opacity(a * 0.85),
            Color(red: 0.35, green: 0.96, blue: 0.74).opacity(a * 0.8),
            .clear
        ]
    }

    var body: some View {
        if #available(iOS 26.0, *), !lowPowerUI {
            Color.clear
                .glassEffect(.regular.interactive(), in: Capsule())
                .overlay(
                    // 玻璃内部色散焦散光带：先模糊再按同一胶囊裁切，外轮廓依然只有一圈
                    Rectangle()
                        .fill(LinearGradient(stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: Color(red: 0.35, green: 0.85, blue: 1).opacity(0.16 + 0.22 * prism), location: 0.18),
                            .init(color: Color(red: 0.72, green: 0.45, blue: 1).opacity(0.15 + 0.25 * prism), location: 0.32),
                            .init(color: Color(red: 1, green: 0.48, blue: 0.76).opacity(0.13 + 0.22 * prism), location: 0.44),
                            .init(color: .clear, location: 0.58),
                            .init(color: Color(red: 1, green: 0.86, blue: 0.38).opacity(0.11 + 0.19 * prism), location: 0.78),
                            .init(color: .clear, location: 0.98)
                        ], startPoint: UnitPoint(x: -0.1 + sheen * 0.3, y: 0.0), endPoint: UnitPoint(x: 1.1 + sheen * 0.3, y: 1.0)))
                        .blur(radius: 6)
                        .clipShape(Capsule())
                )
                .overlay(
                    // 贴合玻璃外缘的彩虹色散高光弧（非闭合均匀圈，只在受光弧段发亮）
                    Capsule()
                        .strokeBorder(AngularGradient(colors: rimColors, center: .center, startAngle: .degrees(sheen * 28 - 30), endAngle: .degrees(330 + sheen * 28)), lineWidth: 1.3 + 0.8 * prism)
                        .blur(radius: 0.45)
                )
                .shadow(color: Color.black.opacity(cs == .dark ? 0.45 : 0.10), radius: 9, x: 0, y: 3)
        } else {
            Capsule()
                .fill(cs == .dark ? Color(white: 0.25) : Color.white)
                .shadow(color: Color.black.opacity(cs == .dark ? 0.35 : 0.10), radius: 6, x: 0, y: 2.5)
        }
    }
}

// MARK: - 右上角弱信息文本（去掉多余玻璃胶囊噪音）
private struct VSRGlassTagMod: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.caption)
            .foregroundColor(.secondary)
    }
}
extension View { func vsrGlassTag() -> some View { self.modifier(VSRGlassTagMod()) } }

// MARK: - 黑白液态玻璃主按钮：黑玻璃白字（浅色）/ 白玻璃黑字（深色），禁用仅降不透明度
private struct ApplePrimaryGlassMod: ViewModifier {
    let enabled: Bool
    @Environment(\.colorScheme) private var cs
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false
    func body(content: Content) -> some View {
        Group {
            if !enabled {
                content
                    .foregroundColor(cs == .dark ? Color.white.opacity(0.52) : Color.black.opacity(0.38))
                    .background(Capsule().fill(Color.primary.opacity(cs == .dark ? 0.14 : 0.08)))
            } else if #available(iOS 26.0, *), !lowPowerUI {
                content
                    .foregroundColor(LiquidGlassTheme.onPrimary(cs))
                    .glassEffect(Glass.regular.tint(cs == .dark ? Color.white : Color.black).interactive(), in: Capsule())
            } else {
                content
                    .foregroundColor(LiquidGlassTheme.onPrimary(cs))
                    .background(Capsule().fill(cs == .dark ? Color.white : Color.black))
            }
        }
    }
}

extension View {
    @ViewBuilder
    func vsrApplePrimaryGlass(enabled: Bool) -> some View {
        self.modifier(ApplePrimaryGlassMod(enabled: enabled))
    }

    @ViewBuilder
    func vsrBottomSoftEdge() -> some View {
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .bottom)
        } else {
            self
        }
    }
}

// MARK: - 黑白玻璃轨道 + 玻璃球滑块
struct GlassRangeSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double = 1
    var onUserChange: (() -> Void)? = nil

    @Environment(\.colorScheme) private var cs
    @Environment(\.isEnabled) private var isEnabled
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false

    private var fraction: CGFloat {
        let span = max(0.0001, range.upperBound - range.lowerBound)
        return CGFloat(min(1.0, max(0.0, (value - range.lowerBound) / span)))
    }

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let inset: CGFloat = 14
            let usable = max(1, w - inset * 2)
            let cx = inset + usable * fraction
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(cs == .dark ? 0.22 : 0.12))
                    .frame(height: 4)
                Capsule()
                    .fill(Color.primary)
                    .frame(width: max(3, cx), height: 4)
                sliderThumb
                    .frame(width: 26, height: 26)
                    .offset(x: cx - 13)
            }
            .frame(height: 34, alignment: .center)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        guard isEnabled else { return }
                        let p = min(1.0, max(0.0, Double((g.location.x - inset) / usable)))
                        let raw = range.lowerBound + p * (range.upperBound - range.lowerBound)
                        let st = max(0.0001, step)
                        let clean = ((raw / st).rounded() * st * 10000.0).rounded() / 10000.0
                        let nv = min(range.upperBound, max(range.lowerBound, clean))
                        if abs(nv - value) > 0.00001 {
                            value = nv
                            onUserChange?()
                        }
                    }
            )
        }
        .frame(height: 34)
        .opacity(isEnabled ? 1 : 0.4)
    }

    @ViewBuilder
    private var sliderThumb: some View {
        if #available(iOS 26.0, *), !lowPowerUI {
            Circle()
                .fill(Color.white.opacity(0.001))
                .glassEffect(.regular.interactive(), in: Circle())
                .shadow(color: Color.black.opacity(cs == .dark ? 0.4 : 0.16), radius: 4, x: 0, y: 2)
        } else {
            Circle()
                .fill(cs == .dark ? Color(white: 0.26) : Color.white)
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.8))
                .shadow(color: Color.black.opacity(cs == .dark ? 0.4 : 0.15), radius: 4, x: 0, y: 2)
        }
    }
}

// MARK: - 兼容保留的原生透镜修饰器
struct IOSLiquidLensMod: ViewModifier {
    let selected: Bool
    let ns: Namespace.ID
    var lensID: String = "activeLiquidLens"
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if selected {
                content
                    .glassEffect(.regular.interactive(), in: Capsule())
                    .glassEffectID(lensID, in: ns)
                    .glassEffectTransition(.matchedGeometry)
            } else {
                content
            }
        } else {
            content
        }
    }
}


// MARK: - 双边缘弹簧液态透镜物理引擎（CADisplayLink 逐显示帧驱动，120Hz 固定子步积分，帧间隔稳定无 sleep 抖动）
private final class LensFrameTarget: NSObject {
    var onFrame: ((CFTimeInterval) -> Void)?
    @objc func tick(_ link: CADisplayLink) { onFrame?(link.timestamp) }
}

@MainActor
final class LiquidLensPhysics: ObservableObject {
    @Published private(set) var bounds: CGPoint = CGPoint(x: 0, y: 0) // x=left, y=right
    @Published private(set) var liftScale: CGFloat = 1.0

    private var curL: CGFloat = 0, curR: CGFloat = 0
    private var vL: CGFloat = 0, vR: CGFloat = 0
    private var tgtL: CGFloat = 0, tgtR: CGFloat = 0
    private var targetCenter: CGFloat = 0
    private var baseW: CGFloat = 20
    private var maxStretchW: CGFloat = 60
    private var minW: CGFloat = 20
    private var curLift: CGFloat = 1.0, vLift: CGFloat = 0, tgtLift: CGFloat = 1.0
    private var displayLink: CADisplayLink? = nil
    private let frameTarget = LensFrameTarget()
    private var lastTimestamp: CFTimeInterval = 0

    var isRunning: Bool { displayLink != nil }

    func setLift(_ s: CGFloat) {
        guard abs(s - tgtLift) > 0.0001 else { return }
        // 松手回落时注入向内初速度，松手会出现“噗叽”过冲压扁再弹回的果冻手感
        if s < curLift - 0.02 {
            vLift = min(vLift, -(curLift - s) * 11.0)
        } else if s > curLift + 0.02 {
            vLift = max(vLift, (s - curLift) * 12.0)
        }
        tgtLift = s
        if displayLink == nil { startLoop() }
    }

    func placeImmediately(center: CGFloat, width: CGFloat) {
        stopLink()
        curLift = 1.0; vLift = 0; tgtLift = 1.0; liftScale = 1.0
        minW = width * 0.56
        baseW = width
        maxStretchW = width * 2.8
        targetCenter = center
        curL = center - width * 0.5
        curR = center + width * 0.5
        tgtL = curL; tgtR = curR
        vL = 0; vR = 0
        bounds = CGPoint(x: curL, y: curR)
    }

    func moveTarget(center: CGFloat, width: CGFloat) {
        minW = max(12, width * 0.56)
        baseW = width
        maxStretchW = width * 2.8
        targetCenter = center
        if displayLink == nil && abs(center - (curL + curR) * 0.5) < 0.05 { return }
        updateDynamicTargets()
        startLoop()
    }

    private func updateDynamicTargets() {
        let curCenter = (curL + curR) * 0.5
        let rem = abs(targetCenter - curCenter)
        let dynW = min(maxStretchW, baseW + rem * 0.66)
        tgtL = targetCenter - dynW * 0.5
        tgtR = targetCenter + dynW * 0.5
    }

    private func startLoop() {
        guard displayLink == nil else { return }
        lastTimestamp = 0
        let link = CADisplayLink(target: frameTarget, selector: #selector(LensFrameTarget.tick(_:)))
        frameTarget.onFrame = { [weak self] ts in self?.tick(ts) }
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopLink() {
        displayLink?.invalidate()
        displayLink = nil
        frameTarget.onFrame = nil
    }

    private func tick(_ ts: CFTimeInterval) {
        var dt = lastTimestamp > 0 ? CGFloat(ts - lastTimestamp) : CGFloat(1.0 / 120.0)
        lastTimestamp = ts
        if dt <= 0 { dt = 1.0 / 120.0 }
        if dt > 0.033 { dt = 0.033 }
        let steps = max(1, Int(ceil(Double(dt) / (1.0 / 240.0))))
        let h = dt / CGFloat(steps)
        for _ in 0..<steps {
            updateDynamicTargets()
            integrate(h)
        }
        bounds = CGPoint(x: self.curL, y: self.curR)
        liftScale = self.curLift
        if isConverged() {
            updateDynamicTargets()
            tgtL = targetCenter - baseW * 0.5
            tgtR = targetCenter + baseW * 0.5
            curL = tgtL; curR = tgtR
            vL = 0; vR = 0
            curLift = tgtLift; vLift = 0
            bounds = CGPoint(x: curL, y: curR)
            liftScale = curLift
            stopLink()
        }
    }

    private func integrate(_ dt: CGFloat) {
        let movingRight = (targetCenter - (curL + curR) * 0.5) >= 0
        // 运动方向的前缘更紧、后缘柔和滞后：滑动中水滴明显拉长变宽，停下后回弹收拢至原宽
        let kLead: CGFloat = 480, cLead: CGFloat = 34
        let kTrail: CGFloat = 320, cTrail: CGFloat = 21
        let kL = movingRight ? kTrail : kLead
        let cL = movingRight ? cTrail : cLead
        let kR = movingRight ? kLead : kTrail
        let cR = movingRight ? cLead : cTrail
        let aL = -kL * (curL - tgtL) - cL * vL
        let aR = -kR * (curR - tgtR) - cR * vR
        vL += aL * dt; curL += vL * dt
        vR += aR * dt; curR += vR * dt
        if curR - curL < minW {
            let mid = (curL + curR) * 0.5
            curL = mid - minW * 0.5
            curR = mid + minW * 0.5
            vL = min(vL, 0); vR = max(vR, 0)
        }
        // 浮起弹簧低阻尼（阻尼比约 0.38）：弹起有明显过冲、回稳带 Q 弹颤动
        let aLift = -340 * (curLift - tgtLift) - 14.5 * vLift
        vLift += aLift * dt; curLift += vLift * dt
    }

    private func isConverged() -> Bool {
        abs(targetCenter - (curL + curR) * 0.5) < 0.22 && abs(curR - curL - baseW) < 0.3 && abs(vL) < 6 && abs(vR) < 6
            && abs(tgtLift - curLift) < 0.0015 && abs(vLift) < 0.01
    }
}

/// 直接消费物理引擎 bounds 的液态透镜定位：通过改变真实布局宽高驱动玻璃平滑重形（不用 scaleEffect，避免原生玻璃层与遮罩变换错位）
struct LiquidPhysicsLensFrame: ViewModifier {
    var left: CGFloat
    var right: CGFloat
    var baseW: CGFloat
    var centerY: CGFloat
    var height: CGFloat
    var liftScale: CGFloat = 1.0

    func body(content: Content) -> some View {
        let w = max(max(16, baseW * 0.56), right - left) * liftScale
        let h = height * liftScale
        content
            .frame(width: w, height: h)
            .position(x: (left + right) * 0.5, y: centerY)
            .transaction { $0.animation = nil }
    }
}

// MARK: - 底栏统一连续触摸层（短按 / 直接拖动 / 长按 0.24s 浮起再拖 互不冲突）
struct BarTouchSurface: UIViewRepresentable {
    var onTouchDown: (CGFloat) -> Void
    var onLongPress: (CGFloat) -> Void
    var onDragBegin: (CGFloat) -> Void
    var onDragMove: (CGFloat) -> Void
    var onTouchEnd: (CGFloat, Bool) -> Void // (localX, 是否发生过拖动或长按)
    var onTouchCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .clear
        v.isAccessibilityElement = false
        let g = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handle(_:)))
        g.minimumPressDuration = 0
        g.cancelsTouchesInView = true
        g.allowableMovement = 500
        v.addGestureRecognizer(g)
        context.coordinator.view = v
        context.coordinator.coord = self
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.coord = self
    }

    final class Coordinator: NSObject {
        weak var view: UIView?
        var coord: BarTouchSurface
        private var startX: CGFloat = 0
        private var lastX: CGFloat = 0
        private var moved = false
        private var dragging = false
        private var longPressed = false
        private var lpWork: DispatchWorkItem? = nil

        init(_ c: BarTouchSurface) { self.coord = c }

        @objc func handle(_ g: UILongPressGestureRecognizer) {
            guard let view else { return }
            let x = g.location(in: view).x
            switch g.state {
            case .began:
                startX = x; lastX = x
                moved = false; dragging = false; longPressed = false
                coord.onTouchDown(x)
                let w = DispatchWorkItem { [weak self] in
                    guard let self, !self.moved else { return }
                    self.longPressed = true
                    self.dragging = true
                    self.coord.onLongPress(self.lastX)
                }
                lpWork = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.24, execute: w)
            case .changed:
                lastX = x
                if abs(x - startX) > 8 && !moved {
                    moved = true
                    lpWork?.cancel(); lpWork = nil
                    if !longPressed { dragging = true; coord.onDragBegin(lastX) }
                }
                if dragging || longPressed { coord.onDragMove(x) }
            case .ended:
                lpWork?.cancel(); lpWork = nil
                lastX = x
                let special = moved || longPressed
                if dragging && !longPressed { coord.onDragMove(x) }
                coord.onTouchEnd(x, special)
                resetFlags()
            case .cancelled, .failed:
                lpWork?.cancel(); lpWork = nil
                coord.onTouchCancel()
                resetFlags()
            default:
                break
            }
        }

        private func resetFlags() {
            moved = false; dragging = false; longPressed = false
        }
    }
}

// MARK: - 分段/底栏内部选项统一按压样式：只做柔和透明度反馈，文字不单独缩放以免和移动透镜脱节
struct ChipPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.52 : 1)
            .animation(configuration.isPressed ? .easeOut(duration: 0.10) : VSRAnim.press, value: configuration.isPressed)
    }
}

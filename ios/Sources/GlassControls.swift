import SwiftUI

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
    @Environment(\.colorScheme) private var cs
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false
    var body: some View {
        if #available(iOS 26.0, *), !lowPowerUI {
            Capsule()
                .fill(Color.white.opacity(0.001))
                .glassEffect(.regular.interactive(), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(cs == .dark ? 0.10 : 0.05), lineWidth: 0.6))
                .shadow(color: Color.black.opacity(cs == .dark ? 0.35 : 0.12), radius: 6, x: 0, y: 2.5)
        } else {
            Capsule()
                .fill(cs == .dark ? Color(white: 0.25) : Color.white)
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8))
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


// MARK: - 双边缘弹簧液态透镜物理引擎（左/右边缘独立阻尼谐振子，120Hz 物理子步积分，静止精确归位无残留）
@MainActor
final class LiquidLensPhysics: ObservableObject {
    @Published private(set) var bounds: CGPoint = CGPoint(x: 0, y: 0) // x=left, y=right

    private var curL: CGFloat = 0, curR: CGFloat = 0
    private var vL: CGFloat = 0, vR: CGFloat = 0
    private var tgtL: CGFloat = 0, tgtR: CGFloat = 0
    private var minW: CGFloat = 20
    private var task: Task<Void, Never>? = nil
    private var lastTime: CFTimeInterval = 0

    var isRunning: Bool { task != nil }

    func placeImmediately(center: CGFloat, width: CGFloat) {
        task?.cancel()
        task = nil
        minW = width * 0.62
        curL = center - width * 0.5
        curR = center + width * 0.5
        tgtL = curL; tgtR = curR
        vL = 0; vR = 0
        bounds = CGPoint(x: curL, y: curR)
    }

    func moveTarget(center: CGFloat, width: CGFloat) {
        minW = max(12, width * 0.62)
        let tl = center - width * 0.5, tr = center + width * 0.5
        if task == nil && abs(tl - curL) < 0.05 && abs(tr - curR) < 0.05 { return }
        tgtL = tl; tgtR = tr
        startLoop()
    }

    private func startLoop() {
        guard task == nil else { return }
        lastTime = CACurrentMediaTime()
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 8_000_000)
                if Task.isCancelled { break }
                let now = CACurrentMediaTime()
                var dt = CGFloat(now - self.lastTime)
                self.lastTime = now
                if dt <= 0 { dt = 1.0 / 120.0 }
                if dt > 0.033 { dt = 0.033 }
                self.integrate(dt)
                self.bounds = CGPoint(x: self.curL, y: self.curR)
                if self.isConverged() {
                    self.curL = self.tgtL; self.curR = self.tgtR
                    self.vL = 0; self.vR = 0
                    self.bounds = CGPoint(x: self.curL, y: self.curR)
                    self.task = nil
                    break
                }
            }
        }
    }

    private func integrate(_ dt: CGFloat) {
        let movingRight = ((tgtL + tgtR) - (curL + curR)) >= 0
        // 运动方向的前缘更紧、后缘柔和滞后：产生水滴拉伸尾迹，停下后精确回弹至原宽
        let kLead: CGFloat = 580, cLead: CGFloat = 40
        let kTrail: CGFloat = 380, cTrail: CGFloat = 29
        let kL = movingRight ? kTrail : kLead
        let cL = movingRight ? cTrail : cLead
        let kR = movingRight ? kLead : kTrail
        let cR = movingRight ? cLead : cTrail
        let h = dt / 4
        for _ in 0..<4 {
            let aL = -kL * (curL - tgtL) - cL * vL
            let aR = -kR * (curR - tgtR) - cR * vR
            vL += aL * h; curL += vL * h
            vR += aR * h; curR += vR * h
        }
        if curR - curL < minW {
            let mid = (curL + curR) * 0.5
            curL = mid - minW * 0.5
            curR = mid + minW * 0.5
            vL = min(vL, 0); vR = max(vR, 0)
        }
    }

    private func isConverged() -> Bool {
        abs(tgtL - curL) < 0.22 && abs(tgtR - curR) < 0.22 && abs(vL) < 6 && abs(vR) < 6
    }
}

/// 直接消费物理引擎 bounds 的液态透镜定位（宽度来自双边缘间距，纵向按面积守恒微压，收敛时严格为 1）
struct LiquidPhysicsLensFrame: ViewModifier {
    var left: CGFloat
    var right: CGFloat
    var baseW: CGFloat
    var centerY: CGFloat
    var height: CGFloat

    func body(content: Content) -> some View {
        let w = max(max(16, baseW * 0.62), right - left)
        let ratio = min(1.5, max(0.66, w / max(1, baseW)))
        let sy = min(1.05, max(0.88, 1.0 / sqrt(ratio)))
        content
            .frame(width: w, height: height)
            .scaleEffect(x: 1, y: sy, anchor: .center)
            .position(x: (left + right) * 0.5, y: centerY)
            .transaction { $0.animation = nil }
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

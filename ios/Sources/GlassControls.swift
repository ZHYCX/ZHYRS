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

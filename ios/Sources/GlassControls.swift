import SwiftUI

/// 统一的液态玻璃透镜胶囊：iOS 26 使用原生玻璃折射与交互形变，低版本/省电模式用高光材质玻璃胶囊
struct GlassLensView: View {
    @Environment(\.colorScheme) private var cs
    @AppStorage("vsr_low_power_ui") private var lowPowerUI: Bool = false

    var body: some View {
        if #available(iOS 26.0, *), !lowPowerUI {
            Capsule()
                .fill(Color.white.opacity(0.001))
                .glassEffect(.regular.interactive(), in: Capsule())
                .overlay(
                    Capsule().strokeBorder(
                        LinearGradient(colors: [Color.white.opacity(cs == .dark ? 0.38 : 0.85), Color.white.opacity(0.06), Color.white.opacity(cs == .dark ? 0.26 : 0.55)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        lineWidth: 1
                    )
                )
                .shadow(color: Color.black.opacity(cs == .dark ? 0.32 : 0.13), radius: 5, x: 0, y: 2)
        } else {
            Capsule()
                .fill(.ultraThinMaterial)
                .overlay(
                    Capsule().fill(
                        LinearGradient(colors: [Color.white.opacity(cs == .dark ? 0.24 : 0.62), Color.white.opacity(cs == .dark ? 0.06 : 0.14)],
                                       startPoint: .top, endPoint: .bottom)
                    )
                )
                .overlay(
                    Capsule().strokeBorder(
                        LinearGradient(colors: [Color.white.opacity(cs == .dark ? 0.45 : 0.92), Color.white.opacity(0.1), Color.white.opacity(cs == .dark ? 0.28 : 0.6)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        lineWidth: 1.1
                    )
                )
                .shadow(color: Color.black.opacity(cs == .dark ? 0.34 : 0.14), radius: 5, x: 0, y: 2)
        }
    }
}

/// 玻璃轨道 + 清澈玻璃球拇指的连续数值滑块（支持拖动、点按跳转与 step 吸附）
struct GlassRangeSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double = 1
    var onUserChange: (() -> Void)? = nil

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var cs

    private var fraction: CGFloat {
        let span = max(0.0001, range.upperBound - range.lowerBound)
        let p = (value - range.lowerBound) / span
        return CGFloat(min(1.0, max(0.0, p)))
    }

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let inset: CGFloat = 14
            let usable = max(1, w - inset * 2)
            let cx = inset + usable * fraction

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .frame(height: 16)
                    .overlay(
                        Capsule().fill(
                            LinearGradient(colors: [Color.white.opacity(cs == .dark ? 0.10 : 0.36), Color.white.opacity(cs == .dark ? 0.03 : 0.12)],
                                           startPoint: .top, endPoint: .bottom)
                        ).frame(height: 16)
                    )
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(cs == .dark ? 0.22 : 0.14), lineWidth: 0.8))
                    .frame(height: 16)
                    .shadow(color: Color.black.opacity(cs == .dark ? 0.3 : 0.10), radius: 2.5, x: 0, y: 1.5)

                Capsule()
                    .fill(Color.primary.opacity(cs == .dark ? 0.34 : 0.22))
                    .frame(width: max(16, cx), height: 16)
                    .mask(Capsule().frame(height: 16))

                // 玻璃球拇指
                ZStack {
                    Circle()
                        .fill(.ultraThinMaterial)
                    Circle()
                        .fill(
                            LinearGradient(colors: [Color.white.opacity(cs == .dark ? 0.72 : 0.92), Color.white.opacity(cs == .dark ? 0.22 : 0.42), Color.white.opacity(cs == .dark ? 0.10 : 0.20)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
                        )
                    Circle()
                        .strokeBorder(
                            LinearGradient(colors: [Color.white.opacity(0.95), Color.white.opacity(0.25), Color.white.opacity(0.75)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                            lineWidth: 1.2
                        )
                    Circle()
                        .fill(Color.white.opacity(0.92))
                        .frame(width: 5, height: 5)
                        .offset(x: -5.5, y: -5.5)
                }
                .frame(width: 26, height: 26)
                .shadow(color: Color.black.opacity(cs == .dark ? 0.45 : 0.24), radius: 3.5, x: 0, y: 2)
                .offset(x: cx - 13)
            }
            .frame(height: 32, alignment: .center)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        guard isEnabled else { return }
                        let p = min(1.0, max(0.0, Double((g.location.x - inset) / usable)))
                        let raw = range.lowerBound + p * (range.upperBound - range.lowerBound)
                        let st = max(0.0001, step)
                        let snapped = (raw / st).rounded() * st
                        let clean = (snapped * 10000.0).rounded() / 10000.0
                        let nv = min(range.upperBound, max(range.lowerBound, clean))
                        if abs(nv - value) > 0.00001 {
                            value = nv
                            onUserChange?()
                        }
                    }
            )
        }
        .frame(height: 32)
        .opacity(isEnabled ? 1 : 0.5)
        .animation(.interactiveSpring(response: 0.2, dampingFraction: 0.8), value: value)
    }
}


/// iOS 26 原生液态玻璃水滴形变透镜（glassEffectID + GlassEffectContainer）
struct IOSLiquidLensMod: ViewModifier {
    let selected: Bool
    let ns: Namespace.ID
    var lensID: String = "activeIOSLiquidLens"

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if selected {
                content
                    .glassEffect(.regular.tint(Color.primary.opacity(0.12)).interactive(), in: Capsule())
                    .glassEffectID(lensID, in: ns)
            } else {
                content
            }
        } else {
            content
        }
    }
}

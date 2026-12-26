import SwiftUI
import UIKit

/// 可交互的原图 / 超分对比拉杆组件：
/// - 未放大时左右拖动分割线手柄（拖动预览区任意位置也可）
/// - 双指捏合或 +/- 按钮放大缩小（1x ~ 8x），放大后拖动平移，双层像素严格对齐
/// - 双击画面在 1x / 2.5x 间平滑切换
struct BeforeAfterCompareView: View {
    let orig: UIImage?
    let sr: UIImage?
    var leftTitle: String = "原图"
    var rightTitle: String = "AI 超分"
    var height: CGFloat = 205
    var initialDivider: CGFloat = 0.5
    var initialZoom: CGFloat = 1.0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var divider: CGFloat
    @State private var scale: CGFloat
    @State private var offset: CGSize = .zero

    // 手势起始基准值（防止 translation 累加漂移）
    @State private var dragStartOffset: CGSize? = nil
    @State private var dragStartDivider: CGFloat? = nil
    @State private var pinchStartScale: CGFloat? = nil

    init(orig: UIImage?, sr: UIImage?, leftTitle: String = "原图", rightTitle: String = "AI 超分",
         height: CGFloat = 205, initialDivider: CGFloat = 0.5, initialZoom: CGFloat = 1.0) {
        self.orig = orig
        self.sr = sr
        self.leftTitle = leftTitle
        self.rightTitle = rightTitle
        self.height = height
        self.initialDivider = initialDivider
        self.initialZoom = initialZoom
        self._divider = State(initialValue: min(0.96, max(0.04, initialDivider)))
        self._scale = State(initialValue: min(8.0, max(1.0, initialZoom)))
    }

    private var springAnim: Animation { reduceMotion ? .easeOut(duration: 0.18) : .spring(response: 0.30, dampingFraction: 0.86) }

    private func clampedOffset(_ off: CGSize, in size: CGSize, at zoom: CGFloat) -> CGSize {
        let maxX = max(0, (size.width * (zoom - 1)) / 2)
        let maxY = max(0, (size.height * (zoom - 1)) / 2)
        return CGSize(width: min(maxX, max(-maxX, off.width)), height: min(maxY, max(-maxY, off.height)))
    }

    var body: some View {
        GeometryReader { geo in
                let w = geo.size.width, h = geo.size.height
                ZStack {
                    Color.black

                    // 底层：AI 超分结果
                    layerContent(image: sr, placeholder: "超分画面将在此实时显示", in: CGSize(width: w, height: h))

                    // 顶层：原图（蒙版裁切左半部分，图像本身保持全尺寸不压缩变形）
                    layerContent(image: orig, placeholder: nil, in: CGSize(width: w, height: h))
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: max(0, w * divider))
                        }

                    // 分割线与手柄：使用固定宽度布局保证中心精确落在 w * divider 处
                    HStack(spacing: 0) {
                        Spacer().frame(width: max(0, min(w, w * divider - 16)))
                        ZStack {
                            Rectangle()
                                .fill(Color.white.opacity(0.95))
                                .frame(width: 2.5, height: h)
                                .shadow(color: .black.opacity(0.4), radius: 3, x: 0, y: 0)
                            handleCircle
                        }
                        .frame(width: 32, height: h)
                        Spacer(minLength: 0)
                    }
                    .frame(width: w, height: h)
                    .allowsHitTesting(false)

                    // 四角标签
                    VStack {
                        HStack {
                            labelPill(leftTitle, dark: true)
                            Spacer()
                            labelPill(rightTitle, dark: false)
                        }
                        Spacer()
                    }
                    .padding(10)

                    // 右下缩放控制条
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            zoomControls
                        }
                    }
                    .padding(10)
                }
                .frame(width: w, height: h)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .gesture(dragGesture(in: CGSize(width: w, height: h)))
                .simultaneousGesture(magnifyGesture(in: CGSize(width: w, height: h)))
                .onTapGesture(count: 2) {
                    withAnimation(springAnim) {
                        if scale > 1.05 {
                            scale = 1.0
                            offset = .zero
                        } else {
                            scale = 2.5
                            offset = .zero
                        }
                    }
                }
            }
            .frame(height: height)
    }

    @ViewBuilder
    private func layerContent(image: UIImage?, placeholder: String?, in size: CGSize) -> some View {
        ZStack {
            if let image = image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size.width, height: size.height)
            } else {
                LinearGradient(colors: [Color.white.opacity(0.06), Color.white.opacity(0.02)], startPoint: .topLeading, endPoint: .bottomTrailing)
                if let placeholder = placeholder {
                    Text(placeholder).font(.caption).foregroundColor(.gray)
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .scaleEffect(scale)
        .offset(offset)
    }

    private func labelPill(_ text: String, dark: Bool) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(dark ? .white : .black)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(dark ? Color.black.opacity(0.68) : Color.white.opacity(0.9)))
    }

    private var handleCircle: some View {
        ZStack {
            Circle().fill(.ultraThinMaterial)
            Circle().fill(Color.white.opacity(0.88))
            HStack(spacing: 1) {
                Image(systemName: "chevron.left").font(.system(size: 8, weight: .black))
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .black))
            }
            .foregroundColor(.black)
        }
        .frame(width: 32, height: 32)
        .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
        .shadow(color: .black.opacity(0.28), radius: 8, x: 0, y: 2)
    }

    private var zoomControls: some View {
        HStack(spacing: 0) {
            Button { stepZoom(-0.5) } label: {
                Image(systemName: "minus").font(.system(size: 11, weight: .bold))
                    .frame(width: 28, height: 26).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundColor(.black)

            Text("\(Int((scale * 100).rounded()))%")
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundColor(.black)
                .frame(minWidth: 34)

            Button { stepZoom(0.5) } label: {
                Image(systemName: "plus").font(.system(size: 11, weight: .bold))
                    .frame(width: 28, height: 26).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundColor(.black)

            Button { resetZoom() } label: {
                Image(systemName: "arrow.counterclockwise").font(.system(size: 10, weight: .bold))
                    .frame(width: 26, height: 26).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundColor(.black)
        }
        .background(Capsule().fill(Color.white.opacity(0.9)))
        .modifier(LiquidGlassCapsuleOverlay())
    }

    private func stepZoom(_ delta: CGFloat) {
        withAnimation(springAnim) {
            let next = min(8.0, max(1.0, scale + delta))
            scale = next
            if next <= 1.01 { offset = .zero }
        }
    }

    private func resetZoom() {
        withAnimation(springAnim) {
            scale = 1.0
            offset = .zero
            divider = 0.5
        }
    }

    private func dragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { val in
                if scale > 1.01 {
                    if dragStartOffset == nil { dragStartOffset = offset }
                    let base = dragStartOffset ?? .zero
                    let next = CGSize(width: base.width + val.translation.width,
                                      height: base.height + val.translation.height)
                    offset = clampedOffset(next, in: size, at: scale)
                } else {
                    if dragStartDivider == nil { dragStartDivider = divider }
                    let base = dragStartDivider ?? 0.5
                    divider = min(0.97, max(0.03, base + val.translation.width / max(1, size.width)))
                }
            }
            .onEnded { _ in
                dragStartOffset = nil
                dragStartDivider = nil
            }
    }

    private func magnifyGesture(in size: CGSize) -> some Gesture {
        MagnificationGesture()
            .onChanged { val in
                if pinchStartScale == nil { pinchStartScale = scale }
                let base = pinchStartScale ?? scale
                let next = min(8.0, max(1.0, base * val))
                scale = next
                offset = clampedOffset(offset, in: size, at: next)
            }
            .onEnded { _ in
                pinchStartScale = nil
                if scale <= 1.01 {
                    withAnimation(springAnim) { scale = 1.0; offset = .zero }
                }
            }
    }
}

private struct LiquidGlassCapsuleOverlay: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.tint(Color.white.opacity(0.85)), in: Capsule())
        } else {
            content
        }
    }
}

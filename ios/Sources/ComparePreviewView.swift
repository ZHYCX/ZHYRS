import SwiftUI
import UIKit

/// 可交互的原图 / 超分对比拉杆组件：
/// - 白线手柄独立手势：任意缩放倍率下直接拖白线（或 1x 下拖画面任意处）都可移动对比线
/// - 双指捏合或 +/- 按钮放大缩小（1x ~ 8x），放大后拖动画面任意处平移，偏移按图片实际显示尺寸严格夹紧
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
    @State private var viewSize: CGSize = .zero

    @State private var dragStartOffset: CGSize? = nil
    @State private var dragStartDivider: CGFloat? = nil
    @State private var handleStartDivider: CGFloat? = nil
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

    /// 图片 scaledToFit 后的实际绘制尺寸（避免把黑边留白算进可拖动范围）
    private func fittedImageSize(in size: CGSize) -> CGSize {
        guard let img = (orig ?? sr), img.size.width > 1, img.size.height > 1, size.width > 1, size.height > 1 else { return size }
        let aspect = img.size.width / img.size.height
        let boxAspect = size.width / size.height
        if aspect > boxAspect { return CGSize(width: size.width, height: size.width / aspect) }
        return CGSize(width: size.height * aspect, height: size.height)
    }

    private func clampedOffset(_ off: CGSize, in size: CGSize, at zoom: CGFloat) -> CGSize {
        let f = fittedImageSize(in: size)
        let maxX = max(0, (f.width * zoom - size.width) / 2)
        let maxY = max(0, (f.height * zoom - size.height) / 2)
        return CGSize(width: min(maxX, max(-maxX, off.width)), height: min(maxY, max(-maxY, off.height)))
    }

    var body: some View {
        GeometryReader { geo in
                let w = geo.size.width, h = geo.size.height
                ZStack {
                    Color.black

                    layerContent(image: sr, placeholder: "超分画面将在此实时显示", in: CGSize(width: w, height: h))

                    layerContent(image: orig, placeholder: nil, in: CGSize(width: w, height: h))
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: max(0, min(w, w * divider)))
                        }

                    // 分割线视觉层：不拦截触控，整条白线 44pt 宽热区都可拖动
                    ZStack {
                        Rectangle()
                            .fill(Color.white.opacity(0.95))
                            .frame(width: 2.5, height: h)
                            .shadow(color: .black.opacity(0.4), radius: 3, x: 0, y: 0)
                        handleCircle
                    }
                    .frame(width: 44, height: h)
                    .contentShape(Rectangle())
                    .gesture(handleDragGesture(in: CGSize(width: w, height: h)))
                    .position(x: min(max(22, w * divider), max(22, w - 22)), y: h / 2)
                    .zIndex(5)

                    VStack {
                        HStack {
                            labelPill(leftTitle, dark: true)
                            Spacer()
                            labelPill(rightTitle, dark: false)
                        }
                        Spacer()
                    }
                    .padding(10)
                    .allowsHitTesting(false)

                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            zoomControls
                        }
                    }
                    .padding(10)
                    .zIndex(6)
                }
                .frame(width: w, height: h)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .simultaneousGesture(dragGesture(in: CGSize(width: w, height: h)))
                .simultaneousGesture(magnifyGesture(in: CGSize(width: w, height: h)))
                .onTapGesture(count: 2) {
                    withAnimation(springAnim) {
                        if scale > 1.05 {
                            scale = 1.0
                            offset = .zero
                        } else {
                            scale = 2.5
                            offset = clampedOffset(.zero, in: CGSize(width: w, height: h), at: 2.5)
                        }
                    }
                }
                .onAppear { viewSize = CGSize(width: w, height: h) }
                .onChange(of: geo.size) { _, newS in
                    viewSize = newS
                    offset = clampedOffset(offset, in: newS, at: scale)
                }
                .onChange(of: scale) { _, newScale in
                    offset = clampedOffset(offset, in: viewSize, at: newScale)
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
            Circle().fill(Color.white.opacity(0.96))
            HStack(spacing: 1) {
                Image(systemName: "chevron.left").font(.system(size: 8, weight: .black))
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .black))
            }
            .foregroundColor(.black)
        }
        .frame(width: 32, height: 32)
        .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
        .shadow(color: .black.opacity(0.28), radius: 8, x: 0, y: 2)
        .frame(width: 44, height: 64)
        .contentShape(Rectangle())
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
            offset = clampedOffset(offset, in: viewSize, at: next)
        }
    }

    private func resetZoom() {
        withAnimation(springAnim) {
            scale = 1.0
            offset = .zero
            divider = 0.5
        }
    }

    private func handleDragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { val in
                if handleStartDivider == nil { handleStartDivider = divider }
                let base = handleStartDivider ?? 0.5
                divider = min(0.97, max(0.03, base + val.translation.width / max(1, size.width)))
            }
            .onEnded { _ in handleStartDivider = nil }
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
                // 双指捏合时重置单指拖动基准，避免捏合后继续拖动拿旧偏移叠加卡边
                dragStartOffset = nil
                if pinchStartScale == nil { pinchStartScale = scale }
                let base = pinchStartScale ?? scale
                let next = min(8.0, max(1.0, base * val))
                scale = next
                offset = clampedOffset(offset, in: size, at: next)
            }
            .onEnded { _ in
                pinchStartScale = nil
                dragStartOffset = nil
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

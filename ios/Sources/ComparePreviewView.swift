import SwiftUI
import UIKit

/// 可交互的原图 / 超分对比组件（无遮挡优化版）：
/// - 画面内只有细白对比线与角落小标签：去掉中央圆钮与右下角缩放浮层，主体不再被遮挡
/// - 对比线控制滑杆移到预览框正下方：点按或拖动下方滑杆即可精准移动上方白条；1x 下也可直接拖画面或点画面定位
/// - 双指捏合或下方 −/+ 按钮放大缩小（1x~8x）：放大时拖动画面平移查看细节，下方滑杆依然独立可控对比线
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
        VStack(spacing: 8) {
            GeometryReader { geo in
                let w = geo.size.width, h = geo.size.height
                ZStack {
                    Color.black

                    layerContent(image: sr, placeholder: "超分画面将在此实时显示", in: CGSize(width: w, height: h))

                    layerContent(image: orig, placeholder: nil, in: CGSize(width: w, height: h))
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: max(0, min(w, w * divider)))
                        }

                    // 画面内细白对比线（无圆钮）+ 独立热区
                    Rectangle()
                        .fill(Color.white.opacity(0.96))
                        .frame(width: 2, height: h)
                        .shadow(color: .black.opacity(0.45), radius: 2, x: 0, y: 0)
                        .position(x: w * divider, y: h / 2)
                        .allowsHitTesting(false)

                    Color.clear
                        .frame(width: 36, height: h)
                        .contentShape(Rectangle())
                        .position(x: min(max(18, w * divider), max(18, w - 18)), y: h / 2)
                        .gesture(handleDragGesture(in: CGSize(width: w, height: h)))
                        .zIndex(5)

                    VStack {
                        HStack {
                            labelPill(leftTitle, dark: true)
                            Spacer()
                            labelPill(rightTitle, dark: false)
                        }
                        Spacer()
                    }
                    .padding(9)
                    .allowsHitTesting(false)
                    .zIndex(6)
                }
                .frame(width: w, height: h)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .simultaneousGesture(dragGesture(in: CGSize(width: w, height: h)))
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

            // 预览框正下方：对比线滑动控制条（不遮挡任何画面）+ 缩放控制
            HStack(spacing: 10) {
                Image(systemName: "arrow.left.and.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.secondary)
                Slider(value: $divider, in: 0.03...0.97)
                    .tint(.primary)
                    .controlSize(.small)
                zoomControls
            }
            .padding(.horizontal, 4)
        }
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

    private var zoomControls: some View {
        HStack(spacing: 0) {
            Button { stepZoom(-0.5) } label: {
                Image(systemName: "minus").font(.system(size: 11, weight: .bold))
                    .frame(width: 26, height: 24).contentShape(Rectangle())
            }.buttonStyle(CleanPressStyle())

            Text("\(Int((scale * 100).rounded()))%")
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .frame(minWidth: 34)

            Button { stepZoom(0.5) } label: {
                Image(systemName: "plus").font(.system(size: 11, weight: .bold))
                    .frame(width: 26, height: 24).contentShape(Rectangle())
            }.buttonStyle(CleanPressStyle())

            Button { resetZoom() } label: {
                Image(systemName: "arrow.counterclockwise").font(.system(size: 10, weight: .bold))
                    .frame(width: 26, height: 24).contentShape(Rectangle())
            }.buttonStyle(CleanPressStyle())
        }
        .foregroundColor(.primary)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
    }

    private func stepZoom(_ delta: CGFloat) {
        withAnimation(springAnim) {
            let next = min(8.0, max(1.0, scale + delta))
            scale = next
            offset = clampedOffset(next <= 1.01 ? .zero : offset, in: viewSize, at: next)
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
        DragGesture(minimumDistance: 0)
            .onChanged { val in
                if scale > 1.01 {
                    if val.translation.width.magnitude < 1.5 && val.translation.height.magnitude < 1.5 { return }
                    if dragStartOffset == nil { dragStartOffset = offset }
                    let base = dragStartOffset ?? .zero
                    let next = CGSize(width: base.width + val.translation.width,
                                      height: base.height + val.translation.height)
                    offset = clampedOffset(next, in: size, at: scale)
                } else {
                    // 1x 下单指触摸位置直接映射对比线，点哪指哪、跟手拖动
                    let rel = val.location.x / max(1, size.width)
                    divider = min(0.97, max(0.03, rel))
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

import SwiftUI
import AppKit

/// Mac 端原图 / 超分对比组件（无遮挡优化版）：画面内无圆钮与缩放胶囊，对比滑杆置于预览框下方
struct BeforeAfterCompareView: View {
    let orig: NSImage?
    let sr: NSImage?
    var leftTitle: String = "原图"
    var rightTitle: String = "AI 超分"
    var height: CGFloat = 250
    var initialDivider: CGFloat = 0.5
    var initialZoom: CGFloat = 1.0

    @State private var divider: CGFloat
    @State private var scale: CGFloat
    @State private var offset: CGSize = .zero
    @State private var dragStartOffset: CGSize? = nil
    @State private var handleStartDivider: CGFloat? = nil
    @State private var pinchStartScale: CGFloat? = nil
    @State private var viewSize: CGSize = .zero

    init(orig: NSImage?, sr: NSImage?, leftTitle: String = "原图", rightTitle: String = "AI 超分",
         height: CGFloat = 250, initialDivider: CGFloat = 0.5, initialZoom: CGFloat = 1.0) {
        self.orig = orig; self.sr = sr
        self.leftTitle = leftTitle; self.rightTitle = rightTitle
        self.height = height
        self.initialDivider = initialDivider; self.initialZoom = initialZoom
        self._divider = State(initialValue: min(0.96, max(0.04, initialDivider)))
        self._scale = State(initialValue: min(8.0, max(1.0, initialZoom)))
    }

    private var springAnim: Animation { .spring(response: 0.28, dampingFraction: 0.86) }

    private func fittedImageSize(in size: CGSize) -> CGSize {
        guard let img = (orig ?? sr), img.size.width > 1, img.size.height > 1, size.width > 1, size.height > 1 else { return size }
        let aspect = img.size.width / img.size.height, ba = size.width / size.height
        return aspect > ba ? CGSize(width: size.width, height: size.width / aspect) : CGSize(width: size.height * aspect, height: size.height)
    }

    private func clampedOffset(_ off: CGSize, in size: CGSize, at zoom: CGFloat) -> CGSize {
        let f = fittedImageSize(in: size)
        let maxX = max(0, (f.width * zoom - size.width) / 2)
        let maxY = max(0, (f.height * zoom - size.height) / 2)
        return CGSize(width: min(maxX, max(-maxX, off.width)), height: min(maxY, max(-maxY, off.height)))
    }

    private func handleDragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { val in
                if handleStartDivider == nil { handleStartDivider = divider }
                let base = handleStartDivider ?? 0.5
                divider = min(0.97, max(0.03, base + val.translation.width / max(1, size.width)))
            }
            .onEnded { _ in handleStartDivider = nil }
    }

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { geo in
                stageView(in: geo.size)
            }
            .frame(height: height)

            HStack(spacing: 12) {
                Image(systemName: "arrow.left.and.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
                Slider(value: $divider, in: 0.03...0.97)
                    .controlSize(.small)
                zoomBar
            }
            .padding(.horizontal, 2)

            presetBar
        }
    }

    private var presetBar: some View {
        HStack(spacing: 7) {
            Text("倍率").font(.caption2).foregroundColor(.secondary)
            ForEach([1.0, 2.0, 4.0, 8.0], id: \.self) { p in
                let sel = abs(scale - p) < 0.06
                Button { setZoomScale(p) } label: {
                    Text("\(Int(p))×").font(.system(size: 11, weight: .semibold)).monospacedDigit()
                        .foregroundColor(sel ? Color(nsColor: .windowBackgroundColor) : .primary)
                        .frame(minWidth: 34)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Capsule().fill(sel ? Color.primary : Color.primary.opacity(0.07)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            Button("回中") { recenterOnly() }
                .font(.caption2.weight(.semibold))
                .foregroundColor(.primary)
                .buttonStyle(.plain)
                .padding(.horizontal, 11).padding(.vertical, 4)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .contentShape(Capsule())
            Spacer(minLength: 4)
            Text("放大后拖动调位置 · 双击指向放大 · 滚轮缩放最高 8×").font(.caption2).foregroundColor(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 2)
    }

    private func setZoomScale(_ target: CGFloat) {
        let next = min(8.0, max(1.0, target))
        withAnimation(springAnim) {
            scale = next
            offset = clampedOffset(next <= 1.01 ? .zero : offset, in: viewSize, at: next)
        }
    }

    private func recenterOnly() {
        withAnimation(springAnim) { offset = .zero }
    }

    private func stageView(in sz: CGSize) -> some View {
        let w = max(1, sz.width), h = max(1, sz.height)
        return ZStack {
            Color.black
            layerView(image: sr, placeholder: nil, in: sz)
            layerView(image: orig, placeholder: nil, in: sz)
                .mask(alignment: .leading) { Rectangle().frame(width: max(0, min(w, w * divider))) }
            if sr == nil {
                Text("超分画面将在此实时显示").font(.caption).foregroundColor(.gray)
                    .frame(width: w / 2, height: h)
                    .position(x: w * 0.75, y: h / 2)
                    .allowsHitTesting(false)
            }

            Rectangle().fill(Color.white.opacity(0.96)).frame(width: 2, height: h)
                .shadow(color: .black.opacity(0.45), radius: 2)
                .position(x: w * divider, y: h / 2)
                .allowsHitTesting(false)

            VStack {
                HStack {
                    labelPill(leftTitle, dark: true)
                    Spacer()
                    labelPill(rightTitle, dark: false)
                }
                Spacer()
            }.padding(9).allowsHitTesting(false)
        }
        .frame(width: w, height: h)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .simultaneousGesture(dragGesture(in: sz))
        .simultaneousGesture(magnifyGesture(in: sz))
        .simultaneousGesture(
            SpatialTapGesture(count: 2)
                .onEnded { val in
                    withAnimation(springAnim) {
                        if scale > 1.05 { scale = 1.0; offset = .zero }
                        else {
                            let ns: CGFloat = 2.5
                            let r = ns / max(1.0, scale)
                            let dx = val.location.x - w / 2, dy = val.location.y - h / 2
                            offset = clampedOffset(CGSize(width: dx * (1 - r) + offset.width * r, height: dy * (1 - r) + offset.height * r), in: viewSize, at: ns)
                            scale = ns
                        }
                    }
                }
        )
        .onAppear { viewSize = sz }
        .onChange(of: sz) { ns in viewSize = ns; offset = clampedOffset(offset, in: ns, at: scale) }
        .onChange(of: scale) { ns in offset = clampedOffset(offset, in: viewSize, at: ns) }
        .background(MouseWheelZoomView { delta in
            stepZoom(delta > 0 ? 0.25 : -0.25)
        })
    }

    @ViewBuilder
    private func layerView(image: NSImage?, placeholder: String?, in size: CGSize) -> some View {
        ZStack {
            if let image = image {
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(width: size.width, height: size.height)
            } else {
                LinearGradient(colors: [Color.white.opacity(0.06), Color.white.opacity(0.02)], startPoint: .topLeading, endPoint: .bottomTrailing)
                if let placeholder = placeholder { Text(placeholder).font(.caption).foregroundColor(.gray) }
            }
        }
        .frame(width: size.width, height: size.height)
        .scaleEffect(scale)
        .offset(offset)
    }

    private func labelPill(_ text: String, dark: Bool) -> some View {
        Text(text).font(.caption2.weight(.semibold))
            .foregroundColor(dark ? .white : .black)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(dark ? Color.black.opacity(0.68) : Color.white.opacity(0.9)))
    }

    private var zoomBar: some View {
        HStack(spacing: 2) {
            Button { stepZoom(-0.25) } label: { Image(systemName: "minus").frame(width: 24, height: 22) }.buttonStyle(MacPressStyle())
            Text("\(Int((scale * 100).rounded()))%").font(.system(size: 10, weight: .semibold).monospacedDigit()).frame(minWidth: 34)
            Button { stepZoom(0.25) } label: { Image(systemName: "plus").frame(width: 24, height: 22) }.buttonStyle(MacPressStyle())
            Button { resetZoom() } label: { Image(systemName: "arrow.counterclockwise").frame(width: 24, height: 22) }.buttonStyle(MacPressStyle())
        }
        .foregroundColor(.primary)
        .padding(.horizontal, 4)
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
        withAnimation(springAnim) { scale = 1.0; offset = .zero; divider = 0.5 }
    }

    private func dragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { val in
                if scale > 1.01 {
                    if dragStartOffset == nil { dragStartOffset = offset }
                    let base = dragStartOffset ?? .zero
                    offset = clampedOffset(CGSize(width: base.width + val.translation.width,
                                                  height: base.height + val.translation.height), in: size, at: scale)
                } else {
                    divider = min(0.97, max(0.03, val.location.x / max(1, size.width)))
                }
            }
            .onEnded { _ in dragStartOffset = nil }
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
                if scale <= 1.01 { withAnimation(springAnim) { scale = 1.0; offset = .zero } }
            }
    }
}

final class MouseWheelZoomNSView: NSView {
    var onScroll: ((CGFloat) -> Void)?
    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) > 0.5 {
            onScroll?(event.scrollingDeltaY)
        } else {
            super.scrollWheel(with: event)
        }
    }
    override var acceptsFirstResponder: Bool { false }
}

struct MouseWheelZoomView: NSViewRepresentable {
    let onScroll: (CGFloat) -> Void
    func makeNSView(context: Context) -> MouseWheelZoomNSView {
        let v = MouseWheelZoomNSView()
        v.onScroll = onScroll
        return v
    }
    func updateNSView(_ nsView: MouseWheelZoomNSView, context: Context) {
        nsView.onScroll = onScroll
    }
}

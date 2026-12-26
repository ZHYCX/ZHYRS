import SwiftUI
import AppKit

/// Mac 端原图 / 超分对比拉杆组件（支持拖动分割线、滚轮/触控板捏合缩放、放大平移、双击放大）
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
    @State private var dragStartDivider: CGFloat? = nil
    @State private var pinchStartScale: CGFloat? = nil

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
                    layerView(image: sr, placeholder: "超分画面将在此实时显示", in: CGSize(width: w, height: h))
                    layerView(image: orig, placeholder: nil, in: CGSize(width: w, height: h))
                        .mask(alignment: .leading) { Rectangle().frame(width: max(0, w * divider)) }

                    HStack(spacing: 0) {
                        Spacer().frame(width: max(0, min(w, w * divider - 14)))
                        ZStack {
                            Rectangle().fill(Color.white.opacity(0.95)).frame(width: 2.5, height: h)
                                .shadow(color: .black.opacity(0.4), radius: 3)
                            handleCircle
                        }
                        .frame(width: 28, height: h)
                        Spacer(minLength: 0)
                    }
                    .frame(width: w, height: h)
                    .allowsHitTesting(false)

                    VStack {
                        HStack {
                            labelPill(leftTitle, dark: true)
                            Spacer()
                            labelPill(rightTitle, dark: false)
                        }
                        Spacer()
                    }.padding(10)

                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            zoomBar
                        }
                    }.padding(10)
                }
                .frame(width: w, height: h)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
                .gesture(dragGesture(in: CGSize(width: w, height: h)))
                .simultaneousGesture(magnifyGesture(in: CGSize(width: w, height: h)))
                .onTapGesture(count: 2) {
                    withAnimation(springAnim) {
                        if scale > 1.05 { scale = 1.0; offset = .zero }
                        else { scale = 2.5; offset = .zero }
                    }
                }
                .background(MouseWheelZoomView { delta in
                    stepZoom(delta > 0 ? 0.2 : -0.2)
                })
            }
            .frame(height: height)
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

    private var handleCircle: some View {
        ZStack {
            Circle().fill(Color.white.opacity(0.92))
            Image(systemName: "arrow.left.and.right").font(.system(size: 9, weight: .bold)).foregroundColor(.black)
        }
        .frame(width: 28, height: 28)
        .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
        .shadow(color: .black.opacity(0.25), radius: 6)
    }

    private var zoomBar: some View {
        HStack(spacing: 2) {
            Button { stepZoom(-0.25) } label: { Image(systemName: "minus").frame(width: 24, height: 22) }.buttonStyle(.plain)
            Text("\(Int((scale * 100).rounded()))%").font(.system(size: 10, weight: .semibold).monospacedDigit()).frame(minWidth: 34)
            Button { stepZoom(0.25) } label: { Image(systemName: "plus").frame(width: 24, height: 22) }.buttonStyle(.plain)
            Button { resetZoom() } label: { Image(systemName: "arrow.counterclockwise").frame(width: 24, height: 22) }.buttonStyle(.plain)
        }
        .foregroundColor(.black)
        .padding(.horizontal, 4)
        .background(Capsule().fill(Color.white.opacity(0.92)))
        .shadow(color: .black.opacity(0.2), radius: 5)
    }

    private func stepZoom(_ delta: CGFloat) {
        withAnimation(springAnim) {
            let next = min(8.0, max(1.0, scale + delta))
            scale = next
            if next <= 1.01 { offset = .zero }
        }
    }

    private func resetZoom() {
        withAnimation(springAnim) { scale = 1.0; offset = .zero; divider = 0.5 }
    }

    private func dragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { val in
                if scale > 1.01 {
                    if dragStartOffset == nil { dragStartOffset = offset }
                    let base = dragStartOffset ?? .zero
                    offset = clampedOffset(CGSize(width: base.width + val.translation.width, height: base.height + val.translation.height), in: size, at: scale)
                } else {
                    if dragStartDivider == nil { dragStartDivider = divider }
                    let base = dragStartDivider ?? 0.5
                    divider = min(0.97, max(0.03, base + val.translation.width / max(1, size.width)))
                }
            }
            .onEnded { _ in dragStartOffset = nil; dragStartDivider = nil }
    }

    private func magnifyGesture(in size: CGSize) -> some Gesture {
        MagnificationGesture()
            .onChanged { val in
                if pinchStartScale == nil { pinchStartScale = scale }
                let next = min(8.0, max(1.0, (pinchStartScale ?? scale) * val))
                scale = next
                offset = clampedOffset(offset, in: size, at: next)
            }
            .onEnded { _ in
                pinchStartScale = nil
                if scale <= 1.01 { withAnimation(springAnim) { scale = 1.0; offset = .zero } }
            }
    }
}

/// 鼠标滚轮缩放桥接（NSView 本地监听器，仅鼠标在预览区时响应）
private struct MouseWheelZoomView: NSViewRepresentable {
    let onScroll: (CGFloat) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = WheelNSView(onScroll: onScroll)
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? WheelNSView)?.onScroll = onScroll
    }
}

private final class WheelNSView: NSView {
    var onScroll: ((CGFloat) -> Void)?
    private var monitor: Any?
    init(onScroll: @escaping (CGFloat) -> Void) {
        self.onScroll = onScroll
        super.init(frame: .zero)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] ev in
            guard let self = self, let win = self.window, ev.window == win else { return ev }
            let locInView = self.convert(ev.locationInWindow, from: nil)
            if self.bounds.contains(locInView), ev.deltaY != 0 {
                self.onScroll?(ev.deltaY)
                return nil
            }
            return ev
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let m = monitor { NSEvent.removeMonitor(m) } }
}

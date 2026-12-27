import SwiftUI
import UIKit

private func vsrArgCGFloat(_ key: String) -> CGFloat? {
    let a = ProcessInfo.processInfo.arguments
    guard let i = a.firstIndex(of: key), i + 1 < a.count, let v = Double(a[i + 1]) else { return nil }
    return CGFloat(v)
}

/// 可交互的原图 / 超分对比组件（上方预览框 + 自由位置放大）：
/// - 1×–8× 缩放：双指捏合、下方 −/+ 或快捷倍率胶囊（1× 2× 4× 8×）均可直达最大 8×
/// - 放大后单指在画面任意位置拖动即可调整查看区域（带边界保护不拖丢），「回中」一键复位查看位置
/// - 双击画面指向放大（放大点击处细节）/ 再双击回到 1×；对比线用下方滑杆或 1× 时点画面调整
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
        self._scale = State(initialValue: min(8.0, max(1.0, vsrArgCGFloat("-initZoom") ?? initialZoom)))
        if let ox = vsrArgCGFloat("-initOffsetX"), let oy = vsrArgCGFloat("-initOffsetY") {
            self._offset = State(initialValue: CGSize(width: ox, height: oy))
        }
    }

    private var springAnim: Animation { reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.28, dampingFraction: 0.88) }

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

                    layerContent(image: sr, placeholder: nil, in: CGSize(width: w, height: h))

                    layerContent(image: orig, placeholder: nil, in: CGSize(width: w, height: h))
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: max(0, min(w, w * divider)))
                        }

                    if sr == nil {
                        Text("超分画面将在此实时显示").font(.caption).foregroundColor(.gray)
                            .frame(width: w / 2, height: h)
                            .position(x: w * 0.75, y: h / 2)
                            .allowsHitTesting(false)
                            .zIndex(2)
                    }

                    Rectangle()
                        .fill(Color.white.opacity(0.96))
                        .frame(width: 2, height: h)
                        .shadow(color: .black.opacity(0.45), radius: 2, x: 0, y: 0)
                        .position(x: w * divider, y: h / 2)
                        .allowsHitTesting(false)

                    Color.clear
                        .frame(width: 24, height: h)
                        .contentShape(Rectangle())
                        .position(x: min(max(13, w * divider), max(13, w - 13)), y: h / 2)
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

                    if scale > 1.05 {
                        VStack {
                            Spacer()
                            HStack {
                                Spacer()
                                Text("拖动调整位置 · \(String(format: "%.1f", scale))×")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 7).padding(.vertical, 3)
                                    .background(Capsule().fill(Color.black.opacity(0.65)))
                            }
                        }
                        .padding(9)
                        .allowsHitTesting(false)
                    }
                }
                .frame(width: w, height: h)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .simultaneousGesture(dragGesture(in: CGSize(width: w, height: h)))
                .simultaneousGesture(magnifyGesture(in: CGSize(width: w, height: h)))
                .simultaneousGesture(
                    SpatialTapGesture(count: 2)
                        .onEnded { val in
                            handleDoubleTap(at: val.location, in: CGSize(width: w, height: h))
                        }
                )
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

            HStack(spacing: 8) {
                Image(systemName: "arrow.left.and.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary)
                Slider(value: $divider, in: 0.03...0.97)
                    .tint(.primary)
                    .controlSize(.small)
                zoomButtons
            }
            .padding(.horizontal, 2)

            ZoomPresetBar(scale: scale, onPreset: { setZoom($0) }, onRecenter: { recenterOnly() })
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

    private var zoomButtons: some View {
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
            Button { resetAll() } label: {
                Image(systemName: "arrow.counterclockwise").font(.system(size: 10, weight: .bold))
                    .frame(width: 26, height: 24).contentShape(Rectangle())
            }.buttonStyle(CleanPressStyle())
        }
        .foregroundColor(.primary)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
    }

    private func setZoom(_ target: CGFloat) {
        withAnimation(springAnim) {
            let next = min(8.0, max(1.0, target))
            scale = next
            offset = clampedOffset(next <= 1.01 ? .zero : offset, in: viewSize, at: next)
        }
    }

    private func stepZoom(_ delta: CGFloat) { setZoom(scale + delta) }

    private func recenterOnly() {
        withAnimation(springAnim) { offset = .zero }
    }

    private func resetAll() {
        withAnimation(springAnim) { scale = 1.0; offset = .zero; divider = 0.5 }
    }

    private func handleDoubleTap(at loc: CGPoint, in size: CGSize) {
        withAnimation(springAnim) {
            if scale > 1.05 {
                scale = 1.0; offset = .zero
            } else {
                let ns: CGFloat = 2.5
                let dx = loc.x - size.width / 2, dy = loc.y - size.height / 2
                offset = clampedOffset(CGSize(width: -dx * (ns / scale), height: -dy * (ns / scale)), in: size, at: ns)
                scale = ns
            }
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
        DragGesture(minimumDistance: 3)
            .onChanged { val in
                if scale > 1.01 {
                    if dragStartOffset == nil { dragStartOffset = offset }
                    let base = dragStartOffset ?? .zero
                    offset = clampedOffset(CGSize(width: base.width + val.translation.width, height: base.height + val.translation.height), in: size, at: scale)
                } else {
                    let rel = val.location.x / max(1, size.width)
                    divider = min(0.97, max(0.03, rel))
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
                scale = min(8.0, max(1.0, base * val))
                offset = clampedOffset(offset, in: size, at: scale)
            }
            .onEnded { _ in
                pinchStartScale = nil
                dragStartOffset = nil
                if scale <= 1.01 { withAnimation(springAnim) { scale = 1.0; offset = .zero } }
            }
    }
}

/// 单图放大预览（用于补帧 / 补帧超分页面内嵌预览）：支持 1–8× 捏合、快捷倍率、拖动调位置与回中
struct SingleImageZoomView: View {
    let image: UIImage?
    var label: String = "预览"
    var height: CGFloat = 195
    var placeholder: String = "选择素材后在此预览画面"
    var onExpand: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scale: CGFloat = min(8.0, max(1.0, vsrArgCGFloat("-initZoom") ?? 1.0))
    @State private var offset: CGSize = (vsrArgCGFloat("-initOffsetX") != nil && vsrArgCGFloat("-initOffsetY") != nil) ? CGSize(width: vsrArgCGFloat("-initOffsetX")!, height: vsrArgCGFloat("-initOffsetY")!) : .zero
    @State private var viewSize: CGSize = .zero
    @State private var dragStartOffset: CGSize? = nil
    @State private var pinchStartScale: CGFloat? = nil

    private var springAnim: Animation { reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.28, dampingFraction: 0.88) }

    private func fittedImageSize(in size: CGSize) -> CGSize {
        guard let img = image, img.size.width > 1, img.size.height > 1, size.width > 1, size.height > 1 else { return size }
        let a = img.size.width / img.size.height, ba = size.width / size.height
        return a > ba ? CGSize(width: size.width, height: size.width / a) : CGSize(width: size.height * a, height: size.height)
    }

    private func clampedOffset(_ off: CGSize, in size: CGSize, at zoom: CGFloat) -> CGSize {
        let f = fittedImageSize(in: size)
        let mx = max(0, (f.width * zoom - size.width) / 2), my = max(0, (f.height * zoom - size.height) / 2)
        return CGSize(width: min(mx, max(-mx, off.width)), height: min(my, max(-my, off.height)))
    }

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { geo in
                let w = geo.size.width, h = geo.size.height
                ZStack {
                    Color.black
                    if let image = image {
                        Image(uiImage: image).resizable().scaledToFit()
                            .frame(width: w, height: h)
                            .scaleEffect(scale)
                            .offset(offset)
                    } else {
                        Text(placeholder).font(.caption).foregroundColor(.gray)
                    }
                    VStack {
                        HStack {
                            Text(label).font(.system(size: 10, weight: .semibold)).foregroundColor(.white)
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(Capsule().fill(Color.black.opacity(0.68)))
                            Spacer()
                            if image != nil, let onExpand = onExpand {
                                Button(action: onExpand) {
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                        .font(.system(size: 10, weight: .bold)).foregroundColor(.white)
                                        .frame(width: 24, height: 22)
                                        .background(Capsule().fill(Color.black.opacity(0.62)))
                                }.buttonStyle(CleanPressStyle())
                            }
                        }
                        Spacer()
                    }
                    .padding(8)
                    if scale > 1.05 {
                        VStack {
                            Spacer()
                            HStack {
                                Spacer()
                                Text("拖动调位置 · \(String(format: "%.1f", scale))×")
                                    .font(.system(size: 9, weight: .semibold)).foregroundColor(.white)
                                    .padding(.horizontal, 7).padding(.vertical, 3)
                                    .background(Capsule().fill(Color.black.opacity(0.65)))
                            }
                        }
                        .padding(8).allowsHitTesting(false)
                    }
                }
                .frame(width: w, height: h)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .simultaneousGesture(
                    DragGesture(minimumDistance: 3)
                        .onChanged { val in
                            guard image != nil, scale > 1.01 else { return }
                            if dragStartOffset == nil { dragStartOffset = offset }
                            let b = dragStartOffset ?? .zero
                            offset = clampedOffset(CGSize(width: b.width + val.translation.width, height: b.height + val.translation.height), in: viewSize, at: scale)
                        }
                        .onEnded { _ in dragStartOffset = nil }
                )
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { val in
                            guard image != nil else { return }
                            if pinchStartScale == nil { pinchStartScale = scale }
                            scale = min(8.0, max(1.0, (pinchStartScale ?? scale) * val))
                            offset = clampedOffset(offset, in: viewSize, at: scale)
                        }
                        .onEnded { _ in
                            pinchStartScale = nil; dragStartOffset = nil
                            if scale <= 1.01 { withAnimation(springAnim) { scale = 1.0; offset = .zero } }
                        }
                )
                .simultaneousGesture(
                    SpatialTapGesture(count: 2).onEnded { val in
                        guard image != nil else { return }
                        withAnimation(springAnim) {
                            if scale > 1.05 { scale = 1.0; offset = .zero }
                            else {
                                let ns: CGFloat = 2.5
                                offset = clampedOffset(CGSize(width: -(val.location.x - viewSize.width / 2) * ns, height: -(val.location.y - viewSize.height / 2) * ns), in: viewSize, at: ns)
                                scale = ns
                            }
                        }
                    }
                )
                .onAppear { viewSize = CGSize(width: w, height: h) }
                .onChange(of: geo.size) { _, ns in viewSize = ns; offset = clampedOffset(offset, in: ns, at: scale) }
            }
            .frame(height: height)

            HStack {
                Text("双指放大 · 放大后单指拖动调位置（最大 8×）").font(.system(size: 10)).foregroundColor(.secondary).lineLimit(1)
                Spacer(minLength: 6)
                HStack(spacing: 0) {
                    Button { setZoom(scale - 0.5) } label: {
                        Image(systemName: "minus").font(.system(size: 11, weight: .bold)).frame(width: 26, height: 24).contentShape(Rectangle())
                    }.buttonStyle(CleanPressStyle())
                    Text("\(Int((scale * 100).rounded()))%").font(.system(size: 10, weight: .semibold).monospacedDigit()).frame(minWidth: 34)
                    Button { setZoom(scale + 0.5) } label: {
                        Image(systemName: "plus").font(.system(size: 11, weight: .bold)).frame(width: 26, height: 24).contentShape(Rectangle())
                    }.buttonStyle(CleanPressStyle())
                    Button { resetAll() } label: {
                        Image(systemName: "arrow.counterclockwise").font(.system(size: 10, weight: .bold)).frame(width: 26, height: 24).contentShape(Rectangle())
                    }.buttonStyle(CleanPressStyle())
                }
                .foregroundColor(.primary)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
            }

            ZoomPresetBar(scale: scale, onPreset: { setZoom($0) }, onRecenter: { recenterOnly() })
        }
        .onChange(of: image) { _, _ in offset = clampedOffset(offset, in: viewSize, at: scale) }
    }

    private func setZoom(_ target: CGFloat) {
        withAnimation(springAnim) {
            let next = min(8.0, max(1.0, target))
            scale = next
            offset = clampedOffset(next <= 1.01 ? .zero : offset, in: viewSize, at: next)
        }
    }
    private func recenterOnly() { withAnimation(springAnim) { offset = .zero } }
    private func resetAll() { withAnimation(springAnim) { scale = 1.0; offset = .zero } }
}

/// 快捷倍率胶囊行：1× 2× 4× 8× + 位置回中
struct ZoomPresetBar: View {
    let scale: CGFloat
    var onPreset: (CGFloat) -> Void
    var onRecenter: () -> Void

    private let presets: [CGFloat] = [1, 2, 4, 8]

    var body: some View {
        HStack(spacing: 6) {
            Text("倍率").font(.system(size: 10, weight: .medium)).foregroundColor(.secondary)
            ForEach(presets, id: \.self) { p in
                let sel = abs(scale - p) < 0.08
                Button { onPreset(p) } label: {
                    Text("\(Int(p))×")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundColor(sel ? Color(uiColor: .systemBackground) : .primary)
                        .frame(minWidth: 36, maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(sel ? Color.primary : Color.primary.opacity(0.07)))
                        .contentShape(Capsule())
                }
                .buttonStyle(CleanPressStyle())
            }
            Button(action: onRecenter) {
                Text("回中").font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.primary)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                    .contentShape(Capsule())
            }
            .buttonStyle(CleanPressStyle())
            .accessibilityLabel("位置回中")
        }
        .padding(.horizontal, 2)
    }
}

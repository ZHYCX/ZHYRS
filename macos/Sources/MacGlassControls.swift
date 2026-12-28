import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ImageIO

/// 速度驱动液态透镜形变（横向拉伸 + 纵向微压，随弹簧插值回弹）
struct MacLiquidStretchLens: ViewModifier {
    var x: CGFloat
    var y: CGFloat
    var w: CGFloat
    var h: CGFloat
    var stretch: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .frame(width: w, height: h)
            .scaleEffect(x: 1 + min(0.22, stretch), y: max(0.86, 1 - stretch * 0.45), anchor: .center)
            .position(x: x, y: y)
    }
}

// MARK: - 跨页共享的玻璃基础组件（macOS 26 原生玻璃 + 低版本材质回退）

struct MacBrandText: View {
    @AppStorage("pro_unlocked") private var proUnlocked: Bool = false
    var body: some View {
        Text(proUnlocked ? "ZHYRsPro" : "ZHYRS")
            .font(.system(size: 26, weight: .bold))
    }
}

struct MacSegOption<T: Hashable>: Identifiable {
    let id: String
    let title: String
    let value: T
    init(id: String, title: String, value: T) { self.id = id; self.title = title; self.value = value }
}

/// 液态玻璃透镜胶囊（不遮挡前景文字的透明玻璃材质：磨砂折射底 + 双高光折射边 + 柔光阴影）
struct MacLensCapsule: View {
    @Environment(\.colorScheme) private var cs
    @AppStorage("mac_low_power_ui") private var lowPower: Bool = false

    var body: some View {
        if #available(macOS 26.0, *), !lowPower {
            Capsule()
                .fill(Color.white.opacity(0.001))
                .glassEffect(.regular.interactive(), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(cs == .dark ? 0.10 : 0.05), lineWidth: 0.6))
                .shadow(color: Color.black.opacity(cs == .dark ? 0.35 : 0.12), radius: 6, x: 0, y: 2.5)
        } else {
            Capsule()
                .fill(cs == .dark ? Color(white: 0.22) : Color.white)
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.8))
                .shadow(color: Color.black.opacity(cs == .dark ? 0.35 : 0.10), radius: 6, x: 0, y: 2.5)
        }
    }
}

/// 原生液态玻璃形变透镜（复刻分辨率胶囊的 glassEffectID 水滴拉伸回弹动画，应用于按钮标签本身，文字原生在最上层）
struct MacLiquidLensMod: ViewModifier {
    let selected: Bool
    let ns: Namespace.ID
    var lensID: String = "activeLiquidLens"

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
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

/// 磨砂玻璃轨道 + 在选项间弹性滑动、可横向拖动的玻璃透镜分段器（精确像素坐标，不依赖 matchedGeometry 缓存）
struct MacGlassSegBar<T: Hashable>: View {
    let options: [MacSegOption<T>]
    @Binding var selection: T
    var minHeight: CGFloat = 32
    var fontSize: CGFloat = 12.5

    @AppStorage("mac_low_power_ui") private var lowPowerUI: Bool = false
    @Environment(\.colorScheme) private var cs
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var lensPhysics = LiquidLensPhysics()
    @State private var draggingLens = false

    var body: some View {
        GeometryReader { geo in
            let n = max(1, options.count)
            let pad: CGFloat = 3
            let spacing: CGFloat = 2
            let innerW = max(1, geo.size.width - pad * 2)
            let slotW = max(16, (innerW - CGFloat(n - 1) * spacing) / CGFloat(n))
            let strideW = slotW + spacing
            let selIdxOpt = options.firstIndex(where: { $0.value == selection })
            let selIdx = max(0, selIdxOpt ?? 0)
            let slotCenter = pad + slotW * 0.5 + CGFloat(selIdx) * strideW
            let lensW = max(16, slotW)
            let totalH = minHeight + 6
            let b = lensPhysics.bounds

            ZStack(alignment: .topLeading) {
                MacLensCapsule()
                    .modifier(MacLiquidPhysicsLensFrame(left: b.x, right: b.y, baseW: lensW, centerY: totalH * 0.5, height: minHeight - 2))
                    .allowsHitTesting(false)
                    .opacity(options.isEmpty || selIdxOpt == nil ? 0 : 1)
                    .animation(reduceMotion ? .easeOut(duration: 0.12) : .easeOut(duration: 0.16), value: selIdxOpt == nil)

                HStack(spacing: spacing) {
                    ForEach(options) { opt in
                        let sel = selection == opt.value
                        Button {
                            selection = opt.value
                        } label: {
                            Text(opt.title)
                                .font(.system(size: fontSize, weight: sel ? .semibold : .medium))
                                .foregroundColor(sel ? Color.primary : Color.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)
                                .frame(maxWidth: .infinity, minHeight: minHeight)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(MacChipPressStyle())
                    }
                }
                .padding(.horizontal, pad)
                .frame(width: geo.size.width, height: totalH)
            }
            .frame(width: geo.size.width, height: totalH)
            .contentShape(Capsule())
            .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.28, dampingFraction: 0.9), value: selection)
            .onAppear {
                if !lensPhysics.isRunning { lensPhysics.placeImmediately(center: slotCenter, width: lensW) }
            }
            .onChange(of: slotCenter) { _, nc in
                if !draggingLens {
                    if reduceMotion { lensPhysics.placeImmediately(center: nc, width: lensW) }
                    else { lensPhysics.moveTarget(center: nc, width: lensW) }
                }
            }
            .onChange(of: lensW) { _, newW in
                lensPhysics.placeImmediately(center: slotCenter, width: newW)
            }
            .onChange(of: draggingLens) { _, isDrag in
                guard !isDrag else { return }
                lensPhysics.moveTarget(center: slotCenter, width: lensW)
            }
            .highPriorityGesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .local)
                    .onChanged { g in
                        guard abs(g.translation.width) >= abs(g.translation.height) * 0.7, !options.isEmpty else { return }
                        let minX = pad + lensW * 0.5
                        let maxX = max(minX, geo.size.width - pad - lensW * 0.5)
                        let fx = min(maxX, max(minX, g.location.x))
                        if !draggingLens { draggingLens = true }
                        if reduceMotion { lensPhysics.placeImmediately(center: fx, width: lensW) }
                        else { lensPhysics.moveTarget(center: fx, width: lensW) }
                        let rawIdx = Int(((fx - pad - slotW * 0.5) / max(1, strideW)).rounded())
                        let idx = min(options.count - 1, max(0, rawIdx))
                        if options[idx].value != selection { selection = options[idx].value }
                    }
                    .onEnded { _ in draggingLens = false }
            )
        }
        .frame(height: minHeight + 6)
        .background(Capsule().fill(Color.primary.opacity(cs == .dark ? 0.10 : 0.055)))
        .onAppear { startMorphDemoIfNeeded() }
    }

    @State private var morphDemoStarted = false
    private func startMorphDemoIfNeeded() {
        guard !morphDemoStarted, ProcessInfo.processInfo.arguments.contains("-morphDemo"), options.count > 1 else { return }
        morphDemoStarted = true
        Timer.scheduledTimer(withTimeInterval: 0.85, repeats: true) { _ in
            DispatchQueue.main.async {
                guard let cur = options.firstIndex(where: { $0.value == selection }) else { return }
                let next = (cur + 1) % options.count
                selection = options[next].value
            }
        }
    }
}

/// 玻璃轨道 + 清澈玻璃球拇指的数值滑块（支持拖动、点按跳转与 step 吸附）
struct GlassRangeSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double = 1
    var onUserChange: (() -> Void)? = nil

    @Environment(\.colorScheme) private var cs
    @Environment(\.isEnabled) private var isEnabled
    @AppStorage("mac_low_power_ui") private var lowPowerUI: Bool = false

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
                    .frame(height: 5)

                Capsule()
                    .fill(Color.primary)
                    .frame(width: max(3, cx), height: 5)

                sliderThumb
                    .frame(width: 26, height: 26)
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
                        let clean = ((raw / st).rounded() * st * 10000.0).rounded() / 10000.0
                        let nv = min(range.upperBound, max(range.lowerBound, clean))
                        if abs(nv - value) > 0.00001 {
                            value = nv
                            onUserChange?()
                        }
                    }
            )
        }
        .frame(height: 32)
        .opacity(isEnabled ? 1 : 0.45)
    }

    @ViewBuilder
    private var sliderThumb: some View {
        if #available(macOS 26.0, *), !lowPowerUI {
            Circle()
                .fill(Color.white.opacity(0.001))
                .glassEffect(.regular.interactive(), in: Circle())
        } else {
            ZStack {
                Circle().fill(.ultraThinMaterial)
                Circle().fill(Color.white.opacity(cs == .dark ? 0.28 : 0.55))
                Circle().strokeBorder(Color.white.opacity(0.85), lineWidth: 1)
            }
            .shadow(color: Color.black.opacity(cs == .dark ? 0.4 : 0.16), radius: 4, x: 0, y: 2)
        }
    }
}

struct MacGlassCardMod: ViewModifier {
    @AppStorage("mac_low_power_ui") private var lowPower: Bool = false
    @Environment(\.colorScheme) private var cs
    var cornerRadius: CGFloat = 22
    func body(content: Content) -> some View {
        content
            .padding(18)
            .background(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(cs == .dark ? Color.black : Color.white))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(Color.primary.opacity(cs == .dark ? 0.14 : 0.09), lineWidth: 1))
    }
}

extension View {
    func macGlassPanel(cornerRadius: CGFloat = 18) -> some View { modifier(MacGlassCardMod(cornerRadius: cornerRadius)) }
}

struct MacGlassBtnMod: ViewModifier {
    @AppStorage("mac_low_power_ui") private var lowPower: Bool = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var cs
    var prominent: Bool = false
    func body(content: Content) -> some View {
        if prominent {
            let fg: Color = cs == .dark ? Color.black : Color.white
            Group {
                if !isEnabled {
                    content
                        .foregroundColor(cs == .dark ? Color.white.opacity(0.52) : Color.black.opacity(0.38))
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(Capsule().fill(Color.primary.opacity(cs == .dark ? 0.14 : 0.08)))
                } else if #available(macOS 26.0, *), !lowPower {
                    content
                        .foregroundColor(fg)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .glassEffect(Glass.regular.tint(cs == .dark ? Color.white : Color.black).interactive(), in: Capsule())
                } else {
                    content
                        .foregroundColor(fg)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(Capsule().fill(cs == .dark ? Color.white : Color.black))
                }
            }
            .buttonStyle(MacPressStyle())
        } else {
            Group {
                if #available(macOS 26.0, *), !lowPower, isEnabled {
                    content
                        .foregroundColor(Color.primary)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .glassEffect(.regular.interactive(), in: Capsule())
                } else {
                    content
                        .foregroundColor(isEnabled ? Color.primary : Color.secondary)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(Capsule().fill(Color.primary.opacity(isEnabled ? 0.065 : 0.04)))
                }
            }
            .buttonStyle(MacPressStyle())
        }
    }
}

extension View {
    func macGlassBtn(prominent: Bool = false) -> some View { modifier(MacGlassBtnMod(prominent: prominent)) }
}

struct MacPageBackground: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        (scheme == .dark ? Color.black : Color.white)
            .ignoresSafeArea()
    }
}

// MARK: - 引擎路径与通用 Python 子进程运行器（图片超分 / 补帧共用）

enum MacEngineSupport {
    static let imageExts: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "webp", "tif", "tiff", "bmp"]
    static let videoExts: Set<String> = ["mp4", "mov", "mkv", "avi", "m4v", "webm", "mts", "m2ts", "ts", "flv", "wmv", "3gp"]

    static func resolveFFmpeg() -> String {
        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("engine/ffmpeg").path
            if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        }
        for p in ["/Users/zhy/.local/bin/ffmpeg", "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"] {
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return "ffmpeg"
    }

    static func pythonEnv() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        if let res = Bundle.main.resourceURL {
            env["PYTHONHOME"] = res.appendingPathComponent("runtime").path
        }
        env["PYTHONNOUSERSITE"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        env["VIDEOSR_FFMPEG"] = resolveFFmpeg()
        return env
    }

    /// 用 AppKit 原生解码器读取图片（自动处理 EXIF 方向、HEIC/WebP 等）并另存为标准 PNG，作为引擎输入
    static func normalizedPNG(from url: URL) -> URL? {
        guard let img = NSImage(contentsOf: url) else { return nil }
        let tiff = img.tiffRepresentation
        guard let rep = tiff.flatMap({ NSBitmapImageRep(data: $0) }) else { return nil }
        guard let data = rep.representation(using: .png, properties: [:]) else { return nil }
        let dst = FileManager.default.temporaryDirectory.appendingPathComponent("zhyrs_img_in_\(UUID().uuidString.prefix(8)).png")
        do { try data.write(to: dst); return dst } catch { return nil }
    }

    static func originalImageSize(of url: URL) -> CGSize {
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let pw = props[kCGImagePropertyPixelWidth] as? Double,
           let ph = props[kCGImagePropertyPixelHeight] as? Double, pw > 0, ph > 0 {
            let o = props[kCGImagePropertyOrientation] as? Int ?? 1
            return (o >= 5 && o <= 8) ? CGSize(width: ph, height: pw) : CGSize(width: pw, height: ph)
        }
        if let img = NSImage(contentsOf: url), img.size.width > 0 { return img.size }
        return CGSize(width: 1920, height: 1080)
    }

    static func loadThumb(of url: URL, maxSide: CGFloat = 900) -> NSImage? {
        guard let img = NSImage(contentsOf: url) else { return nil }
        let s = img.size
        guard s.width > maxSide || s.height > maxSide else { return img }
        let k = min(maxSide / max(1, s.width), maxSide / max(1, s.height))
        let ns = NSSize(width: max(2, (s.width * k).rounded()), height: max(2, (s.height * k).rounded()))
        let out = NSImage(size: ns)
        out.lockFocus()
        img.draw(in: NSRect(origin: .zero, size: ns), from: NSRect(origin: .zero, size: s), operation: .sourceOver, fraction: 1)
        out.unlockFocus()
        return out
    }
}

final class MacPythonTaskRunner: ObservableObject {
    @Published var inputURL: URL? = nil
    @Published var inputFileSize: String = ""
    @Published var thumb: NSImage? = nil
    @Published var sourceW: Int = 0
    @Published var sourceH: Int = 0

    @Published var isRunning: Bool = false
    @Published var progress: Double = 0
    @Published var stage: String = "待开始"
    @Published var eta: Double = 0
    @Published var elapsed: Double = 0
    @Published var fps: Double = 0
    @Published var outRes: String = ""
    @Published var origImage: NSImage? = nil
    @Published var srImage: NSImage? = nil
    @Published var outputURL: URL? = nil
    @Published var outputFPS: Double = 0
    @Published var dupFramesRemoved: Int = 0
    @Published var outputFrames: Int = 0
    @Published var banner: String = ""
    @Published var bannerIsError: Bool = false
    @Published var logs: [String] = []
    @Published var showLog: Bool = false

    private var process: Process? = nil
    private var outPipeRef: Pipe? = nil
    private var errPipeRef: Pipe? = nil
    private var stdoutBuffer = Data()
    private var stderrBuffer = Data()
    private var didReceiveDone = false
    private var cancelledByUser = false
    private var processExited = false
    private var stdoutEOF = false
    private var stderrEOF = false
    private var finalExitCode: Int32 = 0
    private let lock = NSLock()
    private var tempDir: URL? = nil
    private var rawOutputURL: URL? = nil
    private var fileTag: String = ""
    private var outExt: String = "mp4"
    private var lastResTag: String = ""
    private var lastPreviewApplyTime: CFAbsoluteTime = 0
    private var keepTempInput: URL? = nil
    private var lastActivityAt = Date()
    private var activityWatchdog: DispatchSourceTimer? = nil

    private static let qaLogPath: String? = {
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: "-qaLog"), i + 1 < a.count { return a[i + 1] }
        return nil
    }()

    private func qaWrite(_ s: String) {
        guard let path = Self.qaLogPath else { return }
        if !FileManager.default.fileExists(atPath: path) { try? "".write(toFile: path, atomically: true, encoding: .utf8) }
        if let fh = FileHandle(forWritingAtPath: path) {
            fh.seekToEndOfFile()
            if let d = (s + "\n").data(using: .utf8) { fh.write(d) }
            try? fh.close()
        }
    }

    func appendLog(_ text: String) {
        qaWrite(text)
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let stamp = formatter.string(from: Date())
        DispatchQueue.main.async {
            for line in text.components(separatedBy: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                self.logs.append("[\(stamp)] \(line)")
            }
            if self.logs.count > 1000 { self.logs.removeFirst(self.logs.count - 1000) }
        }
    }

    private func showBanner(_ text: String, isError: Bool) {
        qaWrite("[BANNER err=\(isError)] \(text)")
        DispatchQueue.main.async { self.banner = text; self.bannerIsError = isError }
    }

    private func startActivityWatchdog() {
        stopActivityWatchdog()
        lastActivityAt = Date()
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 5.0, repeating: 5.0, leeway: .seconds(1))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = self.isRunning && !self.processExited
            let idleSec = Date().timeIntervalSince(self.lastActivityAt)
            self.lock.unlock()
            if active && idleSec > 150.0 {
                self.stopActivityWatchdog()
                self.appendLog("稳定性看门狗：子进程超过 150 秒无任何进展输出，已自动终止防止永久卡死（可重试或开启稳定 CPU 模式）")
                self.lock.lock()
                let p = self.process
                self.lock.unlock()
                if let p, p.isRunning {
                    let pid = p.processIdentifier
                    p.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) { [weak p] in
                        if let p, p.isRunning { kill(pid, SIGKILL) }
                    }
                }
            }
        }
        t.resume()
        activityWatchdog = t
    }

    private func stopActivityWatchdog() {
        activityWatchdog?.cancel()
        activityWatchdog = nil
    }

    func cancel() {
        guard isRunning else { return }
        cancelledByUser = true
        stopActivityWatchdog()
        appendLog("用户请求取消任务，正在终止子进程…")
        stage = "正在停止…"
        if let p = process {
            p.terminate()
            let pid = p.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) { [weak p] in
                if let p, p.isRunning { kill(pid, SIGKILL) }
            }
        }
    }

    func run(input: URL, mode: String, extraArgs: [String], modelArgs: [String], outSuffix: String, ext: String) {
        guard !isRunning else { return }
        cancelledByUser = false; didReceiveDone = false; processExited = false
        stdoutEOF = false; stderrEOF = false; finalExitCode = 0
        stdoutBuffer = Data(); stderrBuffer = Data()
        lastActivityAt = Date()
        progress = 0; eta = 0; fps = 0; elapsed = 0; outputURL = nil
        origImage = nil; srImage = nil; outRes = ""
        banner = ""; logs = []

        guard let resources = Bundle.main.resourceURL else {
            showBanner("找不到 App 资源目录", isError: true); return
        }
        let runtimeDir = resources.appendingPathComponent("runtime")
        let pythonBin = runtimeDir.appendingPathComponent("bin/python3")
        let scriptURL = resources.appendingPathComponent("engine/sr_worker.py")
        guard FileManager.default.fileExists(atPath: pythonBin.path) else {
            showBanner("内置 Python 运行时不存在", isError: true); return
        }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("VideoSR_\(UUID().uuidString)")
        let prev = tmp.appendingPathComponent("preview")
        try? FileManager.default.createDirectory(at: prev, withIntermediateDirectories: true)
        let baseName = input.deletingPathExtension().lastPathComponent
        lastResTag = outSuffix
        let rawOut = tmp.appendingPathComponent("\(baseName)_\(outSuffix)_raw.\(ext)")
        tempDir = tmp; rawOutputURL = rawOut; fileTag = outSuffix; outExt = ext

        stage = "正在准备任务…"
        isRunning = true
        appendLog("========== 开始\(mode == "image" ? "图片超分" : (mode == "combo" ? "补帧超分" : "补帧"))任务 ==========")
        appendLog("参数：\(extraArgs.joined(separator: " "))")

        let p = Process()
        p.executableURL = pythonBin
        var args = [
            scriptURL.path,
            "--mode", mode,
            "--input", input.path,
            "--output", rawOut.path,
            "--workdir", prev.path,
        ] + modelArgs + extraArgs
        if UserDefaults.standard.bool(forKey: "mac_cpu_only") {
            args.append("--cpu-only")
            appendLog("已开启稳定 CPU 推理模式（--cpu-only）")
        }
        p.arguments = args
        p.environment = MacEngineSupport.pythonEnv()

        let outPipe = Pipe(), errPipe = Pipe()
        outPipeRef = outPipe; errPipeRef = errPipe
        p.standardOutput = outPipe; p.standardError = errPipe
        process = p

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            guard let self = self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            if data.isEmpty { self.stdoutEOF = true; self.finishIfReady(); return }
            self.lastActivityAt = Date()
            self.stdoutBuffer.append(data)
            if self.stdoutBuffer.count > 4_194_304 { self.stdoutBuffer.removeFirst(self.stdoutBuffer.count - 1_048_576) }
            while let range = self.stdoutBuffer.range(of: Data([0x0A])) {
                let lineData = self.stdoutBuffer.subdata(in: 0..<range.lowerBound)
                self.stdoutBuffer.removeSubrange(0...range.lowerBound)
                if let line = String(data: lineData, encoding: .utf8) { self.handleStdoutLine(line) }
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            guard let self = self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            if data.isEmpty { self.stderrEOF = true; self.finishIfReady(); return }
            self.stderrBuffer.append(data)
            self.lastActivityAt = Date()
            if self.stderrBuffer.count > 4_194_304 { self.stderrBuffer.removeFirst(self.stderrBuffer.count - 1_048_576) }
            while let range = self.stderrBuffer.range(of: Data([0x0A])) {
                let lineData = self.stderrBuffer.subdata(in: 0..<range.lowerBound)
                self.stderrBuffer.removeSubrange(0...range.lowerBound)
                if let line = String(data: lineData, encoding: .utf8) { self.appendLog(line) }
            }
        }
        p.terminationHandler = { [weak self] proc in
            guard let self = self else { return }
            self.lock.lock()
            self.processExited = true
            self.finalExitCode = proc.terminationStatus
            self.lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                self.lock.lock(); self.stdoutEOF = true; self.stderrEOF = true; self.lock.unlock()
            }
            self.finishIfReady()
        }
        do {
            try p.run()
            startActivityWatchdog()
            appendLog("Python 引擎进程已启动 (PID: \(p.processIdentifier))，ffmpeg：\(MacEngineSupport.resolveFFmpeg())")
        } catch {
            isRunning = false
            showBanner("启动推理进程失败：\(error.localizedDescription)", isError: true)
        }
    }

    private func finishIfReady() {
        guard processExited, stdoutEOF, stderrEOF else { return }
        DispatchQueue.main.async {
            guard self.isRunning else { return }
            self.isRunning = false
            self.stopActivityWatchdog()
            self.outPipeRef?.fileHandleForReading.readabilityHandler = nil
            self.errPipeRef?.fileHandleForReading.readabilityHandler = nil
            self.outPipeRef = nil; self.errPipeRef = nil; self.process = nil
            if let tmpIn = self.keepTempInput { try? FileManager.default.removeItem(at: tmpIn); self.keepTempInput = nil }
            if self.cancelledByUser {
                self.stage = "已停止"
                self.showBanner("已手动停止任务", isError: false)
            } else if self.didReceiveDone, self.finalExitCode == 0 {
                self.progress = 100
                self.copyResultToDesktop()
            } else {
                self.stage = "出错停止 (退出码 \(self.finalExitCode))"
                self.showBanner("处理失败，请查看下方实时日志中的报错信息", isError: true)
            }
        }
    }

    private func handleStdoutLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }
        switch type {
        case "meta":
            let w = obj["width"] as? Int ?? 0
            let h = obj["height"] as? Int ?? 0
            let ow = obj["outWidth"] as? Int ?? 0
            let oh = obj["outHeight"] as? Int ?? 0
            let label = obj["modelLabel"] as? String ?? ""
            DispatchQueue.main.async {
                self.sourceW = w; self.sourceH = h
                self.outRes = "\(ow)×\(oh)"
            }
            appendLog("输入 \(w)×\(h) → 输出 \(ow)×\(oh)，引擎：\(label)")
        case "stage":
            if let s = obj["stage"] as? String { DispatchQueue.main.async { self.stage = s } }
        case "progress":
            let pct = (obj["percent"] as? Double) ?? 0
            let fpsV = (obj["fps"] as? Double) ?? 0
            let etaV = (obj["eta"] as? Double) ?? 0
            let elV = (obj["elapsed"] as? Double) ?? 0
            let st = obj["stage"] as? String
            DispatchQueue.main.async {
                self.progress = pct; self.fps = fpsV; self.eta = etaV; self.elapsed = elV
                if let st = st, !st.isEmpty { self.stage = st }
            }
        case "preview":
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastPreviewApplyTime < 0.4 && progress < 99 { return }
            lastPreviewApplyTime = now
            applyPreview(obj)
        case "done":
            didReceiveDone = true
            if let of = obj["outFps"] as? Double { DispatchQueue.main.async { self.outputFPS = of } }
            DispatchQueue.main.async { self.dupFramesRemoved = (obj["dupRemoved"] as? Int) ?? 0 }
            if let fr = obj["frames"] as? Int { DispatchQueue.main.async { self.outputFrames = fr } }
            if let p = obj["output"] as? String, FileManager.default.fileExists(atPath: p) {
                // 立即把成片帧/成品图读出来显示
                if outExt == "png" {
                    DispatchQueue.main.async { self.srImage = NSImage(contentsOfFile: p) }
                }
            }
        default:
            break
        }
    }

    private func applyPreview(_ obj: [String: Any]) {
        let origPath = obj["orig"] as? String
        let srPath = obj["sr"] as? String
        DispatchQueue.main.async {
            if let p = origPath, let im = NSImage(contentsOfFile: p) { self.origImage = im }
            if let p = srPath, let im = NSImage(contentsOfFile: p) { self.srImage = im }
        }
    }

    private func copyResultToDesktop() {
        guard let src = rawOutputURL, let input = inputURL else { return }
        stage = "正在拷贝到桌面…"
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
        let baseName = input.deletingPathExtension().lastPathComponent
        // 输入经过规范化临时 PNG 时，文件名仍取用户原文件名
        let cleanBase = baseName.hasPrefix("zhyrs_img_in_") ? (UserDefaults.standard.string(forKey: "mac_last_img_name") ?? "图片") : baseName
        var dest = desktop.appendingPathComponent("\(cleanBase)_\(lastResTag).\(outExt)")
        var idx = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = desktop.appendingPathComponent("\(cleanBase)_\(lastResTag)_\(idx).\(outExt)")
            idx += 1
        }
        do {
            try FileManager.default.copyItem(at: src, to: dest)
            desktopOutputURL = dest
            outputURL = dest
            stage = "完成 · 已放到桌面"
            if outputFPS > 0 && outExt != "png" {
                showBanner(String(format: "已保存到桌面 · 实测输出 %.1f fps · %d 帧", outputFPS, outputFrames), isError: false)
            } else {
                showBanner("已保存到桌面：\(dest.lastPathComponent)", isError: false)
            }
            appendLog("任务成功！成品已复制到桌面：\(dest.path)")
            NSSound(named: "Glass")?.play()
            if let tmp = tempDir { try? FileManager.default.removeItem(at: tmp); tempDir = nil }
        } catch {
            showBanner("拷贝到桌面失败：\(error.localizedDescription)", isError: true)
        }
    }

    var desktopOutputURL: URL? {
        get { outputURL }
        set { outputURL = newValue }
    }

    func revealInFinder() {
        if let u = outputURL { NSWorkspace.shared.activateFileViewerSelecting([u]) }
    }

    func openOutput() {
        if let u = outputURL { NSWorkspace.shared.open(u) }
    }

    func registerTempInput(_ u: URL) { keepTempInput = u }
}


// MARK: - 双边缘弹簧液态透镜物理引擎（与 iOS 同源参数）
@MainActor
final class LiquidLensPhysics: ObservableObject {
    @Published private(set) var bounds: CGPoint = CGPoint(x: 0, y: 0)
    private var curL: CGFloat = 0, curR: CGFloat = 0
    private var vL: CGFloat = 0, vR: CGFloat = 0
    private var tgtL: CGFloat = 0, tgtR: CGFloat = 0
    private var minW: CGFloat = 20
    private var task: Task<Void, Never>? = nil
    private var lastTime: CFTimeInterval = 0

    var isRunning: Bool { task != nil }

    func placeImmediately(center: CGFloat, width: CGFloat) {
        task?.cancel(); task = nil
        minW = width * 0.62
        curL = center - width * 0.5; curR = center + width * 0.5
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

struct MacLiquidPhysicsLensFrame: ViewModifier {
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

struct MacPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.965 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(configuration.isPressed
                ? Animation.spring(response: 0.20, dampingFraction: 0.86, blendDuration: 0)
                : Animation.spring(response: 0.34, dampingFraction: 0.78, blendDuration: 0), value: configuration.isPressed)
    }
}

struct MacChipPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.52 : 1)
            .animation(configuration.isPressed ? .easeOut(duration: 0.10) : .spring(response: 0.22, dampingFraction: 0.88, blendDuration: 0), value: configuration.isPressed)
    }
}

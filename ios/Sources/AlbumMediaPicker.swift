import Foundation
import PhotosUI
import UniformTypeIdentifiers
import SwiftUI
import ObjectiveC

enum AlbumMediaKind {
    case video
    case image

    var utType: UTType { self == .video ? .movie : .image }
    var folderName: String { self == .video ? "LastInput" : "ImageInput" }

    var config: PHPickerConfiguration {
        var c = PHPickerConfiguration(photoLibrary: PHPhotoLibrary.shared())
        c.selectionLimit = 1
        c.filter = self == .video ? .videos : .images
        // 直取原文件，避免 4K / ProRes 视频被系统先转码而长时间无响应
        c.preferredAssetRepresentationMode = .current
        return c
    }
}

/// 相册选材成功结果：持久沙盒 URL + 用户可读的原始文件名
struct AlbumPickedFile {
    let url: URL
    let originalName: String
}

/// 一次相册素材的读取与落盘会话。
/// 关键生命周期保证：开始后由主线程全局表强引用持有，直到 finish 移除。
/// 因此即便承载选择器的 SwiftUI sheet 与 Coordinator 在用户点选后立刻销毁，
/// 读取器依然完整存活并把新素材结果送达界面回调。
final class AlbumItemLoader {
    private static var retainedLoaders: [UUID: AlbumItemLoader] = [:]

    private let id = UUID()
    private let kind: AlbumMediaKind
    private let onProgress: (Double) -> Void
    private let onNote: ((String) -> Void)?
    private let completion: (Result<AlbumPickedFile, Error>) -> Void

    private let stateLock = NSLock()
    private var finished = false
    private var currentProgress: Progress?
    private var timer: Timer?
    private var attemptToken = 0
    private var usedAttempts: Set<String> = []
    private var lastProgressValue: Double = 0
    private var lastProgressAt = Date()
    private var startedAt = Date()
    private var provider: NSItemProvider?
    private var sentLongWaitNote = false

    init(kind: AlbumMediaKind, onProgress: @escaping (Double) -> Void,
         onNote: ((String) -> Void)? = nil,
         completion: @escaping (Result<AlbumPickedFile, Error>) -> Void) {
        self.kind = kind
        self.onProgress = onProgress
        self.onNote = onNote
        self.completion = completion
    }

    func start(with itemProvider: NSItemProvider) {
        // 先在闭包里强捕获 self，进入主线程后立刻登记到全局强引用表
        DispatchQueue.main.async {
            guard AlbumItemLoader.retainedLoaders[self.id] == nil else { return }
            AlbumItemLoader.retainedLoaders[self.id] = self
            self.provider = itemProvider
            self.startedAt = Date()
            self.lastProgressAt = Date()
            NSLog("[AlbumPick] start kind=%@ types=%@", self.kind == .video ? "video" : "image",
                  itemProvider.registeredTypeIdentifiers.joined(separator: ","))
            self.startTimer()
            self.tryNextMethod()
        }
    }

    func cancel() {
        DispatchQueue.main.async {
            guard !self.finished else { return }
            self.finish(.failure(CancellationError()))
        }
    }

    private func candidateTypeIdentifiers(for provider: NSItemProvider) -> [String] {
        var ids: [String] = []
        let primary = kind.utType.identifier
        let fallback = kind == .video ? UTType.audiovisualContent.identifier : UTType.content.identifier
        for id in [primary, fallback, "public.file-url"] where provider.hasItemConformingToTypeIdentifier(id) {
            if !ids.contains(id) { ids.append(id) }
        }
        return ids
    }

    private func attemptPlan(for provider: NSItemProvider) -> [(id: String, inPlace: Bool)] {
        let ids = candidateTypeIdentifiers(for: provider)
        var plan: [(String, Bool)] = []
        if let first = ids.first { plan.append((first, true)) }
        for id in ids { plan.append((id, false)) }
        return plan
    }

    private func tryNextMethod() {
        guard !finished, let provider else { return }
        let plan = attemptPlan(for: provider)
        guard let next = plan.first(where: { !usedAttempts.contains("\($0.id)|\($0.inPlace)") }) else {
            finish(.failure(NSError(domain: "ZHYRS.Picker", code: 1002, userInfo: [
                NSLocalizedDescriptionKey: "该素材格式无法直接读取，建议换一张素材，或先在「照片」App 中分享/另存后再试"
            ])))
            return
        }
        NSLog("[AlbumPick] attemptPlan ready count=%d", plan.count)
        usedAttempts.insert("\(next.id)|\(next.inPlace)")
        attemptToken &+= 1
        let token = attemptToken
        lastProgressAt = Date()
        lastProgressValue = 0
        sentLongWaitNote = false
        NSLog("[AlbumPick] try type=%@ inPlace=%d token=%d", next.id, next.inPlace ? 1 : 0, token)

        let prog: Progress?
        if next.inPlace {
            prog = provider.loadInPlaceFileRepresentation(forTypeIdentifier: next.id) { [weak self] url, _, error in
                self?.processItemProviderResult(url: url, error: error, token: token)
            }
        } else {
            prog = provider.loadFileRepresentation(forTypeIdentifier: next.id) { [weak self] url, error in
                self?.processItemProviderResult(url: url, error: error, token: token)
            }
        }
        stateLock.lock()
        if finished { stateLock.unlock(); prog?.cancel(); return }
        currentProgress = prog
        stateLock.unlock()
    }

    /// 直接在 NSItemProvider 回调线程里同步把临时文件搬进沙盒（move 同卷 rename 仅微秒级），
    /// 必须在回调 return 之前完成，否则系统清理临时文件后搬运会报“文件不存在”。
    private func processItemProviderResult(url tempURL: URL?, error: Error?, token: Int) {
        stateLock.lock()
        let shouldSkip = finished || token != attemptToken
        stateLock.unlock()
        guard !shouldSkip else { return }

        var storedURL: URL? = nil
        var storeErr: Error? = nil
        if let tempURL, error == nil {
            do {
                storedURL = try MediaStorage.storeTransferredFile(
                    tempURL, folderName: self.kind.folderName, prefix: "picked",
                    defaultExt: self.kind == .video ? "mov" : "png",
                    preferredDisplayName: tempURL.lastPathComponent
                )
                NSLog("[AlbumPick] synced store ok -> %@", storedURL?.lastPathComponent ?? "")
            } catch {
                storeErr = error
                NSLog("[AlbumPick] synced store failed -> %@", error.localizedDescription)
            }
        }
        let rawTempName = tempURL?.lastPathComponent ?? ""
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.handleStoredResult(storedURL: storedURL, rawTempName: rawTempName, originalError: error, storeError: storeErr, token: token)
        }
    }

    private func handleStoredResult(storedURL: URL?, rawTempName: String, originalError: Error?, storeError: Error?, token: Int) {
        stateLock.lock()
        let skip = finished || token != attemptToken
        stateLock.unlock()
        if skip { return }
        lastProgressAt = Date()

        if let storedURL {
            let cleanName = Self.sanitizeDisplayName(rawTempName, fallback: storedURL.lastPathComponent)
            finish(.success(AlbumPickedFile(url: storedURL, originalName: cleanName)))
            return
        }
        let effectiveErr: Error? = originalError ?? storeError
        if let effectiveErr {
            let ns = effectiveErr as NSError
            let isCancel = (ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError) ||
                           (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled)
            if isCancel { finish(.failure(CancellationError())); return }
        }
        if planHasNext() { tryNextMethod(); return }
        if let storeError {
            finish(.failure(storeError))
        } else if let originalError {
            finish(.failure(Self.mapError(originalError)))
        } else {
            finish(.failure(ImageUpscaleError.loadFailed))
        }
    }

    private static func sanitizeDisplayName(_ raw: String, fallback: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // 过滤纯 UUID 或点开头隐藏名，避免界面出现无意义串
        if name.hasPrefix(".") || name.isEmpty {
            return fallback
        }
        let stem = (name as NSString).deletingPathExtension
        if stem.count >= 24, UUID(uuidString: stem) != nil {
            return fallback
        }
        name = name.replacingOccurrences(of: "/", with: "_")
        return name.isEmpty ? fallback : name
    }

    private func planHasNext() -> Bool {
        guard let provider else { return false }
        return attemptPlan(for: provider).contains { !usedAttempts.contains("\($0.id)|\($0.inPlace)") }
    }

    private func startTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        if finished { timer?.invalidate(); timer = nil; return }
        let frac = currentProgress?.fractionCompleted ?? 0
        if frac > lastProgressValue + 0.0005 {
            lastProgressValue = frac
            lastProgressAt = Date()
            if frac > 0.001 { onProgress(min(0.99, frac)) }
        }
        let sinceProgress = Date().timeIntervalSince(lastProgressAt)
        // iCloud 原文件首次握手/下载前 10~30 秒可能一直显示 0%，10 秒时明确提示仍在等待而不是假死
        if sinceProgress > 10 && !sentLongWaitNote {
            sentLongWaitNote = true
            onNote?("正在从相册/iCloud 获取原文件（大文件首次下载较慢，可点下方取消）…")
        }
        // 45 秒没有任何字节进展才判定当前方式停滞，切换下一种读取方式兜底
        if sinceProgress > 45 {
            currentProgress?.cancel()
            currentProgress = nil
            if planHasNext() { tryNextMethod() } else {
                finish(.failure(NSError(domain: "ZHYRS.Picker", code: 1003, userInfo: [
                    NSLocalizedDescriptionKey: "素材读取超时（可能是 iCloud 原文件未下载）。请先在「照片」App 打开该素材等它下载完成后再试"
                ])))
            }
        } else if Date().timeIntervalSince(startedAt) > 240 {
            finish(.failure(NSError(domain: "ZHYRS.Picker", code: 1004, userInfo: [
                NSLocalizedDescriptionKey: "素材读取耗时过长已自动停止，建议先在「照片」App 下载原文件到本机后再选择"
            ])))
        }
    }

    private func finish(_ result: Result<AlbumPickedFile, Error>) {
        guard !finished else { return }
        finished = true
        attemptToken &+= 1
        currentProgress?.cancel()
        currentProgress = nil
        timer?.invalidate()
        timer = nil
        let cb = completion
        // 先回调（界面立即收到新素材），再解除自持有
        cb(result)
        AlbumItemLoader.retainedLoaders[self.id] = nil
    }

    private static func mapError(_ error: Error) -> Error {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            return NSError(domain: "ZHYRS.Picker", code: 1001, userInfo: [
                NSLocalizedDescriptionKey: "从 iCloud 下载原文件失败（网络连接中断）。请先在「照片」App 里点开这张素材等下载到本机后再选择"
            ])
        }
        return error
    }
}

/// SwiftUI 原生 `.sheet` 承载的 PHPickerViewController。
struct AlbumPickerSheet: UIViewControllerRepresentable {
    let kind: AlbumMediaKind
    @Binding var isPresented: Bool
    let onStart: () -> Void
    let onProgress: (Double) -> Void
    var onNote: ((String) -> Void)? = nil
    let onResult: (Result<AlbumPickedFile, Error>) -> Void

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        var parent: AlbumPickerSheet
        init(parent: AlbumPickerSheet) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            // 先把回调值捕获到局部常量，绝不依赖稍后会被销毁/覆盖的 parent 或 self.loader
            let onStart = parent.onStart
            let onProgress = parent.onProgress
            let onNote = parent.onNote
            let onResult = parent.onResult
            let kind = parent.kind

            DispatchQueue.main.async { self.parent.isPresented = false }
            guard let result = results.first else {
                onResult(.failure(CancellationError()))
                return
            }
            NSLog("[AlbumPick] didFinishPicking selected")
            onStart()
            let l = AlbumItemLoader(kind: kind, onProgress: onProgress, onNote: onNote) { res in
                onResult(res)
            }
            l.start(with: result.itemProvider)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        let picker = PHPickerViewController(configuration: kind.config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {
        context.coordinator.parent = self
    }
}

/// 兼容入口（自测等命令行场景使用）
enum AlbumMediaPicker {
    private static var activeSession: (loader: AlbumItemLoader, picker: PHPickerViewController)?

    static func cancelActive() {
        DispatchQueue.main.async {
            activeSession?.loader.cancel()
            activeSession?.picker.dismiss(animated: true)
            activeSession = nil
        }
    }

    static func present(kind: AlbumMediaKind,
                        onStart: @escaping () -> Void,
                        onProgress: @escaping (Double) -> Void,
                        onCancel: @escaping () -> Void,
                        onResult: @escaping (Result<URL, Error>) -> Void) {
        DispatchQueue.main.async {
            activeSession?.loader.cancel()
            activeSession?.picker.dismiss(animated: false)
            activeSession = nil

            guard let root = topViewController() else { onCancel(); return }
            let picker = PHPickerViewController(configuration: kind.config)
            let delegateBox = LegacyDelegate(kind: kind, picker: picker, onStart: onStart, onProgress: onProgress, onCancel: onCancel, onResult: onResult)
            picker.delegate = delegateBox
            objc_setAssociatedObject(picker, &LegacyDelegate.key, delegateBox, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            root.present(picker, animated: true)
            picker.presentationController?.delegate = delegateBox
        }
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow && $0.rootViewController != nil })
        let fallback = scenes.flatMap { $0.windows }.first(where: { $0.rootViewController != nil && $0.windowLevel == .normal })
        var top = (keyWindow ?? fallback)?.rootViewController
        while let presented = top?.presentedViewController, !(presented is UIAlertController) {
            top = presented
        }
        return top
    }

    private final class LegacyDelegate: NSObject, PHPickerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
        static var key: UInt8 = 0
        let kind: AlbumMediaKind
        weak var picker: PHPickerViewController?
        let onStart: () -> Void
        let onProgress: (Double) -> Void
        let onCancel: () -> Void
        let onResult: (Result<URL, Error>) -> Void
        var loader: AlbumItemLoader?
        var closed = false

        init(kind: AlbumMediaKind, picker: PHPickerViewController, onStart: @escaping () -> Void, onProgress: @escaping (Double) -> Void,
             onCancel: @escaping () -> Void, onResult: @escaping (Result<URL, Error>) -> Void) {
            self.kind = kind; self.picker = picker; self.onStart = onStart; self.onProgress = onProgress
            self.onCancel = onCancel; self.onResult = onResult
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard !closed else { return }
            guard let r = results.first else { closed = true; onCancel(); return }
            closed = true
            onStart()
            let cb = onResult
            loader = AlbumItemLoader(kind: kind, onProgress: onProgress) { res in cb(res.map { $0.url }) }
            loader?.start(with: r.itemProvider)
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            guard !closed else { return }
            closed = true
            onCancel()
        }
    }
}

import Foundation
import UIKit
import BackgroundTasks

/// 线程安全的取消标记，供 CoreML 瓦片循环等同步计算检查停止状态
final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return flag
    }

    func cancel() {
        lock.lock(); flag = true; lock.unlock()
    }
}

/// 传递给推理引擎的进度上报器（线程安全，内部自动节流并回到主线程更新系统进度）
struct SessionProgress: Sendable {
    fileprivate let handler: @Sendable (Double, Int, Int, Double, Double, String?) -> Void

    func callAsFunction(percent: Double, frame: Int = 0, total: Int = 0, fps: Double = 0, eta: Double = 0, stage: String? = nil) {
        handler(percent, frame, total, fps, eta, stage)
    }
}

@MainActor
private protocol ActiveSessionHandle: AnyObject {
    func userCancel()
    func updateStatus(_ stage: String)
}

/// 统一管理超分 / 补帧 / 图片放大的后台执行与系统实时活动。
/// - iOS 26+：优先使用官方 BGContinuedProcessingTask（长任务可在后台持续运行数分钟以上，
///   系统灵动岛与点击回跳不会重启任务），不使用需要特殊 entitlement 的后台 GPU 资源声明。
/// - 提交失败或旧系统：自动回退到普通后台任务 + 自定义 ActivityKit 灵动岛。
@MainActor
final class TaskLifecycleCenter: ObservableObject {
    static let shared = TaskLifecycleCenter()

    @Published private(set) var activeKind: String? = nil
    private var activeSession: ActiveSessionHandle? = nil

    var isBusy: Bool { activeSession != nil }

    private init() {}

    func tabIndex(for kind: String?) -> Int {
        switch kind {
        case "interp": return 1
        case "image": return 2
        default: return 0
        }
    }

    @discardableResult
    func start<T>(
        kind: String,
        title: String,
        subtitle: String,
        modelTitle: String,
        resolutionLabel: String,
        finishedLabel: String,
        onCancel: @escaping () -> Void,
        completion: @escaping (Result<T, Error>) -> Void,
        operation: @escaping @Sendable (SessionProgress) async throws -> T
    ) -> Bool {
        guard activeSession == nil else {
            completion(.failure(TaskLifecycleError.concurrentTask))
            return false
        }
        clearSnapshot()
        UIApplication.shared.isIdleTimerDisabled = true

        let center = self
        let box = SessionBox<T>(
            kind: kind,
            title: title,
            initialSubtitle: subtitle,
            modelTitle: modelTitle,
            resolutionLabel: resolutionLabel,
            finishedLabel: finishedLabel,
            onCancel: onCancel,
            completion: { result in
                Task { @MainActor in
                    center.activeSession = nil
                    center.activeKind = nil
                    UIApplication.shared.isIdleTimerDisabled = false
                    completion(result)
                }
            }
        )
        activeSession = box
        activeKind = kind
        box.beginExecution(operation: operation)
        return true
    }

    func cancelCurrent() {
        activeSession?.userCancel()
    }

    func updateStatus(_ stage: String) {
        activeSession?.updateStatus(stage)
    }

    static func isUserCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let v = error as? VideoSRError, case .cancelled = v { return true }
        let msg = error.localizedDescription
        return msg.contains("已取消") || msg.contains("取消补帧") || msg.localizedCaseInsensitiveContains("cancelled")
    }

    // MARK: 中断快照（记录最近进度供界面恢复展示，绝不自动重跑）

    private var snapshotKeys: (String, String, String) {
        ("vsr_active_snapshot_kind", "vsr_active_snapshot_percent", "vsr_active_snapshot_stage")
    }

    func readSnapshot() -> (kind: String, percent: Double, stage: String)? {
        let k = snapshotKeys
        let d = UserDefaults.standard
        guard let kind = d.string(forKey: k.0) else { return nil }
        return (kind, d.double(forKey: k.1), d.string(forKey: k.2) ?? "")
    }

    fileprivate func saveSnapshot(kind: String, percent: Double, stage: String) {
        let k = snapshotKeys
        let d = UserDefaults.standard
        d.set(kind, forKey: k.0)
        d.set(percent, forKey: k.1)
        d.set(stage, forKey: k.2)
    }

    fileprivate func clearSnapshot() {
        let k = snapshotKeys
        let d = UserDefaults.standard
        d.removeObject(forKey: k.0)
        d.removeObject(forKey: k.1)
        d.removeObject(forKey: k.2)
    }
}

enum TaskLifecycleError: LocalizedError {
    case concurrentTask
    var errorDescription: String? {
        switch self {
        case .concurrentTask: return "已有其他任务正在进行，请先完成或停止当前任务后再开始。"
        }
    }
}

// MARK: - 单次任务会话实现

@MainActor
private final class SessionBox<T>: ActiveSessionHandle {
    private enum Mode { case pending, continued, fallback, finished }

    private let kind: String
    private let title: String
    private let initialSubtitle: String
    private let modelTitle: String
    private let resolutionLabel: String
    private let finishedLabel: String
    private let continuedIdentifier: String

    private var onCancelBlock: (() -> Void)?
    private var completionBlock: ((Result<T, Error>) -> Void)?
    private var operationBlock: (@Sendable (SessionProgress) async throws -> T)?

    /// 线程安全地结束系统后台任务与持续任务，保证 expirationHandler 返回前已同步释放系统断言
    private final class SystemTaskGuard: @unchecked Sendable {
        private let lock = NSLock()
        private var legacyId: UIBackgroundTaskIdentifier = .invalid
        private weak var continuedObj: AnyObject?
        private var continuedSettled = false

        func attach(continuedObj: AnyObject) {
            lock.lock()
            self.continuedObj = continuedObj
            lock.unlock()
        }

        func attach(legacyId: UIBackgroundTaskIdentifier) {
            lock.lock()
            self.legacyId = legacyId
            lock.unlock()
        }

        func updateContinuedProgress(units: Int64, title: String, subtitle: String) {
            lock.lock()
            let obj = continuedObj
            lock.unlock()
            if #available(iOS 26.0, *), let ct = obj as? BGContinuedProcessingTask {
                ct.progress.completedUnitCount = units
                ct.updateTitle(title, subtitle: subtitle)
            }
        }

        func settleContinued(success: Bool) {
            lock.lock()
            guard !continuedSettled, let obj = continuedObj else { lock.unlock(); return }
            continuedSettled = true
            lock.unlock()
            if #available(iOS 26.0, *), let ct = obj as? BGContinuedProcessingTask {
                ct.expirationHandler = nil
                ct.setTaskCompleted(success: success)
            }
        }

        func endLegacy() {
            lock.lock()
            guard legacyId != .invalid else { lock.unlock(); return }
            let id = legacyId
            legacyId = .invalid
            lock.unlock()
            if Thread.isMainThread {
                MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(id) }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(id) }
                }
            }
        }
    }

    private var mode: Mode = .pending
    private let taskGuard = SystemTaskGuard()
    private var continuedTaskObject: AnyObject?
    private var workTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?

    private var lastPercent: Double = 0
    private var lastFrame: Int = 0
    private var lastTotal: Int = 0
    private var lastStage: String
    private var lastPushDate: Date = .distantPast
    private var lastSnapshotDate: Date = .distantPast
    private var expiredBySystem = false
    private var usedCustomActivity = false

    init(kind: String, title: String, initialSubtitle: String, modelTitle: String, resolutionLabel: String,
         finishedLabel: String, onCancel: @escaping () -> Void,
         completion: @escaping (Result<T, Error>) -> Void) {
        self.kind = kind
        self.title = title
        self.initialSubtitle = initialSubtitle
        self.modelTitle = modelTitle
        self.resolutionLabel = resolutionLabel
        self.finishedLabel = finishedLabel
        self.lastStage = initialSubtitle
        self.continuedIdentifier = "com.videosr.ios.continued." + UUID().uuidString
        self.onCancelBlock = onCancel
        self.completionBlock = completion
    }

    func beginExecution(operation: @escaping @Sendable (SessionProgress) async throws -> T) {
        operationBlock = operation
        guard #available(iOS 26.0, *) else {
            startFallback()
            return
        }

        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: continuedIdentifier, using: .main) { [weak self] task in
            guard #available(iOS 26.0, *), let ct = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                self?.startContinued(ct)
            }
        }
        guard registered else {
            startFallback()
            return
        }

        let request = BGContinuedProcessingTaskRequest(
            identifier: continuedIdentifier,
            title: modelTitle,
            subtitle: initialSubtitle
        )
        request.strategy = .fail
        // 不声明 .gpu：避免要求 Background GPU Access entitlement，确保自签安装也可用
        request.requiredResources = []

        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            NSLog("[ZHYRS-Lifecycle] continued submit failed: \(error.localizedDescription)")
            handleSubmitFailure()
        }

        // 兜底看门狗：系统若未及时回调 launchHandler，不让任务卡在“准备中”
        watchdogTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            self?.watchdogTimedOut()
        }
    }

    private func handleSubmitFailure() {
        guard mode == .pending else { return }
        startFallback()
    }

    private func watchdogTimedOut() {
        guard mode == .pending else { return }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: continuedIdentifier)
        startFallback()
    }

    @available(iOS 26.0, *)
    private func startContinued(_ ct: BGContinuedProcessingTask) {
        watchdogTask?.cancel()
        watchdogTask = nil
        guard mode == .pending else {
            ct.setTaskCompleted(success: false)
            return
        }
        mode = .continued
        NSLog("[ZHYRS-Lifecycle] session started mode=continued kind=\(kind) pid=\(ProcessInfo.processInfo.processIdentifier)")
        continuedTaskObject = ct
        taskGuard.attach(continuedObj: ct)
        ct.progress.totalUnitCount = 1000
        ct.progress.completedUnitCount = 0
        let guardRef = taskGuard
        ct.expirationHandler = { [weak self, guardRef] in
            // 同步标记完成，避免 expirationHandler 返回后系统判定未结束而终止进程
            guardRef.settleContinued(success: false)
            Task { @MainActor in self?.systemExpired() }
        }
        launchWorkIfNeeded()
    }

    private func startFallback() {
        watchdogTask?.cancel()
        watchdogTask = nil
        guard mode == .pending else { return }
        mode = .fallback
        NSLog("[ZHYRS-Lifecycle] session started mode=fallback kind=\(kind) pid=\(ProcessInfo.processInfo.processIdentifier)")
        usedCustomActivity = true

        let guardRef = taskGuard
        let bgId = UIApplication.shared.beginBackgroundTask(withName: "ZHYRS.\(kind)") { [weak self, guardRef] in
            // 必须在 expirationHandler 返回前同步 endBackgroundTask，否则系统可能强杀进程
            guardRef.endLegacy()
            Task { @MainActor in self?.legacyTaskExpired() }
        }
        taskGuard.attach(legacyId: bgId)
        LiveActivityManager.shared.start(kind: kind, modelTitle: modelTitle, resolutionLabel: resolutionLabel)
        launchWorkIfNeeded()
    }

    private func launchWorkIfNeeded() {
        guard workTask == nil, let operation = operationBlock else { return }
        operationBlock = nil
        let reporter = SessionProgress { [weak self] p, f, t, fps, eta, st in
            Task { @MainActor in
                self?.reportProgress(percent: p, frame: f, total: t, fps: fps, eta: eta, stage: st)
            }
        }
        let box = self
        workTask = Task.detached(priority: .userInitiated) {
            do {
                let value = try await operation(reporter)
                await MainActor.run { box.complete(.success(value)) }
            } catch {
                await MainActor.run { box.complete(.failure(error)) }
            }
        }
    }

    private func systemExpired() {
        guard mode == .continued else { return }
        expiredBySystem = true
        persistSnapshotNow()
        onCancelBlock?()
        workTask?.cancel()
        complete(.failure(CancellationError()))
    }

    private func legacyTaskExpired() {
        guard mode == .fallback else { return }
        expiredBySystem = true
        persistSnapshotNow()
        onCancelBlock?()
        workTask?.cancel()
        complete(.failure(CancellationError()))
    }

    func userCancel() {
        guard mode != .finished else { return }
        onCancelBlock?()
        workTask?.cancel()
        complete(.failure(CancellationError()))
    }

    func updateStatus(_ stage: String) {
        guard mode != .finished, !stage.isEmpty else { return }
        lastStage = stage
        pushStatus(percent: lastPercent, fps: 0, force: true)
    }

    private func reportProgress(percent: Double, frame: Int, total: Int, fps: Double, eta: Double, stage: String?) {
        guard mode != .finished else { return }
        lastPercent = max(0, min(100, percent))
        lastFrame = frame
        lastTotal = total
        if let stage = stage, !stage.isEmpty { lastStage = stage }
        pushStatus(percent: lastPercent, fps: fps, force: false)

        let now = Date()
        if now.timeIntervalSince(lastSnapshotDate) >= 2.0 {
            lastSnapshotDate = now
            TaskLifecycleCenter.shared.saveSnapshot(kind: kind, percent: lastPercent, stage: lastStage)
        }
    }

    private func pushStatus(percent: Double, fps: Double, force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastPushDate) >= 0.8 else { return }
        lastPushDate = now

        if mode == .continued {
            let subtitle: String
            if percent >= 99.9 {
                subtitle = "即将完成…"
            } else if fps > 0.05 {
                subtitle = String(format: "%.0f%% · %@ · %.1f帧/秒", percent, lastStage, fps)
            } else {
                subtitle = "\(Int(percent.rounded()))% · \(lastStage)"
            }
            taskGuard.updateContinuedProgress(units: Int64((percent * 10).rounded()), title: modelTitle, subtitle: String(subtitle.prefix(60)))
        } else if mode == .fallback && usedCustomActivity {
            LiveActivityManager.shared.update(
                percent: percent, frame: lastFrame, total: lastTotal,
                fps: fps, eta: 0, stage: lastStage
            )
        }
    }

    private func persistSnapshotNow() {
        TaskLifecycleCenter.shared.saveSnapshot(kind: kind, percent: lastPercent, stage: lastStage)
    }

    private func complete(_ result: Result<T, Error>) {
        guard mode != .finished else { return }
        NSLog("[ZHYRS-Lifecycle] session finished percent=\(lastPercent) mode=\(mode) pid=\(ProcessInfo.processInfo.processIdentifier)")
        mode = .finished
        watchdogTask?.cancel()
        watchdogTask = nil

        let succeeded: Bool
        let statusText: String
        switch result {
        case .success:
            succeeded = true
            statusText = finishedLabel
            TaskLifecycleCenter.shared.clearSnapshot()
        case .failure(let err):
            succeeded = false
            let cancelled = TaskLifecycleCenter.isUserCancellation(err)
            statusText = expiredBySystem ? "已暂停" : (cancelled ? "已停止" : "已中断")
            if expiredBySystem || (!cancelled && !succeeded) {
                persistSnapshotNow()
            } else {
                TaskLifecycleCenter.shared.clearSnapshot()
            }
        }

        taskGuard.settleContinued(success: succeeded)
        continuedTaskObject = nil
        taskGuard.endLegacy()
        if usedCustomActivity {
            LiveActivityManager.shared.finish(percent: succeeded ? 100 : lastPercent, frame: lastFrame, total: lastTotal, statusText: statusText)
        }

        onCancelBlock = nil
        operationBlock = nil
        workTask = nil
        let cb = completionBlock
        completionBlock = nil
        cb?(result)
    }
}

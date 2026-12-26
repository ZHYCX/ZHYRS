import Foundation
import ActivityKit

/// 负责自定义灵动岛实时活动（用于 iOS 17–25 或 BGContinuedProcessingTask 回退场景）
@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()
    var onLog: ((String) -> Void)?

    private var activity: Activity<ZHYRSActivityAttributes>?
    private var lastPushDate: Date = .distantPast
    private var requestGeneration = UUID()
    private var latestState: ZHYRSActivityAttributes.ContentState?
    private var latestFinished = false

    private init() {}

    func start(kind: String = "sr", modelTitle: String, resolutionLabel: String) {
        let gen = UUID()
        requestGeneration = gen
        lastPushDate = .distantPast
        latestFinished = false
        let initial = ZHYRSActivityAttributes.ContentState(
            percent: 0, frame: 0, total: 0, fps: 0, eta: 0, statusText: "准备中…", finished: false
        )
        latestState = initial
        let oldActivity = activity
        activity = nil

        Task { [weak self] in
            if let oldActivity {
                await oldActivity.end(nil, dismissalPolicy: .immediate)
            }
            // 清理之前遗留但未结束的卡片（例如 App 被强杀后留下的卡片）
            for old in Activity<ZHYRSActivityAttributes>.activities {
                await old.end(nil, dismissalPolicy: .immediate)
            }
            guard let self, self.requestGeneration == gen else { return }
            guard ActivityAuthorizationInfo().areActivitiesEnabled else {
                self.onLog?("[灵动岛] 系统「实时活动」未开启，可在 iPhone 设置中开启后重试")
                return
            }
            let attrs = ZHYRSActivityAttributes(modelTitle: modelTitle, resolutionLabel: resolutionLabel)
            do {
                let act = try Activity.request(
                    attributes: attrs,
                    content: ActivityContent(state: self.latestState ?? initial, staleDate: Date().addingTimeInterval(180)),
                    pushType: nil
                )
                // Activity.request 可能耗时；若期间任务已完成或被新任务取代，绝不把过期的 0% 卡片留在灵动岛上
                guard self.requestGeneration == gen else {
                    await act.end(nil, dismissalPolicy: .immediate)
                    return
                }
                self.activity = act
                if let state = self.latestState {
                    let content = ActivityContent(state: state, staleDate: state.finished ? nil : Date().addingTimeInterval(180))
                    if state.finished {
                        self.activity = nil
                        await act.end(content, dismissalPolicy: .after(Date().addingTimeInterval(6)))
                    } else if state.percent > 0 {
                        await act.update(content)
                    }
                }
                self.onLog?("[灵动岛] 实时活动已启动（退出 App 后仍可查看进度）")
            } catch {
                self.onLog?("[灵动岛] 启动失败：\(error.localizedDescription)")
            }
        }
    }

    func update(percent: Double, frame: Int, total: Int, fps: Double, eta: Double, stage: String) {
        let now = Date()
        let st = ZHYRSActivityAttributes.ContentState(
            percent: percent, frame: frame, total: total, fps: fps,
            eta: Int(max(0, eta)), statusText: stage.isEmpty ? "AI 超分中" : stage, finished: false
        )
        latestState = st
        guard !latestFinished, activity != nil else { return }
        guard now.timeIntervalSince(lastPushDate) >= 1.6 else { return }
        lastPushDate = now
        push(st)
    }

    func finish(percent: Double, frame: Int, total: Int, statusText: String) {
        latestFinished = true
        let st = ZHYRSActivityAttributes.ContentState(
            percent: percent, frame: frame, total: total, fps: 0, eta: 0, statusText: statusText, finished: true
        )
        latestState = st
        guard let act = activity else {
            // 卡片可能仍在异步创建中：上面已记录 latestFinished/latestState，创建完成后会立即结束它
            return
        }
        activity = nil
        push(st, to: act)
    }

    private func push(_ state: ZHYRSActivityAttributes.ContentState, to target: Activity<ZHYRSActivityAttributes>? = nil) {
        guard let act = target ?? activity else { return }
        let content = ActivityContent(state: state, staleDate: state.finished ? nil : Date().addingTimeInterval(180))
        Task {
            if state.finished {
                await act.end(content, dismissalPolicy: .after(Date().addingTimeInterval(6)))
            } else {
                await act.update(content)
            }
        }
    }

    /// 冷启动时清理上一个进程遗留的“假进行中”灵动岛，避免用户点击旧进度卡片后回到已重置的界面
    func cleanupOrphanedActivities() {
        guard !TaskLifecycleCenter.shared.isBusy else { return }
        let stale = Activity<ZHYRSActivityAttributes>.activities
        guard !stale.isEmpty else { return }
        Task {
            for act in stale {
                await act.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}

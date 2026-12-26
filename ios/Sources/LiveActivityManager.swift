import Foundation
import ActivityKit

/// 负责在超分开始/进行/结束时维护灵动岛实时活动
@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()
    var onLog: ((String) -> Void)?

    private var activity: Activity<ZHYRSActivityAttributes>?
    private var lastPushDate: Date = .distantPast
    private var pendingTimer: Task<Void, Never>?

    private init() {}

    func start(modelTitle: String, resolutionLabel: String) {
        pendingTimer?.cancel()
        pendingTimer = nil
        lastPushDate = .distantPast
        Task {
            for old in Activity<ZHYRSActivityAttributes>.activities {
                await old.end(nil, dismissalPolicy: .immediate)
            }
            guard ActivityAuthorizationInfo().areActivitiesEnabled else {
                onLog?("[灵动岛] 系统「实时活动」未开启，可在 iPhone 设置 › 本机 或 面容ID与密码/实时活动中开启后重试")
                return
            }
            let attrs = ZHYRSActivityAttributes(modelTitle: modelTitle, resolutionLabel: resolutionLabel)
            let initial = ZHYRSActivityAttributes.ContentState(
                percent: 0, frame: 0, total: 0, fps: 0, eta: 0, statusText: "准备中…", finished: false
            )
            do {
                let act = try Activity.request(
                    attributes: attrs,
                    content: ActivityContent(state: initial, staleDate: Date().addingTimeInterval(120)),
                    pushType: nil
                )
                self.activity = act
                onLog?("[灵动岛] 实时活动已启动（退出 App 后灵动岛和锁屏仍可查看进度）")
            } catch {
                onLog?("[灵动岛] 启动失败：\(error.localizedDescription)")
            }
        }
    }

    func update(percent: Double, frame: Int, total: Int, fps: Double, eta: Double, stage: String) {
        guard activity != nil else { return }
        let now = Date()
        // 节流：实时活动推送频繁会被系统限流，间隔 1.6 秒更新一次
        guard now.timeIntervalSince(lastPushDate) >= 1.6 else { return }
        lastPushDate = now
        push(percent: percent, frame: frame, total: total, fps: fps, eta: Int(max(0, eta)), statusText: "AI 超分中", finished: false)
    }

    func finish(percent: Double, frame: Int, total: Int, statusText: String) {
        pendingTimer?.cancel()
        guard activity != nil else { return }
        push(percent: percent, frame: frame, total: total, fps: 0, eta: 0, statusText: statusText, finished: true)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            // 结束 6 秒后自动从灵动岛收起（由 dismissalPolicy 控制）
            if let act = self?.activity, act.activityState == .ended || act.activityState == .dismissed {
                self?.activity = nil
            }
        }
    }

    private func push(percent: Double, frame: Int, total: Int, fps: Double, eta: Int, statusText: String, finished: Bool) {
        guard let act = activity else { return }
        let state = ZHYRSActivityAttributes.ContentState(
            percent: percent, frame: frame, total: total, fps: fps, eta: eta, statusText: statusText, finished: finished
        )
        let content = ActivityContent(state: state, staleDate: finished ? nil : Date().addingTimeInterval(180))
        Task {
            if finished {
                await act.end(content, dismissalPolicy: .after(Date().addingTimeInterval(8)))
                self.activity = nil
            } else {
                await act.update(content)
            }
        }
    }
}

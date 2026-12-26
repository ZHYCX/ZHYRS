import SwiftUI
import WidgetKit
import ActivityKit

@main
struct ZHYRSActivityBundle: WidgetBundle {
    var body: some Widget {
        ZHYRSActivityWidget()
    }
}

struct ZHYRSActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ZHYRSActivityAttributes.self) { context in
            // 锁屏 / 通知横幅视图
            let st = context.state
            let routeKey = context.attributes.modelTitle.contains("补帧") ? "interp" : (context.attributes.modelTitle.contains("图片") ? "image" : "sr")
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: st.finished ? "checkmark.circle.fill" : "sparkles")
                        .font(.system(size: 14, weight: .bold))
                    Text("ZHYRS · \(st.statusText)")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Text("\(Int(st.percent.rounded()))%")
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .monospacedDigit()
                }
                ProgressView(value: st.percent, total: 100)
                    .tint(.white)
                    .background(Color.white.opacity(0.18))
                HStack {
                    Text(context.attributes.modelTitle)
                        .font(.caption2)
                        .lineLimit(1)
                    Spacer()
                    Text(st.finished
                         ? "\(context.attributes.resolutionLabel) 输出已就绪"
                         : (st.total > 0 ? "第 \(st.frame)/\(st.total) 帧 · \(String(format: "%.1f", st.fps)) 帧/秒 · 剩余约 \(st.eta) 秒" : "正在加载模型…"))
                        .font(.caption2)
                }
                .foregroundColor(.secondary)
            }
            .padding(14)
            .activityBackgroundTint(Color.black)
            .activitySystemActionForegroundColor(Color.white)
            .widgetURL(URL(string: "zhyrs://task/\(routeKey)"))
        } dynamicIsland: { context in
            let st = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: st.finished ? "checkmark.circle.fill" : "sparkles")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.white)
                        Text("ZHYRS")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.white)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(Int(st.percent.rounded()))%")
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(.white)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: st.percent, total: 100)
                            .tint(.white)
                            .background(Color.white.opacity(0.2))
                        HStack {
                            Text(st.statusText).font(.caption2.weight(.medium)).foregroundColor(.white)
                            Spacer()
                            if !st.finished {
                                Text(st.total > 0
                                     ? "\(st.frame)/\(st.total) 帧 · 剩余 \(st.eta) 秒"
                                     : context.attributes.resolutionLabel)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                            } else {
                                Text("点击返回 App 查看成品")
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                        }
                    }
                }
            } compactLeading: {
                Image(systemName: st.finished ? "checkmark.circle.fill" : "sparkles")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white)
            } compactTrailing: {
                Text("\(Int(st.percent.rounded()))%")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(.white)
            } minimal: {
                ZStack {
                    Circle().stroke(Color.white.opacity(0.28), lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: CGFloat(min(1, max(0, st.percent / 100))))
                        .stroke(Color.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Image(systemName: "sparkles").font(.system(size: 7))
                }
            }
        }
    }
}

import Foundation
import ActivityKit

/// 灵动岛 / 实时活动共享数据结构（主 App 与小组件扩展各自编译进此文件）
struct ZHYRSActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var percent: Double
        var frame: Int
        var total: Int
        var fps: Double
        var eta: Int
        var statusText: String
        var finished: Bool
    }
    var modelTitle: String
    var resolutionLabel: String
}

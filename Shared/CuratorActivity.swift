import ActivityKit
import Foundation

/// 只让 Widget 看到处理阶段和百分比，避免在锁屏上暴露任务名、相簿名和照片标识。
struct CuratorActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let phase: String
        let percent: Int?
        let stalled: Bool
    }
}

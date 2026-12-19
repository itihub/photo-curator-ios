import Foundation

/// 有限授权的可见集合会随系统设置变化，不能用历史令牌推断所有新增可见的照片。
struct PhotoHistoryPlan {
    let recordSnapshot: Bool
    let readPrevious: Bool

    init(scope: Scope, incremental: Bool, enabled: Bool, fullAccess: Bool) {
        recordSnapshot = scope == .all && enabled && fullAccess
        readPrevious = recordSnapshot && incremental
    }
}

/// 按时间顺序合并 PhotoKit 的变更记录。空集合表示无增量，超过上限则改用全量元数据分页。
struct PhotoDelta {
    private(set) var ids = Set<String>()
    private let limit: Int

    init(limit: Int = 10_000) { self.limit = limit }

    mutating func apply(inserted: Set<String>, updated: Set<String>, deleted: Set<String>) -> Bool {
        ids.formUnion(inserted)
        ids.formUnion(updated)
        ids.subtract(deleted)
        return ids.count <= limit
    }
}

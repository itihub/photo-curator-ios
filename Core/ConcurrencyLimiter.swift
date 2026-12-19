import Foundation

/// 同一个执行可同时准备多个上传组。读取和上传分别持有自己的上限。
actor ConcurrencyLimiter {
    private var available: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(count: Int) { available = max(1, count) }

    func withSlot<T>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if available == 0 {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            available -= 1
        }
        defer {
            if waiters.isEmpty { available += 1 }
            else { waiters.removeFirst().resume() }
        }
        try Task.checkCancellation()
        return try await operation()
    }
}

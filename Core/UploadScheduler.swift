import Foundation

struct FailureItem: Codable, Identifiable {
    let localId: String
    let reason: String
    var id: String { localId }
}

private struct FailureBody: Encodable { let items: [FailureItem] }
private struct FailureReceipt: Decodable { let sessionId: String; let failedCount: Int }

private struct TransferResult {
    var count: Int
    var failed = 0
    var bytes = 0

    mutating func merge(_ other: Self) {
        count += other.count
        failed += other.failed
        bytes += other.bytes
    }
}

/// 滑动窗口控制同时导出和上传的分组数。各组持有自己的临时目录，出错时等子任务退出再清理。
struct UploadScheduler {
    let api: Client
    let photos: PhotoSource
    let settings: PerformanceSettings
    let report: @MainActor (ProgressUpdate) -> Void

    func prepare(_ batch: Batch, runId: String, title: String?) async throws -> Manifest {
        let session = batch.sessionId
        try await api.waitForTransfers(sessionId: session)
        let path = "sessions/\(session)/manifest"
        let before: Manifest = try await api.get(path)
        let known = try before.checkedIds(for: runId, count: batch.totalCount)
        guard !before.missing.isEmpty else { return before }
        guard batch.status == "UPLOADING" else { throw Problem("已提交的批次缺少素材。") }

        let missing = before.missing
        let size = settings.groupSize
        // 除在途请求外，允许预先准备有限组，网络忙时生产者会在上传槽位前等待。
        let uploads = ConcurrencyLimiter(count: settings.uploadConcurrency)
        let limit = settings.uploadConcurrency == 1 && settings.readConcurrency == 1
            ? 1 : max(1, min(8, settings.preload / size))
        var offset = 0
        var total = TransferResult(count: batch.totalCount - missing.count, failed: before.failedIds.count)
        let began = Date()
        if let title {
            await report(ProgressUpdate(title: title, detail: "导出并上传", done: total.count,
                                        total: batch.totalCount, stage: "上传"))
        }
        try await withThrowingTaskGroup(of: TransferResult.self) { group in
            var pending = 0
            while offset < missing.count || pending > 0 {
                try Task.checkCancellation()
                while offset < missing.count && pending < limit {
                    let ids = missing.page(at: offset, size: size)
                    let window = missing.page(at: offset, size: settings.preload)
                    await photos.preheat(window, mode: settings.mode)
                    group.addTask { try await send(ids, session: session, uploads: uploads) }
                    pending += 1
                    offset += ids.count
                }
                guard let next = try await group.next() else { break }
                pending -= 1
                total.merge(next)
                if let title {
                    let speed = Double(total.bytes) / max(0.01, Date().timeIntervalSince(began))
                    await report(ProgressUpdate(title: title, detail: "已上传 \(total.count - total.failed) · 异常 \(total.failed)",
                                                done: total.count, total: batch.totalCount, speed: speed, stage: "上传"))
                }
            }
        }
        await photos.preheat([], mode: settings.mode)
        // 并发回执可能乱序。提交前以服务端最终差集为准，不能用某个请求的累计数断定已完成。
        let final: Manifest = try await api.get(path)
        guard try final.checkedIds(for: runId, count: batch.totalCount) == known, final.missing.isEmpty else {
            throw Problem("本批仍有缺失照片，请继续上传。")
        }
        return final
    }

    private func send(_ ids: [String], session: String, uploads: ConcurrencyLimiter) async throws -> TransferResult {
        try Task.checkCancellation()
        do {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appendingPathComponent("curator-" + UUID().uuidString)
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: dir) }
            let items = try await photos.prepare(ids, mode: settings.mode, folder: dir)
            guard items.map({ $0.metadata.localId }) == ids else { throw Problem("导出顺序与清单不一致。") }
            let bytes = items.reduce(0) { $0 + $1.byteCount }
            _ = try await uploads.withSlot {
                try await api.upload(items, sessionId: session, folder: dir)
            }
            return TransferResult(count: ids.count, bytes: bytes)
        } catch let issue as PhotoInputError where settings.isolateFailures && ids.contains(issue.localId) {
            var result = try await isolate(issue.localId, reason: issue.reason, session: session)
            let good = ids.filter { $0 != issue.localId }
            if !good.isEmpty { result.merge(try await send(good, session: session, uploads: uploads)) }
            return result
        } catch let issue as HTTPFailure where settings.isolateFailures && issue.isPhotoError {
            // 服务端原子校验一组文件，按半拆分定位坏图。网络故障和权限错误不可当成坏图。
            if ids.count == 1 { return try await isolate(ids[0], reason: issue.detail, session: session) }
            let middle = ids.count / 2
            var result = try await send(Array(ids[..<middle]), session: session, uploads: uploads)
            result.merge(try await send(Array(ids[middle...]), session: session, uploads: uploads))
            return result
        }
    }

    private func isolate(_ id: String, reason: String, session: String) async throws -> TransferResult {
        try Task.checkCancellation()
        let item = FailureItem(localId: id, reason: String(reason.prefix(400)))
        let reply: FailureReceipt = try await api.post("sessions/\(session)/failures", FailureBody(items: [item]))
        guard reply.sessionId == session, reply.failedCount > 0 else { throw Problem("异常登记失败。") }
        return TransferResult(count: 1, failed: 1)
    }
}

import Foundation

struct FailureItem: Codable, Identifiable {
    let localId: String
    let reason: String
    var retained: Bool? = nil
    var failureStage: String? = nil
    var id: String { localId }
}

private struct FailureBody: Encodable { let items: [FailureItem] }
private struct FailureReceipt: Decodable { let runId: String; let failedCount: Int }

struct PendingPage: Decodable {
    let runId: String
    let total, uploaded, failed, retryAfter: Int
    let pause: String?
    let missing: [String]
    let uploadStatus: UploadStatus
    let analysisStatus: AnalysisStatus
    let syncStatus: SyncStatus
    let analyzed, synced: Int

    // 由服务端决定何时结束。计数仅作一致性校验，容量暂停也可能返回空列表。
    func finished(for run: Run, limit: Int) throws -> Bool {
        guard runId == run.id, total == run.uploadTotal, failed >= 0, failed <= total,
              uploaded >= 0, uploaded <= total - failed, analyzed >= 0, analyzed <= uploaded,
              synced >= 0, synced <= analyzed, missing.count <= min(limit, total - failed - uploaded),
              Set(missing).count == missing.count else { throw Problem("上传清单异常。") }
        switch uploadStatus {
        case .pending: throw Problem("清单尚未封存，请刷新任务。")
        case .completed:
            guard uploaded + failed == total, missing.isEmpty, pause == nil else {
                throw Problem("服务端完成状态与照片统计不一致。")
            }
            return true
        case .uploading:
            guard uploaded + failed < total, pause != nil || !missing.isEmpty else {
                throw Problem("服务端未返回待上传照片。")
            }
            return false
        }
    }
}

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

    let limits: (upload: Int, pending: Int)

    /// 页内分组并行，页间重新向服务端核对缺失集合。页大小和分析批次大小互相独立。
    func transfer(run: Run, title: String) async throws {
        try await api.waitForTransfers(runId: run.id)
        let began = Date()
        var transferred = 0
        while true {
            try Task.checkCancellation()
            let page: PendingPage = try await api.get("runs/\(run.id)/pending")
            if try page.finished(for: run, limit: limits.pending) { return }
            let done = page.uploaded + page.failed
            if let pause = page.pause {
                await report(ProgressUpdate(title: title, detail: pause + "，稍后自动继续",
                                            done: done, total: page.total, stage: "上传"))
                try await Task.sleep(for: .seconds(max(1, min(60, page.retryAfter))))
                continue
            }
            do {
                transferred = try await sendPage(page, title: title, began: began, bytes: transferred)
            } catch let issue as HTTPFailure where issue.status == 429 {
                await report(ProgressUpdate(title: title, detail: issue.detail, done: done, total: page.total, stage: "上传"))
                try await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func sendPage(_ page: PendingPage, title: String, began: Date, bytes: Int) async throws -> Int {
        let missing = page.missing
        let runId = page.runId
        let size = min(settings.groupSize, limits.upload)
        // 除在途请求外，允许预先准备有限组，网络忙时生产者会在上传槽位前等待。
        let uploads = ConcurrencyLimiter(count: settings.uploadConcurrency)
        let limit = settings.uploadConcurrency == 1 && settings.readConcurrency == 1
            ? 1 : max(1, min(8, settings.preload / size))
        var offset = 0
        var total = TransferResult(count: page.uploaded + page.failed, failed: page.failed, bytes: bytes)
        await report(ProgressUpdate(title: title, detail: "导出并上传", done: total.count,
                                    total: page.total, stage: "上传"))
        try await withThrowingTaskGroup(of: TransferResult.self) { group in
            var pending = 0
            while offset < missing.count || pending > 0 {
                try Task.checkCancellation()
                while offset < missing.count && pending < limit {
                    let ids = missing.page(at: offset, size: size)
                    let window = missing.page(at: offset, size: settings.preload)
                    await photos.preheat(window, mode: settings.mode)
                    group.addTask { try await send(ids, runId: runId, uploads: uploads) }
                    pending += 1
                    offset += ids.count
                }
                guard let next = try await group.next() else { break }
                pending -= 1
                total.merge(next)
                let speed = Double(total.bytes) / max(0.01, Date().timeIntervalSince(began))
                await report(ProgressUpdate(title: title, detail: "已上传 \(total.count - total.failed) · 异常 \(total.failed)",
                                            done: total.count, total: page.total, speed: speed, stage: "上传"))
            }
        }
        await photos.preheat([], mode: settings.mode)
        return total.bytes
    }

    private func send(_ ids: [String], runId: String, uploads: ConcurrencyLimiter) async throws -> TransferResult {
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
                try await api.upload(items, runId: runId, folder: dir)
            }
            return TransferResult(count: ids.count, bytes: bytes)
        } catch let issue as PhotoInputError where settings.isolateFailures && ids.contains(issue.localId) {
            var result = try await isolate(issue.localId, reason: issue.reason, runId: runId)
            let good = ids.filter { $0 != issue.localId }
            if !good.isEmpty { result.merge(try await send(good, runId: runId, uploads: uploads)) }
            return result
        } catch let issue as HTTPFailure where settings.isolateFailures && issue.isPhotoError {
            // 服务端原子校验一组文件，按半拆分定位坏图。网络故障和权限错误不可当成坏图。
            if ids.count == 1 { return try await isolate(ids[0], reason: issue.detail, runId: runId) }
            let middle = ids.count / 2
            var result = try await send(Array(ids[..<middle]), runId: runId, uploads: uploads)
            result.merge(try await send(Array(ids[middle...]), runId: runId, uploads: uploads))
            return result
        }
    }

    private func isolate(_ id: String, reason: String, runId: String) async throws -> TransferResult {
        try Task.checkCancellation()
        let item = FailureItem(localId: id, reason: String(reason.prefix(400)))
        let reply: FailureReceipt = try await api.post("runs/\(runId)/failures", FailureBody(items: [item]))
        guard reply.runId == runId, reply.failedCount > 0 else { throw Problem("异常登记失败。") }
        return TransferResult(count: 1, failed: 1)
    }
}

import Foundation

struct ScanPlan {
    let spec: TaskSpec
    let existing: ScanTask?
    let kind: RunKind
    let selected: [String]
    var retry: RetrySelection?
    var generation = tokenString()
}

struct RetrySelection: Codable {
    let runId: String
    let localIds: [String]?
    let quick: Bool
    var reuseFailedMedia: Bool? = nil
}

func tokenString() -> String { UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "") }

struct ProgressUpdate {
    let title: String
    let detail: String
    let done, total: Int
    var speed: Double = 0
    var stalled = false
    var stage: String = "清单"
}

/// 服务端维护批次断点。本机按需读取图库，原件只暂存到相应上传请求结束。
protocol PhotoSource {
    func authorize() async throws
    func select(_ scope: Scope, ids: [String], incremental: Bool) async throws -> Int
    func metadata(at offset: Int, count: Int) async throws -> [Metadata]
    func releaseSelection() async
    func preheat(_ ids: [String], mode: Mode) async
    func prepare(_ ids: [String], mode: Mode, folder: URL) async throws -> [Material]
    func resolve(_ binding: AlbumBinding) async throws -> String
    func add(_ ids: [String], to album: String) async throws
}

private struct TaskReceipt: Decodable { let taskId: String }
private struct RunReceipt: Decodable { let runId: String }
private struct PageReceipt: Decodable { let received: Int; let sealed: Bool }
private struct AlbumReceipt: Decodable { let albumId: String }
private struct Start: Encodable { let kind: RunKind; let generation, snapshotId: String; let expected: Int }
private struct RetryBody: Encodable { let generation: String; let localIds: [String]?; let quick, reuseFailedMedia: Bool }
private struct Restart: Encodable {
    let previous, generation, snapshotId: String
    let previousReceived, expected: Int
}
private struct Page: Encodable { let generation, snapshotId: String; let offset: Int; let items: [Metadata] }
private struct Bind: Encodable { let category, albumId: String; let previous: String? }

struct Workflow {
    let api: Client
    let photos: PhotoSource
    let settings: PerformanceSettings
    let report: @MainActor (ProgressUpdate) -> Void

    func execute(_ plan: ScanPlan) async throws -> Run {
        let limits = try await api.checkVersion()
        try await photos.authorize()
        let (taskId, runId) = try await prepareRun(plan)
        let run: Run = try await api.get("runs/\(runId)")
        guard run.id == runId, run.taskId == taskId, run.analysisMode == settings.mode,
              !run.needsSelection else { throw Problem("执行记录已变更或未开启自动上传，请刷新任务。") }
        if run.uploadFinished { return run }
        let uploader = UploadScheduler(api: api, photos: photos, settings: settings, report: report, limits: limits)
        try await uploader.transfer(run: run, title: plan.spec.name)
        let result: Run = try await api.get("runs/\(runId)")
        guard result.uploadFinished, result.taskId == taskId, result.id == runId,
              result.generation == run.generation, result.analysisMode == run.analysisMode else {
            throw Problem("上传尚未完成，请从原任务继续。")
        }
        // 不等待语义复核和相簿写入，释放上传队列给下一个任务。
        return result
    }

    private func prepareRun(_ plan: ScanPlan) async throws -> (String, String) {
        if let retry = plan.retry, let task = plan.existing {
            let body = RetryBody(generation: plan.generation, localIds: retry.localIds,
                                 quick: retry.quick, reuseFailedMedia: retry.reuseFailedMedia == true)
            let started: RunReceipt = try await api.post("runs/\(retry.runId)/retry", body)
            return (task.id, started.runId)
        }
        let active = plan.existing?.active
        if let run = active, !run.needsSelection {
            // 封存后不重新选图，即使手机已经重启，也只按服务端的缺失 ID 导出。
            return (run.taskId, run.runId)
        }
        await report(ProgressUpdate(title: "准备清单", detail: "正在读取照片", done: 0, total: 0))
        let incremental = plan.kind == .incremental && plan.spec.scope == .all
        let count = try await photos.select(plan.spec.scope, ids: plan.selected, incremental: incremental && settings.incrementalHistory)
        guard count > 0 || incremental else { throw Problem("没有可供扫描的照片。") }
        let taskId: String
        if let task = plan.existing {
            taskId = task.id
        } else {
            let receipt: TaskReceipt = try await api.post("tasks", plan.spec)
            taskId = receipt.taskId
        }

        do {
            let snapshot = try await ManifestSnapshot.capture(count: count, photos: photos, report: report)
            let id = try await submit(snapshot, plan: plan, taskId: taskId, draft: active)
            await photos.releaseSelection()
            return (taskId, id)
        } catch {
            await photos.releaseSelection()
            throw error
        }
    }

    private func submit(_ snapshot: ManifestSnapshot, plan: ScanPlan, taskId: String,
                        draft: Run?) async throws -> String {
        let count = snapshot.count
        let version: String
        let runId: String
        var offset = 0
        if let draft {
            guard draft.taskId == taskId, draft.kind == plan.kind, draft.analysisMode == settings.mode else {
                throw Problem("草稿与本次扫描不匹配。")
            }
            runId = draft.id
            if let received = try snapshot.resumeOffset(for: draft) {
                version = draft.generation
                offset = received
                await report(ProgressUpdate(title: "继续提交清单", detail: "已核对服务端断点",
                                            done: offset, total: count))
            } else {
                // 仅在快照变化时替换草稿，并要求旧版本和接收位置都没被其他请求更改。
                version = tokenString()
                let restart = Restart(previous: draft.generation, generation: version, snapshotId: snapshot.id,
                                      previousReceived: draft.received, expected: count)
                let reply: RunReceipt = try await api.post("runs/\(runId)/restart-manifest", restart)
                guard reply.runId == runId else { throw Problem("草稿已失效。") }
                await report(ProgressUpdate(title: "图库快照有变化", detail: "正在重建未封存清单",
                                            done: 0, total: count))
            }
        } else {
            version = plan.generation
            let start = Start(kind: plan.kind, generation: version, snapshotId: snapshot.id, expected: count)
            let receipt: RunReceipt = try await api.post("tasks/\(taskId)/runs", start)
            runId = receipt.runId
        }

        while offset < count {
            try Task.checkCancellation()
            let length = min(ManifestSnapshot.pageSize, count - offset)
            let items = try await photos.metadata(at: offset, count: length)
            guard items.count == length else { throw Problem("照片清单不完整。") }
            let page = Page(generation: version, snapshotId: snapshot.id, offset: offset, items: items)
            let reply: PageReceipt = try await api.post("runs/\(runId)/manifest", page)
            guard reply.received == offset + length, reply.sealed == (reply.received == count) else {
                throw Problem("清单接收位置或自动封存状态异常，请刷新任务。")
            }
            offset = reply.received
            await report(ProgressUpdate(title: "建立照片清单", detail: reply.sealed ? "清单已收齐" : "正在提交元数据",
                                        done: offset, total: count))
        }
        // 服务端随末页自动分批。空增量在创建或重建执行时已完成，无须发送空页。
        return runId
    }
}

/// 同步有独立的生命周期，按执行只消费最早待确认的结果。
struct AlbumSync {
    let api: Client
    let photos: PhotoSource

    func apply(_ run: Run) async throws {
        guard run.syncStatus != .completed, let batch = run.currentBatch, batch.status == "READY" else { return }
        let path = "batches/\(batch.batchId)"
        let result: Results = try await api.get("\(path)/results")
        try result.validate(batch: batch.batchId, run: run.id, mode: run.analysisMode,
                            count: batch.totalCount, failed: batch.failedCount)
        if !result.albums.isEmpty { try await photos.authorize() }
        try await synchronize(result, task: run.taskId)
    }

    private func synchronize(_ result: Results, task: String) async throws {
        let path = "tasks/\(task)/albums"
        if !result.albums.isEmpty {
            let bindings: [String: AlbumBinding] = try await api.get(path)
            for group in result.albums {
                try Task.checkCancellation()
                guard let binding = bindings[group.albumName] else { throw Problem("相簿绑定缺失。") }
                let id = try await photos.resolve(binding)
                if id != binding.albumId {
                    let body = Bind(category: group.albumName, albumId: id, previous: binding.albumId)
                    let receipt: AlbumReceipt = try await api.post(path, body)
                    guard receipt.albumId == id else { throw Problem("相簿绑定异常。") }
                }
                try await photos.add(group.localIds, to: id)
            }
        }
        // 没有待归类照片时也要 ACK，以便推进同步位置。
        try Task.checkCancellation()
        try await api.acknowledge(result.batchId, action: "ack")
    }
}

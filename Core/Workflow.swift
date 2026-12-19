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
private struct PageReceipt: Decodable { let received: Int }
private struct AlbumReceipt: Decodable { let albumId: String }
private struct Start: Encodable { let kind: RunKind; let generation: String; let expected, prefetchBatches: Int }
private struct RetryBody: Encodable { let generation: String; let localIds: [String]?; let quick: Bool; let prefetchBatches: Int }
private struct Restart: Encodable { let previous, generation: String; let expected: Int }
private struct Page: Encodable { let generation: String; let offset: Int; let items: [Metadata] }
private struct Bind: Encodable { let category, albumId: String; let previous: String? }

struct Workflow {
    let api: Client
    let photos: PhotoSource
    let settings: PerformanceSettings
    let report: @MainActor (ProgressUpdate) -> Void

    func execute(_ plan: ScanPlan) async throws -> Run {
        try await photos.authorize()
        let (taskId, runId) = try await prepareRun(plan)
        let run: Run = try await api.get("runs/\(runId)")
        guard run.runId == runId, run.taskId == taskId, run.analysisMode == settings.mode,
              let batches = run.sessions, batches.count == run.batchCount, run.state != "MANIFEST" else {
            throw Problem("执行记录已变更，请刷新任务。")
        }
        try await runBatches(batches, run: run)
        let result: Run = try await api.get("runs/\(runId)")
        guard result.status == "COMPLETED", result.taskId == taskId, result.runId == runId else {
            throw Problem("仍有未确认的批次，请从原任务继续。")
        }
        return result
    }

    private enum BatchEvent {
        case prepared(Int, Result<Manifest, Error>)
        case acknowledged
    }

    /// 两条独立的工作线。每次仅一个批次占用上传队列，分析与相簿同步始终只处理最早未确认批次。
    /// 收到 ACK 就滑动窗口，第二批就绪时不必等待第三批预上传结束。
    private func runBatches(_ batches: [Batch], run: Run) async throws {
        guard (0...2).contains(run.prefetchBatches),
              let first = batches.firstIndex(where: { $0.status != "SYNCED" }) else {
            if batches.allSatisfy({ $0.status == "SYNCED" }) { return }
            throw Problem("批次预上传设置无效。")
        }
        let uploader = UploadScheduler(api: api, photos: photos, settings: settings, report: report)
        var head = first
        var next = first
        var ready: [Int: Result<Manifest, Error>] = [:]
        var uploading = false
        var processing = false

        try await withThrowingTaskGroup(of: BatchEvent.self) { group in
            while head < batches.count {
                try Task.checkCancellation()
                let batch = batches[head]
                let title = "第 \(head + 1) / \(batches.count) 批"
                if !processing, let prepared = ready.removeValue(forKey: head) {
                    let manifest = try prepared.get()
                    if ["UPLOADING", "FAILED"].contains(batch.status) {
                        try await api.acknowledge(batch.sessionId, action: "commit")
                    }
                    processing = true
                    await report(ProgressUpdate(title: title, detail: "等待电脑分析", done: 0, total: 100, stage: "分析"))
                    group.addTask {
                        try await process(batch, run: run, title: title, manifest: manifest)
                        return .acknowledged
                    }
                }
                if !uploading, next < batches.count, next <= head + run.prefetchBatches {
                    let index = next
                    let visibleTitle = index == head ? title : nil
                    uploading = true
                    next += 1
                    group.addTask {
                        do {
                            let manifest = try await uploader.prepare(batches[index], runId: run.id, title: visibleTitle)
                            return .prepared(index, .success(manifest))
                        } catch {
                            try Task.checkCancellation()
                            return .prepared(index, .failure(error))
                        }
                    }
                }
                guard let event = try await group.next() else { throw Problem("批次队列提前结束。") }
                switch event {
                case .prepared(let index, let result):
                    uploading = false
                    ready[index] = result
                    // 后续批次出错时停止预取，先让已经就绪的前序批次完成同步。
                    // 轮到该批次时再抛出错误，避免每次恢复都取消前一批的相簿写入。
                    if case .failure = result { next = batches.count }
                case .acknowledged:
                    processing = false
                    head += 1
                    if uploading && ready[head] == nil {
                        await report(ProgressUpdate(title: "第 \(head + 1) / \(batches.count) 批",
                                                    detail: "等待预上传完成", done: 0, total: 0, stage: "上传"))
                    }
                }
            }
        }
    }

    private func prepareRun(_ plan: ScanPlan) async throws -> (String, String) {
        if let retry = plan.retry, let task = plan.existing {
            let body = RetryBody(generation: plan.generation, localIds: retry.localIds,
                                 quick: retry.quick, prefetchBatches: settings.prefetchBatches)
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

        let version = plan.generation
        let run: RunReceipt
        if let draft = active {
            guard draft.taskId == taskId else { throw Problem("草稿不属于此任务。") }
            let restart = Restart(previous: draft.generation, generation: version, expected: count)
            run = try await api.post("runs/\(draft.id)/restart-manifest", restart)
            guard run.runId == draft.id else { throw Problem("草稿已失效。") }
        } else {
            let start = Start(kind: plan.kind, generation: version, expected: count, prefetchBatches: settings.prefetchBatches)
            run = try await api.post("tasks/\(taskId)/runs", start)
        }

        let pageSize = 1000
        for offset in stride(from: 0, to: count, by: pageSize) {
            let length = min(pageSize, count - offset)
            let items = try await photos.metadata(at: offset, count: length)
            let page = Page(generation: version, offset: offset, items: items)
            let reply: PageReceipt = try await api.post("runs/\(run.runId)/manifest", page)
            guard reply.received == offset + length else { throw Problem("清单位置异常。") }
            await report(ProgressUpdate(title: "建立照片清单", detail: "正在提交元数据",
                                        done: reply.received, total: count))
        }
        await photos.releaseSelection()
        let sealed: RunReceipt = try await api.post("runs/\(run.runId)/seal", ["generation": version])
        guard sealed.runId == run.runId else { throw Problem("封存回执异常。") }
        return (taskId, run.runId)
    }

    private func process(_ batch: Batch, run: Run, title: String, manifest: Manifest) async throws {
        let id = batch.sessionId
        let mode = run.analysisMode
        let total = batch.totalCount
        let path = "sessions/\(id)"
        let known = try manifest.checkedIds(for: run.id, count: total)
        var clock = PollingClock()
        // 暂停会取消本机的等待，不撤销已经提交给电脑的分析。
        while true {
            let status: BatchStatus = try await api.get("\(path)/status")
            switch try status.next(mode: mode, total: total) {
            case .skip: return
            case .poll:
                let poll = clock.tick(status, settings: settings)
                await report(ProgressUpdate(title: title, detail: status.stageLabel, done: status.progress,
                                            total: 100, stalled: poll.stalled, stage: "分析"))
                try await Task.sleep(for: .seconds(poll.seconds))
            case .sync:
                let result: Results = try await api.get("\(path)/results")
                guard Set(result.failedIds) == Set(manifest.failedIds) else {
                    throw Problem("异常照片与批次清单不一致，请重新核对。")
                }
                try result.validate(session: id, mode: mode, ids: known)
                try await synchronize(result, task: run.taskId, title: title)
                return
            }
        }
    }

    private func synchronize(_ result: Results, task: String, title: String) async throws {
        let path = "tasks/\(task)/albums"
        if !result.albums.isEmpty {
            let bindings: [String: AlbumBinding] = try await api.get(path)
            for (index, group) in result.albums.enumerated() {
                try Task.checkCancellation()
                guard let binding = bindings[group.albumName] else { throw Problem("相簿绑定缺失。") }
                await report(ProgressUpdate(title: title, detail: "同步 " + binding.title,
                                            done: index, total: result.albums.count, stage: "同步"))
                let id = try await photos.resolve(binding)
                if id != binding.albumId {
                    let body = Bind(category: group.albumName, albumId: id, previous: binding.albumId)
                    let receipt: AlbumReceipt = try await api.post(path, body)
                    guard receipt.albumId == id else { throw Problem("相簿绑定异常。") }
                }
                try await photos.add(group.localIds, to: id)
            }
        }
        // 没有待归类照片时也要 ACK，否则服务端不会放行下一批。
        try await api.acknowledge(result.sessionId, action: "ack")
    }
}

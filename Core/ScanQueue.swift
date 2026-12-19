import Foundation

/// 本机只保存已确认的排队意图。重新启动时根据任务 ID / 创建请求 ID 查询最新执行，
/// 不从本地计数器推断已上传的照片，也不保存服务器密钥。
struct QueuedScan: Codable, Identifiable {
    let id: String
    let taskId: String?
    let spec: TaskSpec
    let selected: [String]
    let kind: RunKind
    let retry: RetrySelection?
    private(set) var previousRun: String?
    private(set) var resuming: Bool

    init(_ plan: ScanPlan) {
        id = plan.generation
        taskId = plan.existing?.id
        var value = plan.spec
        if taskId == nil { value.requestId = plan.generation }
        spec = value
        selected = plan.selected
        kind = plan.kind
        retry = plan.retry
        previousRun = plan.existing?.latest?.id
        resuming = plan.existing?.active != nil
    }

    // 草稿重新枚举后 generation 会变化。替换前记录原 runId，避免再次中断后失去归属。
    mutating func rememberDraft(_ draft: Run) {
        previousRun = draft.id
        resuming = true
    }

    func matches(_ task: ScanTask) -> Bool {
        if let taskId { return taskId == task.id }
        return task.requestId == id
    }

    func plan(using tasks: [ScanTask]) throws -> ScanPlan? {
        let current = tasks.first(where: matches)
        if taskId != nil && current == nil { throw Problem("排队任务已经不可用，请检查服务器和设备标识。") }
        if let latest = current?.latest {
            let ours = latest.generation == id || (resuming && latest.id == previousRun)
            if ours && latest.state == "COMPLETED" { return nil }
            if !ours && (latest.id != previousRun || current?.active != nil) {
                throw Problem("任务已有新的执行。请移除本机排队项，刷新后继续。")
            }
        }
        var plan = ScanPlan(spec: spec, existing: current, kind: kind, selected: selected)
        plan.retry = current?.active == nil ? retry : nil
        // 替换草稿时必须使用新的版本，已封存则复用原执行。
        plan.generation = current?.active?.needsSelection == true ? tokenString() : id
        return plan
    }
}

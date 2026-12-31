import SwiftUI
import UIKit
import Photos

enum AppTab: Hashable { case home, tasks, settings }

enum Screen: Hashable {
    case create, detail(String), history(String), run(String), outputs(String)
    case batch(String), gallery(String, String), photo(String, Int, String)
}

struct AlbumQuestion: Identifiable {
    let id = UUID()
    let text: String
    let reply: CheckedContinuation<Bool, Never>
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()
    @Published var tab: AppTab = .home {
        didSet {
            guard tab != oldValue else { return }
            if tab == .settings { cancelRefresh() }
            if oldValue == .settings { cancelConnectionTest() }
        }
    }
    @Published var homePath: [Screen] = []
    @Published private(set) var syncErrors: [String: String] = [:]
    @Published private(set) var syncing: String?
    private var revision = 0
    private var clocks: [String: PollingClock] = [:]
    private var alerted = Set<String>()
    @Published var path: [Screen] = []
    @Published private(set) var tasks: [ScanTask] = []
    @Published private(set) var connection: Connection?
    @Published private(set) var online = false
    @Published private var refreshCheck: Task<[ScanTask], Error>?
    @Published private var connectionTest: Task<[ScanTask], Error>?
    var testingConnection: Bool { connectionTest != nil }
    var refreshing: Bool { refreshCheck != nil }
    var loading: Bool { refreshing || testingConnection }
    @Published private(set) var progress: ProgressUpdate?
    @Published private(set) var stopping = false
    @Published var errorText: String?
    @Published var question: AlbumQuestion?
    @Published var notice: String?

    private var api: Client?
    @Published private(set) var queue: [QueuedScan] = []
    @Published private(set) var settings = PerformanceSettings()
    @Published private(set) var measurements = ""
    @Published private(set) var currentWork: Task<Void, Never>?
    var running: Bool { currentWork != nil }
    private let activity = LiveProgress()
    private var meter = PerformanceMeter()
    private var paused = false

    var backgroundEligible: Bool {
        settings.allowBackgroundProcessing && !paused && !queue.isEmpty && connection != nil &&
            PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
    }
    let initialDevice = UUID().uuidString.lowercased()

    init() {
        do {
            connection = try Keychain.load()
            if let data = UserDefaults.standard.data(forKey: "performance"),
               let saved = try? JSONDecoder().decode(PerformanceSettings.self, from: data) {
                settings = saved
            }
            if let connection {
                api = Client(connection, settings: settings)
                restoreQueue(connection)
            }
        } catch { errorText = error.localizedDescription }
        // 上一次被系统强制结束时，defer 可能没有执行。只清理本应用创建的暂存目录。
        let fm = FileManager.default
        let files = try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil)
        for file in files ?? [] where file.lastPathComponent.hasPrefix("curator-") {
            try? fm.removeItem(at: file)
        }
    }

    private func display(_ list: [ScanTask], connection: Connection) {
        tasks = list
        let analyzing = Set(list.compactMap { $0.active?.analysisBatch?.batchId })
        clocks = clocks.filter { analyzing.contains($0.key) }
        for item in list {
            guard let run = item.latest, run.state == "COMPLETED" else { continue }
            LocalStore.shared.promote(run, connection: connection)
            if syncErrors[run.id] != nil { syncErrors[run.id] = nil }
            alerted.remove(run.id)
        }
    }

    private func cancelRefresh() {
        refreshCheck?.cancel()
        refreshCheck = nil
    }

    func cancelConnectionTest() {
        connectionTest?.cancel()
        connectionTest = nil
    }

    func connect(address: String, key: String, device: String) async {
        guard tab == .settings, !testingConnection, !running, syncing == nil else { return }
        cancelRefresh()
        let config: Connection
        do {
            config = try Connection.prepare(address: address, key: key, device: device, saved: connection)
        } catch {
            errorText = error.localizedDescription
            return
        }
        let check = Task { try await Client.probe(config, settings: settings) }
        connectionTest = check
        // 取消后可立即重试。旧请求即使稍后才返回，也不能保存配置或清除新测试。
        defer { if connectionTest == check { connectionTest = nil } }
        do {
            let list = try await check.value
            guard connectionTest == check, !Task.isCancelled else { return }
            if config.device != (connection?.device ?? initialDevice), list.isEmpty {
                throw Problem("未找到该设备的任务，请核对原设备 UUID。")
            }
            try Keychain.save(config, background: settings.allowBackgroundProcessing)
            revision += 1
            syncErrors = [:]
            clocks = [:]
            homePath = []
            connection = config
            restoreQueue(config)
            api = Client(config, settings: settings)
            online = true
            display(list, connection: config)
            notice = "连接成功，配置已保存到本机钥匙串。"
            path = []
            connectionTest = nil
            tab = .home
        } catch {
            guard connectionTest == check, !Task.isCancelled else { return }
            errorText = error.localizedDescription
        }
    }

    func refresh(automatic: Bool = false) async {
        // 后台唤醒时钥匙串可能尚未解锁，返回前台后再取一次。
        if connection == nil, let saved = try? Keychain.load() {
            connection = saved
            api = Client(saved, settings: settings)
            restoreQueue(saved)
        }
        guard let connection, tab != .settings, !running, !loading, !Task.isCancelled else { return }
        revision += 1
        let check = Task { try await Client.probe(connection, settings: settings) }
        refreshCheck = check
        defer { if refreshCheck == check { refreshCheck = nil } }
        do {
            let list = try await withTaskCancellationHandler {
                try await check.value
            } onCancel: { check.cancel() }
            guard refreshCheck == check, !Task.isCancelled else { return }
            display(list, connection: connection)
            online = true
        } catch {
            guard refreshCheck == check, !Task.isCancelled else { return }
            online = false
            // 自动检查只更新首页状态，不让旧地址的错误弹窗打断编辑。
            if !automatic { errorText = error.localizedDescription }
        }
    }

    func history(_ task: String) async throws -> [Run] {
        guard let api else { throw Problem("请先连接服务器。") }
        return try await api.get("tasks/\(task)/runs")
    }

    func details(_ id: String) async throws -> Run {
        guard let api else { throw Problem("请先连接服务器。") }
        return try await api.get("runs/\(id)")
    }

    func failures(_ id: String) async throws -> [FailureItem] {
        guard let api else { throw Problem("请先连接服务器。") }
        return try await api.get("runs/\(id)/failures")
    }

    func configure(_ value: PerformanceSettings) {
        guard !running, syncing == nil, !loading else { return }
        if let connection, value.allowBackgroundProcessing != settings.allowBackgroundProcessing {
            do { try Keychain.save(connection, background: value.allowBackgroundProcessing) }
            catch { errorText = error.localizedDescription; return }
        }
        settings = value
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: "performance")
        if let connection { api = Client(connection, settings: value) }
        BackgroundCoordinator.shared.schedule()
    }

    private struct QueueSnapshot: Codable {
        let entries: [QueuedScan]
        let paused: Bool
    }

    private func restoreQueue(_ config: Connection) {
        let data = LocalStore.shared.queue(connection: config)
        let saved = data.flatMap { try? JSONDecoder().decode(QueueSnapshot.self, from: $0) }
        queue = saved?.entries ?? []
        paused = saved?.paused ?? false
        if let failure = LocalStore.shared.failure { notice = failure }
    }

    private func saveQueue() {
        guard let connection else { return }
        let value = QueueSnapshot(entries: queue, paused: paused)
        if let data = try? JSONEncoder().encode(value) {
            LocalStore.shared.saveQueue(data, connection: connection)
        }
        if let failure = LocalStore.shared.failure { notice = failure }
        BackgroundCoordinator.shared.schedule()
    }

    func queued(_ task: ScanTask) -> Bool { queue.contains { $0.matches(task) } }

    func remove(_ item: QueuedScan) {
        guard !running || queue.first?.id != item.id else { return }
        queue.removeAll { $0.id == item.id }
        saveQueue()
    }

    func start(_ plan: ScanPlan) {
        guard online, !loading, !stopping else { return }
        if let task = plan.existing, queued(task) {
            errorText = "此任务已在本机队列，请从首页继续或移除排队项。"
            return
        }
        queue.append(QueuedScan(plan))
        homePath = []
        tab = .home
        path = []
        saveQueue()
        if !running && queue.count == 1 { continueQueue() }
        else { notice = "已加入本机队列，按顺序执行。" }
    }

    func continueQueue(background: Bool = false) {
        guard let api, let connection, !running, !loading, !queue.isEmpty else { return }
        path = []
        notice = nil
        paused = false
        saveQueue()
        let idle = UIApplication.shared.isIdleTimerDisabled
        if !background { UIApplication.shared.isIdleTimerDisabled = true }
        if settings.liveActivity && !background { activity.start() }
        progress = ProgressUpdate(title: "准备扫描", detail: "核对服务端记录", done: 0, total: 0)
        currentWork = Task {
            var message = "已完成上传队列"
            var alert = "上传队列已完成。"
            do {
                try await api.checkVersion()
                while let entry = queue.first {
                    try Task.checkCancellation()
                    revision += 1
                    display(try await api.get("tasks"), connection: connection)
                    revision += 1
                    online = true
                    if let plan = try entry.plan(using: tasks) {
                        if (background || UIApplication.shared.applicationState == .background)
                            && (plan.existing?.active?.state != "ACTIVE" || plan.retry != nil) {
                            message = "已暂停，请打开应用确认下一个任务。"
                            alert = message
                            paused = true
                            break
                        }
                        if let draft = plan.existing?.active, draft.needsSelection {
                            queue[0].rememberDraft(draft)
                            saveQueue()
                        }
                        let result = try await execute(plan, api: api, config: connection)
                        message = "已完成上传「\(plan.spec.name)」 · 已收 \(result.uploaded) 张 · 异常 \(result.failed) 张"
                        alert = "上传结束，已收 \(result.uploaded) 张，异常 \(result.failed) 张。"
                    }
                    queue.removeFirst()
                    saveQueue()
                }
            } catch {
                if Task.isCancelled || error is CancellationError {
                    message = "本机已暂停，服务端断点已保留。"
                    alert = "已暂停，请从队列继续。"
                    if !Task.isCancelled { paused = true }
                } else {
                    message = "任务停止，队列已保留。"
                    alert = "任务需要处理，请打开照片整理。"
                    if !background { errorText = error.localizedDescription }
                    // 遇到需要用户确认的异常，不反复安排后台重试。
                    if !RetryPolicy.transient(error) { paused = true }
                }
            }
            UIApplication.shared.isIdleTimerDisabled = idle
            measurements = meter.record(nil)
            notice = message
            stopping = true
            await activity.end(message)
            if settings.notifications && !Task.isCancelled { await ScanNotifications.deliver(alert) }
            progress = nil
            stopping = false
            currentWork = nil
            saveQueue()
            if !background || UIApplication.shared.applicationState == .active { Task { await self.refresh(automatic: true) } }
        }
    }

    private func execute(_ plan: ScanPlan, api: Client, config: Connection) async throws -> Run {
        let mode = plan.retry?.quick == true ? Mode.quick : (plan.existing?.active?.analysisMode ?? plan.spec.analysisMode)
        let options = settings.forMode(mode)
        let token = plan.existing.flatMap { LocalStore.shared.token(for: $0.id, connection: config) }
        // 上传流程不创建或绑定系统相簿，所有相簿确认统一由同步流程处理。
        let library = PhotoLibrary(settings: options, token: token) { _ in false }
        meter = PerformanceMeter()
        update(ProgressUpdate(title: plan.spec.name, detail: "准备扫描", done: 0, total: 0))
        let flow = Workflow(api: api, photos: library, settings: options) { [weak self] value in
            self?.update(value)
        }
        let result = try await flow.execute(plan)
        if plan.spec.scope == .all && result.kind != .retry {
            // 有异常或从已封存执行恢复时，不越过未核对的变更，下次使用完整元数据清单。
            let next = await library.completedToken()
            LocalStore.shared.stage(settings.incrementalHistory ? next : nil, run: result, connection: config)
        }
        return result
    }

    private func update(_ value: ProgressUpdate) {
        progress = value
        measurements = meter.record(value.stage)
        activity.update(value)
    }

    func pause() {
        stopping = true
        paused = true
        saveQueue()
        currentWork?.cancel()
    }

    func read<T: Decodable>(_ path: String) async throws -> T {
        guard let api else { throw Problem("请先连接服务器。") }
        let value: T = try await api.get(path)
        guard api === self.api else { throw CancellationError() }
        return value
    }

    func retryAnalysis(_ sid: String) async throws {
        guard let api else { throw Problem("请先连接服务器。") }
        try await api.acknowledge(sid, action: "retry")
    }

    func retrySync(_ runId: String) { syncErrors[runId] = nil }

    /// 只更新活动执行。出现新任务或最后一次 ACK 后补取一次列表，确认完成状态。
    private func polledTasks(_ api: Client) async throws -> [ScanTask] {
        let runs: [Run] = try await api.get("runs/active")
        var byTask: [String: Run] = [:]
        for run in runs {
            guard byTask.updateValue(run, forKey: run.taskId) == nil else {
                throw Problem("同一任务存在多条活动执行，请刷新。")
            }
        }
        var updated = tasks
        for index in updated.indices {
            if let run = byTask.removeValue(forKey: updated[index].id) {
                updated[index].latest = run
            } else if updated[index].active?.state == "ACTIVE" {
                return try await api.get("tasks")
            }
        }
        if !byTask.isEmpty { return try await api.get("tasks") }
        return updated
    }

    /// 前台独立观察执行。上传暂停、切换到其他任务、相簿写入失败互不阻塞。
    func observeRuns() async {
        await refresh(automatic: true)
        while !Task.isCancelled {
            var delay = 10.0
            // 无活动执行时停止访问服务器。新上传、手动刷新或返回前台可恢复观察。
            let active = tasks.contains { $0.active?.state == "ACTIVE" }
            if !running && (!online || !active || tab == .settings) {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                continue
            }
            if let api, let config = connection, !loading, syncing == nil {
                let version = revision
                do {
                    let list = try await polledTasks(api)
                    try Task.checkCancellation()
                    if version == revision, api === self.api, !loading, running || tab != .settings {
                        display(list, connection: config)
                        delay = running ? 3 : 10
                        for task in list {
                            guard !Task.isCancelled, api === self.api, !loading, running || tab != .settings else { break }
                            guard let run = task.active, run.state == "ACTIVE" else { continue }
                            guard let head = run.currentBatch else { continue }
                            if head.status == "READY", syncErrors[run.id] == nil {
                                await synchronize(run, api: api)
                                delay = 0.5
                            } else if let analysis = run.analysisBatch, analysis.status != "FAILED" {
                                guard let status: BatchStatus = try? await api.get("batches/\(analysis.batchId)/status"),
                                      api === self.api, !Task.isCancelled else { continue }
                                let poll = clocks[analysis.batchId, default: PollingClock()].tick(status, settings: settings)
                                delay = min(delay, poll.seconds)
                                if !poll.stalled { alerted.remove(run.id) }
                                if poll.stalled, settings.notifications, alerted.insert(run.id).inserted {
                                    await ScanNotifications.deliver("「\(task.name)」分析进度长时间没有变化。")
                                }
                            }
                        }
                    }
                } catch {
                    if Task.isCancelled { return }
                    delay = 5
                }
            }
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        }
    }

    private func synchronize(_ run: Run, api: Client) async {
        guard !Task.isCancelled, !loading, syncing == nil, api === self.api else { return }
        syncing = run.id
        defer { syncing = nil }
        let library = PhotoLibrary(settings: settings.forMode(run.analysisMode), token: nil) { [weak self] message in
            guard let self, !Task.isCancelled, UIApplication.shared.applicationState == .active else { return false }
            return await withCheckedContinuation { reply in
                self.question = AlbumQuestion(text: message, reply: reply)
            }
        }
        do {
            try await AlbumSync(api: api, photos: library).apply(run)
            revision += 1
        } catch {
            if !Task.isCancelled {
                syncErrors[run.id] = error is CancellationError ? "已暂停相簿同步" : error.localizedDescription
            }
        }
    }

    func answer(_ accepted: Bool) {
        let pending = question
        question = nil
        pending?.reply.resume(returning: accepted)
    }
}

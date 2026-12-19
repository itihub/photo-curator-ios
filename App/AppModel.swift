import SwiftUI
import UIKit
import Photos

enum Screen: Hashable {
    case settings, create, detail(String), history(String), run(String)
}

struct AlbumQuestion: Identifiable {
    let id = UUID()
    let text: String
    let reply: CheckedContinuation<Bool, Never>
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()
    @Published var path: [Screen] = []
    @Published private(set) var tasks: [ScanTask] = []
    @Published private(set) var connection: Connection?
    @Published private(set) var online = false
    @Published private(set) var loading = false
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
    private var notifiedStall = false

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

    func connect(address: String, key: String, device: String) async {
        guard !loading, !running else { return }
        loading = true
        defer { loading = false }
        do {
            let config = try Connection.prepare(address: address, key: key, device: device, saved: connection)
            let server = Client(config, settings: settings)
            let list: [ScanTask] = try await server.get("tasks")
            if config.device != (connection?.device ?? initialDevice), list.isEmpty {
                throw Problem("未找到该设备的任务，请核对原设备 UUID。")
            }
            try Keychain.save(config, background: settings.allowBackgroundProcessing)
            connection = config
            restoreQueue(config)
            api = server
            online = true
            tasks = list
            notice = "连接成功，配置已保存到本机钥匙串。"
            path = []
        } catch { errorText = error.localizedDescription }
    }

    func refresh() async {
        // 后台唤醒时钥匙串可能尚未解锁，返回前台后再取一次。
        if connection == nil, let saved = try? Keychain.load() {
            connection = saved
            api = Client(saved, settings: settings)
            restoreQueue(saved)
        }
        guard let api, !running, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            tasks = try await api.get("tasks")
            online = true
        } catch {
            if Task.isCancelled { return }
            online = false
            errorText = error.localizedDescription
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
        guard !running else { return }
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
            var message = "已完成队列"
            var alert = "队列已完成。"
            do {
                while let entry = queue.first {
                    try Task.checkCancellation()
                    tasks = try await api.get("tasks")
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
                        let result = try await execute(plan, api: api, config: connection, background: background)
                        message = "已完成「\(plan.spec.name)」 · 同步 \(result.synced) 张 · 异常 \(result.failed) 张"
                        alert = "扫描完成，同步 \(result.synced) 张，异常 \(result.failed) 张。"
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
            if !background || UIApplication.shared.applicationState == .active { Task { await self.refresh() } }
        }
    }

    private func execute(_ plan: ScanPlan, api: Client, config: Connection, background: Bool) async throws -> Run {
        let mode = plan.retry?.quick == true ? Mode.quick : (plan.existing?.active?.analysisMode ?? plan.spec.analysisMode)
        let options = settings.forMode(mode)
        let token = plan.existing.flatMap { LocalStore.shared.token(for: $0.id, connection: config) }
        let library = PhotoLibrary(settings: options, token: token) { [weak self] message in
            guard let self, !Task.isCancelled, !background, UIApplication.shared.applicationState == .active else {
                return false
            }
            return await withCheckedContinuation { reply in
                self.question = AlbumQuestion(text: message, reply: reply)
            }
        }
        meter = PerformanceMeter()
        notifiedStall = false
        update(ProgressUpdate(title: plan.spec.name, detail: "准备扫描", done: 0, total: 0))
        let flow = Workflow(api: api, photos: library, settings: options) { [weak self] value in
            self?.update(value)
        }
        let result = try await flow.execute(plan)
        if plan.spec.scope == .all && result.kind != .retry {
            // 有异常或从已封存执行恢复时，不越过未核对的变更，下次使用完整元数据清单。
            let next = await library.completedToken()
            LocalStore.shared.saveToken(result.failed == 0 && settings.incrementalHistory ? next : nil,
                                        for: result.taskId, connection: config)
        }
        return result
    }

    private func update(_ value: ProgressUpdate) {
        progress = value
        measurements = meter.record(value.stage)
        activity.update(value)
        if value.stalled && !notifiedStall && settings.notifications {
            Task { await ScanNotifications.deliver("电脑分析进度长时间没有变化，请检查服务端。") }
        }
        notifiedStall = value.stalled
    }

    func pause() {
        stopping = true
        paused = true
        saveQueue()
        currentWork?.cancel()
        answer(false)
    }

    func answer(_ accepted: Bool) {
        let pending = question
        question = nil
        pending?.reply.resume(returning: accepted)
    }
}

import Foundation
import UIKit

/// 同一 App 只有一个具名后台会话。SwiftUI 的 App 代理在系统唤醒时接回上传回执。
@MainActor
final class CuratorAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BackgroundCoordinator.shared.register()
        // 被系统后台事件唤醒时，先让 handleEvents 注册完成闭包，再重建 URLSession。
        if application.applicationState != .background {
            BackgroundTransfers.shared.restore()
        }
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        let transfers = BackgroundTransfers.shared
        guard identifier == transfers.identifier else {
            completionHandler()
            return
        }
        transfers.register(completionHandler)
    }
}

@MainActor
final class BackgroundTransfers: NSObject, URLSessionDataDelegate {
    static let shared = BackgroundTransfers()
    let identifier = (Bundle.main.bundleIdentifier ?? "PhotoCurator") + ".uploads"
    private let directory = URL.applicationSupportDirectory.appendingPathComponent("BackgroundUploads", isDirectory: true)
    private typealias Reply = CheckedContinuation<(Data, URLResponse), Error>
    private var replies: [Int: Reply] = [:]
    private var data: [Int: Data] = [:]
    private var completions: [() -> Void] = []
    private var restoration: Task<Void, Never>?

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.timeoutIntervalForResource = 3600
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    private func systemTasks() async -> [URLSessionTask] {
        await withCheckedContinuation { reply in
            session.getAllTasks { tasks in reply.resume(returning: tasks) }
        }
    }

    /// 进程被回收时，系统可能仍持有上传任务。恢复这些任务，仅清理没有对应任务的旧文件。
    func restore() {
        guard restoration == nil else { return }
        restoration = Task {
            let tasks = await systemTasks()
            let active = Set(tasks.compactMap(\.taskDescription))
            // 本机记录若暂时不可读，不启动未确认的挂起任务。稍后由服务端清单决定是否补传。
            let records = (try? LocalStore.pendingUploads()) ?? [:]
            for (id, _) in records where !active.contains(id) {
                try? LocalStore.removeUpload(key: id)
            }
            let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for file in files ?? [] where file.pathExtension == "body" {
                let id = file.deletingPathExtension().lastPathComponent
                if UUID(uuidString: id) != nil && !active.contains(id) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            for task in tasks where task.state == .suspended {
                guard let key = task.taskDescription, records[key] == "\(key).body" else {
                    task.cancel()
                    continue
                }
                task.resume()
            }
        }
    }

    func register(_ completion: @escaping () -> Void) {
        completions.append(completion)
        restore()
    }

    func reserveFile() async throws -> URL {
        restore()
        await restoration?.value
        try Task.checkCancellation()
        // 不备份临时照片，且不依赖系统可能随时清空的 tmp 目录。
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                               attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        return folder.appendingPathComponent(UUID().uuidString + ".body")
    }

    func waitForExisting(_ request: URLRequest) async throws {
        restore()
        await restoration?.value
        let until = Date().addingTimeInterval(3600)
        while true {
            let pending = await systemTasks().filter { task in
                guard let original = task.originalRequest, original.url == request.url else { return false }
                let device = original.value(forHTTPHeaderField: "X-Device-ID")
                return device == nil || device == request.value(forHTTPHeaderField: "X-Device-ID")
            }
            if pending.isEmpty { return }
            guard Date() < until else { throw Problem("系统上传仍未完成，请在网络恢复后继续原任务。") }
            do { try await Task.sleep(for: .seconds(1)) }
            catch {
                pending.forEach { $0.cancel() }
                throw error
            }
        }
    }

    func send(_ request: URLRequest, file: URL, retry: Int) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let key = file.deletingPathExtension().lastPathComponent
        try LocalStore.storeUpload(key: key, file: file.lastPathComponent, retry: retry)
        let task = session.uploadTask(with: request, fromFile: file)
        task.taskDescription = key
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (reply: Reply) in
                guard !Task.isCancelled else {
                    task.cancel()
                    try? LocalStore.removeUpload(key: key)
                    reply.resume(throwing: CancellationError())
                    return
                }
                replies[task.taskIdentifier] = reply
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    // 使用串行委托队列，所有状态更新都提交到主队列，确保先收到响应数据再收到完成事件。
    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        let id = dataTask.taskIdentifier
        DispatchQueue.main.async {
            // 回执只有几个字段，代理错误页面等异常响应不得无限占用内存。
            let available = max(0, 65536 - (self.data[id]?.count ?? 0))
            self.data[id, default: Data()].append(contentsOf: chunk.prefix(available))
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        DispatchQueue.main.async { self.finish(task, error: error) }
    }

    private func finish(_ task: URLSessionTask, error: Error?) {
        let id = task.taskIdentifier
        let reply = replies.removeValue(forKey: id)
        let body = data.removeValue(forKey: id) ?? Data()
        if let key = task.taskDescription, UUID(uuidString: key) != nil {
            try? LocalStore.removeUpload(key: key)
            if reply == nil {
                // 原进程不在时不靠单次回执推断整批进度；恢复工作流时以服务端清单为准。
                try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(key).body"))
            }
        }
        guard let reply else { return }
        if let error { reply.resume(throwing: error) }
        else if let response = task.response, response.url == task.originalRequest?.url {
            reply.resume(returning: (body, response))
        } else {
            reply.resume(throwing: Problem("后台上传响应地址不符，请检查服务器是否发生重定向。"))
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            let handlers = self.completions
            self.completions.removeAll()
            handlers.forEach { $0() }
        }
    }
}

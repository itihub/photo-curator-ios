import Foundation
import SwiftData

/// 所有记录仅服务于本机恢复。服务端继续负责维护任务、批次、照片和相簿状态。
@Model
final class LocalCheckpoint {
    @Attribute(.unique) var recordKey: String
    var payload: Data
    var retry: Int
    var isUpload: Bool

    init(recordKey: String, payload: Data, retry: Int) {
        self.recordKey = recordKey
        self.payload = payload
        self.retry = retry
        isUpload = recordKey.hasPrefix("upload:")
    }
}

/// 任务操作与 URLSession 委托统一回到主 actor 更新 SwiftData，避免跨线程共享 ModelContext。
@MainActor
final class LocalStore {
    static let shared = LocalStore()

    private let container: ModelContainer?
    private(set) var failure: String?

    private init() {
        do {
            let config = ModelConfiguration("CuratorLocal", cloudKitDatabase: .none)
            container = try ModelContainer(for: LocalCheckpoint.self, configurations: config)
        } catch {
            container = nil
            failure = "本机恢复记录不可用。\(error.localizedDescription)"
        }
    }

    // 多台服务器与不同设备 UUID 的令牌相互独立，数据库里不保存 API Key。
    private func namespace(_ connection: Connection) -> String {
        "\(connection.address)\n\(connection.device)"
    }

    private func record(_ key: String, in context: ModelContext) throws -> LocalCheckpoint? {
        var request = FetchDescriptor<LocalCheckpoint>(
            predicate: #Predicate { $0.recordKey == key }
        )
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    private func read(_ key: String) -> Data? {
        guard let context = container?.mainContext else { return nil }
        do { return try record(key, in: context)?.payload }
        catch {
            failure = "无法读取本机恢复记录。\(error.localizedDescription)"
            return nil
        }
    }

    private func write(_ data: Data?, key: String, retry: Int = 0) throws {
        guard let context = container?.mainContext else {
            throw Problem(failure ?? "本机恢复记录不可用。")
        }
        do {
            let existing = try record(key, in: context)
            if let data {
                if let existing {
                    existing.payload = data
                    existing.retry = retry
                } else {
                    context.insert(LocalCheckpoint(recordKey: key, payload: data, retry: retry))
                }
            } else if let existing {
                context.delete(existing)
            }
            if context.hasChanges { try context.save() }
        } catch {
            context.rollback()
            failure = "无法保存本机恢复记录。\(error.localizedDescription)"
            throw error
        }
    }

    func token(for taskId: String, connection: Connection) -> Data? {
        read("token:\(namespace(connection))\n\(taskId)")
    }

    /// nil 会移除失效令牌。下次增量重新提交全图元数据，由服务端按历史查重。
    func saveToken(_ data: Data?, for taskId: String, connection: Connection) {
        try? write(data, key: "token:\(namespace(connection))\n\(taskId)")
    }

    // 本机快照在上传结束后先暂存。只有同一次执行全部确认，才能推进增量游标。
    private struct Candidate: Codable {
        let runId: String
        let token: Data
    }

    func stage(_ token: Data?, run: Run, connection: Connection) {
        let key = "candidate:\(namespace(connection))\n\(run.taskId)"
        saveToken(nil, for: run.taskId, connection: connection)
        guard let token, run.failed == 0 else {
            try? write(nil, key: key)
            return
        }
        try? write(JSONEncoder().encode(Candidate(runId: run.id, token: token)), key: key)
        promote(run, connection: connection)
    }

    func promote(_ run: Run, connection: Connection) {
        guard run.state == "COMPLETED", run.failed == 0 else { return }
        let key = "candidate:\(namespace(connection))\n\(run.taskId)"
        guard let data = read(key), let candidate = try? JSONDecoder().decode(Candidate.self, from: data),
              candidate.runId == run.id else { return }
        saveToken(candidate.token, for: run.taskId, connection: connection)
        try? write(nil, key: key)
    }

    func queue(connection: Connection) -> Data? {
        read("queue:\(namespace(connection))")
    }

    func saveQueue(_ data: Data, connection: Connection) {
        try? write(data, key: "queue:\(namespace(connection))")
    }

    /// 先持久化文件名，再启动系统传输。系统任务消失后，按服务端缺失清单重新导出。
    static func storeUpload(key: String, file: String, retry: Int) throws {
        try shared.write(Data(file.utf8), key: "upload:" + key, retry: retry)
    }

    static func removeUpload(key: String) throws {
        try shared.write(nil, key: "upload:" + key)
    }

    static func pendingUploads() throws -> [String: String] {
        guard let context = shared.container?.mainContext else {
            throw Problem(shared.failure ?? "本机恢复记录不可用。")
        }
        let filter = FetchDescriptor<LocalCheckpoint>(
            predicate: #Predicate { $0.isUpload == true }
        )
        var records: [String: String] = [:]
        for item in try context.fetch(filter) {
            let key = String(item.recordKey.dropFirst("upload:".count))
            records[key] = String(decoding: item.payload, as: UTF8.self)
        }
        return records
    }
}

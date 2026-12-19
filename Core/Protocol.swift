import Foundation

struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum Wire {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: data)
    }
}

enum Mode: String, Codable, CaseIterable {
    case quick, hd, live

    var title: String {
        switch self {
        case .quick: return "快速分析"
        case .hd: return "高清复核"
        case .live: return "实况复核"
        }
    }

    var hint: String {
        switch self {
        case .quick: return "仅上传长边最多 1024 像素的缩略图，适合首次整理。"
        case .hd: return "上传静态原图。实况照片只传主图，原件可能包含位置。"
        case .live: return "上传原图和实况配对视频，原件可能包含位置和声音。"
        }
    }

}

enum Scope: String, Codable {
    case all, pick
    var title: String { self == .all ? "全部可见照片" : "手动选图" }
}

enum RunKind: String, Codable {
    case full, incremental, retry
    var title: String {
        switch self {
        case .full: return "全量扫描"
        case .incremental: return "增量扫描"
        case .retry: return "异常重试"
        }
    }
}

struct TaskSpec: Codable {
    var name = ""
    var scope: Scope = .pick
    var analysisMode: Mode = .quick
    var batchSize = 500
    var requestId: String?
}

struct ScanTask: Decodable, Identifiable {
    let taskId: String
    let requestId: String?
    let name: String
    let scope: Scope
    let analysisMode: Mode
    let batchSize: Int
    let latest: Run?
    var id: String { taskId }
    var active: Run? { latest?.state == "COMPLETED" ? nil : latest }
    var spec: TaskSpec {
        TaskSpec(name: name, scope: scope, analysisMode: analysisMode, batchSize: batchSize)
    }
}

struct Run: Decodable, Identifiable {
    let runId, taskId, state, status, generation: String
    let kind: RunKind
    let createdAt: Double
    let analysisMode: Mode
    let expected, received, skipped, uploaded, analyzed, synced, batchCount: Int
    let currentBatch: Batch?
    let failed, prefetchBatches: Int
    let crossBatchCount: Int?
    // 列表只有摘要。详情才带全批次和相簿统计。
    let sessions: [Batch]?
    let albums: [String: Int]?
    var id: String { runId }
    var needsSelection: Bool { state == "MANIFEST" }
    var phase: String {
        switch status {
        case "COMPLETED": return "已完成"
        case "MANIFEST": return "正在建立清单"
        case "UPLOADING": return "待上传"
        case "QUEUED": return "排队中"
        case "RUNNING_L1": return "视觉分析"
        case "RUNNING_L2": return "语义复核"
        case "READY": return "待同步相簿"
        case "FAILED": return "可重试"
        default: return status
        }
    }
}

struct Batch: Decodable {
    let sessionId, status: String
    let totalCount, uploadedCount, failedCount: Int
    let number: Int?
    let error: String?
}

struct Metadata: Encodable {
    let localId: String
    let takenAt: Double
    let modifiedAt: Double?
    let width, height: Int
    let mediaSubtypes: UInt
}

struct Manifest: Decodable {
    let runId: String
    let localIds, missing, failedIds: [String]

    func checkedIds(for run: String, count: Int) throws -> Set<String> {
        let ids = Set(localIds)
        let pending = Set(missing)
        let failed = Set(failedIds)
        guard failed.count == failedIds.count, failed.isSubset(of: ids), failed.isDisjoint(with: pending),
              runId == run, count > 0, localIds.count == count, ids.count == count,
              pending.count == missing.count, pending.isSubset(of: ids) else {
            throw Problem("批次清单与扫描记录不一致，已停止上传。")
        }
        return ids
    }
}

struct BatchStatus: Decodable {
    let status, stageLabel: String
    let analysisMode: Mode
    let totalCount, progress: Int
    let error: String?

    enum Next: Equatable { case poll, sync, skip }

    func next(mode: Mode, total: Int) throws -> Next {
        guard analysisMode == mode, totalCount == total else { throw Problem("批次信息已变化。") }
        switch status {
        case "QUEUED", "RUNNING_L1", "RUNNING_L2": return .poll
        case "READY": return .sync
        case "SYNCED": return .skip
        default: throw Problem(error ?? "批次未完成（\(status)），请稍后继续。")
        }
    }
}

struct AlbumBinding: Decodable {
    let title: String
    let albumId: String?
}

struct Results: Decodable {
    struct Summary: Decodable { let total, keep, toReview: Int }
    struct Group: Decodable { let albumName: String; let localIds: [String] }
    let sessionId: String
    let analysisMode: Mode
    let albums: [Group]
    let summary: Summary
    let failedIds: [String]

    // 写入前一次性验证整个响应，避免前一组已落盘才发现后续组有冲突。
    func validate(session: String, mode: Mode, ids: Set<String>) throws {
        let screenshot = "🤖截图"
        let allowed = [screenshot, "🤖待清理-模糊与闭眼", "🤖待清理-杂物", "🤖待清理-连拍备选"]
        let excluded = Set(failedIds)
        guard sessionId == session, analysisMode == mode, excluded.count == failedIds.count,
              excluded.isSubset(of: ids), summary.total == ids.count - excluded.count else {
            throw Problem("结果与当前分析批次不匹配。")
        }
        var categories = Set<String>()
        var seen = Set<String>()
        var review = 0
        for group in albums {
            guard allowed.contains(group.albumName), categories.insert(group.albumName).inserted,
                  !group.localIds.isEmpty else { throw Problem("相簿分类无效或重复。") }
            for id in group.localIds {
                guard ids.contains(id), !excluded.contains(id), seen.insert(id).inserted else {
                    throw Problem("结果中有重复或不属于本批的照片。")
                }
            }
            // 截图归入独立相簿，服务端仍把它计为保留项。
            if group.albumName != screenshot { review += group.localIds.count }
        }
        guard summary.toReview == review, summary.keep == summary.total - review else {
            throw Problem("相簿成员与分析统计不一致。")
        }
    }
}

extension Array {
    func page(at offset: Int, size: Int) -> [Element] {
        Array(self[offset..<Swift.min(offset + size, count)])
    }
}

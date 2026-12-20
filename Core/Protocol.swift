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
        case .hd: return "电脑暂存静态原图至批次发布，原件可能包含位置。实况照片只传主图。"
        case .live: return "电脑暂存原图和实况配对视频至批次发布，收齐一批后抽帧。原件可能包含位置和声音。"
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
    var requestId: String?
}

struct ScanTask: Decodable, Identifiable {
    let taskId: String
    let requestId: String?
    let name: String
    let scope: Scope
    let analysisMode: Mode
    let batchSize: Int
    var latest: Run?
    var id: String { taskId }
    var active: Run? { latest?.state == "COMPLETED" ? nil : latest }
    var spec: TaskSpec {
        TaskSpec(name: name, scope: scope, analysisMode: analysisMode)
    }
}

enum UploadStatus: String, Decodable {
    case pending = "PENDING", uploading = "UPLOADING", completed = "COMPLETED"

    var title: String {
        switch self {
        case .pending: return "待封存"
        case .uploading: return "接收中"
        case .completed: return "已完成"
        }
    }
}

enum AnalysisStatus: String, Decodable {
    case pending = "PENDING", running = "RUNNING", completed = "COMPLETED", failed = "FAILED"

    var title: String {
        switch self {
        case .pending: return "等待分析"
        case .running: return "进行中"
        case .completed: return "已完成"
        case .failed: return "分析失败"
        }
    }
}

enum SyncStatus: String, Decodable {
    case pending = "PENDING", syncing = "SYNCING", completed = "COMPLETED"

    var title: String {
        switch self {
        case .pending: return "待同步"
        case .syncing: return "部分已同步"
        case .completed: return "已完成"
        }
    }
}

struct Run: Decodable, Identifiable {
    let runId, taskId, state, status, generation: String
    let kind: RunKind
    let createdAt: Double
    let analysisMode: Mode
    let expected, received, skipped, uploaded, analyzed, synced, batchCount: Int
    let currentBatch, analysisBatch: Batch?
    let failed: Int
    let snapshotId: String?
    let uploadStatus: UploadStatus
    let analysisStatus: AnalysisStatus
    let syncStatus: SyncStatus
    let readyBatches: Int?
    let analysisError: String?
    var uploadTotal: Int { max(0, expected - skipped) }
    var uploadFinished: Bool { uploadStatus == .completed }
    let crossBatchCount: Int?
    // 列表只有摘要。详情才带全批次和相簿统计。
    let batches: [Batch]?
    let albums: [String: Int]?
    var id: String { runId }
    var needsSelection: Bool { state == "MANIFEST" }
    var phase: String {
        if needsSelection { return "正在建立清单" }
        if analysisStatus == .failed { return "分析异常" }
        if !uploadFinished { return "上传未完成" }
        if let batch = analysisBatch { return phaseLabel(batch.status) }
        if analysisStatus != .completed { return analysisStatus.title }
        if syncStatus != .completed { return "待同步相簿" }
        return "已完成"
    }
}

struct Batch: Decodable {
    let batchId, status: String
    let totalCount, uploadedCount, failedCount: Int
    let processedCount: Int?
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
    var uploadedCount: Int? = nil
    var processedCount: Int? = nil
    var failedCount: Int? = nil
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
    let batchId, runId: String
    let localIds: [String]
    let analysisMode: Mode
    let albums: [Group]
    let summary: Summary
    let failedIds: [String]

    // 写入前一次性验证整个响应，避免前一组已落盘才发现后续组有冲突。
    func validate(batch: String, run: String, mode: Mode, count: Int, failed: Int) throws {
        let ids = Set(localIds)
        guard runId == run, batchId == batch, count > 0, ids.count == count,
              localIds.count == count, failedIds.count == failed else {
            throw Problem("结果清单与当前执行或批次不一致。")
        }
        let screenshot = "🤖截图"
        let allowed = [screenshot, "🤖待清理-模糊与闭眼", "🤖待清理-杂物", "🤖待清理-连拍备选"]
        let excluded = Set(failedIds)
        guard analysisMode == mode, excluded.count == failedIds.count,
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

import CryptoKit
import Foundation

/// 按 PhotoKit 快照顺序覆盖所有字段，包括尚未上传的尾部。
/// 每次仅保留一页元数据。恢复时即使总数相同，替换、编辑或换序也会触发重建。
struct ManifestSnapshot {
    static let pageSize = 1000
    let count: Int
    let id: String

    static func capture(count: Int, photos: PhotoSource,
                        report: @MainActor (ProgressUpdate) -> Void) async throws -> Self {
        var digest = SHA256()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        for offset in stride(from: 0, to: count, by: pageSize) {
            try Task.checkCancellation()
            let length = min(pageSize, count - offset)
            let items = try await photos.metadata(at: offset, count: length)
            guard items.count == length else { throw Problem("读取到的清单页不完整，请重新获取图库。") }
            digest.update(data: try encoder.encode(items))
            await report(ProgressUpdate(title: "核对图库快照", detail: "读取照片元数据",
                                        done: offset + length, total: count))
        }
        let id = digest.finalize().map { String(format: "%02x", $0) }.joined()
        return Self(count: count, id: id)
    }

    /// 只信任同一执行、同一版本的服务端连续接收位置。末页与分批同时提交，未封存的草稿一定有待传记录。
    func resumeOffset(for draft: Run) throws -> Int? {
        guard draft.needsSelection, draft.received >= 0, draft.received < draft.expected else {
            throw Problem("清单断点无效，请刷新任务。")
        }
        guard draft.expected == count, draft.snapshotId == id else { return nil }
        return draft.received
    }
}

import Photos

/// 令牌只覆盖完全授权的图库。有限授权可在设置中改变可见范围，下一轮必须重新核对清单。
enum PhotoChanges {
    static func snapshot() -> Data? {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return nil }
        return try? NSKeyedArchiver.archivedData(
            withRootObject: PHPhotoLibrary.shared().currentChangeToken,
            requiringSecureCoding: true
        )
    }

    /// nil 表示不能可靠地应用历史，需要全量核对。空数组仅表示没有新增或修改。
    static func changedIds(since data: Data) throws -> [String]? {
        guard let token = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: PHPersistentChangeToken.self, from: data
        ) else { return nil }
        let history = try PHPhotoLibrary.shared().fetchPersistentChanges(since: token)
        var delta = PhotoDelta()
        for change in history {
            try Task.checkCancellation()
            let details = try change.changeDetails(for: .asset)
            // 本机删除不会触发服务端历史数据删除。照片恢复时，标识会再次进入变更集。
            guard delta.apply(inserted: details.insertedLocalIdentifiers,
                              updated: details.updatedLocalIdentifiers,
                              deleted: details.deletedLocalIdentifiers) else { return nil }
        }
        return Array(delta.ids)
    }
}

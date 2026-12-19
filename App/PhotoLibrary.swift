import Photos
import UIKit

/// 在一个执行中保持稳定的图库快照，并共享读取并发上限和 PhotoKit 预热窗口。
actor PhotoLibrary: PhotoSource {
    private var selection: PHFetchResult<PHAsset>?
    private let confirm: @MainActor (String) async -> Bool
    private let previousToken: Data?
    private let settings: PerformanceSettings
    private var candidateToken: Data?
    private let reader: ConcurrencyLimiter
    private let preloadLimit: Int
    private let cache = PHCachingImageManager()
    private var preheated: [String: PHAsset] = [:]

    init(settings: PerformanceSettings, token: Data?, confirm: @escaping @MainActor (String) async -> Bool) {
        self.confirm = confirm
        self.settings = settings
        previousToken = token
        reader = ConcurrencyLimiter(count: settings.readConcurrency)
        preloadLimit = max(0, settings.preload)
    }

    deinit { cache.stopCachingImagesForAllAssets() }

    func authorize() async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw Problem("请在系统设置中允许访问照片，创建和回读相簿建议授予完全访问权限。")
        }
    }

    /// 采样在读取快照之前。执行中新增的素材最多在下一轮重复核对，不会越过未处理的变更。
    func select(_ scope: Scope, ids: [String], incremental: Bool) throws -> Int {
        try Task.checkCancellation()
        let fullAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
        let plan = PhotoHistoryPlan(scope: scope, incremental: incremental,
                                    enabled: settings.incrementalHistory, fullAccess: fullAccess)
        candidateToken = plan.recordSnapshot ? PhotoChanges.snapshot() : nil
        var filter: [String]? = scope == .pick ? ids : nil
        if plan.readPrevious, candidateToken != nil, let previousToken {
            do {
                filter = try PhotoChanges.changedIds(since: previousToken)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // 令牌过期、归档损坏、历史详情不完整均按全量清单重新核对。
                filter = nil
            }
        }
        try Task.checkCancellation()
        let options = Self.fetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let assets: PHFetchResult<PHAsset>
        if let filter {
            if filter.isEmpty {
                selection = nil
                return 0
            }
            options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
            assets = PHAsset.fetchAssets(withLocalIdentifiers: filter, options: options)
            if scope == .pick, assets.count != ids.count {
                throw Problem("部分选中照片不可读，请检查图库权限后重选。")
            }
        } else {
            assets = PHAsset.fetchAssets(with: .image, options: options)
        }
        selection = assets
        return assets.count
    }

    /// 整次执行完成后由调度器保存。恢复已封存的执行时没有对应快照，返回 nil。
    func completedToken() -> Data? {
        PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized ? candidateToken : nil
    }

    func releaseSelection() { selection = nil }

    private static func fetchOptions() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.includeHiddenAssets = false
        return options
    }

    private func info(_ asset: PHAsset, includeModification: Bool) -> Metadata {
        Metadata(localId: asset.localIdentifier,
                 takenAt: asset.creationDate?.timeIntervalSince1970 ?? 0,
                 modifiedAt: includeModification ? asset.modificationDate?.timeIntervalSince1970 : nil,
                 width: asset.pixelWidth, height: asset.pixelHeight,
                 mediaSubtypes: asset.mediaSubtypes.rawValue)
    }

    func metadata(at offset: Int, count: Int) throws -> [Metadata] {
        try Task.checkCancellation()
        guard let selection, offset + count <= selection.count else { throw Problem("图库快照无效。") }
        return autoreleasepool {
            (offset..<(offset + count)).map { info(selection.object(at: $0), includeModification: true) }
        }
    }

    private func assets(_ ids: [String]) throws -> [PHAsset] {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { throw Problem("照片访问权限已变更，请重新授权。") }
        let found = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: Self.fetchOptions())
        var byId: [String: PHAsset] = [:]
        for index in 0..<found.count {
            let asset = found.object(at: index)
            byId[asset.localIdentifier] = asset
        }
        return try ids.map { id in
            guard let asset = byId[id], asset.mediaType == .image else {
                guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
                    throw Problem("无法读取所选照片，请检查有限访问的授权范围。")
                }
                throw PhotoInputError(localId: id, reason: "照片已删除、隐藏或不可访问。")
            }
            return asset
        }
    }

    /// 预热仅为性能提示，不得因未来某张照片不可读而阻塞当前上传。
    func preheat(_ ids: [String], mode: Mode) {
        let thermal = ProcessInfo.processInfo.thermalState
        guard !Task.isCancelled, mode == .quick, !ids.isEmpty, preloadLimit > 0,
              thermal != .critical, thermal != .serious else {
            cache.stopCachingImagesForAllAssets()
            preheated.removeAll()
            return
        }
        let requested = Set(ids.prefix(preloadLimit))
        let obsolete = preheated.keys.filter { !requested.contains($0) }
        let removed = obsolete.compactMap { preheated.removeValue(forKey: $0) }
        if !removed.isEmpty {
            cache.stopCachingImages(for: removed, targetSize: PhotoReader.thumbnailSize,
                                    contentMode: .aspectFit, options: PhotoReader.thumbnailOptions())
        }
        let addedIds = requested.subtracting(preheated.keys)
        guard !addedIds.isEmpty else { return }
        let found = PHAsset.fetchAssets(withLocalIdentifiers: Array(addedIds), options: Self.fetchOptions())
        let added = (0..<found.count).map { found.object(at: $0) }.filter { $0.mediaType == .image }
        for asset in added { preheated[asset.localIdentifier] = asset }
        cache.startCachingImages(for: added, targetSize: PhotoReader.thumbnailSize,
                                 contentMode: .aspectFit, options: PhotoReader.thumbnailOptions())
    }

    func prepare(_ ids: [String], mode: Mode, folder: URL) async throws -> [Material] {
        try Task.checkCancellation()
        let source = try assets(ids)
        let limiter = reader
        let manager = cache
        let policy = settings
        return try await withThrowingTaskGroup(of: (Int, Material).self) { group in
            for (index, asset) in source.enumerated() {
                let meta = info(asset, includeModification: false)
                group.addTask {
                    let material = try await limiter.withSlot {
                        try await PhotoReader.prepare(asset, index: index, mode: mode, metadata: meta,
                                                      manager: manager, folder: folder, policy: policy)
                    }
                    return (index, material)
                }
            }
            // HTTP 文件顺序必须与 metadata 一致，不能直接采用子任务的完成顺序。
            var items: [(Int, Material)] = []
            for try await result in group { items.append(result) }
            return items.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
    }

    private func album(_ id: String) -> PHAssetCollection? {
        PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
    }

    func resolve(_ binding: AlbumBinding) async throws -> String {
        let title = binding.title
        if let previous = binding.albumId {
            if album(previous) != nil { return previous }
            guard await confirm("无法读取已绑定的相簿，请先检查权限。确定重新创建「\(title)」吗？") else {
                throw CancellationError()
            }
        } else {
            // 创建后网络中断可能留下同名相簿，不能仅凭名称自动接管。
            let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
            let matches = (0..<albums.count).map { albums.object(at: $0) }.filter { $0.localizedTitle == title }
            guard matches.count <= 1 else { throw Problem("存在多个「\(title)」，请先在照片中区分同名相簿。") }
            if let existing = matches.first {
                guard await confirm("发现同名相簿「\(title)」，确认将照片加入这个相簿吗？") else {
                    throw CancellationError()
                }
                return existing.localIdentifier
            }
        }
        try Task.checkCancellation()
        var identifier: String?
        try await PHPhotoLibrary.shared().performChanges {
            let change = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
            identifier = change.placeholderForCreatedAssetCollection.localIdentifier
        }
        guard let identifier, album(identifier) != nil else {
            throw Problem("无法回读新相簿，请检查照片访问权限。")
        }
        return identifier
    }

    private func members(in collection: PHAssetCollection, ids: [String]) -> Set<String> {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.predicate = NSPredicate(format: "localIdentifier IN %@", ids)
        let found = PHAsset.fetchAssets(in: collection, options: options)
        return Set((0..<found.count).map { found.object(at: $0).localIdentifier })
    }

    func add(_ ids: [String], to albumId: String) async throws {
        for offset in stride(from: 0, to: ids.count, by: 100) {
            try Task.checkCancellation()
            guard let collection = album(albumId) else { throw Problem("目标相簿不可用。") }
            let page = ids.page(at: offset, size: 100)
            let existing = members(in: collection, ids: page)
            let missing = page.filter { !existing.contains($0) }
            if missing.isEmpty { continue }
            guard collection.canPerform(.addContent) else { throw Problem("目标相簿不可写。") }
            let photos = try assets(missing)
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCollectionChangeRequest(for: collection)?.addAssets(photos as NSArray)
            }
            // 即使上一次在相簿写入成功、ACK 发出前被终止，也可以安全地再执行。
            guard let refreshed = album(albumId), members(in: refreshed, ids: page) == Set(page) else {
                throw Problem("相簿成员回读不完整，请从原任务继续同步。")
            }
        }
    }
}

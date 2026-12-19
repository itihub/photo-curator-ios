import Photos
import UIKit

/// 处理取消、同步回调及多次回调的竞争。锁只保护请求编号和唯一回执，不保护图像解码。
private final class ImageRequest: @unchecked Sendable {
    private let manager: PHCachingImageManager
    private let lock = NSLock()
    private var reply: CheckedContinuation<UIImage, Error>?
    private var requestId: PHImageRequestID?
    private var cancelled = false

    init(manager: PHCachingImageManager) { self.manager = manager }

    func load(_ asset: PHAsset) async throws -> UIImage {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if cancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                reply = continuation
                lock.unlock()

                let id = manager.requestImage(
                    for: asset, targetSize: PhotoReader.thumbnailSize, contentMode: .aspectFit,
                    options: PhotoReader.thumbnailOptions()
                ) { [self] image, info in
                    if info?[PHImageCancelledKey] as? Bool == true {
                        finish(.failure(CancellationError()))
                    } else if let error = info?[PHImageErrorKey] as? Error {
                        finish(.failure(error))
                    } else if info?[PHImageResultIsDegradedKey] as? Bool == true {
                        return
                    } else if let image {
                        finish(.success(image))
                    } else if PHPhotoLibrary.authorizationStatus(for: .readWrite) != .authorized {
                        finish(.failure(Problem("请检查照片访问权限后继续。")))
                    } else {
                        finish(.failure(PhotoInputError(localId: asset.localIdentifier,
                                                        reason: "无法读取缩略图，请检查 iCloud 原件。")))
                    }
                }
                lock.lock()
                requestId = id
                let mustCancel = cancelled
                lock.unlock()
                if mustCancel { manager.cancelImageRequest(id) }
            }
        }, onCancel: { self.cancel() })
    }

    private func finish(_ result: Result<UIImage, Error>) {
        lock.lock()
        let pending = reply
        reply = nil
        lock.unlock()
        pending?.resume(with: result)
    }

    private func cancel() {
        lock.lock()
        cancelled = true
        let id = requestId
        lock.unlock()
        if let id { manager.cancelImageRequest(id) }
        finish(.failure(CancellationError()))
    }
}

enum PhotoReader {
    static let thumbnailSize = CGSize(width: 1024, height: 1024)

    // 请求参数与预热参数完全相同，PhotoKit 才会复用缓存结果。
    static func thumbnailOptions() -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.isNetworkAccessAllowed = true
        options.isSynchronous = false
        return options
    }

    static func prepare(_ asset: PHAsset, index: Int, mode: Mode, metadata: Metadata,
                        manager: PHCachingImageManager, folder: URL, policy: PerformanceSettings) async throws -> Material {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await read(asset, index: index, mode: mode, metadata: metadata,
                                      manager: manager, folder: folder)
            } catch {
                try Task.checkCancellation()
                let photosCode = (error as? PHPhotosError)?.code
                let retryable = photosCode == .networkError || photosCode == .networkAccessRequired
                    || (error is URLError && RetryPolicy.transient(error))
                guard retryable, attempt < policy.maxRetries else { throw error }
                // 导出可能留下不完整文件，PhotoKit 不能覆写同名文件。
                for suffix in ["img", "mov"] {
                    let file = folder.appendingPathComponent("\(index).\(suffix)")
                    try? FileManager.default.removeItem(at: file)
                }
                attempt += 1
                try await NetworkGate.wait(wifiOnly: policy.wifiOnly, seconds: 120)
                try await Task.sleep(for: .seconds(RetryPolicy.delay(attempt)))
            }
        }
    }

    private static func read(_ asset: PHAsset, index: Int, mode: Mode, metadata: Metadata,
                             manager: PHCachingImageManager, folder: URL) async throws -> Material {
        do {
            if mode == .quick || asset.mediaSubtypes.contains(.photoScreenshot) {
                let image = try await ImageRequest(manager: manager).load(asset)
                try Task.checkCancellation()
                let jpeg = try autoreleasepool { try thumbnail(image, id: asset.localIdentifier) }
                return Material(metadata: metadata, jpeg: jpeg)
            }

            let resources = PHAssetResource.assetResources(for: asset)
            let still = folder.appendingPathComponent("\(index).img")
            try await export(resources, id: asset.localIdentifier, type: .photo, to: still, limit: 32)
            var video: URL?
            if mode == .live && asset.mediaSubtypes.contains(.photoLive) {
                let movie = folder.appendingPathComponent("\(index).mov")
                try await export(resources, id: asset.localIdentifier, type: .pairedVideo, to: movie, limit: 64)
                video = movie
            }
            return Material(metadata: metadata, still: still, video: video)
        } catch let error as PHPhotosError {
            // 只隔离确定属于素材的错误。无网络、存储空间不足、图库不可用等情况交给任务层。
            switch error.code {
            case .missingResource, .invalidResource, .identifierNotFound, .requestNotSupportedForAsset:
                guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw error }
                throw PhotoInputError(localId: asset.localIdentifier, reason: "原始资源不可用或格式不受支持。")
            case .userCancelled:
                throw CancellationError()
            default:
                throw error
            }
        }
    }

    private static func thumbnail(_ image: UIImage, id: String) throws -> Data {
        guard min(image.size.width, image.size.height) > 0 else {
            throw PhotoInputError(localId: id, reason: "缩略图的像素尺寸无效。")
        }
        // 重新渲染校正方向、去掉 EXIF，并避免 Retina 屏幕产生 3 倍像素。
        let scale = min(1, 1024 / max(image.size.width, image.size.height))
        let size = CGSize(width: max(1, (image.size.width * scale).rounded()),
                          height: max(1, (image.size.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let data = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.9) { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard !data.isEmpty, data.count <= 2 * 1024 * 1024 else {
            throw PhotoInputError(localId: id, reason: "缩略图为空或超过 2 MiB。")
        }
        return data
    }

    private static func export(_ resources: [PHAssetResource], id: String, type: PHAssetResourceType,
                               to url: URL, limit: Int) async throws {
        try Task.checkCancellation()
        guard let resource = resources.first(where: { $0.type == type }) else {
            throw PhotoInputError(localId: id, reason: "缺少原始主图或配对视频，请确认原件已下载。")
        }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        // 此接口没有取消句柄。让系统结束写入再释放临时目录。
        try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options)
        try Task.checkCancellation()
        let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes > 0, bytes <= limit * 1024 * 1024 else {
            throw PhotoInputError(localId: id, reason: "原始素材为空或超过 \(limit) MiB，可尝试快速分析。")
        }
    }
}

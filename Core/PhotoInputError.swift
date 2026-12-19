import Foundation

/// 仅表示单张素材的问题。权限、网络中断和磁盘不足应暂停当前任务，不得逐张上报失败。
struct PhotoInputError: LocalizedError {
    let localId: String
    let reason: String

    var errorDescription: String? { "照片 \(localId.prefix(8)) · \(reason)" }
}

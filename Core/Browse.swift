import Foundation

struct TaskOutput: Decodable, Identifiable {
    let category, slug, coverId: String
    let total, synced: Int
    var id: String { slug }
}

struct GalleryPage: Decodable {
    let items: [GalleryItem]
    let next: Int?
}

struct GalleryItem: Decodable, Identifiable {
    let localId, batchId, batchStatus: String
    let position: Int
    let failureReason, decision: String?
    let received: Int?
    var id: String { "\(batchId)/\(position)" }

    var badge: String? {
        if failureReason != nil { return "异常" }
        if received == 0 { return "待传" }
        if decision == "REVIEW" { return "复核" }
        if decision == nil { return phaseLabel(batchStatus) }
        return nil
    }
}

struct PhotoReport: Decodable {
    struct Sample: Decodable {
        let strategy, status: String
        let declaredFrames, usableFrames: Int
        let selectedIndices: [Int]
        let reason: String?
    }
    let localId, batchStatus: String
    let analysisMode: Mode
    let takenAt: Double
    let width, height: Int
    let failureReason, decision, targetAlbum: String?
    let brightness, nativeSharpness, sharpnessScore, localSharpness, aestheticScore: Double?
    let focusSource, contentLabel: String?
    let contentScore: Double?
    let faceCount, isEyeClosed: Int?
    let clusterId, vlmCategory, vlmReason: String?
    let crossBatch: Bool?
    let sample: Sample?
}

func phaseLabel(_ status: String) -> String {
    switch status {
    case "UPLOADING": return "接收素材"
    case "QUEUED": return "排队分析"
    case "RUNNING_L1": return "视觉分析"
    case "RUNNING_L2": return "语义复核"
    case "READY": return "已发布，待同步"
    case "SYNCED": return "同步完成"
    case "FAILED": return "分析失败"
    default: return status
    }
}

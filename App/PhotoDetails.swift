import SwiftUI
import PhotosUI
import Photos

/// 网格只取小图，进入详情再读取本机高清预览和实况。离屏后取消 iCloud 请求。
struct AssetPreview: View {
    let localId: String
    var large = false
    @State private var image: UIImage?
    @State private var live: PHLivePhoto?
    @State private var unavailable = false
    @State private var requests: [PHImageRequestID] = []
    @State private var generation = UUID()

    var body: some View {
        ZStack {
            Color(.secondarySystemFill)
            if let live {
                LivePreview(photo: live)
                Image(systemName: "livephoto").padding(10).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .allowsHitTesting(false)
            } else if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: large ? .fit : .fill)
            } else if unavailable {
                VStack {
                    Image(systemName: "photo.badge.exclamationmark")
                    if large { Text("本机无法读取照片，请检查图库权限、原片和 iCloud 连接。").font(.footnote) }
                }.foregroundStyle(.secondary).padding(6)
            } else { ProgressView() }
        }
        .onAppear { load() }
        .onChange(of: localId) { _, _ in cancel(); load() }
        .onDisappear { cancel() }
    }

    private func cancel() {
        generation = UUID()
        for request in requests { PHImageManager.default().cancelImageRequest(request) }
        requests.removeAll()
        image = nil
        live = nil
    }

    private func load() {
        let token = UUID()
        generation = token
        unavailable = false
        let fetch = PHFetchOptions()
        fetch.includeAllBurstAssets = true
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localId], options: fetch).firstObject else {
            unavailable = true
            return
        }
        let manager = PHImageManager.default()
        let side: CGFloat = large ? 2048 : 384
        let size = CGSize(width: side, height: side)
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.isNetworkAccessAllowed = large
        options.resizeMode = .fast
        requests.append(manager.requestImage(for: asset, targetSize: size, contentMode: large ? .aspectFit : .aspectFill,
                                              options: options) { result, info in
            let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
            DispatchQueue.main.async {
                guard generation == token else { return }
                if let result { image = result }
                else if !degraded { unavailable = true }
            }
        })
        guard large, asset.mediaSubtypes.contains(.photoLive) else { return }
        let motion = PHLivePhotoRequestOptions()
        motion.isNetworkAccessAllowed = true
        motion.deliveryMode = .highQualityFormat
        requests.append(manager.requestLivePhoto(for: asset, targetSize: size, contentMode: .aspectFit,
                                                  options: motion) { result, _ in
            DispatchQueue.main.async {
                if generation == token, let result { live = result }
            }
        })
    }
}

private struct LivePreview: UIViewRepresentable {
    let photo: PHLivePhoto

    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .scaleAspectFit
        return view
    }

    func updateUIView(_ view: PHLivePhotoView, context: Context) {
        if view.livePhoto !== photo { view.livePhoto = photo }
    }
}

struct PhotoDetails: View {
    @EnvironmentObject var model: AppModel
    let sid: String
    let position: Int
    let localId: String
    @State private var report: PhotoReport?
    @State private var failure: String?

    var body: some View {
        List {
            Section {
                AssetPreview(localId: localId, large: true).frame(height: 340).clipped()
                    .listRowInsets(EdgeInsets())
            } footer: {
                Text("预览来自当前 iPhone 图库，实况可长按播放。下方为此批次分析时的记录。")
            }
            if let failure { Text(failure).foregroundStyle(.orange) }
            if let report {
                Section("照片信息") {
                    LabeledContent("分辨率", value: "\(report.width) × \(report.height)")
                    if report.takenAt > 0 {
                        LabeledContent("拍摄时间", value: Date(timeIntervalSince1970: report.takenAt).formatted())
                    }
                    LabeledContent("模式", value: report.analysisMode.title)
                    LabeledContent("批次", value: phaseLabel(report.batchStatus))
                    if let error = report.failureReason { Text(error).foregroundStyle(.orange) }
                    if let decision = report.decision {
                        LabeledContent("结论", value: decision == "KEEP" ? "保留" : "待人工复核")
                        LabeledContent("目标相簿", value: report.targetAlbum ?? "不加入整理相簿")
                    } else if report.failureReason == nil { Text("分析结果尚未发布，可下拉刷新。") }
                }
                if report.decision != nil {
                    if report.targetAlbum == "🤖截图" {
                        Text("截图按系统标记直接归类，跳过视觉评分和语义复核。")
                    } else {
                        Scores(report: report)
                    }
                }
            } else if failure == nil { ProgressView() }
        }
        .navigationTitle("照片详情").navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do {
            let value: PhotoReport = try await model.read("batches/\(sid)/photos/\(position)")
            guard value.localId == localId else { throw Problem("照片标识不一致。") }
            report = value
            failure = nil
        } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
}

private struct Scores: View {
    let report: PhotoReport
    private let verdicts = ["KEEP": "保留", "BLUR": "模糊", "CLOSED_EYES": "闭眼",
                            "CLUTTER": "杂物", "ALTERNATE": "连拍备选"]
    private let focus = ["FACE": "人脸", "SUBJECT": "主体", "GLOBAL": "全图"]

    private func metric(_ name: String, _ value: Double?) -> some View {
        LabeledContent(name, value: value.map { String(format: "%.2f", $0) } ?? "未检测")
    }

    var body: some View {
        Section("视觉评分") {
            metric("美学评分（满分 10）", report.aestheticScore)
            metric("平均亮度（0–255）", report.brightness)
            metric("全图清晰度", report.sharpnessScore)
            metric("原始分辨率清晰度", report.nativeSharpness)
            metric("局部清晰度", report.localSharpness)
            if let source = report.focusSource {
                LabeledContent("取样区域", value: focus[source] ?? source)
            }
            LabeledContent("人脸", value: report.faceCount.map { "\($0) 张" } ?? "未检测")
            if let closed = report.isEyeClosed, (report.faceCount ?? 0) > 0 {
                LabeledContent("疑似闭眼", value: closed == 1 ? "是" : "否")
            }
            LabeledContent("内容分类", value: report.contentLabel ?? "未检测")
            if let score = report.contentScore {
                LabeledContent("临时记录类概率", value: score.formatted(.percent.precision(.fractionLength(1))))
            }
        }
        Section("语义复核") {
            if let category = report.vlmCategory {
                LabeledContent("模型分类", value: verdicts[category] ?? category)
                if let reason = report.vlmReason { Text(reason) }
            } else { Text("未触发语义复核").foregroundStyle(.secondary) }
            if report.crossBatch == true { Text("跨批次相似照片备选") }
            if let cluster = report.clusterId { LabeledContent("连拍组", value: String(cluster.prefix(12))) }
        }
        if let sample = report.sample {
            Section("实况选帧") {
                LabeledContent("选帧策略", value: sample.strategy)
                LabeledContent("结果", value: sample.status == "still" ? "仅主图" : (sample.status == "ok" ? "正常" : "部分恢复"))
                LabeledContent("视频声明帧数", value: sample.declaredFrames > 0 ? "\(sample.declaredFrames)" : "未知")
                LabeledContent("可用帧", value: "\(sample.usableFrames)")
                if !sample.selectedIndices.isEmpty {
                    Text("选中帧（从 0 起） " + sample.selectedIndices.map { String($0) }.joined(separator: "、"))
                }
                if let reason = sample.reason { Text(reason).foregroundStyle(.secondary) }
            }
        }
    }
}

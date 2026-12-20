import SwiftUI

struct OutputList: View {
    @EnvironmentObject var model: AppModel
    let taskId: String
    @State private var outputs: [TaskOutput]?
    @State private var failure: String?

    var body: some View {
        List {
            if let failure { Text(failure).foregroundStyle(.orange) }
            if let outputs {
                if outputs.isEmpty {
                    ContentUnavailableView("暂无相簿产出", systemImage: "photo.on.rectangle",
                        description: Text("普通保留照片可以在分析批次中查看。"))
                } else {
                    Section {
                        ForEach(outputs) { album in
                            NavigationLink(value: Screen.gallery(album.category, "tasks/\(taskId)/outputs/\(album.slug)")) {
                                HStack(spacing: 14) {
                                    AssetPreview(localId: album.coverId)
                                        .frame(width: 66, height: 66).clipShape(RoundedRectangle(cornerRadius: 9))
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(album.category).font(.headline)
                                        Text("\(album.total) 张 · 已同步 \(album.synced) 张")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    } footer: {
                        Text("按本任务最新成功结果汇总，含待同步照片。手动调整系统相簿不会改写这里的分析记录。")
                    }
                }
            } else if failure == nil { ProgressView() }
        }
        .navigationTitle("任务产出相簿")
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do {
            outputs = try await model.read("tasks/\(taskId)/outputs")
            failure = nil
        } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
}

private struct BatchEvent: Decodable, Identifiable {
    let eventId: Int
    let eventType: String
    let attemptNo: Int
    let createdAt: Double
    let message: String?
    var id: Int { eventId }
    var title: String {
        ["CREATED": "创建批次", "UPLOAD_FINISHED": "素材收齐", "QUEUED": "等待分析",
         "STAGE1_STARTED": "开始视觉分析", "STAGE1_FINISHED": "完成视觉分析",
         "STAGE2_STARTED": "开始语义复核", "STAGE2_FINISHED": "完成语义复核",
         "READY": "结果已发布", "SYNCED": "已同步相簿", "FAILED": "分析失败",
         "RECOVERED": "服务重启后恢复", "RETRY": "重新入队", "MIGRATED": "保留原批次进度"][eventType] ?? eventType
    }
}

struct BatchView: View {
    @EnvironmentObject var model: AppModel
    let sid: String
    @State private var status: BatchStatus?
    @State private var failure: String?
    @State private var events: [BatchEvent] = []
    @State private var retrying = false
    @State private var revision = 0
    @State private var gridRevision = 0

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if let failure {
                    Text(failure).foregroundStyle(.orange)
                    Button("刷新") { revision += 1 }
                }
                if let status {
                    Text(status.stageLabel).font(.title3.bold())
                    ProgressView(value: Double(status.progress), total: 100)
                    Text("分析 \(status.progress)% · \(status.analysisMode.title)").font(.caption)
                    Text("共 \(status.totalCount) 张 · 已收 \(status.uploadedCount ?? 0) · 已检测 \(status.processedCount ?? 0) · 异常 \(status.failedCount ?? 0)")
                        .font(.footnote).foregroundStyle(.secondary)
                    if status.status == "FAILED" {
                        Text(status.error ?? "电脑分析失败").foregroundStyle(.red)
                        Button("从断点重试分析") {
                            retrying = true
                            Task {
                                defer { retrying = false }
                                do { try await model.retryAnalysis(sid); revision += 1 }
                                catch { failure = error.localizedDescription }
                            }
                        }.disabled(retrying)
                    }
                    if !events.isEmpty {
                        DisclosureGroup("处理记录") {
                            ForEach(events) { event in
                                VStack(alignment: .leading) {
                                    Text("\(event.title) · 第 \(event.attemptNo) 次").font(.subheadline)
                                    Text(Date(timeIntervalSince1970: event.createdAt), format: .dateTime.month().day().hour().minute().second())
                                        .font(.caption).foregroundStyle(.secondary)
                                    if let message = event.message { Text(message).font(.caption) }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    Divider()
                    Text("批次照片").font(.headline)
                    PhotoGrid(path: "batches/\(sid)/gallery").id(gridRevision)
                } else if failure == nil { ProgressView() }
            }.padding()
        }
        .navigationTitle("批次详情")
        .refreshable { revision += 1; gridRevision += 1 }
        .task(id: revision) {
            do {
                repeat {
                    let value: BatchStatus = try await model.read("batches/\(sid)/status")
                    if status?.status != value.status || events.isEmpty {
                        gridRevision += 1
                        if let history: [BatchEvent] = try? await model.read("batches/\(sid)/events") {
                            events = history
                        }
                    }
                    status = value
                    failure = nil
                    if ["FAILED", "SYNCED"].contains(value.status) { return }
                    try await Task.sleep(for: .seconds(4))
                } while !Task.isCancelled
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}

struct GalleryView: View {
    let title: String
    let path: String
    @State private var revision = 0

    var body: some View {
        ScrollView {
            LazyVStack { PhotoGrid(path: path).id(revision) }.padding(8)
        }.navigationTitle(title).refreshable { revision += 1 }
    }
}

struct PhotoGrid: View {
    @EnvironmentObject var model: AppModel
    let path: String
    @State private var items: [GalleryItem] = []
    @State private var cursor: Int? = 0
    @State private var failure: String?
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 3), count: 3)

    var body: some View {
        LazyVGrid(columns: columns, spacing: 3) {
            ForEach(items) { item in
                NavigationLink(value: Screen.photo(item.batchId, item.position, item.localId)) {
                    Color.clear.aspectRatio(1, contentMode: .fit)
                        .overlay { AssetPreview(localId: item.localId) }.clipped()
                        .overlay(alignment: .bottomLeading) {
                            if let label = item.badge {
                                Text(label).font(.caption2.bold()).padding(4)
                                    .foregroundStyle(.white).background(.black.opacity(0.62))
                            }
                        }
                }.buttonStyle(.plain)
            }
            if let failure {
                Button("重试") { self.failure = nil }.accessibilityHint(failure)
            } else if let cursor {
                ProgressView().padding().task(id: cursor) {
                    do {
                        let page: GalleryPage = try await model.read("\(path)/\(cursor)")
                        try Task.checkCancellation()
                        guard page.next != cursor else { throw Problem("照片分页位置无效。") }
                        items.append(contentsOf: page.items)
                        self.cursor = page.next
                    } catch { if !Task.isCancelled { self.failure = error.localizedDescription } }
                }
            }
        }
        if let failure { Text(failure).font(.footnote) }
    }
}

import SwiftUI

struct PreferencesView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft = PerformanceSettings()
    @State private var denied = false

    var body: some View {
        Form {
            Section("快速分析") {
                Stepper("并发读取 \(draft.quickReads) 张", value: $draft.quickReads, in: 1...8)
                Stepper("并发上传 \(draft.quickUploads) 组", value: $draft.quickUploads, in: 1...4)
                Stepper("每组 \(draft.quickGroup) 张", value: $draft.quickGroup, in: 1...20)
                Stepper("预加载 \(draft.quickPreload) 张", value: $draft.quickPreload, in: 0...80, step: 4)
            }
            Section("高清复核") {
                Stepper("并发读取 \(draft.hdReads) 张", value: $draft.hdReads, in: 1...4)
                Stepper("并发上传 \(draft.hdUploads) 张", value: $draft.hdUploads, in: 1...4)
                Stepper("预加载 \(draft.hdPreload) 张", value: $draft.hdPreload, in: 0...8)
            }
            Section {
                Stepper("并发读取 \(draft.liveReads) 张", value: $draft.liveReads, in: 1...2)
                Stepper("并发上传 \(draft.liveUploads) 张", value: $draft.liveUploads, in: 1...2)
                Stepper("预加载 \(draft.livePreload) 张", value: $draft.livePreload, in: 0...4)
            } header: { Text("实况复核") } footer: {
                Text("预加载限制同时准备的素材量，至少保留一组。并发均为 1 时串行处理。原件和视频按张传输。")
            }
            Section {
                Toggle("使用图库变更记录", isOn: $draft.incrementalHistory)
                Toggle("隔离无法处理的照片", isOn: $draft.isolateFailures)
                Stepper("提前上传 \(draft.prefetchBatches) 批", value: $draft.prefetchBatches, in: 0...2)
            } header: { Text("扫描") } footer: {
                Text("提前上传会增加电脑临时磁盘占用，仅对新执行生效。分析和相簿确认仍按顺序进行。失败素材可在执行详情中单独重试。")
            }
            Section {
                Toggle("仅使用 Wi-Fi 连接服务器", isOn: $draft.wifiOnly)
                Stepper("网络重试 \(draft.maxRetries) 次", value: $draft.maxRetries, in: 0...8)
                Stepper("轮询起始间隔 \(draft.pollSeconds, specifier: "%.1f") 秒", value: $draft.pollSeconds, in: 0.5...5, step: 0.5)
                Stepper("进度停滞 \(draft.stallSeconds / 60) 分钟提醒", value: $draft.stallSeconds, in: 60...3600, step: 60)
            } header: { Text("网络") } footer: {
                Text("服务端传输默认禁用蜂窝，iCloud 原件下载仍遵循系统设置。进度无变化时自动延长轮询间隔，最长 12 秒。")
            }
            Section {
                Toggle("允许系统后台上传", isOn: $draft.backgroundUploads)
                Toggle("允许系统安排后台处理", isOn: $draft.allowBackgroundProcessing)
                Toggle("完成和异常通知", isOn: $draft.notifications)
                Toggle("锁屏实时活动与灵动岛", isOn: $draft.liveActivity)
                    .disabled(!LiveProgress.supported)
                if !LiveProgress.supported { Text("当前安装包未包含实时活动扩展。").font(.footnote) }
            } header: { Text("后台与提醒") } footer: {
                Text("仅对信任且不重定向的服务器开启后台上传，系统可能自动跟随重定向。开启后台处理后，本机首次解锁后即使锁屏仍可读取连接密钥。iOS 仅在条件允许时恢复已封存任务，无法保证锁屏后持续扫描。")
            }
            Button("恢复默认参数") { draft = PerformanceSettings() }
        }
        .navigationTitle("性能与后台")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { draft = model.settings }
        .toolbar {
            Button("保存") {
                Task {
                    if draft.notifications {
                        let granted = await ScanNotifications.requestAccess()
                        if !granted { denied = true; draft.notifications = false }
                    }
                    model.configure(draft)
                    if !denied { dismiss() }
                }
            }
        }
        .alert("通知未授权", isPresented: $denied) {
            Button("知道了") { dismiss() }
        } message: { Text("可以在 iPhone 的通知设置中开启。其余参数已保存。") }
    }
}

struct QueueSection: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("本机队列 · \(model.queue.count)").font(.headline)
                Spacer()
                if !model.running {
                    Button("继续队列") { model.continueQueue() }.disabled(model.loading)
                }
            }
            ForEach(model.queue) { item in
                HStack {
                    VStack(alignment: .leading) {
                        Text(item.spec.name).lineLimit(1)
                        Text(item.kind.title).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.running && model.queue.first?.id == item.id {
                        Text("执行中").foregroundStyle(Color.curator).font(.caption)
                    } else {
                        Button("移出队列") { model.remove(item) }.font(.caption)
                    }
                }
            }
            Text("移出队列不会删除电脑上的任务或分析记录。").font(.caption).foregroundStyle(.secondary)
        }
        .padding().background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }
}

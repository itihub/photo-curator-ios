import SwiftUI

@main
struct PhotoCuratorApp: App {
    @UIApplicationDelegateAdaptor(CuratorAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var phase
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        WindowGroup {
            NavigationStack(path: $model.path) {
                Dashboard()
                    .navigationDestination(for: Screen.self) { screen in
                        switch screen {
                        case .settings: SettingsView()
                        case .create: ScanForm(task: nil)
                        case .detail(let id):
                            if let task = model.tasks.first(where: { $0.id == id }) {
                                ScanForm(task: task)
                            } else {
                                ContentUnavailableView("任务已失效", systemImage: "photo.stack")
                            }
                        case .history(let id): HistoryView(taskId: id)
                        case .run(let id): RunView(id: id)
                        }
                    }
            }
            .environmentObject(model)
            .tint(.curator)
            .alert("操作未完成", isPresented: Binding(
                get: { model.errorText != nil }, set: { if !$0 { model.errorText = nil } }
            )) {
                Button("知道了") { model.errorText = nil }
            } message: { Text(model.errorText ?? "") }
            .alert("确认系统相簿", isPresented: Binding(
                get: { model.question != nil }, set: { _ in }
            )) {
                Button("暂停", role: .cancel) { model.answer(false) }
                Button("确认") { model.answer(true) }
            } message: { Text(model.question?.text ?? "") }
            .task { await model.refresh() }
            .onChange(of: phase) { _, current in
                if current == .background {
                    model.answer(false)
                    BackgroundCoordinator.shared.schedule()
                }
                if current == .active && !model.running {
                    Task { await model.refresh() }
                }
            }
        }
    }
}

extension Color {
    static let curator = Color(red: 0.04, green: 0.54, blue: 0.48)
    static let deepSea = Color(red: 0.035, green: 0.19, blue: 0.22)
}

struct Dashboard: View {
    @EnvironmentObject var model: AppModel
    private var busy: Bool { model.progress != nil || model.loading }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if let progress = model.progress {
                    ProgressCard(update: progress)
                } else {
                    ServerCard()
                }
                if !model.measurements.isEmpty {
                    Text(model.measurements).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if !model.queue.isEmpty { QueueSection() }
                if let notice = model.notice {
                    HStack {
                        Text(notice).font(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                        Button { model.notice = nil } label: { Image(systemName: "xmark.circle.fill") }
                            .accessibilityLabel("关闭提示")
                    }
                }

                HStack {
                    Text("我的任务").font(.title2.bold())
                    if model.loading { ProgressView().controlSize(.small) }
                    Spacer()
                    Button { Task { await model.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(busy || model.connection == nil)
                        .accessibilityLabel("刷新任务")
                }
                if model.tasks.isEmpty && !busy {
                    ContentUnavailableView(
                        model.online ? "还没有扫描任务" : "连接电脑后查看任务",
                        systemImage: "rectangle.stack.badge.plus",
                        description: Text(model.online ? "建议先选几张照片测试，再扫描全图库。" : "任务与执行进度由局域网内的服务器保存。")
                    )
                }
                ForEach(model.tasks) { task in
                    NavigationLink(value: Screen.detail(task.id)) {
                        TaskCard(task: task)
                    }
                    .buttonStyle(.plain)
                    .disabled(model.loading || model.stopping || !model.online)
                }
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .refreshable { await model.refresh() }
        .navigationTitle("照片整理")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink(value: Screen.settings) {
                    Image(systemName: "gearshape").accessibilityLabel("连接设置")
                }.disabled(busy)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if model.online {
                NavigationLink(value: Screen.create) {
                    Label(model.running ? "新建任务并排队" : "新建扫描任务", systemImage: "plus").font(.headline)
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent).disabled(model.loading || model.stopping)
                .padding().background(.ultraThinMaterial)
            }
        }
    }
}

struct ServerCard: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image("Logo").resizable().frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.online ? "服务器已连接" : "连接整理服务器").font(.headline)
                    Text(model.connection?.address ?? "让 iPhone 与电脑加入同一局域网")
                        .font(.caption).foregroundStyle(.white.opacity(0.78))
                }
                Spacer()
                Circle().fill(model.online ? Color.mint : .orange).frame(width: 9, height: 9)
            }
            if model.online {
                let active = model.tasks.filter { $0.active != nil }.count
                HStack(alignment: .firstTextBaseline) {
                    Text("\(active)").font(.system(size: 36, weight: .semibold, design: .rounded))
                    Text("待继续").font(.subheadline)
                    Spacer()
                    Text("共 \(model.tasks.count) 个任务").font(.subheadline)
                }
            } else {
                NavigationLink(value: Screen.settings) {
                    Label("设置连接", systemImage: "network")
                }
                .buttonStyle(.bordered).tint(.white).disabled(model.loading)
            }
        }
        .foregroundStyle(.white).padding(20)
        .background(LinearGradient(colors: [.deepSea, Color(red: 0.025, green: 0.37, blue: 0.34)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 22))
    }
}

struct TaskCard: View {
    let task: ScanTask

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(task.name).font(.headline).lineLimit(2)
                Spacer()
                Text(task.latest?.phase ?? "未开始").font(.caption.bold())
                    .foregroundStyle(Color.curator)
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(Color.curator.opacity(0.1), in: Capsule())
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            Text("\(task.scope.title) · \(task.analysisMode.title) · 每批 \(task.batchSize) 张")
                .font(.subheadline).foregroundStyle(.secondary)
            if let run = task.latest {
                let done = run.needsSelection ? run.received : run.synced + run.skipped + run.failed
                ProgressView(value: Double(done), total: Double(max(1, run.expected)))
                HStack {
                    Text(run.needsSelection ? "清单已接收 \(run.received) 张" : "同步 \(run.synced) · 跳过 \(run.skipped) · 异常 \(run.failed)")
                    Spacer()
                    Text("共 \(run.expected) 张")
                }.font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding().background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }
}

struct ProgressCard: View {
    @EnvironmentObject var model: AppModel
    let update: ProgressUpdate

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label(update.title, systemImage: "photo.stack").font(.headline)
            if update.total > 0 {
                ProgressView(value: Double(update.done), total: Double(update.total)).tint(.mint)
                Text("\(update.detail) · \(update.done) / \(update.total)").monospacedDigit()
            } else {
                HStack { ProgressView().tint(.white); Text(update.detail) }
            }
            if update.speed > 0 {
                Text(String(format: "有效上传速度 %.2f MiB/s", update.speed / 1_048_576)).font(.caption.monospacedDigit())
            }
            if update.stalled {
                Text("分析进度长时间没有变化，仍在等待。请检查电脑上的服务。").bold()
            }
            Text("建议保持前台。暂停后，电脑继续处理已提交的批次。").font(.caption)
            Button(model.stopping ? "等待当前操作结束…" : "暂停本机任务") { model.pause() }
                .buttonStyle(.bordered).tint(.white).disabled(model.stopping)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.white).padding(20).background(Color.deepSea, in: RoundedRectangle(cornerRadius: 22))
    }
}

import SwiftUI

@main
struct PhotoCuratorApp: App {
    @UIApplicationDelegateAdaptor(CuratorAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var phase
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        WindowGroup {
            TabView(selection: $model.tab) {
                NavigationStack(path: $model.homePath) {
                    Dashboard().navigationDestination(for: Screen.self) { Destination(screen: $0) }
                }
                .tabItem { Label("首页", systemImage: "house") }.tag(AppTab.home)
                NavigationStack(path: $model.path) {
                    TaskList().navigationDestination(for: Screen.self) { Destination(screen: $0) }
                }
                .tabItem { Label("我的任务", systemImage: "list.bullet.rectangle") }.tag(AppTab.tasks)
                NavigationStack { SettingsView() }
                    .tabItem { Label("设置", systemImage: "gearshape") }.tag(AppTab.settings)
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
            .task(id: phase == .background) {
                if phase != .background { await model.observeRuns() }
            }
            .onChange(of: phase) { _, current in
                if current == .background {
                    model.answer(false)
                    model.cancelConnectionTest()
                    BackgroundCoordinator.shared.schedule()
                }
            }
        }
    }
}

extension Color {
    static let curator = Color(red: 0.04, green: 0.54, blue: 0.48)
    static let deepSea = Color(red: 0.035, green: 0.19, blue: 0.22)
}

struct Destination: View {
    @EnvironmentObject var model: AppModel
    let screen: Screen

    @ViewBuilder var body: some View {
        switch screen {
        case .create: ScanForm(task: nil)
        case .detail(let id):
            if let task = model.tasks.first(where: { $0.id == id }) {
                ScanForm(task: task)
            } else { ContentUnavailableView("任务已失效", systemImage: "photo.stack") }
        case .history(let id): HistoryView(taskId: id)
        case .run(let id): RunView(id: id)
        case .outputs(let id): OutputList(taskId: id)
        case .batch(let sid): BatchView(sid: sid)
        case .gallery(let title, let path): GalleryView(title: title, path: path)
        case .photo(let sid, let position, let localId): PhotoDetails(sid: sid, position: position, localId: localId)
        }
    }
}

struct TaskList: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                if model.tasks.isEmpty {
                    ContentUnavailableView(model.online ? "还没有扫描任务" : "连接电脑后查看任务",
                                           systemImage: "photo.stack")
                }
                ForEach(model.tasks) { task in
                    NavigationLink(value: Screen.detail(task.id)) { TaskCard(task: task) }
                        .buttonStyle(.plain)
                }
            }.padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("我的任务")
        .refreshable { await model.refresh() }
        .toolbar {
            NavigationLink(value: Screen.create) { Label("新建任务", systemImage: "plus") }
                .disabled(!model.online || model.loading)
        }
    }
}

struct Dashboard: View {
    @EnvironmentObject var model: AppModel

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

                if !model.syncErrors.isEmpty {
                    Button("有相簿等待处理，前往我的任务") { model.tab = .tasks }.foregroundStyle(.orange)
                }
                if let item = model.queue.first, let task = model.tasks.first(where: item.matches) {
                    NavigationLink(value: Screen.detail(task.id)) { TaskCard(task: task) }
                        .buttonStyle(.plain)
                }
                Button {
                    model.tab = .tasks
                } label: {
                    HStack {
                        Label("查看我的任务", systemImage: "list.bullet.rectangle")
                        Spacer()
                        Text("\(model.tasks.count)").monospacedDigit()
                        Image(systemName: "chevron.right")
                    }
                }
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .refreshable { await model.refresh() }
        .navigationTitle("照片整理")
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
    private var connectionTitle: String {
        if model.refreshing { return "正在检查连接…" }
        if model.online { return "服务器已连接" }
        return model.connection == nil ? "连接整理服务器" : "服务器未连接"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image("Logo").resizable().frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 4) {
                    Text(connectionTitle).font(.headline)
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
                    Text("未完成").font(.subheadline)
                    Spacer()
                    Text("共 \(model.tasks.count) 个任务").font(.subheadline)
                }
            } else {
                Button { model.tab = .settings } label: {
                    Label("设置连接", systemImage: "network")
                }
                .buttonStyle(.bordered).tint(.white)
            }
        }
        .foregroundStyle(.white).padding(20)
        .background(LinearGradient(colors: [.deepSea, Color(red: 0.025, green: 0.37, blue: 0.34)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 22))
    }
}

struct TaskCard: View {
    @EnvironmentObject var model: AppModel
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
                RunProgress(run: run)
                if let issue = model.syncErrors[run.id] {
                    Text("相簿同步待处理 · " + issue).font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .padding().background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }
}

struct RunProgress: View {
    let run: Run
    private func line(_ label: String, _ done: Int, _ total: Int, _ color: Color, _ status: String = "") -> some View {
        HStack {
            Text(label)
            ProgressView(value: Double(done), total: Double(max(1, total))).tint(color)
            if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
            Text("\(done) / \(total)").monospacedDigit()
        }.font(.caption)
    }

    var body: some View {
        if run.needsSelection {
            line("清单", run.received, run.expected, .curator)
        } else {
            let total = max(0, run.uploadTotal - run.failed)
            if total > 0 {
                line("上传", run.uploaded, total, .curator, run.uploadStatus.title)
                line("分析", run.analyzed, total, .indigo, run.analysisStatus.title)
                line("同步", run.synced, total, .orange, run.syncStatus.title)
            } else {
                Text(run.failed > 0 ? "待传照片均已隔离" : "本次没有待处理照片").font(.subheadline)
            }
            Text("清单 \(run.expected) · 跳过 \(run.skipped) · 异常 \(run.failed)")
                .font(.caption).foregroundStyle(.secondary)
        }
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
            Button(model.stopping ? "等待当前操作结束…" : "暂停上传") { model.pause() }
                .buttonStyle(.bordered).tint(.white).disabled(model.stopping)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.white).padding(20).background(Color.deepSea, in: RoundedRectangle(cornerRadius: 22))
    }
}

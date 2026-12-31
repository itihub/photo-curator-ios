import SwiftUI
import PhotosUI
import Photos

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var address = ""
    @State private var key = ""
    @State private var device = ""
    @State private var editingID = false
    @State private var initialized = false

    var body: some View {
        Form {
            Section {
                TextField("http://192.168.1.10:8000", text: $address)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("API Key", text: $key).textInputAutocapitalization(.never).autocorrectionDisabled()
            } header: { Text("局域网服务器") } footer: {
                Text("填写根地址。原地址可留空密钥，换地址需重新输入 API Key。HTTP 将明文传输照片和密钥，请仅连接可信的本地网络。")
            }
            .disabled(model.testingConnection)
            DiscoverySection(address: $address, key: $key)
                .disabled(model.testingConnection)
            Section {
                NavigationLink("性能与后台") { PreferencesView() }
                    .disabled(model.loading || model.running || model.syncing != nil)
            }
            Section {
                Text(device).font(.footnote.monospaced()).textSelection(.enabled)
                Toggle("恢复原设备标识", isOn: $editingID)
                if editingID {
                    TextField("原设备 UUID", text: $device)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
            } header: { Text("本机标识") } footer: {
                Text("长按复制并留存 UUID。仅在同一台手机恢复历史任务时修改。请勿同时运行两个客户端。")
            }
            .disabled(model.testingConnection)
            Section {
                if model.testingConnection {
                    HStack {
                        ProgressView()
                        Text("正在测试连接…")
                        Spacer()
                        Button("取消测试", role: .cancel) { model.cancelConnectionTest() }
                            .buttonStyle(.borderless)
                    }
                } else {
                    Button("测试连接并保存") {
                        let secret = key
                        key = ""
                        Task { await model.connect(address: address, key: secret, device: device) }
                    }
                    .disabled(address.isEmpty || model.running || model.syncing != nil)
                }
            } footer: {
                if model.running {
                    Text("请先在首页暂停上传，或等上传完成后再切换服务器。")
                } else if model.syncing != nil {
                    Text("正在同步相簿，完成后即可切换服务器。")
                }
            }
        }
        .navigationTitle("连接设置")
        .onAppear {
            guard !initialized else { return }
            initialized = true
            address = model.connection?.address ?? ""
            device = model.connection?.device ?? model.initialDevice
        }
        .onChange(of: editingID) { _, enabled in
            if !enabled { device = model.connection?.device ?? model.initialDevice }
        }
    }
}

struct ScanForm: View {
    @EnvironmentObject var model: AppModel
    let task: ScanTask?
    @State private var draft = TaskSpec()
    // 此选择只用于已完成的任务。新任务固定全量，恢复时沿用原执行类型。
    @State private var kind: RunKind = .incremental
    @State private var selection: [PhotosPickerItem] = []
    @State private var confirming = false
    private var spec: TaskSpec { task?.spec ?? draft }
    private var effectiveMode: Mode { task?.active?.analysisMode ?? spec.analysisMode }
    private var needsPhotos: Bool { task?.active?.needsSelection ?? true }
    private var mustPick: Bool { spec.scope == .pick && needsPhotos }
    private var name: String { spec.name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var submitTitle: String {
        if let task, model.queued(task) { return "已在本机队列" }
        if model.running || !model.queue.isEmpty { return "加入本机队列" }
        if task?.active != nil { return "继续执行" }
        if task?.latest == nil { return "开始扫描" }
        return kind == .incremental ? "开始增量扫描" : "重新全量分析"
    }

    var body: some View {
        Form {
            if let task {
                Section("任务设置") {
                    LabeledContent("名称", value: task.name)
                    LabeledContent("范围", value: task.scope.title)
                    LabeledContent("模式", value: task.analysisMode.title)
                    LabeledContent("每批上限", value: "\(task.batchSize) 张")
                    LabeledContent("任务标识", value: String(task.id.prefix(8)))
                }
                Section {
                    NavigationLink("任务产出相簿", value: Screen.outputs(task.id))
                }
                if let run = task.latest {
                    RunSummary(run: run)
                    Section {
                        NavigationLink("分析批次 · \(run.batchCount)", value: Screen.run(run.id))
                        if let error = model.syncErrors[run.id] {
                            Text(error).foregroundStyle(.orange)
                            Button("重试相簿同步") { model.retrySync(run.id) }
                        } else if model.syncing == run.id {
                            Label("正在同步系统相簿", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    if run.failed > 0 { FailureSection(run: run) }
                    Section {
                        NavigationLink("执行历史", value: Screen.history(task.id))
                        if task.active == nil {
                            Picker("本次执行", selection: $kind) {
                                Text("仅新增和修改").tag(RunKind.incremental)
                                Text("重新全量").tag(RunKind.full)
                            }
                        }
                    }
                }
            } else {
                Section("任务与范围") {
                    TextField("任务名称，最多 60 个字符", text: $draft.name)
                    Picker("照片范围", selection: $draft.scope) {
                        Text("手动选图").tag(Scope.pick)
                        Text("全部可见照片").tag(Scope.all)
                    }
                }
                Section("分析方式") {
                    Picker("模式", selection: $draft.analysisMode) {
                        ForEach(Mode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
                    }.pickerStyle(.segmented)
                    Text(spec.analysisMode.hint).font(.footnote).foregroundStyle(.secondary)
                    Text("批次由电脑按配置自动划分。").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if task?.active?.uploadFinished != true {
                Section {
                    if task?.active?.needsSelection == true {
                        Text("将核对上次清单。照片内容或顺序未变时从断点继续，变化时重新提交清单。").foregroundStyle(.orange)
                    }
                    if mustPick {
                        PhotosPicker(selection: $selection, maxSelectionCount: nil, matching: .images,
                                     photoLibrary: .shared()) {
                            Label(selection.isEmpty ? "选择照片" : "已选择 \(selection.count) 张", systemImage: "photo.on.rectangle")
                        }
                    }
                    Button(submitTitle) { confirming = true }
                        .disabled(model.stopping || (task.map { model.queued($0) } ?? false) || name.isEmpty || name.unicodeScalars.count > 60 || (mustPick && selection.isEmpty))
                } footer: {
                    Text("截图只传缩略图。每批分析完成后会将照片添加到任务专属相簿，保留原片。电脑默认单独保留异常素材 7 天，可能包含位置和音频。运行时请保持 App 在前台。")
                }
            }
        }
        .navigationTitle(task == nil ? "新建任务" : "任务详情")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(submitTitle, isPresented: $confirming, titleVisibility: .visible) {
            Button(submitTitle) { start() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("\(name) · \(spec.scope.title) · \(effectiveMode.title)\n\(model.connection?.address ?? "")\n\(effectiveMode.hint)\n将提交照片清单和所需素材，并自动写入系统相簿。")
        }
    }

    private func start() {
        let ids = mustPick ? selection.compactMap(\.itemIdentifier) : []
        guard !mustPick || ids.count == selection.count else {
            model.errorText = "无法获取部分照片标识，请在设置中授权照片访问并重新选择。"
            return
        }
        var value = spec
        value.name = name
        let runKind = task?.active?.kind ?? (task?.latest == nil ? .full : kind)
        model.start(ScanPlan(spec: value, existing: task, kind: runKind, selected: ids))
    }
}

struct RunSummary: View {
    let run: Run
    var body: some View {
        Section(run.kind.title) {
            LabeledContent("状态", value: run.phase)
            LabeledContent("清单", value: "\(run.received) / \(run.expected)")
            LabeledContent("已跳过", value: "\(run.skipped)")
            LabeledContent("上传", value: "\(run.uploadStatus.title) · \(run.uploaded) 张")
            LabeledContent("分析", value: "\(run.analysisStatus.title) · \(run.analyzed) 张")
            LabeledContent("相簿同步", value: "\(run.syncStatus.title) · \(run.synced) 张")
            LabeledContent("异常隔离", value: "\(run.failed)")
            if let analysis = run.analysisBatch, let number = analysis.number {
                LabeledContent("电脑分析", value: "第 \(number) 批 · \(phaseLabel(analysis.status))")
            }
            LabeledContent("等待同步", value: "\(run.readyBatches ?? 0) 批")
            if let issue = run.analysisError { Text("分析异常 · " + issue).foregroundStyle(.red) }
            if let links = run.crossBatchCount {
                LabeledContent("跨批连拍备选", value: "\(links) 张")
            }
            if let batch = run.currentBatch, let number = batch.number {
                LabeledContent("最早未同步批次", value: "\(number) / \(run.batchCount)")
                LabeledContent("该批状态", value: phaseLabel(batch.status))
            }
        }
    }
}

struct HistoryView: View {
    @EnvironmentObject var model: AppModel
    let taskId: String
    @State private var runs: [Run]?

    var body: some View {
        List {
            if let runs {
                ForEach(runs) { run in
                    NavigationLink(value: Screen.run(run.id)) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("\(run.kind.title) · \(run.phase)")
                            Text(Date(timeIntervalSince1970: run.createdAt).formatted())
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } else { ProgressView() }
        }
        .navigationTitle("执行历史")
        .task {
            do { runs = try await model.history(taskId) }
            catch { if !Task.isCancelled { runs = []; model.errorText = error.localizedDescription } }
        }
    }
}

struct RunView: View {
    @EnvironmentObject var model: AppModel
    let id: String
    @State private var run: Run?
    @State private var failure: String?

    var body: some View {
        List {
            if let run {
                RunSummary(run: run)
                if run.failed > 0 { FailureSection(run: run) }
                if let batches = run.batches {
                    Section("分析批次") {
                        ForEach(batches, id: \.batchId) { batch in
                            NavigationLink(value: Screen.batch(batch.batchId)) {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("第 \(batch.number ?? 0) 批 · \(phaseLabel(batch.status))")
                                    Text("已收 \(batch.uploadedCount) / \(batch.totalCount) · 已检测 \(batch.processedCount ?? 0) · 异常 \(batch.failedCount)")
                                        .font(.caption).foregroundStyle(.secondary)
                                    if let error = batch.error { Text(error).foregroundStyle(.red) }
                                }
                            }
                        }
                    }
                }
                if let albums = run.albums, !albums.isEmpty {
                    Section("相簿分类") {
                        ForEach(albums.keys.sorted(), id: \.self) { name in
                            LabeledContent(name, value: "\(albums[name] ?? 0) 张")
                        }
                    }
                }
            } else if let failure { Text(failure) }
            else { ProgressView() }
        }
        .navigationTitle("执行详情")
        .task {
            do {
                repeat {
                    let latest = try await model.details(id)
                    run = latest
                    if latest.state == "COMPLETED" { break }
                    try await Task.sleep(for: .seconds(5))
                } while !Task.isCancelled
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}

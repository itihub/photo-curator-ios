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
                Text("填写根地址。当前地址留空密钥可沿用已保存的密钥。HTTP 将明文传输照片和密钥，请仅连接可信的本地网络。")
            }
            DiscoverySection(address: $address, key: $key)
            Section {
                NavigationLink("性能与后台") { PreferencesView() }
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
            Section {
                Button {
                    Task {
                        await model.connect(address: address, key: key, device: device)
                        key = ""
                    }
                } label: {
                    HStack {
                        Text("测试连接并保存")
                        if model.loading { Spacer(); ProgressView() }
                    }
                }.disabled(address.isEmpty)
            }
        }
        .disabled(model.loading)
        .navigationBarBackButtonHidden(model.loading)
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
                if let run = task.latest {
                    RunSummary(run: run)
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
                    Picker("每批上限", selection: $draft.batchSize) {
                        ForEach([100, 500, 1000], id: \.self) { size in Text("\(size) 张").tag(size) }
                    }
                }
            }
            Section {
                if task?.active?.needsSelection == true {
                    Text("上次清单未封存，本次将重新选取照片并替换草稿。").foregroundStyle(.orange)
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
                Text("截图只传缩略图。每批分析完成后会将照片添加到任务专属相簿，保留原片。运行时请保持 App 在前台。")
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
            LabeledContent("已上传", value: "\(run.uploaded)")
            LabeledContent("已分析", value: "\(run.analyzed)")
            LabeledContent("已同步", value: "\(run.synced)")
            LabeledContent("异常隔离", value: "\(run.failed)")
            LabeledContent("预上传窗口", value: "\(run.prefetchBatches) 批")
            if let links = run.crossBatchCount {
                LabeledContent("跨批连拍备选", value: "\(links) 张")
            }
            if let batch = run.currentBatch, let number = batch.number {
                LabeledContent("当前批次", value: "\(number) / \(run.batchCount)")
                LabeledContent("本批已收", value: "\(batch.uploadedCount) / \(batch.totalCount)")
                if let error = batch.error { Text(error).foregroundStyle(.red) }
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
            do { run = try await model.details(id) }
            catch { failure = error.localizedDescription }
        }
    }
}

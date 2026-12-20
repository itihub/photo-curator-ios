import SwiftUI

struct FailureSection: View {
    @EnvironmentObject var model: AppModel
    let run: Run
    @State private var items: [FailureItem]?
    @State private var selected = Set<String>()
    @State private var quick = false
    @State private var reuse = false
    @State private var confirm = false
    @State private var error: String?

    var body: some View {
        Section {
            if let task = model.tasks.first(where: { $0.id == run.taskId }) {
                if task.active != nil || model.queued(task) {
                    Text("请先完成此任务正在进行的执行。")
                } else if let items, !items.isEmpty {
                    if task.analysisMode != .quick {
                        Toggle("改用快速分析", isOn: $quick)
                    }
                    if !quick && run.analysisMode == task.analysisMode &&
                        items.contains(where: { $0.retained == true && $0.failureStage == "STAGE1" }) {
                        Toggle("优先复用电脑保留的原件", isOn: $reuse)
                        Text("适合修复解码问题后重试。过期或缺失时从手机补传。").font(.footnote)
                    }
                    Button(selected.isEmpty ? "重试全部 \(items.count) 张" : "只重试选中的 \(selected.count) 张") {
                        confirm = true
                    }.confirmationDialog("将使用\(quick ? Mode.quick.title : task.analysisMode.title)创建独立重试记录，已成功照片不会重复提交。",
                                         isPresented: $confirm, titleVisibility: .visible) {
                        Button("确认重试") {
                            let retry = RetrySelection(runId: run.id, localIds: selected.isEmpty ? nil : Array(selected), quick: quick, reuseFailedMedia: reuse && !quick && run.analysisMode == task.analysisMode)
                            model.start(ScanPlan(spec: task.spec, existing: task, kind: .retry, selected: [], retry: retry))
                        }
                        Button("取消", role: .cancel) {}
                    }
                }
            }
            if let items {
                ForEach(items) { item in
                    Button {
                        if !selected.insert(item.id).inserted { selected.remove(item.id) }
                    } label: {
                        HStack {
                            Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                            VStack(alignment: .leading) {
                                Text(String(item.localId.prefix(16))).font(.caption.monospaced())
                                if item.retained == true {
                                    Text("电脑已保留副本").font(.caption).foregroundStyle(.secondary)
                                }
                                Text(item.reason).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } else if let error { Text(error) }
            else { ProgressView() }
        } header: {
            Text("本次异常 · \(run.failed) 张")
        } footer: {
            Text("这些素材已跳过，未计入成功数。可选择部分重试，或保留原记录。")
        }
        .task(id: "\(run.id)-\(run.failed)") {
            do { items = try await model.failures(run.id) }
            catch { self.error = error.localizedDescription }
        }
    }
}

import ActivityKit
import UIKit

/// 只在前台发起实时活动。活动被系统拒绝、过期或被用户关闭时，不影响扫描。
@MainActor
final class LiveProgress {
    static var supported: Bool {
        guard let plugins = Bundle.main.builtInPlugInsURL else { return false }
        return FileManager.default.fileExists(atPath: plugins.appendingPathComponent("ProgressExtension.appex").path)
    }

    private typealias State = CuratorActivity.ContentState
    private var current: Activity<CuratorActivity>?
    private var updateTask: Task<Void, Never>?
    private var sent = Date.distantPast
    private var last: State?

    func start() {
        guard Self.supported, current == nil, UIApplication.shared.applicationState == .active,
              ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        // 上次进程被系统终止可能留下过期活动，此时关闭旧记录。
        for old in Activity<CuratorActivity>.activities {
            Task { await old.end(nil, dismissalPolicy: .immediate) }
        }
        let state = State(phase: "准备扫描", percent: nil, stalled: false)
        current = try? Activity.request(
            attributes: CuratorActivity(), content: content(state), pushType: nil
        )
        sent = .distantPast
        last = state
    }

    private func content(_ state: State) -> ActivityContent<State> {
        ActivityContent(state: state, staleDate: Date().addingTimeInterval(180))
    }

    func update(_ value: ProgressUpdate) {
        guard let current else { return }
        let phase: String
        switch value.stage {
        case "清单": phase = "建立照片清单"
        case "上传": phase = "上传素材"
        case "分析": phase = "电脑分析中"
        case "同步": phase = "同步相簿"
        default: phase = "整理照片"
        }
        let percent = value.total > 0 ? Int(100 * min(1, max(0, Double(value.done) / Double(value.total)))) : nil
        let state = State(phase: phase, percent: percent, stalled: value.stalled)
        guard state != last || Date().timeIntervalSince(sent) > 90 else { return }
        last = state

        // 上传并发回执可能密集到达，合并到最近一次状态，每两秒最多推送一次。
        updateTask?.cancel()
        let delay = max(0, 2 - Date().timeIntervalSince(sent))
        updateTask = Task {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            sent = Date()
            await current.update(content(state))
        }
    }

    func end(_ message: String) async {
        guard let activity = current else { return }
        current = nil
        updateTask?.cancel()
        let pending = updateTask
        updateTask = nil
        await pending?.value
        let complete = message.hasPrefix("已完成") || message == "完成"
        let paused = message.hasPrefix("已暂停") || message.hasPrefix("本机已暂停")
        let title = complete ? "上传完成" : (paused ? "本机已暂停" : "本次上传已停止")
        let state = State(phase: title, percent: complete ? 100 : nil, stalled: false)
        await activity.end(content(state), dismissalPolicy: .after(Date().addingTimeInterval(20)))
    }
}

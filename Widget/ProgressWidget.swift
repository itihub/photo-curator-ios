import ActivityKit
import SwiftUI
import WidgetKit

/// 按当前阶段显示进度。系统挂起 App 后以过期提示代替长时间不变的百分比。
@main
struct ProgressWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CuratorActivity.self) { context in
            HStack(spacing: 14) {
                Image(systemName: "photo.stack.fill")
                    .font(.title2).foregroundStyle(.mint)
                ProgressLine(state: context.state, stale: context.isStale)
            }
            .padding()
            .foregroundStyle(.white)
            .activityBackgroundTint(Color(red: 0.035, green: 0.19, blue: 0.22))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("照片整理", systemImage: "photo.stack.fill").foregroundStyle(.mint)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ProgressLine(state: context.state, stale: context.isStale)
                        .padding(.horizontal, 6)
                }
            } compactLeading: {
                Image(systemName: "photo.stack.fill").foregroundStyle(.mint)
            } compactTrailing: {
                if let percent = context.state.percent, !context.isStale {
                    Text("\(percent)%").font(.caption2.monospacedDigit())
                } else {
                    Image(systemName: "clock")
                }
            } minimal: {
                Image(systemName: "photo.stack.fill").foregroundStyle(.mint)
            }
            .keylineTint(.mint)
        }
    }
}

private struct ProgressLine: View {
    let state: CuratorActivity.ContentState
    let stale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(stale ? "打开应用查看最新进度" : state.phase).font(.subheadline.bold())
                Spacer()
                if let percent = state.percent, !stale {
                    Text("\(percent)%").font(.subheadline.monospacedDigit())
                }
            }
            if let percent = state.percent, !stale {
                ProgressView(value: Double(percent), total: 100).tint(.mint)
            }
            if state.stalled && !stale {
                Text("进度长时间未变化，请检查电脑状态。").font(.caption)
            }
        }
    }
}

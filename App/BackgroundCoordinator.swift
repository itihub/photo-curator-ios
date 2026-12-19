import BackgroundTasks
import UIKit
import UserNotifications
import Photos

/// 只接续用户确认且已经封存的任务。系统决定调度时间，任务到期则停止本地工作并保留断点。
@MainActor
final class BackgroundCoordinator {
    static let shared = BackgroundCoordinator()
    private let identifier = (Bundle.main.bundleIdentifier ?? "PhotoCurator") + ".scan"

    func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            Task { @MainActor in
                let controller = BackgroundCoordinator.shared
                let model = AppModel.shared
                guard model.backgroundEligible else {
                    task.setTaskCompleted(success: false)
                    return
                }
                if !model.running { model.continueQueue(background: true) }
                let scan = model.currentWork
                task.expirationHandler = {
                    Task { @MainActor in
                        if UIApplication.shared.applicationState == .background { scan?.cancel() }
                    }
                }
                await scan?.value
                task.setTaskCompleted(success: model.queue.isEmpty)
                controller.schedule()
            }
        }
    }

    func schedule() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        let model = AppModel.shared
        guard model.backgroundEligible else { return }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60)
        do { try BGTaskScheduler.shared.submit(request) }
        catch { model.notice = "系统暂时无法安排后台处理，请保持前台运行。" }
    }
}

enum ScanNotifications {
    static func requestAccess() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true
    }

    static func deliver(_ text: String) async {
        let content = UNMutableNotificationContent()
        content.title = "照片整理"
        content.body = text
        content.sound = .default
        let request = UNNotificationRequest(identifier: "scan.state", content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }
}

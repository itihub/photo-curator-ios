import Foundation
#if canImport(Network)
import Network
#endif

/// 仅在网络故障后或需要限制网络类型时等待。连续离线期间不消耗重试次数。
enum NetworkGate {
    static func wait(wifiOnly: Bool, seconds: Int) async throws {
        #if canImport(Network)
        let monitor = wifiOnly ? NWPathMonitor(requiredInterfaceType: .wifi) : NWPathMonitor()
        let (events, channel) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        monitor.pathUpdateHandler = { path in
            if path.status == .satisfied { channel.yield(true) }
        }
        monitor.start(queue: DispatchQueue(label: "PhotoCurator.network"))
        let timeout = Task {
            try await Task.sleep(for: .seconds(seconds))
            channel.finish()
        }
        defer {
            timeout.cancel()
            monitor.cancel()
        }
        for await _ in events {
            try Task.checkCancellation()
            return
        }
        try Task.checkCancellation()
        throw Problem(wifiOnly ? "等待 Wi-Fi 超时，恢复连接后可从原任务继续。" : "网络长时间不可用，请恢复连接后继续。")
        #else
        try Task.checkCancellation()
        #endif
    }
}

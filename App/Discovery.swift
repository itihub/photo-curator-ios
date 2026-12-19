import SwiftUI
import Network
import Darwin

private struct AdvertisedServer: Identifiable {
    let name, type, domain: String
    var id: String { "\(name)\n\(type)\n\(domain)" }
}

/// 发现时只浏览 Bonjour 广播。用户点选后才解析 IPv4 地址，整个过程不发送密钥。
@MainActor
private final class ServerDiscovery: NSObject, ObservableObject, NetServiceDelegate {
    @Published private(set) var servers: [AdvertisedServer] = []
    @Published private(set) var active = false
    @Published private(set) var status = ""
    @Published var candidate: String?

    private var browser: NWBrowser?
    private var resolver: NetService?

    func search() {
        stop()
        active = true
        status = "正在局域网内查找服务器…"
        let source = NWBrowser(for: .bonjour(type: "_photocurator._tcp", domain: "local."), using: .tcp)
        browser = source
        source.stateUpdateHandler = { [weak self, weak source] state in
            Task { @MainActor in
                guard let self, let source, self.browser === source else { return }
                switch state {
                case .failed:
                    self.stop()
                    self.status = "搜索失败，请检查本地网络权限后重试，或手动填写地址。"
                case .waiting:
                    self.status = "等待局域网连接，请检查 Wi-Fi 和本地网络权限。"
                case .ready:
                    self.status = "若未发现服务器，请确认电脑已开启 mDNS，或手动填写地址。"
                default: break
                }
            }
        }
        source.browseResultsChangedHandler = { [weak self, weak source] results, _ in
            Task { @MainActor in
                guard let self, let source, self.browser === source else { return }
                var unique: [String: AdvertisedServer] = [:]
                for result in results {
                    guard case let .service(name, type, domain, _) = result.endpoint else { continue }
                    let service = AdvertisedServer(name: name, type: type, domain: domain)
                    unique[service.id] = service
                }
                self.servers = unique.values.sorted { $0.name < $1.name }
            }
        }
        source.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        resolver?.stop()
        resolver = nil
        servers = []
        status = ""
        candidate = nil
        active = false
    }

    func resolve(_ server: AdvertisedServer) {
        resolver?.stop()
        let service = NetService(domain: server.domain, type: server.type, name: server.name)
        resolver = service
        service.delegate = self
        status = "正在解析「\(server.name)」…"
        service.resolve(withTimeout: 8)
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        guard sender === resolver else { return }
        status = "地址解析失败，请检查电脑网络或手动填写。"
        resolver = nil
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard sender === resolver else { return }
        defer { resolver = nil }
        guard (1...65535).contains(sender.port) else { status = "服务端端口无效。"; return }
        for address in sender.addresses ?? [] where address.count >= MemoryLayout<sockaddr_in>.size {
            var value = address.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
            guard value.sin_family == sa_family_t(AF_INET) else { continue }
            var output = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &value.sin_addr, &output, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            candidate = "http://\(String(cString: output)):\(sender.port)"
            status = "请核对电脑地址。"
            return
        }
        status = "未找到 IPv4 地址，请手动填写。"
    }
}

@MainActor
struct DiscoverySection: View {
    @Binding var address: String
    @Binding var key: String
    @StateObject private var discovery = ServerDiscovery()

    var body: some View {
        Section {
            Button {
                if discovery.active { discovery.stop() }
                else { discovery.search() }
            } label: {
                Label(discovery.active ? "停止搜索" : "查找局域网服务器", systemImage: "bonjour")
            }
            ForEach(discovery.servers) { server in
                Button(server.name) { discovery.resolve(server) }
            }
        } footer: {
            if !discovery.status.isEmpty { Text(discovery.status) }
        }
        .onDisappear { discovery.stop() }
        .alert("确认服务器地址", isPresented: Binding(
            get: { discovery.candidate != nil },
            set: { if !$0 { discovery.candidate = nil } }
        ), presenting: discovery.candidate) { candidate in
            Button("仅填入地址") {
                address = candidate
                key = ""
                discovery.stop()
            }
            Button("取消", role: .cancel) {}
        } message: { candidate in
            Text("请在电脑上核对 \(candidate)。局域网广播不能验证身份。确认后仍需手动测试连接。")
        }
    }
}

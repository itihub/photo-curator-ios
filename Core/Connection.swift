import Foundation

struct Connection: Codable {
    let address, key, device: String

    static func origin(_ input: String) throws -> String {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains("\\"), !text.contains("%"), !text.contains(where: { $0.isWhitespace }),
              var parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              ["", "/"].contains(parts.path), (1...65535).contains(parts.port ?? 80) else {
            throw Problem("请输入服务器根地址，例如 http://192.168.1.10:8000。")
        }
        parts.scheme = scheme
        parts.host = host.lowercased()
        parts.path = ""
        guard let url = parts.url else { throw Problem("无效的服务器地址。") }
        return url.absoluteString
    }

    static func prepare(address: String, key: String, device: String, saved: Connection?) throws -> Connection {
        let url = try origin(address)
        let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        // 切换目的地址必须重新输入密钥，防止旧密钥被发往另一台机器。
        let secret = typed.isEmpty && saved?.address == url ? saved?.key ?? "" : typed
        guard !secret.isEmpty, secret.utf8.allSatisfy({ (32...126).contains($0) }) else {
            throw Problem("请输入此地址的 API Key。")
        }
        guard let uuid = UUID(uuidString: device.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw Problem("设备标识应为有效的 UUID。")
        }
        return Connection(address: url, key: secret, device: uuid.uuidString.lowercased())
    }
}

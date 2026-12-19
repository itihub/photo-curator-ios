import Foundation
import Security

enum Keychain {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "PhotoCurator.Connection",
         kSecAttrAccount as String: "active"]
    }

    static func load() throws -> Connection? {
        var search = query
        search[kSecReturnData as String] = true
        var result: CFTypeRef?
        let code = SecItemCopyMatching(search as CFDictionary, &result)
        if code == errSecItemNotFound { return nil }
        guard code == errSecSuccess, let data = result as? Data else {
            throw Problem("读取钥匙串失败（\(code)）。")
        }
        return try JSONDecoder().decode(Connection.self, from: data)
    }

    // 将地址、设备身份和密钥一起提交，避免写入中断时三者错配。
    static func save(_ connection: Connection, background: Bool) throws {
        // 只有用户开启系统后台处理时才允许首次解锁后访问，关闭选项立即恢复解锁限制。
        let access = background ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let values: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(connection),
            kSecAttrAccessible as String: access
        ]
        var code = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if code == errSecItemNotFound {
            let item = query.merging(values) { _, new in new }
            code = SecItemAdd(item as CFDictionary, nil)
        }
        guard code == errSecSuccess else { throw Problem("保存钥匙串失败（\(code)）。") }
    }
}

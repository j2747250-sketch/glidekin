import Foundation
import Security

enum Keychain {
    private static func query(_ account: String, _ service: String = "dev.glidekin.keys") -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
    static func get(_ account: String, service: String = "dev.glidekin.keys") -> String {
        var q = query(account, service); q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return "" }
        return String(decoding: d, as: UTF8.self)
    }
    @discardableResult static func set(_ value: String, _ account: String) -> Bool {
        SecItemDelete(query(account) as CFDictionary)
        if value.isEmpty { return true }
        var q = query(account)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}

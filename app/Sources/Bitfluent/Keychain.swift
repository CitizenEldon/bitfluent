import Foundation
import Security

/// API keys: generic passwords, service "Bitfluent", account = provider id, this device only.
nonisolated enum Keychain {
    static let service = "Bitfluent"
    static let providers = ["google", "openai", "anthropic", "custom"]

    private static func query(_ provider: String?, dataProtection: Bool) -> [CFString: Any] {
        var q: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrSynchronizable: false,
        ]
        if let provider { q[kSecAttrAccount] = provider }
        if dataProtection { q[kSecUseDataProtectionKeychain] = true }
        return q
    }

    static func get(_ provider: String) -> String? {
        for dataProtection in [true, false] {
            var q = query(provider, dataProtection: dataProtection)
            q[kSecReturnData] = true
            q[kSecMatchLimit] = kSecMatchLimitOne
            var item: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data {
                return String(data: data, encoding: .utf8)
            }
        }
        return nil
    }

    /// Providers with a stored key, from the items' attributes only: reading no secret means macOS
    /// shows no prompt, so this works while the engine still waits for its keys.
    static func stored() -> Set<String> {
        var found = Set<String>()
        for dataProtection in [true, false] {
            var q = query(nil, dataProtection: dataProtection)
            q[kSecReturnAttributes] = true
            q[kSecMatchLimit] = kSecMatchLimitAll
            var items: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &items) == errSecSuccess, let list = items as? [[String: Any]] {
                for item in list { if let account = item[kSecAttrAccount as String] as? String { found.insert(account) } }
            }
        }
        return found
    }

    /// Every stored key. Read only to hand the keys to the engine as it starts.
    static func all() -> [String: String] {
        var keys: [String: String] = [:]
        for provider in providers { keys[provider] = get(provider) }
        return keys
    }

    /// The data protection keychain needs an application identifier, which a build signed without
    /// a provisioning profile doesn't have; such builds use the login keychain instead.
    static func set(_ key: String?, provider: String) throws {
        for dataProtection in [true, false] { SecItemDelete(query(provider, dataProtection: dataProtection) as CFDictionary) }
        guard let key, !key.isEmpty else { return }
        var status = errSecMissingEntitlement
        for dataProtection in [true, false] where status == errSecMissingEntitlement {
            var q = query(provider, dataProtection: dataProtection)
            q[kSecValueData] = Data(key.utf8)
            q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
            throw EngineError(message: "The key couldn't be saved in your Keychain: \(reason)")
        }
    }
}

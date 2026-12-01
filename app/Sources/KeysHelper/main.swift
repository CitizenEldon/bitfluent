// bitfluent-keys: the only code that reads or writes Bitfluent's API keys in the Keychain.
//
// It is built once and left unchanged between app versions, so the Keychain keeps trusting it:
// macOS asks whether it may use the keys once, not after every update of the app.
//
//   bitfluent-keys get              prints {"provider": "key", ...} as JSON
//   bitfluent-keys set <provider>   reads the key from stdin; an empty key deletes it
import Foundation
import Security

let service = "Bitfluent"
let providers = ["google", "openai", "anthropic", "custom"]

func query(_ provider: String, dataProtection: Bool) -> [CFString: Any] {
    var q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                              kSecAttrSynchronizable: false, kSecAttrAccount: provider]
    if dataProtection { q[kSecUseDataProtectionKeychain] = true }
    return q
}

func get(_ provider: String) -> String? {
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

func set(_ key: String, provider: String) -> OSStatus {
    for dataProtection in [true, false] { SecItemDelete(query(provider, dataProtection: dataProtection) as CFDictionary) }
    guard !key.isEmpty else { return errSecSuccess }
    var status = errSecMissingEntitlement
    for dataProtection in [true, false] where status == errSecMissingEntitlement {
        var q = query(provider, dataProtection: dataProtection)
        q[kSecValueData] = Data(key.utf8)
        q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        status = SecItemAdd(q as CFDictionary, nil)
    }
    return status
}

let args = CommandLine.arguments
switch (args.count > 1 ? args[1] : "", args.count > 2 ? args[2] : "") {
case ("get", _):
    var keys: [String: String] = [:]
    for provider in providers { keys[provider] = get(provider) }
    FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: keys))
case ("set", let provider) where providers.contains(provider):
    let key = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let status = set(key, provider: provider)
    if status != errSecSuccess {
        FileHandle.standardError.write(Data((SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)").utf8))
        exit(1)
    }
default:
    FileHandle.standardError.write(Data("usage: bitfluent-keys get | set <provider>\n".utf8))
    exit(2)
}

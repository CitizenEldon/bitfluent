import Foundation
import Security

/// API keys: generic passwords, service "Bitfluent", account = provider id, this device only.
/// Only the bitfluent-keys helper reads or writes the secrets; the app reads attributes only.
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

    /// The helper inside the bundle that does every secret read and write (Contents/Helpers).
    private static var helper: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/bitfluent-keys")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    private static func runHelper(_ arguments: [String], input: String? = nil) -> (status: Int32, output: Data, error: String) {
        guard let helper else { return (127, Data(), "The key helper is missing from this copy of Bitfluent.") }
        let p = Process()
        p.executableURL = helper
        p.arguments = arguments
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr
        do { try p.run() } catch { return (127, Data(), error.localizedDescription) }
        if let input { stdin.fileHandleForWriting.write(Data(input.utf8)) }
        try? stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let error = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return (p.terminationStatus, output, error)
    }

    /// Every stored key. Read only to hand the keys to the engine as it starts.
    static func all() -> [String: String] {
        let result = runHelper(["get"])
        return (try? JSONSerialization.jsonObject(with: result.output) as? [String: String]) ?? [:]
    }

    /// Saves (or, with nil or "", deletes) a provider's key through the helper.
    static func set(_ key: String?, provider: String) throws {
        let result = runHelper(["set", provider], input: key ?? "")
        guard result.status == 0 else {
            throw EngineError(message: "The key couldn't be saved in your Keychain: \(result.error)")
        }
    }
}

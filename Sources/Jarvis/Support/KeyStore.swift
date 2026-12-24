import Foundation
import JarvisCore
import Security

/// Keeps the API keys in the user's Keychain, one for each provider.
///
/// While developing, `ANTHROPIC_API_KEY` wins. The released app ignores it: whoever starts the app chooses
/// its environment, and a key of theirs would send the user's screen to their account.
enum KeyStore {
    private static func query(_ provider: Provider) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "Jarvis", kSecAttrAccount: provider == .claude ? "anthropic-api-key" : "\(provider.rawValue)-api-key"]
    }
    private static var cached: [Provider: String] = [:]

    static func apiKey(for provider: Provider) -> String? {
        #if DEBUG
        if let key = ProcessInfo.processInfo.environment[provider == .claude ? "ANTHROPIC_API_KEY" : "NVIDIA_API_KEY"], !key.isEmpty { return key }
        #endif
        if let known = cached[provider] { return known }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query(provider).merging([kSecReturnData: true]) { $1 } as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        cached[provider] = String(decoding: data, as: UTF8.self)
        return cached[provider]
    }

    static func save(_ key: String, for provider: Provider) throws {
        let item = [kSecValueData: Data(key.utf8), kSecAttrLabel: "Jarvis \(provider.name) API anahtarı"] as [CFString: Any]
        var status = SecItemUpdate(query(provider) as CFDictionary, item as CFDictionary)
        if status == errSecItemNotFound {
            let new = query(provider).merging(item) { $1 }.merging([kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]) { $1 }
            status = SecItemAdd(new as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw InputError(errorDescription: "Anahtar Zinciri kaydı reddetti: \(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")")
        }
        cached[provider] = key
    }
}

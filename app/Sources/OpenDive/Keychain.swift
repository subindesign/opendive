import Foundation
import Security

/// Provider keys in the login Keychain (generic password, service ai.opendive.app).
enum Keychain {
    private static let service = "ai.opendive.app"

    @discardableResult
    static func set(_ value: String, for account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
            let data = item as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// The env var name an app key is stored under, for a `vendor:model` spec.
    static func accountName(forProvider spec: String) -> String {
        let vendor = spec.split(separator: ":").first.map(String.init) ?? spec
        switch vendor {
        case "anthropic": return "ANTHROPIC_API_KEY"
        case "gemini", "gemini-live", "gemini-computer-use": return "GEMINI_API_KEY"
        case "openrouter": return "OPENROUTER_API_KEY"
        case "deepseek": return "DEEPSEEK_API_KEY"
        case "vercel": return "AI_GATEWAY_API_KEY"
        case "ollama-cloud": return "OLLAMA_API_KEY"
        case "qwen": return "DASHSCOPE_API_KEY"
        default: return "OPENAI_API_KEY"
        }
    }

    /// Known account names, for passing to the brain child process.
    static let accounts = [
        "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GEMINI_API_KEY", "OPENROUTER_API_KEY",
        "DEEPSEEK_API_KEY", "AI_GATEWAY_API_KEY", "OLLAMA_API_KEY", "DASHSCOPE_API_KEY",
    ]
}

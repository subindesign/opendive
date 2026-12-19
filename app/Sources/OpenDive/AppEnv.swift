import Foundation

/// Values from the process environment or `~/.opendive/.env` (KEY=VALUE lines).
enum AppEnv {
    static func values() -> [String: String] {
        var out: [String: String] = [:]
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".opendive/.env")
        // No ~/.opendive/.env is normal (keys can live only in the Keychain):
        // skip the file, never the Keychain read below.
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            for rawLine in text.split(separator: "\n") {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("#") { continue }
                guard let eq = line.firstIndex(of: "=") else { continue }
                let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
                var value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                    value = String(value.dropFirst().dropLast())
                } else if value.count >= 2, value.hasPrefix("'"), value.hasSuffix("'") {
                    value = String(value.dropFirst().dropLast())
                }
                out[key] = value
            }
        }
        for account in Keychain.accounts where out[account] == nil {
            if let value = Keychain.get(account), !value.isEmpty { out[account] = value }
        }
        return out
    }

    /// Environment first, then the Keychain, then the file.
    static func value(_ key: String) -> String? {
        if let v = ProcessInfo.processInfo.environment[key], !v.isEmpty { return v }
        if let fromKeychain = Keychain.get(key), !fromKeychain.isEmpty { return fromKeychain }
        guard let fileValue = values()[key], !fileValue.isEmpty else { return nil }
        return fileValue
    }
}

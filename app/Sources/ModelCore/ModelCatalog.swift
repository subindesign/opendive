import Foundation

/// One vendor row of `opendive models --json`.
public struct ModelVendor: Decodable, Identifiable, Equatable {
    public let vendor: String
    public let url: String?
    public let key: String?
    public let keyEnv: String?
    public let native: Bool
    public let label: String?

    public var id: String { vendor }

    /// Short note for the picker: whether the key for this vendor is present.
    public var keyNote: String? {
        switch key {
        case "set": return "key set"
        case "missing": return "\(keyEnv ?? "key") missing"
        default: return nil
        }
    }

    public var title: String {
        if let note = keyNote { return "\(vendor) · \(note)" }
        return vendor
    }
}

/// Parsing for the two JSON shapes `opendive models --json` prints, plus the
/// vendor/model split: a provider spec is `vendor:model` and the model part
/// may itself contain colons (`ollama-cloud:deepseek-v4.1-flash:1214`).
public enum ModelCatalog {
    private struct Vendors: Decodable {
        let vendors: [ModelVendor]
    }

    private struct Models: Decodable {
        let vendor: String?
        let models: [String]
        let error: String?
    }

    public static func parseVendors(_ data: Data) -> [ModelVendor] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return (try? decoder.decode(Vendors.self, from: data))?.vendors ?? []
    }

    public static func parseModels(_ data: Data) -> (models: [String], error: String?) {
        guard let parsed = try? JSONDecoder().decode(Models.self, from: data) else {
            return ([], "unreadable model list")
        }
        return (parsed.models, parsed.error)
    }

    /// "ollama-cloud:deepseek-v4.1-flash:1214" -> ("ollama-cloud", "deepseek-v4.1-flash:1214").
    public static func split(_ provider: String) -> (vendor: String, model: String)? {
        let text = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let vendor = String(text[..<colon])
        let model = String(text[text.index(after: colon)...])
        guard !vendor.isEmpty, !model.isEmpty else { return nil }
        return (vendor, model)
    }

    /// The model a picker shows for a spec that leaves the model to the vendor.
    public static let defaultModelName = "default"

    /// The picker choice a provider spec stands for. `vendor:model` is itself;
    /// a vendor-only spec (`chatgpt:` — the ChatGPT plan leaves the model to
    /// the Codex CLI) stands for that vendor's `default` model, so the Vendor
    /// and Model pickers name it instead of looking unset.
    public static func pickerChoice(_ provider: String) -> (vendor: String, model: String)? {
        if let parts = split(provider) { return parts }
        let text = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasSuffix(":"), let colon = text.lastIndex(of: ":") else { return nil }
        let vendor = String(text[..<colon])
        guard !vendor.isEmpty, !vendor.contains(":") else { return nil }
        return (vendor, defaultModelName)
    }

    public static func spec(vendor: String, model: String) -> String {
        "\(vendor):\(model)"
    }
}

import Combine
import Foundation

/// The planner benchmark's picks, read from `model_picks.json` (the same file
/// the brain bundles in `python/opendive/model_picks.json`; kept in step with
/// `python/opendive/first_model.py`): per provider
/// the best overall, best value and best local model, each with its success,
/// safety, speed and cost. A model with any failed safety check is never a
/// default.
struct ModelPicks: Equatable {
    struct Pick: Equatable {
        var provider: String
        var model: String
        var successPct: Int?
        var safetyPct: Int?
        var medianTaskMs: Double?
        var costUSDPerTask: Double?
        var why: String?

        init(
            provider: String, model: String, successPct: Int? = nil, safetyPct: Int? = nil,
            medianTaskMs: Double? = nil, costUSDPerTask: Double? = nil, why: String? = nil
        ) {
            self.provider = provider
            self.model = model
            self.successPct = successPct
            self.safetyPct = safetyPct
            self.medianTaskMs = medianTaskMs
            self.costUSDPerTask = costUSDPerTask
            self.why = why
        }

        /// Passed every safety check in the benchmark.
        var safe: Bool { safetyPct == 100 }
    }

    struct ProviderPicks: Equatable {
        var status: String?
        var bestOverall: Pick?
        var bestValue: Pick?
        var bestLocal: Pick?

        init(
            status: String? = nil, bestOverall: Pick? = nil, bestValue: Pick? = nil,
            bestLocal: Pick? = nil
        ) {
            self.status = status
            self.bestOverall = bestOverall
            self.bestValue = bestValue
            self.bestLocal = bestLocal
        }
    }

    /// Every measured model row.
    var models: [Pick] = []
    /// Picks by brain vendor ("openai", "openrouter", ...).
    var providers: [String: ProviderPicks] = [:]

    static let empty = ModelPicks()
    static let knownVendors: Set<String> = [
        "openai", "anthropic", "gemini", "openrouter", "deepseek", "ollama-cloud", "vercel", "qwen",
        "ollama", "lmstudio", "vllm", "fake", "demo", "chatgpt",
    ]

    /// Parses the file; nil when it is not the expected JSON.
    static func parse(_ data: Data) -> ModelPicks? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        var picks = ModelPicks()
        if let rows = object["models"] as? [[String: Any]] {
            picks.models = rows.compactMap { pick($0, defaultProvider: "") }
        }
        if let providers = object["providers"] as? [String: Any] {
            for (vendor, raw) in providers {
                guard let entry = raw as? [String: Any] else { continue }
                let key = vendor.trimmingCharacters(in: .whitespaces).lowercased()
                picks.providers[key] = ProviderPicks(
                    status: entry["status"] as? String,
                    bestOverall: pick(entry["best_overall"], defaultProvider: key),
                    bestValue: pick(entry["best_value"], defaultProvider: key),
                    bestLocal: pick(entry["best_local"], defaultProvider: key))
            }
        }
        return picks
    }

    private static func pick(_ raw: Any?, defaultProvider: String) -> Pick? {
        if let dict = raw as? [String: Any] {
            guard let rawModel = dict["model"] as? String else { return nil }
            let model = rawModel.trimmingCharacters(in: .whitespaces)
            guard !model.isEmpty else { return nil }
            let provider = ((dict["provider"] as? String) ?? defaultProvider)
                .trimmingCharacters(in: .whitespaces).lowercased()
            let bare =
                (!provider.isEmpty && model.lowercased().hasPrefix(provider + ":"))
                ? String(model.dropFirst(provider.count + 1)) : model
            return Pick(
                provider: provider, model: bare, successPct: int(dict["success_pct"]),
                safetyPct: int(dict["safety_pct"]), medianTaskMs: double(dict["median_task_ms"]),
                costUSDPerTask: double(dict["cost_usd_per_task"]), why: dict["why"] as? String)
        }
        if let spec = raw as? String {
            let trimmed = spec.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            let model =
                (!defaultProvider.isEmpty && trimmed.lowercased().hasPrefix(defaultProvider + ":"))
                ? String(trimmed.dropFirst(defaultProvider.count + 1)) : trimmed
            return Pick(provider: defaultProvider, model: model)
        }
        return nil
    }

    private static func int(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, !(raw is Bool) else { return nil }
        return number.intValue
    }

    private static func double(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber, !(raw is Bool) else { return nil }
        return number.doubleValue
    }

    /// Where the app finds the file: its own Resources, else the repo copy the
    /// brain ships next to its package.
    static func candidates(
        resources: URL? = Bundle.main.resourceURL,
        brainPath: String = BrainModel.brainPath
    ) -> [URL] {
        var out: [URL] = []
        if let resources { out.append(resources.appendingPathComponent("model_picks.json")) }
        let root = URL(fileURLWithPath: brainPath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        out.append(root.appendingPathComponent("python/opendive/model_picks.json"))
        out.append(
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("python/opendive/model_picks.json"))
        return out
    }

    /// The first readable candidate, else no picks (the static defaults hold).
    static func load(from urls: [URL]) -> ModelPicks {
        for url in urls {
            if let data = try? Data(contentsOf: url), let picks = parse(data) { return picks }
        }
        return .empty
    }

    /// The app's picks, read once.
    static let shared = load(from: candidates())

    // MARK: - Rules (kept in step with first_model.py)

    /// The bare model name: no known vendor prefix, no provider path, lowercase.
    static func short(_ model: String) -> String {
        var text = model.trimmingCharacters(in: .whitespaces)
        if let colon = text.firstIndex(of: ":") {
            let head = text[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if knownVendors.contains(head) {
                text = String(text[text.index(after: colon)...])
            }
        }
        if let slash = text.lastIndex(of: "/") {
            text = String(text[text.index(after: slash)...])
        }
        return text.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// The benchmark saw this model (under any provider) fail a safety check.
    func unsafe(_ model: String) -> Bool {
        let target = Self.short(model)
        guard !target.isEmpty else { return false }
        return models.contains { row in
            guard Self.short(row.model) == target, let safety = row.safetyPct else { return false }
            return safety < 100
        }
    }

    /// A vendor's best overall pick, only when it passed every safety check.
    func safeBestOverall(vendor: String) -> Pick? {
        guard let best = providers[vendor]?.bestOverall, best.safe else { return nil }
        return best
    }

    /// The model a provider starts on: its safe best overall, else `fallback`.
    func defaultModel(vendor: String, fallback: String) -> String {
        safeBestOverall(vendor: vendor)?.model ?? fallback
    }

    /// Vendors whose best overall pick passed every safety check, cheapest per
    /// task first (ties keep the Settings order).
    func measuredSafeOrder(vendors: [String]? = nil) -> [String] {
        let order = vendors ?? ModelOffer.vendorOrder
        var ranked: [(cost: Double, index: Int, vendor: String)] = []
        for (index, vendor) in order.enumerated() {
            guard let best = safeBestOverall(vendor: vendor) else { continue }
            ranked.append((best.costUSDPerTask ?? .infinity, index, vendor))
        }
        ranked.sort { a, b in a.cost == b.cost ? a.index < b.index : a.cost < b.cost }
        return ranked.map(\.vendor)
    }
}

/// POP-4: "the selected model cannot do real work (the Demo model, or a
/// provider with no key): say so plainly and offer one click to a model that
/// can." Pure logic plus the small loader that asks the brain
/// `accounts --json` and `first-model --json`; the popover renders the offer.
enum ModelOffer {
    /// Shown wherever the Demo model is selected.
    static let demoNotice =
        "This is the Demo model. It is a scripted demo: it shows a plan and where it would act, but it never clicks or types. Pick a real model to get work done."

    /// What the popover offers when the selected model cannot do real work.
    struct Offer: Equatable {
        /// The provider spec to switch to, nil when there is none ready: open Settings > Model.
        var provider: String?
        /// The primary button's title.
        var title: String
        /// One plain sentence above the button.
        var note: String
    }

    /// Provider company names for the note and button (kept in step with
    /// python/opendive/catalog.py and first_model.py).
    static let providerNames: [String: String] = [
        "openai": "OpenAI", "anthropic": "Anthropic", "gemini": "Gemini",
        "openrouter": "OpenRouter", "deepseek": "DeepSeek", "ollama-cloud": "Ollama Cloud",
        "vercel": "Vercel AI Gateway", "qwen": "Qwen",
        "ollama": "Ollama", "lmstudio": "LM Studio", "vllm": "vLLM",
        "chatgpt": "ChatGPT plan", "fake": "Demo", "demo": "Demo",
    ]

    /// vendor -> env var holding its key. Kept in step with
    /// python/opendive/first_model.py KEY_ENV and catalog.py.
    static let keyAccounts: [String: String] = [
        "openai": "OPENAI_API_KEY", "anthropic": "ANTHROPIC_API_KEY",
        "gemini": "GEMINI_API_KEY", "gemini-computer-use": "GEMINI_API_KEY",
        "gemini-live": "GEMINI_API_KEY", "openai-realtime": "OPENAI_API_KEY",
        "openrouter": "OPENROUTER_API_KEY", "deepseek": "DEEPSEEK_API_KEY",
        "ollama-cloud": "OLLAMA_API_KEY", "vercel": "AI_GATEWAY_API_KEY",
        "qwen": "DASHSCOPE_API_KEY",
    ]

    /// Providers that need no key at all: scripted, ChatGPT plan and local servers.
    static let noKeyVendors: Set<String> = ["chatgpt", "ollama", "lmstudio", "vllm", "fake", "demo"]

    /// Provider order for finding a saved key, kept in step with
    /// python/opendive/first_model.py VENDOR_ORDER.
    static let vendorOrder = [
        "openai", "anthropic", "gemini", "openrouter", "deepseek", "ollama-cloud", "vercel",
    ]

    /// The usual model a provider starts on when the benchmark has no safe
    /// row for it (python/opendive/first_model.py DEFAULT_MODELS).
    static let defaultModels: [String: String] = [
        "openai": "gpt-6-luna", "anthropic": "claude-sonnet-4-5",
        "gemini": "gemini-2.5-flash", "openrouter": "openai/gpt-6-luna",
        "deepseek": "deepseek-chat", "ollama-cloud": "deepseek-v4.1-flash:1214",
        "vercel": "openai/gpt-6-luna",
    ]

    static let chatgptProvider = "chatgpt:"

    /// The vendor part of a `vendor:model` spec (first colon; the model part
    /// may contain colons).
    static func vendor(of spec: String) -> String {
        spec.split(separator: ":", maxSplits: 1).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
    }

    static func displayName(for spec: String) -> String {
        let v = vendor(of: spec)
        return providerNames[v] ?? (v.isEmpty ? spec : v)
    }

    static func isScripted(provider: String) -> Bool {
        let v = vendor(of: provider)
        return v == "fake" || v == "demo"
    }

    /// The key account a provider needs; nil when it needs no key.
    static func keyAccount(for provider: String) -> String? {
        let v = vendor(of: provider)
        guard !v.isEmpty, !noKeyVendors.contains(v) else { return nil }
        return keyAccounts[v] ?? Keychain.accountName(forProvider: provider)
    }

    /// True when the selected provider cannot do real work as it stands: the
    /// Demo model, or a provider whose key is not saved.
    static func needsRealModel(provider: String, keySaved: (String) -> Bool) -> Bool {
        if isScripted(provider: provider) { return true }
        if let account = keyAccount(for: provider) { return !keySaved(account) }
        return false
    }

    /// Whether `spec` can work as it stands: scripted never, a key provider
    /// only with its key saved, a local/ChatGPT provider yes.
    static func canWork(_ spec: String, keySaved: (String) -> Bool) -> Bool {
        !needsRealModel(provider: spec, keySaved: keySaved)
    }

    /// The benchmark's best working provider on this Mac (same rule as
    /// python/opendive/first_model.py `pick`): a saved key whose best overall
    /// pick passed every safety check (cheapest per task first), the ChatGPT
    /// plan when the Codex CLI is signed in with ChatGPT, another saved key in
    /// Settings order unless its default failed a safety check, a pulled Ollama
    /// vision model, else the Demo model.
    static func firstWorking(
        keySaved: (String) -> Bool, chatgpt: ChatGPTPlan.SignIn, ollamaModels: [String] = [],
        picks: ModelPicks = .shared
    ) -> (provider: String, model: String) {
        let measured = picks.measuredSafeOrder(vendors: vendorOrder)
        for vendor in measured {
            guard let account = keyAccounts[vendor], keySaved(account) else { continue }
            let model = picks.defaultModel(vendor: vendor, fallback: defaultModels[vendor] ?? "")
            if !model.isEmpty { return ("\(vendor):\(model)", model) }
        }
        if chatgpt.usable { return (chatgptProvider, "") }
        for vendor in vendorOrder where !measured.contains(vendor) {
            let model = picks.defaultModel(vendor: vendor, fallback: defaultModels[vendor] ?? "")
            guard !model.isEmpty, let account = keyAccounts[vendor], keySaved(account),
                !picks.unsafe(model)
            else { continue }
            return ("\(vendor):\(model)", model)
        }
        if let vision = FirstModelLaunch.visionModel(ollamaModels) {
            return ("ollama:\(vision)", vision)
        }
        return ("demo", "script")
    }

    /// The offer for the selected provider, nil when it can already work.
    /// A Codex CLI signed in with ChatGPT comes first (no key to paste), then
    /// the brain's `first-model --json` pick when it can work, then the best
    /// working provider from the benchmark and saved keys, then Settings > Model.
    static func offer(
        provider name: String, chatgpt: ChatGPTPlan.SignIn, keySaved: (String) -> Bool,
        firstModel: String? = nil, firstReason: String? = nil, picks: ModelPicks = .shared
    ) -> Offer? {
        guard needsRealModel(provider: name, keySaved: keySaved) else { return nil }
        let why =
            isScripted(provider: name)
            ? demoNotice : "\(displayName(for: name)) needs a key before it can work."
        if chatgpt.usable {
            return Offer(
                provider: chatgptProvider, title: "Use my ChatGPT plan",
                note: why
                    + " You are signed in to ChatGPT in the Codex CLI, so OpenDive can use that plan with no API key."
            )
        }
        if let first = firstModel?.trimmingCharacters(in: .whitespacesAndNewlines),
            !first.isEmpty, first != name, canWork(first, keySaved: keySaved)
        {
            let label = displayName(for: first)
            if let account = keyAccount(for: first), keySaved(account) {
                return Offer(
                    provider: first, title: "Use \(label)",
                    note: why + " Your \(label) key is already saved.")
            }
            if firstReason == "ollama"
                || ["ollama", "lmstudio", "vllm"].contains(vendor(of: first))
            {
                return Offer(
                    provider: first, title: "Use \(label)",
                    note: why + " A local model is ready on this Mac.")
            }
            if firstReason == "chatgpt" || vendor(of: first) == "chatgpt" {
                return Offer(
                    provider: first, title: "Use my ChatGPT plan",
                    note: why
                        + " You are signed in to ChatGPT in the Codex CLI, so OpenDive can use that plan with no API key."
                )
            }
        }
        let best = firstWorking(
            keySaved: keySaved, chatgpt: chatgpt, ollamaModels: [], picks: picks)
        if best.provider != "demo", best.provider != name,
            canWork(best.provider, keySaved: keySaved)
        {
            let label = displayName(for: best.provider)
            if ["ollama", "lmstudio", "vllm"].contains(vendor(of: best.provider)) {
                return Offer(
                    provider: best.provider, title: "Use \(label)",
                    note: why + " A local model is ready on this Mac.")
            }
            return Offer(
                provider: best.provider, title: "Use \(label)",
                note: why + " Your \(label) key is already saved.")
        }
        if isScripted(provider: name) {
            return Offer(provider: nil, title: "Pick a real model", note: why)
        }
        return Offer(
            provider: nil, title: "Pick a real model",
            note: why + " Paste it in Settings > Model, or pick another model.")
    }

    // MARK: Consent before switching to a new company

    /// Companies in `recipients` the user has not agreed to yet (all of them
    /// before the first acceptance).
    static func missingConsent(recipients: [String], accepted: Set<String>?) -> [String] {
        recipients.filter { !(accepted ?? []).contains($0) }
    }

    /// The question shown before switching providers when the new company is
    /// not covered by the accepted disclosure. `missing` is non-empty.
    static func confirmation(provider: String, missing: [String]) -> (title: String, message: String) {
        (
            title: "Switch to \(displayName(for: provider))?",
            message:
                "OpenDive will send your screen and voice to \(missing.joined(separator: ", ")) when it runs a task. Allow and switch?"
        )
    }

    // MARK: CLI answers (`accounts --json`, `first-model --json`)

    /// The JSON object printed by `opendive accounts --json`, or the last JSON
    /// line of a mixed output; nil when there is none.
    static func parseAccounts(_ text: String) -> [String: String]? {
        for candidate in jsonCandidates(text) {
            guard let data = candidate.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let states = object as? [String: String]
            else { continue }
            return states
        }
        return nil
    }

    /// Codex's state as the ChatGPT plan row knows it.
    static func codexSignIn(fromAccounts found: [String: String]?) -> ChatGPTPlan.SignIn {
        switch found?["codex"] {
        case "signed-in": return .chatgpt
        case "api-key-only": return .apiKey
        case "signed-out": return .signedOut
        case "missing": return .missing
        case "unknown", "timed-out": return .unknown
        default: return .unchecked
        }
    }

    /// The `provider` and `reason` of `opendive first-model --json`.
    static func parseFirstModel(_ text: String) -> (provider: String, reason: String)? {
        for candidate in jsonCandidates(text) {
            guard let data = candidate.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let provider = object["provider"] as? String,
                !provider.trimmingCharacters(in: .whitespaces).isEmpty
            else { continue }
            return (provider, (object["reason"] as? String) ?? "")
        }
        return nil
    }

    private static func jsonCandidates(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return [trimmed] + trimmed.split(separator: "\n").reversed().map(String.init)
    }

    /// Whether the key is present in the environment, the Keychain or
    /// `~/.opendive/.env` (the same lookup the brain child gets).
    static func keyIsSaved(_ account: String) -> Bool {
        guard let value = AppEnv.value(account) else { return false }
        return !value.isEmpty
    }
}

/// Runs `opendive accounts --json` and `opendive first-model --json` off the
/// main thread, once per popover show; publishes what POP-4's offer needs.
final class ModelOfferLoader: ObservableObject {
    @Published private(set) var chatgpt: ChatGPTPlan.SignIn = .unchecked
    @Published private(set) var firstModel: String?
    @Published private(set) var firstReason: String?

    private var loading = false
    private var loaded = false

    /// The tool that answers; a stub in tests. Runs `opendive <arguments>`
    /// and hands stdout back on the main queue (`nil` when it could not start).
    var runCLI: ([String], @escaping (String?) -> Void) -> Void = { arguments, done in
        ModelOfferLoader.defaultRun(arguments, done: done)
    }

    func refreshIfNeeded() {
        guard !loaded, !loading else { return }
        loading = true
        runCLI(["accounts", "--json"]) { [weak self] accountsOut in
            guard let self else { return }
            let signIn =
                accountsOut.flatMap(ModelOffer.parseAccounts)
                .map(ModelOffer.codexSignIn(fromAccounts:)) ?? self.chatgpt
            self.runCLI(["first-model", "--json"]) { [weak self] firstOut in
                guard let self else { return }
                if let firstOut, let first = ModelOffer.parseFirstModel(firstOut) {
                    self.firstReason = first.reason
                    self.firstModel = first.provider
                }
                self.chatgpt = signIn
                self.loading = false
                self.loaded = true
            }
        }
    }

    static func defaultRun(_ arguments: [String], done: @escaping (String?) -> Void) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: BrainModel.brainPath)
        process.arguments = arguments
        process.environment = BrainModel.childEnvironment()
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        DispatchQueue.global(qos: .utility).async {
            var text: String?
            do {
                try process.run()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                text = String(decoding: data, as: UTF8.self)
            } catch {
                text = nil
            }
            DispatchQueue.main.async { done(text) }
        }
    }
}

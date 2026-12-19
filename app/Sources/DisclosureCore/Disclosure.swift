import Foundation

/// How OpenDive captures the screen: the whole screen, or only the windows of
/// one app (`opendive.privateApp`, "Private mode: one app").
public enum CaptureMode: String, Sendable, CaseIterable {
    case screen
    case app
}

/// What OpenDive tells people about the data it sends, and to whom. Pure, so
/// the wording is tested and the same in onboarding, the settings window, the
/// popover and the menu bar.
///
/// The company table mirrors the brain's provider registry
/// (`python/opendive/providers/`); `python/opendive/consent.py` carries the
/// same table for the server's consent gate.
public enum Disclosure {
    /// The company that receives data for a brain vendor prefix; nil when
    /// nothing leaves the Mac (a local model at a loopback address, the
    /// scripted fake, the offline checks).
    public static func company(vendor: String) -> String? {
        switch vendor.lowercased() {
        case "openrouter": return "OpenRouter"
        case "openai", "openai-responses", "openai-realtime", "realtime": return "OpenAI"
        case "chatgpt", "codex": return "OpenAI"  // ChatGPT plan: screenshots go to OpenAI through the Codex CLI
        case "anthropic", "claude": return "Anthropic"
        case "gemini", "google", "gemini-live", "gemini-computer-use": return "Google"
        case "deepseek": return "DeepSeek"
        case "dashscope", "qwen": return "Alibaba Cloud"
        case "vercel": return "Vercel"
        case "ollama-cloud": return "Ollama"  // the hosted Ollama service at ollama.com
        case "groq": return "Groq"
        default: return nil
        }
    }

    /// The company behind a routed model id (`google/gemini-2.5-flash` on
    /// OpenRouter -> Google); nil when the prefix is unknown.
    public static func modelCompany(_ model: String) -> String? {
        guard let prefix = model.split(separator: "/").first, model.contains("/") else { return nil }
        switch prefix.lowercased() {
        case "google": return "Google"
        case "openai": return "OpenAI"
        case "anthropic": return "Anthropic"
        case "meta-llama", "meta": return "Meta"
        case "mistralai", "mistral": return "Mistral"
        case "qwen": return "Alibaba Cloud"
        case "x-ai", "xai": return "xAI"
        case "deepseek": return "DeepSeek"
        case "moonshotai": return "Moonshot AI"
        case "z-ai": return "Zhipu AI"
        case "amazon": return "Amazon"
        case "microsoft": return "Microsoft"
        case "cohere": return "Cohere"
        default: return nil
        }
    }

    /// Split `"vendor:model"` on the FIRST colon: `ollama-cloud:deepseek-v4.1-flash:1214`
    /// is vendor `ollama-cloud`, model `deepseek-v4.1-flash:1214`.
    public static func split(_ spec: String) -> (vendor: String, model: String) {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.firstIndex(of: ":") else {
            return (trimmed.lowercased(), "")
        }
        let vendor = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        let model = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return (vendor, model)
    }

    /// Specs that send nothing anywhere: the offline checks, the scripted
    /// fake, the local speech models the brain runs itself.
    private static let offlineSpecs: Set<String> = [
        "local", "heuristic", "none", "fake", "off", "demo",
        "whisper-local", "parakeet", "canary", "whisper",
    ]
    /// Servers the user runs: named only when their address is not loopback.
    private static let selfHosted: [String: String] = [
        "ollama": "Ollama", "lmstudio": "LM Studio", "vllm": "vLLM", "openai-compatible": "model",
    ]

    /// The planner's recipient as people read it: "OpenAI", "Google", or for
    /// a router that passes the request on, "OpenRouter (Google model)".
    /// nil when the planner runs on this Mac (a self-hosted server at its
    /// default or a loopback address, the scripted fake). A vendor this list
    /// does not know is named by its own id, never left out.
    public static func plannerName(
        provider: String, model: String? = nil, baseURL: (String) -> String? = { _ in nil }
    ) -> String? {
        let spec = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spec.isEmpty else { return nil }
        let (vendor, specModel) = split(spec)
        if offlineSpecs.contains(vendor) { return nil }
        if let label = selfHosted[vendor] { return remoteServer(baseURL: baseURL(vendor), label: label) }
        guard let company = company(vendor: vendor) else { return vendor }
        let modelName = model ?? specModel
        if let routed = modelCompany(modelName), routed != company { return "\(company) (\(routed) model)" }
        return company
    }

    /// The company a decider (the safety check, `decider` in the brain's
    /// config) sends the proposed action, the task and the newest frame to.
    /// nil for the offline and self-hosted checkers.
    public static func deciderCompany(_ spec: String?) -> String? {
        guard let spec = spec?.trimmingCharacters(in: .whitespacesAndNewlines), !spec.isEmpty else { return nil }
        let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
        let vendor = parts[0].lowercased()
        let rest = parts.count > 1 ? parts[1] : ""
        switch vendor {
        case "gemini-decision", "gemini": return "Google"  // gemini:gemini-decision-2 too
        case "jev", "typesafe": return rest.hasPrefix("openrouter:") ? "OpenRouter" : "TypeSafe"
        case "structured":
            guard let inner = rest.split(separator: ":").first else { return nil }
            return inner.lowercased() == "openai" ? nil : company(vendor: String(inner))
        default: return nil  // local, heuristic, none, fake, openai and its aliases
        }
    }

    /// Who a brain spec sends data to (`session.created.provider`, `decider`
    /// or the speech-to-text spec): "OpenAI", "OpenRouter (Google model)",
    /// "the vLLM server at gpu-box.lan". nil when it runs on this Mac.
    public static func recipient(
        spec: String?, baseURL: (String) -> String? = { _ in nil }
    ) -> String? {
        guard let raw = spec?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let parts = raw.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let vendor = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
        let rest = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        if offlineSpecs.contains(vendor) { return nil }
        if vendor == "structured" { return recipient(spec: rest, baseURL: baseURL) }
        if vendor == "jev" || vendor == "typesafe", rest.lowercased().hasPrefix("openrouter:") {
            return "OpenRouter"
        }
        if let label = selfHosted[vendor] { return remoteServer(baseURL: baseURL(vendor), label: label) }
        guard let company = company(vendor: vendor) else { return vendor }
        if let routed = modelCompany(rest), routed != company { return "\(company) (\(routed) model)" }
        return company
    }

    /// Who receives push-to-talk voice: nil when speech becomes text on this
    /// Mac (the local STT servers at 127.0.0.1:8001/8014, Apple's on-device
    /// speech, the speech models the brain runs itself), a cloud company for
    /// `openai-stt` / `gemini-stt` / `deepseek-stt`, or the server host for a
    /// non-loopback `OPENDIVE_STT_URL`.
    public static func sttRecipient(spec: String?) -> String? {
        guard let raw = spec?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        if lower.hasPrefix("openai-stt") { return "OpenAI" }
        if lower.hasPrefix("gemini-stt") { return "Google" }
        if lower.hasPrefix("deepseek-stt") { return "DeepSeek" }
        if offlineSpecs.contains(lower) { return nil }
        if let host = URL(string: raw)?.host, !host.isEmpty {
            return isLoopback(host: host) ? nil : "the speech-to-text server at \(host)"
        }
        return "the speech-to-text server at \(raw)"
    }

    /// Who receives data while OpenDive runs, in order, once each:
    /// the planner's company (with the model's company when a router forwards
    /// it), the Live model's company only while Live is on, the decider's,
    /// OpenAI when its key is saved for voice/safety (`openAIKey`), the
    /// speech-to-text service when it is not on this Mac (`sttURL`), and the
    /// specs a connected brain reported.
    public static func recipients(
        provider: String,
        liveProvider: String? = nil,
        liveOn: Bool = false,
        openAIKey: Bool = false,
        sttURL: String? = nil,
        decider: String? = nil,
        brainSpecs: [String] = [],
        baseURL: (String) -> String? = { _ in nil }
    ) -> [String] {
        var out: [String] = []
        func add(_ name: String?) { if let name, !out.contains(name) { out.append(name) } }
        add(plannerName(provider: provider, baseURL: baseURL))
        if liveOn { add(recipient(spec: liveProvider, baseURL: baseURL)) }
        add(deciderCompany(decider))
        if openAIKey { add("OpenAI") }
        add(sttRecipient(spec: sttURL))
        brainSpecs.forEach { add(recipient(spec: $0, baseURL: baseURL)) }
        return out
    }

    /// A self-hosted server off this Mac ("the vLLM server at gpu-box.lan");
    /// nil for no address (the brain's default, on this Mac) or a loopback one.
    static func remoteServer(baseURL: String?, label: String) -> String? {
        guard let raw = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        guard let host = URL(string: raw)?.host, !host.isEmpty else { return "the \(label) server at \(raw)" }
        return isLoopback(host: host) ? nil : "the \(label) server at \(host)"
    }

    /// True for localhost and loopback addresses (127.0.0.0/8, ::1), the same
    /// rule the brain uses; any other name may resolve off this Mac.
    public static func isLoopback(host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h == "localhost" || h == "::1" || h == "0:0:0:0:0:0:0:1" { return true }
        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0] == "127" && parts.allSatisfy { UInt8($0) != nil }
    }

    /// "OpenAI", "OpenAI and Google", "OpenRouter, Google and OpenAI".
    public static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        default: return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
    }

    /// The first-run disclosure sentence, shown once before any frame is
    /// sent. With `voiceLocal` speech becomes text on this Mac and the voice
    /// is not sent. With memory on it also says what memory sends.
    public static func firstRun(recipients: [String], voiceLocal: Bool = false, memoryOn: Bool = false) -> String {
        guard !recipients.isEmpty else {
            let base = "OpenDive reads your screen, your voice and the text of the app you are using on this Mac only, while it is running."
            return memoryOn ? base + " " + memoryLocal : base
        }
        let base = voiceLocal
            ? "OpenDive sends your screen and the text of the app you are using to \(list(recipients)), while it is running. Your voice stays on this Mac."
            : "OpenDive sends your screen, your voice and the text of the app you are using to \(list(recipients)), while it is running."
        return memoryOn ? base + " " + memorySent : base
    }

    /// The first-run screen for the current setup; the Live model's company
    /// is named only while Live is on. "Your voice stays on this Mac" is said
    /// only when neither the Live model nor a custom STT endpoint receives it.
    public static func firstRun(
        provider: String, liveProvider: String? = nil, liveOn: Bool = false, openAIKey: Bool = false,
        sttURL: String? = nil, memoryOn: Bool = false, decider: String? = nil
    ) -> String {
        firstRun(
            recipients: recipients(
                provider: provider, liveProvider: liveProvider, liveOn: liveOn,
                openAIKey: openAIKey, sttURL: sttURL, decider: decider),
            voiceLocal: !voiceLeavesMac(liveProvider: liveProvider, liveOn: liveOn, sttURL: sttURL),
            memoryOn: memoryOn)
    }

    /// True when voice audio leaves this Mac: while Live is on the live model
    /// receives it, and a non-local STT spec sends it to that service.
    public static func voiceLeavesMac(liveProvider: String?, liveOn: Bool, sttURL: String? = nil) -> Bool {
        if liveOn, recipient(spec: liveProvider) != nil { return true }
        return sttRecipient(spec: sttURL) != nil
    }

    /// Push to talk's last speech path (`OnDeviceSpeech.swift`), shown under
    /// the first-run text: it sends nothing, so it adds no company.
    public static let onDeviceSpeech =
        "If your speech setting cannot turn a push to talk into text, Apple's speech recognition does it on this Mac. Nothing is sent for that."

    /// Who receives per-app notes: the planner only (they go into its prompt),
    /// named as in `recipients`; for the local model, its server when that is
    /// not on this Mac. nil: they stay on this Mac.
    public static func notesRecipient(
        provider: String, baseURL: (String) -> String? = { _ in nil }
    ) -> String? {
        let spec = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spec.isEmpty else { return nil }
        let (vendor, _) = split(spec)
        if vendor == "ollama" { return remoteServer(baseURL: baseURL("ollama"), label: "Ollama") }
        return plannerName(provider: provider, baseURL: baseURL)
    }

    /// Per-app notes (Settings > Privacy).
    public static func appNotesLine(recipient: String?) -> String {
        guard let recipient else {
            return "Notes for one app stay on this Mac: the model you picked runs here."
        }
        return "Notes for one app go to \(recipient) with requests while that app is the one OpenDive works in or the one in front."
    }

    /// Memory (Settings > Privacy), when the model is remote.
    public static let memorySent =
        "Memory is on: your requests also carry a short list of your recent tasks and stated preferences, kept only on this Mac in ~/.opendive."
    /// Memory with a model on this Mac: nothing leaves it.
    public static let memoryLocal =
        "Memory is on: your recent tasks and stated preferences stay on this Mac in ~/.opendive."

    /// The data-destination line (the agent page and Settings):
    /// "Data goes to OpenAI and Google" or "Data stays on this Mac".
    public static func dataLine(recipients: [String]) -> String {
        recipients.isEmpty ? "Data stays on this Mac" : "Data goes to \(list(recipients))"
    }

    /// A one-line summary of what leaves the Mac for this setup:
    /// "Screen, voice and app text → OpenAI" or "Nothing leaves this Mac".
    public static func sentSummary(recipients: [String], voiceLocal: Bool = false) -> String {
        guard !recipients.isEmpty else { return "Nothing leaves this Mac" }
        let what = voiceLocal ? "Screen and app text" : "Screen, voice and app text"
        return "\(what) → \(recipients.joined(separator: ", "))"
    }

    /// What the user agreed to: the set of companies named in the disclosure
    /// they accepted (nil before the first acceptance; an empty set means
    /// they accepted a "nothing leaves this Mac" disclosure). Turning Live on
    /// or switching the model can add a company; nothing goes to it until the
    /// user accepts a disclosure that names it.
    public struct Consent: Equatable, Sendable {
        public private(set) var accepted: Set<String>?

        public init(accepted: Set<String>? = nil) { self.accepted = accepted }

        /// Companies in `recipients` not accepted yet (all of them before the
        /// first acceptance), in the order given.
        public func unaccepted(_ recipients: [String]) -> [String] {
            recipients.filter { !(accepted ?? []).contains($0) }
        }

        /// True when the disclosure was accepted once and covers everyone in
        /// `recipients`. An empty list (everything stays on this Mac) still
        /// needs the first acceptance.
        public func covers(_ recipients: [String]) -> Bool {
            accepted != nil && unaccepted(recipients).isEmpty
        }

        /// "I understand": the accepted set grows to include `recipients`.
        public mutating func accept(_ recipients: [String]) {
            accepted = (accepted ?? []).union(recipients)
        }

        /// The stored form (sorted names), nil before the first acceptance.
        public var stored: [String]? { accepted.map { $0.sorted() } }

        /// From UserDefaults. `legacyAccepted` is the old plain flag: an
        /// install that accepted before the set existed agreed to what that
        /// screen named, `legacyRecipients`.
        public static func load(
            stored: [String]?, legacyAccepted: Bool, legacyRecipients: () -> [String]
        ) -> Consent {
            if let stored { return Consent(accepted: Set(stored)) }
            return legacyAccepted ? Consent(accepted: Set(legacyRecipients())) : Consent()
        }
    }

    /// The extra line when the disclosure is shown again: who is new.
    public static func newRecipientsLine(_ new: [String]) -> String? {
        new.isEmpty ? nil : "New since you last agreed: \(list(new))."
    }

    /// The line under it, next to the Private mode link.
    public static let privateModeHint = "Private mode sends only the windows of one app you pick."

    /// The menu-bar line (SH-2). While OpenDive works on something (a task or
    /// Live): "Screen → OpenAI", "Safari → OpenAI, Google". While idle frames
    /// stay with the brain on this Mac until you ask: "Shared with OpenAI when
    /// you ask". Nothing sent anywhere: "Stays on this Mac".
    public static func menuBarTitle(
        capture: CaptureMode, targetApp: String?, recipients: [String], active: Bool = true
    ) -> String {
        let app = targetApp.flatMap { $0.isEmpty ? nil : $0 }
        if capture == .app && app == nil { return "Private: no app picked" }
        if recipients.isEmpty { return "Stays on this Mac" }
        guard active else { return "Shared with \(list(recipients)) when you ask" }
        return "\(capture == .screen ? "Screen" : app ?? "") → \(recipients.joined(separator: ", "))"
    }

    /// The indicator sentence (tooltip, popover, Settings): what is sent, and
    /// to whom; while idle, that it is shared only when you ask.
    public static func indicator(
        capture: CaptureMode, targetApp: String?, recipients: [String], active: Bool = true,
        voiceLocal: Bool = false
    ) -> String {
        let stays = voiceLocal ? "; your voice stays on this Mac" : ""
        switch capture {
        case .screen:
            if recipients.isEmpty { return "Your screen, voice and app text stay on this Mac" }
            if voiceLocal {
                return active
                    ? "Sending your screen and app text to \(list(recipients))\(stays)"
                    : "Shared with \(list(recipients)) when you ask: your screen and app text\(stays)"
            }
            return active
                ? "Sending your screen, voice and app text to \(list(recipients))"
                : "Shared with \(list(recipients)) when you ask: your screen, voice and app text"
        case .app:
            guard let app = targetApp, !app.isEmpty else {
                return "Private mode: pick an app to share in Settings"
            }
            if recipients.isEmpty { return "Private: only \(app), and it stays on this Mac" }
            return active
                ? "Private: sending only \(app) to \(list(recipients))\(stays)"
                : "Private: \(app) only, shared with \(list(recipients)) when you ask\(stays)"
        }
    }
}

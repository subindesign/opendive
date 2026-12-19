import AppKit
import DisclosureCore
import Foundation
import SwiftUI

// MARK: - Agent accounts ("Signed in on this Mac")

/// One agent CLI as `opendive accounts --json` reports it.
enum OnboardingAgentCLI: String, CaseIterable, Equatable {
    case codex, claude, antigravity

    /// The account name shown on the card.
    var accountName: String {
        switch self {
        case .codex: return "ChatGPT"
        case .claude: return "Claude"
        case .antigravity: return "Antigravity"
        }
    }

    /// The card's one line under the account name.
    var cardLine: String {
        switch self {
        case .codex: return "Your ChatGPT plan through the Codex CLI. No API key."
        case .claude:
            return "Anthropic lets only its own apps use a Claude plan. Add an Anthropic API key instead."
        case .antigravity: return "OpenDive cannot use Antigravity yet. A Gemini API key works today."
        }
    }

    /// The card's button.
    var buttonTitle: String {
        switch self {
        case .codex: return "Use ChatGPT"
        case .claude: return "Add Anthropic key"
        case .antigravity: return "Add Gemini key"
        }
    }

    var icon: String {
        switch self {
        case .codex: return "bubble.left.and.text.bubble.right.fill"
        case .claude: return "asterisk"
        case .antigravity: return "triangle.fill"
        }
    }

    /// What the card's button does: switch provider, or open Configure
    /// manually with that provider picked (the API-key route).
    var route: OnboardingAgentRoute {
        switch self {
        case .codex: return .provider("chatgpt:")
        case .claude: return .manual("Anthropic")
        case .antigravity: return .manual("Gemini")
        }
    }

    /// Rows under "Signed in on this Mac", in a fixed order: only `signed-in`.
    static func signedIn(_ found: [String: String]) -> [OnboardingAgentCLI] {
        allCases.filter { found[$0.rawValue] == "signed-in" }
    }
}

/// What an account card's button does.
enum OnboardingAgentRoute: Equatable {
    case provider(String)
    case manual(String)
}

/// Pure parsing of `opendive accounts --json` (`{"codex": "signed-in", ...}`).
enum OnboardingAccounts {
    static let states: Set<String> = [
        "signed-in", "api-key-only", "signed-out", "unknown", "timed-out", "missing",
    ]

    /// The JSON object printed by `opendive accounts --json`, or the last JSON
    /// line of a mixed output; nil when there is none.
    static func parse(_ text: String) -> [String: String]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            return normalise(object)
        }
        for line in trimmed.split(separator: "\n").reversed() {
            if let data = String(line).data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            {
                return normalise(object)
            }
        }
        return nil
    }

    private static func normalise(_ object: [String: Any]) -> [String: String]? {
        var out: [String: String] = [:]
        for cli in OnboardingAgentCLI.allCases {
            if let value = object[cli.rawValue] as? String {
                out[cli.rawValue] = states.contains(value) ? value : "unknown"
            }
        }
        return out.isEmpty ? nil : out
    }

    /// Codex is installed but not signed in with ChatGPT: offer "Sign in with
    /// ChatGPT" under the list.
    static func codexNeedsSignIn(_ found: [String: String]) -> Bool {
        guard let state = found["codex"] else { return false }
        return ["signed-out", "api-key-only", "unknown"].contains(state)
    }

    /// Codex's state as the ChatGPT plan row knows it.
    static func codexSignIn(_ found: [String: String]) -> ChatGPTPlan.SignIn {
        switch found["codex"] {
        case "signed-in": return .chatgpt
        case "api-key-only": return .apiKey
        case "signed-out": return .signedOut
        case "missing": return .missing
        case "unknown", "timed-out": return .unknown
        default: return .unchecked
        }
    }
}

/// Runs `opendive accounts --json` off the main thread and publishes the result.
final class OnboardingAccountsModel: ObservableObject {
    @Published private(set) var found: [String: String] = [:]
    @Published private(set) var checking = false
    @Published private(set) var checked = false

    /// The tool that answers; a stub in tests.
    var run: (@escaping ([String: String]?) -> Void) -> Void = { done in
        OnboardingAccountsModel.runCLI(["accounts", "--json"], done: done)
    }

    var accounts: [OnboardingAgentCLI] { OnboardingAgentCLI.signedIn(found) }
    var codexNeedsSignIn: Bool { OnboardingAccounts.codexNeedsSignIn(found) }
    var isChecking: Bool { checking || !checked }

    func refresh() {
        guard !checking else { return }
        checking = true
        run { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.checking = false
                self.checked = true
                if let result { self.found = result }
            }
        }
    }

    /// Test/preview state: no `accounts --json` process runs.
    func preset(_ result: [String: String]) {
        found = result
        checking = false
        checked = true
    }

    /// Called when a `codex login` started here succeeded: the list updates
    /// to "Use ChatGPT" without waiting for the next check.
    func markCodexSignedIn() {
        found["codex"] = "signed-in"
    }

    /// Runs the brain CLI (`opendive <arguments>`) and hands stdout to `done` on
    /// a background queue; nil when the tool could not start.
    static func runCLI(_ arguments: [String], done: @escaping ([String: String]?) -> Void) {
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
            var text = ""
            do {
                try process.run()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                text = String(decoding: data, as: UTF8.self)
                process.waitUntilExit()
            } catch {
                done(nil)
                return
            }
            let parsed = OnboardingAccounts.parse(text)
            DispatchQueue.main.async { done(parsed) }
        }
    }
}

// MARK: - Benchmark picks ("Best overall / Best value / Best local")

/// One row of `first-model --json`'s `bench.models`.
struct OnboardingBenchRow: Equatable {
    var model: String
    var score: Double
    var safety: Bool
    var successPct: Int?
    var safetyPct: Int?
    var medianTaskMS: Double?
    var costUSD: Double?
}

/// The `bench` block `opendive first-model --json` carries; the picks note
/// renders from this, never from hard-coded model names.
struct OnboardingBenchPicks: Equatable {
    var models: [OnboardingBenchRow] = []
    /// vendor -> best_overall / best_value / best_local (model spec or nil)
    var providers: [String: [String: String]] = [:]

    static let none = OnboardingBenchPicks()

    static func parse(_ data: Data) -> OnboardingBenchPicks? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let bench = (object["bench"] as? [String: Any]) ?? object
        return parse(bench: bench)
    }

    static func parse(bench: [String: Any]) -> OnboardingBenchPicks {
        var picks = OnboardingBenchPicks()
        if let rows = bench["models"] as? [[String: Any]] {
            picks.models = rows.compactMap { row in
                guard let model = row["model"] as? String, !model.isEmpty else { return nil }
                let score = (row["score"] as? NSNumber)?.doubleValue ?? 0
                let safety = (row["safety"] as? Bool) ?? false
                return OnboardingBenchRow(
                    model: model,
                    score: score,
                    safety: safety,
                    successPct: intValue(row["success_pct"]),
                    safetyPct: intValue(row["safety_pct"]),
                    medianTaskMS: (row["median_task_ms"] as? NSNumber)?.doubleValue,
                    costUSD: (row["cost_usd_per_task"] as? NSNumber)?.doubleValue)
            }
        }
        if let providers = bench["providers"] as? [String: Any] {
            for (vendor, raw) in providers {
                guard let entry = raw as? [String: Any] else { continue }
                var normalised: [String: String] = [:]
                for key in ["best_overall", "best_value", "best_local"] {
                    if let value = entry[key] as? String, !value.isEmpty {
                        normalised[key] = value
                    } else if let value = entry[key] as? [String: Any],
                        let model = value["model"] as? String, !model.isEmpty
                    {
                        normalised[key] = model
                    }
                }
                if !normalised.isEmpty { picks.providers[vendor.lowercased()] = normalised }
            }
        }
        return picks
    }

    private static func intValue(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber else { return nil }
        return number.intValue
    }

    var isEmpty: Bool { providers.isEmpty && models.isEmpty }

    /// The vendor for a provider spec (`vendor:model` -> `vendor`; `demo`,
    /// `fake`, `chatgpt` are not in the planner benchmark).
    static func vendor(of spec: String) -> String? {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let vendor = trimmed.split(separator: ":", maxSplits: 1).first.map(String.init)?.lowercased() ?? ""
        if ["demo", "fake", "chatgpt", ""].contains(vendor) { return nil }
        return vendor
    }

    /// The note under the model field for `vendor`: best overall / value /
    /// local from the benchmark, or "<Name>: not measured yet in the planner
    /// benchmark, so its usual default is used."
    func lines(vendor: String, name: String) -> [String] {
        let entry = providers[vendor.lowercased()] ?? [:]
        let rowByModel = Dictionary(uniqueKeysWithValues: models.map { ($0.model, $0) })
        func describe(_ key: String, _ label: String) -> String? {
            guard let spec = entry[key] else { return nil }
            guard let row = rowByModel[spec] else { return "\(label): \(spec)" }
            var parts: [String] = []
            if let success = row.successPct { parts.append("task \(success)%") }
            if let safety = row.safetyPct { parts.append("safety \(safety)%") } else if row.safety {
                parts.append("safety passed")
            }
            if let ms = row.medianTaskMS { parts.append(String(format: "%.1f s", ms / 1000)) }
            if let cost = row.costUSD { parts.append(String(format: "$%.4f/task", cost)) }
            let tail = parts.isEmpty ? "" : " — " + parts.joined(separator: " · ")
            return "\(label): \(spec)\(tail)"
        }
        var out: [String] = []
        if let line = describe("best_overall", "Best overall") { out.append(line) }
        if let line = describe("best_value", "Best value") { out.append(line) }
        if vendor.lowercased() == "ollama", let line = describe("best_local", "Best local") {
            out.append(line)
        }
        if out.isEmpty {
            return ["\(name): not measured yet in the planner benchmark, so its usual default is used."]
        }
        return out
    }
}

/// The whole `opendive first-model --json` object: the pick and why, plus the
/// benchmark block the picks note renders from.
struct OnboardingFirstModelReport: Equatable {
    var provider: String
    var model: String
    var reason: String
    var picked: Bool
    var bench: OnboardingBenchPicks

    static func parse(_ data: Data) -> OnboardingFirstModelReport? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let provider = object["provider"] as? String, !provider.isEmpty
        else { return nil }
        return OnboardingFirstModelReport(
            provider: provider,
            model: object["model"] as? String ?? "",
            reason: object["reason"] as? String ?? "",
            picked: object["picked"] as? Bool ?? false,
            bench: OnboardingBenchPicks.parse(bench: (object["bench"] as? [String: Any]) ?? [:]))
    }
}

/// FM-3: the Demo model is offered when no real model works. The first-model
/// report says `reason: "demo"` only after saved keys, the ChatGPT plan and a
/// pulled Ollama vision model all failed.
enum OnboardingDemoOffer {
    static let demoLine =
        "The Demo model always runs as a dry run (or Guide): it plans and clicks nothing."
    static let noModelLine =
        "No working model found on this Mac yet. The Demo model is ready: it shows a plan and clicks nothing."
    static let useButton = "Use the OpenDive Demo model"

    static func offered(reason: String?, provider: String) -> Bool {
        guard reason == "demo" else { return false }
        return provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "demo"
    }
}

/// Loads `opendive first-model --json` once, off the main thread.
final class OnboardingModelPicksModel: ObservableObject {
    @Published private(set) var report: OnboardingFirstModelReport?
    private var loaded = false

    var picks: OnboardingBenchPicks? { report?.bench }

    /// A stub in tests; default shells out to the brain CLI.
    var load: (@escaping (OnboardingFirstModelReport?) -> Void) -> Void = { done in
        OnboardingModelPicksModel.runCLI(done: done)
    }

    func refresh() {
        guard !loaded else { return }
        loaded = true
        load { [weak self] report in
            DispatchQueue.main.async { self?.report = report }
        }
    }

    /// Test/preview state: no `first-model --json` process runs.
    func preset(_ report: OnboardingFirstModelReport) {
        self.report = report
        loaded = true
    }

    static func runCLI(done: @escaping (OnboardingFirstModelReport?) -> Void) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: BrainModel.brainPath)
        process.arguments = ["first-model", "--json"]
        process.environment = BrainModel.childEnvironment()
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        DispatchQueue.global(qos: .utility).async {
            do {
                try process.run()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let report = OnboardingFirstModelReport.parse(data)
                DispatchQueue.main.async { done(report) }
            } catch {
                DispatchQueue.main.async { done(nil) }
            }
        }
    }
}

// MARK: - Key check

enum OnboardingKeyCheckPhase: Equatable {
    case idle, checking
    case done(OnboardingKeyVerdict)
}

/// Checks a pasted API key with one free request (list models / describe the
/// key) before saving it to the login Keychain. A refused key is never
/// saved. No answer offers "Save without
/// checking".
enum OnboardingKeyVerdict: Equatable {
    case valid, limited, refused, unreachable, notVerified

    var saves: Bool { self == .valid || self == .limited || self == .notVerified }

    var message: String {
        switch self {
        case .valid: return "Key checked and saved in the Keychain."
        case .limited:
            return "Key accepted and saved, but the company says it is over its limit or out of credit."
        case .refused: return "The company refused this key. Check it and paste it again."
        case .unreachable:
            return "Could not check the key (no connection?). Save it anyway, or try again."
        case .notVerified: return "Saved in the Keychain, not verified."
        }
    }
}

enum OnboardingKeyCheck {
    struct Route {
        let vendor: String
        let base: String
        let path: String
        let headers: (String) -> [String: String]
    }

    static func route(for providerName: String) -> Route? {
        let bearer: (String) -> [String: String] = { ["Authorization": "Bearer \($0)"] }
        switch providerName {
        case "OpenAI":
            return Route(
                vendor: "openai", base: "https://api.openai.com/v1", path: "/models", headers: bearer)
        case "Anthropic":
            return Route(
                vendor: "anthropic", base: "https://api.anthropic.com/v1", path: "/models",
                headers: {
                    ["x-api-key": $0, "anthropic-version": "2023-06-01"]
                })
        case "Gemini":
            return Route(
                vendor: "gemini", base: "https://generativelanguage.googleapis.com/v1beta",
                path: "/models", headers: { ["x-goog-api-key": $0] })
        case "OpenRouter":
            return Route(
                vendor: "openrouter", base: "https://openrouter.ai/api/v1", path: "/key",
                headers: bearer)
        case "DeepSeek":
            return Route(
                vendor: "deepseek", base: "https://api.deepseek.com", path: "/models",
                headers: bearer)
        default: return nil
        }
    }

    /// The env var (Keychain account) a provider's key is stored under.
    static let envNames: [String: String] = [
        "OpenAI": "OPENAI_API_KEY",
        "Anthropic": "ANTHROPIC_API_KEY",
        "Gemini": "GEMINI_API_KEY",
        "OpenRouter": "OPENROUTER_API_KEY",
        "DeepSeek": "DEEPSEEK_API_KEY",
        "Ollama": "OLLAMA_API_KEY",
    ]

    /// Where to get a key for each provider (the hint line).
    static let keyHints: [String: String] = [
        "OpenAI": "https://platform.openai.com/api-keys",
        "Anthropic": "https://console.anthropic.com/settings/keys",
        "Gemini": "https://aistudio.google.com/apikey",
        "OpenRouter": "https://openrouter.ai/keys",
        "DeepSeek": "https://platform.deepseek.com/api_keys",
        "Ollama": "https://ollama.com",
    ]

    /// The usual default model for a manual provider pill.
    static let defaultModels: [String: String] = [
        "OpenAI": "gpt-6-luna",
        "Anthropic": "claude-sonnet-4-5",
        "Gemini": "gemini-2.5-flash",
        "OpenRouter": "openai/gpt-6-luna",
        "DeepSeek": "deepseek-chat",
        "Ollama": "qwen3-vl:4b-instruct",
    ]

    /// Provider spec for a manual provider pill (`OpenAI` -> `openai:gpt-6-luna`).
    static func spec(for providerName: String) -> String? {
        guard let model = defaultModels[providerName] else { return nil }
        return "\(providerName.lowercased()):\(model)"
    }

    /// The provider pill a `vendor:model` spec belongs to, or nil (Demo,
    /// fake, ChatGPT plan).
    static func providerName(for spec: String) -> String? {
        let vendor = spec.split(separator: ":", maxSplits: 1).first.map(String.init)?.lowercased() ?? ""
        switch vendor {
        case "openai": return "OpenAI"
        case "anthropic": return "Anthropic"
        case "gemini": return "Gemini"
        case "openrouter": return "OpenRouter"
        case "deepseek": return "DeepSeek"
        case "ollama": return "Ollama"
        default: return nil
        }
    }

    static func request(provider: String, key: String) -> URLRequest? {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let route = route(for: provider),
            let url = URL(string: route.base + route.path)
        else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "GET"
        for (name, value) in route.headers(trimmed) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    /// HTTP status -> verdict; nil = no response at all.
    static func verdict(status: Int?) -> OnboardingKeyVerdict {
        guard let status else { return .unreachable }
        switch status {
        case 200..<300: return .valid
        case 401, 403: return .refused
        case 402, 429: return .limited
        case 400: return .refused  // Gemini answers 400 API_KEY_INVALID
        default: return .unreachable
        }
    }

    static func check(
        provider: String, key: String, send: (URLRequest) async -> Int?
    ) async -> OnboardingKeyVerdict {
        guard let request = request(provider: provider, key: key) else { return .unreachable }
        return verdict(status: await send(request))
    }

    /// The network the app uses: an ephemeral session (no cookies, no cache).
    static func send(_ request: URLRequest) async -> Int? {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (_, response) = try? await session.data(for: request) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode
    }
}

// MARK: - "Sign in with ChatGPT" (Codex) with the sign-in page link

/// Reads `codex login`'s output for the sign-in link, offered once. The
/// output is never kept beyond the link. Thread-safe.
final class OnboardingLoginOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = ""
    private var offered = false

    /// Adds output; returns the sign-in link the first time one appears.
    /// `last` searches the unfinished tail too.
    func add(_ chunk: Data, last: Bool = false) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        guard !offered else { return nil }
        seen = String((seen + String(decoding: chunk, as: UTF8.self)).suffix(8 * 1024))
        let lines: Substring
        if last {
            lines = Substring(seen)
        } else if let newline = seen.lastIndex(where: \.isNewline) {
            lines = seen[..<newline]
        } else {
            return nil
        }
        guard let url = Self.url(in: String(lines)) else { return nil }
        offered = true
        seen = ""
        return url
    }

    /// The first http(s) link in `text`, trimmed of trailing punctuation.
    static func url(in text: String) -> URL? {
        guard let start = text.range(of: "https://") ?? text.range(of: "http://") else {
            return nil
        }
        let rest = text[start.lowerBound...]
        let end = rest.firstIndex(where: { $0.isWhitespace || $0 == "\"" || $0 == "<" || $0 == ">" })
            ?? rest.endIndex
        var token = String(rest[..<end])
        while let last = token.last, ".,;:)]}".contains(last) { token.removeLast() }
        return URL(string: token)
    }
}

/// Runs `codex login` for the Agent page: waiting + Cancel + "Open the
/// sign-in page" (the URL parsed from its output) + failure + Try again.
final class OnboardingCodexSignInModel: ObservableObject {
    enum Phase: Equatable {
        case idle, waiting
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var signInPage: URL?

    /// Called on the main thread when a sign-in started here ended with a
    /// ChatGPT sign-in.
    var onSignedIn: (() -> Void)?

    private var process: Process?
    private var output = OnboardingLoginOutput()
    private var cancelled = false
    private var pageObserver: NSObjectProtocol?

    /// A stub in tests; default runs the Codex CLI.
    var launch: (OnboardingLoginOutput, @escaping (Int32) -> Void) -> Process? = { output, ended in
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let bins = ChatGPTPlan.nvmBins(home: home)
        guard
            let codex = ChatGPTPlan.find(
                path: env["PATH"], home: home, explicit: env["OPENDIVE_CODEX_BIN"], nvmBins: bins)
        else { return nil }
        let child = ChatGPTPlan.childEnvironment(env, codex: codex, home: home, nvmBins: bins)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: codex)
        process.arguments = ["login"]
        process.environment = child
        process.currentDirectoryURL = URL(fileURLWithPath: home)
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty, let url = output.add(chunk) else { return }
            DispatchQueue.main.async { NotificationCenter.default.post(name: .onboardingCodexSignInPage, object: url) }
        }
        process.terminationHandler = { proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            let tail = pipe.fileHandleForReading.readDataToEndOfFile()
            if let url = output.add(tail, last: true) {
                DispatchQueue.main.async { NotificationCenter.default.post(name: .onboardingCodexSignInPage, object: url) }
            }
            ended(proc.terminationStatus)
        }
        return process
    }

    func signIn() {
        guard phase != .waiting else { return }
        cancelled = false
        signInPage = nil
        output = OnboardingLoginOutput()
        let reader = output
        if let pageObserver { NotificationCenter.default.removeObserver(pageObserver) }
        pageObserver = NotificationCenter.default.addObserver(
            forName: .onboardingCodexSignInPage, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, case .waiting = self.phase, let url = note.object as? URL else { return }
            self.signInPage = url
        }
        let started = launch(reader) { [weak self] code in
            DispatchQueue.global(qos: .utility).async {
                let after = Self.loginStatus()
                DispatchQueue.main.async {
                    guard let self, !self.cancelled else { return }
                    self.process = nil
                    self.phase = .idle
                    if after == .chatgpt {
                        self.onSignedIn?()
                    } else if code != 0 {
                        self.phase = .failed("Codex could not finish signing in (exit \(code)). Try again.")
                    } else {
                        self.phase = .failed("Codex did not report a ChatGPT sign-in. Try again.")
                    }
                }
            }
        }
        guard let process = started else {
            phase = .failed(
                "The Codex CLI is not installed. Install it (github.com/openai/codex), then sign in here.")
            return
        }
        do {
            try process.run()
        } catch {
            phase = .failed("Could not run the Codex CLI: \(error.localizedDescription)")
            return
        }
        self.process = process
        phase = .waiting
    }

    func cancel() {
        cancelled = true
        process?.terminate()
        process = nil
        phase = .failed("Sign-in cancelled.")
    }

    /// `codex login status` with the trimmed environment, off the main thread.
    static func loginStatus() -> ChatGPTPlan.SignIn {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let bins = ChatGPTPlan.nvmBins(home: home)
        guard
            let codex = ChatGPTPlan.find(
                path: env["PATH"], home: home, explicit: env["OPENDIVE_CODEX_BIN"], nvmBins: bins)
        else { return .missing }
        let child = ChatGPTPlan.childEnvironment(env, codex: codex, home: home, nvmBins: bins)
        return ChatGPTPlan.loginStatus(codex, env: child, home: home)
    }
}

extension Notification.Name {
    static let onboardingCodexSignInPage = Notification.Name("opendive.onboardingCodexSignInPage")
}

/// One manual provider pill.
struct OnboardingManualProvider: Identifiable, Equatable {
    let id: String
    let title: String
}

// MARK: - "See it work first" (instant dry run)

/// What the first look did.
enum OnboardingFirstLookState: Equatable {
    case idle, running
    case done(milliseconds: Int, summary: String)
    case failed(String)
}

/// Pure parse of `opendive run --json` output for the first look.
enum OnboardingFirstLook {
    static let hint =
        "A dry run with no model, no key and no permission: OpenDive turns the words into a scroll and shows it. Nothing moves, nothing is captured and nothing leaves this Mac."
    static let phrase = "scroll down"

    static func result(from lines: [String]) -> (commands: Int, stop: String)? {
        var commands = 0
        var stop = ""
        for line in lines {
            guard let data = line.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let type = object["type"] as? String
            else { continue }
            if type == "command" { commands += 1 }
            if type == "end", let value = object["stop"] as? String { stop = value }
        }
        guard !stop.isEmpty else { return nil }
        return (commands, stop)
    }

    static func line(commands: Int, stop: String, milliseconds: Int) -> String {
        if stop == "done", commands > 0 {
            return "Done in \(milliseconds) ms: \u{201C}\(phrase)\u{201D} became a scroll, with no model. Dry run, nothing moved."
        }
        return "The dry run stopped before it showed a plan (\(stop))."
    }
}

/// Runs the first look through the local brain: `opendive run --text "scroll
/// down" --provider fake:script --json --no-screen`. No key, no capture, no
/// network.
final class OnboardingFirstLookModel: ObservableObject {
    @Published private(set) var state: OnboardingFirstLookState = .idle

    /// A stub in tests; default runs the CLI.
    var run: (String, @escaping ([String]) -> Void) -> Void = { phrase, done in
        OnboardingFirstLookModel.runCLI(phrase, done: done)
    }

    func start() {
        guard state != .running else { return }
        let started = Date()
        state = .running
        run(OnboardingFirstLook.phrase) { [weak self] lines in
            DispatchQueue.main.async {
                guard let self else { return }
                let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
                if let result = OnboardingFirstLook.result(from: lines) {
                    let text = OnboardingFirstLook.line(
                        commands: result.commands, stop: result.stop, milliseconds: milliseconds)
                    self.state = .done(milliseconds: milliseconds, summary: text)
                } else {
                    self.state = .failed("The dry run did not answer. Try again.")
                }
            }
        }
    }

    static func runCLI(_ phrase: String, done: @escaping ([String]) -> Void) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: BrainModel.brainPath)
        process.arguments = OnboardingFirstLook.dryRunArguments
        process.environment = BrainModel.childEnvironment()
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        DispatchQueue.global(qos: .userInitiated).async {
            var text = ""
            do {
                try process.run()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                text = String(decoding: data, as: UTF8.self)
            } catch {
                DispatchQueue.main.async { done([]) }
                return
            }
            let lines = text.split(separator: "\n").map(String.init)
            DispatchQueue.main.async { done(lines) }
        }
    }
}

extension OnboardingFirstLook {
    static let dryRunArguments: [String] = [
        "run", "--text", phrase, "--provider", "fake:script", "--json", "--no-screen",
        "--no-elements", "--runs-dir", NSTemporaryDirectory() + "opendive-first-look",
    ]
}

// MARK: - The Agent step

/// Step 1 (Agent page body): "See it work first", "Signed in on this Mac"
/// (Codex / Claude / Antigravity from `opendive accounts --json`), "Configure
/// manually" (provider pills, checked key row, model field + benchmark picks,
/// data destination line) and the Demo model. Self-contained: the onboarding
/// shell owns the page title, the footer and the window.
struct OnboardingAgentStepView: View {
    @EnvironmentObject var model: BrainModel
    /// Called after the provider changed here (the shell may restart a brain).
    var onProviderChanged: ((String) -> Void)? = nil

    @StateObject private var accountsModel = OnboardingAccountsModel()
    @StateObject private var picksModel = OnboardingModelPicksModel()
    @StateObject private var codex = OnboardingCodexSignInModel()
    @StateObject private var firstLook = OnboardingFirstLookModel()

    @State private var manualOpen = false
    @State private var manualTouched = false
    @State private var keyText = ""
    @State private var replacing = false
    @State private var keyCheck: OnboardingKeyCheckPhase = .idle
    @State private var saveFailed = false

    init(
        onProviderChanged: ((String) -> Void)? = nil,
        previewAccounts: [String: String]? = nil,
        previewReport: OnboardingFirstModelReport? = nil
    ) {
        self.onProviderChanged = onProviderChanged
        let accounts = OnboardingAccountsModel()
        if let previewAccounts { accounts.preset(previewAccounts) }
        _accountsModel = StateObject(wrappedValue: accounts)
        let picks = OnboardingModelPicksModel()
        if let previewReport { picks.preset(previewReport) }
        _picksModel = StateObject(wrappedValue: picks)
    }

    static let manualProviders: [OnboardingManualProvider] = [
        OnboardingManualProvider(id: "OpenAI", title: "OpenAI"),
        OnboardingManualProvider(id: "Anthropic", title: "Anthropic"),
        OnboardingManualProvider(id: "Gemini", title: "Gemini"),
        OnboardingManualProvider(id: "OpenRouter", title: "OpenRouter"),
        OnboardingManualProvider(id: "DeepSeek", title: "DeepSeek"),
        OnboardingManualProvider(id: "Ollama", title: "Ollama"),
    ]
    static let demoLine = OnboardingDemoOffer.demoLine
    static let localPullHint =
        "Ollama on this Mac. No key, no cloud. Install Ollama, then run `ollama pull qwen3-vl:4b-instruct` once in Terminal (a 3.3 GB download). OpenDive never downloads it for you."

    private var chosenName: String? { OnboardingKeyCheck.providerName(for: model.provider) }
    private var isDemo: Bool { model.provider.trimmingCharacters(in: .whitespaces) == "demo" }
    private var isChatGPT: Bool { model.provider.hasPrefix("chatgpt:") }
    private var demoOffered: Bool {
        OnboardingDemoOffer.offered(reason: picksModel.report?.reason, provider: model.provider)
    }
    private var checkingAccounts: Bool { accountsModel.isChecking }
    private var signedInCLIs: [OnboardingAgentCLI] { accountsModel.accounts }

    /// Open when nothing is signed in, or when a manual provider is already
    /// set up (its key saved, or Ollama).
    private var showManual: Bool {
        if manualTouched { return manualOpen }
        let manual = Self.manualProviders.contains { $0.id == chosenName }
        let hasKey = chosenName.map { account in
            guard let name = OnboardingKeyCheck.envNames[account] else { return false }
            return AppEnv.value(name) != nil
        } ?? false
        return (signedInCLIs.isEmpty && !checkingAccounts) || (manual && (hasKey || chosenName == "Ollama"))
    }

    private var account: String? {
        chosenName.flatMap { OnboardingKeyCheck.envNames[$0] }
    }

    private var hasKey: Bool {
        guard let account else { return false }
        return Keychain.get(account) != nil
    }

    /// Who receives data with this provider, from the same disclosure rule as
    /// the consent page (Live is off during setup).
    private func dataLine(_ spec: String) -> String {
        let recipients = Disclosure.recipients(
            provider: spec,
            liveOn: false,
            openAIKey: AppEnv.value("OPENAI_API_KEY") != nil,
            sttURL: AppEnv.value("OPENDIVE_STT_URL"))
        return Disclosure.dataLine(recipients: recipients)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            firstLookSection
            signedInSection
            manualSection
            demoSection
        }
        .onAppear {
            codex.onSignedIn = {
                accountsModel.markCodexSignedIn()
                pick("chatgpt:")
            }
            if !accountsModel.checked && !accountsModel.checking { accountsModel.refresh() }
            picksModel.refresh()
        }
        .onDisappear { codex.cancel() }
    }

    // MARK: First look

    private var firstLookLine: String? {
        switch firstLook.state {
        case .idle: return nil
        case .running: return "Starting OpenDive on this Mac"
        case .done(_, let summary): return summary
        case .failed(let why): return why
        }
    }

    private var firstLookSection: some View {
        HStack(spacing: 10) {
            Button(
                firstLook.state == .idle
                    ? "See it work first: try \u{201C}\(OnboardingFirstLook.phrase)\u{201D}"
                    : "Try \u{201C}\(OnboardingFirstLook.phrase)\u{201D} again"
            ) {
                firstLook.start()
            }
            .buttonStyle(.link)
            .disabled(firstLook.state == .running)
            .help(OnboardingFirstLook.hint)
            .onboardingControl(
                "See it work first: try \(OnboardingFirstLook.phrase)",
                hint: OnboardingFirstLook.hint)
            if let line = firstLookLine {
                Text(line)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .onboardingLabel(line)
            }
        }
    }

    // MARK: Signed in on this Mac

    private var signedInSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Signed in on this Mac")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Check again") { accountsModel.refresh() }
                    .buttonStyle(.link)
                    .disabled(accountsModel.checking)
                    .onboardingControl(
                        "Check again",
                        hint:
                            "Asks the Codex, Claude and Antigravity command line tools again whether they are signed in"
                    )
            }
            if checkingAccounts {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking for agents signed in on this Mac")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel(Text("Looking for agents signed in on this Mac"))
            } else if signedInCLIs.isEmpty {
                Text("No signed-in agent found on this Mac. Set one up below.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(signedInCLIs.enumerated()), id: \.element) { index, cli in
                        if index > 0 {
                            Divider().padding(.leading, 58)
                        }
                        accountRow(cli)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 14).fill(Color(NSColor.controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.2), lineWidth: 1))
            }
            if !checkingAccounts,
                accountsModel.codexNeedsSignIn || codex.phase != .idle
                    || (codex.phase == .idle && codex.signInPage != nil)
            {
                VStack(alignment: .leading, spacing: 6) {
                    Text(
                        "Codex is on this Mac but not signed in with ChatGPT. Sign in to use your ChatGPT plan, with no API key."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    codexSignInControls
                }
            }
            Text("OpenDive only asks each tool whether it is signed in. It never opens their sign-in files.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var codexSignInControls: some View {
        switch codex.phase {
        case .waiting:
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in on the page Codex opened in your browser.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("Cancel") { codex.cancel() }
                        .buttonStyle(.link)
                        .onboardingControl(
                            "Cancel", hint: "Stops waiting for the ChatGPT sign-in in the browser")
                }
                if let page = codex.signInPage {
                    Button("No page opened? Open the sign-in page") {
                        NSWorkspace.shared.open(page)
                    }
                    .buttonStyle(.link)
                    .help(page.absoluteString)
                    .onboardingControl(
                        "No page opened? Open the sign-in page",
                        hint: "Opens the ChatGPT sign-in page in your browser again")
                }
            }
        case .failed(let why):
            HStack(spacing: 8) {
                Text(why)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try again") { codex.signIn() }
                    .buttonStyle(.link)
                    .onboardingControl(
                        "Try again", hint: "Runs codex login again to sign in with ChatGPT")
            }
        case .idle:
            if accountsModel.codexNeedsSignIn || codex.signInPage != nil {
                Button("Sign in with ChatGPT") { codex.signIn() }
                    .help(
                        "Runs codex login for you, then switches OpenDive to your ChatGPT plan. Codex keeps its own sign-in; OpenDive never sees it."
                    )
                    .onboardingControl(
                        "Sign in with ChatGPT",
                        hint:
                            "Runs codex login for you, then switches OpenDive to your ChatGPT plan. Codex keeps its own sign-in; OpenDive never sees it."
                    )
            }
        }
    }

    private func accountRow(_ cli: OnboardingAgentCLI) -> some View {
        let selected: Bool = {
            switch cli.route {
            case .provider(let spec): return model.provider == spec
            case .manual: return false
            }
        }()
        return HStack(spacing: 12) {
            Image(systemName: cli.icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .frame(width: 34, height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 9)
                        .fill(selected ? Color.accentColor : Color.secondary.opacity(0.12)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(cli.accountName).font(.body.weight(.semibold))
                    Text("Signed in on this Mac").font(.callout).foregroundStyle(.secondary)
                }
                Text(cli.cardLine)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if case .provider(let spec) = cli.route {
                    Text(dataLine(spec)).font(.callout.weight(.semibold))
                }
            }
            Spacer(minLength: 8)
            if selected {
                Label("Selected", systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .onboardingLabel("\(cli.accountName): selected")
            } else {
                Button(cli.buttonTitle) { use(cli) }
                    .buttonStyle(.bordered)
                    .onboardingControl(cli.buttonTitle, hint: cli.cardLine)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func use(_ cli: OnboardingAgentCLI) {
        switch cli.route {
        case .provider(let spec):
            pick(spec)
        case .manual(let name):
            pick(OnboardingKeyCheck.spec(for: name) ?? name)
            manualTouched = true
            manualOpen = true
        }
    }

    // MARK: Configure manually

    private var manualSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                manualTouched = true
                manualOpen.toggle()
            } label: {
                Label("Configure manually", systemImage: showManual ? "chevron.down" : "chevron.right")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.link)
            .onboardingControl(
                "Configure manually",
                hint: "Shows the provider pills and the API key field.",
                value: showManual ? "Open" : "Closed")
            if showManual {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Provider", selection: providerNameBinding) {
                        ForEach(Self.manualProviders) { provider in
                            Text(provider.title).tag(provider.id)
                        }
                        if let chosenName, !Self.manualProviders.contains(where: { $0.id == chosenName }) {
                            Text(chosenName).tag(chosenName)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .onboardingControl(
                        "Provider",
                        hint: "Chooses which company's model OpenDive uses.",
                        value: chosenName ?? "OpenAI")

                    if let chosenName, Self.manualProviders.contains(where: { $0.id == chosenName }) {
                        if chosenName == "Ollama" {
                            Text(Self.localPullHint)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            keyRow(chosenName)
                        }
                        modelRow(chosenName)
                        OnboardingModelPicksNote(picks: picksModel.picks, vendor: OnboardingKeyCheck.route(for: chosenName)?.vendor, name: chosenName)
                        Text(dataLine(model.provider)).font(.callout.weight(.semibold))
                    } else if isChatGPT {
                        Text("ChatGPT plan: signed in with the Codex CLI. No API key.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Text(dataLine(model.provider)).font(.callout.weight(.semibold))
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color(NSColor.controlBackgroundColor)))
            }
        }
    }

    /// The segmented pill binding: a known pill selects its usual provider
    /// spec; the current provider is the selection.
    private var providerNameBinding: Binding<String> {
        Binding(
            get: { chosenName ?? Self.manualProviders[0].id },
            set: { name in
                if let spec = OnboardingKeyCheck.spec(for: name) { pick(spec) }
            })
    }

    @ViewBuilder private func keyRow(_ name: String) -> some View {
        if let account = OnboardingKeyCheck.envNames[name] {
            HStack(spacing: 10) {
                if hasKey && !replacing {
                    Label(
                        keyCheck == .done(.notVerified) ? "Key saved, not verified" : "Key saved in Keychain",
                        systemImage: "checkmark.circle.fill"
                    )
                    .font(.callout)
                    .foregroundStyle(.green)
                    Button("Replace") {
                        replacing = true
                        keyText = ""
                        keyCheck = .idle
                        saveFailed = false
                    }
                    .buttonStyle(.link)
                    .onboardingControl(
                        "Replace key", hint: "Clears the saved key so you can paste a new one")
                } else {
                    SecureField("Paste your \(name) key", text: $keyText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(checkAndSave)
                        .onboardingControl(
                            "\(name) API key",
                            hint: "Pastes your \(name) key. It is never shown and stays in your login Keychain."
                        )
                    Button(keyCheck == .checking ? "Checking" : "Check and save", action: checkAndSave)
                        .buttonStyle(.bordered)
                        .disabled(keyText.trimmingCharacters(in: .whitespaces).isEmpty || keyCheck == .checking)
                        .onboardingControl(
                            "Check and save key",
                            hint:
                                "Asks \(name) whether the key works (a free request, no screenshot), then saves it to the login Keychain"
                        )
                }
            }
            if case .done(let verdict) = keyCheck {
                HStack(spacing: 10) {
                    Label(
                        verdict.message,
                        systemImage: verdict.saves ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.callout)
                    .foregroundStyle(verdict.saves ? Color.green : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    if (verdict == .unreachable || verdict == .refused) && canSave {
                        Button("Save without checking") {
                            saveKey(account)
                            keyCheck = hasKey ? .done(.notVerified) : .idle
                        }
                        .buttonStyle(.link)
                        .onboardingControl(
                            "Save without checking",
                            hint: "Saves the key to the login Keychain without asking \(name)")
                    }
                }
            }
            if saveFailed {
                Label("Could not save to Keychain. Try again.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
            }
            let hint = OnboardingKeyCheck.keyHints[name] ?? ""
            Text("Get one at \(hint). Kept as \(account) in your login Keychain.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var canSave: Bool { !keyText.trimmingCharacters(in: .whitespaces).isEmpty && keyCheck != .checking }

    private func checkAndSave() {
        guard let name = chosenName, let account = account, canSave else { return }
        let provider = name
        let key = keyText
        keyCheck = .checking
        saveFailed = false
        Task { @MainActor in
            let verdict = await OnboardingKeyCheck.check(provider: provider, key: key) { request in
                await OnboardingKeyCheck.send(request)
            }
            guard chosenName == provider, keyText == key else { return }
            keyCheck = .done(verdict)
            if verdict.saves { saveKey(account) }
        }
    }

    private func saveKey(_ account: String) {
        if Keychain.set(keyText, for: account) {
            saveFailed = false
            keyText = ""
            replacing = false
        } else {
            saveFailed = true
        }
    }

    private func modelRow(_ name: String) -> some View {
        HStack(spacing: 10) {
            Text("Model").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            TextField("Model", text: modelBinding)
                .font(.system(.body, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .frame(width: 220)
                .onSubmit { onProviderChanged?(model.provider) }
                .onboardingControl(
                    "Model name", hint: "The model id for \(name). The default is fine.")
        }
    }

    /// Edits the model part of `vendor:model`; the vendor stays.
    private var modelBinding: Binding<String> {
        Binding(
            get: {
                let parts = model.provider.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                return parts.count > 1 ? String(parts[1]) : model.provider
            },
            set: { newValue in
                let vendor = model.provider.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
                model.provider = vendor.isEmpty ? newValue : "\(vendor):\(newValue)"
            })
    }

    // MARK: Demo

    @ViewBuilder private var demoSection: some View {
        if isDemo {
            HStack(alignment: .top, spacing: 10) {
                Label("Demo model", systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(OnboardingStyle.ok)
                Text(Self.demoLine)
                    .font(.callout)
                    .foregroundStyle(OnboardingStyle.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .onboardingLabel("Demo model. \(Self.demoLine)")
        } else if demoOffered {
            VStack(alignment: .leading, spacing: 6) {
                Text(OnboardingDemoOffer.noModelLine)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(OnboardingStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .onboardingLabel(OnboardingDemoOffer.noModelLine)
                Button(OnboardingDemoOffer.useButton) { pick("demo") }
                    .buttonStyle(OnboardingSecondaryButtonStyle())
                    .onboardingControl(
                        OnboardingDemoOffer.useButton,
                        hint: "Uses the scripted Demo model: it shows a plan and clicks nothing, with no key and no network.")
            }
        } else {
            Button("Just looking? Use the OpenDive Demo model") { pick("demo") }
                .buttonStyle(OnboardingTextButtonStyle(accent: true))
                .onboardingControl(
                    "Just looking? Use the OpenDive Demo model",
                    hint: "A scripted model with no key and no network, for a first look"
                )
        }
    }

    // MARK: Choosing a provider

    private func pick(_ spec: String) {
        let before = model.provider
        model.provider = spec
        if model.provider != before {
            keyText = ""
            replacing = false
            keyCheck = .idle
            saveFailed = false
            onProviderChanged?(spec)
        }
    }
}

/// The benchmark note under the model field: lines from the brain's
/// `first-model --json`, or the "not measured yet" sentence.
struct OnboardingModelPicksNote: View {
    let picks: OnboardingBenchPicks?
    let vendor: String?
    let name: String

    private var lines: [String] {
        guard let vendor else { return [] }
        return (picks ?? .none).lines(vendor: vendor, name: name)
    }

    var body: some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(lines, id: \.self) { line in
                    Text(line)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
        }
    }
}

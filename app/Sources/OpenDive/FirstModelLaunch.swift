import Foundation

/// FM-2: the slow refinement of the first-launch model pick.
///
/// At launch the app asks `opendive first-model --json --fast` for a pick from
/// saved keys and the benchmark only, applies it when the user has not chosen a
/// model (`opendive.providerPickedForMe`), then runs the slow checks off the
/// main thread (`opendive first-model --json`: Codex sign-in and pulled Ollama
/// models, each with a short timeout) and re-picks. The re-pick is applied only
/// while the user still has not chosen a model and it names a different
/// provider, so the first connect is never held up and an explicit choice
/// always wins.
enum FirstModelLaunch {
    /// True while the current provider is the app's pick, not a user choice.
    static let pickedKey = "opendive.providerPickedForMe"
    /// The provider spec the app picked; a different saved provider means the
    /// user chose one themselves, which always wins.
    static let pickedValueKey = "opendive.providerPickedValue"
    /// Hard caps for the fast pick and the slow re-pick child processes.
    static let fastTimeout: TimeInterval = 2.0
    static let slowTimeout: TimeInterval = 6.0

    struct Pick: Equatable {
        var provider: String
        var model: String
        var reason: String

        init(provider: String, model: String = "", reason: String = "") {
            self.provider = provider
            self.model = model
            self.reason = reason
        }

        /// Parses `first-model --json`; nil for no answer, bad JSON or no provider.
        init?(json: Data) {
            guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
                let provider = object["provider"] as? String
            else { return nil }
            let trimmed = provider.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            self.provider = trimmed
            self.model = object["model"] as? String ?? ""
            self.reason = object["reason"] as? String ?? ""
        }
    }

    /// True when the current provider is the app's pick, not a user's choice.
    /// Unset with no saved provider means a fresh install: nothing has been
    /// chosen yet. Unset with a saved provider is an existing install, which
    /// keeps its provider (FM-1).
    static func isPickedForMe(defaults: UserDefaults = .standard) -> Bool {
        let saved =
            (defaults.string(forKey: BrainModel.providerKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if defaults.object(forKey: pickedKey) != nil {
            guard defaults.bool(forKey: pickedKey) else { return false }
            // A provider changed in Settings since the app picked is the
            // user's own choice; never replace it with a re-pick.
            if let picked = defaults.string(forKey: pickedValueKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !picked.isEmpty, !saved.isEmpty, picked != saved
            {
                return false
            }
            return true
        }
        return saved.isEmpty
    }

    /// Stores that the provider is the app's own pick (set after applying one).
    static func markPickedForMe(provider: String? = nil, defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: pickedKey)
        if let provider {
            defaults.set(
                provider.trimmingCharacters(in: .whitespacesAndNewlines),
                forKey: pickedValueKey)
        }
    }

    /// Stores that the user chose a model or provider themselves (never re-picked).
    static func markUserChoice(defaults: UserDefaults = .standard) {
        defaults.set(false, forKey: pickedKey)
    }

    /// The brain CLI arguments: `fast` skips the two slow checks.
    static func arguments(fast: Bool) -> [String] {
        fast ? ["first-model", "--json", "--fast"] : ["first-model", "--json"]
    }

    /// The provider to switch to after a pick, or nil to keep `current`.
    /// `pickedForMe` is false once the user chose a model: that choice always
    /// wins. An empty or unchanged pick changes nothing.
    static func refinement(current: String, pickedForMe: Bool, candidate: Pick?) -> String? {
        guard pickedForMe, let candidate else { return nil }
        let next = candidate.provider.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = current.trimmingCharacters(in: .whitespacesAndNewlines)
        return next.isEmpty || next == now ? nil : next
    }

    /// The fast pick at launch uses the same rule as the slow one.
    static func initial(current: String, pickedForMe: Bool, candidate: Pick?) -> String? {
        refinement(current: current, pickedForMe: pickedForMe, candidate: candidate)
    }

    /// Codex is signed in with ChatGPT as `accounts --json` reports it.
    static func codexSignedIn(_ accounts: [String: String]) -> Bool {
        accounts["codex"] == "signed-in"
    }

    /// Pulled Ollama model ids from the daemon's `/v1/models` JSON.
    static func ollamaModelIDs(_ data: Data) -> [String] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let rows = object["data"] as? [[String: Any]]
        else { return [] }
        return rows.compactMap { row in
            guard let id = row["id"] as? String else { return nil }
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    /// The pulled Ollama vision model to pick, or nil when none can see the
    /// screen. Kept in step with `first_model.vision_model`.
    static func visionModel(_ models: [String]) -> String? {
        let names = models.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if names.contains("qwen3-vl:4b-instruct") { return "qwen3-vl:4b-instruct" }
        let hints = [
            "qwen3-vl", "qwen2.5vl", "qwen3.5", "holo", "llava", "llama3.2-vision", "minicpm-v",
            "moondream", "gemma3", "granite3.2-vision", "mistral-small3", "-vl", "vision",
        ]
        return names.first { name in hints.contains { name.lowercased().contains($0) } }
    }

    /// A check's timeout, never longer than the slow-refinement cap.
    static func cappedTimeout(_ seconds: TimeInterval) -> TimeInterval {
        min(max(seconds, 0.5), slowTimeout)
    }

    /// FM-2: the AppDelegate launch hook — call once from
    /// `applicationDidFinishLaunching`. Runs the fast pick at launch, then the
    /// slow re-pick off the main thread; the provider changes only while the
    /// user has not chosen a model. Nothing runs when `OPENDIVE_PROVIDER`
    /// pins the provider (smoke tests, scripted runs) or the user already
    /// chose (also an existing install with a saved provider).
    static func bootstrap(
        model: BrainModel,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard,
        runner: FirstModelLaunchRunner = FirstModelLaunchRunner()
    ) {
        let pinned = (environment["OPENDIVE_PROVIDER"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard pinned.isEmpty, isPickedForMe(defaults: defaults) else { return }
        runner.refine(
            current: { model.provider },
            pickedForMe: { isPickedForMe(defaults: defaults) },
            apply: { next in
                model.provider = next
                markPickedForMe(provider: next, defaults: defaults)
            })
    }
}

/// Runs `opendive first-model --json` off the main thread with a hard cap on
/// the child, then hands the pick back on the main queue.
struct FirstModelLaunchRunner {
    /// A stub in tests; default shells out to the brain CLI.
    var run: ([String], TimeInterval, @escaping (FirstModelLaunch.Pick?) -> Void) -> Void = {
        arguments, timeout, done in
        FirstModelLaunchRunner.runCLI(arguments, timeout: timeout, done: done)
    }

    static func runCLI(
        _ arguments: [String], timeout: TimeInterval,
        done: @escaping (FirstModelLaunch.Pick?) -> Void
    ) {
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
            var result: FirstModelLaunch.Pick?
            do {
                try process.run()
                let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler {
                    if process.isRunning { process.terminate() }
                }
                timer.resume()
                defer { timer.cancel() }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus == 0 { result = FirstModelLaunch.Pick(json: data) }
            } catch {
                result = nil
            }
            DispatchQueue.main.async { done(result) }
        }
    }

    /// The launch sequence: the fast pick is applied when the user has not
    /// chosen, then the slow re-pick is applied only if the user still has not
    /// chosen meanwhile and the provider changed. `apply` gets the provider
    /// spec to switch to; it runs on the main queue.
    func refine(
        current: @escaping () -> String,
        pickedForMe: @escaping () -> Bool,
        apply: @escaping (String) -> Void
    ) {
        run(FirstModelLaunch.arguments(fast: true), FirstModelLaunch.fastTimeout) { fast in
            if let next = FirstModelLaunch.initial(
                current: current(), pickedForMe: pickedForMe(), candidate: fast)
            {
                apply(next)
            }
            self.run(FirstModelLaunch.arguments(fast: false), FirstModelLaunch.slowTimeout) { slow in
                if let next = FirstModelLaunch.refinement(
                    current: current(), pickedForMe: pickedForMe(), candidate: slow)
                {
                    apply(next)
                }
            }
        }
    }
}

import Darwin
import Foundation

/// "Copy a report": what a person can paste into an issue so a "does not
/// work" report arrives with evidence. It never holds a key, the text of a
/// task, or anything seen on screen:
///
/// - facts are settings and states the app already shows (versions, mode,
///   provider name, which grants are on, whether a key is saved);
/// - from the app log only an allowlist of line shapes is kept (startup,
///   errors, update checks, connection lines), each with keys redacted,
///   quoted text blanked and the home folder shortened. `transcript:`,
///   `live ui:` and `[live]` lines (what the user said or the model saw)
///   are dropped; every other line is counted, not copied.
enum DiagnosticReport {
    struct Facts: Equatable {
        var appVersion: String
        var macOS: String
        var macModel: String
        var mode: String
        var provider: String
        /// "saved", "missing" or "not-needed".
        var providerKey: String
        var brain: String
        var permissions: Permissions
        /// The problem the app showed last (its own words), if any.
        var lastProblem: String?

        init(
            appVersion: String, macOS: String, macModel: String, mode: String, provider: String,
            providerKey: String, brain: String, permissions: Permissions,
            lastProblem: String? = nil
        ) {
            self.appVersion = appVersion
            self.macOS = macOS
            self.macModel = macModel
            self.mode = mode
            self.provider = provider
            self.providerKey = providerKey
            self.brain = brain
            self.permissions = permissions
            self.lastProblem = lastProblem
        }
    }

    struct Permissions: Equatable {
        var accessibility: Bool
        var screenRecording: Bool
        var microphone: Bool
    }

    /// What the user is told before copying.
    static let contents =
        "Copies the app and macOS versions, mode, model name, which permissions are on, "
        + "whether a key is saved, and error lines from the app log, for a GitHub issue. "
        + "No keys, no task text, no transcript and nothing seen on screen."

    /// Lines kept from each log, newest last.
    static let logLines = 200
    static let lineLimit = 300

    /// The report as plain text. `logs` are (file name, contents), current
    /// first. `secrets` are the saved keys, removed wherever they appear.
    static func text(
        _ f: Facts, logs: [(name: String, text: String)], secrets: [String],
        home: String = NSHomeDirectory()
    ) -> String {
        func clean(_ s: String) -> String { scrub(s, secrets: secrets, home: home) }
        var out = ["OpenDive report (no keys, no task text, no screen content)", ""]
        out.append("App: \(f.appVersion)")
        out.append("macOS: \(f.macOS)")
        out.append("Mac: \(f.macModel)")
        out.append("Mode: \(clean(f.mode))")
        out.append("Model: \(clean(f.provider)), key: \(f.providerKey)")
        out.append("Brain: \(clean(f.brain))")
        let p = f.permissions
        out.append("Accessibility: \(onOff(p.accessibility))")
        out.append("Screen Recording: \(onOff(p.screenRecording))")
        out.append("Microphone: \(onOff(p.microphone))")
        if let problem = f.lastProblem { out.append("Last problem: \(clean(problem))") }
        for log in logs {
            let kept = safeLines(log.text, secrets: secrets, home: home)
            out.append("")
            out.append("--- \(log.name): \(kept.lines.count) lines kept, \(kept.left) left out ---")
            out.append(contentsOf: kept.lines)
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// The allowlisted lines of one log (the last `logLines`), and how many
    /// other lines were left out.
    static func safeLines(
        _ text: String, secrets: [String], home: String = NSHomeDirectory(),
        limit: Int = logLines
    ) -> (lines: [String], left: Int) {
        var kept: [String] = []
        var left = 0
        var inTraceback = false
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init) {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            let (stamp, body) = splitTimestamp(line)
            if body.hasPrefix("Traceback (most recent call last)") {
                inTraceback = true
                kept.append(scrub(line, secrets: secrets, home: home))
                continue
            }
            if inTraceback {
                if line.hasPrefix(" ") || line.hasPrefix("\t") {
                    kept.append(scrub(line, secrets: secrets, home: home))  // frames and source lines
                    continue
                }
                inTraceback = false
                kept.append(scrub(line, secrets: secrets, home: home))  // the exception itself
                continue
            }
            if let safe = allowed(body) {
                kept.append(scrub(stamp + safe, secrets: secrets, home: home))
            } else {
                left += 1
            }
        }
        if kept.count > limit {
            left += kept.count - limit
            kept = Array(kept.suffix(limit))
        }
        return (kept, left)
    }

    /// AppLog stamps every line with an ISO-8601 instant: split that off so
    /// the allowlist matches the message itself.
    static func splitTimestamp(_ line: String) -> (stamp: String, body: String) {
        guard
            let r = line.range(
                of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z\s+"#, options: .regularExpression)
        else { return ("", line) }
        let stamp = String(line[r]).trimmingCharacters(in: .whitespaces) + " "
        return (stamp, String(line[r.upperBound...]))
    }

    /// The line to keep (maybe shortened), or nil to leave it out.
    static func allowed(_ line: String) -> String? {
        // Never keep what the user said or what the model saw.
        let forbidden = ["transcript:", "speak:", "live ui:", "[live]"]
        if forbidden.contains(where: { line.hasPrefix($0) }) { return nil }
        // `run: <task> (mode=drive, provider=...)`: the task is the request.
        // Keep only the mode and provider part.
        if line.hasPrefix("run: ") {
            guard let r = line.range(of: " (mode=") else { return nil }
            let rest = line[r.upperBound...].replacingOccurrences(of: ")", with: "")
            return "run: mode=\(rest)"
        }
        let prefixes = [
            "brain listening", "opendive ", "provider ", "push to talk:", "refused ", "Could not ",
            "WARNING", "ERROR", "error:", "warning:", "brain:", "brain server started", "live:",
            "stream:", "server:", "connecting to ", "socket closed:", "update ", "hotkey tap",
            "microphone permission:", "accessibility trusted:", "confirm pill ", "model.answer(",
            "session.create", "mode changed:", "resume refused", "ws frame ", "overlay tour:",
            "live session started",
        ]
        if prefixes.contains(where: { line.hasPrefix($0) }) { return line }
        if line.range(
            of: #"^[A-Za-z_][\w.]*(Error|Exception|Warning|Exit|Interrupt)\b"#, options: .regularExpression
        ) != nil {
            return line
        }
        return nil
    }

    /// Keys out, quoted text blanked (a typed line or a title in quotes),
    /// the home folder shortened, one line at most `lineLimit` characters.
    /// Traceback `File "..."` paths keep their path.
    static func scrub(_ line: String, secrets: [String], home: String = NSHomeDirectory()) -> String {
        var t = redact(line, secrets: secrets)
        if !home.isEmpty, home != "/" { t = t.replacingOccurrences(of: home, with: "~") }
        let isFrame = t.trimmingCharacters(in: .whitespaces).hasPrefix("File \"")
        if !isFrame { t = blankQuotes(t) }
        return t.count > lineLimit ? String(t.prefix(lineLimit - 1)) + "…" : t
    }

    /// Saved keys and key-shaped tokens out of a line.
    static func redact(_ line: String, secrets: [String]) -> String {
        var t = line
        for secret in secrets where secret.count >= 4 {
            t = t.replacingOccurrences(of: secret, with: "[redacted]")
        }
        let patterns: [(String, String)] = [
            (#"(?i)([?&]token=)[^&\s]+"#, "$1[redacted]"),
            (#"sk-[A-Za-z0-9_-]{8,}"#, "[redacted]"),
            (#"AIza[0-9A-Za-z_-]{10,}"#, "[redacted]"),
            (#"gh[pousr]_[A-Za-z0-9]{10,}"#, "[redacted]"),
            (#"(?i)bearer\s+[A-Za-z0-9._~+/-]+=*"#, "Bearer [redacted]"),
            (#"(?i)(api[_-]?key|token|secret|password)=([^\s&]+)"#, "$1=[redacted]"),
        ]
        for (pattern, replacement) in patterns {
            t = t.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return t
    }

    /// Quoted text blanked, escaped quotes included (`"a \"b\" c"` is one
    /// string), and an unclosed quote blanks to the end of the line, so a
    /// cut-off typed line never leaks its tail.
    static func blankQuotes(_ line: String) -> String {
        var t = line
        t = t.replacingOccurrences(
            of: #""(?:[^"\\]|\\.?)*(?:"|$)"#, with: "\"…\"", options: .regularExpression)
        t = t.replacingOccurrences(
            of: #"“[^”]*(?:”|$)"#, with: "“…”", options: .regularExpression)
        t = t.replacingOccurrences(
            of: #"(^|[\s(\[=:])'(?:[^'\\]|\\.?)*(?:'|$)"#, with: "$1'…'",
            options: .regularExpression)
        return t
    }

    static func onOff(_ b: Bool) -> String { b ? "on" : "off" }
}

// MARK: - Facts from the running app

extension DiagnosticReport {
    static func macOSVersion() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// Hardware model identifier ("Mac15,3") through sysctlbyname; "Mac" when unknown.
    static func macModel() -> String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "Mac" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return "Mac" }
        return String(cString: buffer)
    }

    /// "saved", "missing" or "not-needed" for the provider's key.
    static func keyStatus(provider: String) -> String {
        let vendor = provider.split(separator: ":").first.map(String.init) ?? provider
        if ["chatgpt", "ollama", "fake", "lmstudio", "vllm"].contains(vendor) { return "not-needed" }
        let account = Keychain.accountName(forProvider: provider)
        if Keychain.get(account) != nil || AppEnv.value(account) != nil { return "saved" }
        return "missing"
    }

    /// The report facts as the running app knows them.
    static func facts(from model: BrainModel) -> Facts {
        var brain = model.connection.label
        if let reason = model.connectionReason { brain += " (\(reason))" }
        var problem = model.updateMessage
        if let last = model.log.split(separator: "\n").last(where: {
            let line = $0.lowercased()
            return line.contains("error") || line.contains("failed")
        }) {
            problem = String(last)
        }
        return Facts(
            appVersion: SettingsView.appVersion,
            macOS: macOSVersion(),
            macModel: macModel(),
            mode: model.mode,
            provider: model.provider,
            providerKey: keyStatus(provider: model.provider),
            brain: brain,
            permissions: Permissions(
                accessibility: model.accessibilityGranted,
                screenRecording: model.screenGranted,
                microphone: model.micGranted),
            lastProblem: problem)
    }

    /// The full report text for the running app: facts plus the allowlisted
    /// lines of `~/.opendive/app.log`, with every saved key scrubbed.
    static func collect(from model: BrainModel) -> String {
        let facts = facts(from: model)
        let log = (try? String(contentsOf: AppLog.fileURL, encoding: .utf8)) ?? ""
        let secrets = Keychain.accounts.compactMap { Keychain.get($0) }.filter { !$0.isEmpty }
        return text(facts, logs: [("app.log", log)], secrets: secrets)
    }
}

import Foundation

/// DIAG-2: the facts and logs the diagnostic report's header does not carry —
/// capture mode and the last task — plus the last 64 KB of the app/brain log
/// and its rotated previous copy, all passed through `DiagnosticReport`'s
/// allowlist and secret scrubber.
///
/// The app writes one log (`~/.opendive/app.log`; `AppLog` trims it in place
/// when it grows past 500 KB). A rotated `app.log.1` is picked up when one
/// exists, so the report is ready for log rotation without a format change.
enum DiagnosticExtras {
    /// Per log file, the tail kept in the report.
    static let logBytes = 64 * 1024

    static var runsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".opendive/runs", isDirectory: true)
    }

    // MARK: Facts

    /// "screen" or "private app (<bundle id>)" — whether capture is whole
    /// screen or limited to one app (`opendive.privateApp`).
    static func captureMode(defaults: UserDefaults = .standard) -> String {
        let bundle = (defaults.string(forKey: ScreenStreamer.privateAppKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return bundle.isEmpty ? "screen" : "private app (\(bundle))"
    }

    /// One line about the newest run in the runs folder (newest file by
    /// modification time): task, mode, stop, turns and duration. nil when
    /// there are no runs. The task title is shortened and scrubbed by the
    /// caller (`DiagnosticReport.scrub` blanks quoted text and keys).
    static func lastTask(
        runsDirectory: URL = DiagnosticExtras.runsDirectory, defaults: UserDefaults = .standard
    ) -> String? {
        let fm = FileManager.default
        guard
            let items = try? fm.contentsOfDirectory(
                at: runsDirectory, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return nil }
        let files =
            items
            .filter { $0.lastPathComponent.hasPrefix("run-") && $0.pathExtension == "jsonl" }
            .sorted { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                if l != r { return l > r }
                return lhs.lastPathComponent > rhs.lastPathComponent
            }
        guard let newest = files.first,
            let data = try? Data(contentsOf: newest),
            let text = String(data: data, encoding: .utf8)
        else { return nil }
        var run: [String: Any]?
        var turns = 0
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                let lineData = line.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: lineData),
                let dict = object as? [String: Any]
            else { continue }
            switch (dict["type"] as? String) ?? "" {
            case "run": run = dict
            case "turn": turns += 1
            default: break
            }
        }
        guard let run else { return nil }
        let task = ((run["task"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = task.isEmpty ? "Untitled task" : String(task.prefix(80))
        var parts: [String] = [title]
        if let stop = run["stop"] as? String, !stop.isEmpty { parts.append(stop) }
        if let mode = run["mode"] as? String, !mode.isEmpty { parts.append(mode) }
        let runTurns = (run["turns"] as? NSNumber)?.intValue ?? turns
        parts.append(runTurns == 1 ? "1 turn" : "\(runTurns) turns")
        if let ms = (run["duration_ms"] as? NSNumber)?.doubleValue {
            parts.append(String(format: "%.1f s", ms / 1000))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Logs

    /// The last `maxBytes` of the current log and, when present, its rotated
    /// previous copy, current first. Missing files are skipped.
    static func brainLogs(
        maxBytes: Int = DiagnosticExtras.logBytes, appLog: URL = AppLog.fileURL
    ) -> [(name: String, text: String)] {
        let urls = [appLog, appLog.deletingLastPathComponent().appendingPathComponent(appLog.lastPathComponent + ".1")]
        return urls.compactMap { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return (url.lastPathComponent, String(decoding: data.suffix(maxBytes), as: UTF8.self))
        }
    }

    // MARK: Report

    /// The diagnostic report with the DIAG-2 extras: the existing facts and
    /// safe `app.log` lines plus `Capture:` and `Last task:` lines and the
    /// 64 KB tails of the current and previous logs. Every value goes
    /// through `DiagnosticReport.scrub` (saved keys out, quoted text
    /// blanked, home folder shortened).
    static func report(from model: BrainModel, secrets: [String]? = nil) -> String {
        let facts = DiagnosticReport.facts(from: model)
        let keys = secrets ?? Keychain.accounts.compactMap { Keychain.get($0) }.filter { !$0.isEmpty }
        var text = DiagnosticReport.text(facts, logs: brainLogs(), secrets: keys)
        var extras = ["Capture: \(DiagnosticReport.scrub(captureMode(), secrets: keys))"]
        if let last = lastTask() {
            extras.append("Last task: \(DiagnosticReport.scrub(last, secrets: keys))")
        }
        let block = extras.joined(separator: "\n") + "\n"
        if let brain = text.range(of: "Brain: "), let end = text[brain.lowerBound...].firstIndex(of: "\n") {
            text.insert(contentsOf: block, at: text.index(after: end))
        }
        return text
    }
}

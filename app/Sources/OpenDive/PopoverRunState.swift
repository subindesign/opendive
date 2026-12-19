import Foundation
import SpeechCore

// MARK: - Popover state (pure values)

/// One step row in the "Now" card (POP-12).
enum PopoverStepState: String, Equatable {
    case todo, active, waiting, done, failed
}

struct PopoverStep: Identifiable, Equatable {
    let id: Int
    var line: String
    var text: String
    var state: PopoverStepState
    var startedAt: Date
    var endedAt: Date?
    var note: String?

    /// Seconds the step took once it ended (nil while it is still running).
    var duration: TimeInterval? {
        guard let endedAt else { return nil }
        return max(0, endedAt.timeIntervalSince(startedAt))
    }
}

/// The run in progress: its title, start time and the steps seen so far.
struct PopoverRun: Identifiable, Equatable {
    let id: UUID
    var title: String
    var mode: String
    var started: Date
    var steps: [PopoverStep] = []
    var waitingDeadline: Date?

    var hasSteps: Bool { !steps.isEmpty }
    var isWaiting: Bool { steps.contains { $0.state == .waiting } }
}

/// One finished run in the "Recent" card (POP-13).
struct PopoverRunSummary: Identifiable, Equatable {
    let id: String
    let title: String
    let landed: Bool
    let duration: TimeInterval?
    let started: Date
}

/// The latest answer in words (POP-11). `isProblem` switches the card to
/// "What happened": an error is for reading, never for typing into an app.
struct PopoverAnswer: Equatable {
    var text: String
    var isProblem: Bool
    var note: String?
}

// MARK: - Formatting

enum PopoverFormat {
    /// mm:ss for the running task's elapsed time.
    static func elapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// Duration examples: 7.7 s, 17 s, 2 min, 1 h. "—" when unknown.
    static func duration(_ seconds: TimeInterval?) -> String {
        guard let s = seconds else { return "—" }
        if s < 10 { return String(format: "%.1f s", s) }
        if s < 60 { return String(format: "%.0f s", s) }
        if s < 3600 { return String(format: "%.0f min", s / 60) }
        return String(format: "%.0f h", s / 3600)
    }

    /// Step time under a second: 0.4 s / 1.2 s / 10 s.
    static func stepTime(_ seconds: TimeInterval) -> String {
        if seconds >= 10 { return String(format: "%.0f s", seconds) }
        return String(format: "%.1f s", seconds)
    }

    /// Seconds left on a confirmation ("in N s"); never negative.
    static func countdown(until deadline: Date, now: Date = Date()) -> Int {
        max(0, Int(ceil(deadline.timeIntervalSince(now))))
    }

    /// "1 m", "2 h", or the weekday for older runs.
    static func ago(_ date: Date, now: Date = Date()) -> String {
        let s = max(0, now.timeIntervalSince(date))
        if s < 3600 { return "\(max(1, Int(s / 60))) m" }
        if s < 86400 { return "\(Int(s / 3600)) h" }
        let f = DateFormatter()
        f.dateFormat = "EEE"
        return f.string(from: date)
    }
}

// MARK: - Step text

/// Plain-language description of a command, such as “Typed hello”.
/// The canonical grammar line still travels in `PopoverStep.line`.
enum PopoverStepText {
    /// The verb of a canonical line (`type "x"` → "type"), lowercased.
    static func verb(of line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let first =
            trimmed.split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).first.map(String.init)
            ?? ""
        var v = first.lowercased()
        if v.hasSuffix(":") { v.removeLast() }
        return v
    }

    static func title(line: String, verb: String? = nil) -> String {
        let raw = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "Step" }
        let parts = raw.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        var v = (verb ?? String(parts.first ?? "")).lowercased()
        if v.hasSuffix(":") { v.removeLast() }
        let rest = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
        switch v {
        case "say":
            return SpeechText.extract(from: raw).map { "Said “\(clip($0))”" } ?? "Said"
        case "done":
            if let text = SpeechText.extract(from: raw) { return "Done: “\(clip(text))”" }
            return "Done"
        case "type":
            return textArgument(rest).map { "Typed “\(clip($0))”" } ?? "Typed"
        case "press":
            return rest.isEmpty ? "Pressed a key" : "Pressed \(clip(rest))"
        case "click":
            if rest.hasPrefix("#") { return "Clicked element \(clip(rest))" }
            return rest.isEmpty ? "Clicked" : "Clicked \(clip(rest))"
        case "double":
            return rest.isEmpty ? "Double-clicked" : "Double-clicked \(clip(rest))"
        case "move":
            return rest.isEmpty ? "Moved the pointer" : "Moved the pointer to \(clip(rest))"
        case "drag":
            return rest.isEmpty ? "Dragged" : "Dragged \(clip(rest))"
        case "scroll":
            return rest.isEmpty ? "Scrolled" : "Scrolled \(clip(rest))"
        case "wait":
            if let ms = Int(rest) {
                let seconds = Double(ms) / 1000
                if seconds == seconds.rounded() { return "Waited \(Int(seconds)) s" }
                return String(format: "Waited %.1f s", seconds)
            }
            return rest.isEmpty ? "Waited" : "Waited \(clip(rest))"
        case "open":
            return textArgument(rest).map { "Opened “\(clip($0))”" }
                ?? (rest.isEmpty ? "Opened an app" : "Opened \(clip(rest))")
        case "point":
            return textArgument(rest).map { "Pointed: “\(clip($0))”" } ?? "Pointed"
        case "hold":
            return rest.isEmpty ? "Held a key" : "Held \(clip(rest))"
        case "release":
            return rest.isEmpty ? "Released a key" : "Released \(clip(rest))"
        case "circle":
            return "Drew a circle"
        case "arrow":
            return "Drew an arrow"
        case "box":
            return "Drew a box"
        case "label":
            return textArgument(rest).map { "Labelled “\(clip($0))”" } ?? "Added a label"
        case "card":
            return textArgument(rest).map { "Showed a card “\(clip($0))”" } ?? "Showed a card"
        case "clear":
            return "Cleared the drawings"
        default:
            return clip(raw, limit: 60)
        }
    }

    private static func clip(_ s: String, limit: Int = 44) -> String {
        let t = s.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count > limit ? String(t.prefix(limit - 1)) + "…" : t
    }

    /// The text argument of a line: `type "hello"`, `type #3 "hello"`,
    /// `say 'hi'` or a bare tail. Quoted text is unescaped the way the Rust
    /// grammar quotes it (`\"`, `\'`, `\\`, `\n`, `\t`).
    static func textArgument(_ rest: String) -> String? {
        let trimmed = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for quote in ["\"", "'"] {
            if let open = trimmed.firstIndex(of: Character(quote)),
                let close = trimmed.lastIndex(of: Character(quote)), close > open
            {
                let inner = String(trimmed[trimmed.index(after: open)..<close])
                let unescaped = unescape(inner)
                return unescaped.isEmpty ? nil : unescaped
            }
        }
        return trimmed
    }

    private static func unescape(_ inner: String) -> String {
        var out = ""
        var iterator = inner.makeIterator()
        while let character = iterator.next() {
            guard character == "\\" else {
                out.append(character)
                continue
            }
            guard let next = iterator.next() else {
                out.append("\\")
                break
            }
            switch next {
            case "n": out.append("\n")
            case "t": out.append("\t")
            case "\"", "'", "\\": out.append(next)
            default:
                out.append("\\")
                out.append(next)
            }
        }
        return out
    }
}

// MARK: - Insert (OV-9)

/// Turns an answer into the single typed line Insert may send. One line, so
/// typing never presses Return (which sends in chat apps); whitespace
/// collapsed; Unicode control/format characters (bidi overrides, zero-width
/// marks) removed; capped like the brain's MAX_TYPE_CHARS.
enum PopoverAnswerInsert {
    static let maxChars = 2_000

    static func oneLine(_ text: String, maxChars: Int = PopoverAnswerInsert.maxChars) -> String? {
        let words = text.components(separatedBy: .whitespacesAndNewlines).map { word -> String in
            var scalars = String.UnicodeScalarView()
            scalars.append(
                contentsOf: word.unicodeScalars.filter {
                    $0.properties.generalCategory != .control
                        && $0.properties.generalCategory != .format
                })
            return String(scalars)
        }
        let joined = words.filter { !$0.isEmpty }.joined(separator: " ")
        guard !joined.isEmpty else { return nil }
        if joined.unicodeScalars.count > maxChars {
            var scalars = String.UnicodeScalarView()
            scalars.append(contentsOf: joined.unicodeScalars.prefix(maxChars))
            let capped = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
            return capped.isEmpty ? nil : capped
        }
        return joined
    }

    /// The exact grammar line `type "…"` with quotes and backslashes escaped
    /// (the same quoting the Rust parser reads).
    static func typeLine(_ text: String) -> String? {
        guard let line = oneLine(text) else { return nil }
        let escaped = line
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "type \"\(escaped)\""
    }

    /// The task text handed to `BrainModel.run(taskText:)`. The brain's
    /// instant parser (`parse_phrase`) turns `type <words>` into
    /// `type "<words>"` when the words carry no quotes, punctuation
    /// (`, ; : ! ?`) or connectives; everything else goes to the planner.
    /// Either way it runs through the gate in the current mode.
    static func taskText(_ text: String) -> String? {
        guard let line = oneLine(text) else { return nil }
        return "type \(line)"
    }
}

// MARK: - Recent runs from disk

/// Seeds the Recent card from `~/.opendive/runs/run-*.jsonl` (the same files
/// History reads) so runs finished before the popover was first opened still
/// show up. Newer brain records carry `duration_ms`; older ones fall back to
/// the span between their first and last records.
enum PopoverRecentFiles {
    static var runsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".opendive/runs", isDirectory: true)
    }

    static func load(limit: Int = 3, directory: URL? = nil) -> [PopoverRunSummary] {
        let dir = directory ?? runsDirectory
        guard
            let items = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil)
        else { return [] }
        let files =
            items
            .filter { $0.lastPathComponent.hasPrefix("run-") && $0.pathExtension == "jsonl" }
            .sorted { lhs, rhs in
                let left = sortKey(lhs.lastPathComponent)
                let right = sortKey(rhs.lastPathComponent)
                if left.stamp != right.stamp { return left.stamp > right.stamp }
                if left.suffix != right.suffix { return left.suffix > right.suffix }
                return lhs.lastPathComponent > rhs.lastPathComponent
            }
        var out: [PopoverRunSummary] = []
        for file in files {
            guard out.count < limit else { break }
            if let run = parse(file) { out.append(run) }
        }
        return out
    }

    static func sortKey(_ fileName: String) -> (stamp: String, suffix: Int) {
        let stem = (fileName as NSString).deletingPathExtension
        let parts = stem.split(separator: "-")
        guard parts.count >= 3 else { return (stem, 0) }
        let stamp = "\(parts[1])-\(parts[2])"
        let suffix = parts.count >= 4 ? (Int(parts[3]) ?? 0) : 0
        return (stamp, suffix)
    }

    static func parse(_ url: URL) -> PopoverRunSummary? {
        guard let data = try? Data(contentsOf: url),
            let text = String(data: data, encoding: .utf8)
        else { return nil }
        let fileName = url.lastPathComponent
        var runRecord: [String: Any]?
        var firstTs: Any?
        var lastTs: Any?
        var sawTurn = false
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                let lineData = line.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: lineData),
                let dict = object as? [String: Any]
            else { continue }
            switch (dict["type"] as? String) ?? "" {
            case "turn":
                sawTurn = true
                if firstTs == nil { firstTs = dict["ts"] }
                lastTs = dict["ts"]
            case "run":
                runRecord = dict
            default:
                break
            }
        }
        guard let runRecord else { return nil }
        let stop = (runRecord["stop"] as? String) ?? ""
        let task = ((runRecord["task"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedDate = parseDate(runRecord["ts"]) ?? parseDate(firstTs)
        let started = parsedDate ?? dateFromName(fileName) ?? Date(timeIntervalSince1970: 0)
        var duration: TimeInterval?
        if let raw = runRecord["duration_ms"] as? NSNumber, !(runRecord["duration_ms"] is String) {
            duration = max(0, raw.doubleValue / 1000.0)
        } else if sawTurn, let first = parseDate(firstTs),
            let last = parseDate(runRecord["ts"]) ?? parseDate(lastTs)
        {
            duration = max(0, last.timeIntervalSince(first))
        }
        return PopoverRunSummary(
            id: fileName,
            title: task.isEmpty ? "Untitled task" : task,
            landed: stop == "done",
            duration: duration,
            started: started)
    }

    static func parseDate(_ value: Any?) -> Date? {
        if let number = value as? NSNumber, !(value is String) {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            let seconds = number.doubleValue
            return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
        }
        guard let text = value as? String, !text.isEmpty else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: text) { return date }
        parser.formatOptions = [.withInternetDateTime]
        if let date = parser.date(from: text) { return date }
        let fallback = DateFormatter()
        fallback.locale = Locale(identifier: "en_US_POSIX")
        fallback.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return fallback.date(from: text)
    }

    /// `run-YYYYMMDD-HHMMSS[-n].jsonl` → the local start time in the name.
    static func dateFromName(_ name: String) -> Date? {
        let stem = (name as NSString).deletingPathExtension
        let parts = stem.split(separator: "-")
        guard parts.count >= 3 else { return nil }
        let day = String(parts[1])
        let clock = String(parts[2])
        guard day.count == 8, clock.count == 6 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.date(from: "\(day)-\(clock)")
    }
}

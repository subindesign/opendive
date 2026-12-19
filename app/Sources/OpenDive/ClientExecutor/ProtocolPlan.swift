import Foundation

/// The `note` a client's `command.result` carries when it did not post a plan
/// (protocol v1: the note becomes the `outcome`'s note, so the planner hears
/// it). One place for the wire strings: `Executor` aborts a stopped plan with
/// `stopped`, `ClientExecution` refuses plans with either.
public enum CommandResultNote {
    /// The session is not acting (dry-run or guide): nothing is posted.
    public static let notLive =
        "not a live session: this client only posts input in background/drive with consent"
    /// The client's kill switch (`stop.request`) fired: the rest of the run is
    /// not posted. The brain uses the same text for its own stop.
    public static let stopped = "stopped (Esc twice)"
}

/// The `data` object of one `computer.execute` brain→client envelope
/// (`{id, line, events}`) and the `command.result` answer built from the
/// executor's outcome.
public struct ExecuteRequest: Equatable, Sendable {
    public var id: Int
    public var line: String
    public var events: [String]

    public init(id: Int, line: String, events: [String]) {
        self.id = id
        self.line = line
        self.events = events
    }

    /// Decode the `data` of a `computer.execute` envelope; nil when a required
    /// field is missing or the wrong type (the protocol's required keys are
    /// `id`, `line`, `events`).
    public init?(data: [String: Any]) {
        guard let id = (data["id"] as? NSNumber)?.intValue,
              let line = data["line"] as? String,
              let events = data["events"] as? [String] else { return nil }
        self.init(id: id, line: line, events: events)
    }

    /// The `command.result` data object: `{id, ran, note}` (protocol v1).
    public func result(_ outcome: ExecOutcome) -> [String: Any] {
        ["id": id, "ran": outcome.ran, "note": outcome.note]
    }
}

/// One line of the Rust core's canonical event plan (`crates/opendive-core/src/events.rs`
/// `Event::line()`), as carried by `computer.execute.events` (and
/// `computer.commands.events`) over protocol v1.
///
/// This file only *reads* canonical lines emitted by the Rust core — there is
/// no grammar here (AGENTS.md rule 3: grammar and gate live only in Rust). It
/// mirrors `clients/linux/src/plan.rs` (`plan::parse_line`) so the three
/// clients read the same wire plan the same way, plus `open` (the core emits
/// `open "<name>"` as `Event::Open`).
public enum ProtocolPlanLine: Equatable, Sendable {
    /// `mouse.move X Y` — frame pixels.
    case move(x: Int, y: Int)
    /// `mouse.down <button>`
    case down(MouseButton)
    /// `mouse.up <button>`
    case up(MouseButton)
    /// `scroll DX DY` — positive dy scrolls down, positive dx right (frame pixels).
    case scroll(dx: Int, dy: Int)
    /// `key.down <key>`
    case keyDown(String)
    /// `key.up <key>`
    case keyUp(String)
    /// `type "<text>"`
    case type(String)
    /// `wait MS`
    case wait(ms: Int)
    /// `open "<name>"` — app, folder, or URL.
    case open(String)
    /// `release_all`
    case releaseAll
    /// Not an input event (`say`, `done`, ...) or a line this client does not
    /// understand; never posted. `input` is false for these.
    case notInput(String)

    /// True for lines that post OS input or act on the machine.
    public var isInput: Bool {
        switch self {
        case .notInput: return false
        default: return true
        }
    }

    /// Parse one canonical event-plan line. Unknown or malformed lines are
    /// `.notInput` (never posted), like the Rust clients.
    public static func parse(_ line: String) -> ProtocolPlanLine {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let split = text.firstIndex(where: { $0 == " " || $0 == "\t" })
        let verb = split.map { String(text[..<$0]) } ?? text
        let rest = split.map { String(text[$0...]).trimmingCharacters(in: .whitespaces) } ?? ""
        let tokens = rest.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        func ints(_ n: Int) -> [Int]? {
            guard tokens.count == n else { return nil }
            var out: [Int] = []
            for t in tokens {
                guard let v = Int(t) else { return nil }
                out.append(v)
            }
            return out
        }
        switch verb {
        case "mouse.move":
            guard let v = ints(2) else { return .notInput(text) }
            return .move(x: v[0], y: v[1])
        case "mouse.down":
            guard let b = button(rest) else { return .notInput(text) }
            return .down(b)
        case "mouse.up":
            guard let b = button(rest) else { return .notInput(text) }
            return .up(b)
        case "scroll":
            guard let v = ints(2) else { return .notInput(text) }
            return .scroll(dx: v[0], dy: v[1])
        case "key.down":
            return rest.isEmpty ? .notInput(text) : .keyDown(rest)
        case "key.up":
            return rest.isEmpty ? .notInput(text) : .keyUp(rest)
        case "type":
            return .type(unquote(rest))
        case "wait":
            guard let ms = Int(rest), ms >= 0 else { return .notInput(text) }
            return .wait(ms: WaitPolicy.clamp(ms))
        case "open":
            let name = unquote(rest)
            return name.isEmpty ? .notInput(text) : .open(name)
        case "release_all":
            return .releaseAll
        default:
            return .notInput(text)
        }
    }

    static func button(_ name: String) -> MouseButton? {
        switch name.trimmingCharacters(in: .whitespaces).lowercased() {
        case "left": return .left
        case "right": return .right
        case "middle": return .middle
        default: return nil
        }
    }

    /// Strip one layer of surrounding quotes and resolve `\n \t \" \' \\` —
    /// the mirror of `opendive_core::commands::quote` / Rust `plan::unquote`.
    public static func unquote(_ text: String) -> String {
        let s = text.trimmingCharacters(in: .whitespaces)
        guard let first = s.first, s.count >= 2, s.last == first, first == "\"" || first == "'" else { return s }
        let inner = Array(s.dropFirst().dropLast())
        var out = ""
        var i = 0
        while i < inner.count {
            let c = inner[i]
            if c != "\\" {
                out.append(c)
                i += 1
                continue
            }
            guard i + 1 < inner.count else { out.append("\\"); break }
            let n = inner[i + 1]
            switch n {
            case "n": out.append("\n")
            case "t": out.append("\t")
            case "\"": out.append("\"")
            case "'": out.append("'")
            case "\\": out.append("\\")
            default: out.append("\\"); out.append(n)
            }
            i += 2
        }
        return out
    }
}

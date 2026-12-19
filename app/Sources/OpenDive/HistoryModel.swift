import Foundation

/// One action of a run: its canonical line, plain words, and the six clocks
/// See / Send / Think / Act / App / Check in milliseconds (plus the wait
/// inside a confirmation prompt, the hatch over Act).
struct HistoryAction: Identifiable, Equatable {
    let id: Int
    let line: String
    let text: String
    let ok: Bool
    let see: Double
    let send: Double
    let think: Double
    let act: Double
    let app: Double
    let check: Double
    let waitedMs: Double
    var totalMs: Double { see + send + think + act + app + check }
}

/// One task run from `~/.opendive/runs/run-*.jsonl` (or a remote `history`
/// summary). Old files without mode/notes/steps still load: their lines
/// become actions with the turn's clocks attached to the first/last line.
struct HistoryRun: Identifiable, Equatable {
    let id: String
    let fileName: String
    let task: String
    let started: Date
    let hasStarted: Bool
    let timeText: String
    let mode: String
    let provider: String
    let turns: Int
    let commands: Int
    let rejected: Int
    let stop: String
    /// active (no finish record yet) | done | failed
    let state: String
    /// Seconds.
    let duration: Double
    let notes: [String]
    let actions: [HistoryAction]
    let isLocal: Bool

    var title: String { task.isEmpty ? "Untitled task" : task }
}

/// Pure History rules: search, day groups, header meta, copy log, tooltips.
enum HistoryFormat {
    static let clockNames = ["See", "Send", "Think", "Act", "App", "Check"]
    /// How many finished task records History keeps in view (HIST-12).
    static let runLimit = 200

    static func filter(_ runs: [HistoryRun], matching query: String) -> [HistoryRun] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty { return runs }
        return runs.filter { $0.title.localizedCaseInsensitiveContains(term) }
    }

    static func detailRun(
        from runs: [HistoryRun], matching query: String, selection: String?
    ) -> HistoryRun? {
        let visible = filter(runs, matching: query)
        return visible.first { $0.id == selection }
            ?? visible.first { $0.state != "active" }
            ?? visible.first
    }

    static func emptyMessage(runs: [HistoryRun], query: String, loading: Bool = false) -> String {
        if loading { return "Loading…" }
        if !runs.isEmpty { return "" }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? "No tasks yet" : "No tasks match your search"
    }

    static func groups(
        _ runs: [HistoryRun], now: Date = Date(), calendar: Calendar = .current
    ) -> [(title: String, runs: [HistoryRun])] {
        var today: [HistoryRun] = []
        var yesterday: [HistoryRun] = []
        var earlier: [HistoryRun] = []
        let yesterdayDate = calendar.date(byAdding: .day, value: -1, to: now)
        for run in runs {
            if calendar.isDate(run.started, inSameDayAs: now) {
                today.append(run)
            } else if let yesterdayDate, calendar.isDate(run.started, inSameDayAs: yesterdayDate) {
                yesterday.append(run)
            } else {
                earlier.append(run)
            }
        }
        let all: [(String, [HistoryRun])] = [
            ("Today", today), ("Yesterday", yesterday), ("Earlier", earlier),
        ]
        return all.filter { !$0.1.isEmpty }.map { (title: $0.0, runs: $0.1) }
    }

    static func dayLabel(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
            calendar.isDate(date, inSameDayAs: yesterday)
        {
            return "Yesterday"
        }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.setLocalizedDateFormatFromTemplate("d MMM")
        return formatter.string(from: date)
    }

    static func shortTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func modeLabel(_ mode: String) -> String {
        switch mode.lowercased() {
        case "": return "—"
        case "dry-run": return "Dry-run"
        case "guide": return "Guide"
        case "background": return "Background"
        case "drive": return "Drive"
        case "live": return "Live"
        default:
            return mode.prefix(1).uppercased() + mode.dropFirst()
        }
    }

    static func durationText(_ seconds: Double) -> String {
        String(format: "%.1f s", seconds)
    }

    static func meta(
        _ run: HistoryRun, now: Date = Date(), calendar: Calendar = .current
    ) -> String {
        let day = run.hasStarted ? dayLabel(run.started, now: now, calendar: calendar) : ""
        let lead = [day, run.timeText].filter { !$0.isEmpty }.joined(separator: " ")
        let count = run.actions.isEmpty ? run.commands : run.actions.count
        var text =
            "\(lead) · \(modeLabel(run.mode)) · \(count) actions · \(durationText(run.duration))"
        let waited = run.actions.reduce(0.0) { $0 + max(0, $1.waitedMs) }
        if waited > 0 {
            text += String(format: ", %.1f s of it waiting for you", waited / 1000.0)
        }
        return text
    }

    static func copyLog(_ run: HistoryRun) -> String {
        run.actions.map { action in
            "\(action.line)\t\(String(format: "%.2f s", action.totalMs / 1000.0))"
        }.joined(separator: "\n")
    }

    static func tooltip(_ action: HistoryAction) -> String {
        let values = [action.see, action.send, action.think, action.act, action.app, action.check]
        return zip(clockNames, values).map { name, value in
            "\(name) \(Int(value)) ms"
        }.joined(separator: "  ")
    }

    static func waitedText(_ waitedMs: Double) -> String {
        String(format: "waited %.1f s for you", waitedMs / 1000.0)
    }

    static func actionTotalText(_ totalMs: Double) -> String {
        String(format: "%.2f s", totalMs / 1000.0)
    }
}

/// Reads the run files (new rich records and old turn-only ones) and remote
/// `history` summaries into `HistoryRun` values.
enum HistoryStore {
    static var runsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".opendive/runs", isDirectory: true)
    }

    static func number(_ value: Any?) -> Double {
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? 1 : 0 }
            return number.doubleValue
        }
        if let text = value as? String, let parsed = Double(text) { return parsed }
        return 0
    }

    static func integer(_ value: Any?) -> Int {
        Int(number(value))
    }

    static func boolValue(_ value: Any?) -> Bool? {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue }
            return number.doubleValue != 0
        }
        if let text = value as? String {
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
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

    /// `run-YYYYMMDD-HHMMSS[-n].jsonl` → the local start time from the name.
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

    /// `run-YYYYMMDD-HHMMSS[-n].jsonl` → (stamp, numeric suffix) so runs in the
    /// same second order by suffix (`-4` newer than `-2` newer than the bare name).
    static func sortKey(_ fileName: String) -> (stamp: String, suffix: Int) {
        let stem = (fileName as NSString).deletingPathExtension
        let parts = stem.split(separator: "-")
        guard parts.count >= 3 else { return (stem, 0) }
        let stamp = "\(parts[1])-\(parts[2])"
        let suffix = parts.count >= 4 ? (Int(parts[3]) ?? 0) : 0
        return (stamp, suffix)
    }

    /// The newest `limit` run files (default 200), newest name first.
    static func loadLocal(limit: Int = HistoryFormat.runLimit) -> [HistoryRun] {
        guard
            let items = try? FileManager.default.contentsOfDirectory(
                at: runsDirectory, includingPropertiesForKeys: nil)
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
            .prefix(limit)
        return files.compactMap { parseLocal($0) }
    }

    private struct TurnRecord {
        let clocks: [String: Double]
        let lines: [[String: Any]]
    }

    /// Parse one run file line by line with JSONSerialization. New files carry
    /// the run record's `mode`, `provider`, `duration_ms`, `notes` and `steps`;
    /// old files only have turn clocks + parsed lines (actions are derived).
    static func parseLocal(_ url: URL) -> HistoryRun? {
        guard let data = try? Data(contentsOf: url),
            let text = String(data: data, encoding: .utf8)
        else { return nil }
        let fileName = url.lastPathComponent
        var turns: [TurnRecord] = []
        var runRecord: [String: Any]?
        var firstTs: Any?
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                let lineData = line.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: lineData),
                let dict = object as? [String: Any]
            else { continue }
            switch (dict["type"] as? String) ?? "" {
            case "turn":
                if firstTs == nil { firstTs = dict["ts"] }
                var clocks: [String: Double] = [:]
                for key in [
                    "observe_ms", "transport_ms", "inference_ms", "dispatch_ms", "app_ms",
                    "feedback_ms",
                ] {
                    clocks[key] = number(dict[key])
                }
                let lines = (dict["lines"] as? [[String: Any]]) ?? []
                turns.append(TurnRecord(clocks: clocks, lines: lines))
            case "run":
                runRecord = dict
            default:
                break
            }
        }

        var commands = 0
        var rejected = 0
        var derived: [HistoryAction] = []
        var clockTotal = 0.0
        for turn in turns {
            clockTotal += turn.clocks.values.reduce(0, +)
            let actionLines = turn.lines.filter { line in
                let kind = (line["kind"] as? String) ?? ""
                return (kind == "command" || kind == "rejected") && line["line"] is String
            }
            commands += turn.lines.filter { ($0["kind"] as? String) == "command" }.count
            rejected += turn.lines.filter { ($0["kind"] as? String) == "rejected" }.count
            let last = actionLines.count - 1
            for (index, line) in actionLines.enumerated() {
                let kind = (line["kind"] as? String) ?? ""
                let rawLine = (line["line"] as? String) ?? ""
                let verdict = (line["verdict"] as? String) ?? ""
                let ran = boolValue(line["ran"]) ?? false
                let ok = boolValue(line["ok"]) ?? (kind == "command" && (verdict.isEmpty || ran))
                let act = line["act_ms"] != nil
                    ? number(line["act_ms"])
                    : (index == 0 ? (turn.clocks["dispatch_ms"] ?? 0) : 0)
                let app = line["app_ms"] != nil
                    ? number(line["app_ms"])
                    : (index == last ? (turn.clocks["app_ms"] ?? 0) : 0)
                derived.append(
                    HistoryAction(
                        id: derived.count,
                        line: rawLine,
                        text: (line["text"] as? String) ?? "",
                        ok: ok,
                        see: index == 0 ? (turn.clocks["observe_ms"] ?? 0) : 0,
                        send: index == 0 ? (turn.clocks["transport_ms"] ?? 0) : 0,
                        think: index == 0 ? (turn.clocks["inference_ms"] ?? 0) : 0,
                        act: act,
                        app: app,
                        check: index == last ? (turn.clocks["feedback_ms"] ?? 0) : 0,
                        waitedMs: number(line["waited_ms"] ?? line["waitedMs"])
                    ))
            }
        }

        var actions = derived
        if let rawSteps = runRecord?["steps"] as? [[String: Any]], !rawSteps.isEmpty {
            actions = rawSteps.enumerated().map { index, step in
                HistoryAction(
                    id: index,
                    line: (step["line"] as? String) ?? "",
                    text: (step["text"] as? String) ?? "",
                    ok: boolValue(step["ok"]) ?? true,
                    see: number(step["see"]),
                    send: number(step["send"]),
                    think: number(step["think"]),
                    act: number(step["act"]),
                    app: number(step["app"]),
                    check: number(step["check"]),
                    waitedMs: number(step["waitedMs"] ?? step["waited_ms"])
                )
            }
        }

        let tsValue = runRecord?["ts"] ?? firstTs
        let parsedDate = parseDate(tsValue)
        let nameDate = dateFromName(fileName)
        let started = parsedDate ?? nameDate ?? Date(timeIntervalSince1970: 0)
        let hasStarted = parsedDate != nil || nameDate != nil
        let task = (runRecord?["task"] as? String) ?? ""
        let stop = (runRecord?["stop"] as? String) ?? ""
        let turnsValue: Int
        if let rawTurns = runRecord?["turns"], !(rawTurns is NSNull) {
            turnsValue = integer(rawTurns)
        } else {
            turnsValue = turns.count
        }
        let duration: Double
        if let rawDuration = runRecord?["duration_ms"], !(rawDuration is NSNull) {
            duration = number(rawDuration) / 1000.0
        } else {
            duration = clockTotal / 1000.0
        }
        let notes = (runRecord?["notes"] as? [Any])?.compactMap { $0 as? String } ?? []
        let state: String
        if runRecord == nil {
            state = "active"
        } else if stop == "done" {
            state = "done"
        } else {
            state = "failed"
        }
        return HistoryRun(
            id: fileName,
            fileName: fileName,
            task: task,
            started: started,
            hasStarted: hasStarted,
            timeText: hasStarted ? HistoryFormat.shortTime(started) : "—",
            mode: (runRecord?["mode"] as? String) ?? "",
            provider: (runRecord?["provider"] as? String) ?? "",
            turns: turnsValue,
            commands: commands,
            rejected: rejected,
            stop: stop,
            state: state,
            duration: duration,
            notes: notes,
            actions: actions,
            isLocal: true
        )
    }

    /// The `history.list` reply rows (newest first already): summary fields only.
    static func remoteRuns(_ rows: [[String: Any]], limit: Int = HistoryFormat.runLimit)
        -> [HistoryRun]
    {
        rows.prefix(limit).enumerated().map { index, row in
            let id = (row["id"] as? String) ?? (row["run"] as? String) ?? "#\(index + 1)"
            let parsed = parseDate(row["ts"])
            let started = parsed ?? Date(timeIntervalSince1970: 0)
            let stop = (row["stop"] as? String) ?? ""
            let state = stop.isEmpty ? "active" : (stop == "done" ? "done" : "failed")
            let notes = (row["notes"] as? [Any])?.compactMap { $0 as? String } ?? []
            return HistoryRun(
                id: id,
                fileName: id,
                task: (row["task"] as? String) ?? "",
                started: started,
                hasStarted: parsed != nil,
                timeText: parsed != nil ? HistoryFormat.shortTime(started) : "—",
                mode: (row["mode"] as? String) ?? "",
                provider: (row["provider"] as? String) ?? "",
                turns: integer(row["turns"]),
                commands: integer(row["commands"]),
                rejected: integer(row["rejected"]),
                stop: stop,
                state: state,
                duration: number(row["duration_ms"]) / 1000.0,
                notes: notes,
                actions: [],
                isLocal: false
            )
        }
    }
}

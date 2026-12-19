import Foundation
import XCTest

@testable import OpenDive

/// Offline tests for History's pure model: search, day groups, detail meta,
/// copy log, and reading both rich and old run files.
final class HistoryModelTests: XCTestCase {
    private func run(
        id: String = "run-a",
        task: String = "Draft notes",
        started: Date = Date(timeIntervalSince1970: 1_800_000_000),
        mode: String = "dry-run",
        stop: String = "done",
        state: String = "done",
        duration: Double = 7.7,
        commands: Int = 1,
        notes: [String] = [],
        actions: [HistoryAction] = [],
        isLocal: Bool = true
    ) -> HistoryRun {
        HistoryRun(
            id: id,
            fileName: id,
            task: task,
            started: started,
            hasStarted: true,
            timeText: "12:40 am",
            mode: mode,
            provider: "fake:script",
            turns: 1,
            commands: commands,
            rejected: 0,
            stop: stop,
            state: state,
            duration: duration,
            notes: notes,
            actions: actions,
            isLocal: isLocal
        )
    }

    private func action(
        id: Int = 0,
        line: String = "click 10 20",
        text: String = "Clicked at (10, 20)",
        ok: Bool = true,
        see: Double = 10,
        send: Double = 20,
        think: Double = 30,
        act: Double = 5,
        app: Double = 0,
        check: Double = 6,
        waitedMs: Double = 0
    ) -> HistoryAction {
        HistoryAction(
            id: id, line: line, text: text, ok: ok, see: see, send: send, think: think,
            act: act, app: app, check: check, waitedMs: waitedMs)
    }

    func testSearchTrimsWhitespaceAndIsCaseInsensitive() {
        let unrelated = run(id: "1", task: "Shopping")
        let matching = run(id: "2", task: "Draft notes")
        let tasks = [unrelated, matching]

        XCTAssertEqual(HistoryFormat.filter(tasks, matching: "  draft notes\n").map(\.id), ["2"])
        XCTAssertEqual(
            HistoryFormat.filter(tasks, matching: "\t \n").compactMap(\.id), ["1", "2"])
        XCTAssertTrue(HistoryFormat.filter(tasks, matching: "draft  notes").isEmpty)
        XCTAssertEqual(
            HistoryFormat.detailRun(from: tasks, matching: "\t \n", selection: "1")?.id, "1")
    }

    func testDetailIgnoresSelectionHiddenBySearchAndSkipsActive() {
        let active = run(id: "1", task: "Shopping", state: "active")
        let matching = run(id: "2", task: "Draft notes")
        let other = run(id: "3", task: "Draft reply")
        let tasks = [active, matching, other]

        XCTAssertEqual(
            HistoryFormat.detailRun(from: tasks, matching: "NOTES", selection: active.id)?.id,
            "2")
        XCTAssertNil(HistoryFormat.detailRun(from: [matching], matching: "zzz", selection: nil))
        XCTAssertEqual(
            HistoryFormat.detailRun(from: tasks, matching: "", selection: nil)?.id, "2")
        XCTAssertEqual(
            HistoryFormat.detailRun(from: tasks, matching: "", selection: "3")?.id, "3")
    }

    func testEmptyMessages() {
        XCTAssertEqual(HistoryFormat.emptyMessage(runs: [], query: "  "), "No tasks yet")
        XCTAssertEqual(
            HistoryFormat.emptyMessage(runs: [], query: "x"), "No tasks match your search")
        XCTAssertEqual(HistoryFormat.emptyMessage(runs: [], query: "", loading: true), "Loading…")
    }

    func testDayGroupsTodayYesterdayEarlierOmitEmpty() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let today = run(id: "t", task: "Today task", started: now)
        let yesterday = run(
            id: "y", task: "Yesterday task", started: calendar.date(byAdding: .day, value: -1, to: now)!)
        let earlier = run(
            id: "e", task: "Earlier task", started: calendar.date(byAdding: .day, value: -5, to: now)!)

        let groups = HistoryFormat.groups([earlier, today, yesterday], now: now, calendar: calendar)
        XCTAssertEqual(groups.map(\.title), ["Today", "Yesterday", "Earlier"])
        XCTAssertEqual(groups.map { $0.runs.map(\.id) }, [["t"], ["y"], ["e"]])

        let onlyToday = HistoryFormat.groups([today, earlier], now: now, calendar: calendar)
        XCTAssertEqual(onlyToday.map(\.title), ["Today", "Earlier"])
        XCTAssertEqual(HistoryFormat.groups([], now: now, calendar: calendar).count, 0)
    }

    func testMetaFormatsDurationAndAddsWaiting() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let withWait = run(
            started: now, mode: "background", duration: 7.7,
            actions: [
                action(waitedMs: 2500),
                action(id: 1, line: "wait 5", text: "Waited 5 ms", waitedMs: 0),
            ])
        let meta = HistoryFormat.meta(withWait, now: now, calendar: calendar)
        XCTAssertTrue(meta.hasPrefix("Today 12:40 am · Background · 2 actions · 7.7 s"), meta)
        XCTAssertTrue(meta.hasSuffix(", 2.5 s of it waiting for you"), meta)

        let plain = run(started: now, duration: 1.0, commands: 3)
        let plainMeta = HistoryFormat.meta(plain, now: now, calendar: calendar)
        XCTAssertTrue(plainMeta.contains("· Dry-run · 3 actions · 1.0 s"), plainMeta)
        XCTAssertFalse(plainMeta.contains("waiting for you"))
        XCTAssertEqual(HistoryFormat.modeLabel(""), "—")
        XCTAssertEqual(HistoryFormat.modeLabel("dry-run"), "Dry-run")
    }

    func testCopyLogAndTooltip() {
        let log = HistoryFormat.copyLog(
            run(actions: [
                action(line: "click 10 20", see: 10, send: 20, think: 30, act: 5, app: 0, check: 6),
                action(
                    id: 1, line: "wait 5", see: 0, send: 0, think: 0, act: 500, app: 0, check: 0),
            ]))
        XCTAssertEqual(log, "click 10 20\t0.07 s\nwait 5\t0.50 s")
        XCTAssertEqual(
            HistoryFormat.tooltip(action()),
            "See 10 ms  Send 20 ms  Think 30 ms  Act 5 ms  App 0 ms  Check 6 ms")
        XCTAssertEqual(HistoryFormat.waitedText(2500), "waited 2.5 s for you")
        XCTAssertEqual(HistoryFormat.durationText(7.7), "7.7 s")
        XCTAssertEqual(HistoryFormat.actionTotalText(2345), "2.35 s")
    }

    func testParseLocalRichRecord() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("history-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("run-20261219-124000.jsonl")
        let turn = #"{"type":"turn","run":"run-20261219-124000","ts":"2026-12-19T12:40:00+00:00","turn":1,"observe_ms":10,"transport_ms":20,"inference_ms":30,"dispatch_ms":5,"app_ms":0,"feedback_ms":6,"command":1,"rejected":0,"ignored":0,"lines":[{"kind":"command","line":"click 10 20","verb":"click","text":"Clicked at (10, 20)","ok":true,"act_ms":5,"app_ms":0,"said":"searching"}]}"#
        let finish = #"{"type":"run","run":"run-20261219-124000","ts":"2026-12-19T12:40:07+00:00","task":"search for X","turns":1,"stop":"done","mode":"background","provider":"fake:script","duration_ms":7123.5,"clocks":{"observe_ms":10,"transport_ms":20,"inference_ms":30,"dispatch_ms":5,"app_ms":0,"feedback_ms":6},"notes":["searching","All done"],"steps":[{"line":"click 10 20","text":"Clicked at (10, 20)","ok":true,"see":10,"send":20,"think":30,"act":5,"app":0,"check":0,"waitedMs":0,"totalMs":65,"kind":"command"},{"line":"press cmd+q","text":"Pressed cmd+q","ok":false,"see":0,"send":0,"think":0,"act":2,"app":4,"check":6,"waitedMs":2500,"totalMs":12,"kind":"command"}]}"#
        let lines = [turn, finish]
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)

        let parsed = try XCTUnwrap(HistoryStore.parseLocal(file))
        XCTAssertEqual(parsed.task, "search for X")
        XCTAssertEqual(parsed.mode, "background")
        XCTAssertEqual(parsed.provider, "fake:script")
        XCTAssertEqual(parsed.state, "done")
        XCTAssertEqual(parsed.stop, "done")
        XCTAssertEqual(parsed.turns, 1)
        XCTAssertEqual(parsed.commands, 1)
        XCTAssertEqual(parsed.duration, 7.1235, accuracy: 0.0001)
        XCTAssertEqual(parsed.notes, ["searching", "All done"])
        XCTAssertEqual(parsed.actions.count, 2)
        XCTAssertEqual(parsed.actions[0].line, "click 10 20")
        XCTAssertTrue(parsed.actions[0].ok)
        XCTAssertEqual(parsed.actions[0].totalMs, 65, accuracy: 0.001)
        XCTAssertEqual(parsed.actions[1].waitedMs, 2500)
        XCTAssertFalse(parsed.actions[1].ok)
        XCTAssertEqual(HistoryFormat.copyLog(parsed), "click 10 20\t0.07 s\npress cmd+q\t0.01 s")
    }

    func testParseLocalOldRecordStillLoads() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("history-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("run-20200101-000000.jsonl")
        let turn = #"{"type":"turn","run":"run-20200101-000000","ts":"2020-01-01T00:00:00+00:00","turn":1,"observe_ms":10,"transport_ms":20,"inference_ms":30,"dispatch_ms":5,"app_ms":0,"feedback_ms":6,"command":1,"rejected":0,"ignored":0,"lines":[{"kind":"command","line":"click 10 20","verb":"click","ran":"false"}]}"#
        let finish = #"{"type":"run","run":"run-20200101-000000","ts":"2020-01-01T00:00:00+00:00","turns":1,"stop":"done"}"#
        let lines = [turn, finish]
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)

        let parsed = try XCTUnwrap(HistoryStore.parseLocal(file))
        XCTAssertEqual(parsed.task, "")
        XCTAssertEqual(parsed.title, "Untitled task")
        XCTAssertEqual(parsed.mode, "")
        XCTAssertEqual(parsed.state, "done")
        XCTAssertEqual(parsed.duration, 0.071, accuracy: 0.0001)
        XCTAssertEqual(parsed.actions.count, 1)
        let action = parsed.actions[0]
        XCTAssertEqual(action.line, "click 10 20")
        XCTAssertTrue(action.ok)
        XCTAssertEqual(action.see, 10)
        XCTAssertEqual(action.act, 5)
        XCTAssertEqual(action.check, 6)
        XCTAssertTrue(parsed.notes.isEmpty)
    }

    func testParseLocalWithoutRunRecordIsActive() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("history-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("run-20261219-120000.jsonl")
        try #"{"type":"turn","turn":1,"lines":[{"kind":"command","line":"wait 5"}]}"#
            .write(to: file, atomically: true, encoding: .utf8)
        let parsed = try XCTUnwrap(HistoryStore.parseLocal(file))
        XCTAssertEqual(parsed.state, "active")
        XCTAssertEqual(parsed.stop, "")
        XCTAssertEqual(parsed.actions.count, 1)
    }

    func testRemoteSummariesHaveNoActions() {
        let rows: [[String: Any]] = [
            [
                "id": "run-1", "ts": 1_800_000_000.0, "task": "remote task", "turns": 2,
                "commands": 3, "rejected": 1, "stop": "done", "mode": "drive", "duration_ms": 2500,
            ],
            ["id": "run-2", "ts": "2026-12-19T12:40:00+00:00", "task": "", "stop": "stopped"],
        ]
        let runs = HistoryStore.remoteRuns(rows)
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(runs[0].task, "remote task")
        XCTAssertEqual(runs[0].state, "done")
        XCTAssertEqual(runs[0].duration, 2.5, accuracy: 0.001)
        XCTAssertTrue(runs[0].actions.isEmpty)
        XCTAssertFalse(runs[0].isLocal)
        XCTAssertTrue(runs[0].hasStarted)
        XCTAssertEqual(runs[1].state, "failed")
        XCTAssertEqual(runs[1].title, "Untitled task")
    }

    func testSameSecondSuffixSortsNumerically() {
        XCTAssertGreaterThan(
            HistoryStore.sortKey("run-20261219-101010-4.jsonl").suffix,
            HistoryStore.sortKey("run-20261219-101010-2.jsonl").suffix)
        XCTAssertEqual(HistoryStore.sortKey("run-20261219-101010.jsonl").suffix, 0)
        XCTAssertEqual(HistoryStore.sortKey("run-20261219-101010.jsonl").stamp, "20261219-101010")
    }
}
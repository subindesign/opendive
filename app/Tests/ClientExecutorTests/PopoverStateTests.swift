import XCTest

@testable import OpenDive

/// Offline tests for the popover's pure state: step text, durations, the
/// Insert line rules, the Recent file loader and the menu-bar activity word.
/// No brain, no network, no input.
final class PopoverStateTests: XCTestCase {
    func testStepTitlesArePlainWords() {
        XCTAssertEqual(
            PopoverStepText.title(line: "say \"I only received \\\"You.\\\"\""),
            "Said “I only received \"You.\"”")
        XCTAssertEqual(PopoverStepText.title(line: "done \"all set\""), "Done: “all set”")
        XCTAssertEqual(PopoverStepText.title(line: "done"), "Done")
        XCTAssertEqual(PopoverStepText.title(line: "type \"hello world\""), "Typed “hello world”")
        XCTAssertEqual(PopoverStepText.title(line: "type #3 \"hello\""), "Typed “hello”")
        XCTAssertEqual(PopoverStepText.title(line: "click 640 360"), "Clicked 640 360")
        XCTAssertEqual(PopoverStepText.title(line: "click #3"), "Clicked element #3")
        XCTAssertEqual(PopoverStepText.title(line: "wait 500"), "Waited 0.5 s")
        XCTAssertEqual(PopoverStepText.title(line: "wait 1000"), "Waited 1 s")
        XCTAssertEqual(PopoverStepText.title(line: "press cmd+t"), "Pressed cmd+t")
        XCTAssertEqual(PopoverStepText.title(line: "open \"Safari\""), "Opened “Safari”")
        XCTAssertEqual(PopoverStepText.title(line: "scroll 640 360 0 9"), "Scrolled 640 360 0 9")
        XCTAssertEqual(PopoverStepText.title(line: "done \"ok\"", verb: "done"), "Done: “ok”")
        XCTAssertEqual(PopoverStepText.title(line: ""), "Step")
        XCTAssertEqual(PopoverStepText.verb(of: "type \"x\""), "type")
        XCTAssertEqual(PopoverStepText.verb(of: "  click 1 2"), "click")
    }

    func testStepTextArgumentUnescapes() {
        XCTAssertEqual(PopoverStepText.textArgument("\"a\\\"b\""), "a\"b")
        XCTAssertEqual(PopoverStepText.textArgument("#2 \"hi\""), "hi")
        XCTAssertEqual(PopoverStepText.textArgument("'bye'"), "bye")
        XCTAssertNil(PopoverStepText.textArgument("   "))
    }

    func testDurationsAndAgo() {
        XCTAssertEqual(PopoverFormat.elapsed(0), "0:00")
        XCTAssertEqual(PopoverFormat.elapsed(67.9), "1:07")
        XCTAssertEqual(PopoverFormat.duration(nil), "—")
        XCTAssertEqual(PopoverFormat.duration(0.1), "0.1 s")
        XCTAssertEqual(PopoverFormat.duration(7.7), "7.7 s")
        XCTAssertEqual(PopoverFormat.duration(17), "17 s")
        XCTAssertEqual(PopoverFormat.duration(120), "2 min")
        XCTAssertEqual(PopoverFormat.duration(7200), "2 h")
        XCTAssertEqual(PopoverFormat.stepTime(0.44), "0.4 s")
        XCTAssertEqual(PopoverFormat.stepTime(12), "12 s")
        let base = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(PopoverFormat.countdown(until: base.addingTimeInterval(2.2), now: base), 3)
        XCTAssertEqual(PopoverFormat.countdown(until: base.addingTimeInterval(-1), now: base), 0)
        XCTAssertEqual(PopoverFormat.ago(base.addingTimeInterval(-30), now: base), "1 m")
        XCTAssertEqual(PopoverFormat.ago(base.addingTimeInterval(-180), now: base), "3 m")
        XCTAssertEqual(PopoverFormat.ago(base.addingTimeInterval(-7200), now: base), "2 h")
    }

    func testInsertLineIsOneLineAndNeverPressesReturn() {
        XCTAssertEqual(PopoverAnswerInsert.oneLine("  hello\n  world\t!  "), "hello world !")
        XCTAssertNil(PopoverAnswerInsert.oneLine("   "))
        XCTAssertEqual(PopoverAnswerInsert.oneLine("a\u{202E}b"), "ab")
        XCTAssertEqual(
            PopoverAnswerInsert.typeLine("say \"hi\""), "type \"say \\\"hi\\\"\"")
        XCTAssertEqual(
            PopoverAnswerInsert.typeLine("back\\slash"), "type \"back\\\\slash\"")
        XCTAssertNil(PopoverAnswerInsert.typeLine(""))
        XCTAssertEqual(
            PopoverAnswerInsert.taskText("Hello. How are you today"),
            "type Hello. How are you today")
        XCTAssertEqual(
            PopoverAnswerInsert.oneLine(String(repeating: "a", count: 2_100))?.count, 2_000)
    }

    func testRecentFilesLoadNewestFirstWithDurations() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("popover-recent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let older = dir.appendingPathComponent("run-20261219-142252.jsonl")
        try """
        {"type": "turn", "run": "run-20261219-142252", "ts": "2026-12-19T03:22:51+00:00", "turn": 1, "command": 1}
        {"type": "run", "run": "run-20261219-142252", "ts": "2026-12-19T03:22:52+00:00", "task": "scroll down", "turns": 1, "stop": "done"}
        """.write(to: older, atomically: true, encoding: .utf8)
        let newer = dir.appendingPathComponent("run-20261219-142414-2.jsonl")
        try """
        {"type": "run", "run": "run-20261219-142414-2", "ts": "2026-12-19T03:24:15+00:00", "task": "Play Spotify", "turns": 1, "stop": "stopped", "duration_ms": 1234}
        """.write(to: newer, atomically: true, encoding: .utf8)

        let runs = PopoverRecentFiles.load(limit: 3, directory: dir)
        XCTAssertEqual(runs.map(\.title), ["Play Spotify", "scroll down"])
        XCTAssertEqual(runs.map(\.landed), [false, true])
        XCTAssertEqual(runs[0].duration ?? 0, 1.234, accuracy: 0.001)
        XCTAssertEqual(runs[1].duration ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(PopoverRecentFiles.load(limit: 1, directory: dir).count, 1)
        XCTAssertTrue(
            PopoverRecentFiles.load(limit: 3, directory: dir.appendingPathComponent("missing"))
                .isEmpty)
        XCTAssertNotNil(PopoverRecentFiles.parseDate("2026-12-19T03:24:15+00:00"))
        XCTAssertNotNil(PopoverRecentFiles.dateFromName("run-20261219-142414-2.jsonl"))
    }

    func testMenuBarActivityWords() {
        func resolve(
            _ connection: BrainConnection = .connected, running: Bool = false,
            listening: Bool = false, liveRunning: Bool = false, waiting: Bool = false,
            hasSteps: Bool = false, status: String = "ready"
        ) -> MenuBarActivity {
            MenuBarActivity.resolve(
                connection: connection, running: running, listening: listening,
                liveRunning: liveRunning, waiting: waiting, hasSteps: hasSteps, status: status)
        }
        XCTAssertEqual(resolve(.idle, running: true), .idle)
        XCTAssertEqual(resolve(running: true, hasSteps: true), .working)
        XCTAssertEqual(resolve(running: true), .thinking)
        XCTAssertTrue(resolve(running: true, hasSteps: true).isActive)
        XCTAssertEqual(resolve(running: true, waiting: true, hasSteps: true), .waiting)
        XCTAssertEqual(resolve(listening: true), .listening)
        XCTAssertEqual(resolve(liveRunning: true), .listening)
        XCTAssertEqual(resolve(status: "stopping…"), .paused)
        XCTAssertFalse(resolve(status: "stopping…").isActive)
        XCTAssertEqual(resolve(running: true, status: "error: boom"), .failed)
        XCTAssertEqual(resolve(status: "done"), .done)
        XCTAssertFalse(resolve(status: "done").isActive)
        XCTAssertEqual(resolve(), .idle)
        XCTAssertEqual(MenuBarActivity.idle.word, "Ready")
        XCTAssertEqual(MenuBarActivity.failed.word, "Error")
    }
}

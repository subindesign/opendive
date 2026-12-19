import Foundation
import XCTest

@testable import OpenDive

/// Offline tests for the BrainModel glue of the native client executor:
/// frame size → screen mapping, `computer.execute` → `command.result`,
/// refusal in non-acting modes, and stop (`stop.request` / kill switch).
/// Recording posters only: no real input is posted, no screen is captured.
final class ClientExecutionGlueTests: XCTestCase {
    // MARK: - Fixtures

    /// A 2× Retina main screen (frame 1280×831 px) with a 1× screen to its
    /// right (frame 1280×720 px), in Quartz global points.
    func displays() -> [DisplayGeometry] {
        [
            DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1512, heightPt: 982, scale: 2),
            DisplayGeometry(id: 2, x: 1512, y: 0, widthPt: 1920, heightPt: 1080, scale: 1),
        ]
    }

    func screenMapping() -> Mapping {
        Mapping(
            shotW: 1000, shotH: 1000,
            display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 1000, scale: 1))
    }

    func envelope(_ type: String, _ data: [String: Any]) -> String {
        let object: [String: Any] = ["v": 1, "type": type, "data": data]
        let payload = try? JSONSerialization.data(withJSONObject: object)
        return payload.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    // MARK: - Frame size → Mapping

    func testFrameMappingPicksTheScreenWhoseCappedFrameMatches() throws {
        let screens = displays()
        // 1512×982 at 2× capped at 1280 → 1280×831: the main screen.
        let main = try XCTUnwrap(
            FrameMapping.mapping(frameWidth: 1280, frameHeight: 831, displays: screens))
        XCTAssertEqual(main.display.id, 1)
        XCTAssertEqual(main.shotW, 1280)
        XCTAssertEqual(main.shotH, 831)
        let corner = main.toGlobal(0, 0)
        XCTAssertEqual(corner.x, 0.6, accuracy: 0.05)  // 0.5 · 1512 / 1280 = 0.59
        XCTAssertEqual(corner.y, 0.6, accuracy: 0.05)

        // 1920×1080 at 1× capped at 1280 → 1280×720: the second screen, right of the first.
        let second = try XCTUnwrap(
            FrameMapping.mapping(frameWidth: 1280, frameHeight: 720, displays: screens))
        XCTAssertEqual(second.display.id, 2)
        let p = second.toGlobal(1279, 719)
        XCTAssertEqual(p.x, 3431.3, accuracy: 0.2)  // 1512 + 1279.5 · 1920 / 1280
        XCTAssertEqual(p.y, 1079.3, accuracy: 0.2)  // 719.5 · 1080 / 720

        // Another max edge (640×416 is the main screen's shape, not its size):
        // the aspect ratio still picks the right screen, shot size kept.
        let resized = try XCTUnwrap(
            FrameMapping.mapping(frameWidth: 640, frameHeight: 416, displays: screens))
        XCTAssertEqual(resized.display.id, 1)
        XCTAssertEqual(resized.shotW, 640)
        XCTAssertEqual(resized.shotH, 416)

        // No screen has that shape: the primary one, shot size kept.
        XCTAssertEqual(
            FrameMapping.mapping(frameWidth: 100, frameHeight: 100, displays: screens)?.display.id, 1)

        // Fail closed: no frame size or no screen means no mapping (a plan with
        // pointer events then answers `no_frame_mapping`).
        XCTAssertNil(FrameMapping.mapping(frameWidth: 0, frameHeight: 831, displays: screens))
        XCTAssertNil(FrameMapping.mapping(frameWidth: 1280, frameHeight: 0, displays: screens))
        XCTAssertNil(FrameMapping.mapping(frameWidth: 1280, frameHeight: 831, displays: []))
    }

    func testFrameMappingReadsTheScreensAsQuartzGeometry() throws {
        guard let primary = FrameMapping.displays().first else {
            throw XCTSkip("no screen attached")
        }
        // The primary screen owns the Quartz origin; the rest are offsets from it.
        XCTAssertEqual(primary.x, 0)
        XCTAssertEqual(primary.y, 0)
        XCTAssertGreaterThan(primary.widthPt, 0)
        XCTAssertGreaterThan(primary.heightPt, 0)
        XCTAssertGreaterThan(primary.scale, 0)
        // Every screen's capped frame size round-trips through the mapping.
        let frame = Mapping.frameSize(
            widthPt: primary.widthPt, heightPt: primary.heightPt, scale: primary.scale)
        let mapped = FrameMapping.mapping(
            frameWidth: frame.0, frameHeight: frame.1, displays: FrameMapping.displays())
        XCTAssertEqual(mapped?.display, primary)
    }

    // MARK: - computer.execute → command.result (decoding → result)

    func testExecuteRequestDrivesTheExecutorAndAnswersCommandResult() throws {
        let poster = RecordingPoster()
        let execution = ClientExecution(
            mode: .drive, executor: Executor(mode: .drive, poster: poster))
        let data: [String: Any] = [
            "id": 7, "line": "click 40 60",
            "events": ["mouse.move 40 60", "mouse.down left", "mouse.up left"],
        ]
        let request = try XCTUnwrap(ExecuteRequest(data: data))
        let answered = expectation(description: "command.result")
        var result: [String: Any] = [:]
        execution.submit(request, mapping: screenMapping()) { payload in
            result = payload
            answered.fulfill()
        }
        wait(for: [answered], timeout: 3)
        XCTAssertEqual(Set(result.keys), ["id", "ran", "note"])
        XCTAssertEqual(result["id"] as? Int, 7)
        XCTAssertEqual(result["ran"] as? Bool, true)
        XCTAssertEqual(result["note"] as? String, "")
        // Frame px 40,60 on a 1000-pt screen → 40.5, 60.5 Quartz points.
        XCTAssertEqual(poster.log.map(\.0.kind), [.mouseMove, .mouseDown, .mouseUp])
        XCTAssertEqual(poster.log[0].0.x ?? 0, 40.5, accuracy: 0.01)
        XCTAssertEqual(poster.log[0].0.y ?? 0, 60.5, accuracy: 0.01)
        XCTAssertEqual(poster.log.map(\.1), [.system, .system, .system])
    }

    func testNonActingSessionsNeverPostAPlan() throws {
        for mode in [InputMode.dryRun, .guide] {
            let poster = RecordingPoster()
            let execution = ClientExecution(mode: mode, executor: Executor(mode: mode, poster: poster))
            let request = ExecuteRequest(
                id: 1, line: "click 40 60",
                events: ["mouse.move 40 60", "mouse.down left", "mouse.up left"])
            let outcome = execution.execute(request, mapping: screenMapping())
            XCTAssertFalse(outcome.ran, "\(mode)")
            XCTAssertEqual(outcome.note, CommandResultNote.notLive, "\(mode)")
            XCTAssertTrue(poster.log.isEmpty, "\(mode) posted input")
            XCTAssertEqual(
                request.result(outcome)["note"] as? String, CommandResultNote.notLive, "\(mode)")
        }
    }

    // MARK: - Stop

    func testStopRefusesFurtherPlansAndReleasesHeldInput() throws {
        let poster = RecordingPoster()
        let execution = ClientExecution(
            mode: .drive, executor: Executor(mode: .drive, poster: poster))
        let mapping = screenMapping()

        let held = expectation(description: "plan that holds the button")
        var heldResult: [String: Any] = [:]
        execution.submit(
            ExecuteRequest(
                id: 1, line: "hold", events: ["mouse.move 10 10", "mouse.down left"]),
            mapping: mapping
        ) { payload in
            heldResult = payload
            held.fulfill()
        }
        wait(for: [held], timeout: 3)
        XCTAssertEqual(heldResult["ran"] as? Bool, true)
        XCTAssertEqual(poster.log.map(\.0.kind), [.mouseMove, .mouseDown])

        execution.stop()
        XCTAssertTrue(execution.stoppedForRun)
        XCTAssertEqual(execution.refusal(), CommandResultNote.stopped)

        // The next submit is queued behind the stop's release: refused, and
        // the held button was let go in between.
        let after = expectation(description: "plan after the stop")
        var afterResult: [String: Any] = [:]
        execution.submit(
            ExecuteRequest(
                id: 2, line: "click 40 60",
                events: ["mouse.move 40 60", "mouse.down left", "mouse.up left"]),
            mapping: mapping
        ) { payload in
            afterResult = payload
            after.fulfill()
        }
        wait(for: [after], timeout: 3)
        XCTAssertEqual(afterResult["id"] as? Int, 2)
        XCTAssertEqual(afterResult["ran"] as? Bool, false)
        XCTAssertEqual(afterResult["note"] as? String, CommandResultNote.stopped)
        // The held button was dragged back to where it went down (10.5, 10.5)
        // and let go there — not at the refused plan's 40.5, 60.5 — and none
        // of the refused plan's events were posted.
        XCTAssertEqual(poster.log.map(\.0.kind), [.mouseMove, .mouseDown, .mouseDrag, .mouseUp])
        XCTAssertEqual(poster.log[2].0.x ?? 0, 10.5, accuracy: 0.01)
        XCTAssertEqual(poster.log[3].0.x ?? 0, 10.5, accuracy: 0.01)
        XCTAssertEqual(poster.log.count, 4)

        // A new run forgets the last run's stop.
        execution.reset()
        XCTAssertFalse(execution.stoppedForRun)
        XCTAssertNil(execution.refusal())
    }

    func testStopAbortsAPlanMidwayAndRefusesTheRest() throws {
        let poster = RecordingPoster()
        let executor = Executor(mode: .drive, poster: poster)
        let execution = ClientExecution(mode: .drive, executor: executor)
        // The stop fires once the first step went out: the rest of the plan is
        // not posted and the reply is the stop note.
        executor.shouldStop = { !poster.log.isEmpty }
        let request = ExecuteRequest(
            id: 3, line: "click 40 60",
            events: ["mouse.move 40 60", "mouse.down left", "mouse.up left"])
        let outcome = execution.execute(request, mapping: screenMapping())
        XCTAssertFalse(outcome.ran)
        XCTAssertEqual(outcome.note, CommandResultNote.stopped)
        XCTAssertEqual(poster.log.map(\.0.kind), [.mouseMove])
    }

    // MARK: - BrainModel glue

    /// Set UserDefaults keys for one test and restore them afterwards.
    private func withDefaults<T>(_ values: [String: Any?], _ body: () throws -> T) rethrows -> T {
        let defaults = UserDefaults.standard
        var old: [String: Any?] = [:]
        for key in values.keys { old[key] = defaults.object(forKey: key) }
        defer {
            for (key, value) in old {
                if let value {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }
        for (key, value) in values {
            if let value {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        return try body()
    }

    /// A model whose session is active in `mode` with the stored consent and
    /// (for Drive) Allow Drive mode set; RecordingPoster only, no real input.
    private func makeModel(mode: String, poster: RecordingPoster) -> BrainModel {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        UserDefaults.standard.set([], forKey: ConsentStore.recipientsKey)
        UserDefaults.standard.set(true, forKey: SettingsKeys.driveConsent)
        let model = BrainModel()
        model.mode = mode
        model.makeExecution = { wanted in
            ClientExecution(mode: wanted, executor: Executor(mode: wanted, poster: poster))
        }
        model.setActiveSession(id: "s1", mode: mode, consented: true)
        return model
    }

    func testBrainModelPostsComputerExecuteAndAnswersCommandResult() throws {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        try withDefaults([
            SettingsKeys.driveConsent: true, ConsentStore.recipientsKey: [],
            BrainModel.modeKey: "drive", ScreenStreamer.privateAppKey: "",
        ]) {
            let poster = RecordingPoster()
            let model = BrainModel()
            model.mode = "drive"
            model.makeExecution = { wanted in
                ClientExecution(mode: wanted, executor: Executor(mode: wanted, poster: poster))
            }
            model.setActiveSession(id: "s1", mode: "drive", consented: true)
            var sent: [(type: String, data: [String: Any])] = []
            let answered = expectation(description: "command.result")
            model.onSend = { type, data in
                sent.append((type, data))
                if type == "command.result" { answered.fulfill() }
            }

            model.handle(envelope("frame", ["turn": 1, "width": 1280, "height": 831, "source": "client"]))
            if !FrameMapping.displays().isEmpty {
                XCTAssertEqual(model.lastFrameMapping?.shotW, 1280)
                XCTAssertEqual(model.lastFrameMapping?.shotH, 831)
            }

            model.handle(
                envelope("computer.execute", [
                    "id": 4, "line": "type \"hi\"", "events": ["type \"hi\""],
                ]))
            wait(for: [answered], timeout: 3)
            let result = try XCTUnwrap(sent.last { $0.type == "command.result" }?.data)
            XCTAssertEqual(Set(result.keys), ["id", "ran", "note"])
            XCTAssertEqual(result["id"] as? Int, 4)
            XCTAssertEqual(result["ran"] as? Bool, true)
            XCTAssertEqual(result["note"] as? String, "")
            XCTAssertFalse(poster.log.isEmpty)
            XCTAssertTrue(poster.log.allSatisfy { $0.0.kind == .unicode })
        }
    }

    func testBrainModelRefusesComputerExecuteInDryRunWithoutPosting() throws {
        let poster = RecordingPoster()
        let model = BrainModel()
        let originalMode = model.mode
        defer { model.mode = originalMode }
        model.mode = "dry-run"
        model.makeExecution = { wanted in
            ClientExecution(mode: wanted, executor: Executor(mode: wanted, poster: poster))
        }
        let answered = expectation(description: "command.result")
        var result: [String: Any] = [:]
        model.onSend = { type, data in
            if type == "command.result" {
                result = data
                answered.fulfill()
            }
        }
        model.handle(
            envelope("computer.execute", [
                "id": 9, "line": "click 40 60",
                "events": ["mouse.move 40 60", "mouse.down left", "mouse.up left"],
            ]))
        wait(for: [answered], timeout: 3)
        XCTAssertEqual(result["id"] as? Int, 9)
        XCTAssertEqual(result["ran"] as? Bool, false)
        XCTAssertEqual(result["note"] as? String, CommandResultNote.notLive)
        XCTAssertTrue(poster.log.isEmpty, "dry-run posted input")
    }

    func testStopRequestStopsTheSessionExecutorUntilTheNextRunStarts() throws {
        try withDefaults([
            SettingsKeys.driveConsent: true, ConsentStore.recipientsKey: [],
            BrainModel.modeKey: "drive", ScreenStreamer.privateAppKey: "",
        ]) {
            let poster = RecordingPoster()
            let model = makeModel(mode: "drive", poster: poster)
            var sent: [(type: String, data: [String: Any])] = []
            model.onSend = { type, data in sent.append((type, data)) }
            let click: [String: Any] = [
                "id": 5, "line": "click 40 60",
                "events": ["mouse.move 40 60", "mouse.down left", "mouse.up left"],
            ]

            // A stop signal: every later plan this run is refused, not posted.
            model.handle(envelope("stop.request", [:]))
            let first = expectation(description: "refused")
            model.onSend = { type, data in
                sent.append((type, data))
                if type == "command.result" { first.fulfill() }
            }
            model.handle(envelope("computer.execute", click))
            wait(for: [first], timeout: 3)
            let refused = try XCTUnwrap(sent.last { $0.type == "command.result" }?.data)
            XCTAssertEqual(refused["id"] as? Int, 5)
            XCTAssertEqual(refused["ran"] as? Bool, false)
            XCTAssertEqual(refused["note"] as? String, CommandResultNote.stopped)
            XCTAssertTrue(poster.log.isEmpty)

            // `run.started` clears a brain-requested stop: the next plan posts again.
            model.handle(envelope("run.started", ["task": "t", "provider": "fake", "live": true]))
            let posted = expectation(description: "posted")
            model.onSend = { type, data in
                sent.append((type, data))
                if type == "command.result" { posted.fulfill() }
            }
            model.handle(
                envelope("computer.execute", [
                    "id": 6, "line": "type \"hi\"", "events": ["type \"hi\""],
                ]))
            wait(for: [posted], timeout: 3)
            let ran = try XCTUnwrap(sent.last { $0.type == "command.result" }?.data)
            XCTAssertEqual(ran["id"] as? Int, 6)
            XCTAssertEqual(ran["ran"] as? Bool, true)
            XCTAssertEqual(ran["note"] as? String, "")
            XCTAssertFalse(poster.log.isEmpty)
            XCTAssertTrue(poster.log.allSatisfy { $0.0.kind == .unicode })
        }
    }

    func testBrainModelMapsAPlanFromTheLastFrame() throws {
        guard let primary = FrameMapping.displays().first else {
            throw XCTSkip("no screen attached")
        }
        withDefaults([
            SettingsKeys.driveConsent: true, ConsentStore.recipientsKey: [],
            BrainModel.modeKey: "drive", ScreenStreamer.privateAppKey: "",
        ]) {
            let poster = RecordingPoster()
            let model = BrainModel()
            model.mode = "drive"
            model.makeExecution = { wanted in
                ClientExecution(mode: wanted, executor: Executor(mode: wanted, poster: poster))
            }
            model.setActiveSession(id: "s1", mode: "drive", consented: true)
            let frame = Mapping.frameSize(
                widthPt: primary.widthPt, heightPt: primary.heightPt, scale: primary.scale)
            let answered = expectation(description: "command.result")
            var result: [String: Any] = [:]
            model.onSend = { type, data in
                if type == "command.result" {
                    result = data
                    answered.fulfill()
                }
            }
            model.handle(
                envelope("frame", ["turn": 1, "width": frame.0, "height": frame.1, "source": "client"]))
            model.handle(
                envelope("computer.execute", [
                    "id": 11, "line": "click 0 0",
                    "events": ["mouse.move 0 0", "mouse.down left", "mouse.up left"],
                ]))
            wait(for: [answered], timeout: 3)
            XCTAssertEqual(result["ran"] as? Bool, true)
            XCTAssertEqual(result["note"] as? String, "")
            XCTAssertEqual(poster.log.map(\.0.kind), [.mouseMove, .mouseDown, .mouseUp])
            // Frame px 0,0 is the primary screen's top-left corner, plus half a
            // frame pixel in screen points.
            XCTAssertEqual(
                poster.log[0].0.x ?? -1, 0.5 * primary.widthPt / Double(frame.0), accuracy: 0.15)
            XCTAssertEqual(
                poster.log[0].0.y ?? -1, 0.5 * primary.heightPt / Double(frame.1), accuracy: 0.15)
        }
    }

    func testRequestStopSendsStopRequestAndLatchesTheExecutor() throws {
        withDefaults([
            SettingsKeys.driveConsent: true, ConsentStore.recipientsKey: [],
            BrainModel.modeKey: "drive", ScreenStreamer.privateAppKey: "",
        ]) {
            let poster = RecordingPoster()
            let model = makeModel(mode: "drive", poster: poster)
            var sent: [(type: String, data: [String: Any])] = []
            model.onSend = { type, data in sent.append((type, data)) }
            var paused = 0
            model.onPaused = { paused += 1 }
            model.running = true
            model.requestStop(reason: "Esc twice")
            XCTAssertEqual(sent.map(\.type), ["stop.request"])
            XCTAssertEqual((sent.first?.data ?? [:]).isEmpty, true)
            XCTAssertEqual(paused, 1)

            // Latched: a plan that was already on its way is refused, not posted.
            let answered = expectation(description: "command.result")
            var result: [String: Any] = [:]
            model.onSend = { type, data in
                if type == "command.result" {
                    result = data
                    answered.fulfill()
                }
            }
            model.handle(
                envelope("computer.execute", ["id": 12, "line": "type \"hi\"", "events": ["type \"hi\""]]))
            wait(for: [answered], timeout: 3)
            XCTAssertEqual(result["id"] as? Int, 12)
            XCTAssertEqual(result["ran"] as? Bool, false)
            XCTAssertEqual(result["note"] as? String, CommandResultNote.stopped)
            XCTAssertTrue(poster.log.isEmpty)

            // Nothing is sent when no task is running and nothing is busy.
            model.running = false
            sent.removeAll()
            model.onSend = { type, data in sent.append((type, data)) }
            model.requestStop(reason: "Esc twice")
            XCTAssertTrue(sent.isEmpty)
            XCTAssertEqual(paused, 1)
        }
    }
}

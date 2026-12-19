import CoreGraphics
import Foundation
import XCTest

@testable import OpenDive

/// Regression tests for the 2026-12-19 security review fixes (C1–C11).
/// Offline: RecordingPoster and injected sleeps only, no real input posted,
/// no screen captured.
final class SecurityFixesTests: XCTestCase {
    // MARK: - Helpers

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

    private func envelope(_ type: String, _ data: [String: Any]) -> String {
        let object: [String: Any] = ["v": 1, "type": type, "data": data]
        let payload = try? JSONSerialization.data(withJSONObject: object)
        return payload.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    private func mapping() -> Mapping {
        Mapping(
            shotW: 1000, shotH: 1000,
            display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 1000, scale: 1))
    }

    /// Wait until `condition` is true (polling the main run loop briefly).
    private func waitUntil(_ seconds: TimeInterval = 2, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    /// Let a submitted plan start on its queue (it posts its first event, then
    /// sleeps) so the main thread reads the recording poster after the writes.
    private func pause(_ seconds: TimeInterval = 0.2) {
        Thread.sleep(forTimeInterval: seconds)
    }

    private func tokenValues(_ url: URL) -> [String] {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        return (components?.queryItems ?? []).filter { $0.name == "token" }.compactMap(\.value)
    }

    private func mode(_ url: URL) -> Int? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.posixPermissions] as? NSNumber)?.intValue
    }

    /// A BrainModel with a consented, active Drive session and a recording
    /// executor (no real input). Call inside `withDefaults`.
    private func makeConsentedDriveModel(poster: RecordingPoster) -> BrainModel {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        UserDefaults.standard.set([], forKey: ConsentStore.recipientsKey)
        UserDefaults.standard.set(true, forKey: SettingsKeys.driveConsent)
        let model = BrainModel()
        model.mode = "drive"
        model.makeExecution = { wanted in
            ClientExecution(mode: wanted, executor: Executor(mode: wanted, poster: poster))
        }
        model.setActiveSession(id: "s1", mode: "drive", consented: true)
        return model
    }

    // MARK: - C1: computer.execute needs an active consented session (session mode)

    func testAllowsComputerExecuteRequiresSessionModeAndConsent() {
        XCTAssertFalse(
            BrainModel.allowsComputerExecute(
                sessionId: nil, sessionMode: "drive", sessionConsent: true, storedConsent: true,
                driveAllowed: true))
        XCTAssertFalse(
            BrainModel.allowsComputerExecute(
                sessionId: "", sessionMode: "drive", sessionConsent: true, storedConsent: true,
                driveAllowed: true))
        XCTAssertFalse(
            BrainModel.allowsComputerExecute(
                sessionId: "s", sessionMode: "dry-run", sessionConsent: true, storedConsent: true,
                driveAllowed: true))
        XCTAssertFalse(
            BrainModel.allowsComputerExecute(
                sessionId: "s", sessionMode: "guide", sessionConsent: true, storedConsent: true,
                driveAllowed: true))
        XCTAssertFalse(
            BrainModel.allowsComputerExecute(
                sessionId: "s", sessionMode: nil, sessionConsent: true, storedConsent: true,
                driveAllowed: true))
        XCTAssertTrue(
            BrainModel.allowsComputerExecute(
                sessionId: "s", sessionMode: "background", sessionConsent: true, storedConsent: true,
                driveAllowed: false))
        XCTAssertTrue(
            BrainModel.allowsComputerExecute(
                sessionId: "s", sessionMode: "drive", sessionConsent: true, storedConsent: true,
                driveAllowed: true))
        // Consent missing (either the session's or the stored recipients').
        XCTAssertFalse(
            BrainModel.allowsComputerExecute(
                sessionId: "s", sessionMode: "drive", sessionConsent: false, storedConsent: true,
                driveAllowed: true))
        XCTAssertFalse(
            BrainModel.allowsComputerExecute(
                sessionId: "s", sessionMode: "drive", sessionConsent: true, storedConsent: false,
                driveAllowed: true))
        // Drive needs Allow Drive mode on, Background does not.
        XCTAssertFalse(
            BrainModel.allowsComputerExecute(
                sessionId: "s", sessionMode: "drive", sessionConsent: true, storedConsent: true,
                driveAllowed: false))
        // The executor mode comes from the session, never the picker.
        XCTAssertEqual(BrainModel.executionMode(sessionMode: "drive"), .drive)
        XCTAssertEqual(BrainModel.executionMode(sessionMode: "background"), .background)
        XCTAssertEqual(BrainModel.executionMode(sessionMode: nil), .dryRun)
        XCTAssertEqual(BrainModel.executionMode(sessionMode: "bogus"), .dryRun)
    }

    func testComputerExecuteWithoutAnActiveSessionIsRefusedEvenInDrive() {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        withDefaults([
            SettingsKeys.driveConsent: true, ConsentStore.recipientsKey: [],
            BrainModel.modeKey: "drive", ScreenStreamer.privateAppKey: "",
        ]) {
            let poster = RecordingPoster()
            let model = BrainModel()
            model.mode = "drive"
            var built: [InputMode] = []
            model.makeExecution = { wanted in
                built.append(wanted)
                return ClientExecution(mode: wanted, executor: Executor(mode: wanted, poster: poster))
            }
            var result: [String: Any] = [:]
            let answered = expectation(description: "command.result")
            model.onSend = { type, data in
                if type == "command.result" {
                    result = data
                    answered.fulfill()
                }
            }
            // Drive is selected and consent is stored, but no session exists.
            model.handle(
                envelope("computer.execute", [
                    "id": 21, "line": "type \"hi\"", "events": ["type \"hi\""],
                ]))
            wait(for: [answered], timeout: 3)
            XCTAssertEqual(result["id"] as? Int, 21)
            XCTAssertEqual(result["ran"] as? Bool, false)
            XCTAssertEqual(result["note"] as? String, CommandResultNote.notLive)
            XCTAssertTrue(poster.log.isEmpty, "posted without a session")
            XCTAssertTrue(built.isEmpty, "built an executor for a refused plan")
        }
    }

    func testCurrentExecutionUsesSessionModeNotThePicker() {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        withDefaults([
            SettingsKeys.driveConsent: true, ConsentStore.recipientsKey: [],
            BrainModel.modeKey: "drive", ScreenStreamer.privateAppKey: "",
        ]) {
            let poster = RecordingPoster()
            let model = BrainModel()
            model.mode = "drive"  // the picker says Drive
            var built: [InputMode] = []
            model.makeExecution = { wanted in
                built.append(wanted)
                return ClientExecution(mode: wanted, executor: Executor(mode: wanted, poster: poster))
            }
            // The session echoed dry-run: no acting, and a dry-run executor.
            model.setActiveSession(id: "s1", mode: "dry-run", consented: true)
            model.handle(envelope("stop.request", [:]))
            XCTAssertEqual(built, [.dryRun])

            // A Drive session gets a Drive executor even if the picker is changed.
            model.setActiveSession(id: "s2", mode: "drive", consented: true)
            model.mode = "dry-run"  // the picker now says Dry-run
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
                    "id": 22, "line": "type \"hi\"", "events": ["type \"hi\""],
                ]))
            wait(for: [answered], timeout: 3)
            XCTAssertEqual(result["ran"] as? Bool, true)
            XCTAssertEqual(result["note"] as? String, "")
            XCTAssertEqual(built, [.dryRun, .drive])
            XCTAssertFalse(poster.log.isEmpty)
        }
    }

    func testSessionCreatedWithoutConsentCannotPostEvenIfModeEchoedActing() {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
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
            model.setActiveSession(id: "s1", mode: "drive", consented: false)
            var result: [String: Any] = [:]
            let answered = expectation(description: "command.result")
            model.onSend = { type, data in
                if type == "command.result" {
                    result = data
                    answered.fulfill()
                }
            }
            model.handle(
                envelope("computer.execute", [
                    "id": 23, "line": "type \"hi\"", "events": ["type \"hi\""],
                ]))
            wait(for: [answered], timeout: 3)
            XCTAssertEqual(result["ran"] as? Bool, false)
            XCTAssertEqual(result["note"] as? String, CommandResultNote.notLive)
            XCTAssertTrue(poster.log.isEmpty)
        }
    }

    // MARK: - C2: wait clamp, interruptible slices, no queued release behind a wait

    func testWaitMsIsClampedToTheCoreLimit() {
        XCTAssertEqual(WaitPolicy.maxMS, 10_000)
        XCTAssertEqual(WaitPolicy.clamp(-5), 0)
        XCTAssertEqual(WaitPolicy.clamp(250), 250)
        XCTAssertEqual(WaitPolicy.clamp(10_000), 10_000)
        XCTAssertEqual(WaitPolicy.clamp(Int.max), 10_000)
        XCTAssertEqual(ProtocolPlanLine.parse("wait 250"), .wait(ms: 250))
        XCTAssertEqual(ProtocolPlanLine.parse("wait 999999999"), .wait(ms: WaitPolicy.maxMS))
        XCTAssertEqual(ProtocolPlanLine.parse("wait \(Int.max)"), .wait(ms: WaitPolicy.maxMS))
        var held = HeldState()
        let planned = try? EventPlanner.plan(.wait(ms: Int.max), mapping: nil, held: &held)
        XCTAssertEqual(planned?.first?.ms, WaitPolicy.maxMS)
    }

    func testExecutorWaitSleepsInClampedInterruptibleSlices() {
        let poster = RecordingPoster()
        let ex = Executor(mode: .background, poster: poster)
        var slices: [useconds_t] = []
        ex.waitSleep = { slices.append($0) }
        // Int.max ms would overflow `useconds_t(ms) * 1000`; it is clamped to
        // 10 s and sliced without ever hitting the trap.
        let out = ex.execute(.wait(ms: Int.max), mapping: nil)
        XCTAssertTrue(out.ok)
        XCTAssertEqual(slices.count, WaitPolicy.maxMS / WaitPolicy.sliceMS)
        XCTAssertTrue(slices.allSatisfy { $0 <= useconds_t(WaitPolicy.sliceMS) * 1000 })
        XCTAssertEqual(slices.reduce(0) { $0 + Int($1) }, WaitPolicy.maxMS * 1000)

        slices.removeAll()
        ex.shouldStop = { slices.count >= 2 }
        let stopped = ex.execute(.wait(ms: 10_000), mapping: nil)
        XCTAssertFalse(stopped.ok)
        XCTAssertEqual(stopped.error, CommandResultNote.stopped)
        XCTAssertEqual(slices.count, 2)
    }

    func testCGEventPosterSleepIsClampedAndStopsInSlices() {
        let poster = CGEventPoster()
        var slices: [useconds_t] = []
        poster.sleepSlice = { slices.append($0) }
        try? poster.post(OSEvent(.sleep, ms: Int.max), to: .system)
        XCTAssertEqual(slices.count, WaitPolicy.maxMS / WaitPolicy.sliceMS)
        XCTAssertEqual(slices.reduce(0) { $0 + Int($1) }, WaitPolicy.maxMS * 1000)
        XCTAssertTrue(slices.allSatisfy { $0 <= useconds_t(WaitPolicy.sliceMS) * 1000 })

        slices.removeAll()
        poster.shouldStop = { slices.count >= 2 }
        try? poster.post(OSEvent(.sleep, ms: 10_000), to: .system)
        XCTAssertEqual(slices.count, 2)
    }

    func testStopAbortsASleepingPlanAndReleasesHeldInputPromptly() {
        let poster = RecordingPoster()
        let execution = ClientExecution(mode: .drive, executor: Executor(mode: .drive, poster: poster))
        let answered = expectation(description: "sleeping plan stopped")
        var result: [String: Any] = [:]
        execution.submit(
            ExecuteRequest(
                id: 31, line: "hold then wait",
                events: ["mouse.down left", "wait 10000"]),
            mapping: nil
        ) { payload in
            result = payload
            answered.fulfill()
        }
        pause()
        XCTAssertTrue(poster.log.contains { $0.0.kind == .mouseDown }, "the plan never started its wait")
        let started = Date()
        execution.stop()
        wait(for: [answered], timeout: 2)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.0, "stop queued behind the wait")
        XCTAssertEqual(result["ran"] as? Bool, false)
        XCTAssertEqual(result["note"] as? String, CommandResultNote.stopped)
        XCTAssertEqual(poster.log.last?.0.kind, .mouseUp, "held button not released")
    }

    func testStopReleasesHeldInputImmediatelyWhenNothingIsPosting() {
        let poster = RecordingPoster()
        let execution = ClientExecution(mode: .drive, executor: Executor(mode: .drive, poster: poster))
        let held = expectation(description: "hold plan finished")
        execution.submit(
            ExecuteRequest(id: 32, line: "hold", events: ["mouse.down left"]), mapping: nil
        ) { _ in held.fulfill() }
        wait(for: [held], timeout: 3)
        XCTAssertEqual(poster.log.map(\.0.kind), [.mouseDown])
        execution.stop()
        // Nothing was posting: the release happened right here, not later.
        XCTAssertEqual(poster.log.map(\.0.kind), [.mouseDown, .mouseUp])
    }

    // MARK: - C3: requestStop on busy execution; user stop latch; kill switch

    func testRequestStopStopsABusyExecutionEvenWhenNotRunning() {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        withDefaults([
            SettingsKeys.driveConsent: true, ConsentStore.recipientsKey: [],
            BrainModel.modeKey: "drive", ScreenStreamer.privateAppKey: "",
        ]) {
            let poster = RecordingPoster()
            let model = makeConsentedDriveModel(poster: poster)
            model.running = false
            model.handle(
                envelope("computer.execute", [
                    "id": 33, "line": "hold then wait",
                    "events": ["mouse.down left", "wait 10000"],
                ]))
            pause()
            XCTAssertTrue(poster.log.contains { $0.0.kind == .mouseDown }, "the plan never started")
            var result: [String: Any] = [:]
            let answered = expectation(description: "command.result")
            model.onSend = { type, data in
                if type == "command.result" {
                    result = data
                    answered.fulfill()
                }
            }
            let started = Date()
            model.requestStop(reason: "Esc twice")
            wait(for: [answered], timeout: 2)
            XCTAssertLessThan(Date().timeIntervalSince(started), 2.0)
            XCTAssertEqual(result["ran"] as? Bool, false)
            XCTAssertEqual(result["note"] as? String, CommandResultNote.stopped)
            XCTAssertEqual(poster.log.last?.0.kind, .mouseUp)
            XCTAssertFalse(model.stopBusyExecution(), "nothing is busy after the stop")
        }
    }

    func testStopBusyExecutionStopsTheExecutorForTheKillSwitch() {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        withDefaults([
            SettingsKeys.driveConsent: true, ConsentStore.recipientsKey: [],
            BrainModel.modeKey: "drive", ScreenStreamer.privateAppKey: "",
        ]) {
            let poster = RecordingPoster()
            let model = makeConsentedDriveModel(poster: poster)
            model.running = false
            model.handle(
                envelope("computer.execute", [
                    "id": 34, "line": "hold then wait",
                    "events": ["mouse.down left", "wait 10000"],
                ]))
            pause()
            XCTAssertTrue(poster.log.contains { $0.0.kind == .mouseDown })
            let answered = expectation(description: "command.result")
            model.onSend = { type, data in
                if type == "command.result" { answered.fulfill() }
            }
            XCTAssertTrue(model.stopBusyExecution(), "Esc x 2 must stop a busy executor")
            wait(for: [answered], timeout: 2)
            XCTAssertEqual(poster.log.last?.0.kind, .mouseUp)
        }
    }

    func testRunStartedDoesNotClearAUserStopLatch() {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        withDefaults([
            SettingsKeys.driveConsent: true, ConsentStore.recipientsKey: [],
            BrainModel.modeKey: "drive", ScreenStreamer.privateAppKey: "",
        ]) {
            let poster = RecordingPoster()
            let model = makeConsentedDriveModel(poster: poster)
            model.running = true
            let stopSent = expectation(description: "stop.request")
            model.onSend = { type, _ in if type == "stop.request" { stopSent.fulfill() } }
            model.requestStop(reason: "Esc twice")
            wait(for: [stopSent], timeout: 3)

            // The brain restarts/reports the run after the user's stop: the
            // executor must stay latched.
            model.handle(envelope("run.started", ["task": "t", "provider": "fake", "live": true]))
            var result: [String: Any] = [:]
            let answered = expectation(description: "command.result")
            model.onSend = { type, data in
                if type == "command.result" {
                    result = data
                    answered.fulfill()
                }
            }
            model.handle(
                envelope("computer.execute", [
                    "id": 35, "line": "type \"hi\"", "events": ["type \"hi\""],
                ]))
            wait(for: [answered], timeout: 3)
            XCTAssertEqual(result["ran"] as? Bool, false)
            XCTAssertEqual(result["note"] as? String, CommandResultNote.stopped)
            XCTAssertTrue(poster.log.isEmpty, "a user stop latch must survive run.started")
        }
    }

    // MARK: - C4: ~/.opendive 0700 and app-written files 0600

    func testPrivateFolderAndFilesAreTightened() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("od-private-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent(".opendive")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        XCTAssertEqual(mode(dir), 0o755)

        AppPrivateFiles.prepareDirectory(dir)
        XCTAssertEqual(mode(dir), 0o700, "~/.opendive must be 0700")

        let log = dir.appendingPathComponent("app.log")
        try AppPrivateFiles.write("hello\n", to: log)
        XCTAssertEqual(mode(log), 0o600, "app.log must be 0600")
        XCTAssertEqual(mode(dir), 0o700)

        let notes = dir.appendingPathComponent("app_notes.json")
        AppPrivateFiles.prepareFile(notes)
        XCTAssertEqual(mode(notes), 0o600)
        // An existing file left 0644 is tightened too.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: log.path)
        AppPrivateFiles.prepareFile(log)
        XCTAssertEqual(mode(log), 0o600)
    }

    func testAppLogWritesTheLogFileAs0600InsideA0700Folder() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("od-applog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent(".opendive")
        let log = dir.appendingPathComponent("app.log")
        let old = ProcessInfo.processInfo.environment[AppLog.overrideKey]
        setenv(AppLog.overrideKey, log.path, 1)
        defer {
            if let old {
                setenv(AppLog.overrideKey, old, 1)
            } else {
                unsetenv(AppLog.overrideKey)
            }
        }
        AppLog.log("permissions test")
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: log.path) })
        XCTAssertEqual(mode(dir), 0o700)
        XCTAssertEqual(mode(log), 0o600)
    }

    // MARK: - C5: secure-field mask covers every on-screen app, never raw

    func testSecureFieldMaskWalksEveryOnScreenAppAndFailsClosedWithoutAX() {
        var asked: [pid_t] = []
        let rects = SecureFieldMask.secureRects(
            frontmostPID: 1, appPIDs: [2, 3, 2], trusted: true
        ) { pid in
            asked.append(pid)
            return [CGRect(x: CGFloat(pid), y: 0, width: 10, height: 10)]
        }
        XCTAssertEqual(asked, [1, 2, 3], "every app is walked once, not just the frontmost")
        XCTAssertEqual(rects?.count, 3)
        XCTAssertNil(
            SecureFieldMask.secureRects(frontmostPID: 1, appPIDs: [2], trusted: false) { _ in
                XCTFail("must not walk AX when not trusted")
                return []
            },
            "no Accessibility permission = no mask = drop the frame")
    }

    func testOnScreenPIDsCollectsEveryVisibleApp() {
        let rows: [[String: Any]] = [
            [kCGWindowOwnerPID as String: NSNumber(value: 10)],
            [kCGWindowOwnerPID as String: NSNumber(value: 20)],
            [kCGWindowOwnerPID as String: NSNumber(value: 10)],
            [kCGWindowOwnerPID as String: NSNumber(value: 99)],
            [kCGWindowOwnerPID as String: NSNumber(value: 0)],
        ]
        XCTAssertEqual(ScreenStreamer.onScreenPIDs(from: rows, excluding: 99), [10, 20])
        XCTAssertEqual(
            ScreenStreamer.onScreenPIDs(
                applications: [1, 2, 2], windows: [2, 3, 99], excluding: 99),
            [1, 2, 3])
    }

    // MARK: - C7: ws:// only for loopback hosts

    func testSessionURLAllowsPlainWebSocketOnlyForLoopback() {
        XCTAssertNotNil(BrainModel.sessionURL("ws://127.0.0.1:8765"))
        XCTAssertNotNil(BrainModel.sessionURL("ws://localhost:8765"))
        XCTAssertNotNil(BrainModel.sessionURL("ws://[::1]:8765"))
        XCTAssertNotNil(BrainModel.sessionURL("wss://brain.example:443"))
        XCTAssertNotNil(BrainModel.sessionURL("wss://10.0.0.2:9000"))
        XCTAssertNil(BrainModel.sessionURL("ws://10.0.0.2:9000"))
        XCTAssertNil(BrainModel.sessionURL("ws://brain.example"))
        XCTAssertTrue(BrainModel.isLoopbackHost("LOCALHOST"))
        XCTAssertTrue(BrainModel.isLoopbackHost("[::1]"))
        XCTAssertFalse(BrainModel.isLoopbackHost("127.0.0.2"))
    }

    // MARK: - C8: synchronous release on quit

    func testReleaseSynchronouslyLetsGoHeldInputDuringALongWait() {
        let poster = RecordingPoster()
        let executor = Executor(mode: .drive, poster: poster)
        let execution = ClientExecution(mode: .drive, executor: executor)
        let answered = expectation(description: "sleeping plan stopped")
        var result: [String: Any] = [:]
        execution.submit(
            ExecuteRequest(
                id: 41, line: "hold then wait",
                events: ["mouse.down left", "wait 10000"]),
            mapping: nil
        ) { payload in
            result = payload
            answered.fulfill()
        }
        pause()
        XCTAssertTrue(poster.log.contains { $0.0.kind == .mouseDown })
        let started = Date()
        execution.releaseSynchronously()
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 1.0, "synchronous release waited behind the whole wait")
        XCTAssertTrue(executor.held.isEmpty)
        XCTAssertEqual(poster.log.last?.0.kind, .mouseUp, "held button was not released")
        wait(for: [answered], timeout: 2)
        XCTAssertEqual(result["ran"] as? Bool, false)
    }

    func testModelStopSynchronouslyReleasesHeldInput() {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        withDefaults([
            SettingsKeys.driveConsent: true, ConsentStore.recipientsKey: [],
            BrainModel.modeKey: "drive", ScreenStreamer.privateAppKey: "",
        ]) {
            let poster = RecordingPoster()
            let model = makeConsentedDriveModel(poster: poster)
            model.handle(
                envelope("computer.execute", [
                    "id": 42, "line": "hold then wait",
                    "events": ["mouse.down left", "wait 10000"],
                ]))
            pause()
            XCTAssertTrue(poster.log.contains { $0.0.kind == .mouseDown })
            model.onSend = { _, _ in }
            let started = Date()
            model.stop(synchronously: true)
            XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
            XCTAssertEqual(poster.log.last?.0.kind, .mouseUp)
        }
    }

    // MARK: - C9: Drive cannot be selected without Allow Drive mode

    func testModeCannotBeSetToDriveWithoutDriveConsent() {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        withDefaults([
            SettingsKeys.driveConsent: nil, BrainModel.modeKey: "background",
            ScreenStreamer.privateAppKey: "",
        ]) {
            let model = BrainModel()
            XCTAssertEqual(model.mode, "background")
            model.mode = "drive"
            XCTAssertEqual(model.mode, "background", "Drive must be refused while consent is off")
            XCTAssertEqual(UserDefaults.standard.string(forKey: BrainModel.modeKey), "background")

            // Stored mode "drive" is not handed out without consent either.
            UserDefaults.standard.set("drive", forKey: BrainModel.modeKey)
            XCTAssertEqual(BrainModel.storedMode(), "background")
            UserDefaults.standard.set(true, forKey: SettingsKeys.driveConsent)
            XCTAssertEqual(BrainModel.storedMode(), "drive")

            model.mode = "drive"
            XCTAssertEqual(model.mode, "drive")
            UserDefaults.standard.set(false, forKey: SettingsKeys.driveConsent)
            model.mode = "background"
            model.mode = "drive"
            XCTAssertEqual(model.mode, "background")
        }
    }

    // MARK: - C10: updater path must stay inside installer.updatesDir

    func testUpdaterPathMustResolveInsideTheUpdatesFolder() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("od-update-confine-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let updates = root.appendingPathComponent("Updates")
        let outside = root.appendingPathComponent("evil.dmg")
        try FileManager.default.createDirectory(at: updates, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: outside)
        let inside = updates.appendingPathComponent("OpenDive-0.2.0.dmg")
        try Data("x".utf8).write(to: inside)

        XCTAssertNotNil(UpdateInstall.confinedPath(inside.path, in: updates))
        XCTAssertNil(UpdateInstall.confinedPath(outside.path, in: updates))
        XCTAssertNil(UpdateInstall.confinedPath(updates.appendingPathComponent("../evil.dmg").path, in: updates))
        XCTAssertNil(UpdateInstall.confinedPath("relative/OpenDive.dmg", in: updates))
        XCTAssertNil(UpdateInstall.confinedPath(updates.path, in: updates))
        // A symlink inside the folder that points outside is refused.
        let link = updates.appendingPathComponent("link.dmg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertNil(UpdateInstall.confinedPath(link.path, in: updates))
        // A link that stays inside is fine.
        let goodLink = updates.appendingPathComponent("good-link.dmg")
        try FileManager.default.createSymbolicLink(at: goodLink, withDestinationURL: inside)
        XCTAssertNotNil(UpdateInstall.confinedPath(goodLink.path, in: updates))
    }

    // MARK: - C11: server token wiring

    func testServerTokenIsPassedAndUsedWithoutDuplicating() throws {
        let token = BrainModel.generateToken()
        XCTAssertFalse(token.isEmpty)
        XCTAssertNotEqual(token, BrainModel.generateToken())
        XCTAssertFalse(token.contains("="))
        XCTAssertFalse(token.contains("+"))
        XCTAssertFalse(token.contains("/"))

        XCTAssertEqual(
            BrainModel.serverArguments(token: token),
            ["serve", "--port", "0", "--allow-live", "--token", token])

        // A new server prints the URL with its token: keep it as printed.
        let printed = try XCTUnwrap(
            BrainModel.serverURL(fromLine: "opendive serve: ws://127.0.0.1:54321/v1/session?token=printed"))
        XCTAssertEqual(printed.path, "/v1/session")
        XCTAssertEqual(tokenValues(printed), ["printed"])
        let dialled = BrainModel.withToken(printed, token: token)
        XCTAssertEqual(tokenValues(dialled), ["printed"])

        // An older server prints no token: the app completes it with its own.
        let bare = try XCTUnwrap(
            BrainModel.serverURL(fromLine: "opendive serve: ws://127.0.0.1:54321/v1/session"))
        XCTAssertEqual(tokenValues(bare), [])
        let completed = BrainModel.withToken(bare, token: token)
        XCTAssertEqual(tokenValues(completed), [token])

        XCTAssertNil(BrainModel.serverURL(fromLine: "starting..."))
        XCTAssertEqual(
            BrainModel.redacted(printed),
            "ws://127.0.0.1:54321/v1/session?token=***")
    }
}

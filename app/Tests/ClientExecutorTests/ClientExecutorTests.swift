import ApplicationServices
import CoreGraphics
import Foundation
import XCTest

@testable import OpenDive

/// Offline tests for the native client executor
/// (Executor / EventPoster / AX / InputTap / KeyboardLayout). Pure logic and
/// recording posters only: no real input is posted, no app is opened.
final class ClientExecutorTests: XCTestCase {
    // MARK: - Fixtures

    func mapping(shotW: Int = 1000, shotH: Int = 1000, widthPt: Double = 1000, heightPt: Double = 1000) -> Mapping {
        Mapping(shotW: shotW, shotH: shotH,
                display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: widthPt, heightPt: heightPt, scale: 1))
    }

    func executor(_ mode: InputMode, target: String? = nil) -> (Executor, RecordingPoster) {
        let poster = RecordingPoster()
        let ex = Executor(mode: mode, targetApp: target, poster: poster)
        ex.frontmostPID = { 42 }
        ex.frontmostWait = 0
        ex.boundTarget = { ProcessIdentity(pid: 42, startSec: 1, startUsec: 0) }
        ex.targetAlive = { _ in true }
        ex.restrictClicksToTarget = mode == .drive
        return (ex, poster)
    }

    /// A background executor whose target app is a stub pid (default 42): no
    /// real app exists, so AX reads find nothing and posting goes through the
    /// recording poster (`.process(pid)`, never the OS).
    func stubBackground(pid: pid_t = 42) -> (Executor, RecordingPoster) {
        let poster = RecordingPoster()
        let ex = Executor(mode: .background, poster: poster)
        ex.resolveOpen = { _ in .app(path: "/tmp/FixtureApp.app") }
        ex.performOpen = { _, _ in nil }
        ex.runningPID = { _ in pid }
        ex.pidAtPoint = { _ in nil }  // never the real window under the test point
        _ = ex.execute(.open(target: "FixtureApp"), mapping: nil)  // routes keys to the stub pid
        ex.axTypeSettleTimeout = 0
        return (ex, poster)
    }

    // MARK: - Keys

    func testKeysNormalizeAliasesAndCombos() {
        XCTAssertEqual(Keys.normalize("Return"), "return")
        XCTAssertEqual(Keys.normalize("enter"), "return")
        XCTAssertEqual(Keys.normalize("ESC"), "escape")
        XCTAssertEqual(Keys.normalize("cmd"), "cmd")
        XCTAssertEqual(Keys.normalize("nope"), nil)
        XCTAssertEqual(Keys.parseCombo("cmd+shift+t"), ["cmd", "shift", "t"])
        XCTAssertEqual(Keys.parseCombo("Control + Option + Q"), ["control", "option", "q"])
        XCTAssertEqual(Keys.parseCombo("cmd+"), nil)
        XCTAssertEqual(Keys.parseCombo("cmd+bogus"), nil)
        XCTAssertEqual(Keys.flags(for: ["cmd", "shift"]), Keys.modifierFlags["cmd"]! | Keys.modifierFlags["shift"]!)
        XCTAssertEqual(Keys.codes["escape"], 53)
        XCTAssertEqual(Keys.escapeKeyCode, 53)
    }

    // MARK: - Keyboard layout

    func testKeyboardLayoutResolvesNamedKeysToFixedCodes() {
        XCTAssertEqual(KeyboardLayout.shared.resolve("return"), 36)
        XCTAssertEqual(KeyboardLayout.shared.resolve("escape"), 53)
        XCTAssertEqual(KeyboardLayout.shared.resolveStroke("f5"), KeyStroke(code: 96))
        // Character keys resolve through the live layout to some main-key code.
        if let a = KeyboardLayout.shared.resolve("a") { XCTAssertLessThan(a, 128) }
    }

    func testKeyboardLayoutBuildsShiftedAndOptionPunctuationTable() {
        let shiftMod = UInt32((0x0200 >> 8) & 0xff)
        let optionMod = UInt32((0x0800 >> 8) & 0xff)
        let shiftFlag = Keys.modifierFlags["shift"]!
        let optionFlag = Keys.modifierFlags["option"]!
        let table = KeyboardLayout.buildTable { code, ucMod in
            switch (code, ucMod) {
            case (0, 0): return "a"
            case (10, 0): return "\\"
            case (30, 0): return "+"
            case (26, shiftMod): return "/"
            case (29, shiftMod): return "="
            case (43, shiftMod): return ";"
            case (10, optionMod): return "`"
            case (30, optionMod): return "]"
            case (75, 0): return "/"
            case (81, 0): return "="
            default: return nil
            }
        }
        XCTAssertEqual(table["\\"], KeyStroke(code: 10, flags: 0))
        XCTAssertEqual(table["+"], KeyStroke(code: 30, flags: 0))
        XCTAssertEqual(table["="], KeyStroke(code: 29, flags: shiftFlag))
        XCTAssertEqual(table["/"], KeyStroke(code: 26, flags: shiftFlag))  // not keypad 75
        XCTAssertEqual(table[";"], KeyStroke(code: 43, flags: shiftFlag))
        XCTAssertEqual(table["["], nil)
        XCTAssertEqual(table["]"], KeyStroke(code: 30, flags: optionFlag))
        XCTAssertEqual(table["`"], KeyStroke(code: 10, flags: optionFlag))
    }

    // MARK: - Mapping

    func testMappingRoundTripsFramePixelsAndPoints() {
        let region = DisplayGeometry(id: 1, x: 1044, y: 662, widthPt: 436, heightPt: 288, scale: 2)
        let m = Mapping(shotW: 872, shotH: 576, display: region)
        let g = m.toGlobal(361, 220)
        XCTAssertEqual(g.x, 1224.75, accuracy: 0.2)
        XCTAssertEqual(g.y, 772.25, accuracy: 0.2)
        let s = m.toShot(1224.75, 772.25)
        XCTAssertEqual(s?.x, 361)
        XCTAssertEqual(s?.y, 220)
        XCTAssertNil(m.toShot(10, 10))
        let size = Mapping.frameSize(widthPt: 1512, heightPt: 982, scale: 2)
        XCTAssertEqual(size.0, 1280)
        XCTAssertEqual(size.1, 831)
    }

    // MARK: - Event plan

    func testEventPlannerClickAndDragPlans() throws {
        let m = mapping()
        var held = HeldState()
        let click = try EventPlanner.plan(.click(x: 10, y: 20, button: .left, count: 2), mapping: m, held: &held)
        XCTAssertEqual(click.map(\.kind), [.mouseMove, .mouseDown, .mouseUp, .mouseDown, .mouseUp])
        XCTAssertEqual(click.map(\.clickState), [1, 1, 1, 2, 2])
        let drag = try EventPlanner.plan(.drag(x1: 1, y1: 2, x2: 3, y2: 4), mapping: m, held: &held)
        XCTAssertEqual(drag.first?.kind, .mouseMove)
        XCTAssertEqual(drag.first?.kind, .mouseMove)
        XCTAssertTrue(drag.contains { $0.kind == .mouseDrag })
        XCTAssertEqual(drag.last?.kind, .mouseUp)
        XCTAssertEqual(drag.last?.x, 3.5)
    }

    func testEventPlannerPressHoldsModifiersAroundKey() throws {
        var held = HeldState()
        let evs = try EventPlanner.plan(.press(keys: ["cmd", "shift", "t"]), mapping: nil, held: &held)
        XCTAssertEqual(evs.map(\.kind), [.keyDown, .keyDown, .keyDown, .keyUp, .keyUp, .keyUp])
        XCTAssertEqual(evs.map(\.key), ["cmd", "shift", "t", "t", "shift", "cmd"])
        let all = Keys.modifierFlags["cmd"]! | Keys.modifierFlags["shift"]!
        XCTAssertEqual(evs[0].flags, Keys.modifierFlags["cmd"]!)  // cmd down
        XCTAssertEqual(evs[1].flags, all)                          // shift down with cmd still held
        XCTAssertEqual(evs[2].flags, all)                          // t down with both
        XCTAssertEqual(evs[3].flags, all)                          // t up
        XCTAssertEqual(evs[4].flags, Keys.modifierFlags["cmd"]!)   // shift up, cmd still held
        XCTAssertEqual(evs[5].flags, 0)                            // cmd up
        // hold / release mutate the held state
        _ = try EventPlanner.plan(.hold(key: "shift"), mapping: nil, held: &held)
        XCTAssertEqual(held.keys, ["shift"])
        _ = try EventPlanner.plan(.release(key: "shift"), mapping: nil, held: &held)
        XCTAssertTrue(held.isEmpty)
    }

    func testEventPlannerTypeChunksByUTF16Units() throws {
        var held = HeldState()
        let text = String(repeating: "a", count: 45)
        let evs = try EventPlanner.plan(.type(text: text), mapping: nil, held: &held)
        XCTAssertEqual(evs.map(\.kind), [.unicode, .unicode, .unicode])
        XCTAssertEqual(evs.map { $0.text?.count ?? 0 }, [20, 20, 5])
        XCTAssertEqual(evs.compactMap(\.text).joined(), text)
        // Emoji (2 UTF-16 units) never split a surrogate pair.
        let emoji = try EventPlanner.plan(.type(text: String(repeating: "🍎", count: 12)), mapping: nil, held: &held)
        XCTAssertEqual(emoji.compactMap(\.text).joined(), String(repeating: "🍎", count: 12))
        XCTAssertTrue(emoji.allSatisfy { ($0.text ?? "").utf16.count <= EventPlanner.typeChunk })
    }

    func testEventPlannerPointerCommandWithoutMappingFails() {
        var held = HeldState()
        XCTAssertThrowsError(try EventPlanner.plan(.click(x: 1, y: 1, button: .left, count: 1), mapping: nil, held: &held))
        XCTAssertEqual(try EventPlanner.plan(.say(text: "hi"), mapping: nil, held: &held), [])
    }

    // MARK: - Protocol event plan lines

    func testProtocolPlanParsesCanonicalCoreLines() {
        XCTAssertEqual(ProtocolPlanLine.parse("mouse.move 40 60"), .move(x: 40, y: 60))
        XCTAssertEqual(ProtocolPlanLine.parse("mouse.down left"), .down(.left))
        XCTAssertEqual(ProtocolPlanLine.parse("mouse.up right"), .up(.right))
        XCTAssertEqual(ProtocolPlanLine.parse("mouse.down middle"), .down(.middle))
        XCTAssertEqual(ProtocolPlanLine.parse("scroll 0 5"), .scroll(dx: 0, dy: 5))
        XCTAssertEqual(ProtocolPlanLine.parse("key.down cmd"), .keyDown("cmd"))
        XCTAssertEqual(ProtocolPlanLine.parse("key.up shift"), .keyUp("shift"))
        XCTAssertEqual(ProtocolPlanLine.parse("wait 250"), .wait(ms: 250))
        XCTAssertEqual(ProtocolPlanLine.parse("open \"Safari\""), .open("Safari"))
        XCTAssertEqual(ProtocolPlanLine.parse("release_all"), .releaseAll)
        XCTAssertEqual(ProtocolPlanLine.parse("type \"a b\""), .type("a b"))
        XCTAssertEqual(ProtocolPlanLine.parse("type \"say \\\"hi\\\"\\nnext\\tcol\""), .type("say \"hi\"\nnext\tcol"))
        XCTAssertEqual(ProtocolPlanLine.parse("type \"a  b\""), .type("a  b"))  // inner spacing kept
        XCTAssertEqual(ProtocolPlanLine.parse("type hello"), .type("hello"))
    }

    func testProtocolPlanMarksNonInputAndMalformedLinesNotInput() {
        for line in ["say \"hi\"", "done", "done \"all set\"", "", "mouse.move 10", "mouse.down purple",
                     "scroll 0", "wait -1", "wait x", "key.down", "key.up", "open \"\"", "unknown 1 2"] {
            let parsed = ProtocolPlanLine.parse(line)
            guard case .notInput = parsed else {
                XCTFail("\(line) should be notInput, got \(parsed)")
                continue
            }
            XCTAssertFalse(parsed.isInput)
        }
        XCTAssertTrue(ProtocolPlanLine.parse("mouse.move 1 2").isInput)
    }

    func testUnquoteMirrorsRustQuote() {
        XCTAssertEqual(ProtocolPlanLine.unquote("plain"), "plain")
        XCTAssertEqual(ProtocolPlanLine.unquote("'single'"), "single")
        XCTAssertEqual(ProtocolPlanLine.unquote("\"a\\\\b\""), "a\\b")
        XCTAssertEqual(ProtocolPlanLine.unquote("\"a\\\"b\""), "a\"b")
        XCTAssertEqual(ProtocolPlanLine.unquote("\"a\\qb\""), "a\\qb")
    }

    // MARK: - Envelope building (`computer.execute` → `command.result`)

    func testExecuteRequestDecodesAndBuildsCommandResult() {
        let data: [String: Any] = ["id": 3, "line": "click 40 60",
                                   "events": ["mouse.move 40 60", "mouse.down left", "mouse.up left"]]
        let request = ExecuteRequest(data: data)
        XCTAssertEqual(request, ExecuteRequest(id: 3, line: "click 40 60",
                                               events: ["mouse.move 40 60", "mouse.down left", "mouse.up left"]))
        let ok = ExecOutcome(ok: true, via: "hid-events")
        XCTAssertEqual(request?.result(ok)["id"] as? Int, 3)
        XCTAssertEqual(request?.result(ok)["ran"] as? Bool, true)
        XCTAssertEqual(request?.result(ok)["note"] as? String, "")
        let failed = ExecOutcome(ok: false, error: "no_frame_mapping", via: "none")
        XCTAssertEqual(request?.result(failed)["ran"] as? Bool, false)
        XCTAssertEqual(request?.result(failed)["note"] as? String, "no_frame_mapping")
        XCTAssertEqual(Set(request!.result(ok).keys), ["id", "ran", "note"])
        // Required keys missing or of the wrong type.
        XCTAssertNil(ExecuteRequest(data: ["line": "x", "events": [String]()]))
        XCTAssertNil(ExecuteRequest(data: ["id": 1, "events": [String]()]))
        XCTAssertNil(ExecuteRequest(data: ["id": 1, "line": "x", "events": "mouse.move 1 2"]))
        XCTAssertNil(ExecuteRequest(data: [:]))
    }

    // MARK: - Executor: dry-run and guide

    func testDryRunPlansButPostsNothing() {
        let (ex, rec) = executor(.dryRun)
        let m = mapping(shotW: 1280, shotH: 831, widthPt: 1512, heightPt: 982)
        let out = ex.execute(.click(x: 640, y: 415, button: .left, count: 1), mapping: m)
        XCTAssertTrue(out.ok)
        XCTAssertEqual(out.via, "dry-run")
        XCTAssertEqual(out.planned.map(\.kind), [.mouseMove, .mouseDown, .mouseUp])
        XCTAssertEqual(ex.postedCount, 0)
        XCTAssertNotNil(out.cursor)
        // the recorder saw the plan, nothing went to the OS
        XCTAssertEqual(rec.log.count, 3)
        XCTAssertEqual(out.ran, true)
        XCTAssertEqual(out.note, "")
    }

    func testDryRunTracksAndReleasesHeldInput() {
        let (ex, _) = executor(.dryRun)
        _ = ex.execute(.hold(key: "shift"), mapping: nil)
        _ = ex.execute(.holdMouse(button: .left), mapping: nil)
        XCTAssertEqual(ex.held.names, ["shift", "mouse_left"])
        let released = ex.releaseAll()
        XCTAssertEqual(released, ["shift", "mouse_left"])
        XCTAssertTrue(ex.held.isEmpty)
        XCTAssertTrue(ex.releaseAll().isEmpty)
    }

    func testGuideRefusesActingCommandsAndPostsNothing() {
        let poster = RecordingPoster()
        let ex = Executor(mode: .guide, poster: poster)
        for cmd: ExecutorCommand in [.click(x: 1, y: 1, button: .left, count: 1), .type(text: "x"), .press(keys: ["a"]),
                                     .open(target: "Safari"), .hold(key: "shift")] {
            let out = ex.execute(cmd, mapping: mapping())
            XCTAssertFalse(out.ok)
            XCTAssertEqual(out.error, Executor.guideRefusal)
            XCTAssertTrue(out.planned.isEmpty)
        }
        XCTAssertTrue(poster.log.isEmpty)
        XCTAssertEqual(ex.inputBackend, "none")
        XCTAssertTrue(ex.poster is RecordingPoster)
        // guide-safe commands are acknowledged as noop
        XCTAssertEqual(ex.execute(.say(text: "hi"), mapping: nil).via, "noop")
        XCTAssertTrue(ex.execute(.wait(ms: 0), mapping: nil).ok)
        // the plan lane refuses an acting plan too
        let out = ex.execute(plan: ["mouse.move 10 10", "mouse.down left", "mouse.up left"], mapping: mapping())
        XCTAssertEqual(out.error, Executor.guideRefusal)
        XCTAssertEqual(ex.execute(plan: ["say \"hi\"", "done"], mapping: nil).via, "noop")
        XCTAssertTrue(poster.log.isEmpty)
    }

    func testPointerCommandWithoutFrameMappingFails() {
        let (ex, _) = executor(.dryRun)
        let out = ex.execute(.click(x: 1, y: 1, button: .left, count: 1), mapping: nil)
        XCTAssertFalse(out.ok)
        XCTAssertEqual(out.error, "no_frame_mapping")
    }

    func testNonInputCommandsAreAcknowledgedAsNoop() {
        let (ex, _) = executor(.dryRun)
        XCTAssertEqual(ex.execute(.say(text: "hi"), mapping: nil).via, "noop")
        XCTAssertTrue(ex.execute(.note(text: "x"), mapping: nil).ok)
        XCTAssertTrue(ex.execute(.done(text: "x"), mapping: nil).ok)
    }

    func testElementCommandsNeverRunThroughThePixelPath() {
        let (ex, _) = executor(.dryRun)
        let out = ex.execute(.pressElement(n: 1), mapping: nil)
        XCTAssertFalse(out.ok)
        XCTAssertEqual(out.error?.hasPrefix("bad_command"), true)
    }

    // MARK: - Executor: refusals and drive safety

    func testSessionChordsAreNeverPosted() {
        let combos: [[String]] = [["control", "cmd", "q"], ["cmd", "option", "escape"], ["cmd", "shift", "q"],
                                  ["cmd", "option", "shift", "q"], ["rightcmd", "ctrl", "q"], ["command", "control", "Q"],
                                  ["cmd", "opt", "esc"], ["fn", "ctrl", "cmd", "q"], ["cmd", "option", "shift", "escape"]]
        for (mode, appOnly) in [(InputMode.drive, true), (.drive, false), (.background, true)] {
            for keys in combos {
                let (ex, poster) = executor(mode, target: "FixtureApp")
                ex.restrictClicksToTarget = appOnly
                let out = ex.execute(.press(keys: keys), mapping: nil)
                XCTAssertFalse(out.ok, "\(mode) \(keys)")
                XCTAssertEqual(out.error, Executor.sessionChordRefused)
                XCTAssertTrue(poster.log.isEmpty)
            }
        }
    }

    func testSystemShortcutsStayOutOfTheSharedApp() {
        let combos: [[String]] = [["cmd", "space"], ["cmd", "option", "space"], ["cmd", "tab"], ["cmd", "shift", "tab"],
                                  ["cmd", "shift", "3"], ["cmd", "shift", "4"], ["cmd", "shift", "5"],
                                  ["cmd", "ctrl", "shift", "3"], ["cmd", "option", "d"], ["cmd", "f5"],
                                  ["option", "cmd", "f5"], ["ctrl", "f2"], ["ctrl", "f3"], ["ctrl", "f8"],
                                  ["fn", "ctrl", "f2"], ["rightcmd", "space"]]
        for keys in combos {
            for mode in [InputMode.drive, .background] {
                let (ex, poster) = executor(mode, target: "FixtureApp")
                let out = ex.execute(.press(keys: keys), mapping: nil)
                XCTAssertFalse(out.ok, "\(mode) \(keys)")
                XCTAssertEqual(out.error, Executor.appOnlyChordRefused)
                XCTAssertTrue(poster.log.isEmpty)
            }
            // Whole-screen drive still sends them.
            let (whole, poster) = executor(.drive, target: "FixtureApp")
            whole.restrictClicksToTarget = false
            XCTAssertTrue(whole.execute(.press(keys: keys), mapping: nil).ok)
            XCTAssertTrue(poster.log.contains { $0.0.kind == .keyDown })
        }
    }

    func testSessionChordBuiltFromHeldKeysIsStoppedBeforeItsLastKey() {
        let poster = RecordingPoster()
        let ex = Executor(mode: .drive, poster: poster)
        ex.frontmostPID = { 42 }
        ex.frontmostWait = 0
        ex.boundTarget = { ProcessIdentity(pid: 42, startSec: 1, startUsec: 0) }
        ex.targetAlive = { _ in true }
        ex.restrictClicksToTarget = true
        ex.targetApp = "FixtureApp"
        XCTAssertTrue(ex.execute(.hold(key: "control"), mapping: nil).ok)
        XCTAssertTrue(ex.execute(.hold(key: "cmd"), mapping: nil).ok)
        let out = ex.execute(.press(keys: ["q"]), mapping: nil)
        XCTAssertFalse(out.ok)
        XCTAssertEqual(out.error, Executor.sessionChordRefused)
        XCTAssertFalse(poster.log.contains { $0.0.kind == .keyDown && $0.0.key == "q" })
        let held = ex.execute(.hold(key: "q"), mapping: nil)
        XCTAssertFalse(held.ok)
        XCTAssertEqual(held.error, Executor.sessionChordRefused)
        XCTAssertFalse(poster.log.contains { $0.0.kind == .keyDown && $0.0.key == "q" })
    }

    func testTextIsNotTypedWhileCmdOrControlIsHeld() {
        for mods in [["control", "cmd"], ["cmd"], ["rightcontrol"]] {
            let (ex, poster) = executor(.drive, target: "FixtureApp")
            for m in mods { XCTAssertTrue(ex.execute(.hold(key: m), mapping: nil).ok) }
            let out = ex.execute(.type(text: "q"), mapping: nil)
            XCTAssertFalse(out.ok)
            XCTAssertEqual(out.error, Executor.modifiedTypeRefused)
            XCTAssertFalse(poster.log.contains { $0.0.kind == .unicode })
        }
        // Shift is only capitals: typing goes on.
        let (ex, poster) = executor(.drive, target: "FixtureApp")
        XCTAssertTrue(ex.execute(.hold(key: "shift"), mapping: nil).ok)
        XCTAssertTrue(ex.execute(.type(text: "q"), mapping: nil).ok)
        XCTAssertTrue(poster.log.contains { $0.0.kind == .unicode })
    }

    func testPrivateDrivePostsKeysToTheSharedAppsProcessOnly() {
        let (ex, poster) = executor(.drive, target: "FixtureApp")
        let out = ex.execute(.type(text: "hello"), mapping: nil)
        XCTAssertTrue(out.ok)
        XCTAssertEqual(out.via, "pid-events")
        XCTAssertTrue(poster.log.contains { $0.0.kind == .unicode && $0.0.text == "hello" })
        XCTAssertTrue(poster.log.allSatisfy { $0.1 == .process(42) })
        poster.clear()
        for keys in [["cmd", "v"], ["cmd", "shift", "t"], ["control", "a"]] {
            XCTAssertTrue(ex.execute(.press(keys: keys), mapping: nil).ok)
        }
        XCTAssertFalse(poster.log.isEmpty)
        XCTAssertTrue(poster.log.allSatisfy { $0.1 == .process(42) })
    }

    func testPrivateDriveTypesNothingWhenTheSharedAppIsNotInFront() {
        let poster = RecordingPoster()
        let ex = Executor(mode: .drive, targetApp: "FixtureApp", poster: poster)
        ex.frontmostPID = { 999 }
        ex.frontmostWait = 0
        ex.boundTarget = { ProcessIdentity(pid: 42, startSec: 1, startUsec: 0) }
        ex.targetAlive = { _ in true }
        for cmd: ExecutorCommand in [.type(text: "my secret"), .press(keys: ["cmd", "v"]), .press(keys: ["return"])] {
            let out = ex.execute(cmd, mapping: nil)
            XCTAssertFalse(out.ok)
            XCTAssertEqual(out.error, Executor.keysOffTarget)
            XCTAssertEqual(out.via, "none")
        }
        XCTAssertTrue(poster.log.isEmpty)
        XCTAssertEqual(ex.postedCount, 0)
    }

    func testPrivateDriveStopsTypingWhenFocusMovesBetweenChunks() {
        var checks = 0
        let poster = RecordingPoster()
        let ex = Executor(mode: .drive, targetApp: "FixtureApp", poster: poster)
        ex.frontmostPID = { checks += 1; return checks <= 2 ? 42 : 999 }
        ex.frontmostWait = 0
        ex.boundTarget = { ProcessIdentity(pid: 42, startSec: 1, startUsec: 0) }
        ex.targetAlive = { _ in true }
        ex.restrictClicksToTarget = true
        let long = String(repeating: "abcdefghij", count: 40)  // several unicode chunks
        let out = ex.execute(.type(text: long), mapping: nil)
        XCTAssertFalse(out.ok)
        XCTAssertEqual(out.error, Executor.targetChanged)
        XCTAssertEqual(out.via, "pid-events")
        let typed = poster.log.filter { $0.0.kind == .unicode }.compactMap { $0.0.text }.joined()
        XCTAssertFalse(typed.isEmpty)
        XCTAssertLessThan(typed.count, long.count)
        XCTAssertTrue(long.hasPrefix(typed))
    }

    func testFailedChordReleasesPostedModifier() {
        final class FailingPoster: EventPoster {
            var sent = [OSEvent]()
            func post(_ e: OSEvent, to target: PostTarget) throws {
                if e.key == "a" { throw PostError.noPostAccess }
                sent.append(e)
            }
        }
        let poster = FailingPoster()
        let ex = Executor(mode: .drive, poster: poster)
        XCTAssertFalse(ex.execute(.press(keys: ["cmd", "a"]), mapping: nil).ok)
        XCTAssertEqual(poster.sent.map(\.kind), [.keyDown, .keyUp])
        XCTAssertTrue(ex.held.isEmpty)
    }

    func testATypedChunkWithShortcutFlagsIsNeverPosted() throws {
        for mode in [InputMode.drive, .background] {
            let (ex, poster) = executor(mode, target: "FixtureApp")
            for mods in [["control", "cmd"], ["cmd"], ["control"]] {
                XCTAssertThrowsError(try ex.postAll([OSEvent(.unicode, flags: Keys.flags(for: mods), text: "q")], to: .process(42))) { error in
                    XCTAssertTrue(error is Executor.RefusedKeys)
                }
            }
            XCTAssertTrue(poster.log.isEmpty)
            try ex.postAll([OSEvent(.unicode, flags: Keys.flags(for: ["shift"]), text: "Q")], to: .process(42))
            XCTAssertEqual(poster.log.count, 1)
        }
    }

    func testAStopLetsGoWhereTheButtonWentDown() {
        let (ex, rec) = executor(.drive)
        let m = mapping(shotW: 100, shotH: 100, widthPt: 100, heightPt: 100)
        XCTAssertTrue(ex.execute(.move(x: 10, y: 72), mapping: m).ok)
        let down = rec.log.last!.0
        XCTAssertTrue(ex.execute(.holdMouse(button: .left), mapping: m).ok)
        XCTAssertTrue(ex.execute(.move(x: 70, y: 74), mapping: m).ok)
        XCTAssertNotEqual(rec.log.last!.0.x, down.x)  // dragged away from it
        XCTAssertEqual(ex.releaseAll(), ["mouse_left"])
        let tail = rec.log.suffix(2).map(\.0)
        XCTAssertEqual(tail.map(\.kind), [.mouseDrag, .mouseUp])
        XCTAssertTrue(tail.allSatisfy { $0.x == down.x && $0.y == down.y })
        XCTAssertTrue(ex.held.isEmpty)
        XCTAssertNil(ex.pressedAt)
    }

    func testAReleaseLineStillLetsGoWhereThePointerIs() {
        let (ex, rec) = executor(.drive)
        let m = mapping(shotW: 100, shotH: 100, widthPt: 100, heightPt: 100)
        _ = ex.execute(.move(x: 10, y: 72), mapping: m)
        _ = ex.execute(.holdMouse(button: .left), mapping: m)
        _ = ex.execute(.move(x: 70, y: 74), mapping: m)
        XCTAssertTrue(ex.execute(.release(key: "all"), mapping: m).ok)
        let last = rec.log.last?.0
        XCTAssertEqual(last?.kind, .mouseUp)
        XCTAssertNil(last?.x)
        XCTAssertTrue(ex.held.isEmpty)
        XCTAssertNil(ex.pressedAt)
        XCTAssertTrue(ex.releaseAll().isEmpty)
    }

    // MARK: - Window stack (drive-mode click check)

    func row(_ pid: Int32, _ layer: Int, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat,
             alpha: Double = 1, number: Int = 0, name: String? = nil) -> [String: Any] {
        var r: [String: Any] = [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowLayer as String: NSNumber(value: layer),
                                kCGWindowAlpha as String: NSNumber(value: alpha), kCGWindowNumber as String: NSNumber(value: number),
                                kCGWindowBounds as String: ["X": x, "Y": y, "Width": w, "Height": h] as [String: CGFloat]]
        if let name { r[kCGWindowOwnerName as String] = name }
        return r
    }

    func testClickStackCountsWindowsOnEveryLayer() {
        let target: Int32 = 500, other: Int32 = 600, own: Int32 = 700
        func refused(_ info: [[String: Any]], _ x: Double, _ y: Double,
                     clickThrough: Set<Int> = [], takingClicks: [CGRect] = []) -> Bool {
            let stack = Executor.clickStack(info, target: target, own: own, ownClickThrough: clickThrough, ownTakingClicks: takingClicks)
            return CaptureSource.offWindow([OSEvent(.mouseDown, x: x, y: y)], stack: stack, pointer: (0, 0)) != nil
        }
        let base = row(target, 0, 100, 100, 400, 300)
        let panel = [row(other, 3, 150, 150, 100, 80), base]
        XCTAssertTrue(refused(panel, 200, 200))
        XCTAssertFalse(refused(panel, 400, 300))
        XCTAssertTrue(refused([row(other, 23, 300, 100, 200, 60), base], 350, 120))
        XCTAssertTrue(refused([row(other, 20, 0, 350, 800, 80), base], 200, 380))
        XCTAssertTrue(refused([row(other, 101, 120, 120, 150, 200), base], 130, 130))
        XCTAssertFalse(refused([row(other, 3, 150, 150, 100, 80, alpha: 0), base], 200, 200))
        // The target's own menu above its window passes.
        let menu = [row(target, 101, 450, 150, 150, 200), base]
        XCTAssertFalse(refused(menu, 470, 200))
        // Our own windows: skipped only when they ignore mouse events.
        let overlay = [row(own, 1000, 0, 0, 800, 600, number: 42), base]
        XCTAssertFalse(refused(overlay, 200, 200, clickThrough: [42]))
        XCTAssertTrue(refused(overlay, 200, 200))
        XCTAssertTrue(refused(overlay, 200, 200, clickThrough: [42], takingClicks: [CGRect(x: 180, y: 180, width: 60, height: 40)]))
        // A window number in the click-through set but owned by another app still blocks.
        XCTAssertTrue(refused([row(other, 3, 150, 150, 100, 80, number: 42), base], 200, 200, clickThrough: [42]))
        // Nothing under the point (desktop).
        XCTAssertTrue(refused([base], 50, 50))
    }

    func testDriveRefusesClicksUnderAnotherAppsWindowAndNamesTheBlockerLocally() {
        let (ex, poster) = executor(.drive, target: "FixtureApp")
        ex.windowStack = { [StackedWindow(x: 120, y: 120, w: 60, h: 40, isTarget: false, owner: "Slack"),
                            StackedWindow(x: 100, y: 100, w: 200, h: 100, isTarget: true)] }
        let m = mapping()
        let covered = ex.execute(.click(x: 150, y: 150, button: .left, count: 1), mapping: m)
        XCTAssertFalse(covered.ok)
        XCTAssertEqual(covered.error, "off_target_window: blocked by another app's window")
        XCTAssertEqual(covered.localNote, "Blocked by Slack")
        XCTAssertFalse("\(covered.observedJSON)".contains("Slack"))
        XCTAssertTrue(poster.log.isEmpty)
        XCTAssertTrue(ex.execute(.click(x: 250, y: 150, button: .left, count: 1), mapping: m).ok)
        // Without a target app (whole display) there is nothing to check.
        let free = Executor(mode: .drive, poster: RecordingPoster())
        free.windowStack = { [] }
        XCTAssertTrue(free.execute(.click(x: 350, y: 150, button: .left, count: 1), mapping: m).ok)
    }

    // MARK: - Background mode: AX type insertion and Cmd+A replacement

    final class Field {
        var value: String
        var range: NSRange
        var focused = true
        var writes: [String] = []
        var reads = 0

        init(value: String = "海棠", range: NSRange? = nil) {
            self.value = value
            self.range = range ?? NSRange(location: value.utf16.count, length: 0)
        }

        func field() -> Executor.AXTextField {
            var field = Executor.AXTextField(readValue: { self.reads += 1; return self.value }, isSettable: { _ in true },
                set: { attribute, text in
                    self.writes.append(attribute)
                    self.value = attribute == kAXValueAttribute ? text :
                        (self.value as NSString).replacingCharacters(in: self.range, with: text)
                    self.range = NSRange(location: self.value.utf16.count, length: 0)
                    return true
                })
            field.readRange = { self.range }
            field.setRange = { self.range = $0; return true }
            return field
        }
    }

    func testAXTypeWaitsForAsyncChromiumSelectedTextInsteadOfDuplicating() {
        let ex = Executor(mode: .background, poster: RecordingPoster())
        ex.axTypeSettleTimeout = 0.05
        var sleeps = 0
        ex.axTypeSleep = { _ in sleeps += 1 }
        var readsAfterSet = 0
        var setCalls: [(String, String)] = []
        let phrase = "Push-to-talk is working now."
        let field = Executor.AXTextField(
            readValue: {
                if setCalls.isEmpty { return "\n" }
                readsAfterSet += 1
                return readsAfterSet >= 3 ? "\(phrase)\n" : "\n"
            },
            isSettable: { $0 == kAXSelectedTextAttribute || $0 == kAXValueAttribute },
            set: { attr, value in
                setCalls.append((attr, value))
                return true
            })
        let out = ex.axType(phrase, field: field, planned: [])
        XCTAssertEqual(out?.ok, true)
        XCTAssertEqual(out?.via, "ax-insert")
        XCTAssertEqual(setCalls.count, 1)
        XCTAssertEqual(setCalls.first?.0, kAXSelectedTextAttribute)
        XCTAssertEqual(sleeps, 2)
    }

    func testAXTypeAcceptsNormalizedContentEditableValue() {
        let ex = Executor(mode: .background, poster: RecordingPoster())
        ex.axTypeSettleTimeout = 0.05
        ex.axTypeSleep = { _ in }
        var readsAfterSet = 0
        var setCalls: [(String, String)] = []
        let phrase = "Hello from dictation."
        let field = Executor.AXTextField(
            readValue: {
                if setCalls.isEmpty { return "\n" }
                readsAfterSet += 1
                return readsAfterSet >= 2 ? "\(phrase)\n" : "\n"
            },
            isSettable: { $0 == kAXValueAttribute },
            set: { attr, value in setCalls.append((attr, value)); return true })
        let out = ex.axType(phrase, field: field, planned: [])
        XCTAssertEqual(out?.ok, true)
        XCTAssertEqual(out?.via, "ax-value")
        XCTAssertEqual(setCalls.count, 1)
        XCTAssertEqual(setCalls.first?.0, kAXValueAttribute)
        XCTAssertEqual(setCalls.first?.1, phrase)

        // Preserve real multi-line prefixes (non-empty draft ending in newline).
        var multiWritten: String?
        let multiField = Executor.AXTextField(
            readValue: { multiWritten ?? "line 1\n" },
            isSettable: { $0 == kAXValueAttribute },
            set: { _, value in multiWritten = value; return true })
        let multiOut = ex.axType("line 2", field: multiField, planned: [])
        XCTAssertEqual(multiOut?.ok, true)
        XCTAssertEqual(multiOut?.via, "ax-value")
        XCTAssertEqual(multiWritten, "line 1\nline 2")
    }

    func testAXTypeHandlesNBSPAndSecureFieldsWithoutReadingThem() {
        let ex = Executor(mode: .background, poster: RecordingPoster())
        ex.axTypeSettleTimeout = 0.03
        ex.axTypeSleep = { _ in }
        var wrote = false
        let nbspField = Executor.AXTextField(
            readValue: { wrote ? "hello\u{00A0}world\n" : "\n" },
            isSettable: { $0 == kAXSelectedTextAttribute },
            set: { _, _ in wrote = true; return true })
        let nbspOut = ex.axType("hello world", field: nbspField, planned: [])
        XCTAssertEqual(nbspOut?.ok, true)
        XCTAssertEqual(nbspOut?.via, "ax-insert")

        // Secure field never returns plaintext in AXValue; must not fall back and double-type.
        let input = Field()
        var secure = input.field()
        secure.isSecure = true
        let secureOut = ex.axType("secret", field: secure, planned: [])
        XCTAssertEqual(secureOut?.ok, true)
        XCTAssertEqual(secureOut?.via, "ax-insert")
        XCTAssertNil(secureOut?.observed["value"])
        XCTAssertEqual(input.reads, 0)
    }

    func testAXTypeRequiresCountIncreaseWhenAppendingDuplicateTextViaAXValue() {
        let ex = Executor(mode: .background, poster: RecordingPoster())
        ex.axTypeSettleTimeout = 0.02
        ex.axTypeSleep = { _ in }
        var changed = false
        let field = Executor.AXTextField(
            readValue: { changed ? "hello!" : "hello" },
            isSettable: { $0 == kAXValueAttribute },
            set: { _, _ in changed = true; return true })
        XCTAssertNil(ex.axType("hello", field: field, planned: []))
        var appended = false
        let okField = Executor.AXTextField(
            readValue: { appended ? "hellohello" : "hello" },
            isSettable: { $0 == kAXValueAttribute },
            set: { _, _ in appended = true; return true })
        let out = ex.axType("hello", field: okField, planned: [])
        XCTAssertEqual(out?.ok, true)
        XCTAssertEqual(out?.via, "ax-value")
    }

    func testOnlyAnExactSelectAllWithoutHeldInputMatches() {
        var held = HeldState()
        XCTAssertTrue(Executor.isSelectAll(["cmd", "a"], held: held))
        XCTAssertTrue(Executor.isSelectAll(["rightcmd", "a"], held: held))
        for keys in [["cmd", "c"], ["cmd", "shift", "a"], ["a"], ["control", "a"]] {
            XCTAssertFalse(Executor.isSelectAll(keys, held: held))
        }
        held.keys = ["shift"]
        XCTAssertFalse(Executor.isSelectAll(["cmd", "a"], held: held))
    }

    func testReplacingIdenticalTextNeverAppends() {
        let (ex, _) = stubBackground()
        let input = Field(value: "松竹🍎")
        for text in ["海棠", "海棠"] {
            let out = ex.selectAll(field: input.field(), pid: 42, planned: []) { _ in input.focused }
            XCTAssertTrue(out.ok)
            XCTAssertEqual(out.via, "ax-select-all")
            XCTAssertEqual(input.range, NSRange(location: 0, length: input.value.utf16.count))
            XCTAssertTrue(ex.execute(.type(text: text), mapping: nil).ok)
            XCTAssertEqual(input.value, text)
            XCTAssertNil(ex.selectedAll)
        }
        XCTAssertEqual(input.writes, [kAXSelectedTextAttribute, kAXSelectedTextAttribute])
        XCTAssertEqual(ex.postedCount, 0)
    }

    func testChangedProcessFocusValueOrRangeRefusesTheWrite() {
        for change in ["pid", "focus", "value", "range"] {
            let (ex, _) = stubBackground()
            let input = Field(value: "松竹🍎")
            _ = ex.selectAll(field: input.field(), pid: change == "pid" ? 41 : 42, planned: []) { _ in input.focused }
            if change == "focus" { input.focused = false }
            if change == "value" { input.value = "海风" }  // same length
            if change == "range" { input.range = NSRange(location: 2, length: 0) }
            XCTAssertEqual(ex.execute(.type(text: "新月"), mapping: nil).error, "stale_target", change)
            XCTAssertNil(ex.selectedAll)
            XCTAssertTrue(input.writes.isEmpty)
            XCTAssertEqual(ex.postedCount, 0)
        }
    }

    func testStopAndInterveningCommandsDiscardTheSelection() {
        let (ex, _) = stubBackground()
        let input = Field()
        _ = ex.selectAll(field: input.field(), pid: 42, planned: []) { _ in true }
        ex.releaseAll()
        XCTAssertNil(ex.selectedAll)
        _ = ex.selectAll(field: input.field(), pid: 42, planned: []) { _ in true }
        _ = ex.execute(.say(text: "next"), mapping: nil)
        XCTAssertNil(ex.selectedAll)
    }

    func testIgnoredSelectionOrWriteIsNeverRetriedAsAnAppend() {
        let (ex, _) = stubBackground()
        let input = Field()
        var field = input.field()
        field.setRange = { _ in true }  // pretends to select, readRange stays old
        XCTAssertEqual(ex.selectAll(field: field, pid: 42, planned: []) { _ in true }.error, "selection_unverified")
        XCTAssertNil(ex.selectedAll)
        field = input.field()
        field.set = { attr, _ in input.writes.append(attr); return true }  // write does not change the value
        _ = ex.selectAll(field: field, pid: 42, planned: []) { _ in true }
        XCTAssertEqual(ex.execute(.type(text: "新月"), mapping: nil).error, "replacement_unverified")
        XCTAssertEqual(input.writes.count, 1)
        XCTAssertEqual(ex.postedCount, 0)
    }

    // MARK: - Element commands (pure seams)

    func testDriveTypeIntoElementNeverSendsKeysToAnotherApp() {
        let poster = RecordingPoster()
        let e = Executor(mode: .drive, targetApp: "FixtureApp", poster: poster)
        e.frontmostPID = { 999 }
        e.frontmostWait = 0.05
        e.boundTarget = { ProcessIdentity(pid: 42, startSec: 1, startUsec: 0) }
        e.targetAlive = { _ in true }
        var clicks = 0
        let out = e.typeIntoElement("Jev", pid: 42, mapping: nil, focus: { true }, axInsert: { nil },
                                    clickCenter: { clicks += 1; return ExecOutcome(ok: true, via: "stub-click") })
        XCTAssertFalse(out.ok)
        XCTAssertEqual(out.error, "off_target_element")
        XCTAssertEqual(clicks, 1)  // it tried to bring the target forward first
        XCTAssertTrue(poster.log.isEmpty)
        XCTAssertEqual(e.postedCount, 0)
        // A refused click (e.g. another window covers the field) also posts no keys.
        let blocked = e.typeIntoElement("Jev", pid: 42, mapping: nil, focus: { false }, axInsert: { nil },
                                        clickCenter: { ExecOutcome(ok: false, error: "off_target_window: blocked", via: "none") })
        XCTAssertEqual(blocked.error, "off_target_window: blocked")
        XCTAssertTrue(poster.log.isEmpty)
        // Once the target is frontmost the key fallback runs (recorded here, not posted).
        e.frontmostPID = { 42 }
        let typed = e.typeIntoElement("Jev", pid: 42, mapping: nil, focus: { true }, axInsert: { nil },
                                      clickCenter: { XCTFail("no click needed"); return ExecOutcome(ok: true, via: "x") })
        XCTAssertTrue(typed.ok)
        XCTAssertTrue(poster.log.contains { $0.0.kind == .unicode && $0.0.text == "Jev" })
    }

    func testFastPathLineNeverFallsBackToAClickAtTheCentre() {
        for mode in [InputMode.background, .drive] {
            let poster = RecordingPoster()
            let e = Executor(mode: mode, targetApp: "FixtureApp", poster: poster)
            e.frontmostPID = { 42 }
            let out = e.typeIntoElement("Jev", pid: 42, mapping: nil, focus: { false }, axOnly: true, axInsert: { nil },
                                        clickCenter: { XCTFail("no click on a fast line"); return ExecOutcome(ok: true, via: "x") })
            XCTAssertFalse(out.ok)
            XCTAssertEqual(out.error, "ax_focus_failed")
            XCTAssertTrue(poster.log.isEmpty)
            XCTAssertEqual(e.postedCount, 0)
        }
    }

    func testBackgroundTypeIntoElementKeepsItsKeyFallback() {
        let poster = RecordingPoster()
        let e = Executor(mode: .background, targetApp: "FixtureApp", poster: poster)
        e.frontmostPID = { 999 }
        let out = e.typeIntoElement("Jev", pid: 42, mapping: nil, focus: { true }, axInsert: { nil },
                                    clickCenter: { XCTFail("no click in background"); return ExecOutcome(ok: true, via: "x") })
        XCTAssertNotEqual(out.error, "off_target_element")
        XCTAssertTrue(poster.log.allSatisfy { $0.1 != .system })
    }

    func testElementCommandsAreRefusedOutsideTheTargetApp() {
        let node = AXNode.application(pid: 1)  // launchd: never acted on, only its pid is read
        let snap = ElementSnapshot(role: "AXButton", name: "Send", frame: [0, 0, 10, 10], enabled: true, pid: 1)
        for mode in InputMode.allCases {
            let out = Executor(mode: mode).executeElement(.pressElement(n: 1), node: node, expected: snap, mapping: nil)
            XCTAssertFalse(out.ok)
            XCTAssertEqual(out.error, mode == .guide ? Executor.guideRefusal : "no_target_app")
            XCTAssertTrue(out.planned.isEmpty)
        }
        let finder = Executor(mode: .background, targetApp: "com.apple.finder")
        if Apps.find("com.apple.finder") != nil {
            let out = finder.executeElement(.pressElement(n: 1), node: node, expected: snap, mapping: nil)
            XCTAssertFalse(out.ok)
            XCTAssertEqual(out.error, "off_target_element")
            XCTAssertEqual(finder.postedCount, 0)
        }
    }

    // MARK: - Element table (pure values)

    func testElementCheckDetectsStaleness() {
        let then = ElementSnapshot(role: "AXButton", name: "Send", frame: [10, 20, 40, 30], enabled: true, pid: 7)
        XCTAssertNil(ElementCheck.changed(then, then))
        XCTAssertEqual(ElementCheck.changed(then, nil), "element gone")
        XCTAssertEqual(ElementCheck.changed(then, ElementSnapshot(role: "AXButton", name: "Send", frame: [10.5, 20, 40, 30], enabled: true, pid: 7)), nil)
        XCTAssertEqual(ElementCheck.changed(then, ElementSnapshot(role: "AXButton", name: "Send", frame: [10, 20, 40, 30], enabled: true, pid: 8)), "element in another process")
        XCTAssertEqual(ElementCheck.changed(then, ElementSnapshot(role: "AXLink", name: "Send", frame: [10, 20, 40, 30], enabled: true, pid: 7)), "role changed")
        XCTAssertEqual(ElementCheck.changed(then, ElementSnapshot(role: "AXButton", name: "Cancel", frame: [10, 20, 40, 30], enabled: true, pid: 7)), "label changed")
        XCTAssertEqual(ElementCheck.changed(then, ElementSnapshot(role: "AXButton", name: "Send", frame: [10, 20, 60, 30], enabled: true, pid: 7)), "frame changed")
        XCTAssertEqual(ElementCheck.changed(then, ElementSnapshot(role: "AXButton", name: "Send", frame: [], enabled: true, pid: 7)), "frame unknown")
    }

    func testElementOrderingNumbersDialogsFirstThenEnabledActionableInReadingOrder() {
        func entry(_ role: String, _ x: Int, _ y: Int, enabled: Bool = true, actionable: Bool = true, layer: String? = nil)
            -> ElementEntry<Int>
        {
            let info = AXElementInfo(role: role, title: nil, x: x, y: y, w: 10, h: 10, layer: layer)
            let snap = ElementSnapshot(role: role, name: "", frame: [Double(x), Double(y), 10, 10], enabled: enabled, pid: 1)
            return ElementEntry(info: info, actionable: actionable, snapshot: snap, ref: 0)
        }
        let items = [
            entry("AXStaticText", 10, 10, actionable: false),
            entry("AXButton", 10, 70, enabled: false),
            entry("AXButton", 10, 40),
            entry("AXButton", 10, 20, layer: "menu"),
            entry("AXButton", 10, 30),
        ]
        let (numbered, cut) = ElementOrdering.numbered(items, limit: 3)
        XCTAssertEqual(numbered.map(\.info.n), [1, 2, 3])
        XCTAssertTrue(cut)
        XCTAssertEqual(numbered.map(\.info.role), ["AXButton", "AXButton", "AXButton"])
        XCTAssertEqual(numbered.map(\.info.y), [20, 30, 40])
        XCTAssertEqual(numbered.map(\.info.layer), ["menu", nil, nil])
        let (all, cutAll) = ElementOrdering.numbered(items, limit: 10)
        XCTAssertFalse(cutAll)
        XCTAssertEqual(all.first?.info.y, 20)
        XCTAssertEqual(all[1].info.y, 30)
        XCTAssertEqual(all[2].info.y, 40)
        XCTAssertEqual(all[3].info.enabled, false)  // disabled flagged
        XCTAssertEqual(all[4].info.role, "AXStaticText")
    }

    func testElementReaderRowMatchesThePythonTableFormat() {
        let info = AXElementInfo(role: "AXButton", title: "Send", x: 700, y: 130, w: 68, h: 28, n: 1)
        XCTAssertEqual(ElementReader.row(info), "#1 AXButton 'Send' @734,144")
        let untitled = AXElementInfo(role: "AXTextField", label: "Search", x: 0, y: 0, w: 40, h: 20, n: 2)
        XCTAssertEqual(ElementReader.row(untitled), "#2 AXTextField 'Search' @20,10")
        let bare = AXElementInfo(role: "AXButton", x: 0, y: 0, w: 10, h: 10, n: 3)
        XCTAssertEqual(ElementReader.row(bare), "#3 AXButton @5,5")
        let unnamedEntry = ElementEntry(info: AXElementInfo(role: "AXButton", x: 0, y: 0, w: 10, h: 10),
                                        actionable: true,
                                        snapshot: ElementSnapshot(role: "AXButton", name: "", frame: [0, 0, 10, 10], enabled: true, pid: 1),
                                        ref: 0)
        let entry = ElementEntry(info: info, actionable: true, snapshot: ElementSnapshot(role: "AXButton", name: "Send", frame: [700, 130, 68, 28], enabled: true, pid: 1), ref: 0)
        XCTAssertEqual(ElementReader.tableText([entry, unnamedEntry]), "#1 AXButton 'Send' @734,144")
    }

    func testElementTableStoreKeepsRecentTables() {
        var store = ElementTableStore<Int>(capacity: 2)
        let info = AXElementInfo(role: "AXButton", title: "A", x: 0, y: 0, w: 10, h: 10, n: 1)
        let snap = ElementSnapshot(role: "AXButton", name: "A", frame: [0, 0, 10, 10], enabled: true, pid: 1)
        let entry = ElementEntry(info: info, actionable: true, snapshot: snap, ref: 5)
        let first = store.add([entry])
        let second = store.add([entry])
        let third = store.add([entry])
        XCTAssertEqual([first, second, third], ["e1", "e2", "e3"])
        XCTAssertEqual(store.latest, "e3")
        XCTAssertNil(store.lookup(table: first, n: 1))  // evicted
        XCTAssertEqual(store.lookup(table: third, n: 1)?.ref, 5)
    }

    // MARK: - Protocol plan execution through the executor

    func testPlanDryRunClickDragScrollKeyAndType() {
        let m = mapping()
        let (ex, poster) = executor(.dryRun)
        let click = ex.execute(plan: ["mouse.move 40 60", "mouse.down left", "mouse.up left"], mapping: m)
        XCTAssertTrue(click.ok)
        XCTAssertEqual(click.via, "dry-run")
        XCTAssertEqual(click.planned.map(\.kind), [.mouseMove, .mouseDown, .mouseUp])
        XCTAssertEqual(click.planned.first?.x, 40.5)
        XCTAssertEqual(click.planned.first?.y, 60.5)
        XCTAssertEqual(ex.postedCount, 0)

        let drag = ex.execute(plan: ["mouse.move 10 10", "mouse.down left", "mouse.move 50 50", "mouse.up left"], mapping: m)
        XCTAssertTrue(drag.ok)
        XCTAssertEqual(drag.planned.map(\.kind), [.mouseMove, .mouseDown, .mouseDrag, .mouseUp])
        XCTAssertEqual(drag.planned[2].x, 50.5)
        XCTAssertEqual(drag.planned[2].button, .left)

        let scroll = ex.execute(plan: ["mouse.move 10 20", "scroll 0 9"], mapping: m)
        XCTAssertTrue(scroll.ok)
        XCTAssertEqual(scroll.planned.map(\.kind), [.mouseMove, .scroll])
        XCTAssertEqual(scroll.planned[1].dx, 0)
        XCTAssertEqual(scroll.planned[1].dy, -9)  // positive dy scrolls down; CGEvent sign is opposite

        let chord = ex.execute(plan: ["key.down cmd", "key.down shift", "key.down t", "key.up t", "key.up shift", "key.up cmd"], mapping: nil)
        XCTAssertTrue(chord.ok)
        XCTAssertEqual(chord.planned.map(\.key), ["cmd", "shift", "t", "t", "shift", "cmd"])
        let all = Keys.modifierFlags["cmd"]! | Keys.modifierFlags["shift"]!
        XCTAssertEqual(chord.planned[2].flags, all)
        XCTAssertTrue(ex.held.isEmpty)  // every key went back up

        let typed = ex.execute(plan: ["type \"hello\""], mapping: nil)
        XCTAssertTrue(typed.ok)
        XCTAssertEqual(typed.planned.map(\.kind), [.unicode])
        XCTAssertEqual(typed.planned.first?.text, "hello")

        let waited = ex.execute(plan: ["wait 250"], mapping: nil)
        XCTAssertTrue(waited.ok)
        XCTAssertEqual(waited.via, "noop")
        XCTAssertEqual(waited.planned.map(\.kind), [.sleep])
        XCTAssertEqual(waited.planned.first?.ms, 250)

        let noop = ex.execute(plan: ["say \"hi\"", "done", "done \"all set\""], mapping: nil)
        XCTAssertTrue(noop.ok)
        XCTAssertEqual(noop.via, "noop")
        XCTAssertTrue(noop.planned.isEmpty)
        XCTAssertEqual(poster.log.count, 3 + 4 + 2 + 6 + 1 + 1)  // dry-run records the plan
        XCTAssertEqual(ex.postedCount, 0)
    }

    func testPlanOpenResolvesWithoutPostingInDryRunAndUsesWorkspaceLive() {
        let (dry, poster) = executor(.dryRun)
        dry.resolveOpen = { name in name == "FixtureApp" ? .app(path: "/tmp/FixtureApp.app") : nil }
        let out = dry.execute(plan: ["open \"FixtureApp\""], mapping: nil)
        XCTAssertTrue(out.ok)
        XCTAssertEqual(out.via, "dry-run")
        XCTAssertEqual(out.observed["open"], "app")
        XCTAssertTrue(poster.log.isEmpty)

        let missing = dry.execute(plan: ["open \"Nope\""], mapping: nil)
        XCTAssertFalse(missing.ok)
        XCTAssertEqual(missing.error, "open_not_found")

        let (bg, _) = stubBackground()
        bg.resolveOpen = { _ in .app(path: "/tmp/FixtureApp.app") }
        let live = bg.execute(plan: ["open \"FixtureApp\""], mapping: nil)
        XCTAssertTrue(live.ok)
        XCTAssertEqual(live.via, "workspace")
        XCTAssertEqual(live.observed["open"], "app")
    }

    func testPlanRefusesSessionChordsAndModifiedTyping() {
        let (ex, poster) = executor(.drive)
        let chord = ex.execute(plan: ["key.down control", "key.down cmd", "key.down q", "key.up q", "key.up cmd", "key.up control"], mapping: nil)
        XCTAssertFalse(chord.ok)
        XCTAssertEqual(chord.error, Executor.sessionChordRefused)
        XCTAssertFalse(poster.log.contains { $0.0.kind == .keyDown && $0.0.key == "q" })
        XCTAssertTrue(ex.held.isEmpty)  // the refused batch released what it had pressed

        let (typed, typedPoster) = executor(.drive)
        let out = typed.execute(plan: ["key.down cmd", "type \"q\"", "key.up cmd"], mapping: nil)
        XCTAssertFalse(out.ok)
        XCTAssertEqual(out.error, Executor.modifiedTypeRefused)
        XCTAssertFalse(typedPoster.log.contains { $0.0.kind == .unicode })
        XCTAssertTrue(typed.held.isEmpty)
    }

    func testPlanNeedsAMappingForPointerEvents() {
        let (ex, poster) = executor(.drive)
        let out = ex.execute(plan: ["mouse.move 10 10", "mouse.down left", "mouse.up left"], mapping: nil)
        XCTAssertFalse(out.ok)
        XCTAssertEqual(out.error, "no_frame_mapping")
        XCTAssertTrue(poster.log.isEmpty)
    }

    func testPlanDrivePostsHidEventsAndGroupsClicks() {
        let (ex, poster) = executor(.drive)
        let m = mapping()
        let out = ex.execute(plan: ["mouse.move 40 60", "mouse.down left", "mouse.up left"], mapping: m)
        XCTAssertTrue(out.ok)
        XCTAssertEqual(out.via, "hid-events")
        XCTAssertEqual(poster.log.map(\.0.kind), [.mouseMove, .mouseDown, .mouseUp])
        XCTAssertTrue(poster.log.allSatisfy { $0.1 == .system })
        XCTAssertEqual(out.planned.map(\.kind), [.mouseMove, .mouseDown, .mouseUp])
        poster.clear()
        // A double click in a plan posts two down/up pairs at the same point.
        let double = ex.execute(plan: ["mouse.move 40 60", "mouse.down left", "mouse.up left", "mouse.down left", "mouse.up left"], mapping: m)
        XCTAssertTrue(double.ok)
        XCTAssertEqual(poster.log.map(\.0.kind), [.mouseMove, .mouseDown, .mouseUp, .mouseDown, .mouseUp])
        XCTAssertEqual(poster.log.map(\.0.button), [.left, .left, .left, .left, .left])
    }

    func testPlanBackgroundPostsToTheTargetProcess() {
        let (ex, poster) = stubBackground(pid: 999_999)
        let m = mapping()
        let typed = ex.execute(plan: ["type \"hello\""], mapping: nil)
        XCTAssertTrue(typed.ok)
        XCTAssertEqual(typed.via, "pid-events")
        XCTAssertTrue(poster.log.allSatisfy { $0.1 == .process(999_999) })
        XCTAssertTrue(poster.log.contains { $0.0.kind == .unicode && $0.0.text == "hello" })
        poster.clear()
        let click = ex.execute(plan: ["mouse.move 40 60", "mouse.down left", "mouse.up left"], mapping: m)
        XCTAssertTrue(click.ok)
        XCTAssertEqual(click.via, "pid-events")
        XCTAssertEqual(poster.log.map(\.0.kind), [.mouseMove, .mouseDown, .mouseUp])
        XCTAssertTrue(poster.log.allSatisfy { $0.1 == .process(999_999) })
    }

    func testPlanReleaseAllLetsGoHeldInput() {
        let (ex, poster) = executor(.drive)
        let m = mapping()
        XCTAssertTrue(ex.execute(plan: ["mouse.move 10 10", "mouse.down left"], mapping: m).ok)
        XCTAssertEqual(ex.held.button, .left)
        poster.clear()
        let out = ex.execute(plan: ["release_all"], mapping: nil)
        XCTAssertTrue(out.ok)
        XCTAssertTrue(ex.held.isEmpty)
        XCTAssertEqual(poster.log.map(\.0.kind), [.mouseUp])
    }

    // MARK: - Input tap / arbiter (pure logic)

    func event(_ type: CGEventType, key: UInt16? = nil, tag: Int64 = 0) -> CGEvent {
        let ev: CGEvent
        if let key {
            ev = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: type == .keyDown)!
        } else {
            ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: 10, y: 10), mouseButton: .left)!
        }
        ev.setIntegerValueField(.eventSourceUserData, value: tag)
        return ev
    }

    func testTapReducesSyntheticEventsAndIgnoresOurTag() {
        let k = UserInputTap.observe(.keyDown, event(.keyDown, key: 53), time: 1)
        XCTAssertEqual(k?.kind, .keyDown)
        XCTAssertEqual(k?.keyCode, 53)
        let m = UserInputTap.observe(.leftMouseDown, event(.leftMouseDown), time: 2)
        XCTAssertEqual(m?.kind, .mouseDown)
        XCTAssertEqual(m?.isOurs, false)
        let ours = UserInputTap.observe(.leftMouseDown, event(.leftMouseDown, tag: EventTag.own), time: 3)
        XCTAssertEqual(ours?.isOurs, true)
        XCTAssertNil(UserInputTap.observe(.tapDisabledByTimeout, event(.leftMouseDown), time: 4))
    }

    func testTapInterruptsWhileBusyAndEscTwiceKills() {
        let tap = UserInputTap(clock: SessionClock())
        var busy = true
        tap.agentBusy = { busy }
        var seen: [InputArbiter.Decision] = []
        tap.onDecision = { d, _ in seen.append(d) }
        var escapes = 0
        tap.onEscape = { escapes += 1 }
        tap.handle(UserInputTap.observe(.leftMouseDown, event(.leftMouseDown, tag: EventTag.own), time: 1)!)
        tap.handle(UserInputTap.observe(.leftMouseDown, event(.leftMouseDown), time: 1.1)!)
        busy = false
        tap.handle(UserInputTap.observe(.keyDown, event(.keyDown, key: 53), time: 2.0)!)
        tap.handle(UserInputTap.observe(.keyDown, event(.keyDown, key: 53), time: 2.5)!)
        XCTAssertEqual(seen, [.interrupt, .killAll])
        XCTAssertEqual(escapes, 2)
    }

    func testArbiterIgnoresRepeatedModifierStateButNotARealPress() {
        let tap = UserInputTap(clock: SessionClock())
        tap.agentBusy = { true }
        var seen: [InputArbiter.Decision] = []
        tap.onDecision = { d, _ in seen.append(d) }
        func flagsEvent(_ flags: CGEventFlags) -> CGEvent {
            let ev = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: true)!
            ev.type = .flagsChanged
            ev.flags = flags
            return ev
        }
        let noise = flagsEvent(CGEventFlags(rawValue: CGEventFlags.maskNonCoalesced.rawValue | 0x2))
        XCTAssertEqual(UserInputTap.observe(.flagsChanged, noise, time: 1)?.flags, 0)
        tap.handle(UserInputTap.observe(.flagsChanged, noise, time: 1)!)
        XCTAssertTrue(seen.isEmpty)
        tap.handle(UserInputTap.observe(.flagsChanged, flagsEvent(.maskShift), time: 2)!)
        XCTAssertEqual(seen, [.interrupt])
    }

    func testArbiterPointerToleranceAndKeyboardOnlyPointerTolerance() {
        var arbiter = InputArbiter(tolerance: .assistive)
        XCTAssertEqual(arbiter.moveThreshold, 3)
        XCTAssertEqual(arbiter.moveWindow, 0.5)
        XCTAssertEqual(arbiter.minTravel, 48)
        // Small jitter in place never interrupts; a deliberate move does.
        var decisions: [InputArbiter.Decision] = []
        for i in 0..<4 {
            decisions.append(arbiter.observe(ObservedInput(kind: .mouseMove, time: Double(i) * 0.1, x: 100 + Double(i), y: 100), agentBusy: true))
        }
        XCTAssertEqual(decisions, [.ignore, .ignore, .ignore, .ignore])
        var fast = InputArbiter(tolerance: .assistive)
        _ = fast.observe(ObservedInput(kind: .mouseMove, time: 0, x: 100, y: 100), agentBusy: true)
        _ = fast.observe(ObservedInput(kind: .mouseMove, time: 0.1, x: 160, y: 100), agentBusy: true)
        XCTAssertEqual(fast.observe(ObservedInput(kind: .mouseMove, time: 0.2, x: 170, y: 100), agentBusy: true), .interrupt)
        XCTAssertEqual(PointerTolerance.assistive.effective(for: .background), .standard)
        XCTAssertEqual(PointerTolerance.sensitive.effective(for: .drive), .sensitive)
    }

    // MARK: - Open target / application names (pure file-system metadata)

    func testOpenTargetResolvesFoldersAndRejectsBadLinks() throws {
        let home = "/Users/example"
        func resolve(_ name: String, folder: String? = nil) -> OpenTarget? {
            OpenTarget.resolve(name, home: home, isFolder: { $0 == folder }, list: { _ in [] })
        }
        XCTAssertEqual(resolve("Downloads", folder: home + "/Downloads"), .folder(path: home + "/Downloads"))
        XCTAssertEqual(resolve("~/notes", folder: "~/notes"), nil)  // not standardized to home
        XCTAssertNil(resolve("NotThere"))
        XCTAssertThrowsError(try OpenTarget.linkURL("javascript:alert(1)")) { error in
            XCTAssertEqual((error as? OpenTarget.LinkError)?.rawValue, "open_scheme_refused")
        }
        XCTAssertThrowsError(try OpenTarget.linkURL("ftp://example.com/x")) { error in
            XCTAssertEqual((error as? OpenTarget.LinkError)?.rawValue, "open_scheme_refused")
        }
        XCTAssertEqual(try OpenTarget.linkURL("https://example.com/a")?.absoluteString, "https://example.com/a")
        XCTAssertNil(try OpenTarget.linkURL("open Safari"))
        XCTAssertThrowsError(try OpenTarget.linkURL("mailto:not-an-address"))
        XCTAssertEqual(try OpenTarget.linkURL("mailto:a@b.co?subject=Hi")?.scheme, "mailto")
        // A Unicode query (한국어) is percent-encoded, not refused.
        let korean = try OpenTarget.linkURL("https://www.youtube.com/results?search_query=리센")
        XCTAssertEqual(
            korean?.absoluteString,
            "https://www.youtube.com/results?search_query=%EB%A6%AC%EC%84%BC")
    }

    func testApplicationNamesMatchIdentityAndLocalizedMetadata() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("opendive-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let tag = Locale.availableIdentifiers.sorted().first { $0.count == 2 && !Locale.preferredLanguages.contains($0) } ?? "fr"
        func writeApp(file: String, id: String? = nil, name: String = UUID().uuidString, localized: String? = nil) throws -> URL {
            let url = dir.appendingPathComponent("\(file).app")
            let contents = url.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let info: [String: Any] = ["CFBundleIdentifier": id ?? "example.\(UUID().uuidString)",
                                       "CFBundleName": name, "CFBundlePackageType": "APPL"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            if let localized {
                let lproj = contents.appendingPathComponent("Resources/\(tag).lproj")
                try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
                try PropertyListSerialization.data(fromPropertyList: ["CFBundleDisplayName": localized], format: .xml, options: 0)
                    .write(to: lproj.appendingPathComponent("InfoPlist.strings"))
            }
            return url
        }
        let alpha = try writeApp(file: "Alpha", id: "example.alpha", name: "Alpha Writer")
        _ = try writeApp(file: "Beta1", localized: "Alpha")
        _ = try writeApp(file: "Beta2", localized: "example.alpha")
        func path(_ target: OpenTarget?) -> String? {
            guard case .app(let p) = target else { return nil }
            return URL(fileURLWithPath: p).resolvingSymlinksInPath().path
        }
        let real = alpha.resolvingSymlinksInPath().path
        for query in ["Alpha", "alpha.app", "example.alpha", "EXAMPLE.ALPHA", "Alpha Writer"] {
            XCTAssertEqual(path(ApplicationNames.installed(query, directories: [dir.path])), real, query)
        }
        XCTAssertNil(ApplicationNames.installed("Alpha Writ", directories: [dir.path]))
        XCTAssertEqual(ApplicationNames.match("example.alpha", url: alpha), .identity)
        XCTAssertEqual(ApplicationNames.match("example.alpha", url: dir.appendingPathComponent("Beta2.app")), .localized)
    }

    // MARK: - Executor: open

    func testPrivateModeOpensOnlyTheSharedApp() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("opendive-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        func writeApp(_ file: String, _ id: String) -> URL {
            let url = dir.appendingPathComponent("\(file).app")
            let contents = url.appendingPathComponent("Contents")
            try? FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let info: [String: Any] = ["CFBundleIdentifier": id, "CFBundleName": file, "CFBundlePackageType": "APPL"]
            try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            return url
        }
        _ = writeApp("SharedApp", "example.sharedapp")
        _ = writeApp("Other", "example.other")
        let ex = Executor(mode: .background, targetApp: "SharedApp", poster: RecordingPoster())
        ex.resolveOpen = { ApplicationNames.installed($0, directories: [dir.path]) }
        var opened: [OpenTarget] = []
        ex.performOpen = { target, _ in opened.append(target); return nil }
        ex.runningPID = { _ in nil }
        XCTAssertTrue(ex.open("SharedApp").ok)
        XCTAssertTrue(ex.open("example.sharedapp").ok)
        XCTAssertEqual(ex.open("Other").error, "off_target_app")
        XCTAssertTrue(ex.open("Nope").error == "open_not_found")
        XCTAssertEqual(opened.count, 2)
    }

    func testBackgroundOpenRoutesKeysToTheOpenedApp() {
        let ex = Executor(mode: .background, poster: RecordingPoster())
        ex.resolveOpen = { _ in .app(path: "/tmp/FixtureApp.app") }
        ex.performOpen = { _, _ in nil }
        ex.runningPID = { _ in 4242 }
        let out = ex.open("FixtureApp")
        XCTAssertTrue(out.ok)
        XCTAssertEqual(out.via, "workspace")
        XCTAssertEqual(out.observed["open"], "app")
        XCTAssertEqual(ex.lastPID, 4242)
        XCTAssertNil(ex.launchingPath)
    }

    func testDryRunOpenNeverCallsPerformOpen() {
        let ex = Executor(mode: .dryRun, poster: RecordingPoster())
        ex.resolveOpen = { _ in .folder(path: "/tmp/docs") }
        ex.performOpen = { _, _ in XCTFail("dry-run must not open anything"); return "open_failed" }
        let out = ex.open("docs")
        XCTAssertTrue(out.ok)
        XCTAssertEqual(out.via, "dry-run")
        XCTAssertEqual(out.observed["open"], "folder")
    }
}

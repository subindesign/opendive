import CoreGraphics
import Foundation
import XCTest

@testable import OpenDive

/// Regression tests for the Phase 4 part C fixes (P4-C1, P4-C2):
/// - the confirmation pill while the executor is posting (click-through,
///   refused accepts, and the drive-mode own-window click check without a
///   target app);
/// - the ConfirmPill summary (control characters stripped, full command kept).
/// Offline: recording posters and injected geometry only, no input posted.
final class Phase4SecurityTests: XCTestCase {
    private func mapping() -> Mapping {
        Mapping(
            shotW: 1000, shotH: 1000,
            display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 1000, scale: 1))
    }

    private func row(_ pid: Int32, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat,
                     number: Int = 0, name: String? = nil) -> [String: Any] {
        var r: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: pid),
            kCGWindowNumber as String: NSNumber(value: number),
            kCGWindowBounds as String: ["X": x, "Y": y, "Width": w, "Height": h] as [String: CGFloat],
        ]
        if let name { r[kCGWindowOwnerName as String] = name }
        return r
    }

    private func driveExecutor(target: String? = nil, restrict: Bool = true) -> (Executor, RecordingPoster) {
        let poster = RecordingPoster()
        let ex = Executor(mode: .drive, targetApp: target, poster: poster)
        ex.restrictClicksToTarget = restrict
        return (ex, poster)
    }

    // MARK: - P4-C1: posting keeps the pill click-through and refuses accepts

    func testConfirmPillNeverTakesClicksWhilePosting() {
        let confirm = OverlayLayout.interactiveRect(confirm: true)
        let onConfirm = CGPoint(x: confirm.midX, y: confirm.midY)
        // Shown and under the pointer: hot only when the executor is not posting.
        XCTAssertTrue(OverlayLayout.acceptsClicks(shown: true, confirm: true, local: onConfirm, posting: false))
        XCTAssertFalse(OverlayLayout.acceptsClicks(shown: true, confirm: true, local: onConfirm, posting: true))

        // The label pill (Stop) is click-through while posting too.
        let label = OverlayLayout.interactiveRect(confirm: false)
        let onLabel = CGPoint(x: label.midX, y: label.midY)
        XCTAssertTrue(OverlayLayout.acceptsClicks(shown: true, confirm: false, local: onLabel, posting: false))
        XCTAssertFalse(OverlayLayout.acceptsClicks(shown: true, confirm: false, local: onLabel, posting: true))

        // Hidden, or outside the pill's rect: never hot, posting or not.
        XCTAssertFalse(OverlayLayout.acceptsClicks(shown: false, confirm: true, local: onConfirm, posting: false))
        XCTAssertFalse(OverlayLayout.acceptsClicks(shown: false, confirm: true, local: onConfirm, posting: true))
        let outside = CGPoint(x: 1, y: 1)
        XCTAssertFalse(OverlayLayout.acceptsClicks(shown: true, confirm: true, local: outside, posting: false))
        XCTAssertFalse(OverlayLayout.acceptsClicks(shown: true, confirm: true, local: outside, posting: true))
    }

    func testConfirmGateRefusesAcceptAndClickOnlyWhilePosting() {
        XCTAssertTrue(ConfirmGate.allows(posting: false))
        XCTAssertFalse(ConfirmGate.allows(posting: true))
        XCTAssertTrue(ConfirmGate.allowsAnswer(accept: true, posting: false))
        XCTAssertFalse(ConfirmGate.allowsAnswer(accept: true, posting: true))
        // Cancel / No (and the timeout) are still allowed while posting.
        XCTAssertTrue(ConfirmGate.allowsAnswer(accept: false, posting: false))
        XCTAssertTrue(ConfirmGate.allowsAnswer(accept: false, posting: true))
    }

    func testInjectedInputPostingDrivesTheConfirmGate() {
        let injected = InjectedInput()
        var now = 100.0
        injected.clock = { now }
        XCTAssertFalse(injected.posting)
        XCTAssertTrue(ConfirmGate.allows(posting: injected.posting))

        injected.begin()
        XCTAssertTrue(injected.posting)
        XCTAssertFalse(ConfirmGate.allows(posting: injected.posting))
        XCTAssertFalse(ConfirmGate.allowsAnswer(accept: true, posting: injected.posting))

        // Grace: events still in flight count as posting.
        now += 1
        injected.end()
        XCTAssertTrue(injected.posting)
        XCTAssertFalse(ConfirmGate.allows(posting: injected.posting))

        now += InjectedInput.grace + 0.01
        XCTAssertFalse(injected.posting)
        XCTAssertTrue(ConfirmGate.allows(posting: injected.posting))
        XCTAssertTrue(ConfirmGate.allowsAnswer(accept: true, posting: injected.posting))
    }

    // MARK: - P4-C1: drive without a target app blocks our own windows

    func testWholeScreenDriveRefusesClicksOnOwnWindows() {
        let (ex, poster) = driveExecutor(restrict: false)  // no target app: whole screen shared
        ex.windowStack = {
            [StackedWindow(x: 120, y: 120, w: 60, h: 40, isTarget: false, owner: "OpenDive", isOwn: true),
             StackedWindow(x: 100, y: 100, w: 200, h: 100, isTarget: false, owner: "Safari")]
        }
        let m = mapping()
        // Our own overlay / pill is on top at the point: never clicked.
        let own = ex.execute(.click(x: 150, y: 150, button: .left, count: 1), mapping: m)
        XCTAssertFalse(own.ok)
        XCTAssertEqual(own.error, Executor.ownWindowRefused)
        XCTAssertEqual(own.localNote, "Blocked by OpenDive")
        XCTAssertTrue(poster.log.isEmpty)

        // Another app's window (behind our own) is fine without a target app.
        let other = ex.execute(.click(x: 250, y: 150, button: .left, count: 1), mapping: m)
        XCTAssertTrue(other.ok)
        poster.clear()

        // Nothing under the point (desktop) is still allowed without a target.
        XCTAssertTrue(ex.execute(.click(x: 350, y: 150, button: .left, count: 1), mapping: m).ok)
    }

    func testNoTargetDriveBlocksOwnWindowsWithRestrictedSettingAndScroll() {
        let (ex, poster) = driveExecutor(restrict: true)
        ex.windowStack = { [StackedWindow(x: 0, y: 0, w: 800, h: 600, isTarget: false, isOwn: true)] }
        let out = ex.execute(.scroll(x: 40, y: 40, dx: 0, dy: 3), mapping: mapping())
        XCTAssertFalse(out.ok)
        XCTAssertEqual(out.error, Executor.ownWindowRefused)
        XCTAssertEqual(out.localNote, "Blocked by OpenDive")
        XCTAssertTrue(poster.log.isEmpty)
    }

    func testNoTargetDriveAllowsAWindowWhoseOwnerIsAnotherApp() {
        let (ex, poster) = driveExecutor(restrict: true)
        ex.windowStack = { [StackedWindow(x: 0, y: 0, w: 800, h: 600, isTarget: false, owner: "Safari", isOwn: false)] }
        let out = ex.execute(.click(x: 40, y: 40, button: .left, count: 1), mapping: mapping())
        XCTAssertTrue(out.ok)
        XCTAssertFalse(poster.log.isEmpty)
    }

    func testClickStackMarksOwnWindowsAndTakingClicksRects() {
        let own: Int32 = 700, target: Int32 = 500, other: Int32 = 600
        let rect = CGRect(x: 130, y: 130, width: 20, height: 10)
        let stack = Executor.clickStack(
            [row(target, 100, 100, 400, 300, name: "FixtureApp"),
             row(other, 150, 150, 80, 60, number: 9, name: "Slack"),
             row(own, 0, 0, 800, 600, number: 42, name: "OpenDive")],
            target: target, own: own, ownClickThrough: [], ownTakingClicks: [rect])
        // The overlay's click-taking rect sits on top and is ours, never the target's.
        XCTAssertEqual(stack.first?.isOwn, true)
        XCTAssertEqual(stack.first?.isTarget, false)
        XCTAssertEqual(stack.first?.owner, "OpenDive")
        XCTAssertEqual(stack.first(where: { $0.owner == "FixtureApp" })?.isTarget, true)
        XCTAssertEqual(stack.first(where: { $0.owner == "FixtureApp" })?.isOwn, false)
        XCTAssertEqual(stack.first(where: { $0.owner == "Slack" })?.isOwn, false)
        XCTAssertEqual(stack.first(where: { $0.w == 800 })?.isOwn, true)

        // Own click-through window is dropped; own windows that take clicks are not.
        let through = Executor.clickStack(
            [row(own, 0, 0, 800, 600, number: 42, name: "OpenDive")],
            target: target, own: own, ownClickThrough: [42], ownTakingClicks: [])
        XCTAssertTrue(through.isEmpty)
        let taken = Executor.clickStack(
            [row(own, 0, 0, 800, 600, number: 42, name: "OpenDive")],
            target: target, own: own, ownClickThrough: [42], ownTakingClicks: [rect])
        XCTAssertEqual(taken.map(\.isOwn), [true])

        // offOwn refuses only when our own window is the frontmost under the point.
        XCTAssertNotNil(CaptureSource.offOwn([OSEvent(.mouseDown, x: 140, y: 135)], stack: stack, pointer: (0, 0)))
        XCTAssertNil(CaptureSource.offOwn([OSEvent(.mouseDown, x: 300, y: 200)], stack: stack, pointer: (0, 0)))
        // A press without a point lands at the pointer; a release without one is skipped.
        XCTAssertNotNil(CaptureSource.offOwn([OSEvent(.mouseDown)], stack: stack, pointer: (140, 135)))
        XCTAssertNotNil(CaptureSource.offOwn([OSEvent(.mouseUp, x: 140, y: 135)], stack: stack, pointer: (0, 0)))
        XCTAssertNil(CaptureSource.offOwn([OSEvent(.mouseUp)], stack: stack, pointer: (140, 135)))
        XCTAssertNil(CaptureSource.offOwn([OSEvent(.mouseUp)], stack: stack, pointer: (300, 200)))
        // Scroll over our own window is refused too.
        XCTAssertNotNil(CaptureSource.offOwn([OSEvent(.scroll, x: 135, y: 132, dx: 0, dy: 1)], stack: stack, pointer: (0, 0)))
    }

    // MARK: - P4-C2: ConfirmPill summary

    func testConfirmSummaryStripsControlAndInvisibleCharacters() {
        // Newline, tab, CR, ESC (ANSI), NUL, BEL, bidi override and zero-width space.
        let dirty = "type \"a\nb\tc\r\u{1B}[31m\u{0}\u{7}\u{202E}d\u{200B}e\""
        let timed = OverlayConfirm(line: dirty, code: "confirm\n", reason: "asks\tfirst\r", timeout: 8)
        XCTAssertEqual(timed.summary, "Run type \"abc[31mde\"")
        XCTAssertEqual(timed.reasonLine, "confirm: asksfirst")
        XCTAssertFalse(timed.summary.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return true
            default: return false
            }
        })

        // Untimed keeps the question mark; ordinary text is unchanged.
        let untimed = OverlayConfirm(line: "click 10 20\n", code: "", reason: "", timeout: nil)
        XCTAssertEqual(untimed.summary, "Run click 10 20?")
        XCTAssertEqual(untimed.reasonLine, "")

        let plain = OverlayConfirm(line: "type \"hello\"", code: "confirm", reason: "asks first", timeout: 8)
        XCTAssertEqual(plain.summary, "Run type \"hello\"")
        XCTAssertEqual(plain.reasonLine, "confirm: asks first")

        // The model keeps the whole command; the pill only wraps (lineLimit(2)
        // in the view) and offers the full line as its help / accessibility text.
        let long = String(repeating: "x", count: 160)
        let longConfirm = OverlayConfirm(line: long, code: "", reason: "", timeout: 3)
        XCTAssertEqual(longConfirm.summary, "Run " + long)
        XCTAssertEqual(longConfirm.cleanLine, long)
    }
}

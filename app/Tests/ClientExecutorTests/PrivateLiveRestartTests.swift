import XCTest

@testable import OpenDive

/// Private mode / live session: a running live session is restarted for a
/// changed capture target instead of being stopped. The pure trigger
/// decision is pinned here; the spawned arguments are covered by
/// LiveCoreTests/LiveArgsTests.
final class PrivateLiveRestartTests: XCTestCase {
    private func restart(
        running: Bool = true, preparing: Bool = false, stopping: Bool = false,
        restartPending: Bool = false, spawned: String = "", target: String = ""
    ) -> Bool {
        BrainModel.liveNeedsPrivateRestart(
            running: running, preparing: preparing, stopping: stopping,
            restartPending: restartPending, spawnedBundle: spawned, targetBundle: target)
    }

    func testPrivateModeTurnedOnRestartsWithThePrivateApp() {
        XCTAssertTrue(restart(spawned: "", target: "com.apple.Safari"))
    }

    func testPrivateAppChangeRestartsWithTheNewTargetAndTurningItOffWithWholeScreen() {
        XCTAssertTrue(restart(spawned: "com.apple.Safari", target: "com.apple.Notes"))
        XCTAssertTrue(
            restart(spawned: "com.apple.Safari", target: ""),
            "private mode turned off: back to the whole screen")
    }

    func testSameTargetDoesNotRestartOnEveryRefreshTick() {
        XCTAssertFalse(restart(spawned: "com.apple.Safari", target: "com.apple.Safari"))
        XCTAssertFalse(restart(spawned: "  ", target: ""), "whitespace is trimmed before comparing")
    }

    func testNoRestartWithoutARunningSessionOrWhilePreparingOrRestartPending() {
        XCTAssertFalse(restart(running: false, spawned: "", target: "com.apple.Safari"))
        XCTAssertFalse(
            restart(preparing: true, spawned: "", target: "com.apple.Safari"),
            "startLive's own async box path picks up the new target")
        XCTAssertFalse(
            restart(restartPending: true, spawned: "", target: "com.apple.Safari"),
            "a restart already in flight is not doubled")
    }

    func testAnExplicitStopIsNotTurnedIntoARestart() {
        XCTAssertFalse(
            restart(stopping: true, spawned: "", target: "com.apple.Safari"),
            "Stop live, a task pause, voice-local stop or mode change owns the exit")
    }
}

import XCTest
import LiveCore

final class LiveArgsTests: XCTestCase {
    func testDriveModeStartsTheActingLiveChild() {
        let args = LiveArgs.arguments(provider: "p", mode: "drive")
        XCTAssertTrue(args.contains("--live"))
        XCTAssertEqual(args.firstIndex(of: "--mode").map { args[$0 + 1] }, "drive")
    }

    func testBackgroundModeKeepsItsMode() {
        let args = LiveArgs.arguments(provider: "p", mode: "background")
        XCTAssertTrue(args.contains("--live"))
        XCTAssertEqual(args.firstIndex(of: "--mode").map { args[$0 + 1] }, "background")
    }

    func testDryRunNeverGivesTheChildLiveMode() {
        let args = LiveArgs.arguments(provider: "p", mode: "dry-run")
        XCTAssertFalse(args.contains("--live"))
        XCTAssertFalse(args.contains("--mode"))
    }

    func testGuideNeverGivesTheChildLiveMode() {
        let args = LiveArgs.arguments(provider: "p", mode: "guide")
        XCTAssertFalse(args.contains("--live"))
        XCTAssertFalse(args.contains("--mode"))
    }

    func testFramesComeFromStdin() {
        let args = LiveArgs.arguments(provider: "p", mode: "drive")
        XCTAssertTrue(args.contains("--frames-stdin"))
    }

    func testProviderIsPassedThrough() {
        let args = LiveArgs.arguments(provider: "ollama-cloud:x", mode: "drive")
        XCTAssertEqual(args.firstIndex(of: "--provider").map { args[$0 + 1] }, "ollama-cloud:x")
    }

    func testPrivateModeAddsTheBundleAndBox() {
        let args = LiveArgs.arguments(
            provider: "p", mode: "drive", privateApp: " com.example.App ",
            privateBox: [10, 20, 300, 200])
        XCTAssertEqual(args.firstIndex(of: "--privacy-app").map { args[$0 + 1] }, "com.example.App")
        XCTAssertEqual(
            args.firstIndex(of: "--privacy-box").map { args[$0 + 1] }, "10,20,300,200")
    }

    func testPrivateFlagsAlsoApplyToAnObservingChild() {
        let args = LiveArgs.arguments(
            provider: "p", mode: "dry-run", privateApp: "com.example.App",
            privateBox: [0, 0, 64, 64])
        XCTAssertFalse(args.contains("--live"))
        XCTAssertTrue(args.contains("--privacy-app"))
        XCTAssertTrue(args.contains("--privacy-box"))
    }

    func testPrivateFlagsAreOmittedWithoutABox() {
        let args = LiveArgs.arguments(provider: "p", mode: "drive", privateApp: "com.example.App")
        XCTAssertFalse(args.contains("--privacy-app"))
        XCTAssertFalse(args.contains("--privacy-box"))
    }

    func testPrivateFlagsAreOmittedForAnEmptyAppOrABadBox() {
        for box in [[10, 20, 30], [30, 20, 30, 40], [10, 40, 30, 40], [-1, 0, 10, 10]] {
            let args = LiveArgs.arguments(
                provider: "p", mode: "drive", privateApp: "com.example.App", privateBox: box)
            XCTAssertFalse(args.contains("--privacy-app"), "box \(box)")
            XCTAssertFalse(args.contains("--privacy-box"), "box \(box)")
        }
        let empty = LiveArgs.arguments(
            provider: "p", mode: "drive", privateApp: "  ", privateBox: [0, 0, 10, 10])
        XCTAssertFalse(empty.contains("--privacy-app"))
    }

    func testNonPrivateArgsCarryNoPrivacyFlags() {
        let args = LiveArgs.arguments(provider: "p", mode: "drive")
        XCTAssertFalse(args.contains("--privacy-app"))
        XCTAssertFalse(args.contains("--privacy-box"))
    }
}

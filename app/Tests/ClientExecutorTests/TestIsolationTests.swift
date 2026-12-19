import Foundation
import XCTest

@testable import OpenDive

/// Test isolation: `AppLog.fileURL` must never point at the user's real
/// `~/.opendive/app.log` during a test run, and `OPENDIVE_LOG_FILE` must be
/// able to move it. Pure path logic only; no log file is created here.
final class TestIsolationTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
    private let temp = URL(fileURLWithPath: "/var/folders/od/T", isDirectory: true)

    private func resolve(
        environment: [String: String] = [:],
        isTesting: Bool = true,
        processID: Int32 = 42
    ) -> URL {
        AppLog.resolveFileURL(
            environment: environment, isTesting: isTesting, home: home,
            temporaryDirectory: temp, processID: processID)
    }

    /// A path with its symlinks resolved, for comparing `/var` and `/private/var`.
    private func canonical(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    // MARK: Path choice

    func testUnderXCTestTheLogIsAPerProcessTemporaryFile() {
        let url = resolve()
        XCTAssertEqual(url.deletingLastPathComponent(), temp)
        XCTAssertEqual(url.lastPathComponent, "opendive-test-app-42.log")
        XCTAssertNotEqual(resolve(processID: 43), url, "each test process gets its own file")
        XCTAssertNotEqual(
            canonical(url), canonical(home.appendingPathComponent(".opendive/app.log")))
    }

    func testAbsoluteOverrideWinsOverTheXCTestTemporaryFileAndTheRealLog() {
        let env = ["OPENDIVE_LOG_FILE": "/private/tmp/od-check/app.log"]
        XCTAssertEqual(resolve(environment: env).path, "/private/tmp/od-check/app.log")
        XCTAssertEqual(
            resolve(environment: env, isTesting: false).path, "/private/tmp/od-check/app.log")
    }

    func testRelativeOverrideIsIgnored() {
        let env = ["OPENDIVE_LOG_FILE": "relative/app.log"]
        XCTAssertEqual(resolve(environment: env).lastPathComponent, "opendive-test-app-42.log")
        XCTAssertEqual(
            resolve(environment: env, isTesting: false).path,
            "/Users/example/.opendive/app.log")
    }

    func testWithoutAnOverrideOrXCTestTheRealLogIsUsed() {
        XCTAssertEqual(resolve(isTesting: false).path, "/Users/example/.opendive/app.log")
        XCTAssertEqual(
            resolve(environment: ["SOME_OTHER_VAR": "/tmp/x"], isTesting: false).path,
            "/Users/example/.opendive/app.log")
    }

    // MARK: How a test run is recognised

    func testXCTestIsDetectedByMarkerOrLinkedFramework() {
        XCTAssertTrue(
            AppLog.isTestEnvironment(
                environment: ["XCTestConfigurationFilePath": "/tmp/x.xctestconfiguration"],
                hasXCTestClass: false))
        XCTAssertTrue(AppLog.isTestEnvironment(environment: [:], hasXCTestClass: true))
        XCTAssertFalse(AppLog.isTestEnvironment(environment: [:], hasXCTestClass: false))
        XCTAssertFalse(
            AppLog.isTestEnvironment(
                environment: ["OPENDIVE_LOG_FILE": "/tmp/app.log"], hasXCTestClass: false))
    }

    // MARK: This process

    func testThisTestProcessDoesNotResolveToTheRealLog() {
        let real = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".opendive/app.log")
        let url = AppLog.fileURL
        XCTAssertNotEqual(canonical(url), canonical(real))
        XCTAssertTrue(AppLog.isRunningUnderXCTest)

        if let override = ProcessInfo.processInfo.environment["OPENDIVE_LOG_FILE"],
            override.hasPrefix("/")
        {
            XCTAssertEqual(url.path, override, "an absolute OPENDIVE_LOG_FILE is honoured as is")
        } else {
            XCTAssertEqual(
                canonical(url.deletingLastPathComponent()),
                canonical(URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)))
            XCTAssertTrue(url.lastPathComponent.hasPrefix("opendive-test-app-"))
            XCTAssertTrue(url.lastPathComponent.hasSuffix(".log"))
        }
    }
}

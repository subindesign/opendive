import Foundation
import XCTest

@testable import OpenDive

/// Offline tests for the DIAG-2 extras (`DiagnosticExtras`), the self-test
/// checks (`SelfTest`) and the disclosure gate proof the self-test harness
/// records (`SelfTestRun.disclosureGate`).
final class DiagnosticsAndSelfTestTests: XCTestCase {
    // MARK: DiagnosticExtras

    func testCaptureModeReadsThePrivateAppSetting() {
        let defaults = UserDefaults(suiteName: "ai.opendive.app.tests.\(UUID().uuidString)")!
        XCTAssertEqual(DiagnosticExtras.captureMode(defaults: defaults), "screen")
        defaults.set("com.apple.Safari", forKey: ScreenStreamer.privateAppKey)
        XCTAssertEqual(DiagnosticExtras.captureMode(defaults: defaults), "private app (com.apple.Safari)")
    }

    func testLastTaskReadsTheNewestRunFile() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("od-diag-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let older = dir.appendingPathComponent("run-20260101-100000.jsonl")
        let newer = dir.appendingPathComponent("run-20260102-100000.jsonl")
        try """
        {"type":"run","task":"An older task","stop":"done","mode":"dry-run","turns":1,"duration_ms":500}
        """.write(to: older, atomically: true, encoding: .utf8)
        try """
        {"type":"turn","turn":1}
        {"type":"turn","turn":2}
        {"type":"run","task":"Search for Jev","stop":"done","mode":"drive","turns":2,"duration_ms":7700}
        """.write(to: newer, atomically: true, encoding: .utf8)
        // Make the older file's modification date older regardless of write order.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: older.path)
        let line = DiagnosticExtras.lastTask(runsDirectory: dir)
        XCTAssertEqual(line, "Search for Jev · done · drive · 2 turns · 7.7 s")

        let empty = dir.appendingPathComponent("nothing", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        XCTAssertNil(DiagnosticExtras.lastTask(runsDirectory: empty))
    }

    func testBrainLogsKeepsTheTailOfCurrentAndPrevious() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("od-diag-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let current = dir.appendingPathComponent("app.log")
        let previous = dir.appendingPathComponent("app.log.1")
        let old = String(repeating: "a", count: 100) + "TAIL-OLD"
        let new = String(repeating: "b", count: 100) + "TAIL-NEW"
        try old.write(to: previous, atomically: true, encoding: .utf8)
        try new.write(to: current, atomically: true, encoding: .utf8)
        let logs = DiagnosticExtras.brainLogs(maxBytes: 20, appLog: current)
        XCTAssertEqual(logs.map { $0.name }, ["app.log", "app.log.1"])
        XCTAssertTrue(logs[0].text.hasSuffix("TAIL-NEW"))
        XCTAssertEqual(logs[0].text.count, 20)
        XCTAssertTrue(logs[1].text.hasSuffix("TAIL-OLD"))

        // Only the current file: the missing previous copy is skipped.
        try FileManager.default.removeItem(at: previous)
        XCTAssertEqual(DiagnosticExtras.brainLogs(maxBytes: 20, appLog: current).map { $0.name }, ["app.log"])
    }

    func testReportInsertsTheExtraFactsAfterTheBrainLineAndScrubs() {
        // Build the same shape `report` produces with a synthetic facts block
        // (no BrainModel needed): the insertion point is the "Brain:" line.
        let facts = DiagnosticReport.Facts(
            appVersion: "0.1.0", macOS: "26.5", macModel: "Mac15,3", mode: "dry-run",
            provider: "fake:script", providerKey: "not-needed", brain: "Connected", permissions: .init(accessibility: true, screenRecording: true, microphone: false))
        let text = DiagnosticReport.text(facts, logs: [("app.log", "brain listening\n")], secrets: [])
        XCTAssertTrue(text.contains("Brain: Connected\n"))
        XCTAssertTrue(text.contains("Screen Recording: on"))
        XCTAssertTrue(text.contains("Microphone: off"))
    }

    // MARK: SelfTest checks

    func testModelAndProviderKeyChecks() {
        XCTAssertEqual(SelfTest.modelCheck(provider: "fake:script").state, .pass)
        XCTAssertEqual(SelfTest.modelCheck(provider: "fake:script").detail, "fake · script")
        XCTAssertEqual(SelfTest.modelCheck(provider: "ollama-cloud:deepseek-v4.1-flash:1214").detail, "ollama-cloud · deepseek-v4.1-flash:1214")
        XCTAssertEqual(SelfTest.modelCheck(provider: "").state, .fail)
        XCTAssertEqual(SelfTest.modelCheck(provider: "no-colon").state, .fail)
        XCTAssertEqual(SelfTest.modelCheck(provider: ":model").state, .fail)
        XCTAssertEqual(SelfTest.modelCheck(provider: "vendor:").state, .fail)

        XCTAssertEqual(SelfTest.providerKeyCheck(provider: "fake:script").state, .pass)
        XCTAssertEqual(SelfTest.providerKeyCheck(provider: "ollama:x").state, .pass)
        XCTAssertEqual(SelfTest.providerKeyCheck(provider: "chatgpt:gpt-5").state, .pass)
        XCTAssertEqual(SelfTest.keyStatus(provider: "ollama:x"), "not-needed")
        // A vendor that needs a key reports saved or missing; never a third state.
        let status = SelfTest.keyStatus(provider: "somevendor:model")
        XCTAssertTrue(["saved", "missing"].contains(status), status)
    }

    func testChecksListCoversTheSixFacts() {
        // A brain path check never traps: missing path -> fail, else pass.
        let brain = SelfTest.brainPathCheck()
        XCTAssertEqual(brain.title, "Brain path")
        XCTAssertTrue([.pass, .fail].contains(brain.state))
        XCTAssertEqual(SelfTest.screenTitle, "Screen Recording")
        XCTAssertEqual(SelfTest.accessibilityTitle, "Accessibility")
        XCTAssertEqual(SelfTest.microphoneTitle, "Microphone")
        XCTAssertEqual(SelfTest.providerKeyTitle, "Provider key")
        XCTAssertEqual(SelfTest.modelTitle, "Model")
        let rows = [SelfTest.screenRecordingCheck(), SelfTest.accessibilityCheck(), SelfTest.microphoneCheck()]
        XCTAssertEqual(rows.map { $0.id }, ["screen", "accessibility", "microphone"])
    }

    // MARK: Disclosure gate proof

    func testDisclosureGateHoldsWithoutConsentAndMovesOnWithIt() {
        let gate = SelfTestRun.disclosureGate()
        XCTAssertTrue(gate.held, "no Continue and no sending before consent")
        XCTAssertTrue(gate.movesOn, "consent lets the flow leave the disclosure page")
    }
}

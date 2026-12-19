import XCTest

@testable import ClientCore

final class ClientCoreTests: XCTestCase {
    // MARK: Envelope

    func testEnvelopeRoundTrip() throws {
        let data: [String: Any] = [
            "app": "opendive-client",
            "mode": "dry-run",
            "nested": ["turn": 1, "items": ["a", "b"]],
            "flag": true,
        ]
        let text = try XCTUnwrap(Envelope.encode(type: "session.create", data: data))
        XCTAssertFalse(text.contains("\n"), "an envelope is a single line")
        let decoded = try XCTUnwrap(Envelope.decode(text))
        XCTAssertEqual(decoded.v, 1)
        XCTAssertEqual(decoded.type, "session.create")
        XCTAssertEqual(decoded.data["app"] as? String, "opendive-client")
        XCTAssertEqual(decoded.data["mode"] as? String, "dry-run")
        XCTAssertEqual(decoded.data["flag"] as? Bool, true)
        let nested = try XCTUnwrap(decoded.data["nested"] as? [String: Any])
        XCTAssertEqual((nested["turn"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual(nested["items"] as? [String], ["a", "b"])
        XCTAssertEqual(decoded, Envelope(type: "session.create", data: data))
    }

    func testEnvelopeRoundTripUnicodeAndEmptyData() throws {
        let data: [String: Any] = ["text": "open Mail — “hello” 日本語"]
        let text = try XCTUnwrap(Envelope(type: "input.text.append", data: data).encoded())
        let decoded = try XCTUnwrap(Envelope.decode(text))
        XCTAssertEqual(decoded.data["text"] as? String, "open Mail — “hello” 日本語")
        XCTAssertEqual(decoded.type, "input.text.append")

        let empty = try XCTUnwrap(Envelope.encode(type: "pong"))
        XCTAssertEqual(empty, #"{"data":{},"type":"pong","v":1}"#)
        XCTAssertEqual(Envelope.decode(empty), Envelope(type: "pong"))
    }

    func testDecodeFromProtocolVectorLine() throws {
        let line = #"{"v": 1, "type": "run.finished", "data": {"stop": "done", "turns": 2, "commands": 3, "rejected": 0}}"#
        let envelope = try XCTUnwrap(Envelope.decode(line))
        XCTAssertEqual(envelope.type, "run.finished")
        XCTAssertEqual(envelope.data["stop"] as? String, "done")
        XCTAssertEqual((envelope.data["turns"] as? NSNumber)?.intValue, 2)
    }

    func testDecodeRejectsInvalidEnvelopes() {
        let invalid = [
            "",
            "not json",
            "[]",
            #"{"type": "pong", "data": {}}"#,
            #"{"v": 2, "type": "pong", "data": {}}"#,
            #"{"v": 1, "data": {}}"#,
            #"{"v": 1, "type": "", "data": {}}"#,
            #"{"v": 1, "type": "pong", "data": []}"#,
            #"{"v": 1, "type": "pong", "data": "nope"}"#,
        ]
        for text in invalid {
            XCTAssertNil(Envelope.decode(text), "should not decode: \(text)")
        }
    }

    func testEncodeRejectsNonJSONData() {
        let envelope = Envelope(type: "x", data: ["bad": Date()])
        XCTAssertNil(envelope.encoded(), "a Date is not a JSON object")
    }

    // MARK: URL

    func testURLAddsSessionPath() throws {
        XCTAssertEqual(
            BrainURL.sessionURL("ws://127.0.0.1:8765")?.absoluteString,
            "ws://127.0.0.1:8765/v1/session")
        XCTAssertEqual(
            BrainURL.sessionURL("wss://brain.example:443")?.absoluteString,
            "wss://brain.example:443/v1/session")
        XCTAssertEqual(
            BrainURL.sessionURL("  wss://10.0.0.2:9000/  ")?.absoluteString,
            "wss://10.0.0.2:9000/v1/session")
        XCTAssertEqual(
            BrainURL.sessionURL("ws://127.0.0.1:8765/v1/session")?.absoluteString,
            "ws://127.0.0.1:8765/v1/session")
        XCTAssertEqual(
            BrainURL.sessionURL("wss://host/custom/path")?.absoluteString,
            "wss://host/custom/path")
        // Plain ws:// is loopback-only: localhost and [::1] are local too.
        XCTAssertEqual(
            BrainURL.sessionURL("ws://localhost:8765")?.absoluteString,
            "ws://localhost:8765/v1/session")
        XCTAssertEqual(
            BrainURL.sessionURL("ws://[::1]:8765")?.absoluteString,
            "ws://[::1]:8765/v1/session")
        XCTAssertNil(BrainURL.sessionURL("ws://10.0.0.2:9000/"), "non-loopback ws must be refused")
        XCTAssertNil(BrainURL.sessionURL("ws://brain.example"), "non-loopback ws must be refused")
    }

    func testURLRejectsBadInput() {
        for text in ["", "   ", "http://host:1", "https://host", "host:8765", "ws://", "ws:///v1/session"] {
            XCTAssertNil(BrainURL.sessionURL(text), "should reject: \(text)")
        }
    }

    func testURLWithAndWithoutToken() throws {
        let plain = try XCTUnwrap(BrainURL.sessionURL("ws://127.0.0.1:8765"))
        XCTAssertEqual(
            BrainURL.withToken(plain, token: nil).absoluteString,
            "ws://127.0.0.1:8765/v1/session")
        XCTAssertEqual(
            BrainURL.withToken(plain, token: "").absoluteString,
            "ws://127.0.0.1:8765/v1/session")
        XCTAssertEqual(
            BrainURL.withToken(plain, token: "s3cret").absoluteString,
            "ws://127.0.0.1:8765/v1/session?token=s3cret")
        // The same URL arriving with its token already in the query keeps it
        // and never duplicates the parameter.
        XCTAssertEqual(
            BrainURL.withToken(
                URL(string: "ws://127.0.0.1:8765/v1/session?token=printed")!, token: "local"
            ).absoluteString,
            "ws://127.0.0.1:8765/v1/session?token=printed")

        XCTAssertEqual(
            BrainURL.buildString(brain: "ws://127.0.0.1:8765", token: nil),
            "ws://127.0.0.1:8765/v1/session")
        XCTAssertEqual(
            BrainURL.buildString(brain: "ws://127.0.0.1:8765", token: "T"),
            "ws://127.0.0.1:8765/v1/session?token=T")
        XCTAssertEqual(
            BrainURL.buildString(brain: "wss://example.com", token: "T"),
            "wss://example.com/v1/session?token=T")
        XCTAssertNil(BrainURL.buildString(brain: "http://example.com", token: "T"))
    }

    func testURLTokenIsNotDuplicatedAndOtherQueryItemsSurvive() throws {
        let full = try XCTUnwrap(BrainURL.sessionURL("wss://host:1/v1/session?foo=bar"))
        XCTAssertEqual(
            BrainURL.withToken(full, token: "T").absoluteString,
            "wss://host:1/v1/session?foo=bar&token=T")
        let already = try XCTUnwrap(BrainURL.sessionURL("wss://host:1/v1/session?token=old"))
        XCTAssertEqual(
            BrainURL.withToken(already, token: "new").absoluteString,
            "wss://host:1/v1/session?token=old")
        let encoded = try XCTUnwrap(BrainURL.build(brain: "wss://host:1", token: "a b&c"))
        XCTAssertEqual(encoded.absoluteString, "wss://host:1/v1/session?token=a%20b%26c")
    }

    // MARK: Arguments

    func testParseDoctorAndHelp() throws {
        XCTAssertEqual(try ClientArguments.parse(["doctor"]), .doctor)
        XCTAssertEqual(try ClientArguments.parse([]), .help)
        XCTAssertEqual(try ClientArguments.parse(["help"]), .help)
        XCTAssertEqual(try ClientArguments.parse(["--help"]), .help)
        XCTAssertEqual(try ClientArguments.parse(["-h"]), .help)
        XCTAssertEqual(try ClientArguments.parse(["connect", "--help"]), .help)
        XCTAssertEqual(try ClientArguments.parse(["run", "--brain", "ws://h:1", "--help"]), .help)
    }

    func testParseDoctorRejectsArguments() {
        XCTAssertThrowsError(try ClientArguments.parse(["doctor", "--brain", "ws://h:1"])) { error in
            XCTAssertTrue(error.localizedDescription.contains("doctor"))
        }
    }

    func testParseConnectWithAllOptions() throws {
        let command = try ClientArguments.parse([
            "connect", "--brain", "ws://127.0.0.1:9999", "--token", "T",
            "--mode", "background", "--app", "FixtureApp",
        ])
        let expected = ClientOptions(
            brain: "ws://127.0.0.1:9999", token: "T", mode: .background, app: "FixtureApp")
        XCTAssertEqual(command, .connect(expected))
    }

    func testParseConnectDefaults() throws {
        let command = try ClientArguments.parse(["connect"])
        let expected = ClientOptions(
            brain: "ws://127.0.0.1:8765", token: nil, mode: .dryRun,
            app: "opendive-client")
        XCTAssertEqual(command, .connect(expected))
        let data = expected.sessionCreateData()
        XCTAssertEqual(data["app"] as? String, "opendive-client")
        XCTAssertEqual(data["version"] as? String, ClientArguments.version)
        XCTAssertEqual(data["mode"] as? String, "dry-run")
        XCTAssertNil(data["consent"])
        XCTAssertNil(data["provider"])
    }

    func testParseRunWithPositionalTask() throws {
        let command = try ClientArguments.parse([
            "run", "--brain", "wss://brain.example", "--token", "tok",
            "--mode", "dry-run", "--app", "OpenDive", "search for hello",
        ])
        let expected = ClientOptions(
            brain: "wss://brain.example", token: "tok", mode: .dryRun, app: "OpenDive")
        XCTAssertEqual(command, .run(expected, task: "search for hello"))
    }

    func testParseRunJoinsBareWordsAndSupportsInlineValues() throws {
        let inline = try ClientArguments.parse([
            "run", "--brain=ws://h:1", "--mode=guide", "--token=abc", "open", "mail",
        ])
        let expected = ClientOptions(
            brain: "ws://h:1", token: "abc", mode: .guide, app: "opendive-client")
        XCTAssertEqual(inline, .run(expected, task: "open mail"))

        let explicitTask = try ClientArguments.parse([
            "run", "--task", "typed task", "--provider", "fake:script",
            "--consent", "--brain", "ws://h:2",
        ])
        var expectedOptions = ClientOptions(brain: "ws://h:2")
        expectedOptions.provider = "fake:script"
        expectedOptions.consent = true
        XCTAssertEqual(explicitTask, .run(expectedOptions, task: "typed task"))
        let data = expectedOptions.sessionCreateData()
        XCTAssertEqual(data["provider"] as? String, "fake:script")
        XCTAssertEqual(data["consent"] as? Bool, true)
    }

    func testParseRunLiveModeSendsConsent() {
        var options = ClientOptions(brain: "ws://h:1", mode: .background)
        XCTAssertEqual(options.sessionCreateData()["consent"] as? Bool, true)
        options.mode = .drive
        XCTAssertEqual(options.sessionCreateData()["consent"] as? Bool, true)
        options.mode = .guide
        XCTAssertNil(options.sessionCreateData()["consent"])
    }

    func testParseErrors() {
        XCTAssertThrowsError(try ClientArguments.parse(["bogus"]))
        XCTAssertThrowsError(try ClientArguments.parse(["run"]))
        XCTAssertThrowsError(try ClientArguments.parse(["run", "--brain", "ws://h:1"]))
        XCTAssertThrowsError(try ClientArguments.parse(["run", "--task", "  "]))
        XCTAssertThrowsError(try ClientArguments.parse(["connect", "extra"]))
        XCTAssertThrowsError(try ClientArguments.parse(["connect", "--mode", "sideways"]))
        XCTAssertThrowsError(try ClientArguments.parse(["connect", "--brain"]))
        XCTAssertThrowsError(try ClientArguments.parse(["connect", "--nope"]))
        XCTAssertThrowsError(try ClientArguments.parse(["connect", "--consent=yes"]))
        XCTAssertThrowsError(try ClientArguments.parse(["run", "--brain", "ws://h:1", "--task"]))
    }
}

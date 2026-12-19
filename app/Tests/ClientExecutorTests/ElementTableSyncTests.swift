import Foundation
import XCTest

@testable import OpenDive

/// Offline tests for the element-table protocol glue (`ax.elements`,
/// `ax.query`, `ax.result`): wire shapes, the 150-element cap and table-id
/// reuse, one-read-at-a-time scheduling, the session gate, and BrainModel's
/// send/answer hooks. Injected readers only: no Accessibility access, no
/// socket, no screen capture.
final class ElementTableSyncTests: XCTestCase {
    // MARK: - Fixtures

    func mapping(shotW: Int = 1000, shotH: Int = 1000) -> Mapping {
        Mapping(
            shotW: shotW, shotH: shotH,
            display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: Double(shotW), heightPt: Double(shotH), scale: 1))
    }

    func envelope(_ type: String, _ data: [String: Any]) -> String {
        let object: [String: Any] = ["v": 1, "type": type, "data": data]
        let payload = try? JSONSerialization.data(withJSONObject: object)
        return payload.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// One actionable, enabled entry over a plain `Int` ref (pure tests).
    func entry(_ title: String, x: Int = 0, y: Int = 0, enabled: Bool = true, layer: String? = nil, ref: Int = 0)
        -> ElementEntry<Int>
    {
        let info = AXElementInfo(role: "AXButton", title: title, x: x, y: y, w: 40, h: 20, layer: layer)
        let snap = ElementSnapshot(
            role: "AXButton", name: title, frame: [Double(x), Double(y), 40, 20], enabled: enabled, pid: 1)
        return ElementEntry(info: info, actionable: true, snapshot: snap, ref: ref)
    }

    /// One entry for BrainModel tests (`AXNode` ref never read: the element
    /// is only handed back by the injected reader).
    func axEntry(_ title: String, x: Int = 0, y: Int = 0, enabled: Bool = true, layer: String? = nil)
        -> ElementEntry<AXNode>
    {
        let info = AXElementInfo(role: "AXButton", title: title, x: x, y: y, w: 40, h: 20, layer: layer)
        let snap = ElementSnapshot(
            role: "AXButton", name: title, frame: [Double(x), Double(y), 40, 20], enabled: enabled, pid: 1)
        return ElementEntry(
            info: info, actionable: true, snapshot: snap,
            ref: AXNode.application(pid: ProcessInfo.processInfo.processIdentifier))
    }

    func withPrivateApp<T>(_ bundle: String, _ body: () throws -> T) rethrows -> T {
        let defaults = UserDefaults.standard
        let old = defaults.string(forKey: ScreenStreamer.privateAppKey)
        defaults.set(bundle, forKey: ScreenStreamer.privateAppKey)
        defer {
            if let old {
                defaults.set(old, forKey: ScreenStreamer.privateAppKey)
            } else {
                defaults.removeObject(forKey: ScreenStreamer.privateAppKey)
            }
        }
        return try body()
    }

    // MARK: - Wire shapes

    func testAXQueryPayloadDecoding() throws {
        let withApp = try XCTUnwrap(AXQuery(payload: ["query_id": "q1", "app": "com.example.Notes"]))
        XCTAssertEqual(withApp.queryID, "q1")
        XCTAssertEqual(withApp.app, "com.example.Notes")
        let bare = try XCTUnwrap(AXQuery(payload: ["query_id": "q2"]))
        XCTAssertEqual(bare.queryID, "q2")
        XCTAssertNil(bare.app)
        let nullApp = try XCTUnwrap(AXQuery(payload: ["query_id": "q3", "app": NSNull()]))
        XCTAssertNil(nullApp.app)
        XCTAssertNil(AXQuery(payload: ["app": "com.example.Notes"]))  // no query id
        XCTAssertNil(AXQuery(payload: ["query_id": ""]))  // empty id
    }

    func testAXElementInfoWireOmitsNilFieldsAndKeepsSetFields() {
        let full = AXElementInfo(
            role: "AXButton", title: "Send", label: "Send it", placeholder: "p", id: "send-btn", value: "v",
            x: 1, y: 2, w: 3, h: 4, n: 5, enabled: false, help: "Send the message",
            ancestor: "Compose", dialog: "Delete?", layer: "dialog")
        let wire = full.wire
        XCTAssertEqual(
            Set(wire.keys),
            [
                "n", "role", "title", "label", "placeholder", "id", "value", "enabled", "help", "ancestor",
                "dialog", "layer", "x", "y", "w", "h",
            ])
        XCTAssertEqual(wire["n"] as? Int, 5)
        XCTAssertEqual(wire["enabled"] as? Bool, false)  // disabled is explicit false
        XCTAssertEqual(wire["layer"] as? String, "dialog")
        XCTAssertEqual(wire["dialog"] as? String, "Delete?")
        XCTAssertEqual(wire["x"] as? Int, 1)
        XCTAssertEqual(wire["h"] as? Int, 4)

        let minimal = AXElementInfo(role: "AXStaticText", x: 0, y: 0, w: 1, h: 1)
        XCTAssertEqual(Set(minimal.wire.keys), ["role", "x", "y", "w", "h"])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(minimal.wire))
    }

    func testAXElementsWireCarriesElementsOnlyOnANewTable() throws {
        let info = AXElementInfo(role: "AXButton", title: "Send", x: 10, y: 20, w: 30, h: 40, n: 1)
        let fresh = AXElements(table: "e1", frameSeq: 7, frame: [1280, 831], elements: [info], truncated: true)
        XCTAssertEqual(Set(fresh.wire.keys), ["table", "frame_seq", "frame", "elements", "truncated"])
        let data = try JSONSerialization.data(withJSONObject: fresh.wire)
        let back = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(back["table"] as? String, "e1")
        XCTAssertEqual(back["frame_seq"] as? Int, 7)
        XCTAssertEqual((back["frame"] as? [NSNumber])?.map(\.intValue), [1280, 831])
        XCTAssertEqual(back["truncated"] as? Bool, true)
        let elements = try XCTUnwrap(back["elements"] as? [[String: Any]])
        XCTAssertEqual(elements.count, 1)
        XCTAssertEqual(elements[0]["n"] as? Int, 1)
        XCTAssertEqual(elements[0]["role"] as? String, "AXButton")
        XCTAssertEqual(elements[0]["title"] as? String, "Send")

        let unchanged = AXElements(table: "e1", frameSeq: 8, frame: [1280, 831], elements: nil, unchanged: true)
        XCTAssertEqual(Set(unchanged.wire.keys), ["table", "frame_seq", "frame", "unchanged"])
        XCTAssertNil(unchanged.wire["elements"])
        XCTAssertNil(unchanged.wire["truncated"])

        let noTruncation = AXElements(table: "e1", frameSeq: 1, frame: [10, 20], elements: [info], truncated: false)
        XCTAssertEqual(Set(noTruncation.wire.keys), ["table", "frame_seq", "frame", "elements"])
        XCTAssertNil(noTruncation.wire["unchanged"])
    }

    func testAXResultWireAlwaysCarriesAppAndOptionalWindowsAndFrame() throws {
        let info = AXElementInfo(role: "AXTextField", label: "Search", x: 1, y: 2, w: 3, h: 4)
        let result = AXResult(
            queryID: "q1", app: nil, elements: [info], windows: [[10, 20, 300, 400]], frame: [1280, 831])
        let wire = result.wire
        XCTAssertTrue(wire["app"] is NSNull)
        XCTAssertEqual(Set(wire.keys), ["query_id", "app", "elements", "windows", "frame"])
        let back = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: wire)) as? [String: Any])
        XCTAssertTrue(back["app"] is NSNull)  // "app": null, never a missing key
        XCTAssertEqual(back["query_id"] as? String, "q1")
        XCTAssertEqual((back["frame"] as? [NSNumber])?.map(\.intValue), [1280, 831])
        let wins = try XCTUnwrap(back["windows"] as? [[NSNumber]])
        XCTAssertEqual(wins.map { $0.map(\.intValue) }, [[10, 20, 300, 400]])
        XCTAssertEqual((back["elements"] as? [[String: Any]])?.count, 1)

        let named = AXResult(queryID: "q2", app: "Notes", elements: [])
        XCTAssertEqual(named.wire["app"] as? String, "Notes")
        XCTAssertEqual(Set(named.wire.keys), ["query_id", "app", "elements"])
        XCTAssertNil(named.wire["windows"])
        XCTAssertNil(named.wire["frame"])
    }

    // MARK: - Window rects for ax.result

    func testFrameRectsClipsScalesAndRoundsWindows() {
        let m = mapping(shotW: 1000, shotH: 1000)
        let rects = AXSearch.frameRects(
            windows: [
                (x: 100, y: 50, w: 200, h: 100),
                (x: -10, y: -10, w: 50, h: 50),  // clipped to the top-left corner
                (x: 950, y: 950, w: 200, h: 200),  // clipped to the bottom-right corner
                (x: 2000, y: 2000, w: 10, h: 10),  // fully off screen: dropped
                (x: 10.4, y: 20.6, w: 30.4, h: 10.4),  // rounded outward
            ],
            mapping: m)
        XCTAssertEqual(rects, [[100, 50, 200, 100], [0, 0, 40, 40], [950, 950, 50, 50], [10, 20, 31, 11]])
    }

    func testFrameRectsMapsASecondaryDisplayOffset() {
        let display = DisplayGeometry(id: 2, x: 1512, y: 0, widthPt: 1920, heightPt: 1080, scale: 1)
        let m = Mapping(shotW: 1280, shotH: 720, display: display)
        let rects = AXSearch.frameRects(
            windows: [
                (x: 1512, y: 0, w: 1920, h: 1080),
                (x: 0, y: 0, w: 1512, h: 1080),  // the primary display: not in this mapping
            ],
            mapping: m)
        XCTAssertEqual(rects, [[0, 0, 1280, 720]])
        XCTAssertTrue(AXSearch.windowRects(of: nil, mapping: m).isEmpty)
        XCTAssertTrue(AXSearch.windowRects(of: nil, mapping: nil).isEmpty)
    }

    // MARK: - Table ids, unchanged, cap 150, truncated

    func testElementTablePusherCapsAt150AndFlagsTruncated() throws {
        XCTAssertEqual(ElementTablePusher<Int>.limit, 150)
        XCTAssertEqual(ElementOrdering.defaultLimit, 150)
        let pusher = ElementTablePusher<Int>(
            read: { _, _ in ([], false) }, send: { _ in }, work: { $0() }, deliver: { $0() })
        let many = (0..<160).map { entry("B\($0)", x: $0, y: $0 * 10) }
        let payload = pusher.record(entries: many, truncated: false, frameSeq: 5, frame: [1000, 1000])
        XCTAssertEqual(payload.table, "e1")
        XCTAssertEqual(payload.frameSeq, 5)
        XCTAssertEqual(payload.frame, [1000, 1000])
        XCTAssertNil(payload.unchanged)
        XCTAssertEqual(payload.truncated, true)
        let elements = try XCTUnwrap(payload.elements)
        XCTAssertEqual(elements.count, 150)
        XCTAssertEqual(elements.map { $0.n ?? -1 }, Array(1...150))
        XCTAssertEqual(elements.first?.title, "B0")
        XCTAssertEqual(elements.last?.title, "B149")

        let few = (0..<149).map { entry("B\($0)", x: $0, y: $0 * 10) }
        let second = ElementTablePusher<Int>(
            read: { _, _ in ([], false) }, send: { _ in }, work: { $0() }, deliver: { $0() })
            .record(entries: few, truncated: false, frameSeq: 1, frame: [1000, 1000])
        XCTAssertEqual(second.elements?.count, 149)
        XCTAssertNil(second.truncated)
    }

    func testElementTablePusherReusesTheTableIDWithUnchanged() throws {
        let pusher = ElementTablePusher<Int>(
            read: { _, _ in ([], false) }, send: { _ in }, work: { $0() }, deliver: { $0() })
        let a = [entry("Send", x: 10, y: 10), entry("Cancel", x: 80, y: 10)]
        let first = pusher.record(entries: a, truncated: false, frameSeq: 1, frame: [1000, 1000])
        XCTAssertEqual(first.table, "e1")
        XCTAssertEqual(first.elements?.count, 2)
        XCTAssertNil(first.unchanged)
        XCTAssertEqual(pusher.lastTableID, "e1")

        // Same elements, same frame size: same id, unchanged note, no elements.
        let same = pusher.record(entries: a, truncated: false, frameSeq: 2, frame: [1000, 1000])
        XCTAssertEqual(same.table, "e1")
        XCTAssertEqual(same.frameSeq, 2)
        XCTAssertEqual(same.frame, [1000, 1000])
        XCTAssertEqual(same.unchanged, true)
        XCTAssertNil(same.elements)
        XCTAssertNil(same.truncated)

        // Same elements, new frame size: a new table (coordinates are per frame).
        let resized = pusher.record(entries: a, truncated: false, frameSeq: 3, frame: [800, 600])
        XCTAssertEqual(resized.table, "e2")
        XCTAssertEqual(resized.elements?.count, 2)
        XCTAssertNil(resized.unchanged)
        XCTAssertEqual(resized.frame, [800, 600])

        // Changed set: another new id with the new elements.
        let changed = [entry("Send", x: 10, y: 10), entry("Delete", x: 160, y: 10)]
        let next = pusher.record(entries: changed, truncated: false, frameSeq: 4, frame: [800, 600])
        XCTAssertEqual(next.table, "e3")
        XCTAssertEqual(next.elements?.map(\.title), ["Send", "Delete"])
        XCTAssertNil(next.unchanged)
    }

    func testElementTablePusherForwardsReaderTruncationOnFullTablesOnly() {
        let pusher = ElementTablePusher<Int>(
            read: { _, _ in ([], false) }, send: { _ in }, work: { $0() }, deliver: { $0() })
        let a = [entry("Send", x: 10, y: 10)]
        let cut = pusher.record(entries: a, truncated: true, frameSeq: 1, frame: [1000, 1000])
        XCTAssertEqual(cut.truncated, true)
        let same = pusher.record(entries: a, truncated: true, frameSeq: 2, frame: [1000, 1000])
        XCTAssertEqual(same.unchanged, true)
        XCTAssertNil(same.elements)
        XCTAssertNil(same.truncated)  // the flag rides only on full tables
    }

    func testElementTablePusherResetForgetsTheLastTable() throws {
        let pusher = ElementTablePusher<Int>(
            read: { _, _ in ([], false) }, send: { _ in }, work: { $0() }, deliver: { $0() })
        let a = [entry("Send", x: 10, y: 10)]
        XCTAssertEqual(pusher.record(entries: a, truncated: false, frameSeq: 1, frame: [1000, 1000]).table, "e1")
        XCTAssertEqual(
            pusher.record(entries: a, truncated: false, frameSeq: 2, frame: [1000, 1000]).unchanged, true)
        pusher.reset()
        XCTAssertNil(pusher.lastTableID)
        // After a fresh session the same table is published in full with a new id.
        let after = pusher.record(entries: a, truncated: false, frameSeq: 3, frame: [1000, 1000])
        XCTAssertEqual(after.table, "e2")
        XCTAssertNotNil(after.elements)
        XCTAssertNil(after.unchanged)
    }

    // MARK: - One read at a time, newest frame wins

    func testElementTablePusherReadsOneAtATimeAndNewestPendingWins() throws {
        var jobs: [() -> Void] = []
        var reads: [(target: String?, shotW: Int)] = []
        var sent: [AXElements] = []
        let entries = [entry("Send", x: 10, y: 10)]
        let pusher = ElementTablePusher<Int>(
            read: { target, m in
                reads.append((target, m.shotW))
                return (entries, false)
            },
            send: { sent.append($0) },
            work: { jobs.append($0) },
            deliver: { $0() })

        pusher.frameSent(seq: 1, mapping: mapping(shotW: 1001), target: "app1")
        XCTAssertEqual(jobs.count, 1)
        XCTAssertTrue(reads.isEmpty, "the read runs on the work queue, not inline")

        // While frame 1 is reading, frames 2 and 3 arrive: only the newest waits.
        pusher.frameSent(seq: 2, mapping: mapping(shotW: 1002), target: "app2")
        pusher.frameSent(seq: 3, mapping: mapping(shotW: 1003), target: "app3")
        XCTAssertEqual(jobs.count, 1)
        XCTAssertTrue(reads.isEmpty)

        jobs[0]()
        XCTAssertEqual(reads.map(\.target), ["app1"])
        XCTAssertEqual(reads.map(\.shotW), [1001])
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent[0].table, "e1")
        XCTAssertEqual(sent[0].frameSeq, 1)
        XCTAssertEqual(sent[0].elements?.count, 1)
        // The waiting frame (3, not 2) started its read as soon as 1 finished.
        XCTAssertEqual(jobs.count, 2)
        XCTAssertEqual(reads.count, 1)

        jobs[1]()
        XCTAssertEqual(reads.map(\.target), ["app1", "app3"])
        XCTAssertEqual(reads.map(\.shotW), [1001, 1003])
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[1].frameSeq, 3)
        XCTAssertEqual(sent[1].table, "e2")  // frame size changed: a new table
        XCTAssertEqual(sent[1].frame, [1003, 1000])
        XCTAssertNotNil(sent[1].elements)
        XCTAssertNil(sent[1].unchanged)
    }

    func testElementTablePusherDropsAnInFlightReadAcrossReset() {
        var jobs: [() -> Void] = []
        var reads = 0
        var sent: [AXElements] = []
        let entries = [entry("Send", x: 10, y: 10)]
        let pusher = ElementTablePusher<Int>(
            read: { _, _ in
                reads += 1
                return (entries, false)
            },
            send: { sent.append($0) },
            work: { jobs.append($0) },
            deliver: { $0() })

        pusher.frameSent(seq: 1, mapping: mapping(), target: nil)
        XCTAssertEqual(jobs.count, 1)
        pusher.reset()  // the socket closed / a new session started
        jobs[0]()  // the old read finishes after the reset: discarded
        XCTAssertEqual(reads, 1)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertNil(pusher.lastTableID)

        pusher.frameSent(seq: 2, mapping: mapping(), target: nil)
        XCTAssertEqual(jobs.count, 2)
        jobs[1]()
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent[0].table, "e1")
        XCTAssertEqual(sent[0].frameSeq, 2)
        XCTAssertNotNil(sent[0].elements)
        XCTAssertNil(sent[0].unchanged)
    }

    // MARK: - Session gate

    func testAllowsElementPushNeedsAConnectedActingSession() {
        let app = "com.example.Target"
        XCTAssertFalse(
            BrainModel.allowsElementPush(connected: false, sessionId: "s", actingMode: "drive", target: app))
        XCTAssertFalse(
            BrainModel.allowsElementPush(connected: true, sessionId: nil, actingMode: "drive", target: app))
        XCTAssertFalse(
            BrainModel.allowsElementPush(connected: true, sessionId: "", actingMode: "drive", target: app))
        XCTAssertFalse(
            BrainModel.allowsElementPush(connected: true, sessionId: "s", actingMode: "dry-run", target: app))
        XCTAssertFalse(
            BrainModel.allowsElementPush(connected: true, sessionId: "s", actingMode: "guide", target: app))
        // The spec allows ax.elements only from a client bound to one target app.
        XCTAssertFalse(
            BrainModel.allowsElementPush(connected: true, sessionId: "s", actingMode: "drive", target: nil))
        XCTAssertFalse(
            BrainModel.allowsElementPush(connected: true, sessionId: "s", actingMode: "drive", target: "  "))
        XCTAssertTrue(
            BrainModel.allowsElementPush(connected: true, sessionId: "s", actingMode: "background", target: app))
        XCTAssertTrue(
            BrainModel.allowsElementPush(connected: true, sessionId: "s", actingMode: "drive", target: app))
    }

    func testBrainModelDoesNotWalkAXWithoutALiveActingSession() {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        let model = BrainModel()
        let originalMode = model.mode
        defer { model.mode = originalMode }
        model.mode = "drive"
        var reads = 0
        model.readElementTable = { _, _ in
            reads += 1
            return ([self.axEntry("Send")], false)
        }
        model.elementWork = { $0() }
        model.elementDeliver = { $0() }
        var sent: [(type: String, data: [String: Any])] = []
        model.onSend = { sent.append(($0, $1)) }

        // No socket, no session.created: the default gate says no.
        model.pushElementTable(seq: 1, mapping: mapping())
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(sent.isEmpty)

        // A replaced gate simulates the live acting session; the same call
        // then reads and sends.
        model.elementPushGate = { true }
        model.pushElementTable(seq: 1, mapping: mapping())
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(sent.map(\.type), ["ax.elements"])
        XCTAssertEqual(sent.first?.data["table"] as? String, "e1")
        XCTAssertEqual(sent.first?.data["frame_seq"] as? Int, 1)
    }

    func testBrainModelPushStaysOffWhenTheGateIsClosed() {
        let model = BrainModel()
        model.elementPushGate = { false }
        var reads = 0
        model.readElementTable = { _, _ in
            reads += 1
            return ([self.axEntry("Send")], false)
        }
        model.elementWork = { $0() }
        model.elementDeliver = { $0() }
        var sent: [(type: String, data: [String: Any])] = []
        model.onSend = { sent.append(($0, $1)) }
        model.pushElementTable(seq: 1, mapping: mapping())
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(sent.isEmpty)
    }

    // MARK: - BrainModel: ax.elements push

    func testBrainModelPushesAXElementsWithTableIDsUnchangedAndTruncated() throws {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        try withPrivateApp("") {
            let model = BrainModel()
            model.elementPushGate = { true }
            var reads: [(target: String?, shotW: Int)] = []
            var entries = [axEntry("Send", x: 10, y: 10, layer: "dialog"), axEntry("Cancel", x: 80, y: 10, enabled: false)]
            var truncated = false
            model.readElementTable = { target, m in
                reads.append((target, m?.shotW ?? -1))
                return (entries, truncated)
            }
            model.elementWork = { $0() }
            model.elementDeliver = { $0() }
            var sent: [(type: String, data: [String: Any])] = []
            model.onSend = { sent.append(($0, $1)) }

            // Frame 1: full table e1, numbered, layer/disabled fields kept.
            model.pushElementTable(seq: 1, mapping: mapping())
            XCTAssertEqual(reads.count, 1)
            XCTAssertNil(reads[0].target)  // no private target: frontmost app
            XCTAssertEqual(reads[0].shotW, 1000)
            XCTAssertEqual(sent.count, 1)
            XCTAssertEqual(sent[0].type, "ax.elements")
            let first = sent[0].data
            XCTAssertEqual(first["table"] as? String, "e1")
            XCTAssertEqual(first["frame_seq"] as? Int, 1)
            XCTAssertEqual((first["frame"] as? [NSNumber])?.map(\.intValue), [1000, 1000])
            XCTAssertNil(first["unchanged"])
            XCTAssertNil(first["truncated"])
            let elements = try XCTUnwrap(first["elements"] as? [[String: Any]])
            XCTAssertEqual(elements.count, 2)
            XCTAssertEqual(elements.compactMap { $0["n"] as? Int }, [1, 2])
            XCTAssertEqual(elements[0]["role"] as? String, "AXButton")
            XCTAssertEqual(elements[0]["title"] as? String, "Send")
            XCTAssertEqual(elements[0]["layer"] as? String, "dialog")
            XCTAssertEqual(elements[0]["x"] as? Int, 10)
            XCTAssertEqual(elements[0]["y"] as? Int, 10)
            XCTAssertEqual(elements[0]["w"] as? Int, 40)
            XCTAssertEqual(elements[0]["h"] as? Int, 20)
            XCTAssertNil(elements[0]["enabled"])  // enabled: omitted
            XCTAssertEqual(elements[1]["enabled"] as? Bool, false)  // disabled: explicit false

            // Frame 2, same table and frame size: same id, unchanged, no elements.
            model.pushElementTable(seq: 2, mapping: mapping())
            XCTAssertEqual(sent.count, 2)
            let second = sent[1].data
            XCTAssertEqual(second["table"] as? String, "e1")
            XCTAssertEqual(second["frame_seq"] as? Int, 2)
            XCTAssertEqual((second["frame"] as? [NSNumber])?.map(\.intValue), [1000, 1000])
            XCTAssertEqual(second["unchanged"] as? Bool, true)
            XCTAssertNil(second["elements"])
            XCTAssertNil(second["truncated"])

            // Frame 3, the table changed and the reader reported a cut: e2 full.
            entries = [axEntry("Save", x: 200, y: 300)]
            truncated = true
            model.pushElementTable(seq: 3, mapping: mapping())
            XCTAssertEqual(sent.count, 3)
            let third = sent[2].data
            XCTAssertEqual(third["table"] as? String, "e2")
            XCTAssertEqual(third["frame_seq"] as? Int, 3)
            XCTAssertEqual(third["truncated"] as? Bool, true)
            XCTAssertNil(third["unchanged"])
            let changed = try XCTUnwrap(third["elements"] as? [[String: Any]])
            XCTAssertEqual(changed.count, 1)
            XCTAssertEqual(changed[0]["title"] as? String, "Save")
            XCTAssertEqual(changed[0]["n"] as? Int, 1)
        }
    }

    func testBrainModelElementTargetFollowsPrivateMode() {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        let model = BrainModel()
        model.elementPushGate = { true }
        var targets: [String?] = []
        model.readElementTable = { target, _ in
            targets.append(target)
            return ([self.axEntry("Send")], false)
        }
        model.elementWork = { $0() }
        model.elementDeliver = { $0() }
        model.onSend = { _, _ in }

        withPrivateApp("") { model.pushElementTable(seq: 1, mapping: mapping()) }
        withPrivateApp("  com.example.Target \n") { model.pushElementTable(seq: 2, mapping: mapping()) }
        XCTAssertEqual(targets.count, 2)
        XCTAssertNil(targets[0])
        XCTAssertEqual(targets[1], "com.example.Target")
    }

    func testBrainModelBrainReportedFrameDoesNotPushElements() {
        let model = BrainModel()
        model.elementPushGate = { true }
        var reads = 0
        model.readElementTable = { _, _ in
            reads += 1
            return ([self.axEntry("Send")], false)
        }
        model.elementWork = { $0() }
        model.elementDeliver = { $0() }
        var sent: [(type: String, data: [String: Any])] = []
        model.onSend = { sent.append(($0, $1)) }

        // A `frame` event is the brain's own screenshot, not a frame the app
        // sent; `ax.elements` rides only on `sendFrame` (the change-gated path).
        model.handle(envelope("frame", ["turn": 1, "width": 1000, "height": 1000, "source": "brain"]))
        XCTAssertEqual(reads, 0)
        XCTAssertFalse(sent.contains { $0.type == "ax.elements" })
    }

    // MARK: - BrainModel: ax.query -> ax.result

    func testBrainModelAnswersAXQueryWithInjectedReader() throws {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        try withPrivateApp("com.example.Notes") {
            let model = BrainModel()
            var targets: [String?] = []
            var answer: (app: String?, elements: [AXElementInfo], windows: [[Int]]) = (
                "Notes",
                [AXElementInfo(role: "AXTextField", label: "Search", x: 5, y: 6, w: 70, h: 20)],
                [[10, 20, 300, 400]]
            )
            model.readElementQuery = { target, _ in
                targets.append(target)
                return answer
            }
            model.elementWork = { $0() }
            model.elementDeliver = { $0() }
            var sent: [(type: String, data: [String: Any])] = []
            model.onSend = { sent.append(($0, $1)) }

            let hasDisplays = !FrameMapping.displays().isEmpty
            model.handle(envelope("frame", ["turn": 1, "width": 1000, "height": 1000, "source": "client"]))
            model.handle(envelope("ax.query", ["query_id": "q1", "app": "com.example.Notes"]))

            XCTAssertEqual(targets, ["com.example.Notes"])  // the private target app
            XCTAssertEqual(sent.count, 1)
            XCTAssertEqual(sent[0].type, "ax.result")
            let result = sent[0].data
            XCTAssertEqual(result["query_id"] as? String, "q1")
            XCTAssertEqual(result["app"] as? String, "Notes")
            let elements = try XCTUnwrap(result["elements"] as? [[String: Any]])
            XCTAssertEqual(elements.count, 1)
            XCTAssertEqual(elements[0]["role"] as? String, "AXTextField")
            XCTAssertEqual(elements[0]["label"] as? String, "Search")
            XCTAssertEqual(elements[0]["x"] as? Int, 5)
            XCTAssertNil(elements[0]["n"])  // query results carry no table numbers
            let wins = try XCTUnwrap(result["windows"] as? [[NSNumber]])
            XCTAssertEqual(wins.map { $0.map(\.intValue) }, [[10, 20, 300, 400]])
            if hasDisplays {
                XCTAssertEqual((result["frame"] as? [NSNumber])?.map(\.intValue), [1000, 1000])
            } else {
                XCTAssertNil(result["frame"])
            }

            // No `app` in the query: the private target answers.
            model.handle(envelope("ax.query", ["query_id": "q2"]))
            XCTAssertEqual(targets.count, 2)
            XCTAssertEqual(targets[1], "com.example.Notes")
            XCTAssertEqual(sent.last?.type, "ax.result")
            XCTAssertEqual(sent.last?.data["query_id"] as? String, "q2")

            // The reader could not name the app: `app` is explicit null.
            answer = (nil, [], [])
            model.handle(envelope("ax.query", ["query_id": "q3"]))
            let nullApp = try XCTUnwrap(sent.last?.data)
            XCTAssertEqual(nullApp["query_id"] as? String, "q3")
            XCTAssertTrue(nullApp["app"] is NSNull)
            XCTAssertEqual((nullApp["elements"] as? [[String: Any]])?.count, 0)
            XCTAssertEqual((nullApp["windows"] as? [[NSNumber]])?.count, 0)

            // A query without an id is dropped: no read, no answer.
            let before = (sent.count, targets.count)
            model.handle(envelope("ax.query", ["app": "com.example.Notes"]))
            XCTAssertEqual(sent.count, before.0)
            XCTAssertEqual(targets.count, before.1)
        }
    }

    func testBrainModelAnswersAXQueryAboutThePrivateTargetOnly() {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        withPrivateApp("com.example.Target") {
            let model = BrainModel()
            var targets: [String?] = []
            model.readElementQuery = { target, _ in
                targets.append(target)
                return ("Target", [], [])
            }
            model.elementWork = { $0() }
            model.elementDeliver = { $0() }
            var sent: [(type: String, data: [String: Any])] = []
            model.onSend = { sent.append(($0, $1)) }

            // A private session answers about its target; the query's own
            // app is ignored in favour of the selected target.
            model.handle(envelope("ax.query", ["query_id": "q1", "app": "com.example.Other"]))
            XCTAssertEqual(targets, ["com.example.Target"])
            XCTAssertEqual(sent.map(\.type), ["ax.result"])
            XCTAssertEqual(sent.first?.data["query_id"] as? String, "q1")
            XCTAssertEqual(sent.first?.data["app"] as? String, "Target")
        }
    }

    func testBrainModelAnswersAXQueryOnlyForThePrivateTarget() {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        withPrivateApp("") {
            let model = BrainModel()
            let originalMode = model.mode
            defer { model.mode = originalMode }
            model.mode = "dry-run"
            var reads = 0
            model.readElementQuery = { _, _ in
                reads += 1
                return ("Finder", [], [])
            }
            model.elementWork = { $0() }
            model.elementDeliver = { $0() }
            var sent: [(type: String, data: [String: Any])] = []
            model.onSend = { sent.append(($0, $1)) }
            // No private target: `ax.query` must not read the server-named app
            // (nor the frontmost app) — no read, no answer.
            model.handle(envelope("ax.query", ["query_id": "q1", "app": "com.example.Other"]))
            model.handle(envelope("ax.query", ["query_id": "q2"]))
            XCTAssertEqual(reads, 0)
            XCTAssertTrue(sent.isEmpty)
        }
        withPrivateApp("com.example.Target") {
            let model = BrainModel()
            let originalMode = model.mode
            defer { model.mode = originalMode }
            model.mode = "dry-run"
            var reads = 0
            model.readElementQuery = { target, _ in
                reads += 1
                XCTAssertEqual(target, "com.example.Target")
                return ("Target", [], [])
            }
            model.elementWork = { $0() }
            model.elementDeliver = { $0() }
            var sent: [(type: String, data: [String: Any])] = []
            model.onSend = { sent.append(($0, $1)) }
            // A private target answers in every mode (the `ax.elements` push
            // is the one gated on an acting session).
            model.handle(envelope("ax.query", ["query_id": "q1"]))
            XCTAssertEqual(reads, 1)
            XCTAssertEqual(sent.map(\.type), ["ax.result"])
        }
    }
}

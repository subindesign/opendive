import Foundation

// MARK: - Element-table protocol wires (`ax.elements`, `ax.query`, `ax.result`)

/// `ax.query` (brain -> client): read the target app's element table now.
public struct AXQuery: Equatable, Sendable {
    public var queryID: String
    public var app: String?

    public init(queryID: String, app: String? = nil) {
        self.queryID = queryID
        self.app = app
    }

    /// Parse the `ax.query` data object. Nil when `query_id` is missing or
    /// empty (an unanswerable query is dropped rather than answered blank).
    public init?(payload: [String: Any]) {
        guard let id = payload["query_id"] as? String, !id.isEmpty else { return nil }
        self.init(queryID: id, app: payload["app"] as? String)
    }
}

/// One `AXElementInfo` as the wire object: required `role`, `x`, `y`, `w`,
/// `h`. Optional keys are omitted when nil.
extension AXElementInfo {
    public var wire: [String: Any] {
        var d: [String: Any] = ["role": role, "x": x, "y": y, "w": w, "h": h]
        if let n { d["n"] = n }
        if let title { d["title"] = title }
        if let label { d["label"] = label }
        if let placeholder { d["placeholder"] = placeholder }
        if let id { d["id"] = id }
        if let value { d["value"] = value }
        if let enabled { d["enabled"] = enabled }
        if let help { d["help"] = help }
        if let ancestor { d["ancestor"] = ancestor }
        if let dialog { d["dialog"] = dialog }
        if let layer { d["layer"] = layer }
        return d
    }
}

/// `ax.elements`: the target app's numbered element table, pushed after the
/// frame it was read for. `unchanged: true` (no `elements`) says table
/// `table` still holds for frame `frame_seq`.
public struct AXElements: Equatable, Sendable {
    public var table: String
    public var frameSeq: Int
    public var frame: [Int]
    public var elements: [AXElementInfo]?
    public var truncated: Bool?
    public var unchanged: Bool?

    public init(table: String, frameSeq: Int, frame: [Int], elements: [AXElementInfo]?, truncated: Bool? = nil, unchanged: Bool? = nil) {
        self.table = table
        self.frameSeq = frameSeq
        self.frame = frame
        self.elements = elements
        self.truncated = truncated
        self.unchanged = unchanged
    }

    /// The `ax.elements` data object: `elements` only on a new table,
    /// `truncated` and `unchanged` only when true.
    public var wire: [String: Any] {
        var d: [String: Any] = ["table": table, "frame_seq": frameSeq, "frame": frame]
        if let elements { d["elements"] = elements.map(\.wire) }
        if truncated == true { d["truncated"] = true }
        if unchanged == true { d["unchanged"] = true }
        return d
    }
}

/// `ax.result`: the answer to one `ax.query`.
public struct AXResult: Equatable, Sendable {
    public var queryID: String
    public var app: String?
    public var elements: [AXElementInfo]
    /// The app's on-screen window rectangles `[x, y, w, h]` in frame pixels.
    public var windows: [[Int]]?
    /// `[width, height]` of the frame these pixel coordinates belong to.
    public var frame: [Int]?

    public init(queryID: String, app: String?, elements: [AXElementInfo], windows: [[Int]]? = nil, frame: [Int]? = nil) {
        self.queryID = queryID
        self.app = app
        self.elements = elements
        self.windows = windows
        self.frame = frame
    }

    /// The `ax.result` data object: `app` is always present (`null` when the
    /// app could not be read), `windows`/`frame` only when known.
    public var wire: [String: Any] {
        var d: [String: Any] = ["query_id": queryID, "app": app ?? NSNull(), "elements": elements.map(\.wire)]
        if let windows { d["windows"] = windows }
        if let frame { d["frame"] = frame }
        return d
    }
}

// MARK: - Element table pusher

/// Pushes the target app's numbered element table (`ax.elements`) after
/// frames the app sent to the brain. Scheduling rules:
///
/// - same elements and same frame size as the last table -> the same table
///   id with `unchanged: true` (no `elements`); else a new id with the
///   numbered elements (`n` 1...) and `truncated: true` when any were cut;
/// - at most `ElementOrdering.defaultLimit` (150) elements per table;
/// - one AX read at a time; while a read runs only the newest frame waits
///   and goes next when the read finishes.
///
/// The caller decides when a walk is allowed (BrainModel: a connected live
/// session in an acting mode, only after a frame that passed the streamer's
/// change gate). Everything is injected — `read`, `send`, `work`, `deliver`
/// — so tests run offline with no Accessibility access.
public final class ElementTablePusher<Ref> {
    public typealias Read = (String?, Mapping) -> (entries: [ElementEntry<Ref>], truncated: Bool)
    public typealias Send = (AXElements) -> Void
    public typealias Run = (@escaping () -> Void) -> Void

    public static var limit: Int { ElementOrdering.defaultLimit }

    private let read: Read
    private let send: Send
    private let work: Run
    private let deliver: Run
    private var store = ElementTableStore<Ref>()
    private var last: (id: String, entries: [ElementEntry<Ref>], size: [Int])?
    private var reading = false
    private var pending: (seq: Int, mapping: Mapping, target: String?)?
    private var generation = 0

    public init(read: @escaping Read, send: @escaping Send, work: @escaping Run, deliver: @escaping Run) {
        self.read = read
        self.send = send
        self.work = work
        self.deliver = deliver
    }

    /// A frame with sequence `seq`, frame size and screen mapping `mapping`
    /// went to the brain: read `target`'s table (nil = the frontmost app)
    /// off the main thread and publish it. Call on the main thread; the
    /// publication runs on the delivery queue (main in production).
    public func frameSent(seq: Int, mapping: Mapping, target: String?) {
        if reading {
            pending = (seq, mapping, target)  // newest frame replaces an older wait
            return
        }
        reading = true
        launch(seq: seq, mapping: mapping, target: target)
    }

    private func launch(seq: Int, mapping: Mapping, target: String?) {
        let read = self.read
        let deliver = self.deliver
        let gen = generation
        work { [weak self] in
            guard let self else { return }
            let (entries, truncated) = read(target, mapping)
            deliver { [weak self] in
                guard let self, gen == self.generation else { return }
                self.reading = false
                let payload = self.record(
                    entries: entries, truncated: truncated, frameSeq: seq,
                    frame: [mapping.shotW, mapping.shotH])
                self.send(payload)
                if let next = self.pending {
                    self.pending = nil
                    self.frameSent(seq: next.seq, mapping: next.mapping, target: next.target)
                }
            }
        }
    }

    /// Build the `ax.elements` payload for one read table: same numbered
    /// elements and frame size as the last table -> the same id with
    /// `unchanged: true` and no elements (the truncated flag rides only on
    /// full tables). Otherwise send a new table id with the numbered
    /// elements (capped at 150, `truncated: true` when cut or the reader
    /// reported a cut).
    public func record(entries raw: [ElementEntry<Ref>], truncated: Bool, frameSeq: Int, frame: [Int]) -> AXElements {
        let (entries, cut) = ElementOrdering.numbered(raw, limit: Self.limit)
        if let last, last.size == frame, ElementOrdering.sameTable(last.entries, entries) {
            return AXElements(table: last.id, frameSeq: frameSeq, frame: frame, elements: nil, unchanged: true)
        }
        let id = store.add(entries)
        last = (id, entries, frame)
        return AXElements(
            table: id, frameSeq: frameSeq, frame: frame, elements: entries.map(\.info),
            truncated: (truncated || cut) ? true : nil)
    }

    /// A new connection/session (or a stop): drop the remembered table so the
    /// next read publishes a full table with a fresh id rather than an
    /// `unchanged` note for an id the brain may not hold. An in-flight read
    /// started before the reset is discarded when it finishes.
    public func reset() {
        generation += 1
        reading = false
        pending = nil
        store.removeAll()
        last = nil
    }

    /// The last published table id (tests / diagnostics).
    public var lastTableID: String? { last?.id }
}

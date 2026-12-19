import Foundation

/// One protocol v1 text frame: `{"v": 1, "type": "…", "data": {…}}`.
public struct Envelope: Equatable {
    public static let version = 1

    public let v: Int
    public let type: String
    public let data: [String: Any]

    public init(type: String, data: [String: Any] = [:], v: Int = Envelope.version) {
        self.v = v
        self.type = type
        self.data = data
    }

    /// Encode as one line of JSON (keys sorted so output is stable).
    public func encoded() -> String? {
        let object: [String: Any] = ["v": v, "type": type, "data": data]
        guard JSONSerialization.isValidJSONObject(object),
            let bytes = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
            let text = String(data: bytes, encoding: .utf8)
        else { return nil }
        return text
    }

    public static func encode(type: String, data: [String: Any] = [:]) -> String? {
        Envelope(type: type, data: data).encoded()
    }

    /// Decode one JSON envelope; nil when the text is not a valid v1 envelope.
    public static func decode(_ text: String) -> Envelope? {
        decode(Data(text.utf8))
    }

    public static func decode(_ data: Data) -> Envelope? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
            let dict = object as? [String: Any],
            let number = dict["v"] as? NSNumber,
            number.doubleValue == Double(version),
            let type = dict["type"] as? String, !type.isEmpty
        else { return nil }
        if let raw = dict["data"], !(raw is [String: Any]) { return nil }
        let payload = (dict["data"] as? [String: Any]) ?? [:]
        return Envelope(type: type, data: payload)
    }

    public static func == (lhs: Envelope, rhs: Envelope) -> Bool {
        lhs.v == rhs.v && lhs.type == rhs.type
            && (lhs.data as NSDictionary).isEqual(to: rhs.data)
    }
}

/// Element-table protocol event names (`ax.*`): the brain pushes `ax.query`,
/// the client pushes `ax.elements` after frames and answers `ax.result`.
extension Envelope {
    public static let axElements = "ax.elements"
    public static let axQuery = "ax.query"
    public static let axResult = "ax.result"
}

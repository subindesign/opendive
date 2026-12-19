import Foundation

/// The brain WebSocket URL: `ws://` / `wss://`, `/v1/session`, `?token=`.
public enum BrainURL {
    /// The local `opendive serve` default.
    public static let defaultBrain = "ws://127.0.0.1:8765"
    /// The protocol v1 session path.
    public static let sessionPath = "/v1/session"

    /// Hosts for which an unencrypted `ws://` connection is allowed: the
    /// local machine only. Anything else must use `wss://`.
    public static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]

    /// True for the loopback hosts `ws://` may dial.
    public static func isLoopback(_ host: String) -> Bool {
        let normalized = host
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        return loopbackHosts.contains(normalized)
    }

    /// `ws://host:port`, `wss://host:port` or a full session URL. Adds
    /// `/v1/session` when the path is empty or `/`; nil for any other scheme,
    /// and `ws://` is refused for any host but loopback (use `wss://`).
    public static func sessionURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            var components = URLComponents(string: trimmed),
            let scheme = components.scheme?.lowercased(), scheme == "ws" || scheme == "wss",
            let host = components.host, !host.isEmpty
        else { return nil }
        if scheme == "ws", !isLoopback(host) { return nil }
        if components.path.isEmpty || components.path == "/" {
            components.path = sessionPath
        }
        return components.url
    }

    /// Adds `?token=` when a token is given and the URL carries none yet.
    public static func withToken(_ url: URL, token: String?) -> URL {
        guard let token, !token.isEmpty,
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return url }
        let items = components.queryItems ?? []
        if items.contains(where: { $0.name == "token" }) { return url }
        components.queryItems = items + [URLQueryItem(name: "token", value: token)]
        return components.url ?? url
    }

    /// The full session URL for `--brain` + `--token`.
    public static func build(brain: String, token: String?) -> URL? {
        guard let url = sessionURL(brain) else { return nil }
        return withToken(url, token: token)
    }

    public static func buildString(brain: String, token: String?) -> String? {
        build(brain: brain, token: token)?.absoluteString
    }
}

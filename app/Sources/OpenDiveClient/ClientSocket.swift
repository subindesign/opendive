import ClientCore
import Foundation

/// A `URLSessionWebSocketTask` wrapper with async send/receive and a clean
/// way to tell "the peer closed the socket" from "the connection failed".
final class SocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var closeCode: URLSessionWebSocketTask.CloseCode?
    private var completedError: Error?

    func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?
    ) {
        lock.lock()
        closed = true
        self.closeCode = closeCode
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        if let error { completedError = error }
        lock.unlock()
    }

    var didClose: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    var closeReason: String? {
        lock.lock()
        defer { lock.unlock() }
        if let closeCode { return "server closed the socket (code \(closeCode.rawValue))" }
        if let completedError { return completedError.localizedDescription }
        return nil
    }
}

/// One WebSocket connection to the brain.
final class BrainSocket {
    private let delegate = SocketDelegate()
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(url: URL) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = 16 * 1024 * 1024
    }

    func connect() {
        task.resume()
    }

    func send(_ text: String) async throws {
        try await task.send(.string(text))
    }

    /// The next text frame, or nil when the server closed the socket.
    func receive() async throws -> String? {
        do {
            let message = try await task.receive()
            switch message {
            case .string(let text):
                return text
            case .data(let data):
                return String(data: data, encoding: .utf8)
            @unknown default:
                return nil
            }
        } catch {
            if delegate.didClose { return nil }
            throw error
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    var closeReason: String? { delegate.closeReason }
}

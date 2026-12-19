import ApplicationServices
import ClientCore
import Foundation

/// `opendive-client` — the headless macOS client for the OpenDive brain
/// (protocol v1). Commands: `doctor`, `connect`, `run`.
@main
struct OpenDiveClientMain {
    static func main() async {
        // Line-buffer stdout so events stream when piped (tests, logs).
        setvbuf(stdout, nil, _IOLBF, 0)

        let argv = Array(CommandLine.arguments.dropFirst())
        let command: ClientCommand
        do {
            command = try ClientArguments.parse(argv)
        } catch {
            fail(error.localizedDescription)
            fail("run `opendive-client --help` for usage")
            exit(2)
        }

        switch command {
        case .help:
            print(ClientArguments.usage)
            exit(0)
        case .doctor:
            doctor()
            exit(0)
        case .connect(let options):
            exit(await connect(options))
        case .run(let options, let task):
            exit(await run(options, task: task))
        }
    }

    // MARK: doctor

    static func doctor() {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let versionString = ProcessInfo.processInfo.operatingSystemVersionString
        print("macOS: \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) (\(versionString))")
        let trusted = AXIsProcessTrusted()
        print("accessibility: \(trusted ? "trusted" : "not trusted")")
        if let brain = ProcessInfo.processInfo.environment["OPENDIVE_BRAIN_URL"],
            !brain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            print("brain url: \(brain)")
        } else {
            print("brain url: (unset)")
        }
        print("version: \(ClientArguments.version)")
    }

    // MARK: connect

    static func connect(_ options: ClientOptions) async -> Int32 {
        guard let url = BrainURL.build(brain: options.brain, token: options.token) else {
            fail("invalid brain URL \(quoted(options.brain)) (use ws:// or wss://)")
            return 2
        }
        fail("connecting to \(url.absoluteString)")
        let socket = BrainSocket(url: url)
        socket.connect()
        do {
            try await sendSessionCreate(socket, options: options)
            while true {
                guard let line = try await socket.receive() else {
                    if let reason = socket.closeReason { fail(reason) }
                    socket.close()
                    return 0
                }
                printLine(line)
                if let envelope = Envelope.decode(line), envelope.type == "error" {
                    if let message = envelope.data["message"] as? String {
                        fail("brain error: \(message)")
                    }
                    socket.close()
                    return 1
                }
            }
        } catch {
            fail(error.localizedDescription)
            socket.close()
            return 1
        }
    }

    // MARK: run

    static func run(_ options: ClientOptions, task: String) async -> Int32 {
        guard let url = BrainURL.build(brain: options.brain, token: options.token) else {
            fail("invalid brain URL \(quoted(options.brain)) (use ws:// or wss://)")
            return 2
        }
        fail("connecting to \(url.absoluteString)")
        let socket = BrainSocket(url: url)
        socket.connect()
        var taskSent = false
        do {
            try await sendSessionCreate(socket, options: options)
            while true {
                guard let line = try await socket.receive() else {
                    fail("socket closed before run.finished")
                    socket.close()
                    return 1
                }
                printLine(line)
                guard let envelope = Envelope.decode(line) else { continue }
                switch envelope.type {
                case "session.created":
                    if !taskSent {
                        guard let text = Envelope.encode(
                            type: "input.text.append", data: ["text": task])
                        else {
                            fail("cannot encode input.text.append")
                            socket.close()
                            return 1
                        }
                        try await socket.send(text)
                        taskSent = true
                    }
                case "run.finished":
                    socket.close()
                    return 0
                case "error":
                    if let message = envelope.data["message"] as? String {
                        fail("brain error: \(message)")
                    }
                    socket.close()
                    return 1
                default:
                    break
                }
            }
        } catch {
            fail(error.localizedDescription)
            socket.close()
            return 1
        }
    }

    // MARK: helpers

    static func sendSessionCreate(_ socket: BrainSocket, options: ClientOptions) async throws {
        let data = options.sessionCreateData()
        guard let text = Envelope.encode(type: "session.create", data: data) else {
            throw ClientArgumentError("cannot encode session.create")
        }
        try await socket.send(text)
    }

    static func printLine(_ line: String) {
        print(line)
        fflush(stdout)
    }

    static func fail(_ message: String) {
        FileHandle.standardError.write(Data("opendive-client: \(message)\n".utf8))
    }

    static func quoted(_ text: String) -> String {
        "\"\(text)\""
    }
}

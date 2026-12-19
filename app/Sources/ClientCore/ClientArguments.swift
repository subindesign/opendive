import Foundation

/// Session modes from protocol v1 (`x-modes`).
public enum SessionMode: String, CaseIterable, Equatable {
    case dryRun = "dry-run"
    case guide
    case background
    case drive

    /// background and drive post input; dry-run and guide never act.
    public var isLive: Bool { self == .background || self == .drive }
}

/// Options shared by `connect` and `run`.
public struct ClientOptions: Equatable {
    public var brain: String
    public var token: String?
    public var mode: SessionMode
    public var app: String
    public var provider: String?
    public var consent: Bool

    public init(
        brain: String = BrainURL.defaultBrain,
        token: String? = nil,
        mode: SessionMode = .dryRun,
        app: String = ClientArguments.defaultApp,
        provider: String? = nil,
        consent: Bool = false
    ) {
        self.brain = brain
        self.token = token
        self.mode = mode
        self.app = app
        self.provider = provider
        self.consent = consent
    }

    /// The `data` object of `session.create`.
    public func sessionCreateData(version: String = ClientArguments.version) -> [String: Any] {
        var data: [String: Any] = [
            "app": app,
            "version": version,
            "mode": mode.rawValue,
        ]
        if let provider, !provider.isEmpty { data["provider"] = provider }
        if consent || mode.isLive { data["consent"] = true }
        return data
    }
}

/// What the command line asked for.
public enum ClientCommand: Equatable {
    case doctor
    case connect(ClientOptions)
    case run(ClientOptions, task: String)
    case help
}

public struct ClientArgumentError: Error, Equatable, LocalizedError {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// Command-line parsing for `opendive-client` (no side effects).
public enum ClientArguments {
    public static let defaultApp = "opendive-client"
    public static let version = "0.2.0"

    public static let usage = """
    opendive-client — headless macOS client for the OpenDive brain (protocol v1)

    USAGE:
      opendive-client doctor
      opendive-client connect --brain ws://host:port [options]
      opendive-client run --brain ws://host:port [options] "task text"

    COMMANDS:
      doctor    print macOS version, Accessibility trust, brain URL env, version
      connect   open a session and print every incoming event until close/Ctrl+C
      run       open a session, send the task, print events, exit 0 on run.finished

    OPTIONS:
      --brain URL       brain server URL, ws:// or wss:// (default ws://127.0.0.1:8765;
                        /v1/session is added when missing)
      --token T         ?token= for a server started with --token
      --mode MODE       dry-run (default) | guide | background | drive
      --app NAME        app name sent in session.create (default opendive-client)
      --provider SPEC   vendor:model sent in session.create (default: brain's own)
      --consent         consent to live input (live modes send consent: true anyway)
      -h, --help        show this help
    """

    /// Parse the arguments (without the program name).
    public static func parse(_ argv: [String]) throws -> ClientCommand {
        guard let first = argv.first else { return .help }
        if first == "-h" || first == "--help" || first == "help" { return .help }
        let rest = Array(argv.dropFirst())
        switch first {
        case "doctor":
            if !rest.isEmpty { throw ClientArgumentError("doctor takes no arguments") }
            return .doctor
        case "connect":
            let parsed: ParsedOptions
            do {
                parsed = try parseOptions(rest, allowTask: false)
            } catch is HelpRequested {
                return .help
            }
            if !parsed.positional.isEmpty {
                throw ClientArgumentError("connect: unexpected argument \(quoted(parsed.positional[0]))")
            }
            return .connect(parsed.options)
        case "run":
            let parsed: ParsedOptions
            do {
                parsed = try parseOptions(rest, allowTask: true)
            } catch is HelpRequested {
                return .help
            }
            var task = parsed.task ?? parsed.positional.joined(separator: " ")
            task = task.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !task.isEmpty else {
                throw ClientArgumentError("run needs a task, e.g. run --brain ws://127.0.0.1:8765 \"open Mail\"")
            }
            return .run(parsed.options, task: task)
        default:
            throw ClientArgumentError("unknown command \(quoted(first)) (try doctor, connect, run or help)")
        }
    }

    private struct ParsedOptions {
        var options = ClientOptions()
        var positional: [String] = []
        var task: String?
    }

    private static func parseOptions(_ argv: [String], allowTask: Bool) throws -> ParsedOptions {
        var parsed = ParsedOptions()
        var index = 0
        while index < argv.count {
            let arg = argv[index]
            if arg == "-h" || arg == "--help" {
                // A help flag anywhere prints usage.
                throw HelpRequested()
            }
            if arg.hasPrefix("--") {
                let name: String
                var inlineValue: String?
                if let eq = arg.firstIndex(of: "=") {
                    name = String(arg[..<eq])
                    inlineValue = String(arg[arg.index(after: eq)...])
                } else {
                    name = arg
                }
                switch name {
                case "--token":
                    parsed.options.token = try value(name, inlineValue, argv, &index)
                case "--brain":
                    parsed.options.brain = try value(name, inlineValue, argv, &index)
                case "--url":
                    parsed.options.brain = try value(name, inlineValue, argv, &index)
                case "--app":
                    parsed.options.app = try value(name, inlineValue, argv, &index)
                case "--provider":
                    let provider = try value(name, inlineValue, argv, &index)
                    parsed.options.provider = provider.isEmpty ? nil : provider
                case "--mode":
                    let text = try value(name, inlineValue, argv, &index)
                    guard let mode = SessionMode(rawValue: text) else {
                        let modes = SessionMode.allCases.map(\.rawValue).joined(separator: ", ")
                        throw ClientArgumentError("unknown mode \(quoted(text)) (use \(modes))")
                    }
                    parsed.options.mode = mode
                case "--consent":
                    if inlineValue != nil {
                        throw ClientArgumentError("--consent takes no value")
                    }
                    parsed.options.consent = true
                case "--task" where allowTask:
                    parsed.task = try value(name, inlineValue, argv, &index)
                default:
                    throw ClientArgumentError("unknown option \(quoted(name))")
                }
            } else {
                parsed.positional.append(arg)
            }
            index += 1
        }
        return parsed
    }

    private static func value(
        _ flag: String, _ inlineValue: String?, _ argv: [String], _ index: inout Int
    ) throws -> String {
        if let inlineValue { return inlineValue }
        guard index + 1 < argv.count else {
            throw ClientArgumentError("\(flag) needs a value")
        }
        index += 1
        return argv[index]
    }

    private static func quoted(_ text: String) -> String {
        "\"\(text)\""
    }
}

/// Internal signal: `--help` was present among the options.
private struct HelpRequested: Error {}

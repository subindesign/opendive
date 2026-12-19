import AppKit
import ApplicationServices
import AVFoundation
import Combine
import CoreGraphics
import DisclosureCore
import Foundation
import LiveCore
import Security
import SpeechCore

/// `Result<_, String>` (the `requestHistory` signature) needs a Failure type
/// that conforms to Error; the associated value is the error message.
extension String: @retroactive Error {}

struct ConfirmRequest: Identifiable {
    let id: Int
    let line: String
    let code: String
    let reason: String
    /// Seconds until the brain answers no on its own; nil on older servers.
    let timeout: Int?

    /// `timeout_s` arrives as a JSON number, whether Int or Double.
    static func timeoutSeconds(from payload: [String: Any]) -> Int? {
        guard let number = payload["timeout_s"] as? NSNumber else { return nil }
        return Int(number.doubleValue.rounded())
    }
}

/// One answer from `opendive update --check --json`: the release feed as the
/// CLI sees it. `available` is false whenever the feed failed (`error` set).
struct UpdateCheck: Equatable {
    let current: String
    let latest: String?
    let available: Bool
    let url: String?
    let error: String?

    /// Parse the CLI's single JSON object (the last non-empty line wins, so a
    /// stray warning printed before it does not break the check).
    static func parse(_ text: String) -> UpdateCheck? {
        let line = text.split(separator: "\n").last {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        guard let line,
            let data = String(line).data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data),
            let dict = object as? [String: Any]
        else { return nil }
        return UpdateCheck(
            current: (dict["current"] as? String) ?? "",
            latest: dict["latest"] as? String,
            available: (dict["update_available"] as? Bool) ?? false,
            url: dict["url"] as? String,
            error: dict["error"] as? String
        )
    }
}

/// Where the brain connection stands: the local `opendive serve` child process,
/// or the remote brain from `--brain-url` / OPENDIVE_BRAIN_URL.
enum BrainConnection: Equatable {
    case idle
    case connecting
    case connected
    case notReachable

    /// Text for the connection chip and Settings > General.
    var label: String {
        switch self {
        case .idle: return "Idle"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .notReachable: return "Not reachable"
        }
    }
}

/// Drives the brain over protocol v1: it starts `opendive serve` as a child
/// process, opens one WebSocket to it, sends the task and turns the server's
/// events into the state the UI shows.
final class BrainModel: ObservableObject {
    @Published var task: String = ""
    /// The planner provider spec (`vendor:model`). Kept in UserDefaults
    /// (`opendive.provider`) so the pick in Settings > Model survives a
    /// relaunch; OPENDIVE_PROVIDER wins, then the saved choice, then the
    /// default.
    static let providerKey = "opendive.provider"
    static let defaultProvider = "ollama-cloud:deepseek-v4.1-flash:1214"

    static func storedProvider() -> String {
        if let env = ProcessInfo.processInfo.environment["OPENDIVE_PROVIDER"], !env.isEmpty {
            return env
        }
        let saved =
            (UserDefaults.standard.string(forKey: providerKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return saved.isEmpty ? defaultProvider : saved
    }

    @Published var provider: String = BrainModel.storedProvider() {
        didSet {
            let trimmed = provider.trimmingCharacters(in: .whitespacesAndNewlines)
            if UserDefaults.standard.string(forKey: BrainModel.providerKey) != trimmed {
                UserDefaults.standard.set(trimmed, forKey: BrainModel.providerKey)
            }
        }
    }
    /// The four modes. The choice is kept in UserDefaults so a live mode the
    /// user picked survives a relaunch; a fresh install starts in dry-run.
    static let modeKey = "opendive.mode"
    static let modes = ["dry-run", "guide", "background", "drive"]
    private var revertingMode = false

    @Published var mode: String = BrainModel.storedMode() {
        didSet {
            // The revert below re-enters this observer once; that pass has no
            // side effects to run (the effective mode did not change).
            if revertingMode {
                revertingMode = false
                return
            }
            // SET-33: Drive needs "Allow Drive mode" (Settings > Safety).
            // Refuse it here too, not only in the pickers: a programmatic
            // change, the main-window picker or OPENDIVE_LIVE must not select
            // Drive while the toggle is off.
            if mode == "drive" && !SettingsDefaults.driveConsent {
                let fallback =
                    oldValue != "drive" && BrainModel.modes.contains(oldValue)
                    ? oldValue : "background"
                AppLog.log("mode: Drive requires Allow Drive mode — keeping \(fallback)")
                if mode != fallback {
                    revertingMode = true
                    mode = fallback
                }
                return
            }
            let value = BrainModel.modes.contains(mode) ? mode : "dry-run"
            if UserDefaults.standard.string(forKey: BrainModel.modeKey) != value {
                UserDefaults.standard.set(value, forKey: BrainModel.modeKey)
            }
            guard oldValue != mode else { return }
            // A live session belongs to one mode: switching the mode ends the
            // old child (it must not keep acting in the old mode) and starts a
            // fresh one with the new mode's arguments.
            if liveProcess != nil {
                livePausedForMode = true
                stopLive()
            }
        }
    }

    static func storedMode() -> String {
        let saved = UserDefaults.standard.string(forKey: modeKey) ?? ""
        if saved == "drive", !SettingsDefaults.driveConsent { return "background" }
        return modes.contains(saved) ? saved : "dry-run"
    }

    /// The realtime model the Live session runs (`opendive live --provider`).
    /// Read from UserDefaults on every use so a change in Settings > Model
    /// takes effect without a relaunch; an empty value falls back to Gemini.
    static let liveProviderKey = "opendive.liveProvider"
    static let defaultLiveProvider = "gemini-live:gemini-4-live"

    var liveProvider: String {
        get {
            let saved =
                (UserDefaults.standard.string(forKey: BrainModel.liveProviderKey) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return saved.isEmpty ? BrainModel.defaultLiveProvider : saved
        }
        set {
            UserDefaults.standard.set(
                newValue.trimmingCharacters(in: .whitespacesAndNewlines),
                forKey: BrainModel.liveProviderKey)
        }
    }

    /// background and drive post input; dry-run and guide never act.
    var isLive: Bool { mode == "background" || mode == "drive" }

    /// Always listening (Skydive-style): the live session (microphone) is
    /// started only when the user turns this on — default OFF. Kept in
    /// UserDefaults (`opendive.alwaysListen`).
    static let alwaysListenKey = "opendive.alwaysListen"

    @Published var alwaysListen: Bool = BrainModel.storedAlwaysListen() {
        didSet {
            UserDefaults.standard.set(alwaysListen, forKey: BrainModel.alwaysListenKey)
            guard oldValue != alwaysListen else { return }
            if alwaysListen {
                liveStopping = false
                startLive()
            } else {
                stopLive()
            }
        }
    }

    static func storedAlwaysListen() -> Bool {
        let defaults = UserDefaults.standard
        // Default OFF: no microphone session starts unless the user asked.
        if defaults.object(forKey: alwaysListenKey) == nil { return false }
        return defaults.bool(forKey: alwaysListenKey)
    }

    /// Called when the live session starts (true) or stops (false).
    var onLiveChange: ((Bool) -> Void)?
    private var liveStopping = false
    /// The live session was put down so a live task run could take the acting
    /// lock; it is started again when that run ends (`alwaysListen`).
    private var livePausedForRun = false
    /// The live session was put down because the mode changed: it comes back
    /// with the new mode's arguments when the old child has exited.
    private var livePausedForMode = false
    /// True while `startLive` is resolving the private app's window box
    /// asynchronously before spawning the live child.
    private var livePreparing = false
    /// The private-mode bundle id the running live child was spawned with
    /// ("" = whole screen). A change restarts the live session for the new
    /// target instead of just stopping it.
    private var livePrivateBundle = ""
    /// True between stopping the old live child for a private-target change
    /// and the termination handler restarting it with the new target.
    private var liveRestartForPrivate = false
    private var liveStartedAt = Date.distantPast
    @Published var running: Bool = false
    /// `opendive live` child (always-on voice + screen session), independent
    /// of the task `running` flag: the two can be used at the same time.
    @Published var liveRunning: Bool = false
    @Published var log: String = ""
    @Published var pendingConfirm: ConfirmRequest?
    @Published var status: String = "ready"
    @Published var listening: Bool = false
    @Published var accessibilityGranted: Bool = AXIsProcessTrusted()
    @Published var screenGranted: Bool = CGPreflightScreenCaptureAccess()
    @Published var micGranted: Bool =
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    /// Set when the release feed has a newer OpenDive (the window shows a banner).
    @Published var update: UpdateCheck?
    /// One-line feedback for a manual "Check for Updates…".
    @Published var updateMessage: String?
    /// Display name of the private-mode target app (`opendive.privateApp`),
    /// nil when private mode is off; the main window shows a small badge.
    @Published var privateAppName: String?
    /// Why Live cannot start (private mode without an on-screen target window,
    /// or waiting for "I understand"): shown as the Live caption / in the log
    /// (PRIV-2, CON-2).
    @Published var liveBlockedReason: String?
    /// CON-1 / CON-2: true while a task, live start or connection waits for
    /// "I understand" in the standalone consent window.
    @Published var awaitingConsent: Bool = false
    /// Reachability of the brain (the window chip and Settings > General).
    @Published var connection: BrainConnection = .idle
    /// Why the brain is not reachable; shown in Settings and as chip help.
    @Published var connectionReason: String?

    /// Settings > General "Start the brain automatically" (default ON). Off:
    /// the app never spawns the local `opendive serve` and only connects to a
    /// remote brain (`--brain-url` / OPENDIVE_BRAIN_URL).
    static let autoStartBrainKey = "opendive.autoStartBrain"

    /// `UserDefaults.bool` is false when the key is unset; the toggle is
    /// documented as default ON, so an absent key means true.
    static var autoStartBrain: Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: autoStartBrainKey) != nil else { return true }
        return defaults.bool(forKey: autoStartBrainKey)
    }

    /// The reason shown when auto-start is off and no remote brain is set.
    static let autoStartOffReason =
        "Automatic brain start is off and no remote brain is configured "
        + "(--brain-url / OPENDIVE_BRAIN_URL)."

    /// A remote brain (`--brain-url wss://host:8765`, OPENDIVE_BRAIN_URL):
    /// when set the app does not start a local `opendive serve`.
    static var remoteBrainURL: URL?
    /// The `?token=` for a remote brain (`--brain-token`, OPENDIVE_BRAIN_TOKEN).
    static var remoteBrainToken: String?

    static let accessibilityPane =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    static let screenPane =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    static let microphonePane =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"

    private var permissionTimer: Timer?

    /// Wired by AppDelegate: toggles the microphone from the window button.
    var onTalkToggle: (() -> Void)?

    /// Called for every brain event, for the overlay (v1 names mapped to the
    /// short ones the overlay knows: start, turn, frame, command, rejected,
    /// confirm, outcome, end).
    var onEvent: ((String, [String: Any]) -> Void)?

    /// The live model's spoken feedback, one text chunk at a time (the
    /// `[live] …` lines) — the bottom bubble collects them into one sentence.
    var onLiveSpeech: ((String) -> Void)?

    /// Called when a stop is requested or the run is interrupted (the overlay
    /// shows its paused companion state).
    var onPaused: (() -> Void)?

    /// CON-1 / CON-2: called when a task, live start or connection wants to
    /// go ahead before the stored consent covers today's recipients.
    /// AppDelegate shows the standalone consent window (`ConsentView`); the
    /// work resumes when `acceptConsent()` runs ("I understand").
    var onNeedsConsent: (() -> Void)?

    private var serverProcess: Process?
    /// The `opendive live` child process (kept until its exit is handled).
    var liveProcess: Process?
    private var liveLineBuffer = ""
    private var serverURL: URL?
    private var serverLineBuffer = ""
    private var urlSession: URLSession?
    private var taskSocket: URLSessionWebSocketTask?
    private var pendingTaskText: String?
    /// Work waiting for "I understand" in the consent window (CON-1 / CON-2).
    private var consentPendingTask: String?
    private var consentPendingLive = false
    private var consentPendingConnect = false
    private var streamer: ScreenStreamer?
    /// Write end of the live child's stdin: frames pushed from the streamer.
    private var liveStdin: FileHandle?
    private let liveWriteQueue = DispatchQueue(label: "ai.opendive.livestdin")
    private var frameSeq: UInt32 = 0
    /// A task waiting for the first streamed frame of a session: the brain
    /// only prefers client frames once one has reached it.
    private var firstFrameTask: String?
    private var firstFrameTimer: Timer?
    /// The brain session we hold (`session.created.session`), kept across a
    /// dropped connection so the next connect can `resume` it.
    private var sessionId: String?
    /// Send `session.create {resume: sessionId}` on the next connect: set when
    /// the socket closed under us (the brain parks the session for a while).
    private var resumeOnConnect = false
    /// Where the brain lives: nil = a local `opendive serve` child process.
    private let remoteURL: URL?
    private let remoteToken: String?

    /// Native client executor of the current session (`computer.execute` →
    /// `Executor.execute(plan:mapping:)` → `command.result`); made on the
    /// first plan, replaced when the mode changes. See ClientExecution.
    private var execution: ClientExecution?
    /// The listen-only input tap, running while a session is active in an
    /// acting mode (Esc twice, and user input while Drive acts, stop the run).
    private var inputTap: UserInputTap?
    /// The mode the brain echoed in `session.created` (the app's mode at
    /// `session.create`; the picker can change afterwards): the session, not
    /// the picker, decides whether the client executor may act.
    private var sessionMode: String?
    /// True when this session's `session.create` carried `consent: true`
    /// (a live-mode session). A brain that echoes an acting mode for a
    /// session created without consent does not get a client executor.
    private var sessionConsent = false
    /// A user stop (Stop / Esc x 2 / `requestStop`) latches until the next
    /// task is started by the user: a `run.started` for the same run must
    /// not clear it.
    private var userStopped = false
    /// Token for the local `opendive serve` child (`--token`): generated per
    /// launch and added to the dialled URL when the printed line has none.
    private var serverToken: String?
    /// The last frame the brain attached to a turn (or the app streamed):
    /// `computer.execute` plans are written in its pixels.
    private var lastFrameSize: (width: Int, height: Int)?
    /// Builds the session's native executor. Tests replace it with a
    /// recording poster so no real input is posted.
    var makeExecution: (InputMode) -> ClientExecution = { ClientExecution(mode: $0) }
    /// Test hook: every client→brain event `send` encodes (nil in production).
    var onSend: ((String, [String: Any]) -> Void)?
    /// The AX read behind `ax.elements`: the target app's numbered table
    /// (production: `ElementReader.table` of `AXSearch.app(target:)`, which
    /// is the frontmost app when `target` is nil). Tests replace it, no AX.
    var readElementTable: (String?, Mapping?) -> (entries: [ElementEntry<AXNode>], truncated: Bool) = { target, mapping in
        let app = AXSearch.app(target: target)
        return ElementReader.table(of: app, mapping: mapping)
    }
    /// The AX read behind `ax.query`: the app's name, elements and window
    /// rects (production: `AXSearch.elements` + `AXSearch.windowRects`).
    /// Tests replace it, no AX.
    var readElementQuery: (String?, Mapping?) -> (app: String?, elements: [AXElementInfo], windows: [[Int]]) = {
        target, mapping in
        let app = AXSearch.app(target: target)
        let (name, elements) = AXSearch.elements(of: app, mapping: mapping)
        return (name, elements, AXSearch.windowRects(of: app, mapping: mapping))
    }
    /// Reads AX elements on a private serial queue. Tests inject an inline call.
    var elementWork: (@escaping () -> Void) -> Void = { job in BrainModel.axWorkQueue.async(execute: job) }
    /// Delivers a finished AX read back on the main thread. Tests replace it
    /// with an inline call.
    var elementDeliver: (@escaping () -> Void) -> Void = { job in DispatchQueue.main.async(execute: job) }
    /// Serial queue for AX element reads (element tables and `ax.query`).
    private static let axWorkQueue = DispatchQueue(label: "ai.opendive.ax")
    /// Whether a frame the app sent may push `ax.elements` right now. The
    /// default reads the live session state; tests replace it to simulate an
    /// acting session without a socket.
    lazy var elementPushGate: () -> Bool = { [weak self] in
        guard let self else { return false }
        return BrainModel.allowsElementPush(
            connected: self.taskSocket != nil, sessionId: self.sessionId,
            actingMode: self.actingSessionMode, target: self.elementTarget)
    }
    /// The `ax.elements` pusher, made on first use from the hooks above.
    private var elementPusher: ElementTablePusher<AXNode>?

    /// The app is started by LaunchServices, so it does not inherit the shell's
    /// environment: provider keys come from ~/.opendive/.env (KEY=VALUE lines).
    static func childEnvironment() -> [String: String] {
        var env = AppEnv.values()
        for (key, value) in ProcessInfo.processInfo.environment where env[key] == nil {
            env[key] = value
        }
        // Settings > Voice lives in UserDefaults, which the brain children
        // cannot see: pass the picked local speech model and language as the
        // env vars the brain's `local_speech` reads (an explicit env value
        // from the shell or ~/.opendive/.env still wins).
        for (key, value) in speechEnvironment() where env[key] == nil {
            env[key] = value
        }
        env["TERM_PROGRAM"] = "OpenDive"
        return env
    }

    /// The brain child's speech env from Settings > Voice: the picked local
    /// speech model (`opendive.speechModel` → `OPENDIVE_SPEECH_MODEL`, read
    /// first by `local_speech.chosen()`) and the STT language
    /// (`opendive.sttLanguage` → `OPENDIVE_SPEECH_LANGUAGE`). Empty settings
    /// add nothing.
    static func speechEnvironment(defaults: UserDefaults = .standard) -> [String: String] {
        var env: [String: String] = [:]
        let model = SettingsDefaults.speechModel(in: defaults)
        if !model.isEmpty { env["OPENDIVE_SPEECH_MODEL"] = model }
        let language = (defaults.string(forKey: SettingsKeys.sttLanguage) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !language.isEmpty { env["OPENDIVE_SPEECH_LANGUAGE"] = language }
        return env
    }

    init() {
        // --brain-url / --brain-token on the command line win over the
        // environment (and ~/.opendive/.env / Keychain, via AppEnv).
        let envURL = AppEnv.value("OPENDIVE_BRAIN_URL")
        remoteURL =
            BrainModel.remoteBrainURL
            ?? envURL.flatMap { BrainModel.sessionURL($0) }
        let envToken = AppEnv.value("OPENDIVE_BRAIN_TOKEN")
        remoteToken = BrainModel.remoteBrainToken ?? envToken
        if remoteURL == nil, !BrainModel.autoStartBrain {
            // No remote brain and the local child is not allowed to start: the
            // brain can never be reached; say why right away.
            connection = .notReachable
            connectionReason = BrainModel.autoStartOffReason
        }
        refreshPermissions()
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.refreshPermissions() }
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer
        if ProcessInfo.processInfo.environment["OPENDIVE_NO_UPDATE_CHECK"] != "1" {
            checkForUpdate()
        }
    }

    /// Ask the brain CLI whether the release feed has a newer OpenDive:
    /// `opendive update --check --json` prints one JSON object. A failing feed
    /// (offline, no release yet) is logged and never shown as an update.
    func checkForUpdate(manual: Bool = false) {
        if manual { updateMessage = "checking for updates..." }
        let binary = BrainModel.brainPath
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["update", "--check", "--json"]
            process.environment = BrainModel.childEnvironment()
            let stdout = Pipe()
            process.standardOutput = stdout
            process.standardError = Pipe()
            let text: String
            do {
                try process.run()
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                text = String(data: data, encoding: .utf8) ?? ""
            } catch {
                AppLog.log("update check: could not run \(binary): \(error.localizedDescription)")
                DispatchQueue.main.async {
                    if manual { self?.updateMessage = "Update check failed: \(error.localizedDescription)" }
                }
                return
            }
            let check = UpdateCheck.parse(text)
            DispatchQueue.main.async {
                guard let self else { return }
                guard let check else {
                    let answer = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    AppLog.log("update check: unreadable answer \(answer)")
                    if manual { self.updateMessage = "Update check failed" }
                    return
                }
                if check.available {
                    self.update = check
                    self.updateMessage = nil
                    AppLog.log("update available: \(check.latest ?? "?") \(check.url ?? "")")
                } else {
                    AppLog.log("update check: \(check.error ?? "up to date (\(check.current))")")
                    if manual {
                        self.updateMessage =
                            check.error.map { "Update check failed: \($0)" }
                            ?? "OpenDive \(check.current) is up to date"
                    }
                }
            }
        }
    }

    func refreshPermissions() {
        let ax = AXIsProcessTrusted()
        let screen = CGPreflightScreenCaptureAccess()
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if ax != accessibilityGranted { accessibilityGranted = ax }
        if screen != screenGranted { screenGranted = screen }
        if mic != micGranted { micGranted = mic }
        refreshPrivateAppName()
        refreshVoiceLocalLive()
        writeAppStatus()
    }

    /// "Voice stays on this Mac" (or a local speech model picked) keeps Live
    /// off, because Live streams your voice to its model. A live session that
    /// is already running is stopped the moment the setting turns on (same
    /// pattern as private mode).
    private func refreshVoiceLocalLive() {
        guard VoiceCapturePolicy.localOnly() else { return }
        guard liveRunning || liveProcess != nil else { return }
        let message =
            "Live stopped: voice stays on this Mac. "
            + "Turn off \"Voice stays on this Mac\" and pick Cloud in Settings > Voice to use Live."
        AppLog.log("live: stopped — voice stays on this Mac")
        append("\n[\(message)]\n")
        if alwaysListen {
            alwaysListen = false  // didSet → stopLive()
        }
        if liveRunning { stopLive() }
        liveBlockedReason = message
        status = "live stopped: voice local"
    }

    /// Write what this app itself was granted for `opendive doctor`: TCC is
    /// per app, so the terminal's grants say nothing about OpenDive.app.
    /// `~/.opendive/app_status.json` — {"screen": Bool, "accessibility": Bool,
    /// "checked_at": epoch seconds}.
    func writeAppStatus() {
        let status: [String: Any] = [
            "screen": CGPreflightScreenCaptureAccess(),
            "accessibility": AXIsProcessTrusted(),
            "checked_at": Date().timeIntervalSince1970,
        ]
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".opendive")
        if let data = try? JSONSerialization.data(withJSONObject: status) {
            try? AppPrivateFiles.write(data, to: dir.appendingPathComponent("app_status.json"))
        }
    }

    /// Bundle id of the private-mode app, or "" when private mode is off.
    static var privateAppBundleID: String {
        (UserDefaults.standard.string(forKey: ScreenStreamer.privateAppKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The display name of a private-mode target app: the running app's name,
    /// else its bundle id.
    static func privateAppDisplayName(_ bundle: String) -> String {
        NSWorkspace.shared.runningApplications
            .first { $0.bundleIdentifier == bundle }?.localizedName ?? bundle
    }

    /// Whether a running live session must be restarted because its private
    /// target changed (private mode turned on or off, or another app picked).
    /// Pure so the trigger is unit-tested without a live child or
    /// ScreenCaptureKit; a session still preparing its first start is left
    /// to `startLive`'s own target check, and a pending restart is not doubled.
    static func liveNeedsPrivateRestart(
        running: Bool, preparing: Bool, stopping: Bool, restartPending: Bool,
        spawnedBundle: String, targetBundle: String
    ) -> Bool {
        guard running, !preparing, !stopping, !restartPending else { return false }
        let spawned = spawnedBundle.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = targetBundle.trimmingCharacters(in: .whitespacesAndNewlines)
        return spawned != target
    }

    /// Keep the `Private: <app>` badge in step with Settings > Privacy and
    /// restart a running Live session when the capture target changes:
    /// private mode turned on or off, or another private app picked. The old
    /// child is stopped and comes back through `startLive` with the new
    /// target (its async `privateBox` path + `--privacy-app/--privacy-box`);
    /// when the new target has no on-screen window that path shows the
    /// existing clear refusal instead of restarting.
    private func refreshPrivateAppName() {
        let bundle = BrainModel.privateAppBundleID
        let name: String?
        if bundle.isEmpty {
            name = nil
        } else {
            name = BrainModel.privateAppDisplayName(bundle)
        }
        if name != privateAppName { privateAppName = name }
        let running = liveRunning || liveProcess != nil
        guard
            BrainModel.liveNeedsPrivateRestart(
                running: running, preparing: livePreparing, stopping: liveStopping,
                restartPending: liveRestartForPrivate,
                spawnedBundle: livePrivateBundle, targetBundle: bundle)
        else { return }
        AppLog.log(
            "live: private target changed (\(livePrivateBundle.isEmpty ? "whole screen" : livePrivateBundle))"
                + " -> \(bundle.isEmpty ? "whole screen" : bundle); restarting")
        livePrivateBundle = bundle
        if liveProcess != nil {
            stopLive()  // clears liveRestartForPrivate; the exit handler restarts live
            liveRestartForPrivate = true
        } else {
            liveRunning = false
            startLive()
        }
    }

    static var brainPath: String {
        if let env = ProcessInfo.processInfo.environment["OPENDIVE_BIN"], !env.isEmpty {
            return env
        }
        return FileManager.default.homeDirectoryForCurrentUser.path
            + "/projects/opendive/.venv/bin/opendive"
    }

    // MARK: consent gate (CON-1 / CON-2)

    /// The companies that receive data for the current settings: the planner,
    /// the Live model while Live is running, always-listen is on or a live
    /// start is waiting for consent, and a non-loopback STT endpoint. The
    /// Live model is named only while Live is on (CON-2).
    var consentRecipients: [String] {
        ConsentStore.recipients(
            provider: provider, liveProvider: liveProvider,
            liveOn: liveRunning || alwaysListen || consentPendingLive,
            sttURL: AppEnv.value("OPENDIVE_STT_URL"))
    }

    /// True when push-to-talk voice stays on this Mac for those settings: the
    /// `opendive.voiceLocal` switch or a local speech model picked counts, as
    /// does the disclosure rule when Live is off and no cloud STT is set.
    var consentVoiceLocal: Bool {
        ConsentStore.currentVoiceLocal(model: self, pendingLive: consentPendingLive)
    }

    /// The stored accepted set against `consentRecipients` (CON-2): blocked
    /// while "I understand" was never pressed or a company is new.
    var consentDecision: ConsentGate.Decision {
        ConsentGate.decide(accepted: ConsentStore.wireRecipients(), recipients: consentRecipients)
    }

    /// `--self-test` renders onboarding and runs a scripted `fake:script` dry
    /// run on a throwaway defaults suite with no stored consent; its own
    /// `disclosure_gate_*` check covers the flow rules.
    private static var selfTestBypassesConsent: Bool {
        ProcessInfo.processInfo.environment["OPENDIVE_SELFTEST"] == "1"
    }

    /// The gate for one connection or live start: the decision when blocked,
    /// nil when the stored consent covers `recipients`.
    private func consentBlock(_ recipients: [String]) -> ConsentGate.Decision? {
        guard !BrainModel.selfTestBypassesConsent else { return nil }
        let decision = ConsentGate.decide(
            accepted: ConsentStore.wireRecipients(), recipients: recipients)
        return decision.blocked ? decision : nil
    }

    /// CON-1 / CON-2: refuse to connect, remember what was waiting, and ask
    /// AppDelegate for the consent window.
    private func waitForConsent(
        _ decision: ConsentGate.Decision, task: String? = nil, live: Bool = false,
        connect: Bool = false
    ) {
        awaitingConsent = true
        if let task { consentPendingTask = task }
        if live {
            consentPendingLive = true
            liveBlockedReason = decision.newLine ?? "Approve what is sent before starting Live."
        }
        if connect { consentPendingConnect = true }
        status = "waiting for consent"
        let missing =
            decision.missing.isEmpty ? "first disclosure" : decision.missing.joined(separator: ", ")
        AppLog.log("consent: waiting for \"I understand\" (\(missing)) · recipients \(consentRecipients)")
        let note = decision.newLine ?? "Before OpenDive starts: I understand is needed before connecting."
        append("\n[consent needed: \(note)]\n")
        onNeedsConsent?()
    }

    /// CON-1 / CON-2: "I understand" was pressed in the consent window. Store
    /// the accepted recipients (what the window named), clear the gate and
    /// resume the task, live start or connection that was waiting.
    func acceptConsent() {
        let recipients = consentRecipients
        ConsentStore.accept(recipients)
        awaitingConsent = false
        liveBlockedReason = nil
        AppLog.log("consent: accepted \(recipients)")
        let task = consentPendingTask
        let live = consentPendingLive
        let connect = consentPendingConnect
        consentPendingTask = nil
        consentPendingLive = false
        consentPendingConnect = false
        if live { startLive() }
        if let task {
            run(taskText: task)
        } else if connect {
            retryConnection()
        }
    }

    /// The consent window was closed without "I understand": nothing connects,
    /// and a live start that was waiting turns always-listen back off so the
    /// switch does not stay on with no session.
    func consentDeclined() {
        let wasLive = consentPendingLive
        awaitingConsent = false
        consentPendingTask = nil
        consentPendingLive = false
        consentPendingConnect = false
        if wasLive {
            liveBlockedReason = nil
            if !liveRunning, liveProcess == nil, alwaysListen {
                alwaysListen = false  // didSet → stopLive() (no child running)
            }
        }
        if status == "waiting for consent" { status = "ready" }
        AppLog.log("consent: declined")
    }

    func start() {
        run(taskText: task)
    }

    func run(taskText rawTask: String) {
        guard !running else { return }
        let taskText = rawTask.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !taskText.isEmpty else { return }
        // CON-2: refuse to connect until the stored consent covers every
        // company this run would send data to (the consent window names who
        // is new); accepting resumes the task.
        if let decision = consentBlock(consentRecipients) {
            waitForConsent(decision, task: taskText)
            return
        }
        // A live task posts input through the acting lock that the always-on
        // live child holds for its whole session: put the live session down
        // first, then start the task once the child is really gone (see the
        // termination handler); it comes back when the run ends.
        if isLive, liveProcess != nil {
            livePausedForRun = true
            pendingTaskText = taskText
            AppLog.log("run: pausing the live session first (acting lock)")
            stopLive()
            return
        }
        SpeechSpeaker.shared.stop()  // a new task cuts the last spoken reply
        userStopped = false  // a new task started by the user clears the stop latch
        pendingTaskText = taskText
        log = ""
        pendingConfirm = nil
        running = true
        status = "\(mode) · connecting"
        AppLog.log("run: \(taskText) (mode=\(mode), provider=\(provider))")
        ensureServer()
    }

    func toggleTalk() {
        SpeechSpeaker.shared.stop()  // the talk shortcut cuts a spoken reply
        onTalkToggle?()
    }

    // MARK: live session (always-on voice + screen)

    /// Start an always-on voice + screen session: `opendive live --live --mode
    /// drive --fps 4 --audio --seconds 3600` as its own child process, with its
    /// stdout/stderr lines prefixed `[live]` into the window log. Independent of
    /// the task run (`running`), so the Live button is enabled during a run too.
    func startLive() {
        guard !liveRunning, liveProcess == nil, !livePreparing else { return }
        // Voice stays on this Mac (the switch, or a local speech model picked):
        // Live streams your voice to its model, so it stays off while either is
        // set — the same rule Settings > Voice states.
        if VoiceCapturePolicy.localOnly() {
            let message =
                "Live is off while voice stays on this Mac. "
                + "Turn off \"Voice stays on this Mac\" and pick Cloud in Settings > Voice to use Live."
            AppLog.log("live: refused — voice stays on this Mac")
            status = "live refused: voice local"
            if alwaysListen {
                alwaysListen = false  // didSet → stopLive() (no child running)
            }
            liveBlockedReason = message
            append("\n[\(message)]\n")
            return
        }
        // CON-2: the Live model's company must be in the stored accepted set;
        // if it is new, the consent window names it first (accepting starts
        // Live). The live model is named only while Live is on.
        let liveRecipients = ConsentStore.recipients(
            provider: provider, liveProvider: liveProvider, liveOn: true,
            sttURL: AppEnv.value("OPENDIVE_STT_URL"))
        if let decision = consentBlock(liveRecipients) {
            waitForConsent(decision, live: true)
            return
        }
        liveBlockedReason = nil
        let provider = liveProvider
        let privateBundle = BrainModel.privateAppBundleID
        if privateBundle.isEmpty {
            spawnLive(provider: provider, mode: mode)
            return
        }
        // Private mode: the child needs the target app's window box
        // (`--privacy-box`) at spawn time. Resolve it the same way
        // `session.create` does; no on-screen window means no box, and a
        // private child without one is refused rather than started unpinned
        // (it would act on the whole screen).
        livePreparing = true
        let modeSnapshot = mode
        Task { @MainActor [weak self] in
            let box = await ScreenStreamer.privateBox(bundleID: privateBundle)
            guard let self, self.livePreparing else { return }
            self.livePreparing = false
            guard self.mode == modeSnapshot, BrainModel.privateAppBundleID == privateBundle
            else {
                self.startLive()  // the mode or private target changed while the box was resolving
                return
            }
            guard let box else {
                let name = BrainModel.privateAppDisplayName(privateBundle)
                let message =
                    "Live is unavailable in private mode: \(name) has no on-screen window "
                    + "to share. Open \(name) and start Live again, or turn off Private mode "
                    + "in Settings > Privacy."
                AppLog.log("live: refused in private mode — no on-screen window (\(privateBundle))")
                self.status = "live refused: private mode"
                if self.alwaysListen {
                    self.alwaysListen = false  // didSet → stopLive() (no child running)
                }
                self.liveBlockedReason = message
                self.append("\n[\(message)]\n")
                return
            }
            guard !self.liveRunning, self.liveProcess == nil else { return }
            AppLog.log("live: private mode \(privateBundle) box \(box)")
            self.spawnLive(
                provider: provider, mode: modeSnapshot, privateApp: privateBundle, privateBox: box)
        }
    }

    /// Spawn the `opendive live` child: stdout/stderr prefixed into the log,
    /// stdin fed frames by the streamer, private flags when `privateApp` +
    /// `privateBox` are known.
    private func spawnLive(
        provider: String, mode: String, privateApp: String = "", privateBox: [Int]? = nil
    ) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: BrainModel.brainPath)
        // Only an acting mode gives the child `--live --mode …`; in dry-run
        // or guide the same child runs as an observing live session.
        var arguments = LiveArgs.arguments(
            provider: provider, mode: mode, privateApp: privateApp, privateBox: privateBox)
        // The STT language (Settings > Voice) also steers the live model.
        let language =
            (UserDefaults.standard.string(forKey: "opendive.sttLanguage") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !language.isEmpty { arguments += ["--stt-language", language] }
        p.arguments = arguments
        p.environment = BrainModel.childEnvironment()
        // Frames go to the child over stdin (the app's ScreenCaptureKit stream):
        // no per-frame `screencapture` subprocess in the live loop.
        let stdinPipe = Pipe()
        p.standardInput = stdinPipe

        let stdout = Pipe()
        let stderr = Pipe()
        p.standardOutput = stdout
        p.standardError = stderr

        let onData: (FileHandle) -> Void = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async { self?.consumeLiveOutput(chunk) }
        }
        stdout.fileHandleForReading.readabilityHandler = onData
        stderr.fileHandleForReading.readabilityHandler = onData

        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self, self.liveProcess === proc else { return }
                self.flushLiveOutput()
                self.liveProcess = nil
                self.liveStdin?.closeFile()
                self.liveStdin = nil
                self.liveRunning = false
                self.onLiveChange?(false)
                let ran = Date().timeIntervalSince(self.liveStartedAt)
                let detail = "[live] exited with code \(proc.terminationStatus)"
                AppLog.log(detail)
                self.append(detail + "\n")
                if self.status.hasPrefix("live session") { self.status = "ready" }
                // Paused for a task: now the child is gone, the task can take
                // the acting lock (that hold was the live_refused error).
                if self.livePausedForRun, let text = self.pendingTaskText {
                    self.run(taskText: text)
                    return
                }
                if self.livePausedForMode {
                    self.livePausedForMode = false
                    if self.alwaysListen {
                        AppLog.log("mode changed: live session restarted with the new mode")
                        self.startLive()
                    }
                    return
                }
                if self.liveRestartForPrivate {
                    self.liveRestartForPrivate = false
                    AppLog.log(
                        "private target changed: live session restarted with the new target")
                    self.startLive()
                    return
                }
                // Always listening: a session that ran a while and dropped comes
                // back; a quick failure (bad key, no mic) stays stopped so the
                // reason is visible in the log.
                if self.alwaysListen && !self.liveStopping && ran >= 5 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                        guard let self, self.alwaysListen, !self.liveStopping,
                            !self.liveRunning
                        else { return }
                        self.startLive()
                    }
                }
            }
        }

        liveLineBuffer = ""
        do {
            try p.run()
        } catch {
            AppLog.log(
                "live: could not start \(BrainModel.brainPath): \(error.localizedDescription)")
            append("[live] could not start: \(error.localizedDescription)\n")
            status = "live failed to start"
            liveRunning = false
            liveProcess = nil
            return
        }
        liveProcess = p
        liveStdin = stdinPipe.fileHandleForWriting
        liveRunning = true
        livePrivateBundle = privateApp.trimmingCharacters(in: .whitespacesAndNewlines)
        liveStartedAt = Date()
        liveStopping = false
        startStreaming()  // the streamer feeds the live child its frames
        status = "live session — speak"
        onLiveChange?(true)
        AppLog.log("live session started pid \(p.processIdentifier) provider \(provider)")
    }

    /// Bring the always-on live session back after a task run it was paused for.
    private func resumeLiveAfterRun() {
        guard livePausedForRun else { return }
        livePausedForRun = false
        guard alwaysListen, liveProcess == nil, !liveRunning else { return }
        AppLog.log("run: live session back after the task")
        startLive()
    }

    /// Stop the `opendive live` child. Its termination handler appends the
    /// exit line and clears `liveProcess`.
    func stopLive() {
        liveStopping = true
        livePreparing = false
        liveRestartForPrivate = false
        liveRunning = false
        liveBlockedReason = nil
        onLiveChange?(false)
        if status.hasPrefix("live session") { status = "ready" }
        guard let process = liveProcess else { return }
        AppLog.log("live: stop requested")
        if process.isRunning { process.terminate() }
    }

    /// Split a raw stdout/stderr chunk into lines and append each as `[live] …`.
    private func consumeLiveOutput(_ chunk: String) {
        liveLineBuffer += chunk
        while let newline = liveLineBuffer.firstIndex(of: "\n") {
            let line = String(liveLineBuffer[..<newline])
            liveLineBuffer = String(liveLineBuffer[liveLineBuffer.index(after: newline)...])
            handleLiveLine(line)
        }
    }

    /// One line from the `opendive live` child: an `@@ui {json}` line is a UI
    /// event in the same vocabulary the overlay handles for a task run
    /// (transcript, frame, command, rejected, outcome, say) — it goes to the
    /// same `onEvent` path, so live and task runs share one overlay. Anything
    /// else is plain text for the log.
    private func handleLiveLine(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return }
        let marker = "@@ui "
        if trimmed.hasPrefix(marker) {
            let body = String(trimmed.dropFirst(marker.count))
            if let data = body.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let event = object["event"] as? String
            {
                AppLog.log("live ui: \(event) \(body)")
                onEvent?(event, object)
                return
            }
        }
        AppLog.log("[live] \(trimmed)")
        append("[live] \(trimmed)\n")
        if !BrainModel.liveDiagnostic(trimmed) {
            onLiveSpeech?(trimmed)
        }
    }

    /// Status lines from the child (stderr) are not the model's spoken text.
    private static func liveDiagnostic(_ line: String) -> Bool {
        let prefixes = [
            "live:", "open failed:", "screen:", "mascot", "live ui", "Traceback",
            "error:", "warning:", "could not",
        ]
        return prefixes.contains { line.hasPrefix($0) }
    }

    /// Append whatever is left of a line when the child exits.
    private func flushLiveOutput() {
        let rest = liveLineBuffer
        liveLineBuffer = ""
        handleLiveLine(rest)
    }

    func stop(synchronously: Bool = false) {
        let wasRunning = running
        SpeechSpeaker.shared.stop()
        livePausedForRun = false
        if liveRunning || livePreparing || liveProcess != nil { stopLive() }
        status = "stopping…"
        // A client-executor run is stopped on the brain too (it stops before
        // its next command and abandons a waiting `computer.execute`), and
        // the native executor lets go of any held key or mouse button. On
        // quit (`synchronously`) the release is waited for: the process is
        // about to exit and a queued release would never run.
        if wasRunning { send("stop.request", [:]) }
        if synchronously {
            execution?.releaseSynchronously()
        } else {
            execution?.stop()
        }
        userStopped = false
        stopInputTap()
        sessionMode = nil
        sessionConsent = false
        elementPusher?.reset()
        streamer?.stop()
        taskSocket?.cancel(with: .goingAway, reason: nil)
        taskSocket = nil
        urlSession = nil
        serverProcess?.terminate()
        serverProcess = nil
        serverURL = nil
        serverToken = nil
        firstFrameTimer?.invalidate()
        firstFrameTimer = nil
        firstFrameTask = nil
        pendingTaskText = nil
        pendingConfirm = nil
        sessionId = nil
        resumeOnConnect = false
        running = false
        connection = .idle
        connectionReason = nil
        if wasRunning { onPaused?() }
    }

    /// Re-attempt the brain connection (the chip's Retry / a Settings toggle
    /// change): the remote brain when one is configured, otherwise start the
    /// local `opendive serve` child again (when auto-start is on).
    func retryConnection() {
        // CON-1: the first connection waits for "I understand" too.
        if let decision = consentBlock(consentRecipients) {
            waitForConsent(decision, connect: true)
            return
        }
        AppLog.log(
            "retry connection (autoStart=\(BrainModel.autoStartBrain), "
                + "remote=\(remoteURL?.absoluteString ?? "none"))"
        )
        taskSocket?.cancel(with: .goingAway, reason: nil)
        taskSocket = nil
        urlSession = nil
        streamer?.stop()
        firstFrameTimer?.invalidate()
        firstFrameTimer = nil
        firstFrameTask = nil
        if remoteURL == nil {
            // Replace the local child (dead, or up without ever announcing its
            // URL) with a fresh `opendive serve`. Detach its handler first so
            // the old process cannot flip the connection state afterwards.
            if let process = serverProcess {
                process.terminationHandler = nil
                process.terminate()
                serverProcess = nil
            }
            serverURL = nil
            serverLineBuffer = ""
        }
        connection = .connecting
        connectionReason = nil
        ensureServer()
    }

    func answer(_ yes: Bool) {
        AppLog.log("model.answer(\(yes)) pending=\(pendingConfirm?.id ?? -1)")
        guard let request = pendingConfirm else { return }
        send("confirm.reply", ["id": request.id, "answer": yes])
        pendingConfirm = nil
    }

    // MARK: capture stream (P4)

    /// Start ScreenCaptureKit streaming once a session exists: the brain then
    /// uses the client's frames in preference to grabbing its own screen.
    private func startStreaming() {
        guard screenGranted else {
            AppLog.log("stream: no Screen Recording permission — the brain grabs its own screen")
            return
        }
        if streamer == nil {
            let streamer = ScreenStreamer()
            streamer.onFrame = { [weak self] jpeg, width, height, ts in
                DispatchQueue.main.async {
                    self?.sendFrame(jpeg: jpeg, width: width, height: height, ts: ts)
                    self?.sendLiveFrame(jpeg: jpeg)
                }
            }
            streamer.onError = { [weak self] message in
                AppLog.log(message)
                self?.append("\n[\(message)]\n")
            }
            self.streamer = streamer
        }
        streamer?.refresh()
        streamer?.start()
    }

    /// One kept frame to the live child: 4-byte big-endian length + JPEG on
    /// its stdin (written on a private queue — a pipe write can block).
    private func sendLiveFrame(jpeg: Data) {
        guard let handle = liveStdin else { return }
        let queue = liveWriteQueue
        queue.async {
            var length = UInt32(jpeg.count).bigEndian
            var packet = Data(bytes: &length, count: 4)
            packet.append(jpeg)
            try? handle.write(contentsOf: packet)
        }
    }

    /// One kept frame: `media.frame.meta` {width, height, ts}, then the binary
    /// frame (header `>BdI`: kind 1, ts, seq + JPEG) — the protocol v1 wire.
    private func sendFrame(jpeg: Data, width: Int, height: Int, ts: Double) {
        guard let socket = taskSocket else { return }
        // The brain maps `computer.execute` plans in the pixels of the frame it
        // saw: the app's own streamed frame is that frame until a `frame`
        // event says otherwise.
        if width > 0, height > 0 { lastFrameSize = (width, height) }
        frameSeq &+= 1
        if frameSeq == 1 { AppLog.log("stream: first frame \(width)x\(height) \(jpeg.count) bytes") }
        let meta: [String: Any] = [
            "v": 1, "type": "media.frame.meta",
            "data": ["width": width, "height": height, "ts": ts],
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: meta),
            let text = String(data: json, encoding: .utf8)
        else { return }
        let payload = frameHeader(kind: 1, ts: ts, seq: frameSeq) + jpeg
        socket.send(.string(text)) { [weak self] error in
            if let error {
                AppLog.log("ws frame meta: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self?.append("\n[ws frame meta: \(error.localizedDescription)]\n")
                }
                return
            }
            socket.send(.data(payload)) { [weak self] error in
                if let error {
                    AppLog.log("ws frame data: \(error.localizedDescription)")
                    DispatchQueue.main.async {
                        self?.append("\n[ws frame: \(error.localizedDescription)]\n")
                    }
                    return
                }
                DispatchQueue.main.async { self?.releaseFirstFrameTask() }
            }
        }
        // The frame is on its way: push the target app's element table for it
        // when the session is acting (`ax.elements`). Only frames that passed
        // the streamer's change gate reach here, so a static screen costs no
        // AX walk; `unchanged: true` covers a table that did not change.
        refreshElements(seq: frameSeq, width: width, height: height)
    }

    // MARK: element tables (`ax.elements` / `ax.query`)

    /// Pure rule behind `elementPushGate`: a connected brain session in an
    /// acting mode (background or drive) bound to one target app (private
    /// mode) may receive element tables — the spec allows `ax.elements` only
    /// from a client bound to a target app. A dry-run, guide, disconnected or
    /// target-less session never walks AX for `ax.elements`.
    static func allowsElementPush(
        connected: Bool, sessionId: String?, actingMode: String, target: String?
    ) -> Bool {
        guard connected, let id = sessionId, !id.isEmpty else { return false }
        guard let target, !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return actingMode == "background" || actingMode == "drive"
    }

    /// The app AX may read for element tables: the private-mode target app
    /// when set; nil otherwise (`AXSearch.app` falls back to the frontmost
    /// app, never another app when a target is set).
    private var elementTarget: String? {
        let bundle = BrainModel.privateAppBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        return bundle.isEmpty ? nil : bundle
    }

    /// After a frame was sent: read and push `ax.elements` for it. The
    /// frame's streamed size maps onto the screens like `computer.execute`
    /// plans; without a mapping there is nothing to send.
    private func refreshElements(seq: UInt32, width: Int, height: Int) {
        guard width > 0, height > 0, let mapping = lastFrameMapping else { return }
        pushElementTable(seq: Int(seq), mapping: mapping)
    }

    /// Push the target app's element table for a sent frame: new table id
    /// when the set changed, `unchanged: true` for the same table and frame
    /// size. Internal so tests drive it with a fake mapping and injected
    /// reader (no socket, no AX access).
    func pushElementTable(seq: Int, mapping: Mapping) {
        guard elementPushGate() else { return }
        currentElementPusher().frameSent(seq: seq, mapping: mapping, target: elementTarget)
    }

    /// The pusher made on first use with the current reader/work/deliver
    /// hooks (tests set the hooks before the first pushed frame).
    private func currentElementPusher() -> ElementTablePusher<AXNode> {
        if let elementPusher { return elementPusher }
        let read = readElementTable
        let work = elementWork
        let deliver = elementDeliver
        let pusher = ElementTablePusher<AXNode>(
            read: { target, mapping in read(target, mapping) },
            send: { [weak self] payload in self?.send("ax.elements", payload.wire) },
            work: { job in work(job) },
            deliver: { job in deliver(job) })
        elementPusher = pusher
        return pusher
    }

    /// `ax.query {query_id, app?}` from the brain: read the target app's
    /// elements and window rects off the main thread and answer
    /// `ax.result {query_id, app, elements, windows, frame}`. Only a session
    /// bound to one target app (private mode) answers, and only about that
    /// target: the query's `app` cannot name an arbitrary app.
    private func answerAXQuery(_ payload: [String: Any]) {
        guard let query = AXQuery(payload: payload) else {
            AppLog.log("ax.query: unreadable payload \(payload.keys.sorted())")
            return
        }
        guard let target = elementTarget else {
            AppLog.log("ax.query: ignored — no private target app for this session")
            return
        }
        let mapping = lastFrameMapping
        let frame = mapping.map { [$0.shotW, $0.shotH] }
        let read = readElementQuery
        let work = elementWork
        let deliver = elementDeliver
        work { [weak self] in
            let result = read(target, mapping)
            deliver {
                guard let self else { return }
                let answer = AXResult(
                    queryID: query.queryID, app: result.app, elements: result.elements,
                    windows: result.windows, frame: frame)
                self.send("ax.result", answer.wire)
            }
        }
    }

    // MARK: brain server

    /// Send the queued task on the live session.
    ///
    /// `awaitFrame` is true for a brand-new session: the brain prefers client
    /// frames only once one has arrived, so the task waits for the streamer's
    /// first frame (≤ 2 s, then it is sent regardless). A reused session
    /// already holds the last streamed frame, so it sends at once.
    private func sendPendingTask(awaitFrame: Bool = false) {
        guard let taskText = pendingTaskText else { return }
        pendingTaskText = nil
        guard awaitFrame, screenGranted else {
            send("input.text.append", ["text": taskText])
            return
        }
        firstFrameTask = taskText
        firstFrameTimer?.invalidate()
        firstFrameTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) {
            [weak self] _ in
            self?.releaseFirstFrameTask()
        }
    }

    /// Send the task that was waiting for the session's first streamed frame.
    private func releaseFirstFrameTask() {
        firstFrameTimer?.invalidate()
        firstFrameTimer = nil
        guard let taskText = firstFrameTask else { return }
        firstFrameTask = nil
        send("input.text.append", ["text": taskText])
    }

    private func ensureServer() {
        if let remote = remoteURL {
            // A remote brain (`--brain-url`): no child process, connect straight
            // to it (through the token when one is configured). This works with
            // the auto-start toggle either way.
            if taskSocket != nil {
                sendPendingTask()
            } else {
                connect(to: remote)
            }
            return
        }
        guard BrainModel.autoStartBrain else {
            // The toggle is off and no remote brain is configured: never spawn
            // the local child; say why on the connection chip.
            let reason = BrainModel.autoStartOffReason
            connection = .notReachable
            connectionReason = reason
            AppLog.log("brain: \(reason)")
            append("\n[brain not reachable: \(reason)]\n")
            if running {
                running = false
                status = "brain not reachable"
            }
            return
        }
        if let process = serverProcess, process.isRunning {
            if taskSocket != nil {
                // Keep the live session: a second WebSocket would be a new
                // session with no streamed frame, so the brain would grab its
                // own screen again.
                sendPendingTask()
            } else if let url = serverURL {
                connect(to: url)
            }
            return
        }
        connection = .connecting
        connectionReason = nil
        let p = Process()
        p.executableURL = URL(fileURLWithPath: BrainModel.brainPath)
        // Per-launch token: the server requires `?token=` on the WebSocket.
        // Passing it explicitly works with a server that would otherwise
        // generate its own; if the printed line carries one, that one wins.
        let token = BrainModel.generateToken()
        serverToken = token
        p.arguments = BrainModel.serverArguments(token: token)
        p.environment = BrainModel.childEnvironment()

        let stdout = Pipe()
        let stderr = Pipe()
        p.standardOutput = stdout
        p.standardError = stderr

        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async { self?.consumeServerStdout(chunk) }
        }
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async { self?.append(chunk) }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self, self.serverProcess === proc else { return }
                self.serverProcess = nil
                self.serverURL = nil
                self.serverToken = nil
                let detail = "brain exited with code \(proc.terminationStatus)"
                self.connection = .notReachable
                self.connectionReason = detail
                AppLog.log("brain: \(detail)")
                if self.running {
                    self.running = false
                    self.resumeLiveAfterRun()
                    self.status = detail
                    self.append("\n[\(detail)]\n")
                }
            }
        }

        serverLineBuffer = ""
        do {
            try p.run()
        } catch {
            running = false
            status = "could not start \(BrainModel.brainPath): \(error.localizedDescription)"
            append("[\(error.localizedDescription)]\n")
            connection = .notReachable
            connectionReason = "Could not start the brain: \(error.localizedDescription)"
            AppLog.log(
                "brain: could not start \(BrainModel.brainPath): \(error.localizedDescription)")
            return
        }
        serverProcess = p
        AppLog.log("brain server started pid \(p.processIdentifier)")
    }

    private func consumeServerStdout(_ chunk: String) {
        serverLineBuffer += chunk
        while let newline = serverLineBuffer.firstIndex(of: "\n") {
            let line = String(serverLineBuffer[..<newline])
            serverLineBuffer = String(serverLineBuffer[serverLineBuffer.index(after: newline)...])
            AppLog.log("server: \(line)")
            if let url = BrainModel.serverURL(fromLine: line) {
                serverURL = url
                connect(to: url)
            }
        }
    }

    private func connect(to url: URL) {
        // Defense in depth (CON-1 / CON-2): never open a session before the
        // stored consent covers today's recipients.
        if let decision = consentBlock(consentRecipients) {
            waitForConsent(decision, connect: true)
            return
        }
        connection = .connecting
        connectionReason = nil
        AppLog.log("connecting to \(BrainModel.redacted(url))")
        let configuration = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: configuration)
        let socket = session.webSocketTask(with: withToken(url))
        urlSession = session
        taskSocket = socket
        socket.resume()
        receiveLoop()
        createSession()
    }

    /// Send `session.create` on the live socket — with `resume` when the last
    /// connection dropped (the brain parks the session for a while). In
    /// private mode it computes the target app's `privacy_box` (frame pixels)
    /// first, then sends `privacy_app` with the box (the box is omitted, but
    /// `privacy_app` still sent, when the app has no on-screen windows).
    private func createSession() {
        // Defense in depth (CON-1 / CON-2): no session.create goes out while
        // the stored consent does not cover today's recipients.
        if let decision = consentBlock(consentRecipients) {
            waitForConsent(decision, connect: true)
            return
        }
        var data: [String: Any] = [
            "app": "OpenDive", "version": "0.2.0", "mode": mode,
            // The app answers `ax.query` (ElementTableSync) and pushes
            // `ax.elements`; the brain skips its query when this omits ax.query.
            "capabilities": ["ax.query", "ax.elements"],
        ]
        let providerText = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        if !providerText.isEmpty { data["provider"] = providerText }
        if isLive { data["consent"] = true }
        // A session is consented only when this session.create carries
        // `consent: true`: the client executor checks it again per plan.
        sessionConsent = isLive
        // Acting sessions post through the native client executor on this Mac
        // (`computer.execute` → `command.result`), not the brain's Python
        // executor. Private mode stays with the brain executor: the brain
        // cannot pin the client's input to the private app and refuses it.
        if isLive {
            let privateApp = BrainModel.privateAppBundleID
            if privateApp.isEmpty {
                data["executor"] = "client"
            } else {
                AppLog.log("session.create: executor brain (private mode \(privateApp))")
            }
        }
        // The accepted recipients (nil before the first acceptance): the server
        // refuses a consent: true session whose set does not cover the model.
        if let accepted = ConsentStore.wireRecipients() { data["consent_recipients"] = accepted }
        if resumeOnConnect, let id = sessionId {
            data["resume"] = id
            AppLog.log("session.create resume \(id)")
        }
        let privateApp = BrainModel.privateAppBundleID
        guard !privateApp.isEmpty else {
            send("session.create", data)
            return
        }
        data["privacy_app"] = privateApp
        let base = data
        let socket = taskSocket
        Task { @MainActor [weak self] in
            let box = await ScreenStreamer.privateBox(bundleID: privateApp)
            guard let self, let socket, self.taskSocket === socket else { return }
            var payload = base
            if let box {
                payload["privacy_box"] = box
                AppLog.log("session.create private \(privateApp) box \(box)")
            } else {
                AppLog.log(
                    "session.create private \(privateApp): no privacy_box (no on-screen windows)"
                )
            }
            self.send("session.create", payload)
        }
    }

    /// `--brain-url`: `wss://host:8765` (the session path is added when
    /// the URL has none) or a full `wss://host:8765/v1/session` URL. `ws://`
    /// is accepted only for loopback hosts (127.0.0.1, localhost, ::1): any
    /// other host must use `wss://`.
    static func sessionURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed),
            let scheme = components.scheme?.lowercased(), scheme == "ws" || scheme == "wss",
            let host = components.host, !host.isEmpty
        else { return nil }
        if scheme == "ws", !isLoopbackHost(host) { return nil }
        if components.path.isEmpty || components.path == "/" {
            components.path = "/v1/session"
        }
        return components.url
    }

    /// True for the hosts an unencrypted `ws://` URL may dial.
    static func isLoopbackHost(_ host: String) -> Bool {
        let normalized = host
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        return normalized == "127.0.0.1" || normalized == "localhost" || normalized == "::1"
    }

    /// The brain URL with `?token=` from `--brain-token` / OPENDIVE_BRAIN_TOKEN
    /// (or the local server's token) when the URL does not already carry one;
    /// an existing `?token=` is kept and never duplicated.
    static func withToken(_ url: URL, token: String?) -> URL {
        guard let token, !token.isEmpty,
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return url }
        let items = components.queryItems ?? []
        if items.contains(where: { $0.name == "token" }) { return url }
        components.queryItems = items + [URLQueryItem(name: "token", value: token)]
        return components.url ?? url
    }

    private func withToken(_ url: URL) -> URL {
        BrainModel.withToken(url, token: remoteToken ?? serverToken)
    }

    /// Arguments for the local `opendive serve` child: a loopback port and a
    /// per-launch token the app also puts on the WebSocket URL.
    static func serverArguments(port: Int = 0, token: String) -> [String] {
        ["serve", "--port", String(port), "--allow-live", "--token", token]
    }

    /// The session URL printed by the server:
    /// `opendive serve: ws://127.0.0.1:PORT/v1/session?token=...` (a server
    /// before the token change prints the same line without `?token=`, which
    /// the app completes with its own `--token`).
    static func serverURL(fromLine line: String) -> URL? {
        guard let range = line.range(of: "ws://") ?? line.range(of: "wss://") else { return nil }
        let tail = line[range.lowerBound...]
        let text = String(tail.prefix { !$0.isWhitespace })
        return sessionURL(text)
    }

    /// A fresh per-launch token for the local brain: 32 random bytes in
    /// base64url without padding (same shape as Python's token_urlsafe(32)).
    static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// A URL for the log with the token's value masked.
    static func redacted(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let items = components.queryItems,
            items.contains(where: { $0.name == "token" })
        else { return url.absoluteString }
        components.queryItems = items.map {
            $0.name == "token" ? URLQueryItem(name: "token", value: "***") : $0
        }
        return components.url?.absoluteString ?? url.absoluteString
    }

    // MARK: history (B2)

    /// True when the app talks to a remote brain (`--brain-url` /
    /// OPENDIVE_BRAIN_URL): the History window then asks the brain rather
    /// than reading the local `~/.opendive/runs` files.
    var isRemoteBrain: Bool { remoteURL != nil }

    /// Ask the remote brain for its recent runs (`history.list` → `history`).
    /// Opens a short-lived WebSocket to the same endpoint (and `?token=`) the
    /// session uses, sends `{"v":1,"type":"history.list","data":{"limit":N}}`,
    /// reads events until one has type `history`, and passes `data.runs`.
    /// Fails after 5 s without an answer. The completion runs on the main queue.
    func requestHistory(
        limit: Int, completion: @escaping (Result<[[String: Any]], String>) -> Void
    ) {
        guard let remoteURL else {
            DispatchQueue.main.async {
                completion(.failure("No remote brain is configured"))
            }
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let configuration = URLSessionConfiguration.ephemeral
            let session = URLSession(configuration: configuration)
            let socket = session.webSocketTask(with: self.withToken(remoteURL))
            var finished = false

            func close() {
                socket.cancel(with: .normalClosure, reason: nil)
                session.invalidateAndCancel()
            }

            let timeout = DispatchWorkItem {
                guard !finished else { return }
                finished = true
                close()
                completion(.failure("Timed out waiting for history from the brain"))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: timeout)

            func finish(_ result: Result<[[String: Any]], String>) {
                guard !finished else { return }
                finished = true
                timeout.cancel()
                close()
                completion(result)
            }

            func receiveNext() {
                socket.receive { result in
                    switch result {
                    case .failure(let error):
                        DispatchQueue.main.async {
                            finish(
                                .failure(
                                    "history.list failed: \(error.localizedDescription)"))
                        }
                    case .success(let message):
                        DispatchQueue.main.async {
                            guard !finished else { return }
                            guard case .string(let text) = message else {
                                receiveNext()
                                return
                            }
                            guard let data = text.data(using: .utf8),
                                let object = try? JSONSerialization.jsonObject(with: data),
                                let envelope = object as? [String: Any],
                                let type = envelope["type"] as? String
                            else {
                                receiveNext()
                                return
                            }
                            let payload = (envelope["data"] as? [String: Any]) ?? [:]
                            switch type {
                            case "history":
                                let rows = (payload["runs"] as? [[String: Any]]) ?? []
                                finish(.success(rows))
                            case "error":
                                let code = (payload["code"] as? String) ?? ""
                                let message =
                                    (payload["message"] as? String) ?? "history.list failed"
                                finish(
                                    .failure(code.isEmpty ? message : "\(code): \(message)"))
                            default:
                                receiveNext()
                            }
                        }
                    @unknown default:
                        DispatchQueue.main.async { receiveNext() }
                    }
                }
            }

            socket.resume()
            let request: [String: Any] = [
                "v": 1, "type": "history.list", "data": ["limit": limit],
            ]
            guard let payload = try? JSONSerialization.data(withJSONObject: request),
                let text = String(data: payload, encoding: .utf8)
            else {
                finish(.failure("Could not encode history.list"))
                return
            }
            socket.send(.string(text)) { error in
                guard let error else { return }
                DispatchQueue.main.async {
                    finish(.failure("history.list failed: \(error.localizedDescription)"))
                }
            }
            receiveNext()
        }
    }

    private func send(_ type: String, _ data: [String: Any]) {
        onSend?(type, data)
        guard let socket = taskSocket else { return }
        let envelope: [String: Any] = ["v": 1, "type": type, "data": data]
        guard let payload = try? JSONSerialization.data(withJSONObject: envelope),
            let text = String(data: payload, encoding: .utf8)
        else { return }
        socket.send(.string(text)) { [weak self] error in
            guard let error else { return }
            DispatchQueue.main.async {
                self?.append("\n[ws send: \(error.localizedDescription)]\n")
            }
        }
    }

    private func receiveLoop() {
        guard let socket = taskSocket else { return }
        socket.receive { [weak self, weak socket] result in
            switch result {
            case .failure(let error):
                DispatchQueue.main.async {
                    guard let self, let socket, self.taskSocket === socket else { return }
                    self.socketClosed(error.localizedDescription)
                }
            case .success(let message):
                DispatchQueue.main.async {
                    guard let self else { return }
                    // The brain answered (session.created, pong, ...): the
                    // socket is open and alive.
                    if self.connection != .connected {
                        self.connection = .connected
                        self.connectionReason = nil
                    }
                    switch message {
                    case .string(let text):
                        self.handle(text)
                    case .data(let data):
                        self.append("\n[binary event: \(data.count) bytes]\n")
                    @unknown default:
                        break
                    }
                    self.receiveLoop()
                }
            }
        }
    }

    private func socketClosed(_ reason: String) {
        AppLog.log("socket closed: \(reason)")
        streamer?.stop()
        // No session to interrupt any more: the tap goes with the socket, and
        // the native executor lets go of any held key or button.
        stopInputTap()
        sessionMode = nil
        sessionConsent = false
        elementPusher?.reset()
        execution?.stop()
        taskSocket = nil
        urlSession = nil
        firstFrameTimer?.invalidate()
        firstFrameTimer = nil
        firstFrameTask = nil
        connection = .notReachable
        connectionReason = reason
        if sessionId != nil {
            // The connection dropped under us: the brain parks the session,
            // so the next connect asks for it back (`session.create {resume}`).
            resumeOnConnect = true
        }
        if running {
            running = false
            status = "connection closed"
            append("\n[connection closed: \(reason)]\n")
            onPaused?()
        }
    }

    // MARK: events

    /// The user's memory (`~/.opendive/memory.txt`) and routines
    /// (`~/.opendive/routines.json`) for this session, sent after session.create.
    private func sendSessionContext() {
        if SettingsDefaults.memoryEnabled, let text = BrainModel.memoryText(), !text.isEmpty {
            send("memory.set", ["text": String(text.prefix(2000))])
        }
        if let routines = BrainModel.routinesPayload() {
            send("routines.set", ["routines": routines])
        }
    }

    static func memoryText() -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".opendive/memory.txt")
        return try? String(contentsOf: url, encoding: .utf8)
    }

    static func routinesPayload() -> [[String: Any]]? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".opendive/routines.json")
        guard let data = try? Data(contentsOf: url),
            let object = try? JSONSerialization.jsonObject(with: data),
            let dict = object as? [String: Any]
        else { return nil }
        var rows: [[String: Any]] = []
        for (name, value) in dict {
            rows.append(["name": name, "plan": value])
        }
        return rows.isEmpty ? nil : rows
    }

    /// One brain event envelope (internal so tests can feed events offline).
    func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data),
            let envelope = object as? [String: Any],
            let type = envelope["type"] as? String
        else {
            append(text + "\n")
            return
        }
        let payload = (envelope["data"] as? [String: Any]) ?? [:]
        switch type {
        case "session.created":
            sessionId = payload["session"] as? String
            resumeOnConnect = false
            let resumed = (payload["resumed"] as? Bool) == true
            // A fresh session knows no element-table ids: the next pushed
            // table is a full one with a new id (a resumed session keeps them).
            if !resumed { elementPusher?.reset() }
            append(
                "brain session \(payload["session"] ?? "") · \(payload["mode"] ?? "dry-run")\(resumed ? " · resumed" : "")\n"
            )
            // The brain's mode for this session (the app's mode at
            // session.create) decides whether the input tap runs; a fresh
            // session has no frame until one is streamed or reported.
            sessionMode = (payload["mode"] as? String) ?? mode
            lastFrameSize = nil
            syncInputTap()
            sendSessionContext()
            // Only a socket session streams frames: tests feed
            // `session.created` offline and must not start ScreenCaptureKit.
            if taskSocket != nil { startStreaming() }
            sendPendingTask(awaitFrame: true)
        case "run.started":
            let mode = (payload["live"] as? Bool) == true ? "live" : "dry-run"
            append(
                "\(mode) · provider \(payload["provider"] ?? "") · task: \(payload["task"] ?? "")\n"
            )
            // A new run forgets the last brain-requested stop. A stop the
            // USER asked for (Stop / Esc x 2 / requestStop) stays latched:
            // `run.started` for the same run must not re-arm the executor.
            if !userStopped { execution?.reset() }
            inputTap?.resetKillSwitch()
            onEvent?("start", payload)
        case "turn":
            append("\nturn \(payload["turn"] ?? 0)\n")
            onEvent?("turn", payload)
        case "frame":
            let width = payload["width"] ?? 0
            let height = payload["height"] ?? 0
            let source = (payload["source"] as? String) ?? "screen"
            if let w = (width as? NSNumber)?.intValue, let h = (height as? NSNumber)?.intValue,
                w > 0, h > 0
            {
                lastFrameSize = (w, h)
            }
            append("  [screenshot \(width)x\(height) · \(source)]\n")
            AppLog.log("brain frame \(width)x\(height) \(source)")
            onEvent?("frame", payload)
        case "computer.commands":
            let line = (payload["line"] as? String) ?? ""
            append("  \(line)\n")
            for event in (payload["events"] as? [String]) ?? [] {
                append("    → \(event)\n")
            }
            // Spoken replies (A1): `say "..."` and `done "..."` are spoken when
            // the user turned "Speak replies" on (off by default).
            if UserDefaults.standard.bool(forKey: SpeechSpeaker.speakRepliesKey),
                let spoken = SpeechText.extract(from: line)
            {
                AppLog.log("speak: \(spoken)")
                SpeechSpeaker.shared.speak(spoken)
            }
            onEvent?("command", payload)
        case "rejected":
            append(
                "  \(payload["line"] ?? "")\n    ✗ \(payload["code"] ?? "") — \(payload["message"] ?? "")\n"
            )
            onEvent?("rejected", payload)
        case "confirm.request":
            pendingConfirm = ConfirmRequest(
                id: (payload["id"] as? Int) ?? 0,
                line: (payload["line"] as? String) ?? "",
                code: (payload["code"] as? String) ?? "",
                reason: (payload["reason"] as? String) ?? "",
                timeout: ConfirmRequest.timeoutSeconds(from: payload)
            )
            append("    ? confirm (\(payload["code"] ?? "")): \(payload["reason"] ?? "")\n")
            onEvent?("confirm", payload)
        case "outcome":
            if (payload["ran"] as? Bool) == true {
                append("    ✓ ran\n")
            } else {
                append("    ✗ \(payload["note"] ?? "")\n")
            }
            onEvent?("outcome", payload)
        case "run.finished":
            append(
                "\nstop: \(payload["stop"] ?? "") · turns \(payload["turns"] ?? 0) · commands \(payload["commands"] ?? 0) · rejected \(payload["rejected"] ?? 0)\n"
            )
            onEvent?("end", payload)
            running = false
            // The run is over: let go of any key or button a plan left held.
            execution?.release()
            resumeLiveAfterRun()
            pendingConfirm = nil
            status = "done"
        case "error":
            let code = (payload["code"] as? String) ?? ""
            append("\n[error \(code)] \(payload["message"] ?? "")\n")
            status = "error: \(payload["message"] ?? "")"
            if (code == "unknown_session" || code == "session_active"), resumeOnConnect {
                // The parked session expired (or is held elsewhere): start a
                // fresh session on this connection instead of failing the run.
                AppLog.log("resume refused (\(code)) — creating a fresh session")
                sessionId = nil
                resumeOnConnect = false
                createSession()
                return
            }
            if pendingTaskText != nil {
                pendingTaskText = nil
                running = false
            }
            resumeLiveAfterRun()
        case "pong":
            break
        case "sessions":
            // `session.list` reply (not sent by the app; the CLI `opendive
            // sessions` and tests use it).
            break
        case "ax.query":
            // The brain asks for the target app's element table now:
            // `ax.result` answers with the elements, window rects and frame.
            answerAXQuery(payload)
        case "computer.execute":
            // A session created with executor "client": post this plan on this
            // Mac with the native executor and answer `command.result`.
            handleComputerExecute(payload)
        case "stop.request":
            // Protocol v1 sends `stop.request` client→brain only; a brain that
            // sends it here still stops this client's executor.
            if sessionMode != nil || execution != nil {
                currentExecution().stop()
            }
        default:
            break
        }
    }

    // MARK: native client executor (computer.execute → command.result)

    /// The app's current mode as the executor's `InputMode` (the Mode picker).
    private var inputMode: InputMode { InputMode(rawValue: mode) ?? .dryRun }

    /// The executor mode a session gets: `session.created`'s echoed mode,
    /// never the Mode picker (which the user can change mid-session). No
    /// session = dry-run.
    static func executionMode(sessionMode: String?) -> InputMode {
        guard let sessionMode else { return .dryRun }
        return InputMode(rawValue: sessionMode) ?? .dryRun
    }

    /// The native executor for the SESSION's mode; a session-mode change
    /// replaces it (the old one is stopped: it must not keep posting in the
    /// old mode).
    private func currentExecution() -> ClientExecution {
        let wanted = BrainModel.executionMode(sessionMode: sessionMode)
        if let execution, execution.mode == wanted { return execution }
        execution?.stop()
        let fresh = makeExecution(wanted)
        execution = fresh
        return fresh
    }

    /// Whether a `computer.execute` plan may be posted: an attached session
    /// (`sessionId` + echoed acting mode), created with consent, with the
    /// stored accepted recipients present and — for Drive — Allow Drive mode on.
    static func allowsComputerExecute(
        sessionId: String?, sessionMode: String?, sessionConsent: Bool,
        storedConsent: Bool, driveAllowed: Bool
    ) -> Bool {
        guard let id = sessionId, !id.isEmpty else { return false }
        guard sessionMode == "background" || sessionMode == "drive" else { return false }
        guard sessionConsent, storedConsent else { return false }
        if sessionMode == "drive" && !driveAllowed { return false }
        return true
    }

    /// Test hook: set the active session fields the brain establishes with
    /// `session.created` (no socket, no streaming, no AX push).
    func setActiveSession(id: String?, mode: String?, consented: Bool = true) {
        sessionId = id
        sessionMode = mode
        sessionConsent = consented
        syncInputTap()
    }

    /// The last frame's size in pixels mapped onto this Mac's screens.
    /// Internal so tests can check the brain's `frame` event set it.
    var lastFrameMapping: Mapping? {
        guard let size = lastFrameSize else { return nil }
        return FrameMapping.mapping(
            frameWidth: size.width, frameHeight: size.height, displays: FrameMapping.displays(),
            maxEdge: CaptureConfig.maxEdge)
    }

    /// `computer.execute {id, line, events}`: post the plan with the native
    /// executor and answer `command.result {id, ran, note}`. No active
    /// consented session (or Drive without Allow Drive mode) refuses without
    /// posting: the session mode, not the Mode picker, decides.
    private func handleComputerExecute(_ payload: [String: Any]) {
        guard let request = ExecuteRequest(data: payload) else {
            AppLog.log("computer.execute: unreadable payload \(payload.keys.sorted())")
            return
        }
        let allowed = BrainModel.allowsComputerExecute(
            sessionId: sessionId, sessionMode: sessionMode, sessionConsent: sessionConsent,
            storedConsent: ConsentStore.wireRecipients() != nil,
            driveAllowed: SettingsDefaults.driveConsent)
        guard allowed else {
            let why = CommandResultNote.notLive
            AppLog.log(
                "computer.execute \(request.id) refused: no active consented session (session=\(sessionId ?? "none") mode=\(sessionMode ?? "none")) — \(request.line)"
            )
            append("    · client executor: \(why)\n")
            send("command.result", request.result(ExecOutcome(ok: false, error: why, via: "none")))
            return
        }
        let execution = currentExecution()
        if let why = execution.refusal() {
            AppLog.log("computer.execute \(request.id) refused: \(why) — \(request.line)")
            append("    · client executor: \(why)\n")
            send("command.result", request.result(ExecOutcome(ok: false, error: why, via: "none")))
            return
        }
        let mapping = lastFrameMapping
        AppLog.log(
            "computer.execute \(request.id) \(request.line) events=\(request.events.count) frame=\(lastFrameSize.map { "\($0.width)x\($0.height)" } ?? "none") mapped=\(mapping != nil)"
        )
        execution.submit(request, mapping: mapping) { [weak self] result in
            self?.send("command.result", result)
        }
    }

    // MARK: input tap (user input → stop.request)

    /// The session's mode (what the brain echoed at `session.created`).
    private var actingSessionMode: String { sessionMode ?? mode }

    /// The listen-only input tap runs while a session is active in an acting
    /// mode: Esc twice (always) and user input while Drive acts send
    /// `stop.request` so the brain stops its run.
    private func syncInputTap() {
        let acting = actingSessionMode == "background" || actingSessionMode == "drive"
        if acting, sessionId != nil, taskSocket != nil {
            startInputTap()
        } else {
            stopInputTap()
        }
    }

    private func startInputTap() {
        guard inputTap == nil else { return }
        let tap = UserInputTap(clock: SessionClock())
        tap.tolerance = SettingsDefaults.pointerTolerance.effective(
            for: BrainModel.executionMode(sessionMode: actingSessionMode))
        tap.agentBusy = { [weak self] in
            guard let self else { return false }
            // Background posts to the app without taking the pointer or the
            // keyboard, so the user keeps working: only Esc twice stops there.
            // Drive owns the real input, so user input while a run is active
            // (or a plan is posting) interrupts.
            guard self.actingSessionMode == "drive" else { return false }
            return self.running || (self.execution?.busy ?? false)
        }
        tap.onDecision = { [weak self] decision, _ in self?.userInput(decision) }
        tap.onEscape = { [weak self] in self?.escapePressed() }
        if tap.start() {
            inputTap = tap
            AppLog.log("input tap started (mode=\(actingSessionMode))")
        } else {
            AppLog.log(
                "input tap off: \(tap.error ?? "could not start") — Esc twice stops the app, not the brain"
            )
        }
    }

    private func stopInputTap() {
        guard let tap = inputTap else { return }
        tap.stop()
        inputTap = nil
        AppLog.log("input tap stopped")
    }

    /// A decision from the input tap (main thread). Both decisions stop this
    /// run: the only stop signal a client has in protocol v1 is `stop.request`.
    private func userInput(_ decision: InputArbiter.Decision) {
        switch decision {
        case .ignore:
            return
        case .interrupt:
            AppLog.log("input tap: user input while the agent acts")
            requestStop(reason: "user input")
        case .killAll:
            AppLog.log("input tap: Esc twice")
            requestStop(reason: "Esc twice")
        }
    }

    /// One Esc: quiet speech at once (Esc twice still stops the run).
    private func escapePressed() {
        SpeechSpeaker.shared.stop()
    }

    /// The client's stop: tell the brain (`stop.request`) and stop posting
    /// here at once (the executor refuses further plans and lets go of any
    /// held key or button). The brain then finishes the run `stopped`.
    /// A busy client execution is stopped even when `running` is false (the
    /// brain can send `computer.execute` outside the app's own task flag).
    /// Latches on the session's executor, so a `computer.execute` already on
    /// its way to us is refused too (internal so tests can drive it).
    func requestStop(reason: String) {
        if userStopped { return }  // one stop per run: the input tap repeats every user input event
        let busy = execution?.busy ?? false
        guard running || busy else { return }
        userStopped = true
        currentExecution().stop()
        if running {
            send("stop.request", [:])
            AppLog.log("stop.request sent (\(reason))")
            status = "stopping…"
        } else {
            AppLog.log("executor stopped (\(reason))")
        }
        append("\n[stop requested: \(reason)]\n")
        onPaused?()
    }

    /// Esc × 2 / Stop while a client-executor plan is posting outside a task
    /// run (`running == false`): stop it. True when there was a busy
    /// execution to stop.
    @discardableResult
    func stopBusyExecution(reason: String = "Esc twice") -> Bool {
        guard execution?.busy == true else { return false }
        requestStop(reason: reason)
        return true
    }

    private func append(_ text: String) {
        log += text
        if log.count > 60_000 { log = String(log.suffix(40_000)) }
    }
}

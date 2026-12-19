import AppKit
import Foundation
import SwiftUI

/// "Use my ChatGPT plan": plans through the Codex CLI the user installed and
/// signed in with (`codex login`), with the provider spec `chatgpt:`.
///
/// OpenDive never installs or downloads Codex and never opens Codex's
/// credential files: it only runs `codex login status` / `codex login` with a
/// trimmed environment (no API keys) and throws the output away after reducing
/// it to a category. Kept in step with python/opendive/providers/chatgpt.py
/// and python/opendive/accounts.py.
enum ChatGPTPlan {
    /// The provider spec for the ChatGPT plan (`chatgpt:` = Codex's default model).
    static let provider = "chatgpt:"
    static let beforeKey = "opendive.providerBeforeChatGPT"

    static let explainer =
        "Plans with your ChatGPT plan through the Codex CLI you signed in with. "
        + "No API key; OpenDive only runs the CLI and never reads your Codex sign-in."

    enum SignIn: Equatable {
        case unchecked, checking, missing, chatgpt, apiKey, signedOut, unknown

        /// One plain sentence for Settings and onboarding.
        var summary: String {
            switch self {
            case .unchecked: return "Checking for the Codex CLI"
            case .checking: return "Checking the Codex CLI..."
            case .missing: return "Codex CLI not found. Install it, then run codex login in Terminal."
            case .chatgpt: return "Codex CLI found, signed in with ChatGPT."
            case .apiKey:
                return "Codex is signed in with an API key, not a ChatGPT plan. Sign in with ChatGPT to use the plan."
            case .signedOut: return "Codex CLI found but not signed in. Sign in with ChatGPT to use the plan."
            case .unknown: return "Codex CLI found; could not tell if it is signed in."
            }
        }

        /// The option can be turned on only with a ChatGPT sign-in.
        var usable: Bool { self == .chatgpt }

        /// "Sign in with ChatGPT" is offered: Codex is installed and not
        /// signed in with ChatGPT.
        var canSignIn: Bool { [.signedOut, .apiKey, .unknown].contains(self) }
    }

    struct Detected {
        var path: String?
        var signIn: SignIn
    }

    // MARK: - Sign in from the app

    /// "Sign in with ChatGPT" runs `codex login` for the user: Codex opens
    /// its own sign-in page in the browser and saves its own sign-in. The
    /// app never sees a token; it reads `codex login status` afterwards.
    static let signInArguments = ["login"]
    /// How long the browser step may take before the app gives up.
    static let signInTimeout: TimeInterval = 180

    /// Help text for the "Sign in with ChatGPT" button.
    static let signInHelp =
        "Runs codex login for you, then switches OpenDive to your ChatGPT plan. "
        + "Codex opens its sign-in page and keeps its own sign-in; OpenDive never sees it."

    /// The trusted `codex` and the trimmed environment it runs with.
    struct Launch: Equatable {
        var codex: String
        var env: [String: String]
        var home: String
    }

    /// The sign-in link `codex login` printed, only when it is OpenAI's own
    /// sign-in page over HTTPS. Anything else is never offered to open.
    static func signInPage(in output: String) -> URL? {
        for word in output.split(whereSeparator: {
            $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == "<" || $0 == ">"
        }) {
            guard word.hasPrefix("https://"),
                let url = URL(
                    string: String(word).trimmingCharacters(
                        in: CharacterSet(charactersIn: ".,;)"))),
                url.scheme == "https", url.host?.lowercased() == "auth.openai.com",
                url.user == nil, url.port == nil
            else { continue }
            return url
        }
        return nil
    }

    /// What to say when `codex login` ended without a ChatGPT sign-in.
    /// Nil when it worked.
    static func signInFailure(
        exitCode: Int32?, timedOut: Bool, cancelled: Bool, after: SignIn
    ) -> String? {
        if after.usable { return nil }
        if cancelled { return "Sign-in cancelled." }
        if timedOut { return "Sign-in took longer than 3 minutes, so it stopped. Try again." }
        if after == .apiKey {
            return "Codex is still signed in with an API key. Pick \"Sign in with ChatGPT\" on the page."
        }
        if let exitCode, exitCode != 0 {
            return "Codex could not finish signing in (exit \(exitCode)). Try again."
        }
        return "Codex did not report a ChatGPT sign-in. Try again."
    }

    /// Runs `codex login` in the background with the trimmed environment,
    /// its output read only for the sign-in link (never kept), stopped after
    /// `signInTimeout`. The output buffer and flags are shared by the pipe
    /// reader, the timer and the exit handler, so they sit behind a lock; the
    /// last read never blocks, so a child that keeps the pipe open cannot
    /// hang the exit. Returns the cancel function.
    static func codexLogin(
        _ launch: Launch, page: @escaping (URL) -> Void,
        done: @escaping (Int32?, Bool) -> Void
    ) -> () -> Void {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launch.codex)
        p.arguments = signInArguments
        p.environment = launch.env
        p.currentDirectoryURL = URL(fileURLWithPath: launch.home)
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        let state = LoginOutput()
        out.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            guard !chunk.isEmpty, let url = state.add(chunk) else { return }
            DispatchQueue.main.async { page(url) }
        }
        let timer = DispatchWorkItem { [weak p] in  // never keeps the process for the whole timeout
            guard let p, p.isRunning else { return }
            state.markTimedOut()
            stop(p)
        }
        p.terminationHandler = { proc in
            timer.cancel()
            out.fileHandleForReading.readabilityHandler = nil
            // Whatever it printed last (it may exit before the handler read it).
            let url = state.add(Self.readAvailable(out.fileHandleForReading), last: true)
            try? out.fileHandleForReading.close()
            let code = proc.terminationStatus
            let timedOut = state.timedOut
            DispatchQueue.main.async {
                if let url { page(url) }
                done(code, timedOut)
            }
        }
        do {
            try p.run()
        } catch {
            out.fileHandleForReading.readabilityHandler = nil
            try? out.fileHandleForReading.close()
            DispatchQueue.main.async { done(nil, false) }
            return {}
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + signInTimeout, execute: timer)
        return { stop(p) }
    }

    /// SIGTERM, then SIGKILL when the process still runs after `grace`
    /// seconds, so a Codex that ignores SIGTERM cannot keep running.
    static func stop(_ p: Process, grace: TimeInterval = 3) {
        guard p.isRunning else { return }
        p.terminate()
        let pid = p.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
            if p.isRunning { kill(pid, SIGKILL) }
        }
    }

    /// What is in the pipe now, at most 8 KB, without waiting for its end.
    static func readAvailable(_ h: FileHandle, limit: Int = 8 * 1024) -> Data {
        let fd = h.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return Data() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < limit {
            let n = read(fd, &buffer, min(buffer.count, limit - data.count))
            if n <= 0 { break }  // end, nothing more yet (EAGAIN), or an error
            data.append(buffer, count: n)
        }
        return data
    }

    // MARK: - Finding the CLI (same trust rules as the brain)

    /// The usual install folders, searched before PATH so an earlier PATH
    /// folder cannot shadow a normal install. Kept in step with
    /// `_candidate_dirs` in providers/chatgpt.py.
    static func candidateDirectories(home: String, nvmBins: [String] = []) -> [String] {
        [
            "\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.npm-global/bin",
            "\(home)/.bun/bin", "\(home)/.volta/bin", "\(home)/.cargo/bin",
        ] + nvmBins.sorted(by: >)
    }

    static func nvmBins(home: String) -> [String] {
        let root = home + "/.nvm/versions/node"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        return names.map { "\(root)/\($0)/bin" }
    }

    /// PATH folders that may be searched: absolute only. Empty, relative and
    /// current-folder entries are skipped, so PATH=. never runs ./codex.
    static func pathDirectories(_ path: String?, cwd: String?) -> [String] {
        let here = cwd.map { ($0 as NSString).standardizingPath }
        return (path ?? "").split(separator: ":", omittingEmptySubsequences: true).map(String.init)
            .filter { $0.hasPrefix("/") && ($0 as NSString).standardizingPath != here }
    }

    /// Owned by root or this user, not writable by others, and group-writable
    /// only for wheel or admin (Homebrew's /opt/homebrew/bin is admin-writable).
    static func safeOwner(uid: UInt32, gid: UInt32, mode: UInt16, me: UInt32) -> Bool {
        guard uid == 0 || uid == me, mode & 0o002 == 0 else { return false }
        return mode & 0o020 == 0 || gid == 0 || gid == 80
    }

    /// `safeOwner` for an item on disk; false when it cannot be read.
    static func safeItem(_ p: String, fm: FileManager = .default, me: UInt32 = getuid()) -> Bool {
        guard let a = try? fm.attributesOfItem(atPath: p),
            let uid = (a[.ownerAccountID] as? NSNumber)?.uint32Value,
            let gid = (a[.groupOwnerAccountID] as? NSNumber)?.uint32Value,
            let mode = (a[.posixPermissions] as? NSNumber)?.uint16Value
        else { return false }
        return safeOwner(uid: uid, gid: gid, mode: mode, me: me)
    }

    /// An absolute executable file that only root, admins or this user can
    /// replace: the file, its folder, and the file and folder a symlink points
    /// to. Same rule as `trusted_executable` in the brain.
    static func trustedExecutable(
        _ path: String, fm: FileManager = .default, me: UInt32 = getuid()
    ) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let real = (path as NSString).resolvingSymlinksInPath
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: real, isDirectory: &isDir), !isDir.boolValue,
            fm.isExecutableFile(atPath: real)
        else { return false }
        let checks = Set([
            (path as NSString).deletingLastPathComponent, real,
            (real as NSString).deletingLastPathComponent,
        ])
        return checks.allSatisfy { safeItem($0, fm: fm, me: me) }
    }

    /// The absolute path of the first trusted `codex`, or nil.
    static func find(
        path: String?, home: String, explicit: String? = nil, nvmBins: [String] = [],
        cwd: String? = FileManager.default.currentDirectoryPath,
        isTrusted: (String) -> Bool = { trustedExecutable($0) }
    ) -> String? {
        if let explicit, !explicit.trimmingCharacters(in: .whitespaces).isEmpty {
            let p = (explicit as NSString).expandingTildeInPath
            return p.hasPrefix("/") && isTrusted(p) ? p : nil
        }
        var seen = Set<String>()
        for dir in candidateDirectories(home: home, nvmBins: nvmBins) + pathDirectories(path, cwd: cwd)
        where dir.hasPrefix("/") && seen.insert(dir).inserted {
            let candidate = (dir as NSString).appendingPathComponent("codex")
            if isTrusted(candidate) { return candidate }
        }
        return nil
    }

    /// The environment `codex` gets: no keys, PATH of trusted folders only.
    static func childEnvironment(
        _ env: [String: String], codex: String, home: String, nvmBins: [String] = []
    ) -> [String: String] {
        let keep: Set<String> = [
            "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "TERM", "CODEX_HOME",
            "SSL_CERT_FILE", "SSL_CERT_DIR", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "ALL_PROXY",
            "https_proxy", "http_proxy", "no_proxy", "all_proxy", "__CF_USER_TEXT_ENCODING",
        ]
        var out = env.filter { keep.contains($0.key) || $0.key.hasPrefix("LC_") }
        var path: [String] = []
        let dirs =
            [
                (codex as NSString).deletingLastPathComponent,
                ((codex as NSString).resolvingSymlinksInPath as NSString).deletingLastPathComponent,
            ] + candidateDirectories(home: home, nvmBins: nvmBins)
            + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        for d in dirs where d.hasPrefix("/") && !path.contains(d) && safeItem(d) { path.append(d) }
        out["PATH"] = path.joined(separator: ":")
        return out
    }

    /// `codex login status` -> a category. The text itself is never kept.
    static func classify(exitCode: Int32, output: String) -> SignIn {
        let t = output.lowercased()
        if exitCode != 0 || t.contains("not logged in") { return .signedOut }
        if t.contains("chatgpt") { return .chatgpt }
        if t.contains("api key") { return .apiKey }
        return .unknown
    }

    /// Find `codex` and run its own `login status` (read-only, 10 s cap).
    static func detect(
        env: [String: String] = ProcessInfo.processInfo.environment,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        nvmBins: [String]? = nil,
        cwd: String? = FileManager.default.currentDirectoryPath
    ) -> Detected {
        let bins = nvmBins ?? self.nvmBins(home: home)
        guard
            let codex = find(
                path: env["PATH"], home: home, explicit: env["OPENDIVE_CODEX_BIN"], nvmBins: bins,
                cwd: cwd)
        else { return Detected(path: nil, signIn: .missing) }
        let child = childEnvironment(env, codex: codex, home: home, nvmBins: bins)
        return Detected(path: codex, signIn: loginStatus(codex, env: child, home: home))
    }

    static func loginStatus(_ codex: String, env: [String: String], home: String) -> SignIn {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: codex)
        p.arguments = ["login", "status"]
        p.environment = env
        p.currentDirectoryURL = URL(fileURLWithPath: home)
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        do {
            try p.run()
        } catch {
            return .unknown
        }
        let deadline = Date().addingTimeInterval(10)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning {
            p.terminate()
            return .unknown
        }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return classify(exitCode: p.terminationStatus, output: text)
    }
}

/// Runs the detection and the `codex login` sign-in off the main thread and
/// publishes the answer for the Settings / onboarding row.
final class ChatGPTPlanModel: ObservableObject {
    @Published var signIn: ChatGPTPlan.SignIn = .unchecked
    @Published var signingIn = false
    /// The sign-in link `codex login` printed, offered when no browser page
    /// came up by itself.
    @Published var signInPage: URL?
    @Published var signInError: String?

    /// Called on the main thread when a sign-in started here ended with a
    /// ChatGPT sign-in, so the row can switch to the plan at once.
    var onSignedIn: (() -> Void)?

    private var cancelLogin: (() -> Void)?
    /// Bumped per sign-in so a late answer from an abandoned attempt is ignored.
    private var attempt = 0
    private var loginEnded = false
    private var cancelled = false
    private var abandoned = false

    func check() {
        guard !signingIn else { return }
        if signIn == .unchecked { signIn = .checking }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = ChatGPTPlan.detect()
            DispatchQueue.main.async {
                self?.signIn = found.signIn
            }
        }
    }

    /// Runs `codex login`: Codex opens its own sign-in page and keeps its own
    /// sign-in; the link it prints is offered to open when the browser did not
    /// come up by itself. Afterwards `codex login status` is read again.
    func signInWithChatGPT() {
        guard !signingIn else { return }
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let bins = ChatGPTPlan.nvmBins(home: home)
        guard
            let codex = ChatGPTPlan.find(
                path: env["PATH"], home: home, explicit: env["OPENDIVE_CODEX_BIN"], nvmBins: bins)
        else {
            signIn = .missing
            signInPage = nil
            signInError = "The Codex CLI is not installed. Install it (github.com/openai/codex), then sign in here."
            return
        }
        let child = ChatGPTPlan.childEnvironment(env, codex: codex, home: home, nvmBins: bins)
        let launch = ChatGPTPlan.Launch(codex: codex, env: child, home: home)
        attempt += 1
        let mine = attempt
        loginEnded = false
        cancelled = false
        abandoned = false
        signInPage = nil
        signInError = nil
        signingIn = true
        let cancel = ChatGPTPlan.codexLogin(
            launch,
            page: { [weak self] page in
                guard let self, self.signingIn, self.attempt == mine, !self.abandoned else { return }
                self.signInPage = page
            },
            done: { [weak self] exitCode, timedOut in
                guard let self, self.attempt == mine else { return }
                self.loginEnded = true
                guard !self.abandoned else { return }
                DispatchQueue.global(qos: .utility).async {
                    let after = ChatGPTPlan.loginStatus(codex, env: child, home: home)
                    DispatchQueue.main.async {
                        guard self.attempt == mine, !self.abandoned else { return }
                        self.cancelLogin = nil
                        self.signingIn = false
                        self.signInPage = nil
                        self.signIn = after
                        if let why = ChatGPTPlan.signInFailure(
                            exitCode: exitCode, timedOut: timedOut, cancelled: self.cancelled,
                            after: after)
                        {
                            self.signInError = why
                        } else {
                            self.signInError = nil
                            self.onSignedIn?()
                        }
                    }
                }
            })
        cancelLogin = cancel
    }

    func cancelSignIn() {
        guard signingIn else { return }
        cancelled = true
        guard loginEnded else {
            cancelLogin?()
            return
        }
        // `codex login` is over and only `codex login status` runs, which may
        // hang: stop waiting for it now and ignore its late answer.
        abandoned = true
        cancelLogin = nil
        signingIn = false
        signInPage = nil
        signInError = "Sign-in cancelled."
    }
}

/// The option row: toggle, one-line explanation, detected sign-in state, and
/// "Sign in with ChatGPT" when Codex is installed but not signed in with it.
struct ChatGPTPlanRow: View {
    @EnvironmentObject var model: BrainModel
    @ObservedObject var plan: ChatGPTPlanModel

    private var using: Bool { model.provider.hasPrefix("chatgpt:") }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { using }, set: { setPlan($0) })) {
                Text("Use my ChatGPT plan").font(.callout)
            }
            .toggleStyle(.checkbox)
            .disabled(!using && !plan.signIn.usable)
            Text(ChatGPTPlan.explainer)
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Image(systemName: plan.signIn.usable ? "checkmark.circle.fill" : "info.circle")
                    .font(.system(size: 11))
                    .foregroundColor(plan.signIn.usable ? .green : .secondary)
                Text(plan.signIn.summary)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Check again") { plan.check() }
                    .font(.caption)
            }
            if plan.signingIn {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Finish signing in on the page Codex opened in your browser.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Button("Cancel") { plan.cancelSignIn() }
                            .font(.caption)
                    }
                    if let page = plan.signInPage {
                        Button("No page opened? Open the sign-in page") {
                            NSWorkspace.shared.open(page)
                        }
                        .font(.caption)
                        .help(page.absoluteString)
                    }
                }
            } else if plan.signIn.canSignIn {
                Button("Sign in with ChatGPT") { plan.signInWithChatGPT() }
                    .font(.caption)
                    .help(ChatGPTPlan.signInHelp)
            }
            if let error = plan.signInError {
                HStack(spacing: 8) {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    if plan.signIn != .missing {
                        Button("Try again") { plan.signInWithChatGPT() }
                            .font(.caption)
                    }
                }
            }
        }
        .onAppear {
            let brain = model
            plan.onSignedIn = {
                if !brain.provider.hasPrefix("chatgpt:") { enable(on: brain) }
            }
            if plan.signIn == .unchecked { plan.check() }
        }
    }

    private func setPlan(_ on: Bool) {
        if on {
            if !using { enable(on: model) }
        } else {
            let before = UserDefaults.standard.string(forKey: ChatGPTPlan.beforeKey) ?? ""
            model.provider =
                (!before.isEmpty && !before.hasPrefix("chatgpt:")) ? before : BrainModel.defaultProvider
        }
    }

    private func enable(on brain: BrainModel) {
        if !brain.provider.hasPrefix("chatgpt:") {
            UserDefaults.standard.set(brain.provider, forKey: ChatGPTPlan.beforeKey)
        }
        brain.provider = ChatGPTPlan.provider
    }
}

/// `codex login`'s output while it runs: the last 8 KB, searched for the
/// sign-in link, which is offered once. Thread-safe.
final class LoginOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = ""
    private var offered = false
    private var didTimeOut = false

    /// Adds output; returns the sign-in link the first time one appears.
    /// While codex runs only finished lines are searched, so a link cut
    /// between two reads is never offered half; `last` searches the rest.
    func add(_ chunk: Data, last: Bool = false) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        guard !offered else { return nil }
        seen = String((seen + String(decoding: chunk, as: UTF8.self)).suffix(8 * 1024))
        let lines =
            last
            ? Substring(seen)
            : seen[..<(seen.lastIndex(where: \.isNewline) ?? seen.startIndex)]
        guard let url = ChatGPTPlan.signInPage(in: String(lines)) else { return nil }
        offered = true
        seen = ""
        return url
    }

    func markTimedOut() {
        lock.lock()
        didTimeOut = true
        lock.unlock()
    }

    var timedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didTimeOut
    }
}

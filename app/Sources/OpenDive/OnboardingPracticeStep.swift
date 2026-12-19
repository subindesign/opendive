import AppKit
import Foundation
import SwiftUI

// MARK: - Practice script

/// The scripted first try: Background mode on a practice directory drawn in
/// the window. No model, no capture, no event is posted.
enum OnboardingPracticePhase: Int, CaseIterable, Equatable {
    case idle, asked, clickField, typing, pressSearch, done

    static let script: [OnboardingPracticePhase] = [.asked, .clickField, .typing, .pressSearch, .done]

    var running: Bool { self != .idle && self != .done }

    var caption: String {
        switch self {
        case .idle: return "Watch it search a practice app."
        case .asked: return "You said: search the directory for Jev."
        case .clickField: return "Clicking the search field"
        case .typing: return "Typing Jev"
        case .pressSearch: return "Pressing Search"
        case .done: return "Done. Your pointer never moved."
        }
    }
}

/// The stage's fixed geometry (620 x 150).
enum OnboardingPracticeLayout {
    static let size = CGSize(width: 620, height: 150)
    static let card = CGRect(x: 40, y: 18, width: 420, height: 116)
    static let field = CGPoint(x: 161, y: 73)
    static let search = CGPoint(x: 312, y: 73)
    static let rest = CGPoint(x: 560, y: 112)

    static func query(_ phase: OnboardingPracticePhase) -> String {
        phase.rawValue >= OnboardingPracticePhase.typing.rawValue ? "Jev" : ""
    }

    static func result(_ phase: OnboardingPracticePhase) -> String {
        phase == .done ? "Found one result: Jev Lindqvist" : "No search yet"
    }

    static func target(_ phase: OnboardingPracticePhase) -> CGPoint {
        switch phase {
        case .idle, .asked: return rest
        case .clickField, .typing: return field
        case .pressSearch, .done: return search
        }
    }
}

/// The practice directory: a mock app window with traffic dots, a "Search
/// people" field, a Search button, a result line and a mock cursor that
/// follows the script. Drawn in-app; nothing is captured and no event is posted.
struct OnboardingPracticeStage: View {
    let phase: OnboardingPracticePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var query: String { OnboardingPracticeLayout.query(phase) }
    private var result: String { OnboardingPracticeLayout.result(phase) }
    private var target: CGPoint { OnboardingPracticeLayout.target(phase) }
    private var fieldActive: Bool { phase == .clickField || phase == .typing }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            card
            if phase == .asked {
                Text("\u{201C}Search the directory for Jev\u{201D}")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(Capsule().fill(Color(NSColor.controlBackgroundColor)))
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
                    .fixedSize()
                    .offset(x: 380, y: 40)
            }
            Circle()
                .fill(Color.accentColor)
                .frame(width: 11, height: 11)
                .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                .offset(x: target.x - 5, y: target.y - 5)
            if phase.running && phase != .asked {
                Text(phase.caption)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(Capsule().fill(Color.accentColor))
                    .fixedSize()
                    .offset(x: min(target.x + 18, 430), y: target.y + 20)
            }
        }
        .frame(width: OnboardingPracticeLayout.size.width, height: OnboardingPracticeLayout.size.height,
               alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.8), value: phase)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            Text("Practice directory. \(phase.caption). \(query.isEmpty ? "Search people" : query). \(result)."))
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .fill(index == 0 ? Color.red : index == 1 ? Color.yellow : Color.green)
                        .frame(width: 9, height: 9)
                }
                Text("Practice: Directory")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.leading, 8)
            }
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
                    Text(query.isEmpty ? "Search people" : query)
                        .font(.system(size: 13))
                        .foregroundStyle(query.isEmpty ? Color.secondary : Color.primary)
                    Spacer()
                }
                .padding(.horizontal, 9)
                .frame(width: 210, height: 28)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color(NSColor.windowBackgroundColor)))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(fieldActive ? Color.orange : Color.secondary.opacity(0.3), lineWidth: fieldActive ? 2 : 1))
                Text("Search")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 76, height: 28)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.12)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(phase == .pressSearch ? Color.orange : Color.secondary.opacity(0.3),
                                    lineWidth: phase == .pressSearch ? 2 : 1))
            }
            HStack(spacing: 6) {
                if phase == .done {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                Text(result)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .frame(width: OnboardingPracticeLayout.card.width, height: OnboardingPracticeLayout.card.height,
               alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(NSColor.controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.2), lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 14, y: 8)
        .offset(x: OnboardingPracticeLayout.card.minX, y: OnboardingPracticeLayout.card.minY)
    }
}

// MARK: - Dry run on your own screen

enum OnboardingDryRunState: Equatable {
    case idle, running
    case done(planned: Int, instant: Bool)
    case failed(String)
}

/// Pure parse of `opendive run --json` output for the practice dry run.
enum OnboardingDryRunParser {
    static func result(from lines: [String]) -> (planned: Int, stop: String)? {
        var planned = 0
        var stop = ""
        for line in lines {
            guard let data = line.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let type = object["type"] as? String
            else { continue }
            if type == "command" { planned += 1 }
            if type == "end", let value = object["stop"] as? String { stop = value }
        }
        guard !stop.isEmpty else { return nil }
        return (planned, stop)
    }
}

enum OnboardingPracticeCopy {
    /// A task that is not an instant phrase: with a real provider the dry run
    /// plans a step (and clicks nothing).
    static let keyedTask = "summarize what is on my screen"
    static let instantTask = "scroll down"
    static let instantProvider = "fake:script"

    static let title = "Try it safely"
    static let subtitle = "Optional. A practice app, right here; nothing on your Mac is touched."

    static func showMeTitle(_ phase: OnboardingPracticePhase) -> String {
        phase == .idle ? "Show me" : "Run again"
    }

    static func dryRunTitle(hasKey: Bool) -> String {
        hasKey ? "Or try a dry run on your own screen" : "Or try \u{201C}\(instantTask)\u{201D} on your screen"
    }

    static func dryRunHint(hasKey: Bool) -> String {
        hasKey
            ? "Dry run: OpenDive looks and plans on your real screen, and clicks nothing. Uses the model you picked."
            : "Dry run with no model and no key: OpenDive turns the words into a scroll. Nothing moves."
    }

    /// What to run: (task, provider spec, instant only).
    static func dryRunRequest(provider: String, hasKey: Bool) -> (task: String, provider: String, instant: Bool) {
        hasKey ? (keyedTask, provider, false) : (instantTask, instantProvider, true)
    }

    static func dryRunLine(_ state: OnboardingDryRunState) -> String? {
        switch state {
        case .idle: return nil
        case .running: return "Planning on your screen"
        case .done(let planned, let instant):
            if instant { return "Ran instantly. Dry run, nothing moved." }
            return "Planned \(planned) step\(planned == 1 ? "" : "s"). Nothing was clicked."
        case .failed(let why): return why
        }
    }

    static func dryRunArguments(task: String, provider: String, instant: Bool, runsDir: String) -> [String] {
        var arguments = ["run", "--text", task, "--provider", provider, "--json", "--no-elements"]
        if instant { arguments.append("--no-screen") }
        arguments += ["--runs-dir", runsDir]
        return arguments
    }

    static let askFirstOn =
        "It asks first before sends, deletes, purchases, payments and passwords."
    static let askFirstOff = "Asking first is off. Turn it on in Settings > Safety."
    static let escNote = "Press Esc twice to stop everything, any time."
    static let memoryDetail = "Kept on this Mac. A short summary goes with each request."
    static let loginDetailBundled = "Starts OpenDive when you log in."
    static let loginDetailUnbundled = "Available once OpenDive runs as an app from its bundle."
    static let openShortcutFallback =
        "Open OpenDive any time from its menu-bar icon, or open the app again from Finder."
    static let openShortcutLine = "opens OpenDive from any app, even when its menu-bar icon is hidden."

    static func askFirstText(_ on: Bool) -> String { on ? askFirstOn : askFirstOff }

    static func loginDetail(bundled: Bool) -> String {
        bundled ? loginDetailBundled : loginDetailUnbundled
    }

    /// "Open OpenDive at login" toggle (LOGIN-1's LoginItem can replace the
    /// bare UserDefaults binding later); the note comes from the bundle state.
    static let loginKey = "opendive.openAtLogin"
    static let memoryKey = "opendive.memoryEnabled"
    static let confirmRiskyKey = "opendive.confirmRisky"
}

/// Runs `opendive run --json` (dry run, nothing is posted) off the main
/// thread and reports the one-line result.
final class OnboardingDryRunModel: ObservableObject {
    @Published private(set) var state: OnboardingDryRunState = .idle

    /// A stub in tests; default runs the CLI.
    var run: (String, String, Bool, @escaping ([String]) -> Void) -> Void = {
        task, provider, instant, done in
        OnboardingDryRunModel.runCLI(task: task, provider: provider, instant: instant, done: done)
    }

    func start(task: String, provider: String, instant: Bool) {
        guard state != .running else { return }
        state = .running
        run(task, provider, instant) { [weak self] lines in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let result = OnboardingDryRunParser.result(from: lines) else {
                    self.state = .failed("The dry run did not answer. Try again.")
                    return
                }
                if result.stop == "done" {
                    self.state = .done(planned: result.planned, instant: instant)
                } else {
                    self.state = .failed("The dry run stopped early (\(result.stop)).")
                }
            }
        }
    }

    static func runCLI(
        task: String, provider: String, instant: Bool, done: @escaping ([String]) -> Void
    ) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: BrainModel.brainPath)
        process.arguments = OnboardingPracticeCopy.dryRunArguments(
            task: task, provider: provider, instant: instant,
            runsDir: NSTemporaryDirectory() + "opendive-practice")
        process.environment = BrainModel.childEnvironment()
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        DispatchQueue.global(qos: .userInitiated).async {
            var text = ""
            do {
                try process.run()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                text = String(decoding: data, as: UTF8.self)
            } catch {
                DispatchQueue.main.async { done([]) }
                return
            }
            let lines = text.split(separator: "\n").map(String.init)
            DispatchQueue.main.async { done(lines) }
        }
    }
}

// MARK: - The Practice step

/// The optional Practice page body: the scripted Directory stage, "Show me",
/// the dry run on your own screen (only after consent), the Mode segments,
/// the Esc / ask-first safety rows, the login and memory switches and the
/// open-shortcut line. Self-contained: the shell owns the title, the footer
/// (Back / Done) and the consent note.
struct OnboardingPracticeStepView: View {
    @EnvironmentObject var model: BrainModel
    /// The shell's consent state: a dry run on the real screen is offered only
    /// once the disclosure is accepted.
    var consentGiven: Bool = true
    /// SHR-4's working "open command box" shortcut (nil: fallback line).
    var openShortcut: String? = nil
    /// Its conflict / problem note, shown under the line.
    var openShortcutNote: String? = nil
    /// The scripted stage's phase; the shell draws the stage in the hero band.
    @Binding var phase: OnboardingPracticePhase

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var guideTask: Task<Void, Never>?
    @StateObject private var dryRun = OnboardingDryRunModel()
    @AppStorage(OnboardingPracticeCopy.confirmRiskyKey) private var confirmRisky = true
    @AppStorage(OnboardingPracticeCopy.memoryKey) private var memoryEnabled = true
    @AppStorage(OnboardingPracticeCopy.loginKey) private var openAtLogin = false

    init(
        consentGiven: Bool = true,
        openShortcut: String? = nil,
        openShortcutNote: String? = nil,
        phase: Binding<OnboardingPracticePhase> = .constant(.idle)
    ) {
        self.consentGiven = consentGiven
        self.openShortcut = openShortcut
        self.openShortcutNote = openShortcutNote
        _phase = phase
    }

    private var bundled: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    private var hasKey: Bool {
        let spec = model.provider.trimmingCharacters(in: .whitespaces)
        if spec.isEmpty || spec == "demo" || spec.hasPrefix("fake:") { return false }
        if spec.hasPrefix("chatgpt:") { return true }
        if spec.hasPrefix("ollama:") { return false }
        return AppEnv.value(Keychain.accountName(forProvider: spec)) != nil
    }

    private var modeBinding: Binding<String> {
        Binding(
            get: { model.mode == "guide" ? "guide" : "background" },
            set: { model.mode = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    runGuide()
                } label: {
                    Label(
                        OnboardingPracticeCopy.showMeTitle(phase),
                        systemImage: "play.fill"
                    )
                    .labelStyle(.titleAndIcon)
                }
                .buttonStyle(OnboardingSecondaryButtonStyle())
                .disabled(phase.running)
                .onboardingControl(
                    OnboardingPracticeCopy.showMeTitle(phase),
                    hint:
                        "OpenDive searches a practice directory in the picture above. Nothing on your Mac is touched."
                )
                Text(phase.caption)
                    .font(.body.weight(.medium))
                    .foregroundStyle(OnboardingStyle.ink2)
                    .onboardingLabel("Practice: \(phase.caption)")
            }

            HStack(spacing: 10) {
                Button(OnboardingPracticeCopy.dryRunTitle(hasKey: hasKey)) { startDryRun() }
                    .buttonStyle(OnboardingTextButtonStyle(accent: true))
                    .disabled(!consentGiven || dryRun.state == .running)
                    .onboardingControl(
                        OnboardingPracticeCopy.dryRunTitle(hasKey: hasKey),
                        hint: OnboardingPracticeCopy.dryRunHint(hasKey: hasKey))
                if let line = OnboardingPracticeCopy.dryRunLine(dryRun.state) {
                    Text(line)
                        .font(.callout)
                        .foregroundStyle(OnboardingStyle.ink2)
                        .lineLimit(2)
                        .onboardingLabel(line)
                }
            }

            HStack(spacing: 12) {
                Text("Mode").font(.callout.weight(.semibold)).foregroundStyle(OnboardingStyle.ink2)
                Picker("Mode", selection: modeBinding) {
                    Text("Background: acts for you").tag("background")
                    Text("Guide: points, you click").tag("guide")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 320)
                .onboardingControl(
                    "Mode",
                    hint: "Chooses whether OpenDive acts for you or points while you click.",
                    value: modeBinding.wrappedValue == "guide"
                        ? "Guide: points, you click" : "Background: acts for you")
            }

            VStack(alignment: .leading, spacing: 6) {
                safetyRow(
                    lead: HStack(spacing: 4) { keycap("esc"); keycap("esc") },
                    text: OnboardingPracticeCopy.escNote,
                    spoken: "Press Escape twice to stop everything, any time.")
                safetyRow(
                    lead: Image(systemName: "hand.raised.fill")
                        .font(.system(size: 16, weight: .semibold)),
                    text: OnboardingPracticeCopy.askFirstText(confirmRisky))
            }

            VStack(spacing: 10) {
                Toggle(isOn: $openAtLogin) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Open OpenDive at login").font(.body.weight(.semibold))
                            .foregroundStyle(OnboardingStyle.ink)
                        Text(OnboardingPracticeCopy.loginDetail(bundled: bundled))
                            .font(.callout)
                            .foregroundStyle(OnboardingStyle.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                .onboardingControl(
                    "Open OpenDive at login", hint: "Starts OpenDive when you log in",
                    value: openAtLogin ? "On" : "Off")
                Toggle(isOn: $memoryEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Remember my recent tasks").font(.body.weight(.semibold))
                            .foregroundStyle(OnboardingStyle.ink)
                        Text(OnboardingPracticeCopy.memoryDetail)
                            .font(.callout)
                            .foregroundStyle(OnboardingStyle.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                .onboardingControl(
                    "Remember my recent tasks",
                    hint: "Memory of your recent tasks and stated preferences",
                    value: memoryEnabled ? "On" : "Off")
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 14).fill(OnboardingStyle.card))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(OnboardingStyle.line, lineWidth: 1))

            openLine
        }
        .onDisappear { guideTask?.cancel() }
    }

    private func keycap(_ text: String) -> some View {
        Text(text)
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 8)
            .frame(minHeight: 24)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.secondary.opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.3), lineWidth: 1))
    }

    private func safetyRow<Lead: View>(lead: Lead, text: String, spoken: String? = nil) -> some View {
        HStack(spacing: 12) {
            lead.frame(width: 78, alignment: .leading).accessibilityHidden(true)
            Text(text)
                .font(.body.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .onboardingLabel(spoken ?? text)
    }

    private var openLine: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if let open = openShortcut { keycap(open) }
                Text(openShortcut == nil ? OnboardingPracticeCopy.openShortcutFallback : OnboardingPracticeCopy.openShortcutLine)
                    .font(.body.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = openShortcutNote {
                Label(note, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .onboardingLabel(
            (openShortcut.map { "Press \($0) to " + OnboardingPracticeCopy.openShortcutLine }
                ?? OnboardingPracticeCopy.openShortcutFallback)
                + (openShortcutNote.map { " " + $0 } ?? ""))
    }

    private func runGuide() {
        guideTask?.cancel()
        guideTask = Task { @MainActor in
            for next in OnboardingPracticePhase.script {
                withAnimation(reduceMotion ? nil : .spring(response: 0.6, dampingFraction: 0.8)) {
                    phase = next
                }
                AccessibilityNotification.Announcement(next.caption).post()
                do { try await Task.sleep(for: .milliseconds(reduceMotion ? 700 : 1100)) } catch { return }
            }
        }
    }

    private func startDryRun() {
        guard consentGiven, dryRun.state != .running else { return }
        let request = OnboardingPracticeCopy.dryRunRequest(provider: model.provider, hasKey: hasKey)
        dryRun.start(task: request.task, provider: request.provider, instant: request.instant)
    }
}

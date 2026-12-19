import AppKit
import AVFoundation
import Combine
import DisclosureCore
import HotkeyCore
import ModelCore
import SwiftUI

/// The Settings window (⌘,): a sidebar of panes and grouped forms, 700×520
/// when the hosting window is that size. Existing `@AppStorage` keys
/// (`opendive.sttLanguage`, `opendive.speakReplies`, `opendive.speechVoice`,
/// `opendive.hotkeyKeyCode` …) and the `BrainModel` bindings (`provider`,
/// `mode`, `checkForUpdate`) drive the same behaviour as before; the new
/// controls write `SettingsKeys` (see SettingsControls.swift).
struct SettingsView: View {
    @EnvironmentObject var model: BrainModel

    static let repoURL = "https://github.com/subindesign/opendive"

    /// CFBundleShortVersionString of the running app; "?" when unbundled
    /// (`swift run` has no Info.plist).
    static var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
    }

    /// Kept for callers that used the old SettingsView helpers.
    typealias PrivateAppOption = SettingsPrivacyTab.PrivateAppOption
    static let liveVendors = SettingsModelTab.liveVendors
    static func runningPrivateApps() -> [PrivateAppOption] {
        SettingsPrivacyTab.runningPrivateApps()
    }

    /// Settings panes in sidebar order.
    private enum SettingsTab: String, CaseIterable, Identifiable {
        case general = "General"
        case model = "Model"
        case voice = "Voice"
        case safety = "Safety"
        case shortcuts = "Shortcuts"
        case privacy = "Privacy"
        case updates = "Updates"
        case about = "About"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .general: return "gearshape.fill"
            case .model: return "cpu"
            case .voice: return "waveform"
            case .safety: return "checkmark.shield.fill"
            case .shortcuts: return "command"
            case .privacy: return "lock.fill"
            case .updates: return "arrow.down.circle.fill"
            case .about: return "info.circle.fill"
            }
        }

        var color: Color {
            switch self {
            case .general: return .gray
            case .model: return .blue
            case .voice: return .teal
            case .safety: return .orange
            case .shortcuts: return .indigo
            case .privacy: return .green
            case .updates: return .purple
            case .about: return .gray
            }
        }
    }

    @State private var tab: SettingsTab = SettingsView.initialTab

    /// Which pane opens first; `OPENDIVE_SETTINGS_TAB` (e.g. for `--shot`) can
    /// name any pane, otherwise General.
    private static var initialTab: SettingsTab {
        let wanted = (ProcessInfo.processInfo.environment["OPENDIVE_SETTINGS_TAB"] ?? "").lowercased()
        return SettingsTab.allCases.first { $0.rawValue.lowercased() == wanted } ?? .general
    }

    // The tab strip is drawn directly (a left sidebar of tabs) rather than
    // with SwiftUI's `TabView`: on macOS 26 a TabView inside a plain AppKit
    // window moves its items into the title-bar toolbar and collapses the
    // tabs into an overflow menu, so no tab would be visible at this size.
    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
        }
        .frame(minWidth: 560, idealWidth: 700, minHeight: 460, idealHeight: 520)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(SettingsTab.allCases) { item in
                Button {
                    tab = item
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: item.icon)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 20, height: 20)
                            .background(RoundedRectangle(cornerRadius: 5).fill(item.color.opacity(0.85)))
                        Text(item.rawValue).font(.system(size: 13))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(tab == item ? Color.accentColor.opacity(0.18) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(tab == item ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(width: 168)
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(tab.rawValue)
                .font(.system(size: 20, weight: .semibold))
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 2)
            tabContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch tab {
        case .general: SettingsGeneralTab()
        case .model: SettingsModelTab()
        case .voice: SettingsVoiceTab()
        case .safety: SettingsSafetyTab()
        case .shortcuts: SettingsShortcutsTab()
        case .privacy: SettingsPrivacyTab()
        case .updates: SettingsUpdatesTab()
        case .about: SettingsAboutTab()
        }
    }

    /// Mode summary shared by Settings, the main window and the popover.
    static func modeExplanation(_ mode: String) -> String {
        switch mode {
        case "dry-run":
            return "Shows what it would do. Nothing is clicked."
        case "background":
            return "Acts in your apps while you keep working. Your pointer stays put."
        case "drive":
            return "Uses your real mouse and keyboard. Move to take over."
        case "guide":
            return "Explains, points and draws. You do the clicking; it never acts."
        default:
            return "Unknown mode “\(mode)” — the brain treats it as dry-run."
        }
    }
}

// MARK: - General

struct SettingsGeneralTab: View {
    @EnvironmentObject var model: BrainModel

    @AppStorage(SettingsKeys.driveConsent) private var driveConsent = false
    @AppStorage(SettingsKeys.speed) private var speed = 0.5
    @AppStorage(SettingsKeys.showBuddy) private var showBuddy = true
    @AppStorage(SettingsKeys.followCursor) private var followCursor = true
    @AppStorage(SettingsKeys.drawingOn) private var drawingOn = true
    @AppStorage(SettingsKeys.drawingsVisible) private var drawingsVisible = false
    @AppStorage(SettingsKeys.cursorSpeed) private var cursorSpeed = CursorSpeed.normal.rawValue
    @AppStorage(SettingsKeys.autoStartBrain) private var autoStartBrain = true
    @AppStorage(SettingsKeys.brainURL) private var brainURL = ""

    @StateObject private var loginItem = LoginItemModel()
    @State private var brainURLEditing = ""

    /// The mode picker: Drive cannot be selected until "Allow Drive mode" is
    /// on in Settings > Safety (SET-33). `BrainModel.mode` enforces the same
    /// rule for programmatic changes.
    private var modeBinding: Binding<String> {
        Binding(
            get: { model.mode },
            set: { new in
                if new == "drive" && !SettingsDefaults.driveConsent { return }
                model.mode = new
            })
    }

    private var remoteBrain: String {
        SettingsDefaults.brainURL
    }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Input mode")
                    ModeSegmentsView(mode: modeBinding, driveAllowed: driveConsent)
                        .frame(maxWidth: 360)
                    SettingsNote(SettingsView.modeExplanation(model.mode))
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("Speed")
                        Spacer(minLength: 8)
                        Text("Careful").font(.caption).foregroundStyle(.secondary)
                        Slider(value: $speed, in: 0...1, step: 0.5)
                            .frame(width: 150)
                            .accessibilityLabel("Speed")
                        Text("Fast").font(.caption).foregroundStyle(.secondary)
                    }
                    SettingsNote("Careful waits for the screen to settle after every step.")
                }
                Toggle("Show the buddy", isOn: $showBuddy)
                Toggle("Follow my cursor when idle", isOn: $followCursor)
            } header: {
                SettingsSectionHeader("Behaviour")
            }

            Section {
                Toggle(isOn: $drawingOn) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Let OpenDive draw on my screen")
                        Text(
                            "Boxes, arrows, numbered steps, notes and written answers. Esc clears them; click one to dismiss it."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Toggle(isOn: $drawingsVisible) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Let the model see its drawings")
                        Text(
                            "On: the drawings are in the screenshots, so the model can check where it drew. Private mode never includes them."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Picker("Pointer speed", selection: $cursorSpeed) {
                    ForEach(CursorSpeed.allCases) { speed in
                        Text(speed.title).tag(speed.rawValue)
                    }
                }
                .pickerStyle(.segmented)
            } header: {
                SettingsSectionHeader("Drawing on screen")
            }

            Section {
                Toggle(
                    "Open OpenDive at login",
                    isOn: Binding(
                        get: { loginItem.isOn },
                        set: { loginItem.set($0) })
                )
                .disabled(!loginItem.available)
                if let note = loginItem.note {
                    SettingsNote(note)
                }
            } header: {
                SettingsSectionHeader("Startup")
            }

            Section {
                SafetyRows()
            } header: {
                SettingsSectionHeader("Safety")
            }

            Section {
                HStack(spacing: 6) {
                    Circle()
                        .fill(model.connection.tint)
                        .frame(width: 8, height: 8)
                    Text("Brain: \(model.connection.label)")
                    if model.connection == .notReachable {
                        Button("Retry") { model.retryConnection() }
                            .controlSize(.small)
                    }
                    Spacer(minLength: 0)
                }
                if let reason = model.connectionReason {
                    SettingsNote(reason)
                }
                if remoteBrain.isEmpty {
                    SettingsRow(title: "Brain URL") {
                        Text("Local brain (opendive serve)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    SettingsNote(
                        "The local brain is started on this Mac; its URL is chosen when it starts. "
                            + "A remote brain (--brain-url / OPENDIVE_BRAIN_URL) can be edited here.")
                } else {
                    HStack(spacing: 8) {
                        TextField("", text: $brainURLEditing, prompt: Text("wss://host:8765"))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                            .onSubmit { saveBrainURL() }
                        Button("Save") { saveBrainURL() }
                            .controlSize(.small)
                            .disabled(
                                brainURLEditing.trimmingCharacters(in: .whitespacesAndNewlines)
                                    == remoteBrain)
                        Button("Retry") { model.retryConnection() }
                            .controlSize(.small)
                    }
                    SettingsNote("Changing the brain URL reconnects on the next Retry.")
                }
                Toggle("Start the brain automatically", isOn: $autoStartBrain)
                SettingsNote(
                    "Off: OpenDive does not start the local brain; it connects only to a remote brain URL "
                        + "(--brain-url / OPENDIVE_BRAIN_URL).")
                Toggle("Always listen (live session)", isOn: $model.alwaysListen)
                SettingsNote(
                    "On: the always-on voice + screen session (opendive live) starts with the app and "
                        + "comes back if it drops; Esc×2 stops it. Off: start it with the Live button.")
                HStack(spacing: 8) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text(AppLog.fileURL.path)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                    Button("Open log") { openBrainLog() }
                        .controlSize(.small)
                        .help("Open the brain log (~/.opendive/app.log)")
                }
            } header: {
                SettingsSectionHeader("Brain")
            }

            Section {
                SettingsRow(title: "Onboarding") {
                    Button("Run onboarding again") {
                        NotificationCenter.default.post(name: .opendiveOpenOnboarding, object: nil)
                    }
                    .controlSize(.small)
                    .help(
                        "Opens the first-run setup from the start. Your settings and consent stay.")
                }
            } header: {
                SettingsSectionHeader("Setup")
            }
        }
        .formStyle(.grouped)
        .toggleStyle(SettingsSwitch())
        .onAppear {
            loginItem.refresh()
            brainURLEditing = remoteBrain
        }
        .onChange(of: autoStartBrain) { _, _ in model.retryConnection() }
        .onChange(of: driveConsent) { _, on in
            if !on, model.mode == "drive" {
                model.mode = "background"
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
        { _ in
            loginItem.refresh()
        }
    }

    private func saveBrainURL() {
        let trimmed = brainURLEditing.trimmingCharacters(in: .whitespacesAndNewlines)
        brainURL = trimmed
        model.retryConnection()
    }

    /// Open the brain log in the default app; create the file first so the
    /// button also works on a fresh install.
    private func openBrainLog() {
        let url = AppLog.fileURL
        AppPrivateFiles.prepareFile(url)
        NSWorkspace.shared.open(url)
    }
}

// MARK: - Safety

/// The Safety controls shared by Settings > General and Settings > Safety
/// (SET-30..35): ask-first, countdown stepper, Allow Drive mode, the always-on
/// stop row and pointer tolerance.
struct SafetyRows: View {
    @EnvironmentObject var model: BrainModel
    @AppStorage(SettingsKeys.confirmRisky) private var confirmRisky = true
    @AppStorage(SettingsKeys.confirmTimeoutSeconds) private var confirmTimeout = 3
    @AppStorage(SettingsKeys.driveConsent) private var driveConsent = false
    @AppStorage(SettingsKeys.pointerTolerance) private var pointerTolerance = "standard"

    private var toleranceNote: String {
        SettingsDefaults.pointerTolerance.note + " Used in Drive and Dry-run."
    }

    var body: some View {
        Toggle(isOn: $confirmRisky) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Ask before sending, deleting, paying or entering a password")
                Text(
                    "Off: OpenDive asks only before quitting an app or closing a window or tab. "
                        + "The Rust gate's hard denies still apply."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        Stepper(value: $confirmTimeout, in: 1...10) {
            HStack(spacing: 8) {
                Text("Countdown")
                Spacer(minLength: 8)
                Text("\(confirmTimeout) s")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        SettingsNote(
            "How long a confirmation waits. If you don't choose Now, OpenDive does not do it.")
        Toggle(isOn: $driveConsent) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Allow Drive mode")
                Text("Drive uses your real mouse and keyboard. Press Esc twice to stop.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: driveConsent) { _, on in
            if !on, model.mode == "drive" { model.mode = "background" }
        }
        SettingsRow(title: "Stop") {
            HStack(spacing: 6) {
                Keycap(text: "Esc Esc")
                Text("Esc twice, always on")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .help(
                "Press Esc twice within one second to stop the current task, cut a spoken reply "
                    + "and cancel listening. Always on; it cannot be changed.")
        }
        VStack(alignment: .leading, spacing: 4) {
            Picker("Pointer tolerance", selection: $pointerTolerance) {
                ForEach(PointerTolerance.allCases, id: \.self) { tolerance in
                    Text(tolerance.title).tag(tolerance.rawValue)
                }
            }
            .pickerStyle(.segmented)
            SettingsNote(toleranceNote)
        }
    }
}

struct SettingsSafetyTab: View {
    var body: some View {
        Form {
            Section {
                SafetyRows()
            } header: {
                SettingsSectionHeader("Safety")
            }
            Section {
                SettingsNote(
                    "Dry-run and Guide never act. Background posts input to the frontmost app without "
                        + "moving the pointer. Drive moves the real pointer and types.")
                SettingsNote(
                    "The gate itself lives in the Rust core (crates/opendive-core); the app and the "
                        + "brain only show what its verdict allows.")
            } header: {
                SettingsSectionHeader("Modes and the gate")
            }
        }
        .formStyle(.grouped)
        .toggleStyle(SettingsSwitch())
    }
}

// MARK: - Shortcuts

struct SettingsShortcutsTab: View {
    @State private var talkSpec = HotkeySpec.current()
    @State private var openSpec: HotkeySpec? = ShortcutStore.open
    @State private var stopSpec: HotkeySpec? = ShortcutStore.stop
    @State private var defaultTalkSpec = HotkeySpec.defaultSpec()
    /// SHR-4: the shared open-command-box status AppDelegate updates after
    /// registering the chord (`OpenShortcutState`, also read by the popover
    /// and the practice page). `problem` is non-nil when the saved chord
    /// cannot work on this Mac.
    @ObservedObject private var openStatus = OpenShortcutState.shared

    private var otherThanTalk: [(name: String, spec: HotkeySpec)] {
        var out: [(name: String, spec: HotkeySpec)] = []
        if let openSpec { out.append((name: "Open the command box", spec: openSpec)) }
        if let stopSpec { out.append((name: "Stop everything", spec: stopSpec)) }
        return out
    }

    private var otherThanOpen: [(name: String, spec: HotkeySpec)] {
        var out: [(name: String, spec: HotkeySpec)] = [(name: "Push to talk", spec: talkSpec)]
        if let stopSpec { out.append((name: "Stop everything", spec: stopSpec)) }
        return out
    }

    private var otherThanStop: [(name: String, spec: HotkeySpec)] {
        var out: [(name: String, spec: HotkeySpec)] = [(name: "Push to talk", spec: talkSpec)]
        if let openSpec { out.append((name: "Open the command box", spec: openSpec)) }
        return out
    }

    var body: some View {
        Form {
            Section {
                SettingsRow(title: "Push to talk (hold)") {
                    ShortcutRecorderView(
                        current: talkSpec, others: otherThanTalk, clearable: false
                    ) { spec in
                        guard let spec else { return }
                        UserDefaults.standard.set(
                            Int(spec.keyCode), forKey: HotkeySpec.keyCodeDefaultsKey)
                        UserDefaults.standard.set(
                            Int(spec.flags.rawValue), forKey: HotkeySpec.modifiersDefaultsKey)
                        talkSpec = HotkeySpec.current()
                        NotificationCenter.default.post(
                            name: HotkeySpec.didChangeNotification, object: nil)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Open the command box")
                    HStack {
                        Spacer(minLength: 0)
                        ShortcutRecorderView(
                            current: openSpec, others: otherThanOpen, clearable: true
                        ) { spec in
                            ShortcutStore.save(
                                spec, keyCodeKey: ShortcutStore.openKeyCode,
                                modifiersKey: ShortcutStore.openModifiers)
                            openSpec = ShortcutStore.open
                            NotificationCenter.default.post(
                                name: HotkeySpec.didChangeNotification, object: nil)
                        }
                    }
                }
                if openSpec == nil {
                    SettingsNote(
                        "No shortcut opens the command box from other apps. The menu-bar icon still does.")
                }
                if let note = openStatus.problem {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if openSpec != nil {
                    SettingsNote(
                        "Opens the command box from any app, even when OpenDive's menu-bar icon is hidden. "
                            + "Pick another if macOS or another app already uses it.")
                }
                SettingsRow(title: "Stop everything") {
                    HStack(spacing: 6) {
                        Keycap(text: "Esc Esc")
                        Text("Esc twice, always on")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .help(
                        "Press Esc twice within one second to stop the current task, cut a spoken reply "
                            + "and cancel listening. Always on; it cannot be changed.")
                }
                SettingsRow(title: "Also stop with") {
                    ShortcutRecorderView(current: stopSpec, others: otherThanStop, clearable: true) {
                        spec in
                        ShortcutStore.save(
                            spec, keyCodeKey: ShortcutStore.stopKeyCode,
                            modifiersKey: ShortcutStore.stopModifiers)
                        stopSpec = ShortcutStore.stop
                        NotificationCenter.default.post(
                            name: HotkeySpec.didChangeNotification, object: nil)
                    }
                }
                SettingsRow(title: "Confirm / cancel") {
                    HStack(spacing: 6) {
                        Keycap(text: "Return")
                        Keycap(text: "Esc")
                    }
                    .help(
                        "Esc cancels the confirmation pill; Return does not approve it.")
                }
                SettingsNote(
                    "Esc twice always stops everything and cannot be changed. Shortcuts macOS already "
                        + "uses (Spotlight, screenshots, app switching and others) are refused; ⌃Space "
                        + "is kept with a warning because macOS uses it for the input source when more "
                        + "than one is enabled.")
                HStack(spacing: 8) {
                    Button("Reset to default") { resetTalk() }
                        .controlSize(.small)
                        .help("Restore the talk shortcut to \(defaultTalkSpec.symbol)")
                    if talkSpec != defaultTalkSpec {
                        Button("Restore \(defaultTalkSpec.symbol)") { resetTalk() }
                            .controlSize(.small)
                    }
                    if openSpec != ShortcutStore.defaultOpen {
                        Button("Restore \(ShortcutStore.defaultOpen?.symbol ?? "⌘⇧Space")") {
                            restoreOpen()
                        }
                        .controlSize(.small)
                    }
                    Spacer(minLength: 0)
                }
            } header: {
                SettingsSectionHeader("Keys")
            }

            Section {
                SettingsNote(
                    "Click Change and press a key with at least one modifier (⌃, ⌥, ⌘ or ⇧). "
                        + "Esc cancels; a shortcut macOS already uses is refused and the old one is kept.")
                SettingsNote(
                    "OPENDIVE_HOTKEY overrides the saved chord — e.g. ctrl+space or cmd+shift+k — set it with "
                        + "`launchctl setenv OPENDIVE_HOTKEY …` and relaunch the app. Default: ⌥Space, or "
                        + "⌃⇧Space when more than one keyboard input source is enabled (macOS switches input "
                        + "sources on ⌃Space).")
            } header: {
                SettingsSectionHeader("How recording works")
            }
        }
        .formStyle(.grouped)
        .toggleStyle(SettingsSwitch())
        .onReceive(NotificationCenter.default.publisher(for: HotkeySpec.didChangeNotification)) { _ in
            talkSpec = HotkeySpec.current()
            openSpec = ShortcutStore.open
            stopSpec = ShortcutStore.stop
        }
    }

    private func resetTalk() {
        let spec = defaultTalkSpec
        UserDefaults.standard.set(Int(spec.keyCode), forKey: HotkeySpec.keyCodeDefaultsKey)
        UserDefaults.standard.set(Int(spec.flags.rawValue), forKey: HotkeySpec.modifiersDefaultsKey)
        talkSpec = HotkeySpec.current()
        NotificationCenter.default.post(name: HotkeySpec.didChangeNotification, object: nil)
    }

    /// SHR-4: put the open chord back to the default ⌘⇧Space.
    private func restoreOpen() {
        ShortcutStore.save(
            ShortcutStore.defaultOpen, keyCodeKey: ShortcutStore.openKeyCode,
            modifiersKey: ShortcutStore.openModifiers)
        openSpec = ShortcutStore.open
        NotificationCenter.default.post(name: HotkeySpec.didChangeNotification, object: nil)
    }
}

// MARK: - Voice

/// Settings > Voice (SET-15..SET-19, SET-21..SET-25): microphone, speech to
/// text (local toggle, language), speech recognition (Understand speech with),
/// the local model installer rows and spoken replies. The model catalogue and
/// installer are the same `OnboardingSpeechModelsModel` the onboarding Voice
/// page uses (`opendive speech-model status|install|remove`).
struct SettingsVoiceTab: View {
    @AppStorage(SettingsKeys.microphoneUID) private var microphoneUID = ""
    @AppStorage(SettingsKeys.voiceLocal) private var voiceLocal = false
    @AppStorage(SettingsKeys.sttLanguage) private var sttLanguage = ""
    @AppStorage(SettingsKeys.speechModel) private var speechModel = ""
    @AppStorage(SettingsKeys.speakReplies) private var speakReplies = false
    @AppStorage(SettingsKeys.voiceEngine) private var voiceEngine = SpeechEngineKind.system.rawValue
    @AppStorage(SettingsKeys.speechVoice) private var speechVoice = ""
    @AppStorage(SettingsKeys.speechRate) private var speechRate = 0.5

    @StateObject private var speechModels = OnboardingSpeechModelsModel()
    @State private var microphones: [MicrophoneDevice] = []
    @State private var openAIKeySaved = false

    private var engine: SpeechEngineKind {
        SpeechEngineKind(rawValue: voiceEngine) ?? .system
    }

    private var microphoneOptions: [(uid: String, name: String)] {
        MicrophoneChoice.options(savedUID: microphoneUID, devices: microphones)
    }

    /// "Detect automatically" + the languages; a stored code outside the list
    /// (typed on an older build or set by env) stays selectable.
    private var languageOptions: [(code: String, name: String)] {
        var out = SettingsVoiceCopy.languages
        let code = sttLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        if !code.isEmpty, !out.contains(where: { $0.code == code }) {
            out.append((code, code))
        }
        return out
    }

    /// Installed local models offered in "Understand speech with": ready ones,
    /// plus the saved pick while its state is still loading.
    private var installedModels: [OnboardingSpeechCatalogueEntry] {
        speechModels.flow.catalogue.filter {
            speechModels.state($0.spec) == .ready || $0.spec == speechModel
        }
    }

    private var selectedModelName: String? {
        guard !speechModel.isEmpty else { return nil }
        return speechModels.flow.catalogue.first { $0.spec == speechModel }?.name ?? speechModel
    }

    private var systemVoices: [(id: String, name: String)] { SpeechReplyVoices.systemVoices() }

    private var voiceOptions: [(id: String, title: String)] {
        SpeechReplyVoices.options(engine: engine, systemVoices: systemVoices)
    }

    /// The voice list plus a fallback row when the saved id belongs to the
    /// other engine or is no longer installed (never an invalid Picker tag).
    private var voicePickerOptions: [(id: String, title: String)] {
        var out = voiceOptions
        let stored = speechVoice.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stored.isEmpty, !out.contains(where: { $0.id == stored }) {
            out.append((stored, stored.capitalized))
        }
        return out
    }

    var body: some View {
        Form {
            Section {
                SettingsRow(title: "Microphone") {
                    Picker("Microphone", selection: $microphoneUID) {
                        ForEach(microphoneOptions, id: \.uid) { option in
                            Text(option.name).tag(option.uid)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 200)
                }
                SettingsRow(title: "Format") {
                    Text(SettingsVoiceCopy.formatLine)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                SettingsNote(SettingsVoiceCopy.microphoneNote)
            } header: {
                SettingsSectionHeader("Voice")
            }

            Section {
                Toggle(isOn: $voiceLocal) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(SettingsVoiceCopy.localToggleTitle)
                        Text(SettingsVoiceCopy.voiceLocalExplanation)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let name = selectedModelName {
                            Text(SettingsVoiceCopy.pickedModelNote(name: name))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                SettingsRow(title: "Language") {
                    Picker("Language", selection: $sttLanguage) {
                        ForEach(languageOptions, id: \.code) { language in
                            Text(language.name).tag(language.code)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 180)
                }
                SettingsNote(SettingsVoiceCopy.languageNote)
            } header: {
                SettingsSectionHeader("Speech to text")
            }

            Section {
                ViewThatFits(in: .horizontal) {
                    SettingsRow(title: "Understand speech with") {
                        speechModelPicker.frame(width: 210)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Understand speech with")
                        speechModelPicker.frame(maxWidth: 260, alignment: .leading)
                    }
                }
                SettingsNote(SettingsVoiceCopy.speechModelNote(selectedModel: speechModel))
            } header: {
                SettingsSectionHeader("Speech recognition")
            }

            Section {
                modelsSection
            } header: {
                SettingsSectionHeader("Models on this Mac")
            }

            Section {
                Toggle(isOn: $speakReplies) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Speak replies")
                        Text(SettingsVoiceCopy.speakRepliesDetail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                SettingsRow(title: "Voice engine") {
                    Picker("Voice engine", selection: $voiceEngine) {
                        ForEach(SpeechEngineKind.allCases) { kind in
                            Text(kind.title).tag(kind.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 180)
                    .disabled(!speakReplies)
                }
                SettingsRow(title: "Voice") {
                    Picker("Voice", selection: $speechVoice) {
                        Text("Default").tag("")
                        ForEach(voicePickerOptions, id: \.id) { option in
                            Text(option.title).tag(option.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 240)
                    .disabled(!speakReplies)
                }
                HStack(spacing: 8) {
                    Text("Rate").accessibilityHidden(true)
                    Spacer(minLength: 8)
                    Text("Slow").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $speechRate, in: 0...1)
                        .frame(width: 150)
                        .accessibilityLabel("Speech rate")
                    Text("Fast").font(.caption).foregroundStyle(.secondary)
                }
                .disabled(!speakReplies)
                SettingsRow(title: "Test") {
                    Button("Test voice") { testVoice() }
                        .controlSize(.small)
                        .disabled(!speakReplies)
                        .help(
                            "Speaks a short sentence with the selected voice; no microphone needed.")
                }
                SettingsNote(
                    SettingsVoiceCopy.engineNote(
                        engine: voiceEngine, openAIKeySaved: openAIKeySaved))
            } header: {
                SettingsSectionHeader("Spoken replies")
            }
        }
        .formStyle(.grouped)
        .toggleStyle(SettingsSwitch())
        .onAppear { refresh() }
        .onChange(of: voiceEngine) { _, _ in speechVoice = "" }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
        { _ in
            microphones = AudioInputDevices.all()
            openAIKeySaved = Keychain.get("OPENAI_API_KEY") != nil
        }
    }

    // MARK: Models on this Mac (SET-19)

    private var speechModelPicker: some View {
        Picker("Understand speech with", selection: $speechModel) {
            Text("Cloud").tag("")
            ForEach(installedModels) { entry in
                Text(SettingsVoiceCopy.modelTitle(name: entry.name)).tag(entry.spec)
            }
            if !speechModel.isEmpty,
                !installedModels.contains(where: { $0.spec == speechModel })
            {
                Text(SettingsVoiceCopy.modelTitle(name: speechModel)).tag(speechModel)
            }
        }
        .labelsHidden()
    }

    @ViewBuilder
    private var modelsSection: some View {
        if !speechModels.available {
            SettingsNote(SettingsVoiceCopy.unsupported)
        } else {
            if speechModels.needsRuntime {
                SettingsNote(SettingsVoiceCopy.noRuntime)
            }
            if speechModels.flow.catalogue.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(SettingsVoiceCopy.loadingModels)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(speechModels.flow.catalogue) { model in
                    modelRow(model)
                }
            }
        }
    }

    private func modelRow(_ model: OnboardingSpeechCatalogueEntry) -> some View {
        let state = speechModels.state(model.spec)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(model.name)
                Text(model.size)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                modelAction(model, state: state)
            }
            if case .failed(let why) = state {
                Text(why)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if speechModels.removalErrors[model.spec] == nil {
                Text(model.note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let why = speechModels.removalErrors[model.spec] {
                Text(why)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func modelAction(
        _ model: OnboardingSpeechCatalogueEntry, state: OnboardingSpeechModelState
    ) -> some View {
        switch state {
        case .checking, .unavailable:
            if speechModels.available, !speechModels.needsRuntime {
                ProgressView().controlSize(.small)
            }
        case .missing, .failed:
            Button(state == .missing ? "Download" : "Try again") {
                speechModels.install(model.spec) { speechModel = model.spec }
            }
            .controlSize(.small)
            .disabled(
                speechModels.working != nil || speechModels.needsRuntime || !speechModels.available)
        case .downloading(let progress):
            HStack(spacing: 6) {
                ProgressView(value: progress)
                    .frame(width: 110)
                Text("\(Int(progress * 100)) %")
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Button("Cancel") { speechModels.cancel() }
                    .controlSize(.small)
            }
        case .ready:
            HStack(spacing: 6) {
                if speechModel == model.spec {
                    Text("In use")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                if speechModels.removing == model.spec {
                    ProgressView().controlSize(.small)
                }
                Button("Remove") {
                    if speechModel == model.spec { speechModel = "" }
                    speechModels.remove(model.spec)
                }
                .controlSize(.small)
                .disabled(speechModels.working != nil)
            }
        }
    }

    private func refresh() {
        speechModels.refresh()
        microphones = AudioInputDevices.all()
        openAIKeySaved = Keychain.get("OPENAI_API_KEY") != nil
    }

    private func testVoice() {
        SpeechSpeaker.shared.stop()
        let voice = engine == .system ? speechVoice : ""
        SettingsVoiceSpeaker.shared.speak(
            SettingsVoiceSpeaker.sample(voice: voice),
            engine: voiceEngine, voice: voice, rate: speechRate)
    }
}

// MARK: - Updates

struct SettingsUpdatesTab: View {
    @EnvironmentObject var model: BrainModel

    private var checking: Bool { model.updateMessage == "checking for updates..." }

    var body: some View {
        Form {
            Section {
                SettingsRow(title: "OpenDive \(SettingsView.appVersion)") {
                    Button("Check for Updates") { model.checkForUpdate(manual: true) }
                        .controlSize(.small)
                        .disabled(checking)
                }
                if let message = model.updateMessage {
                    HStack(spacing: 6) {
                        if checking { ProgressView().controlSize(.small) }
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let update = model.update, update.available {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.down.circle.fill")
                                .foregroundStyle(Color.accentColor)
                            Text("OpenDive \(update.latest ?? "?") is available")
                                .font(.callout.weight(.semibold))
                            Spacer(minLength: 8)
                            if let link = update.url, let url = URL(string: link) {
                                Button("Release notes") { NSWorkspace.shared.open(url) }
                                    .controlSize(.small)
                                Button("Download") { NSWorkspace.shared.open(url) }
                                    .controlSize(.small)
                            }
                        }
                        SettingsNote(
                            "Download opens the GitHub release page. Installing an update from inside "
                                + "the app is not part of this version yet.")
                    }
                    .padding(8)
                    .background(Color.accentColor.opacity(0.12))
                    .cornerRadius(6)
                }
                SettingsNote(
                    "Checks the GitHub release feed for a newer OpenDive. Nothing downloads without your OK.")
            } header: {
                SettingsSectionHeader("Updates")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - About

struct SettingsAboutTab: View {
    @EnvironmentObject var model: BrainModel
    @State private var reportCopied = false
    @State private var hotkeySymbol = HotkeySpec.current().symbol

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("OpenDive").font(.title2.bold())
                    Text("Version \(SettingsView.appVersion). Open source, model-agnostic.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(
                        "A voice + screen agent for macOS: hold \(hotkeySymbol) to talk, and OpenDive "
                            + "looks at your screen and does the task — dry-run until you pick another mode in Settings."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    if let url = URL(string: SettingsView.repoURL) {
                        Link(SettingsView.repoURL, destination: url)
                            .font(.caption)
                    } else {
                        Text(SettingsView.repoURL).font(.caption).textSelection(.enabled)
                    }
                }
            }

            Section {
                HStack(spacing: 8) {
                    Button("Copy report") {
                        reportCopied = ReportActions.copy(from: model)
                    }
                    .controlSize(.small)
                    Button("Open report…") {
                        NotificationCenter.default.post(name: .opendiveOpenReport, object: nil)
                    }
                    .controlSize(.small)
                    if reportCopied {
                        Text("Copied").font(.caption).foregroundStyle(.green)
                    }
                    Spacer(minLength: 0)
                }
                SettingsNote(DiagnosticReport.contents)
            } header: {
                SettingsSectionHeader("Something not working?")
            }
        }
        .formStyle(.grouped)
        .onReceive(NotificationCenter.default.publisher(for: HotkeySpec.didChangeNotification)) { _ in
            hotkeySymbol = HotkeySpec.current().symbol
        }
    }
}

import AppKit
import CoreGraphics
import Foundation
import HotkeyCore
import ServiceManagement
import SwiftUI

/// UserDefaults keys for Settings (SettingsView and its tabs).
///
/// Existing keys keep the names the rest of the app already reads
/// (`opendive.provider`, `opendive.mode`, `opendive.autoStartBrain`, …).
/// The keys added for the parity Settings controls are all `opendive.*`
/// and are read through `SettingsDefaults` so an absent key means the
/// documented default (which is not always `false`).
enum SettingsKeys {
    // MARK: existing
    static let provider = BrainModel.providerKey
    static let mode = BrainModel.modeKey
    static let liveProvider = BrainModel.liveProviderKey
    static let alwaysListen = BrainModel.alwaysListenKey
    static let autoStartBrain = BrainModel.autoStartBrainKey
    static let privateApp = ScreenStreamer.privateAppKey
    static let speakReplies = SpeechSpeaker.speakRepliesKey
    static let speechVoice = SpeechSpeaker.voiceKey
    static let sttLanguage = "opendive.sttLanguage"
    static let hotkeyKeyCode = HotkeySpec.keyCodeDefaultsKey
    static let hotkeyModifiers = HotkeySpec.modifiersDefaultsKey

    // MARK: Safety
    /// SET-33: Allow Drive mode (default off). Gates Drive in the mode pickers
    /// and refuses `mode = drive` programmatically.
    static let driveConsent = "opendive.driveConsent"
    /// SET-31: ask before sending, deleting, paying or entering a password (default on).
    static let confirmRisky = "opendive.confirmRisky"
    /// SET-32: seconds a confirmation waits (1–10, default 3). Drives the
    /// overlay confirm pill's countdown.
    static let confirmTimeoutSeconds = "opendive.confirmTimeoutSeconds"
    /// SET-35: Sensitive / Standard / Assistive pointer tolerance (`PointerTolerance.rawValue`).
    static let pointerTolerance = "opendive.pointerTolerance"

    // MARK: Voice
    /// SET-15: chosen Core Audio input device UID ("" = system default).
    static let microphoneUID = "opendive.microphoneUID"
    /// SET-16: keep speech-to-text on this Mac (default off).
    static let voiceLocal = "opendive.voiceLocal"
    /// SET-18 / ONB-29: local speech model spec ("" = Cloud).
    static let speechModel = "opendive.speechModel"
    /// SET-21: spoken-replies engine (`SpeechEngineKind.rawValue`, default system).
    static let voiceEngine = "opendive.voiceEngine"
    /// SET-23: spoken-replies rate slider 0…1 (default 0.5).
    static let speechRate = "opendive.speechRate"

    // MARK: General
    /// SET-3: Careful (0) – Fast (1) speed slider (default 0.5).
    static let speed = "opendive.speed"
    /// SET-4: show the cursor companion (default on).
    static let showBuddy = "opendive.showBuddy"
    /// SET-5: companion follows the pointer when idle (default on).
    static let followCursor = "opendive.followCursor"
    /// SET-6: let the model draw on screen (default on).
    static let drawingOn = "opendive.drawingOn"
    /// SET-7: include drawings in streamed frames (default off).
    static let drawingsVisible = "opendive.drawingsVisible"
    /// SET-8: companion flight speed, `CursorSpeed.rawValue` (default normal).
    static let cursorSpeed = "opendive.cursorSpeed"
    /// SET-9: remote brain URL typed in Settings ("" = --brain-url / env / local).
    static let brainURL = "opendive.brainURL"

    // MARK: Privacy
    /// SET-43: let the model see OpenDive's own windows (default off).
    static let seeSelf = "opendive.seeSelf"
    /// MEM-1: remember recent tasks and preferences (default on).
    static let memoryEnabled = "opendive.memoryEnabled"

    // MARK: Shortcuts (optional chords; -1 in the key-code key means "None")
    /// SET-37: "Also stop with" chord (default none).
    static let stopChordKeyCode = "opendive.stopChordKeyCode"
    static let stopChordModifiers = "opendive.stopChordModifiers"
    /// SHR-4: "Open the command box" chord (default ⌘⇧Space).
    static let openChordKeyCode = "opendive.openChordKeyCode"
    static let openChordModifiers = "opendive.openChordModifiers"
}

/// Reads Settings keys with their documented defaults. `UserDefaults.bool`
/// answers false for an unset key, so every default-on toggle goes through
/// here (and through `SettingsDefaults` where another file needs the same
/// answer, e.g. `BrainModel.mode`'s Drive gate).
enum SettingsDefaults {
    static func bool(_ key: String, default fallback: Bool, defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
    }

    static func double(_ key: String, default fallback: Double, defaults: UserDefaults = .standard) -> Double {
        defaults.object(forKey: key) == nil ? fallback : defaults.double(forKey: key)
    }

    static func int(_ key: String, default fallback: Int, defaults: UserDefaults = .standard) -> Int {
        defaults.object(forKey: key) == nil ? fallback : defaults.integer(forKey: key)
    }

    static var driveConsent: Bool { bool(SettingsKeys.driveConsent, default: false) }
    static var confirmRisky: Bool { bool(SettingsKeys.confirmRisky, default: true) }
    static var confirmTimeoutSeconds: Int {
        confirmTimeoutSeconds(in: .standard)
    }
    /// The same answer for an explicit defaults store (tests, previews).
    static func confirmTimeoutSeconds(in defaults: UserDefaults) -> Int {
        min(10, max(1, int(SettingsKeys.confirmTimeoutSeconds, default: 3, defaults: defaults)))
    }
    static var pointerTolerance: PointerTolerance {
        PointerTolerance(rawValue: UserDefaults.standard.string(forKey: SettingsKeys.pointerTolerance) ?? "")
            ?? .standard
    }
    static var speed: Double { min(1, max(0, double(SettingsKeys.speed, default: 0.5))) }
    static var showBuddy: Bool { bool(SettingsKeys.showBuddy, default: true) }
    static var followCursor: Bool { bool(SettingsKeys.followCursor, default: true) }
    static var drawingOn: Bool { bool(SettingsKeys.drawingOn, default: true) }
    static var drawingsVisible: Bool { bool(SettingsKeys.drawingsVisible, default: false) }
    static var cursorSpeed: CursorSpeed {
        CursorSpeed(rawValue: UserDefaults.standard.string(forKey: SettingsKeys.cursorSpeed) ?? "") ?? .normal
    }
    static var seeSelf: Bool { bool(SettingsKeys.seeSelf, default: false) }
    static var memoryEnabled: Bool { bool(SettingsKeys.memoryEnabled, default: true) }

    static var microphoneUID: String {
        (UserDefaults.standard.string(forKey: SettingsKeys.microphoneUID) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static var voiceLocal: Bool { bool(SettingsKeys.voiceLocal, default: false) }
    /// The explicit store version of `voiceLocal` (the tests pass a scratch suite).
    static func voiceLocal(in defaults: UserDefaults) -> Bool {
        bool(SettingsKeys.voiceLocal, default: false, defaults: defaults)
    }
    static var speechModel: String {
        speechModel(in: .standard)
    }
    /// The picked local speech model spec from an explicit store ("" = Cloud).
    static func speechModel(in defaults: UserDefaults) -> String {
        (defaults.string(forKey: SettingsKeys.speechModel) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static var voiceEngine: SpeechEngineKind {
        voiceEngine(in: .standard)
    }
    /// The spoken-replies engine from an explicit store (default system).
    static func voiceEngine(in defaults: UserDefaults) -> SpeechEngineKind {
        let stored = (defaults.string(forKey: SettingsKeys.voiceEngine) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return SpeechEngineKind(rawValue: stored) ?? .system
    }
    static var speechRate: Double { speechRate(in: .standard) }
    static func speechRate(in defaults: UserDefaults) -> Double {
        min(1, max(0, double(SettingsKeys.speechRate, default: 0.5, defaults: defaults)))
    }

    /// The remote brain URL the app should dial: a URL saved in Settings,
    /// else `--brain-url` / `OPENDIVE_BRAIN_URL` (nil: local brain).
    static var brainURL: String {
        let saved = (UserDefaults.standard.string(forKey: SettingsKeys.brainURL) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !saved.isEmpty { return saved }
        if let url = BrainModel.remoteBrainURL { return url.absoluteString }
        return (AppEnv.value("OPENDIVE_BRAIN_URL") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// SET-8: how fast the companion moves to a target (Settings > General >
/// Drawing on screen). `pace` multiplies a flight/trail animation duration.
enum CursorSpeed: String, CaseIterable, Identifiable {
    case slow, normal, fast

    var id: String { rawValue }

    var title: String {
        switch self {
        case .slow: return "Slow"
        case .normal: return "Normal"
        case .fast: return "Fast"
        }
    }

    /// Duration multiplier: Slow takes longer, Fast is quicker.
    var pace: Double {
        switch self {
        case .slow: return 1.5
        case .normal: return 1.0
        case .fast: return 0.6
        }
    }
}


// MARK: - Small shared controls

/// A keycap, as used for shortcuts (fixed rows and the recorder).
struct Keycap: View {
    let text: String
    var lit = false

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(lit ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.06)))
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(
                        lit ? Color.accentColor : Color.primary.opacity(0.18),
                        lineWidth: lit ? 1.5 : 0.5)
            )
    }
}

/// SET-1: the custom switch used for every Settings toggle. Tinted with the
/// accent colour even when the window is inactive, where the system switch
/// greys out and reads as "off".
struct SettingsSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 10) {
            configuration.label
            Spacer(minLength: 8)
            Button {
                configuration.isOn.toggle()
            } label: {
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(configuration.isOn ? Color.accentColor : Color.primary.opacity(0.12))
                        .frame(width: 32, height: 19)
                    Circle()
                        .fill(.white)
                        .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
                        .frame(width: 17, height: 17)
                        .padding(1)
                }
                .animation(.easeInOut(duration: 0.15), value: configuration.isOn)
            }
            .buttonStyle(.plain)
        }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
        }
    }
}

/// A grouped-form section header (small, secondary, left aligned).
struct SettingsSectionHeader: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

/// A secondary explanation line inside a form row.
struct SettingsNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A title on the left and its control flush right (a form row).
struct SettingsRow<Content: View>: View {
    let title: String
    let content: Content

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
            Spacer(minLength: 8)
            content
        }
    }
}

/// POP-10 / SET-33: Dry-run | Background | Drive | Guide, styled as a sunken
/// segmented control. Drive is disabled with a help line until "Allow Drive
/// mode" is turned on in Settings > Safety.
struct ModeSegmentsView: View {
    struct Option: Identifiable {
        let id: String
        let title: String
    }

    static let options: [Option] = [
        .init(id: "dry-run", title: "Dry-run"),
        .init(id: "background", title: "Background"),
        .init(id: "drive", title: "Drive"),
        .init(id: "guide", title: "Guide"),
    ]

    @Binding var mode: String
    var driveAllowed: Bool

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Self.options) { option in
                let disabled = option.id == "drive" && !driveAllowed
                Button {
                    if !disabled { mode = option.id }
                } label: {
                    Text(option.title)
                        .font(.system(size: 12, weight: mode == option.id ? .semibold : .regular))
                        .foregroundStyle(disabled ? Color.secondary.opacity(0.5) : Color.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background {
                            if mode == option.id {
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(Color(nsColor: .controlBackgroundColor))
                                    .shadow(color: .black.opacity(0.08), radius: 1.5, y: 1)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(
                    disabled
                        ? "Turn on Allow Drive mode in Settings first"
                        : "\(option.title): \(SettingsView.modeExplanation(option.id))"
                )
                .accessibilityLabel(option.title)
                .accessibilityAddTraits(mode == option.id ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.06)))
        .animation(.easeInOut(duration: 0.15), value: mode)
    }
}

// MARK: - Login item (LOGIN-1)

/// `SMAppService.mainApp` wrapper: the launch-at-login switch in Settings >
/// General > Startup. States: off / on / needsApproval / unavailable (an
/// unbundled `swift run` binary, or a service macOS cannot find).
struct LoginItem {
    enum State: Equatable {
        case off, on, needsApproval, unavailable
    }

    /// True when OpenDive runs from a real `.app` bundle; SMAppService needs one.
    static var isBundled: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    static var state: State {
        guard isBundled else { return .unavailable }
        switch SMAppService.mainApp.status {
        case .enabled: return .on
        case .requiresApproval: return .needsApproval
        case .notRegistered: return .off
        case .notFound: return .unavailable
        @unknown default: return .off
        }
    }

    static func set(_ on: Bool) throws {
        if on {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    /// Open System Settings > General > Login Items (needsApproval, or after
    /// registering an item macOS put in "Allow in the Background").
    static func openSettings() {
        if #available(macOS 15.0, *) {
            SMAppService.openSystemSettingsLoginItems()
        } else if let url = URL(
            string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
        {
            NSWorkspace.shared.open(url)
        }
    }

    static func note(for state: State, error: String? = nil) -> String? {
        if let error { return error }
        switch state {
        case .needsApproval:
            return "Approve OpenDive in System Settings > General > Login Items."
        case .unavailable:
            return "Available once OpenDive runs as an app from its bundle."
        case .off, .on:
            return nil
        }
    }
}

/// The observable side of the login item toggle; state is re-read on appear.
final class LoginItemModel: ObservableObject {
    @Published private(set) var state: LoginItem.State = .off
    @Published private(set) var note: String?

    var isOn: Bool { state == .on || state == .needsApproval }
    var available: Bool { state != .unavailable }

    init() { refresh() }

    func refresh() {
        state = LoginItem.state
        note = LoginItem.note(for: state)
    }

    func set(_ on: Bool) {
        if state == .unavailable { refresh(); return }
        if on, state == .needsApproval {
            LoginItem.openSettings()
            refresh()
            return
        }
        do {
            try LoginItem.set(on)
            refresh()
            if state == .needsApproval { LoginItem.openSettings() }
            if on, state == .off { note = "Could not turn on launch at login." }
        } catch {
            refresh()
            note = on ? "Could not turn on launch at login." : "Could not turn off launch at login."
        }
    }
}

// MARK: - Memory store (MEM-1 / MEM-2)

/// The app-side view of `~/.opendive/memory.txt` (read by
/// `BrainModel.memoryText()` and sent with `memory.set`). One remembered
/// preference or task per line; capped like `python/opendive/memory.py`.
enum MemoryStore {
    static let maxChars = 2000

    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".opendive/memory.txt")
    }

    /// Non-empty lines, in file order (at most `maxChars` characters read).
    static func entries(from url: URL = MemoryStore.fileURL) -> [String] {
        guard let data = try? Data(contentsOf: url),
            let text = String(data: data.prefix(maxChars * 4), encoding: .utf8)
        else { return [] }
        let capped = String(text.prefix(maxChars))
        return capped.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Empty the memory file (keeps the file, writes an empty line).
    static func clear(url: URL = MemoryStore.fileURL) {
        try? AppPrivateFiles.write("", to: url)
    }
}

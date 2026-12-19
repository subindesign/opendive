import AppKit
import CoreGraphics
import HotkeyCore
import SwiftUI

/// SHR-1 / SHR-2: shows a shortcut and records a new one.
///
/// Displays a keycap (`None` when unset, `Press keys` while recording) with
/// Change / Cancel and an optional Remove. Recording captures the next keyDown
/// with at least one modifier (⌃ ⌥ ⌘ ⇧); Esc cancels. A key that cannot be
/// used, a chord without a modifier, or a chord macOS already owns is refused
/// inline and the old shortcut is kept. The input-source chord (⌃Space) is a
/// soft conflict: it is kept with an amber note. A chord equal to one of the
/// other OpenDive shortcuts is refused.
struct ShortcutRecorderView: View {
    /// The shortcut shown now (nil renders "None").
    let current: HotkeySpec?
    /// The other OpenDive shortcuts; a new chord must differ from each.
    var others: [(name: String, spec: HotkeySpec)] = []
    /// Whether Remove is offered when a shortcut is set.
    var clearable: Bool = true
    /// Called with the new shortcut, or nil when Remove is pressed.
    var onSet: (HotkeySpec?) -> Void

    @State private var recording = false
    @State private var monitor: Any?
    @State private var message: String?
    @State private var messageKind: Kind = .info
    @State private var sessionID = UUID()

    enum Kind {
        case info, warning, error

        var color: Color {
            switch self {
            case .info: return .green
            case .warning: return .orange
            case .error: return .red
            }
        }
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 6) {
                Keycap(text: recording ? "Press keys" : current?.symbol ?? "None", lit: recording)
                Button(recording ? "Cancel" : "Change") {
                    if recording { cancelRecording() } else { startRecording() }
                }
                .controlSize(.small)
                if clearable, current != nil, !recording {
                    Button("Remove") {
                        message = nil
                        onSet(nil)
                    }
                    .controlSize(.small)
                }
            }
            if let shown {
                Text(shown.text)
                    .font(.caption)
                    .foregroundStyle(shown.kind.color)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 280, alignment: .trailing)
            }
        }
        .onDisappear {
            if recording { cancelRecording() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if recording { cancelRecording() }
        }
    }

    /// The inline line: a fresh recording problem, else the standing conflict
    /// of the current shortcut (e.g. a saved ⌃Space talk key on a Mac with
    /// more than one input source).
    private var shown: (text: String, kind: Kind)? {
        if let message { return (message, messageKind) }
        if let current, let conflict = Self.conflict(for: current, others: others) {
            return (conflict.message, conflict.blocking ? .error : .warning)
        }
        return nil
    }

    // MARK: Recording

    private func startRecording() {
        message = nil
        ShortcutRecording.shared.begin(id: sessionID) {
            cancelRecording()
        }
        recording = true
        NotificationCenter.default.post(
            name: HotkeySpec.recordingDidChangeNotification, object: nil,
            userInfo: [HotkeySpec.recordingActiveUserInfoKey: true])
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handle(event)
            return nil
        }
    }

    private func handle(_ event: NSEvent) {
        let flags = Self.cgFlags(from: event.modifierFlags)
        let keyCode = Int64(event.keyCode)

        // Plain Esc cancels; Esc with modifiers is checked as a chord.
        if keyCode == 53, flags.isEmpty {
            cancelRecording()
            return
        }
        guard !flags.isEmpty else {
            finishRecording()
            message = "Add at least one modifier (⌃ ⌥ ⌘ ⇧). The old shortcut is kept."
            messageKind = .error
            return
        }
        guard let spec = HotkeySpec.from(keyCode: keyCode, flags: flags) else {
            finishRecording()
            message = "That key can’t be used for a shortcut. The old shortcut is kept."
            messageKind = .error
            return
        }
        if spec.keyCode == 53 {
            finishRecording()
            message = "Esc is kept for stopping: Esc twice always stops everything."
            messageKind = .error
            return
        }
        if let conflict = Self.conflict(for: spec, others: others) {
            finishRecording()
            message = conflict.message
            messageKind = conflict.blocking ? .error : .warning
            if !conflict.blocking { onSet(spec) }
            return
        }
        finishRecording()
        message = nil
        onSet(spec)
    }

    /// Stop listening and re-enable the global taps (if this recorder was the
    /// one that paused them). Leaves `message` as set by the caller.
    private func finishRecording() {
        let wasRecording = recording
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        recording = false
        ShortcutRecording.shared.end(id: sessionID)
        if wasRecording {
            NotificationCenter.default.post(
                name: HotkeySpec.recordingDidChangeNotification, object: nil,
                userInfo: [HotkeySpec.recordingActiveUserInfoKey: false])
        }
    }

    private func cancelRecording() {
        finishRecording()
        message = nil
    }

    static func cgFlags(from flags: NSEvent.ModifierFlags) -> CGEventFlags {
        var out: CGEventFlags = []
        if flags.contains(.control) { out.insert(.maskControl) }
        if flags.contains(.option) { out.insert(.maskAlternate) }
        if flags.contains(.shift) { out.insert(.maskShift) }
        if flags.contains(.command) { out.insert(.maskCommand) }
        return out
    }

    // MARK: Conflicts (SHR-2)

    struct Conflict {
        let message: String
        let blocking: Bool
    }

    /// SHR-2: macOS-owned chords are refused; the input-source chord (⌃Space)
    /// is a soft warning that is kept; another OpenDive shortcut is refused.
    static func conflict(for spec: HotkeySpec, others: [(name: String, spec: HotkeySpec)]) -> Conflict? {
        if spec.keyCode == 53 {
            return Conflict(
                message: "Esc is kept for stopping: Esc twice always stops everything.",
                blocking: true)
        }
        if let other = others.first(where: { $0.spec == spec }) {
            return Conflict(
                message: "\(spec.symbol) is already used by \(other.name). Each shortcut needs its own keys.",
                blocking: true)
        }
        if let system = HotkeySpec.conflict(for: spec) {
            // ⌃Space switches the keyboard input source when more than one is enabled.
            if spec.keyCode == 49, spec.flags == .maskControl {
                return Conflict(
                    message: "\(spec.symbol) is used by macOS for Select the previous input source (only with more than one keyboard input source). Kept.",
                    blocking: false)
            }
            return Conflict(
                message: "\(spec.symbol) is used by macOS (\(system.name)). Pick another shortcut.",
                blocking: true)
        }
        return nil
    }
}

/// Only one recorder listens at a time: starting a second cancels the first.
final class ShortcutRecording {
    static let shared = ShortcutRecording()
    private var active: UUID?
    private var cancelHandler: (() -> Void)?

    func begin(id: UUID, cancel: @escaping () -> Void) {
        if active != id, let handler = cancelHandler { handler() }
        active = id
        cancelHandler = cancel
    }

    func end(id: UUID) {
        guard active == id else { return }
        active = nil
        cancelHandler = nil
    }
}

/// Reads and writes the optional shortcut chords in UserDefaults.
///
/// The talk chord keeps `opendive.hotkeyKeyCode` / `opendive.hotkeyModifiers`
/// (HotkeySpec). The optional chords live in their own keys; a key code of
/// -1 means the user chose "None" (otherwise an unset pair means the default).
enum ShortcutStore {
    static let openKeyCode = SettingsKeys.openChordKeyCode
    static let openModifiers = SettingsKeys.openChordModifiers
    static let stopKeyCode = SettingsKeys.stopChordKeyCode
    static let stopModifiers = SettingsKeys.stopChordModifiers

    /// SHR-4 default: ⌘⇧Space opens the command box from any app.
    static var defaultOpen: HotkeySpec? {
        HotkeySpec.from(keyCode: 49, flags: [.maskCommand, .maskShift])
    }

    static func chord(
        keyCodeKey: String, modifiersKey: String, default fallback: HotkeySpec?,
        defaults: UserDefaults = .standard
    ) -> HotkeySpec? {
        guard let rawCode = defaults.object(forKey: keyCodeKey) as? Int else { return fallback }
        if rawCode < 0 { return nil }
        let rawModifiers = defaults.object(forKey: modifiersKey) as? Int ?? 0
        return HotkeySpec.from(
            keyCode: Int64(rawCode),
            flags: CGEventFlags(rawValue: UInt64(bitPattern: Int64(rawModifiers))))
    }

    static func save(
        _ spec: HotkeySpec?, keyCodeKey: String, modifiersKey: String,
        defaults: UserDefaults = .standard
    ) {
        guard let spec else {
            defaults.set(-1, forKey: keyCodeKey)
            defaults.set(0, forKey: modifiersKey)
            return
        }
        defaults.set(Int(spec.keyCode), forKey: keyCodeKey)
        defaults.set(Int(spec.flags.rawValue), forKey: modifiersKey)
    }

    static var talk: HotkeySpec { HotkeySpec.current() }
    static var open: HotkeySpec? {
        chord(keyCodeKey: openKeyCode, modifiersKey: openModifiers, default: defaultOpen)
    }
    static var stop: HotkeySpec? {
        chord(keyCodeKey: stopKeyCode, modifiersKey: stopModifiers, default: nil)
    }
}

import Carbon
import CoreGraphics
import Foundation

/// The hold-to-talk chord. ⌥Space by default: ⌃Space switches the input
/// source on macOS, so it is a poor default. `OPENDIVE_HOTKEY` overrides it,
/// e.g. "ctrl+space", "cmd+shift+k". A shortcut recorded in Settings is
/// stored in UserDefaults (`opendive.hotkeyKeyCode` / `opendive.hotkeyModifiers`).
public struct HotkeySpec: Equatable {
    public let keyCode: Int64
    public let flags: CGEventFlags
    public let symbol: String

    public static let optionSpace = HotkeySpec(keyCode: 49, flags: .maskAlternate, symbol: "⌥Space")
    /// Used on Macs with more than one enabled keyboard input source, where
    /// ⌃Space is taken by the system's input-source switcher.
    public static let controlShiftSpace = HotkeySpec(
        keyCode: 49, flags: [.maskControl, .maskShift], symbol: "⌃⇧Space")

    public static let keyCodeDefaultsKey = "opendive.hotkeyKeyCode"
    public static let modifiersDefaultsKey = "opendive.hotkeyModifiers"
    public static let didChangeNotification = Notification.Name("opendive.hotkeyDidChange")
    /// Posted when the recorder opens/closes so the global tap can pause.
    public static let recordingDidChangeNotification = Notification.Name(
        "opendive.hotkeyRecordingDidChange")
    public static let recordingActiveUserInfoKey = "active"

    /// Only the four modifiers a talk chord may use.
    public static let modifierMask: CGEventFlags = [
        .maskControl, .maskAlternate, .maskCommand, .maskShift,
    ]

    /// Key names accepted by `parse` and shown in `symbol`. The display name
    /// is also the reverse keyCode -> name table used by `from`.
    static let keys: [String: (Int64, String)] = [
        "space": (49, "Space"), "return": (36, "Return"), "tab": (48, "Tab"),
        "escape": (53, "Esc"), "esc": (53, "Esc"),
        "left": (123, "←"), "right": (124, "→"), "down": (125, "↓"), "up": (126, "↑"),
        "a": (0, "A"), "s": (1, "S"), "d": (2, "D"),
        "f": (3, "F"), "h": (4, "H"), "g": (5, "G"), "z": (6, "Z"), "x": (7, "X"),
        "c": (8, "C"), "v": (9, "V"), "b": (11, "B"), "q": (12, "Q"),
        "w": (13, "W"), "e": (14, "E"), "r": (15, "R"), "y": (16, "Y"),
        "t": (17, "T"), "1": (18, "1"), "2": (19, "2"), "3": (20, "3"),
        "4": (21, "4"), "6": (22, "6"), "5": (23, "5"), "=": (24, "="),
        "9": (25, "9"), "7": (26, "7"), "-": (27, "-"), "8": (28, "8"),
        "0": (29, "0"), "o": (31, "O"), "u": (32, "U"), "i": (34, "I"),
        "p": (35, "P"), "l": (37, "L"), "j": (38, "J"), "k": (40, "K"),
        "n": (45, "N"), "m": (46, "M"), ".": (47, "."), "/": (44, "/"),
    ]

    /// Reverse table: keyCode -> display name.
    static let names: [Int64: String] = {
        var table: [Int64: String] = [:]
        for (_, entry) in keys {
            table[entry.0] = entry.1
        }
        return table
    }()

    /// A system shortcut the recorder refuses to take over.
    public struct SystemShortcut: Equatable {
        public let keyCode: Int64
        public let flags: CGEventFlags
        public let name: String
    }

    /// Known macOS shortcuts worth warning about when recorded.
    public static let systemShortcuts: [SystemShortcut] = [
        SystemShortcut(keyCode: 49, flags: .maskCommand, name: "Spotlight"),
        SystemShortcut(keyCode: 49, flags: .maskControl, name: "Input source switching"),
        SystemShortcut(
            keyCode: 49, flags: [.maskAlternate, .maskCommand], name: "Finder search"),
        SystemShortcut(keyCode: 48, flags: .maskCommand, name: "App switcher"),
        SystemShortcut(
            keyCode: 20, flags: [.maskCommand, .maskShift], name: "Screenshots"),
        SystemShortcut(
            keyCode: 21, flags: [.maskCommand, .maskShift], name: "Screenshots"),
        SystemShortcut(
            keyCode: 23, flags: [.maskCommand, .maskShift], name: "Screenshots"),
        SystemShortcut(
            keyCode: 53, flags: [.maskCommand, .maskAlternate], name: "Force Quit"),
        SystemShortcut(keyCode: 126, flags: .maskControl, name: "Mission Control / Spaces"),
        SystemShortcut(keyCode: 125, flags: .maskControl, name: "Mission Control / Spaces"),
        SystemShortcut(keyCode: 123, flags: .maskControl, name: "Mission Control / Spaces"),
        SystemShortcut(keyCode: 124, flags: .maskControl, name: "Mission Control / Spaces"),
        SystemShortcut(keyCode: 4, flags: .maskCommand, name: "Hide app"),
    ]

    public static func normalize(_ flags: CGEventFlags) -> CGEventFlags {
        flags.intersection(modifierMask)
    }

    /// Builds the display symbol in macOS order: ⌃⌥⇧⌘ + key.
    static func symbol(flags: CGEventFlags, keyName: String) -> String {
        var out = ""
        if flags.contains(.maskControl) { out += "⌃" }
        if flags.contains(.maskAlternate) { out += "⌥" }
        if flags.contains(.maskShift) { out += "⇧" }
        if flags.contains(.maskCommand) { out += "⌘" }
        return out + keyName
    }

    /// Builds a spec from a recorded key-down. Needs at least one of
    /// ctrl/alt/cmd/shift and a key in the key table.
    public static func from(keyCode: Int64, flags: CGEventFlags) -> HotkeySpec? {
        let mods = normalize(flags)
        guard !mods.isEmpty, let keyName = names[keyCode] else { return nil }
        return HotkeySpec(
            keyCode: keyCode, flags: mods, symbol: symbol(flags: mods, keyName: keyName))
    }

    public static func parse(_ text: String) -> HotkeySpec? {
        let parts = text.lowercased()
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 2, let key = keys[parts[parts.count - 1]] else { return nil }
        var flags: CGEventFlags = []
        for modifier in parts.dropLast() {
            switch modifier {
            case "ctrl", "control": flags.insert(.maskControl)
            case "alt", "option", "opt": flags.insert(.maskAlternate)
            case "cmd", "command": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            default: return nil
            }
        }
        return from(keyCode: key.0, flags: flags)
    }

    /// The system shortcut this chord would collide with, if any.
    public static func conflict(for spec: HotkeySpec) -> SystemShortcut? {
        conflict(keyCode: spec.keyCode, flags: spec.flags)
    }

    public static func conflict(keyCode: Int64, flags: CGEventFlags) -> SystemShortcut? {
        let mods = normalize(flags)
        return systemShortcuts.first { $0.keyCode == keyCode && $0.flags == mods }
    }

    /// Default shortcut for a Mac with `count` enabled keyboard input
    /// sources: ⌥Space normally, ⌃⇧Space when more than one is enabled.
    public static func defaultSpec(enabledKeyboardInputSourceCount count: Int) -> HotkeySpec {
        count > 1 ? .controlShiftSpace : .optionSpace
    }

    /// Layout-aware default for this Mac.
    public static func defaultSpec() -> HotkeySpec {
        defaultSpec(enabledKeyboardInputSourceCount: enabledKeyboardInputSourceCount())
    }

    /// Number of enabled keyboard input sources (layouts + input methods).
    public static func enabledKeyboardInputSourceCount() -> Int {
        let filter: [String: Any] = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
            kTISPropertyInputSourceIsEnabled as String: true,
        ]
        guard let list = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue()
        else {
            return 0
        }
        return CFArrayGetCount(list)
    }

    /// Resolution order: valid `OPENDIVE_HOTKEY`, then a valid stored pair,
    /// then the layout-aware default. `layoutCount` is only consulted when
    /// neither override applies.
    public static func resolve(
        envValue: String?,
        storedKeyCode: Int?,
        storedModifiers: Int?,
        layoutCount: @autoclosure () -> Int
    ) -> HotkeySpec {
        if let envValue, let spec = parse(envValue) {
            return spec
        }
        if let storedKeyCode, let storedModifiers,
            let spec = from(
                keyCode: Int64(storedKeyCode),
                flags: CGEventFlags(rawValue: UInt64(bitPattern: Int64(storedModifiers))))
        {
            return spec
        }
        return defaultSpec(enabledKeyboardInputSourceCount: layoutCount())
    }

    /// OPENDIVE_HOTKEY when it parses, else the stored AppStorage pair when
    /// present and valid, else the layout-aware default.
    public static func current(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        layoutCount: Int? = nil
    ) -> HotkeySpec {
        let storedKeyCode: Int? =
            defaults.object(forKey: keyCodeDefaultsKey) != nil
            ? defaults.integer(forKey: keyCodeDefaultsKey) : nil
        let storedModifiers: Int? =
            defaults.object(forKey: modifiersDefaultsKey) != nil
            ? defaults.integer(forKey: modifiersDefaultsKey) : nil
        return resolve(
            envValue: environment["OPENDIVE_HOTKEY"],
            storedKeyCode: storedKeyCode,
            storedModifiers: storedModifiers,
            layoutCount: layoutCount ?? enabledKeyboardInputSourceCount()
        )
    }
}

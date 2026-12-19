import Combine
import HotkeyCore

/// Shared state of the optional "Open the command box" global shortcut
/// (SHR-4): what AppDelegate registered and, when the chord cannot work on
/// this Mac, why. The popover, Settings and onboarding read the same answer.
final class OpenShortcutState: ObservableObject {
    static let shared = OpenShortcutState()

    /// The recorded chord (nil when the user chose "None").
    @Published private(set) var spec: HotkeySpec?
    /// Why the chord does not work on this Mac, in plain words; nil when it
    /// works or none is set.
    @Published private(set) var problem: String?
    /// The chord that actually opens the box from any app; nil when none works.
    @Published private(set) var working: HotkeySpec?

    func update(spec: HotkeySpec?, problem: String?, working: HotkeySpec?) {
        self.spec = spec
        self.problem = problem
        self.working = working
    }
}

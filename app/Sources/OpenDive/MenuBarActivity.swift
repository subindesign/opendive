import AppKit
import Combine
import HotkeyCore

/// SH-1 / POP-1: what the menu-bar icon and the popover header show.
enum MenuBarActivity: Equatable {
    case idle, listening, thinking, working, waiting, paused, done, failed

    /// The one word the header shows beside the dot.
    var word: String {
        switch self {
        case .idle: return "Ready"
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .working: return "Working"
        case .waiting: return "Waiting"
        case .paused: return "Paused"
        case .done: return "Done"
        case .failed: return "Error"
        }
    }

    /// The orange dot: a task, a confirmation or the microphone is active.
    var isActive: Bool {
        switch self {
        case .listening, .thinking, .working, .waiting: return true
        case .idle, .paused, .done, .failed: return false
        }
    }

    /// Pure resolution from the brain's published state (no clock, no UI).
    static func resolve(
        connection: BrainConnection,
        running: Bool,
        listening: Bool,
        liveRunning: Bool,
        waiting: Bool,
        hasSteps: Bool,
        status: String
    ) -> MenuBarActivity {
        guard connection == .connected else { return .idle }
        // A failed run can leave `running` true in BrainModel until the next
        // request: the error word wins over the stale flag.
        if status.hasPrefix("error") { return .failed }
        if waiting { return .waiting }
        if running { return hasSteps ? .working : .thinking }
        if listening || liveRunning { return .listening }
        if status == "stopping…" { return .paused }
        if status == "done" { return .done }
        return .idle
    }
}

/// SH-1: the menu-bar icon with an orange activity dot.
enum MenuBarActivityIcon {
    static let dotSize: CGFloat = 4

    /// The template mark as-is when idle; the mark drawn in the menu bar's
    /// label colour plus an orange dot at the top-right while a task or the
    /// microphone is active. Nil stays nil (the button falls back to its title).
    static func image(base: NSImage?, active: Bool, size: NSSize = NSSize(width: 18, height: 18))
        -> NSImage?
    {
        guard active else { return base }
        let image = NSImage(size: size, flipped: false) { rect in
            if let base {
                base.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
                NSColor.labelColor.set()
                rect.fill(using: .sourceAtop)
            }
            NSColor(srgbRed: 1, green: 0.384, blue: 0.2, alpha: 1).setFill()
            let dot = dotSize
            NSBezierPath(
                ovalIn: NSRect(
                    x: rect.maxX - dot - 1, y: rect.maxY - dot - 1, width: dot, height: dot)
            ).fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// Keeps an `NSStatusItem`'s icon, tooltip and accessibility label in step
/// with the activity. AppDelegate can either own one of these or call
/// `MenuBarActivityIcon.image(base:active:)` from its own `refreshIndicator()`.
final class MenuBarActivityController {
    private weak var statusItem: NSStatusItem?
    private weak var model: BrainModel?
    private let baseIcon: NSImage?
    private var subscription: AnyCancellable?

    init(statusItem: NSStatusItem, model: BrainModel) {
        self.statusItem = statusItem
        self.model = model
        self.baseIcon = statusItem.button?.image
        subscription = model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                // objectWillChange fires before the value lands: refresh after it.
                DispatchQueue.main.async { self?.refresh() }
            }
        refresh()
    }

    func refresh() {
        guard let model, let button = statusItem?.button else { return }
        let waiting = model.pendingConfirm != nil
        let activity = MenuBarActivity.resolve(
            connection: model.connection, running: model.running, listening: model.listening,
            liveRunning: model.liveRunning, waiting: waiting, hasSteps: false,
            status: model.status)
        button.image = MenuBarActivityIcon.image(base: baseIcon, active: activity.isActive)
        button.toolTip = "OpenDive — \(activity.word). Hold \(HotkeySpec.current().symbol) to talk."
        button.setAccessibilityLabel("OpenDive, \(activity.word)")
    }
}

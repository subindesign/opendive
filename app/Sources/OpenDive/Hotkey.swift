import Cocoa
import HotkeyCore

/// Global hold-to-talk: hold the chord anywhere and the key is swallowed,
/// released on key-up.
final class HotkeyTap {
    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?
    /// Escape pressed twice within a second (the kill-switch chord): lets the
    /// app cut a spoken reply at once. The key is never swallowed.
    var onEscapeTwice: (() -> Void)?

    private static let escapeKeyCode: Int64 = 53
    private static let doubleEscapeWindow: TimeInterval = 1.0

    let spec: HotkeySpec
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var holding = false
    private var lastEscapeAt: TimeInterval = 0

    init(spec: HotkeySpec = HotkeySpec.current()) {
        self.spec = spec
    }

    func start() -> Bool {
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<HotkeyTap>.fromOpaque(refcon).takeUnretainedValue()
            return me.handle(type: type, event: event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        self.tap = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        source = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    /// Tears down the tap so a new spec can be installed in its place.
    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            CFMachPortInvalidate(tap)
        }
        source = nil
        tap = nil
        holding = false
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .keyDown {
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            let repeatEvent = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if key == spec.keyCode, event.flags.contains(spec.flags) {
                if !holding, !repeatEvent {
                    holding = true
                    DispatchQueue.main.async { [weak self] in self?.onPress?() }
                }
                return nil  // swallow the chord from the focused app
            }
            if key == HotkeyTap.escapeKeyCode, !repeatEvent {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastEscapeAt <= HotkeyTap.doubleEscapeWindow {
                    lastEscapeAt = 0  // one callback per pair
                    DispatchQueue.main.async { [weak self] in self?.onEscapeTwice?() }
                } else {
                    lastEscapeAt = now
                }
            }
        } else if type == .keyUp {
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            if key == spec.keyCode, holding {
                holding = false
                DispatchQueue.main.async { [weak self] in self?.onRelease?() }
                return nil
            }
        } else if type == .flagsChanged {
            if holding, !event.flags.contains(spec.flags) {
                holding = false
                DispatchQueue.main.async { [weak self] in self?.onRelease?() }
            }
        }
        return Unmanaged.passUnretained(event)
    }
}

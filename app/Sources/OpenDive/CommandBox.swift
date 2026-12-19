import CoreGraphics
import Foundation
import HotkeyCore

/// Where the command box (the popover with the ask field) opens (SH-4).
///
/// On a Mac with a camera notch and a full menu bar, macOS can put the
/// OpenDive icon behind the notch or drop it, and then the popover has
/// nothing to hang from. The command box then opens as a floating panel
/// instead. The same box also opens from the global open shortcut (SHR-4) and
/// when OpenDive is opened again from the Dock or Finder (SH-6).
enum CommandBox {
    enum Presentation: Equatable, Sendable { case popover, floating }

    /// What a Dock/Finder reopen does. Onboarding on a first run; otherwise
    /// the main window when the app has one (reopen must not stack the
    /// command box on top of it — the box is the shortcut/menu-bar surface).
    enum Reopen: Equatable, Sendable { case onboarding, window, commandBox }

    static func reopen(onboarded: Bool, hasWindow: Bool) -> Reopen {
        if !onboarded { return .onboarding }
        return hasWindow ? .window : .commandBox
    }

    /// The popover only when the icon's button is drawn, visible, on its
    /// screen and clear of the notch; the floating panel otherwise.
    /// All rects in screen coordinates.
    static func presentation(button: CGRect?, visible: Bool, screen: CGRect?, notch: CGRect?) -> Presentation {
        guard visible, let b = button, b.width > 0, b.height > 0, let s = screen,
            s.contains(CGPoint(x: b.midX, y: b.midY))
        else { return .floating }
        if let n = notch, n.intersects(b) { return .floating }
        return .popover
    }

    /// The notch: the strip at the top between the two areas beside it
    /// (`NSScreen.auxiliaryTopLeftArea` and `NSScreen.auxiliaryTopRightArea`);
    /// nil on a screen without one.
    static func notch(leftArea: CGRect?, rightArea: CGRect?) -> CGRect? {
        guard let l = leftArea, let r = rightArea, !l.isEmpty, !r.isEmpty, r.minX > l.maxX
        else { return nil }
        return CGRect(
            x: l.maxX, y: min(l.minY, r.minY), width: r.minX - l.maxX,
            height: max(l.height, r.height))
    }

    // MARK: Placement (AppKit screen coordinates, origin bottom-left)

    /// Points kept free of the box in the visible frame's height: the
    /// popover's arrow and border, or the floating panel's gap under the menu
    /// bar and its shadow.
    static let reserve: CGFloat = 48

    /// The tallest the command box may be on a screen with this visible
    /// frame. Taller content (answers, task steps, recent tasks) scrolls
    /// inside it, so the ask field, the mode and the footer stay in reach.
    static func maxHeight(visibleFrame v: CGRect) -> CGFloat {
        max(0, (v.height - reserve).rounded(.down))
    }

    /// The box lies fully inside the visible frame: nothing under the menu
    /// bar, behind the notch, past an edge or on another display.
    /// `tolerance` absorbs fractional backing-scale rounding.
    static func fits(_ frame: CGRect, in v: CGRect, tolerance: CGFloat = 1) -> Bool {
        v.insetBy(dx: -tolerance, dy: -tolerance).contains(frame)
    }

    /// `frame` moved the least to lie fully inside the visible frame; made
    /// smaller only when it is larger than the visible frame, keeping its top
    /// edge so the ask field stays at the top.
    static func clamped(_ frame: CGRect, to v: CGRect) -> CGRect {
        let w = min(frame.width, v.width), h = min(frame.height, v.height)
        let x = min(max(frame.minX, v.minX), v.maxX - w)
        let top = min(max(frame.maxY, v.minY + h), v.maxY)
        return CGRect(x: x, y: top - h, width: w, height: h)
    }

    /// Window origin (bottom-left) of the floating command box: centred,
    /// `gap` under the top of the visible frame (the menu bar), and always
    /// fully inside it.
    static func floatingOrigin(size: CGSize, visibleFrame v: CGRect, gap: CGFloat = 12) -> CGPoint {
        let want = CGRect(
            x: (v.midX - size.width / 2).rounded(),
            y: (v.maxY - size.height - gap).rounded(),
            width: size.width, height: size.height)
        return clamped(want, to: v).origin
    }

    /// The visible frame of the display the floating box opens on: the one
    /// the pointer is on, else the first in `screens` (`NSScreen.screens`
    /// lists the primary display, the one at the origin, first). `screens`
    /// pairs each display's frame with its visible frame.
    static func visibleFrame(at pointer: CGPoint, screens: [(frame: CGRect, visible: CGRect)]) -> CGRect? {
        // Every edge counts as on the display: NSEvent.mouseLocation can sit
        // on a top or right edge, which CGRect.contains leaves out. Where two
        // displays touch, the one listed first wins.
        let on = screens.first { s in
            s.frame.minX <= pointer.x && pointer.x <= s.frame.maxX
                && s.frame.minY <= pointer.y && pointer.y <= s.frame.maxY
        }
        return (on ?? screens.first)?.visible
    }

    // MARK: Open the command box shortcut (SHR-4)

    /// Whether macOS itself holds `spec`: an input-source chord (⌃Space) only
    /// when more than one keyboard input source is enabled, else any chord in
    /// the system shortcut table.
    static func systemHolds(_ spec: HotkeySpec, inputSourceCount: Int) -> Bool {
        if spec.keyCode == 49, HotkeySpec.normalize(spec.flags) == .maskControl {
            return inputSourceCount > 1
        }
        return HotkeySpec.conflict(for: spec) != nil
    }

    /// Why the open shortcut cannot work on this Mac, in plain words; nil
    /// when it can. `systemHeld`: macOS itself acts on it. `registered`:
    /// false when another app already holds it.
    static func openShortcutProblem(
        open: HotkeySpec?, talk: HotkeySpec, stop: HotkeySpec?, systemHeld: Bool,
        registered: Bool = true
    ) -> String? {
        guard let open else { return nil }
        let fix = "Pick another in Settings > Shortcuts > Open the command box."
        if open.keyCode == 53 {
            return "\(open.symbol) uses Esc, which is kept for stopping: Esc twice always stops everything. \(fix)"
        }
        if open == talk {
            return "\(open.symbol) is your talk shortcut, so it cannot also open the command box. \(fix)"
        }
        if let stop, open == stop {
            return "\(open.symbol) is your stop shortcut, so it cannot also open the command box. \(fix)"
        }
        if systemHeld {
            return "\(open.symbol) is used by macOS, so it cannot open the command box. \(fix)"
        }
        if !registered {
            return "\(open.symbol) is already used by another app. \(fix)"
        }
        return nil
    }

    /// The open shortcut only while it works on this Mac.
    static func workingOpenShortcut(
        open: HotkeySpec?, talk: HotkeySpec, stop: HotkeySpec?, systemHeld: Bool
    ) -> HotkeySpec? {
        openShortcutProblem(open: open, talk: talk, stop: stop, systemHeld: systemHeld) == nil
            ? open : nil
    }
}

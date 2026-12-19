import Foundation

/// One on-screen window (Quartz global points), whether the target owns it,
/// whether it is one of OpenDive's own windows (overlay / confirm pill:
/// never a click target), and its owning app's name (kCGWindowOwnerName)
/// when known.
public struct StackedWindow: Equatable, Sendable {
    public var x, y, w, h: Double
    public var isTarget: Bool
    public var owner: String?
    /// One of our own windows (the overlay, its pills, the drawing layer).
    public var isOwn: Bool

    public init(x: Double, y: Double, w: Double, h: Double, isTarget: Bool, owner: String? = nil,
                isOwn: Bool = false) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.isTarget = isTarget
        self.owner = owner
        self.isOwn = isOwn
    }

    public func contains(_ px: Double, _ py: Double) -> Bool { px >= x && px < x + w && py >= y && py < y + h }
}

/// Checks the window stack in Drive mode to reject clicks on another app.
public enum CaptureSource {
    /// The first point where `planned` would press, release or scroll that is
    /// not on any of the target's windows (Quartz global points).
    public static func offWindow(_ planned: [OSEvent], windows: [(x: Double, y: Double, w: Double, h: Double)],
                                 pointer: (x: Double, y: Double)) -> (x: Double, y: Double)? {
        offWindow(planned, stack: windows.map { StackedWindow(x: $0.x, y: $0.y, w: $0.w, h: $0.h, isTarget: true) }, pointer: pointer)
    }

    /// Same, with stacking order: `stack` is every on-screen window on every layer,
    /// front to back (CGWindowListCopyWindowInfo order). A point passes only
    /// when the frontmost window under it is the target's.
    public static func offWindow(_ planned: [OSEvent], stack: [StackedWindow],
                                 pointer: (x: Double, y: Double)) -> (x: Double, y: Double)? {
        offTarget(planned, stack: stack, pointer: pointer)?.point
    }

    /// Same, plus the window that would take the event instead: another
    /// app's window on top, or nil for a point no window covers (a gap, the
    /// padding, the desktop).
    public static func offTarget(_ planned: [OSEvent], stack: [StackedWindow], pointer: (x: Double, y: Double))
        -> (point: (x: Double, y: Double), blocker: StackedWindow?)? {
        for p in clickPoints(planned, pointer: pointer) {
            let top = stack.first(where: { $0.contains(p.x, p.y) })
            if top?.isTarget != true { return (p, top) }
        }
        return nil
    }

    /// The first point where `planned` would press, release or scroll on one
    /// of our own windows (OpenDive's overlay / confirmation pill). Whole-screen
    /// drive may click any app's window, never its own: a click the executor
    /// posted must not land on the pill it is asking about.
    public static func offOwn(_ planned: [OSEvent], stack: [StackedWindow], pointer: (x: Double, y: Double))
        -> (point: (x: Double, y: Double), blocker: StackedWindow)? {
        for p in clickPoints(planned, pointer: pointer) {
            let top = stack.first(where: { $0.contains(p.x, p.y) })
            if let top, top.isOwn { return (p, top) }
        }
        return nil
    }

    /// Click points of `planned`: every press, release or scroll with a known
    /// point (a press without a point lands at `pointer`; a release or scroll
    /// without one is skipped).
    private static func clickPoints(_ planned: [OSEvent], pointer: (x: Double, y: Double))
        -> [(x: Double, y: Double)] {
        var points: [(x: Double, y: Double)] = []
        for e in planned {
            switch e.kind {
            case .mouseDown, .mouseUp, .scroll:
                if let x = e.x, let y = e.y { points.append((x, y)) }
                else if e.kind == .mouseDown { points.append(pointer) }
            default:
                break
            }
        }
        return points
    }
}

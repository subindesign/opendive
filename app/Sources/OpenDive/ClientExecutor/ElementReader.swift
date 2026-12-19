import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

extension AXNode: ContextNode {}

/// Walks the accessibility tree for `ax.elements`. The target is resolved
/// with `Apps.find` independently of the screen capturer.
public enum AXSearch {
    public static let roles: Set<String> = AXNode.textRoles.union(AXNode.pressRoles).union([
        "AXStaticText", "AXCell", "AXRow", "AXImage", "AXLink", "AXDisclosureTriangle",
    ])

    /// The app AX may read. With a target set, only that target (by name,
    /// bundle id or pid) — nil when it is not running; never another app.
    /// Only a session without a target falls back to the frontmost app.
    public static func app(target: String? = nil, bound: ProcessIdentity? = nil) -> NSRunningApplication? {
        if let t = target {
            if let b = bound {
                guard ProcessIdentity.stillBound(b, current: ProcessIdentity.of(b.pid)) else { return nil }
                return NSRunningApplication(processIdentifier: b.pid)
            }
            return Apps.find(t)
        }
        let own = ProcessInfo.processInfo.processIdentifier
        if let f = Apps.frontmost, f.processIdentifier != own { return f }
        return nil
    }

    /// Password fields (NSSecureTextField reports role AXTextField with
    /// subrole AXSecureTextField) are never listed, so their values never leave.
    public static func isSecure(role: String, subrole: String) -> Bool {
        ElementContext.isSecure(role: role, subrole: subrole)
    }

    /// The role the brain sees. A search field is a text field with subrole
    /// AXSearchField and is reported as AXSearchField.
    public static func reportedRole(role: String, subrole: String) -> String {
        role == "AXTextField" && subrole == "AXSearchField" ? "AXSearchField" : role
    }

    public static func elements(of a: NSRunningApplication?, mapping: Mapping?, limit: Int = 300, maxNodes: Int = 4000)
        -> (String?, [AXElementInfo])
    {
        let (name, found) = collect(of: a, mapping: mapping, limit: limit, maxNodes: maxNodes)
        return (name, found.map(\.1))
    }

    /// The app's on-screen window rectangles `[x, y, w, h]` in frame pixels
    /// (the same rectangles the capture mask keeps), for `ax.result`:
    /// `windowBounds(pid:)` in Quartz global points, clipped and scaled by
    /// `frameRects(windows:mapping:)`. Empty without an app or mapping.
    public static func windowRects(of a: NSRunningApplication?, mapping: Mapping?) -> [[Int]] {
        guard let a, let m = mapping else { return [] }
        return frameRects(windows: windowBounds(pid: a.processIdentifier), mapping: m)
    }

    /// On-screen layer-0 window bounds of `pid` in Quartz global points.
    public static func windowBounds(pid: pid_t) -> [(x: Double, y: Double, w: Double, h: Double)] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return info.compactMap { w in
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
            return (Double(b["X"] ?? 0), Double(b["Y"] ?? 0), Double(b["Width"] ?? 0), Double(b["Height"] ?? 0))
        }
    }

    /// Window rects in Quartz global points -> frame pixels `[x, y, w, h]`,
    /// clipped to the mapped display and rounded outward.
    public static func frameRects(windows: [(x: Double, y: Double, w: Double, h: Double)], mapping m: Mapping) -> [[Int]] {
        let d = m.display
        var out: [[Int]] = []
        for r in windows {
            let x0 = max(r.x, d.x), y0 = max(r.y, d.y)
            let x1 = min(r.x + r.w, d.x + d.widthPt), y1 = min(r.y + r.h, d.y + d.heightPt)
            guard x1 > x0, y1 > y0 else { continue }
            let sx = Double(m.shotW) / d.widthPt, sy = Double(m.shotH) / d.heightPt
            let px = Int(((x0 - d.x) * sx).rounded(.down)), py = Int(((y0 - d.y) * sy).rounded(.down))
            let pw = min(m.shotW - px, Int(((x1 - x0) * sx).rounded(.up)))
            let ph = min(m.shotH - py, Int(((y1 - y0) * sy).rounded(.up)))
            if pw > 0, ph > 0 { out.append([px, py, pw, ph]) }
        }
        return out
    }

    /// The walk behind `elements` and the element table (`ElementReader`):
    /// each listed element with its AX handle.
    static func collect(of a: NSRunningApplication?, mapping: Mapping?, limit: Int, maxNodes: Int)
        -> (String?, [(AXNode, AXElementInfo)])
    {
        guard let a, let m = mapping else { return (nil, []) }
        let root = AXNode.application(pid: a.processIdentifier)
        var out: [(AXNode, AXElementInfo)] = []
        let windows = root.allWindows
        // Open menus, popovers, sheets and dialogs are walked first, so the
        // node and element caps never cut them for controls behind them.
        let transient = transientRoots(root, windows: windows)
        // Each node with the nearest named ancestor and the dialog text it
        // inherits (ElementContext), and the open container it sits in (`layer`).
        // The last field is true only for an open container's own entry.
        var stack: [(AXNode, String, String, String?, Bool)] = windows.map { ($0, "", "", nil, false) }
        stack += transient.reversed().map { ($0.node, "", ElementContext.inheritedDialogText($0.node), $0.layer, true) }
        var seen = 0
        while let (n, ancestor, dialog, inherited, isRoot) = stack.popLast(), seen < maxNodes, out.count < limit {
            seen += 1
            // An open container is walked once, from its own entry.
            if !isRoot, transient.contains(where: { CFEqual($0.node.element, n.element) }) { continue }
            let role = n.role, subrole = n.subrole
            if isSecure(role: role, subrole: subrole) { continue }  // and nothing under it
            let layer = ElementContext.layer(role: role, subrole: subrole) ?? inherited
            let title = n.title, label = n.label
            if roles.contains(role), let f = n.frame, f.width > 1, f.height > 1,
               let p0 = m.toShot(f.minX, f.minY),
               let p1 = m.toShot(min(f.maxX, m.display.x + m.display.widthPt - 0.5),
                                 min(f.maxY, m.display.y + m.display.heightPt - 0.5))
            {
                let id = n.identifier
                let placeholder = n.string("AXPlaceholderValue") ?? ""
                let help = String((n.string(kAXHelpAttribute) ?? "").prefix(ElementContext.nameLimit))
                let value = String((n.value ?? "").prefix(120))
                let named = !(title.isEmpty && label.isEmpty && id.isEmpty && placeholder.isEmpty && value.isEmpty)
                if named || ElementContext.listsUnnamed(pressable: AXNode.pressRoles.contains(role), help: help, ancestor: ancestor) {
                    let unnamed = title.isEmpty && label.isEmpty && placeholder.isEmpty && help.isEmpty && id.isEmpty
                    out.append((n, AXElementInfo(
                        role: reportedRole(role: role, subrole: subrole),
                        title: title.nilIfEmpty, label: label.nilIfEmpty, placeholder: placeholder.nilIfEmpty,
                        id: id.nilIfEmpty, value: value.nilIfEmpty,
                        x: p0.x, y: p0.y, w: max(1, p1.x - p0.x), h: max(1, p1.y - p0.y),
                        help: help.nilIfEmpty, ancestor: unnamed ? ancestor.nilIfEmpty : nil,
                        dialog: dialog.nilIfEmpty, layer: layer)))
                }
            }
            // Text fields and buttons rarely hold more actionable children.
            if !AXNode.textRoles.contains(role) {
                let own = title.isEmpty ? label : title
                let childAncestor = ElementContext.ancestor(role: role, ownName: own, inherited: ancestor)
                let childDialog = ElementContext.isDialog(role: role, subrole: subrole, title: own) ? dialogText(n, title: own) : dialog
                stack.append(contentsOf: n.children.reversed().map { ($0, childAncestor, childDialog, layer, false) })
            }
        }
        return (a.localizedName, out)
    }

    /// The app's open menus, popovers, sheets and dialogs, found cheaply
    /// (a few attribute reads, no tree walk): dialog windows, sheets and
    /// popovers directly in a window, menus and popovers hanging off the
    /// app (context and pop-up menus), the open menu of the menu bar, and
    /// the container the focused element sits in. Closed menus have no
    /// frame and are left out. Never another app: everything comes from `root`.
    static func transientRoots(_ root: AXNode, windows: [AXNode]) -> [(node: AXNode, layer: String)] {
        var out: [(node: AXNode, layer: String)] = []
        func add(_ n: AXNode) {
            guard let layer = ElementContext.layer(role: n.role, subrole: n.subrole) else { return }
            guard let f = n.frame, f.width > 1, f.height > 1 else { return }
            if out.contains(where: { CFEqual($0.node.element, n.element) }) { return }
            out.append((n, layer))
        }
        root.children.forEach(add)  // context and pop-up menus
        for w in windows {
            add(w)  // a dialog or alert window
            w.children.forEach(add)  // its sheet or popover
        }
        // An open menu bar menu hangs off its selected item.
        if let bar = root.node(kAXMenuBarAttribute) {
            for item in bar.children where (item.attr(kAXSelectedAttribute) as? Bool) == true { item.children.forEach(add) }
        }
        // Focus sits in what just opened (a menu item, a popover's field).
        var p = root.focused
        for _ in 0..<16 {
            guard let n = p else { break }
            let role = n.role
            if ElementContext.layer(role: role, subrole: n.subrole) != nil {
                add(n)
                break
            }
            if role == "AXApplication" || role == "AXWindow" { break }
            p = n.parent
        }
        return out
    }

    /// A dialog's title and the text in it (static texts, a bounded walk,
    /// never under a password field).
    static func dialogText(_ d: AXNode, title: String, maxNodes: Int = 80) -> String {
        ElementContext.dialogText(of: d, title: title, maxNodes: maxNodes)
    }
}

/// Reads the target app's element table (`ax.elements`) with the same walk
/// `AXSearch` uses, and re-reads one element before acting.
///
/// Privacy: password fields and what is under them are never listed; elements
/// whose top-left is not on the frame are skipped.
public enum ElementReader {
    /// Roles the model acts on directly (listed first).
    static let actionable: Set<String> = AXNode.textRoles.union(AXNode.pressRoles).union(["AXCell", "AXRow"])

    public static func snapshot(_ n: AXNode) -> ElementSnapshot? {
        let role = n.role
        guard !role.isEmpty, let f = n.frame else { return nil }  // gone, or not on screen
        let name = [n.title, n.label, n.string("AXPlaceholderValue") ?? "", n.identifier].joined(separator: "\u{1F}")
        return ElementSnapshot(role: role, name: name, frame: [Double(f.minX), Double(f.minY), Double(f.width), Double(f.height)],
                               enabled: n.enabled, pid: n.pid)
    }

    /// The numbered table for one frame: actionable and enabled first, at most `limit`.
    public static func table(of app: NSRunningApplication?, mapping: Mapping?, limit: Int = ElementOrdering.defaultLimit)
        -> (entries: [ElementEntry<AXNode>], truncated: Bool)
    {
        let (_, found) = AXSearch.collect(of: app, mapping: mapping, limit: limit * 3, maxNodes: 4000)
        let entries: [ElementEntry<AXNode>] = found.compactMap { node, info in
            guard let snap = snapshot(node) else { return nil }
            return ElementEntry(info: info, actionable: actionable.contains(info.role), snapshot: snap, ref: node)
        }
        let (numbered, cut) = ElementOrdering.numbered(entries, limit: limit)
        return (numbered, cut || found.count >= limit * 3)
    }

    /// One prompt row for an element: `#1 AXButton 'Send' @734,144` — the same
    /// shape python/opendive/ax.py `table_text` uses (`@x,y` is the centre in
    /// frame pixels, the space `click X Y` uses).
    public static func row(_ info: AXElementInfo) -> String {
        let raw = (info.title ?? info.label ?? "").replacingOccurrences(of: "\n", with: " ")
        let title = raw.isEmpty ? "" : " '\(raw.prefix(40))'"
        let cx = info.x + info.w / 2
        let cy = info.y + info.h / 2
        return "#\(info.n ?? 0) \(info.role)\(title) @\(cx),\(cy)"
    }

    /// The numbered table as prompt lines (`#1 AXButton 'Send' @734,144`).
    public static func tableText<Ref>(_ entries: [ElementEntry<Ref>]) -> String {
        entries.compactMap { $0.info.n == nil ? nil : row($0.info) }.joined(separator: "\n")
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

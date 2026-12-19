import AppKit

/// One drawing on the overlay. The full drawing layer has 15 shape kinds
/// (box, highlight, circle, ellipse, line, arrow, stroke, step, label, card,
/// text, pen, marker, erase, answer) plus `clear`, which the controller
/// handles before parsing. Coordinates are screenshot pixels, like every
/// command; `moves` of pen/marker are relative deltas (DX DY ...).
struct InkItem: Equatable {
    enum Kind: Equatable {
        case box(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, label: String)
        case highlight(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, label: String)
        case circle(x: CGFloat, y: CGFloat, r: CGFloat, label: String)
        case ellipse(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, label: String)
        case line(x1: CGFloat, y1: CGFloat, x2: CGFloat, y2: CGFloat)
        case arrow(x1: CGFloat, y1: CGFloat, x2: CGFloat, y2: CGFloat, label: String)
        case stroke(points: [CGPoint])
        case step(k: Int, x: CGFloat, y: CGFloat, label: String)
        case label(x: CGFloat, y: CGFloat, text: String)
        case card(x: CGFloat, y: CGFloat, text: String)
        case text(x: CGFloat, y: CGFloat, text: String)
        case pen(x: CGFloat, y: CGFloat, moves: [CGPoint])
        case marker(x: CGFloat, y: CGFloat, moves: [CGPoint])
        case eraseID(String)
        case eraseRect(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat)
        case answer(x: CGFloat?, y: CGFloat?, text: String)
    }

    var kind: Kind
    var id: String? = nil
    var color: String? = nil
    var width: CGFloat? = nil
}

// MARK: - Parsing

private struct InkToken {
    let text: String
    let quoted: Bool
}

/// Split on spaces and commas outside quotes; quoted tokens keep their
/// spaces. nil when a quote is left open.
private func lexInk(_ line: String) -> [InkToken]? {
    var out: [InkToken] = []
    var current = ""
    var quoted = false
    var quote: Character?
    func flush() {
        if !current.isEmpty || quoted {
            out.append(InkToken(text: current, quoted: quoted))
        }
        current = ""
        quoted = false
    }
    for ch in line {
        if let q = quote {
            if ch == q {
                quote = nil
            } else {
                current.append(ch)
            }
        } else if ch == "\"" || ch == "'" {
            if !current.isEmpty { flush() }
            quote = ch
            quoted = true
        } else if ch == " " || ch == "\t" || ch == "," {
            flush()
        } else {
            current.append(ch)
        }
    }
    if quote != nil { return nil }
    flush()
    return out
}

private let inkColorNames: [String: NSColor] = [
    "red": NSColor(calibratedRed: 1.0, green: 0.27, blue: 0.23, alpha: 1),
    "orange": NSColor(calibratedRed: 1.0, green: 0.55, blue: 0.05, alpha: 1),
    "yellow": NSColor(calibratedRed: 1.0, green: 0.82, blue: 0.2, alpha: 1),
    "green": NSColor(calibratedRed: 0.3, green: 0.8, blue: 0.38, alpha: 1),
    "mint": NSColor(calibratedRed: 0.35, green: 0.88, blue: 0.75, alpha: 1),
    "teal": NSColor(calibratedRed: 0.2, green: 0.72, blue: 0.72, alpha: 1),
    "cyan": NSColor(calibratedRed: 0.25, green: 0.78, blue: 1.0, alpha: 1),
    "blue": NSColor(calibratedRed: 0.25, green: 0.55, blue: 1.0, alpha: 1),
    "indigo": NSColor(calibratedRed: 0.42, green: 0.38, blue: 0.9, alpha: 1),
    "purple": NSColor(calibratedRed: 0.68, green: 0.4, blue: 0.95, alpha: 1),
    "pink": NSColor(calibratedRed: 1.0, green: 0.42, blue: 0.68, alpha: 1),
    "brown": NSColor(calibratedRed: 0.62, green: 0.45, blue: 0.32, alpha: 1),
    "gray": NSColor(calibratedWhite: 0.6, alpha: 1),
    "grey": NSColor(calibratedWhite: 0.6, alpha: 1),
    "white": NSColor.white,
    "black": NSColor.black,
]

/// A named colour or `#RRGGBB` / `#RRGGBBAA` (nil when unknown).
func inkColor(named name: String?) -> NSColor? {
    guard let raw = name?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else {
        return nil
    }
    if let c = inkColorNames[raw] { return c }
    guard raw.hasPrefix("#") else { return nil }
    let hex = String(raw.dropFirst())
    guard hex.count == 6 || hex.count == 8, let value = UInt32(hex, radix: 16) else { return nil }
    if hex.count == 6 {
        return NSColor(
            calibratedRed: CGFloat((value >> 16) & 0xFF) / 255.0,
            green: CGFloat((value >> 8) & 0xFF) / 255.0,
            blue: CGFloat(value & 0xFF) / 255.0,
            alpha: 1)
    }
    return NSColor(
        calibratedRed: CGFloat((value >> 24) & 0xFF) / 255.0,
        green: CGFloat((value >> 16) & 0xFF) / 255.0,
        blue: CGFloat((value >> 8) & 0xFF) / 255.0,
        alpha: CGFloat(value & 0xFF) / 255.0)
}

private func inkAlias(_ verb: String) -> String {
    switch verb {
    case "rect", "rectangle": return "box"
    case "oval": return "ellipse"
    case "polyline": return "stroke"
    case "highlighter": return "marker"
    case "badge": return "step"
    case "eraser": return "erase"
    case "callout": return "card"
    default: return verb
    }
}

private func inkNumber(_ token: String) -> CGFloat? {
    guard let value = Double(token), value.isFinite else { return nil }
    return CGFloat(value)
}

/// Parse one draw line into an ink item; nil for other verbs or a malformed
/// line. `clear` is handled by the controller before parsing.
///
///     box X Y W H ["label"]      highlight X Y W H ["label"]
///     circle X Y R ["label"]     ellipse X Y W H ["label"]
///     line X1 Y1 X2 Y2           arrow X1 Y1 X2 Y2 ["label"]
///     stroke X1 Y1 X2 Y2 ...     step K X Y ["label"]
///     label X Y "text"           card X Y "text"       text X Y "text"
///     pen X Y DX DY ...          marker X Y DX DY ...
///     erase @id | erase X Y W H  answer [X Y] "text"
///
/// Options (after the arguments): `@id`, `color=NAME|#RRGGBB[AA]`, `width=N`;
/// unknown options are ignored so a newer planner cannot break the layer.
func parseInk(_ line: String) -> InkItem? {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let tokens = lexInk(trimmed), let first = tokens.first else {
        return nil
    }
    let verb = inkAlias(first.text.lowercased())
    let rest = Array(tokens.dropFirst())

    // `answer` may be followed by unquoted prose (`answer The menu is at the top`).
    if verb == "answer" {
        return parseAnswer(rest)
    }

    var i = 0
    var nums: [CGFloat] = []
    while i < rest.count, !rest[i].quoted, let v = inkNumber(rest[i].text) {
        nums.append(v)
        i += 1
    }
    var text: String?
    if i < rest.count, rest[i].quoted {
        text = rest[i].text
        i += 1
    }
    var options = InkParseOptions()
    if verb == "erase" { options = parseInkOptions(rest, from: 0) } else { options = parseInkOptions(rest, from: i) }

    var item: InkItem?
    switch verb {
    case "box":
        guard nums.count == 4 else { return nil }
        item = InkItem(kind: .box(x: nums[0], y: nums[1], w: nums[2], h: nums[3], label: text ?? ""))
    case "highlight":
        guard nums.count == 4 else { return nil }
        item = InkItem(kind: .highlight(x: nums[0], y: nums[1], w: nums[2], h: nums[3], label: text ?? ""))
    case "ellipse":
        guard nums.count == 4 else { return nil }
        item = InkItem(kind: .ellipse(x: nums[0], y: nums[1], w: nums[2], h: nums[3], label: text ?? ""))
    case "circle":
        guard nums.count == 3, nums[2] > 0 else { return nil }
        item = InkItem(kind: .circle(x: nums[0], y: nums[1], r: nums[2], label: text ?? ""))
    case "arrow":
        guard nums.count == 4 else { return nil }
        item = InkItem(kind: .arrow(x1: nums[0], y1: nums[1], x2: nums[2], y2: nums[3], label: text ?? ""))
    case "line":
        guard nums.count == 4 else { return nil }
        item = InkItem(kind: .line(x1: nums[0], y1: nums[1], x2: nums[2], y2: nums[3]))
    case "stroke":
        guard nums.count >= 4, nums.count % 2 == 0 else { return nil }
        let points = stride(from: 0, to: nums.count, by: 2).map { CGPoint(x: nums[$0], y: nums[$0 + 1]) }
        item = InkItem(kind: .stroke(points: points))
    case "step":
        guard nums.count == 3, nums[0] == nums[0].rounded() else { return nil }
        item = InkItem(kind: .step(k: Int(nums[0]), x: nums[1], y: nums[2], label: text ?? ""))
    case "label":
        guard nums.count == 2, let t = text, !t.isEmpty else { return nil }
        item = InkItem(kind: .label(x: nums[0], y: nums[1], text: t))
    case "card":
        guard nums.count == 2, let t = text, !t.isEmpty else { return nil }
        item = InkItem(kind: .card(x: nums[0], y: nums[1], text: t))
    case "text":
        guard nums.count == 2, let t = text, !t.isEmpty else { return nil }
        item = InkItem(kind: .text(x: nums[0], y: nums[1], text: t))
    case "pen", "marker":
        guard nums.count >= 4, nums.count % 2 == 0 else { return nil }
        let moves = stride(from: 2, to: nums.count, by: 2).map {
            CGPoint(x: nums[$0], y: nums[$0 + 1])
        }
        item = InkItem(
            kind: verb == "pen"
                ? .pen(x: nums[0], y: nums[1], moves: moves)
                : .marker(x: nums[0], y: nums[1], moves: moves))
    case "erase":
        if let name = options.id, text == nil, nums.isEmpty {
            return InkItem(kind: .eraseID(name))
        }
        guard nums.count == 4, options.id == nil else { return nil }
        return InkItem(kind: .eraseRect(x: nums[0], y: nums[1], w: nums[2], h: nums[3]))
    default:
        return nil
    }
    item?.id = options.id
    item?.color = options.color
    item?.width = options.width
    return item
}

private struct InkParseOptions {
    var id: String?
    var color: String?
    var width: CGFloat?
}

private func parseInkOptions(_ tokens: [InkToken], from start: Int) -> InkParseOptions {
    var out = InkParseOptions()
    guard start < tokens.count else { return out }
    for token in tokens[start...] where !token.quoted {
        let s = token.text
        if s.hasPrefix("@") {
            let name = String(s.dropFirst())
            if !name.isEmpty { out.id = name }
            continue
        }
        if let eq = s.firstIndex(of: "=") {
            let key = s[..<eq].lowercased()
            let value = String(s[s.index(after: eq)...])
            switch key {
            case "id":
                if !value.isEmpty { out.id = value }
            case "color", "colour":
                if inkColor(named: value) != nil { out.color = value.lowercased() }
            case "width":
                if let w = inkNumber(value), w > 0 { out.width = w }
            default:
                break  // speed=, icon= and future options are ignored
            }
        } else if inkColor(named: s) != nil {
            out.color = s.lowercased()
        }
        // `keep` and `straight` are accepted and ignored.
    }
    return out
}

private func parseAnswer(_ rest: [InkToken]) -> InkItem? {
    guard !rest.isEmpty else { return nil }
    var i = 0
    var x: CGFloat?
    var y: CGFloat?
    // `answer #N "text"`: the element reference takes the place of X Y.
    if let first = rest.first, !first.quoted, first.text.hasPrefix("#") {
        i = 1
    } else if rest.count >= 2, !rest[0].quoted, !rest[1].quoted,
              let nx = inkNumber(rest[0].text), let ny = inkNumber(rest[1].text)
    {
        x = nx
        y = ny
        i = 2
    }
    guard i < rest.count else { return nil }
    let text: String
    if rest[i].quoted {
        text = rest[i].text
        i += 1
    } else {
        // Unquoted prose: the rest of the line is the answer.
        text = rest[i...].map(\.text).joined(separator: " ")
        i = rest.count
    }
    guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
    let options = parseInkOptions(rest, from: i)
    var item = InkItem(kind: .answer(x: x, y: y, text: text))
    item.id = options.id
    item.color = options.color
    item.width = options.width
    return item
}

// MARK: - Geometry

/// Pure helpers shared by the renderer, the erase command and the tests.
enum InkGeometry {
    /// Map a CGWindowList bounds (global top-left points) into the overlay
    /// view (AppKit bottom-left, origin at the screen's lower-left).
    static func viewRect(window bounds: CGRect, screen: CGRect) -> CGRect {
        let local = CGRect(
            x: bounds.minX - screen.minX, y: bounds.minY - screen.minY,
            width: bounds.width, height: bounds.height)
        let flipped = CGRect(
            x: local.minX, y: screen.height - local.maxY,
            width: local.width, height: local.height)
        return flipped.intersection(CGRect(origin: .zero, size: screen.size))
    }

    /// Bounding box of an ink item in screenshot pixels (nil for erase and
    /// for an answer without a position).
    static func bounds(of item: InkItem) -> CGRect? {
        switch item.kind {
        case .box(let x, let y, let w, let h, _), .highlight(let x, let y, let w, let h, _),
            .ellipse(let x, let y, let w, let h, _):
            return CGRect(x: x, y: y, width: w, height: h)
        case .circle(let x, let y, let r, _):
            return CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)
        case .line(let x1, let y1, let x2, let y2), .arrow(let x1, let y1, let x2, let y2, _):
            return CGRect(
                x: min(x1, x2), y: min(y1, y2), width: abs(x2 - x1), height: abs(y2 - y1)
            ).insetBy(dx: -6, dy: -6)
        case .stroke(let points):
            return pointBounds(points)
        case .step(let k, let x, let y, _):
            _ = k
            return CGRect(x: x - 14, y: y - 14, width: 28, height: 28)
        case .label(let x, let y, let text), .text(let x, let y, let text):
            let width = max(40, CGFloat(text.count) * 8)
            return CGRect(x: x, y: y - 18, width: width, height: 36)
        case .card(let x, let y, let text):
            return CGRect(x: x, y: y - 20, width: 260, height: max(40, CGFloat(text.count / 24 + 1) * 18))
        case .pen(let x, let y, let moves), .marker(let x, let y, let moves):
            return pointBounds(absolutePoints(x: x, y: y, moves: moves))
        case .eraseID, .eraseRect:
            return nil
        case .answer(let x, let y, _):
            guard let x, let y else { return nil }
            return CGRect(x: x, y: y, width: 1, height: 1)
        }
    }

    static func absolutePoints(x: CGFloat, y: CGFloat, moves: [CGPoint]) -> [CGPoint] {
        var points = [CGPoint(x: x, y: y)]
        var cx = x
        var cy = y
        for move in moves {
            cx += move.x
            cy += move.y
            points.append(CGPoint(x: cx, y: cy))
        }
        return points
    }

    private static func pointBounds(_ points: [CGPoint]) -> CGRect? {
        guard let first = points.first else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in points.dropFirst() {
            minX = min(minX, p.x)
            maxX = max(maxX, p.x)
            minY = min(minY, p.y)
            maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).insetBy(dx: -6, dy: -6)
    }

    /// True when `item` touches an erase rectangle (screenshot pixels).
    static func touches(_ item: InkItem, eraseRect: CGRect) -> Bool {
        guard let box = bounds(of: item) else { return false }
        return box.intersects(eraseRect)
    }
}

// MARK: - Renderer

/// Click-through full-screen view that draws the ink items. Shapes are
/// clipped to `clip` (the target app's windows, view points); labels, text
/// pills and cards stay unclipped so they remain readable near a window edge.
final class InkView: NSView {
    var items: [InkItem] = [] { didSet { needsDisplay = true } }
    var scale: CGSize = CGSize(width: 1, height: 1) { didSet { needsDisplay = true } }
    var clip: [CGRect]? { didSet { needsDisplay = true } }

    override var isOpaque: Bool { false }

    private let accent = NSColor(calibratedRed: 1.0, green: 0.55, blue: 0.05, alpha: 1)
    private var contrast: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    private func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
        NSPoint(x: x * scale.width, y: bounds.height - y * scale.height)
    }

    private func viewRect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
        let origin = point(x, y + h)
        return CGRect(x: origin.x, y: origin.y, width: w * scale.width, height: h * scale.height)
    }

    private func resolved(_ name: String?) -> NSColor {
        inkColor(named: name) ?? accent
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !items.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        for item in items {
            let color = resolved(item.color)
            switch item.kind {
            case .eraseID, .eraseRect:
                continue
            case .label(let x, let y, let text):
                drawLabelPill(text, at: point(x, y), color: color)
            case .text(let x, let y, let text):
                drawText(text, at: point(x, y), color: color)
            case .card(let x, let y, let text):
                drawCard(text, at: point(x, y), accent: color)
            case .answer(let x, let y, let text):
                drawCard(text, at: point(x ?? 40, y ?? 40), accent: color)
            case .box, .highlight, .circle, .ellipse, .line, .arrow, .stroke, .step, .pen, .marker:
                let clipRects = clip ?? []
                let saved = NSGraphicsContext.current
                saved?.saveGraphicsState()
                if !clipRects.isEmpty { context.clip(to: clipRects) }
                drawShape(item, color: color, context: context)
                saved?.restoreGraphicsState()
                if let (label, at) = shapeLabel(item), !label.isEmpty {
                    drawLabelPill(label, at: at, color: color)
                }
            }
        }
    }

    private func defaultWidth(_ kind: InkItem.Kind) -> CGFloat {
        switch kind {
        case .marker: return 16
        case .arrow, .stroke, .pen: return 3.5
        case .highlight: return 2.5
        default: return 3
        }
    }

    private func drawShape(_ item: InkItem, color: NSColor, context: CGContext) {
        let width = max(1, item.width ?? defaultWidth(item.kind))
        let halo: CGFloat = contrast ? 2 : 0
        color.setStroke()
        switch item.kind {
        case .box(let x, let y, let w, let h, _):
            let rect = viewRect(x, y, w, h)
            let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
            color.withAlphaComponent(0.14).setFill()
            path.fill()
            if halo > 0 {
                NSColor.black.withAlphaComponent(0.4).setStroke()
                path.lineWidth = width + halo
                path.stroke()
                color.setStroke()
            }
            path.lineWidth = width
            path.stroke()
        case .highlight(let x, let y, let w, let h, _):
            let rect = viewRect(x, y, w, h).insetBy(dx: -3, dy: -3)
            let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
            color.withAlphaComponent(0.24).setFill()
            path.fill()
            if halo > 0 {
                NSColor.black.withAlphaComponent(0.4).setStroke()
                path.lineWidth = width + halo
                path.stroke()
                color.setStroke()
            }
            path.lineWidth = width
            path.stroke()
        case .circle(let x, let y, let r, _):
            let centre = point(x, y)
            let radius = r * scale.width
            let rect = NSRect(
                x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)
            let path = NSBezierPath(ovalIn: rect)
            color.withAlphaComponent(0.16).setFill()
            path.fill()
            if halo > 0 {
                NSColor.black.withAlphaComponent(0.4).setStroke()
                path.lineWidth = width + halo
                path.stroke()
                color.setStroke()
            }
            path.lineWidth = width
            path.stroke()
        case .ellipse(let x, let y, let w, let h, _):
            let path = NSBezierPath(ovalIn: viewRect(x, y, w, h))
            color.withAlphaComponent(0.16).setFill()
            path.fill()
            if halo > 0 {
                NSColor.black.withAlphaComponent(0.4).setStroke()
                path.lineWidth = width + halo
                path.stroke()
                color.setStroke()
            }
            path.lineWidth = width
            path.stroke()
        case .line(let x1, let y1, let x2, let y2):
            let path = NSBezierPath()
            path.lineWidth = width
            path.lineCapStyle = .round
            path.move(to: point(x1, y1))
            path.line(to: point(x2, y2))
            path.stroke()
        case .arrow(let x1, let y1, let x2, let y2, _):
            let a = point(x1, y1)
            let b = point(x2, y2)
            let path = NSBezierPath()
            path.lineWidth = width
            path.lineCapStyle = .round
            path.move(to: a)
            path.line(to: b)
            path.stroke()
            let angle = atan2(b.y - a.y, b.x - a.x)
            let head: CGFloat = 14
            let headPath = NSBezierPath()
            headPath.lineWidth = width
            headPath.move(to: b)
            headPath.line(to: NSPoint(
                x: b.x - head * cos(angle - 0.45), y: b.y - head * sin(angle - 0.45)))
            headPath.move(to: b)
            headPath.line(to: NSPoint(
                x: b.x - head * cos(angle + 0.45), y: b.y - head * sin(angle + 0.45)))
            headPath.stroke()
        case .stroke(let points):
            guard let first = points.first else { break }
            let path = NSBezierPath()
            path.lineWidth = width
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.move(to: point(first.x, first.y))
            for p in points.dropFirst() { path.line(to: point(p.x, p.y)) }
            path.stroke()
        case .pen(let x, let y, let moves):
            let points = InkGeometry.absolutePoints(x: x, y: y, moves: moves)
            strokePolyline(points, width: width, color: color, alpha: 1)
        case .marker(let x, let y, let moves):
            let points = InkGeometry.absolutePoints(x: x, y: y, moves: moves)
            strokePolyline(points, width: max(width, 16), color: color, alpha: 0.38)
        case .step(let k, let x, let y, _):
            let centre = point(x, y)
            let r: CGFloat = 13
            let rect = NSRect(x: centre.x - r, y: centre.y - r, width: r * 2, height: r * 2)
            let path = NSBezierPath(ovalIn: rect)
            color.setFill()
            path.fill()
            NSColor.white.setStroke()
            path.lineWidth = 2
            path.stroke()
            let number = NSAttributedString(
                string: "\(k)",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .bold),
                    .foregroundColor: NSColor.white,
                ])
            let size = number.size()
            number.draw(at: NSPoint(x: centre.x - size.width / 2, y: centre.y - size.height / 2))
        default:
            break
        }
    }

    private func strokePolyline(_ points: [CGPoint], width: CGFloat, color: NSColor, alpha: CGFloat) {
        guard let first = points.first else { return }
        let path = NSBezierPath()
        path.lineWidth = width
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.move(to: point(first.x, first.y))
        for p in points.dropFirst() { path.line(to: point(p.x, p.y)) }
        if alpha < 1 {
            color.withAlphaComponent(alpha).setStroke()
            path.stroke()
            return
        }
        if contrast {
            NSColor.black.withAlphaComponent(0.4).setStroke()
            let halo = NSBezierPath()
            halo.append(path)
            halo.lineWidth = width + 2
            halo.stroke()
        }
        color.setStroke()
        path.stroke()
    }

    /// Where a shape's label pill goes (view points), or nil when it has none.
    private func shapeLabel(_ item: InkItem) -> (String, NSPoint)? {
        let label: String
        let anchor: NSPoint
        switch item.kind {
        case .box(let x, let y, _, let h, let l), .highlight(let x, let y, _, let h, let l),
            .ellipse(let x, let y, _, let h, let l):
            guard !l.isEmpty else { return nil }
            label = l
            anchor = NSPoint(x: x * scale.width, y: bounds.height - (y + h) * scale.height - 24)
        case .circle(let x, let y, let r, let l):
            guard !l.isEmpty else { return nil }
            label = l
            anchor = NSPoint(
                x: (x - r) * scale.width, y: bounds.height - (y + r) * scale.height - 24)
        case .arrow(let x1, let y1, let x2, let y2, let l):
            _ = (x1, y1)
            guard !l.isEmpty else { return nil }
            label = l
            anchor = NSPoint(x: x2 * scale.width + 8, y: bounds.height - y2 * scale.height + 8)
        case .step(_, let x, let y, let l):
            guard !l.isEmpty else { return nil }
            label = l
            anchor = NSPoint(x: x * scale.width + 18, y: bounds.height - y * scale.height + 8)
        default:
            return nil
        }
        let size = labelPillSize(label)
        let clamped = NSPoint(
            x: min(max(6, anchor.x), max(6, bounds.width - size.width - 6)),
            y: min(max(6, anchor.y), max(6, bounds.height - size.height - 6)))
        return (label, clamped)
    }

    private func labelPillSize(_ text: String) -> NSSize {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        return NSSize(width: size.width + 16, height: max(20, size.height + 6))
    }

    private func drawLabelPill(_ text: String, at origin: NSPoint, color: NSColor) {
        guard !text.isEmpty else { return }
        let size = labelPillSize(text)
        let rect = NSRect(x: origin.x, y: origin.y - size.height, width: size.width, height: size.height)
        let path = NSBezierPath(roundedRect: rect, xRadius: size.height / 2, yRadius: size.height / 2)
        color.setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.85).setStroke()
        path.lineWidth = contrast ? 1.5 : 1
        path.stroke()
        NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
        ).draw(at: NSPoint(x: rect.minX + 8, y: rect.minY + 3))
    }

    private func drawText(_ text: String, at origin: NSPoint, color: NSColor) {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.65)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: color,
            .shadow: shadow,
        ]
        NSAttributedString(string: text, attributes: attributes).draw(
            at: NSPoint(x: origin.x, y: origin.y - 18))
    }

    private func drawCard(_ text: String, at origin: NSPoint, accent: NSColor) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph,
        ]
        let body = NSAttributedString(string: text, attributes: attributes)
        let bounds = body.boundingRect(
            with: NSSize(width: 360, height: 10_000), options: [.usesLineFragmentOrigin])
        let width = min(max(bounds.width + 20, 120), 380)
        let height = bounds.height + 16
        let screen = self.bounds
        let x = min(max(8, origin.x), max(8, screen.width - width - 8))
        let y = min(max(8, origin.y - height), max(8, screen.height - height - 8))
        let rect = NSRect(x: x, y: y, width: width, height: height)
        let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
        NSColor(calibratedWhite: 0.08, alpha: 0.92).setFill()
        path.fill()
        accent.setStroke()
        path.lineWidth = contrast ? 2 : 1.5
        path.stroke()
        body.draw(
            with: NSRect(x: x + 10, y: y + 8, width: width - 20, height: height - 16),
            options: [.usesLineFragmentOrigin])
    }
}

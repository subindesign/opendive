import AppKit
import SwiftUI

/// A small Markdown subset for the written answer: headings, paragraphs,
/// bullets, numbered steps, code blocks and rules. Inline bold/italic/code is
/// left for the view (AttributedString); links never open from the card.
enum AnswerBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case bullet(String)
    case numbered(n: Int, text: String)
    case code(String)
    case rule
}

enum AnswerText {
    /// Same cap as a `say` line (MAX_SAY_CHARS in the Rust core).
    static let maxChars = 600

    static func plain(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `[text](url)` becomes `text` and `<scheme:...>` its plain address:
    /// nothing on the overlay is a live link (the model wrote the text).
    static func stripLinks(_ text: String) -> String {
        var out = text.replacingOccurrences(
            of: #"\[([^\]\n]*)\]\(([^)\n]*)\)"#, with: "$1", options: .regularExpression)
        out = out.replacingOccurrences(
            of: #"<([a-zA-Z][a-zA-Z0-9+.-]*:[^>\s]*)>"#, with: "$1",
            options: .regularExpression)
        return out
    }

    /// Links stripped, trimmed and capped at `maxChars`.
    static func capped(_ text: String) -> String {
        let stripped = stripLinks(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard stripped.count > maxChars else { return stripped }
        return String(stripped.prefix(maxChars)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when a reply reads as a written answer (several lines or Markdown
    /// blocks) rather than a one-line spoken caption.
    static func looksRich(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.contains("\n") { return true }
        if t.hasPrefix("#") || t.hasPrefix("```") || t.hasPrefix("- ") || t.hasPrefix("* ")
            || t.hasPrefix("• ")
        {
            return true
        }
        return t.range(of: #"^\d{1,3}[.)]\s+"#, options: .regularExpression) != nil
    }

    static func parse(_ text: String) -> [AnswerBlock] {
        var out: [AnswerBlock] = []
        var para: [String] = []
        var code: [String]?
        func flush() {
            if !para.isEmpty {
                out.append(.paragraph(para.joined(separator: " ")))
                para = []
            }
        }
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if let c = code {
                    out.append(.code(c.joined(separator: "\n")))
                    code = nil
                } else {
                    flush()
                    code = []
                }
                continue
            }
            if code != nil {
                code!.append(raw)
                continue
            }
            if line.isEmpty {
                flush()
                continue
            }
            if let m = line.range(of: #"^#{1,3}\s+"#, options: .regularExpression) {
                flush()
                let level = line[m].filter { $0 == "#" }.count
                out.append(.heading(level: level, text: String(line[m.upperBound...])))
            } else if line == "---" || line == "***" {
                flush()
                out.append(.rule)
            } else if let m = line.range(of: #"^[-*•]\s+"#, options: .regularExpression) {
                flush()
                out.append(.bullet(String(line[m.upperBound...])))
            } else if let m = line.range(of: #"^\d{1,3}[.)]\s+"#, options: .regularExpression) {
                flush()
                let n = Int(line[m].prefix { $0.isNumber }) ?? 1
                out.append(.numbered(n: n, text: String(line[m.upperBound...])))
            } else {
                para.append(line)
            }
        }
        if let c = code { out.append(.code(c.joined(separator: "\n"))) }
        flush()
        return out
    }

    /// Inline Markdown with every link turned off: a click on the card can
    /// never open a page the model wrote.
    static func attributed(_ s: String) -> AttributedString {
        var md =
            (try? AttributedString(
                markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
        let linked = md.runs.filter { $0.link != nil }.map(\.range)
        for r in linked { md[r].link = nil }
        return md
    }
}

enum AnswerCardMetrics {
    static let width: CGFloat = 380
    static let maxHeight: CGFloat = 420
    static let headerHeight: CGFloat = 40

    static func textSize(_ s: String, font: NSFont, width: CGFloat) -> CGSize {
        let r = (s as NSString).boundingRect(
            with: CGSize(width: width, height: 4000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font])
        return CGSize(width: ceil(r.width), height: ceil(r.height))
    }

    /// The panel size for an answer: fixed width, height from the parsed
    /// blocks, capped so a long answer scrolls inside the card.
    static func size(for text: String) -> CGSize {
        let bodyWidth = width - 28
        var height: CGFloat = 0
        let blocks = AnswerText.parse(text)
        for (index, block) in blocks.enumerated() {
            if index > 0 { height += 8 }
            switch block {
            case .heading(let level, let t):
                let font = NSFont.systemFont(ofSize: level == 1 ? 15 : 13.5, weight: .semibold)
                height += textSize(t, font: font, width: bodyWidth).height + 2
            case .paragraph(let t):
                height += textSize(t, font: .systemFont(ofSize: 13), width: bodyWidth).height
            case .bullet(let t), .numbered(_, let t):
                let font = NSFont.systemFont(ofSize: 13)
                height += max(18, textSize(t, font: font, width: bodyWidth - 25).height)
            case .code(let t):
                let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
                height += textSize(t, font: font, width: bodyWidth - 16).height + 16
            case .rule:
                height += 1
            }
        }
        let total = height + headerHeight + 18
        return CGSize(width: width, height: min(maxHeight, max(96, total)))
    }
}

/// Hosting view that takes the first click: the card's panel is never key,
/// so a click on Copy / x / the card must land without activating the app.
/// While the executor is posting input, a mouse-down is dropped: a click it
/// posted must never reach — let alone answer — the confirmation pill.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard ConfirmGate.allows(posting: InjectedInput.shared.posting) else { return }
        super.mouseDown(with: event)
    }
}

final class AnswerCardModel: ObservableObject {
    @Published var text: String = ""
    @Published var error: Bool = false
}

/// The written answer on the overlay: Markdown blocks, scrolls when tall,
/// Copy and dismiss (x, a click on the card, or Esc). Links are inert; the
/// text is capped like a `say` line.
struct AnswerCardView: View {
    @ObservedObject var model: AnswerCardModel
    let onCopy: () -> Void
    let onDismiss: () -> Void

    @State private var copied = false
    @State private var hoverCopy = false
    @State private var hoverClose = false
    @Environment(\.colorSchemeContrast) private var contrast

    private let accent = Color(red: 1.0, green: 0.55, blue: 0.15)
    private var errorColor: Color { Color(red: 1.0, green: 0.32, blue: 0.28) }
    private var increase: Bool {
        contrast == .increased
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: model.error ? "exclamationmark.triangle.fill" : "text.bubble.fill")
                    .foregroundStyle(model.error ? errorColor : accent)
                    .font(.system(size: 12, weight: .semibold))
                Text(model.error ? "What happened" : "OpenDive")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(increase ? 0.95 : 0.7))
                Spacer()
                cardButton(
                    title: copied ? "Copied" : "Copy",
                    symbol: copied ? "checkmark" : "doc.on.doc",
                    help: "Copy the answer", hover: $hoverCopy
                ) {
                    onCopy()
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
                }
                cardButton(
                    title: nil, symbol: "xmark", help: "Dismiss the answer (Esc)",
                    hover: $hoverClose
                ) {
                    onDismiss()
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 4)
            ViewThatFits(in: .vertical) {
                blocks
                ScrollView(.vertical) { blocks }
            }
            .frame(maxHeight: AnswerCardMetrics.maxHeight - AnswerCardMetrics.headerHeight)
        }
        .frame(width: AnswerCardMetrics.width, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.black.opacity(increase ? 0.96 : 0.9))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(
                    Color.white.opacity(increase ? 0.55 : 0.16),
                    lineWidth: increase ? 1.2 : 0.8)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onDismiss)
        // Belt and braces with attributed(): no URL ever opens from the card.
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.error ? "OpenDive: what happened" : "OpenDive's answer")
    }

    private var blocks: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(AnswerText.parse(model.text).enumerated()), id: \.offset) { _, b in
                block(b)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func inline(_ s: String) -> Text {
        Text(AnswerText.attributed(s))
    }

    @ViewBuilder private func block(_ b: AnswerBlock) -> some View {
        switch b {
        case .heading(let level, let t):
            inline(t)
                .font(.system(size: level == 1 ? 15 : 13.5, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.top, 2)
        case .paragraph(let t):
            inline(t)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.94))
                .fixedSize(horizontal: false, vertical: true)
        case .bullet(let t):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Circle().fill(accent).frame(width: 5, height: 5)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                inline(t)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.94))
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .numbered(let n, let t):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text("\(n)")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(accent))
                inline(t)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.94))
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .code(let t):
            Text(t)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.white.opacity(0.95))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.08)))
        case .rule:
            Rectangle().fill(Color.white.opacity(0.18)).frame(height: 1)
        }
    }

    private func cardButton(
        title: String?, symbol: String, help: String, hover: Binding<Bool>,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 10, weight: .bold))
            if let title {
                Text(title).font(.system(size: 10.5, weight: .medium))
            }
        }
        .foregroundStyle(.white.opacity(increase ? 0.95 : 0.78))
        .padding(.horizontal, title == nil ? 6 : 8)
        .frame(height: 22)
        .background(Capsule().fill(Color.white.opacity(hover.wrappedValue ? 0.2 : 0.1)))
        .contentShape(Capsule())
        .onHover { hover.wrappedValue = $0 }
        .onTapGesture(perform: action)
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(help)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, action)
    }
}

/// Owns the floating answer card. It never activates the app; a click on the
/// card or x dismisses it, Copy writes the plain text to the pasteboard.
final class AnswerCardController {
    private let model = AnswerCardModel()
    private var panel: NSPanel?
    private(set) var visible = false

    /// Show an answer near the pointer (the screen's centre when nil).
    func show(_ text: String, error: Bool = false, near pointer: CGPoint? = nil) {
        let capped = AnswerText.capped(text)
        guard !capped.isEmpty else { return }
        model.text = capped
        model.error = error
        buildIfNeeded()
        layout(near: pointer ?? NSEvent.mouseLocation)
        panel?.orderFrontRegardless()
        visible = true
    }

    /// Clear the answer and hide the card.
    func dismiss() {
        visible = false
        model.text = ""
        model.error = false
        panel?.orderOut(nil)
    }

    private func copyToPasteboard() {
        let plain = AnswerText.plain(model.text)
        guard !plain.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(plain, forType: .string)
    }

    private func buildIfNeeded() {
        guard panel == nil else { return }
        let host = FirstMouseHostingView(
            rootView: AnswerCardView(
                model: model,
                onCopy: { [weak self] in self?.copyToPasteboard() },
                onDismiss: { [weak self] in self?.dismiss() }))
        host.frame = NSRect(x: 0, y: 0, width: AnswerCardMetrics.width, height: 160)
        host.autoresizingMask = [.width, .height]
        let p = OverlayPanel(
            contentRect: host.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.ignoresMouseEvents = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.becomesKeyOnlyIfNeeded = true
        p.contentView = host
        panel = p
    }

    private func layout(near pointer: CGPoint) {
        guard let panel else { return }
        let size = AnswerCardMetrics.size(for: model.text)
        guard let screen = NSScreen.main else { return }
        let frame = screen.frame
        var x = pointer.x + 20
        if x + size.width > frame.maxX - 8 { x = pointer.x - size.width - 20 }
        x = min(max(frame.minX + 8, x), frame.maxX - size.width - 8)
        var y = pointer.y - size.height - 20
        if y < frame.minY + 8 { y = pointer.y + 20 }
        y = min(max(frame.minY + 8, y), frame.maxY - size.height - 8)
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }
}

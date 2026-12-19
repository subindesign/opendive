import AppKit
import SwiftUI

enum SpeechBubbleStyle: Equatable {
    /// A spoken / written reply (`say`, `done`, the live model's chunks).
    case say
    /// A live partial transcript: blinking caret, replaced by the final text.
    case transcript
}

/// The text the bubble shows (observable so the view updates itself).
final class SpeechBubbleState: ObservableObject {
    @Published var text: String = ""
    @Published var style: SpeechBubbleStyle = .say
    @Published var tailOnLeft: Bool = true
}

/// Rounded bubble with a small tail pointing at the companion.
struct SpeechBubbleShape: Shape {
    var tailOnLeft: Bool

    func path(in r: CGRect) -> Path {
        let tail: CGFloat = 8
        let rect = CGRect(
            x: tailOnLeft ? r.minX + tail : r.minX, y: r.minY,
            width: r.width - tail, height: r.height)
        var p = Path(
            roundedRect: rect, cornerRadius: min(14, rect.height / 2), style: .continuous)
        let cy = r.midY
        if tailOnLeft {
            p.move(to: CGPoint(x: rect.minX + 1, y: cy - 5))
            p.addQuadCurve(
                to: CGPoint(x: r.minX, y: cy), control: CGPoint(x: rect.minX - 2, y: cy - 1))
            p.addQuadCurve(
                to: CGPoint(x: rect.minX + 1, y: cy + 5),
                control: CGPoint(x: rect.minX - 2, y: cy + 1))
        } else {
            p.move(to: CGPoint(x: rect.maxX - 1, y: cy - 5))
            p.addQuadCurve(
                to: CGPoint(x: r.maxX, y: cy), control: CGPoint(x: rect.maxX + 2, y: cy - 1))
            p.addQuadCurve(
                to: CGPoint(x: rect.maxX - 1, y: cy + 5),
                control: CGPoint(x: rect.maxX + 2, y: cy + 1))
        }
        return p
    }
}

/// A capped 4-line bubble beside the companion (240 pt wide). A transcript
/// carries a blinking caret (static under Reduce Motion).
struct SpeechBubbleView: View {
    @ObservedObject var state: SpeechBubbleState
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let width: CGFloat = 240
    /// Inner text width: 240 minus the tail (8) and 12 pt padding a side.
    static let textWidth: CGFloat = 208

    private var increase: Bool {
        contrast == .increased
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }
    private let caretColor = Color(red: 1.0, green: 0.6, blue: 0.2)

    var body: some View {
        let isTranscript = state.style == .transcript
        let textColor = isTranscript ? Color.white.opacity(0.85) : Color.white.opacity(0.96)
        let fillOpacity = increase ? 0.96 : 0.88
        let strokeOpacity = increase ? 0.55 : 0.16
        let strokeWidth: CGFloat = increase ? 1.2 : 0.8
        let leadingPadding: CGFloat = 12 + (state.tailOnLeft ? 8 : 0)
        let trailingPadding: CGFloat = 12 + (state.tailOnLeft ? 0 : 8)
        let textAlignment: Alignment = state.tailOnLeft ? .leading : .trailing
        let spokenLabel = isTranscript ? "Heard: \(state.text)" : state.text
        return Text(state.text)
            .font(.system(size: 13))
            .foregroundStyle(textColor)
            .multilineTextAlignment(.leading)
            .lineLimit(4)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: Self.textWidth, alignment: .leading)
            .overlay(alignment: .bottomTrailing) {
                if isTranscript {
                    caret.offset(x: 5, y: 1)
                }
            }
            .padding(.vertical, 9)
            .padding(.leading, leadingPadding)
            .padding(.trailing, trailingPadding)
            .frame(width: Self.width, alignment: textAlignment)
            .background(
                SpeechBubbleShape(tailOnLeft: state.tailOnLeft)
                    .fill(Color.black.opacity(fillOpacity))
            )
            .overlay(
                SpeechBubbleShape(tailOnLeft: state.tailOnLeft)
                    .stroke(
                        Color.white.opacity(strokeOpacity),
                        lineWidth: strokeWidth)
            )
            .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenLabel)
    }

    @ViewBuilder private var caret: some View {
        if reduceMotion {
            Rectangle().fill(caretColor).frame(width: 1.5, height: 14)
        } else {
            TimelineView(.animation(minimumInterval: 0.25)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                Rectangle()
                    .fill(caretColor)
                    .frame(width: 1.5, height: 14)
                    .opacity(t.truncatingRemainder(dividingBy: 1.0) < 0.5 ? 1 : 0)
            }
        }
    }
}

/// The spoken feedback bubble. It sits beside the companion panel when one is
/// on screen (`companionFrame`), else at the bottom centre just above the
/// Dock (the live model's `[live] …` chunks). Four lines at most; hidden by
/// `clear()` (next run, dismiss, stop).
final class SpeechBubbleController {
    private let state = SpeechBubbleState()
    private var panel: NSPanel?
    private var buffer = ""
    private var hideWork: DispatchWorkItem?

    /// The companion panel's frame in screen (AppKit) coordinates; nil keeps
    /// the bottom-centre placement.
    var companionFrame: (() -> NSRect?)?

    /// One text chunk of the live model's reply (the `[live] …` log lines).
    func show(chunk: String) {
        let piece = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !piece.isEmpty else { return }
        buffer = buffer.isEmpty ? piece : buffer + " " + piece
        state.text = buffer
        state.style = .say
        present()
        hideLater(after: 6.0)
    }

    /// A final `say` / `done` reply: replaces any live transcript.
    func showSay(_ text: String) {
        let piece = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !piece.isEmpty else {
            clear()
            return
        }
        buffer = piece
        state.text = piece
        state.style = .say
        present()
        let words = piece.split(separator: " ").count
        hideLater(after: 6.0 + 0.05 * Double(words))
    }

    /// A live partial transcript: blinking caret, replaced by the final text
    /// (`showSay`) or cleared by the next run.
    func showTranscript(_ text: String) {
        let piece = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !piece.isEmpty else {
            clear()
            return
        }
        buffer = piece
        state.text = piece
        state.style = .transcript
        hideWork?.cancel()
        hideWork = nil
        present()
    }

    /// Hide at once (new request, session stopped, dismiss / Esc).
    func clear() {
        hideWork?.cancel()
        hideWork = nil
        buffer = ""
        state.text = ""
        panel?.orderOut(nil)
    }

    private func hideLater(after seconds: TimeInterval) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.buffer = ""
            self.state.text = ""
            self.panel?.orderOut(nil)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func present() {
        buildIfNeeded()
        place()
        panel?.orderFrontRegardless()
    }

    private func buildIfNeeded() {
        guard panel == nil else { return }
        let host = NSHostingView(rootView: SpeechBubbleView(state: state))
        host.frame = NSRect(x: 0, y: 0, width: SpeechBubbleView.width, height: 60)
        let p = OverlayPanel(
            contentRect: host.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.contentView = host
        panel = p
    }

    /// Beside the companion when it is on screen (flipped to its left near
    /// the screen edge, never overlapping the pill), else bottom-centre.
    ///
    /// The view has a fixed width (so SwiftUI wraps the text and reports the
    /// wrapped height); the bottom-centre fallback's bottom edge sits 16 pt
    /// above the Dock, `visibleFrame` already excluding it.
    private func place() {
        buildIfNeeded()
        guard let panel, let host = panel.contentView as? NSHostingView<SpeechBubbleView> else {
            return
        }
        host.layoutSubtreeIfNeeded()
        let width = SpeechBubbleView.width
        let height = max(host.fittingSize.height, 36)
        guard let screen = NSScreen.main else { return }
        let frame = screen.visibleFrame
        if let companion = companionFrame?(), companion.width > 0, companion.intersects(screen.frame) {
            let flip = companion.maxX + 8 + width > frame.maxX - 8
            state.tailOnLeft = !flip
            let x = flip ? companion.minX - 8 - width : companion.maxX + 8
            let y = companion.midY - height / 2
            let clampedX = min(max(frame.minX + 8, x), frame.maxX - width - 8)
            let clampedY = min(max(frame.minY + 8, y), frame.maxY - height - 8)
            panel.setFrame(
                NSRect(x: clampedX, y: clampedY, width: width, height: height), display: true)
            return
        }
        state.tailOnLeft = true
        panel.setFrame(
            NSRect(x: frame.midX - width / 2, y: frame.minY + 16, width: width, height: height),
            display: true)
    }
}

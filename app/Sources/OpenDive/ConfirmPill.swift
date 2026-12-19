import AppKit
import SwiftUI

/// Fixed geometry shared by the panel controller (click routing) and the
/// SwiftUI views (what is drawn), so a click lands on what the user sees.
enum OverlayLayout {
    static let companionSize = CGSize(width: 330, height: 66)
    static let gap: CGFloat = 6
    static let labelPillSize = CGSize(width: 220, height: 26)
    static let confirmPillSize = CGSize(width: 322, height: 46)
    /// The companion panel is tall enough for the confirm pill at all times,
    /// so showing or hiding the pill never moves the companion.
    static let pillAreaHeight: CGFloat = confirmPillSize.height
    static let panelSize = CGSize(width: 330, height: companionSize.height + gap + pillAreaHeight)

    /// The part of the panel that takes clicks, in AppKit bottom-left panel
    /// coordinates. Everything else is click-through.
    static func interactiveRect(confirm: Bool) -> CGRect {
        let pill = confirm ? confirmPillSize : labelPillSize
        return CGRect(
            x: (panelSize.width - pill.width) / 2,
            y: pillAreaHeight - pill.height,
            width: pill.width, height: pill.height)
    }

    /// Whether the panel may take a click at `local` (AppKit bottom-left panel
    /// coordinates). While the executor is posting, nothing is clickable:
    /// a click it posts must never answer its own confirmation pill.
    static func acceptsClicks(shown: Bool, confirm: Bool, local: CGPoint, posting: Bool) -> Bool {
        guard shown, !posting else { return false }
        return interactiveRect(confirm: confirm).contains(local)
    }
}

/// A pending confirmation as the overlay shows it.
struct OverlayConfirm: Equatable {
    let line: String
    let code: String
    let reason: String
    /// Seconds until the pill answers No by itself; nil when the server has
    /// no countdown (older brains) and the pill keeps Yes / No.
    let timeout: Int?

    /// Text as the pill shows it: control characters (newlines, tabs, ANSI
    /// escapes, C0/C1 controls) and invisible format characters (bidi
    /// overrides, zero-width joiners, line/paragraph separators) are stripped,
    /// so a command line can neither break the pill's layout nor disguise
    /// what will run.
    static func displayText(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                continue
            default:
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// The command line without control characters.
    var cleanLine: String { Self.displayText(line) }

    var summary: String {
        timeout == nil ? "Run \(cleanLine)?" : "Run \(cleanLine)"
    }

    /// The refusal reason (private mode, desktop click, the gate's rule) stays
    /// visible under the countdown.
    var reasonLine: String {
        let code = Self.displayText(self.code)
        let reason = Self.displayText(self.reason)
        if code.isEmpty { return reason }
        if reason.isEmpty { return code }
        return "\(code): \(reason)"
    }
}

/// The countdown of a confirmation pill. Pure so the timeout rules (answers
/// No once) can be tested without a window.
struct OverlayCountdown: Equatable {
    var total: Double
    var remaining: Double

    init(seconds: Int) {
        total = Double(max(1, seconds))
        remaining = Double(max(0, seconds))
    }

    var secondsLeft: Int { Int(max(0, remaining).rounded(.up)) }

    var fraction: Double {
        guard total > 0 else { return 0 }
        return max(0, min(1, remaining / total))
    }

    /// Advance the clock. Returns true on the tick that reaches zero, once.
    @discardableResult
    mutating func advance(by seconds: Double) -> Bool {
        let before = remaining
        remaining = max(0, remaining - max(0, seconds))
        return before > 0 && remaining <= 0
    }
}

/// What a key pressed on the confirmation pill does.
enum ConfirmKeyAction: Equatable {
    case cancel
    /// Swallowed: Return / Enter must never approve a confirmation.
    case block
    case pass
}

/// What the confirmation pill is allowed to do while the executor is posting
/// input: a click or key it posts must never answer the question it asked.
enum ConfirmGate {
    /// True while the executor is not posting: the pill may take clicks and
    /// accept an answer. Cancel / timeout (No) are allowed either way.
    static func allows(posting: Bool) -> Bool { !posting }

    /// Whether an answer may be sent right now. Accepting (Yes / Now) is
    /// refused while posting; cancelling (No / Esc / timeout) is not.
    static func allowsAnswer(accept: Bool, posting: Bool) -> Bool {
        accept ? allows(posting: posting) : true
    }
}

enum ConfirmKeys {
    static let escapeKeyCode: UInt16 = 53
    static let returnKeyCode: UInt16 = 36
    static let keypadEnterKeyCode: UInt16 = 76

    /// Esc cancels; Return and keypad Enter never approve; anything else
    /// passes through to the normal responder chain.
    static func action(keyCode: UInt16) -> ConfirmKeyAction {
        switch keyCode {
        case escapeKeyCode: return .cancel
        case returnKeyCode, keypadEnterKeyCode: return .block
        default: return .pass
        }
    }
}

/// Observable state of the confirmation pill inside the companion panel.
final class ConfirmState: ObservableObject {
    @Published var request: OverlayConfirm?
    @Published var remaining: Double = 0
    @Published var total: Double = 0
    @Published var hovering: Bool = false

    var secondsLeft: Int { Int(max(0, remaining).rounded(.up)) }
    var fraction: Double {
        guard total > 0 else { return 0 }
        return max(0, min(1, remaining / total))
    }
}

/// The label pill under the companion: state dot, state word and a Stop
/// button. Only this pill takes clicks; the panel is click-through elsewhere.
struct LabelPillView: View {
    @ObservedObject var state: CompanionState
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            stateDot
            Text(state.phase.word)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button(action: onStop) {
                ZStack {
                    Circle().fill(Color.white.opacity(state.increaseContrast ? 0.24 : 0.14))
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color.white)
                        .frame(width: 7, height: 7)
                }
                .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop task")
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .frame(width: OverlayLayout.labelPillSize.width, height: OverlayLayout.labelPillSize.height)
        .background(
            Capsule().fill(Color.black.opacity(state.increaseContrast ? 0.95 : 0.84))
        )
        .overlay(
            Capsule().stroke(
                Color.white.opacity(state.increaseContrast ? 0.55 : 0.16),
                lineWidth: state.increaseContrast ? 1.2 : 0.5)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("OpenDive, \(state.phase.word)")
    }

    @ViewBuilder private var stateDot: some View {
        if state.phase == .listening && !state.reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                Circle()
                    .fill(CompanionStatus.listening.tint)
                    .frame(width: 6, height: 6)
                    .opacity(0.55 + 0.45 * (0.5 + 0.5 * cos(2 * .pi * t / 1.2)))
            }
        } else {
            Circle().fill(state.phase.tint).frame(width: 6, height: 6)
        }
    }
}

/// The confirmation pill under the companion: countdown ring (timed), the
/// summary, "in N s", Cancel / Now. The old Yes / No shape is kept when the
/// brain sent no timeout. Return never approves; Esc cancels.
struct ConfirmPillView: View {
    let request: OverlayConfirm
    let remaining: Double
    let total: Double
    let hovering: Bool
    let increaseContrast: Bool
    let onCancel: () -> Void
    let onNow: () -> Void

    private var secs: Int { Int(max(0, remaining).rounded(.up)) }
    private var fraction: CGFloat {
        guard total > 0 else { return 0 }
        return CGFloat(max(0, min(1, remaining / total)))
    }
    private let hold = Color(red: 1.0, green: 0.78, blue: 0.25)
    private let accent = Color(red: 1.0, green: 0.55, blue: 0.15)

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                if request.timeout != nil {
                    ring
                    Text(request.summary)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(request.summary)
                        .accessibilityLabel(request.summary)
                    Text("in \(secs) s")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.white.opacity(increaseContrast ? 0.92 : 0.65))
                        .fixedSize()
                    Spacer(minLength: 2)
                    separator
                    Button("Cancel", action: onCancel)
                        .buttonStyle(PillTextButton(color: .white, filled: true))
                        .keyboardShortcut(.cancelAction)
                    // No Return shortcut on Now: a Return still on its way from
                    // the agent's own typed line must never approve.
                    Button("Now", action: onNow)
                        .buttonStyle(PillTextButton(color: accent, filled: false))
                } else {
                    Text(request.summary)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(request.summary)
                        .accessibilityLabel(request.summary)
                    Spacer(minLength: 2)
                    separator
                    Button("Yes, run it", action: onNow)
                        .buttonStyle(PillTextButton(color: accent, filled: false))
                    Button("No", action: onCancel)
                        .buttonStyle(PillTextButton(color: .white, filled: true))
                }
            }
            if !request.reasonLine.isEmpty {
                Text(request.reasonLine)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(increaseContrast ? 0.92 : 0.6))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, 6)
        .padding(.vertical, 2)
        .frame(
            width: OverlayLayout.confirmPillSize.width, height: OverlayLayout.confirmPillSize.height,
            alignment: .center
        )
        .background(
            Capsule().fill(Color.black.opacity(hovering ? 0.95 : (increaseContrast ? 0.95 : 0.86)))
        )
        .overlay(
            Capsule().stroke(
                hovering ? hold.opacity(0.95) : Color.white.opacity(increaseContrast ? 0.55 : 0.22),
                lineWidth: hovering ? 1.5 : (increaseContrast ? 1.2 : 0.8))
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityText)
        .accessibilityAction(named: "Cancel", onCancel)
        .accessibilityAction(named: "Do it now", onNow)
    }

    /// The whole command line, sanitized (not just what fits on the pill).
    private var accessibilityText: String {
        let base = "OpenDive wants to run \(request.cleanLine)"
        return request.timeout == nil ? base + "?" : base + " in \(secs) seconds"
    }

    private var ring: some View {
        ZStack {
            Circle().stroke(
                hovering ? hold.opacity(0.25) : Color.white.opacity(0.16), lineWidth: 2.2)
            Circle().trim(from: 0, to: fraction)
                .stroke(hold, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(secs)")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
        }
        .frame(width: 22, height: 22)
    }

    private var separator: some View {
        Rectangle()
            .fill(Color.white.opacity(increaseContrast ? 0.45 : 0.18))
            .frame(width: 0.5, height: 18)
    }
}

/// A small capsule text button on the dark overlay pills.
struct PillTextButton: ButtonStyle {
    let color: Color
    let filled: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(
                Capsule().fill(
                    filled
                        ? Color.white.opacity(configuration.isPressed ? 0.24 : 0.12)
                        : Color.clear)
            )
            .contentShape(Capsule())
    }
}

/// The companion panel's root: the companion on top, and directly under it
/// the confirmation pill when one is pending, else the label pill with Stop.
struct CompanionPanelView: View {
    @ObservedObject var state: CompanionState
    @ObservedObject var confirm: ConfirmState
    let onStop: () -> Void
    let onCancel: () -> Void
    let onNow: () -> Void

    var body: some View {
        VStack(spacing: OverlayLayout.gap) {
            CompanionView(state: state)
            ZStack(alignment: .top) {
                if let request = confirm.request {
                    ConfirmPillView(
                        request: request,
                        remaining: confirm.remaining,
                        total: confirm.total,
                        hovering: confirm.hovering,
                        increaseContrast: state.increaseContrast,
                        onCancel: onCancel,
                        onNow: onNow
                    )
                    .frame(
                        width: OverlayLayout.confirmPillSize.width,
                        height: OverlayLayout.confirmPillSize.height)
                } else {
                    LabelPillView(state: state, onStop: onStop)
                        .frame(
                            width: OverlayLayout.labelPillSize.width,
                            height: OverlayLayout.labelPillSize.height)
                }
            }
            .frame(
                width: OverlayLayout.panelSize.width, height: OverlayLayout.pillAreaHeight,
                alignment: .top)
        }
        .frame(
            width: OverlayLayout.panelSize.width, height: OverlayLayout.panelSize.height,
            alignment: .top)
    }
}

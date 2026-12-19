import SwiftUI

/// Shared look for the popover's Answer / Now / Recent cards.
enum PopoverStyle {
    static let cardRadius: CGFloat = 8
    static let cardFill = Color.primary.opacity(0.05)
    static let cardStroke = Color.primary.opacity(0.08)
    static let active = Color.accentColor
    static let waiting = Color.orange
    static let done = Color.green
    static let failed = Color.red
}

/// An inset card for the popover.
struct PopoverCard<Content: View>: View {
    var padding: CGFloat = 10
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: PopoverStyle.cardRadius, style: .continuous)
                    .fill(PopoverStyle.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: PopoverStyle.cardRadius, style: .continuous)
                    .stroke(PopoverStyle.cardStroke, lineWidth: 0.5)
            )
    }
}

/// A small caption above a card, with an optional trailing control.
struct PopoverSectionHeader: View {
    let text: String
    var trailing: AnyView?

    init(_ text: String, trailing: AnyView? = nil) {
        self.text = text
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(text)
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            trailing
        }
    }
}

/// Text-only link button ("Dismiss", "See all", "OK", "Change").
struct PopoverLinkButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .opacity(configuration.isPressed ? 0.55 : 1)
            .contentShape(Rectangle())
    }
}

/// Filled accent button for a card's primary action (POP-4's model offer).
struct PopoverPrimaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.accentColor.opacity(configuration.isPressed ? 0.75 : 1))
            )
    }
}

/// Small bordered button for a card action ("Copy", "Insert", "Copy a report").
struct PopoverSecondaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.primary.opacity(0.18), lineWidth: 0.5)
            )
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Copy shared by the popover's hints and empty states.
enum PopoverCopy {
    /// What works with no model call (the brain's instant `parse_phrase`).
    static let instantExamples = [
        "scroll down", "page up", "next tab", "zoom in", "undo", "open Safari", "type hello",
    ]
    static let instantHelp = "Instant commands need no model: \(instantExamples.joined(separator: ", "))"
    static let emptyRecent = "Nothing yet. Ask for something above."
    static let demoModeNote =
        "The Demo model always runs as a dry run (or Guide): it plans and clicks nothing."

    static func isScripted(provider: String) -> Bool {
        let vendor = provider.split(separator: ":").first.map(String.init)?.lowercased() ?? ""
        return vendor == "fake" || vendor == "demo"
    }

    /// The one-line mode note from `SettingsView`, with
    /// the Demo-model note when the scripted provider is selected (POP-10).
    static func modeNote(mode: String, provider: String) -> String {
        if isScripted(provider: provider), mode != "guide" { return demoModeNote }
        return SettingsView.modeExplanation(mode)
    }
}

/// 16 pt status glyph for a step or a finished run (POP-12 / POP-13):
/// todo ring, active dot, waiting ring, done check, failed cross.
struct PopoverStepGlyph: View {
    let state: PopoverStepState
    var time: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            switch state {
            case .done:
                Circle().fill(PopoverStyle.done.opacity(0.16))
                Image(systemName: "checkmark")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(PopoverStyle.done)
            case .active:
                Circle().fill(PopoverStyle.active.opacity(0.16))
                Circle()
                    .fill(PopoverStyle.active)
                    .frame(width: 6, height: 6)
                    .opacity(reduceMotion ? 1 : 0.5 + 0.5 * cos(time * 4))
            case .waiting:
                Circle()
                    .stroke(PopoverStyle.waiting, lineWidth: 2)
                    .padding(2)
            case .todo:
                Circle()
                    .stroke(Color.secondary.opacity(0.6), lineWidth: 1)
                    .padding(1.5)
            case .failed:
                Circle().fill(PopoverStyle.failed.opacity(0.14))
                Image(systemName: "xmark")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(PopoverStyle.failed)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}

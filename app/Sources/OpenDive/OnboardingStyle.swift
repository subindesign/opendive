import AppKit
import SwiftUI

/// Onboarding look (ONB-42): big type, few colours, every text pair at least
/// WCAG AA (4.5:1) in light and dark. The colours are hex pairs so the contrast
/// test can check the exact values drawn.
enum OnboardingStyle {
    struct Pair: Equatable {
        let light: UInt32
        let dark: UInt32
    }

    // Text and surfaces
    static let inkHex = Pair(light: 0x15171C, dark: 0xF3F4F7)
    static let ink2Hex = Pair(light: 0x50555F, dark: 0xB4B9C4)
    static let surfaceHex = Pair(light: 0xFFFFFF, dark: 0x17191F)
    static let cardHex = Pair(light: 0xF6F7F9, dark: 0x22252D)
    static let cardOnHex = Pair(light: 0xFFF3EE, dark: 0x3A2620)
    /// Buttons and the selected border. White text on it passes AA in both modes.
    static let actionHex = Pair(light: 0xC93C12, dark: 0xC93C12)
    static let actionTextHex = Pair(light: 0xFFFFFF, dark: 0xFFFFFF)
    /// Accent text (links, "Selected"): on surface and card.
    static let accentTextHex = Pair(light: 0xB33A10, dark: 0xFF9A78)
    /// Granted.
    static let okHex = Pair(light: 0x137A50, dark: 0x4FD39A)
    static let lineHex = Pair(light: 0xD5D8DE, dark: 0x3A3E48)
    /// Hero text on the sky band.
    static let heroInkHex = Pair(light: 0x15171C, dark: 0xFFFFFF)

    static func color(_ p: Pair) -> Color {
        Color(nsColor: NSColor(name: nil) { app in
            let dark =
                app.bestMatch(from: [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua])
                != nil
            return NSColor(rgb: dark ? p.dark : p.light)
        })
    }

    static let ink = color(inkHex)
    static let ink2 = color(ink2Hex)
    static let surface = color(surfaceHex)
    static let card = color(cardHex)
    static let cardOn = color(cardOnHex)
    static let action = color(actionHex)
    static let actionText = color(actionTextHex)
    static let accentText = color(accentTextHex)
    static let ok = color(okHex)
    static let line = color(lineHex)
    static let heroInk = color(heroInkHex)

    /// Text drawn on a background; the contrast test walks this list.
    static let textPairs: [(name: String, text: Pair, on: Pair)] = [
        ("ink on surface", inkHex, surfaceHex), ("ink2 on surface", ink2Hex, surfaceHex),
        ("ink on card", inkHex, cardHex), ("ink2 on card", ink2Hex, cardHex),
        ("ink on selected card", inkHex, cardOnHex), ("ink2 on selected card", ink2Hex, cardOnHex),
        ("accent on surface", accentTextHex, surfaceHex), ("accent on card", accentTextHex, cardHex),
        ("accent on selected card", accentTextHex, cardOnHex),
        ("ok on card", okHex, cardHex), ("ok on surface", okHex, surfaceHex),
        ("button text", actionTextHex, actionHex),
    ]

    /// The sky band: day in light mode, dusk in dark mode. Hero text sits on
    /// its lightest (light) or darkest (dark) stop; both are checked.
    static let skyLight: [UInt32] = [0xA9C6F2, 0xD3DCEF, 0xF8D9C2, 0xF6BE9E]
    static let skyDark: [UInt32] = [0x121A33, 0x1E2747, 0x3B2E4A, 0x5A3542]

    static func sky(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(
            colors: (scheme == .dark ? skyDark : skyLight).map { Color(nsColor: NSColor(rgb: $0)) },
            startPoint: .top, endPoint: .bottom)
    }

    // MARK: - WCAG

    static func luminance(_ hex: UInt32) -> Double {
        func channel(_ value: UInt32) -> Double {
            let c = Double(value) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel((hex >> 16) & 0xFF) + 0.7152 * channel((hex >> 8) & 0xFF)
            + 0.0722 * channel(hex & 0xFF)
    }

    static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}

extension NSColor {
    /// `0xRRGGBB` sRGB, used by the onboarding palette and art.
    convenience init(rgb hex: UInt32) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1)
    }
}

// MARK: - VoiceOver audit (ONB-43)

/// What the onboarding views gave VoiceOver while rendering. Tests turn it on,
/// render each page and check that every control has a label and a hint.
@MainActor
enum OnboardingAccessibilityLog {
    struct Entry: Equatable {
        let label: String
        let hint: String?
        let control: Bool
    }

    static var recording = false
    static var entries: [Entry] = []

    static func reset() {
        entries = []
    }
}

extension View {
    /// A control: label and hint for VoiceOver (and the onboarding accessibility
    /// test). Records what it set while the audit log is on.
    @MainActor
    func onboardingControl(_ label: String, hint: String, value: String? = nil) -> some View {
        if OnboardingAccessibilityLog.recording {
            OnboardingAccessibilityLog.entries.append(
                .init(label: label, hint: hint, control: true))
        }
        return accessibilityLabel(label).accessibilityHint(hint).accessibilityValue(value ?? "")
    }

    /// Something VoiceOver reads that is not a control (a heading, a status).
    @MainActor
    func onboardingLabel(_ label: String) -> some View {
        if OnboardingAccessibilityLog.recording {
            OnboardingAccessibilityLog.entries.append(.init(label: label, hint: nil, control: false))
        }
        return accessibilityLabel(label)
    }
}

// MARK: - Controls

/// Orange primary button (Continue, I understand, Done).
struct OnboardingPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(.body, weight: .bold))
            .foregroundStyle(OnboardingStyle.actionText)
            .padding(.horizontal, 20)
            .frame(minHeight: 38)
            .background(RoundedRectangle(cornerRadius: 10).fill(OnboardingStyle.action))
            .opacity(enabled ? (configuration.isPressed ? 0.85 : 1) : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct OnboardingSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(.body, weight: .semibold))
            .foregroundStyle(OnboardingStyle.ink)
            .padding(.horizontal, 16)
            .frame(minHeight: 36)
            .background(RoundedRectangle(cornerRadius: 10).fill(OnboardingStyle.card))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(OnboardingStyle.line, lineWidth: 1))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}

/// Quiet text button (Back, Skip, links).
struct OnboardingTextButtonStyle: ButtonStyle {
    var accent = false
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(.body, weight: .medium))
            .foregroundStyle(accent ? OnboardingStyle.accentText : OnboardingStyle.ink2)
            .padding(.vertical, 6).padding(.horizontal, 4)
            .opacity(enabled ? (configuration.isPressed ? 0.6 : 1) : 0.45)
            .contentShape(Rectangle())
    }
}

/// "On" with a check, or "Off" with an empty circle.
struct OnboardingStatusTag: View {
    let on: Bool
    var onText = "On"
    var offText = "Off"
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 13, weight: .semibold))
            Text(on ? onText : offText).font(.system(.callout, weight: .semibold))
        }
        .foregroundStyle(on ? OnboardingStyle.ok : OnboardingStyle.ink2)
        .padding(.horizontal, 10).frame(minHeight: 26)
        .background(Capsule().fill(OnboardingStyle.surface))
        .overlay(Capsule().stroke(on ? OnboardingStyle.ok : OnboardingStyle.line, lineWidth: 1))
    }
}

struct OnboardingKeycap: View {
    let text: String
    var small = false
    var body: some View {
        Text(text)
            .font(.system(small ? .callout : .title3, design: .rounded, weight: .semibold))
            .foregroundStyle(OnboardingStyle.ink)
            .padding(.horizontal, small ? 7 : 12)
            .frame(minWidth: small ? 32 : 44, minHeight: small ? 26 : 40)
            .background(RoundedRectangle(cornerRadius: 9).fill(OnboardingStyle.surface))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(OnboardingStyle.line, lineWidth: 1))
            .shadow(color: .black.opacity(0.08), radius: 0, y: 2)
    }
}

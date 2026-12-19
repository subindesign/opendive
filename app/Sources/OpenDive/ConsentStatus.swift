import AppKit
import DisclosureCore
import Foundation

/// PRIV-1: the private-mode and sending statuses for the popover banner, the
/// menu-bar title and Settings — from the same `DisclosureCore` sentences as
/// onboarding, the consent window and the menu-bar item (SH-2).
///
/// PRIV-1 wording: "Private: <App> only, shared with <X> when you ask" while
/// idle, "Private: sending only <App> to <X>" while acting, and "Private
/// mode: pick an app to share in Settings" when private mode is chosen but
/// no running app is the target.
enum ConsentStatus {
    /// PRIV-1: "Private mode: pick an app" — private mode has no running app.
    static let noPrivateApp = "Private mode: pick an app"

    /// The private-mode target's display name, resolved from the running apps
    /// (`bundle id -> name`); nil when no app is chosen or the saved app has
    /// quit, so the status reads "Private mode: pick an app".
    static func targetAppName(bundleID: String, running: [String: String]) -> String? {
        let bundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundle.isEmpty else { return nil }
        return running[bundle]
    }

    /// The running Dock apps as `bundle id -> name` (the same list the
    /// Settings > Privacy "App to share" picker offers).
    static func runningAppNames() -> [String: String] {
        let own = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier
        var names: [String: String] = [:]
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                let bundle = app.bundleIdentifier, !bundle.isEmpty,
                app.processIdentifier != own,
                bundle != ownBundle
            else { continue }
            if names[bundle] == nil { names[bundle] = app.localizedName ?? bundle }
        }
        return names
    }

    /// PRIV-1 menu-bar title: "Private: Safari only, shared with OpenAI when
    /// you ask" (idle), "Safari → OpenAI" (acting), "Private mode: pick an app"
    /// when private mode has no running target; otherwise the whole-screen
    /// wording ("Shared with X when you ask", "Screen → X", "Stays on this
    /// Mac"). Unlike `Disclosure.menuBarTitle` (which drops the private
    /// wording while idle), the private-mode idle title says what is shared.
    static func menuBarTitle(
        capture: CaptureMode, targetApp: String?, recipients: [String], active: Bool
    ) -> String {
        let app = nonEmpty(targetApp)
        if capture == .app {
            guard let app else { return noPrivateApp }
            if recipients.isEmpty { return "Private: only \(app), and it stays on this Mac" }
            guard active else {
                return "Private: \(app) only, shared with \(Disclosure.list(recipients)) when you ask"
            }
            return "\(app) → \(recipients.joined(separator: ", "))"
        }
        if recipients.isEmpty { return "Stays on this Mac" }
        guard active else { return "Shared with \(Disclosure.list(recipients)) when you ask" }
        return "Screen → \(recipients.joined(separator: ", "))"
    }

    /// PRIV-1 / POP-3 popover banner sentence: "Shared with X when you ask:
    /// your screen, voice and app text" (idle), "Sending your screen, voice
    /// and app text to X" (acting), private-mode wording from
    /// `Disclosure.indicator`, and "Private mode: pick an app to share in
    /// Settings" when private mode has no running target.
    static func banner(
        capture: CaptureMode, targetApp: String?, recipients: [String], active: Bool,
        voiceLocal: Bool = false
    ) -> String {
        Disclosure.indicator(
            capture: capture, targetApp: nonEmpty(targetApp), recipients: recipients,
            active: active, voiceLocal: voiceLocal)
    }

    /// PRIV-1 Settings > Privacy status line: the idle sentence ("Private:
    /// Safari only, shared with OpenAI when you ask" / "Private mode: pick an
    /// app to share in Settings" / "Shared with OpenAI when you ask…").
    static func settingsLine(
        capture: CaptureMode, targetApp: String?, recipients: [String], voiceLocal: Bool = false
    ) -> String {
        banner(
            capture: capture, targetApp: targetApp, recipients: recipients, active: false,
            voiceLocal: voiceLocal)
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty
        else { return nil }
        return value
    }
}

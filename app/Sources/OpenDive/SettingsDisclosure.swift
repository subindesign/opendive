import DisclosureCore
import SwiftUI

/// CON-3: the Settings > Privacy disclosure lines, built from the same
/// `DisclosureCore` source as onboarding, the consent window and the popover.
///
/// The four lines the plan asks for:
/// - `sending`: what is sent and to whom right now (`SettingsDisclosure.sendingText`);
/// - `capture`: the whole-screen vs private-mode capture description;
/// - `memory`: "Memory is on: … in ~/.opendive" (remote or local variant);
/// - `appNotes`: the per-app notes recipient line.
struct SettingsDisclosureLines: Equatable, Sendable {
    /// "Shared with X when you ask: …" / "Private: X only, shared with … when
    /// you ask" / "Sending …" / "Stays on this Mac".
    let sending: String
    /// Every window on the display vs only the target app's windows.
    let capture: String
    /// The memory sentence while memory is on; nil when it is off.
    let memory: String?
    /// "Notes for one app go to X …" / "… stay on this Mac …".
    let appNotes: String

    init(
        provider: String,
        liveProvider: String = "",
        liveOn: Bool = false,
        captureMode: CaptureMode = .screen,
        targetApp: String? = nil,
        active: Bool = false,
        voiceLocal: Bool = false,
        memoryOn: Bool = true,
        sttURL: String? = nil
    ) {
        let recipients = Disclosure.recipients(
            provider: provider,
            liveProvider: liveProvider.isEmpty ? nil : liveProvider,
            liveOn: liveOn,
            openAIKey: false,
            sttURL: sttURL)
        sending = SettingsDisclosure.sendingText(
            capture: captureMode, targetApp: targetApp, recipients: recipients, active: active,
            voiceLocal: voiceLocal)
        capture = SettingsDisclosure.captureDescription(capture: captureMode)
        memory =
            memoryOn
            ? SettingsDisclosure.memorySentence(
                local: SettingsDisclosure.memoryIsLocal(provider: provider))
            : nil
        appNotes = SettingsDisclosure.appNotesLine(provider: provider)
    }
}

/// CON-3 pure strings (tested in `app/Tests/ClientExecutorTests/ConsentTests.swift`).
enum SettingsDisclosure {
    /// Whole-screen capture (SET-41 "Whole screen").
    static let wholeScreenCapture =
        "Every window on the display you are using streams to the model while OpenDive runs, "
        + "plus your voice and the text of the app you are using."
    /// Private mode (SET-41 "Private mode: one app", SET-42).
    static let privateCapture =
        "Only that app's windows are sent; everything else is blacked out, and OpenDive reads "
        + "and acts in that app only. The target app must be open with a window on screen."

    /// CON-3 sending line: `Disclosure.indicator` (idle form; private-mode
    /// wording when an app is set, "Private mode: pick an app to share in
    /// Settings" when none is).
    static func sendingText(
        capture: CaptureMode, targetApp: String?, recipients: [String], active: Bool = false,
        voiceLocal: Bool = false
    ) -> String {
        ConsentStatus.banner(
            capture: capture, targetApp: targetApp, recipients: recipients, active: active,
            voiceLocal: voiceLocal)
    }

    /// CON-3 capture description: whole screen vs private mode.
    static func captureDescription(capture: CaptureMode) -> String {
        capture == .screen ? wholeScreenCapture : privateCapture
    }

    /// True when the planner runs on this Mac (memory stays here).
    static func memoryIsLocal(provider: String) -> Bool {
        Disclosure.plannerName(provider: provider) == nil
    }

    /// CON-3 memory sentence: the remote form ("… kept only on this Mac in
    /// ~/.opendive") or the local one ("… stay on this Mac in ~/.opendive").
    static func memorySentence(local: Bool) -> String {
        local ? Disclosure.memoryLocal : Disclosure.memorySent
    }

    /// CON-3 app-notes recipient line ("Notes for one app go to X …" or
    /// "… stay on this Mac").
    static func appNotesLine(provider: String) -> String {
        Disclosure.appNotesLine(recipient: Disclosure.notesRecipient(provider: provider))
    }
}

/// CON-3 reusable view: the four disclosure lines for Settings > Privacy's
/// "What leaves your Mac" section. `SettingsPrivacyTab` can drop this in place
/// of its hand-built notes, or read `SettingsDisclosure` directly.
struct SettingsDisclosureLinesView: View {
    let lines: SettingsDisclosureLines
    var showsMemory = true

    init(
        provider: String,
        liveProvider: String = "",
        liveOn: Bool = false,
        captureMode: CaptureMode = .screen,
        targetApp: String? = nil,
        active: Bool = false,
        voiceLocal: Bool = false,
        memoryEnabled: Bool = true,
        sttURL: String? = nil,
        showsMemory: Bool = true
    ) {
        lines = SettingsDisclosureLines(
            provider: provider, liveProvider: liveProvider, liveOn: liveOn,
            captureMode: captureMode, targetApp: targetApp, active: active,
            voiceLocal: voiceLocal, memoryOn: memoryEnabled, sttURL: sttURL)
        self.showsMemory = showsMemory
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            line(lines.sending + ".")
            line(lines.capture)
            if showsMemory, let memory = lines.memory { line(memory) }
            line(lines.appNotes)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

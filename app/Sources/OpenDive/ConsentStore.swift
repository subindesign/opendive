import AVFoundation
import ApplicationServices
import CoreGraphics
import DisclosureCore
import Foundation

/// Where the accepted recipient set lives (UserDefaults
/// `opendive.consentRecipients`: the sorted company names the user agreed to;
/// absent before the first acceptance, `[]` for a "nothing leaves this Mac"
/// acceptance) and the disclosure computed from the app's current settings.
///
/// `wireRecipients` is the set a `session.create` carries as
/// `consent_recipients` for the brain server's consent gate
/// (`python/opendive/consent.py`): nil before the first acceptance, the stored
/// list after it. A live session whose accepted set does not cover its
/// provider/model is refused by the server (fail closed).
enum ConsentStore {
    static let recipientsKey = "opendive.consentRecipients"
    static let onboardedKey = "opendive.onboarded"
    static let resumeStepKey = "opendive.onboardingResumeStep"
    static let captureModeKey = "opendive.captureMode"

    static func load(defaults: UserDefaults = .standard) -> Disclosure.Consent {
        Disclosure.Consent.load(
            stored: defaults.stringArray(forKey: recipientsKey),
            legacyAccepted: false,
            legacyRecipients: { [] })
    }

    /// "I understand": add `recipients` to the accepted set and store it.
    @discardableResult
    static func accept(
        _ recipients: [String], defaults: UserDefaults = .standard
    ) -> Disclosure.Consent {
        var consent = load(defaults: defaults)
        consent.accept(recipients)
        save(consent, defaults: defaults)
        return consent
    }

    static func save(_ consent: Disclosure.Consent, defaults: UserDefaults = .standard) {
        if let stored = consent.stored {
            defaults.set(stored, forKey: recipientsKey)
        } else {
            defaults.removeObject(forKey: recipientsKey)
        }
    }

    /// The accepted recipient set as the wire sends it: nil before the first
    /// acceptance, the sorted list after it (`[]` for local-only).
    static func wireRecipients(defaults: UserDefaults = .standard) -> [String]? {
        load(defaults: defaults).stored
    }

    /// Who receives data for the current settings. Push-to-talk voice stays
    /// local (the STT servers on 127.0.0.1 or Apple's on-device speech); an
    /// OpenAI key saved for the planner sends no voice, so `openAIKey` is
    /// false here. The Live model is named only while Live is on.
    static func recipients(
        provider: String, liveProvider: String, liveOn: Bool, sttURL: String?
    ) -> [String] {
        Disclosure.recipients(
            provider: provider,
            liveProvider: liveProvider,
            liveOn: liveOn,
            openAIKey: false,
            sttURL: sttURL)
    }

    /// The app's current recipients: planner provider, the Live model while
    /// the live session is running or always-listen is on, and the STT
    /// endpoint from `OPENDIVE_STT_URL` when it is not loopback.
    static func currentRecipients(model: BrainModel) -> [String] {
        recipients(
            provider: model.provider,
            liveProvider: model.liveProvider,
            liveOn: model.liveRunning || model.alwaysListen,
            sttURL: AppEnv.value("OPENDIVE_STT_URL"))
    }

    /// True when voice stays on this Mac for these settings. The "Voice stays
    /// on this Mac" switch (`opendive.voiceLocal`) or a local speech model
    /// picked (`opendive.speechModel`) keeps push-to-talk local even when a
    /// custom STT endpoint is configured; a Live session that streams to a
    /// cloud model still sends voice off this Mac. Without either, the
    /// disclosure rule decides (Live off and a loopback/no STT URL).
    static func voiceIsLocal(
        voiceLocal: Bool,
        localModelPicked: Bool,
        liveProvider: String,
        liveOn: Bool,
        sttURL: String?
    ) -> Bool {
        if liveOn, Disclosure.recipient(spec: liveProvider) != nil { return false }
        if voiceLocal || localModelPicked { return true }
        return !Disclosure.voiceLeavesMac(
            liveProvider: liveProvider, liveOn: liveOn, sttURL: sttURL)
    }

    /// True when voice stays on this Mac for the current settings. `pendingLive`
    /// counts as Live on while the consent window is waiting to start it.
    static func currentVoiceLocal(
        model: BrainModel, defaults: UserDefaults = .standard, pendingLive: Bool = false
    ) -> Bool {
        voiceIsLocal(
            voiceLocal: SettingsDefaults.voiceLocal(in: defaults),
            localModelPicked: !SettingsDefaults.speechModel(in: defaults).isEmpty,
            liveProvider: model.liveProvider,
            liveOn: model.liveRunning || model.alwaysListen || pendingLive,
            sttURL: AppEnv.value("OPENDIVE_STT_URL"))
    }

    /// Memory is on when `~/.opendive/memory.txt` has text (the app sends it
    /// with `memory.set`).
    static func memoryOn() -> Bool {
        !(BrainModel.memoryText() ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Accessibility, Screen Recording and Microphone are all granted.
    static var allPermissionsGranted: Bool {
        AXIsProcessTrusted() && CGPreflightScreenCaptureAccess()
            && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    /// The share choice from UserDefaults: private mode when an app is saved,
    /// else the stored segment, else whole screen.
    static func storedCaptureMode(defaults: UserDefaults = .standard) -> CaptureMode {
        let app = (defaults.string(forKey: ScreenStreamer.privateAppKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !app.isEmpty { return .app }
        return defaults.string(forKey: captureModeKey) == CaptureMode.app.rawValue ? .app : .screen
    }

    /// Persist the share choice immediately (ONB-20). Whole screen clears
    /// `opendive.privateApp` so the app captures the whole screen; private
    /// mode keeps a previously picked app, and with none saved the consent
    /// primary stays disabled until one is picked.
    static func setCaptureMode(_ mode: CaptureMode, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: captureModeKey)
        if mode == .screen {
            defaults.set("", forKey: ScreenStreamer.privateAppKey)
        }
    }
}

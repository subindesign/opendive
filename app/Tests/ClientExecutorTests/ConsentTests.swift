import DisclosureCore
import XCTest

@testable import OpenDive

/// Offline tests for the consent gate (CON-1 / CON-2), the private-mode and
/// sending statuses (PRIV-1) and the Settings disclosure lines (CON-3). No
/// window, process, network or UI is run.
final class ConsentTests: XCTestCase {
    private func scratchDefaults() -> UserDefaults {
        let suite = "ai.opendive.tests.consent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    // MARK: - CON-1 / CON-2: the gate decision

    func testFirstAcceptanceIsAlwaysNeededEvenForLocalOnly() {
        let openAI = ConsentGate.decide(accepted: nil, recipients: ["OpenAI"])
        XCTAssertTrue(openAI.blocked)
        XCTAssertEqual(openAI.missing, ["OpenAI"])
        XCTAssertTrue(openAI.firstTime)
        XCTAssertNil(openAI.newLine, "no 'new since you last agreed' before the first agreement")

        let local = ConsentGate.decide(accepted: nil, recipients: [])
        XCTAssertTrue(local.blocked, "the first 'I understand' is still needed on this Mac only")
        XCTAssertTrue(local.missing.isEmpty)
        XCTAssertTrue(local.firstTime)

        let acceptedEmpty = ConsentGate.decide(accepted: [], recipients: [])
        XCTAssertFalse(acceptedEmpty.blocked)
        XCTAssertFalse(acceptedEmpty.firstTime)
        XCTAssertNil(acceptedEmpty.newLine)
    }

    func testCoveredRecipientsNeedNoConsentAndLocalSwitchesNeverAskAgain() {
        let covered = ConsentGate.decide(accepted: ["OpenAI"], recipients: ["OpenAI"])
        XCTAssertFalse(covered.blocked)
        XCTAssertTrue(covered.missing.isEmpty)
        XCTAssertNil(covered.newLine)

        // Local-only setups name no company: switching between local models
        // asks nothing after the first acceptance.
        let fake = ConsentGate.decide(
            provider: "fake:script", liveProvider: "gemini-live:gemini-4-live", liveOn: false,
            sttURL: nil, accepted: [])
        XCTAssertFalse(fake.blocked)
        let ollama = ConsentGate.decide(
            provider: "ollama:qwen3-vl:4b-instruct", liveProvider: "gemini-live:gemini-4-live",
            liveOn: false, sttURL: "http://127.0.0.1:8001/v1/audio/transcriptions", accepted: [])
        XCTAssertFalse(ollama.blocked)
    }

    func testNewProviderAsksAgainWithTheNewLine() {
        let decision = ConsentGate.decide(
            provider: "anthropic:claude-sonnet-5", liveProvider: "gemini-live:gemini-4-live",
            liveOn: false, sttURL: nil, accepted: ["OpenAI"])
        XCTAssertTrue(decision.blocked)
        XCTAssertEqual(decision.missing, ["Anthropic"])
        XCTAssertFalse(decision.firstTime)
        XCTAssertEqual(decision.newLine, "New since you last agreed: Anthropic.")
    }

    func testLiveModelIsNamedOnlyWhileLiveIsOn() {
        let off = ConsentGate.decide(
            provider: "openai:gpt-6-luna", liveProvider: "gemini-live:gemini-4-live",
            liveOn: false, sttURL: nil, accepted: ["OpenAI"])
        XCTAssertFalse(off.blocked, "the Live model is not named while Live is off")

        let on = ConsentGate.decide(
            provider: "openai:gpt-6-luna", liveProvider: "gemini-live:gemini-4-live",
            liveOn: true, sttURL: nil, accepted: ["OpenAI"])
        XCTAssertTrue(on.blocked)
        XCTAssertEqual(on.missing, ["Google"])
        XCTAssertEqual(on.newLine, "New since you last agreed: Google.")

        let alreadyAgreed = ConsentGate.decide(
            provider: "openai:gpt-6-luna", liveProvider: "gemini-live:gemini-4-live",
            liveOn: true, sttURL: nil, accepted: ["Google", "OpenAI"])
        XCTAssertFalse(alreadyAgreed.blocked, "turning Live off and on asks only for a new company")
    }

    func testNonLocalSpeechEndpointIsNamedToo() {
        let decision = ConsentGate.decide(
            provider: "openai:gpt-6-luna", liveProvider: "gemini-live:gemini-4-live",
            liveOn: false, sttURL: "https://stt.example.com/v1/audio/transcriptions",
            accepted: ["OpenAI"])
        XCTAssertTrue(decision.blocked)
        XCTAssertEqual(decision.missing, ["the speech-to-text server at stt.example.com"])
    }

    func testConsentStoreRoundTripAndLocalAcceptance() {
        let defaults = scratchDefaults()
        XCTAssertNil(ConsentStore.wireRecipients(defaults: defaults))
        XCTAssertNil(ConsentStore.load(defaults: defaults).accepted)
        XCTAssertFalse(ConsentStore.load(defaults: defaults).covers(["OpenAI"]))

        ConsentStore.accept(["OpenAI", "Google"], defaults: defaults)
        XCTAssertEqual(ConsentStore.wireRecipients(defaults: defaults), ["Google", "OpenAI"])
        XCTAssertTrue(ConsentStore.load(defaults: defaults).covers(["OpenAI"]))

        let localDefaults = scratchDefaults()
        ConsentStore.accept([], defaults: localDefaults)
        XCTAssertEqual(ConsentStore.wireRecipients(defaults: localDefaults), [])
        XCTAssertTrue(ConsentStore.load(defaults: localDefaults).covers([]))
    }

    func testConsentRecipientsKeepLiveSeparateUntilItIsOn() {
        XCTAssertEqual(
            ConsentStore.recipients(
                provider: "openai:gpt-6-luna", liveProvider: "gemini-live:gemini-4-live",
                liveOn: false, sttURL: nil),
            ["OpenAI"])
        XCTAssertEqual(
            ConsentStore.recipients(
                provider: "openai:gpt-6-luna", liveProvider: "gemini-live:gemini-4-live",
                liveOn: true, sttURL: nil),
            ["OpenAI", "Google"])
    }

    func testCaptureModeStorage() {
        let defaults = scratchDefaults()
        XCTAssertEqual(ConsentStore.storedCaptureMode(defaults: defaults), .screen)
        ConsentStore.setCaptureMode(.app, defaults: defaults)
        XCTAssertEqual(ConsentStore.storedCaptureMode(defaults: defaults), .app)
        defaults.set("com.apple.Safari", forKey: ScreenStreamer.privateAppKey)
        XCTAssertEqual(ConsentStore.storedCaptureMode(defaults: defaults), .app)
        ConsentStore.setCaptureMode(.screen, defaults: defaults)
        XCTAssertEqual(ConsentStore.storedCaptureMode(defaults: defaults), .screen)
        XCTAssertEqual(defaults.string(forKey: ScreenStreamer.privateAppKey), "")
    }

    // MARK: - PRIV-1 / POP-3: status strings

    func testPrivateModeMenuBarTitle() {
        XCTAssertEqual(
            ConsentStatus.menuBarTitle(
                capture: .app, targetApp: "Safari", recipients: ["OpenAI"], active: false),
            "Private: Safari only, shared with OpenAI when you ask")
        XCTAssertEqual(
            ConsentStatus.menuBarTitle(
                capture: .app, targetApp: "Safari", recipients: ["OpenAI"], active: true),
            "Safari → OpenAI")
        XCTAssertEqual(
            ConsentStatus.menuBarTitle(
                capture: .app, targetApp: nil, recipients: ["OpenAI"], active: false),
            "Private mode: pick an app")
        XCTAssertEqual(
            ConsentStatus.menuBarTitle(
                capture: .app, targetApp: "  ", recipients: [], active: false),
            "Private mode: pick an app")
        XCTAssertEqual(
            ConsentStatus.menuBarTitle(
                capture: .screen, targetApp: nil, recipients: ["OpenAI"], active: false),
            "Shared with OpenAI when you ask")
        XCTAssertEqual(
            ConsentStatus.menuBarTitle(
                capture: .screen, targetApp: nil, recipients: [], active: false),
            "Stays on this Mac")
    }

    func testPrivateModeBannerAndSettingsLine() {
        XCTAssertEqual(
            ConsentStatus.banner(
                capture: .app, targetApp: "Safari", recipients: ["OpenAI"], active: false),
            "Private: Safari only, shared with OpenAI when you ask")
        XCTAssertEqual(
            ConsentStatus.banner(
                capture: .app, targetApp: "Safari", recipients: ["OpenAI"], active: true),
            "Private: sending only Safari to OpenAI")
        XCTAssertTrue(
            ConsentStatus.banner(
                capture: .app, targetApp: nil, recipients: ["OpenAI"], active: false
            ).hasPrefix("Private mode: pick an app"))
        XCTAssertEqual(
            ConsentStatus.settingsLine(
                capture: .app, targetApp: "Safari", recipients: ["OpenAI"]),
            "Private: Safari only, shared with OpenAI when you ask")
        XCTAssertEqual(
            ConsentStatus.settingsLine(capture: .app, targetApp: nil, recipients: ["OpenAI"]),
            "Private mode: pick an app to share in Settings")
    }

    func testSendingBannerIdleAndActing() {
        XCTAssertEqual(
            ConsentStatus.banner(
                capture: .screen, targetApp: nil, recipients: ["OpenAI"], active: false),
            "Shared with OpenAI when you ask: your screen, voice and app text")
        XCTAssertEqual(
            ConsentStatus.banner(
                capture: .screen, targetApp: nil, recipients: ["OpenAI"], active: true),
            "Sending your screen, voice and app text to OpenAI")
        XCTAssertEqual(
            ConsentStatus.banner(
                capture: .screen, targetApp: nil, recipients: [], active: false),
            "Your screen, voice and app text stay on this Mac")
        XCTAssertEqual(
            ConsentStatus.banner(
                capture: .screen, targetApp: nil, recipients: ["OpenAI"], active: false,
                voiceLocal: true),
            "Shared with OpenAI when you ask: your screen and app text; your voice stays on this Mac")
    }

    func testTargetAppResolvesOnlyWhileRunning() {
        XCTAssertNil(ConsentStatus.targetAppName(bundleID: "", running: ["com.x": "Xcode"]))
        XCTAssertNil(
            ConsentStatus.targetAppName(bundleID: "com.x", running: [:]),
            "a quit private app falls back to 'Private mode: pick an app'")
        XCTAssertEqual(
            ConsentStatus.targetAppName(bundleID: " com.x ", running: ["com.x": "Xcode"]), "Xcode")
    }

    // MARK: - CON-3: Settings disclosure lines

    func testSettingsSendingAndCaptureLines() {
        let recipients = Disclosure.recipients(
            provider: "openai:gpt-6-luna", liveProvider: "gemini-live:gemini-4-live", liveOn: false)
        XCTAssertEqual(
            SettingsDisclosure.sendingText(
                capture: .screen, targetApp: nil, recipients: recipients),
            "Shared with OpenAI when you ask: your screen, voice and app text")
        XCTAssertEqual(
            SettingsDisclosure.sendingText(
                capture: .app, targetApp: "Safari", recipients: recipients),
            "Private: Safari only, shared with OpenAI when you ask")
        XCTAssertEqual(
            SettingsDisclosure.captureDescription(capture: .screen),
            "Every window on the display you are using streams to the model while OpenDive runs, "
                + "plus your voice and the text of the app you are using.")
        XCTAssertEqual(
            SettingsDisclosure.captureDescription(capture: .app),
            "Only that app's windows are sent; everything else is blacked out, and OpenDive reads "
                + "and acts in that app only. The target app must be open with a window on screen.")
    }

    func testSettingsMemoryAndNotesLines() {
        XCTAssertEqual(SettingsDisclosure.memorySentence(local: false), Disclosure.memorySent)
        XCTAssertEqual(SettingsDisclosure.memorySentence(local: true), Disclosure.memoryLocal)
        XCTAssertTrue(SettingsDisclosure.memoryIsLocal(provider: "ollama:qwen3-vl:4b-instruct"))
        XCTAssertTrue(SettingsDisclosure.memoryIsLocal(provider: "fake:script"))
        XCTAssertFalse(SettingsDisclosure.memoryIsLocal(provider: "openai:gpt-6-luna"))
        XCTAssertEqual(
            SettingsDisclosure.appNotesLine(provider: "openai:gpt-6-luna"),
            "Notes for one app go to OpenAI with requests while that app is the one OpenDive "
                + "works in or the one in front.")
        XCTAssertEqual(
            SettingsDisclosure.appNotesLine(provider: "ollama:qwen3-vl:4b-instruct"),
            "Notes for one app stay on this Mac: the model you picked runs here.")
    }

    func testSettingsDisclosureLinesBundle() {
        let remote = SettingsDisclosureLines(
            provider: "openai:gpt-6-luna", captureMode: .screen, memoryOn: true)
        XCTAssertEqual(
            remote.sending,
            "Shared with OpenAI when you ask: your screen, voice and app text")
        XCTAssertEqual(remote.capture, SettingsDisclosure.wholeScreenCapture)
        XCTAssertEqual(remote.memory, Disclosure.memorySent)
        XCTAssertEqual(
            remote.appNotes,
            "Notes for one app go to OpenAI with requests while that app is the one OpenDive "
                + "works in or the one in front.")

        let privateLocal = SettingsDisclosureLines(
            provider: "ollama:qwen3-vl:4b-instruct", liveProvider: "gemini-live:gemini-4-live",
            liveOn: false, captureMode: .app, targetApp: "Notes", memoryOn: false)
        XCTAssertEqual(privateLocal.sending, "Private: only Notes, and it stays on this Mac")
        XCTAssertEqual(privateLocal.capture, SettingsDisclosure.privateCapture)
        XCTAssertNil(privateLocal.memory)
        XCTAssertEqual(
            privateLocal.appNotes, "Notes for one app stay on this Mac: the model you picked runs here.")
    }
}

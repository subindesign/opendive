import DisclosureCore
import XCTest

@testable import OpenDive

/// Offline tests for the PRIV-1 / POP-3 / CON-3 wiring: the popover banner
/// inputs (private mode, active runs, Live on), the Settings > Privacy
/// private-mode status and the menu-bar title/tooltip pair. No window,
/// process, network or UI is run.
final class ConsentWiringTests: XCTestCase {
    // MARK: - POP-3: popover sending banner

    func testPopoverBannerFollowsProviderLiveAndActiveRun() {
        // Whole screen, idle: shared only when you ask.
        XCTAssertEqual(
            PopoverView.sendingBannerText(
                provider: "openai:gpt-6-luna", liveProvider: "gemini-live:gemini-4-live",
                liveOn: false, active: false, privateBundle: "", running: [:], sttURL: nil,
                voiceLocal: false),
            "Shared with OpenAI when you ask: your screen, voice and app text")
        // Acting: "Sending … to X".
        XCTAssertEqual(
            PopoverView.sendingBannerText(
                provider: "openai:gpt-6-luna", liveProvider: "gemini-live:gemini-4-live",
                liveOn: false, active: true, privateBundle: "", running: [:], sttURL: nil,
                voiceLocal: false),
            "Sending your screen, voice and app text to OpenAI")
        // Live on adds the Live model's company.
        XCTAssertEqual(
            PopoverView.sendingBannerText(
                provider: "openai:gpt-6-luna", liveProvider: "gemini-live:gemini-4-live",
                liveOn: true, active: true, privateBundle: "", running: [:], sttURL: nil,
                voiceLocal: false),
            "Sending your screen, voice and app text to OpenAI and Google")
        // Local model only: stays on this Mac.
        XCTAssertEqual(
            PopoverView.sendingBannerText(
                provider: "ollama:qwen3-vl:4b-instruct", liveProvider: "gemini-live:gemini-4-live",
                liveOn: false, active: true, privateBundle: "", running: [:], sttURL: nil,
                voiceLocal: true),
            "Your screen, voice and app text stay on this Mac")
    }

    func testPopoverBannerPrivateModeNamesRunningAppAndFallsBackWhenItQuit() {
        let safari = ["com.apple.Safari": "Safari"]
        XCTAssertEqual(
            PopoverView.sendingBannerText(
                provider: "openai:gpt-6-luna", liveProvider: "gemini-live:gemini-4-live",
                liveOn: false, active: false, privateBundle: "com.apple.Safari",
                running: safari, sttURL: nil, voiceLocal: true),
            "Private: Safari only, shared with OpenAI when you ask; your voice stays on this Mac")
        XCTAssertEqual(
            PopoverView.sendingBannerText(
                provider: "openai:gpt-6-luna", liveProvider: "gemini-live:gemini-4-live",
                liveOn: false, active: true, privateBundle: "com.apple.Safari",
                running: safari, sttURL: nil, voiceLocal: true),
            "Private: sending only Safari to OpenAI; your voice stays on this Mac")
        // The target app quit: "pick an app" instead of naming a dead app.
        XCTAssertEqual(
            PopoverView.sendingBannerText(
                provider: "openai:gpt-6-luna", liveProvider: "gemini-live:gemini-4-live",
                liveOn: false, active: false, privateBundle: "com.apple.Safari",
                running: [:], sttURL: nil, voiceLocal: true),
            "Private mode: pick an app to share in Settings")
    }

    // MARK: - CON-3 / PRIV-1: Settings > Privacy status

    func testSettingsDisclosureTargetAndPrivateStatusLine() {
        let safari = SettingsPrivacyTab.disclosureTarget(
            privateApp: "com.apple.Safari", running: ["com.apple.Safari": "Safari"])
        XCTAssertEqual(safari.capture, .app)
        XCTAssertEqual(safari.targetApp, "Safari")
        XCTAssertEqual(
            ConsentStatus.settingsLine(
                capture: safari.capture, targetApp: safari.targetApp, recipients: ["OpenAI"],
                voiceLocal: true),
            "Private: Safari only, shared with OpenAI when you ask; your voice stays on this Mac")

        let whole = SettingsPrivacyTab.disclosureTarget(
            privateApp: "  ", running: ["com.apple.Safari": "Safari"])
        XCTAssertEqual(whole.capture, .screen)
        XCTAssertNil(whole.targetApp)

        let quit = SettingsPrivacyTab.disclosureTarget(privateApp: "com.apple.Safari", running: [:])
        XCTAssertEqual(quit.capture, .app)
        XCTAssertNil(quit.targetApp)
        XCTAssertEqual(
            ConsentStatus.settingsLine(
                capture: quit.capture, targetApp: quit.targetApp, recipients: ["OpenAI"]),
            "Private mode: pick an app to share in Settings")
    }

    // MARK: - PRIV-1: menu-bar title and tooltip

    func testMenuBarIndicatorUsesConsentStatusTitleAndBannerTooltip() {
        let idle = AppDelegate.indicatorText(
            capture: .app, targetApp: "Safari", recipients: ["OpenAI"], active: false,
            voiceLocal: true, talk: "⌥Space")
        XCTAssertEqual(idle.title, " Private: Safari only, shared with OpenAI when you ask")
        XCTAssertEqual(
            idle.sentence,
            "Private: Safari only, shared with OpenAI when you ask; your voice stays on this Mac")
        XCTAssertEqual(idle.tooltip, "\(idle.sentence). Hold ⌥Space to talk.")

        let acting = AppDelegate.indicatorText(
            capture: .app, targetApp: "Safari", recipients: ["OpenAI"], active: true,
            voiceLocal: false, talk: "⌥Space")
        XCTAssertEqual(acting.title, " Safari → OpenAI")
        XCTAssertEqual(acting.sentence, "Private: sending only Safari to OpenAI")

        let noApp = AppDelegate.indicatorText(
            capture: .app, targetApp: nil, recipients: ["OpenAI"], active: false,
            voiceLocal: false, talk: "⌥Space")
        XCTAssertEqual(noApp.title, " Private mode: pick an app")
        XCTAssertEqual(noApp.sentence, "Private mode: pick an app to share in Settings")

        let screen = AppDelegate.indicatorText(
            capture: .screen, targetApp: nil, recipients: ["OpenAI"], active: false,
            voiceLocal: true, talk: "⌥Space")
        XCTAssertEqual(screen.title, " Shared with OpenAI when you ask")
        XCTAssertEqual(
            screen.tooltip,
            "Shared with OpenAI when you ask: your screen and app text; your voice stays on this Mac. Hold ⌥Space to talk.")
    }
}

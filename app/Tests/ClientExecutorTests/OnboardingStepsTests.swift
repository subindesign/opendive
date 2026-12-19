import Foundation
import XCTest

@testable import OpenDive

/// Offline tests for the onboarding step logic: agent account parsing, key
/// check verdicts, benchmark picks note, speech-model installer state machine
/// and line parsing, permissions copy, practice copy and the speech fallback
/// chain. No process, network or UI is run.
final class OnboardingStepsTests: XCTestCase {
    // MARK: - Accounts

    func testAccountsParseAcceptsTheJsonObjectAndTheLastJsonLine() {
        let parsed = OnboardingAccounts.parse(#"{"codex":"signed-in","claude":"signed-out","antigravity":"missing"}"#)
        XCTAssertEqual(parsed?["codex"], "signed-in")
        XCTAssertEqual(parsed?["claude"], "signed-out")
        XCTAssertEqual(parsed?["antigravity"], "missing")
        let mixed = OnboardingAccounts.parse("warning: something\n{\"codex\":\"api-key-only\",\"claude\":\"weird\"}\n")
        XCTAssertEqual(mixed?["codex"], "api-key-only")
        XCTAssertEqual(mixed?["claude"], "unknown")
        XCTAssertNil(OnboardingAccounts.parse("not json"))
    }

    func testAccountsSignedInKeepsTheFixedOrderAndRoutes() {
        let found = ["codex": "signed-in", "claude": "signed-in", "antigravity": "api-key-only"]
        XCTAssertEqual(OnboardingAgentCLI.signedIn(found), [.codex, .claude])
        XCTAssertEqual(OnboardingAgentCLI.codex.route, .provider("chatgpt:"))
        XCTAssertEqual(OnboardingAgentCLI.claude.route, .manual("Anthropic"))
        XCTAssertEqual(OnboardingAgentCLI.antigravity.route, .manual("Gemini"))
        XCTAssertEqual(OnboardingAgentCLI.codex.buttonTitle, "Use ChatGPT")
        XCTAssertTrue(OnboardingAgentCLI.antigravity.cardLine.contains("Gemini API key"))
        XCTAssertFalse(OnboardingAccounts.codexNeedsSignIn(["codex": "signed-in"]))
        XCTAssertTrue(OnboardingAccounts.codexNeedsSignIn(["codex": "signed-out"]))
        XCTAssertTrue(OnboardingAccounts.codexNeedsSignIn(["codex": "api-key-only"]))
        XCTAssertFalse(OnboardingAccounts.codexNeedsSignIn(["codex": "missing"]))
        XCTAssertEqual(OnboardingAccounts.codexSignIn(["codex": "signed-in"]), .chatgpt)
        XCTAssertEqual(OnboardingAccounts.codexSignIn(["codex": "missing"]), .missing)
        XCTAssertEqual(OnboardingAccounts.codexSignIn(["codex": "timed-out"]), .unknown)
    }

    // MARK: - Benchmark picks note

    func testBenchPicksParseAndDescribeTheProvidersLines() {
        let json = """
        {"provider":"openai:gpt-6-luna","bench":{"models":[
          {"model":"openai:gpt-6-luna","vendor":"openai","score":0.87,"safety":true,"success_pct":87,"safety_pct":100,"median_task_ms":3800,"cost_usd_per_task":0.0012},
          {"model":"ollama:qwen3-vl:4b-instruct","vendor":"ollama","score":0.5,"safety":true},
          {"model":"openrouter:google/gemini-3.1-flash-lite","vendor":"openrouter","score":0.67,"safety":false,"safety_pct":67}
        ],"providers":{
          "openai":{"best_overall":"openai:gpt-6-luna","best_value":"openai:gpt-6-luna"},
          "ollama":{"best_local":"ollama:qwen3-vl:4b-instruct"},
          "anthropic":{}
        }}}
        """
        let picks = OnboardingBenchPicks.parse(Data(json.utf8))
        XCTAssertNotNil(picks)
        let openai = picks!.lines(vendor: "openai", name: "OpenAI")
        XCTAssertEqual(openai.count, 2)
        XCTAssertTrue(openai[0].hasPrefix("Best overall: openai:gpt-6-luna"))
        XCTAssertTrue(openai[0].contains("task 87%"))
        XCTAssertTrue(openai[0].contains("safety 100%"))
        XCTAssertTrue(openai[0].contains("3.8 s"))
        XCTAssertTrue(openai[0].contains("$0.0012/task"))
        XCTAssertTrue(openai[1].hasPrefix("Best value: openai:gpt-6-luna"))
        let ollama = picks!.lines(vendor: "ollama", name: "Ollama")
        XCTAssertEqual(ollama.count, 1)
        XCTAssertTrue(ollama[0].hasPrefix("Best local: ollama:qwen3-vl:4b-instruct"))
        XCTAssertEqual(
            picks!.lines(vendor: "anthropic", name: "Anthropic"),
            ["Anthropic: not measured yet in the planner benchmark, so its usual default is used."])
        XCTAssertEqual(OnboardingBenchPicks.vendor(of: "openrouter:some/model"), "openrouter")
        XCTAssertNil(OnboardingBenchPicks.vendor(of: "demo"))
        XCTAssertNil(OnboardingBenchPicks.vendor(of: "chatgpt:"))
    }

    // MARK: - Key check

    func testKeyCheckRequestsGoToEachCompanyWithTheRightHeader() {
        let openai = OnboardingKeyCheck.request(provider: "OpenAI", key: "sk-test")
        XCTAssertEqual(openai?.url?.absoluteString, "https://api.openai.com/v1/models")
        XCTAssertEqual(openai?.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
        let anthropic = OnboardingKeyCheck.request(provider: "Anthropic", key: "sk-ant")
        XCTAssertEqual(anthropic?.value(forHTTPHeaderField: "x-api-key"), "sk-ant")
        XCTAssertEqual(anthropic?.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        let gemini = OnboardingKeyCheck.request(provider: "Gemini", key: "AIza-test")
        XCTAssertEqual(gemini?.value(forHTTPHeaderField: "x-goog-api-key"), "AIza-test")
        XCTAssertEqual(
            OnboardingKeyCheck.request(provider: "OpenRouter", key: "or-test")?.url?.absoluteString,
            "https://openrouter.ai/api/v1/key")
        XCTAssertNil(OnboardingKeyCheck.request(provider: "OpenAI", key: "  "))
        XCTAssertNil(OnboardingKeyCheck.request(provider: "Ollama", key: "x"))
    }

    func testKeyCheckVerdictsNeverSaveARefusedKey() {
        XCTAssertEqual(OnboardingKeyCheck.verdict(status: 200), .valid)
        XCTAssertEqual(OnboardingKeyCheck.verdict(status: 401), .refused)
        XCTAssertEqual(OnboardingKeyCheck.verdict(status: 403), .refused)
        XCTAssertEqual(OnboardingKeyCheck.verdict(status: 400), .refused)
        XCTAssertEqual(OnboardingKeyCheck.verdict(status: 429), .limited)
        XCTAssertEqual(OnboardingKeyCheck.verdict(status: 500), .unreachable)
        XCTAssertEqual(OnboardingKeyCheck.verdict(status: nil), .unreachable)
        XCTAssertTrue(OnboardingKeyVerdict.valid.saves)
        XCTAssertTrue(OnboardingKeyVerdict.limited.saves)
        XCTAssertFalse(OnboardingKeyVerdict.refused.saves)
        XCTAssertFalse(OnboardingKeyVerdict.unreachable.saves)
        XCTAssertEqual(
            OnboardingKeyCheck.spec(for: "OpenAI"), "openai:gpt-6-luna")
        XCTAssertEqual(OnboardingKeyCheck.providerName(for: "gemini:gemini-2.5-flash"), "Gemini")
        XCTAssertNil(OnboardingKeyCheck.providerName(for: "demo"))
        for name in ["OpenAI", "Anthropic", "Gemini", "OpenRouter", "DeepSeek"] {
            XCTAssertNotNil(OnboardingKeyCheck.envNames[name], name)
            XCTAssertNotNil(OnboardingKeyCheck.keyHints[name], name)
            XCTAssertNotNil(OnboardingKeyCheck.route(for: name), name)
        }
    }

    // MARK: - Codex sign-in page link

    func testLoginOutputFindsTheFirstSignInLinkOnce() {
        let output = OnboardingLoginOutput()
        XCTAssertNil(output.add(Data("Starting sign-in...\n".utf8)))
        let chunk = Data("Open this URL: https://auth.openai.com/authorize?state=abc.\n".utf8)
        XCTAssertEqual(output.add(chunk)?.absoluteString, "https://auth.openai.com/authorize?state=abc")
        XCTAssertNil(output.add(Data("https://chatgpt.com/another\n".utf8)), "offered once")
        XCTAssertEqual(
            OnboardingLoginOutput.url(in: "Browse to http://localhost:1455/auth/callback) now")?.absoluteString,
            "http://localhost:1455/auth/callback")
        XCTAssertNil(OnboardingLoginOutput.url(in: "no link here"))
        XCTAssertEqual(
            OnboardingLoginOutput.url(in: "Open https://auth.openai.com/x")?.absoluteString,
            "https://auth.openai.com/x")
    }

    // MARK: - First look

    func testFirstLookReadsTheCommandAndEndLines() {
        let lines = [
            #"{"type":"start","task":"scroll down","provider":"fake:script","live":false}"#,
            #"{"type":"turn","turn":1}"#,
            #"{"type":"command","turn":1,"line":"scroll 0 0 0 9"}"#,
            #"{"type":"end","stop":"done","turns":1,"commands":1,"rejected":0}"#,
            "log: /tmp/run.jsonl",
        ]
        let result = OnboardingFirstLook.result(from: lines)
        XCTAssertEqual(result?.commands, 1)
        XCTAssertEqual(result?.stop, "done")
        XCTAssertNil(OnboardingFirstLook.result(from: ["nothing"]))
        let line = OnboardingFirstLook.line(commands: 1, stop: "done", milliseconds: 12)
        XCTAssertTrue(line.contains("Done in 12 ms"))
        XCTAssertTrue(line.contains("scroll down"))
        XCTAssertTrue(line.contains("no model"))
        XCTAssertTrue(OnboardingFirstLook.line(commands: 0, stop: "empty_reply", milliseconds: 3).contains("empty_reply"))
        XCTAssertEqual(OnboardingFirstLook.dryRunArguments.first, "run")
        XCTAssertTrue(OnboardingFirstLook.dryRunArguments.contains("--no-screen"))
        XCTAssertTrue(OnboardingFirstLook.dryRunArguments.contains("fake:script"))
    }

    // MARK: - Speech model installer

    func testSpeechLineParsingReadsTheMachineLines() {
        guard case .catalogue(let entry)? = OnboardingSpeechLineEvent.parse(
            #"catalogue {"spec":"parakeet:v3","name":"Parakeet v3","size":"670 MB","bytes":670480073,"recommended":true,"note":"Recommended."}"#)
        else { return XCTFail("catalogue line did not parse") }
        XCTAssertEqual(entry.spec, "parakeet:v3")
        XCTAssertEqual(entry.name, "Parakeet v3")
        XCTAssertEqual(entry.size, "670 MB")
        XCTAssertTrue(entry.recommended)
        XCTAssertEqual(OnboardingSpeechLineEvent.parse("unavailable"), .unavailable)
        XCTAssertEqual(OnboardingSpeechLineEvent.parse("needs-runtime"), .needsRuntime)
        XCTAssertEqual(OnboardingSpeechLineEvent.parse("parakeet:v3 ready"), .state(spec: "parakeet:v3", state: .ready))
        XCTAssertEqual(OnboardingSpeechLineEvent.parse("whisper:small missing"), .state(spec: "whisper:small", state: .missing))
        XCTAssertEqual(OnboardingSpeechLineEvent.parse("progress 0.42"), .progress(0.42))
        XCTAssertEqual(OnboardingSpeechLineEvent.parse("error Download failed"), .error("Download failed"))
        XCTAssertNil(OnboardingSpeechLineEvent.parse("Looking for models"))
    }

    func testSpeechInstallFlowDownloadsOneModelAndReturnsItWhenReady() {
        var flow = OnboardingSpeechInstallFlow()
        flow.apply(.catalogue(
            OnboardingSpeechCatalogueEntry(json: #"{"spec":"parakeet:v3","name":"Parakeet v3","size":"670 MB","bytes":1,"recommended":true,"note":""}"#)!))
        flow.apply(.catalogue(
            OnboardingSpeechCatalogueEntry(json: #"{"spec":"whisper:small","name":"Whisper Small","size":"250 MB","bytes":1,"recommended":false,"note":""}"#)!))
        flow.apply(.state(spec: "parakeet:v3", state: .missing))
        flow.apply(.state(spec: "whisper:small", state: .ready))
        XCTAssertEqual(flow.state("parakeet:v3"), .missing)
        XCTAssertEqual(flow.installed, ["whisper:small"])

        XCTAssertFalse(flow.begin("nope:v1"), "unknown model is refused")
        XCTAssertFalse(flow.begin("whisper:small"), "a ready model is refused")
        XCTAssertTrue(flow.begin("parakeet:v3"))
        XCTAssertFalse(flow.begin("whisper:small"), "one download at a time")
        XCTAssertEqual(flow.state("parakeet:v3"), .downloading(0))
        flow.apply(.progress(0.4))
        flow.apply(.progress(0.2))
        XCTAssertEqual(flow.progress("parakeet:v3"), 0.4, "progress never goes backwards")
        flow.apply(.state(spec: "parakeet:v3", state: .missing))
        XCTAssertEqual(flow.progress("parakeet:v3"), 0.4, "status lines do not wipe progress")
        flow.apply(.progress(1.0))
        flow.apply(.state(spec: "parakeet:v3", state: .ready))
        XCTAssertEqual(flow.state("parakeet:v3"), .ready)
        XCTAssertEqual(flow.ended(), "parakeet:v3")
        XCTAssertNil(flow.working)

        // A download that stops before ready is a failure; the user can retry.
        XCTAssertTrue(flow.begin("parakeet:v3") == false, "ready model cannot start again")
        flow.removed("parakeet:v3")
        XCTAssertEqual(flow.state("parakeet:v3"), .missing)
        XCTAssertTrue(flow.begin("parakeet:v3"))
        flow.apply(.progress(0.1))
        XCTAssertEqual(flow.ended(), nil)
        XCTAssertEqual(flow.state("parakeet:v3"), .failed("The download stopped. Try again."))
    }

    func testSpeechInstallCancelAndErrorLandOnTheRow() {
        var flow = OnboardingSpeechInstallFlow()
        flow.apply(.catalogue(
            OnboardingSpeechCatalogueEntry(json: #"{"spec":"whisper:turbo","name":"Whisper Turbo","size":"1.1 GB","bytes":1,"recommended":false,"note":""}"#)!))
        flow.apply(.state(spec: "whisper:turbo", state: .missing))
        XCTAssertTrue(flow.begin("whisper:turbo"))
        flow.apply(.progress(0.3))
        flow.cancel()
        XCTAssertNil(flow.working)
        XCTAssertEqual(flow.state("whisper:turbo"), .missing, "a cancelled download is missing again")

        XCTAssertTrue(flow.begin("whisper:turbo"))
        flow.apply(.error("Download failed (ConnectError). Check your connection and try again."))
        XCTAssertEqual(
            flow.state("whisper:turbo"),
            .failed("Download failed (ConnectError). Check your connection and try again."))
        XCTAssertNil(flow.ended(), "a failed install is not the model to use")
    }

    func testSpeechRemovalErrorReadsTheLastErrorLine() {
        XCTAssertNil(OnboardingSpeechRemoval.error(succeeded: true, output: ["error ignored"]))
        XCTAssertEqual(
            OnboardingSpeechRemoval.error(succeeded: false, output: ["whisper:small missing", "error Cannot remove the speech model: Permission denied"]),
            "Cannot remove the speech model: Permission denied")
        XCTAssertEqual(
            OnboardingSpeechRemoval.error(succeeded: false, output: ["something else"]),
            "The speech model could not be removed.")
    }

    // MARK: - Voice copy

    func testVoiceCopyNotesAndKeycaps() {
        XCTAssertEqual(
            OnboardingVoiceCopy.speechNote(selectedModel: ""),
            "Nothing downloads until you pick a model. You can continue without one and pick it later in Settings > Voice.")
        XCTAssertEqual(
            OnboardingVoiceCopy.speechNote(selectedModel: "parakeet:v3"),
            "Your voice stays on this Mac, so Live mode stays off. The text of what you say still goes to your model.")
        XCTAssertEqual(
            OnboardingVoiceCopy.voiceNote(engine: "system", openAIKeySaved: false),
            "Spoken on this Mac. Nothing leaves it.")
        XCTAssertEqual(
            OnboardingVoiceCopy.voiceNote(engine: "openai", openAIKeySaved: false),
            "Needs an OpenAI key. Until then it speaks on this Mac.")
        XCTAssertEqual(
            OnboardingVoiceCopy.voiceNote(engine: "openai", openAIKeySaved: true),
            "Each reply's text goes to OpenAI.")
        XCTAssertEqual(OnboardingVoiceCopy.talkKeycaps(.optionSpace), ["⌥ option", "space"])
        XCTAssertEqual(OnboardingVoiceCopy.talkKeycaps(.controlShiftSpace), ["⌃ control", "⇧ shift", "space"])
        XCTAssertEqual(OnboardingVoiceCopy.title, "Talk to it")
    }

    // MARK: - Permissions

    func testPermissionCopyTitlesAndActions() {
        XCTAssertEqual(OnboardingPermissionsCopy.title(grantedCount: 0), "Let OpenDive see, hear and act")
        XCTAssertEqual(OnboardingPermissionsCopy.title(grantedCount: 3), "All allowed")
        XCTAssertTrue(OnboardingPermissionsCopy.subtitle(grantedCount: 3).contains("Nothing more to do here"))
        XCTAssertEqual(OnboardingPermissionsCopy.footerNote(grantedCount: 2), "2 of 3 allowed")
        XCTAssertEqual(
            OnboardingPermissionsCopy.action(granted: false, isMicrophone: true, mic: .notDetermined), .allow)
        XCTAssertEqual(
            OnboardingPermissionsCopy.action(granted: false, isMicrophone: true, mic: .denied), .openSettings)
        XCTAssertEqual(
            OnboardingPermissionsCopy.action(granted: false, isMicrophone: false, mic: .notDetermined), .openSettings)
        XCTAssertEqual(
            OnboardingPermissionsCopy.action(granted: true, isMicrophone: true, mic: .authorized), .none)
        XCTAssertEqual(OnboardingPermissionsCopy.buttonTitle(.allow), "Allow")
        XCTAssertEqual(OnboardingPermissionsCopy.buttonTitle(.openSettings), "Open Settings")
        XCTAssertNil(OnboardingPermissionsCopy.buttonTitle(.none))
        XCTAssertNil(OnboardingPermissionsCopy.micNote(.authorized))
        XCTAssertNotNil(OnboardingPermissionsCopy.micNote(.denied))
    }

    func testControlPermissionNamesTheOverrideFromMacOS27_3() {
        XCTAssertEqual(OnboardingControlPermission.name(OperatingSystemVersion(majorVersion: 26, minorVersion: 5, patchVersion: 0)), "Accessibility")
        XCTAssertNil(OnboardingControlPermission.note(OperatingSystemVersion(majorVersion: 26, minorVersion: 5, patchVersion: 0)))
        let moved = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        XCTAssertEqual(OnboardingControlPermission.name(moved), "System & App Protection Override")
        XCTAssertTrue(OnboardingControlPermission.note(moved)?.contains("System & App Protection Override") ?? false)
        XCTAssertEqual(OnboardingControlPermission.name(OperatingSystemVersion(majorVersion: 28, minorVersion: 0, patchVersion: 0)), "System & App Protection Override")
    }

    // MARK: - Practice

    func testPracticePhasesAndLayout() {
        XCTAssertEqual(OnboardingPracticePhase.script, [.asked, .clickField, .typing, .pressSearch, .done])
        XCTAssertFalse(OnboardingPracticePhase.idle.running)
        XCTAssertFalse(OnboardingPracticePhase.done.running)
        XCTAssertTrue(OnboardingPracticePhase.clickField.running)
        XCTAssertEqual(OnboardingPracticePhase.idle.caption, "Watch it search a practice app.")
        XCTAssertTrue(OnboardingPracticePhase.done.caption.contains("pointer never moved"))
        XCTAssertEqual(OnboardingPracticeLayout.query(.asked), "")
        XCTAssertEqual(OnboardingPracticeLayout.query(.typing), "Jev")
        XCTAssertEqual(OnboardingPracticeLayout.result(.typing), "No search yet")
        XCTAssertEqual(OnboardingPracticeLayout.result(.done), "Found one result: Jev Lindqvist")
        XCTAssertEqual(OnboardingPracticeLayout.target(.asked), OnboardingPracticeLayout.rest)
        XCTAssertEqual(OnboardingPracticeLayout.target(.clickField), OnboardingPracticeLayout.field)
        XCTAssertEqual(OnboardingPracticeLayout.target(.pressSearch), OnboardingPracticeLayout.search)
    }

    func testPracticeDryRunCopyAndArguments() {
        XCTAssertEqual(
            OnboardingPracticeCopy.dryRunTitle(hasKey: true), "Or try a dry run on your own screen")
        XCTAssertEqual(
            OnboardingPracticeCopy.dryRunTitle(hasKey: false), "Or try \u{201C}scroll down\u{201D} on your screen")
        let keyed = OnboardingPracticeCopy.dryRunRequest(provider: "openai:gpt-6-luna", hasKey: true)
        XCTAssertEqual(keyed.task, OnboardingPracticeCopy.keyedTask)
        XCTAssertEqual(keyed.provider, "openai:gpt-6-luna")
        XCTAssertFalse(keyed.instant)
        let instant = OnboardingPracticeCopy.dryRunRequest(provider: "demo", hasKey: false)
        XCTAssertEqual(instant.task, "scroll down")
        XCTAssertEqual(instant.provider, "fake:script")
        XCTAssertTrue(instant.instant)
        XCTAssertEqual(OnboardingPracticeCopy.dryRunLine(.idle), nil)
        XCTAssertEqual(OnboardingPracticeCopy.dryRunLine(.done(planned: 2, instant: false)), "Planned 2 steps. Nothing was clicked.")
        XCTAssertEqual(OnboardingPracticeCopy.dryRunLine(.done(planned: 1, instant: false)), "Planned 1 step. Nothing was clicked.")
        XCTAssertEqual(OnboardingPracticeCopy.dryRunLine(.done(planned: 1, instant: true)), "Ran instantly. Dry run, nothing moved.")
        XCTAssertEqual(OnboardingPracticeCopy.dryRunLine(.failed("No answer")), "No answer")
        let keyedArgs = OnboardingPracticeCopy.dryRunArguments(task: "t", provider: "p", instant: false, runsDir: "/tmp/r")
        XCTAssertFalse(keyedArgs.contains("--no-screen"))
        let instantArgs = OnboardingPracticeCopy.dryRunArguments(task: "t", provider: "fake:script", instant: true, runsDir: "/tmp/r")
        XCTAssertTrue(instantArgs.contains("--no-screen"))
        XCTAssertTrue(instantArgs.contains("--json"))
        XCTAssertEqual(OnboardingPracticeCopy.askFirstText(true), OnboardingPracticeCopy.askFirstOn)
        XCTAssertEqual(OnboardingPracticeCopy.askFirstText(false), OnboardingPracticeCopy.askFirstOff)
        XCTAssertEqual(
            OnboardingPracticeCopy.loginDetail(bundled: false),
            "Available once OpenDive runs as an app from its bundle.")
    }

    func testPracticeDryRunParserCountsCommandsAndReadsTheStop() {
        let lines = [
            #"{"type":"start","task":"summary","provider":"fake:script","live":false}"#,
            #"{"type":"command","turn":1,"line":"click 40 60"}"#,
            #"{"type":"command","turn":1,"line":"type \"hello\""}"#,
            #"{"type":"end","stop":"done","turns":1,"commands":2,"rejected":0}"#,
        ]
        let result = OnboardingDryRunParser.result(from: lines)
        XCTAssertEqual(result?.planned, 2)
        XCTAssertEqual(result?.stop, "done")
        XCTAssertNil(OnboardingDryRunParser.result(from: []))
    }

    // MARK: - Speech fallback chain

    func testSpeechFallbackChainFollowsConfiguredLocalAppleSetup() {
        XCTAssertEqual(
            SpeechFallback.availablePaths(
                configuredReady: true, localReady: true, onDeviceSupported: true, authorized: true),
            [.configured, .downloadedLocal, .appleOnDevice, .setUp])
        XCTAssertEqual(
            SpeechFallback.availablePaths(
                configuredReady: false, localReady: false, onDeviceSupported: false, authorized: false),
            [.setUp])
        XCTAssertEqual(
            SpeechFallback.availablePaths(
                configuredReady: false, localReady: true, onDeviceSupported: true, authorized: false),
            [.downloadedLocal, .setUp])
        XCTAssertEqual(
            SpeechFallback.next(
                after: [], configuredReady: true, localReady: true, onDeviceSupported: true, authorized: true),
            .configured)
        XCTAssertEqual(
            SpeechFallback.next(
                after: [.configured], configuredReady: true, localReady: true, onDeviceSupported: true, authorized: true),
            .downloadedLocal)
        XCTAssertEqual(
            SpeechFallback.next(
                after: [.configured, .downloadedLocal], configuredReady: true, localReady: true,
                onDeviceSupported: true, authorized: false),
            .setUp, "no Apple fallback without permission or support")
        XCTAssertEqual(
            SpeechFallback.next(
                after: [.configured, .downloadedLocal], configuredReady: true, localReady: true,
                onDeviceSupported: true, authorized: true),
            .appleOnDevice)
        XCTAssertTrue(
            SpeechFallback.needsSetup(
                after: [.configured, .downloadedLocal], configuredReady: true, localReady: true,
                onDeviceSupported: true, authorized: false))
        XCTAssertFalse(
            SpeechFallback.needsSetup(
                after: [], configuredReady: true, localReady: false, onDeviceSupported: false, authorized: false))
    }
}

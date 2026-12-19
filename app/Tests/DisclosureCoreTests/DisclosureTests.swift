import XCTest
@testable import DisclosureCore

final class DisclosureTests: XCTestCase {
    // MARK: firstRun sentence

    func testFirstRunTextNamesTheProvider() {
        XCTAssertEqual(
            Disclosure.firstRun(recipients: ["OpenAI"]),
            "OpenDive sends your screen, your voice and the text of the app you are using to OpenAI, while it is running.")
        XCTAssertEqual(
            Disclosure.firstRun(recipients: ["OpenRouter", "Google", "OpenAI"]),
            "OpenDive sends your screen, your voice and the text of the app you are using to OpenRouter, Google and OpenAI, while it is running.")
        XCTAssertEqual(
            Disclosure.firstRun(recipients: []),
            "OpenDive reads your screen, your voice and the text of the app you are using on this Mac only, while it is running.")
        XCTAssertTrue(Disclosure.firstRun(recipients: []).contains("on this Mac only"))
    }

    func testVoiceThatStaysOnTheMacIsNotListedAsSent() {
        XCTAssertEqual(
            Disclosure.firstRun(recipients: ["OpenAI"], voiceLocal: true),
            "OpenDive sends your screen and the text of the app you are using to OpenAI, while it is running. Your voice stays on this Mac.")
        // Default STT is the local server at 127.0.0.1: the voice stays on the Mac.
        let local = Disclosure.recipients(
            provider: "anthropic:claude-sonnet-5", liveProvider: "gemini-live:gemini-4-live",
            liveOn: true, sttURL: "http://127.0.0.1:8001/v1/audio/transcriptions")
        XCTAssertEqual(local, ["Anthropic", "Google"])
        XCTAssertEqual(
            Disclosure.firstRun(
                provider: "anthropic:claude-sonnet-5", liveProvider: "gemini-live:gemini-4-live",
                liveOn: false, sttURL: "http://localhost:8001/v1/audio/transcriptions"),
            "OpenDive sends your screen and the text of the app you are using to Anthropic, while it is running. Your voice stays on this Mac.")
        // Live on sends voice to the Live model, so the voice sentence is gone.
        let live = Disclosure.firstRun(
            provider: "anthropic:claude-sonnet-5", liveProvider: "gemini-live:gemini-4-live", liveOn: true)
        XCTAssertTrue(live.contains("your screen, your voice and the text"))
        XCTAssertTrue(live.contains("to Anthropic and Google,"))
        XCTAssertFalse(live.contains("voice stays on this Mac"))
    }

    func testFirstRunMentionsMemoryOnlyWhenOn() {
        let off = Disclosure.firstRun(recipients: ["OpenAI"], memoryOn: false)
        let on = Disclosure.firstRun(recipients: ["OpenAI"], memoryOn: true)
        XCTAssertEqual(off, Disclosure.firstRun(recipients: ["OpenAI"]))
        XCTAssertFalse(off.contains("Memory"))
        XCTAssertEqual(on, off + " " + Disclosure.memorySent)
        XCTAssertTrue(on.contains("recent tasks and stated preferences"))
        XCTAssertTrue(on.contains("~/.opendive"))
        let local = Disclosure.firstRun(recipients: [], memoryOn: true)
        XCTAssertTrue(local.hasSuffix(Disclosure.memoryLocal))
        XCTAssertTrue(local.contains("stay on this Mac"))
    }

    func testFirstRunNamesTheLiveModelOnlyWhileLiveIsOn() {
        let liveOff = Disclosure.firstRun(
            provider: "ollama-cloud:deepseek-v4.1-flash:1214",
            liveProvider: "gemini-live:gemini-4-live", liveOn: false)
        XCTAssertFalse(liveOff.contains("Google"))
        XCTAssertTrue(liveOff.contains("to Ollama,"))
        let liveOn = Disclosure.firstRun(
            provider: "ollama-cloud:deepseek-v4.1-flash:1214",
            liveProvider: "gemini-live:gemini-4-live", liveOn: true)
        XCTAssertTrue(liveOn.contains("to Ollama and Google,"))
        // The scripted fake with Live off sends nothing anywhere.
        let fake = Disclosure.firstRun(
            provider: "fake:script", liveProvider: "gemini-live:gemini-4-live", liveOn: false)
        XCTAssertTrue(fake.contains("on this Mac only"))
        XCTAssertFalse(fake.contains("Google"))
        // The fake with Live on names the Live model's company.
        XCTAssertTrue(
            Disclosure.firstRun(
                provider: "fake:script", liveProvider: "gemini-live:gemini-4-live", liveOn: true
            ).contains("to Google,"))
    }

    // MARK: recipients

    func testRecipientsAreEveryCompanyThatGetsData() {
        // Planner only.
        XCTAssertEqual(Disclosure.recipients(provider: "openai:gpt-6-luna"), ["OpenAI"])
        XCTAssertEqual(Disclosure.recipients(provider: "anthropic:claude-sonnet-5"), ["Anthropic"])
        XCTAssertEqual(Disclosure.recipients(provider: "gemini:gemini-2.5-flash"), ["Google"])
        XCTAssertEqual(Disclosure.recipients(provider: "deepseek:deepseek-chat"), ["DeepSeek"])
        XCTAssertEqual(Disclosure.recipients(provider: "openrouter:meta-llama/llama-4"), ["OpenRouter (Meta model)"])
        XCTAssertEqual(Disclosure.recipients(provider: "vercel:openai/gpt-6"), ["Vercel (OpenAI model)"])
        XCTAssertEqual(Disclosure.recipients(provider: "qwen:qwen-omni-turbo"), ["Alibaba Cloud"])
        XCTAssertEqual(Disclosure.recipients(provider: "ollama-cloud:deepseek-v4.1-flash:1214"), ["Ollama"])
        // ChatGPT plan: screenshots go to OpenAI through the Codex CLI, no key needed.
        XCTAssertEqual(Disclosure.recipients(provider: "chatgpt:gpt-5"), ["OpenAI"])
        XCTAssertEqual(Disclosure.recipients(provider: "gemini-computer-use:gemini-2.5-computer-use"), ["Google"])
        // Local model on its default loopback address and the scripted fake: nothing leaves.
        XCTAssertEqual(Disclosure.recipients(provider: "ollama:qwen3-vl:4b-instruct"), [])
        XCTAssertEqual(Disclosure.recipients(provider: "fake:script"), [])
        // Planner, Live model and OpenAI (voice/safety) once each, in order.
        XCTAssertEqual(
            Disclosure.recipients(
                provider: "openrouter:google/gemini-2.5-flash",
                liveProvider: "gemini-live:gemini-4-live", liveOn: true, openAIKey: true),
            ["OpenRouter (Google model)", "Google", "OpenAI"])
        XCTAssertEqual(
            Disclosure.recipients(
                provider: "openai:gpt-6-luna", liveProvider: "openai-realtime:gpt-realtime",
                liveOn: true, openAIKey: true),
            ["OpenAI"])
        // A vendor this list does not know is named by its id, never left out.
        XCTAssertEqual(Disclosure.recipients(provider: "someco:model"), ["someco"])
        XCTAssertEqual(Disclosure.list(["A", "B"]), "A and B")
        XCTAssertEqual(Disclosure.list(["A", "B", "C"]), "A, B and C")
        XCTAssertEqual(Disclosure.list([]), "")
    }

    func testRoutedModelsNameTheModelsCompany() {
        XCTAssertEqual(
            Disclosure.recipients(provider: "openrouter:google/gemini-2.5-flash"),
            ["OpenRouter (Google model)"])
        XCTAssertEqual(
            Disclosure.recipients(provider: "openrouter:anthropic/claude-haiku-5"),
            ["OpenRouter (Anthropic model)"])
        XCTAssertEqual(
            Disclosure.recipients(
                provider: "openrouter:anthropic/claude-haiku-5",
                liveProvider: "gemini-live:gemini-4-live", liveOn: true, openAIKey: true),
            ["OpenRouter (Anthropic model)", "Google", "OpenAI"])
        XCTAssertEqual(
            Disclosure.plannerName(provider: "openrouter:someone-new/model"), "OpenRouter")
        XCTAssertEqual(Disclosure.plannerName(provider: "openai:gpt-6-luna"), "OpenAI")
        XCTAssertNil(Disclosure.plannerName(provider: "ollama:qwen3-vl:4b-instruct"))
        XCTAssertEqual(
            Disclosure.firstRun(recipients: ["OpenRouter (Google model)", "OpenAI"]),
            "OpenDive sends your screen, your voice and the text of the app you are using to OpenRouter (Google model) and OpenAI, while it is running.")
    }

    func testNonLoopbackLocalServersAreNamed() {
        XCTAssertEqual(Disclosure.recipients(provider: "ollama:qwen3-vl:4b-instruct"), [])
        for url in ["http://localhost:11434/v1", "http://127.0.0.1:11434/v1", "http://[::1]:11434/v1"] {
            XCTAssertEqual(
                Disclosure.recipients(provider: "ollama:qwen3-vl:4b-instruct", baseURL: { _ in url }), [],
                url)
        }
        let remote = ["the Ollama server at gpu-box.example.net"]
        XCTAssertEqual(
            Disclosure.recipients(
                provider: "ollama:qwen3-vl:4b-instruct", baseURL: { _ in "https://gpu-box.example.net/v1" }),
            remote)
        XCTAssertTrue(Disclosure.firstRun(recipients: remote).contains("to the Ollama server at gpu-box.example.net,"))
        XCTAssertFalse(Disclosure.firstRun(recipients: remote).contains("this Mac"))
        XCTAssertEqual(
            Disclosure.recipients(provider: "lmstudio:local-model", baseURL: { _ in "http://192.168.1.20:1234/v1" }),
            ["the LM Studio server at 192.168.1.20"])
        XCTAssertEqual(
            Disclosure.recipients(provider: "vllm:llama", baseURL: { _ in "http://gpu-box.lan:8000/v1" }),
            ["the vLLM server at gpu-box.lan"])
        XCTAssertTrue(Disclosure.isLoopback(host: "127.0.0.2"))
        XCTAssertTrue(Disclosure.isLoopback(host: "localhost"))
        XCTAssertTrue(Disclosure.isLoopback(host: "::1"))
        XCTAssertFalse(Disclosure.isLoopback(host: "127.example.com"))
        XCTAssertFalse(Disclosure.isLoopback(host: "192.168.1.20"))
        // A remote Ollama is a new recipient: accepting "this Mac" does not cover it.
        var consent = Disclosure.Consent()
        consent.accept([])
        XCTAssertFalse(consent.covers(remote))
        // A remote Ollama is not named as on this Mac for per-app notes either.
        XCTAssertEqual(
            Disclosure.notesRecipient(provider: "ollama:qwen3-vl", baseURL: { _ in "http://gpu-box.lan:11434/v1" }),
            "the Ollama server at gpu-box.lan")
        XCTAssertNil(Disclosure.notesRecipient(provider: "ollama:qwen3-vl"))
    }

    func testSpeechToTextRecipientAndOnDeviceNote() {
        XCTAssertNil(Disclosure.sttRecipient(spec: nil))
        XCTAssertNil(Disclosure.sttRecipient(spec: ""))
        XCTAssertNil(Disclosure.sttRecipient(spec: "http://127.0.0.1:8001/v1/audio/transcriptions"))
        XCTAssertNil(Disclosure.sttRecipient(spec: "http://localhost:8014/v1/audio/transcriptions"))
        XCTAssertNil(Disclosure.sttRecipient(spec: "whisper-local"))
        XCTAssertEqual(Disclosure.sttRecipient(spec: "openai-stt"), "OpenAI")
        XCTAssertEqual(Disclosure.sttRecipient(spec: "openai-stt:whisper-1"), "OpenAI")
        XCTAssertEqual(Disclosure.sttRecipient(spec: "gemini-stt"), "Google")
        XCTAssertEqual(Disclosure.sttRecipient(spec: "deepseek-stt"), "DeepSeek")
        XCTAssertEqual(
            Disclosure.sttRecipient(spec: "https://stt.example.com/v1/audio/transcriptions"),
            "the speech-to-text server at stt.example.com")
        XCTAssertEqual(
            Disclosure.recipients(provider: "anthropic:claude-sonnet-5", sttURL: "openai-stt"),
            ["Anthropic", "OpenAI"])
        XCTAssertTrue(Disclosure.voiceLeavesMac(liveProvider: nil, liveOn: false, sttURL: nil) == false)
        XCTAssertTrue(Disclosure.voiceLeavesMac(liveProvider: nil, liveOn: false, sttURL: "openai-stt"))
        XCTAssertTrue(Disclosure.voiceLeavesMac(liveProvider: "gemini-live:gemini-4-live", liveOn: true))
        XCTAssertEqual(
            Disclosure.onDeviceSpeech,
            "If your speech setting cannot turn a push to talk into text, Apple's speech recognition does it on this Mac. Nothing is sent for that.")
    }

    func testDeciderAndBrainSpecsAreNamed() {
        XCTAssertEqual(Disclosure.deciderCompany("gemini-decision:gemini-decision-2"), "Google")
        XCTAssertEqual(Disclosure.deciderCompany("structured:gemini:gemini-2.5-flash"), "Google")
        XCTAssertEqual(Disclosure.deciderCompany("jev"), "TypeSafe")
        XCTAssertEqual(Disclosure.deciderCompany("jev:openrouter:typesafe/jev-1.14"), "OpenRouter")
        for spec in ["openai:gpt-6-luna", "structured:openai:gpt-6-luna", "local", "fake", "", "  "] {
            XCTAssertNil(Disclosure.deciderCompany(spec), spec)
        }
        XCTAssertEqual(
            Disclosure.recipients(provider: "anthropic:claude-sonnet-5", decider: "gemini-decision"),
            ["Anthropic", "Google"])
        XCTAssertEqual(
            Disclosure.recipients(
                provider: "ollama:qwen3-vl", brainSpecs: ["openai:gpt-6-luna", "local", "off"]),
            ["OpenAI"])
        XCTAssertEqual(
            Disclosure.recipients(
                provider: "ollama:qwen3-vl",
                brainSpecs: ["structured:openrouter:google/gemini-2.5-flash"]),
            ["OpenRouter (Google model)"])
        XCTAssertEqual(Disclosure.recipients(provider: "ollama:qwen3-vl", brainSpecs: ["heuristic"]), [])
        XCTAssertEqual(Disclosure.recipients(provider: "ollama:qwen3-vl", brainSpecs: ["someco:model"]), ["someco"])
    }

    // MARK: consent set

    func testConsentGrowsAndCovers() {
        var consent = Disclosure.Consent()
        let openAI = ["OpenAI"]
        let liveOn = ["OpenAI", "Google"]
        XCTAssertFalse(consent.covers(openAI))  // first run always asks
        XCTAssertEqual(consent.unaccepted(openAI), ["OpenAI"])
        XCTAssertNil(consent.stored)
        consent.accept(openAI)
        XCTAssertTrue(consent.covers(openAI))
        XCTAssertFalse(consent.covers(liveOn))
        XCTAssertEqual(consent.unaccepted(liveOn), ["Google"])
        XCTAssertEqual(Disclosure.newRecipientsLine(consent.unaccepted(liveOn)), "New since you last agreed: Google.")
        consent.accept(liveOn)
        XCTAssertTrue(consent.covers(liveOn))
        XCTAssertTrue(consent.covers(openAI))  // accepted companies stay accepted
        XCTAssertEqual(consent.stored, ["Google", "OpenAI"])
        XCTAssertNil(Disclosure.newRecipientsLine([]))

        // The Demo/fake with Live off sends nothing, but the first run still asks once.
        var local = Disclosure.Consent()
        XCTAssertFalse(local.covers([]))
        local.accept([])
        XCTAssertTrue(local.covers([]))
        XCTAssertEqual(local.stored, [])
        XCTAssertFalse(local.covers(["OpenAI"]))
    }

    func testConsentLoadsTheSetOrMigratesTheOldFlag() {
        XCTAssertEqual(
            Disclosure.Consent.load(stored: ["OpenAI"], legacyAccepted: true, legacyRecipients: { ["X"] }).stored,
            ["OpenAI"])
        let migrated = Disclosure.Consent.load(stored: nil, legacyAccepted: true, legacyRecipients: { ["OpenAI"] })
        XCTAssertTrue(migrated.covers(["OpenAI"]))
        XCTAssertFalse(migrated.covers(["OpenAI", "Google"]))
        XCTAssertNil(Disclosure.Consent.load(stored: nil, legacyAccepted: false, legacyRecipients: { ["OpenAI"] }).accepted)
        XCTAssertTrue(Disclosure.Consent.load(stored: [], legacyAccepted: false, legacyRecipients: { [] }).covers([]))
    }

    func testSwitchingBackToAnAcceptedCompanyDoesNotAsk() {
        var consent = Disclosure.Consent()
        consent.accept(Disclosure.recipients(provider: "openai:gpt-6-luna"))
        let anthropic = Disclosure.recipients(provider: "anthropic:claude-sonnet-5")
        XCTAssertFalse(consent.covers(anthropic))
        XCTAssertEqual(consent.unaccepted(anthropic), ["Anthropic"])
        consent.accept(anthropic)
        XCTAssertTrue(consent.covers(Disclosure.recipients(provider: "openai:gpt-6-luna")))
        XCTAssertTrue(consent.covers(anthropic))
        XCTAssertEqual(consent.stored, ["Anthropic", "OpenAI"])
    }

    // MARK: SH-2 menu-bar sentence + indicator

    func testIdleIndicatorSaysSharedWhenYouAsk() {
        XCTAssertEqual(
            Disclosure.menuBarTitle(capture: .screen, targetApp: nil, recipients: ["OpenAI"], active: false),
            "Shared with OpenAI when you ask")
        XCTAssertEqual(
            Disclosure.menuBarTitle(capture: .app, targetApp: "Safari", recipients: ["OpenAI", "Google"], active: false),
            "Shared with OpenAI and Google when you ask")
        XCTAssertTrue(
            Disclosure.indicator(capture: .screen, targetApp: nil, recipients: ["OpenAI"], active: false)
                .hasPrefix("Shared with OpenAI when you ask"))
        XCTAssertFalse(
            Disclosure.indicator(capture: .screen, targetApp: nil, recipients: ["OpenAI"], active: false)
                .contains("Sending"))
        XCTAssertEqual(
            Disclosure.menuBarTitle(capture: .app, targetApp: nil, recipients: ["OpenAI"]),
            "Private: no app picked")
        XCTAssertEqual(
            Disclosure.menuBarTitle(capture: .screen, targetApp: nil, recipients: []),
            "Stays on this Mac")
    }

    func testIndicatorSaysWhatAndToWhom() {
        XCTAssertEqual(
            Disclosure.indicator(capture: .screen, targetApp: nil, recipients: ["OpenAI"]),
            "Sending your screen, voice and app text to OpenAI")
        XCTAssertEqual(
            Disclosure.indicator(capture: .app, targetApp: "Safari", recipients: ["OpenAI", "Google"]),
            "Private: sending only Safari to OpenAI and Google")
        XCTAssertTrue(
            Disclosure.indicator(capture: .app, targetApp: nil, recipients: ["OpenAI"]).contains("pick an app"))
        XCTAssertEqual(
            Disclosure.indicator(capture: .screen, targetApp: nil, recipients: []),
            "Your screen, voice and app text stay on this Mac")
        XCTAssertEqual(
            Disclosure.menuBarTitle(capture: .screen, targetApp: nil, recipients: ["OpenAI", "Google"]),
            "Screen → OpenAI, Google")
        XCTAssertEqual(
            Disclosure.menuBarTitle(capture: .app, targetApp: "Safari", recipients: ["OpenAI"]),
            "Safari → OpenAI")
        XCTAssertEqual(
            Disclosure.menuBarTitle(capture: .app, targetApp: "Safari", recipients: []),
            "Stays on this Mac")
        // Local voice: the indicator says so and never claims voice is sent.
        XCTAssertEqual(
            Disclosure.indicator(capture: .screen, targetApp: nil, recipients: ["OpenAI"], voiceLocal: true),
            "Sending your screen and app text to OpenAI; your voice stays on this Mac")
        XCTAssertEqual(
            Disclosure.indicator(
                capture: .app, targetApp: "Safari", recipients: ["OpenAI"], active: false, voiceLocal: true),
            "Private: Safari only, shared with OpenAI when you ask; your voice stays on this Mac")
        XCTAssertFalse(
            Disclosure.indicator(capture: .screen, targetApp: nil, recipients: ["OpenAI"], voiceLocal: true)
                .contains("voice and"))
        XCTAssertEqual(
            Disclosure.indicator(capture: .app, targetApp: "Safari", recipients: [], voiceLocal: true),
            "Private: only Safari, and it stays on this Mac")
    }

    func testDataLineNotesAndSummary() {
        XCTAssertEqual(Disclosure.dataLine(recipients: ["OpenAI"]), "Data goes to OpenAI")
        XCTAssertEqual(Disclosure.dataLine(recipients: ["OpenRouter (Google model)", "OpenAI"]),
                       "Data goes to OpenRouter (Google model) and OpenAI")
        XCTAssertEqual(Disclosure.dataLine(recipients: []), "Data stays on this Mac")
        XCTAssertEqual(Disclosure.sentSummary(recipients: []), "Nothing leaves this Mac")
        XCTAssertEqual(
            Disclosure.sentSummary(recipients: ["OpenAI", "Google"]),
            "Screen, voice and app text → OpenAI, Google")
        XCTAssertEqual(
            Disclosure.sentSummary(recipients: ["Anthropic"], voiceLocal: true),
            "Screen and app text → Anthropic")
        XCTAssertEqual(
            Disclosure.notesRecipient(provider: "openai:gpt-6-luna"), "OpenAI")
        XCTAssertNil(Disclosure.notesRecipient(provider: "ollama:qwen3-vl"))
        XCTAssertEqual(
            Disclosure.appNotesLine(recipient: "OpenAI"),
            "Notes for one app go to OpenAI with requests while that app is the one OpenDive works in or the one in front.")
        XCTAssertEqual(
            Disclosure.appNotesLine(recipient: nil),
            "Notes for one app stay on this Mac: the model you picked runs here.")
        XCTAssertEqual(Disclosure.privateModeHint, "Private mode sends only the windows of one app you pick.")
    }
}

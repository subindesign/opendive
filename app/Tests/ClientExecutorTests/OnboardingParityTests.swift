import AppKit
import DisclosureCore
import SwiftUI
import XCTest

@testable import OpenDive

// MARK: - ONB-42 contrast

final class OnboardingStyleTests: XCTestCase {
    func testOnboardingColoursMeetWCAGAAInLightAndDark() {
        XCTAssertEqual(OnboardingStyle.contrast(0x000000, 0xFFFFFF), 21, accuracy: 0.01)
        for pair in OnboardingStyle.textPairs {
            let light = OnboardingStyle.contrast(pair.text.light, pair.on.light)
            let dark = OnboardingStyle.contrast(pair.text.dark, pair.on.dark)
            XCTAssertGreaterThanOrEqual(light, 4.5, "\(pair.name), light: \(light)")
            XCTAssertGreaterThanOrEqual(dark, 4.5, "\(pair.name), dark: \(dark)")
        }
        // Hero text on every stop of the sky band.
        for stop in OnboardingStyle.skyLight {
            XCTAssertGreaterThanOrEqual(
                OnboardingStyle.contrast(OnboardingStyle.heroInkHex.light, stop), 4.5,
                String(format: "hero ink on light sky %06X", stop))
        }
        for stop in OnboardingStyle.skyDark {
            XCTAssertGreaterThanOrEqual(
                OnboardingStyle.contrast(OnboardingStyle.heroInkHex.dark, stop), 4.5,
                String(format: "hero ink on dark sky %06X", stop))
        }
        // Buttons and status text against their surfaces (WCAG 1.4.11: 3:1).
        XCTAssertGreaterThanOrEqual(
            OnboardingStyle.contrast(OnboardingStyle.actionHex.light, OnboardingStyle.surfaceHex.light),
            3)
        XCTAssertGreaterThanOrEqual(
            OnboardingStyle.contrast(OnboardingStyle.actionHex.dark, OnboardingStyle.surfaceHex.dark),
            3)
        XCTAssertGreaterThanOrEqual(
            OnboardingStyle.contrast(OnboardingStyle.okHex.light, OnboardingStyle.cardHex.light), 3)
        XCTAssertGreaterThanOrEqual(
            OnboardingStyle.contrast(OnboardingStyle.okHex.dark, OnboardingStyle.cardHex.dark), 3)
    }
}

// MARK: - ONB-25 footer note / skip-all-granted / variants

final class OnboardingPermissionsParityTests: XCTestCase {
    func testPermissionsFooterNoteAndVariants() {
        XCTAssertEqual(OnboardingPermissionsCopy.footerNote(grantedCount: 0), "0 of 3 allowed")
        XCTAssertEqual(OnboardingPermissionsCopy.footerNote(grantedCount: 2), "2 of 3 allowed")
        XCTAssertEqual(OnboardingPermissionsCopy.footerNote(grantedCount: 3), "3 of 3 allowed")
        XCTAssertEqual(OnboardingPermissionsCopy.title(grantedCount: 3), "All allowed")
        XCTAssertEqual(
            OnboardingPermissionsCopy.subtitle(grantedCount: 3),
            "OpenDive can see, hear and act. Nothing more to do here.")
        XCTAssertTrue(
            OnboardingPermissionsCopy.notNowNote.contains("Not now? Continue, and turn them on later"))
        XCTAssertTrue(OnboardingPermissionsCopy.notNowNote.contains("setup comes back here"))
    }

    func testContinueWorksWithZeroToTwoGrantsAndAllAllowedSkipsThePage() {
        let noConsent = OnboardingFlow.Facts(consentCovered: false)
        let consent = OnboardingFlow.Facts(consentCovered: true)
        // Continue works with 0–2 grants (not all three allowed).
        for count in 0...2 {
            var flow = OnboardingFlow.resume(
                saved: "permissions",
                OnboardingFlow.Facts(consentCovered: true, permissionsGranted: false))
            XCTAssertEqual(flow.step, .permissions)
            XCTAssertTrue(
                flow.next(OnboardingFlow.Facts(consentCovered: true, permissionsGranted: false)))
            XCTAssertEqual(
                flow.step, .voice, "Continue with \(count) of 3 allowed goes to Voice")
        }
        // All three already allowed: leaving the disclosure passes over the page.
        var skip = OnboardingFlow(step: .share)
        XCTAssertTrue(
            skip.next(OnboardingFlow.Facts(consentCovered: true, permissionsGranted: true)))
        XCTAssertEqual(skip.step, .voice)
        XCTAssertTrue(skip.seen.contains(.permissions), "the page counts as shown")
        // A relaunch on the permissions page with 3/3 goes straight on too.
        let resumed = OnboardingFlow.resume(
            saved: "permissions",
            OnboardingFlow.Facts(consentCovered: true, permissionsGranted: true))
        XCTAssertEqual(resumed.step, .voice)
        // A first run without consent never skips the disclosure even with 3/3.
        var fresh = OnboardingFlow(step: .share)
        XCTAssertFalse(
            fresh.next(OnboardingFlow.Facts(consentCovered: false, permissionsGranted: true)))
        XCTAssertEqual(fresh.step, .share)
        XCTAssertFalse(fresh.canContinue(noConsent))
        var plain = OnboardingFlow.resume(saved: "permissions", consent)
        XCTAssertTrue(plain.next(consent))
        XCTAssertEqual(plain.step, .voice)
    }
}

// MARK: - ONB-26 ControlPermission / stale grant note

final class OnboardingControlPermissionTests: XCTestCase {
    func testStaleGrantNoteExplainsAnOldCopyOfTheApp() {
        XCTAssertNil(OnboardingControlPermission.staleGrantNote(accessibility: true))
        let note = OnboardingControlPermission.staleGrantNote(accessibility: false)
        XCTAssertNotNil(note)
        XCTAssertTrue(note?.contains("Already on for OpenDive in System Settings?") ?? false)
        XCTAssertTrue(note?.contains("older copy after an update or a rebuild") ?? false)
        XCTAssertTrue(note?.contains("Accessibility") ?? false)
        XCTAssertTrue(note?.contains("quit and reopen OpenDive") ?? false)
        let override = OnboardingControlPermission.staleGrantNote(
            accessibility: false, controlName: OnboardingControlPermission.overrideName)
        XCTAssertTrue(override?.contains("System & App Protection Override") ?? false)
        let both = OnboardingControlPermission.staleGrantNote(
            accessibility: false, screenRecording: false)
        XCTAssertTrue(both?.contains("Accessibility and Screen Recording") ?? false)
    }
}

// MARK: - FM-2 slow refinement

final class FirstModelLaunchTests: XCTestCase {
    func testPickParsesTheCliReportAndArguments() {
        let json = Data(
            #"{"provider":"chatgpt:","model":"","reason":"chatgpt","picked":true,"slow":true,"bench":{}}"#
                .utf8)
        let pick = FirstModelLaunch.Pick(json: json)
        XCTAssertEqual(pick?.provider, "chatgpt:")
        XCTAssertEqual(pick?.reason, "chatgpt")
        XCTAssertEqual(FirstModelLaunch.arguments(fast: true), ["first-model", "--json", "--fast"])
        XCTAssertEqual(FirstModelLaunch.arguments(fast: false), ["first-model", "--json"])
        XCTAssertNil(FirstModelLaunch.Pick(json: Data("not json".utf8)))
        XCTAssertNil(FirstModelLaunch.Pick(json: Data(#"{"model":"x"}"#.utf8)))
        XCTAssertNil(FirstModelLaunch.Pick(json: Data(#"{"provider":"  "}"#.utf8)))
    }

    func testPickedForMeFlagIsStoredInTheGivenDefaults() {
        let suite = "ai.opendive.first-model-launch-tests"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(FirstModelLaunch.isPickedForMe(defaults: defaults), "fresh install is picked")
        FirstModelLaunch.markUserChoice(defaults: defaults)
        XCTAssertFalse(FirstModelLaunch.isPickedForMe(defaults: defaults))
        FirstModelLaunch.markPickedForMe(defaults: defaults)
        XCTAssertTrue(FirstModelLaunch.isPickedForMe(defaults: defaults))
    }

    func testRefinementNeverBeatsAUserChoiceAndOnlyChangesARealProvider() {
        let chatgpt = FirstModelLaunch.Pick(provider: "chatgpt:", reason: "chatgpt")
        XCTAssertEqual(
            FirstModelLaunch.initial(current: "demo", pickedForMe: true, candidate: chatgpt),
            "chatgpt:")
        XCTAssertEqual(
            FirstModelLaunch.refinement(current: "demo", pickedForMe: true, candidate: chatgpt),
            "chatgpt:")
        XCTAssertNil(
            FirstModelLaunch.refinement(current: "chatgpt:", pickedForMe: true, candidate: chatgpt),
            "an unchanged pick applies nothing")
        XCTAssertNil(
            FirstModelLaunch.refinement(current: "demo", pickedForMe: false, candidate: chatgpt),
            "the user's own choice always wins")
        XCTAssertNil(
            FirstModelLaunch.refinement(current: "demo", pickedForMe: true, candidate: nil))
        XCTAssertEqual(
            FirstModelLaunch.refinement(
                current: " demo ", pickedForMe: true,
                candidate: FirstModelLaunch.Pick(provider: " openai:gpt-6-luna ")),
            "openai:gpt-6-luna")
    }

    func testSlowChecksParseAndHaveAShortCap() {
        XCTAssertTrue(FirstModelLaunch.codexSignedIn(["codex": "signed-in"]))
        XCTAssertFalse(FirstModelLaunch.codexSignedIn(["codex": "signed-out"]))
        XCTAssertFalse(FirstModelLaunch.codexSignedIn(["codex": "missing"]))
        let data = Data(
            #"{"data":[{"id":"llama3.2:3b"},{"id":"qwen3-vl:4b-instruct"},{"id":"  "}]}"#.utf8)
        let models = FirstModelLaunch.ollamaModelIDs(data)
        XCTAssertEqual(models, ["llama3.2:3b", "qwen3-vl:4b-instruct"])
        XCTAssertEqual(FirstModelLaunch.visionModel(models), "qwen3-vl:4b-instruct")
        XCTAssertEqual(
            FirstModelLaunch.visionModel(["llama3.2:3b", "qwen2.5vl:7b"]), "qwen2.5vl:7b")
        XCTAssertNil(FirstModelLaunch.visionModel(["llama3.2:3b"]))
        XCTAssertEqual(FirstModelLaunch.ollamaModelIDs(Data("{}".utf8)), [])
        XCTAssertEqual(FirstModelLaunch.cappedTimeout(99), FirstModelLaunch.slowTimeout)
        XCTAssertEqual(FirstModelLaunch.cappedTimeout(0.01), 0.5)
        XCTAssertLessThanOrEqual(FirstModelLaunch.slowTimeout, 6)
        XCTAssertLessThanOrEqual(FirstModelLaunch.fastTimeout, 2)
    }

    func testRunnerRunsTheFastPickThenTheSlowRepickAndSkipsAChosenModel() {
        var calls: [[String]] = []
        var applied: [String] = []
        var current = "demo"
        var pickedForMe = true
        var runner = FirstModelLaunchRunner()
        runner.run = { arguments, _, done in
            calls.append(arguments)
            if arguments.contains("--fast") {
                done(FirstModelLaunch.Pick(provider: "demo", reason: "demo"))
            } else {
                done(FirstModelLaunch.Pick(provider: "chatgpt:", reason: "chatgpt"))
            }
        }
        runner.refine(
            current: { current }, pickedForMe: { pickedForMe },
            apply: { next in
                current = next
                applied.append(next)
            })
        XCTAssertEqual(
            calls, [["first-model", "--json", "--fast"], ["first-model", "--json"]],
            "fast pick first, slow re-pick second")
        XCTAssertEqual(applied, ["chatgpt:"])

        // The user chose a model while the slow check ran: the re-pick is ignored.
        calls = []
        applied = []
        current = "demo"
        pickedForMe = true
        runner.run = { arguments, _, done in
            calls.append(arguments)
            if arguments.contains("--fast") {
                done(FirstModelLaunch.Pick(provider: "demo", reason: "demo"))
            } else {
                pickedForMe = false
                done(FirstModelLaunch.Pick(provider: "chatgpt:", reason: "chatgpt"))
            }
        }
        runner.refine(
            current: { current }, pickedForMe: { pickedForMe },
            apply: { next in
                current = next
                applied.append(next)
            })
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(applied, [], "a user's choice during the slow check wins")
        XCTAssertEqual(current, "demo")
    }
}

// MARK: - FM-3 Demo model offer

final class OnboardingDemoOfferTests: XCTestCase {
    func testFirstModelReportParsesThePickAndBench() {
        let json = Data(
            """
            {"provider":"demo","model":"script","reason":"demo","picked":true,"slow":true,
             "bench":{"models":[{"model":"openai:gpt-6-luna","score":0.87,"safety":true}],
                      "providers":{"openai":{"best_overall":"openai:gpt-6-luna"}}}}
            """.utf8)
        let report = OnboardingFirstModelReport.parse(json)
        XCTAssertEqual(report?.provider, "demo")
        XCTAssertEqual(report?.model, "script")
        XCTAssertEqual(report?.reason, "demo")
        XCTAssertEqual(report?.picked, true)
        XCTAssertEqual(report?.bench.providers["openai"]?["best_overall"], "openai:gpt-6-luna")
        XCTAssertEqual(report?.bench.models.first?.model, "openai:gpt-6-luna")
        XCTAssertNil(OnboardingFirstModelReport.parse(Data("{}".utf8)))
        XCTAssertNil(OnboardingFirstModelReport.parse(Data("not json".utf8)))
    }

    func testDemoIsOfferedOnlyWhenNoRealModelWorksAndKeepsTheDemoCopy() {
        XCTAssertTrue(
            OnboardingDemoOffer.offered(reason: "demo", provider: "openai:gpt-6-luna"))
        XCTAssertFalse(
            OnboardingDemoOffer.offered(reason: "demo", provider: "demo"),
            "already on Demo: show the tag, not the offer")
        XCTAssertFalse(
            OnboardingDemoOffer.offered(reason: "benchmark", provider: "demo"))
        XCTAssertFalse(OnboardingDemoOffer.offered(reason: nil, provider: "openai:gpt-6-luna"))
        XCTAssertEqual(
            OnboardingDemoOffer.demoLine,
            "The Demo model always runs as a dry run (or Guide): it plans and clicks nothing.")
        XCTAssertTrue(OnboardingDemoOffer.noModelLine.contains("No working model found"))
        XCTAssertEqual(OnboardingDemoOffer.useButton, "Use the OpenDive Demo model")
    }
}

// MARK: - ONB-43 VoiceOver labels and hints on every onboarding control

@MainActor
final class OnboardingAccessibilityTests: XCTestCase {
    private static let expected: [OnboardingStep: [String]] = [
        .agent: [
            "Step 1 of 3: Agent", "Pick your agent", "See it work first: try", "Check again",
            "Use ChatGPT", "Configure manually", "Just looking? Use the OpenDive Demo model",
            "Skip", "Continue",
        ],
        .share: [
            "Step 1 of 3: Agent, what is sent", "What is sent, and to whom", "OpenDive sends",
            "What to share", "Back", "I understand",
        ],
        .permissions: [
            "Step 2 of 3: Permissions", "of 3 allowed", "Back", "Continue",
        ],
        .voice: [
            "Step 3 of 3: Voice", "Talk to it", "Also speak replies", "Back", "Skip", "Continue",
        ],
        .practice: [
            "Practice, optional", "Try it safely", "Show me", "Mode", "Open OpenDive at login",
            "Remember my recent tasks", "Back", "Done",
        ],
    ]

    private func render<V: View>(_ view: V) -> [OnboardingAccessibilityLog.Entry] {
        OnboardingAccessibilityLog.reset()
        OnboardingAccessibilityLog.recording = true
        defer { OnboardingAccessibilityLog.recording = false }
        let renderer = ImageRenderer(content: view)
        renderer.scale = 0.25
        _ = renderer.cgImage
        return OnboardingAccessibilityLog.entries
    }

    private func assertEveryControlHasLabelAndHint(
        _ entries: [OnboardingAccessibilityLog.Entry], _ page: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(
            entries.contains(where: { $0.control }), "\(page): no controls were recorded",
            file: file, line: line)
        for entry in entries {
            XCTAssertFalse(entry.label.isEmpty, "\(page): an element with no label", file: file, line: line)
            if entry.control {
                XCTAssertFalse(
                    (entry.hint ?? "").isEmpty, "\(page): \(entry.label) has no hint", file: file,
                    line: line)
            }
        }
    }

    private func makeModel() -> BrainModel {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        setenv("OPENDIVE_BIN", "/usr/bin/true", 1)
        let model = BrainModel()
        model.provider = "ollama-cloud:deepseek-v4.1-flash:1214"
        return model
    }

    func testEveryOnboardingPageGivesVoiceOverLabelsAndHints() async throws {
        try? await Task.sleep(nanoseconds: 2_000_000)
        _ = NSApplication.shared
        let model = makeModel()
        let benchmark = OnboardingFirstModelReport(
            provider: "ollama-cloud:deepseek-v4.1-flash:1214",
            model: "deepseek-v4.1-flash:1214", reason: "benchmark", picked: true, bench: .none)
        for step in OnboardingStep.allCases {
            let entries = render(
                OnboardingView(
                    flow: .walked(to: step), auditAccounts: ["codex": "signed-in"],
                    auditReport: benchmark
                ).environmentObject(model))
            assertEveryControlHasLabelAndHint(entries, step.name)
            let labels = entries.map(\.label)
            for want in Self.expected[step] ?? [] {
                XCTAssertTrue(
                    labels.contains { $0.contains(want) },
                    "\(step.name): nothing labelled \"\(want)\" (had \(labels))")
            }
            if step == .permissions {
                XCTAssertTrue(
                    labels.contains { $0 == "All allowed" || $0 == "Let OpenDive see, hear and act" },
                    "permissions title missing: \(labels)")
            }
        }
    }

    func testAgentManualSetupAndDemoOfferHaveLabeledControls() async throws {
        try? await Task.sleep(nanoseconds: 2_000_000)
        _ = NSApplication.shared
        let model = makeModel()
        model.provider = "openai:gpt-6-luna"
        let demo = OnboardingFirstModelReport(
            provider: "demo", model: "script", reason: "demo", picked: true, bench: .none)
        let entries = render(
            OnboardingView(
                flow: .walked(to: .agent), auditAccounts: [:], auditReport: demo
            ).environmentObject(model))
        assertEveryControlHasLabelAndHint(entries, "agent manual")
        let labels = entries.map(\.label)
        for want in [
            "No working model found on this Mac yet", "Use the OpenDive Demo model", "Provider",
            "Model name", "Configure manually",
        ] {
            XCTAssertTrue(
                labels.contains { $0.contains(want) },
                "agent manual: nothing labelled \"\(want)\" (had \(labels))")
        }
        XCTAssertTrue(
            labels.contains("OpenAI API key") || labels.contains("Replace key"),
            "agent manual: the key row control is missing (\(labels))")
    }

    func testVoicePageSpeechRowsAndSpokenRepliesHaveLabeledControls() async throws {
        try? await Task.sleep(nanoseconds: 2_000_000)
        _ = NSApplication.shared
        let model = makeModel()
        let speech = OnboardingSpeechModelsModel()
        speech.preset(
            catalogue: [
                OnboardingSpeechCatalogueEntry(
                    spec: "parakeet:v3", name: "Parakeet v3", size: "670 MB", recommended: true),
                OnboardingSpeechCatalogueEntry(
                    spec: "canary:180m-flash", name: "Canary 180M Flash", size: "580 MB"),
                OnboardingSpeechCatalogueEntry(
                    spec: "whisper:small", name: "Whisper Small", size: "250 MB"),
                OnboardingSpeechCatalogueEntry(
                    spec: "whisper:turbo", name: "Whisper Turbo", size: "1.1 GB"),
            ],
            states: [
                "parakeet:v3": .missing,
                "canary:180m-flash": .downloading(0.4),
                "whisper:small": .ready,
                "whisper:turbo": .failed("The download stopped. Try again."),
            ])
        let defaults = UserDefaults.standard
        let oldReplies = defaults.object(forKey: SpeechSpeaker.speakRepliesKey)
        let oldModel = defaults.string(forKey: "opendive.speechModel")
        defaults.set(true, forKey: SpeechSpeaker.speakRepliesKey)
        defaults.set("", forKey: "opendive.speechModel")
        defer {
            if let oldReplies {
                defaults.set(oldReplies, forKey: SpeechSpeaker.speakRepliesKey)
            } else {
                defaults.removeObject(forKey: SpeechSpeaker.speakRepliesKey)
            }
            if let oldModel {
                defaults.set(oldModel, forKey: "opendive.speechModel")
            } else {
                defaults.removeObject(forKey: "opendive.speechModel")
            }
        }
        let entries = render(
            OnboardingVoiceStepView(preview: speech).environmentObject(model))
        assertEveryControlHasLabelAndHint(entries, "voice preview")
        let labels = entries.map(\.label)
        for want in [
            "to talk, in any app", "Download Parakeet v3", "Cancel download", "Use Whisper Small",
            "Try downloading Whisper Turbo again", "Also speak replies", "Reply voice",
            "Play a test reply",
        ] {
            XCTAssertTrue(
                labels.contains { $0.contains(want) },
                "voice preview: nothing labelled \"\(want)\" (had \(labels))")
        }
    }
}

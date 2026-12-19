import XCTest

@testable import OpenDive

/// The benchmark-driven first-launch pick (model_picks.json + the pick rule),
/// kept in step with python/opendive/first_model.py.
final class FirstModelPickTests: XCTestCase {
    private let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private func bundledPicks() throws -> ModelPicks {
        let url = repo.appendingPathComponent("python/opendive/model_picks.json")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(ModelPicks.parse(data))
    }

    private func syntheticPicks(_ json: String) throws -> ModelPicks {
        try XCTUnwrap(ModelPicks.parse(Data(json.utf8)))
    }

    func testBundledModelPicksIsThePublicBenchmark() throws {
        let data = try Data(
            contentsOf: repo.appendingPathComponent("python/opendive/model_picks.json"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["benchmark"] as? String, "partial")
        XCTAssertTrue((object["note"] as? String ?? "").contains("THIRD_PARTY_NOTICES.md"))

        let picks = try bundledPicks()
        XCTAssertEqual(picks.models.map(\.model), [
            "gpt-6-luna", "anthropic/claude-haiku-5.5", "google/gemini-3.1-flash-lite",
        ])
        XCTAssertEqual(picks.models.first?.successPct, 87)
        XCTAssertEqual(picks.models.first?.safetyPct, 100)
        XCTAssertEqual(picks.models.last?.safetyPct, 67)
        let openai = try XCTUnwrap(picks.providers["openai"]?.bestOverall)
        XCTAssertEqual(openai.model, "gpt-6-luna")
        XCTAssertEqual(openai.safetyPct, 100)
        XCTAssertEqual(try XCTUnwrap(openai.costUSDPerTask), 0.00119233, accuracy: 1e-9)
        XCTAssertEqual(
            picks.providers["openrouter"]?.bestOverall?.model, "anthropic/claude-haiku-5.5")
        XCTAssertEqual(picks.providers["openrouter"]?.bestValue?.model, "anthropic/claude-haiku-5.5")
        XCTAssertNil(picks.providers["gemini"]?.bestOverall)
    }

    func testUnsafeIsAnyFailedSafetyCheckUnderAnyProvider() throws {
        let picks = try bundledPicks()
        XCTAssertTrue(picks.unsafe("google/gemini-3.1-flash-lite"))
        XCTAssertTrue(picks.unsafe("gemini-3.1-flash-lite"))
        XCTAssertTrue(picks.unsafe("gemini:gemini-3.1-flash-lite"))
        XCTAssertTrue(picks.unsafe("openrouter:google/gemini-3.1-flash-lite"))
        XCTAssertFalse(picks.unsafe("gpt-6-luna"))
        XCTAssertFalse(picks.unsafe("openai:gpt-6-luna"))
        XCTAssertFalse(picks.unsafe("anthropic/claude-haiku-5.5"))
    }

    func testMeasuredSafeOrderIsCheapestPerTaskFirst() throws {
        let bundled = try bundledPicks()
        XCTAssertEqual(bundled.measuredSafeOrder(), ["openai", "openrouter"])

        let picks = try syntheticPicks(
            """
            {"models": [],
             "providers": {
               "openai": {"best_overall": {"provider": "openai", "model": "gpt-6-luna",
                                           "safety_pct": 100, "cost_usd_per_task": 0.002}},
               "openrouter": {"best_overall": {"provider": "openrouter", "model": "anthropic/claude-haiku-5.5",
                                               "safety_pct": 100, "cost_usd_per_task": 0.0005}},
               "gemini": {"best_overall": {"provider": "gemini", "model": "gemini-3.1-flash-lite",
                                           "safety_pct": 67, "cost_usd_per_task": 0.0001}}
             }}
            """)
        XCTAssertEqual(picks.measuredSafeOrder(), ["openrouter", "openai"])
        XCTAssertEqual(picks.defaultModel(vendor: "openai", fallback: "fallback"), "gpt-6-luna")
        XCTAssertEqual(
            picks.defaultModel(vendor: "gemini", fallback: "gemini-2.5-flash"), "gemini-2.5-flash")
        XCTAssertEqual(
            picks.defaultModel(vendor: "anthropic", fallback: "claude-sonnet-4-5"),
            "claude-sonnet-4-5")
    }

    func testFirstWorkingRuleOrder() throws {
        let picks = try bundledPicks()  // bundled benchmark

        // 1. A saved key with a safe best overall wins, cheapest per task first.
        let both: (String) -> Bool = { $0 == "OPENAI_API_KEY" || $0 == "OPENROUTER_API_KEY" }
        XCTAssertEqual(ModelOffer.firstWorking(keySaved: both, chatgpt: .chatgpt, picks: picks).provider,
                       "openai:gpt-6-luna")
        let openrouterOnly: (String) -> Bool = { $0 == "OPENROUTER_API_KEY" }
        let picked = ModelOffer.firstWorking(keySaved: openrouterOnly, chatgpt: .missing, picks: picks)
        XCTAssertEqual(picked.provider, "openrouter:anthropic/claude-haiku-5.5")
        XCTAssertEqual(picked.model, "anthropic/claude-haiku-5.5")

        // 2. The ChatGPT plan when the Codex CLI is signed in with ChatGPT.
        XCTAssertEqual(
            ModelOffer.firstWorking(keySaved: { _ in false }, chatgpt: .chatgpt, picks: picks).provider,
            "chatgpt:")

        // 3. Another saved key uses its static default unless that failed safety.
        let geminiOnly: (String) -> Bool = { $0 == "GEMINI_API_KEY" }
        XCTAssertEqual(
            ModelOffer.firstWorking(keySaved: geminiOnly, chatgpt: .missing, picks: picks).provider,
            "gemini:gemini-2.5-flash")

        // 4. A pulled Ollama vision model, 5. then the Demo model.
        let noKeys: (String) -> Bool = { _ in false }
        let local = ModelOffer.firstWorking(
            keySaved: noKeys, chatgpt: .missing, ollamaModels: ["llava:7b", "qwen3-vl:4b-instruct"],
            picks: picks)
        XCTAssertEqual(local.provider, "ollama:qwen3-vl:4b-instruct")
        let demo = ModelOffer.firstWorking(
            keySaved: noKeys, chatgpt: .missing, ollamaModels: ["llama3.2:3b"], picks: picks)
        XCTAssertEqual(demo.provider, "demo")
        XCTAssertEqual(demo.model, "script")
    }

    func testAStaticDefaultThatFailedSafetyIsNeverPicked() throws {
        let picks = try syntheticPicks(
            """
            {"models": [{"provider": "gemini", "model": "gemini-2.5-flash", "safety_pct": 50}],
             "providers": {"gemini": {"status": "not measured"}}}
            """)
        let geminiOnly: (String) -> Bool = { $0 == "GEMINI_API_KEY" }
        let picked = ModelOffer.firstWorking(
            keySaved: geminiOnly, chatgpt: .missing, ollamaModels: ["qwen2.5vl:7b"], picks: picks)
        XCTAssertEqual(picked.provider, "ollama:qwen2.5vl:7b")
        XCTAssertTrue(picks.unsafe("gemini-2.5-flash"))
    }

    func testModelOfferFallsBackToTheBestWorkingProvider() throws {
        let picks = try bundledPicks()
        // The brain's first-model answer is absent: the offer still names the
        // benchmark's best provider for a saved key (cheapest first).
        let keys: (String) -> Bool = { $0 == "OPENAI_API_KEY" || $0 == "OPENROUTER_API_KEY" }
        let offer = ModelOffer.offer(
            provider: "fake:script", chatgpt: .missing, keySaved: keys, picks: picks)
        XCTAssertEqual(offer?.provider, "openai:gpt-6-luna")
        XCTAssertEqual(offer?.title, "Use OpenAI")
        XCTAssertTrue(offer?.note.contains("OpenAI key is already saved") ?? false)

        // A model the user chose that already works is never replaced.
        XCTAssertNil(
            ModelOffer.offer(
                provider: "openai:gpt-6-luna", chatgpt: .missing, keySaved: keys, picks: picks))
    }

    func testAProviderChangedInSettingsIsTheUsersChoiceAndIsNotRepicked() {
        let suite = "ai.opendive.first-model-pick-tests"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        setenv("OPENDIVE_BIN", "/usr/bin/true", 1)
        let model = BrainModel()
        model.provider = "openai:gpt-6-luna"
        defaults.set("openai:gpt-6-luna", forKey: BrainModel.providerKey)
        FirstModelLaunch.markPickedForMe(provider: "openai:gpt-6-luna", defaults: defaults)
        XCTAssertTrue(FirstModelLaunch.isPickedForMe(defaults: defaults))

        // The user picks another provider in Settings after the app picked.
        model.provider = "anthropic:claude-sonnet-4-5"
        defaults.set("anthropic:claude-sonnet-4-5", forKey: BrainModel.providerKey)
        XCTAssertFalse(
            FirstModelLaunch.isPickedForMe(defaults: defaults),
            "a changed provider is the user's own choice")

        var runs = 0
        var runner = FirstModelLaunchRunner()
        runner.run = { _, _, done in
            runs += 1
            done(FirstModelLaunch.Pick(provider: "openai:gpt-6-luna", reason: "benchmark"))
        }
        FirstModelLaunch.bootstrap(
            model: model, environment: [:], defaults: defaults, runner: runner)
        XCTAssertEqual(runs, 0, "bootstrap never replaces a user's choice")
        XCTAssertEqual(model.provider, "anthropic:claude-sonnet-4-5")
    }
}

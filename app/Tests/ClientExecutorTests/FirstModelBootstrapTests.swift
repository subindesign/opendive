import XCTest

@testable import OpenDive

/// FM-2: the AppDelegate launch hook (`FirstModelLaunch.bootstrap`).
final class FirstModelBootstrapTests: XCTestCase {
    private let suite = "ai.opendive.first-model-bootstrap-tests"

    private func freshDefaults() -> UserDefaults {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeModel() -> BrainModel {
        setenv("OPENDIVE_NO_UPDATE_CHECK", "1", 1)
        setenv("OPENDIVE_BIN", "/usr/bin/true", 1)
        let model = BrainModel()
        model.provider = "demo"
        return model
    }

    func testExistingInstallWithASavedProviderIsNotPicked() {
        let defaults = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(FirstModelLaunch.isPickedForMe(defaults: defaults))
        defaults.set("openrouter:openai/gpt-6-luna", forKey: BrainModel.providerKey)
        XCTAssertFalse(
            FirstModelLaunch.isPickedForMe(defaults: defaults),
            "an existing install keeps its saved provider")
        FirstModelLaunch.markPickedForMe(defaults: defaults)
        XCTAssertTrue(FirstModelLaunch.isPickedForMe(defaults: defaults))
    }

    func testBootstrapAppliesTheFastPickThenTheSlowRepickAndMarksItPicked() {
        let defaults = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = makeModel()
        var calls: [[String]] = []
        var runner = FirstModelLaunchRunner()
        runner.run = { arguments, _, done in
            calls.append(arguments)
            if arguments.contains("--fast") {
                done(FirstModelLaunch.Pick(provider: "demo", reason: "demo"))
            } else {
                done(FirstModelLaunch.Pick(provider: "chatgpt:", reason: "chatgpt"))
            }
        }
        FirstModelLaunch.bootstrap(
            model: model, environment: [:], defaults: defaults, runner: runner)
        XCTAssertEqual(
            calls, [["first-model", "--json", "--fast"], ["first-model", "--json"]])
        XCTAssertEqual(model.provider, "chatgpt:")
        XCTAssertTrue(defaults.bool(forKey: FirstModelLaunch.pickedKey))
    }

    func testBootstrapSkipsAPinnedProviderOrAUserChoice() {
        let defaults = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = makeModel()
        var runs = 0
        var runner = FirstModelLaunchRunner()
        runner.run = { _, _, done in
            runs += 1
            done(FirstModelLaunch.Pick(provider: "chatgpt:", reason: "chatgpt"))
        }
        FirstModelLaunch.bootstrap(
            model: model, environment: ["OPENDIVE_PROVIDER": "fake:script"],
            defaults: defaults, runner: runner)
        XCTAssertEqual(runs, 0, "OPENDIVE_PROVIDER pins the provider")
        XCTAssertEqual(model.provider, "demo")

        FirstModelLaunch.markUserChoice(defaults: defaults)
        FirstModelLaunch.bootstrap(
            model: model, environment: [:], defaults: defaults, runner: runner)
        XCTAssertEqual(runs, 0, "a user's choice is never replaced")
        XCTAssertEqual(model.provider, "demo")
    }
}

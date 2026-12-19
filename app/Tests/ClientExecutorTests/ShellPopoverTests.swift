import Combine
import CoreGraphics
import Foundation
import HotkeyCore
import XCTest

@testable import OpenDive

/// Offline tests for the shell / popover items of this wave:
/// SH-4 (CommandBox placement + fallback geometry), SH-5 (status menu model),
/// SH-8 (fixed window specs), SHR-4 (open-shortcut problem rules) and
/// POP-4 (ModelOffer logic, CLI parsing, consent question and loader).
final class ShellPopoverTests: XCTestCase {
    private func spec(_ keyCode: Int64, _ flags: CGEventFlags) -> HotkeySpec {
        HotkeySpec.from(keyCode: keyCode, flags: flags)!
    }

    // MARK: SH-4 — popover vs floating command box

    func testPopoverChosenOnlyWhenStatusButtonVisibleOnScreenAndClearOfNotch() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let button = CGRect(x: 1300, y: 878, width: 24, height: 22)
        XCTAssertEqual(
            CommandBox.presentation(button: button, visible: true, screen: screen, notch: nil),
            .popover)
        XCTAssertEqual(
            CommandBox.presentation(button: button, visible: false, screen: screen, notch: nil),
            .floating)
        XCTAssertEqual(
            CommandBox.presentation(button: nil, visible: true, screen: screen, notch: nil),
            .floating)
        XCTAssertEqual(
            CommandBox.presentation(button: button, visible: true, screen: nil, notch: nil),
            .floating)
        XCTAssertEqual(
            CommandBox.presentation(
                button: CGRect(x: 1300, y: 878, width: 0, height: 22), visible: true,
                screen: screen, notch: nil),
            .floating)
        let offScreen = CGRect(x: 1500, y: 878, width: 24, height: 22)
        XCTAssertEqual(
            CommandBox.presentation(
                button: offScreen, visible: true, screen: screen, notch: nil),
            .floating)
        let notch = CGRect(x: 600, y: 875, width: 180, height: 25)
        let underNotch = CGRect(x: 670, y: 878, width: 24, height: 22)
        XCTAssertEqual(
            CommandBox.presentation(
                button: underNotch, visible: true, screen: screen, notch: notch),
            .floating)
        let besideNotch = CGRect(x: 900, y: 878, width: 24, height: 22)
        XCTAssertEqual(
            CommandBox.presentation(
                button: besideNotch, visible: true, screen: screen, notch: notch),
            .popover)
    }

    func testNotchComesFromTheAreasBesideIt() {
        XCTAssertEqual(
            CommandBox.notch(
                leftArea: CGRect(x: 0, y: 875, width: 600, height: 25),
                rightArea: CGRect(x: 780, y: 875, width: 660, height: 25)),
            CGRect(x: 600, y: 875, width: 180, height: 25))
        XCTAssertNil(
            CommandBox.notch(
                leftArea: nil, rightArea: CGRect(x: 780, y: 875, width: 660, height: 25)))
        XCTAssertNil(
            CommandBox.notch(
                leftArea: .zero, rightArea: CGRect(x: 780, y: 875, width: 660, height: 25)))
        // Malformed (right area not to the right of the left one) is not a notch.
        XCTAssertNil(
            CommandBox.notch(
                leftArea: CGRect(x: 0, y: 875, width: 600, height: 25),
                rightArea: CGRect(x: 500, y: 875, width: 100, height: 25)))
    }

    func testReserveFitClampAndFloatingOrigin() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
        XCTAssertEqual(CommandBox.maxHeight(visibleFrame: visible), 827)
        XCTAssertEqual(
            CommandBox.maxHeight(visibleFrame: CGRect(x: 0, y: 0, width: 100, height: 30)), 0)

        let inside = CGRect(x: 100, y: 100, width: 360, height: 600)
        XCTAssertTrue(CommandBox.fits(inside, in: visible))
        let past = CGRect(x: 1200, y: 100, width: 360, height: 600)
        XCTAssertFalse(CommandBox.fits(past, in: visible))
        // Fractional rounding within one point is tolerated.
        XCTAssertTrue(
            CommandBox.fits(CGRect(x: -0.5, y: 0, width: 100, height: 100), in: visible))

        // Moved the least: right edge flush with the visible frame.
        XCTAssertEqual(
            CommandBox.clamped(past, to: visible),
            CGRect(x: 1080, y: 100, width: 360, height: 600))
        // Taller than the frame: shrunk keeping its top edge.
        let tall = CGRect(x: 100, y: 100, width: 360, height: 1000)
        XCTAssertEqual(
            CommandBox.clamped(tall, to: visible),
            CGRect(x: 100, y: 0, width: 360, height: 875))

        // Centred, 12 pt under the top of the visible frame.
        XCTAssertEqual(
            CommandBox.floatingOrigin(
                size: CGSize(width: 360, height: 500), visibleFrame: visible),
            CGPoint(x: 540, y: 363))
    }

    func testVisibleFrameFollowsThePointerAndAcceptsEdges() {
        let left = (frame: CGRect(x: 0, y: 0, width: 1440, height: 900), visible: CGRect(x: 0, y: 0, width: 1440, height: 875))
        let right = (frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080), visible: CGRect(x: 1440, y: 0, width: 1920, height: 1055))
        // Shared edge: the first listed display wins.
        XCTAssertEqual(
            CommandBox.visibleFrame(at: CGPoint(x: 1440, y: 500), screens: [left, right]),
            left.visible)
        XCTAssertEqual(
            CommandBox.visibleFrame(at: CGPoint(x: 2000, y: 500), screens: [left, right]),
            right.visible)
        // Off every display: the first screen's visible frame.
        XCTAssertEqual(
            CommandBox.visibleFrame(at: CGPoint(x: -100, y: -100), screens: [left, right]),
            left.visible)
    }

    // MARK: SHR-4 — open-command-box shortcut rules

    func testOpenShortcutProblemRefusesTalkStopEscSystemAndUnregistered() {
        let talk = spec(49, .maskAlternate)
        let open = spec(49, [.maskCommand, .maskShift])
        let stop = spec(40, [.maskControl, .maskAlternate])
        XCTAssertNil(
            CommandBox.openShortcutProblem(open: open, talk: talk, stop: stop, systemHeld: false))
        XCTAssertEqual(
            CommandBox.workingOpenShortcut(open: open, talk: talk, stop: stop, systemHeld: false),
            open)
        XCTAssertNil(
            CommandBox.openShortcutProblem(open: nil, talk: talk, stop: stop, systemHeld: true))
        XCTAssertNil(
            CommandBox.workingOpenShortcut(open: nil, talk: talk, stop: stop, systemHeld: false))

        let sameTalk = CommandBox.openShortcutProblem(
            open: talk, talk: talk, stop: stop, systemHeld: false)
        XCTAssertTrue(sameTalk?.contains("talk shortcut") ?? false)
        XCTAssertTrue(sameTalk?.contains("Open the command box") ?? false)
        let sameStop = CommandBox.openShortcutProblem(
            open: stop, talk: talk, stop: stop, systemHeld: false)
        XCTAssertTrue(sameStop?.contains("stop shortcut") ?? false)
        let esc = spec(53, .maskCommand)
        let escProblem = CommandBox.openShortcutProblem(
            open: esc, talk: talk, stop: stop, systemHeld: false)
        XCTAssertTrue(escProblem?.contains("Esc") ?? false)
        let held = CommandBox.openShortcutProblem(
            open: open, talk: talk, stop: stop, systemHeld: true)
        XCTAssertTrue(held?.contains("macOS") ?? false)
        let taken = CommandBox.openShortcutProblem(
            open: open, talk: talk, stop: stop, systemHeld: false, registered: false)
        XCTAssertTrue(taken?.contains("another app") ?? false)
        XCTAssertNil(
            CommandBox.workingOpenShortcut(open: talk, talk: talk, stop: stop, systemHeld: false))
    }

    func testSystemHoldsInputSourceOnlyWithMultipleSourcesAndKnownMacShortcuts() {
        let ctrlSpace = spec(49, .maskControl)
        XCTAssertFalse(CommandBox.systemHolds(ctrlSpace, inputSourceCount: 1))
        XCTAssertTrue(CommandBox.systemHolds(ctrlSpace, inputSourceCount: 2))
        let spotlight = spec(49, .maskCommand)
        XCTAssertTrue(CommandBox.systemHolds(spotlight, inputSourceCount: 1))
        let open = spec(49, [.maskCommand, .maskShift])
        XCTAssertFalse(CommandBox.systemHolds(open, inputSourceCount: 3))
    }

    // MARK: SH-5 — right-click status menu model

    func testStatusMenuLeadsWithDynamicUpdateAndRollbackOnlyWhenStaged() {
        let idle = ShellMenu.statusMenu(
            updateTitle: ODUpdate.menuTitle(.idle), updateEnabled: ODUpdate.menuEnabled(.idle),
            rollbackTitle: nil)
        XCTAssertEqual(
            idle.first,
            ShellMenu.Item(kind: .update, title: "Check for Updates…", enabled: true))
        XCTAssertFalse(idle.contains { $0.kind == .rollback })
        XCTAssertEqual(idle.suffix(2).map(\.kind), [.settings, .quit])
        XCTAssertEqual(idle.first { $0.kind == .settings }?.title, "Settings…")
        XCTAssertEqual(idle.first { $0.kind == .quit }?.title, "Quit OpenDive")
        XCTAssertTrue(idle.contains { $0.kind == .show })
        XCTAssertTrue(idle.contains { $0.kind == .history })
        XCTAssertTrue(idle.contains { $0.kind == .report })
        XCTAssertTrue(idle.contains { $0.kind == .onboarding })

        let busy = ShellMenu.statusMenu(
            updateTitle: ODUpdate.menuTitle(.checking),
            updateEnabled: ODUpdate.menuEnabled(.checking),
            rollbackTitle: "Go back to OpenDive 0.1.0…")
        XCTAssertEqual(
            busy[0],
            ShellMenu.Item(kind: .update, title: "Checking for Updates…", enabled: false))
        XCTAssertEqual(
            busy[1],
            ShellMenu.Item(kind: .rollback, title: "Go back to OpenDive 0.1.0…", enabled: true))

        let compact = ShellMenu.statusMenu(
            updateTitle: "Download OpenDive 0.2.0…", updateEnabled: true, rollbackTitle: nil,
            includeExtras: false)
        XCTAssertEqual(compact.map(\.kind), [.update, .separator, .settings, .quit])
    }

    // MARK: SH-8 — fixed hidden-titlebar windows

    func testFixedWindowSpecsMatchThePlan() {
        XCTAssertEqual(ShellWindow.onboarding.width, 720)
        XCTAssertEqual(ShellWindow.onboarding.height, 700)
        XCTAssertEqual(ShellWindow.settings.width, 700)
        XCTAssertEqual(ShellWindow.settings.height, 520)
        XCTAssertEqual(ShellWindow.history.width, 780)
        XCTAssertEqual(ShellWindow.history.height, 520)
        XCTAssertTrue(ShellWindow.fixed.allSatisfy(\.hiddenTitlebar))
        XCTAssertEqual(Set(ShellWindow.fixed.map(\.autosaveName)).count, 3)
        XCTAssertTrue(ShellWindow.fixed.allSatisfy { !$0.autosaveName.isEmpty })
    }

    // MARK: POP-4 — model offer

    func testDemoModelNeedsRealModelAndOffersChatGPTPlanWhenSignedIn() {
        let offer = ModelOffer.offer(provider: "fake:script", chatgpt: .chatgpt, keySaved: { _ in false })
        XCTAssertEqual(offer?.provider, "chatgpt:")
        XCTAssertEqual(offer?.title, "Use my ChatGPT plan")
        XCTAssertTrue(offer?.note.contains("Demo") ?? false)
        XCTAssertTrue(offer?.note.contains("Codex") ?? false)
    }

    func testMissingKeyProviderOffersSavedKeyProvider() {
        let offer = ModelOffer.offer(
            provider: "openai:gpt-6-luna", chatgpt: .missing,
            keySaved: { $0 == "ANTHROPIC_API_KEY" })
        XCTAssertEqual(offer?.provider, "anthropic:claude-sonnet-4-5")
        XCTAssertEqual(offer?.title, "Use Anthropic")
        XCTAssertTrue(offer?.note.contains("OpenAI needs a key") ?? false)
        XCTAssertTrue(offer?.note.contains("Anthropic key is already saved") ?? false)
    }

    func testFirstModelPickIsOfferedBeforeTheSavedKeyOrder() {
        let offer = ModelOffer.offer(
            provider: "fake:script", chatgpt: .signedOut,
            keySaved: { $0 == "DEEPSEEK_API_KEY" || $0 == "OPENAI_API_KEY" },
            firstModel: "deepseek:deepseek-chat", firstReason: "benchmark")
        XCTAssertEqual(offer?.provider, "deepseek:deepseek-chat")
        XCTAssertEqual(offer?.title, "Use DeepSeek")

        let local = ModelOffer.offer(
            provider: "fake:script", chatgpt: .unchecked, keySaved: { _ in false },
            firstModel: "ollama:qwen3-vl:4b-instruct", firstReason: "ollama")
        XCTAssertEqual(local?.provider, "ollama:qwen3-vl:4b-instruct")
        XCTAssertTrue(local?.note.contains("local model") ?? false)

        let chatgptPick = ModelOffer.offer(
            provider: "fake:script", chatgpt: .unchecked, keySaved: { _ in false },
            firstModel: "chatgpt:", firstReason: "chatgpt")
        XCTAssertEqual(chatgptPick?.provider, "chatgpt:")
        XCTAssertEqual(chatgptPick?.title, "Use my ChatGPT plan")
    }

    func testOfferIsNilWhenTheModelAlreadyWorksAndFallsBackToSettings() {
        XCTAssertNil(
            ModelOffer.offer(
                provider: "ollama-cloud:deepseek-v4.1-flash:1214", chatgpt: .missing,
                keySaved: { $0 == "OLLAMA_API_KEY" }))
        XCTAssertNil(
            ModelOffer.offer(
                provider: "ollama:qwen3-vl:4b-instruct", chatgpt: .missing,
                keySaved: { _ in false }))
        let none = ModelOffer.offer(provider: "fake:script", chatgpt: .missing, keySaved: { _ in false })
        XCTAssertNil(none?.provider)
        XCTAssertEqual(none?.title, "Pick a real model")
        XCTAssertTrue(none?.note.contains("Demo") ?? false)
        let missing = ModelOffer.offer(
            provider: "gemini:gemini-2.5-flash", chatgpt: .missing, keySaved: { _ in false })
        XCTAssertNil(missing?.provider)
        XCTAssertEqual(missing?.title, "Pick a real model")
        XCTAssertTrue(missing?.note.contains("Settings > Model") ?? false)
    }

    func testAccountsAndFirstModelParsing() {
        let accounts = ModelOffer.parseAccounts(
            "noise\n{\"codex\": \"signed-in\", \"claude\": \"signed-out\"}\n")
        XCTAssertEqual(accounts?["codex"], "signed-in")
        XCTAssertEqual(ModelOffer.codexSignIn(fromAccounts: accounts), .chatgpt)
        XCTAssertEqual(ModelOffer.codexSignIn(fromAccounts: ["codex": "api-key-only"]), .apiKey)
        XCTAssertEqual(ModelOffer.codexSignIn(fromAccounts: ["codex": "signed-out"]), .signedOut)
        XCTAssertEqual(ModelOffer.codexSignIn(fromAccounts: ["codex": "missing"]), .missing)
        XCTAssertEqual(ModelOffer.codexSignIn(fromAccounts: ["codex": "timed-out"]), .unknown)
        XCTAssertEqual(ModelOffer.codexSignIn(fromAccounts: nil), .unchecked)
        XCTAssertNil(ModelOffer.parseAccounts("not json"))

        let first = ModelOffer.parseFirstModel(
            "{\"provider\": \"openai:gpt-6-luna\", \"model\": \"gpt-6-luna\", \"reason\": \"saved-key\"}")
        XCTAssertEqual(first?.provider, "openai:gpt-6-luna")
        XCTAssertEqual(first?.reason, "saved-key")
        XCTAssertNil(ModelOffer.parseFirstModel("{}"))
        XCTAssertNil(ModelOffer.parseFirstModel("not json"))
    }

    func testConsentQuestionNamesOnlyUnacceptedCompanies() {
        let recipients = ["OpenAI", "Anthropic"]
        XCTAssertEqual(
            ModelOffer.missingConsent(recipients: recipients, accepted: nil), recipients)
        XCTAssertEqual(
            ModelOffer.missingConsent(recipients: recipients, accepted: ["OpenAI"]),
            ["Anthropic"])
        XCTAssertEqual(
            ModelOffer.missingConsent(recipients: recipients, accepted: ["OpenAI", "Anthropic"]),
            [])
        let question = ModelOffer.confirmation(
            provider: "anthropic:claude-sonnet-4-5", missing: ["Anthropic"])
        XCTAssertEqual(question.title, "Switch to Anthropic?")
        XCTAssertTrue(question.message.contains("send your screen and voice to Anthropic"))
    }

    func testLoaderAsksAccountsAndFirstModelOnceAndPublishes() {
        let loader = ModelOfferLoader()
        var asked: [[String]] = []
        loader.runCLI = { arguments, done in
            asked.append(arguments)
            if arguments.first == "accounts" {
                done("{\"codex\": \"signed-in\"}")
            } else {
                done("{\"provider\": \"openai:gpt-6-luna\", \"reason\": \"saved-key\"}")
            }
        }
        let loaded = expectation(description: "offer inputs loaded")
        var fulfilled = false
        let sink = loader.$chatgpt.combineLatest(loader.$firstModel).sink { signIn, first in
            if !fulfilled, signIn == .chatgpt, first == "openai:gpt-6-luna" {
                fulfilled = true
                loaded.fulfill()
            }
        }
        loader.refreshIfNeeded()
        wait(for: [loaded], timeout: 1)
        XCTAssertEqual(asked, [["accounts", "--json"], ["first-model", "--json"]])
        XCTAssertEqual(loader.firstReason, "saved-key")
        loader.refreshIfNeeded()  // already loaded: no second run
        XCTAssertEqual(asked.count, 2)
        _ = sink
    }

    // MARK: reopen vs the command box (one surface at a time)

    func testReopenBringsTheMainWindowNotTheCommandBox() {
        XCTAssertEqual(CommandBox.reopen(onboarded: false, hasWindow: true), .onboarding)
        XCTAssertEqual(CommandBox.reopen(onboarded: false, hasWindow: false), .onboarding)
        XCTAssertEqual(CommandBox.reopen(onboarded: true, hasWindow: true), .window)
        XCTAssertEqual(CommandBox.reopen(onboarded: true, hasWindow: false), .commandBox)
    }
}

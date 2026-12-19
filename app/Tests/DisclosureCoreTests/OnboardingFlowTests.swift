import XCTest
@testable import DisclosureCore

final class OnboardingFlowTests: XCTestCase {
    private let noConsent = OnboardingFlow.Facts(consentCovered: false)
    private let consent = OnboardingFlow.Facts(consentCovered: true)
    private let allowed = OnboardingFlow.Facts(consentCovered: true, permissionsGranted: true)

    private enum Move { case next, back, skip }

    private func apply(_ f: inout OnboardingFlow, _ m: Move, _ facts: OnboardingFlow.Facts) -> Bool {
        switch m {
        case .next: return f.next(facts)
        case .back: return f.back()
        case .skip: return f.skip(facts)
        }
    }

    func testThreeStepsThenAnOptionalPractice() {
        XCTAssertEqual(OnboardingStep.allCases, [.agent, .share, .permissions, .voice, .practice])
        XCTAssertEqual(OnboardingStep.allCases.filter(\.isGate), [.share, .permissions])
        XCTAssertEqual(OnboardingTab.allCases.map(\.name), ["Agent", "Permissions", "Voice"])
        XCTAssertEqual(OnboardingStep.allCases.map(\.tab), [.agent, .agent, .permissions, .voice, nil])
        XCTAssertEqual(OnboardingFlow(step: .share).position, "Step 1 of 3")
        XCTAssertEqual(OnboardingFlow(step: .permissions).position, "Step 2 of 3")
        XCTAssertEqual(OnboardingFlow(step: .voice).position, "Step 3 of 3")
        XCTAssertEqual(OnboardingFlow(step: .practice).position, "Practice, optional")
        for s in OnboardingStep.allCases { XCTAssertEqual(OnboardingStep(key: s.key), s) }
        XCTAssertNil(OnboardingStep(key: "welcome"))
        // ONB-2: accessible progress label for the pill header.
        XCTAssertEqual(OnboardingFlow(step: .permissions).progressLabel, "Step 2 of 3: Permissions")
        XCTAssertEqual(OnboardingFlow(step: .agent).progressLabel, "Step 1 of 3: Agent")
        XCTAssertEqual(OnboardingFlow(step: .share).progressLabel, "Step 1 of 3: Agent, what is sent")
        XCTAssertEqual(OnboardingFlow(step: .voice).progressLabel, "Step 3 of 3: Voice")
        XCTAssertEqual(
            OnboardingFlow(step: .practice).progressLabel, "All three steps done. Practice, optional.")
    }

    func testContinueStopsAtTheDisclosureUntilConsent() {
        var f = OnboardingFlow()
        XCTAssertTrue(apply(&f, .next, noConsent))
        XCTAssertEqual(f.step, .share)
        // However many times: no consent, no way forward.
        for _ in 0..<5 {
            XCTAssertFalse(apply(&f, .next, noConsent))
        }
        XCTAssertEqual(f.step, .share)
        XCTAssertFalse(f.maySend(noConsent))
        XCTAssertTrue(apply(&f, .next, consent))
        XCTAssertEqual(f.step, .permissions)
    }

    func testNothingCanBeSentBeforeConsentFromAnyPathOrStep() {
        // Every reachable state, by every move, without consent: sending stays
        // refused, nothing after the disclosure is entered, nothing finishes.
        for facts in [noConsent, OnboardingFlow.Facts(consentCovered: false, permissionsGranted: true)] {
            var frontier = [OnboardingFlow()]
            var visited: [OnboardingFlow] = []
            let moves: [Move] = [.next, .back, .skip]
            while let f = frontier.popLast() {
                if visited.contains(f) { continue }
                visited.append(f)
                XCTAssertFalse(f.maySend(facts))
                XCTAssertLessThanOrEqual(f.step, .share)
                XCTAssertFalse(f.finished)
                for m in moves {
                    var g = f
                    if apply(&g, m, facts) { frontier.append(g) }
                }
            }
            XCTAssertTrue(visited.contains { $0.step == .share })
        }
    }

    func testSkipNeverSkipsConsentOrThePermissionCheck() {
        var agent = OnboardingFlow()
        XCTAssertEqual(agent.skipTarget(noConsent), .share)
        XCTAssertTrue(apply(&agent, .skip, noConsent))
        XCTAssertEqual(agent.step, .share)
        XCTAssertFalse(OnboardingFlow(step: .share).canSkip)
        XCTAssertFalse(OnboardingFlow(step: .permissions).canSkip)
        var share = OnboardingFlow(step: .share)
        XCTAssertFalse(apply(&share, .skip, consent))
        XCTAssertEqual(share.step, .share)
        var f = OnboardingFlow()
        XCTAssertTrue(apply(&f, .skip, noConsent))
        XCTAssertEqual(f.step, .share)
        XCTAssertTrue(apply(&f, .next, consent))
        XCTAssertEqual(f.step, .permissions)
        XCTAssertFalse(apply(&f, .skip, consent))
        XCTAssertEqual(f.step, .permissions)
        XCTAssertTrue(apply(&f, .next, consent))
        XCTAssertEqual(f.step, .voice)
        XCTAssertTrue(apply(&f, .skip, consent))
        XCTAssertEqual(f.step, .practice)  // practice is offered, and skippable with Done
        XCTAssertTrue(f.seen.isSuperset(of: [.share, .permissions]))
        XCTAssertFalse(f.canSkip)
        XCTAssertFalse(apply(&f, .skip, consent))
        XCTAssertFalse(f.finished)
        XCTAssertTrue(apply(&f, .next, consent))  // Done without running the practice
        XCTAssertTrue(f.finished)
        // Consent withdrawn by a model change on the way: Skip from voice is refused.
        var voice = OnboardingFlow.walked(to: .voice)
        XCTAssertFalse(apply(&voice, .skip, noConsent))
        XCTAssertEqual(voice.step, .voice)
    }

    func testAllowedPermissionsAreNotAskedAgain() {
        var f = OnboardingFlow(step: .share)
        XCTAssertTrue(apply(&f, .next, allowed))
        XCTAssertEqual(f.step, .voice)  // passed over, counted as shown
        XCTAssertTrue(f.seen.contains(.permissions))
        XCTAssertTrue(apply(&f, .next, allowed))
        XCTAssertEqual(f.step, .practice)
        XCTAssertTrue(f.canFinish(consent))  // even if one is revoked later, the page did its job
        // Back still reaches it, to look.
        XCTAssertTrue(apply(&f, .back, allowed))
        XCTAssertTrue(apply(&f, .back, allowed))
        XCTAssertEqual(f.step, .permissions)
        // Without consent, allowed permissions change nothing at the disclosure.
        var g = OnboardingFlow(step: .share)
        XCTAssertFalse(apply(&g, .next, OnboardingFlow.Facts(consentCovered: false, permissionsGranted: true)))
    }

    func testWalkedFlowPassesEveryGate() {
        let f = OnboardingFlow.walked(to: .practice)
        XCTAssertEqual(f.step, .practice)
        XCTAssertEqual(f.seen, Set(OnboardingStep.allCases))
        XCTAssertTrue(f.canFinish(consent))
    }

    func testFinishingNeedsConsentAndThePermissionsPage() {
        // Opened straight at the last page, it cannot finish: no gate was shown.
        var direct = OnboardingFlow(step: .practice)
        XCTAssertFalse(direct.canFinish(consent))
        XCTAssertFalse(apply(&direct, .next, consent))
        XCTAssertFalse(apply(&direct, .skip, consent))
        XCTAssertFalse(direct.finished)

        var f = OnboardingFlow()
        while f.step != .practice { XCTAssertTrue(apply(&f, .next, consent)) }
        XCTAssertTrue(f.canFinish(consent))
        XCTAssertFalse(f.canFinish(noConsent))  // model changed to a new company: ask again first
        XCTAssertFalse(apply(&f, .next, noConsent))
        XCTAssertTrue(apply(&f, .next, consent))
        XCTAssertTrue(f.finished)
        XCTAssertFalse(apply(&f, .back, consent))
    }

    func testChangingTheAgentAfterConsentBlocksSendingUntilAskedAgain() {
        var f = OnboardingFlow()
        while f.step != .practice { XCTAssertTrue(apply(&f, .next, consent)) }
        XCTAssertTrue(f.maySend(consent))
        while f.step != .agent { XCTAssertTrue(apply(&f, .back, consent)) }
        XCTAssertTrue(f.canEnter(.practice, consent))
        XCTAssertFalse(f.canEnter(.practice, noConsent))
        XCTAssertFalse(f.canEnter(.voice, noConsent))
        XCTAssertTrue(apply(&f, .skip, noConsent))
        XCTAssertEqual(f.step, .share)
        XCTAssertFalse(apply(&f, .next, noConsent))
        XCTAssertFalse(f.maySend(noConsent))
        XCTAssertTrue(apply(&f, .next, consent))
        XCTAssertEqual(f.step, .permissions)
        XCTAssertFalse(apply(&f, .skip, consent))
        while f.step != .practice { XCTAssertTrue(apply(&f, .next, consent)) }
        XCTAssertTrue(f.maySend(consent))
    }

    func testBackGoesToEveryEarlierPage() {
        var f = OnboardingFlow()
        XCTAssertFalse(f.canGoBack)
        XCTAssertFalse(apply(&f, .back, consent))
        for _ in 0..<2 { XCTAssertTrue(apply(&f, .next, consent)) }
        XCTAssertEqual(f.step, .permissions)
        XCTAssertTrue(apply(&f, .back, consent))
        XCTAssertEqual(f.step, .share)
        XCTAssertTrue(apply(&f, .back, consent))
        XCTAssertEqual(f.step, .agent)
        XCTAssertTrue(f.canSkip)
    }

    func testARelaunchResumesWhereTheFirstRunLeftOff() {
        // macOS asked to quit and reopen after Screen Recording: back on Permissions.
        let back = OnboardingFlow.resume(saved: "permissions", consent)
        XCTAssertEqual(back.step, .permissions)
        XCTAssertTrue(back.seen.isSuperset(of: [.agent, .share, .permissions]))
        XCTAssertTrue(back.maySend(consent))
        // Everything allowed by then: on to Voice, nothing asked again.
        XCTAssertEqual(OnboardingFlow.resume(saved: "permissions", allowed).step, .voice)
        XCTAssertEqual(OnboardingFlow.resume(saved: "voice", consent).step, .voice)
        XCTAssertTrue(OnboardingFlow.resume(saved: "practice", consent).canFinish(consent))
        // The consent no longer covers everyone (or was never given): the disclosure first.
        XCTAssertEqual(OnboardingFlow.resume(saved: "voice", noConsent).step, .share)
        // Nothing saved, or an unknown word from an older version: the start.
        XCTAssertEqual(OnboardingFlow.resume(saved: nil, consent).step, .agent)
        XCTAssertEqual(OnboardingFlow.resume(saved: "firstTry", consent).step, .agent)
    }

    func testPermissionsFoldAllowedAndOpenTheFirstMissing() {
        XCTAssertEqual(PermissionFocus.rows([false, false, false]), [.current, .waiting, .waiting])
        XCTAssertEqual(PermissionFocus.rows([true, false, false]), [.done, .current, .waiting])
        XCTAssertEqual(PermissionFocus.rows([true, false, true]), [.done, .current, .done])
        XCTAssertEqual(PermissionFocus.rows([false, true, false]), [.current, .done, .waiting])
        XCTAssertEqual(PermissionFocus.rows([true, true, false]), [.done, .done, .current])
        XCTAssertEqual(PermissionFocus.rows([true, true, true]), [.done, .done, .done])
        for n in 0..<8 {
            let g = [n & 1 != 0, n & 2 != 0, n & 4 != 0]
            let rows = PermissionFocus.rows(g)
            XCTAssertEqual(rows.filter { $0 == .current }.count, g.contains(false) ? 1 : 0)
            XCTAssertEqual(rows.firstIndex(of: .current), g.firstIndex(of: false))
            XCTAssertTrue(zip(g, rows).allSatisfy { $0 == ($1 == .done) })
        }
    }
}

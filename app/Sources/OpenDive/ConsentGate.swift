import DisclosureCore
import Foundation

/// CON-1 / CON-2: does the stored consent cover the companies that receive
/// data for the connection or live session about to start?
///
/// The rules are `Disclosure.Consent`'s (DisclosureCore) — the same ones the
/// onboarding consent page uses:
/// - no stored set (the user never pressed "I understand"): the standalone
///   "Before OpenDive starts" window is shown (CON-1);
/// - a company the stored set does not name: show the window again with
///   "New since you last agreed: <list>." (CON-2);
/// - once accepted the set only grows, and a local-only setup names no
///   company, so switching between local models never asks again;
/// - the Live model's company is in the list only while Live is on (or its
///   start is waiting for consent), so turning Live off and on asks only
///   when its company is not in the stored set.
enum ConsentGate {
    struct Decision: Equatable, Sendable {
        /// The stored set does not cover `recipients`: nothing may connect.
        let blocked: Bool
        /// Companies in `recipients` not accepted yet, in order.
        let missing: [String]
        /// No stored set at all: the first "I understand".
        let firstTime: Bool
        /// "New since you last agreed: <list>." — nil on the first acceptance.
        let newLine: String?
    }

    /// The decision for a stored accepted set (`nil`: never accepted) and the
    /// companies a session would send data to.
    static func decide(accepted: [String]?, recipients: [String]) -> Decision {
        let consent = Disclosure.Consent.load(
            stored: accepted, legacyAccepted: false, legacyRecipients: { [] })
        let missing = consent.unaccepted(recipients)
        let firstTime = consent.accepted == nil
        return Decision(
            blocked: !consent.covers(recipients),
            missing: missing,
            firstTime: firstTime,
            newLine: firstTime ? nil : Disclosure.newRecipientsLine(missing))
    }

    /// The decision for the app's current settings: the planner provider, the
    /// Live model while Live is on, and a non-loopback STT endpoint.
    static func decide(
        provider: String,
        liveProvider: String,
        liveOn: Bool,
        sttURL: String?,
        openAIKey: Bool = false,
        accepted: [String]?
    ) -> Decision {
        decide(
            accepted: accepted,
            recipients: Disclosure.recipients(
                provider: provider,
                liveProvider: liveProvider,
                liveOn: liveOn,
                openAIKey: openAIKey,
                sttURL: sttURL))
    }

    /// The sentence the consent window shows for the current settings: the
    /// same first-run disclosure as the onboarding consent page.
    static func disclosureText(recipients: [String], voiceLocal: Bool, memoryOn: Bool) -> String {
        Disclosure.firstRun(recipients: recipients, voiceLocal: voiceLocal, memoryOn: memoryOn)
    }
}

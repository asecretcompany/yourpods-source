import Foundation

/// The words of the unlock card and its confirmation, through the string catalog.
///
/// English is the web's (`card`), except the two confirmation sentences, which are this app's. The working note is the
/// web's again: it promises a notice, and `UltraNoticeBanner` now sends it. Every body is one `String(localized:)`
/// or a composition of them, so a helper that returns these may feed an accessibility modifier
/// (`LocalizationAccessibilityGuardTests.approvedProducers`). The episode's cost appears in no string, the confirmation's included,
/// and the allowance appears only as the share that is left, a whole percentage from `UltraGaugeCopy`.
/// Nothing here uses the web's press-and-wait wording or the wire's name for the allowance.
enum UltraCardCopy {

    // MARK: Words

    static var unlockTitle: String {
        String(localized: "ultra.card.title", defaultValue: "Unlock with Ultra",
               comment: "Title of the card on an episode page that offers to process the episode with Ultra. Also the name VoiceOver reads for the card while it makes the offer.")
    }

    static var what: String {
        String(localized: "ultra.card.what", defaultValue: "A transcript with speaker names, chapters, a summary, key points and the best moments.",
               comment: "Under the title of the unlock card: what processing an episode with Ultra gives the listener.")
    }

    static var cost: String {
        String(localized: "ultra.card.cost", defaultValue: "Uses part of your allowance",
               comment: "On the unlock card, before the share of the allowance that is left (' · 62% left', the key 'ultra.page.leftPercent'), which is left out when the allowance is not known. Also the VoiceOver hint of the Unlock and Try again buttons. The allowance is the amount of processing the listener's Ultra plan includes for the period. Never call it credits.")
    }

    static var eta: String {
        String(localized: "ultra.card.eta", defaultValue: "Ready in a few minutes.",
               comment: "Last line of the unlock card: how long processing takes.")
    }

    static var alreadyProcessed: String {
        String(localized: "ultra.card.already", defaultValue: "Already processed, so it is ready at once and uses less of your allowance.",
               comment: "Replaces the 'Ready in a few minutes' line on the unlock card when someone has already processed the episode. Also the second sentence of the confirmation's message.")
    }

    static var free: String {
        String(localized: "ultra.card.free", defaultValue: "Free",
               comment: "On the unlock card of an episode of a free example podcast of YourPods Ultra, in place of the share of the allowance that is left: unlocking this episode is free. One word. Not a Sync feature.")
    }

    static var freeHint: String {
        String(localized: "ultra.card.freeHint", defaultValue: "Uses none of your allowance",
               comment: "VoiceOver hint of the Unlock and Try again buttons on the unlock card of a free example episode, where 'ultra.card.cost' ('Uses part of your allowance') does not apply. The allowance is the amount of processing the listener's Ultra plan includes. Never call it credits.")
    }

    static var unlock: String {
        String(localized: "ultra.card.unlock", defaultValue: "Unlock",
               comment: "Button on the unlock card that processes the episode, and the default button of the confirmation. One short verb.")
    }

    static var workingTitle: String {
        String(localized: "ultra.card.workingTitle", defaultValue: "Working on it",
               comment: "Title of the card while Ultra processes the episode.")
    }

    static var slow: String {
        String(localized: "ultra.card.slow", defaultValue: "This is taking longer than usual. Your allowance is only used when it finishes.",
               comment: "On the working card once processing has run for more than fifteen minutes.")
    }

    static var workingNote: String {
        String(localized: "ultra.card.workingNote", defaultValue: "You can close this; we'll tell you when it's ready.",
               comment: "Last line of the working card: the listener may close the episode sheet, and the app will tell them with a banner when the results are ready (the banner is the one that says 'Ready'). It promises a notice inside the app, not a push notification.")
    }

    static var readyTitle: String {
        String(localized: "ultra.card.readyTitle", defaultValue: "Ready",
               comment: "Title of the card once the listener's own unlock has finished. One word; the card shows nothing else.")
    }

    static var failedTitle: String {
        String(localized: "ultra.card.failedTitle", defaultValue: "This episode couldn't be processed",
               comment: "Title of the card when processing failed and may be tried again.")
    }

    static var notCharged: String {
        String(localized: "ultra.card.notCharged", defaultValue: "You were not charged.",
               comment: "On the failed card, under the reason: the failed attempt used none of the allowance.")
    }

    static var unavailableTitle: String {
        String(localized: "ultra.card.unavailableTitle", defaultValue: "Ultra can't process this episode",
               comment: "Title of the card when this episode can never be processed. The reason follows.")
    }

    static var creditsTitle: String {
        String(localized: "ultra.card.creditsTitle", defaultValue: "Not enough allowance left",
               comment: "Title of the card when the episode needs more of the allowance than is left.")
    }

    // MARK: Lines

    /// "Uses part of your allowance · 62% left": the cost sentence, then the share of the allowance that is left. With no usable
    /// allowance there is no share, so the line is the cost sentence alone (the web's `UltraUnlockCard.tsx` guards the suffix the same
    /// way). The episode's own cost is not in it.
    static func costLine(balance: Double, allowance: Double?) -> String {
        guard let share = UltraGauge.share(balance: balance, allowance: allowance) else { return cost }
        return "\(cost) · \(UltraGaugeCopy.percentLeft(UltraGauge.percent(share)))"
    }

    /// The card's title for a state, which is also the name VoiceOver gives the card. Empty for `.hidden`, which draws nothing.
    static func heading(for state: UltraCardState) -> String {
        switch state {
        case .hidden: return ""
        case .unlock: return unlockTitle
        case .working: return workingTitle
        case .ready: return readyTitle
        case .failed: return failedTitle
        case .unavailable: return unavailableTitle
        case .credits: return creditsTitle
        }
    }

    /// The lines under the title, in the order VoiceOver reads them. No line names the episode's cost, and a ready card says nothing
    /// more than its title (only the server's `charged` may be shown, and the card shows none). `allowance` is the
    /// store's current allowance, which the unlock line turns into the share that is left; nil when none is known.
    ///
    /// `free` is an unlock of a showcase podcast on an account with Ultra: it uses none of the allowance, so the unlock card says
    /// "Free" in place of the share (and names no share at all), and an episode already processed has no ETA line to give. It changes
    /// the unlock card alone.
    static func bodyLines(for state: UltraCardState, allowance: Double?, free: Bool = false) -> [String] {
        switch state {
        case .hidden, .ready:
            return []
        case .unlock(_, _, let already, let balance):
            if free { return [what, Self.free] + (already ? [] : [eta]) }
            return [what, costLine(balance: balance, allowance: allowance), already ? alreadyProcessed : eta]
        case .working(let stage, let delayed):
            let word = String(localized: UltraReasonCopy.stageWord(for: stage))
            return [word] + (delayed ? [slow] : []) + [workingNote]
        case .failed(let reason):
            return [String(localized: UltraReasonCopy.sentence(for: reason)), notCharged]
        case .unavailable(let reason):
            return [String(localized: UltraReasonCopy.sentence(for: reason))]
        case .credits(_, _, let refillAt):
            return [UltraReasonCopy.creditsBody(refillAt: refillAt)]
        }
    }

    // MARK: The confirmation

    /// "Use part of your allowance?": the title of every unlock confirmation. It names no cost, whether or not the episode's length is
    /// known.
    static var confirmTitle: String {
        String(localized: "ultra.confirm.titleUnknown", defaultValue: "Use part of your allowance?",
               comment: "Title of the confirmation shown before every unlock. It names no figure: the app never shows what one episode uses. Ends with a question mark.")
    }

    /// "25% left", then, for an episode that was processed already, the sentence that says it uses less, on a line of its own. The
    /// share comes from the balance at the press and the store's current `allowance`; with no usable allowance that line is left out,
    /// and nil comes back when no line remains, so the dialog draws no message.
    static func confirmMessage(_ figures: UltraUnlockFigures, allowance: Double?) -> String? {
        var lines: [String] = []
        if let share = UltraGauge.share(balance: figures.balance, allowance: allowance) {
            lines.append(UltraGaugeCopy.percentLeft(UltraGauge.percent(share)))
        }
        if figures.already { lines.append(alreadyProcessed) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    // MARK: Announcements

    private enum Kind { case hidden, unlock, working, ready, failed, unavailable, credits }

    private static func kind(of state: UltraCardState) -> Kind {
        switch state {
        case .hidden: return .hidden
        case .unlock: return .unlock
        case .working: return .working
        case .ready: return .ready
        case .failed: return .failed
        case .unavailable: return .unavailable
        case .credits: return .credits
        }
    }

    /// Whether two states are the same kind of card (unlock, working, ready, failed, unavailable, credits or hidden), whatever their
    /// figures. The card keeps a confirmation on screen only while it stays the kind that raised it.
    static func sameKind(_ first: UltraCardState, _ second: UltraCardState) -> Bool {
        kind(of: first) == kind(of: second)
    }

    /// What VoiceOver is told when the card changes while it is on screen: the new title, only for a change of kind to
    /// ready, failed or credits. A card that appears, a change within a kind, and every other change say nothing.
    static func announcement(from old: UltraCardState, to new: UltraCardState) -> String? {
        let before = kind(of: old)
        let after = kind(of: new)
        guard before != .hidden, before != after else { return nil }
        switch after {
        case .ready, .failed, .credits: return heading(for: new)
        case .hidden, .unlock, .working, .unavailable: return nil
        }
    }
}

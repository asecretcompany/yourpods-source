import Foundation

/// What the unlock card in the episode sheet shows: a pure port of the web's `ultraCardState`.
///
/// The card draws whatever `resolve` returns. It switches on the server's machine words (`state`, `stage`, `reason`) and
/// never compares or stores a localized sentence.
enum UltraCardState: Equatable, Sendable {
    /// Nothing to draw: still loading, or the episode was unlocked before the sheet opened.
    case hidden
    /// Ready to unlock. `already`: someone has processed it, so it is cheaper and instant. `balance` is the raw balance: the card and
    /// its confirmation turn it, with the allowance, into the share that is left (`UltraGauge`), and never show it.
    case unlock(cost: Int, lengthKnown: Bool, already: Bool, balance: Double)
    /// In progress. `stage` is the server's word and may be one this build does not know.
    case working(stage: String, delayed: Bool)
    /// It finished while the card was on screen. `charged` is the server's figure, nil when the answer carried none.
    case ready(charged: Int?)
    /// It failed and may be tried again. `reason` nil: no reason was given.
    case failed(reason: String?)
    /// It cannot be processed. No button.
    case unavailable(reason: String?)
    /// Not enough allowance for a known length, or the server just said so.
    case credits(balance: Double, needed: Int, refillAt: Date?)

    /// Refusals that trying again cannot change. Wire words.
    static let permanentReasons: Set<String> = [
        "private_feed", "blocked", "unsupported_language", "no_guid",
        "not_in_feed", "guid_not_in_feed", "too_large", "robots_disallow",
    ]

    /// The card for one episode. The first matching row wins: rows 2-4 say that progress is newer than
    /// anything a past tap was told, and rows 5-7 say that the server's answer to the last tap outranks anything the
    /// app worked out beforehand.
    ///
    /// `free` is an unlock that uses none of the allowance (a showcase podcast on an account with Ultra). Rows 5 and 11, the two that
    /// compare a need with the balance, are skipped, and row 12 names a cost of zero on a known length, so the press asks nothing
    /// (`UltraUnlockAction.decide`). Every other row reads as it does for any episode: a failure, a refusal, progress and an
    /// unsupported feed are as true here as anywhere.
    static func resolve(feed: UltraFeedInfo?, episode: UltraEpisodeState?, credits: UltraCredits?,
                        durationSec: Int?, sawUnready: Bool, attempt: UltraAttempt?, free: Bool = false) -> UltraCardState {
        // Row 1: draw nothing until the podcast's read and the rates have arrived. A card that showed and then vanished
        // on an episode already unlocked would be worse than a short wait.
        guard let feed, let credits else { return .hidden }
        // Row 2.
        if episode?.state == .ready {
            return sawUnready ? .ready(charged: episode?.charged) : .hidden
        }
        // Row 3.
        if attempt?.submitting == true { return .working(stage: "queued", delayed: false) }
        // Row 4.
        if episode?.state == .processing {
            return .working(stage: episode?.stage ?? "queued", delayed: episode?.delayed == true)
        }

        // The figures rows 5, 11 and 12 use, worked out once by `UltraUnlockFigures`: Try again in the card names the same ones.
        let figures = UltraUnlockFigures.resolve(episode: episode, credits: credits, durationSec: durationSec, free: free)
        let cost = figures.cost
        let lengthKnown = figures.lengthKnown
        let already = figures.already

        switch attempt?.refusal {
        case .allowance(let refusal)?:
            // Row 5. Once the balance covers the need again (a renewal) the refusal is history and the row is skipped. A free unlock
            // needs none of the allowance, so a refusal about it is no longer this card's.
            let needed = refusal.needed ?? cost
            if !free, Double(needed) > credits.balance {
                return .credits(balance: credits.balance, needed: needed, refillAt: refusal.refillAt ?? credits.refillAt)
            }
        case .reason(let reason)?:
            // Rows 6 and 7.
            if let reason, permanentReasons.contains(reason) { return .unavailable(reason: reason) }
            return .failed(reason: reason)
        case nil:
            break
        }

        // Row 8.
        if !feed.supported { return .unavailable(reason: feed.reason) }
        // Row 9.
        if episode?.state == .unavailable { return .unavailable(reason: episode?.reason) }
        // Row 10.
        if episode?.state == .failed { return .failed(reason: episode?.reason) }
        // Row 11: only on a known length. With the length unknown the estimate is a guess, so the button stays live and
        // the server decides. The comparison is against the raw balance, never the floored figure. `cost > 0` is not in
        // the spec's row: it keeps a free delivery (`estimatedCredits` 0) unlockable against a negative
        // balance, where `0 > -3.5` would otherwise draw "Not enough allowance left".
        if !free, lengthKnown, cost > 0, Double(cost) > credits.balance {
            return .credits(balance: credits.balance, needed: cost, refillAt: credits.refillAt)
        }
        // Row 12.
        return .unlock(cost: cost, lengthKnown: lengthKnown, already: already, balance: credits.balance)
    }
}

/// The numbers an unlock is about to name: what it is expected to use, whether that is a guess, whether the
/// episode was processed already, and the raw balance. `UltraCardState.resolve` works them out here once for rows 5, 11 and 12, and
/// the card's Try again takes the same ones for its confirmation, because a `.failed` state carries none.
struct UltraUnlockFigures: Equatable, Sendable {
    let cost: Int
    let lengthKnown: Bool
    let already: Bool
    let balance: Double

    /// The definitions for the `.unlock` row: `already` is a state of `available`; the cost is the server's
    /// `estimatedCredits` for such an episode (the estimate when it states none) and the integer estimate for any other; the length is
    /// known for an `already` episode or a usable duration.
    ///
    /// `free` (a showcase podcast on an account with Ultra) is a cost of zero on a known length, whatever the rates and the duration
    /// say: nothing about it is a guess, so a press and Try again go straight through (`UltraUnlockAction.decide`).
    static func resolve(episode: UltraEpisodeState?, credits: UltraCredits, durationSec: Int?, free: Bool = false) -> UltraUnlockFigures {
        let already = episode?.state == .available
        if free { return UltraUnlockFigures(cost: 0, lengthKnown: true, already: already, balance: credits.balance) }
        let estimate = UltraEstimate.cost(durationSec: durationSec, rates: credits)
        let cost = already ? (episode?.estimatedCredits ?? estimate.credits) : estimate.credits
        return UltraUnlockFigures(cost: cost, lengthKnown: already || estimate.lengthKnown, already: already, balance: credits.balance)
    }
}

/// What an episode or Up Next row says about Ultra: the mark is drawn for an episode that is unlocked or being
/// processed, and for nothing else. A pure function of the episode's state, so a row asks it once per body.
enum UltraMarkState: Equatable, Sendable {
    /// Unlocked: the results are there.
    case ready
    /// Being processed. `stage` is the server's word, "queued" when it named none; the row shows `UltraReasonCopy.stageWord(for:)`.
    case working(stage: String)

    /// ready draws "Ultra ✓", processing draws its stage word, and every other state (available, failed, unavailable, a word this build
    /// does not know, no row) draws nothing: the mark says what Ultra has done or is doing, never what it could do.
    static func resolve(_ state: UltraEpisodeState?) -> UltraMarkState? {
        switch state?.state {
        case .ready?: .ready
        case .processing?: .working(stage: state?.stage ?? "queued")
        default: nil
        }
    }
}

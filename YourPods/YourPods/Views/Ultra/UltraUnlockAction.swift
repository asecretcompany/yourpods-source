import Foundation

/// What a press of the card's button does.
enum UltraUnlockAction: Equatable {
    /// Ask first: the native confirmation names these figures.
    case confirm(cost: Int, lengthKnown: Bool, already: Bool, balance: Double)
    /// Unlock without asking: the listener turned the confirmation off (`ultraInstantUnlock`), or the unlock is known to cost nothing
    /// (a cost of zero on a length that is not known is a guess, so it still asks).
    case unlockNow
    /// The control is inert in this state, or the store is rate limited.
    case none

    /// `.unlock` and `.failed` (Try again) with `instant == false` and a cost above zero, or a cost of zero on a length that is not
    /// known → `.confirm`; `instant`, or a cost of zero on a known length → `.unlockNow`; every other state → `.none`; and `.none` for
    /// both while `rateLimited`, instant or not.
    ///
    /// `retryFigures`: a `.failed` state carries no figures, so the card passes the ones
    /// `UltraUnlockFigures.resolve` builds. Without them a non-instant Try again does nothing rather than spend without asking.
    static func decide(state: UltraCardState, instant: Bool, rateLimited: Bool,
                       retryFigures: UltraUnlockFigures? = nil) -> UltraUnlockAction {
        guard !rateLimited else { return .none }
        let figures: UltraUnlockFigures
        switch state {
        case .unlock(let cost, let lengthKnown, let already, let balance):
            figures = UltraUnlockFigures(cost: cost, lengthKnown: lengthKnown, already: already, balance: balance)
        case .failed:
            if instant { return .unlockNow }
            guard let retryFigures else { return .none }
            figures = retryFigures
        case .hidden, .working, .ready, .unavailable, .credits:
            return .none
        }
        if instant || (figures.cost == 0 && figures.lengthKnown) { return .unlockNow }
        return .confirm(cost: figures.cost, lengthKnown: figures.lengthKnown, already: figures.already, balance: figures.balance)
    }
}

/// The card's memory: whether it has seen the episode unready. Until it has, an episode the server calls `ready` is
/// one unlocked before the sheet opened, and the card draws nothing; after it, `ready` is the card the listener's own unlock earned.
enum UltraCardMemory {
    /// True the first time the feed value is present and the episode's state is not `ready`, and true ever after.
    static func sawUnready(previous: Bool, feed: UltraFeedInfo?, episode: UltraEpisodeState?) -> Bool {
        previous || (feed != nil && episode?.state != .ready)
    }
}

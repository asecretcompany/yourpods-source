import Foundation

/// The plan a listener chose before they had an account: Pro's button and Ultra's button each open the account
/// step with their plan remembered, so neither asks twice.
enum SetupPlan: Equatable, Sendable { case pro, ultra }

/// The line drawn in place of Ultra's button when it cannot be bought here ("Not yet" text).
enum SetupUltraNotice: Equatable, Sendable {
    /// "YourPods Ultra isn't available in the app yet."
    case notYet
    /// A sandbox build, where the account isn't allowlisted: the existing "not sold in this build" wording.
    case notSoldInThisBuild
    /// Ask to Buy: the purchase waits for approval.
    case waitingForApproval
}

/// What choosing Ultra does for a held YourPods account ("The held account decides what happens next").
enum SetupUltraRoute: Equatable, Sendable {
    /// Connect the account; never buy.
    case connect
    /// Run the Ultra purchase for the held account, then connect it.
    case buy
    /// Nothing connects. The account stays held on the card, with this line on Ultra's tier.
    case unavailable(SetupUltraNotice)
    /// Buy while the yearly plan is offered: nothing is bought yet. The account stays held on the card, which asks
    /// "Choose your plan" with both prices, and the pick buys that plan for the held account, then connects it.
    case choosePlan(UltraPlanChoice)

    /// `route`, with a Buy made "choose your plan" while the yearly plan is offered: the server's flag is on for this Buy
    /// (`UltraOfferPolicy.offersYearly`) and the store has both prices. Applied last, after RevenueCat's paid-awaiting-server check has
    /// made a Buy into Connect, so a listener who has paid is never asked. Every other route is returned as it is.
    static func offeringThePlans(_ route: SetupUltraRoute, state: UltraOfferState, offer: AccountUltraOffer?, monthlyPrice: String?,
                                 yearlyPrice: UltraYearlyPrice?) -> SetupUltraRoute {
        guard route == .buy, let monthlyPrice, let yearlyPrice,
              UltraOfferPolicy.offersYearly(state: state, offer: offer, yearlyPriceLoaded: true) else { return route }
        return .choosePlan(UltraPlanChoice(monthlyPrice: monthlyPrice, yearly: yearlyPrice))
    }

    /// Decides the route from the held account's `UltraOfferPolicy` answer. Nothing here reads StoreKit or the
    /// network.
    /// - Parameters:
    ///   - state: What `GET /account/ultra` and the session say about the held account.
    ///   - sessionSaysUltra: Whether the held account's session already says `ultra: true`.
    ///   - isSandboxBuild: Whether this is a TestFlight or development build, which picks the wording of the "not yet" line.
    static func from(state: UltraOfferState, sessionSaysUltra: Bool, isSandboxBuild: Bool) -> SetupUltraRoute {
        switch state {
        case .buy:
            return .buy
        case .plan, .webBilledPro:
            // Ultra is already on, or Pro is billed on the web: connect, never buy in the app.
            return .connect
        case .confirming(let waitingForApproval):
            // RevenueCat already shows a purchase: connecting never buys twice. One waiting for approval cannot connect yet.
            return waitingForApproval ? .unavailable(.waitingForApproval) : .connect
        case .nothing:
            // The session says Ultra but the server shows no subscription (a hand grant, or lag): the account has it.
            if sessionSaysUltra { return .connect }
            return .unavailable(isSandboxBuild ? .notSoldInThisBuild : .notYet)
        }
    }
}

/// The two plans the setup card offers when Ultra is chosen while the yearly plan is offered (`SetupUltraRoute.choosePlan`): the App
/// Store prices its "Choose your plan" dialog names.
struct UltraPlanChoice: Equatable, Sendable {
    /// The monthly plan's App Store price, e.g. "$X.XX".
    let monthlyPrice: String
    /// The yearly plan's App Store price and its saving.
    let yearly: UltraYearlyPrice
}

/// What the Ultra card on the plan screen and the YourPods card draws.
enum UltraPlanCardContent: Equatable, Sendable {
    /// The card is not drawn.
    case hidden
    /// An Ultra account's offer has not loaded yet, so there is neither a button nor a "not yet" line.
    case loading
    /// The Get Ultra button. `needsAccount` is true when there is no Ultra account (no active YourPods account and no Ultra-only mode),
    /// so the button opens the account step with Ultra remembered.
    case getUltra(needsAccount: Bool)
    /// A YourPods profile is saved on this device, another profile is active, and the choice cannot be offered. Like Pro's button today,
    /// Ultra shows the switch-account line and no button, because Add Account offers no second YourPods account.
    case switchAccount
    /// A YourPods profile is saved and inactive, and the choice can be offered: a button that opens it.
    case chooseHowToUse
    /// A purchase is being confirmed, or waits for approval, in place of the button.
    case confirming(waitingForApproval: Bool)
    /// This line in place of the button.
    case unavailable(SetupUltraNotice)
    /// The Ultra-only account's session is gone: the line that says to sign in again in place of the button, and no purchase.
    case signInAgain
}

/// Decides when the Ultra card draws and what it shows. A pure function of the
/// build channel, the price, the account and `UltraOfferModel.state`.
enum UltraPlanCardPolicy {
    /// - Parameters:
    ///   - channel: A build must know its StoreKit environment before showing the Ultra card.
    ///   - price: The App Store price once loaded; nil draws no card.
    ///   - hasUltraAccount: Whether the active profile is a YourPods account, or the Ultra-only mode is in effect (a saved, inactive
    ///     YourPods account serves Ultra beside the listener's own sync). Either way the offer model decides what the card shows.
    ///   - hasSavedAccount: Whether a YourPods profile is saved on this device.
    ///   - offersChoice: Whether the choice of how to use a saved YourPods account with Ultra can be offered from here. With it, a
    ///     saved, inactive profile draws `.chooseHowToUse` in place of `.switchAccount`.
    ///   - state: `UltraOfferModel.state`; nil means no `UltraOfferModel` was injected.
    ///   - offerLoaded: Whether the active account's `GET /account/ultra` answer has loaded.
    ///   - isSandboxBuild: Whether this is a TestFlight or development build.
    ///   - needsSignIn: Whether the Ultra-only account's session is gone; purchase remains unavailable until sign-in.
    static func content(channel: BuildChannel, price: String?, hasUltraAccount: Bool, hasSavedAccount: Bool, offersChoice: Bool,
                        state: UltraOfferState?, offerLoaded: Bool, isSandboxBuild: Bool, needsSignIn: Bool) -> UltraPlanCardContent {
        guard channel != .unknown, price != nil else { return .hidden }

        // No Ultra account: the offer state is never consulted. A saved profile needs the choice (or a switch) first.
        guard hasUltraAccount else {
            return hasSavedAccount ? (offersChoice ? .chooseHowToUse : .switchAccount) : .getUltra(needsAccount: true)
        }

        // The Ultra-only account signed out: nothing is bought for an account this device cannot reach.
        if needsSignIn { return .signInAgain }

        // An Ultra account (the active YourPods profile, or the Ultra-only account) follows the offer model.
        guard let state else { return .hidden }
        switch state {
        case .buy:
            return .getUltra(needsAccount: false)
        case .confirming(let waitingForApproval):
            return .confirming(waitingForApproval: waitingForApproval)
        case .plan, .webBilledPro:
            // Ultra is on, or Pro is billed on the web: the plan screen is not shown to either.
            return .hidden
        case .nothing:
            guard offerLoaded else { return .loading }
            return .unavailable(isSandboxBuild ? .notSoldInThisBuild : .notYet)
        }
    }
}

/// The "Learn more about Ultra" link. It ships switched off until the page is live, and shows only
/// on the US storefront: Apple allows no link to a page that sells outside it.
enum UltraLearnMorePolicy {
    /// The one constant to flip when the page is live.
    static let isEnabled = false
    /// Optional, so no call site force-unwraps it.
    static let url = URL(string: "https://yourpods.app/ultra")

    /// Whether the link shows: enabled, and the storefront is the United States (`UltraOfferPolicy.isUSStorefront(_:)`).
    static func showsLink(isEnabled: Bool, storefrontCountryCode: String?) -> Bool {
        isEnabled && UltraOfferPolicy.isUSStorefront(storefrontCountryCode)
    }
}

/// Whether the Settings plan row (the YourPods Pro row, renamed to cover Ultra) shows ("Settings rows"). Pure, so it is
/// tested without SwiftUI.
enum PlanRowPolicy {
    /// The row shows until the listener has hidden every plan it offers. An account with Pro never sees it, because the separate Ultra row
    /// serves those accounts.
    /// - Parameters:
    ///   - isPro: `SubscriptionManager.isPro`.
    ///   - proDismissed: `SettingsManager.proNudgeDismissed`. A listener who hid the Pro row before Ultra joined it has only this one set,
    ///     so the row shows again when the chooser offers Ultra.
    ///   - ultraDismissed: `SettingsManager.ultraOfferDismissed`.
    ///   - offersUltra: Whether this build can offer Ultra on the plan screen.
    static func showsRow(isPro: Bool, proDismissed: Bool, ultraDismissed: Bool, offersUltra: Bool) -> Bool {
        !isPro && !(proDismissed && (ultraDismissed || !offersUltra))
    }
}

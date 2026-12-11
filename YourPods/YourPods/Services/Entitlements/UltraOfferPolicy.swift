import Foundation

/// Where an Ultra subscription is billed.
enum UltraBillingPlace: Equatable, Sendable { case appStore, web, unknown }

/// The date line of an Ultra plan.
enum UltraPlanDate: Equatable, Sendable { case renews(Date), ends(Date), paymentProblem, none }

/// How the person manages an Ultra plan from inside the app.
enum UltraManage: Equatable, Sendable { case appleSheet, link(URL), none }

/// What an account sees about Ultra.
enum UltraOfferState: Equatable, Sendable {
    case nothing
    case buy
    case confirming(waitingForApproval: Bool)
    /// Pro is billed on the web. The link is present only on the US storefront.
    case webBilledPro(link: URL?)
    case plan(place: UltraBillingPlace, date: UltraPlanDate, manage: UltraManage)
}

/// What the Delete My Account confirmation warns about: a subscription Apple bills, which deleting the account does not cancel
/// (the sync contract). Ultra carries Pro, so there is one line, and Ultra's wins.
enum AccountDeletionWarning: Equatable, Sendable { case ultra, pro }

/// Decides what an account sees about Ultra: a pure function of the server's answer, the session, the build and
/// the storefront. Nothing here reads StoreKit, the network or the Keychain, and nothing turns Ultra on: only the server's
/// session does.
enum UltraOfferPolicy {
    struct Input: Sendable {
        /// Whether the active profile is a YourPods account.
        var hasActiveAccount: Bool
        /// The server's `GET /account/ultra` answer; nil when there is no usable one (old server, failed fetch with nothing cached).
        var offer: AccountUltraOffer?
        /// Whether the session already says `ultra: true`.
        var sessionSaysUltra: Bool
        var channel: BuildChannel
        /// Whether to use the server's subscription management link instead of Apple's in-app sheet.
        var isMac: Bool
        /// Whether the App Store storefront is the United States. Nil or an error counts as not US.
        var storefrontIsUS: Bool
        /// Whether the Ultra price has loaded from StoreKit.
        var priceLoaded: Bool
        /// `.confirming(...)` while a purchase is being confirmed, else nil. Any other state here is ignored.
        var purchaseInFlight: UltraOfferState?
    }

    /// Where an account billed on the web adds or manages Ultra. Optional, so no call site force-unwraps it.
    static let ultraAccountURL = URL(string: "https://account.yourpods.app/#ultra")

    /// What this account sees. The first rule that matches wins.
    static func resolve(_ input: Input) -> UltraOfferState {
        // 1. No Ultra text is ever drawn without an active YourPods account.
        guard input.hasActiveAccount else { return .nothing }

        // 2. A purchase being confirmed stays confirming until the session says Ultra, even if the server's answer is missing:
        //    the person has already paid, so a failed or absent fetch must not hide the confirmation.
        if let inFlight = input.purchaseInFlight, case .confirming = inFlight, !input.sessionSaysUltra {
            return inFlight
        }

        // 3. Everything else needs a usable server answer.
        guard let offer = input.offer else { return .nothing }

        // 4. A subscription is a plan.
        if let subscription = offer.subscription {
            return plan(for: subscription, input: input)
        }

        // 5. The session says Ultra but the server shows no subscription (a hand grant, or lag).
        if input.sessionSaysUltra { return .nothing }

        // 6, 7. How Pro is billed decides what an account without Ultra sees.
        switch offer.proVia {
        case nil, "app_store"?: break
        case "stripe"?: return .webBilledPro(link: input.storefrontIsUS ? ultraAccountURL : nil)
        default: return .nothing
        }

        // 8, 9. Buy, when the Buy rule is met.
        return canBuy(offer: offer, input: input) ? .buy : .nothing
    }

    /// Whether an App Store storefront country code is the United States: `"USA"` exactly. Nil, a lower-case code or any other
    /// value counts as not US.
    static func isUSStorefront(_ code: String?) -> Bool { code == "USA" }

    // MARK: - The yearly plan

    /// Whether the Buy offer includes the yearly plan beside the monthly one. All three
    /// must hold: the account's state is Buy (`resolve`, which already applies the Buy rule for this build's channel), the server sent
    /// `appStoreYearlyOpen: true`, and the yearly product's price has loaded from the store, found by its exact product id. Otherwise
    /// the offer is monthly only. The web's own yearly price is never read.
    static func offersYearly(state: UltraOfferState, offer: AccountUltraOffer?, yearlyPriceLoaded: Bool) -> Bool {
        state == .buy && offer?.appStoreYearlyOpen == true && yearlyPriceLoaded
    }

    // MARK: - Deleting the account

    /// What the Delete My Account confirmation warns about (every client MUST warn when `subscription.via` is
    /// `app_store` for Ultra, or `proVia` is `app_store` for Pro; the delete itself is not refused). `.ultra` when Ultra is billed by
    /// Apple, else `.pro` when Pro is, else nil: an absent or unknown value is never guessed.
    static func deletionWarning(ultraVia: String?, proVia: String?) -> AccountDeletionWarning? {
        if ultraVia == "app_store" { return .ultra }
        if proVia == "app_store" { return .pro }
        return nil
    }

    /// `deletionWarning(ultraVia:proVia:)` for a server answer.
    static func deletionWarning(for offer: AccountUltraOffer) -> AccountDeletionWarning? {
        deletionWarning(ultraVia: offer.subscription?.via, proVia: offer.proVia)
    }

    // MARK: - Rule 4

    private static func plan(for subscription: AccountUltraOffer.Subscription, input: Input) -> UltraOfferState {
        // An absent `via` (an older server) is the unknown place, as an unknown value is: a client "MUST NOT guess a `via` or a
        // `manageUrl`".
        let place: UltraBillingPlace
        switch subscription.via {
        case "app_store"?: place = .appStore
        case "stripe"?: place = .web
        default: place = .unknown
        }

        let date: UltraPlanDate
        switch (subscription.status, subscription.renewsAt) {
        case ("past_due"?, _): date = .paymentProblem
        case ("active"?, let renewsAt?), ("trialing"?, let renewsAt?):
            date = subscription.cancelAtPeriodEnd ? .ends(renewsAt) : .renews(renewsAt)
        default: date = .none
        }

        let manageLink = subscription.manageUrl.map(UltraManage.link) ?? UltraManage.none
        let manage: UltraManage
        switch place {
        case .appStore: manage = input.isMac ? manageLink : .appleSheet
        case .web: manage = input.storefrontIsUS ? manageLink : .none
        case .unknown: manage = .none
        }

        return .plan(place: place, date: date, manage: manage)
    }

    // MARK: - Rules 8 and 9

    /// The Buy rule requires a loaded price, both server flags, and the flag for this build's channel to be true. An older server sends neither flag, and the contract allows no Buy when either is absent. A flag that is absent or
    /// false never opens Buy, and `.unknown` never buys.
    private static func canBuy(offer: AccountUltraOffer, input: Input) -> Bool {
        guard input.priceLoaded,
              let salesOpen = offer.appStoreSalesOpen, let sandboxOk = offer.appStoreSandboxOk else { return false }
        switch input.channel {
        case .development, .testFlight: return sandboxOk
        case .appStore: return salesOpen
        case .unknown: return false
        }
    }
}

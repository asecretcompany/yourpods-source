import XCTest
@testable import YourPods

/// `UltraOfferPolicy.resolve`: what each account sees about Ultra. One table, rows in rule order; the first
/// matching rule wins, so a row names the rule it pins.
final class UltraOfferPolicyTests: XCTestCase {

    // MARK: - Builders

    private let renewalDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func offer(salesOpen: Bool? = nil, sandboxOk: Bool? = nil, proVia: String? = nil,
                       subscription: AccountUltraOffer.Subscription? = nil) -> AccountUltraOffer {
        AccountUltraOffer(appStoreSalesOpen: salesOpen, appStoreSandboxOk: sandboxOk, proVia: proVia, subscription: subscription)
    }

    private func subscription(via: String?, status: String? = "active", renewsAt: Date?, cancelAtPeriodEnd: Bool = false,
                              manageUrl: URL? = nil) -> AccountUltraOffer.Subscription {
        AccountUltraOffer.Subscription(status: status, renewsAt: renewsAt, cancelAtPeriodEnd: cancelAtPeriodEnd, via: via,
                                       manageUrl: manageUrl)
    }

    /// An active account on an iPhone App Store build with the price loaded: the case most rows vary one field of.
    private func input(offer: AccountUltraOffer?, hasActiveAccount: Bool = true, sessionSaysUltra: Bool = false,
                       channel: BuildChannel = .appStore, isMac: Bool = false, storefrontIsUS: Bool = false,
                       priceLoaded: Bool = true, purchaseInFlight: UltraOfferState? = nil) -> UltraOfferPolicy.Input {
        UltraOfferPolicy.Input(hasActiveAccount: hasActiveAccount, offer: offer, sessionSaysUltra: sessionSaysUltra,
                               channel: channel, isMac: isMac, storefrontIsUS: storefrontIsUS, priceLoaded: priceLoaded,
                               purchaseInFlight: purchaseInFlight)
    }

    // MARK: - The decision table

    func test_resolve_table() throws {
        let manage = try XCTUnwrap(URL(string: "https://billing.example.test/manage"))
        let accountPage = try XCTUnwrap(UltraOfferPolicy.ultraAccountURL)
        let date = renewalDate

        let rows: [(name: String, input: UltraOfferPolicy.Input, expected: UltraOfferState)] = [
            // Rule 1: an active account.
            ("no active account", input(offer: offer(salesOpen: true, sandboxOk: true), hasActiveAccount: false), .nothing),
            ("no active account, confirming in flight: rule 1 before rule 2",
             input(offer: nil, hasActiveAccount: false, purchaseInFlight: .confirming(waitingForApproval: false)), .nothing),
            ("no active account + a live subscription",
             input(offer: offer(subscription: subscription(via: "app_store", renewsAt: date)), hasActiveAccount: false),
             .nothing),
            ("no active account + proVia stripe, US storefront",
             input(offer: offer(proVia: "stripe"), hasActiveAccount: false, storefrontIsUS: true), .nothing),

            // Rule 3: a usable server answer.
            ("offer nil (old server, failed fetch)", input(offer: nil), .nothing),

            // Rules 8 and 9: the Buy rule. Both server flags must be present; then the build channel's own flag decides.
            ("free + App Store channel + salesOpen true, sandboxOk false",
             input(offer: offer(salesOpen: true, sandboxOk: false)), .buy),
            ("free + App Store channel + both flags absent", input(offer: offer()), .nothing),
            ("free + App Store channel + salesOpen false, sandboxOk false",
             input(offer: offer(salesOpen: false, sandboxOk: false)), .nothing),
            ("App Store channel + salesOpen false, sandboxOk true",
             input(offer: offer(salesOpen: false, sandboxOk: true)), .nothing),
            ("App Store channel + salesOpen true, sandboxOk absent",
             input(offer: offer(salesOpen: true)), .nothing),
            ("TestFlight + sandboxOk true + salesOpen false",
             input(offer: offer(salesOpen: false, sandboxOk: true), channel: .testFlight), .buy),
            ("TestFlight + sandboxOk true + salesOpen absent",
             input(offer: offer(sandboxOk: true), channel: .testFlight), .nothing),
            ("TestFlight + sandboxOk absent + salesOpen true",
             input(offer: offer(salesOpen: true), channel: .testFlight), .nothing),
            ("TestFlight + sandboxOk false + salesOpen true",
             input(offer: offer(salesOpen: true, sandboxOk: false), channel: .testFlight), .nothing),
            ("development + sandboxOk true + salesOpen false",
             input(offer: offer(salesOpen: false, sandboxOk: true), channel: .development), .buy),
            ("development + sandboxOk absent + salesOpen true",
             input(offer: offer(salesOpen: true), channel: .development), .nothing),
            ("channel unknown + both flags true",
             input(offer: offer(salesOpen: true, sandboxOk: true), channel: .unknown), .nothing),
            ("Mac App Store: server sales open, sandbox closed",
             input(offer: offer(salesOpen: true, sandboxOk: false), isMac: true), .buy),
            ("Mac App Store Pro upgrade",
             input(offer: offer(salesOpen: true, sandboxOk: false, proVia: "app_store"), isMac: true), .buy),
            ("Mac TestFlight: sandbox open, production closed",
             input(offer: offer(salesOpen: false, sandboxOk: true), channel: .testFlight, isMac: true), .buy),
            ("Mac TestFlight: sandbox closed, production open",
             input(offer: offer(salesOpen: true, sandboxOk: false), channel: .testFlight, isMac: true), .nothing),
            ("Mac unknown channel: both flags true",
             input(offer: offer(salesOpen: true, sandboxOk: true), channel: .unknown, isMac: true), .nothing),
            ("price not loaded", input(offer: offer(salesOpen: true, sandboxOk: true), priceLoaded: false), .nothing),

            // Rules 6 and 7: how Pro is billed decides whether Buy may show.
            ("proVia app_store + salesOpen true, sandboxOk false",
             input(offer: offer(salesOpen: true, sandboxOk: false, proVia: "app_store")), .buy),
            ("proVia stripe, US storefront",
             input(offer: offer(salesOpen: true, sandboxOk: false, proVia: "stripe"), storefrontIsUS: true),
             .webBilledPro(link: accountPage)),
            ("proVia stripe, not US", input(offer: offer(salesOpen: true, sandboxOk: false, proVia: "stripe")), .webBilledPro(link: nil)),
            ("proVia other", input(offer: offer(salesOpen: true, sandboxOk: true, proVia: "other")), .nothing),
            ("proVia a value this build does not know",
             input(offer: offer(salesOpen: true, sandboxOk: true, proVia: "banana")), .nothing),

            // Rule 4: a subscription is a plan. Place and manage.
            ("web Ultra, US storefront",
             input(offer: offer(subscription: subscription(via: "stripe", renewsAt: date, manageUrl: manage)), storefrontIsUS: true),
             .plan(place: .web, date: .renews(date), manage: .link(manage))),
            ("web Ultra, not US",
             input(offer: offer(subscription: subscription(via: "stripe", renewsAt: date, manageUrl: manage))),
             .plan(place: .web, date: .renews(date), manage: .none)),
            ("web Ultra, US storefront, no manageUrl",
             input(offer: offer(subscription: subscription(via: "stripe", renewsAt: date)), storefrontIsUS: true),
             .plan(place: .web, date: .renews(date), manage: .none)),
            // An absent `via` is never guessed (a client "MUST NOT guess a `via` or a `manageUrl`"): it is
            // the unknown place, with the date line and no Manage, whatever the storefront and even with a `manageUrl`.
            ("via absent, not US: unknown place, never web",
             input(offer: offer(subscription: subscription(via: nil, renewsAt: date, manageUrl: manage))),
             .plan(place: .unknown, date: .renews(date), manage: .none)),
            ("via absent, US storefront with a manageUrl: unknown place, no Manage",
             input(offer: offer(subscription: subscription(via: nil, renewsAt: date, manageUrl: manage)), storefrontIsUS: true),
             .plan(place: .unknown, date: .renews(date), manage: .none)),
            ("via absent, cancelling, on the Mac: unknown place, ends",
             input(offer: offer(subscription: subscription(via: nil, renewsAt: date, cancelAtPeriodEnd: true, manageUrl: manage)),
                   isMac: true, storefrontIsUS: true),
             .plan(place: .unknown, date: .ends(date), manage: .none)),
            ("App Store Ultra",
             input(offer: offer(subscription: subscription(via: "app_store", renewsAt: date))),
             .plan(place: .appStore, date: .renews(date), manage: .appleSheet)),
            ("App Store Ultra, cancelling",
             input(offer: offer(subscription: subscription(via: "app_store", renewsAt: date, cancelAtPeriodEnd: true))),
             .plan(place: .appStore, date: .ends(date), manage: .appleSheet)),
            ("App Store Ultra on the Mac, manageUrl present",
             input(offer: offer(subscription: subscription(via: "app_store", renewsAt: date, manageUrl: manage)), isMac: true),
             .plan(place: .appStore, date: .renews(date), manage: .link(manage))),
            ("App Store Ultra on the Mac, no manageUrl",
             input(offer: offer(subscription: subscription(via: "app_store", renewsAt: date)), isMac: true),
             .plan(place: .appStore, date: .renews(date), manage: .none)),
            ("unknown via", input(offer: offer(subscription: subscription(via: "paypal", renewsAt: date, manageUrl: manage)),
                                  storefrontIsUS: true),
             .plan(place: .unknown, date: .renews(date), manage: .none)),

            ("web Ultra on an account whose Pro is also web-billed: rule 4 before rule 6",
             input(offer: offer(proVia: "stripe", subscription: subscription(via: "stripe", renewsAt: date, manageUrl: manage)),
                   storefrontIsUS: true),
             .plan(place: .web, date: .renews(date), manage: .link(manage))),

            // Rule 4: the date line follows the status.
            ("trialing renews",
             input(offer: offer(subscription: subscription(via: "app_store", status: "trialing", renewsAt: date))),
             .plan(place: .appStore, date: .renews(date), manage: .appleSheet)),
            ("past_due is a payment problem, with no date",
             input(offer: offer(subscription: subscription(via: "app_store", status: "past_due", renewsAt: date))),
             .plan(place: .appStore, date: .paymentProblem, manage: .appleSheet)),
            ("past_due with no date is still a payment problem",
             input(offer: offer(subscription: subscription(via: "app_store", status: "past_due", renewsAt: nil))),
             .plan(place: .appStore, date: .paymentProblem, manage: .appleSheet)),
            ("paused has no date",
             input(offer: offer(subscription: subscription(via: "app_store", status: "paused", renewsAt: date))),
             .plan(place: .appStore, date: .none, manage: .appleSheet)),
            ("status absent has no date",
             input(offer: offer(subscription: subscription(via: "app_store", status: nil, renewsAt: date))),
             .plan(place: .appStore, date: .none, manage: .appleSheet)),
            ("active with no date has no date",
             input(offer: offer(subscription: subscription(via: "app_store", renewsAt: nil))),
             .plan(place: .appStore, date: .none, manage: .appleSheet)),
            ("steady state: session says Ultra + live App Store subscription, nothing in flight",
             input(offer: offer(subscription: subscription(via: "app_store", renewsAt: date)), sessionSaysUltra: true),
             .plan(place: .appStore, date: .renews(date), manage: .appleSheet)),
            // An empty `subscription` object decodes to a subscription with every member nil (`AccountUltraOfferTests`). It is a
            // plan with no place, date or manage link to speak of, never Buy: the flags would open Buy if rule 4 did not come first.
            ("a subscription with every member nil is an unknown-place plan with nothing to show, never Buy",
             input(offer: offer(salesOpen: true, sandboxOk: true,
                                subscription: subscription(via: nil, status: nil, renewsAt: nil, cancelAtPeriodEnd: false,
                                                           manageUrl: nil)),
                   storefrontIsUS: true),
             .plan(place: .unknown, date: .none, manage: .none)),
            ("a subscription never offers Buy, whatever its status",
             input(offer: offer(salesOpen: true, sandboxOk: false,
                                subscription: subscription(via: "app_store", status: "canceled", renewsAt: date))),
             .plan(place: .appStore, date: .none, manage: .appleSheet)),

            // Rule 5: the session says Ultra, the server shows no subscription (hand grant, lag).
            ("session says Ultra, no subscription",
             input(offer: offer(salesOpen: true, sandboxOk: true), sessionSaysUltra: true), .nothing),
            ("session says Ultra, proVia stripe, no subscription: rule 5 before rule 6",
             input(offer: offer(proVia: "stripe"), sessionSaysUltra: true, storefrontIsUS: true), .nothing),

            // Rule 2: a purchase being confirmed.
            ("confirming in flight + sales open",
             input(offer: offer(salesOpen: true, sandboxOk: false), purchaseInFlight: .confirming(waitingForApproval: false)),
             .confirming(waitingForApproval: false)),
            ("Ask to Buy in flight",
             input(offer: offer(salesOpen: true, sandboxOk: false), purchaseInFlight: .confirming(waitingForApproval: true)),
             .confirming(waitingForApproval: true)),
            ("confirming in flight + sales closed",
             input(offer: offer(salesOpen: false), purchaseInFlight: .confirming(waitingForApproval: false)),
             .confirming(waitingForApproval: false)),
            ("confirming in flight + subscription present, session not Ultra yet: rule 2 before rule 4",
             input(offer: offer(subscription: subscription(via: "app_store", renewsAt: date)),
                   purchaseInFlight: .confirming(waitingForApproval: false)),
             .confirming(waitingForApproval: false)),
            ("confirming in flight + session says Ultra + subscription",
             input(offer: offer(subscription: subscription(via: "app_store", renewsAt: date)), sessionSaysUltra: true,
                   purchaseInFlight: .confirming(waitingForApproval: false)),
             .plan(place: .appStore, date: .renews(date), manage: .appleSheet)),
            ("confirming in flight + session says Ultra, no subscription yet",
             input(offer: offer(salesOpen: true, sandboxOk: false), sessionSaysUltra: true,
                   purchaseInFlight: .confirming(waitingForApproval: false)),
             .nothing),
            ("confirming in flight + offer nil: the confirmation survives a missing offer",
             input(offer: nil, purchaseInFlight: .confirming(waitingForApproval: false)),
             .confirming(waitingForApproval: false)),
            ("Ask to Buy in flight + offer nil",
             input(offer: nil, purchaseInFlight: .confirming(waitingForApproval: true)),
             .confirming(waitingForApproval: true)),
            ("confirming in flight + offer nil + session says Ultra",
             input(offer: nil, sessionSaysUltra: true, purchaseInFlight: .confirming(waitingForApproval: false)),
             .nothing),
            ("an in-flight value that is not confirming is ignored",
             input(offer: offer(salesOpen: false), purchaseInFlight: .buy),
             .nothing),
            ("an in-flight webBilledPro is ignored: the other rules decide",
             input(offer: offer(salesOpen: true, sandboxOk: false), purchaseInFlight: .webBilledPro(link: nil)),
             .buy),
        ]

        for row in rows {
            XCTAssertEqual(UltraOfferPolicy.resolve(row.input), row.expected, row.name)
        }
    }

    // MARK: - The yearly plan

    /// Yearly is offered only when all three hold: the state is Buy, the server sent `appStoreYearlyOpen: true`, and the yearly price
    /// has loaded from the store. Any one of them failing, and every state that is not Buy, offers monthly only.
    func test_offersYearly_table() {
        var open = offer(salesOpen: true, sandboxOk: false)
        open.appStoreYearlyOpen = true
        var closed = open
        closed.appStoreYearlyOpen = false
        var absent = open
        absent.appStoreYearlyOpen = nil
        let plan = UltraOfferState.plan(place: .appStore, date: .renews(renewalDate), manage: .appleSheet)

        let rows: [(name: String, state: UltraOfferState, offer: AccountUltraOffer?, yearlyPriceLoaded: Bool, expected: Bool)] = [
            ("Buy, the flag true, the yearly price loaded", .buy, open, true, true),
            ("the yearly price not loaded", .buy, open, false, false),
            ("the flag false", .buy, closed, true, false),
            ("the flag absent", .buy, absent, true, false),
            ("no server answer", .buy, nil, true, false),
            ("confirming", .confirming(waitingForApproval: false), open, true, false),
            ("waiting for approval", .confirming(waitingForApproval: true), open, true, false),
            ("a plan", plan, open, true, false),
            ("web-billed Pro", .webBilledPro(link: nil), open, true, false),
            ("nothing", .nothing, open, true, false),
        ]
        for row in rows {
            XCTAssertEqual(UltraOfferPolicy.offersYearly(state: row.state, offer: row.offer, yearlyPriceLoaded: row.yearlyPriceLoaded),
                           row.expected, row.name)
        }
    }

    // MARK: - The storefront

    func test_isUSStorefront_table() {
        let rows: [(code: String?, expected: Bool)] = [
            ("USA", true), ("CAN", false), ("usa", false), ("US", false), (" USA", false), ("", false), (nil, false),
        ]
        for row in rows {
            XCTAssertEqual(UltraOfferPolicy.isUSStorefront(row.code), row.expected, row.code ?? "nil")
        }
    }

    // MARK: - The account link

    func test_ultraAccountURL_isTheAccountPageUltraAnchor() {
        XCTAssertEqual(UltraOfferPolicy.ultraAccountURL?.absoluteString, "https://account.yourpods.app/#ultra")
    }
}

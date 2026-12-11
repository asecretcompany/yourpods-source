import CryptoKit
import XCTest
@testable import YourPods

/// The server's nineteen `GET /account/ultra` fixtures (`account-ultra-*-response.json`,
/// vendored byte for byte with a `.provenance.json` each) run through the real client method, the offer policy and the yearly rule.
/// The six yearly files are the `*-yearly-*` ones.
///
/// The decoder and `UltraOfferPolicy` were built from the iOS design spec. These files are the server's hand-written answers for
/// each account state, so a disagreement here is a wire seam: a wire shape is proved against the shared
/// fixture, not against our own expectation. Two files are a bare body (`account-ultra-response.json`, kept, and
/// `account-ultra-legacy-response.json`, an old server); the other seventeen hold their body at `responses[0].body`.
///
/// The expected states follow the server's offer rules and the plan chooser's design. iOS and macOS share purchase
/// eligibility and use their respective App Store subscription management controls. The yearly plan is offered only on Buy, with
/// `appStoreYearlyOpen: true` and the yearly price loaded.
@MainActor
final class AccountUltraFixtureTests: XCTestCase {

    /// The nineteen fixture files, without `.json`. A fixture the server adds later fails `test_theVendoredFixtures_matchTheProvenance`
    /// until it is vendored and listed here.
    private static let fixtureNames = [
        "account-ultra-response",
        "account-ultra-legacy-response",
        "account-ultra-free-sales-open-response",
        "account-ultra-sales-closed-response",
        "account-ultra-sandbox-allowed-response",
        "account-ultra-app-store-pro-response",
        "account-ultra-app-store-ultra-response",
        "account-ultra-app-store-ultra-cancelling-response",
        "account-ultra-app-store-ultra-past-due-response",
        "account-ultra-web-pro-response",
        "account-ultra-web-ultra-response",
        "account-ultra-web-ultra-cancelling-response",
        "account-ultra-other-pro-response",
        "account-ultra-yearly-offer-response",
        "account-ultra-web-ultra-yearly-response",
        "account-ultra-app-store-ultra-yearly-response",
        "account-ultra-app-yearly-open-response",
        "account-ultra-sandbox-yearly-open-response",
        "account-ultra-app-store-pro-yearly-open-response",
    ]

    /// The fixtures that carry `appStoreYearlyOpen: true`; every other one leaves it out.
    private static let yearlyOpenFixtures: Set<String> = [
        "account-ultra-app-store-ultra-yearly-response", "account-ultra-app-yearly-open-response",
        "account-ultra-sandbox-yearly-open-response", "account-ultra-app-store-pro-yearly-open-response",
    ]

    /// The two fixtures that are a bare body rather than `{endpoint, contract, note, responses}`.
    private static let bareFixtures: Set<String> = ["account-ultra-response", "account-ultra-legacy-response"]

    /// The fields `GET /account/ultra` carries for the web clients that the app must never read (the server's rules:
    /// "`trial`, `episodesPerMonth` and `hoursPerMonth` stay on the wire for the web clients; the iPhone app ignores them";
    /// "`salesOpen` is the web's switch: it says nothing about the app"). `yearlyPriceCents` is the web's yearly price, which the app
    /// ignores too: it offers yearly on `appStoreYearlyOpen` and the store's own prices.
    private static let webOnlyFields = ["salesOpen", "priceCents", "yearlyPriceCents", "trial", "episodesPerMonth", "hoursPerMonth",
                                        "switchToProAt", "proFirstChargeAt", "keptProUntil"]

    private var client: YourPodsProClient!

    override func setUp() async throws {
        try await super.setUp()
        CapturingURLProtocol.reset()
        client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                   session: CapturingURLProtocol.session())
    }

    override func tearDown() async throws {
        CapturingURLProtocol.reset()
        client = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    /// The answer fixture `name` holds, as the parsed object and as the bytes to serve: the whole file for a bare body (served
    /// byte for byte), else `responses[0].body`. A wrapped file must name `GET /account/ultra` and hold exactly one 200 answer, so
    /// a second answer added on the server is noticed here rather than skipped.
    private func answer(in name: String) throws -> (body: [String: Any], bytes: Data) {
        let whole = try ServerFixtures.object(name)
        guard let responses = whole["responses"] else {
            return (whole, try ServerFixtures.data(name))
        }
        XCTAssertEqual(whole["endpoint"] as? String, "GET /account/ultra", "\(name): endpoint")
        let list = try XCTUnwrap(responses as? [[String: Any]], "\(name): `responses` is not an array of objects")
        XCTAssertEqual(list.count, 1, "\(name): one answer; a new one needs a row here")
        let first = try XCTUnwrap(list.first, "\(name): no answer")
        XCTAssertEqual(first["status"] as? Int, 200, "\(name): status")
        let body = try XCTUnwrap(first["body"] as? [String: Any], "\(name): `body` is not an object")
        return (body, try JSONSerialization.data(withJSONObject: body))
    }

    /// Serves fixture `name`'s answer to the real `YourPodsProClient.accountUltra()` and returns what it decoded, with the answer
    /// as the server wrote it. Fails unless the client sent exactly one `GET /account/ultra` with no query.
    private func decodeThroughClient(_ name: String) async throws -> (offer: AccountUltraOffer, body: [String: Any]) {
        let served = try answer(in: name)
        CapturingURLProtocol.reset(responseBody: served.bytes)

        let offer = try await client.accountUltra()

        let sent = CapturingURLProtocol.requests
        XCTAssertEqual(sent.count, 1, "\(name): one request")
        XCTAssertEqual(sent.first?.method, "GET", "\(name): method")
        XCTAssertEqual(sent.first?.path, "/account/ultra", "\(name): path")
        XCTAssertNil(sent.first?.query, "\(name): query")
        return (offer, served.body)
    }

    /// An instant written out here, never through `UltraTime`, so a wrong parser cannot agree with itself.
    private func instant(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Double = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let whole = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: 0))
        return (whole ?? .distantPast).addingTimeInterval(second)
    }

    /// Whether two states are the same, a plan's date within a millisecond (the fixtures' times carry up to six fractional
    /// digits, and a `Date` round-trip is not exact).
    private func same(_ got: UltraOfferState, _ want: UltraOfferState) -> Bool {
        guard case let .plan(gotPlace, gotDate, gotManage) = got, case let .plan(wantPlace, wantDate, wantManage) = want else {
            return got == want
        }
        guard gotPlace == wantPlace, gotManage == wantManage else { return false }
        switch (gotDate, wantDate) {
        case let (.renews(a), .renews(b)), let (.ends(a), .ends(b)):
            return abs(a.timeIntervalSince(b)) < 0.001
        default:
            return gotDate == wantDate
        }
    }

    // MARK: - 1. The real client method decodes every fixture

    /// Each answer, served to `accountUltra()`, decodes, and every field the app reads holds the server's own value. A lenient
    /// decoder turns almost anything into an all-nil offer, so "it did not throw" is not enough: each field is compared with
    /// the fixture's JSON, and every time the server sends must come out as a date.
    func test_everyFixture_decodesThroughTheRealClientMethod() async throws {
        var bare: Set<String> = []
        var yearlyOpen: Set<String> = []
        for name in Self.fixtureNames {
            if (try ServerFixtures.object(name))["responses"] == nil { bare.insert(name) }
            let decoded: (offer: AccountUltraOffer, body: [String: Any])
            do {
                decoded = try await decodeThroughClient(name)
            } catch {
                XCTFail("\(name): accountUltra() threw \(error)")
                continue
            }
            let (offer, body) = decoded

            XCTAssertEqual(offer.appStoreSalesOpen, body["appStoreSalesOpen"] as? Bool, "\(name): appStoreSalesOpen")
            XCTAssertEqual(offer.appStoreSandboxOk, body["appStoreSandboxOk"] as? Bool, "\(name): appStoreSandboxOk")
            XCTAssertEqual(offer.proVia, body["proVia"] as? String, "\(name): proVia")
            XCTAssertEqual(offer.appStoreYearlyOpen, body["appStoreYearlyOpen"] as? Bool, "\(name): appStoreYearlyOpen")
            if offer.appStoreYearlyOpen == true { yearlyOpen.insert(name) }

            let wire = body["subscription"] as? [String: Any]
            XCTAssertEqual(offer.subscription == nil, wire == nil, "\(name): subscription presence")
            guard let subscription = offer.subscription, let wire else { continue }
            XCTAssertEqual(subscription.status, wire["status"] as? String, "\(name): status")
            XCTAssertEqual(subscription.via, wire["via"] as? String, "\(name): via")
            XCTAssertEqual(subscription.cancelAtPeriodEnd, wire["cancelAtPeriodEnd"] as? Bool ?? false, "\(name): cancelAtPeriodEnd")
            XCTAssertEqual(subscription.manageUrl?.absoluteString, wire["manageUrl"] as? String, "\(name): manageUrl")
            XCTAssertEqual(subscription.renewsAt != nil, wire["renewsAt"] is String,
                           "\(name): renewsAt \(String(describing: wire["renewsAt"])) did not decode to a date")
        }
        XCTAssertEqual(bare, Self.bareFixtures, "the bare-body fixtures")
        XCTAssertEqual(yearlyOpen, Self.yearlyOpenFixtures, "the fixtures whose `appStoreYearlyOpen` decodes true; every other one is nil")
    }

    // MARK: - 2. The offer policy against every fixture

    private enum Storefront: CaseIterable {
        case usa, otherCountry, unknown

        /// What `Storefront.current?.countryCode` would give: `"USA"`, another country, or nothing.
        var code: String? {
            switch self {
            case .usa: return "USA"
            case .otherCountry: return "GBR"
            case .unknown: return nil
            }
        }
    }

    private struct Row {
        let fixture: String
        /// Whether the session already says `ultra: true`; nil means both values.
        let sessionSaysUltra: Bool?
        /// The Mac app or the iPhone app; nil means both.
        let mac: Bool?
        let channels: [BuildChannel]
        let storefronts: [Storefront]
        let expected: UltraOfferState
        /// Whether the yearly plan is offered beside the monthly one, with the yearly price loaded.
        var yearly = false
        let why: String
    }

    /// Every fixture × session (`ultra` true or false) × platform (iPhone, Mac) × build channel (development, TestFlight, App
    /// Store, unknown) × storefront (`"USA"`, another country, none) → the state the contract says that account sees, and whether it is
    /// offered the yearly plan. The price is loaded in every row, the account is the active YourPods account, and no purchase is in
    /// flight: everything else comes from the server's answer. The table must cover each combination exactly once.
    func test_everyFixture_resolvesToTheExpectedOffer() async throws {
        let accountPage = try XCTUnwrap(UltraOfferPolicy.ultraAccountURL)
        let webManage = try XCTUnwrap(URL(string: "https://account.yourpods.app/#ultra"))
        let appleManage = try XCTUnwrap(URL(string: "https://apps.apple.com/account/subscriptions"))
        let trialRenewal = instant(2026, 10, 10, 12, 0)
        let appStoreRenewal = instant(2026, 12, 19, 15, 4, 5.123)
        let webRenewal = instant(2026, 12, 19, 15, 4, 5.123456)
        let appStoreYearlyRenewal = instant(2027, 11, 19, 15, 4, 5.123)
        let webYearlyRenewal = instant(2027, 11, 19, 15, 4, 5.123456)

        let every = BuildChannel.allCases
        let sandbox: [BuildChannel] = [.development, .testFlight]
        let anywhere = Storefront.allCases
        let notUS: [Storefront] = [.otherCountry, .unknown]

        let rows: [Row] = [
            // The kept bare body: a live web subscription (trialing, billed on the web).
            Row(fixture: "account-ultra-response", sessionSaysUltra: nil, mac: nil, channels: every, storefronts: [.usa],
                expected: .plan(place: .web, date: .renews(trialRenewal), manage: .link(webManage)),
                why: "a live web subscription: billed on the web, renews; Manage links to manageUrl on the US storefront"),
            Row(fixture: "account-ultra-response", sessionSaysUltra: nil, mac: nil, channels: every, storefronts: notUS,
                expected: .plan(place: .web, date: .renews(trialRenewal), manage: UltraManage.none),
                why: "a live web subscription off the US storefront: the dates, no Manage link"),

            // An old server: none of the four App Store fields.
            Row(fixture: "account-ultra-legacy-response", sessionSaysUltra: nil, mac: nil, channels: every, storefronts: anywhere,
                expected: .plan(place: .unknown, date: .renews(trialRenewal), manage: UltraManage.none),
                why: "an old server's live subscription: a client MUST NOT guess a via or a manageUrl, so the place is unknown (no billing line), the date shows, and there is no Manage"),

            // A free account, in-app sales open (appStoreSalesOpen true, appStoreSandboxOk false).
            Row(fixture: "account-ultra-free-sales-open-response", sessionSaysUltra: false, mac: nil, channels: [.appStore],
                storefronts: anywhere, expected: .buy,
                why: "an App Store build when appStoreSalesOpen is true, proVia null, no subscription"),
            Row(fixture: "account-ultra-free-sales-open-response", sessionSaysUltra: false, mac: nil, channels: sandbox,
                storefronts: anywhere, expected: .nothing,
                why: "a sandbox build needs appStoreSandboxOk, false here: a listener not on the allowlist never sees Buy on TestFlight"),
            Row(fixture: "account-ultra-free-sales-open-response", sessionSaysUltra: false, mac: nil, channels: [.unknown],
                storefronts: anywhere, expected: .nothing,
                why: "a build that cannot tell which it is MUST NOT show Buy"),
            Row(fixture: "account-ultra-free-sales-open-response", sessionSaysUltra: true, mac: nil, channels: every,
                storefronts: anywhere, expected: .nothing,
                why: "the account already has Ultra (a hand grant): no Buy, and no subscription to show"),

            // In-app sales closed: both flags false.
            Row(fixture: "account-ultra-sales-closed-response", sessionSaysUltra: nil, mac: nil, channels: every,
                storefronts: anywhere, expected: .nothing,
                why: "sales closed: neither flag allows Buy on any build"),

            // An allowlisted uid while the switch is off: both flags true.
            Row(fixture: "account-ultra-sandbox-allowed-response", sessionSaysUltra: false, mac: nil,
                channels: [.appStore, .development, .testFlight], storefronts: anywhere, expected: .buy,
                why: "an allowlisted account sees Buy however its install is classified: appStoreSandboxOk on a sandbox build, appStoreSalesOpen on an App Store one"),
            Row(fixture: "account-ultra-sandbox-allowed-response", sessionSaysUltra: false, mac: nil, channels: [.unknown],
                storefronts: anywhere, expected: .nothing, why: "a build that cannot tell which it is MUST NOT show Buy"),
            Row(fixture: "account-ultra-sandbox-allowed-response", sessionSaysUltra: true, mac: nil, channels: every,
                storefronts: anywhere, expected: .nothing, why: "the account already has Ultra: never Buy"),

            // Pro billed by the App Store, sales open: the app sells the upgrade.
            Row(fixture: "account-ultra-app-store-pro-response", sessionSaysUltra: false, mac: nil, channels: [.appStore],
                storefronts: anywhere, expected: .buy, why: "proVia app_store may buy on an App Store build when appStoreSalesOpen"),
            Row(fixture: "account-ultra-app-store-pro-response", sessionSaysUltra: false, mac: nil, channels: sandbox,
                storefronts: anywhere, expected: .nothing, why: "a sandbox build needs appStoreSandboxOk, false here"),
            Row(fixture: "account-ultra-app-store-pro-response", sessionSaysUltra: false, mac: nil, channels: [.unknown],
                storefronts: anywhere, expected: .nothing, why: "a build that cannot tell which it is MUST NOT show Buy"),
            Row(fixture: "account-ultra-app-store-pro-response", sessionSaysUltra: true, mac: nil, channels: every,
                storefronts: anywhere, expected: .nothing, why: "the account already has Ultra: never Buy"),

            // Ultra billed by the App Store: active, cancelling, past due.
            Row(fixture: "account-ultra-app-store-ultra-response", sessionSaysUltra: nil, mac: false, channels: every,
                storefronts: anywhere, expected: .plan(place: .appStore, date: .renews(appStoreRenewal), manage: .appleSheet),
                why: "an App Store subscription: the plan, renews, Manage opens Apple's sheet; never Buy"),
            Row(fixture: "account-ultra-app-store-ultra-response", sessionSaysUltra: nil, mac: true, channels: every,
                storefronts: anywhere, expected: .plan(place: .appStore, date: .renews(appStoreRenewal), manage: .link(appleManage)),
                why: "on the Mac, Apple's sheet is iOS only, so Manage is the manageUrl link"),
            Row(fixture: "account-ultra-app-store-ultra-cancelling-response", sessionSaysUltra: nil, mac: false, channels: every,
                storefronts: anywhere, expected: .plan(place: .appStore, date: .ends(appStoreRenewal), manage: .appleSheet),
                why: "auto-renew off: Ultra ends on renewsAt"),
            Row(fixture: "account-ultra-app-store-ultra-cancelling-response", sessionSaysUltra: nil, mac: true, channels: every,
                storefronts: anywhere, expected: .plan(place: .appStore, date: .ends(appStoreRenewal), manage: .link(appleManage)),
                why: "auto-renew off, on the Mac: ends, Manage is the link"),
            Row(fixture: "account-ultra-app-store-ultra-past-due-response", sessionSaysUltra: nil, mac: false, channels: every,
                storefronts: anywhere, expected: .plan(place: .appStore, date: .paymentProblem, manage: .appleSheet),
                why: "past_due keeps Ultra on: the payment problem line and Manage, no date, never Buy"),
            Row(fixture: "account-ultra-app-store-ultra-past-due-response", sessionSaysUltra: nil, mac: true, channels: every,
                storefronts: anywhere, expected: .plan(place: .appStore, date: .paymentProblem, manage: .link(appleManage)),
                why: "past_due on the Mac: the payment problem line, Manage is the link"),

            // Pro billed on the web: no Buy, the storefront decides the wording.
            Row(fixture: "account-ultra-web-pro-response", sessionSaysUltra: false, mac: nil, channels: every, storefronts: [.usa],
                expected: .webBilledPro(link: accountPage),
                why: "proVia stripe upgrades on the web; the US storefront gets the account link, never Buy whatever appStoreSalesOpen says"),
            Row(fixture: "account-ultra-web-pro-response", sessionSaysUltra: false, mac: nil, channels: every, storefronts: notUS,
                expected: .webBilledPro(link: nil),
                why: "proVia stripe off the US storefront, or with no storefront: the line with no link"),
            Row(fixture: "account-ultra-web-pro-response", sessionSaysUltra: true, mac: nil, channels: every, storefronts: anywhere,
                expected: .nothing, why: "the session already says Ultra with no subscription row: nothing (the session check comes before the subscription rows)"),

            // Ultra billed on the web: active and cancelling.
            Row(fixture: "account-ultra-web-ultra-response", sessionSaysUltra: nil, mac: nil, channels: every, storefronts: [.usa],
                expected: .plan(place: .web, date: .renews(webRenewal), manage: .link(webManage)),
                why: "a web subscription on the US storefront: renews, Manage links to manageUrl"),
            Row(fixture: "account-ultra-web-ultra-response", sessionSaysUltra: nil, mac: nil, channels: every, storefronts: notUS,
                expected: .plan(place: .web, date: .renews(webRenewal), manage: UltraManage.none),
                why: "a web subscription off the US storefront: the dates only"),
            Row(fixture: "account-ultra-web-ultra-cancelling-response", sessionSaysUltra: nil, mac: nil, channels: every,
                storefronts: [.usa], expected: .plan(place: .web, date: .ends(webRenewal), manage: .link(webManage)),
                why: "a web subscription set to end: ends on renewsAt, Manage links on the US storefront"),
            Row(fixture: "account-ultra-web-ultra-cancelling-response", sessionSaysUltra: nil, mac: nil, channels: every,
                storefronts: notUS, expected: .plan(place: .web, date: .ends(webRenewal), manage: UltraManage.none),
                why: "a web subscription set to end, off the US storefront: ends, no link"),

            // Kept Pro: proVia other.
            Row(fixture: "account-ultra-other-pro-response", sessionSaysUltra: nil, mac: nil, channels: every, storefronts: anywhere,
                expected: .nothing, why: "proVia other is not null or app_store: no Buy and no text"),

            // The yearly plan. The web sells yearly (`yearlyPriceCents`), the app does not: monthly Buy only.
            Row(fixture: "account-ultra-yearly-offer-response", sessionSaysUltra: false, mac: nil, channels: [.appStore],
                storefronts: anywhere, expected: .buy,
                why: "appStoreSalesOpen on an App Store build: Buy; appStoreYearlyOpen is absent, so monthly only"),
            Row(fixture: "account-ultra-yearly-offer-response", sessionSaysUltra: false, mac: nil, channels: sandbox,
                storefronts: anywhere, expected: .nothing, why: "a sandbox build needs appStoreSandboxOk, false here"),
            Row(fixture: "account-ultra-yearly-offer-response", sessionSaysUltra: false, mac: nil, channels: [.unknown],
                storefronts: anywhere, expected: .nothing, why: "a build that cannot tell which it is MUST NOT show Buy"),
            Row(fixture: "account-ultra-yearly-offer-response", sessionSaysUltra: true, mac: nil, channels: every,
                storefronts: anywhere, expected: .nothing, why: "the account already has Ultra: never Buy"),

            // Ultra billed on the web, on the yearly plan: a plan like the monthly one; the app states no period.
            Row(fixture: "account-ultra-web-ultra-yearly-response", sessionSaysUltra: nil, mac: nil, channels: every,
                storefronts: [.usa], expected: .plan(place: .web, date: .renews(webYearlyRenewal), manage: .link(webManage)),
                why: "a yearly web subscription on the US storefront: renews, Manage links to manageUrl"),
            Row(fixture: "account-ultra-web-ultra-yearly-response", sessionSaysUltra: nil, mac: nil, channels: every,
                storefronts: notUS, expected: .plan(place: .web, date: .renews(webYearlyRenewal), manage: UltraManage.none),
                why: "a yearly web subscription off the US storefront: the dates only"),

            // Ultra billed by the App Store, on the yearly product: a plan, never Buy, so never yearly though the flag is true.
            Row(fixture: "account-ultra-app-store-ultra-yearly-response", sessionSaysUltra: nil, mac: false, channels: every,
                storefronts: anywhere,
                expected: .plan(place: .appStore, date: .renews(appStoreYearlyRenewal), manage: .appleSheet),
                why: "a yearly App Store subscription: the plan, Manage opens Apple's sheet; a subscriber never sees Buy or a plan choice"),
            Row(fixture: "account-ultra-app-store-ultra-yearly-response", sessionSaysUltra: nil, mac: true, channels: every,
                storefronts: anywhere,
                expected: .plan(place: .appStore, date: .renews(appStoreYearlyRenewal), manage: .link(appleManage)),
                why: "on the Mac, Manage is the manageUrl link; never Buy, never yearly"),

            // A free account the app sells yearly to: on the App Store channel only (appStoreSandboxOk false).
            Row(fixture: "account-ultra-app-yearly-open-response", sessionSaysUltra: false, mac: nil, channels: [.appStore],
                storefronts: anywhere, expected: .buy, yearly: true,
                why: "Buy on an App Store build with appStoreYearlyOpen true: the yearly plan beside the monthly"),
            Row(fixture: "account-ultra-app-yearly-open-response", sessionSaysUltra: false, mac: nil, channels: sandbox,
                storefronts: anywhere, expected: .nothing,
                why: "a sandbox build needs appStoreSandboxOk, false here: no Buy, so no yearly whatever the flag says"),
            Row(fixture: "account-ultra-app-yearly-open-response", sessionSaysUltra: false, mac: nil, channels: [.unknown],
                storefronts: anywhere, expected: .nothing, why: "a build that cannot tell which it is MUST NOT show Buy"),
            Row(fixture: "account-ultra-app-yearly-open-response", sessionSaysUltra: true, mac: nil, channels: every,
                storefronts: anywhere, expected: .nothing, why: "the account already has Ultra: never Buy"),

            // An allowlisted sandbox account with yearly open: Buy and yearly however the install is classified.
            Row(fixture: "account-ultra-sandbox-yearly-open-response", sessionSaysUltra: false, mac: nil,
                channels: [.appStore, .development, .testFlight], storefronts: anywhere, expected: .buy, yearly: true,
                why: "both flags true and appStoreYearlyOpen true: Buy with the yearly plan on App Store and sandbox builds"),
            Row(fixture: "account-ultra-sandbox-yearly-open-response", sessionSaysUltra: false, mac: nil, channels: [.unknown],
                storefronts: anywhere, expected: .nothing, why: "a build that cannot tell which it is MUST NOT show Buy"),
            Row(fixture: "account-ultra-sandbox-yearly-open-response", sessionSaysUltra: true, mac: nil, channels: every,
                storefronts: anywhere, expected: .nothing, why: "the account already has Ultra: never Buy"),

            // Pro billed by the App Store, yearly open: the upgrade on either plan.
            Row(fixture: "account-ultra-app-store-pro-yearly-open-response", sessionSaysUltra: false, mac: nil, channels: [.appStore],
                storefronts: anywhere, expected: .buy, yearly: true,
                why: "proVia app_store may buy on an App Store build, and appStoreYearlyOpen offers the yearly plan too"),
            Row(fixture: "account-ultra-app-store-pro-yearly-open-response", sessionSaysUltra: false, mac: nil, channels: sandbox,
                storefronts: anywhere, expected: .nothing, why: "a sandbox build needs appStoreSandboxOk, false here"),
            Row(fixture: "account-ultra-app-store-pro-yearly-open-response", sessionSaysUltra: false, mac: nil, channels: [.unknown],
                storefronts: anywhere, expected: .nothing, why: "a build that cannot tell which it is MUST NOT show Buy"),
            Row(fixture: "account-ultra-app-store-pro-yearly-open-response", sessionSaysUltra: true, mac: nil, channels: every,
                storefronts: anywhere, expected: .nothing, why: "the account already has Ultra: never Buy"),
        ]

        var covered: [String: Int] = [:]
        var checked = 0
        for row in rows {
            let decoded = try await decodeThroughClient(row.fixture)
            for session in row.sessionSaysUltra.map({ [$0] }) ?? [false, true] {
                for mac in row.mac.map({ [$0] }) ?? [false, true] {
                    for channel in row.channels {
                        for storefront in row.storefronts {
                            covered["\(row.fixture)|\(session)|\(mac)|\(channel)|\(storefront)", default: 0] += 1
                            var input = UltraOfferPolicy.Input(
                                hasActiveAccount: true, offer: decoded.offer, sessionSaysUltra: session, channel: channel,
                                isMac: mac, storefrontIsUS: UltraOfferPolicy.isUSStorefront(storefront.code), priceLoaded: true,
                                purchaseInFlight: nil)
                            let got = UltraOfferPolicy.resolve(input)
                            let label = "\(row.fixture), session ultra \(session), \(mac ? "Mac" : "iPhone"), \(channel), storefront \(storefront.code ?? "none")"
                            XCTAssertTrue(same(got, row.expected), "\(label): got \(got), expected \(row.expected): \(row.why)")

                            // The yearly plan, from the state just resolved; never without the yearly price.
                            XCTAssertEqual(UltraOfferPolicy.offersYearly(state: got, offer: decoded.offer, yearlyPriceLoaded: true),
                                           row.yearly, "\(label): offersYearly: \(row.why)")
                            XCTAssertFalse(UltraOfferPolicy.offersYearly(state: got, offer: decoded.offer, yearlyPriceLoaded: false),
                                           "\(label): no yearly price loaded, never yearly")

                            // Buy also needs the price: without it no fixture ever offers Buy.
                            input.priceLoaded = false
                            if row.expected == .buy {
                                XCTAssertEqual(UltraOfferPolicy.resolve(input), .nothing, "\(label), price not loaded: no Buy")
                            }
                            checked += 1
                        }
                    }
                }
            }
        }

        // Every combination exactly once: no row overlaps another, and none is left out.
        let combinations = Self.fixtureNames.count * 2 * 2 * BuildChannel.allCases.count * Storefront.allCases.count
        XCTAssertEqual(covered.filter { $0.value > 1 }.keys.sorted(), [], "combinations two rows claim")
        XCTAssertEqual(covered.count, combinations, "combinations the table covers")
        XCTAssertEqual(checked, combinations, "combinations checked")
        XCTAssertEqual(Set(rows.map(\.fixture)), Set(Self.fixtureNames), "every fixture has rows")
    }

    // MARK: - 3. The vendored files are the server's

    /// The test bundle (not the source tree, which `ServerFixtures.data` falls back to) carries exactly the nineteen
    /// `account-ultra-*-response.json` files of `GET /account/ultra`, each with a `.provenance.json` naming the server's folder, these
    /// bytes' SHA-256 and byte count, and full commit hashes. A twentieth fixture vendored later fails the count until it is added
    /// above. The `account-ultra-history-*` answers are another route's (`DELETE /account/ultra/history`); `UltraHistoryPurgeTests`
    /// decodes them.
    func test_theVendoredFixtures_matchTheProvenance() throws {
        let bundle = Bundle(for: AccountUltraFixtureTests.self)
        let vendored = (bundle.urls(forResourcesWithExtension: "json", subdirectory: nil) ?? [])
            .map(\.lastPathComponent)
            .filter { $0.hasPrefix("account-ultra-") && !$0.hasPrefix("account-ultra-history-") && $0.hasSuffix("-response.json") }

        XCTAssertEqual(vendored.count, 19, "account-ultra fixtures in the test bundle: \(vendored.sorted())")
        XCTAssertEqual(Set(vendored), Set(Self.fixtureNames.map { "\($0).json" }), "the bundle's account-ultra fixtures")

        for file in vendored.sorted() {
            let name = (file as NSString).deletingPathExtension
            let bytes = try Data(contentsOf: XCTUnwrap(bundle.url(forResource: name, withExtension: "json")))
            let recordURL = try XCTUnwrap(bundle.url(forResource: "\(name).provenance", withExtension: "json"),
                                          "\(file) has no provenance record in the test bundle")
            let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: recordURL)) as? [String: Any],
                                       "\(name).provenance.json is not an object")
            XCTAssertEqual(record["fixture"] as? String, file, "\(file): the record's fixture")
            let source = try XCTUnwrap(record["source"] as? String, "\(file): the record's source")
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            XCTAssertTrue(source.contains("yourpods-pro origin/main docs/sync-contract/fixtures/\(file) at "), "\(file): source path")
            XCTAssertTrue(source.contains("sha256 \(hash), \(bytes.count) bytes"),
                          "\(file): the bundle's bytes (sha256 \(hash), \(bytes.count) bytes) are not the ones the record names")
            for key in ["server_main_commit_checked", "server_commit_that_last_changed_the_fixture", "server_commit_that_added_the_fixture"] {
                let commit = record[key] as? String ?? ""
                XCTAssertTrue(commit.count == 40 && commit.allSatisfy(\.isHexDigit), "\(file): \(key) is a full commit hash, got \(commit)")
            }
        }
    }

    // MARK: - 4. The fields the app must not read stay unread

    /// The names in `text` that start one of `webOnlyFields` at an identifier boundary (case-sensitive): `keptProUntil` and
    /// `trialEndsAt` match, `appStoreSalesOpen` does not.
    private static func webOnlyNames(in text: String) -> [String] {
        webOnlyFields.filter { field in
            text.range(of: "(?<![A-Za-z0-9_])\(field)", options: .regularExpression) != nil
        }
    }

    /// A fixture that carries all nine web-only fields decodes to a model that holds none of them, and the model's source never
    /// names one. The server's contract does not require the app to read any of
    /// them.
    func test_theDecoder_ignoresTheFieldsItMustNotRead() async throws {
        // The scanner itself, on planted text, so a broken pattern cannot pass the real file.
        for field in Self.webOnlyFields {
            XCTAssertEqual(Self.webOnlyNames(in: "    let \(field): String?"), [field], "the scanner misses a planted `\(field)`")
        }
        XCTAssertEqual(Self.webOnlyNames(in: "let trialEndsAt: Date?"), ["trial"], "a name that starts with a banned field")
        XCTAssertEqual(Self.webOnlyNames(in: "case appStoreSalesOpen, appStoreSandboxOk, proVia"), [], "appStoreSalesOpen is allowed")

        // The fixture carries every one of them, so the checks below are not vacuous.
        let decoded = try await decodeThroughClient("account-ultra-web-ultra-yearly-response")
        let subscriptionBody = decoded.body["subscription"] as? [String: Any] ?? [:]
        for field in Self.webOnlyFields {
            XCTAssertTrue(decoded.body[field] != nil || subscriptionBody[field] != nil,
                          "account-ultra-web-ultra-yearly-response.json carries `\(field)`")
        }

        // The decoded model holds none of them.
        let subscription = try XCTUnwrap(decoded.offer.subscription, "the fixture's subscription")
        let labels = Mirror(reflecting: decoded.offer).children.compactMap(\.label)
            + Mirror(reflecting: subscription).children.compactMap(\.label)
        XCTAssertTrue(labels.contains("appStoreSalesOpen") && labels.contains("renewsAt"), "reflected the model's fields: \(labels)")
        for label in labels {
            XCTAssertEqual(Self.webOnlyNames(in: label), [], "AccountUltraOffer holds `\(label)`")
        }

        // Nor does the model's source name one.
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Models/Ultra/AccountUltraOffer.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        XCTAssertTrue(text.contains("struct AccountUltraOffer"), "scanned the wrong file: \(source.path)")
        XCTAssertEqual(Self.webOnlyNames(in: text), [], "AccountUltraOffer.swift names a web-only field")
    }
}

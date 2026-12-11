import XCTest
@testable import YourPods

/// Pro's price and trial for someone with no YourPods account: StoreKit only, the early-adopter product
/// until the early-adopter cutoff, a trial line only when the store offers a free trial this Apple account may take.
@MainActor
final class ProOfferPolicyTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var appStore: FakeAppStoreClient!
    private var store: EntitlementStore!

    private let early = ProOfferPolicy.earlyAdopterProductID
    private let standard = ProOfferPolicy.standardProductID
    private let freeWeek = ProductIntroOffer(unit: .week, value: 1, isFreeTrial: true, isEligible: true)

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "ProOfferPolicyTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        appStore = FakeAppStoreClient()
        store = EntitlementStore(defaults: defaults, appStore: appStore, channel: .testFlight, build: "26.10.0(9)")
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        store = nil
        appStore = nil
        defaults = nil
        try await super.tearDown()
    }

    // MARK: - Policy

    func test_productIDs_areExact() {
        XCTAssertEqual(ProOfferPolicy.standardProductID, "com.asecretcompany.yourpods.pro.yearly")
        // The id App Store Connect and RevenueCat's `early_adopter` offering actually sell.
        XCTAssertEqual(ProOfferPolicy.earlyAdopterProductID, "com.asecretcompany.yourpods.pro.early")
    }

    /// The public source carries a placeholder cutoff (the Unix epoch); the official build sets the real one.
    func test_earlyAdopterCardCutoff_isThePublicPlaceholder() {
        XCTAssertEqual(ProOfferPolicy.earlyAdopterCardCutoff, Date(timeIntervalSince1970: 0))
        XCTAssertEqual(ProOfferPolicy.cardProductID(now: Date()), standard, "the placeholder is in the past: the standard product")
    }

    func test_cardProductID_table() {
        let cutoff = ProOfferPolicy.earlyAdopterCardCutoff
        let cases: [(now: Date, expected: String)] = [
            (cutoff.addingTimeInterval(-86_400 * 60), early),
            (cutoff.addingTimeInterval(-1), early),
            (cutoff, standard), // EDGE: the cutoff instant itself is past the window
            (cutoff.addingTimeInterval(1), standard),
        ]
        for c in cases {
            XCTAssertEqual(ProOfferPolicy.cardProductID(now: c.now), c.expected, "now=\(c.now.ISO8601Format())")
        }
    }

    // MARK: - proCardOffer

    func test_proCardOffer_beforeTheCutoff_readsTheEarlyProduct_withItsFreeWeek() async {
        appStore.state.withLock {
            $0.prices = [early: "$2.00", standard: "$3.00"]
            $0.introOffers = [early: freeWeek, standard: freeWeek]
        }
        let offer = await store.proCardOffer(now: ProOfferPolicy.earlyAdopterCardCutoff.addingTimeInterval(-60))
        XCTAssertEqual(offer, ProCardOffer(price: "$2.00", isEarlyAdopterPrice: true, trial: freeWeek))
        XCTAssertEqual(appStore.state.withLock { $0.introOfferRequests }, [early])
    }

    func test_proCardOffer_afterTheCutoff_readsTheStandardProduct() async {
        appStore.state.withLock {
            $0.prices = [early: "$2.00", standard: "$3.00"]
            $0.introOffers = [standard: freeWeek]
        }
        let offer = await store.proCardOffer(now: ProOfferPolicy.earlyAdopterCardCutoff)
        XCTAssertEqual(offer, ProCardOffer(price: "$3.00", isEarlyAdopterPrice: false, trial: freeWeek))
    }

    func test_proCardOffer_showsTheTrial_onlyWhenFreeAndEligible() async {
        let cases: [(offer: ProductIntroOffer?, shown: Bool)] = [
            (freeWeek, true),
            (ProductIntroOffer(unit: .week, value: 1, isFreeTrial: true, isEligible: false), false),
            (ProductIntroOffer(unit: .month, value: 1, isFreeTrial: false, isEligible: true), false),
            (nil, false),
        ]
        for c in cases {
            appStore.state.withLock {
                $0.prices = [standard: "$3.00"]
                $0.introOffers = c.offer.map { [standard: $0] } ?? [:]
            }
            let offer = await store.proCardOffer(now: ProOfferPolicy.earlyAdopterCardCutoff)
            XCTAssertEqual(offer?.trial != nil, c.shown, "offer=\(String(describing: c.offer))")
        }
    }

    func test_EDGE_proCardOffer_isNil_withoutAPrice() async {
        appStore.state.withLock { $0.introOffers = [early: freeWeek, standard: freeWeek] }
        let offer = await store.proCardOffer(now: ProOfferPolicy.earlyAdopterCardCutoff.addingTimeInterval(-60))
        XCTAssertNil(offer, "no price means no Pro line at all, and so no Try It Free")
    }

    func test_proTrial_readsTheRequestedProduct() async {
        appStore.state.withLock { $0.introOffers = ["rc.package.product": freeWeek] }
        let trial = await store.proTrial(productID: "rc.package.product")
        XCTAssertEqual(trial, freeWeek)
    }

    // MARK: - Duration wording

    func test_localizedDuration_saysAWeekInDays() {
        XCTAssertTrue(freeWeek.localizedDuration.contains("7"), freeWeek.localizedDuration)
        let month = ProductIntroOffer(unit: .month, value: 1, isFreeTrial: true, isEligible: true)
        XCTAssertTrue(month.localizedDuration.contains("1"), month.localizedDuration)
    }
}

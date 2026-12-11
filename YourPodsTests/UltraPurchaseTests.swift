@_spi(Internal) import RevenueCat
import XCTest
@testable import YourPods

/// `SubscriptionManager`'s purchase and restore of the dedicated `ultra` offering, against `RevenueCatSessionFake`.
///
/// The Ultra product also carries RevenueCat's `pro`, so a Pro account buys it too: `purchaseUltra()` never returns early on
/// `isPro`. The package is chosen by exact product id, never `availablePackages.first`. A RevenueCat `ultra` entitlement never
/// turns Ultra on: only `/auth/session` does.
@MainActor
final class UltraPurchaseTests: XCTestCase {
    private final class AuthState {
        var uid: String?
        init(_ uid: String? = nil) { self.uid = uid }
    }

    private static let pro = "pro_yearly"
    private static let ultra = UltraPurchasePolicy.productID
    private static let yearly = UltraPurchasePolicy.yearlyProductID

    /// An exact Decimal price: float literals pass through Double and are inexact.
    private static func cents(_ value: Int) -> Decimal { Decimal(value) / 100 }

    /// Each product's App Store price in these offerings: Ultra $1.00 a month or $8.50 a year, anything else $3.00.
    private static func price(of productID: String) -> (value: Decimal, display: String) {
        switch productID {
        case ultra: (cents(100), "$1.00")
        case yearly: (cents(850), "$8.50")
        default: (cents(300), "$3.00")
        }
    }

    /// Offerings built the way `RevenueCatSessionFake.offerings(productID:)` builds one, from `TestStoreProduct` packages.
    private static func offerings(_ list: [(id: String, productIDs: [String])]) -> Offerings {
        let all = list.map { entry in
            let packages = entry.productIDs.enumerated().map { index, productID in
                let price = price(of: productID)
                let product = TestStoreProduct(localizedTitle: productID, price: price.value, currencyCode: "USD",
                    localizedPriceString: price.display, productIdentifier: productID,
                    productType: .autoRenewableSubscription, localizedDescription: productID,
                    locale: Locale(identifier: "en_US")).toStoreProduct()
                return Package(identifier: "$rc_custom_\(index)", packageType: .custom, storeProduct: product,
                    presentedOfferingContext: PresentedOfferingContext(offeringIdentifier: entry.id), webCheckoutUrl: nil)
            }
            return Offering(identifier: entry.id, serverDescription: "fixture", availablePackages: packages, webCheckoutUrl: nil)
        }
        return Offerings.preview(offerings: all, currentOfferingID: "default")
    }

    /// RevenueCat answers Pro in `default` and Ultra in its own `ultra` offering.
    private static func standard() -> Offerings { offerings([("default", [pro]), ("ultra", [ultra])]) }

    private static func session(isPro: Bool, ultra: Bool) throws -> ProSessionResponse {
        let json = #"{"user": {"id": "u1", "email": "a@b.com", "firebaseUid": "userA"}, "accountTier": "\#(isPro ? "pro" : "sync")", "isPro": \#(isPro), "ultra": \#(ultra)}"#
        return try JSONDecoder().decode(ProSessionResponse.self, from: Data(json.utf8))
    }

    /// A customer snapshot with these entitlements active (all on the Ultra product, as RevenueCat would grant them).
    private static func info(entitlements ids: [String]) -> CustomerInfo {
        let entitlements = Dictionary(uniqueKeysWithValues: ids.map { id in
            (id, EntitlementInfo(identifier: id, isActive: true, willRenew: true, periodType: .normal, store: .appStore,
                productIdentifier: ultra, isSandbox: true, ownershipType: .purchased))
        })
        return CustomerInfo(entitlements: EntitlementInfos(entitlements: entitlements),
            requestDate: Date(timeIntervalSince1970: 1_800_000_000), firstSeen: Date(timeIntervalSince1970: 1_700_000_000),
            originalAppUserId: "userA")
    }

    private func manager(_ fake: RevenueCatSessionFake, auth: AuthState) -> SubscriptionManager {
        SubscriptionManager(configureClient: { _ in fake }, currentFirebaseUID: { auth.uid })
    }

    /// A signed-in account whose identity transition, and so its offerings fetch, has finished.
    private func signedIn(_ offerings: Offerings, auth: AuthState = AuthState("userA")) async -> (SubscriptionManager, RevenueCatSessionFake) {
        let fake = RevenueCatSessionFake(identity: "userA", originalID: "userA")
        fake.setOfferings(offerings)
        let m = manager(fake, auth: auth)
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await m.waitForPendingIdentityTransitionForTesting()
        return (m, fake)
    }

    private func purchases(_ fake: RevenueCatSessionFake) -> [String] { fake.callLog.filter { $0.hasPrefix("purchase(") } }

    // MARK: - Choosing the package

    /// Each plan's package by its exact product id, never the other plan's and never by position. The plan-less overload is the
    /// monthly one, as before the yearly plan.
    func test_packageIndex_table() {
        let rows: [(productIDs: [String], plan: UltraPlan, expected: Int?)] = [
            ([], .monthly, nil),
            ([], .yearly, nil),
            ([Self.pro], .monthly, nil),
            ([Self.pro], .yearly, nil),
            ([Self.ultra], .monthly, 0),
            ([Self.ultra], .yearly, nil),
            ([Self.yearly], .yearly, 0),
            ([Self.yearly], .monthly, nil),
            ([Self.pro, Self.ultra], .monthly, 1),
            ([Self.yearly, Self.ultra], .monthly, 1),
            ([Self.yearly, Self.ultra], .yearly, 0),
            ([Self.pro, Self.ultra, Self.yearly], .yearly, 2),
        ]
        for row in rows {
            XCTAssertEqual(UltraPurchasePolicy.packageIndex(productIDs: row.productIDs, plan: row.plan), row.expected,
                           "\(row.plan) in \(row.productIDs)")
            if row.plan == .monthly {
                XCTAssertEqual(UltraPurchasePolicy.packageIndex(productIDs: row.productIDs), row.expected,
                               "the plan-less overload is monthly: \(row.productIDs)")
            }
        }
    }

    // MARK: - The yearly price

    /// Whole percent saved by the yearly plan against twelve monthly payments, from the two App Store prices: rounded down (never
    /// overstated), nil when nothing is saved or a price is missing.
    func test_yearlySavingPercent_table() throws {
        func price(_ text: String) throws -> Decimal { try XCTUnwrap(Decimal(string: text), text) }
        let rows: [(why: String, monthly: String, yearly: String, expected: Int?)] = [
            ("1 − 8.50 / 12.00 = 29.17%", "1.00", "8.50", 29),
            ("a second pair: 1 − 9.00 / 13.20 = 31.82%", "1.10", "9.00", 31),
            ("an exact 25%", "10", "90", 25),
            ("under one percent saves nothing worth saying", "1.00", "11.95", nil),
            ("yearly equals twelve months", "1.00", "12.00", nil),
            ("yearly costs more than twelve months", "1.00", "13.00", nil),
            ("a zero monthly price", "0", "8.50", nil),
            ("a zero yearly price", "1.00", "0", nil),
            ("a negative price", "-1.00", "8.50", nil),
        ]
        for row in rows {
            let percent = UltraYearlyPrice.savingPercent(monthly: try price(row.monthly), yearly: try price(row.yearly))
            XCTAssertEqual(percent, row.expected, row.why)
        }
    }

    /// The yearly price is offered only when both Ultra packages resolve from the `ultra` offering by exact id; the monthly price
    /// (`ultraDisplayPrice`, the Buy rule's `priceLoaded`) stays the monthly package's whatever order the offering lists them in.
    func test_ultraYearlyPrice_table() async {
        let rows: [(why: String, offerings: Offerings, monthly: String?, expected: UltraYearlyPrice?)] = [
            ("both plans, yearly listed first", Self.offerings([("default", [Self.pro]), ("ultra", [Self.yearly, Self.ultra])]),
             "$1.00", UltraYearlyPrice(display: "$8.50", savingPercent: 29)),
            ("monthly only", Self.standard(), "$1.00", nil),
            ("yearly only", Self.offerings([("default", [Self.pro]), ("ultra", [Self.yearly])]), nil, nil),
            ("both only inside default", Self.offerings([("default", [Self.pro, Self.yearly, Self.ultra])]), nil, nil),
        ]
        for row in rows {
            let (m, _) = await signedIn(row.offerings)
            XCTAssertEqual(m.ultraDisplayPrice, row.monthly, row.why)
            XCTAssertEqual(m.ultraYearlyPrice, row.expected, row.why)
        }
    }

    // MARK: - Purchase

    func test_purchaseUltra_usesTheSharedPurchasePath() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appending(path: "YourPods/YourPods/Services/SubscriptionManager.swift"),
                                encoding: .utf8)
        let purchase = try XCTUnwrap(source.range(of: "func purchaseUltra("))
        let restore = try XCTUnwrap(source[purchase.upperBound...].range(of: "func restoreUltra()"))
        let path = source[purchase.upperBound..<restore.lowerBound]
        XCTAssertTrue(path.contains("purchase(package: package, in: context)"))
        XCTAssertFalse(path.contains("#if os(macOS)"), "macOS must reach the authenticated RevenueCat purchase")
    }

    /// A Pro account is who buys Ultra most: no early return on `isPro`. The `ultra` offering lists a Pro package first, so
    /// buying `.first` would sell the wrong product.
    func test_purchaseUltra_buysTheUltraPackage_whenAlreadyPro() async throws {
        let (m, fake) = await signedIn(Self.offerings([("default", [Self.pro]), ("ultra", [Self.pro, Self.ultra])]))
        m.applyServerSession(try Self.session(isPro: true, ultra: false))
        XCTAssertTrue(m.isPro, "precondition: the account is Pro")
        XCTAssertEqual(m.ultraDisplayPrice, "$1.00", "the price is the Ultra package's, not the offering's first")

        let outcome = await m.purchaseUltra()

        XCTAssertEqual(outcome, .purchased)
        XCTAssertEqual(purchases(fake), ["purchase(\(Self.ultra))"])
        XCTAssertFalse(m.isPurchasing)
    }

    /// The `ultra` offering lists yearly before monthly here: each plan buys its own package, chosen by exact product id, never by
    /// position. The plan-less call is monthly, as every caller before the yearly plan expects.
    func test_purchaseUltra_buysTheYearlyPackage_byExactID() async throws {
        typealias Buy = @MainActor (SubscriptionManager) async -> UltraPurchaseOutcome
        let rows: [(why: String, buy: Buy, bought: String)] = [
            ("yearly", { await $0.purchaseUltra(plan: .yearly) }, Self.yearly),
            ("monthly", { await $0.purchaseUltra(plan: .monthly) }, Self.ultra),
            ("no plan named", { await $0.purchaseUltra() }, Self.ultra),
        ]
        for row in rows {
            let (m, fake) = await signedIn(Self.offerings([("default", [Self.pro]), ("ultra", [Self.yearly, Self.ultra])]))

            let outcome = await row.buy(m)

            XCTAssertEqual(outcome, .purchased, row.why)
            XCTAssertEqual(purchases(fake), ["purchase(\(row.bought))"], row.why)
            XCTAssertFalse(m.isPurchasing, row.why)
            XCTAssertFalse(m.ultraAdvisory, "\(row.why): only /auth/session turns Ultra on")
        }
    }

    /// Yearly is bought only from the `ultra` offering's yearly package: never the monthly one in its place, never one in `default`.
    func test_purchaseUltra_yearly_isUnavailable_whenTheOfferingLacksIt() async throws {
        let rows: [(why: String, offerings: Offerings)] = [
            ("an ultra offering with monthly only", Self.standard()),
            ("yearly only inside default", Self.offerings([("default", [Self.pro, Self.yearly]), ("ultra", [Self.ultra])])),
            ("no ultra offering", Self.offerings([("default", [Self.pro])])),
        ]
        for row in rows {
            let (m, fake) = await signedIn(row.offerings)

            let outcome = await m.purchaseUltra(plan: .yearly)

            XCTAssertEqual(outcome, .unavailable, row.why)
            XCTAssertEqual(purchases(fake), [], row.why)
            XCTAssertFalse(m.isPurchasing, row.why)
        }
    }

    func test_purchaseUltra_unavailable_table() async throws {
        typealias Setup = @MainActor (SubscriptionManager, AuthState) async throws -> Void
        let rows: [(why: String, offerings: Offerings, priceLoaded: Bool, after: Setup)] = [
            ("no ultra offering", Self.offerings([("default", [Self.pro])]), false, { _, _ in }),
            ("an ultra offering without the Ultra product", Self.offerings([("default", [Self.pro]), ("ultra", [Self.pro])]),
             false, { _, _ in }),
            ("the Ultra product only inside default", Self.offerings([("default", [Self.pro, Self.ultra])]), false, { _, _ in }),
            ("the session already says Ultra", Self.standard(), true, { m, _ in
                m.applyServerSession(try Self.session(isPro: true, ultra: true))
                XCTAssertTrue(m.ultraAdvisory, "precondition: the session says Ultra")
            }),
            ("signed out", Self.standard(), false, { m, auth in
                auth.uid = nil
                m.signOut()
                await m.waitForPendingIdentityTransitionForTesting()
                XCTAssertNil(m.ultraOffering, "sign-out clears the ultra offering with the current one")
            }),
        ]
        for row in rows {
            let auth = AuthState("userA")
            let (m, fake) = await signedIn(row.offerings, auth: auth)
            try await row.after(m, auth)
            XCTAssertEqual(m.ultraDisplayPrice != nil, row.priceLoaded, row.why)

            let outcome = await m.purchaseUltra()

            XCTAssertEqual(outcome, .unavailable, row.why)
            XCTAssertEqual(purchases(fake), [], row.why)
        }

        let idleFake = RevenueCatSessionFake(identity: "userA")
        let idle = manager(idleFake, auth: AuthState("userA"))
        let idleOutcome = await idle.purchaseUltra()
        XCTAssertEqual(idleOutcome, .unavailable, "RevenueCat never configured")
        XCTAssertEqual(idleFake.callLog, [], "an unconfigured manager touches no SDK")
    }

    /// Error names checked against the pinned purchases-ios 5.95.0. `purchaseBelongsToOtherUser` is about web purchase
    /// tokens, not App Store receipts, so it is not the other-account case.
    func test_purchaseUltra_errorMapping_table() async throws {
        let rows: [(why: String, error: Error?, userCancelled: Bool, expected: UltraPurchaseOutcome)] = [
            ("the result says userCancelled", nil, true, .cancelled),
            ("purchaseCancelledError", ErrorCode.purchaseCancelledError, false, .cancelled),
            ("paymentPendingError (Ask to Buy)", ErrorCode.paymentPendingError, false, .pending),
            ("receiptAlreadyInUseError", ErrorCode.receiptAlreadyInUseError, false, .otherAccount),
            ("receiptInUseByOtherSubscriberError", ErrorCode.receiptInUseByOtherSubscriberError, false, .otherAccount),
            ("purchaseBelongsToOtherUser (a web token)", ErrorCode.purchaseBelongsToOtherUser, false, .failed),
            ("another RevenueCat error", ErrorCode.networkError, false, .failed),
            ("a non-RevenueCat error", RevenueCatSessionFake.Failure.expected, false, .failed),
        ]
        for row in rows {
            let (m, fake) = await signedIn(Self.standard())
            fake.endPurchases(throwing: row.error, userCancelled: row.userCancelled)

            let outcome = await m.purchaseUltra()

            XCTAssertEqual(outcome, row.expected, row.why)
            XCTAssertEqual(purchases(fake), ["purchase(\(Self.ultra))"], row.why)
            XCTAssertFalse(m.isPurchasing, row.why)
            XCTAssertFalse(m.ultraAdvisory, row.why)
        }
    }

    /// EDGE: the account changed while the App Store sheet was up. RevenueCat's result is discarded (`staleSession`) and the
    /// listener may have been charged, so this is `.failed` (a message), never `.unavailable` (silence).
    func test_purchaseUltra_identityChangedDuringPurchase_isFailed() async throws {
        let (m, fake) = await signedIn(Self.standard())
        let gate = RevenueCatCallGate()
        fake.holdPurchase(gate)
        let purchase = Task { await m.purchaseUltra() }
        // Time-bounded: a purchaseUltra that never reaches the SDK must fail here, not hang on the gate.
        let entered = expectation(description: "the purchase reached the SDK")
        Task { await gate.waitUntilEntered(); entered.fulfill() }
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(purchases(fake), ["purchase(\(Self.ultra))"], "the purchase reached the SDK and is held there")
        fake.setIdentity("someone-else")
        await gate.release()

        let outcome = await purchase.value

        XCTAssertEqual(outcome, .failed)
        XCTAssertFalse(m.isPurchasing)
    }

    /// EDGE: the caller's task is cancelled while the App Store sheet is up. The SDK still completes, and charges; the check
    /// after it throws `CancellationError`. That is `.failed` (a message), never `.cancelled`, which reads as a dismissed sheet.
    func test_purchaseUltra_cancelledWhileTheSheetIsUp_isNeverReportedAsCancelled() async throws {
        let (m, fake) = await signedIn(Self.standard())
        let gate = RevenueCatCallGate()
        fake.holdPurchase(gate)
        let purchase = Task { await m.purchaseUltra() }
        let entered = expectation(description: "the purchase reached the SDK")
        Task { await gate.waitUntilEntered(); entered.fulfill() }
        await fulfillment(of: [entered], timeout: 5)
        purchase.cancel()
        await gate.release()

        let outcome = await purchase.value

        XCTAssertEqual(purchases(fake), ["purchase(\(Self.ultra))"], "the SDK purchase ran: the listener may have been charged")
        XCTAssertEqual(outcome, .failed)
        XCTAssertFalse(m.isPurchasing)
    }

    /// EDGE: cancelled before the SDK purchase call, while waiting on a held identity transition. Nothing was charged, so
    /// this stays `.cancelled`: only a cancellation after the SDK call is `.failed`.
    func test_purchaseUltra_cancelledBeforeTheSDKCall_isCancelled() async throws {
        let fake = RevenueCatSessionFake(identity: "userA", originalID: "userA")
        fake.setOfferings(Self.standard())
        let m = manager(fake, auth: AuthState("userA"))
        let gate = RevenueCatCallGate()
        fake.holdOfferings(gate)
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await gate.waitUntilEntered()
        let started = expectation(description: "purchaseUltra waits for the held identity transition")
        let purchase = Task {
            started.fulfill()
            return await m.purchaseUltra()
        }
        await fulfillment(of: [started], timeout: 2)
        purchase.cancel()

        let outcome = await purchase.value
        await gate.release()
        await m.waitForPendingIdentityTransitionForTesting()

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(purchases(fake), [])
    }

    /// EDGE: the session says Ultra while the purchase waits on a held identity transition. The check after the wait
    /// refuses it, as `purchasePro()` re-checks `isPro` there; the offer has loaded by then, so nothing else would.
    func test_purchaseUltra_rechecksTheSessionAfterAHeldIdentityTransition() async throws {
        let fake = RevenueCatSessionFake(identity: "userA", originalID: "userA")
        fake.setOfferings(Self.standard())
        let m = manager(fake, auth: AuthState("userA"))
        let gate = RevenueCatCallGate()
        fake.holdOfferings(gate)
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await gate.waitUntilEntered()
        let started = expectation(description: "purchaseUltra waits for the held identity transition")
        let purchase = Task {
            started.fulfill()
            return await m.purchaseUltra()
        }
        await fulfillment(of: [started], timeout: 2)
        m.applyServerSession(try Self.session(isPro: true, ultra: true))
        await gate.release()

        let outcome = await purchase.value

        XCTAssertEqual(outcome, .unavailable)
        XCTAssertNotNil(m.ultraDisplayPrice, "precondition: the offer loaded, so only the session's Ultra refuses")
        XCTAssertEqual(purchases(fake), [])
    }

    /// EDGE: RevenueCat's snapshot shows the `ultra` entitlement once the held identity transition applies it: the listener has already
    /// paid, and the server has not said Ultra yet. The check after the wait refuses a second charge, beside the session's re-check; the
    /// offer has loaded and the session says no Ultra, so only RevenueCat's entitlement refuses. It still never turns Ultra on.
    func test_purchaseUltra_refusesWhileRevenueCatShowsUltra_afterAHeldIdentityTransition() async throws {
        let fake = RevenueCatSessionFake(identity: "userA", originalID: "userA")
        fake.setOfferings(Self.standard())
        let m = manager(fake, auth: AuthState("userA"))
        let gate = RevenueCatCallGate()
        fake.holdOfferings(gate)
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await gate.waitUntilEntered()
        let started = expectation(description: "purchaseUltra waits for the held identity transition")
        let purchase = Task {
            started.fulfill()
            return await m.purchaseUltra()
        }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertFalse(m.rcHasUltraEntitlement, "precondition: not paid when the purchase began")
        fake.setSnapshot(Self.info(entitlements: ["pro", "ultra"]))
        await gate.release()

        let outcome = await purchase.value

        XCTAssertTrue(m.rcHasUltraEntitlement, "precondition: the transition applied RevenueCat's snapshot")
        XCTAssertNotNil(m.ultraDisplayPrice, "precondition: the offer loaded")
        XCTAssertFalse(m.ultraAdvisory, "precondition: the session does not say Ultra, and RevenueCat never makes it")
        XCTAssertEqual(outcome, .unavailable)
        XCTAssertEqual(purchases(fake), [], "no SDK purchase call")
    }

    /// The Ultra product carries RevenueCat's `pro` and `ultra`. The purchase raises Pro as a Pro purchase does, and never Ultra.
    func test_purchase_neverRaisesUltra() async throws {
        let (m, fake) = await signedIn(Self.standard())
        XCTAssertFalse(m.rcIsPro, "precondition: no RevenueCat Pro before the purchase")
        fake.setSnapshot(Self.info(entitlements: ["pro", "ultra"]))
        var advisories: [Bool] = []
        m.onUltraAdvisoryChanged = { isUltra, _ in advisories.append(isUltra) }

        let outcome = await m.purchaseUltra()
        let restored = await m.restoreUltra()

        XCTAssertEqual(outcome, .purchased)
        XCTAssertEqual(restored, .purchased)
        XCTAssertTrue(m.rcIsPro, "the purchase's snapshot raises Pro exactly as a Pro purchase does")
        XCTAssertTrue(m.rcHasUltraEntitlement, "RevenueCat's ultra is exposed, to show 'being confirmed' and nothing more")
        XCTAssertFalse(m.ultraAdvisory, "a RevenueCat ultra entitlement never turns Ultra on: only /auth/session does")
        XCTAssertEqual(advisories, [], "nor does it report an Ultra answer")
    }

    // MARK: - The Ultra offering, retried once

    private func offeringsCalls(_ fake: RevenueCatSessionFake) -> Int { fake.callLog.filter { $0 == "offerings" }.count }

    /// The `ultra` offering missed the launch fetch: one more fetch loads it, and sets only the Ultra offering, so an early-adopter
    /// account keeps the Pro offering the server chose for it (the retry does not know that choice). Once loaded, nothing more is fetched.
    func test_retryUltraOfferingIfMissing_loadsIt_andLeavesTheProOfferingAlone() async throws {
        let fake = RevenueCatSessionFake(identity: "userA", originalID: "userA")
        fake.setOfferings(Self.offerings([("default", [Self.pro]), ("early_adopter", ["pro_early"])]))
        let m = manager(fake, auth: AuthState("userA"))
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: true)
        await m.waitForPendingIdentityTransitionForTesting()
        XCTAssertNil(m.ultraDisplayPrice, "precondition: the launch fetch had no Ultra offering")
        XCTAssertEqual(m.currentOffering?.identifier, "early_adopter", "precondition")
        let launchFetches = offeringsCalls(fake)

        fake.setOfferings(Self.offerings([("default", [Self.pro]), ("early_adopter", ["pro_early"]), ("ultra", [Self.ultra])]))
        await m.retryUltraOfferingIfMissing()
        XCTAssertEqual(offeringsCalls(fake), launchFetches + 1, "one more fetch")
        XCTAssertEqual(m.ultraDisplayPrice, "$1.00")
        XCTAssertEqual(m.currentOffering?.identifier, "early_adopter", "the Pro offering is the server's choice, untouched")

        await m.retryUltraOfferingIfMissing()
        XCTAssertEqual(offeringsCalls(fake), launchFetches + 1, "loaded: nothing more")
    }

    /// At most once per launch per account, even when the retry did not help; another account gets its own.
    func test_retryUltraOfferingIfMissing_isOncePerAccount() async throws {
        let auth = AuthState("userA")
        let (m, fake) = await signedIn(Self.offerings([("default", [Self.pro])]), auth: auth)
        let launchFetches = offeringsCalls(fake)
        await m.retryUltraOfferingIfMissing()
        await m.retryUltraOfferingIfMissing()
        XCTAssertEqual(offeringsCalls(fake), launchFetches + 1, "once, though the offering is still missing")
        XCTAssertNil(m.ultraDisplayPrice)

        auth.uid = "userB"
        m.identify(firebaseUID: "userB", earlyAdopterPricingEligible: false)
        await m.waitForPendingIdentityTransitionForTesting()
        let switchFetches = offeringsCalls(fake)
        await m.retryUltraOfferingIfMissing()
        await m.retryUltraOfferingIfMissing()
        XCTAssertEqual(offeringsCalls(fake), switchFetches + 1, "account B's own once")
    }

    /// The retry waits for RevenueCat's identity to settle for a signed-in account, and a call that cannot send a fetch does not use the
    /// account's once: not configured, signed out, or the launch transition (and its own fetch) still running.
    func test_retryUltraOfferingIfMissing_sendsNothingUntilTheIdentityIsSettled() async throws {
        let idle = RevenueCatSessionFake(identity: "userA")
        await manager(idle, auth: AuthState("userA")).retryUltraOfferingIfMissing()
        XCTAssertEqual(idle.callLog, [], "never configured: no SDK call")

        let auth = AuthState("userA")
        let (signedOut, signedOutFake) = await signedIn(Self.offerings([("default", [Self.pro])]), auth: auth)
        auth.uid = nil
        signedOut.signOut()
        await signedOut.waitForPendingIdentityTransitionForTesting()
        let before = offeringsCalls(signedOutFake)
        await signedOut.retryUltraOfferingIfMissing()
        XCTAssertEqual(offeringsCalls(signedOutFake), before, "signed out: nothing fetched")

        let fake = RevenueCatSessionFake(identity: "userA", originalID: "userA")
        fake.setOfferings(Self.offerings([("default", [Self.pro])]))
        let m = manager(fake, auth: AuthState("userA"))
        let gate = RevenueCatCallGate()
        fake.holdOfferings(gate)
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await gate.waitUntilEntered()
        await m.retryUltraOfferingIfMissing()
        XCTAssertEqual(offeringsCalls(fake), 1, "the launch fetch alone, while it runs")
        await gate.release()
        await m.waitForPendingIdentityTransitionForTesting()
        fake.setOfferings(Self.standard())
        await m.retryUltraOfferingIfMissing()
        XCTAssertEqual(offeringsCalls(fake), 2, "the account's once was not used by the call that could not send")
        XCTAssertEqual(m.ultraDisplayPrice, "$1.00")
    }

    // MARK: - RevenueCat's ultra entitlement: "being confirmed", never Ultra

    /// Every path that applies a validated snapshot exposes RevenueCat's `ultra` entitlement, and none of them turns Ultra on. The identity
    /// transition at launch is what survives a relaunch: no purchase in this process, the snapshot alone.
    func test_rcUltraEntitlement_isExposed_butNeverTurnsUltraOn() async throws {
        typealias Path = @MainActor (SubscriptionManager) async -> Void
        let paid = Self.info(entitlements: ["pro", "ultra"])
        let rows: [(name: String, atLaunch: Bool, path: Path)] = [
            ("the launch identity transition", true, { _ in }),
            ("a purchase", false, { _ = await $0.purchaseUltra() }),
            ("a restore", false, { _ = await $0.restoreUltra() }),
            ("the delegate's push", false, { await $0.handleRevenueCatUpdate(paid) }),
        ]
        for row in rows {
            let fake = RevenueCatSessionFake(identity: "userA", originalID: "userA")
            fake.setOfferings(Self.standard())
            if row.atLaunch { fake.setSnapshot(paid) }
            let m = manager(fake, auth: AuthState("userA"))
            var advisories: [Bool] = []
            m.onUltraAdvisoryChanged = { isUltra, _ in advisories.append(isUltra) }
            m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
            await m.waitForPendingIdentityTransitionForTesting()
            if !row.atLaunch {
                XCTAssertFalse(m.rcHasUltraEntitlement, "\(row.name): precondition, not paid yet")
                fake.setSnapshot(paid)
            }

            await row.path(m)

            XCTAssertTrue(m.rcHasUltraEntitlement, row.name)
            XCTAssertFalse(m.ultraAdvisory, "\(row.name): only /auth/session turns Ultra on")
            XCTAssertEqual(advisories, [], "\(row.name): nor is an Ultra answer reported")
            XCTAssertTrue(m.rcIsPro, "\(row.name): Pro as before")
        }

        // A snapshot with Pro alone is not Ultra.
        let fake = RevenueCatSessionFake(identity: "userA", originalID: "userA")
        fake.setOfferings(Self.standard())
        fake.setSnapshot(Self.info(entitlements: ["pro"]))
        let m = manager(fake, auth: AuthState("userA"))
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await m.waitForPendingIdentityTransitionForTesting()
        XCTAssertTrue(m.rcIsPro)
        XCTAssertFalse(m.rcHasUltraEntitlement)
    }

    /// The entitlement belongs to the signed-in account's snapshot: it is cleared, with the Ultra offering, on sign-out and the moment
    /// another account is asked for, before any answer about that account arrives.
    func test_rcUltraEntitlement_isClearedOnSignOutAndAccountSwitch() async throws {
        let rows = ["sign-out", "another account"]
        for row in rows {
            let auth = AuthState("userA")
            let fake = RevenueCatSessionFake(identity: "userA", originalID: "userA")
            fake.setOfferings(Self.standard())
            fake.setSnapshot(Self.info(entitlements: ["pro", "ultra"]))
            let m = manager(fake, auth: auth)
            m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
            await m.waitForPendingIdentityTransitionForTesting()
            XCTAssertTrue(m.rcHasUltraEntitlement, "\(row): precondition")

            fake.setSnapshot(Self.info(entitlements: []))
            if row == "sign-out" {
                auth.uid = nil
                m.signOut()
            } else {
                auth.uid = "userB"
                m.identify(firebaseUID: "userB", earlyAdopterPricingEligible: false)
            }
            XCTAssertFalse(m.rcHasUltraEntitlement, "\(row): cleared at once")
            XCTAssertNil(m.ultraOffering, "\(row): with the Ultra offering")
            await m.waitForPendingIdentityTransitionForTesting()
            XCTAssertFalse(m.rcHasUltraEntitlement, "\(row): and stays cleared")
        }
    }

    /// The source rule behind the tests above: `ultraAdvisory` is assigned only the server's answer or `false`, so no RevenueCat
    /// signal (`rcHasUltraEntitlement` included) can reach it.
    func test_ultraAdvisory_isAssignedOnlyTheSessionsAnswerOrFalse() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Services/SubscriptionManager.swift")
        let code = String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8)))
        let assignment = try NSRegularExpression(pattern: #"\bultraAdvisory\s*=(?!=)\s*([^\n]*)"#)
        let values = assignment.matches(in: code, range: NSRange(code.startIndex..., in: code)).compactMap {
            Range($0.range(at: 1), in: code).map { code[$0].trimmingCharacters(in: .whitespaces) }
        }
        XCTAssertEqual(Set(values), ["false", "session.isUltra"], "\(values)")
        XCTAssertEqual(values.count, 3, "sign-out, the session and the 402 revoke: \(values)")
        let rc = try NSRegularExpression(pattern: #"\brcHasUltraEntitlement\s*=(?!=)\s*([^\n]*)"#)
        let rcValues = rc.matches(in: code, range: NSRange(code.startIndex..., in: code)).compactMap {
            Range($0.range(at: 1), in: code).map { code[$0].trimmingCharacters(in: .whitespaces) }
        }
        XCTAssertEqual(Set(rcValues), ["false", "customerInfo.entitlements[UltraPurchasePolicy.entitlementID]?.isActive == true"],
                       "set from the validated snapshot, else cleared: \(rcValues)")
    }

    /// A misconfigured dashboard that puts either Ultra product first in the current offering must not sell it as Pro.
    func test_purchasePro_refusesTheUltraProduct() async throws {
        for ultraID in [Self.ultra, Self.yearly] {
            let (m, fake) = await signedIn(Self.offerings([("default", [ultraID, Self.pro])]))
            XCTAssertFalse(m.isPro, "precondition: purchasePro returns early for a Pro account")
            do {
                try await m.purchasePro()
                XCTFail("purchasePro must refuse \(ultraID)")
            } catch {
                if case SubscriptionError.noProductAvailable = error {} else {
                    XCTFail("\(ultraID): expected .noProductAvailable, got \(error)")
                }
            }
            XCTAssertEqual(purchases(fake), [], ultraID)
        }
    }

    // MARK: - Restore

    func test_restoreUltra_errorMapping_table() async throws {
        let rows: [(why: String, error: Error?, expected: UltraPurchaseOutcome)] = [
            ("the restore completes", nil, .purchased),
            ("purchaseCancelledError", ErrorCode.purchaseCancelledError, .cancelled),
            ("receiptAlreadyInUseError", ErrorCode.receiptAlreadyInUseError, .otherAccount),
            ("receiptInUseByOtherSubscriberError", ErrorCode.receiptInUseByOtherSubscriberError, .otherAccount),
            ("another RevenueCat error", ErrorCode.networkError, .failed),
            ("a non-RevenueCat error", RevenueCatSessionFake.Failure.expected, .failed),
        ]
        for row in rows {
            let (m, fake) = await signedIn(Self.standard())
            fake.endRestores(throwing: row.error)

            let outcome = await m.restoreUltra()

            XCTAssertEqual(outcome, row.expected, row.why)
            XCTAssertEqual(fake.callLog.filter { $0 == "restore" }, ["restore"], row.why)
            XCTAssertFalse(m.ultraAdvisory, row.why)
        }

        let idleFake = RevenueCatSessionFake(identity: "userA")
        let idleOutcome = await manager(idleFake, auth: AuthState("userA")).restoreUltra()
        XCTAssertEqual(idleOutcome, .unavailable, "RevenueCat never configured")

        let auth = AuthState("userA")
        let (m, fake) = await signedIn(Self.standard(), auth: auth)
        auth.uid = nil
        m.signOut()
        await m.waitForPendingIdentityTransitionForTesting()
        let signedOutOutcome = await m.restoreUltra()
        XCTAssertEqual(signedOutOutcome, .unavailable, "signed out")
        XCTAssertFalse(fake.callLog.contains("restore"), "signed out: no SDK restore")
    }
}

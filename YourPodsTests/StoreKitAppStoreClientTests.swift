import StoreKitTest
import XCTest
@testable import YourPods

/// The live seam against Xcode's local StoreKit, through `SKTestSession`. The scripted fake covers the
/// store's rules. This class only proves the live client maps StoreKit correctly.
@MainActor
final class StoreKitAppStoreClientTests: XCTestCase {

    private var session: SKTestSession!
    private let client = StoreKitAppStoreClient()

    override func setUp() async throws {
        try await super.setUp()
        // SKTestSession needs an iOS 27 runtime: on iOS 26.x simulators storekitd refuses the session
        // ("not installed for development"). XCTSkip reports these tests as skipped, never as passed,
        // and the branch gate runs this class on an iOS 27 simulator.
        try XCTSkipUnless(ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)),
            "SKTestSession needs an iOS 27 simulator runtime")
        // A purchase stuck behind a system dialog must fail the test, not wedge the run.
        executionTimeAllowance = 90
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "YourPods", withExtension: "storekit"),
                                "YourPods.storekit is not in the test bundle")
        session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
    }

    override func tearDown() async throws {
        session?.clearTransactions()
        session = nil
        try await super.tearDown()
    }

    func test_price_isLoaded() async {
        let price = await client.displayPrice(productID: SyncUnlockPolicy.syncUnlockProductID)
        XCTAssertNotNil(price)
    }

    func test_EDGE_unknownProduct_isUnavailable_notAThrow() async {
        let outcome = await client.purchase(productID: "com.yourpods.does.not.exist")
        XCTAssertEqual(outcome, .unavailable)
        let price = await client.displayPrice(productID: "com.yourpods.does.not.exist")
        XCTAssertNil(price)
    }

    // MARK: - Storefront

    /// The config's `_storefront` is `USA`; the test does not set `session.storefront`, so this reads the file.
    func test_storefrontCountryCode_readsTheConfig() async {
        let code = await client.storefrontCountryCode()
        XCTAssertEqual(code, "USA")
    }

    // MARK: - Pro (price and trial only; RevenueCat sells it)

    func test_proProducts_havePrices_andA3DayTrialForANewSubscriber() async {
        for productID in [ProOfferPolicy.standardProductID, ProOfferPolicy.earlyAdopterProductID] {
            let price = await client.displayPrice(productID: productID)
            XCTAssertNotNil(price, productID)
            let offer = await client.introOffer(productID: productID)
            XCTAssertEqual(offer, ProductIntroOffer(unit: .day, value: 3, isFreeTrial: true, isEligible: true), productID)
        }
    }

    func test_EDGE_introOffer_isNil_forANonSubscription_andAnUnknownProduct() async {
        let sync = await client.introOffer(productID: SyncUnlockPolicy.syncUnlockProductID)
        XCTAssertNil(sync)
        let unknown = await client.introOffer(productID: "com.yourpods.does.not.exist")
        XCTAssertNil(unknown)
    }

    func test_purchase_thenCurrentUnlocks_thenRefund_isRevoked() async throws {
        let outcome = await client.purchase(productID: SyncUnlockPolicy.syncUnlockProductID)
        guard case .purchased(let unlock) = outcome else { return XCTFail("expected purchased, got \(outcome)") }
        XCTAssertEqual(unlock.productID, SyncUnlockPolicy.syncUnlockProductID)
        XCTAssertEqual(unlock.environment, .xcode)
        XCTAssertFalse(unlock.isRevoked)
        XCTAssertFalse(unlock.jws.isEmpty)

        let owned = await client.currentUnlocks()
        XCTAssertEqual(owned.map(\.productID), [SyncUnlockPolicy.syncUnlockProductID])

        try session.refundTransaction(identifier: UInt(unlock.transactionID))
        // StoreKit reports a refund to `latest(for:)` and to `currentEntitlements` a moment after the
        // refund call returns, so each read is polled until it settles rather than read once.
        let latestRevoked = await eventually {
            await client.latestUnlock(productID: SyncUnlockPolicy.syncUnlockProductID)?.isRevoked == true
        }
        XCTAssertTrue(latestRevoked, "latest(for:) never reported the refund")
        let entitlementsEmptied = await eventually { await client.currentUnlocks().isEmpty }
        XCTAssertTrue(entitlementsEmptied, "currentEntitlements still held the refunded unlock")
    }

    func test_unownedPurchaseAndLatestRequests_areRejected() async {
        for productID in ["com.yourpods.mac.unlock", "com.yourpods.pro.yearly", "unknown"] {
            let outcome = await client.purchase(productID: productID)
            XCTAssertEqual(outcome, .unavailable, productID)
            let latest = await client.latestUnlock(productID: productID)
            XCTAssertNil(latest, productID)
        }
    }

    /// Characterizes recovery from Apple's current/latest records after another observer has
    /// acknowledged delivery. It does not certify RevenueCat backend responses or listener ordering.
    func test_externallyFinishedSync_recoversCurrentLatestAndProof_withoutUpdates_thenRefunds() async throws {
        let transaction = try await session.buyProduct(identifier: SyncUnlockPolicy.syncUnlockProductID)
        await transaction.finish()
        let reader = StoreKitAppStoreClient()
        let suite = "test.entitlements.finished-native.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = EntitlementStore(defaults: defaults, appStore: reader, channel: .development)
        await store.runLaunchChecks()
        // Local StoreKit may publish current entitlements after buyProduct/finish returns, just as
        // it publishes refunds asynchronously. Reconcile current evidence without an update listener.
        let recovered = await eventually {
            await store.refreshPurchases()
            return store.syncUnlocked
        }
        XCTAssertTrue(recovered, "a finished Sync non-consumable remains a current entitlement")
        XCTAssertFalse(store.macUnlocked)
        let current = await reader.currentUnlocks()
        let held = try XCTUnwrap(current.first { $0.productID == "com.yourpods.sync.unlock" })
        XCTAssertEqual(held.transactionID, transaction.id)
        XCTAssertFalse(held.jws.isEmpty)
        let latest = await reader.latestUnlock(productID: SyncUnlockPolicy.syncUnlockProductID)
        XCTAssertEqual(latest?.transactionID, transaction.id)
        XCTAssertFalse(try XCTUnwrap(latest).jws.isEmpty)
        let proof = await store.currentSyncUnlockProof()
        XCTAssertEqual(proof?.transactionID, transaction.id)
        XCTAssertFalse(try XCTUnwrap(proof).jws.isEmpty)

        try session.refundTransaction(identifier: UInt(transaction.id))
        let latestRevoked = await eventually {
            await reader.latestUnlock(productID: SyncUnlockPolicy.syncUnlockProductID)?.isRevoked == true
        }
        XCTAssertTrue(latestRevoked)
        let revoked = await eventually {
            await store.refreshPurchases()
            return !store.syncUnlocked
        }
        XCTAssertTrue(revoked, "matching latest refund must reconcile without a transaction listener")
        let refundedProof = await store.currentSyncUnlockProof()
        XCTAssertNil(refundedProof)
    }

    // MARK: - Helpers

    /// Polls `condition` until it holds or five seconds pass. Polling the condition, never sleeping.
    /// Polls until `condition` holds or the deadline passes. The deadline is generous because local
    /// StoreKit publishes entitlement changes from `storekitd`. Under a full Smoke run that daemon has
    /// published a finished purchase after more than 5 s: four failures at 5.02 s, each passing in
    /// isolation. `executionTimeAllowance` (90 s) still bounds a wedged test.
    private func eventually(_ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(30)
        repeat {
            if await condition() { return true }
            await Task.yield()
        } while Date() < deadline
        return false
    }
}

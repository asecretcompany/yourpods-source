import XCTest
@testable import YourPods

@MainActor
final class EntitlementStoreAppleFlowTests: XCTestCase {

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var appStore: FakeAppStoreClient!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "test.entitlements.apple.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        appStore = FakeAppStoreClient()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        appStore = nil
        try await super.tearDown()
    }

    private func makeStore(_ channel: BuildChannel = .appStore, build: String = "26.10.0(3)") -> EntitlementStore {
        EntitlementStore(defaults: defaults, appStore: appStore, channel: channel, build: build)
    }

    private let before = SyncUnlockPolicy.goFreeCutoff.addingTimeInterval(-86_400)
    private let after = SyncUnlockPolicy.goFreeCutoff.addingTimeInterval(86_400)

    // MARK: - The App Store check

    func test_check_table() async {
        let cases: [(check: AppPurchaseCheck, expected: PurchaseCheckOutcome, unlocked: Bool)] = [
            (.verified(environment: .production, originalPurchaseDate: before, jws: "a"), .preFreeBuyer, true),
            (.verified(environment: .production, originalPurchaseDate: after, jws: "a"), .notABuyer, false),
            // TestFlight always reports 2013-08-01; the sandbox never counts as a purchase.
            (.verified(environment: .sandbox, originalPurchaseDate: before, jws: "a"), .notApplicable, false),
            (.verified(environment: .xcode, originalPurchaseDate: before, jws: "a"), .notApplicable, false),
            (.unverified, .unknown, false),
            (.failed("offline"), .unknown, false),
        ]
        for c in cases {
            let suite = "test.entitlements.check.\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }
            appStore.state.withLock { $0.appPurchase = c.check }
            let store = EntitlementStore(defaults: d, appStore: appStore, channel: .appStore)
            let outcome = await store.checkAppStorePurchase()
            XCTAssertEqual(outcome, c.expected, "\(c.check)")
            XCTAssertEqual(store.syncUnlocked, c.unlocked, "\(c.check)")
        }
    }

    func test_check_onceVerified_neverAsksAgain() async {
        appStore.state.withLock { $0.appPurchase = .verified(environment: .production, originalPurchaseDate: before, jws: "a") }
        let store = makeStore()
        _ = await store.checkAppStorePurchase()
        appStore.state.withLock { $0.appPurchase = .failed("offline") }
        let second = await store.checkAppStorePurchase()
        XCTAssertEqual(second, .preFreeBuyer)
        XCTAssertEqual(appStore.state.withLock { $0.checkCount }, 1)
    }

    func test_check_failure_neverRemovesATestFlightFirstLaunchRecord() async {
        let tf = EntitlementStore(defaults: defaults, appStore: appStore, channel: .testFlight)
        tf.recordFirstLaunch(hasSyncProfile: true)
        let store = makeStore(.appStore)   // the same device, now on the App Store build
        appStore.state.withLock { $0.appPurchase = .failed("offline") }
        _ = await store.checkAppStorePurchase()
        XCTAssertTrue(store.syncUnlocked, "a failed check never locks")
    }

    func test_check_verifiedNotABuyer_removesATestFlightFirstLaunchRecord_only() async {
        let tf = EntitlementStore(defaults: defaults, appStore: appStore, channel: .testFlight)
        tf.recordFirstLaunch(hasSyncProfile: true)
        let store = makeStore(.appStore)
        appStore.state.withLock { $0.appPurchase = .verified(environment: .production, originalPurchaseDate: after, jws: "a") }
        _ = await store.checkAppStorePurchase()
        XCTAssertNil(store.records.syncProfileAtFirstLaunch)
        XCTAssertFalse(store.syncUnlocked)
    }

    func test_check_verifiedNotABuyer_keepsAnAppStoreFirstLaunchRecord() async {
        let store = makeStore(.appStore)
        store.recordFirstLaunch(hasSyncProfile: true)
        appStore.state.withLock { $0.appPurchase = .verified(environment: .production, originalPurchaseDate: after, jws: "a") }
        _ = await store.checkAppStorePurchase()
        XCTAssertEqual(store.records.syncProfileAtFirstLaunch, .appStore, "an App Store build's record is never removed")
        XCTAssertTrue(store.syncUnlocked)
    }

    func test_check_recordsTheVerifiedEnvironment() async {
        appStore.state.withLock { $0.appPurchase = .verified(environment: .sandbox, originalPurchaseDate: before, jws: "a") }
        let store = makeStore(.unknown)
        _ = await store.checkAppStorePurchase()
        XCTAssertEqual(store.channel, .testFlight)
    }

    // MARK: - The check a screen runs before sync is chosen

    /// A store build (or one whose channel is not known yet) asks Apple; TestFlight and Xcode builds never do, because the
    /// purchase date means nothing there.
    func test_checkInStoreBuild_asksApple_onlyWhereTheChannelIsAStoreOrUnknown() async {
        let cases: [(channel: BuildChannel, asks: Bool, outcome: PurchaseCheckOutcome)] = [
            (.appStore, true, .preFreeBuyer),
            (.unknown, true, .preFreeBuyer),
            (.testFlight, false, .notApplicable),
            (.development, false, .notApplicable),
        ]
        for c in cases {
            let suite = "test.entitlements.storebuild.\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }
            let fake = FakeAppStoreClient()
            fake.state.withLock { $0.appPurchase = .verified(environment: .production, originalPurchaseDate: before, jws: "a") }
            let store = EntitlementStore(defaults: d, appStore: fake, channel: c.channel)
            let outcome = await store.checkAppStorePurchaseInStoreBuild()
            XCTAssertEqual(outcome, c.outcome, "\(c.channel)")
            XCTAssertEqual(fake.state.withLock { $0.checkCount }, c.asks ? 1 : 0, "\(c.channel)")
            XCTAssertEqual(store.syncUnlocked, c.asks, "\(c.channel): only an answered check unlocks")
        }
    }

    // MARK: - Launch checks

    func test_launchChecks_askAppleOnlyForANonStoreFirstLaunchRecordInAStoreBuild() async {
        let cases: [(origin: BuildChannel?, channel: BuildChannel, asks: Bool)] = [
            (nil, .appStore, false),            // a Vault user's launch contacts nobody
            (.appStore, .appStore, false),
            (.testFlight, .appStore, true),
            (.testFlight, .testFlight, false),
            (.unknown, .unknown, true),         // the Mac in Release
            (.development, .development, false),
        ]
        for c in cases {
            let suite = "test.entitlements.launch.\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }
            let fake = FakeAppStoreClient()
            if let origin = c.origin {
                EntitlementStore(defaults: d, appStore: fake, channel: origin).recordFirstLaunch(hasSyncProfile: true)
            }
            let store = EntitlementStore(defaults: d, appStore: fake, channel: c.channel)
            await store.runLaunchChecks()
            XCTAssertEqual(fake.state.withLock { $0.checkCount } > 0, c.asks, "origin=\(String(describing: c.origin)) channel=\(c.channel)")
        }
    }

    /// A held unlock that is not production-signed, on a channel this build has not settled, is re-checked at
    /// launch: a Mac sandbox unlock must not keep counting in a new Mac App Store binary.
    func test_launchChecks_askAppleToSettleAnUnknownChannel_forAHeldNonProductionUnlock() async {
        let cases: [(unlock: StoreEnvironment?, settledIn: String?, asks: Bool)] = [
            (.sandbox, nil, true),            // never settled
            (.sandbox, "26.10.0(3)", true),   // settled by an earlier binary
            (.xcode, "26.10.0(3)", true),
            (.production, "26.10.0(3)", false),
            (nil, "26.10.0(3)", false),       // EDGE: a Mac Vault user's launch contacts nobody
            (.sandbox, "26.10.0(4)", false),  // settled by this binary
        ]
        for c in cases {
            let suite = "test.entitlements.settle.\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }
            let fake = FakeAppStoreClient()
            fake.state.withLock { $0.appPurchase = .verified(environment: .production, originalPurchaseDate: after, jws: "a") }
            let earlier = EntitlementStore(defaults: d, appStore: fake, channel: .unknown, build: c.settledIn ?? "26.10.0(2)")
            if let env = c.unlock { earlier.record(.syncUnlock(environment: env)) }
            if c.settledIn != nil { earlier.recordVerifiedEnvironment(.sandbox) }

            let store = EntitlementStore(defaults: d, appStore: fake, channel: .unknown, build: "26.10.0(4)")
            await store.runLaunchChecks()
            XCTAssertEqual(fake.state.withLock { $0.checkCount }, c.asks ? 1 : 0,
                           "unlock=\(String(describing: c.unlock)) settledIn=\(String(describing: c.settledIn))")
        }
    }

    func test_launchChecks_inANewMacBinary_settleTheChannel_andStopCountingASandboxUnlock() async {
        let earlier = makeStore(.unknown, build: "26.10.0(3)")
        earlier.record(.syncUnlock(environment: .sandbox))
        earlier.recordVerifiedEnvironment(.sandbox)
        appStore.state.withLock { $0.appPurchase = .verified(environment: .production, originalPurchaseDate: after, jws: "a") }

        let store = makeStore(.unknown, build: "26.10.0(4)")
        XCTAssertTrue(store.syncUnlocked, "counts until the new binary is re-checked")
        await store.runLaunchChecks()
        XCTAssertEqual(appStore.state.withLock { $0.checkCount }, 1, "Apple is asked once")
        XCTAssertEqual(store.channel, .appStore)
        XCTAssertFalse(store.syncUnlocked)
    }

    func test_launchChecks_askAppleOnce_whenBothReasonsApply() async {
        let earlier = makeStore(.unknown, build: "26.10.0(3)")
        earlier.recordFirstLaunch(hasSyncProfile: true)     // a non-store first-launch record
        earlier.record(.syncUnlock(environment: .sandbox))   // and a held non-production unlock
        appStore.state.withLock { $0.appPurchase = .verified(environment: .production, originalPurchaseDate: after, jws: "a") }

        await makeStore(.unknown, build: "26.10.0(4)").runLaunchChecks()
        XCTAssertEqual(appStore.state.withLock { $0.checkCount }, 1)
    }

    // MARK: - Purchases

    func test_refresh_addsWhatStoreKitHolds() async {
        appStore.state.withLock { $0.current = [.syncUnlock()] }
        let store = makeStore()
        await store.refreshPurchases()
        XCTAssertEqual(store.status, .unlocked)
    }

    func test_revocation_EDGE_absenceFromStoreKitIsNotARevocation() async {
        let store = makeStore()
        store.record(.syncUnlock(id: 5, originalID: 5))
        appStore.state.withLock { $0.current = []; $0.latest = [:] }   // offline or not yet loaded
        await store.refreshPurchases()
        XCTAssertTrue(store.syncUnlocked, "only an explicit revocation removes a purchase")
    }

    func test_revocation_seenAtLaunch_removesThePurchase() async {
        let store = makeStore()
        store.record(.syncUnlock(id: 5, originalID: 5))
        appStore.state.withLock {
            $0.current = []
            $0.latest = [SyncUnlockPolicy.syncUnlockProductID: .syncUnlock(id: 6, originalID: 5, revoked: true)]
        }
        await store.refreshPurchases()
        XCTAssertFalse(store.syncUnlocked)
    }

    func test_listener_appliesUpdates() async {
        let store = makeStore()
        store.startTransactionListener()
        appStore.emit(.syncUnlock())
        await waitUntil { store.syncUnlocked }
        appStore.emit(.syncUnlock(id: 101, originalID: 100, revoked: true))
        await waitUntil { !store.syncUnlocked }
    }

    func test_buy_purchased_unlocks() async {
        appStore.state.withLock { $0.purchaseOutcome = .purchased(.syncUnlock()) }
        let store = makeStore()
        let outcome = await store.buySyncUnlock()
        XCTAssertEqual(outcome, .purchased(.syncUnlock()))
        XCTAssertTrue(store.syncUnlocked)
    }

    func test_buy_otherOutcomes_leaveItLocked() async {
        for outcome in [UnlockPurchaseOutcome.pending, .cancelled, .unavailable, .failed("x")] {
            appStore.state.withLock { $0.purchaseOutcome = outcome }
            let store = makeStore()
            let result = await store.buySyncUnlock()
            XCTAssertEqual(result, outcome)
            XCTAssertFalse(store.syncUnlocked, "\(outcome)")
        }
    }

    func test_restore_appliesTheRefreshedCheck_andTheHeldPurchases() async {
        appStore.state.withLock {
            $0.restoreResult = .verified(environment: .production, originalPurchaseDate: after, jws: "a")
            $0.current = [.syncUnlock()]
        }
        let store = makeStore()
        let outcome = await store.restorePurchases()
        XCTAssertEqual(outcome, .notABuyer)
        XCTAssertTrue(store.syncUnlocked)
        XCTAssertEqual(appStore.state.withLock { $0.restoreCount }, 1)
    }

    func test_price_comesFromTheStore() async {
        appStore.state.withLock { $0.price = "0,50 €" }
        let price = await makeStore().syncUnlockPrice()
        XCTAssertEqual(price, "0,50 €")
    }

    func test_legacyMacRecord_isNeverQueriedOrUsedToPromptAtLaunch() async throws {
        var legacy = EntitlementRecords()
        legacy.unlocks["com.yourpods.mac.unlock"] = UnlockRecord(environment: .sandbox, transactionID: 7, originalTransactionID: 7)
        defaults.set(try JSONEncoder().encode(legacy), forKey: EntitlementStore.recordsKey)
        let store = makeStore(.unknown)
        await store.runLaunchChecks()
        XCTAssertEqual(appStore.state.withLock { $0.latestRequests }, [], "the custom client must not reconcile legacy Mac rows")
        XCTAssertEqual(appStore.state.withLock { $0.checkCount }, 0, "a legacy Mac row cannot trigger an Apple paid-app query")
        XCTAssertEqual(store.records, legacy)
        XCTAssertFalse(store.macUnlocked)
        XCTAssertFalse(store.syncUnlocked)
    }

    func test_noUpdate_currentSyncRecoversAccessAndProof_andOfflineReloadKeepsLicense() async {
        let owned = OwnedUnlock.syncUnlock(id: 501, originalID: 500)
        appStore.state.withLock { $0.current = [owned] }
        let store = makeStore()
        var notifications = 0
        store.onSyncAccessChanged = { notifications += 1 }
        await store.runLaunchChecks()
        let proof = await store.currentSyncUnlockProof()
        XCTAssertEqual(proof, owned)
        XCTAssertEqual(proof?.jws, "jws-501")
        XCTAssertTrue(store.syncUnlocked)
        XCTAssertFalse(store.macUnlocked)
        await store.refreshPurchases()
        store.record(owned)
        XCTAssertEqual(notifications, 1, "repeat domain recording does not duplicate effects")
        appStore.state.withLock { $0.current = []; $0.latest = [:] }
        let offline = makeStore()
        await offline.refreshPurchases()
        XCTAssertTrue(offline.syncUnlocked, "unknown/unverified/error reads collapse to empty and preserve the cache")
        XCTAssertEqual(offline.records.unlocks, store.records.unlocks)
        let offlineProof = await offline.currentSyncUnlockProof()
        XCTAssertNil(offlineProof, "cached metadata is access, not a fabricated signed proof")
    }

    func test_pendingPurchase_reconcilesVerifiedCurrentSync_withoutAnUpdate() async {
        appStore.state.withLock { $0.purchaseOutcome = .pending }
        let store = makeStore()
        let pending = await store.buySyncUnlock()
        XCTAssertEqual(pending, .pending)
        XCTAssertFalse(store.syncUnlocked)
        appStore.state.withLock { $0.current = [.syncUnlock(id: 601, originalID: 600)] }
        await store.refreshPurchases()
        XCTAssertTrue(store.syncUnlocked)
        XCTAssertFalse(store.macUnlocked)
        let proof = await store.currentSyncUnlockProof()
        XCTAssertEqual(proof?.jws, "jws-601")
    }

    func test_activeLatestWithoutCurrentOrCache_doesNotNewlyGrantOrInventProof() async {
        appStore.state.withLock {
            $0.current = []
            $0.latest = ["com.yourpods.sync.unlock": .syncUnlock()]
        }
        let store = makeStore()
        await store.refreshPurchases()
        XCTAssertFalse(store.syncUnlocked)
        XCTAssertTrue(store.records.unlocks.isEmpty)
        let proof = await store.currentSyncUnlockProof()
        XCTAssertNil(proof)
    }

    func test_noUpdate_latestRefundRemovesOnlyMatchingSync_andPreservesMacAndProAuthority() async {
        let store = makeStore()
        store.record(.syncUnlock(id: 5, originalID: 5))
        let mac = MacUnlockGrant.macUnlock()
        store.recordMacGrant(mac)
        store.recordAccountLocked(account: "account@example.com")
        let accountVerdicts = store.records.accountVerdicts
        store.isPro = { true }
        appStore.state.withLock {
            $0.current = []
            $0.latest = ["com.yourpods.sync.unlock": .syncUnlock(id: 9, originalID: 9, revoked: true)]
        }
        await store.refreshPurchases()
        XCTAssertNotNil(store.records.unlocks["com.yourpods.sync.unlock"], "an unrelated refund cannot remove this purchase")
        appStore.state.withLock {
            $0.latest = ["com.yourpods.sync.unlock": .syncUnlock(id: 6, originalID: 5, revoked: true)]
        }
        await store.refreshPurchases()
        XCTAssertNil(store.records.unlocks["com.yourpods.sync.unlock"])
        XCTAssertEqual(store.records.macRevenueCatGrant, mac)
        XCTAssertEqual(store.records.accountVerdicts, accountVerdicts)
        XCTAssertTrue(store.macUnlocked)
        XCTAssertEqual(store.status, .includedWithPro)
        store.isPro = { false }
        XCTAssertFalse(store.syncUnlocked)
        XCTAssertTrue(store.macUnlocked)
    }

    // MARK: - Helpers

    private func waitUntil(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("condition never became true", file: file, line: line)
    }
}

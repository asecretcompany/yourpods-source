import XCTest
import StoreKit
import StoreKitTest
@_spi(Internal) import RevenueCat
@testable import YourPods

@MainActor
final class MacUnlockRevenueCatTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var apple: FakeAppStoreClient!
    private var store: EntitlementStore!
    private var session: MacPurchaseSessionFake!
    private var reader: MacRefundFake!
    private var service: MacUnlockPurchaseService!
    private var localStore: SKTestSession!

    override func setUp() async throws {
        suite = "test.mac.purchase.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        apple = FakeAppStoreClient()
        store = EntitlementStore(defaults: defaults, appStore: apple, channel: .development)
        session = MacPurchaseSessionFake()
        reader = MacRefundFake()
        service = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
    }
    override func tearDown() async throws {
        service.stop()
        localStore?.clearTransactions()
        localStore = nil
        defaults.removePersistentDomain(forName: suite)
        service = nil; store = nil; defaults = nil
    }
    private func nativeOfferings(named: String = "mac_unlock", sku: String = "com.yourpods.mac.unlock",
                                 packageID: String = "$rc_lifetime", type: PackageType = .lifetime) async throws -> Offerings {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "YourPods", withExtension: "storekit"))
        localStore = try SKTestSession(contentsOf: url)
        localStore.resetToDefaultState(); localStore.clearTransactions(); localStore.disableDialogs = true
        let products = try await Product.products(for: [sku])
        let product = try XCTUnwrap(products.first)
        let package = Package(identifier: packageID, packageType: type, storeProduct: StoreProduct(sk2Product: product),
            presentedOfferingContext: PresentedOfferingContext(offeringIdentifier: named), webCheckoutUrl: nil)
        let offering = Offering(identifier: named, serverDescription: "test", availablePackages: [package], webCheckoutUrl: nil)
        return Offerings.preview(offerings: [offering], currentOfferingID: named)
    }

    func test_nativeUnknownVaultRestoreSettlesOnlyFreshVerifiedAppEvidence() async {
        let afterCutoff = SyncUnlockPolicy.goFreeCutoff.addingTimeInterval(1)
        for (answer, sandbox, expectedChannel, expectedAccess) in [
            (AppPurchaseCheck.verified(environment: .sandbox, originalPurchaseDate: afterCutoff, jws: "sandbox-app"), true, BuildChannel.testFlight, true),
            (.verified(environment: .production, originalPurchaseDate: afterCutoff, jws: "production-app"), false, .appStore, true),
            (.verified(environment: .production, originalPurchaseDate: afterCutoff, jws: "production-app"), true, .appStore, false),
            (.unverified, true, .unknown, false), (.failed("offline"), true, .unknown, false),
            (.failed("offline"), false, .unknown, true)
        ] {
            defaults.removePersistentDomain(forName: suite)
            service.stop()
            store = EntitlementStore(defaults: defaults, appStore: apple, channel: .unknown, build: "native-release-new")
            apple.state.withLock { $0.appPurchase = answer; $0.checkCount = 0 }
            session.snapshot = MacPurchaseSessionFake.info(sandbox: sandbox)
            service = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
            let result = await service.restoreMacUnlock()
            XCTAssertEqual(result, expectedAccess ? .restored : .noPurchase)
            XCTAssertEqual(store.channel, expectedChannel)
            XCTAssertEqual(store.macUnlocked, expectedAccess)
            XCTAssertFalse(store.syncUnlocked, "fresh Vault has no independent Sync authority")
            XCTAssertEqual(apple.state.withLock { $0.checkCount }, 1, "actual native Mac restore must check fresh app evidence")
            XCTAssertEqual(apple.state.withLock { $0.restoreCount }, 0, "channel settlement must not prompt a second Apple restore")
        }
    }

    func test_nativeUnknownOfferAndBuyUseSameBuildEvidenceWithoutPaidAppShortcut() async throws {
        store = EntitlementStore(defaults: defaults, appStore: apple, channel: .unknown, build: "old-native")
        apple.state.withLock { $0.appPurchase = .verified(environment: .production, originalPurchaseDate: .distantPast, jws: "paid") }
        _ = await store.checkAppStorePurchase()
        XCTAssertTrue(store.records.paidAppVerified)
        service.stop()
        store = EntitlementStore(defaults: defaults, appStore: apple, channel: .unknown, build: "new-native")
        apple.state.withLock { $0.appPurchase = .verified(environment: .sandbox, originalPurchaseDate: .distantPast, jws: "new-app"); $0.checkCount = 0 }
        session.snapshot = MacPurchaseSessionFake.info(sandbox: true)
        session.offers = try await nativeOfferings()
        service = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
        let offer = try await service.macUnlockOffer()
        XCTAssertNotNil(offer)
        XCTAssertEqual(store.channel, .testFlight, "offer must settle actual Release channel despite cached paid-app history")
        let result = await service.buyMacUnlock()
        XCTAssertEqual(result, .unlocked)
        XCTAssertEqual(apple.state.withLock { $0.checkCount }, 1, "settled same-build buy should not read again")
        XCTAssertTrue(store.syncUnlocked, "independent paid-app authority survives Mac settlement")
    }

    func test_cachedSandboxOnNewNativeBuildRechecksAppEvidenceAndFreeLaunchStaysIdle() async {
        store = EntitlementStore(defaults: defaults, appStore: apple, channel: .unknown, build: "old")
        store.recordVerifiedEnvironment(.sandbox)
        store.recordMacGrant(.macUnlock(environment: .sandbox))
        service.stop()
        store = EntitlementStore(defaults: defaults, appStore: apple, channel: .unknown, build: "new")
        XCTAssertEqual(store.channel, .unknown)
        XCTAssertFalse(store.macUnlocked)
        apple.state.withLock { $0.appPurchase = .verified(environment: .sandbox, originalPurchaseDate: .distantPast, jws: "fresh") }
        session.snapshot = MacPurchaseSessionFake.info(sandbox: true)
        service = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
        await service.startIfPurchased()
        XCTAssertEqual(store.channel, .testFlight)
        XCTAssertTrue(store.macUnlocked)
        XCTAssertEqual(apple.state.withLock { $0.checkCount }, 1)
        XCTAssertEqual(session.fetchPolicies, [.fetchCurrent])
        XCTAssertEqual(session.restores, 0)
        service.stop()
        defaults.removePersistentDomain(forName: suite)
        store = EntitlementStore(defaults: defaults, appStore: apple, channel: .unknown, build: "free")
        session.prepares = 0
        apple.state.withLock { $0.checkCount = 0 }
        service = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
        await service.startIfPurchased()
        XCTAssertEqual(session.prepares, 0)
        XCTAssertEqual(apple.state.withLock { $0.checkCount }, 0)
    }

    func test_channelAwaitCannotPublishStaleCancelledOrStoppedMacResults() async throws {
        let offerings = try await nativeOfferings()
        for action in ["offer", "buy", "restore", "start"] {
            for ending in ["identity", "cancel", "stop"] {
                service.stop()
                defaults.removePersistentDomain(forName: suite)
                store = EntitlementStore(defaults: defaults, appStore: apple, channel: .unknown, build: "\(action)-\(ending)")
                if action == "start" { store.recordMacGrant(.macUnlock()) }
                let originalGrant = store.records.macRevenueCatGrant
                session = MacPurchaseSessionFake(); session.offers = offerings
                service = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
                let gate = RevenueCatCallGate()
                let entered = expectation(description: "held app check for \(action)")
                apple.state.withLock {
                    $0.appPurchase = .verified(environment: .sandbox, originalPurchaseDate: .distantPast, jws: "fresh")
                    $0.checkGate = gate; $0.onCheck = { entered.fulfill() }
                }
                let work = Task {
                    switch action {
                    case "offer":
                        do { _ = try await service.macUnlockOffer(); XCTFail("stale/cancelled offer must not publish") } catch {}
                    case "buy":
                        let result = await service.buyMacUnlock()
                        if ending == "cancel" { XCTAssertEqual(result, .cancelled) }
                        else { if case .failed = result {} else { XCTFail("stale/stopped buy must fail") } }
                    case "restore":
                        let result = await service.restoreMacUnlock()
                        if case .failed = result {} else { XCTFail("stale/cancelled restore must fail") }
                    default: await service.startIfPurchased()
                    }
                }
                await fulfillment(of: [entered], timeout: 2)
                switch ending {
                case "identity": session.context = MacPurchaseSessionFake.context()
                case "cancel": work.cancel()
                default: service.stop()
                }
                await gate.release(); await work.value
                XCTAssertEqual(session.offerCalls, 0, "\(action): added await must revalidate before SDK offer retrieval")
                XCTAssertEqual(session.purchases, 0); XCTAssertEqual(session.restores, 0)
                XCTAssertEqual(session.fetchPolicies, [])
                XCTAssertEqual(store.records.macRevenueCatGrant, originalGrant, "stale/cancelled result preserves independent cache")
                if ending == "cancel" { XCTAssertEqual(store.channel, .unknown, "cancelled check cannot publish channel evidence") }
                apple.state.withLock { $0.onCheck = nil; $0.checkGate = nil }
            }
        }
    }

    func test_unknownDirectBuySettlesAndUnresolvedCachedRefreshRetainsIndependentSync() async throws {
        service.stop()
        store = EntitlementStore(defaults: defaults, appStore: apple, channel: .unknown, build: "direct-buy")
        apple.state.withLock { $0.appPurchase = .verified(environment: .sandbox, originalPurchaseDate: .distantPast, jws: "fresh") }
        session.offers = try await nativeOfferings()
        session.snapshot = MacPurchaseSessionFake.info(sandbox: true)
        service = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
        let bought = await service.buyMacUnlock()
        XCTAssertEqual(bought, .unlocked)
        XCTAssertEqual(apple.state.withLock { $0.checkCount }, 1)
        store.record(.syncUnlock())
        service.stop()
        store = EntitlementStore(defaults: defaults, appStore: apple, channel: .unknown, build: "later-build")
        apple.state.withLock { $0.appPurchase = .unverified }
        service = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
        await service.startIfPurchased()
        XCTAssertEqual(store.channel, .unknown)
        XCTAssertFalse(store.macUnlocked)
        XCTAssertNotNil(store.records.macRevenueCatGrant, "unverified channel check preserves ownership cache")
        XCTAssertTrue(store.syncUnlocked)
        XCTAssertEqual(store.records.unlocks[SyncUnlockPolicy.syncUnlockProductID]?.transactionID, 100)
        XCTAssertEqual(apple.state.withLock { $0.restoreCount }, 0)
    }

    func test_successiveSheetsShareBuyRestoreAdmissionWhileEitherSDKOperationIsHeld() async throws {
        let offerings = try await nativeOfferings()
        for firstAction in ["buy", "restore"] {
            for secondAction in ["buy", "restore"] {
                service.stop(); defaults.removePersistentDomain(forName: suite)
                store = EntitlementStore(defaults: defaults, appStore: apple, channel: .development)
                session = MacPurchaseSessionFake(); session.offers = offerings
                session.snapshot = MacPurchaseSessionFake.info(active: false)
                service = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
                let first = MacUnlockSheetState(purchases: service)
                await first.load()
                let entered = expectation(description: "held first \(firstAction)")
                let gate = RevenueCatCallGate()
                if firstAction == "buy" {
                    session.purchaseGate = gate
                    session.onPurchase = { self.session.purchaseGate = nil; self.session.onPurchase = nil; entered.fulfill() }
                } else {
                    session.restoreGate = gate
                    session.onRestore = { self.session.restoreGate = nil; self.session.onRestore = nil; entered.fulfill() }
                }
                let work = Task { if firstAction == "buy" { await first.buy() } else { await first.restore() } }
                await fulfillment(of: [entered], timeout: 2)
                // Done leaves the operation alive; re-presentation constructs a different state.
                let reopened = MacUnlockSheetState(purchases: service)
                await reopened.load()
                XCTAssertTrue(reopened.canBuy, "offer reads remain available across re-presentation")
                let purchases = session.purchases, restores = session.restores
                if secondAction == "buy" { await reopened.buy() } else { await reopened.restore() }
                XCTAssertEqual(session.purchases, purchases, "one shared producer must reject reopened \(secondAction) during held \(firstAction)")
                XCTAssertEqual(session.restores, restores, "opposite actions share the same admission")
                XCTAssertFalse(store.macUnlocked)
                await gate.release(); await work.value
                let third = MacUnlockSheetState(purchases: service)
                await third.load(); await third.restore()
                XCTAssertEqual(session.restores, restores + 1, "terminal result releases admission for a new sheet")
                XCTAssertEqual(third.phase, .restoreNoPurchase)
            }
        }
    }

    func test_terminalPendingErrorCancellationAndStopReleaseOnlyTheirOwnAdmission() async throws {
        let offerings = try await nativeOfferings()
        for ending in ["pending", "userCancelled", "error", "cancel", "stop", "success"] {
            service.stop(); defaults.removePersistentDomain(forName: suite)
            store = EntitlementStore(defaults: defaults, appStore: apple, channel: .development)
            session = MacPurchaseSessionFake(); session.offers = offerings
            service = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
            _ = try await service.macUnlockOffer()
            let gate = RevenueCatCallGate(), entered = expectation(description: "first purchase held")
            session.purchaseGate = gate
            session.onPurchase = { self.session.purchaseGate = nil; self.session.onPurchase = nil; entered.fulfill() }
            switch ending {
            case "pending": session.purchaseError = .paymentPendingError
            case "userCancelled": session.cancelled = true
            case "error": session.failure = .purchase
            default: break
            }
            let work = Task { await service.buyMacUnlock() }
            await fulfillment(of: [entered], timeout: 2)
            if ending == "cancel" { work.cancel() }
            if ending == "stop" { service.stop() }
            let duplicate = await service.restoreMacUnlock()
            if case .failed = duplicate {} else { XCTFail("busy restore must report existing failure outcome") }
            XCTAssertEqual(session.restores, 0, "stop/cancel cannot admit new work while an older SDK call is held")
            await gate.release()
            let outcome = await work.value
            switch ending {
            case "pending": XCTAssertEqual(outcome, .pending)
            case "userCancelled", "cancel": XCTAssertEqual(outcome, .cancelled)
            case "success": XCTAssertEqual(outcome, .unlocked)
            default: if case .failed = outcome {} else { XCTFail("failed/stopped purchase must remain explicit") }
            }
            session.failure = nil; session.purchaseError = nil; session.cancelled = false
            session.snapshot = MacPurchaseSessionFake.info(active: false)
            let restored = await service.restoreMacUnlock()
            XCTAssertEqual(restored, .noPurchase)
            XCTAssertEqual(session.restores, 1, "all terminal paths release admission")
            XCTAssertEqual(store.macUnlocked, ending == "success", "unsuccessful restore retains truthful cached access")
        }
    }

    func test_restoreAdmissionSpansIndependentSyncReadAndReleasesAfterErrorAndCancellation() async {
        for ending in ["empty", "error", "cancel"] {
            service.stop(); defaults.removePersistentDomain(forName: suite)
            store = EntitlementStore(defaults: defaults, appStore: apple, channel: .development)
            session = MacPurchaseSessionFake(); session.snapshot = MacPurchaseSessionFake.info(active: false)
            if ending == "error" { session.failure = .restore }
            service = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
            let gate = RevenueCatCallGate(), entered = expectation(description: "direct Sync reconciliation held")
            apple.state.withLock { $0.currentGate = gate; $0.onCurrent = { entered.fulfill() } }
            let work = Task { await service.restoreMacUnlock() }
            await fulfillment(of: [entered], timeout: 2)
            if ending == "cancel" { work.cancel() }
            apple.state.withLock { $0.currentGate = nil; $0.onCurrent = nil }
            let before = session.restores
            _ = await service.buyMacUnlock(); _ = await service.restoreMacUnlock()
            XCTAssertEqual(session.purchases, 0)
            XCTAssertEqual(session.restores, before, "admission includes the independent Sync await")
            await gate.release(); _ = await work.value
            session.failure = nil
            _ = await service.restoreMacUnlock()
            XCTAssertEqual(session.restores, before + 1)
        }
    }

    func test_heldExplicitRestoreStillAllowsNewerCurrentSnapshotAdmission() async {
        let gate = RevenueCatCallGate(), entered = expectation(description: "explicit restore passive read")
        session.snapshot = MacPurchaseSessionFake.info(observed: 400, id: "101")
        let heldReader = reader!
        reader.gate = gate; reader.onRead = { heldReader.onRead = nil; entered.fulfill() }
        let work = Task { await service.restoreMacUnlock() }
        await fulfillment(of: [entered], timeout: 2)
        reader.gate = nil
        await service.handleCurrentCustomerSnapshot(session.context,
            MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 200), observed: 500, id: "202"))
        XCTAssertEqual(store.records.macRevenueCatGrant?.storeTransactionID, "202")
        await gate.release()
        let result = await work.value
        XCTAssertEqual(result, .noPurchase, "callback ownership cannot certify an older restore candidate")
        XCTAssertEqual(store.records.macRevenueCatGrant?.storeTransactionID, "202")
        XCTAssertTrue(store.macUnlocked)
    }

    func test_dedicatedLifetimeOfferUsesNativeLocalizedPrice() async throws {
        session.offers = try await nativeOfferings()
        let offer = try await service.macUnlockOffer()
        XCTAssertNotNil(offer, "validated dedicated offer must exist")
        XCTAssertEqual(offer?.displayPrice, session.offers?.all["mac_unlock"]?.lifetime?.storeProduct.localizedPriceString)
        XCTAssertEqual(session.offerCalls, 1)
    }
    func test_wrongDefaultOrSyncSKUOrPackageIsUnavailable() async throws {
        for variant in [("default", "com.yourpods.mac.unlock", "$rc_lifetime", PackageType.lifetime),
                        ("mac_unlock", "com.yourpods.sync.unlock", "$rc_lifetime", .lifetime),
                        ("mac_unlock", "com.yourpods.mac.unlock", "$rc_annual", .annual)] {
            session.offers = try await nativeOfferings(named: variant.0, sku: variant.1, packageID: variant.2, type: variant.3)
            let absent = try await service.macUnlockOffer()
            XCTAssertNil(absent)
            let outcome = await service.buyMacUnlock()
            XCTAssertEqual(outcome, .unavailable)
        }
        XCTAssertEqual(session.purchases, 0)
    }
    func test_packageValidationRejectsSubscriptionAndForeignProduct() {
        for (id, type, sku, productType, expected) in [
            ("$rc_lifetime", PackageType.lifetime, "com.yourpods.mac.unlock", StoreProduct.ProductType.nonConsumable, true),
            ("$rc_lifetime", .lifetime, "com.yourpods.mac.unlock", .autoRenewableSubscription, false),
            ("$rc_lifetime", .lifetime, "pro_yearly", .nonConsumable, false),
            ("other", .lifetime, "com.yourpods.mac.unlock", .nonConsumable, false),
            ("$rc_lifetime", .annual, "com.yourpods.mac.unlock", .nonConsumable, false)] {
            XCTAssertEqual(MacUnlockPurchaseService.acceptsPackage(identifier: id, type: type, productID: sku,
                productType: productType), expected)
        }
    }
    func test_offerFailureThrowsForRetry() async {
        session.failure = .offer
        do { _ = try await service.macUnlockOffer(); XCTFail("offering transport failure must throw") } catch {}
        XCTAssertFalse(store.macUnlocked)
    }
    func test_verifiedGrantAdmissionTableAndIndependentSync() {
        for (info, channel, expected) in [
            (MacPurchaseSessionFake.info(), BuildChannel.unknown, true),
            (MacPurchaseSessionFake.info(sandbox: true), .development, true),
            (MacPurchaseSessionFake.info(sandbox: true), .testFlight, true),
            (MacPurchaseSessionFake.info(sandbox: true), .unknown, false),
            (MacPurchaseSessionFake.info(sandbox: true), .appStore, false),
            (MacPurchaseSessionFake.info(verification: .notRequested), .development, false),
            (MacPurchaseSessionFake.info(responseVerification: .failed), .development, false),
            (MacPurchaseSessionFake.info(verification: .verifiedOnDevice, responseVerification: .verifiedOnDevice), .development, true),
            (MacPurchaseSessionFake.info(store: .promotional), .development, false),
            (MacPurchaseSessionFake.info(store: .playStore), .development, false),
            (MacPurchaseSessionFake.info(store: .macAppStore), .development, true),
            (MacPurchaseSessionFake.info(sku: "pro_yearly"), .development, false),
            (MacPurchaseSessionFake.info(ownership: .familyShared), .development, false),
            (MacPurchaseSessionFake.info(ownership: .unknown), .development, false),
            (MacPurchaseSessionFake.info(purchaseDate: nil), .development, false),
            (MacPurchaseSessionFake.info(active: false), .development, false)] {
            XCTAssertEqual(MacUnlockPurchaseService.grant(from: info, channel: channel) != nil, expected)
        }
    }

    /// A sandbox Mac Extras purchase in an App Store build: the grant is admitted only while this process runs in
    /// the sandbox (`EntitlementStore.appStoreSandboxSession`).
    func test_aSandboxGrant_isAdmittedInAnAppStoreBuild_onlyInASandboxSession() {
        let info = MacPurchaseSessionFake.info(sandbox: true)
        XCTAssertNotNil(MacUnlockPurchaseService.grant(from: info, channel: .appStore, appStoreSandboxSession: true))
        XCTAssertNil(MacUnlockPurchaseService.grant(from: info, channel: .appStore, appStoreSandboxSession: false))
        XCTAssertNil(MacUnlockPurchaseService.grant(from: info, channel: .unknown, appStoreSandboxSession: true))
    }
    /// An App Store Mac build: opening Mac Extras asks Apple which store this launch runs against, and a sandbox purchase
    /// unlocks only when the answer is the sandbox. The channel stays App Store either way.
    func test_anAppStoreBuild_buysMacExtrasInTheSandbox_onlyWhenAppleSaysSandbox() async throws {
        for environment in [StoreEnvironment.sandbox, .production] {
            service.stop()
            defaults.removePersistentDomain(forName: suite)
            store = EntitlementStore(defaults: defaults, appStore: apple, channel: .appStore)
            apple.state.withLock {
                $0.appPurchase = .verified(environment: environment, originalPurchaseDate: .distantPast, jws: "review")
            }
            session.offers = try await nativeOfferings()
            session.snapshot = MacPurchaseSessionFake.info(sandbox: true)
            service = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
            _ = try await service.macUnlockOffer()
            _ = await service.buyMacUnlock()
            XCTAssertEqual(store.macUnlocked, environment == .sandbox, "\(environment)")
            XCTAssertEqual(store.channel, .appStore, "\(environment)")
        }
    }

    func test_purchaseOutcomesAndOnlyMacGrant() async throws {
        session.offers = try await nativeOfferings()
        _ = try await service.macUnlockOffer()
        for (cancelled, error, expected) in [(true, nil as ErrorCode?, MacUnlockPurchaseOutcome.cancelled),
                (false, .paymentPendingError, .pending), (false, .purchaseCancelledError, .cancelled)] {
            session.cancelled = cancelled; session.purchaseError = error
            let outcome = await service.buyMacUnlock()
            XCTAssertEqual(outcome, expected)
            XCTAssertFalse(store.macUnlocked)
        }
        session.cancelled = false; session.purchaseError = nil
        let purchased = await service.buyMacUnlock()
        XCTAssertEqual(purchased, .unlocked)
        XCTAssertTrue(store.macUnlocked)
        XCTAssertFalse(store.syncUnlocked)
        XCTAssertTrue(store.records.unlocks.isEmpty)
        XCTAssertEqual(session.purchasedSKU, "com.yourpods.mac.unlock")
        XCTAssertEqual(apple.state.withLock { $0.purchaseCount }, 0)
    }
    func test_invalidPurchaseSnapshotAndFailureGrantNothing() async throws {
        session.offers = try await nativeOfferings()
        _ = try await service.macUnlockOffer()
        session.snapshot = MacPurchaseSessionFake.info(verification: .failed)
        if case .failed = await service.buyMacUnlock() {} else { XCTFail("unverified purchase must fail") }
        session.failure = .purchase
        if case .failed = await service.buyMacUnlock() {} else { XCTFail("purchase error must fail") }
        XCTAssertFalse(store.macUnlocked)
    }
    func test_latePurchaseIdentitySwitchAndCancellationCannotGrant() async throws {
        session.offers = try await nativeOfferings()
        _ = try await service.macUnlockOffer()
        for cancelled in [false, true] {
            session.context = MacPurchaseSessionFake.context()
            let gate = RevenueCatCallGate(); session.purchaseGate = gate
            let entered = expectation(description: "purchase entered")
            session.onPurchase = { entered.fulfill() }
            let task = Task { await service.buyMacUnlock() }
            await fulfillment(of: [entered], timeout: 2)
            if cancelled { task.cancel() } else { session.context = MacPurchaseSessionFake.context() }
            await gate.release(); _ = await task.value
            XCTAssertFalse(store.macUnlocked, "late purchase must not grant")
        }
    }
    func test_restoreExplicitResultsAndSyncReconciliationOnPartialFailure() async {
        apple.state.withLock { $0.current = [.syncUnlock()] }
        let restored = await service.restoreMacUnlock()
        XCTAssertEqual(restored, .restored)
        XCTAssertTrue(store.macUnlocked); XCTAssertTrue(store.syncUnlocked)
        session.snapshot = MacPurchaseSessionFake.info(active: false)
        let absent = await service.restoreMacUnlock()
        XCTAssertEqual(absent, .noPurchase)
        XCTAssertTrue(store.macUnlocked, "empty restore preserves cache")
        session.failure = .restore
        if case .failed = await service.restoreMacUnlock() {} else { XCTFail("restore error must be visible") }
        XCTAssertTrue(store.macUnlocked); XCTAssertTrue(store.syncUnlocked)
        XCTAssertEqual(apple.state.withLock { $0.restoreCount }, 0)
        XCTAssertEqual(apple.state.withLock { $0.checkCount }, 0)
        XCTAssertEqual(session.restores, 3)
    }
    func test_failedMacRestoreStillDiscoversSyncAndAppleAbsencePreservesMac() async {
        session.failure = .restore
        apple.state.withLock { $0.current = [.syncUnlock()] }
        _ = await service.restoreMacUnlock()
        XCTAssertTrue(store.syncUnlocked, "partial RevenueCat failure cannot skip direct Sync refresh")
        store.recordMacGrant(.macUnlock())
        session.failure = nil; reader.value = nil
        session.snapshot = MacPurchaseSessionFake.info(active: false)
        _ = await service.restoreMacUnlock()
        XCTAssertTrue(store.macUnlocked)
    }
    func test_purchasedLaunchUsesCurrentAndFreeLaunchIsIdle() async {
        await service.startIfPurchased()
        XCTAssertEqual(session.prepares, 0); XCTAssertEqual(reader.observers, 0)
        store.recordMacGrant(.macUnlock())
        await service.startIfPurchased()
        XCTAssertEqual(session.prepares, 1)
        XCTAssertEqual(session.fetchPolicies, [.fetchCurrent])
        XCTAssertEqual(reader.observers, 1)
    }
    func test_snapshotOrderingAndRefundReadBeforeGrantAndLaterRepurchase() async {
        _ = await service.restoreMacUnlock()
        session.snapshot = MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 500), observed: 600)
        await service.handleCurrentCustomerSnapshot(session.context, session.snapshot)
        XCTAssertEqual(store.records.macRevenueCatGrant?.purchaseDate, Date(timeIntervalSince1970: 500))
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 700), observed: 400))
        XCTAssertEqual(store.records.macRevenueCatGrant?.purchaseDate, Date(timeIntervalSince1970: 500))
        reader.value = MacUnlockRevocation(transactionID: "500", revocationDate: Date(timeIntervalSince1970: 800))
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 500), observed: 900))
        XCTAssertFalse(store.macUnlocked)
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 1000), observed: 1100))
        XCTAssertTrue(store.macUnlocked)
        XCTAssertEqual(store.records.macRevocation?.transactionID, "500")
    }
    func test_heldRefundReadIdentitySwitchAndStopCannotGrant() async {
        for stop in [false, true] {
            session.context = MacPurchaseSessionFake.context()
            let gate = RevenueCatCallGate(); reader.gate = gate
            let entered = expectation(description: "reader entered")
            reader.onRead = { entered.fulfill() }
            let task = Task { await service.restoreMacUnlock() }
            await fulfillment(of: [entered], timeout: 2)
            if stop { service.stop() } else { session.context = MacPurchaseSessionFake.context() }
            await gate.release(); _ = await task.value
            XCTAssertFalse(store.macUnlocked)
        }
    }
    func test_externalCurrentMacSnapshotDiscoversLicenseButProAndHistoryDoNoWork() async {
        session.context = RevenueCatPurchaseContext(appUserID: "signed-user", generation: UUID(), authenticatedFirebaseUID: "signed-user")
        let pro = EntitlementInfo(identifier: "pro", isActive: true, willRenew: true, periodType: .normal,
            store: .appStore, productIdentifier: "pro_yearly", isSandbox: false, ownershipType: .purchased, verification: .verified)
        let noMac = CustomerInfo(entitlements: EntitlementInfos(entitlements: ["pro": pro], verification: .verified),
            allPurchasedProductIds: ["com.yourpods.mac.unlock", "com.yourpods.sync.unlock"],
            requestDate: Date(timeIntervalSince1970: 100), firstSeen: Date(timeIntervalSince1970: 1), originalAppUserId: "anonymous-before-alias")
        await service.handleCurrentCustomerSnapshot(session.context, noMac)
        XCTAssertFalse(store.macUnlocked); XCTAssertEqual(reader.reads, 0); XCTAssertEqual(reader.observers, 0)
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info())
        XCTAssertTrue(store.macUnlocked, "current verified external Mac entitlement discovers a license")
        XCTAssertFalse(store.syncUnlocked)
        XCTAssertEqual(session.prepares, 0, "external validated callback needs no second configuration/fetch")
        XCTAssertEqual(reader.reads, 1); XCTAssertEqual(reader.observers, 1)
    }
    func test_emptyCurrentSnapshotPreventsOlderNonemptySnapshotAndStopRejectsCallbacks() async {
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info())
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(active: false, observed: 900))
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 700), observed: 800))
        XCTAssertEqual(store.records.macRevenueCatGrant?.purchaseDate, Date(timeIntervalSince1970: 100))
        service.stop()
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 1000), observed: 1100))
        XCTAssertEqual(store.records.macRevenueCatGrant?.purchaseDate, Date(timeIntervalSince1970: 100))
    }
    /// RevenueCat's listener can deliver a newer snapshot during the purchase. It granted the license, then the
    /// purchase's own older snapshot was refused as stale, and a paid purchase reported Failed. A granted
    /// entitlement is success, whatever the order.
    func test_purchase_reportsSuccess_whenEntitlementArrivesViaListenerFirst() async throws {
        session.offers = try await nativeOfferings()
        _ = try await service.macUnlockOffer()
        let gate = RevenueCatCallGate(); session.purchaseGate = gate
        let entered = expectation(description: "purchase entered")
        session.onPurchase = { entered.fulfill() }
        let buying = Task { await service.buyMacUnlock() }
        await fulfillment(of: [entered], timeout: 2)

        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(observed: 400))
        XCTAssertTrue(store.macUnlocked, "precondition: the listener's snapshot granted it")
        await gate.release()

        let outcome = await buying.value
        XCTAssertEqual(outcome, .unlocked)
    }

    func test_pendingPurchaseLaterCurrentVerifiedUpdateGrants() async throws {
        session.offers = try await nativeOfferings()
        session.purchaseError = .paymentPendingError
        let outcome = await service.buyMacUnlock()
        XCTAssertEqual(outcome, .pending)
        XCTAssertFalse(store.macUnlocked)
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info())
        XCTAssertTrue(store.macUnlocked)
    }

    func test_refundDuringHeldReadCannotBeOverwrittenByStaleActiveSnapshot() async {
        _ = await service.restoreMacUnlock()
        let entered = expectation(description: "held refund read")
        let locked = expectation(description: "refund observed during read")
        let gate = RevenueCatCallGate(); reader.gate = gate
        let observedReader = reader!
        reader.onRead = { observedReader.onRead = nil; entered.fulfill() }
        store.onSyncAccessChanged = {
            if !self.store.macUnlocked {
                self.store.onSyncAccessChanged = nil
                locked.fulfill()
            }
        }
        let task = Task { await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(observed: 400)) }
        await fulfillment(of: [entered], timeout: 2)
        reader.emit(MacUnlockRevocation(transactionID: "100", revocationDate: Date(timeIntervalSince1970: 300)))
        await fulfillment(of: [locked], timeout: 2)
        await gate.release(); await task.value
        XCTAssertFalse(store.macUnlocked)
        XCTAssertEqual(store.records.macRevocation?.transactionID, "100")
    }
    func test_newerSnapshotWinsWhileEarlierAppleReadIsHeld() async {
        _ = await service.restoreMacUnlock()
        let entered = expectation(description: "older snapshot read")
        let gate = RevenueCatCallGate(); reader.gate = gate
        let observedReader = reader!
        reader.onRead = { observedReader.onRead = nil; entered.fulfill() }
        let older = Task { await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 700), observed: 800)) }
        await fulfillment(of: [entered], timeout: 2)
        reader.gate = nil; reader.onRead = nil
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 900), observed: 1000))
        await gate.release(); await older.value
        XCTAssertEqual(store.records.macRevenueCatGrant?.purchaseDate, Date(timeIntervalSince1970: 900))
        XCTAssertEqual(store.records.macRevenueCatGrant?.observedAt, Date(timeIntervalSince1970: 1000))
    }
    func test_failedRevenueCatRestoreStillReadsDefinitiveMacRefundWithoutErasingSync() async {
        store.recordMacGrant(.macUnlock()); store.record(.syncUnlock())
        session.failure = .restore
        reader.value = MacUnlockRevocation(transactionID: "refund-on-error", revocationDate: Date(timeIntervalSince1970: 300))
        let outcome = await service.restoreMacUnlock()
        if case .failed = outcome {} else { XCTFail("RevenueCat failure remains explicit") }
        XCTAssertFalse(store.macUnlocked, "verified Apple refund still applies during partial restore failure")
        XCTAssertNotNil(store.records.macRevenueCatGrant, "grant metadata remains for future repurchase comparison")
        XCTAssertTrue(store.syncUnlocked, "empty/error direct Sync read preserves independent cache")
    }

    func test_passiveRefundStreamLocksAndStops() async {
        _ = await service.restoreMacUnlock()
        let expectation = expectation(description: "refund applied")
        store.onSyncAccessChanged = { if !self.store.macUnlocked { expectation.fulfill() } }
        reader.emit(MacUnlockRevocation(transactionID: "100", revocationDate: Date(timeIntervalSince1970: 300)))
        await fulfillment(of: [expectation], timeout: 2)
        XCTAssertFalse(store.macUnlocked)
        service.stop()
        reader.emit(MacUnlockRevocation(transactionID: "stopped", revocationDate: Date(timeIntervalSince1970: 500)))
        await Task.yield()
        XCTAssertEqual(store.records.macRevocation?.transactionID, "100")
    }
    func test_uniqueCurrentCorrelationRejectsAbsentAmbiguousAndMismatchedHistory() {
        let row = MacPurchaseSessionFake.row
        for (rows, rowSKU) in [
            ([], "com.yourpods.mac.unlock"),
            ([row("101", 100, .appStore, false), row("202", 100, .appStore, false)], "com.yourpods.mac.unlock"),
            ([row("", 100, .appStore, false)], "com.yourpods.mac.unlock"),
            ([row(" 101", 100, .appStore, false)], "com.yourpods.mac.unlock"),
            ([row("18446744073709551616", 100, .appStore, false)], "com.yourpods.mac.unlock"),
            ([row("101", 99, .appStore, false)], "com.yourpods.mac.unlock"),
            ([row("101", 100, .macAppStore, false), row("303", 99, .appStore, false)], "com.yourpods.mac.unlock"),
            ([row("101", 100, .appStore, true), row("303", 99, .appStore, false)], "com.yourpods.mac.unlock"),
            ([row("101", 100, .appStore, false)], "com.yourpods.sync.unlock")
        ] {
            XCTAssertNil(MacUnlockPurchaseService.grant(from: MacPurchaseSessionFake.info(rows: rows, rowSKU: rowSKU), channel: .development))
        }
        let info = MacPurchaseSessionFake.info(rows: [row("00101", 100, .appStore, false), row("101", 100, .appStore, false)])
        XCTAssertEqual(info.nonSubscriptions.first?.storeTransactionIdentifier, "00101", "actual public decoder preserves store ID")
        XCTAssertEqual(MacUnlockPurchaseService.grant(from: info, channel: .development)?.storeTransactionID, "101")
    }
    func test_distinctOlderValidRestoreIgnoresUnrelatedRefundButStaleRefundedRestoreCannotClaimCache() async {
        session.snapshot = MacPurchaseSessionFake.info(id: "101")
        let first = await service.restoreMacUnlock()
        XCTAssertEqual(first, .restored)
        store.recordMacRevocation(MacUnlockRevocation(transactionID: "101", revocationDate: Date(timeIntervalSince1970: 300)))
        session.snapshot = MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 200), observed: 400, id: "202")
        let restored = await service.restoreMacUnlock()
        XCTAssertEqual(restored, .restored, "B is distinct verified ownership, not A refunded at 300")
        XCTAssertTrue(store.macUnlocked)
        XCTAssertEqual(store.records.macRevenueCatGrant?.storeTransactionID, "202")
        session.snapshot = MacPurchaseSessionFake.info(observed: 500, id: "101")
        let stale = await service.restoreMacUnlock()
        XCTAssertEqual(stale, .noPurchase, "cached B cannot certify rejected A restore")
        XCTAssertTrue(store.macUnlocked, "rejecting A preserves B")
        XCTAssertEqual(store.records.macRevenueCatGrant?.storeTransactionID, "202")
    }
    func test_olderPurchaseReplacementRequiresStrictlyNewerObservation() async {
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 500), observed: 600, id: "101"))
        for observed in [599.0, 600.0, 700.0] {
            await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 200), observed: observed, id: "202"))
            XCTAssertEqual(store.records.macRevenueCatGrant?.storeTransactionID, observed == 700 ? "202" : "101")
        }
    }
    func test_activeRefundSurvivesNewerUnrelatedRefundReplacementRestartAndNilRead() async {
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(id: "202"))
        store.recordMacRevocation(MacUnlockRevocation(transactionID: "202", revocationDate: Date(timeIntervalSince1970: 300)))
        store.recordMacRevocation(MacUnlockRevocation(transactionID: "101", revocationDate: Date(timeIntervalSince1970: 900)))
        service.stop()
        store = EntitlementStore(defaults: defaults, appStore: apple, channel: .development)
        service = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
        session.snapshot = MacPurchaseSessionFake.info(observed: 1000, id: "202")
        let stale = await service.restoreMacUnlock()
        XCTAssertEqual(stale, .noPurchase); XCTAssertFalse(store.macUnlocked)
        session.snapshot = MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 200), observed: 1100, id: "303")
        let validC = await service.restoreMacUnlock()
        XCTAssertEqual(validC, .restored)
        store.recordMacRevocation(MacUnlockRevocation(transactionID: "303", revocationDate: Date(timeIntervalSince1970: 1200)))
        service.stop()
        store = EntitlementStore(defaults: defaults, appStore: apple, channel: .development)
        service = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
        session.snapshot = MacPurchaseSessionFake.info(observed: 1300, id: "202")
        let staleAfterC = await service.restoreMacUnlock()
        XCTAssertEqual(staleAfterC, .noPurchase); XCTAssertFalse(store.macUnlocked)
    }
    func test_uncorrelatedExternalSnapshotDoesNoCandidateReadOrGrant() async {
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(rows: []))
        XCTAssertFalse(store.macUnlocked); XCTAssertNil(store.records.macRevenueCatGrant)
        XCTAssertEqual(reader.reads, 0); XCTAssertEqual(reader.observers, 0)
    }

    func test_passiveLookupFindsCandidateRefundBehindNewerUnrelatedRefund() async {
        reader.values = [MacUnlockRevocation(transactionID: "101", revocationDate: Date(timeIntervalSince1970: 900)),
                         MacUnlockRevocation(transactionID: "202", revocationDate: Date(timeIntervalSince1970: 300))]
        session.snapshot = MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 200), observed: 1000, id: "202")
        let outcome = await service.restoreMacUnlock()
        XCTAssertEqual(outcome, .noPurchase)
        XCTAssertFalse(store.macUnlocked)
        XCTAssertEqual(store.records.macRevocation?.transactionID, "202", "passive lookup must find B even behind newer A")
    }

    func test_identifiedProductionPrecedenceAndOlderSandboxAfterProductionRefund() async {
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(sandbox: true, purchaseDate: Date(timeIntervalSince1970: 500), observed: 600, id: "101"))
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 200), observed: 700, id: "202"))
        XCTAssertEqual(store.records.macRevenueCatGrant?.storeTransactionID, "202", "older valid production replaces sandbox")
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(sandbox: true, purchaseDate: Date(timeIntervalSince1970: 900), observed: 1000, id: "303"))
        XCTAssertEqual(store.records.macRevenueCatGrant?.storeTransactionID, "202", "active production remains preferred")
        store.recordMacRevocation(MacUnlockRevocation(transactionID: "202", revocationDate: Date(timeIntervalSince1970: 800)))
        await service.handleCurrentCustomerSnapshot(session.context, MacPurchaseSessionFake.info(sandbox: true, observed: 1100, id: "404"))
        XCTAssertTrue(store.macUnlocked)
        XCTAssertEqual(store.records.macRevenueCatGrant?.storeTransactionID, "404", "fresh older valid sandbox replaces revoked production")
    }

    func test_equalObservationHeldReadsKeepFirstAdmittedIdentityAndReportOnlyTheirOwnAdmission() async {
        for (first, refunded) in [("101", nil as String?), ("202", nil), ("101", "101"), ("202", "202")] {
            let name = "test.mac.equal-observation.\(UUID().uuidString)"
            let isolatedDefaults = UserDefaults(suiteName: name)!
            defer { isolatedDefaults.removePersistentDomain(forName: name) }
            let store = EntitlementStore(defaults: isolatedDefaults, appStore: FakeAppStoreClient(), channel: .development)
            let session = MacPurchaseSessionFake()
            let reader = MacRefundFake()
            let service = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
            defer { service.stop() }
            if let refunded {
                store.recordMacRevocation(MacUnlockRevocation(transactionID: refunded, revocationDate: Date(timeIntervalSince1970: 300)))
            }
            let gateA = RevenueCatCallGate(), gateB = RevenueCatCallGate()
            let enteredA = expectation(description: "A passive read entered"), enteredB = expectation(description: "B passive read entered")
            session.snapshot = MacPurchaseSessionFake.info(observed: 400, id: "101")
            reader.gate = gateA
            reader.onRead = { reader.onRead = nil; enteredA.fulfill() }
            let a = Task { await service.restoreMacUnlock() }
            await fulfillment(of: [enteredA], timeout: 2)
            session.snapshot = MacPurchaseSessionFake.info(purchaseDate: Date(timeIntervalSince1970: 200), observed: 400, id: "202")
            reader.gate = gateB
            reader.onRead = { reader.onRead = nil; enteredB.fulfill() }
            // Independent producers exercise persisted admission ordering. One app producer
            // now admits only one explicit buy/restore, while current callbacks may still race.
            let otherProducer = MacUnlockPurchaseService(store: store, session: session, revocations: reader)
            defer { otherProducer.stop() }
            let b = Task { await otherProducer.restoreMacUnlock() }
            await fulfillment(of: [enteredB], timeout: 2)
            let firstOutcome: MacUnlockRestoreOutcome, laterOutcome: MacUnlockRestoreOutcome
            if first == "101" { await gateA.release(); firstOutcome = await a.value }
            else { await gateB.release(); firstOutcome = await b.value }
            XCTAssertEqual(firstOutcome, refunded == first ? .noPurchase : .restored)
            XCTAssertEqual(store.records.macRevenueCatGrant?.storeTransactionID, refunded == first ? nil : first)
            if first == "101" { await gateB.release(); laterOutcome = await b.value }
            else { await gateA.release(); laterOutcome = await a.value }
            XCTAssertEqual(laterOutcome, refunded == first ? .restored : .noPurchase, "another cached license cannot certify this operation")
            let expected = refunded == first ? (first == "101" ? "202" : "101") : first
            XCTAssertEqual(store.records.macRevenueCatGrant?.storeTransactionID, expected)
            XCTAssertTrue(store.macUnlocked)
        }
    }

}

@MainActor
final class MacPurchaseSessionFake: RevenueCatSessionProviding {
    enum Failure: Error { case offer, purchase, restore }
    var failure: Failure?
    var context = MacPurchaseSessionFake.context()
    var offers: Offerings?
    var snapshot = MacPurchaseSessionFake.info()
    var cancelled = false
    var purchaseError: ErrorCode?
    var purchaseGate: RevenueCatCallGate?
    var restoreGate: RevenueCatCallGate?
    var onRestore: (() -> Void)?
    var onPurchase: (() -> Void)?
    var prepares = 0; var offerCalls = 0; var purchases = 0; var restores = 0
    var purchasedSKU: String?
    var fetchPolicies: [CacheFetchPolicy] = []
    static func context() -> RevenueCatPurchaseContext {
        RevenueCatPurchaseContext(appUserID: "$RCAnonymousID:mac", generation: UUID(), authenticatedFirebaseUID: nil)
    }
    func prepareMacPurchaseSession() async throws -> RevenueCatPurchaseContext { prepares += 1; return context }
    func isCurrent(_ c: RevenueCatPurchaseContext) -> Bool { c == context }
    func offerings(in c: RevenueCatPurchaseContext) async throws -> Offerings {
        offerCalls += 1
        if failure == .offer { throw Failure.offer }
        return offers ?? Offerings.preview(offerings: [], currentOfferingID: nil)
    }
    func customerInfo(in c: RevenueCatPurchaseContext, fetchPolicy: CacheFetchPolicy) async throws -> CustomerInfo {
        fetchPolicies.append(fetchPolicy); return snapshot
    }
    func purchase(package: Package, in c: RevenueCatPurchaseContext) async throws -> PurchaseResultData {
        purchases += 1; purchasedSKU = package.storeProduct.productIdentifier
        let captured = snapshot
        let held = purchaseGate
        onPurchase?()
        await held?.wait()
        if failure == .purchase { throw Failure.purchase }
        if let purchaseError { throw purchaseError }
        return (nil, captured, cancelled)
    }
    func restore(in c: RevenueCatPurchaseContext) async throws -> CustomerInfo {
        restores += 1
        let captured = snapshot, held = restoreGate
        onRestore?()
        await held?.wait()
        if failure == .restore { throw Failure.restore }
        return captured
    }
    // Public Codable fixture of the pinned SDK response. Verification is injected test metadata.
    private static func jsonValue<T: Encodable>(_ value: T) -> Any {
        try! JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: .fragmentsAllowed)
    }
    static func row(id: String, date: TimeInterval = 100, store: RevenueCat.Store = .appStore,
                    sandbox: Bool = false) -> [String: Any] {
        ["id": "rc-\(id)", "store_transaction_id": id, "purchase_date": date,
         "original_purchase_date": date - 1, "store": jsonValue(store), "is_sandbox": sandbox]
    }
    static func info(sku: String = "com.yourpods.mac.unlock", active: Bool = true,
                     verification: RevenueCat.VerificationResult = .verified,
                     responseVerification: RevenueCat.VerificationResult = .verified,
                     sandbox: Bool = false, store: RevenueCat.Store = .appStore,
                     ownership: PurchaseOwnershipType = .purchased,
                     purchaseDate: Date? = Date(timeIntervalSince1970: 100), observed: TimeInterval = 200,
                     id: String? = nil, rows: [[String: Any]]? = nil, rowSKU: String? = nil) -> CustomerInfo {
        if verification != responseVerification || ownership != .purchased {
            let e = EntitlementInfo(identifier: "mac_unlock", isActive: active, willRenew: false, periodType: .normal,
                latestPurchaseDate: purchaseDate, store: store, productIdentifier: sku, isSandbox: sandbox,
                ownershipType: ownership, verification: verification)
            return CustomerInfo(entitlements: EntitlementInfos(entitlements: ["mac_unlock": e], verification: responseVerification),
                requestDate: Date(timeIntervalSince1970: observed), firstSeen: Date(timeIntervalSince1970: 1), originalAppUserId: "aliased-original")
        }
        let date = purchaseDate?.timeIntervalSince1970 ?? 100
        var entitlement: [String: Any] = ["product_identifier": sku]
        if let purchaseDate { entitlement["purchase_date"] = purchaseDate.timeIntervalSince1970 }
        if !active { entitlement["expires_date"] = 0 }
        var subscription: [String: Any] = ["purchase_date": date, "store": jsonValue(store),
            "is_sandbox": sandbox, "ownership_type": jsonValue(ownership), "period_type": "normal"]
        if !active { subscription["expires_date"] = 0 }
        let response: [String: Any] = ["entitlement_verification": responseVerification.rawValue,
            "schema_version": "3", "original_source": "main", "request_date": observed,
            "subscriber": ["original_app_user_id": "aliased-original", "first_seen": 1,
                "entitlements": ["mac_unlock": entitlement], "subscriptions": [sku: subscription],
                "non_subscriptions": [rowSKU ?? sku: rows ?? [row(id: id ?? String(Int(date)), date: date, store: store, sandbox: sandbox)]]]]
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .secondsSince1970
        return try! decoder.decode(CustomerInfo.self, from: JSONSerialization.data(withJSONObject: response))
    }

}

final class MacRefundFake: MacUnlockRevocationReading, @unchecked Sendable {
    // Every mutable field is protected by lock; async gates are actors.
    private let lock = NSLock()
    private var storedValues: [MacUnlockRevocation] = []
    private var storedValue: MacUnlockRevocation?
    private var storedGate: RevenueCatCallGate?
    private var storedObservers = 0
    private var storedReads = 0
    private var storedOnRead: (@Sendable () -> Void)?
    var values: [MacUnlockRevocation] {
        get { lock.withLock { storedValues } }
        set { lock.withLock { storedValues = newValue } }
    }
    var value: MacUnlockRevocation? {
        get { lock.withLock { storedValue } }
        set { lock.withLock { storedValue = newValue } }
    }
    var gate: RevenueCatCallGate? {
        get { lock.withLock { storedGate } }
        set { lock.withLock { storedGate = newValue } }
    }
    var observers: Int { lock.withLock { storedObservers } }
    var reads: Int { lock.withLock { storedReads } }
    var onRead: (@Sendable () -> Void)? {
        get { lock.withLock { storedOnRead } }
        set { lock.withLock { storedOnRead = newValue } }
    }
    let stream: AsyncStream<MacUnlockRevocation>
    private let continuation: AsyncStream<MacUnlockRevocation>.Continuation
    init() { (stream, continuation) = AsyncStream.makeStream(of: MacUnlockRevocation.self) }
    func latestRevocation(environment: StoreEnvironment, transactionID: String?) async -> MacUnlockRevocation? {
        let (callback, gate) = lock.withLock { storedReads += 1; return (storedOnRead, storedGate) }
        callback?()
        await gate?.wait()
        return lock.withLock {
            (storedValues + (storedValue.map { [$0] } ?? [])).filter { $0.environment == environment && (transactionID == nil || $0.transactionID == transactionID) }
                .max { $0.revocationDate < $1.revocationDate }
        }
    }
    func revocations() -> AsyncStream<MacUnlockRevocation> {
        lock.withLock { storedObservers += 1 }
        return stream
    }
    func emit(_ value: MacUnlockRevocation) { continuation.yield(value) }
}

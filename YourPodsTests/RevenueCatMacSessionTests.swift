import RevenueCat
import XCTest
@testable import YourPods

@MainActor
final class RevenueCatMacSessionTests: XCTestCase {
    private final class AuthState {
        var uid: String?
        init(_ uid: String? = nil) { self.uid = uid }
    }

    private func manager(_ fake: RevenueCatSessionFake, auth: AuthState = AuthState()) -> SubscriptionManager {
        SubscriptionManager(configureClient: { _ in fake }, currentFirebaseUID: { auth.uid })
    }

    private func prepared(_ manager: SubscriptionManager, file: StaticString = #filePath, line: UInt = #line) async throws -> RevenueCatPurchaseContext {
        let result = try? await manager.prepareMacPurchaseSession()
        return try XCTUnwrap(result, "explicit Mac preparation must return a usable current session", file: file, line: line)
    }

    // Omitting lazy configuration, or manufacturing an anonymous identity, breaks this assertion.
    func test_unsignedFreeConstruction_isIdle_andPreparationConfiguresOnceWithSDKAnonymousID() async throws {
        let fake = RevenueCatSessionFake()
        var configuredIDs: [String?] = []
        let m = SubscriptionManager(configureClient: { uid in configuredIDs.append(uid); return fake }, currentFirebaseUID: { nil })
        XCTAssertFalse(m.isConfigured)
        XCTAssertTrue(configuredIDs.isEmpty)
        let first = try await prepared(m)
        let second = try await prepared(m)
        XCTAssertEqual(configuredIDs.count, 1)
        XCTAssertNil(configuredIDs[0])
        XCTAssertEqual(first.appUserID, "$RCAnonymousID:fixture")
        XCTAssertNil(first.authenticatedFirebaseUID)
        XCTAssertEqual(first, second)
        XCTAssertTrue(m.isCurrent(first))
    }

    // nil expected identity cannot stand in for actual Firebase unsigned status on a cached launch.
    func test_preparation_usesActualAuthenticatedFirebaseUID_beforeServerIdentify() async throws {
        let fake = RevenueCatSessionFake(identity: "signed-in")
        var configuredIDs: [String?] = []
        let m = SubscriptionManager(configureClient: { uid in configuredIDs.append(uid); return fake }, currentFirebaseUID: { "signed-in" })
        let context = try await prepared(m)
        XCTAssertEqual(configuredIDs.compactMap { $0 }, ["signed-in"])
        XCTAssertEqual(context.appUserID, "signed-in")
        XCTAssertEqual(context.authenticatedFirebaseUID, "signed-in")
        XCTAssertFalse(fake.callLog.contains("logOut"))
    }

    func test_unsignedPreparation_detachesCachedIdentifiedSDKIdentity() async throws {
        let fake = RevenueCatSessionFake(identity: "cached-user", isPro: true)
        let m = manager(fake)
        let context = try await prepared(m)
        XCTAssertEqual(fake.callLog.filter { $0 == "logOut" }, ["logOut"])
        XCTAssertEqual(context.appUserID, "$RCAnonymousID:afterLogout")
        XCTAssertNil(context.authenticatedFirebaseUID)
        let info = try await m.customerInfo(in: context, fetchPolicy: .fetchCurrent)
        XCTAssertTrue(info.entitlements["pro"]?.isActive == true)
        XCTAssertFalse(m.isPro, "anonymous snapshot cannot grant Pro")
    }

    func test_anonymousAlias_originalIDDoesNotRejectAuthenticatedPro() async throws {
        let auth = AuthState()
        let fake = RevenueCatSessionFake(isPro: true)
        let m = manager(fake, auth: auth)
        let anonymous = try await prepared(m)
        auth.uid = "firebase-user"
        m.identify(firebaseUID: "firebase-user", earlyAdopterPricingEligible: false)
        await m.waitForPendingIdentityTransitionForTesting()
        XCTAssertFalse(m.isCurrent(anonymous))
        XCTAssertTrue(m.rcIsPro, "SDK current ID, not original anonymous customer ID, proves identity")
        let signedIn = try await prepared(m)
        XCTAssertEqual(signedIn.appUserID, "firebase-user")
        XCTAssertNotEqual(signedIn.generation, anonymous.generation)
    }

    // This runs against the preexisting identify/refresh path, independently of the new prepare stub.
    func test_existingIdentify_acceptsAliasedPro_andPreservesServerFloor() async throws {
        let fake = RevenueCatSessionFake(identity: "old", isPro: true, originalID: "$RCAnonymousID:original")
        let auth = AuthState("firebase-user")
        let m = manager(fake, auth: auth)
        m.configureIdentityClientForTesting(fake)
        m.identify(firebaseUID: "firebase-user", earlyAdopterPricingEligible: false)
        await m.waitForPendingIdentityTransitionForTesting()
        XCTAssertTrue(m.rcIsPro)
        await m.refreshEntitlement(fromServer: true)
        fake.setSnapshot(RevenueCatSessionFake.info(originalID: "$RCAnonymousID:original"))
        await m.refreshEntitlement()
        XCTAssertTrue(m.isPro)
    }

    func test_contextRejectsSDKIdentityChange_andAuthChangeWithoutAQueuedTransition() async throws {
        let auth = AuthState("userA")
        let fake = RevenueCatSessionFake(identity: "userA")
        let m = manager(fake, auth: auth)
        let context = try await prepared(m)
        fake.setIdentity("other")
        XCTAssertFalse(m.isCurrent(context))
        fake.setIdentity("userA")
        auth.uid = "userB"
        XCTAssertFalse(m.isCurrent(context))
        do { _ = try await m.offerings(in: context); XCTFail("stale context must refuse SDK work") } catch {}
        XCTAssertFalse(fake.callLog.contains("offerings"))
    }

    func test_lateSnapshotAcrossSameUIDGenerationChange_neverEmitsOrLeaksPro() async throws {
        let auth = AuthState("userA")
        let fake = RevenueCatSessionFake(identity: "userA")
        let m = manager(fake, auth: auth)
        let context = try await prepared(m)
        let gate = RevenueCatCallGate()
        fake.setSnapshot(RevenueCatSessionFake.info(isPro: true, originalID: "userA"))
        fake.holdInfo(gate)
        var received = 0
        m.onCurrentCustomerSnapshot = { _, _ in received += 1 }
        let pending = Task { try await m.customerInfo(in: context, fetchPolicy: .fetchCurrent) }
        await gate.waitUntilEntered()
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await gate.release()
        do { _ = try await pending.value; XCTFail("same UID with a newer generation is stale") } catch {}
        await m.waitForPendingIdentityTransitionForTesting()
        XCTAssertEqual(received, 1, "only the new identity transition's snapshot may apply")
        XCTAssertFalse(m.isCurrent(context))
    }

    func test_failedLogin_andSignOut_doNotLeakOldPro() async throws {
        let auth = AuthState("userA")
        let fake = RevenueCatSessionFake(identity: "userA", isPro: true, originalID: "userA")
        let m = manager(fake, auth: auth)
        let context = try await prepared(m)
        _ = try await m.customerInfo(in: context, fetchPolicy: .fetchCurrent)
        XCTAssertTrue(m.rcIsPro)
        let gate = RevenueCatCallGate()
        fake.holdLogin(gate, fails: true)
        auth.uid = "userB"
        m.identify(firebaseUID: "userB", earlyAdopterPricingEligible: false)
        await gate.waitUntilEntered()
        let callback = Task { await m.handleRevenueCatUpdate(fake.currentSnapshot) }
        await Task.yield()
        XCTAssertFalse(m.rcIsPro)
        await gate.release()
        await callback.value
        await m.waitForPendingIdentityTransitionForTesting()
        XCTAssertFalse(m.rcIsPro)
        auth.uid = nil
        m.signOut()
        await m.waitForPendingIdentityTransitionForTesting()
        await m.handleRevenueCatUpdate(fake.currentSnapshot)
        XCTAssertFalse(m.rcIsPro)
        XCTAssertFalse(m.isCurrent(context))
    }

    func test_canceledPreparation_returnsBeforeOwnedLoginCompletes_thenTransitionStillFinishes() async throws {
        let auth = AuthState()
        let fake = RevenueCatSessionFake()
        let m = manager(fake, auth: auth)
        _ = try await prepared(m)
        let gate = RevenueCatCallGate()
        fake.holdLogin(gate)
        auth.uid = "userA"
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await gate.waitUntilEntered()
        let returned = expectation(description: "canceled waiter returns while SDK login is held")
        let pending = Task {
            do { _ = try await m.prepareMacPurchaseSession(); XCTFail("cancelled caller cannot receive a session") }
            catch { XCTAssertTrue(error is CancellationError) }
            returned.fulfill()
        }
        await Task.yield()
        pending.cancel()
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertEqual(fake.appUserID, "$RCAnonymousID:fixture")
        await gate.release()
        await pending.value
        await m.waitForPendingIdentityTransitionForTesting()
        XCTAssertEqual(fake.appUserID, "userA")
        let current = try await prepared(m)
        XCTAssertTrue(m.isCurrent(current))
    }

    func test_cancellationBeforeRegistration_andCompletionRace_resumeOnce() async throws {
        let fake = RevenueCatSessionFake()
        let m = manager(fake)
        for cancelBeforeStart in [true, false] {
            let task = Task {
                if !cancelBeforeStart { await Task.yield() }
                return try await m.prepareMacPurchaseSession()
            }
            task.cancel()
            do { _ = try await task.value; XCTFail("cancelled preparation cannot complete") }
            catch { XCTAssertTrue(error is CancellationError) }
        }
        let current = try await prepared(m)
        XCTAssertTrue(m.isCurrent(current))
    }

    // Direct callback payload must not grant; only a fetchCurrent for the current identity may do so.
    func test_cancelAndOwnedCompletionRace_resumeOnce_andRetainFinalAnonymousIdentity() async throws {
        for releaseFirst in [false, true] {
            let fake = RevenueCatSessionFake(identity: "cached-user")
            let gate = RevenueCatCallGate()
            fake.holdLogout(gate)
            let m = manager(fake)
            let pending = Task { try await m.prepareMacPurchaseSession() }
            await gate.waitUntilEntered()
            if releaseFirst { await gate.release() }
            pending.cancel()
            if !releaseFirst { await gate.release() }
            do {
                let result = try await pending.value
                XCTAssertTrue(m.isCurrent(result), "completion may win the race, but its context must still be current")
            } catch { XCTAssertTrue(error is CancellationError) }
            await m.waitForPendingIdentityTransitionForTesting()
            XCTAssertEqual(fake.appUserID, "$RCAnonymousID:afterLogout")
            let result = try await prepared(m)
            XCTAssertTrue(m.isCurrent(result))
        }
    }

    func test_failedAnonymousDetach_neverReturnsCachedIdentifiedSession() async throws {
        let fake = RevenueCatSessionFake(identity: "cached-user", isPro: true)
        let gate = RevenueCatCallGate()
        fake.holdLogout(gate, fails: true)
        let m = manager(fake)
        let pending = Task { try await m.prepareMacPurchaseSession() }
        await gate.waitUntilEntered()
        await gate.release()
        do { _ = try await pending.value; XCTFail("failed logout cannot supply an anonymous purchase session") }
        catch { XCTAssertFalse(error is CancellationError) }
        XCTAssertEqual(fake.appUserID, "cached-user")
        XCTAssertFalse(m.rcIsPro)
    }

    func test_delegateIgnoresPayload_andFetchesCurrent_coalescingHeldAndDelayedCallbacks() async throws {
        let auth = AuthState("userA")
        let fake = RevenueCatSessionFake(identity: "userA")
        let m = manager(fake, auth: auth)
        m.configureIdentityClientForTesting(fake)
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await m.waitForPendingIdentityTransitionForTesting()
        let before = fake.fetchPolicies.count
        let gate = RevenueCatCallGate()
        fake.holdInfo(gate)
        let unscoped = RevenueCatSessionFake.info(isPro: true, originalID: "userA")
        let update = Task { await m.handleRevenueCatUpdate(unscoped) }
        // This expectation exposes old direct-payload application without hanging on a missing SDK call.
        for _ in 0..<100 { await Task.yield(); if fake.fetchPolicies.count > before { break } }
        XCTAssertEqual(fake.fetchPolicies.count, before + 1, "delegate requires a current fetch")
        if fake.fetchPolicies.count == before { await update.value; return }
        for _ in 0..<4 { await m.handleRevenueCatUpdate(unscoped) }
        XCTAssertEqual(fake.fetchPolicies.count, before + 1)
        XCTAssertFalse(m.rcIsPro)
        await gate.release()
        await update.value
        // Simulates nonisolated delegate's MainActor Task arriving after the refresh flag cleared.
        let delayed = Task { await m.handleRevenueCatUpdate(fake.currentSnapshot) }
        await delayed.value
        XCTAssertEqual(fake.fetchPolicies.count, before + 1, "refresh's own delayed delegate callback must not refresh again")
        XCTAssertEqual(fake.fetchPolicies.last, .fetchCurrent)
        XCTAssertFalse(m.rcIsPro)
        fake.setSnapshot(RevenueCatSessionFake.info(isPro: true, originalID: "$RCAnonymousID:alias"))
        await m.handleRevenueCatUpdate(fake.currentSnapshot)
        XCTAssertEqual(fake.fetchPolicies.count, before + 2, "a genuinely changed later update still refreshes")
        XCTAssertTrue(m.rcIsPro)
    }

    func test_purchasePro_rechecksServerAndRCGrantAfterHeldIdentityTransition() async throws {
        for serverGrant in [true, false] {
            let fake = RevenueCatSessionFake(identity: "userA", originalID: "userA")
            let m = manager(fake, auth: AuthState("userA"))
            m.configureIdentityClientForTesting(fake)
            let gate = RevenueCatCallGate()
            fake.holdOfferings(gate)
            m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
            await gate.waitUntilEntered()
            XCTAssertFalse(m.isPro)
            let started = expectation(description: "purchase waits for held identity transition")
            let purchase = Task {
                started.fulfill()
                try await m.purchasePro()
            }
            await fulfillment(of: [started], timeout: 2)
            if serverGrant {
                await m.refreshEntitlement(fromServer: true)
            } else {
                fake.setSnapshot(RevenueCatSessionFake.info(isPro: true, originalID: "userA"))
            }
            await gate.release()
            try await purchase.value
            XCTAssertTrue(m.isPro)
            XCTAssertFalse(fake.callLog.contains { $0.hasPrefix("purchase(") },
                           "Pro granted while waiting must prevent a second sale (server: \(serverGrant))")
        }
    }

    func test_delegateChangedDuringHeldFetch_eventuallyPublishesCurrentFetch_notPayload() async throws {
        let fake = RevenueCatSessionFake(identity: "userA", originalID: "userA")
        let m = manager(fake, auth: AuthState("userA"))
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await m.waitForPendingIdentityTransitionForTesting()
        let before = fake.fetchPolicies.count
        var published: [Bool] = []
        m.onCurrentCustomerSnapshot = { _, info in published.append(info.entitlements["pro"]?.isActive == true) }
        let gate = RevenueCatCallGate()
        fake.holdInfo(gate)
        let trigger = RevenueCatSessionFake.info(originalID: "initial-trigger")
        let update = Task { await m.handleRevenueCatUpdate(trigger) }
        await gate.waitUntilEntered()
        let newer = RevenueCatSessionFake.info(isPro: true, originalID: "userA")
        fake.setSnapshot(newer)
        await m.handleRevenueCatUpdate(newer)
        XCTAssertFalse(m.rcIsPro, "pending delegate payload cannot grant before a validated fetch")
        XCTAssertTrue(published.isEmpty)
        await gate.release()
        await update.value
        XCTAssertEqual(fake.fetchPolicies.count, before + 2, "distinct in-flight update requires one follow-up current fetch")
        XCTAssertEqual(Array(fake.fetchPolicies.suffix(2)), [.fetchCurrent, .fetchCurrent])
        XCTAssertEqual(published, [false, true], "held older fetch and then fresh newer snapshot must publish in order")
        XCTAssertTrue(m.rcIsPro)
        await m.handleRevenueCatUpdate(newer)
        XCTAssertEqual(fake.fetchPolicies.count, before + 2, "follow-up fetch's delayed self-callback must be suppressed")
    }

    func test_purchasePro_refusesExactMacSKU_butPurchasesProPackage() async throws {
        for (sku, expectedCalls) in [("com.yourpods.mac.unlock", 0), ("pro_yearly", 1)] {
            let fake = RevenueCatSessionFake(identity: "userA", productID: sku)
            let m = manager(fake, auth: AuthState("userA"))
            m.configureIdentityClientForTesting(fake)
            m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
            await m.waitForPendingIdentityTransitionForTesting()
            do {
                try await m.purchasePro()
                if sku == "com.yourpods.mac.unlock" { XCTFail("Pro must refuse the actual Mac SKU") }
            } catch { if sku == "pro_yearly" { XCTFail("a real Pro package should be purchased: \(error)") } }
            XCTAssertEqual(fake.callLog.filter { $0.hasPrefix("purchase(") }.count, expectedCalls)
        }
    }

    func test_anonymousConfiguredSDK_cannotPurchaseOrRestorePro() async throws {
        let fake = RevenueCatSessionFake()
        let m = manager(fake)
        m.configureIdentityClientForTesting(fake)
        await m.fetchOfferings(eligibleForEarlyAdopter: false)
        do { try await m.purchasePro(); XCTFail("anonymous Pro purchase must be refused") } catch {}
        do { try await m.restorePurchases(); XCTFail("anonymous Pro restore must be refused") } catch {}
        XCTAssertFalse(fake.callLog.contains { $0.hasPrefix("purchase(") || $0 == "restore" })
    }

    func test_boundOperations_rejectLateSDKIdentityReplies_withoutPublishingSnapshot() async throws {
        for operation in ["offerings", "customerInfo", "purchase", "restore"] {
            let fake = RevenueCatSessionFake()
            let m = manager(fake)
            let context = try await prepared(m)
            let gate = RevenueCatCallGate()
            switch operation {
            case "offerings": fake.holdOfferings(gate)
            case "customerInfo": fake.holdInfo(gate)
            case "purchase": fake.holdPurchase(gate)
            default: fake.holdRestore(gate)
            }
            var published = 0
            m.onCurrentCustomerSnapshot = { _, _ in published += 1 }
            let task = Task {
                switch operation {
                case "offerings": _ = try await m.offerings(in: context)
                case "customerInfo": _ = try await m.customerInfo(in: context, fetchPolicy: .fetchCurrent)
                case "purchase":
                    let offerings = RevenueCatSessionFake.offerings(productID: "com.yourpods.mac.unlock")
                    let package = try XCTUnwrap(offerings.current?.availablePackages.first)
                    _ = try await m.purchase(package: package, in: context)
                default: _ = try await m.restore(in: context)
                }
            }
            await gate.waitUntilEntered()
            fake.setIdentity("different-client-identity")
            await gate.release()
            do { try await task.value; XCTFail("\(operation) must reject a reply after actual SDK identity changed") } catch {}
            XCTAssertEqual(published, 0)
            XCTAssertFalse(m.rcIsPro)
        }
    }

    func test_canceledSnapshot_doesNotPublishAfterSDKCompletes() async throws {
        let fake = RevenueCatSessionFake()
        let m = manager(fake)
        let context = try await prepared(m)
        let gate = RevenueCatCallGate()
        fake.holdInfo(gate)
        var published = 0
        m.onCurrentCustomerSnapshot = { _, _ in published += 1 }
        let task = Task { try await m.customerInfo(in: context, fetchPolicy: .fetchCurrent) }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()
        do { _ = try await task.value; XCTFail("canceled customer lookup must not deliver a snapshot") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(published, 0)
    }

    func test_existingProPurchase_lateSameUIDGenerationResult_neverRegrantsPro() async throws {
        let auth = AuthState("userA")
        let fake = RevenueCatSessionFake(identity: "userA", originalID: "userA")
        let m = manager(fake, auth: auth)
        m.configureIdentityClientForTesting(fake)
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await m.waitForPendingIdentityTransitionForTesting()
        fake.setSnapshot(RevenueCatSessionFake.info(isPro: true, originalID: "userA"))
        let gate = RevenueCatCallGate()
        fake.holdPurchase(gate)
        let purchase = Task { try await m.purchasePro() }
        await gate.waitUntilEntered()
        fake.setSnapshot(RevenueCatSessionFake.info(originalID: "userA"))
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await m.waitForPendingIdentityTransitionForTesting()
        await gate.release()
        _ = try? await purchase.value
        XCTAssertFalse(m.rcIsPro, "a response for an earlier generation cannot regrant Pro even when SDK ID matches")
    }

    func test_existingProOfferingFetch_lateAfterSignOut_neverRestoresOffering() async throws {
        let auth = AuthState("userA")
        let fake = RevenueCatSessionFake(identity: "userA", originalID: "userA")
        let m = manager(fake, auth: auth)
        m.configureIdentityClientForTesting(fake)
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await m.waitForPendingIdentityTransitionForTesting()
        let gate = RevenueCatCallGate()
        fake.holdOfferings(gate)
        let fetch = Task { await m.fetchOfferings(eligibleForEarlyAdopter: false) }
        await gate.waitUntilEntered()
        auth.uid = nil
        m.signOut()
        await m.waitForPendingIdentityTransitionForTesting()
        await gate.release()
        await fetch.value
        XCTAssertNil(m.currentOffering, "an outgoing account's late offering cannot survive sign-out")
    }

    func test_serverProNeverDoubleSells_evenWhenCurrentOfferingIsMac() async throws {
        let fake = RevenueCatSessionFake(identity: "userA", originalID: "userA", productID: "com.yourpods.mac.unlock")
        let m = manager(fake, auth: AuthState("userA"))
        m.configureIdentityClientForTesting(fake)
        await m.refreshEntitlement(fromServer: true)
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await m.waitForPendingIdentityTransitionForTesting()
        try await m.purchasePro()
        XCTAssertTrue(m.isPro)
        XCTAssertFalse(fake.callLog.contains { $0.hasPrefix("purchase(") })
    }

    func test_syncOnlyHistory_snapshotDoesNotGrantProOrAccountTier() async throws {
        let fake = RevenueCatSessionFake()
        fake.setSnapshot(RevenueCatSessionFake.info(syncHistory: true))
        let m = manager(fake)
        let suite = "test.rc-sync-isolation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .appStore)
        store.record(.syncUnlock())
        let cachedSync = store.records.unlocks
        var tiers = 0
        var snapshots = 0
        m.onAccountTier = { _, _, _ in tiers += 1 }
        m.onServerVerdict = { _, _ in tiers += 1 }
        m.onCurrentCustomerSnapshot = { _, _ in snapshots += 1 }
        let context = try await prepared(m)
        _ = try await m.customerInfo(in: context, fetchPolicy: .fetchCurrent)
        XCTAssertEqual(snapshots, 1)
        XCTAssertEqual(tiers, 0)
        XCTAssertFalse(m.isPro)
        XCTAssertEqual(store.records.unlocks, cachedSync)
        XCTAssertNil(store.records.macRevenueCatGrant)

    }
}

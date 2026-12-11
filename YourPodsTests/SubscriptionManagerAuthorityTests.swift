import RevenueCat
import XCTest
@testable import YourPods

/// Pins the server-authoritative, upgrade-only entitlement model in `SubscriptionManager`.
///
/// Background: a user who bought Pro on the **web** is Pro server-side,
/// but their local RevenueCat `customerInfo` may not reflect it yet. The old code set
/// `isPro` directly from RevenueCat in the delegate and the offline fallback, so a
/// server-confirmed Pro could be **downgraded** to non-Pro by a stale RevenueCat read —
/// showing the paywall to (and re-selling) an existing subscriber.
///
/// The model: `isPro == serverIsPro || rcIsPro`. The server verdict is authoritative;
/// RevenueCat may only *upgrade* (optimistic unlock right after an in-app purchase),
/// never *downgrade* a server-confirmed Pro.
@MainActor
final class SubscriptionManagerAuthorityTests: XCTestCase {

    private func proSession() throws -> ProSessionResponse {
        let json = #"{"user": {"id": "u1", "email": "a@b.com", "firebaseUid": "fuid"}, "appPassword": null, "isNewUser": false, "accountTier": "pro", "isEarlyAdopter": false, "isPro": true}"#
        return try JSONDecoder().decode(ProSessionResponse.self, from: Data(json.utf8))
    }

    private func syncSession() throws -> ProSessionResponse {
        let json = #"{"user": {"id": "u1", "email": "a@b.com", "firebaseUid": "fuid"}, "appPassword": null, "isNewUser": false, "accountTier": "sync", "isEarlyAdopter": false, "isPro": false}"#
        return try JSONDecoder().decode(ProSessionResponse.self, from: Data(json.utf8))
    }

    /// Per the sync contract, every /auth/session verdict reaches the queue-write gate — and
    /// only the server's verdict does. RevenueCat's optimistic unlock is not forwarded, because
    /// the server still refuses a free account's queue reads until the webhook lands.
    func test_serverSessionVerdict_isForwardedToTheQueueGate_revenueCatIsNot() throws {
        let m = SubscriptionManager()
        var forwarded: [Bool] = []
        m.onServerVerdict = { isPro, _ in forwarded.append(isPro) }

        m.applyServerSession(try syncSession())
        m.applyRevenueCatEntitlement(isActive: true)
        m.applyServerSession(try proSession())

        XCTAssertEqual(forwarded, [false, true])
    }

    /// The verdict travels with the account it describes. Sign-in applies the session
    /// BEFORE the new profile becomes active, so the gate must not file the verdict under
    /// whichever account happened to be active at that moment.
    func test_serverSessionVerdict_isForwardedWithTheSessionsAccount() throws {
        let m = SubscriptionManager()
        var accounts: [String?] = []
        m.onServerVerdict = { _, account in accounts.append(account) }

        m.applyServerSession(try syncSession())

        XCTAssertEqual(accounts, ["a@b.com"])
    }

    /// A stale RevenueCat "inactive" must NOT downgrade a server-confirmed Pro.
    func test_revenueCatInactive_doesNotDowngradeServerPro() throws {
        let m = SubscriptionManager()
        m.applyServerSession(try proSession())          // server: Pro
        XCTAssertTrue(m.isPro)

        m.applyRevenueCatEntitlement(isActive: false)   // stale RC read (e.g. web buyer)
        XCTAssertTrue(m.isPro, "RevenueCat must not downgrade a server-confirmed Pro")
    }

    /// RevenueCat active must upgrade an as-yet-not-Pro account (optimistic unlock
    /// immediately after an in-app purchase, before the webhook lands server-side).
    func test_revenueCatActive_upgradesBeforeServerConfirms() throws {
        let m = SubscriptionManager()
        m.applyServerSession(try syncSession())         // server: not Pro yet
        XCTAssertFalse(m.isPro)

        m.applyRevenueCatEntitlement(isActive: true)    // fresh in-app purchase
        XCTAssertTrue(m.isPro, "A fresh RevenueCat entitlement optimistically unlocks Pro")
    }

    /// Both sources negative → not Pro.
    func test_bothInactive_isNotPro() throws {
        let m = SubscriptionManager()
        m.applyServerSession(try syncSession())
        m.applyRevenueCatEntitlement(isActive: false)
        XCTAssertFalse(m.isPro)
    }

    /// Server Pro alone (no RevenueCat signal) → Pro. This is the web-buyer case:
    /// signed into the app, never purchased in-app, RevenueCat locally silent.
    func test_serverProAlone_isPro() throws {
        let m = SubscriptionManager()
        m.applyServerSession(try proSession())
        XCTAssertTrue(m.isPro, "A web subscriber is Pro from the server alone")
    }

    /// A later server session that says not-Pro (genuine downgrade — cancellation
    /// reflected server-side) does clear Pro, even if a prior RC signal was inactive.
    func test_serverDowngrade_clearsPro() throws {
        let m = SubscriptionManager()
        m.applyServerSession(try proSession())
        XCTAssertTrue(m.isPro)

        m.applyServerSession(try syncSession())         // server now says not Pro
        XCTAssertFalse(m.isPro, "An authoritative server downgrade clears Pro")
    }

    // MARK: - Unconfigured RevenueCat must never trap

    /// `Purchases.shared` is a trapping getter — it calls `fatalError` when
    /// `Purchases.configure` was never run. `configure` happens in exactly one place,
    /// `identify(firebaseUID:earlyAdopterPricingEligible:)`, which early-returns on an
    /// empty UID — so RevenueCat stays unconfigured for Vault, gPodder/Nextcloud, and
    /// any user whose launch `validateSession()` failed (offline). Those are precisely
    /// the non-Pro users the Settings → Pro nudge row shows the paywall to.
    ///
    /// A shipped crash (EXC_BREAKPOINT SIGTRAP):
    ///   `Purchases.shared.getter` → `SubscriptionManager.restorePurchases()`
    ///   → `ProPaywallView.restore()`
    ///
    /// Every entry point that touches `Purchases.shared` must be gated on
    /// `isConfigured` and fail as a recoverable error, never a trap.

    func test_restorePurchases_whenRevenueCatUnconfigured_throwsInsteadOfTrapping() async {
        let m = SubscriptionManager()
        XCTAssertFalse(m.isConfigured, "a fresh manager has not configured RevenueCat")
        do {
            try await m.restorePurchases()
            XCTFail("restorePurchases must throw when RevenueCat was never configured")
        } catch {
            guard case SubscriptionError.notConfigured = error else {
                return XCTFail("expected .notConfigured, got \(error)")
            }
        }
    }

    func test_purchasePro_whenRevenueCatUnconfigured_throwsInsteadOfTrapping() async {
        let m = SubscriptionManager()
        do {
            try await m.purchasePro()
            XCTFail("purchasePro must throw when RevenueCat was never configured")
        } catch {
            guard case SubscriptionError.notConfigured = error else {
                return XCTFail("expected .notConfigured, got \(error)")
            }
        }
    }

    /// The non-throwing entry points must degrade to a no-op rather than trapping.
    /// `refreshEntitlement()` with no server verdict falls through to
    /// `Purchases.shared.customerInfo()`; `fetchOfferings` hits `Purchases.shared.offerings()`.
    func test_nonThrowingEntryPoints_whenRevenueCatUnconfigured_areNoOps() async {
        let m = SubscriptionManager()

        await m.refreshEntitlement()          // must not trap
        await m.fetchOfferings(eligibleForEarlyAdopter: false)   // must not trap

        XCTAssertFalse(m.isPro, "an unconfigured manager cannot claim Pro")
        XCTAssertNil(m.currentOffering, "no offering can be loaded without configuration")
    }

    // MARK: - RevenueCat identity transition serialization

    /// Background: `identify()`'s logIn and its offerings+entitlement refresh, plus
    /// `signOut()`'s logOut, used to run as three independent unstructured `Task`s with no
    /// ordering between them. On a shared device, user A signs out and user B signs in;
    /// if `customerInfo()` resolved before the new `logIn` finished, B could inherit A's
    /// cached Pro entitlement (`isPro = serverIsPro || rcIsPro`) — paywall suppressed AND
    /// `purchasePro()`'s never-double-sell guard refuses B a real purchase.
    ///
    /// These tests drive the manager through `configureIdentityClientForTesting(_:)`
    /// against `FakeRevenueCatIdentityClient` (below) — a real seam added by this fix,
    /// not a bypass — so `identify()`/`signOut()` run their genuine "already configured"
    /// branches. The fake's `logIn`/`logOut` suspend on a continuation the test releases
    /// explicitly, so ordering is asserted by construction, never by a sleep.

    /// The core regression: switching from a Pro account (A) to a non-Pro account (B)
    /// must never let `customerInfo()` race ahead of `logIn` and read A's cached
    /// entitlement. Mid-transition (logIn(B) entered, not yet released), `rcIsPro` must
    /// already be the eagerly-cleared `false`, and `customerInfo` must not have fired.
    func test_identify_sequencesLogInBeforeCustomerInfo_neverLeaksPreviousIdentity() async throws {
        let fake = FakeRevenueCatIdentityClient()
        fake.setPro(true, forIdentity: "userA")
        fake.setPro(false, forIdentity: "userB")

        let m = SubscriptionManager(currentFirebaseUID: { fake.isAnonymous ? nil : fake.appUserID })
        m.configureIdentityClientForTesting(fake)

        // Establish A as Pro (a completed prior identify(A)).
        let enteredA = expectation(description: "logIn(A) entered")
        fake.onLogInEntered = { if $0 == "userA" { enteredA.fulfill() } }
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await fulfillment(of: [enteredA], timeout: 5)
        fake.releaseLogIn()
        await m.waitForPendingIdentityTransitionForTesting()
        XCTAssertTrue(m.isPro, "sanity: A is Pro after its own identify() completes")

        // Switch to B. logIn(B) is held open — assert the race is structurally closed
        // *before* releasing it.
        let enteredB = expectation(description: "logIn(B) entered")
        fake.onLogInEntered = { if $0 == "userB" { enteredB.fulfill() } }
        m.identify(firebaseUID: "userB", earlyAdopterPricingEligible: false)
        await fulfillment(of: [enteredB], timeout: 5)

        XCTAssertFalse(m.isPro, "rcIsPro must be eagerly cleared the moment the transition to B starts")
        XCTAssertEqual(fake.callLog.last, "logIn(userB)",
                        "nothing — least of all customerInfo — may run until logIn(B) resolves")

        fake.releaseLogIn()
        await m.waitForPendingIdentityTransitionForTesting()

        XCTAssertFalse(m.isPro, "B is not Pro — must not inherit A's stale entitlement")
        let calls = fake.callLog.filter { $0.hasPrefix("logIn") || $0.hasPrefix("customerInfo") }
        XCTAssertEqual(calls, ["logIn(userA)", "customerInfo(userA)", "logIn(userB)", "customerInfo(userB)"],
                       "logIn must always precede the customerInfo read for the same identity")
    }

    /// Design decision under test: an overlapping transition *waits* for whatever is
    /// already in flight rather than cancelling or interleaving with it. signOut() is
    /// called, then identify(B) is called while the logOut is still suspended — logIn(B)
    /// must not start until logOut finishes, and the final state must reflect B (the
    /// last-requested transition), not some interleaving of A/B.
    func test_overlappingTransitions_serializeInRequestOrder_signOutThenIdentify() async throws {
        let fake = FakeRevenueCatIdentityClient()
        fake.setPro(true, forIdentity: "userA")
        fake.setPro(false, forIdentity: "userB")

        let m = SubscriptionManager(currentFirebaseUID: { fake.isAnonymous ? nil : fake.appUserID })
        m.configureIdentityClientForTesting(fake)

        let enteredA = expectation(description: "logIn(A) entered")
        fake.onLogInEntered = { if $0 == "userA" { enteredA.fulfill() } }
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await fulfillment(of: [enteredA], timeout: 5)
        fake.releaseLogIn()
        await m.waitForPendingIdentityTransitionForTesting()
        XCTAssertTrue(m.isPro)

        // Rapid: signOut(), then identify(B), while logOut is still in flight.
        let enteredLogOut = expectation(description: "logOut entered")
        fake.onLogOutEntered = { enteredLogOut.fulfill() }
        m.signOut()
        await fulfillment(of: [enteredLogOut], timeout: 5)
        XCTAssertFalse(m.isPro, "signOut clears rcIsPro synchronously")

        m.identify(firebaseUID: "userB", earlyAdopterPricingEligible: false)
        XCTAssertFalse(fake.callLog.contains { $0.hasPrefix("logIn(userB)") },
                       "logIn(B) must wait for the in-flight signOut, never interleave with it")

        let enteredB = expectation(description: "logIn(B) entered")
        fake.onLogInEntered = { if $0 == "userB" { enteredB.fulfill() } }
        fake.releaseLogOut()
        await fulfillment(of: [enteredB], timeout: 5)
        fake.releaseLogIn()
        await m.waitForPendingIdentityTransitionForTesting()

        XCTAssertFalse(m.isPro, "final state reflects B, the last-requested transition")
        let calls = fake.callLog.filter { $0.hasPrefix("logIn") || $0 == "logOut" }
        XCTAssertEqual(calls, ["logIn(userA)", "logOut", "logIn(userB)"],
                       "transitions apply strictly in the order they were requested")
    }

    /// Failure path: if RevenueCat's `logIn` throws, `rcIsPro` must be left at the
    /// eagerly-cleared `false` (the safe value — never re-adopt the previous identity's
    /// entitlement), and the offerings+entitlement refresh must be skipped for this
    /// transition rather than running against a RevenueCat identity that may not have
    /// actually switched.
    func test_logInThrows_leavesRcIsProAtSafeFalse_andSkipsEntitlementRefresh() async throws {
        let fake = FakeRevenueCatIdentityClient()
        fake.setPro(true, forIdentity: "userA")

        let m = SubscriptionManager(currentFirebaseUID: { fake.isAnonymous ? nil : fake.appUserID })
        m.configureIdentityClientForTesting(fake)

        let enteredA = expectation(description: "logIn(A) entered")
        fake.onLogInEntered = { if $0 == "userA" { enteredA.fulfill() } }
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await fulfillment(of: [enteredA], timeout: 5)
        fake.releaseLogIn()
        await m.waitForPendingIdentityTransitionForTesting()
        XCTAssertTrue(m.isPro)

        let enteredB = expectation(description: "logIn(B) entered")
        fake.onLogInEntered = { if $0 == "userB" { enteredB.fulfill() } }
        m.identify(firebaseUID: "userB", earlyAdopterPricingEligible: false)
        await fulfillment(of: [enteredB], timeout: 5)
        XCTAssertFalse(m.isPro, "eagerly cleared the moment the transition to B starts")

        fake.releaseLogIn(throwing: FakeRevenueCatIdentityClientError.simulatedLogInFailure)
        await m.waitForPendingIdentityTransitionForTesting()

        XCTAssertFalse(m.isPro, "a failed logIn must leave rcIsPro at the safe (false) value")
        XCTAssertFalse(fake.callLog.contains { $0.hasPrefix("customerInfo(userB)") },
                       "a failed logIn must skip the entitlement refresh for this transition")
    }

    /// The RevenueCat *delegate* — `purchases(_:
    /// receivedUpdated:)`, wired through `handleRevenueCatUpdate` — writes `rcIsPro` on its
    /// own unstructured `Task`, entirely outside `enqueueIdentityTransition`'s serialized
    /// queue. A callback carrying the PREVIOUS identity's `CustomerInfo` — emitted before,
    /// during, or (as tested here) even *after* a switch has already completed correctly —
    /// must never be able to set `rcIsPro = true` for the new identity. This is the same
    /// defect the serialization exists to close, reached by a path the Task-serialization
    /// alone does not cover.
    func test_delegateUpdate_forPreviousIdentity_isDiscardedAfterSwitchCompletes() async throws {
        let fake = FakeRevenueCatIdentityClient()
        fake.setPro(true, forIdentity: "userA")
        fake.setPro(false, forIdentity: "userB")

        let m = SubscriptionManager(currentFirebaseUID: { fake.isAnonymous ? nil : fake.appUserID })
        m.configureIdentityClientForTesting(fake)

        // A signs in, is Pro.
        let enteredA = expectation(description: "logIn(A) entered")
        fake.onLogInEntered = { if $0 == "userA" { enteredA.fulfill() } }
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await fulfillment(of: [enteredA], timeout: 5)
        fake.releaseLogIn()
        await m.waitForPendingIdentityTransitionForTesting()
        XCTAssertTrue(m.isPro, "sanity: A is Pro")

        // Switch to B — let the *entire* serialized transition finish for real, so B's own
        // state is already correct before the straggler arrives.
        let enteredB = expectation(description: "logIn(B) entered")
        fake.onLogInEntered = { if $0 == "userB" { enteredB.fulfill() } }
        m.identify(firebaseUID: "userB", earlyAdopterPricingEligible: false)
        await fulfillment(of: [enteredB], timeout: 5)
        fake.releaseLogIn()
        await m.waitForPendingIdentityTransitionForTesting()
        XCTAssertFalse(m.isPro, "sanity: B is correctly not Pro once its own transition completes")

        // A straggling RevenueCat delegate callback now arrives, carrying A's stale
        // isActive: true CustomerInfo — this is the exact path `enqueueIdentityTransition`
        // does not cover, since the real delegate spawns its own unstructured Task.
        let staleInfoForA = FakeRevenueCatIdentityClient.makeCustomerInfo(isPro: true, identity: "userA")
        await m.handleRevenueCatUpdate(staleInfoForA)

        XCTAssertFalse(m.isPro, "a delegate update for a PREVIOUS identity must never re-enable Pro for the current one")
        XCTAssertFalse(m.rcIsPro, "rcIsPro specifically must not be re-set by a stale-identity delegate callback")
    }

    /// `restorePurchases()` applies its `CustomerInfo`
    /// unconditionally too — structurally identical to the delegate hole closed above,
    /// and reachable in production: `ProPaywallView`'s Restore button runs on a detached
    /// `Task { await restore() }` (not the `.task {}` modifier, so leaving the view does
    /// not cancel it), and neither paywall presentation applies
    /// `.interactiveDismissDisabled()`, so the sheet is swipe-dismissible mid-call. Account
    /// A can tap Restore, dismiss the sheet, and switch to account B before A's restore
    /// resolves; A's real (Pro) entitlement landing late must not apply to B.
    func test_restorePurchases_forPreviousIdentity_isDiscardedAfterSwitchCompletes() async throws {
        let fake = FakeRevenueCatIdentityClient()
        fake.setPro(true, forIdentity: "userA")
        fake.setPro(false, forIdentity: "userB")

        let m = SubscriptionManager(currentFirebaseUID: { fake.isAnonymous ? nil : fake.appUserID })
        m.configureIdentityClientForTesting(fake)

        // A signs in, is Pro.
        let enteredA = expectation(description: "logIn(A) entered")
        fake.onLogInEntered = { if $0 == "userA" { enteredA.fulfill() } }
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await fulfillment(of: [enteredA], timeout: 5)
        fake.releaseLogIn()
        await m.waitForPendingIdentityTransitionForTesting()
        XCTAssertTrue(m.isPro, "sanity: A is Pro")

        // A taps Restore on the paywall — held open, simulating the in-flight window a
        // swipe-dismissed sheet and a detached Task leave open in production.
        let enteredRestoreForA = expectation(description: "restorePurchases(A) entered")
        fake.onRestoreEntered = { if $0 == "userA" { enteredRestoreForA.fulfill() } }
        let restoreTask = Task { try await m.restorePurchases() }
        await fulfillment(of: [enteredRestoreForA], timeout: 5)

        // Meanwhile: A dismisses the sheet and switches to B. Let B's entire transition
        // finish for real before the stale restore resolves.
        let enteredB = expectation(description: "logIn(B) entered")
        fake.onLogInEntered = { if $0 == "userB" { enteredB.fulfill() } }
        m.identify(firebaseUID: "userB", earlyAdopterPricingEligible: false)
        await fulfillment(of: [enteredB], timeout: 5)
        fake.releaseLogIn()
        await m.waitForPendingIdentityTransitionForTesting()
        XCTAssertFalse(m.isPro, "sanity: B is correctly not Pro once its own transition completes")

        // A's stale restore now resolves.
        fake.releaseRestore()
        do {
            try await restoreTask.value
            XCTFail("a stale restore must be rejected")
        } catch {
            guard case SubscriptionError.staleSession = error else { return XCTFail("expected stale session, got \(error)") }
        }

        XCTAssertFalse(m.isPro, "a restore resolving for a PREVIOUS identity must never re-enable Pro for the current one")
        XCTAssertFalse(m.rcIsPro, "rcIsPro specifically must not be re-set by a stale-identity restore")
    }

    /// `refreshEntitlement()`'s RevenueCat fallback
    /// reads a `CustomerInfo` and applies it via the raw `applyRevenueCatEntitlement`,
    /// bypassing `applyRevenueCatEntitlementIfCurrent` entirely — even though it runs
    /// inside the serialized queue. Being queued only orders *transitions*; it does not
    /// make an OLDER transition's payload belong to the identity a NEWER transition has
    /// already switched to.
    ///
    /// Sequence: `identify(A)` enqueues T_A; `identify(B)` arrives before T_A finishes
    /// (clears `rcIsPro`, repoints `expectedAppUserID` to B, enqueues T_B behind T_A).
    /// T_A runs first: `logIn(A)` succeeds, `refreshEntitlement()` reads A's
    /// `CustomerInfo` and — the bug — sets `rcIsPro = true` even though
    /// `expectedAppUserID` is already B. T_B then runs: `logIn(B)` throws (the already-
    /// handled failure path), so T_B returns early and never refreshes for B. Final
    /// state: `rcIsPro` is left holding A's leaked `true` for identity B. Needs the
    /// logIn(B)-throws combination — without it, B's own successful refresh would
    /// overwrite the leak — but `logIn` throwing is exactly the case the code already
    /// has a handler for.
    func test_refreshEntitlement_forOlderTransition_doesNotLeakIntoNewerIdentity_whenNewerLogInFails() async throws {
        let fake = FakeRevenueCatIdentityClient()
        fake.setPro(true, forIdentity: "userA")
        fake.setPro(false, forIdentity: "userB")

        let m = SubscriptionManager(currentFirebaseUID: { fake.isAnonymous ? nil : fake.appUserID })
        m.configureIdentityClientForTesting(fake)

        // T_A: identify(A), held open at logIn(A).
        let enteredA = expectation(description: "logIn(A) entered")
        fake.onLogInEntered = { if $0 == "userA" { enteredA.fulfill() } }
        m.identify(firebaseUID: "userA", earlyAdopterPricingEligible: false)
        await fulfillment(of: [enteredA], timeout: 5)

        // T_B: identify(B) queued behind T_A, before T_A has finished.
        m.identify(firebaseUID: "userB", earlyAdopterPricingEligible: false)
        XCTAssertFalse(m.isPro, "eagerly cleared the moment the transition to B starts")

        // Let T_A run to completion: logIn(A) succeeds, then ITS OWN
        // fetchOfferings+refreshEntitlement runs against A's CustomerInfo — this is the
        // window the bug lives in, entirely before T_B's logIn(B) is even called.
        let enteredB = expectation(description: "logIn(B) entered")
        fake.onLogInEntered = { if $0 == "userB" { enteredB.fulfill() } }
        fake.releaseLogIn()
        await fulfillment(of: [enteredB], timeout: 5)

        // T_B's logIn(B) now fails — the handled-failure path, which skips B's own
        // offerings/entitlement refresh entirely.
        fake.releaseLogIn(throwing: FakeRevenueCatIdentityClientError.simulatedLogInFailure)
        await m.waitForPendingIdentityTransitionForTesting()

        XCTAssertFalse(m.isPro, "A's entitlement, read by an older transition, must never leak into B just because B's own logIn failed")
        XCTAssertFalse(m.rcIsPro, "rcIsPro specifically must not be left holding A's value for identity B")
    }

    // MARK: - The refused-session message (subs-3)

    /// `.staleSession` is thrown when RevenueCat's identity never settled (a failed `logIn`), and when a purchase result
    /// is discarded because the identity changed mid-purchase. Its description was `CancellationError().localizedDescription`,
    /// so the paywall alert read "The operation couldn't be completed. (Swift.CancellationError error 1.)". It now
    /// says something a listener can act on, in all five shipping languages.
    func test_staleSession_hasALocalizedMessage_notTheCancellationString() throws {
        let description = try XCTUnwrap(SubscriptionError.staleSession.errorDescription)
        XCTAssertNotEqual(description, CancellationError().localizedDescription)
        XCTAssertFalse(description.contains("CancellationError"), description)
        XCTAssertFalse(description.isEmpty)

        let key = "subscription.error.sessionNotConfirmed"
        let source = try String(contentsOf: LocalizationCatalogFixture.repositoryRoot
            .appendingPathComponent("YourPods/YourPods/Services/SubscriptionManager.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("String(localized: \"\(key)\""), "the message is a localized key, not a literal")
        let catalog = try LocalizationCatalogFixture.load("YourPods/YourPods/Localizable.xcstrings")
        let entry = try XCTUnwrap(LocalizationCatalogFixture.strings(in: catalog)[key] as? [String: Any], "catalog key \(key)")
        let localizations = entry["localizations"] as? [String: [String: Any]] ?? [:]
        for language in ["en", "de", "es", "fr", "it", "nl"] {
            let unit = localizations[language]?["stringUnit"] as? [String: String]
            XCTAssertEqual(unit?["state"], "translated", language)
            XCTAssertFalse((unit?["value"] ?? "").isEmpty, language)
        }
    }
}

// MARK: - FakeRevenueCatIdentityClient

/// Deterministic fake for `RevenueCatIdentityProviding`, used only by
/// `SubscriptionManagerAuthorityTests`. `logIn`/`logOut` suspend on a continuation the
/// test resumes explicitly (`releaseLogIn`/`releaseLogOut`) — never a sleep — so tests
/// can pause mid-transition to inspect state, or prove a fast `customerInfo()` never
/// races ahead of a slow `logIn()`. `onLogInEntered`/`onLogOutEntered` fire synchronously
/// the instant the call is entered (before suspending), so tests can `await
/// fulfillment(of:)` an expectation instead of guessing when the fake is ready.
private final class FakeRevenueCatIdentityClient: RevenueCatIdentityProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var proByIdentity: [String: Bool] = [:]
    private var currentIdentity = "$anonymous"
    private var pendingLogIn: CheckedContinuation<Void, Never>?
    private var pendingLogOut: CheckedContinuation<Void, Never>?
    private var pendingRestore: CheckedContinuation<Void, Never>?
    private var logInErrorToThrow: Error?

    private(set) var callLog: [String] = []

    var onLogInEntered: ((String) -> Void)?
    var onLogOutEntered: (() -> Void)?
    var onRestoreEntered: ((String) -> Void)?

    func setPro(_ isPro: Bool, forIdentity identity: String) {
        lock.lock(); defer { lock.unlock() }
        proByIdentity[identity] = isPro
    }

    /// Resumes a `logIn` call currently suspended waiting to be released.
    func releaseLogIn(throwing error: Error? = nil) {
        lock.lock()
        logInErrorToThrow = error
        let continuation = pendingLogIn
        pendingLogIn = nil
        lock.unlock()
        continuation?.resume()
    }

    /// Resumes a `logOut` call currently suspended waiting to be released.
    func releaseLogOut() {
        lock.lock()
        let continuation = pendingLogOut
        pendingLogOut = nil
        lock.unlock()
        continuation?.resume()
    }

    /// Resumes a `restorePurchases` call currently suspended waiting to be released.
    func releaseRestore() {
        lock.lock()
        let continuation = pendingRestore
        pendingRestore = nil
        lock.unlock()
        continuation?.resume()
    }

    func logIn(_ appUserID: String) async throws -> (customerInfo: CustomerInfo, created: Bool) {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            callLog.append("logIn(\(appUserID))")
            pendingLogIn = continuation
            lock.unlock()
            onLogInEntered?(appUserID)
        }
        let errorToThrow = lock.withLock { () -> Error? in
            let error = logInErrorToThrow
            logInErrorToThrow = nil
            return error
        }
        if let errorToThrow { throw errorToThrow }
        let isPro = lock.withLock { () -> Bool in
            currentIdentity = appUserID
            return proByIdentity[appUserID] ?? false
        }
        return (Self.makeCustomerInfo(isPro: isPro, identity: appUserID), false)
    }

    func logOut() async throws -> CustomerInfo {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            callLog.append("logOut")
            pendingLogOut = continuation
            lock.unlock()
            onLogOutEntered?()
        }
        lock.withLock { currentIdentity = "$anonymous" }
        return Self.makeCustomerInfo(isPro: false, identity: "$anonymous")
    }

    var appUserID: String { lock.withLock { currentIdentity } }
    var isAnonymous: Bool { appUserID == "$anonymous" }
    func customerInfo(fetchPolicy: CacheFetchPolicy) async throws -> CustomerInfo { try await customerInfo() }

    func customerInfo() async throws -> CustomerInfo {
        let (identity, isPro) = lock.withLock { () -> (String, Bool) in
            let identity = currentIdentity
            let isPro = proByIdentity[identity] ?? false
            callLog.append("customerInfo(\(identity))")
            return (identity, isPro)
        }
        return Self.makeCustomerInfo(isPro: isPro, identity: identity)
    }

    /// Never exercised for a resolved value — every test's fake offerings call is
    /// expected to fail gracefully (`fetchOfferings` logs and continues), since these
    /// tests are about identity/entitlement sequencing, not offerings content.
    func offerings() async throws -> Offerings {
        lock.withLock { callLog.append("offerings") }
        throw FakeRevenueCatIdentityClientError.offeringsNotSupported
    }

    /// Captures the identity (and its Pro state) at the moment `restorePurchases` is
    /// *invoked*, then suspends — mirroring a real in-flight StoreKit restore, which
    /// resolves with the entitlement of whoever requested it, not whoever the app has
    /// since switched to. `releaseRestore()` resumes it; the returned `CustomerInfo`
    /// reflects the identity captured at call time even if `currentIdentity` has since
    /// changed underneath it.
    func restorePurchases() async throws -> CustomerInfo {
        let (capturedIdentity, capturedIsPro) = lock.withLock { () -> (String, Bool) in
            let capturedIdentity = currentIdentity
            let capturedIsPro = proByIdentity[capturedIdentity] ?? false
            callLog.append("restorePurchases(\(capturedIdentity))")
            return (capturedIdentity, capturedIsPro)
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            pendingRestore = continuation
            lock.unlock()
            onRestoreEntered?(capturedIdentity)
        }
        return Self.makeCustomerInfo(isPro: capturedIsPro, identity: capturedIdentity)
    }

    /// Not exercised by any test — `purchasePro()`'s success path needs a real
    /// `Package`/`StoreProduct`, which RevenueCat's SDK does not offer a unit-testing
    /// initializer for (unlike `CustomerInfo`/`EntitlementInfo`).
    /// Implemented only so `FakeRevenueCatIdentityClient` satisfies the protocol.
    func purchase(package: Package) async throws -> PurchaseResultData {
        let (identity, isPro) = lock.withLock { () -> (String, Bool) in
            let identity = currentIdentity
            let isPro = proByIdentity[identity] ?? false
            callLog.append("purchase(\(identity))")
            return (identity, isPro)
        }
        return (transaction: nil, customerInfo: Self.makeCustomerInfo(isPro: isPro, identity: identity), userCancelled: false)
    }

    /// `fileprivate` (not `private`) so the test class in this same file can construct
    /// stand-alone `CustomerInfo` fixtures too — e.g. a stale delegate payload that never
    /// went through this fake's `logIn`/`logOut`/`customerInfo`.
    fileprivate static func makeCustomerInfo(isPro: Bool, identity: String) -> CustomerInfo {
        let entitlements: [String: EntitlementInfo] = isPro ? [
            "pro": EntitlementInfo(
                identifier: "pro",
                isActive: true,
                willRenew: true,
                periodType: .normal,
                store: .appStore,
                productIdentifier: "pro_yearly",
                isSandbox: true,
                ownershipType: .purchased
            )
        ] : [:]
        return CustomerInfo(
            entitlements: EntitlementInfos(entitlements: entitlements),
            requestDate: Date(),
            firstSeen: Date(),
            originalAppUserId: identity
        )
    }
}

private enum FakeRevenueCatIdentityClientError: Error {
    case simulatedLogInFailure
    case offeringsNotSupported
}

import Foundation
import RevenueCat
import os

// ─── YourPods Sync ───────────────────────────────────────────────────────
// SubscriptionManager wraps RevenueCat for in-app purchase management.
// The server (sync.yourpods.app) is the source of truth for Pro entitlements.
// RevenueCat handles Apple receipt validation and fires webhooks to the server.
// ─────────────────────────────────────────────────────────────────────────

/// Owns the sole RevenueCat identity session and the authenticated Pro projection.
///
/// The app checks entitlement from the server (`validateSession`) as the primary
/// source. RevenueCat entitlements are a local fallback for offline/edge cases.
@MainActor
@Observable
final class SubscriptionManager: NSObject {

    /// The server's authoritative Pro verdict (from `/auth/session`). The server is the
    /// single source of truth; this is the floor that RevenueCat may never pull down.
    private(set) var serverIsPro: Bool = false

    /// The local RevenueCat entitlement view. Used only to *upgrade* — e.g. optimistic
    /// unlock right after an in-app purchase, before the webhook reaches the server.
    /// A stale/inactive RevenueCat read must never downgrade a server-confirmed Pro
    /// (for example a web subscriber whose local `customerInfo` hasn't refreshed).
    private(set) var rcIsPro: Bool = false

    /// Whether the current user has an active Pro subscription.
    /// Server-authoritative, upgrade-only: Pro if the server says so OR RevenueCat has a
    /// fresh local entitlement. RevenueCat can raise this but never lower it below the
    /// server's verdict.
    var isPro: Bool { serverIsPro || rcIsPro }

    /// The YourPods Ultra flag as `/auth/session` last reported it.
    ///
    /// ADVISORY, never a gate: it is `ProSessionResponse.isUltra` (the flag, true only together with Pro)
    /// and may be five minutes stale in either direction. The enriched 402 (`requiredTier:"ultra"`) on an
    /// Ultra route stays authoritative, and `UltraStore` is the only reader that acts on this. Absent from
    /// the session means false. Unpersisted: false until the first session answers after a launch. Cleared
    /// by `signOut()` and by `revokeUltraAdvisory()`; neither fires `onUltraAdvisoryChanged`.
    private(set) var ultraAdvisory: Bool = false

    /// Whether the server's Ultra ratings switch was on when `/auth/session` last answered (the sync contract `ultraRatingsOpen`).
    ///
    /// ADVISORY, never a gate: the `403 ratings_closed` on a feedback route is. Read only by `UltraStore.ratingsOpenAdvisory`, for the
    /// data-transparency ratings row. The same switch for every account, so only `signOut()` clears it: `revokeUltraAdvisory()` (an
    /// Ultra 402) says nothing about it. Absent from the session means false. Unpersisted: false until the first session answers
    /// after a launch.
    private(set) var ultraRatingsOpen: Bool = false

    /// Called with every `/auth/session` Pro verdict except the Ultra-only account's (see
    /// `applyServerSession`). Wired at launch to
    /// `PlayerManager.recordQueueEntitlement(isPro:)`, which records it for every
    /// Pro-only sync surface — queue, settings, groups and notes — and every session validation (launch, sign-in, onboarding) funnels
    /// through `applyServerSession`. Server verdict only: RevenueCat's optimistic
    /// unlock does not make the server accept Pro writes. The session's email travels
    /// with it, because at sign-in the account's profile is not active yet and the
    /// verdict must be filed under the account it describes.
    @ObservationIgnored var onServerVerdict: (@MainActor (_ isPro: Bool, _ account: String?) -> Void)?

    /// Called with every `/auth/session` Ultra answer (`ProSessionResponse.isUltra`, so also `false`) and the
    /// session's email, AFTER `onServerVerdict`. The email travels with it for the reason it travels with
    /// `onServerVerdict`: at sign-in the account's profile is not active yet, so the receiver must file the
    /// flag under the account it describes. Wired by `YourPodsApp` to `UltraStore.advisoryDidChange(isUltra:account:)`.
    /// Never fired by `signOut()` or `revokeUltraAdvisory()`.
    @ObservationIgnored var onUltraAdvisoryChanged: (@MainActor (_ isUltra: Bool, _ account: String?) -> Void)?

    /// Called with every `/auth/session` answer's `ultraPurgedAt` (nil when absent) and the session's email, the Ultra-only account's
    /// included (client duty 1). Wired by `YourPodsApp` to `UltraHistoryPurger.purgeTimeArrived`.
    @ObservationIgnored var onUltraPurgeTime: (@MainActor (_ purgedAt: String?, _ account: String?) -> Void)?

    /// Called with every `/auth/session` tier, after `onServerVerdict`, with the session's email.
    /// Wired by `YourPodsApp` to `EntitlementStore.recordAccountTier(_:isPro:account:)`.
    @ObservationIgnored var onAccountTier: (@MainActor (_ tier: String?, _ isPro: Bool, _ account: String?) -> Void)?

    /// Whether a session's email is the Ultra-only account: the saved YourPods profile the Ultra-only mode names,
    /// which is never the sync profile. That account's Pro verdict describes it, never the active sync profile, so
    /// `applyServerSession` does not fire `onServerVerdict` for it. Wired by `YourPodsApp` to the Ultra account resolver; the
    /// default answers false for every email, which is today's behaviour.
    @ObservationIgnored var isUltraOnlyAccount: @MainActor (String?) -> Bool = { _ in false }

    /// Called at the end of `signOut()`. Every Firebase sign-out in the app calls `signOut()` right after
    /// `FirebaseAuthProvider.signOut()`, so this is where the app learns the Firebase session ended. Wired by `YourPodsApp` to
    /// `UltraAccountResolver.noteAccountStateChanged()`: an Ultra-only account signed out has no client, and the
    /// store must hear it. A sign-in reaches the resolver the same way, through `onSignedIn` (`firebaseSignedIn()`), as soon as
    /// Firebase has authenticated and before the sign-in's session check; the session answer (`onUltraAdvisoryChanged`) follows.
    @ObservationIgnored var onSignedOut: (@MainActor () -> Void)?

    /// Called by `firebaseSignedIn()`. Wired by `YourPodsApp` to `UltraAccountResolver.noteAccountStateChanged()`, like
    /// `onSignedOut`: an Ultra-only account signed in again has a client at once, even when the sign-in's session check fails.
    @ObservationIgnored var onSignedIn: (@MainActor () -> Void)?

    /// The app's one Firebase sign-in (`SyncSetupConnector.signIn`) authenticated. Says nothing to RevenueCat: `identify` does
    /// that once the session names the Firebase UID.
    func firebaseSignedIn() {
        onSignedIn?()
    }

    /// Whether RevenueCat has been configured this launch. Configure runs exactly once;
    /// subsequent identity changes go through `logIn`/`logOut`.
    ///
    /// **Read this before touching `Purchases.shared` anywhere.** That getter is a
    /// trapping `fatalError` when `Purchases.configure` never ran, and configure happens
    /// in signed-in `identify` or explicit Mac purchase-session preparation.
    /// Unsigned free launches stay idle, so Vault, gPodder/Nextcloud, and offline users can reach the
    /// paywall unconfigured, and they are exactly who the Pro nudge targets.
    /// Shipped crash, 2.0.5: `Purchases.shared.getter` →
    /// `restorePurchases()` → `ProPaywallView.restore()`.
    private(set) var isConfigured = false

    /// Whether a purchase is currently in progress.
    private(set) var isPurchasing: Bool = false

    /// Last purchase error message for display.
    private(set) var purchaseError: String?

    /// The current RevenueCat offering (product + pricing info).
    private(set) var currentOffering: Offering?

    /// RevenueCat's dedicated `ultra` offering. Loaded by `fetchOfferings`, cleared with `currentOffering`.
    private(set) var ultraOffering: Offering?

    /// Whether the current validated RevenueCat snapshot for the signed-in YourPods account has the `ultra` entitlement active: the
    /// listener has paid for Ultra, and the server may not have heard yet (its webhook can take over a minute).
    ///
    /// It shows "being confirmed" in place of Buy and prompts a session check (`UltraOfferModel`), and `purchaseUltra()` refuses a
    /// second purchase while it is true; that is all. It NEVER turns Ultra on: `ultraAdvisory` is the server's answer alone, `rcIsPro`
    /// is untouched by it, and nothing unlocks an Ultra feature on it. Set where a validated snapshot is applied (`applyCurrentSnapshot`, which the identity transition, the delegate, a purchase
    /// and a restore all reach); cleared with `ultraOffering` on every identity change, sign-out included.
    private(set) var rcHasUltraEntitlement = false

    private static let logger = Logger(subsystem: "com.yourpods", category: "subscription")
    private static let ultraLogger = Logger(subsystem: "com.yourpods", category: "ultra")

    private static let apiKey = "YOUR_REVENUECAT_API_KEY"

    // MARK: - RevenueCat Identity Seam

    @ObservationIgnored var identityClientOverride: RevenueCatIdentityProviding?
    @ObservationIgnored private var configuredClient: RevenueCatIdentityProviding?
    private var identityClient: RevenueCatIdentityProviding? {
        guard isConfigured else { return nil }
        return identityClientOverride ?? configuredClient
    }

    @ObservationIgnored private let configureClient: (@MainActor (String?) -> RevenueCatIdentityProviding)?
    @ObservationIgnored private let currentFirebaseUID: @MainActor () -> String?
    @ObservationIgnored private var identityTransitionTask: Task<Void, Never>?
    @ObservationIgnored private var identityTransitionPending = false
    @ObservationIgnored private var expectedAppUserID: String?
    @ObservationIgnored private var identityGeneration = UUID()
    @ObservationIgnored private var settledGeneration: UUID?
    @ObservationIgnored private var delegateRefreshing = false
    @ObservationIgnored private var delegateRefreshTrigger: (generation: UUID, info: CustomerInfo)?
    @ObservationIgnored private var delegatePendingUpdate: (generation: UUID, info: CustomerInfo)?
    @ObservationIgnored private var lastValidatedSnapshot: (context: RevenueCatPurchaseContext, info: CustomerInfo, active: Set<String>)?
    /// The accounts whose missing `ultra` offering has been fetched again in this launch (`retryUltraOfferingIfMissing`). Never cleared.
    @ObservationIgnored private var ultraOfferingRetried: Set<String> = []

    /// Validated SDK customer snapshots for the independent Mac license projection.
    /// This never sends a server/account-tier verdict.
    @ObservationIgnored var onCurrentCustomerSnapshot: (@MainActor (RevenueCatPurchaseContext, CustomerInfo) -> Void)?

    init(configureClient: (@MainActor (String?) -> RevenueCatIdentityProviding)? = nil,
         currentFirebaseUID: @escaping @MainActor () -> String? = { FirebaseAuthProvider().currentUserID }) {
        self.configureClient = configureClient
        self.currentFirebaseUID = currentFirebaseUID
        super.init()
    }

    private var authenticatedFirebaseUID: String? {
        guard let uid = currentFirebaseUID(), !uid.isEmpty else { return nil }
        return uid
    }

    private func configureIfNeeded(appUserID: String?) {
        guard !isConfigured else { return }
        let client: RevenueCatIdentityProviding
        if let configureClient {
            client = configureClient(appUserID)
        } else {
            // A previously configured process must retain its sole SDK instance.
            if Purchases.isConfigured {
                client = Purchases.shared
            } else {
                client = Purchases.configure(with: .builder(withAPIKey: Self.apiKey)
                    .with(appUserID: appUserID).build())
            }
        }
        configuredClient = client
        isConfigured = true
        if let purchases = client as? Purchases { purchases.delegate = self }
        Self.logger.info("RevenueCat configured for purchase session")
    }

    /// Preserve the server-first Firebase identity and ordered SDK transitions for Pro.
    func identify(firebaseUID: String, earlyAdopterPricingEligible: Bool) {
        guard !firebaseUID.isEmpty else {
            Self.logger.error("identify called with empty Firebase UID — skipping")
            return
        }
        configureIfNeeded(appUserID: firebaseUID)
        requestIdentity(firebaseUID, earlyAdopterPricingEligible: earlyAdopterPricingEligible)
    }

    /// Detach SDK identity after actual account sign-out; the cached Mac license is independent.
    func signOut() {
        serverIsPro = false
        ultraAdvisory = false
        ultraRatingsOpen = false
        requestIdentity(nil)
        onSignedOut?()
    }

    private func identityMatches(_ uid: String?, client: RevenueCatIdentityProviding) -> Bool {
        if let uid { return !client.isAnonymous && client.appUserID == uid }
        return client.isAnonymous
    }

    private func requestIdentity(_ uid: String?, earlyAdopterPricingEligible: Bool? = nil) {
        expectedAppUserID = uid
        identityGeneration = UUID()
        settledGeneration = nil
        lastValidatedSnapshot = nil
        delegatePendingUpdate = nil
        rcIsPro = false
        currentOffering = nil
        ultraOffering = nil
        rcHasUltraEntitlement = false
        guard let client = identityClient else { return }
        let generation = identityGeneration
        identityTransitionPending = true
        enqueueIdentityTransition { [self] in
            defer {
                if generation == identityGeneration { identityTransitionPending = false }
            }
            do {
                if let uid {
                    if !identityMatches(uid, client: client) { _ = try await client.logIn(uid) }
                } else if !client.isAnonymous {
                    _ = try await client.logOut()
                }
            } catch {
                Self.logger.error("RevenueCat identity transition failed: \(error.localizedDescription)")
                return
            }
            guard generation == identityGeneration,
                  expectedAppUserID == uid, authenticatedFirebaseUID == uid,
                  identityMatches(uid, client: client) else {
                Self.logger.info("RevenueCat transition discarded — identity changed")
                return
            }
            settledGeneration = generation
            if let eligible = earlyAdopterPricingEligible {
                await fetchOfferings(eligibleForEarlyAdopter: eligible)
                guard generation == identityGeneration, (try? currentContext())?.generation == generation else {
                    Self.logger.info("RevenueCat refresh skipped — transition changed during offerings")
                    return
                }
                await refreshEntitlement()
            }
        }
    }

    /// Owned SDK transitions finish in request order, regardless of caller cancellation.
    private func enqueueIdentityTransition(_ operation: @escaping @MainActor () async -> Void) {
        let previous = identityTransitionTask
        identityTransitionTask = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }

    /// Waits for RevenueCat's identity transition, when one is running, so what it loads (the offerings, the snapshot) belongs to
    /// the account just identified. Never throws: a cancelled wait is logged and returns, and the caller reads what has settled.
    func waitForIdentityTransitionIfPending() async {
        do {
            try await waitForIdentityTransition()
        } catch {
            Self.logger.info("Identity transition wait ended early: \(error.localizedDescription)")
        }
    }

    private func waitForIdentityTransition() async throws {
        try Task.checkCancellation()
        guard let task = identityTransitionTask else { return }
        let waiter = RevenueCatTransitionWaiter()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter.register(continuation)
                Task {
                    await task.value
                    waiter.finish(.success(()))
                }
            }
            try Task.checkCancellation()
        } onCancel: {
            waiter.finish(.failure(CancellationError()))
        }
    }

    /// Configure lazily for an explicit Mac purchase/restore and align to actual Firebase auth.
    func prepareMacPurchaseSession() async throws -> RevenueCatPurchaseContext {
        try Task.checkCancellation()
        let uid = authenticatedFirebaseUID
        configureIfNeeded(appUserID: uid)
        guard let client = identityClient else { throw SubscriptionError.notConfigured }
        if expectedAppUserID != uid || (!identityTransitionPending &&
            (settledGeneration != identityGeneration || !identityMatches(uid, client: client))) {
            requestIdentity(uid)
        }
        try await waitForIdentityTransition()
        return try currentContext()
    }

    private func currentContext() throws -> RevenueCatPurchaseContext {
        guard let client = identityClient, settledGeneration == identityGeneration,
              authenticatedFirebaseUID == expectedAppUserID,
              identityMatches(expectedAppUserID, client: client) else {
            Self.logger.info("RevenueCat session refused — identity not settled")
            throw SubscriptionError.staleSession
        }
        return RevenueCatPurchaseContext(appUserID: client.appUserID, generation: identityGeneration,
            authenticatedFirebaseUID: expectedAppUserID)
    }

    /// The operation still belongs to the current intended auth and actual SDK identity.
    func isCurrent(_ context: RevenueCatPurchaseContext) -> Bool {
        guard let client = identityClient else { return false }
        return context.generation == identityGeneration && settledGeneration == identityGeneration &&
            context.authenticatedFirebaseUID == expectedAppUserID &&
            context.authenticatedFirebaseUID == authenticatedFirebaseUID &&
            context.appUserID == client.appUserID && identityMatches(expectedAppUserID, client: client)
    }

    private func validatedClient(in context: RevenueCatPurchaseContext) throws -> RevenueCatIdentityProviding {
        try Task.checkCancellation()
        guard isCurrent(context), let client = identityClient else {
            Self.logger.info("RevenueCat operation discarded — stale purchase session")
            throw SubscriptionError.staleSession
        }
        return client
    }

    /// Fetch offerings without accepting a result from a different purchase session.
    func offerings(in context: RevenueCatPurchaseContext) async throws -> Offerings {
        let client = try validatedClient(in: context)
        let result = try await client.offerings()
        _ = try validatedClient(in: context)
        return result
    }

    /// Fetch and publish only a snapshot validated against the captured current session.
    func customerInfo(in context: RevenueCatPurchaseContext, fetchPolicy: CacheFetchPolicy) async throws -> CustomerInfo {
        let client = try validatedClient(in: context)
        let result = try await client.customerInfo(fetchPolicy: fetchPolicy)
        _ = try validatedClient(in: context)
        applyCurrentSnapshot(result, in: context)
        return result
    }

    /// Retain normal SDK purchase completion and reject a late result after identity changes.
    func purchase(package: Package, in context: RevenueCatPurchaseContext) async throws -> PurchaseResultData {
        let client = try validatedClient(in: context)
        let result = try await client.purchase(package: package)
        _ = try validatedClient(in: context)
        if !result.userCancelled { applyCurrentSnapshot(result.customerInfo, in: context) }
        return result
    }

    /// Restore the shared receipt and publish only its validated current customer snapshot.
    func restore(in context: RevenueCatPurchaseContext) async throws -> CustomerInfo {
        let client = try validatedClient(in: context)
        let result = try await client.restorePurchases()
        _ = try validatedClient(in: context)
        applyCurrentSnapshot(result, in: context)
        return result
    }

    private func applyCurrentSnapshot(_ customerInfo: CustomerInfo, in context: RevenueCatPurchaseContext) {
        guard isCurrent(context), !Task.isCancelled else {
            Self.logger.info("RevenueCat snapshot discarded — stale or cancelled session")
            return
        }
        lastValidatedSnapshot = (context, customerInfo, Set(customerInfo.entitlements.active.keys))
        // Original customer ID can remain anonymous after aliasing. Pro needs current auth.
        if context.authenticatedFirebaseUID != nil {
            applyRevenueCatEntitlement(isActive: customerInfo.entitlements["pro"]?.isActive == true)
            // "Paid, awaiting the server" only: never `ultraAdvisory`, which is the session's answer alone.
            rcHasUltraEntitlement = customerInfo.entitlements[UltraPurchasePolicy.entitlementID]?.isActive == true
        }
        onCurrentCustomerSnapshot?(context, customerInfo)
    }

    func waitForPendingIdentityTransitionForTesting() async {
        await identityTransitionTask?.value
    }

    func configureIdentityClientForTesting(_ client: RevenueCatIdentityProviding) {
        identityClientOverride = client
        isConfigured = true
    }

    // MARK: - Entitlement

    /// Refresh subscription status. A server value sets the authoritative floor; a nil
    /// value only consults RevenueCat's local cache to *upgrade* (never downgrade).
    ///
    /// - Parameter serverIsPro: If provided, becomes the authoritative server verdict.
    ///   If nil, check RevenueCat's local entitlement cache (upgrade-only).
    func refreshEntitlement(fromServer serverIsPro: Bool? = nil) async {
        if let serverIsPro {
            self.serverIsPro = serverIsPro
            Self.logger.info("Pro status from server: \(serverIsPro)")
            return
        }

        guard isConfigured else {
            Self.logger.info("refreshEntitlement: RevenueCat not configured — keeping server verdict")
            return
        }
        do {
            let context = try currentContext()
            guard context.authenticatedFirebaseUID != nil else {
                Self.logger.info("refreshEntitlement skipped — no authenticated Pro identity")
                return
            }
            _ = try await customerInfo(in: context, fetchPolicy: .cachedOrFetched)
        } catch {
            Self.logger.error("Failed to check RevenueCat entitlement: \(error.localizedDescription)")
        }
    }

    /// Apply Pro entitlement from a server `/auth/session` response.
    ///
    /// The server is the source of truth for Pro (see file header). Call this right
    /// after `validateSession()` on sign-in and on launch so the account's Pro status
    /// is reflected immediately — otherwise `isPro` stays false and the upgrade
    /// nag/paywall shows even for an account that already has Pro.
    ///
    /// The Ultra-only account's session describes that account, never the
    /// active sync profile: for it `isPro`, the Ultra advisory and the ratings flag are set
    /// and `onUltraAdvisoryChanged` and `onAccountTier` fire as for any session, but
    /// `onServerVerdict` does not, because its receiver forgets the queue's Pro period and
    /// claims the active profile's single tier-memory slot.
    ///
    /// - Parameter accountOnly: `true` applies the session as the Ultra-only account's even
    ///   before the mode names it (a sign-in applies the session before the profile is
    ///   saved and the mode is set). `false`, the default, leaves the choice to
    ///   `isUltraOnlyAccount`.
    @MainActor
    func applyServerSession(_ session: ProSessionResponse, accountOnly: Bool = false) {
        serverIsPro = session.isProEntitled
        ultraAdvisory = session.isUltra
        ultraRatingsOpen = session.ultraRatingsOpen ?? false
        if accountOnly || isUltraOnlyAccount(session.user.email) {
            Self.ultraLogger.notice("⟦ULTRA⟧ session for the Ultra-only account: no Pro verdict filed for the active profile (accountOnly=\(accountOnly, privacy: .public))")
        } else {
            onServerVerdict?(session.isProEntitled, session.user.email)
        }
        onUltraAdvisoryChanged?(session.isUltra, session.user.email)
        onAccountTier?(session.accountTier, session.isProEntitled, session.user.email)
        onUltraPurgeTime?(session.ultraPurgedAt, session.user.email)
        Self.logger.info("Pro status from /auth/session: isPro=\(self.serverIsPro), tier=\(session.accountTier ?? "nil"), earlyAdopter=\(session.isEarlyAdopter ?? false)")
    }

    /// Clears the Ultra advisory without firing `onUltraAdvisoryChanged`. Its only caller is
    /// `UltraStore.handle(_:startedIn:context:)`, on the two 402s that disable Ultra, which
    /// disables the store in the same step. It touches nothing else: an Ultra refusal is never a Pro
    /// verdict, and the next `/auth/session` answer is applied as sent.
    func revokeUltraAdvisory() {
        ultraAdvisory = false
    }

    /// Apply a RevenueCat entitlement signal (delegate update, purchase, restore, or the
    /// offline fallback). This only ever moves the *local* RevenueCat view — it can
    /// upgrade `isPro`, but because the server verdict is OR'd in, it can never downgrade
    /// a server-confirmed Pro.
    @MainActor
    func applyRevenueCatEntitlement(isActive: Bool) {
        rcIsPro = isActive
    }

    private func delegateSnapshotsEqual(_ lhs: CustomerInfo, _ rhs: CustomerInfo) -> Bool {
        lhs.isEqual(rhs) && Set(lhs.entitlements.active.keys) == Set(rhs.entitlements.active.keys)
    }

    private func delegateSnapshotAlreadySeen(_ customerInfo: CustomerInfo) -> Bool {
        guard let last = lastValidatedSnapshot, isCurrent(last.context) else { return false }
        // Suppression only: payload equality never proves account identity or a grant.
        return last.info.isEqual(customerInfo) && last.active == Set(customerInfo.entitlements.active.keys)
    }

    /// Unscoped SDK pushes request current fetches after owned identity transitions settle.
    /// Retain a distinct in-flight trigger, but suppress duplicates and a fetch's own
    /// delayed callback so reconciliation cannot become a self-sustaining refresh loop.
    func handleRevenueCatUpdate(_ customerInfo: CustomerInfo) async {
        guard isConfigured else {
            Self.logger.info("RevenueCat delegate ignored — SDK not configured")
            return
        }
        if delegateRefreshing {
            if let trigger = delegateRefreshTrigger, trigger.generation == identityGeneration,
               delegateSnapshotsEqual(trigger.info, customerInfo) {
                Self.logger.debug("RevenueCat delegate coalesced duplicate refresh trigger")
            } else {
                delegatePendingUpdate = (identityGeneration, customerInfo)
                Self.logger.debug("RevenueCat delegate retained changed refresh trigger")
            }
            return
        }
        guard !delegateSnapshotAlreadySeen(customerInfo) else {
            Self.logger.debug("RevenueCat delegate ignored — already validated snapshot")
            return
        }
        delegateRefreshing = true
        delegateRefreshTrigger = (identityGeneration, customerInfo)
        defer {
            delegateRefreshing = false
            delegateRefreshTrigger = nil
            delegatePendingUpdate = nil
        }
        var trigger = customerInfo
        while true {
            do {
                try await waitForIdentityTransition()
                // The transition may have fetched this snapshot while the callback waited.
                if !delegateSnapshotAlreadySeen(trigger) {
                    let context = try currentContext()
                    delegateRefreshTrigger = (context.generation, trigger)
                    _ = try await self.customerInfo(in: context, fetchPolicy: .fetchCurrent)
                }
            } catch {
                Self.logger.error("RevenueCat delegate refresh failed: \(error.localizedDescription)")
            }
            let pending = delegatePendingUpdate
            delegatePendingUpdate = nil
            guard let pending, pending.generation == identityGeneration,
                  !delegateSnapshotAlreadySeen(pending.info) else { return }
            trigger = pending.info
            delegateRefreshTrigger = pending
        }
    }

    // MARK: - Purchase

    /// Purchase the Pro subscription via RevenueCat.
    ///
    /// Never double-sells: if the account is already Pro (e.g. bought on web and the
    /// server session already unlocked it), this is a no-op. Callers should suppress the
    /// paywall for entitled users too; this is the last-line guard.
    @MainActor
    func purchasePro() async throws {
        guard !isPro else {
            Self.logger.info("purchasePro skipped — already Pro (never double-sell)")
            return
        }
        guard isConfigured else {
            Self.logger.error("purchasePro: RevenueCat not configured")
            throw SubscriptionError.notConfigured
        }
        try await waitForIdentityTransition()
        guard !isPro else {
            Self.logger.info("purchasePro skipped — Pro confirmed during identity transition")
            return
        }
        let context = try currentContext()
        guard context.authenticatedFirebaseUID != nil else {
            Self.logger.info("purchasePro refused — anonymous Mac session cannot purchase Pro")
            throw SubscriptionError.notConfigured
        }
        guard let offering = currentOffering, let package = offering.availablePackages.first,
              package.storeProduct.productIdentifier != MacUnlockPolicy.macUnlockProductID,
              !UltraPlan.allCases.map(UltraPurchasePolicy.productID(for:)).contains(package.storeProduct.productIdentifier) else {
            Self.logger.info("purchasePro refused — missing Pro package, or Mac or Ultra SKU, in current offering")
            throw SubscriptionError.noProductAvailable
        }

        isPurchasing = true
        purchaseError = nil
        defer { isPurchasing = false }
        do {
            _ = try await purchase(package: package, in: context)
        } catch {
            purchaseError = error.localizedDescription
            Self.logger.error("Purchase failed: \(error.localizedDescription)")
            throw error
        }
    }

    /// Restore Pro only for an authenticated matching shared SDK session.
    @MainActor
    func restorePurchases() async throws {
        guard isConfigured else {
            Self.logger.error("restorePurchases: RevenueCat not configured")
            throw SubscriptionError.notConfigured
        }
        try await waitForIdentityTransition()
        let context = try currentContext()
        guard context.authenticatedFirebaseUID != nil else {
            Self.logger.info("restorePurchases refused — no authenticated Pro identity")
            throw SubscriptionError.notConfigured
        }
        do {
            _ = try await restore(in: context)
        } catch {
            Self.logger.error("Restore failed: \(error.localizedDescription)")
            throw error
        }
    }

    // MARK: - Ultra purchase

    /// The monthly Ultra package's localized price, or nil when the `ultra` offering or its monthly product has not loaded.
    var ultraDisplayPrice: String? { ultraPackage(for: .monthly)?.localizedPriceString }

    /// The yearly Ultra price and its saving over monthly, or nil unless both the monthly and the yearly package resolve from the
    /// `ultra` offering. Whether yearly is offered at all is the server's flag and `UltraOfferPolicy`'s, not this.
    var ultraYearlyPrice: UltraYearlyPrice? {
        guard let monthly = ultraPackage(for: .monthly), let yearly = ultraPackage(for: .yearly) else { return nil }
        return UltraYearlyPrice(display: yearly.localizedPriceString,
                                savingPercent: UltraYearlyPrice.savingPercent(monthly: monthly.storeProduct.price,
                                                                              yearly: yearly.storeProduct.price))
    }

    /// The `ultra` offering's package for `plan`, chosen by exact product id.
    private func ultraPackage(for plan: UltraPlan) -> Package? {
        guard let packages = ultraOffering?.availablePackages,
              let index = UltraPurchasePolicy.packageIndex(productIDs: packages.map(\.storeProduct.productIdentifier), plan: plan) else {
            return nil
        }
        return packages[index]
    }

    /// Buy the Ultra product for `plan` from the `ultra` offering. Without a plan it buys monthly.
    ///
    /// Unlike `purchasePro()` it never returns early on `isPro`: the Ultra product also carries RevenueCat's `pro`, and a Pro
    /// account is who buys it most. It refuses (`.unavailable`) when RevenueCat is not configured, the session already says
    /// Ultra, RevenueCat's settled snapshot already shows the `ultra` entitlement (`rcHasUltraEntitlement`: paid, awaiting the
    /// server), the identity is not an authenticated YourPods account, or the `ultra` offering lacks the plan's product. The result's
    /// snapshot raises `rcIsPro` as a Pro purchase does. It never sets `ultraAdvisory`, whatever entitlements the snapshot
    /// carries: only `/auth/session` turns Ultra on.
    @MainActor
    func purchaseUltra(plan: UltraPlan = .monthly) async -> UltraPurchaseOutcome {
        guard isConfigured else {
            Self.ultraLogger.info("purchaseUltra refused — RevenueCat not configured")
            return .unavailable
        }
        guard !ultraAdvisory else {
            Self.ultraLogger.info("purchaseUltra refused — the session already says Ultra")
            return .unavailable
        }
        var sdkPurchaseCalled = false
        do {
            try await waitForIdentityTransition()
            guard !ultraAdvisory else {
                Self.ultraLogger.info("purchaseUltra refused — Ultra confirmed during identity transition")
                return .unavailable
            }
            // Paid, awaiting the server: a second purchase would charge again for what the server has yet to confirm.
            guard !rcHasUltraEntitlement else {
                Self.ultraLogger.info("purchaseUltra refused — RevenueCat already shows Ultra; awaiting the server")
                return .unavailable
            }
            let context = try currentContext()
            guard context.authenticatedFirebaseUID != nil else {
                Self.ultraLogger.info("purchaseUltra refused — no authenticated YourPods account")
                return .unavailable
            }
            guard let package = ultraPackage(for: plan) else {
                Self.ultraLogger.info("purchaseUltra refused — no Ultra \(plan.rawValue, privacy: .public) package in the ultra offering")
                return .unavailable
            }
            isPurchasing = true
            defer { isPurchasing = false }
            sdkPurchaseCalled = true
            let result = try await purchase(package: package, in: context)
            return result.userCancelled ? .cancelled : .purchased
        } catch {
            let outcome = Self.ultraOutcome(for: error, afterSDKPurchaseCall: sdkPurchaseCalled)
            Self.logUltraEnding("purchaseUltra", outcome, error)
            return outcome
        }
    }

    /// Restore through `restorePurchases()`, mapped like a purchase: `.purchased` when the restore completes,
    /// `.otherAccount` when RevenueCat says the receipt belongs to another app user id, `.unavailable` when RevenueCat is not
    /// configured or no YourPods account is signed in. It never sets `ultraAdvisory`.
    @MainActor
    func restoreUltra() async -> UltraPurchaseOutcome {
        do {
            try await restorePurchases()
            return .purchased
        } catch {
            let outcome = Self.ultraOutcome(for: error, afterSDKPurchaseCall: false)
            Self.logUltraEnding("restoreUltra", outcome, error)
            return outcome
        }
    }

    /// The one mapping from a thrown purchase or restore error to an `UltraPurchaseOutcome`.
    ///
    /// `ErrorCode` cases checked against the pinned purchases-ios 5.95.0 (`Package.resolved`). The receipt belongs to another
    /// app user id: `receiptAlreadyInUseError`, `receiptInUseByOtherSubscriberError`. `purchaseBelongsToOtherUser` is a web
    /// purchase token, not a receipt, so it stays `.failed`. So does `staleSession` (the account changed, perhaps after a
    /// charge), so the listener sees a message rather than nothing. `notConfigured` is `restorePurchases()` refusing an
    /// unconfigured SDK or an anonymous identity.
    ///
    /// `afterSDKPurchaseCall`: a `CancellationError` once the SDK purchase call was made means the caller's task was cancelled
    /// while the App Store sheet was up. The SDK completes regardless and may have charged, so it is `.failed`, never the
    /// `.cancelled` of a dismissed sheet (which the SDK reports itself, as `userCancelled` or `purchaseCancelledError`).
    private static func ultraOutcome(for error: Error, afterSDKPurchaseCall: Bool) -> UltraPurchaseOutcome {
        if error is CancellationError { return afterSDKPurchaseCall ? .failed : .cancelled }
        if case SubscriptionError.notConfigured = error { return .unavailable }
        switch (error as NSError).asErrorCode {
        case .purchaseCancelledError: return .cancelled
        case .paymentPendingError: return .pending
        case .receiptAlreadyInUseError, .receiptInUseByOtherSubscriberError: return .otherAccount
        default: return .failed
        }
    }

    /// Expected endings (`.cancelled`, `.pending`, `.unavailable`) log at info; the rest at error.
    private static func logUltraEnding(_ operation: StaticString, _ outcome: UltraPurchaseOutcome, _ error: Error) {
        let name = "\(operation)"
        switch outcome {
        case .cancelled, .pending, .unavailable:
            ultraLogger.info("\(name, privacy: .public) ended \(String(describing: outcome), privacy: .public): \(error.localizedDescription)")
        case .purchased, .otherAccount, .failed:
            ultraLogger.error("\(name, privacy: .public) ended \(String(describing: outcome), privacy: .public): \(error.localizedDescription)")
        }
    }

    // MARK: - Offerings

    /// Fetch the appropriate offering based on early-adopter pricing eligibility.
    ///
    /// Eligibility is a **server** decision (`earlyAdopterPricingEligible` from
    /// `/auth/session`), never derived locally, so web and app agree on who gets the early-adopter price.
    /// Eligible users see the `early_adopter` offering; everyone else sees the
    /// `default` offering. The dedicated `ultra` offering is kept beside it.
    func fetchOfferings(eligibleForEarlyAdopter: Bool) async {
        guard isConfigured else {
            Self.logger.info("fetchOfferings: RevenueCat not configured — skipping")
            return
        }
        do {
            let context = try currentContext()
            guard context.authenticatedFirebaseUID != nil else {
                Self.logger.info("fetchOfferings skipped — no authenticated Pro identity")
                return
            }
            let result = try await offerings(in: context)
            if eligibleForEarlyAdopter, let earlyBird = result.offering(identifier: "early_adopter") {
                currentOffering = earlyBird
            } else {
                currentOffering = result.current
            }
            ultraOffering = result.offering(identifier: UltraPurchasePolicy.offeringID)
        } catch {
            Self.logger.error("Failed to fetch offerings: \(error.localizedDescription)")
        }
    }

    /// Fetches the `ultra` offering once more when it is missing ("If it is missing when Settings appears, retry once"):
    /// only once RevenueCat's identity has settled for a signed-in account, and at most once per launch per account. A call that cannot
    /// send the fetch (not configured, signed out, the identity transition and its own fetch still running) does not use the account's
    /// once. It sets only `ultraOffering`: the Pro offering is chosen by the server's early-adopter verdict, which this does not know.
    func retryUltraOfferingIfMissing() async {
        guard ultraOffering == nil, isConfigured, !identityTransitionPending,
              let context = try? currentContext(), let uid = context.authenticatedFirebaseUID else { return }
        guard ultraOfferingRetried.insert(uid).inserted else {
            Self.ultraLogger.debug("ultra offering: already fetched again for this account in this launch")
            return
        }
        Self.ultraLogger.info("ultra offering missing: fetching offerings once more")
        do {
            let result = try await offerings(in: context)
            ultraOffering = result.offering(identifier: UltraPurchasePolicy.offeringID)
        } catch {
            Self.ultraLogger.error("ultra offering retry failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Pricing Helpers

    /// Localized price string for display (e.g., "$X.XX/year").
    var localizedPrice: String? {
        currentOffering?.availablePackages.first?.localizedPriceString
    }

    /// The subscription period description (e.g., "year").
    var periodDescription: String? {
        currentOffering?.availablePackages.first?.storeProduct.subscriptionPeriod?.periodDescription
    }

    /// The product RevenueCat's current offering sells, so StoreKit can say whether its trial is open.
    var currentProductID: String? {
        currentOffering?.availablePackages.first?.storeProduct.productIdentifier
    }
}

// MARK: - RevenueCat Identity Client Protocol

/// Narrow seam over the RevenueCat operations `SubscriptionManager` needs — identity
/// transitions, current SDK identity, fetch-policy customer snapshots and offerings plus the purchase-flow
/// entry points (`purchase`/`restorePurchases`) that also resolve to a `CustomerInfo` and
/// therefore need the same captured-session guard. `Purchases` already implements these
/// (via `PurchasesType`) with identical signatures, so the retroactive conformance below
/// is a no-op — it exists solely so tests can substitute a controllable fake instead of
/// the real, process-global, configure-once `Purchases.shared` singleton (which traps if
/// `Purchases.configure` never ran).
protocol RevenueCatIdentityProviding: AnyObject, Sendable {
    func logIn(_ appUserID: String) async throws -> (customerInfo: CustomerInfo, created: Bool)
    func logOut() async throws -> CustomerInfo
    var appUserID: String { get }
    var isAnonymous: Bool { get }
    func customerInfo() async throws -> CustomerInfo
    func customerInfo(fetchPolicy: CacheFetchPolicy) async throws -> CustomerInfo
    func offerings() async throws -> Offerings
    func purchase(package: Package) async throws -> PurchaseResultData
    func restorePurchases() async throws -> CustomerInfo
}

extension Purchases: RevenueCatIdentityProviding {}

// MARK: - PurchasesDelegate

extension SubscriptionManager: PurchasesDelegate {
    nonisolated func purchases(_ purchases: Purchases, receivedUpdated customerInfo: CustomerInfo) {
        Task { @MainActor in
            await self.handleRevenueCatUpdate(customerInfo)
        }
    }
}

// MARK: - Launch session check retry

/// Bookkeeping for retrying the launch `POST /auth/session` check after it failed.
///
/// The check sets `SubscriptionManager.serverIsPro` and configures RevenueCat (`identify`), and
/// `SubscriptionManager` is recreated every launch. One offline cold launch (a flight, a tunnel) used to leave
/// a paying Pro user shown the upgrade prompt, and Subscribe / Restore refusing to run, until the next cold
/// launch. A failure now arms one retry per foreground, up to `maxRetries`, and a retry never overlaps the
/// attempt before it. Pure value logic, so the cap is unit-tested; the app owns one instance.
struct LaunchSessionCheckRetry: Equatable {
    /// Retries after the launch attempt. Each retry waits for a foreground, so the cap is also what stops a
    /// persistently failing check from being re-sent forever.
    static let maxRetries = 3

    /// The last attempt failed, so a foreground should try again.
    private(set) var needsRetry = false
    /// Retries started so far.
    private(set) var retriesUsed = 0
    /// An attempt is running.
    private(set) var inFlight = false

    /// An attempt is starting (the launch one, or a claimed retry).
    mutating func begin() { inFlight = true }

    /// The attempt ended. `succeeded: true` also covers "nothing to check" (no YourPods client wired).
    mutating func finish(succeeded: Bool) {
        inFlight = false
        needsRetry = !succeeded
    }

    /// Whether a foreground should retry now. When it returns true the retry is counted and in flight.
    mutating func claimRetry() -> Bool {
        guard needsRetry, !inFlight, retriesUsed < Self.maxRetries else { return false }
        retriesUsed += 1
        inFlight = true
        return true
    }
}

// MARK: - Errors

enum SubscriptionError: LocalizedError {
    case noProductAvailable
    /// RevenueCat was never configured this launch — see `SubscriptionManager.isConfigured`.
    case notConfigured
    case staleSession

    var errorDescription: String? {
        switch self {
        case .noProductAvailable:
            return "No subscription product is currently available. Please try again later."
        case .staleSession:
            // Shown in the paywall alert verbatim. It used to be `CancellationError().localizedDescription`, a raw
            // Swift string, for a failure that is not a cancellation: the account's RevenueCat identity never settled,
            // or a purchase result was discarded because the identity changed mid-purchase (the listener may have been
            // charged, hence the Restore Purchases pointer).
            return String(localized: "subscription.error.sessionNotConfirmed",
                          defaultValue: "We couldn't confirm your YourPods account. Check your connection and try again. If you were charged, choose Restore Purchases.",
                          comment: "Alert text in the paywall when Subscribe or Restore Purchases cannot run because the signed-in YourPods account could not be confirmed (no connection, or the account changed during the purchase). 'YourPods' is a product name and is never translated. 'Restore Purchases' must match the translation of that button on the same screen.")
        case .notConfigured:
            return "Sign in to your YourPods account to buy or restore a subscription."
        }
    }
}

// MARK: - Ultra purchase policy

/// Which RevenueCat offering and App Store product sell YourPods Ultra.
enum UltraPurchasePolicy {
    /// The monthly product, the one sold before the yearly plan.
    static let productID = "com.asecretcompany.yourpods.ultra.monthly"
    /// The yearly product: same subscription group and level as monthly, no introductory offer.
    static let yearlyProductID = "com.asecretcompany.yourpods.ultra.yearly"
    static let offeringID = "ultra"
    /// The RevenueCat entitlement the Ultra product grants (beside `pro`). Read only for `rcHasUltraEntitlement`.
    static let entitlementID = "ultra"

    /// The App Store product that sells `plan`.
    static func productID(for plan: UltraPlan) -> String {
        switch plan {
        case .monthly: productID
        case .yearly: yearlyProductID
        }
    }

    /// Index of the monthly Ultra package among an offering's product ids; nil when absent.
    static func packageIndex(productIDs: [String]) -> Int? { packageIndex(productIDs: productIDs, plan: .monthly) }

    /// Index of `plan`'s package among an offering's product ids, by exact product id (never by position); nil when absent.
    static func packageIndex(productIDs: [String], plan: UltraPlan) -> Int? { productIDs.firstIndex(of: productID(for: plan)) }
}

/// Which Ultra App Store plan to buy. Both are sold from the `ultra` offering, each by its own product id.
enum UltraPlan: String, CaseIterable, Sendable { case monthly, yearly }

/// The Ultra yearly plan's price as this device's App Store shows it, and what it saves against twelve monthly payments.
struct UltraYearlyPrice: Equatable, Sendable {
    /// The yearly product's localized price, e.g. "$X.XX".
    let display: String
    /// Whole percent saved against twelve months of the monthly price; nil when it saves less than 1%.
    let savingPercent: Int?

    /// `floor((1 − yearly / (12 × monthly)) × 100)`, from the two App Store prices (never server cents). Rounded down so the
    /// saving is never overstated; nil when either price is not positive or the result is under 1.
    static func savingPercent(monthly: Decimal, yearly: Decimal) -> Int? {
        guard monthly > 0, yearly > 0 else { return nil }
        var percent = (1 - yearly / (12 * monthly)) * 100
        var floored = Decimal()
        NSDecimalRound(&floored, &percent, 0, .down)
        let whole = NSDecimalNumber(decimal: floored).intValue
        return whole >= 1 ? whole : nil
    }
}

/// How an Ultra purchase or restore ended. Only the server session ever turns Ultra on.
enum UltraPurchaseOutcome: Equatable, Sendable { case purchased, cancelled, pending, otherAccount, unavailable, failed }

// MARK: - StoreProduct Extension

private extension SubscriptionPeriod {
    var periodDescription: String {
        switch unit {
        case .month: return value == 1 ? "month" : "\(value) months"
        case .year: return value == 1 ? "year" : "\(value) years"
        case .week: return value == 1 ? "week" : "\(value) weeks"
        case .day: return value == 1 ? "day" : "\(value) days"
        @unknown default: return ""
        }
    }
}


struct RevenueCatPurchaseContext: Sendable, Equatable {
    let appUserID: String
    let generation: UUID
    let authenticatedFirebaseUID: String?
}

@MainActor
protocol RevenueCatSessionProviding: AnyObject {
    func prepareMacPurchaseSession() async throws -> RevenueCatPurchaseContext
    func isCurrent(_ context: RevenueCatPurchaseContext) -> Bool
    func offerings(in context: RevenueCatPurchaseContext) async throws -> Offerings
    func customerInfo(in context: RevenueCatPurchaseContext, fetchPolicy: CacheFetchPolicy) async throws -> CustomerInfo
    func purchase(package: Package, in context: RevenueCatPurchaseContext) async throws -> PurchaseResultData
    func restore(in context: RevenueCatPurchaseContext) async throws -> CustomerInfo
}

extension SubscriptionManager: RevenueCatSessionProviding {}


/// Cancellation and SDK completion race on this once-only continuation, never on the SDK task.
// Concurrency-safety: result and continuation are protected by lock; resumes happen after unlocking.
private final class RevenueCatTransitionWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var continuation: CheckedContinuation<Void, Error>?

    func register(_ continuation: CheckedContinuation<Void, Error>) {
        let finished: Result<Void, Error>? = lock.withLock {
            if let result { return result }
            self.continuation = continuation
            return nil
        }
        if let finished { continuation.resume(with: finished) }
    }

    func finish(_ result: Result<Void, Error>) {
        let waiting = lock.withLock {
            guard self.result == nil else { return nil as CheckedContinuation<Void, Error>? }
            self.result = result
            let waiting = continuation
            continuation = nil
            return waiting
        }
        waiting?.resume(with: result)
    }
}

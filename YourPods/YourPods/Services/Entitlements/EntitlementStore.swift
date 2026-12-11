import Foundation
import Observation
import os

/// What the App Store check found.
enum PurchaseCheckOutcome: Equatable, Sendable {
    /// Bought the paid app before the cutoff. Sync is unlocked for good.
    case preFreeBuyer
    /// A verified App Store record, dated after the cutoff. Buy may be offered.
    case notABuyer
    /// Not an App Store build (TestFlight, Xcode): the purchase date means nothing. Buy may be offered.
    case notApplicable
    /// No verified answer. Offer Try Again and Restore, never Buy.
    case unknown
}

/// Why sync is, or is not, unlocked on this device, in the order the status line names it.
enum SyncAccessStatus: Equatable, Sendable {
    /// Bought the paid app, or was syncing when 26.10 first ran.
    case includedWithPurchase
    /// Source P: owns the Sync Unlock.
    case unlocked
    /// The signed-in YourPods account has Pro.
    case includedWithPro
    /// Source A: a YourPods account on this device that the server says is unlocked.
    case includedWithAccount
    case locked
}

/// The server's last word on one YourPods account.
enum AccountVerdict: String, Codable, Sendable {
    case unlocked
    case locked
}

/// A saved direct Apple Sync purchase (source P). Legacy Mac rows decode without granting access.
struct UnlockRecord: Codable, Equatable, Sendable {
    var environment: StoreEnvironment
    var transactionID: UInt64
    var originalTransactionID: UInt64
}

/// Everything `EntitlementStore` remembers. Stored as one JSON value in `UserDefaults.standard`,
/// beside `serverProfiles`, so it shares the profiles' lifetime: a reinstall clears both together.
struct EntitlementRecords: Codable, Equatable, Sendable {
    /// A verified production `AppTransaction` dated before the cutoff. Never removed.
    var paidAppVerified = false
    /// A sync profile existed at the first 26.10 launch, and the channel of the build that wrote it.
    var syncProfileAtFirstLaunch: BuildChannel?
    /// The first-launch check has run. Never reset, so a refunded user's kept profile
    /// cannot unlock them at a later launch.
    var firstLaunchCheckDone = false
    /// P: owned unlocks keyed by product id.
    var unlocks: [String: UnlockRecord] = [:]
    /// Independent verified Mac purchase metadata. Optional for pre-Mac saved JSON.
    var macRevenueCatGrant: MacUnlockGrant?
    /// Retained production refund watermark. Sandbox cannot replace it.
    var macRevocation: MacUnlockRevocation?
    var macSandboxRevocation: MacUnlockRevocation?
    /// Every observed definitive Mac refund identity survives unrelated later refunds and restart.
    var macRevokedTransactions: [MacUnlockTransactionKey: Date] = [:]
    /// A: the server's last verdict per YourPods account, keyed by `EntitlementStore.accountKey`.
    var accountVerdicts: [String: AccountVerdict] = [:]
    /// The environment of the last verified `AppTransaction`. It settles `.unknown` channels.
    var verifiedEnvironment: StoreEnvironment?
    /// The build (`EntitlementStore.currentBuild`) that recorded `verifiedEnvironment`. The environment settles
    /// a channel only in that build: a Mac TestFlight answer must not carry into a later Mac App Store binary.
    var verifiedEnvironmentBuild: String?

    init() {}

    // Missing top-level keys decode to their defaults, so a field added later never discards the records.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        paidAppVerified = try c.decodeIfPresent(Bool.self, forKey: .paidAppVerified) ?? false
        syncProfileAtFirstLaunch = try c.decodeIfPresent(BuildChannel.self, forKey: .syncProfileAtFirstLaunch)
        firstLaunchCheckDone = try c.decodeIfPresent(Bool.self, forKey: .firstLaunchCheckDone) ?? false
        unlocks = try c.decodeIfPresent([String: UnlockRecord].self, forKey: .unlocks) ?? [:]
        macRevenueCatGrant = try c.decodeIfPresent(MacUnlockGrant.self, forKey: .macRevenueCatGrant)
        macRevocation = try c.decodeIfPresent(MacUnlockRevocation.self, forKey: .macRevocation)
        macSandboxRevocation = try c.decodeIfPresent(MacUnlockRevocation.self, forKey: .macSandboxRevocation)
        macRevokedTransactions = try c.decodeIfPresent([MacUnlockTransactionKey: Date].self, forKey: .macRevokedTransactions) ?? [:]
        for refund in [macRevocation, macSandboxRevocation].compactMap({ $0 }) {
            if let key = MacUnlockTransactionKey(transactionID: refund.transactionID, environment: refund.environment) {
                macRevokedTransactions[key] = max(macRevokedTransactions[key] ?? refund.revocationDate, refund.revocationDate)
            }
        }
        accountVerdicts = try c.decodeIfPresent([String: AccountVerdict].self, forKey: .accountVerdicts) ?? [:]
        verifiedEnvironment = try c.decodeIfPresent(StoreEnvironment.self, forKey: .verifiedEnvironment)
        verifiedEnvironmentBuild = try c.decodeIfPresent(String.self, forKey: .verifiedEnvironmentBuild)
    }
}

/// The one answer to "is sync unlocked on this device?", plus the Mac Unlock.
///
/// It reads only records already on the device when it is created, so launch never waits on the
/// network. Apple is reached only through `AppStoreClient`.
@Observable
@MainActor
final class EntitlementStore {
    /// The `UserDefaults` key that holds `EntitlementRecords`.
    static let recordsKey = "syncUnlock.records.v1"

    /// This binary's `CFBundleShortVersionString(CFBundleVersion)`.
    nonisolated static var currentBuild: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "0"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "\(version)(\(build))"
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "entitlements")

    /// Everything remembered. Mutated only through the `record…` methods.
    private(set) var records: EntitlementRecords
    /// Ultra's StoreKit price for this launch, for the Get started card's "add Ultra later" line: nil until asked, and nil for the
    /// rest of the launch when StoreKit had none. Observed, so the card redraws when it lands.
    private(set) var launchUltraCardPrice: String?
    /// Whether this launch has asked: the card asks at most once per launch, however often it appears and whatever StoreKit
    /// answered (a request cancelled before it answered does not count).
    @ObservationIgnored private var launchUltraCardPriceAsked = false

    /// Asks StoreKit (Apple only, never a server of ours) for Ultra's price once per launch, into `launchUltraCardPrice`.
    func loadLaunchUltraCardPrice() async {
        guard !launchUltraCardPriceAsked else {
            Self.logger.debug("⟦setup⟧ Ultra price for the Get started card already asked this launch")
            return
        }
        launchUltraCardPriceAsked = true
        let price = await ultraCardPrice()
        // A request cut short by cancellation (the card went away) is no answer: the next appearance asks again. A real nil holds.
        guard price != nil || !Task.isCancelled else {
            launchUltraCardPriceAsked = false
            Self.logger.debug("⟦setup⟧ Ultra price request for the Get started card was cancelled: not held")
            return
        }
        launchUltraCardPrice = price
    }

    /// Epoch of the canonical Mac license/channel ownership, independent of Sync and passive receipt observations.
    private(set) var macUnlockRevision: UInt64 = 0
    /// The channel this binary detected offline at launch.
    let probedChannel: BuildChannel
    /// This binary's version and build, as `currentBuild` reads them.
    let build: String

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored let appStore: any AppStoreClient

    /// `SubscriptionManager.isPro`, wired by `YourPodsApp`.
    @ObservationIgnored var isPro: @MainActor () -> Bool = { false }
    /// The `accountKey`s of the YourPods profiles saved on this device, wired by `YourPodsApp`.
    @ObservationIgnored var profileAccounts: @MainActor () -> Set<String> = { [] }
    /// The active profile's account when it is a YourPods profile, wired by `YourPodsApp`.
    @ObservationIgnored var activeAccount: @MainActor () -> String? = { nil }
    /// The Ultra-only account's email while that mode is on, else nil. Its Pro and its verdict never unlock sync.
    /// Call `ultraOnlyModeDidChange()` when the mode is set or cleared.
    @ObservationIgnored var ultraOnlyAccount: @MainActor () -> String? = { nil }
    /// Whether the Ultra-only account's session is gone (`UltraAccountResolver.needsSignIn`), wired by `YourPodsApp`. The plan screen's
    /// Ultra card then says to sign in again instead of offering a purchase. False while the mode is absent.
    @ObservationIgnored var ultraOnlyNeedsSignIn: @MainActor () -> Bool = { false }
    /// Called after any change to `records`. `YourPodsApp` re-applies the gate here.
    @ObservationIgnored var onSyncAccessChanged: (@MainActor () -> Void)?
    /// Called when StoreKit revokes a saved unlock, after the record is removed. The courtesy revoke does not
    /// depend on it: `record(_:)` starts that itself, through `submitProofForActiveAccount`.
    @ObservationIgnored var onUnlockRevoked: (@MainActor (OwnedUnlock) -> Void)?
    /// Sends a proof, for the account named by the second argument, to that account's server, or throws when the
    /// active profile is no longer that account. Wired by `YourPodsApp`. The account is the one read when the send
    /// started: the closure must not look for "the active account" again, because the user may have switched.
    /// The one way a proof reaches the server outside sign-in: the paused row's unlock and the courtesy revoke
    /// both send through it. Left nil, nothing is sent.
    @ObservationIgnored var submitProofForActiveAccount: (@MainActor (SyncUnlockProof, String) async throws -> SyncUnlockProofResult)?

    @ObservationIgnored private var listenerTask: Task<Void, Never>?
    /// Whether launch skipped the first-launch records because the defaults could not be read yet.
    @ObservationIgnored private(set) var firstLaunchRecordsDeferred = false

    /// How long after an in-app Pro purchase a "pending" answer about that account is the server catching up. The server
    /// learns of an App Store purchase only from RevenueCat's webhook, usually within seconds but unbounded.
    static let proPurchaseWindow: TimeInterval = 300
    /// Accounts that bought Pro in this process, and when their window ends. In memory only: after a relaunch the launch
    /// session check decides.
    @ObservationIgnored private var proPurchaseWindows: [String: Date] = [:]

    /// - Parameters:
    ///   - defaults: `.standard` in the app, where the profiles live; an isolated suite in tests.
    ///   - appStore: `StoreKitAppStoreClient()` in the app.
    ///   - channel: detected once, offline.
    ///   - build: this binary's version and build; tests vary it to stand in for a later binary.
    init(defaults: UserDefaults, appStore: any AppStoreClient, channel: BuildChannel = BuildChannelProbe.channel(),
         build: String = EntitlementStore.currentBuild) {
        self.defaults = defaults
        self.appStore = appStore
        self.probedChannel = channel
        self.build = build
        records = Self.savedRecords(in: defaults) ?? EntitlementRecords()
    }

    /// The records saved in `defaults`, or nil when there are none or they cannot be decoded.
    private static func savedRecords(in defaults: UserDefaults) -> EntitlementRecords? {
        guard let data = defaults.data(forKey: recordsKey) else { return nil }
        do {
            return try JSONDecoder().decode(EntitlementRecords.self, from: data)
        } catch {
            logger.error("⟦unlock⟧ unreadable entitlement records, ignoring them: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Answers

    /// The channel, with `.unknown` settled by the last verified `AppTransaction` of this same build. An answer
    /// recorded by another binary settles nothing: the Mac's TestFlight and App Store builds share these records.
    var channel: BuildChannel {
        guard probedChannel == .unknown, let env = records.verifiedEnvironment,
              records.verifiedEnvironmentBuild == build else { return probedChannel }
        switch env {
        case .production: return .appStore
        case .sandbox: return .testFlight
        case .xcode: return .development
        }
    }

    /// Whether sync is unlocked on this device (any source).
    var syncUnlocked: Bool { status != .locked }

    /// Whether this build sells Pro without asking about the account. A TestFlight build does not: testers
    /// sign up for free, and the server ignores their sandbox Pro purchases. A Debug build sells it (the StoreKit configuration),
    /// and so does an unsettled Mac build until a verified answer says TestFlight. `sellsPro(sandboxProOk:)` is the whole rule.
    var proPurchaseAvailable: Bool { channel != .testFlight }

    /// Whether Pro may be sold to an account whose `GET /account/ultra` said `sandboxProOk`. A TestFlight build sells it only to
    /// an account the server allows (the server's
    /// `appStoreSandboxProOk`): no answer is a no. Every other build sells it as `proPurchaseAvailable` says.
    func sellsPro(sandboxProOk: Bool?) -> Bool { proPurchaseAvailable || sandboxProOk == true }

    /// The store this process's own verified `AppTransaction` named, in memory only. Never saved: a TestFlight build of the same
    /// version leaves sandbox records behind, and a saved answer would let them count in the App Store build. Nil until Apple
    /// answers in this launch.
    private(set) var sessionStoreEnvironment: StoreEnvironment?

    /// An App Store build that this launch learned runs against the App Store sandbox. Its
    /// sandbox Sync Unlock and Mac Extras count, as a TestFlight build's do. The channel stays App Store, so nothing becomes free.
    var appStoreSandboxSession: Bool { channel == .appStore && sessionStoreEnvironment == .sandbox }

    /// Only the independent verified Mac grant can provide Mac access. Pre-release direct Apple
    /// Mac records are retained for JSON compatibility, but never promoted to this authority.
    var macUnlocked: Bool {
        macGrantHasAccess(records.macRevenueCatGrant, channel: channel, appStoreSandboxSession: appStoreSandboxSession)
    }

    /// The status line's answer, for the Ultra-only mode as it is now (`ultraOnlyAccount`).
    var status: SyncAccessStatus { status(assumingUltraOnly: ultraOnlyAccount()) }

    /// What `status` would be with the Ultra-only mode set for `account` (nil: the mode absent), without setting it: the Ultra choice's "Keep my
    /// sync" asks whether it needs a Sync Unlock before it confirms the mode. `status` is this, for the live
    /// mode. Reads nothing but the records and the wired closures, and changes nothing.
    func status(assumingUltraOnly account: String?) -> SyncAccessStatus {
        if records.paidAppVerified || records.syncProfileAtFirstLaunch != nil { return .includedWithPurchase }
        if records.unlocks[SyncUnlockPolicy.syncUnlockProductID].map(counts) ?? false { return .unlocked }
        // In Ultra-only mode `isPro()` is the Ultra account's, and that account's verdict is its own lock memory:
        // neither unlocks the active profile's sync. A blank account is no account, as
        // `isSameAccount` reads one: never half the mode, with the Pro arm off and every verdict still counted.
        let ultraOnlyKey = account.map(Self.accountKey).flatMap { $0.isEmpty ? nil : $0 }
        if ultraOnlyKey == nil, isPro() { return .includedWithPro }
        let accounts = profileAccounts()
        if records.accountVerdicts.contains(where: {
            $0.key != ultraOnlyKey && accounts.contains($0.key) && $0.value == .unlocked
        }) {
            return .includedWithAccount
        }
        return .locked
    }

    /// Whether the server last said this YourPods account is locked.
    func isAccountLocked(_ account: String?) -> Bool {
        guard let account else { return false }
        return records.accountVerdicts[Self.accountKey(account)] == .locked
    }

    /// Whether `candidate` is `account`, spelled however the profile or the server spells it.
    static func isSameAccount(_ candidate: String?, as account: String) -> Bool {
        guard let candidate else { return false }
        let key = accountKey(candidate)
        return !key.isEmpty && key == accountKey(account)
    }

    /// Whether one of `profiles` is a YourPods profile on a server (not Vault, not gPodder) that belongs to `account`. Firebase's
    /// session is the one that profile syncs with, so nothing signs it out while the profile is saved: the one rule behind
    /// `SyncSetupConnector`'s held account, onboarding's undo (`OnboardingSetupUndo.signsOut`) and `UltraDeviceState.retire`.
    static func savedProfileUsesSession(of account: String, in profiles: [ServerProfile]) -> Bool {
        profiles.contains { $0.profileType == .yourpodsPro && !$0.isLocal && isSameAccount($0.username, as: account) }
    }

    /// The active profile, when a proof sent for `account` may go out through it: a YourPods profile on a server
    /// (not Vault, not gPodder) that belongs to that same account. Anything else means the user switched profile
    /// since the send was started, and the proof must not go out as whoever is active now.
    static func proofProfile(active: ServerProfile?, for account: String) -> ServerProfile? {
        guard let active, active.profileType == .yourpodsPro, !active.isLocal,
              isSameAccount(active.username, as: account) else { return nil }
        return active
    }

    /// The account of `active` when it is a YourPods profile on a server, else nil (Vault, gPodder, no profile). The one rule behind
    /// `activeAccount`, as the app wires it, and behind the Ultra offer's active account.
    static func yourPodsAccount(active: ServerProfile?) -> String? {
        guard let active, active.profileType == .yourpodsPro, !active.isLocal else { return nil }
        return active.username
    }

    /// The key accounts are stored under: trimmed and lowercased.
    static func accountKey(_ account: String) -> String {
        account.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// A purchase counts unless it was made outside production and this is an App Store build. The exception is an
    /// App Store build that runs in the sandbox: there a sandbox purchase counts (`appStoreSandboxSession`).
    private func counts(_ unlock: UnlockRecord) -> Bool {
        unlock.environment == .production || channel != .appStore || (unlock.environment == .sandbox && appStoreSandboxSession)
    }

    // MARK: - Recording

    /// The once-only check at the first 26.10 launch. Synchronous and offline. Call it
    /// before any profile is wired.
    func recordFirstLaunch(hasSyncProfile: Bool) {
        guard !records.firstLaunchCheckDone else { return }
        update {
            if hasSyncProfile { $0.syncProfileAtFirstLaunch = self.probedChannel }
            $0.firstLaunchCheckDone = true
        }
        Self.logger.info("⟦unlock⟧ first 26.10 launch: syncProfile=\(hasSyncProfile, privacy: .public) channel=\(self.probedChannel.rawValue, privacy: .public)")
    }

    /// Launch calls this when it could not run the first-launch stamp and prune, because the defaults were
    /// unreadable (before the first unlock after a restart). Nothing is written. `retryDeferredFirstLaunch`
    /// runs them later in the same process: a background-launched app is suspended, not killed, so the user's
    /// first open resumes it and `App.init` does not run again.
    func deferFirstLaunchRecords() {
        firstLaunchRecordsDeferred = true
        Self.logger.info("⟦unlock⟧ first-launch check deferred: defaults unreadable, retrying when the app is active")
    }

    /// Runs the deferred first-launch records, if launch deferred them and the defaults can be read now:
    /// reload the saved records, stamp, then prune. Still unreadable, it stays deferred for the next call.
    ///
    /// The records are reloaded first because this store read them while the defaults were unreadable and holds
    /// an empty copy; stamping that copy would save it over the real records.
    ///
    /// - Parameters:
    ///   - isReadable: whether the defaults can be read now.
    ///   - hasSyncProfile: whether a sync profile is saved. Asked only once `isReadable` says yes.
    func retryDeferredFirstLaunch(isReadable: () -> Bool, hasSyncProfile: () -> Bool) {
        guard firstLaunchRecordsDeferred else { return }
        guard isReadable() else {
            Self.logger.info("⟦unlock⟧ first-launch check still deferred: defaults still unreadable")
            return
        }
        firstLaunchRecordsDeferred = false
        reloadRecords()
        recordFirstLaunch(hasSyncProfile: hasSyncProfile())
        pruneAccountVerdicts()
    }

    /// Replaces the records with the saved ones. Keeps what is held when none are saved or they cannot be read.
    private func reloadRecords() {
        guard let saved = Self.savedRecords(in: defaults), saved != records else { return }
        let previousMacOwnership = macExportOwnership
        records = saved
        if macExportOwnership != previousMacOwnership { macUnlockRevision &+= 1 }
        Self.logger.info("⟦unlock⟧ reloaded the saved entitlement records: the launch read was made before the defaults were readable")
        onSyncAccessChanged?()
    }

    /// The Ultra-only mode was set or cleared. `status` reads differently but the records did not change, so
    /// `update(_:)` does not notify: re-apply the gate here.
    func ultraOnlyModeDidChange() {
        Self.logger.info("⟦unlock⟧ Ultra-only mode changed: re-applying the sync gate")
        onSyncAccessChanged?()
    }

    /// The tier from `POST /auth/session`. An absent or unknown tier changes nothing.
    func recordAccountTier(_ tier: String?, isPro: Bool, account: String?, now: Date = Date()) {
        guard let account else { return }
        let verdict: AccountVerdict
        if isPro || tier == "sync" || tier == "pro" {
            verdict = .unlocked
        } else if tier == "pending" {
            guard !isInsideProPurchaseWindow(account, now: now) else {
                Self.logger.info("⟦unlock⟧ session says pending inside the Pro purchase window: the server is catching up")
                return
            }
            verdict = .locked
        } else {
            Self.logger.debug("⟦unlock⟧ session tier \(tier ?? "nil", privacy: .public): no verdict recorded")
            return
        }
        update { $0.accountVerdicts[Self.accountKey(account)] = verdict }
    }

    /// The server answered "account pending" on a sync route.
    func recordAccountLocked(account: String?, now: Date = Date()) {
        guard let account else {
            Self.logger.error("⟦unlock⟧ account pending reported with no active YourPods account")
            return
        }
        guard !isInsideProPurchaseWindow(account, now: now) else {
            Self.logger.info("⟦unlock⟧ account pending inside the Pro purchase window: finishing up, not pausing")
            return
        }
        update { $0.accountVerdicts[Self.accountKey(account)] = .locked }
    }

    /// RevenueCat says this account just bought Pro in the app (a purchase may raise the server's
    /// verdict). Records it unlocked and opens `proPurchaseWindow`, inside which a "pending" answer about it changes nothing.
    func recordPurchasedPro(account: String, now: Date = Date()) {
        proPurchaseWindows[Self.accountKey(account)] = now.addingTimeInterval(Self.proPurchaseWindow)
        update { $0.accountVerdicts[Self.accountKey(account)] = .unlocked }
        Self.logger.info("⟦unlock⟧ Pro bought in the app: account unlocked while the server catches up")
    }

    /// Whether `account` bought Pro in this process and the server may not have heard yet (`proPurchaseWindow`). Syncing
    /// inside it meets `403 account pending`, so a caller that resumes a sync waits for the session to say pro first.
    func isFinishingProPurchase(account: String, now: Date = Date()) -> Bool {
        isInsideProPurchaseWindow(account, now: now)
    }

    private func isInsideProPurchaseWindow(_ account: String, now: Date) -> Bool {
        guard let end = proPurchaseWindows[Self.accountKey(account)] else { return false }
        return now < end
    }

    /// Forgets the server's verdict on every account that has no profile saved on this device, so a removed
    /// profile's email does not stay in the defaults. Call it where the saved profiles are known to be
    /// readable: at launch and after a profile is deleted. Never from `update(_:)`: sign-in records a
    /// verdict before the new profile is saved.
    func pruneAccountVerdicts() {
        let accounts = profileAccounts()
        let stale = records.accountVerdicts.keys.filter { !accounts.contains($0) }
        guard !stale.isEmpty else { return }
        update { $0.accountVerdicts = $0.accountVerdicts.filter { accounts.contains($0.key) } }
        Self.logger.info("⟦unlock⟧ forgot the server's verdict on \(stale.count, privacy: .public) account(s) with no saved profile")
    }

    /// The environment of a verified `AppTransaction`, kept with the build that saw it.
    func recordVerifiedEnvironment(_ environment: StoreEnvironment) {
        update {
            $0.verifiedEnvironment = environment
            $0.verifiedEnvironmentBuild = self.build
        }
    }

    /// Applies one StoreKit record: saves an owned unlock, removes a revoked one.
    /// Other products are ignored.
    func record(_ unlock: OwnedUnlock) {
        guard unlock.productID == SyncUnlockPolicy.syncUnlockProductID else {
            Self.logger.debug("⟦unlock⟧ ignored transaction for \(unlock.productID, privacy: .public)")
            return
        }
        if unlock.isRevoked {
            guard let saved = records.unlocks[unlock.productID],
                  saved.originalTransactionID == unlock.originalTransactionID else {
                Self.logger.info("⟦unlock⟧ revocation for a purchase not saved here: kept what is saved")
                return
            }
            update { $0.unlocks[unlock.productID] = nil }
            Self.logger.info("⟦unlock⟧ \(unlock.productID, privacy: .public) revoked: removed")
            onUnlockRevoked?(unlock)
            // Only a revocation of a saved purchase gets here, so a second report of the same one is not sent twice.
            Task { [weak self] in _ = await self?.sendCourtesyRevoke(unlock) }
        } else {
            let saved = UnlockRecord(environment: unlock.environment, transactionID: unlock.transactionID,
                                     originalTransactionID: unlock.originalTransactionID)
            update { $0.unlocks[unlock.productID] = saved }
        }
    }

    /// Admits this candidate, preserving production precedence and observation order across IDs.
    /// A revoked candidate cannot replace unrelated valid cached ownership.
    @discardableResult
    func recordMacGrant(_ grant: MacUnlockGrant) -> Bool {
        guard grant.productID == MacUnlockPolicy.macUnlockProductID, grant.environment != .xcode,
              macGrantHasAccess(grant, channel: .development) else { return false }
        if let id = grant.storeTransactionID, MacUnlockGrant.canonicalTransactionID(id) != id { return false }
        if let saved = records.macRevenueCatGrant {
            if saved.storeTransactionID != nil && grant.storeTransactionID == nil { return false }
            let savedProductionActive = macGrantHasAccess(saved, channel: .appStore)
            let candidateProductionActive = macGrantHasAccess(grant, channel: .appStore)
            if saved.environment != grant.environment && (savedProductionActive || candidateProductionActive) {
                guard candidateProductionActive else { return false }
            } else if let savedID = saved.storeTransactionID, let candidateID = grant.storeTransactionID,
                      saved.environment == grant.environment, savedID == candidateID {
                guard grant.purchaseDate == saved.purchaseDate, grant.observedAt >= saved.observedAt else { return false }
            } else if saved.storeTransactionID != nil || grant.storeTransactionID != nil {
                guard grant.observedAt > saved.observedAt else { return false }
            } else {
                // Pre-correction cache retains its conservative date-only ordering.
                guard grant.purchaseDate > saved.purchaseDate
                        || (grant.purchaseDate == saved.purchaseDate && grant.observedAt >= saved.observedAt) else { return false }
            }
        }
        update { $0.macRevenueCatGrant = grant }
        return true
    }

    /// Retains every definitive identity, even when an unrelated refund has a newer date.
    /// Environment/date slots remain solely for ambiguous legacy cache protection.
    func recordMacRevocation(_ revocation: MacUnlockRevocation) {
        guard revocation.environment != .xcode else { return }
        let key = MacUnlockTransactionKey(transactionID: revocation.transactionID, environment: revocation.environment)
        let saved = macRevocation(for: revocation.environment)
        update {
            if let key { $0.macRevokedTransactions[key] = max($0.macRevokedTransactions[key] ?? revocation.revocationDate, revocation.revocationDate) }
            let ambiguousLegacy = saved.map { MacUnlockGrant.canonicalTransactionID($0.transactionID) == nil } ?? false
            if (!ambiguousLegacy || key == nil) && (saved.map { revocation.revocationDate > $0.revocationDate } ?? true) {
                if revocation.environment == .production { $0.macRevocation = revocation }
                else { $0.macSandboxRevocation = revocation }
            }
        }
    }

    /// `appStoreSandboxSession` is passed only for the live answer (`macUnlocked`): the record-ordering checks in `recordMacGrant`
    /// keep reading "production-active" as before.
    private func macGrantHasAccess(_ grant: MacUnlockGrant?, channel: BuildChannel, appStoreSandboxSession: Bool = false) -> Bool {
        MacUnlockPolicy.hasAccess(grant: grant, revocation: macRevocation(for: grant?.environment), channel: channel,
                                  appStoreSandboxSession: appStoreSandboxSession, revokedTransactions: records.macRevokedTransactions)
    }

    private func macRevocation(for environment: StoreEnvironment?) -> MacUnlockRevocation? {
        switch environment {
        case .production: records.macRevocation
        case .sandbox: records.macSandboxRevocation
        default: nil
        }
    }

    /// Applies a change, saves it and notifies, but only when something changed.
    private func update(_ change: (inout EntitlementRecords) -> Void) {
        var next = records
        change(&next)
        guard next != records else { return }
        let previousMacOwnership = macExportOwnership
        records = next
        if macExportOwnership != previousMacOwnership { macUnlockRevision &+= 1 }
        do {
            defaults.set(try JSONEncoder().encode(next), forKey: Self.recordsKey)
        } catch {
            Self.logger.error("⟦unlock⟧ could not save entitlement records: \(error.localizedDescription, privacy: .public)")
        }
        onSyncAccessChanged?()
    }

    private struct MacExportOwnership: Equatable {
        let grant: MacUnlockGrant?
        let channel: BuildChannel
        let hasAccess: Bool
    }

    private var macExportOwnership: MacExportOwnership {
        // observedAt is freshness bookkeeping for the same verified license, not new ownership.
        let license = records.macRevenueCatGrant.map {
            MacUnlockGrant(productID: $0.productID, purchaseDate: $0.purchaseDate,
                observedAt: Date(timeIntervalSince1970: 0), environment: $0.environment,
                verification: $0.verification, storeTransactionID: $0.storeTransactionID)
        }
        return MacExportOwnership(grant: license, channel: channel, hasAccess: macUnlocked)
    }

    // MARK: - Apple

    /// The App Store check (the paid-app source). Runs after a tap, never at a plain launch.
    func checkAppStorePurchase() async -> PurchaseCheckOutcome {
        if records.paidAppVerified { return .preFreeBuyer }
        return apply(await appStore.checkAppPurchase())
    }

    /// The App Store check, for a screen that runs it on its own: in a store build, or one whose
    /// channel is not known yet, it asks Apple (`checkAppStorePurchase()`). TestFlight and Xcode builds never do:
    /// their purchase date means nothing, so the answer is `.notApplicable` and Apple is not asked.
    @discardableResult
    func checkAppStorePurchaseInStoreBuild() async -> PurchaseCheckOutcome {
        switch channel {
        case .appStore, .unknown:
            return await checkAppStorePurchase()
        case .testFlight, .development:
            Self.logger.debug("⟦unlock⟧ not a store build (\(self.channel.rawValue, privacy: .public)): the App Store check is skipped")
            return .notApplicable
        }
    }

    /// Explicit Mac purchase work and purchased-launch refresh can settle this binary's channel, and in an App Store build the
    /// store this launch runs against (`settleAppStoreEnvironmentIfNeeded`). `onlyForSandboxPurchases` is the launch refresh's: an
    /// App Store build asks then only while it holds a sandbox purchase, so a listener who bought for real adds no call at launch.
    /// Always ask for fresh verified app evidence; paid-app ownership is not channel evidence.
    /// This is a shared-record check, never an AppTransaction refresh or Apple restore.
    func settleBuildChannelIfNeeded(onlyForSandboxPurchases: Bool = false) async {
        guard !Task.isCancelled else { return }
        if channel == .appStore {
            guard !onlyForSandboxPurchases || holdsSandboxPurchase else { return }
            await settleAppStoreEnvironmentIfNeeded()
            return
        }
        guard channel == .unknown else { return }
        let result = await appStore.checkAppPurchase()
        guard !Task.isCancelled else { return }
        _ = apply(result)
    }

    /// Asks Apple which store this App Store build runs against, at most once per launch that gets an answer
    /// (`sessionStoreEnvironment`). Only the environment is kept: the purchase date is not read, so this never makes a pre-free
    /// buyer. Other channels never ask.
    func settleAppStoreEnvironmentIfNeeded() async {
        guard channel == .appStore, sessionStoreEnvironment == nil, !Task.isCancelled else { return }
        // Launch checks and the Mac Extras refresh can ask at once: they share one call.
        if let environmentCheck {
            await environmentCheck.value
            return
        }
        let check = Task { [appStore] in
            let result = await appStore.checkAppPurchase()
            guard case .verified(let environment, _, _) = result else {
                Self.logger.info("⟦unlock⟧ App Store build: no verified answer about its store (\(String(describing: result), privacy: .public))")
                return
            }
            self.noteSessionEnvironment(environment)
        }
        environmentCheck = check
        await check.value
        environmentCheck = nil
    }

    /// The App Store environment question in flight, shared by every caller of `settleAppStoreEnvironmentIfNeeded` meanwhile.
    @ObservationIgnored private var environmentCheck: Task<Void, Never>?

    /// Keeps the first verified store of this launch, and tells the Mac and sync access readers when it changes what counts.
    private func noteSessionEnvironment(_ environment: StoreEnvironment) {
        guard sessionStoreEnvironment == nil else { return }
        let previousMacOwnership = macExportOwnership
        let wasUnlocked = syncUnlocked
        sessionStoreEnvironment = environment
        if macExportOwnership != previousMacOwnership { macUnlockRevision &+= 1 }
        Self.logger.info("⟦unlock⟧ this launch runs against the \(environment.rawValue, privacy: .public) App Store")
        if syncUnlocked != wasUnlocked { onSyncAccessChanged?() }
    }

    /// Whether a sandbox Sync Unlock or Mac Extras purchase is held: what an App Store build needs Apple's answer for at launch.
    private var holdsSandboxPurchase: Bool {
        records.unlocks[SyncUnlockPolicy.syncUnlockProductID]?.environment == .sandbox
            || records.macRevenueCatGrant?.environment == .sandbox
    }

    /// Refreshes the held purchases, and in a store (or not yet known) build ask Apple about a
    /// first-launch record a non-store build wrote, until a verified answer settles it. A build whose channel
    /// is not settled also asks while it holds a purchase signed outside production, so a sandbox unlock that
    /// an earlier binary of the same app saved stops counting once this build is known to be App Store.
    /// Apple is asked at most once.
    func runLaunchChecks() async {
        await refreshPurchases()
        if channel == .appStore, holdsSandboxPurchase {
            Self.logger.info("⟦unlock⟧ launch: an App Store build holding a sandbox purchase asks which store it runs against")
            await settleAppStoreEnvironmentIfNeeded()
        }
        if channel == .unknown,
           let sync = records.unlocks[SyncUnlockPolicy.syncUnlockProductID], sync.environment != .production {
            Self.logger.info("⟦unlock⟧ launch: settling this build's channel for a held non-production unlock")
            // Not `checkAppStorePurchase()`: it answers from `paidAppVerified` without asking Apple, which
            // would leave this build's channel unsettled.
            _ = apply(await appStore.checkAppPurchase())
            return
        }
        guard let origin = records.syncProfileAtFirstLaunch, origin != .appStore, !records.paidAppVerified,
              channel == .appStore || channel == .unknown else { return }
        Self.logger.info("⟦unlock⟧ launch: checking a first-launch record written by \(origin.rawValue, privacy: .public)")
        _ = await checkAppStorePurchase()
    }

    /// Saves what StoreKit holds, and removes a saved purchase only on an explicit revocation.
    func refreshPurchases() async {
        let owned = await appStore.currentUnlocks()
        for unlock in owned { record(unlock) }
        for productID in Array(records.unlocks.keys)
            where SyncUnlockPolicy.ownsTransaction(productID: productID)
                && !owned.contains(where: { $0.productID == productID }) {
            if let latest = await appStore.latestUnlock(productID: productID), latest.isRevoked {
                record(latest)
            }
        }
    }

    /// Starts applying `Transaction.updates` (refunds, Family Sharing, offer codes, Ask to Buy). Call once at launch.
    func startTransactionListener() {
        guard listenerTask == nil else { return }
        let updates = appStore.transactionUpdates()
        listenerTask = Task { [weak self] in
            for await unlock in updates {
                self?.record(unlock)
            }
        }
    }

    /// Buys the Sync Unlock. The caller shows the outcome.
    func buySyncUnlock() async -> UnlockPurchaseOutcome {
        let outcome = await appStore.purchase(productID: SyncUnlockPolicy.syncUnlockProductID)
        if case .purchased(let unlock) = outcome {
            // A sandbox purchase in an App Store build counts once Apple says this launch runs in the sandbox.
            if unlock.environment == .sandbox { await settleAppStoreEnvironmentIfNeeded() }
            record(unlock)
        }
        Self.logger.info("⟦unlock⟧ purchase: \(String(describing: outcome), privacy: .public)")
        return outcome
    }

    /// Restore Purchases: refreshes the App Store record, then the held purchases.
    func restorePurchases() async -> PurchaseCheckOutcome {
        let outcome = apply(await appStore.restore())
        await refreshPurchases()
        return outcome
    }

    /// The Sync Unlock's localized price, or nil when the product cannot be loaded.
    func syncUnlockPrice() async -> String? {
        await appStore.displayPrice(productID: SyncUnlockPolicy.syncUnlockProductID)
    }

    /// The Sync Unlock's price for a setup screen, from StoreKit only. Nil when sync is already unlocked
    /// (there is nothing to buy) or StoreKit has no price. The one place the setup screens load it.
    func syncUnlockPriceForSetup() async -> String? {
        guard !syncUnlocked else {
            Self.logger.debug("⟦unlock⟧ sync is unlocked: no Sync Unlock price to load for the setup screens")
            return nil
        }
        return await syncUnlockPrice()
    }

    /// The signed Sync Unlock transaction StoreKit holds now, for the server proof.
    func currentSyncUnlockProof() async -> OwnedUnlock? {
        await appStore.currentUnlocks().first { $0.productID == SyncUnlockPolicy.syncUnlockProductID }
    }

    /// The signed `AppTransaction` of a verified pre-free buyer, for the server proof.
    func currentAppTransactionProof() async -> String? {
        guard case .verified(.production, let date, let jws) = await appStore.checkAppPurchase(),
              date < SyncUnlockPolicy.goFreeCutoff else { return nil }
        return jws
    }

    /// Sends a proof after a sign-in or at launch when it can help, and records the
    /// tier the server answers. Returns the server's answer for the UI, or nil when nothing was sent or the
    /// server could not be reached. A failure changes no verdict: the route may not be deployed yet (it answers
    /// 404), and a proof that did not arrive is safe with Apple and is sent again at the next launch.
    ///
    /// A proof is sent when the account is `pending` and the device holds one (a Sync Unlock, else a verified
    /// pre-free `AppTransaction`), or in a TestFlight build that holds a sandbox unlock, at every launch: that
    /// is what renews the server's 30-day sandbox window.
    ///
    /// - Parameters:
    ///   - account: the YourPods account's email. Never logged.
    ///   - tier: the `accountTier` the server just reported for it.
    ///   - submit: sends the proof. `YourPodsProClient.submitSyncUnlockProof(_:)` in the app.
    ///   - isStillCurrent: asked after Apple has been asked for the proof and before the request goes out (when it
    ///     says no, nothing is sent), and again after the answer comes back (when it says no, the answer is dropped:
    ///     logged, not recorded, not returned). The caller found the account to send for before any of that and the
    ///     user may have switched profile since. Sign-in has no such question and leaves the default.
    func sendProofIfNeeded(
        account: String,
        tier: String?,
        submit: (SyncUnlockProof) async throws -> SyncUnlockProofResult,
        isStillCurrent: () -> Bool = { true }
    ) async -> SyncUnlockProofResult? {
        var unlock = await currentSyncUnlockProof()
        if unlock?.environment == .xcode {
            // An Xcode StoreKit configuration signs with its own certificate. The server verifies the chain
            // against Apple Root CA - G3 and always answers `bad_signature`, so there is nothing to send.
            Self.logger.debug("⟦unlock⟧ the held unlock was signed by Xcode, not Apple: not a proof")
            unlock = nil
        }
        let renewsSandbox = channel == .testFlight && unlock?.environment == .sandbox
        guard tier == "pending" || renewsSandbox else {
            Self.logger.debug("⟦unlock⟧ no proof sent: the account is not pending and nothing needs renewing")
            return nil
        }
        let proof: SyncUnlockProof
        if let unlock {
            proof = .transaction(jws: unlock.jws)
        } else if let jws = await currentAppTransactionProof() {
            proof = .appTransaction(jws: jws)
        } else {
            Self.logger.info("⟦unlock⟧ account pending and no proof held: nothing to send")
            return nil
        }
        guard isStillCurrent() else {
            Self.logger.info("⟦unlock⟧ the active account changed while the proof was looked up: nothing sent")
            return nil
        }
        do {
            let result = try await submit(proof)
            Self.logger.info("⟦unlock⟧ \(String(describing: proof), privacy: .public) answered: \(String(describing: result), privacy: .public)")
            guard isStillCurrent() else {
                Self.logger.info("⟦unlock⟧ the active account changed while the proof was in flight: answer dropped, nothing recorded")
                return nil
            }
            if case .tier(let newTier) = result { recordAccountTier(newTier, isPro: false, account: account) }
            return result
        } catch {
            // Info, not error: until the route is deployed every TestFlight launch gets its 404 here, and the
            // flow is built to be silent and to try again at the next launch.
            Self.logger.info("⟦unlock⟧ proof not delivered, verdict unchanged: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// The unlock sheet reported unlocked while the active profile is a YourPods account the server last said is
    /// locked (the paused row): sends the proof the device holds. This runs after a purchase and also when the
    /// device already held the unlock and the sheet finished without one. Returns what `sendProofIfNeeded` does,
    /// or nil when there is no such account or nothing is wired to send with.
    func sendProofForLockedActiveAccount() async -> SyncUnlockProofResult? {
        guard let account = activeAccount(), isAccountLocked(account) else {
            Self.logger.debug("⟦unlock⟧ unlocked from the sheet, no locked YourPods account is active: no proof sent")
            return nil
        }
        guard let submit = submitProofForActiveAccount else {
            Self.logger.error("⟦unlock⟧ a locked YourPods account is active but nothing is wired to send its proof")
            return nil
        }
        // `account` was read before any await. Apple is asked next, and the user may switch profile meanwhile, so
        // the active account is checked again before the request goes out and after the answer, and `submit` is told
        // which account this send is for, so it never sends as whoever is active when it runs.
        return await sendProofIfNeeded(
            account: account, tier: "pending", submit: { try await submit($0, account) },
            isStillCurrent: { [self] in Self.isSameAccount(activeAccount(), as: account) })
    }

    /// The paused row's button on a device that already holds the Sync Unlock (and after the sheet): sends the held
    /// proof and returns the sentence to show under the button, or nil when there is nothing to say.
    ///
    /// The paused YourPods account is waiting for the server's verdict, so unless the answer unlocks it the listener
    /// is told that sync stays paused: a failed or missing send (the route answers 404 until it is deployed, or the
    /// network is down) and a verdict that is still pending both leave the account locked. A refusal (409, 422) keeps
    /// its own sentence. A device-level pause (a gPodder profile the unlock gate holds) has no server verdict to wait
    /// for, so it says nothing, and neither does an answer about an account that is no longer the active one.
    func sendProofFromPausedRow() async -> String? {
        guard let account = activeAccount(), isAccountLocked(account) else {
            Self.logger.debug("⟦unlock⟧ paused row: no locked YourPods account is active, no proof sent")
            return nil
        }
        let result = await sendProofForLockedActiveAccount()
        if let result, let refusal = SyncUnlockProofCopy.message(for: result) { return refusal }
        guard Self.isSameAccount(activeAccount(), as: account) else { return nil }
        return isAccountLocked(account) ? SyncUnlockProofCopy.notDelivered : nil
    }

    /// The courtesy revoke: tells our server that StoreKit revoked the Sync Unlock. It is not
    /// enforcement, and the device has already re-locked, so a failure is logged and ignored. Sent only for the Sync
    /// Unlock, and only while a YourPods profile is active. The 200 is the account's verdict, recorded like any other.
    func sendCourtesyRevoke(_ unlock: OwnedUnlock) async -> SyncUnlockProofResult? {
        guard unlock.productID == SyncUnlockPolicy.syncUnlockProductID, unlock.isRevoked else {
            Self.logger.debug("⟦unlock⟧ courtesy revoke skipped: not a revoked Sync Unlock")
            return nil
        }
        guard let account = activeAccount() else {
            Self.logger.info("⟦unlock⟧ courtesy revoke skipped: no YourPods profile is active")
            return nil
        }
        guard let submit = submitProofForActiveAccount else {
            Self.logger.error("⟦unlock⟧ courtesy revoke skipped: nothing is wired to send it")
            return nil
        }
        do {
            let result = try await submit(.transaction(jws: unlock.jws), account)
            Self.logger.info("⟦unlock⟧ courtesy revoke answered: \(String(describing: result), privacy: .public)")
            if case .tier(let tier) = result { recordAccountTier(tier, isPro: false, account: account) }
            return result
        } catch {
            Self.logger.info("⟦unlock⟧ courtesy revoke not delivered, ignored: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Turns an App Store answer into an outcome and records what it proves.
    private func apply(_ result: AppPurchaseCheck) -> PurchaseCheckOutcome {
        guard case .verified(let environment, let date, _) = result else {
            Self.logger.info("⟦unlock⟧ App Store check: no verified answer (\(String(describing: result), privacy: .public))")
            return .unknown
        }
        // The date is logged, because every date before D passes the cutoff.
        Self.logger.info("⟦unlock⟧ App Store check: environment=\(environment.rawValue, privacy: .public) originalPurchaseDate=\(date.ISO8601Format(), privacy: .public)")
        recordVerifiedEnvironment(environment)
        if channel == .appStore { noteSessionEnvironment(environment) }
        guard environment == .production else { return .notApplicable }
        if date < SyncUnlockPolicy.goFreeCutoff {
            update { $0.paidAppVerified = true }
            return .preFreeBuyer
        }
        if let origin = records.syncProfileAtFirstLaunch, origin != .appStore {
            Self.logger.info("⟦unlock⟧ verified not a pre-free buyer: removed the first-launch record written by \(origin.rawValue, privacy: .public)")
            update { $0.syncProfileAtFirstLaunch = nil }
        }
        return .notABuyer
    }
}

extension EntitlementStore: SyncAdmission {
    /// gPodder, Nextcloud and gpodder.net clients need sync unlocked on this device. A YourPods client is
    /// refused only when the server last said that account is locked: the server decides for YourPods
    /// accounts ("two authorities").
    func admits(_ client: any SyncClient) -> Bool {
        if client is YourPodsProClient { return !isAccountLocked(activeAccount()) }
        return syncUnlocked
    }

    func serverReportedAccountLocked() {
        recordAccountLocked(account: activeAccount())
    }
}

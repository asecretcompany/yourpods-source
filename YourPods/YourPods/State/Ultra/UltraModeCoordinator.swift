import Foundation
import os

/// The one place that sets and clears the Ultra-only mode outside a profile removal: "Keep my
/// sync", "Move my library to YourPods", "Use YourPods for Ultra only", and "Sign in again to use Ultra". Screens reach it through
/// their sheets (`UltraModeSheet`, `UltraUseForUltraOnlySheet`), the profile list and the setup flow.
///
/// The listener's own sync is the first thing it protects. An Ultra-only account's Pro does not include Sync Unlock, so
/// a step that would leave a gPodder or Nextcloud sync locked needs the listener's acknowledgement first, and a
/// gPodder client is wired only after the mode is set, when the gate already reads it.
@MainActor @Observable
final class UltraModeCoordinator {
    struct Dependencies {
        var accounts: UltraAccountResolver
        var settings: SettingsManager
        var podcasts: PodcastManager
        var entitlements: EntitlementStore
        var subscriptions: SubscriptionManager
        var defaults: UserDefaults = .standard
        var makeAuth: @MainActor () -> any AuthProvider = { FirebaseAuthProvider() }
        /// The move's client. `SyncClientFactory.accountClient` only: `test_noProductionFile_buildsAProClientOutsideTheKnownSites`
        /// allows no new construction site, and `test_theAccountClients_areNeverDowncast_inProduction` allows no cast in a file
        /// that calls `sessionAPI()`, which this one does. `accountClient` returns the typed client with no cast.
        var makeProClient: @MainActor (ServerProfile, any AuthProvider) -> YourPodsProClient? =
            { SyncClientFactory.accountClient(wired: nil, profile: $0, authProvider: $1) }
        /// The last `/auth/session` Ultra answer and the account it was for (`UltraStore.advisory`): Settings offers the saved
        /// YourPods account for Ultra only when its own session said Ultra. `SubscriptionManager.ultraAdvisory` names no account.
        /// Memory only: before a session answers after a launch, `settingsState` reads `SettingsManager.lastUltraAdvisory` instead.
        var ultraAdvisory: @MainActor () -> (isUltra: Bool, account: String?) = { (false, nil) }
        /// One `refreshAndSync` with the listener's conflict strategy, as `SyncSetupView` builds `runFirstSync`.
        var runSync: @MainActor () async -> Void
    }

    enum Failure: LocalizedError, Equatable {
        case refused(UltraAccountResolver.ModeRefusal)
        /// "Keep" would lock the sync and the listener has not been shown the warning.
        case needsSyncUnlockAcknowledged
        /// The Firebase session is not this account's.
        case signInAgain
        case wrongPassword
        case upload(PodcastManager.PromotionError)
        case profileNotFound
        /// The sync gate refused the YourPods client (`SyncUnlockError.locked`).
        case syncLocked
        /// Cancelled, or the active profile or the target changed: nothing switched.
        case stopped
        /// Another call is still running.
        case busy
        /// "Sign in again" while the account's session is already this device's.
        case notNeeded

        var errorDescription: String? {
            switch self {
            case .signInAgain: String(localized: UltraChoiceCopy.signInAgain)
            case .wrongPassword: String(localized: UltraChoiceCopy.wrongPassword)
            case .refused, .needsSyncUnlockAcknowledged, .upload, .profileNotFound, .syncLocked, .stopped, .busy, .notNeeded:
                String(localized: UltraChoiceCopy.moveFailed)
            }
        }
    }

    enum SyncTarget: Equatable, Sendable { case profile(id: String), newVault }

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    @ObservationIgnored private let dependencies: Dependencies
    private(set) var isWorking = false
    /// Bumped by `noteChanged()`, which the app calls when the mode or the resolver's account changes (`ultraAccounts.onChange`) and
    /// when a session answer changes the Ultra advisory (`subscriptions.onUltraAdvisoryChanged`; `UltraStore.advisory` is not observed);
    /// `settingsState` and `choiceProfileID` read it, so a view redraws then.
    private(set) var revision = 0

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    func noteChanged() { revision += 1 }

    /// What Settings shows for the Ultra account. `hasUltra` is the saved live YourPods account's own last session answer: an
    /// answer about another account never offers this one.
    var settingsState: UltraAccountSettingsState {
        _ = revision
        let accounts = dependencies.accounts
        let saved = accounts.savedProfiles
        let live = saved.compactMap(UltraAccountResolver.liveYourPodsEmail(of:))
        let active = activeProfile(in: saved)
        let advisory = advisoryForSettings(yourPodsIsActive: active.flatMap(UltraAccountResolver.liveYourPodsEmail(of:)) != nil)
        let hasUltra = advisory.isUltra && live.count == 1 && live.first.map { EntitlementStore.isSameAccount(advisory.account, as: $0) } == true
        return UltraChoicePolicy.settingsState(ultraOnly: accounts.ultraOnlyAccount, needsSignIn: accounts.needsSignIn,
                                               hasUltra: hasUltra, active: active, saved: saved)
    }

    /// The advisory `settingsState` reads: the store's, once a session has answered this launch (a no included), else the one remembered
    /// on this device (`SettingsManager.lastUltraAdvisory`), but only while the YourPods profile is INACTIVE. With the
    /// mode absent and that profile inactive no session for its account is asked after a relaunch, so without the remembered answer
    /// the row would be lost; it is still that account's own last answer. With YourPods active the launch check asks the session,
    /// and until it answers nothing is offered: a lapsed Ultra must never reach `useForUltraOnly` from a stale answer. Read here only:
    /// it never reaches the store, an entitlement or the wire.
    /// - Parameter yourPodsIsActive: the active profile is a live YourPods profile.
    private func advisoryForSettings(yourPodsIsActive: Bool) -> (isUltra: Bool, account: String?) {
        let current = dependencies.ultraAdvisory()
        guard current.account == nil, !yourPodsIsActive, let remembered = dependencies.settings.lastUltraAdvisory else { return current }
        return (remembered.isUltra, remembered.account)
    }

    /// The saved, inactive YourPods profile the Ultra choice (Keep or Move) can be offered for now, whether or not its account has Ultra
    /// yet; nil otherwise. Settings offers the mode only to an account whose own session said Ultra (`settingsState`). The
    /// plan screen offers the choice to any such account, so its listener chooses first and buys second: once
    /// the mode is set, or YourPods is the sync again, the offer model sells Ultra to that account.
    ///
    /// The rule is `settingsState`'s with the Ultra requirement lifted (the mode absent, exactly one live YourPods account, saved and
    /// inactive, beside a profile it may serve), and a choice to make: with no active profile `offer(forSavedProfile:)` has none.
    var choiceProfileID: String? {
        _ = revision
        let accounts = dependencies.accounts
        let saved = accounts.savedProfiles
        guard case .canUseForUltraOnly(let email, yourPodsIsActive: false) = UltraChoicePolicy.settingsState(
                  ultraOnly: accounts.ultraOnlyAccount, needsSignIn: accounts.needsSignIn, hasUltra: true,
                  active: activeProfile(in: saved), saved: saved),
              let profile = saved.first(where: { UltraAccountResolver.liveYourPodsEmail(of: $0) == email }),
              offer(forSavedProfile: profile.id) != nil else { return nil }
        return profile.id
    }

    /// The offer for a YourPods profile that is already saved (the plan card, Settings). `inSetupFlow: false`.
    func offer(forSavedProfile profileID: String) -> UltraChoiceOffer? {
        let saved = dependencies.accounts.savedProfiles
        guard let profile = saved.first(where: { $0.id == profileID }),
              let email = UltraAccountResolver.liveYourPodsEmail(of: profile) else { return nil }
        return UltraChoicePolicy.offer(UltraChoicePolicy.Input(
            active: activeProfile(in: saved), email: email, savedProfile: profile,
            savedProfileIsUltraOnly: dependencies.accounts.ultraOnlyAccount?.profileID == profile.id,
            statusAssumingUltraOnly: dependencies.entitlements.status(assumingUltraOnly: email), inSetupFlow: false))
    }

    /// "Keep": sets the mode for the saved, inactive profile, then asks the session once so Ultra turns on at once.
    ///
    /// The resolver's refusals pass through with nothing written. A keep that would leave a gPodder or Nextcloud sync locked (it
    /// works today only through this account) needs the listener to have seen the warning. Saves no profile, activates nothing, runs
    /// no sync, and sends no Sync Unlock proof: only `POST /auth/session`.
    func keep(profileID: String, acknowledgedSyncUnlock: Bool) async throws(Failure) {
        try begin("keep")
        defer { isWorking = false }
        let offer = offer(forSavedProfile: profileID)
        // A saved live YourPods profile that is not the active one, for which the policy offers no choice: there is no active profile,
        // or another YourPods profile on a server is active, beside which the mode would never be in effect. Nothing to keep.
        let accounts = dependencies.accounts
        if offer == nil, dependencies.settings.activeProfileId != profileID,
           accounts.savedProfiles.first(where: { $0.id == profileID }).flatMap(UltraAccountResolver.liveYourPodsEmail(of:)) != nil {
            Self.logger.info("⟦ULTRA⟧ keep refused: no choice is offered beside the active profile")
            throw .notNeeded
        }
        // A refusal outranks the warning: with keeping not allowed (the same server) the resolver says why.
        if let offer, offer.keepAllowed, offer.keepNeedsSyncUnlock, !acknowledgedSyncUnlock {
            Self.logger.info("⟦ULTRA⟧ keep refused: it would lock the sync and the listener has not acknowledged it")
            throw .needsSyncUnlockAcknowledged
        }
        do {
            try accounts.setUltraOnly(profileID: profileID)
        } catch {
            throw .refused(error)
        }
        await checkSession()
    }

    /// "Move": moves the library to YourPods, then clears the mode, settles the account as a sync account, and syncs once.
    ///
    /// The Firebase session must be this account's before anything is sent. The move (`moveLibraryToYourPods`, adds only, both
    /// uploads before the switch) uses a client built for it and never wired, so a 429 or a lock answer during it touches no sync
    /// state of the app's. A failed move throws with nothing switched and the mode as it was. Once the move has switched the
    /// profile, nothing throws: the mode is cleared (the profile is active, so this only removes the stored value and re-applies
    /// the gate), the session is applied in full with the same client, the Sync Unlock proof goes out only for a `pending` account,
    /// RevenueCat is identified, and one sync runs. A failure there is logged and undoes nothing.
    func moveLibrary(profileID: String) async throws(Failure) {
        try begin("moveLibrary")
        defer { isWorking = false }
        guard let profile = ServerProfile.loadSaved(from: dependencies.defaults).first(where: { $0.id == profileID }),
              let email = UltraAccountResolver.liveYourPodsEmail(of: profile) else {
            Self.logger.info("⟦ULTRA⟧ move refused: no saved YourPods account has that id")
            throw .profileNotFound
        }
        guard EntitlementStore.isSameAccount(dependencies.accounts.signedInEmail, as: email) else {
            Self.logger.info("⟦ULTRA⟧ move refused: the Firebase session is not the account's, sign in again first")
            throw .signInAgain
        }
        guard let client = dependencies.makeProClient(profile, dependencies.makeAuth()) else {
            Self.logger.error("⟦ULTRA⟧ move refused: the profile built no YourPods client")
            throw .profileNotFound
        }
        do {
            _ = try await dependencies.podcasts.moveLibraryToYourPods(profile: profile, client: client, defaults: dependencies.defaults)
        } catch {
            throw Self.failure(forMoveError: error)
        }
        // Switched. From here on nothing throws and nothing is undone.
        dependencies.accounts.clearUltraOnly()
        await settleAccount(client: client, email: email)
        guard !Task.isCancelled else {
            Self.logger.info("⟦ULTRA⟧ move switched; cancelled before its first sync, which the next sync makes up")
            return
        }
        await dependencies.runSync()
    }

    /// Makes `target` the sync profile, carrying the library, then sets the mode for the YourPods profile.
    ///
    /// The one saved live YourPods profile becomes the Ultra-only account. Refused before anything changes: a target on our own
    /// server, and a gPodder or gpodder.net target this device could sync only through the account's Pro, unless the
    /// listener saw the warning. Then one publication switches (`switchToSyncProfile`), the mode set before the target's client is
    /// wired, then the Ultra-only session check, then one sync when the target is not Vault. Nothing is uploaded to or removed from
    /// any server by this method itself: the target's own sync adds the carried shows to its server, as any new subscription.
    func useForUltraOnly(syncWith target: SyncTarget, acknowledgedSyncUnlock: Bool) async throws(Failure) {
        try begin("useForUltraOnly")
        defer { isWorking = false }
        let original = ServerProfile.loadSaved(from: dependencies.defaults)
        let live = original.filter { UltraAccountResolver.liveYourPodsEmail(of: $0) != nil }
        guard live.count == 1, let yourPods = live.first, let email = UltraAccountResolver.liveYourPodsEmail(of: yourPods) else {
            Self.logger.info("⟦ULTRA⟧ Ultra-only refused: there is not exactly one saved YourPods account")
            throw .profileNotFound
        }
        let destination: ServerProfile
        switch target {
        case .profile(let id):
            // A YourPods profile on a server ends the resolver's resolution: the mode could never be in effect beside it.
            guard let found = original.first(where: { $0.id == id }), !(found.profileType == .yourpodsPro && !found.isLocal) else {
                Self.logger.info("⟦ULTRA⟧ Ultra-only refused: the target is not a saved gPodder, Nextcloud or Vault profile")
                throw .profileNotFound
            }
            destination = found
        case .newVault:
            // A Vault profile already saved is reused, as Manage Profiles allows only one; else one is built as
            // `OnboardingView.createVaultProfile` builds it.
            destination = original.first(where: \.isLocal) ?? ServerProfile(name: "Vault Mode")
        }
        try refuseUnlessAllowed(destination, ultra: yourPods, email: email, acknowledgedSyncUnlock: acknowledgedSyncUnlock)

        if dependencies.settings.activeProfileId == destination.id {
            // The target already syncs: the mode is set beside it, as "Keep" sets it.
            do {
                try dependencies.accounts.setUltraOnly(profileID: yourPods.id)
            } catch {
                throw .refused(error)
            }
        } else {
            try await switchToSyncProfile(destination, isNew: !original.contains { $0.id == destination.id }, ultra: yourPods, email: email,
                                          acknowledgedSyncUnlock: acknowledgedSyncUnlock, original: original)
        }
        await checkSession()
        guard !destination.isLocal else { return }
        guard !Task.isCancelled else {
            Self.logger.info("⟦ULTRA⟧ Ultra-only set; cancelled before its first sync, which the next sync makes up")
            return
        }
        await dependencies.runSync()
    }

    /// "Sign in again to use Ultra": the same account only; keeps the mode.
    ///
    /// Only while the mode is in effect and Firebase is not signed in as its account. Signs that account in, saves the password to
    /// the profile's Keychain item as every profile password is saved, tells the resolver, then runs the Ultra-only session check.
    /// No Sync Unlock proof, no profile change, and the mode is untouched.
    func signInAgain(password: String) async throws(Failure) {
        try begin("signInAgain")
        defer { isWorking = false }
        let accounts = dependencies.accounts
        guard accounts.needsSignIn, let account = accounts.ultraOnlyAccount else {
            Self.logger.info("⟦ULTRA⟧ sign-in again refused: the Ultra-only account does not need it")
            throw .notNeeded
        }
        do {
            _ = try await dependencies.makeAuth().signIn(email: account.email, password: password)
        } catch {
            if error.isCancellationError {
                Self.logger.info("⟦ULTRA⟧ sign-in again cancelled")
                throw .stopped
            }
            Self.logger.info("⟦ULTRA⟧ sign-in again failed: \(error.localizedDescription, privacy: .public)")
            throw .wrongPassword
        }
        if !KeychainHelper.shared.save(password: password, forProfileId: account.profileID) {
            Self.logger.error("⟦ULTRA⟧ the Ultra-only account's password could not be saved to the Keychain")
        }
        // Firebase's session is this account's now: the resolver hands out its client again.
        dependencies.subscriptions.firebaseSignedIn()
        await checkSession()
    }

    /// What a failed `moveLibraryToYourPods` means to the listener. An error the move is not known to throw is logged
    /// and read as a failed upload: nothing switched.
    static func failure(forMoveError error: any Error) -> Failure {
        if error.isCancellationError { return .stopped }
        if let locked = error as? SyncUnlockError, locked == .locked { return .syncLocked }
        if let promotion = error as? PodcastManager.PromotionError {
            switch promotion {
            case .profileNotFound: return .profileNotFound
            case .uploadFailed, .uploadPending: return .upload(promotion)
            }
        }
        logger.error("⟦ULTRA⟧ the move failed with an unexpected error: \(error.localizedDescription, privacy: .public)")
        return .upload(.uploadFailed(error.localizedDescription))
    }

    // MARK: - Private

    /// Refuses a second call while one runs, then marks this one as running. The caller clears `isWorking` in a `defer`.
    private func begin(_ name: StaticString) throws(Failure) {
        guard !isWorking else {
            Self.logger.info("⟦ULTRA⟧ \(name, privacy: .public) refused: another Ultra mode change is running")
            throw .busy
        }
        isWorking = true
    }

    /// The active profile, read from `saved` as the resolver reads it.
    private func activeProfile(in saved: [ServerProfile]) -> ServerProfile? {
        dependencies.settings.activeProfileId.flatMap { id in saved.first { $0.id == id } }
    }

    /// The refusals `useForUltraOnly` makes before anything changes.
    private func refuseUnlessAllowed(_ destination: ServerProfile, ultra: ServerProfile, email: String,
                                     acknowledgedSyncUnlock: Bool) throws(Failure) {
        guard !UltraAccountResolver.isExcluded(active: destination, ultra: ultra) else {
            Self.logger.info("⟦ULTRA⟧ Ultra-only refused: the target is a gPodder profile on our own server")
            throw .refused(.activeSyncIsOnTheSameServer)
        }
        if wouldLockUnacknowledged(destination, email: email, acknowledgedSyncUnlock: acknowledgedSyncUnlock) {
            Self.logger.info("⟦ULTRA⟧ Ultra-only refused: the target's sync would be locked and the listener has not acknowledged it")
            throw .needsSyncUnlockAcknowledged
        }
    }

    /// Whether making `destination` the sync profile beside the Ultra-only account would lock its sync, unacknowledged. Asked before
    /// anything changes and again inside the publication, so a purchase revoked while the switch waits is caught.
    private func wouldLockUnacknowledged(_ destination: ServerProfile, email: String, acknowledgedSyncUnlock: Bool) -> Bool {
        Self.syncNeedsSyncUnlock(beside: destination) && !acknowledgedSyncUnlock
            && dependencies.entitlements.status(assumingUltraOnly: email) == .locked
    }

    /// Whether `destination`, made the sync profile beside an Ultra-only account, syncs only with Sync Unlock: a gPodder or gpodder.net
    /// profile on a server (an Ultra-only account's Pro does not include Sync Unlock). Vault never needs it;
    /// Vault is `.gpodder`-typed by default, so `isLocal` is read first. `UltraUseForUltraOnlySheet` draws its warning by this.
    nonisolated static func syncNeedsSyncUnlock(beside destination: ServerProfile) -> Bool {
        !destination.isLocal && (destination.profileType == .gpodder || destination.profileType == .gpodderNet)
    }

    /// Makes `destination` the sync profile and sets the mode for `ultra`, in one discovery publication. The steps are
    /// `ProfileSelectionView.activateProfile`'s, with the mode set between the profile switch and the wiring: the gate
    /// then already reads the mode when it is asked about the target's client, so a gPodder client this device may not sync through
    /// is never wired, and its login pull never starts. Neither existing activation path (`ProfileSelectionView.activateProfile`,
    /// `SyncSetupConnector.activate`) can put a step there, and both are private, so this is the one helper, used only here.
    ///
    /// Inside the publication, every check comes before the first write, so a refusal there puts the listener's discovery lease
    /// back (`restoringLeaseOnRefusal`). With the YourPods profile active, its library goes with the listener
    /// before the switch, as `carryLibrary` reads the active profile as its source. Should `setUltraOnly` refuse anyway
    /// (the resolver's list disagrees with the stored one), everything the closure wrote is put back before the refusal is thrown: the
    /// previous active profile, the profile list (a Vault profile saved for `.newVault` goes), and the target's library and pending
    /// adds, so a later activation of the target never sends shows from a choice that was refused.
    private func switchToSyncProfile(_ destination: ServerProfile, isNew: Bool, ultra: ServerProfile, email: String,
                                     acknowledgedSyncUnlock: Bool, original: [ServerProfile]) async throws(Failure) {
        let settings = dependencies.settings
        let podcasts = dependencies.podcasts
        let accounts = dependencies.accounts
        let defaults = dependencies.defaults
        let previousID = settings.activeProfileId
        let carries = previousID == ultra.id
        let client = SyncClientFactory.makeClient(for: destination)
        let profiles: Data?
        let originalProfiles: Data?
        do {
            profiles = isNew ? try JSONEncoder().encode(original + [destination]) : nil
            originalProfiles = isNew ? defaults.data(forKey: "serverProfiles") : nil
        } catch {
            Self.logger.error("⟦ULTRA⟧ Ultra-only stopped: the profiles could not be encoded: \(error.localizedDescription, privacy: .public)")
            throw .stopped
        }
        var failure: Failure?
        podcasts.cancelActiveSync()
        do {
            try await podcasts.withDiscoveryBindingPublication(profile: destination, activeProfileID: destination.id, client: client,
                                                               restoringLeaseOnRefusal: true) {
                guard ServerProfile.loadSaved(from: defaults) == original, settings.activeProfileId == previousID,
                      !UltraAccountResolver.isExcluded(active: destination, ultra: ultra) else {
                    throw PodcastManager.DiscoveryPublicationError.savedProfilesChanged
                }
                // The Sync Unlock rule again: a purchase revoked while the publication waited must not lock the sync unacknowledged.
                guard !wouldLockUnacknowledged(destination, email: email, acknowledgedSyncUnlock: acknowledgedSyncUnlock) else {
                    Self.logger.info("⟦ULTRA⟧ Ultra-only stopped inside the switch: the target's sync would now be locked, unacknowledged")
                    failure = .needsSyncUnlockAcknowledged
                    throw PodcastManager.DiscoveryPublicationError.savedProfilesChanged
                }
                let library = LibrarySnapshot(profileID: destination.id)
                if let profiles { defaults.set(profiles, forKey: "serverProfiles") }
                if carries { podcasts.carryLibrary(toProfile: destination.id, defaults: defaults) }
                settings.activeProfileId = destination.id
                podcasts.switchActiveProfile(to: destination.id)
                do throws(UltraAccountResolver.ModeRefusal) {
                    try accounts.setUltraOnly(profileID: ultra.id)
                } catch {
                    Self.logger.error("⟦ULTRA⟧ Ultra-only refused inside the switch: the previous profile is active again")
                    settings.activeProfileId = previousID
                    podcasts.switchActiveProfile(to: previousID)
                    if isNew { defaults.set(originalProfiles, forKey: "serverProfiles") }
                    library.restore()
                    failure = .refused(error)
                    throw error
                }
                podcasts.setSyncClient(client, deviceId: destination.deviceId)
                podcasts.loadSubscriptions()
            }
        } catch {
            if let failure { throw failure }
            Self.logger.info("⟦ULTRA⟧ Ultra-only stopped before the switch: \(error.localizedDescription, privacy: .public)")
            throw .stopped
        }
        Self.logger.info("⟦ULTRA⟧ the sync profile switched and the YourPods account is used for Ultra only")
    }

    /// A profile's library keys as stored now, so the switch can put them back. `PodcastManager` keeps them in the standard defaults
    /// under these names (`saveSubscriptionUrls`, `pendingAddsKey`, and `clearProfileData`, which spells them the same way).
    private struct LibrarySnapshot {
        let keys: [String]
        let values: [Any?]

        init(profileID: String) {
            keys = ["subscriptionUrls_\(profileID)", "pendingSubscriptionAdds_\(profileID)"]
            values = keys.map { UserDefaults.standard.object(forKey: $0) }
        }

        func restore() {
            for (key, value) in zip(keys, values) {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
    }

    /// After a move: the account is the sync profile's now, so its session is applied in full (its Pro verdict is the sync profile's),
    /// a `pending` account sends this device's proof (only while it is still the active profile), and RevenueCat is identified.
    private func settleAccount(client: YourPodsProClient, email: String) async {
        let subscriptions = dependencies.subscriptions
        let session: ProSessionResponse
        do {
            session = try await client.validateSession()
        } catch {
            Self.logger.error("⟦ULTRA⟧ move switched; its session check failed, the next one settles it: \(error.localizedDescription, privacy: .public)")
            return
        }
        subscriptions.applyServerSession(session)
        if session.accountTier == "pending" {
            let settings = dependencies.settings
            _ = await dependencies.entitlements.sendProofIfNeeded(
                account: session.user.email, tier: session.accountTier,
                submit: { try await client.submitSyncUnlockProof($0) },
                isStillCurrent: { EntitlementStore.proofProfile(active: settings.activeProfile, for: email) != nil })
        }
        if let uid = session.user.firebaseUid {
            subscriptions.identify(firebaseUID: uid, earlyAdopterPricingEligible: session.earlyAdopterPricingEligible ?? false)
        } else {
            Self.logger.error("⟦ULTRA⟧ the moved account's session carries no Firebase UID: RevenueCat is not identified")
        }
    }

    /// The Ultra-only account's session check, so Ultra turns on at once: `POST /auth/session` and RevenueCat, never a Sync Unlock
    /// proof. A failure is logged, not thrown: the mode is set, and the next foreground check asks again.
    private func checkSession() async {
        guard let api = dependencies.accounts.sessionAPI() else {
            Self.logger.info("⟦ULTRA⟧ session check skipped: the Ultra-only account is not signed in")
            return
        }
        do {
            try await YourPodsApp.runUltraOnlySessionCheck(api: api, subscriptions: dependencies.subscriptions)
        } catch {
            Self.logger.error("⟦ULTRA⟧ the Ultra-only session check failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

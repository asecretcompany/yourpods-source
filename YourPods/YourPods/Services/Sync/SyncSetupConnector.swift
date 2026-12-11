import Foundation
import os

/// A YourPods account's two calls at sign-in. `YourPodsProClient` in the app; a fake in tests.
protocol YourPodsAccountAPI: Sendable {
    /// `POST /auth/session`: the account, its tier and its Pro verdict.
    func validateSession() async throws -> ProSessionResponse
    /// `POST /auth/sync-unlock`: sends this device's purchase proof.
    func submitSyncUnlockProof(_ proof: SyncUnlockProof) async throws -> SyncUnlockProofResult
}

extension YourPodsProClient: YourPodsAccountAPI {}

/// A signed-in account's API and the sync client to wire for it: the same `YourPodsProClient` in the app.
struct YourPodsAccountLink: Sendable {
    let api: any YourPodsAccountAPI
    let client: YourPodsProClient
    /// `GET /account/ultra` for the held account: `client` unless a test supplies another.
    let ultra: any UltraAccountAPI

    init(api: any YourPodsAccountAPI, client: YourPodsProClient, ultra: (any UltraAccountAPI)? = nil) {
        self.api = api
        self.client = client
        self.ultra = ultra ?? client
    }
}

/// Asks `/auth/session` on a schedule until the server's answer satisfies a condition. Every place that waits for the server
/// to hear of an in-app Pro purchase (the server learns of it only from RevenueCat's webhook) waits
/// through this one loop: the Vault merge before its upload, the first sync after a connect, and a paused account's resumed
/// sync.
@MainActor
enum ProConfirmation {
    enum Outcome: Equatable {
        /// The server's answer satisfied `until`.
        case confirmed
        /// Every delay passed without it. The caller decides whether to go on anyway.
        case timedOut
        /// The caller's world changed (`isStillCurrent` turned false) or the wait was cancelled: do nothing further.
        case abandoned
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "sync-setup")

    /// Checks once at the start when `checkFirst`, then after each delay. Every answer is handed to `apply` (the session
    /// check applies it, and a pending answer inside the purchase window changes nothing there), then tested with `until`.
    /// A check that fails is skipped; the next delay tries again.
    /// - Parameters:
    ///   - isStillCurrent: asked before and after every check; false ends the wait as `.abandoned`.
    ///   - until: whether the answer is the one waited for.
    static func wait(api: any YourPodsAccountAPI, delays: [Duration], sleep: @Sendable (Duration) async throws -> Void,
                     checkFirst: Bool, isStillCurrent: @MainActor () -> Bool,
                     apply: @MainActor (ProSessionResponse) -> Void,
                     until: @MainActor (ProSessionResponse) -> Bool) async -> Outcome {
        /// One check: nil when the wait goes on.
        func check() async -> Outcome? {
            guard isStillCurrent() else { return .abandoned }
            guard let session = try? await api.validateSession() else {
                logger.info("⟦setup⟧ Pro confirmation check failed; trying again after the next delay")
                return nil
            }
            // The listener may have moved on while the check was in flight.
            guard isStillCurrent() else { return .abandoned }
            apply(session)
            return until(session) ? .confirmed : nil
        }
        if checkFirst, let outcome = await check() { return outcome }
        for delay in delays {
            do {
                try await sleep(delay)
            } catch {
                logger.info("⟦setup⟧ the Pro confirmation wait was cancelled")
                return .abandoned
            }
            if let outcome = await check() { return outcome }
        }
        return isStillCurrent() ? .timedOut : .abandoned
    }

    /// A paused YourPods account's sync just resumed (`EntitlementStore.onSyncAccessChanged`). Inside its Pro purchase window
    /// the server may still say `pending`, so the sync waits for the session to say pro, through every delay; at the end it
    /// syncs anyway and the server's word decides. Outside the window, or with no YourPods client to ask, it syncs at once.
    static func syncWhenServerConfirmsPro(
        finishingPurchase: Bool, api: (any YourPodsAccountAPI)?, delays: [Duration] = SyncSetupConnector.proConfirmationDelays,
        sleep: @Sendable (Duration) async throws -> Void, isStillCurrent: @MainActor () -> Bool,
        apply: @MainActor (ProSessionResponse) -> Void, sync: @MainActor () async -> Void
    ) async {
        guard finishingPurchase, let api else {
            logger.info("⟦setup⟧ sync resumed outside a Pro purchase window (or with no YourPods client): syncing at once")
            await sync()
            return
        }
        logger.info("⟦setup⟧ sync resumed inside a Pro purchase window: syncing once the server confirms Pro")
        let outcome = await wait(api: api, delays: delays, sleep: sleep, checkFirst: false, isStillCurrent: isStillCurrent,
                                 apply: apply, until: { $0.isProEntitled || $0.accountTier == "pro" })
        switch outcome {
        case .abandoned:
            logger.info("⟦setup⟧ the resumed sync was dropped: the active profile is no longer that account")
            return
        case .confirmed:
            logger.info("⟦setup⟧ the server confirmed Pro; resumed sync")
        case .timedOut:
            logger.error("⟦setup⟧ the server did not confirm Pro in time; resumed sync anyway")
        }
        await sync()
    }
}

/// What the connector refuses the flow with: an account it no longer holds, or a proof refused while a deferred sign-in settled.
enum SyncSetupConnectorError: LocalizedError, Equatable {
    case signInAgain
    /// Our server refused this device's Sync Unlock proof when a deferred sign-in settled; carries `SyncUnlockProofCopy`'s message.
    case proofRefused(String)

    var errorDescription: String? {
        switch self {
        case .signInAgain: SyncSetupConnector.signInAgain
        case .proofRefused(let message): message
        }
    }
}

/// The live `SyncSetupServices`: the one place a sync account is checked, signed in, bought, saved and
/// wired. Onboarding, Add Account and Connect to Sync all reach the app through it.
@MainActor
final class SyncSetupConnector: SyncSetupServices {
    /// The YourPods server.
    static let yourPodsBaseURL = "https://sync.yourpods.app"
    /// The device id and sync profile name of every new YourPods profile (`ProfileSelectionView.loadProfiles` migrates
    /// older profiles to it).
    static let yourPodsDeviceID = "yourpodssync"

    /// Shown when the flow asks about an account the connector no longer holds. `nonisolated` because
    /// `SyncSetupConnectorError.errorDescription` is.
    nonisolated static var signInAgain: String {
        String(localized: "syncSetup.error.signInAgain", defaultValue: "Sign in again to continue.",
               comment: "Shown on the YourPods account screens when the sign-in has to be repeated, for example after the listener left the screen and came back.")
    }

    /// Shown when a sign-in is refused because this device already has a (different) YourPods account saved.
    static var yourPodsAccountOnDevice: String {
        String(localized: "syncSetup.error.yourPodsAccountOnDevice",
               defaultValue: "This device already has a YourPods account. Switch to it in Manage Profiles to use it.",
               comment: "Shown under the YourPods sign-in form when the listener types a different email than the YourPods account already saved on this device. Only one YourPods account fits on a device; signing in as another would sign the saved one out. 'YourPods' is the product name. 'Manage Profiles' is the name of the screen where profiles are listed and switched: use the same translation as that screen's title.")
    }

    /// What the connector builds, so tests can supply fakes.
    struct Dependencies {
        /// Where the profiles live. `.standard` in the app.
        var defaults: UserDefaults = .standard
        var makeAuth: @MainActor () -> any AuthProvider = { FirebaseAuthProvider() }
        var makeAccountLink: @MainActor (any AuthProvider) -> YourPodsAccountLink = { auth in
            let client = YourPodsProClient(baseUrl: SyncSetupConnector.yourPodsBaseURL, authProvider: auth)
            return YourPodsAccountLink(api: client, client: client)
        }
        var makeGPodderClient: @MainActor (ServerForm) -> GPodderClient = { $0.makeClient() }
        /// Waits between the Pro confirmation checks. `Task.sleep` in the app; instant in tests.
        var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    }

    /// When the first sync after an in-app Pro purchase asks `/auth/session` whether the server has heard of it:
    /// after 2, 5, 10 and 30 s, then every 30 s, about 4 minutes in all, inside
    /// `EntitlementStore.proPurchaseWindow`.
    static let proConfirmationDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(10), .seconds(30), .seconds(30),
                                                    .seconds(30), .seconds(30), .seconds(30), .seconds(30), .seconds(30)]

    /// How long a Vault merge after an in-app Pro purchase waits for `/auth/session` to leave `pending` before it uploads
    /// anyway: at once, then after the first four of `proConfirmationDelays` (2, 5, 10 and 30 s).
    static let proUploadWaitDelays = Array(proConfirmationDelays.prefix(4))

    /// The one account the flow is holding, with what connecting it needs.
    private struct HeldAccount {
        var session: AccountSession
        let link: YourPodsAccountLink
        let auth: any AuthProvider
        let password: String
        /// The session said `ultra` at sign-in: choosing Ultra connects it, never buys.
        var sessionSaysUltra: Bool
        /// Pro was bought for it in this flow (Ultra too, which carries RevenueCat's `pro`): its first sync waits for the server
        /// to say pro.
        var boughtPro = false
        /// The sign-in was made for Ultra beside the listener's own sync (`besideSync`): its session was applied for the account
        /// only, and no proof was sent. Kept until the listener's choice settles it (`settleDeferredSignIn`). Nil otherwise.
        var deferredSession: ProSessionResponse?
        /// The account has Ultra: its session said so at sign-in, Ultra was bought in this flow, or the route found RevenueCat
        /// already showing it. Only such an account is offered the Ultra choice.
        var hasUltra: Bool
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "sync-setup")

    private let settings: SettingsManager
    private let podcastManager: PodcastManager
    private let entitlements: EntitlementStore
    private let subscriptions: SubscriptionManager
    private let runFirstSync: @MainActor () async -> Void
    /// Sets the Ultra-only mode and moves a library. Nil until the flow passes it in, and nil means today's flow exactly.
    private let ultraMode: UltraModeCoordinator?
    private let dependencies: Dependencies
    private var held: HeldAccount?
    /// The first sync held for the server to say pro (`startFirstSyncWhenServerSaysPro`).
    private var heldFirstSync: Task<Void, Never>?
    /// After "Keep" following an Ultra purchase in this flow: the wait for the server to hear of it (`startUltraConfirmation`).
    private var ultraConfirmation: Task<Void, Never>?

    /// - Parameter runFirstSync: one `refreshAndSync` with the listener's conflict strategy; the presenter supplies it.
    /// - Parameter ultraMode: the coordinator behind the Ultra choice; nil keeps today's flow exactly.
    init(settings: SettingsManager, podcastManager: PodcastManager, entitlements: EntitlementStore,
         subscriptions: SubscriptionManager, runFirstSync: @escaping @MainActor () async -> Void,
         ultraMode: UltraModeCoordinator? = nil, dependencies: Dependencies = Dependencies()) {
        self.settings = settings
        self.podcastManager = podcastManager
        self.entitlements = entitlements
        self.subscriptions = subscriptions
        self.runFirstSync = runFirstSync
        self.ultraMode = ultraMode
        self.dependencies = dependencies
    }

    var syncUnlocked: Bool { entitlements.syncUnlocked }

    var proPurchaseAvailable: Bool { entitlements.proPurchaseAvailable }

    /// A sign-in here is beside the listener's own sync: the coordinator was passed in, and the active profile is a gPodder,
    /// Nextcloud, gpodder.net or Vault profile, not a YourPods profile on a server (`UltraChoicePolicy.offer` reads it the same way).
    /// Onboarding (no active profile) and an active YourPods profile are today's flow.
    private var besideSync: Bool {
        guard ultraMode != nil, let active = settings.activeProfile else { return false }
        return !(active.profileType == .yourpodsPro && !active.isLocal)
    }

    // MARK: - gPodder, Nextcloud, gpodder.net

    /// Checks the connection, then saves a new gPodder profile or promotes the Vault profile, wires it, and runs the first
    /// sync. Throws, with nothing saved, when the device is locked or the connection check fails.
    func connectServer(_ form: ServerForm, target: ConnectTarget) async throws {
        let client = dependencies.makeGPodderClient(form)
        switch target {
        case .newProfile:
            // The flow asked for the unlock first; this is the backstop for a refund that arrived since.
            guard entitlements.syncUnlocked else {
                Self.logger.info("⟦setup⟧ server not connected: sync locked")
                throw SyncUnlockError.locked
            }
            // Every saved gPodder profile passes a connection check first. Nothing is saved before it.
            _ = try await client.getSubscriptionChanges(deviceId: form.effectiveDeviceID, since: 0)
            let profile = form.makeProfile()
            settings.saveGPodderPassword = true
            savePassword(form.password, for: profile)
            try save(profile)
            try await activate(profile, client: client)
        case .promote(let vaultID):
            let vault = try savedProfile(vaultID)
            do {
                _ = try await podcastManager.promoteVaultToSync(profile: vault, client: client,
                                                                server: form, defaults: dependencies.defaults)
            } catch {
                // A failed connection check converted nothing and changes no setting. When only the upload failed, the
                // profile is converted and its password is stored, so the setting that reads it back goes on.
                if isConverted(vaultID) { settings.saveGPodderPassword = true }
                throw error
            }
            settings.saveGPodderPassword = true
        case .ultraOnly, .moveLibrary:
            // Targets of a YourPods account only: a server form never asks for them.
            Self.logger.error("⟦setup⟧ server not connected: an Ultra-only or move target is for a YourPods account")
            throw SyncSetupConnectorError.signInAgain
        }
        Self.logger.info("⟦setup⟧ \(form.kind.rawValue, privacy: .public) connected; first sync")
        await runFirstSync()
    }

    // MARK: - YourPods

    /// Creates the account or signs in, records the session, sends this device's proof and identifies RevenueCat. Saves
    /// no profile. Drops any account still held before it holds the new one, and signs that one out unless a saved YourPods
    /// profile uses it. Refuses, before Firebase is touched, an account other than the YourPods one already saved here.
    ///
    /// Beside the listener's own sync (`besideSync`), a sign-in for the Ultra plan, or one whose session says Ultra, is deferred:
    /// the session is applied for the account only and no proof is sent until the listener has chosen. `plan` defaults to nil for
    /// the callers that predate it; the flow always passes its own.
    func signIn(_ intent: AccountIntent, email: String, password: String, plan: SetupPlan? = nil) async -> AccountSignInOutcome {
        await discardHeldAccount()
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        // One YourPods account per device. Firebase is one process-wide session and nothing signs a saved YourPods profile
        // in again from its Keychain password, so signing in as another account would replace the saved profile's session,
        // and leaving would sign that one out too. The same account may sign in again.
        let savedAccounts = savedLiveAccounts()
        if !savedAccounts.isEmpty, !savedAccounts.contains(where: { EntitlementStore.isSameAccount($0, as: address) }) {
            Self.logger.info("⟦setup⟧ sign-in refused: a different YourPods account is already saved on this device")
            return .failed(Self.yourPodsAccountOnDevice)
        }
        let auth = dependencies.makeAuth()
        // Set once the auth call returned. Firebase is a process-wide singleton: a call that THREW (a wrong password)
        // signed nothing in and must sign nothing out.
        var authenticated = false
        do {
            if intent == .signIn {
                _ = try await auth.signIn(email: address, password: password)
            } else {
                _ = try await auth.createUser(email: address, password: password)
            }
            authenticated = true
            // Firebase's session is now this account's, whatever the session check below answers (the Ultra account resolver).
            subscriptions.firebaseSignedIn()
            let link = dependencies.makeAccountLink(auth)
            let session = try await link.api.validateSession()
            // For Ultra beside the listener's own sync, nothing is decided before they choose: the
            // session describes this account only, so its Pro verdict is not filed for the active profile, and no proof is sent.
            // The choice settles it (`settleDeferredSignIn`), or the coordinator does after a move.
            let deferred = besideSync && (plan == .ultra || session.ultra == true)
            var proof: SyncUnlockProofResult?
            if deferred {
                subscriptions.applyServerSession(session, accountOnly: true)
                Self.logger.info("⟦setup⟧ signed in for Ultra beside the listener's own sync: no Pro verdict for the active profile, no proof yet")
            } else {
                // The server's verdict first: a Pro account is never offered Pro, and the gate learns the tier.
                subscriptions.applyServerSession(session)
                // A pending account this device can prove a purchase for gets the proof now, before any profile exists, so
                // an unlocked answer is on record when the gate looks.
                proof = await entitlements.sendProofIfNeeded(
                    account: session.user.email, tier: session.accountTier,
                    submit: { try await link.api.submitSyncUnlockProof($0) })
                if SyncUnlockProofResult.blocksSignIn(proof, accountTier: session.accountTier),
                   let proof, let message = SyncUnlockProofCopy.message(for: proof) {
                    Self.logger.info("⟦setup⟧ sign-in stopped: our server refused this device's proof")
                    await signOutUnheld(auth, email: session.user.email)
                    return .refused(message)
                }
            }
            // RevenueCat by Firebase UID, so this account's purchases (web or app) are one customer. Never anonymous.
            if let uid = session.user.firebaseUid {
                subscriptions.identify(firebaseUID: uid,
                                       earlyAdopterPricingEligible: session.earlyAdopterPricingEligible ?? false)
            } else {
                Self.logger.error("⟦setup⟧ the session carries no Firebase UID: RevenueCat is not identified")
            }
            var tier = session.accountTier
            if case .tier(let answered) = proof { tier = answered }
            let account = AccountSession(id: UUID(), email: session.user.email, tier: tier,
                                         isPro: session.isProEntitled || tier == "pro")
            held = HeldAccount(session: account, link: link, auth: auth, password: password,
                               sessionSaysUltra: session.ultra ?? false, deferredSession: deferred ? session : nil,
                               hasUltra: session.ultra ?? false)
            Self.logger.info("⟦setup⟧ signed in: tier \(tier ?? "nil", privacy: .public)")
            return account.isUnlocked ? .ready(account) : .needsUnlockOrPro(account)
        } catch {
            Self.logger.error("⟦setup⟧ sign-in failed: \(error.localizedDescription, privacy: .public)")
            if authenticated { await signOutUnheld(auth, email: address) }
            return .failed(error.localizedDescription)
        }
    }

    /// Sends this device's proof for the held pending account, after the unlock sheet.
    func sendHeldProof(_ account: AccountSession) async -> AccountSignInOutcome {
        guard let current = held, current.session.id == account.id else {
            Self.logger.info("⟦setup⟧ proof not sent: the account is no longer held")
            return .failed(Self.signInAgain)
        }
        // Start with Sync on the card: the listener chose to sync with this account. A sign-in deferred for the Ultra choice
        // settles here, before the proof, so the proof's answer is recorded after the sign-in's session, never under it.
        guard await applyDeferredSessionInFull(current, account: account) else { return .failed(Self.signInAgain) }
        let proof = await entitlements.sendProofIfNeeded(
            account: current.session.email, tier: "pending",
            submit: { try await current.link.api.submitSyncUnlockProof($0) })
        // The listener may have walked away while the proof was in flight: the answer is about an account no longer held.
        guard held?.session.id == account.id else {
            Self.logger.info("⟦setup⟧ the account was left while its proof was in flight: answer dropped")
            return .failed(Self.signInAgain)
        }
        if let proof, let message = SyncUnlockProofCopy.message(for: proof) {
            Self.logger.info("⟦setup⟧ held account: our server refused this device's proof")
            return .refused(message)
        }
        guard case .tier(let tier) = proof else {
            Self.logger.info("⟦setup⟧ held account: this device holds no proof that unlocks it")
            return .needsUnlockOrPro(current.session)
        }
        let updated = current.session.with(tier: tier, isPro: current.session.isPro || tier == "pro")
        held?.session = updated
        return updated.isUnlocked ? .ready(updated) : .needsUnlockOrPro(updated)
    }

    /// Buys Pro for the held account, after RevenueCat's identity transition. On success the account is unlocked from
    /// RevenueCat's answer and the purchase window opens. A TestFlight (sandbox) build first asks
    /// the server whether this account may buy Pro in the sandbox (`.notSold` when not).
    func buyPro(_ account: AccountSession) async -> ProPurchaseOutcome {
        guard let current = held, current.session.id == account.id else {
            Self.logger.info("⟦setup⟧ Pro not bought: the account is no longer held")
            return .failed(Self.signInAgain)
        }
        if !entitlements.proPurchaseAvailable {
            guard await sandboxProAllowed(through: current.link) else { return .notSold }
            guard held?.session.id == account.id else {
                Self.logger.info("⟦setup⟧ Pro not bought: the account was left while the server was asked")
                return .failed(Self.signInAgain)
            }
        }
        do {
            // `purchasePro` waits for RevenueCat's identity transition (and so its offerings), so the first tap after
            // sign-up buys instead of failing with `notConfigured`.
            try await subscriptions.purchasePro()
        } catch {
            Self.logger.error("⟦setup⟧ Pro purchase failed: \(error.localizedDescription, privacy: .public)")
            return .failed(error.localizedDescription)
        }
        // The listener may have walked away during the purchase: write nothing back for an account no longer held.
        guard held?.session.id == account.id else {
            Self.logger.info("⟦setup⟧ Pro purchase finished for an account that is no longer held: nothing recorded")
            return .failed(Self.signInAgain)
        }
        guard subscriptions.isPro else {
            Self.logger.info("⟦setup⟧ Pro purchase not completed")
            return .cancelled
        }
        // RevenueCat raised the verdict. The server learns of the purchase only from RevenueCat's
        // webhook, so for a while a "pending" answer about this account is the server catching up
        // (`EntitlementStore.proPurchaseWindow`).
        entitlements.recordPurchasedPro(account: current.session.email)
        let upgraded = current.session.with(tier: "pro", isPro: true)
        held?.session = upgraded
        held?.boughtPro = true
        return .purchased(upgraded)
    }

    /// Saves and wires the held account's profile (new, or the promoted Vault profile), then runs the first sync. After a
    /// Pro purchase in this flow the first sync waits for the server to say pro. `.newProfile` and `.promote` for an account whose
    /// YourPods profile is already saved and inactive, with a coordinator present, move the library into that profile instead
    /// (`moveTheLibrary`).
    func connectAccount(_ account: AccountSession, target: ConnectTarget) async throws {
        guard var current = held, current.session.id == account.id else {
            Self.logger.info("⟦setup⟧ account not connected: it is no longer held")
            throw SyncSetupConnectorError.signInAgain
        }
        switch target {
        case .ultraOnly(let acknowledgedSyncUnlock):
            try await keepTheListenersSync(current, account: account, acknowledgedSyncUnlock: acknowledgedSyncUnlock)
            return
        case .moveLibrary:
            try await moveTheLibrary(current, account: account)
            return
        case .newProfile:
            // Never a second YourPods profile for one account: with this account's profile already saved and
            // inactive, choosing to sync with it moves the library into that profile, as the move target does.
            if movesIntoTheSavedProfile(current) {
                Self.logger.info("⟦setup⟧ this account's YourPods profile is already saved: Start with Sync moves the library into it")
                try await moveTheLibrary(current, account: account)
                return
            }
            current = try await settleDeferredSignIn(current, account: account)
            let profile = Self.yourPodsProfile(for: current.session.email)
            // kSecAttrAccessibleAfterFirstUnlock, as every profile password is. Nothing re-authenticates from it:
            // a YourPods profile syncs with Firebase's own session, and Edit Profile reads the password back.
            savePassword(current.password, for: profile)
            try save(profile)
            try await activate(profile, client: current.link.client)
        case .promote(let vaultID):
            // The same for "Move" from Vault: the Vault profile is never converted into a second one. The move
            // uploads the ACTIVE library, so only for the Vault profile that is active; otherwise today's promote.
            if vaultID == settings.activeProfileId, movesIntoTheSavedProfile(current) {
                Self.logger.info("⟦setup⟧ this account's YourPods profile is already saved: Move from Vault moves the library into it")
                try await moveTheLibrary(current, account: account)
                return
            }
            // A Vault that is not active, with this account's profile already saved: today's promote would make a second YourPods
            // profile of it and switch the listener's sync to it. Refused before anything changes.
            if vaultID != settings.activeProfileId, savedLiveProfile(of: current.session.email) != nil {
                Self.logger.info("⟦setup⟧ promote refused: the Vault profile is not active and this account's YourPods profile is already saved")
                throw UltraModeCoordinator.Failure.stopped
            }
            current = try await settleDeferredSignIn(current, account: account)
            let source = try await podcastManager.capturePromotionSource(profileID: vaultID, defaults: dependencies.defaults)
            let vault = source.profile
            // The upload (`/migrate`) is refused with `403 account pending` until the server has heard of the purchase, so
            // nothing is converted before it will take it: a kill mid-wait leaves the Vault library as it was.
            if current.boughtPro { try await waitForTheServerToTakeTheUpload(current, account: account) }
            guard held?.session.id == account.id else { throw SyncSetupConnectorError.signInAgain }
            try podcastManager.validatePromotionSource(source, defaults: dependencies.defaults)
            // The manager publishes ID, source action scope and client in one boundary. Passing
            // the pre-wait token prevents an intervening switch from being treated as a new request.
            savePassword(current.password, for: vault)
            // `uploadFailed` is thrown after the profile was converted and wired. The account stays held for the retry, and
            // the saved profile now marks it live (`isSavedLiveAccount`), so leaving the flow does not sign it out.
            _ = try await podcastManager.promoteVaultToPro(profile: vault, client: current.link.client,
                                                           email: current.session.email, baseUrl: Self.yourPodsBaseURL,
                                                           defaults: dependencies.defaults, capturedSource: source)
        }
        let waitForPro = current.boughtPro
        if held?.session.id == account.id { held = nil }
        guard waitForPro else {
            Self.logger.info("⟦setup⟧ YourPods account connected; first sync")
            await runFirstSync()
            return
        }
        Self.logger.info("⟦setup⟧ YourPods account connected; first sync once the server confirms Pro")
        startFirstSyncWhenServerSaysPro(api: current.link.api, email: current.session.email,
                                        accountOnly: current.deferredSession != nil)
    }

    /// The listener signed in for Ultra beside their own sync and then chose to sync with this account (Start with Sync or Pro on the
    /// card, or "Move" from Vault): what the sign-in deferred happens now, before anything is saved. The session is applied in full, so
    /// its Pro verdict is the sync profile's, and a pending account sends this device's proof, as the sign-in would have. Nothing for an
    /// account whose sign-in was not deferred, and nothing twice.
    /// - Throws: the proof's refusal as its `SyncUnlockProofCopy` message, with nothing connected and the account held; `signInAgain`
    ///   when the account was left while the proof was in flight.
    private func settleDeferredSignIn(_ current: HeldAccount, account: AccountSession) async throws -> HeldAccount {
        guard current.deferredSession != nil else { return current }
        guard await applyDeferredSessionInFull(current, account: account) else { throw SyncSetupConnectorError.signInAgain }
        var settled = current
        settled.deferredSession = nil
        guard settled.session.tier == "pending" else { return settled }
        let proof = await entitlements.sendProofIfNeeded(
            account: settled.session.email, tier: "pending",
            submit: { try await current.link.api.submitSyncUnlockProof($0) })
        guard held?.session.id == account.id else {
            Self.logger.info("⟦setup⟧ the account was left while its deferred proof was in flight: nothing connected")
            throw SyncSetupConnectorError.signInAgain
        }
        if let proof, let message = SyncUnlockProofCopy.message(for: proof) {
            Self.logger.info("⟦setup⟧ the deferred sign-in did not settle: our server refused this device's proof")
            throw SyncSetupConnectorError.proofRefused(message)
        }
        if case .tier(let tier) = proof {
            settled.session = settled.session.with(tier: tier, isPro: settled.session.isPro || tier == "pro")
            held = settled
        }
        return settled
    }

    /// The deferred sign-in's session, applied in full once, so its Pro verdict is the sync profile's. After a purchase in this flow
    /// the kept session is the pre-purchase one, so a fresh answer is asked for and applied instead; when that check fails nothing is
    /// applied (the first sync's wait applies the server's next answer), so a paid account is never recorded locked. Nothing for a
    /// sign-in that was not deferred.
    /// - Returns: false when the account was left while the fresh answer was in flight.
    private func applyDeferredSessionInFull(_ current: HeldAccount, account: AccountSession) async -> Bool {
        guard let kept = current.deferredSession else { return true }
        held?.deferredSession = nil
        guard current.boughtPro else {
            subscriptions.applyServerSession(kept)
            Self.logger.info("⟦setup⟧ the deferred sign-in settles: its session applied in full")
            return true
        }
        let fresh = try? await current.link.api.validateSession()
        guard held?.session.id == account.id else {
            Self.logger.info("⟦setup⟧ the account was left while the deferred sign-in settled: nothing applied")
            return false
        }
        if let fresh {
            subscriptions.applyServerSession(fresh)
            Self.logger.info("⟦setup⟧ the deferred sign-in settles after a purchase: a fresh session applied in full")
        } else {
            Self.logger.error("⟦setup⟧ the deferred sign-in settles after a purchase: the session check failed, nothing applied")
        }
        return true
    }

    /// "Keep my sync": the YourPods profile is saved inactive (or the one already saved for this account is
    /// used), the coordinator sets the Ultra-only mode for it, and nothing is activated, synced or sent of the library. The listener's
    /// own sync goes on as it was.
    ///
    /// Decided before anything is saved: with no choice to make here, or "Keep" not allowed beside the active profile, or a
    /// keep that would lock the listener's gPodder or Nextcloud sync without their confirmation, it throws and saves nothing. Should the
    /// coordinator refuse anyway, a profile saved by this call goes again, with its Keychain item. The account stays held on every
    /// refusal. On success the held account is dropped without signing out: the saved profile uses the session.
    /// - Throws: `UltraModeCoordinator.Failure` (`.busy` while another mode change runs, which the screen shows as nothing), or
    ///   `signInAgain` without a coordinator.
    private func keepTheListenersSync(_ current: HeldAccount, account: AccountSession, acknowledgedSyncUnlock: Bool) async throws {
        guard let ultraMode else {
            Self.logger.error("⟦setup⟧ Ultra-only not set: the flow passed no Ultra coordinator")
            throw SyncSetupConnectorError.signInAgain
        }
        // Asked before the save, so a busy coordinator leaves no profile behind.
        guard !ultraMode.isWorking else {
            Self.logger.info("⟦setup⟧ Ultra-only not set: another Ultra mode change is running")
            throw UltraModeCoordinator.Failure.busy
        }
        let email = current.session.email
        guard let offer = choiceOffer(for: email) else {
            Self.logger.info("⟦setup⟧ Ultra-only not set: no choice applies beside the active profile; nothing saved")
            throw UltraModeCoordinator.Failure.notNeeded
        }
        guard offer.keepAllowed else {
            Self.logger.info("⟦setup⟧ Ultra-only not set: the active gPodder profile is on the YourPods server; nothing saved")
            throw UltraModeCoordinator.Failure.refused(.activeSyncIsOnTheSameServer)
        }
        if offer.keepNeedsSyncUnlock, !acknowledgedSyncUnlock {
            Self.logger.info("⟦setup⟧ Ultra-only not set: it would lock the sync and the listener has not confirmed it; nothing saved")
            throw UltraModeCoordinator.Failure.needsSyncUnlockAcknowledged
        }
        let (profile, savedHere) = try savedOrNewYourPodsProfile(current)
        do {
            try await ultraMode.keep(profileID: profile.id, acknowledgedSyncUnlock: acknowledgedSyncUnlock)
        } catch {
            Self.logger.info("⟦setup⟧ Ultra-only refused by the coordinator: \(error.localizedDescription, privacy: .public)")
            if savedHere { removeProfileSavedHere(profile, deferredSignIn: current.deferredSession != nil) }
            throw error
        }
        if held?.session.id == account.id { held = nil }
        Self.logger.info("⟦setup⟧ the YourPods account is used for Ultra only; the listener's own sync goes on, no first sync")
        if current.boughtPro { startUltraConfirmation(api: current.link.api, email: current.session.email) }
    }

    /// After "Keep" following an Ultra purchase in this flow: the server learns of the purchase only from RevenueCat's webhook, so the
    /// session is asked on the first-sync schedule until it says Ultra, each answer applied for the Ultra-only account only. It stops
    /// once the mode is no longer in effect for this account (`EntitlementStore.ultraOnlyAccount`: the connector, a sync file, never
    /// reads the stored mode itself). It asks with the held account's own client, the same account and route as the resolver's
    /// session client (`POST /auth/session` only), because the connector is not handed the resolver.
    private func startUltraConfirmation(api: any YourPodsAccountAPI, email: String) {
        let sleep = dependencies.sleep
        let subscriptions = subscriptions
        let entitlements = entitlements
        Self.logger.info("⟦setup⟧ Ultra was bought in this flow: asking the session until the server says Ultra")
        // One wait at a time: an earlier one would otherwise run on unreachable.
        ultraConfirmation?.cancel()
        ultraConfirmation = Task {
            let outcome = await ProConfirmation.wait(
                api: api, delays: Self.proConfirmationDelays, sleep: sleep, checkFirst: false,
                isStillCurrent: { Self.isUltraOnlyAccount(email, in: entitlements) },
                apply: { subscriptions.applyServerSession($0, accountOnly: true) },
                until: { $0.ultra == true })
            switch outcome {
            case .abandoned: return
            case .confirmed: Self.logger.info("⟦setup⟧ the server confirmed Ultra for the Ultra-only account")
            case .timedOut: Self.logger.error("⟦setup⟧ the server did not confirm Ultra in time; the next session check asks again")
            }
        }
    }

    /// Whether the Ultra-only mode is still in effect for `email`. Logs when it is not: the wait after "Keep" stops.
    private static func isUltraOnlyAccount(_ email: String, in entitlements: EntitlementStore) -> Bool {
        guard EntitlementStore.isSameAccount(entitlements.ultraOnlyAccount(), as: email) else {
            logger.info("⟦setup⟧ the wait for Ultra was dropped: the mode is no longer in effect for this account")
            return false
        }
        return true
    }

    /// "Move my library to YourPods": after a purchase in this flow, first waits for the server to take the
    /// account off pending (the upload is refused until then); then saves the YourPods profile inactive (or uses the one already saved
    /// for this account) and hands it to the coordinator, which uploads the library (adds only) and switches only once the upload
    /// went up.
    ///
    /// A move that switched has already cleared the mode, applied the session in full, sent any proof and run one sync:
    /// the held account is dropped without signing out, as its profile is now the live sync profile, and no first sync runs here. A
    /// failed move leaves the mode absent and the account held, and its error reaches the screen. A profile this call saved goes again,
    /// with its Keychain item, its local data and the deferred sign-in's verdict (an Ultra-only account does not include Sync Unlock);
    /// a profile saved before it stays.
    /// - Throws: `UltraModeCoordinator.Failure` (`.busy` while another mode change runs, which the screen shows as nothing),
    ///   `signInAgain` when the Firebase session is not this account's, the account was left, or no coordinator was passed in.
    private func moveTheLibrary(_ current: HeldAccount, account: AccountSession) async throws {
        guard let ultraMode else {
            Self.logger.error("⟦setup⟧ library not moved: the flow passed no Ultra coordinator")
            throw SyncSetupConnectorError.signInAgain
        }
        guard !ultraMode.isWorking else {
            Self.logger.info("⟦setup⟧ library not moved: another Ultra mode change is running")
            throw UltraModeCoordinator.Failure.busy
        }
        if current.boughtPro { try await waitForTheServerToTakeTheUpload(current, account: account) }
        guard held?.session.id == account.id else { throw SyncSetupConnectorError.signInAgain }
        // Asked again: the wait above may have let another change start, and nothing is saved while one runs.
        guard !ultraMode.isWorking else {
            Self.logger.info("⟦setup⟧ library not moved: another Ultra mode change started during the wait")
            throw UltraModeCoordinator.Failure.busy
        }
        let (profile, savedHere) = try savedOrNewYourPodsProfile(current)
        do {
            try await ultraMode.moveLibrary(profileID: profile.id)
        } catch {
            Self.logger.info("⟦setup⟧ library not moved: \(error.localizedDescription, privacy: .public)")
            // A failed move switched nothing (the coordinator throws only before its switch); the check is a backstop, so the live
            // profile is never taken back.
            if savedHere, settings.activeProfileId != profile.id,
               removeProfileSavedHere(profile, deferredSignIn: current.deferredSession != nil) {
                // Whatever is filed under the profile this call saved goes with it. (The move files its pending adds only inside its
                // switch, so a failed move left none; this stays the backstop.)
                _ = podcastManager.clearProfileData(profileId: profile.id)
                // The listener left during the move: leaving kept the account signed in for the profile that has just gone. With no
                // account held for it and no profile using it, it is signed out as any abandoned account is.
                if !EntitlementStore.isSameAccount(held?.session.email, as: current.session.email) {
                    await signOutUnheld(current.auth, email: current.session.email, afterFailedMove: true)
                }
            }
            if error == .signInAgain { throw SyncSetupConnectorError.signInAgain }
            throw error
        }
        if held?.session.id == account.id { held = nil }
        Self.logger.info("⟦setup⟧ the library moved to YourPods; the coordinator ran its one sync, so no first sync here")
    }

    /// Holds the first sync until `/auth/session` says pro, so it never meets `403 account pending` while RevenueCat's
    /// webhook is on its way. Runs on after the flow has closed; at the end of the delays it syncs
    /// regardless, and the server's word decides from there. It is for the account that bought Pro: once another profile
    /// is active it applies nothing and syncs nothing.
    /// - Parameter accountOnly: the held account's sign-in is still deferred (never, once `.newProfile` or `.promote` settled it).
    private func startFirstSyncWhenServerSaysPro(api: any YourPodsAccountAPI, email: String, accountOnly: Bool) {
        let sleep = dependencies.sleep
        let runFirstSync = runFirstSync
        let subscriptions = subscriptions
        let settings = settings
        heldFirstSync = Task {
            let outcome = await ProConfirmation.wait(
                api: api, delays: Self.proConfirmationDelays, sleep: sleep, checkFirst: false,
                isStillCurrent: { Self.isActiveAccount(email, in: settings) },
                // A pending answer here changes nothing: the account is inside its purchase window.
                apply: { subscriptions.applyServerSession($0, accountOnly: accountOnly) },
                until: { $0.isProEntitled || $0.accountTier == "pro" })
            switch outcome {
            case .abandoned:
                return
            case .confirmed:
                Self.logger.info("⟦setup⟧ the server confirmed Pro; first sync")
            case .timedOut:
                Self.logger.error("⟦setup⟧ the server did not confirm Pro in time; first sync anyway")
            }
            await runFirstSync()
        }
    }

    /// Before a Vault merge after an in-app Pro purchase: waits until `/auth/session` no longer says `pending`, because
    /// `/migrate` answers `403 account pending` until RevenueCat's webhook reaches the server. Checks at once (before D a new
    /// account starts on `sync`, so this is usually the only check), then after each of `proUploadWaitDelays`. An absent tier
    /// counts as not pending, which keeps an older server working. At the end of the wait it goes on anyway: if the server
    /// still refuses, `promoteVaultToPro` reports `uploadPending` and the account stays held for a retry.
    /// - Throws: `signInAgain` when the account was left during the wait.
    private func waitForTheServerToTakeTheUpload(_ current: HeldAccount, account: AccountSession) async throws {
        Self.logger.info("⟦setup⟧ Pro was bought in this flow: waiting for the server to take the account off pending before the library goes up")
        let outcome = await ProConfirmation.wait(
            api: current.link.api, delays: Self.proUploadWaitDelays, sleep: dependencies.sleep, checkFirst: true,
            isStillCurrent: { self.held?.session.id == account.id },
            // A deferred account's session is not yet the sync profile's: no Pro verdict for the listener's own sync. This wait runs
            // only after a purchase, and a later settle then asks for a fresh answer (`applyDeferredSessionInFull`).
            apply: { self.subscriptions.applyServerSession($0, accountOnly: self.held?.deferredSession != nil) },
            until: { $0.accountTier != "pending" })
        switch outcome {
        case .abandoned:
            Self.logger.info("⟦setup⟧ the account was left while waiting for the server: nothing converted or uploaded")
            throw SyncSetupConnectorError.signInAgain
        case .timedOut:
            Self.logger.error("⟦setup⟧ the server still says pending after the wait; uploading anyway")
        case .confirmed:
            Self.logger.info("⟦setup⟧ the server took the account off pending")
        }
    }

    /// The choice to show before the held account is connected, or nil for today's flow: only for the held account, only beside the
    /// listener's own sync, and only when the account has Ultra. Asked of `UltraChoicePolicy` with the saved YourPods profile of that
    /// account, if one is saved (one saved before this flow), and the gate's status as it would be with the mode set for it.
    func ultraChoiceOffer(for account: AccountSession) -> UltraChoiceOffer? {
        guard besideSync, let current = held, current.session.id == account.id, current.hasUltra else {
            Self.logger.debug("⟦setup⟧ no Ultra choice: not beside a sync, the account is not held, or it has no Ultra")
            return nil
        }
        return choiceOffer(for: current.session.email)
    }

    /// Whether the active profile is still the YourPods account `email`. Logs when it is not: the held first sync stops.
    private static func isActiveAccount(_ email: String, in settings: SettingsManager) -> Bool {
        guard let active = settings.activeProfile, active.profileType == .yourpodsPro, !active.isLocal,
              EntitlementStore.isSameAccount(active.username, as: email) else {
            logger.info("⟦setup⟧ the held first sync was dropped: the active profile is no longer the account that bought Pro")
            return false
        }
        return true
    }

    /// Waits for the wait after "Keep" to end, whichever way it ends. For tests, which drive its delays with a fake `sleep`.
    func waitForUltraConfirmationForTesting() async {
        await ultraConfirmation?.value
    }

    /// Waits for the held first sync to end, whichever way it ends. For tests, which drive its delays with a fake `sleep`.
    func waitForHeldFirstSyncForTesting() async {
        await heldFirstSync?.value
    }

    /// Forgets the held account and signs it out, whether or not it is unlocked (a failed connect leaves an unlocked
    /// account held too), unless a saved YourPods profile uses that account: it syncs with Firebase's session. Only the held
    /// account's own session is signed out: Firebase's session is process-wide, so another account's is left alone.
    func discardHeldAccount() async {
        guard let current = held else {
            Self.logger.debug("⟦setup⟧ discardHeldAccount: no account held")
            return
        }
        held = nil
        forgetRememberedUltraAnswer(of: current.session.email)
        guard !isSavedLiveAccount(current.session.email) else {
            // A saved profile (a Vault profile converted before its upload failed, or one added earlier) syncs as this
            // account, so signing out would break it. Dropping `held` only ends the retry.
            Self.logger.info("⟦setup⟧ a held account was left: kept signed in, a saved YourPods profile uses it")
            return
        }
        if await isCurrentSession(of: current.session.email, in: current.auth) {
            await current.auth.signOut()
            subscriptions.signOut()
            Self.logger.info("⟦setup⟧ a held account was left: signed out")
        } else {
            Self.logger.info("⟦setup⟧ a held account was left: not signed out, Firebase's session is not that account's")
        }
        // A sign-in deferred for the Ultra choice filed the account's tier for it alone; walked away from, it must leave nothing that
        // unlocks sync once a profile of that account is saved later (an Ultra-only account does not include Sync Unlock).
        if current.deferredSession != nil { entitlements.pruneAccountVerdicts() }
    }

    /// Whether the server allows this account's sandbox Pro purchase: `GET /account/ultra`'s `appStoreSandboxProOk`.
    /// A failed fetch is a no, so a build that cannot ask sells nothing.
    private func sandboxProAllowed(through link: YourPodsAccountLink) async -> Bool {
        do {
            let offer = try await link.ultra.accountUltra()
            let allowed = entitlements.sellsPro(sandboxProOk: offer.appStoreSandboxProOk)
            Self.logger.info("⟦setup⟧ Pro in a sandbox build: the server \(allowed ? "allows" : "does not allow", privacy: .public) this account")
            return allowed
        } catch {
            Self.logger.error("⟦setup⟧ Pro in a sandbox build: GET /account/ultra failed, nothing sold: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: - Ultra

    /// A development or TestFlight build, which buys in the App Store sandbox.
    var isSandboxBuild: Bool {
        switch entitlements.channel {
        case .development, .testFlight: true
        case .appStore, .unknown: false
        }
    }

    /// What choosing Ultra does for the held account: its `GET /account/ultra` answer and session through
    /// `UltraOfferPolicy`, once RevenueCat's identity, and so its Ultra price and snapshot, has settled for this account. When the
    /// route would be Buy but RevenueCat already shows Ultra, the server has yet to hear of a purchase: the route connects instead,
    /// and the purchase is recorded as one made here, so the Vault upload and the first sync wait for the server. RevenueCat's
    /// answer changes nothing else: an account the offer policy keeps on the card stays there.
    func ultraRoute(for account: AccountSession) async -> SetupUltraRoute {
        guard let link = held?.link, held?.session.id == account.id else {
            Self.logger.info("⟦setup⟧ no Ultra route: the account is no longer held")
            return .unavailable(.notYet)
        }
        await subscriptions.waitForIdentityTransitionIfPending()
        await subscriptions.retryUltraOfferingIfMissing()
        let offer: AccountUltraOffer?
        do {
            offer = try await link.ultra.accountUltra()
        } catch {
            Self.logger.error("⟦setup⟧ GET /account/ultra failed for the held account: \(error.localizedDescription, privacy: .public)")
            offer = nil
        }
        let storefront = await entitlements.appStore.storefrontCountryCode()
        // The listener may have walked away during any of those waits. Nothing below suspends, so what is recorded is for the
        // account checked here.
        guard let current = held, current.session.id == account.id else {
            Self.logger.info("⟦setup⟧ no Ultra route: the account was left while its route was decided")
            return .unavailable(.notYet)
        }
        #if os(macOS)
        let isMac = true
        #else
        let isMac = false
        #endif
        // RevenueCat's answer is left out here: as a purchase in flight, the policy would let it connect an account the offer policy keeps on
        // the card (a failed fetch, sales closed, a sandbox build without the allowlist, or Pro billed some other way).
        let state = UltraOfferPolicy.resolve(UltraOfferPolicy.Input(
            hasActiveAccount: true, offer: offer, sessionSaysUltra: current.sessionSaysUltra, channel: entitlements.channel,
            isMac: isMac, storefrontIsUS: UltraOfferPolicy.isUSStorefront(storefront),
            priceLoaded: subscriptions.ultraDisplayPrice != nil, purchaseInFlight: nil))
        var route = SetupUltraRoute.from(state: state, sessionSaysUltra: current.sessionSaysUltra, isSandboxBuild: isSandboxBuild)
        // Buy needs a usable answer and a session that does not say Ultra, so this is paid, awaiting the server: never buy twice.
        if route == .buy, subscriptions.rcHasUltraEntitlement {
            // Without this, a promote can meet `403 account pending` after converting the profile.
            Self.logger.info("⟦setup⟧ RevenueCat already shows Ultra and the session does not: connecting, waiting for the server as after a purchase")
            entitlements.recordPurchasedPro(account: current.session.email)
            held?.boughtPro = true
            held?.hasUltra = true
            route = .connect
        }
        // Last, so only a Buy that survived the check above is asked which plan.
        route = SetupUltraRoute.offeringThePlans(route, state: state, offer: offer, monthlyPrice: subscriptions.ultraDisplayPrice,
                                                 yearlyPrice: subscriptions.ultraYearlyPrice)
        Self.logger.info("⟦setup⟧ Ultra route for the held account: \(String(describing: route), privacy: .public)")
        return route
    }

    /// Buys Ultra's `plan` for the held account, as `buyPro` buys Pro. Either plan's product carries RevenueCat's `pro`, and the server
    /// makes the account pro when it hears of it, so on success the account is Pro, the purchase window opens, and its first sync waits
    /// for the server as after a Pro purchase. The default plan (monthly) is for direct calls; the flow always names the plan.
    func buyUltra(_ account: AccountSession, plan: UltraPlan = .monthly) async -> UltraSetupPurchaseOutcome {
        guard held?.session.id == account.id else {
            Self.logger.info("⟦setup⟧ Ultra not bought: the account is no longer held")
            return .failed(Self.signInAgain)
        }
        let outcome = await subscriptions.purchaseUltra(plan: plan)
        // The listener may have walked away during the purchase: write nothing back for an account no longer held.
        guard let current = held, current.session.id == account.id else {
            Self.logger.info("⟦setup⟧ Ultra purchase finished for an account that is no longer held: nothing recorded")
            return .failed(Self.signInAgain)
        }
        switch outcome {
        case .purchased:
            entitlements.recordPurchasedPro(account: current.session.email)
            let upgraded = current.session.with(tier: "pro", isPro: true)
            held?.session = upgraded
            held?.boughtPro = true
            held?.hasUltra = true
            Self.logger.info("⟦setup⟧ Ultra bought for the held account (\(String(describing: plan), privacy: .public))")
            return .purchased(upgraded)
        case .pending:
            Self.logger.info("⟦setup⟧ Ultra purchase waits for approval")
            return .pending
        case .cancelled:
            Self.logger.info("⟦setup⟧ Ultra purchase cancelled")
            return .cancelled
        case .otherAccount:
            Self.logger.info("⟦setup⟧ Ultra purchase belongs to another YourPods account")
            return .failed(String(localized: UltraOfferCopy.otherAccount))
        case .failed, .unavailable:
            Self.logger.error("⟦setup⟧ Ultra purchase did not complete: \(String(describing: outcome), privacy: .public)")
            return .failed(String(localized: UltraOfferCopy.purchaseFailed))
        }
    }

    // MARK: - Private

    /// A new YourPods profile for `email`, as every connect builds it.
    private static func yourPodsProfile(for email: String) -> ServerProfile {
        ServerProfile(name: email, baseUrl: yourPodsBaseURL, username: email, deviceId: yourPodsDeviceID,
                      profileType: .yourpodsPro, proProfileName: yourPodsDeviceID)
    }

    /// The saved YourPods profile of the held account, or a new one saved inactive with its password in the Keychain. Never a
    /// second profile for the same account. `savedHere` says this call saved it.
    private func savedOrNewYourPodsProfile(_ current: HeldAccount) throws -> (profile: ServerProfile, savedHere: Bool) {
        if let saved = savedLiveProfile(of: current.session.email) {
            Self.logger.info("⟦setup⟧ the YourPods profile of this account is already saved: using it")
            return (saved, false)
        }
        let profile = Self.yourPodsProfile(for: current.session.email)
        savePassword(current.password, for: profile)
        try save(profile)
        return (profile, true)
    }

    /// Takes back a profile this connector saved a moment ago and never activated, with its Keychain item.
    /// - Parameter deferredSignIn: the call's held account was signed in deferred for the Ultra choice, read from the call's own copy,
    ///   so it holds even when the listener left during the call.
    /// - Returns: whether the profile was removed.
    @discardableResult
    private func removeProfileSavedHere(_ profile: ServerProfile, deferredSignIn: Bool) -> Bool {
        var profiles = ServerProfile.loadSaved(from: dependencies.defaults)
        profiles.removeAll { $0.id == profile.id }
        do {
            dependencies.defaults.set(try JSONEncoder().encode(profiles), forKey: "serverProfiles")
        } catch {
            Self.logger.error("⟦setup⟧ the YourPods profile this call saved could not be removed again: \(error.localizedDescription, privacy: .public)")
            return false
        }
        KeychainHelper.shared.deletePassword(forProfileId: profile.id)
        Self.logger.info("⟦setup⟧ the YourPods profile this call saved was removed again")
        if let email = UltraAccountResolver.liveYourPodsEmail(of: profile) { forgetRememberedUltraAnswer(of: email) }
        // A verdict the sign-in filed for an account with no profile left would count again once one is saved: an Ultra-only
        // account does not include Sync Unlock. A deferred sign-in records it again when the listener's choice settles it.
        if deferredSignIn { entitlements.pruneAccountVerdicts() }
        return true
    }

    /// Whether connecting the held account hands its already saved, inactive YourPods profile to the coordinator's move instead of
    /// saving or converting another (`.newProfile`, `.promote`). Never without a coordinator: today's flow.
    private func movesIntoTheSavedProfile(_ current: HeldAccount) -> Bool {
        guard ultraMode != nil, let saved = savedLiveProfile(of: current.session.email) else { return false }
        return saved.id != settings.activeProfileId
    }

    /// `UltraChoicePolicy.offer` for `email` beside the active profile, inside the setup flow.
    private func choiceOffer(for email: String) -> UltraChoiceOffer? {
        UltraChoicePolicy.offer(UltraChoicePolicy.Input(
            active: settings.activeProfile, email: email, savedProfile: savedLiveProfile(of: email),
            savedProfileIsUltraOnly: EntitlementStore.isSameAccount(entitlements.ultraOnlyAccount(), as: email),
            statusAssumingUltraOnly: entitlements.status(assumingUltraOnly: email), inSetupFlow: true))
    }

    /// The saved YourPods profile on a server that belongs to `email`, if one is saved.
    private func savedLiveProfile(of email: String) -> ServerProfile? {
        ServerProfile.loadSaved(from: dependencies.defaults).first { profile in
            UltraAccountResolver.liveYourPodsEmail(of: profile).map { EntitlementStore.isSameAccount($0, as: email) } ?? false
        }
    }

    private func savedProfile(_ id: String) throws -> ServerProfile {
        guard let profile = ServerProfile.loadSaved(from: dependencies.defaults).first(where: { $0.id == id }) else {
            Self.logger.error("⟦setup⟧ profile \(id, privacy: .public) is not among the saved profiles")
            throw PodcastManager.PromotionError.profileNotFound
        }
        return profile
    }

    private func save(_ profile: ServerProfile) throws {
        var profiles = ServerProfile.loadSaved(from: dependencies.defaults)
        profiles.append(profile)
        dependencies.defaults.set(try JSONEncoder().encode(profiles), forKey: "serverProfiles")
    }

    /// Whether the saved profile `id` has been converted from Vault: it has a server now.
    private func isConverted(_ id: String) -> Bool {
        guard let profile = ServerProfile.loadSaved(from: dependencies.defaults).first(where: { $0.id == id }) else { return false }
        return !profile.isLocal
    }

    /// The usernames of the saved YourPods profiles that are on a server (not Vault).
    private func savedLiveAccounts() -> [String] {
        ServerProfile.loadSaved(from: dependencies.defaults).compactMap {
            $0.profileType == .yourpodsPro && !$0.isLocal ? $0.username : nil
        }
    }

    /// Whether a saved YourPods profile (on a server, not Vault) belongs to `email`. Read from the saved profiles, so it
    /// holds however the account came to be held: Firebase's session is the one that profile syncs with.
    private func isSavedLiveAccount(_ email: String) -> Bool {
        EntitlementStore.savedProfileUsesSession(of: email, in: ServerProfile.loadSaved(from: dependencies.defaults))
    }

    /// Signs out the Firebase session a sign-in opened and then returned without holding, or that a failed move's rollback left
    /// with no profile and no held account, unless a saved YourPods profile uses `email`.
    /// - Parameter afterFailedMove: the caller is a failed move's rollback, not a sign-in; only the log line differs.
    private func signOutUnheld(_ auth: any AuthProvider, email: String, afterFailedMove: Bool = false) async {
        forgetRememberedUltraAnswer(of: email)
        guard !isSavedLiveAccount(email) else {
            if afterFailedMove {
                Self.logger.info("⟦setup⟧ failed move rolled back: kept signed in, a saved YourPods profile uses this account")
            } else {
                Self.logger.info("⟦setup⟧ sign-in stopped: kept signed in, a saved YourPods profile uses this account")
            }
            return
        }
        if afterFailedMove {
            // The listener left during the move, so Firebase's process-wide session may be another account's by now.
            guard await isCurrentSession(of: email, in: auth) else {
                Self.logger.info("⟦setup⟧ failed move rolled back: not signed out, Firebase's session is not that account's")
                return
            }
            Self.logger.info("⟦setup⟧ failed move rolled back after the listener left: signing out the account no profile uses")
        } else {
            Self.logger.info("⟦setup⟧ signing out the session this sign-in opened: no account is held")
        }
        await auth.signOut()
        subscriptions.signOut()
    }

    /// Forgets the Ultra answer remembered on this device for `email` (`SettingsManager.lastUltraAdvisory`, which the store wrote from
    /// this flow's sign-in, maybe before any profile existed) once the account leaves the flow, unless a saved YourPods profile still
    /// uses its session. Another account's record is left alone. The email is never logged.
    private func forgetRememberedUltraAnswer(of email: String) {
        guard !isSavedLiveAccount(email) else {
            Self.logger.debug("⟦setup⟧ remembered Ultra answer kept: a saved YourPods profile still uses this account")
            return
        }
        if settings.forgetLastUltraAdvisory(account: email) {
            Self.logger.info("⟦setup⟧ the Ultra answer remembered for the account that left was forgotten")
        }
    }

    /// Whether Firebase's session (process-wide) is `email`'s account now.
    private func isCurrentSession(of email: String, in auth: any AuthProvider) async -> Bool {
        EntitlementStore.isSameAccount(await auth.currentUserEmail, as: email)
    }

    private func savePassword(_ password: String, for profile: ServerProfile) {
        if !KeychainHelper.shared.save(password: password, forProfileId: profile.id) {
            Self.logger.error("⟦setup⟧ the password for \(profile.id, privacy: .public) could not be saved to the Keychain")
        }
    }

    /// Active first, then wired: the gate admits a YourPods client by the ACTIVE account's verdict
    /// (`EntitlementStore.admits`), so wiring first asked about the previous account.
    ///
    /// A sync still running for the previous profile is cancelled first, as every other profile switch does
    /// (`ProfileSelectionView.activateProfile`): it keeps its old client but reads the active profile live, so left running
    /// it would file the old account's shows under, and push this profile's pending adds to, the wrong account.
    private func activate(_ profile: ServerProfile, client: (any SyncClient)?) async throws {
        if settings.activeProfileId != profile.id { podcastManager.cancelActiveSync() }
        try await podcastManager.withDiscoveryBindingPublication(profile: profile,
            activeProfileID: profile.id, client: client) {
            settings.activeProfileId = profile.id
            podcastManager.switchActiveProfile(to: profile.id)
            podcastManager.setSyncClient(client, deviceId: profile.deviceId)
            podcastManager.loadSubscriptions()
        }
    }
}

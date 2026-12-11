import RevenueCat
import SwiftData
import XCTest
@testable import YourPods

/// The live sync-setup services: sign-in sends the proof before anything is saved, a profile
/// is active before its client is wired, every gPodder profile is checked first, and Pro waits for RevenueCat.
@MainActor
final class SyncSetupConnectorTests: XCTestCase {

    // Concurrency-safety: test-only; every field is guarded by `lock`.
    private final class FakeAccountAPI: YourPodsAccountAPI, UltraAccountAPI, @unchecked Sendable {
        private let lock = NSLock()
        private var sessions: [ProSessionResponse]
        private let proof: SyncUnlockProofResult
        private var proofs = 0
        private var validations = 0
        private var validationError: Error?
        private var submitHook: (@Sendable () async -> Void)?
        private var validateHook: (@Sendable (Int) async -> Void)?
        private var offer: AccountUltraOffer?
        private var offerFetches = 0
        private var ultraFetchHook: (@Sendable () async -> Void)?
        /// How many times `GET /account/ultra` was asked.
        var ultraFetches: Int { lock.withLock { offerFetches } }
        /// What `GET /account/ultra` answers from now on. Until one is set, the fetch fails as a dropped connection does.
        func answerUltra(_ offer: AccountUltraOffer) { lock.withLock { self.offer = offer } }
        /// Runs while `GET /account/ultra` is in flight, before the answer comes back.
        func onUltraFetch(_ hook: @escaping @Sendable () async -> Void) { lock.withLock { ultraFetchHook = hook } }
        func accountUltra() async throws -> AccountUltraOffer {
            let hook = lock.withLock { offerFetches += 1; return ultraFetchHook }
            await hook?()
            return try lock.withLock {
                guard let offer else { throw URLError(.networkConnectionLost) }
                return offer
            }
        }
        /// Session answers in order; the last one repeats.
        init(session: ProSessionResponse, then later: [ProSessionResponse] = [], proof: SyncUnlockProofResult = .tier("sync")) {
            sessions = [session] + later
            self.proof = proof
        }
        var proofsSubmitted: Int { lock.withLock { proofs } }
        var sessionChecks: Int { lock.withLock { validations } }
        /// Every `validateSession` from now on throws `error`.
        func failValidation(with error: Error) { lock.withLock { validationError = error } }
        /// Runs while a proof is in flight, before the answer comes back.
        func onSubmit(_ hook: @escaping @Sendable () async -> Void) { lock.withLock { submitHook = hook } }
        /// Runs inside each `validateSession`, with how many have been made (this one included), before it answers.
        func onValidate(_ hook: @escaping @Sendable (Int) async -> Void) { lock.withLock { validateHook = hook } }
        func validateSession() async throws -> ProSessionResponse {
            let (hook, count) = lock.withLock { () -> ((@Sendable (Int) async -> Void)?, Int) in
                validations += 1
                return (validateHook, validations)
            }
            await hook?(count)
            return try lock.withLock {
                if let validationError { throw validationError }
                return sessions.count > 1 ? sessions.removeFirst() : sessions[0]
            }
        }
        func submitSyncUnlockProof(_ proof: SyncUnlockProof) async throws -> SyncUnlockProofResult {
            let hook = lock.withLock { proofs += 1; return submitHook }
            await hook?()
            return self.proof
        }
    }

    // Concurrency-safety: test-only; `calls` and the signed-in email are guarded by `lock`.
    private final class FakeAuth: AuthProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        private var signInError: Error?
        private var signedIn: String?
        var calls: [String] { lock.withLock { log } }
        var isAuthenticated: Bool { true }
        /// As Firebase's process-wide user: set by a sign-in or a sign-up that returned, cleared by a sign-out.
        var currentUserEmail: String? { lock.withLock { signedIn } }
        /// Every `signIn` from now on throws `error`, as a wrong password does.
        func failSignIn(with error: Error) { lock.withLock { signInError = error } }
        /// Another account is signed in to Firebase now, as if by another screen.
        func becomeSignedIn(as email: String) { lock.withLock { signedIn = email } }
        func signIn(email: String, password: String) async throws -> String {
            try lock.withLock {
                log.append("signIn(\(email))")
                if let signInError { throw signInError }
                signedIn = email
            }
            return "t"
        }
        func createUser(email: String, password: String) async throws -> String {
            lock.withLock { log.append("createUser(\(email))"); signedIn = email }
            return "t"
        }
        func getValidToken() async throws -> String { "t" }
        func signOut() async { lock.withLock { log.append("signOut"); signedIn = nil } }
    }

    // Concurrency-safety: test-only; both logs are guarded by `lock`.
    private final class SleepLog: @unchecked Sendable {
        private let lock = NSLock()
        private var log: [Duration] = []
        private var lockedLog: [Bool] = []
        private var onWait: (@MainActor @Sendable (Int) -> Void)?
        var values: [Duration] { lock.withLock { log } }
        /// Runs inside each faked wait, with how many waits came before it. Tests use it to change the world mid-hold.
        var hook: (@MainActor @Sendable (Int) -> Void)? {
            get { lock.withLock { onWait } }
            set { lock.withLock { onWait = newValue } }
        }
        /// Whether the account was locked at the moment each wait began.
        var lockedAtEachWait: [Bool] { lock.withLock { lockedLog } }
        func append(_ duration: Duration, locked: Bool) { lock.withLock { log.append(duration); lockedLog.append(locked) } }
    }

    /// Answers the YourPods calls the connector's Pro client makes. The library upload is `/api/yourpods/migrate`.
    private final class ProStubProtocol: URLProtocol {
        // Concurrency-safety: test-only; setUp resets these and each test runs its requests serially.
        nonisolated(unsafe) static var status = 200
        /// Replaces the success body, for the server's `403 {"error":"account pending"}`.
        nonisolated(unsafe) static var body: Data?
        nonisolated(unsafe) static var paths: [String] = []
        static func reset() { status = 200; body = nil; paths = [] }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.paths.append(request.url?.path ?? "")
            let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: Self.status,
                                           httpVersion: "HTTP/1.1", headerFields: nil)
            if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            client?.urlProtocol(self, didLoad: Self.body ?? Data(#"{"subscriptionsCount":1,"episodeActionsCount":0}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var container: ModelContainer!
    private var manager: PodcastManager!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var settings: SettingsManager!
    private var appStore: FakeAppStoreClient!
    private var entitlements: EntitlementStore!
    private var rc: RevenueCatSessionFake!
    private var subscriptions: SubscriptionManager!
    private var auth: FakeAuth!
    private var firstSyncs = 0
    private var firstSyncDone: XCTestExpectation?
    private var sleeps = SleepLog()
    /// Episode-action scopes a test switched to, whose (empty) files are removed in tearDown.
    private var scopedProfileIDs: [String] = []
    /// Vault profiles whose library a test seeded into `UserDefaults.standard`, where the promotion reads it.
    private var seededLibraryIDs: [String] = []
    /// Profiles a test of the old profile's running sync saved into `UserDefaults.standard`, with everything keyed by them.
    private var standardProfileIDs: [String] = []
    /// What the first sync the connector ran reported, for the tests whose first sync is a real `refreshAndSync`.
    private var firstSyncOutcome: PodcastManager.SyncRunOutcome?

    override func setUp() async throws {
        try await super.setUp()
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        manager = PodcastManager(modelContext: container.mainContext)
        suiteName = "SyncSetupConnectorTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        self.settings = settings
        manager.settingsManager = settings
        appStore = FakeAppStoreClient()
        let rc = RevenueCatSessionFake(identity: "$RCAnonymousID:fixture", productID: "pro_yearly")
        self.rc = rc
        subscriptions = SubscriptionManager(configureClient: { _ in rc }, currentFirebaseUID: { "uid-1" })
        wireEntitlements(channel: .testFlight)
        auth = FakeAuth()
        firstSyncs = 0
        firstSyncDone = nil
        sleeps = SleepLog()
        scopedProfileIDs = []
        seededLibraryIDs = []
        standardProfileIDs = []
        firstSyncOutcome = nil
        VaultPromotionTests.PromotionStubProtocol.reset()
        ProStubProtocol.reset()
    }

    override func tearDown() async throws {
        for id in ServerProfile.loadSaved(from: defaults).map(\.id) { KeychainHelper.shared.deletePassword(forProfileId: id) }
        for id in scopedProfileIDs { manager.episodeActionSync.deleteProfileFiles(forProfileId: id) }
        for id in seededLibraryIDs { UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(id)") }
        if !standardProfileIDs.isEmpty {
            for id in standardProfileIDs {
                KeychainHelper.shared.deletePassword(forProfileId: id)
                _ = manager.clearProfileData(profileId: id)
                manager.episodeActionSync.deleteProfileFiles(forProfileId: id)
            }
            for key in ["activeProfileId", "serverProfiles", "episodeActionMap", "syncConflictCounts"] {
                UserDefaults.standard.removeObject(forKey: key)
            }
            clearAudioPersistenceDefaults()
        }
        defaults.removePersistentDomain(forName: suiteName)
        manager = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    /// A fresh `entitlements` for `channel`, over this test's defaults and App Store fake, wired the way YourPodsApp wires it.
    /// setUp builds a TestFlight one; a test that needs another channel calls this again before `connector(_:)`.
    private func wireEntitlements(channel: BuildChannel) {
        let entitlements = EntitlementStore(defaults: defaults, appStore: appStore, channel: channel, build: "26.10.0(9)")
        self.entitlements = entitlements
        let settings = self.settings!
        let subscriptions = self.subscriptions!
        entitlements.isPro = { [weak subscriptions] in subscriptions?.isPro ?? false }
        entitlements.activeAccount = {
            guard let active = settings.activeProfile, active.profileType == .yourpodsPro, !active.isLocal else { return nil }
            return active.username
        }
        subscriptions.onAccountTier = { [weak entitlements] tier, isPro, account in
            entitlements?.recordAccountTier(tier, isPro: isPro, account: account)
        }
        manager.syncAdmission = entitlements
    }

    private static func session(_ email: String = "me@example.com", tier: String?, isPro: Bool = false,
                                ultra: Bool? = nil) throws -> ProSessionResponse {
        var json: [String: Any] = ["user": ["id": "u1", "email": email, "firebaseUid": "uid-1"],
                                   "isPro": isPro, "earlyAdopterPricingEligible": false]
        if let tier { json["accountTier"] = tier }
        if let ultra { json["ultra"] = ultra }
        return try JSONDecoder().decode(ProSessionResponse.self, from: JSONSerialization.data(withJSONObject: json))
    }

    /// - Parameters:
    ///   - overrideSettings: the settings the connector writes; `settings` (the isolated suite) when nil.
    ///   - overrideDefaults: where the connector keeps its profiles; the isolated suite when nil.
    ///   - overrideFirstSync: what the first sync does, after it is counted; nothing when nil.
    private func connector(_ api: FakeAccountAPI, settings overrideSettings: SettingsManager? = nil,
                           defaults overrideDefaults: UserDefaults? = nil,
                           runFirstSync overrideFirstSync: (@MainActor () async -> Void)? = nil) -> SyncSetupConnector {
        var deps = SyncSetupConnector.Dependencies()
        deps.defaults = overrideDefaults ?? defaults
        let auth = self.auth!
        deps.makeAuth = { auth }
        deps.makeAccountLink = { auth in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ProStubProtocol.self]
            return YourPodsAccountLink(api: api, client: YourPodsProClient(baseUrl: SyncSetupConnector.yourPodsBaseURL,
                                                                           authProvider: auth,
                                                                           session: URLSession(configuration: config)),
                                       ultra: api)
        }
        deps.makeGPodderClient = { form in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [VaultPromotionTests.PromotionStubProtocol.self]
            return form.makeClient(session: URLSession(configuration: config))
        }
        let sleeps = self.sleeps
        let entitlements = self.entitlements!
        // Instant: the test reads the schedule, and what the gate thought of the account when each wait began.
        deps.sleep = { duration in
            let index = sleeps.values.count
            let hook = sleeps.hook
            let locked = await MainActor.run {
                hook?(index)
                return entitlements.isAccountLocked("me@example.com")
            }
            sleeps.append(duration, locked: locked)
        }
        return SyncSetupConnector(settings: overrideSettings ?? settings, podcastManager: manager, entitlements: entitlements,
                                  subscriptions: subscriptions,
                                  runFirstSync: { [weak self] in
                                      self?.firstSyncs += 1
                                      self?.firstSyncDone?.fulfill()
                                      await overrideFirstSync?()
                                  },
                                  dependencies: deps)
    }

    private func saved() -> [ServerProfile] { ServerProfile.loadSaved(from: defaults) }

    /// A saved, active Vault profile with one subscription, so a promotion has a library to upload.
    private func activeVaultWithALibrary() throws -> ServerProfile {
        let vault = ServerProfile(id: "connector-vault-\(UUID().uuidString)", name: "Vault Mode")
        defaults.set(try JSONEncoder().encode([vault]), forKey: "serverProfiles")
        settings.activeProfileId = vault.id
        // Scope the episode-action state to this fresh profile, so no history left on the simulator is uploaded.
        manager.switchActiveProfile(to: vault.id)
        scopedProfileIDs.append(vault.id)
        UserDefaults.standard.set(try JSONEncoder().encode(Set(["https://feeds.example.com/a.xml"])),
                                  forKey: "subscriptionUrls_\(vault.id)")
        seededLibraryIDs.append(vault.id)
        return vault
    }

    private struct UnexpectedOutcome: Error {}

    /// A connector with a signed-in account the server called pending and this device has no proof for.
    private func signedInPending(proof: SyncUnlockProofResult = .tier("sync")) async throws
        -> (connector: SyncSetupConnector, api: FakeAccountAPI, account: AccountSession) {
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"), proof: proof)
        let c = connector(api)
        guard case .needsUnlockOrPro(let account) = await c.signIn(.signIn, email: "me@example.com", password: "pw") else {
            XCTFail("expected needsUnlockOrPro")
            throw UnexpectedOutcome()
        }
        return (c, api, account)
    }

    private func unlockTheDevice() {
        entitlements.record(.syncUnlock(environment: .sandbox))
        XCTAssertTrue(entitlements.syncUnlocked, "precondition: a TestFlight build counts a sandbox unlock")
    }

    private static let form = ServerForm(kind: .gpodderNet, profileName: "", serverURL: "https://gpodder.example.com",
                                         username: "me", password: "pw", deviceID: "phone", authMethod: .manual)

    // MARK: - Sign-in

    func test_signIn_sendsTheProofBeforeSavingAnything_andIdentifiesRevenueCat() async throws {
        appStore.state.withLock { $0.current = [.syncUnlock(environment: .sandbox)] }
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"), proof: .tier("sync"))
        let outcome = await connector(api).signIn(.createForSync, email: " me@example.com ", password: "pw")
        guard case .ready(let account) = outcome else { return XCTFail("expected ready, got \(outcome)") }
        XCTAssertEqual(account.tier, "sync", "the proof's answer, not the session's pending")
        XCTAssertEqual(api.proofsSubmitted, 1)
        XCTAssertEqual(auth.calls, ["createUser(me@example.com)"], "trimmed")
        XCTAssertTrue(saved().isEmpty, "sign-in saves no profile")
        XCTAssertNil(manager.currentSyncClient)
        await subscriptions.waitForPendingIdentityTransitionForTesting()
        XCTAssertTrue(rc.callLog.contains("logIn(uid-1)"), "RevenueCat by Firebase UID, after the proof")
    }

    func test_signIn_pendingWithNoProof_needsUnlockOrPro() async throws {
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))
        let outcome = await connector(api).signIn(.signIn, email: "me@example.com", password: "pw")
        guard case .needsUnlockOrPro(let account) = outcome else { return XCTFail("got \(outcome)") }
        XCTAssertFalse(account.isUnlocked)
        XCTAssertEqual(api.proofsSubmitted, 0, "this device holds nothing to send")
        XCTAssertTrue(saved().isEmpty)
    }

    func test_signIn_refusedProof_isRefused_andRevenueCatIsNotIdentified() async throws {
        appStore.state.withLock { $0.current = [.syncUnlock(environment: .sandbox)] }
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"), proof: .rejected(reason: "bad_signature"))
        let outcome = await connector(api).signIn(.createForSync, email: "me@example.com", password: "pw")
        XCTAssertEqual(outcome, .refused(SyncUnlockProofCopy.rejected))
        await subscriptions.waitForPendingIdentityTransitionForTesting()
        XCTAssertFalse(rc.callLog.contains { $0.hasPrefix("logIn") })
    }

    /// `SyncSetupFlow.submitAccount` clears its own `heldAccount` without telling the connector, so the connector must
    /// let go of the first account itself, and sign it out, before it holds the second.
    func test_signIn_discardsAndSignsOutThePreviouslyHeldAccount() async throws {
        let api = FakeAccountAPI(session: try Self.session("first@example.com", tier: "sync"),
                                 then: [try Self.session("second@example.com", tier: "sync")])
        let c = connector(api)
        guard case .ready(let first) = await c.signIn(.signIn, email: "first@example.com", password: "pw") else {
            return XCTFail("expected the first sign-in ready")
        }
        guard case .ready(let second) = await c.signIn(.signIn, email: "second@example.com", password: "pw") else {
            return XCTFail("expected the second sign-in ready")
        }
        XCTAssertEqual(auth.calls, ["signIn(first@example.com)", "signOut", "signIn(second@example.com)"],
                       "the first account is signed out before the second signs in")
        XCTAssertNotEqual(first.id, second.id)
        do {
            try await c.connectAccount(first, target: .newProfile)
            XCTFail("the discarded first account cannot be connected")
        } catch {
            XCTAssertEqual(error as? SyncSetupConnectorError, .signInAgain)
        }
        XCTAssertTrue(saved().isEmpty)
    }

    /// Firebase is a process-wide singleton: a sign-in that succeeded at Firebase but then returned without holding the
    /// account would leave a session nothing signs out.
    func test_signIn_refusedProofAfterAuth_signsTheFirebaseSessionOut() async throws {
        appStore.state.withLock { $0.current = [.syncUnlock(environment: .sandbox)] }
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"), proof: .rejected(reason: "bad_signature"))
        let c = connector(api)
        let outcome = await c.signIn(.createForSync, email: "me@example.com", password: "pw")
        XCTAssertEqual(outcome, .refused(SyncUnlockProofCopy.rejected))
        XCTAssertEqual(auth.calls, ["createUser(me@example.com)", "signOut"], "nothing holds this session, so it is signed out")
        let again = AccountSession(id: UUID(), email: "me@example.com", tier: "sync", isPro: false)
        do {
            try await c.connectAccount(again, target: .newProfile)
            XCTFail("nothing is held")
        } catch {
            XCTAssertEqual(error as? SyncSetupConnectorError, .signInAgain)
        }
    }

    func test_signIn_sessionCheckFailsAfterAuth_signsTheFirebaseSessionOut() async throws {
        let api = FakeAccountAPI(session: try Self.session(tier: "sync"))
        api.failValidation(with: URLError(.notConnectedToInternet))
        let outcome = await connector(api).signIn(.signIn, email: "me@example.com", password: "pw")
        guard case .failed = outcome else { return XCTFail("expected failed, got \(outcome)") }
        XCTAssertEqual(auth.calls, ["signIn(me@example.com)", "signOut"])
    }

    /// The same email belongs to a profile that is saved and live. Firebase's session is the one that profile syncs with,
    /// so a sign-in that stops after authenticating must leave it signed in.
    private func saveALiveYourPodsProfile(username: String = "Me@Example.com") throws {
        let live = ServerProfile(name: username, baseUrl: SyncSetupConnector.yourPodsBaseURL, username: username,
                                 deviceId: "yourpodssync", profileType: .yourpodsPro)
        defaults.set(try JSONEncoder().encode([live]), forKey: "serverProfiles")
    }

    func test_signIn_refusedProofForASavedLiveAccount_signsNothingOut() async throws {
        try saveALiveYourPodsProfile()
        appStore.state.withLock { $0.current = [.syncUnlock(environment: .sandbox)] }
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"), proof: .rejected(reason: "bad_signature"))
        let outcome = await connector(api).signIn(.signIn, email: "me@example.com", password: "pw")
        XCTAssertEqual(outcome, .refused(SyncUnlockProofCopy.rejected))
        XCTAssertEqual(auth.calls, ["signIn(me@example.com)"], "a saved profile syncs as this account: no signOut")
    }

    func test_signIn_sessionCheckFailsForASavedLiveAccount_signsNothingOut() async throws {
        try saveALiveYourPodsProfile()
        let api = FakeAccountAPI(session: try Self.session(tier: "sync"))
        api.failValidation(with: URLError(.notConnectedToInternet))
        let outcome = await connector(api).signIn(.signIn, email: "me@example.com", password: "pw")
        guard case .failed = outcome else { return XCTFail("expected failed, got \(outcome)") }
        XCTAssertEqual(auth.calls, ["signIn(me@example.com)"])
    }

    /// A sign-in that authenticated tells the Ultra account resolver (through
    /// `SubscriptionManager.onSignedIn`, which the app wires to `noteAccountStateChanged()`) even when its session check then fails,
    /// so an Ultra-only account signed in again has its client at once. Without the mode the resolver fires nothing.
    func test_signIn_thatAuthenticated_reachesTheUltraAccountResolver_evenWhenTheSessionCheckFails() async throws {
        let yourPods = UltraOnlyWireWorld.yourPods
        let gPodder = UltraOnlyWireWorld.gPodder
        defaults.set(try JSONEncoder().encode([gPodder, yourPods]), forKey: "serverProfiles")
        let rows: [(name: String, mode: String?, expected: [UltraAccountResolver.Change])] = [
            ("Ultra-only", yourPods.id, [.accountState]),
            ("mode absent", nil, []),
        ]
        for (name, mode, expected) in rows {
            let world = UltraOnlyWireWorld(active: gPodder, saved: [gPodder, yourPods], mode: mode)
            world.signedIn = nil
            let resolver = world.resolver()
            var changes: [UltraAccountResolver.Change] = []
            resolver.onChange = { changes.append($0) }
            subscriptions.onSignedIn = { [auth] in   // as `YourPodsApp.init` wires it; Firebase's user is the fake auth's
                if auth?.calls.last == "signIn(\(UltraOnlyWireWorld.email))" { world.signedIn = UltraOnlyWireWorld.email }
                resolver.noteAccountStateChanged()
            }
            let api = FakeAccountAPI(session: try Self.session(UltraOnlyWireWorld.email, tier: "pro", isPro: true))
            api.failValidation(with: URLError(.notConnectedToInternet))

            let outcome = await connector(api).signIn(.signIn, email: UltraOnlyWireWorld.email, password: "pw")

            guard case .failed = outcome else { return XCTFail("\(name): expected failed, got \(outcome)") }
            XCTAssertEqual(changes, expected, name)
            if mode != nil {
                XCTAssertNotNil(resolver.ultraAPI(), "\(name): the account signed in again has its client")
            }
        }
    }

    /// A sign-in that threw signed nothing in, so it tells nobody.
    func test_EDGE_signIn_wrongPassword_doesNotReportASignIn() async throws {
        var signIns = 0
        subscriptions.onSignedIn = { signIns += 1 }
        auth.failSignIn(with: AuthProviderError.invalidCredentials)
        _ = await connector(FakeAccountAPI(session: try Self.session(tier: "sync"))).signIn(.signIn, email: "me@example.com",
                                                                                          password: "wrong")
        XCTAssertEqual(signIns, 0)
    }

    /// EDGE: a wrong password is an auth call that THREW. Nothing was signed in by it, and whoever is signed in already
    /// (Firebase is shared by the whole process) must stay so.
    func test_EDGE_signIn_wrongPassword_signsNothingOut() async throws {
        auth.failSignIn(with: AuthProviderError.invalidCredentials)
        let outcome = await connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
            .signIn(.signIn, email: "me@example.com", password: "wrong")
        XCTAssertEqual(outcome, .failed(AuthProviderError.invalidCredentials.localizedDescription))
        XCTAssertEqual(auth.calls, ["signIn(me@example.com)"], "no signOut after a failed authentication")
    }

    // MARK: - One YourPods account per device

    /// Firebase is one process-wide session, and nothing signs a saved YourPods profile in again from its Keychain password.
    /// Signing in as a different account would replace the saved profile's session, and leaving would sign that one out too.
    /// The flow already hides the way in; this refuses it before Firebase is touched.
    func test_signIn_asAnotherAccountThanTheSavedYourPodsProfile_isRefused() async throws {
        try saveALiveYourPodsProfile(username: "a@example.com")
        for intent in [AccountIntent.signIn, .createForSync, .createForPro, .createForUltra] {
            let api = FakeAccountAPI(session: try Self.session("b@example.com", tier: "sync"))
            let outcome = await connector(api).signIn(intent, email: " b@example.com ", password: "pw")
            XCTAssertEqual(outcome, .failed(SyncSetupConnector.yourPodsAccountOnDevice), "\(intent)")
            XCTAssertEqual(api.sessionChecks, 0, "\(intent): the server was not asked")
        }
        XCTAssertTrue(auth.calls.isEmpty, "Firebase was never signed in, so the saved account's session was not replaced")
        XCTAssertEqual(saved().count, 1)
    }

    /// Unchanged: the saved account's own email may sign in again (and gets a second profile, as before).
    /// A gPodder or Vault profile does not count, whatever its username.
    func test_signIn_table_whichSavedProfilesAllowASignIn() async throws {
        let yourPods = ServerProfile(name: "A@Example.com", baseUrl: SyncSetupConnector.yourPodsBaseURL,
                                     username: "A@Example.com", deviceId: "yourpodssync", profileType: .yourpodsPro)
        let gpodder = ServerProfile(name: "me", baseUrl: "https://gpodder.example.com", username: "a@example.com",
                                    deviceId: "phone", profileType: .gpodderNet)
        let vault = ServerProfile(id: "connector-local-\(UUID().uuidString)", name: "Vault Mode")
        let rows: [(saved: [ServerProfile], email: String, allowed: Bool, why: String)] = [
            ([yourPods], "a@example.com", true, "the saved account itself, spelled differently"),
            ([yourPods], "b@example.com", false, "another account"),
            ([gpodder], "b@example.com", true, "a gPodder profile"),
            ([vault], "b@example.com", true, "a Vault profile"),
            ([], "b@example.com", true, "no profile"),
            ([vault, yourPods], "b@example.com", false, "a Vault profile beside a YourPods one"),
        ]
        for row in rows {
            auth = FakeAuth()
            defaults.set(try JSONEncoder().encode(row.saved), forKey: "serverProfiles")
            let outcome = await connector(FakeAccountAPI(session: try Self.session(row.email, tier: "sync")))
                .signIn(.signIn, email: row.email, password: "pw")
            if row.allowed {
                guard case .ready = outcome else { XCTFail("expected ready: \(row.why), got \(outcome)"); continue }
                XCTAssertEqual(auth.calls, ["signIn(\(row.email))"], row.why)
            } else {
                XCTAssertEqual(outcome, .failed(SyncSetupConnector.yourPodsAccountOnDevice), row.why)
                XCTAssertTrue(auth.calls.isEmpty, row.why)
            }
        }
    }

    /// Every create intent, Ultra's account step among them, creates the account; only Sign In signs in.
    func test_signIn_table_eachIntentMakesItsFirebaseCall() async throws {
        let rows: [(intent: AccountIntent, call: String)] = [
            (.signIn, "signIn(me@example.com)"),
            (.createForSync, "createUser(me@example.com)"),
            (.createForPro, "createUser(me@example.com)"),
            (.createForUltra, "createUser(me@example.com)"),
        ]
        for row in rows {
            auth = FakeAuth()
            let outcome = await connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
                .signIn(row.intent, email: "me@example.com", password: "pw")
            guard case .ready = outcome else { XCTFail("\(row.intent): expected ready, got \(outcome)"); continue }
            XCTAssertEqual(auth.calls, [row.call], "\(row.intent)")
        }
    }

    // MARK: - The held account's proof

    func test_sendHeldProof_anUnlockingProof_makesTheAccountReady() async throws {
        let (c, api, account) = try await signedInPending(proof: .tier("sync"))
        appStore.state.withLock { $0.current = [.syncUnlock(environment: .sandbox)] }
        let outcome = await c.sendHeldProof(account)
        guard case .ready(let updated) = outcome else { return XCTFail("expected ready, got \(outcome)") }
        XCTAssertEqual(updated.tier, "sync")
        XCTAssertEqual(updated.id, account.id, "the same held account, with a newer tier")
        XCTAssertEqual(api.proofsSubmitted, 1)
        XCTAssertFalse(entitlements.isAccountLocked("me@example.com"))
        // The held account carries the update: it can be connected now.
        try await c.connectAccount(updated, target: .newProfile)
        scopedProfileIDs += saved().map(\.id)
        XCTAssertEqual(saved().count, 1)
    }

    func test_sendHeldProof_aStillPendingAnswer_staysOnTheCard() async throws {
        let (c, _, account) = try await signedInPending(proof: .tier("pending"))
        appStore.state.withLock { $0.current = [.syncUnlock(environment: .sandbox)] }
        let outcome = await c.sendHeldProof(account)
        guard case .needsUnlockOrPro(let updated) = outcome else { return XCTFail("expected needsUnlockOrPro, got \(outcome)") }
        XCTAssertEqual(updated.tier, "pending")
        XCTAssertTrue(entitlements.isAccountLocked("me@example.com"))
    }

    func test_sendHeldProof_aRejectedProof_isRefused() async throws {
        try await assertHeldProofRefused(.rejected(reason: "bad_signature"), SyncUnlockProofCopy.rejected)
    }

    func test_sendHeldProof_aProofPastTheAccountLimit_isRefused() async throws {
        try await assertHeldProofRefused(.limitReached(limit: 3), SyncUnlockProofCopy.limitReached)
    }

    private func assertHeldProofRefused(_ proof: SyncUnlockProofResult, _ message: String) async throws {
        let (c, api, account) = try await signedInPending(proof: proof)
        appStore.state.withLock { $0.current = [.syncUnlock(environment: .sandbox)] }
        let outcome = await c.sendHeldProof(account)
        XCTAssertEqual(outcome, .refused(message))
        XCTAssertEqual(api.proofsSubmitted, 1)
    }

    func test_sendHeldProof_withNoProofHeld_sendsNothing_andStaysPending() async throws {
        let (c, api, account) = try await signedInPending()
        let outcome = await c.sendHeldProof(account)
        XCTAssertEqual(outcome, .needsUnlockOrPro(account))
        XCTAssertEqual(api.proofsSubmitted, 0, "this device holds nothing to send")
    }

    /// The proof is in flight when the listener walks away: the answer is about an account the connector let go of, so it
    /// is dropped and nothing is written back to `held`.
    func test_EDGE_sendHeldProof_whenTheAccountIsDiscardedMidSend_isDropped() async throws {
        let (c, api, account) = try await signedInPending(proof: .tier("sync"))
        appStore.state.withLock { $0.current = [.syncUnlock(environment: .sandbox)] }
        api.onSubmit { await c.discardHeldAccount() }
        let outcome = await c.sendHeldProof(account)
        XCTAssertEqual(outcome, .failed(SyncSetupConnector.signInAgain), "not .ready for an account that is gone")
        XCTAssertEqual(auth.calls.last, "signOut")
        do {
            try await c.connectAccount(account, target: .newProfile)
            XCTFail("the account was discarded")
        } catch {
            XCTAssertEqual(error as? SyncSetupConnectorError, .signInAgain)
        }
        XCTAssertTrue(saved().isEmpty)
    }

    // MARK: - Activation order (the Add Account bug)

    func test_connectAccount_activatesBeforeWiring_soAPreviouslyLockedAccountIsNotAskedAbout() async throws {
        let c = connector(FakeAccountAPI(session: try Self.session("new@example.com", tier: "sync")))
        guard case .ready(let account) = await c.signIn(.signIn, email: "new@example.com", password: "pw") else {
            return XCTFail("expected ready")
        }
        // The previously active account is locked. It is seeded after the sign-in, which now refuses a second YourPods
        // account (`test_signIn_asAnotherAccountThanTheSavedYourPodsProfile_isRefused`): the ordering is still what is
        // pinned here.
        let old = ServerProfile(id: "old", name: "old@example.com", baseUrl: SyncSetupConnector.yourPodsBaseURL,
                                username: "old@example.com", deviceId: "yourpodssync", profileType: .yourpodsPro)
        defaults.set(try JSONEncoder().encode([old]), forKey: "serverProfiles")
        settings.activeProfileId = old.id
        entitlements.recordAccountLocked(account: "old@example.com")
        try await c.connectAccount(account, target: .newProfile)

        let created = try XCTUnwrap(saved().first { $0.username == "new@example.com" })
        scopedProfileIDs.append(created.id)
        XCTAssertEqual(settings.activeProfileId, created.id)
        XCTAssertTrue(manager.currentSyncClient is YourPodsProClient)
        XCTAssertFalse(manager.isSyncPaused, "judged by the new account's verdict, not the old one's")
        XCTAssertEqual(created.deviceId, "yourpodssync")
        XCTAssertEqual(created.proProfileName, "yourpodssync")
        XCTAssertEqual(KeychainHelper.shared.password(forProfileId: created.id), "pw")
        XCTAssertEqual(firstSyncs, 1)
    }

    func test_connectAccount_promote_convertsTheVaultProfile_andSyncsOnce() async throws {
        let vault = ServerProfile(id: "connector-vault-\(UUID().uuidString)", name: "Vault Mode")
        defaults.set(try JSONEncoder().encode([vault]), forKey: "serverProfiles")
        settings.activeProfileId = vault.id
        // Scope the episode-action state to this fresh profile, so no history left on the simulator is uploaded.
        manager.switchActiveProfile(to: vault.id)
        scopedProfileIDs.append(vault.id)
        let c = connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
        guard case .ready(let account) = await c.signIn(.createForSync, email: "me@example.com", password: "pw") else {
            return XCTFail("expected ready")
        }
        try await c.connectAccount(account, target: .promote(vaultProfileID: vault.id))
        XCTAssertEqual(saved().count, 1, "converted, not added")
        XCTAssertEqual(saved().first?.profileType, .yourpodsPro)
        XCTAssertEqual(saved().first?.username, "me@example.com")
        XCTAssertTrue(manager.currentSyncClient is YourPodsProClient)
        XCTAssertEqual(firstSyncs, 1)
    }

    /// `promoteVaultToPro` uploads `allEpisodeActions()`, the ACTIVE scope's listening history. A caller that promotes a
    /// Vault profile that is not the active one must not upload another profile's history to the new account.
    func test_connectAccount_promote_switchesTheEpisodeActionScopeToTheVaultProfile_whenAnotherProfileIsActive() async throws {
        let vault = ServerProfile(id: "connector-vault-\(UUID().uuidString)", name: "Vault Mode")
        let other = ServerProfile(id: "connector-other-\(UUID().uuidString)", name: "Other Vault")
        defaults.set(try JSONEncoder().encode([other, vault]), forKey: "serverProfiles")
        settings.activeProfileId = other.id
        manager.switchActiveProfile(to: other.id)
        scopedProfileIDs += [vault.id, other.id]
        XCTAssertNotEqual(manager.episodeActionSync.effectiveProfileId, vault.id, "precondition: another profile's history is resident")

        let c = connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
        guard case .ready(let account) = await c.signIn(.createForSync, email: "me@example.com", password: "pw") else {
            return XCTFail("expected ready")
        }
        try await c.connectAccount(account, target: .promote(vaultProfileID: vault.id))

        XCTAssertEqual(settings.activeProfileId, vault.id, "active first, as everywhere a profile is created")
        XCTAssertEqual(manager.episodeActionSync.effectiveProfileId, vault.id,
                       "the promoted profile's own history is the one that goes up")
        XCTAssertEqual(saved().first { $0.id == vault.id }?.profileType, .yourpodsPro)
        XCTAssertEqual(saved().first { $0.id == other.id }?.isLocal, true, "the other profile is untouched")
    }

    func test_discardHeldAccount_signsOut_andTheAccountCannotBeConnectedAfter() async throws {
        let c = connector(FakeAccountAPI(session: try Self.session(tier: "pending")))
        guard case .needsUnlockOrPro(let account) = await c.signIn(.signIn, email: "me@example.com", password: "pw") else {
            return XCTFail("expected needsUnlockOrPro")
        }
        await c.discardHeldAccount()
        XCTAssertEqual(auth.calls.last, "signOut")
        do {
            try await c.connectAccount(account, target: .newProfile)
            XCTFail("a discarded account cannot be connected")
        } catch {
            XCTAssertEqual(error as? SyncSetupConnectorError, .signInAgain)
        }
    }

    /// A failed connect for an unlocked account leaves it held, so it is not only the pending accounts that are discarded.
    func test_discardHeldAccount_signsOutAnUnlockedAccountToo() async throws {
        let c = connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
        guard case .ready(let account) = await c.signIn(.signIn, email: "me@example.com", password: "pw") else {
            return XCTFail("expected ready")
        }
        XCTAssertTrue(account.isUnlocked, "precondition: unlocked")
        await c.discardHeldAccount()
        XCTAssertEqual(auth.calls, ["signIn(me@example.com)", "signOut"])
        do {
            try await c.connectAccount(account, target: .newProfile)
            XCTFail("a discarded account cannot be connected")
        } catch {
            XCTAssertEqual(error as? SyncSetupConnectorError, .signInAgain)
        }
        XCTAssertTrue(saved().isEmpty)
    }

    func test_EDGE_discardHeldAccount_withNothingHeld_signsNothingOut() async throws {
        await connector(FakeAccountAPI(session: try Self.session(tier: "sync"))).discardHeldAccount()
        XCTAssertTrue(auth.calls.isEmpty)
    }

    func test_EDGE_anAccountTheConnectorDoesNotHold_isAskedToSignInAgain_onEveryCall() async throws {
        let api = FakeAccountAPI(session: try Self.session(tier: "sync"))
        let c = connector(api)
        let stranger = AccountSession(id: UUID(), email: "me@example.com", tier: "sync", isPro: false)
        let proofOutcome = await c.sendHeldProof(stranger)
        XCTAssertEqual(proofOutcome, .failed(SyncSetupConnector.signInAgain))
        let purchaseOutcome = await c.buyPro(stranger)
        XCTAssertEqual(purchaseOutcome, .failed(SyncSetupConnector.signInAgain))
        let route = await c.ultraRoute(for: stranger)
        XCTAssertEqual(route, .unavailable(.notYet))
        XCTAssertEqual(api.ultraFetches, 0, "nothing is asked about an account not held")
        let ultraOutcome = await c.buyUltra(stranger)
        XCTAssertEqual(ultraOutcome, .failed(SyncSetupConnector.signInAgain))
        XCTAssertFalse(rc.callLog.contains { $0.hasPrefix("purchase(") }, "nothing is bought for an account not held")
        do {
            try await c.connectAccount(stranger, target: .newProfile)
            XCTFail("not held")
        } catch {
            XCTAssertEqual(error as? SyncSetupConnectorError, .signInAgain)
            XCTAssertEqual(error.localizedDescription, SyncSetupConnector.signInAgain)
        }
        XCTAssertTrue(saved().isEmpty)
        XCTAssertEqual(firstSyncs, 0)
    }

    // MARK: - A failed upload leaves a live profile

    /// `promoteVaultToPro` throws `uploadFailed` AFTER it converted the profile and wired its client. The account stays
    /// held so Start with Sync can retry, and leaving the card then discards it: that must NOT sign out the account the
    /// now-live profile syncs as.
    func test_discardHeldAccount_afterAFailedUpload_leavesTheConvertedProfileSignedIn() async throws {
        let vault = try activeVaultWithALibrary()
        ProStubProtocol.status = 500
        let c = connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
        guard case .ready(let account) = await c.signIn(.createForSync, email: "me@example.com", password: "pw") else {
            return XCTFail("expected ready")
        }
        await subscriptions.waitForPendingIdentityTransitionForTesting()
        do {
            try await c.connectAccount(account, target: .promote(vaultProfileID: vault.id))
            XCTFail("the upload failed")
        } catch let error as PodcastManager.PromotionError {
            guard case .uploadFailed = error else { return XCTFail("expected uploadFailed, got \(error)") }
        }
        XCTAssertEqual(saved().first?.profileType, .yourpodsPro, "precondition: converted")
        XCTAssertTrue(manager.currentSyncClient is YourPodsProClient, "precondition: wired")

        await c.discardHeldAccount()
        await subscriptions.waitForPendingIdentityTransitionForTesting()

        XCTAssertEqual(auth.calls, ["createUser(me@example.com)"], "Firebase stays signed in under the live profile")
        XCTAssertFalse(rc.callLog.contains("logOut"), "and so does RevenueCat")
        // The account is no longer held, either way.
        do {
            try await c.connectAccount(account, target: .promote(vaultProfileID: vault.id))
            XCTFail("a discarded account cannot be connected")
        } catch {
            XCTAssertEqual(error as? SyncSetupConnectorError, .signInAgain)
        }
    }

    /// Control for the test above: a held account whose profile was NOT converted is still signed out, from Firebase and
    /// from RevenueCat both.
    func test_discardHeldAccount_beforeAnyConversion_stillSignsOutFirebaseAndRevenueCat() async throws {
        let c = connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
        guard case .ready = await c.signIn(.signIn, email: "me@example.com", password: "pw") else {
            return XCTFail("expected ready")
        }
        await subscriptions.waitForPendingIdentityTransitionForTesting()
        await c.discardHeldAccount()
        await subscriptions.waitForPendingIdentityTransitionForTesting()
        XCTAssertEqual(auth.calls.last, "signOut")
        XCTAssertTrue(rc.callLog.contains("logOut"))
    }

    /// The discard signs out only the held account's own session. With another account signed in to Firebase
    /// by then, neither Firebase nor RevenueCat is signed out; with the held account's own session (no saved profile using it), both
    /// are, as before. The non-signing row runs first: RevenueCat's log is shared by the rows.
    func test_discardHeldAccount_signsOutOnlyTheHeldAccountsOwnSession() async throws {
        let rows: [(current: String, signsOut: Bool, why: String)] = [
            ("other@example.com", false, "another account's session is current"),
            ("ME@Example.com", true, "the held account's own session, spelled differently"),
        ]
        for row in rows {
            auth = FakeAuth()
            let c = connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
            guard case .ready = await c.signIn(.signIn, email: "me@example.com", password: "pw") else {
                return XCTFail("expected ready: \(row.why)")
            }
            await subscriptions.waitForPendingIdentityTransitionForTesting()
            auth.becomeSignedIn(as: row.current)
            await c.discardHeldAccount()
            await subscriptions.waitForPendingIdentityTransitionForTesting()
            XCTAssertEqual(auth.calls.contains("signOut"), row.signsOut, row.why)
            XCTAssertEqual(rc.callLog.contains("logOut"), row.signsOut, row.why)
        }
    }

    /// The saved profile, not a flag on one held account, says whether an account is live: after a failed upload the
    /// listener can sign in again with the same email (a NEW held account) and still leave through Back.
    func test_discardHeldAccount_afterAFailedUploadAndASecondSignIn_stillLeavesTheLiveProfileSignedIn() async throws {
        let vault = try activeVaultWithALibrary()
        ProStubProtocol.status = 500
        let c = connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
        guard case .ready(let first) = await c.signIn(.createForSync, email: "me@example.com", password: "pw") else {
            return XCTFail("expected ready")
        }
        await subscriptions.waitForPendingIdentityTransitionForTesting()
        do {
            try await c.connectAccount(first, target: .promote(vaultProfileID: vault.id))
            XCTFail("the upload failed")
        } catch {}
        XCTAssertEqual(saved().first?.profileType, .yourpodsPro, "precondition: converted")

        guard case .ready = await c.signIn(.signIn, email: "me@example.com", password: "pw") else {
            return XCTFail("expected the second sign-in ready")
        }
        await c.discardHeldAccount()
        await subscriptions.waitForPendingIdentityTransitionForTesting()

        XCTAssertEqual(auth.calls, ["createUser(me@example.com)", "signIn(me@example.com)"],
                       "neither the second sign-in nor the discard signs the live profile's account out")
        XCTAssertFalse(rc.callLog.contains("logOut"))
    }

    /// A held account only loses its sign-out when a saved YourPods profile uses that very account.
    func test_discardHeldAccount_signsOut_unlessASavedYourPodsProfileUsesThatAccount() async throws {
        let live = ServerProfile(name: "Me@Example.com", baseUrl: SyncSetupConnector.yourPodsBaseURL,
                                 username: "Me@Example.com", deviceId: "yourpodssync", profileType: .yourpodsPro)
        let rows: [(saved: [ServerProfile], signsOut: Bool, why: String)] = [
            ([], true, "no saved profile"),
            ([live], false, "a saved YourPods profile for the same account, spelled differently"),
            ([ServerProfile(name: "other", baseUrl: SyncSetupConnector.yourPodsBaseURL, username: "other@example.com",
                            deviceId: "yourpodssync", profileType: .yourpodsPro)], true, "a YourPods profile for another account"),
            ([ServerProfile(name: "me", baseUrl: "https://gpodder.example.com", username: "me@example.com",
                            deviceId: "phone", profileType: .gpodderNet)], true, "a gPodder profile with the same username"),
            ([ServerProfile(id: "connector-local-\(UUID().uuidString)", name: "Vault Mode")], true, "a Vault profile"),
        ]
        for row in rows {
            auth = FakeAuth()
            defaults.removeObject(forKey: "serverProfiles")
            let c = connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
            guard case .ready = await c.signIn(.signIn, email: "me@example.com", password: "pw") else {
                return XCTFail("expected ready: \(row.why)")
            }
            // Seeded after the sign-in, which refuses a second YourPods account: what is pinned is how the discard reads
            // the saved profiles.
            defaults.set(try JSONEncoder().encode(row.saved), forKey: "serverProfiles")
            await c.discardHeldAccount()
            XCTAssertEqual(auth.calls.contains("signOut"), row.signsOut, row.why)
        }
    }

    func test_connectAccount_promote_aRetryAfterAFailedUpload_connects() async throws {
        let vault = try activeVaultWithALibrary()
        ProStubProtocol.status = 500
        let c = connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
        guard case .ready(let account) = await c.signIn(.createForSync, email: "me@example.com", password: "pw") else {
            return XCTFail("expected ready")
        }
        do {
            try await c.connectAccount(account, target: .promote(vaultProfileID: vault.id))
            XCTFail("the upload failed")
        } catch {}
        XCTAssertEqual(firstSyncs, 0, "no first sync after a failed upload")

        ProStubProtocol.status = 200
        try await c.connectAccount(account, target: .promote(vaultProfileID: vault.id))

        XCTAssertEqual(saved().count, 1, "found by id and converted once")
        XCTAssertEqual(saved().first?.profileType, .yourpodsPro)
        XCTAssertEqual(ProStubProtocol.paths.filter { $0.hasSuffix("/migrate") }.count, 2, "one failed upload, one retry")
        XCTAssertEqual(firstSyncs, 1)
        XCTAssertEqual(auth.calls, ["createUser(me@example.com)"], "no sign-out along the way")
    }

    // MARK: - Pro

    func test_buyPro_waitsForRevenueCat_thenRaisesTheVerdict() async throws {
        let offerings = RevenueCatCallGate()
        rc.holdOfferings(offerings)
        let info = RevenueCatCallGate()
        await info.release()
        rc.holdInfo(info, fails: true)       // the launch-style refresh learns nothing; only the purchase makes Pro
        rc.setSnapshot(RevenueCatSessionFake.info(isPro: true, originalID: "uid-1"))
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))
        allowSandboxPro(api)
        let c = connector(api)
        guard case .needsUnlockOrPro(let account) = await c.signIn(.createForPro, email: "me@example.com", password: "pw") else {
            return XCTFail("expected needsUnlockOrPro")
        }
        XCTAssertTrue(entitlements.isAccountLocked("me@example.com"), "precondition: the session said pending")

        let purchase = Task { await c.buyPro(account) }
        await offerings.waitUntilEntered()
        // The gate was reached (RevenueCat's offerings are being fetched) and the purchase has not been made: the tap is
        // waiting on the gate, not unstarted and not already through it.
        XCTAssertTrue(rc.callLog.contains("offerings"), "the identity transition is inside the held offerings call")
        XCTAssertFalse(rc.callLog.contains { $0.hasPrefix("purchase(") }, "the first tap waits for RevenueCat's offerings")
        XCTAssertTrue(entitlements.isAccountLocked("me@example.com"), "nothing is raised before the purchase completes")
        await offerings.release()
        let outcome = await purchase.value

        guard case .purchased(let upgraded) = outcome else { return XCTFail("expected purchased, got \(outcome)") }
        XCTAssertTrue(upgraded.isPro)
        XCTAssertTrue(rc.callLog.contains("purchase(pro_yearly)"))
        XCTAssertFalse(entitlements.isAccountLocked("me@example.com"), "RevenueCat raised the verdict, so the client is admitted")
    }

    func test_buyPro_cancelled_leavesTheAccountLocked() async throws {
        let info = RevenueCatCallGate()
        await info.release()
        rc.holdInfo(info, fails: true)
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))
        allowSandboxPro(api)
        let c = connector(api)
        guard case .needsUnlockOrPro(let account) = await c.signIn(.createForPro, email: "me@example.com", password: "pw") else {
            return XCTFail("expected needsUnlockOrPro")
        }
        let outcome = await c.buyPro(account)
        XCTAssertEqual(outcome, .cancelled, "the store's snapshot is not Pro")
        XCTAssertTrue(entitlements.isAccountLocked("me@example.com"))
    }

    /// A TestFlight build (`appStoreSandboxProOk`) sells Pro only to an account the server allows. It asks `GET /account/ultra` for the held account before
    /// anything is bought; not allowed, an older server without the field, or a failed fetch sells nothing.
    func test_buyPro_inATestFlightBuild_buysOnlyForAnAccountTheServerAllows() async throws {
        var allowed = Self.ultraOffer(salesOpen: false, sandboxOk: true)
        allowed.appStoreSandboxProOk = true
        var refused = allowed
        refused.appStoreSandboxProOk = false
        let rows: [(name: String, offer: AccountUltraOffer?, buys: Bool)] = [
            ("the fetch fails", nil, false),
            ("an older server, Ultra allowed but no Pro field", Self.ultraOffer(salesOpen: false, sandboxOk: true), false),
            ("not allowed", refused, false),
            ("allowed", allowed, true),
        ]
        let info = RevenueCatCallGate()
        await info.release()
        rc.holdInfo(info, fails: true)
        rc.setSnapshot(RevenueCatSessionFake.info(isPro: true, originalID: "uid-1"))
        for row in rows {
            wireEntitlements(channel: .testFlight)
            let api = FakeAccountAPI(session: try Self.session(tier: "pending"))
            if let offer = row.offer { api.answerUltra(offer) }
            let c = connector(api)
            guard case .needsUnlockOrPro(let account) = await c.signIn(.createForPro, email: "me@example.com", password: "pw") else {
                return XCTFail("\(row.name): expected needsUnlockOrPro")
            }

            let outcome = await c.buyPro(account)

            XCTAssertEqual(api.ultraFetches, 1, "\(row.name): the server is asked once")
            if row.buys {
                guard case .purchased = outcome else { return XCTFail("\(row.name): expected purchased, got \(outcome)") }
                XCTAssertTrue(rc.callLog.contains("purchase(pro_yearly)"), row.name)
            } else {
                XCTAssertEqual(outcome, .notSold, row.name)
                XCTAssertFalse(rc.callLog.contains { $0.hasPrefix("purchase(") }, "\(row.name): nothing bought")
                XCTAssertTrue(entitlements.isAccountLocked("me@example.com"), "\(row.name): no verdict raised")
            }
        }
    }

    /// An App Store build sells Pro as before, without asking the server first.
    func test_buyPro_inAnAppStoreBuild_asksTheServerNothingFirst() async throws {
        wireEntitlements(channel: .appStore)
        let info = RevenueCatCallGate()
        await info.release()
        rc.holdInfo(info, fails: true)
        rc.setSnapshot(RevenueCatSessionFake.info(isPro: true, originalID: "uid-1"))
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))
        let c = connector(api)
        guard case .needsUnlockOrPro(let account) = await c.signIn(.createForPro, email: "me@example.com", password: "pw") else {
            return XCTFail("expected needsUnlockOrPro")
        }
        guard case .purchased = await c.buyPro(account) else { return XCTFail("expected purchased") }
        XCTAssertEqual(api.ultraFetches, 0)
    }

    /// The server learns of the purchase only from RevenueCat's webhook. The first sync waits
    /// until /auth/session says pro, and a pending answer meanwhile changes nothing.
    func test_afterAProPurchase_theFirstSyncWaitsForTheServerToSayPro() async throws {
        let info = RevenueCatCallGate()
        await info.release()
        rc.holdInfo(info, fails: true)
        rc.setSnapshot(RevenueCatSessionFake.info(isPro: true, originalID: "uid-1"))
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"),
                                 then: [try Self.session(tier: "pending"), try Self.session(tier: "pro", isPro: true)])
        allowSandboxPro(api)
        let c = connector(api)
        guard case .needsUnlockOrPro(let account) = await c.signIn(.createForPro, email: "me@example.com", password: "pw") else {
            return XCTFail("expected needsUnlockOrPro")
        }
        guard case .purchased(let upgraded) = await c.buyPro(account) else { return XCTFail("expected purchased") }
        firstSyncDone = expectation(description: "the first sync, once the server says pro")
        try await c.connectAccount(upgraded, target: .newProfile)
        scopedProfileIDs += saved().map(\.id)
        XCTAssertEqual(firstSyncs, 0, "held until the server confirms")
        XCTAssertTrue(manager.currentSyncClient is YourPodsProClient, "wired at once")
        await fulfillment(of: [firstSyncDone!], timeout: 5)
        XCTAssertEqual(sleeps.values, [.seconds(2), .seconds(5)], "asked at 2 s (pending) and 7 s (pro)")
        XCTAssertEqual(api.sessionChecks, 3, "the sign-in, then two confirmation checks")
        // The second wait began right after the first, PENDING answer was applied. Without the purchase window that
        // answer locks the account for that moment, and only the later pro answer unlocks it again.
        XCTAssertEqual(sleeps.lockedAtEachWait, [false, false], "the pending answer in between paused nothing")
        XCTAssertFalse(entitlements.isAccountLocked("me@example.com"))
        XCTAssertFalse(manager.isSyncPaused)
    }

    /// EDGE: the server never says pro. After the last delay the first sync runs anyway, and the server's word decides.
    func test_EDGE_theFirstSync_runsAnyway_whenTheServerNeverConfirmsPro() async throws {
        let info = RevenueCatCallGate()
        await info.release()
        rc.holdInfo(info, fails: true)
        rc.setSnapshot(RevenueCatSessionFake.info(isPro: true, originalID: "uid-1"))
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))   // pending forever
        allowSandboxPro(api)
        let c = connector(api)
        guard case .needsUnlockOrPro(let account) = await c.signIn(.createForPro, email: "me@example.com", password: "pw") else {
            return XCTFail("expected needsUnlockOrPro")
        }
        guard case .purchased(let upgraded) = await c.buyPro(account) else { return XCTFail("expected purchased") }
        firstSyncDone = expectation(description: "the first sync, after the last delay")
        try await c.connectAccount(upgraded, target: .newProfile)
        scopedProfileIDs += saved().map(\.id)
        await fulfillment(of: [firstSyncDone!], timeout: 5)
        XCTAssertEqual(sleeps.values, SyncSetupConnector.proConfirmationDelays)
        XCTAssertEqual(firstSyncs, 1)
        XCTAssertEqual(api.sessionChecks, 1 + SyncSetupConnector.proConfirmationDelays.count)
        let total = SyncSetupConnector.proConfirmationDelays.reduce(Duration.zero, +)
        XCTAssertLessThan(total, .seconds(EntitlementStore.proPurchaseWindow),
                          "the held sync ends inside the purchase window, so pending is never read as a pause before it runs")
    }

    /// The hold outlives the flow, so by the time it fires the listener may be on another profile. The first sync is for
    /// the account that bought Pro, and nothing about it is applied or run once that account is not the active one.
    private func holdTheFirstSync_andSwitchProfileAtWait(_ switchIndex: Int) async throws -> (api: FakeAccountAPI, other: ServerProfile) {
        let info = RevenueCatCallGate()
        await info.release()
        rc.holdInfo(info, fails: true)
        rc.setSnapshot(RevenueCatSessionFake.info(isPro: true, originalID: "uid-1"))
        let other = ServerProfile(id: "connector-other-\(UUID().uuidString)", name: "Other Vault")
        defaults.set(try JSONEncoder().encode([other]), forKey: "serverProfiles")
        let settings = self.settings!
        sleeps.hook = { index in if index == switchIndex { settings.activeProfileId = other.id } }
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))   // pending forever
        allowSandboxPro(api)
        let c = connector(api)
        guard case .needsUnlockOrPro(let account) = await c.signIn(.createForPro, email: "me@example.com", password: "pw") else {
            XCTFail("expected needsUnlockOrPro")
            throw UnexpectedOutcome()
        }
        guard case .purchased(let upgraded) = await c.buyPro(account) else {
            XCTFail("expected purchased")
            throw UnexpectedOutcome()
        }
        try await c.connectAccount(upgraded, target: .newProfile)
        scopedProfileIDs += saved().map(\.id)
        XCTAssertEqual(settings.activeProfile?.username, "me@example.com", "precondition: the new account is active")
        await c.waitForHeldFirstSyncForTesting()
        return (api, other)
    }

    func test_theHeldFirstSync_isDropped_whenTheActiveProfileChangesBeforeTheFirstCheck() async throws {
        let (api, _) = try await holdTheFirstSync_andSwitchProfileAtWait(0)
        XCTAssertEqual(firstSyncs, 0, "not run for a profile that is no longer the one that bought")
        XCTAssertEqual(sleeps.values, [.seconds(2)], "it stopped at the first check")
        XCTAssertEqual(api.sessionChecks, 1, "only the sign-in: no session was fetched or applied after the switch")
    }

    func test_theHeldFirstSync_isDropped_whenTheActiveProfileChangesBetweenChecks() async throws {
        let (api, _) = try await holdTheFirstSync_andSwitchProfileAtWait(1)
        XCTAssertEqual(firstSyncs, 0)
        XCTAssertEqual(sleeps.values, [.seconds(2), .seconds(5)])
        XCTAssertEqual(api.sessionChecks, 2, "the sign-in and the first confirmation, none after the switch")
    }

    // MARK: - Merging a Vault library after a Pro purchase

    /// The server's answer to a sync route for an account RevenueCat's webhook has not reached yet.
    private static let accountPendingBody = Data(#"{"error":"account pending"}"#.utf8)

    /// A connector holding an account that just bought Pro in the flow, with an active Vault profile that holds a library:
    /// ready to merge it.
    private func boughtProWithAVault(_ api: FakeAccountAPI) async throws
        -> (connector: SyncSetupConnector, account: AccountSession, vault: ServerProfile) {
        let vault = try activeVaultWithALibrary()
        let info = RevenueCatCallGate()
        await info.release()
        rc.holdInfo(info, fails: true)
        rc.setSnapshot(RevenueCatSessionFake.info(isPro: true, originalID: "uid-1"))
        allowSandboxPro(api)
        let c = connector(api)
        guard case .needsUnlockOrPro(let account) = await c.signIn(.createForPro, email: "me@example.com", password: "pw") else {
            XCTFail("expected needsUnlockOrPro")
            throw UnexpectedOutcome()
        }
        guard case .purchased(let upgraded) = await c.buyPro(account) else {
            XCTFail("expected purchased")
            throw UnexpectedOutcome()
        }
        return (c, upgraded, vault)
    }

    /// `/migrate` sits behind the server's sync gate, which answers `403 account pending` until RevenueCat's webhook lands.
    /// The Vault profile is not converted, and the library does not go up, until the session says the account is off
    /// pending.
    func test_promote_afterAProPurchase_waitsForTheServerToTakeTheAccountOffPending_beforeUploading() async throws {
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"),
                                 then: [try Self.session(tier: "pending"), try Self.session(tier: "pending"),
                                        try Self.session(tier: "pro", isPro: true)])
        let (c, upgraded, vault) = try await boughtProWithAVault(api)
        sleeps.hook = { index in
            let uploads = ProStubProtocol.paths.filter { $0.hasSuffix("/migrate") }.count
            if index < 2 {
                XCTAssertEqual(uploads, 0, "wait \(index): the library must not go up while the session says pending")
                XCTAssertEqual(ServerProfile.loadSaved(from: self.defaults).first?.isLocal, true,
                               "wait \(index): the Vault profile is not converted before the server will take the upload")
            } else {
                XCTAssertEqual(uploads, 1, "wait \(index): by the held first sync the library went up, once")
            }
        }
        firstSyncDone = expectation(description: "the first sync, once the server says pro")
        try await c.connectAccount(upgraded, target: .promote(vaultProfileID: vault.id))
        await fulfillment(of: [firstSyncDone!], timeout: 5)

        XCTAssertEqual(sleeps.values, [.seconds(2), .seconds(5), .seconds(2)],
                       "asked at once (pending), at 2 s (pending), at 7 s (pro); then the held first sync's own first check")
        XCTAssertEqual(api.sessionChecks, 5, "the sign-in, three checks before the upload, one before the first sync")
        XCTAssertEqual(ProStubProtocol.paths.filter { $0.hasSuffix("/migrate") }.count, 1, "uploaded exactly once")
        XCTAssertEqual(saved().count, 1, "converted, not added")
        XCTAssertEqual(saved().first?.id, vault.id)
        XCTAssertEqual(saved().first?.profileType, .yourpodsPro)
        XCTAssertEqual(firstSyncs, 1)
        XCTAssertFalse(entitlements.isAccountLocked("me@example.com"))
        XCTAssertFalse(manager.isSyncPaused)
    }

    /// EDGE: the server still says pending after the last check, so the upload is tried anyway. When the server then
    /// answers pending, the listener is told the purchase is still being confirmed, the account stays held, and nothing
    /// signs out; Start with Sync tries again.
    func test_EDGE_promote_afterAProPurchase_whenTheServerNeverLeavesPending_explainsAndKeepsTheAccountHeld() async throws {
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))   // pending forever
        let (c, upgraded, vault) = try await boughtProWithAVault(api)
        ProStubProtocol.status = 403
        ProStubProtocol.body = Self.accountPendingBody

        do {
            try await c.connectAccount(upgraded, target: .promote(vaultProfileID: vault.id))
            XCTFail("the server answered account pending")
        } catch {
            XCTAssertEqual(error as? PodcastManager.PromotionError, .uploadPending,
                           "not the generic 'Migration failed: Sync is paused…'")
            XCTAssertEqual(error.localizedDescription, AccountErrorCopy.purchaseStillConfirming)
        }
        XCTAssertEqual(sleeps.values, Array(SyncSetupConnector.proConfirmationDelays.prefix(4)), "2, 5, 10 and 30 s")
        XCTAssertEqual(api.sessionChecks, 1 + 1 + 4, "the sign-in, the check at once, one after each of the four delays")
        XCTAssertEqual(ProStubProtocol.paths.filter { $0.hasSuffix("/migrate") }.count, 1, "tried once, anyway")
        XCTAssertEqual(firstSyncs, 0)
        XCTAssertEqual(auth.calls, ["createUser(me@example.com)"], "nothing signed out")
        XCTAssertFalse(rc.callLog.contains("logOut"))
        XCTAssertFalse(entitlements.isAccountLocked("me@example.com"), "the purchase window swallows the pending 403")
        XCTAssertFalse(manager.isSyncPaused)

        // The account is still held: Start with Sync connects it once the server takes the upload.
        ProStubProtocol.status = 200
        ProStubProtocol.body = nil
        try await c.connectAccount(upgraded, target: .promote(vaultProfileID: vault.id))
        await c.waitForHeldFirstSyncForTesting()
        XCTAssertEqual(ProStubProtocol.paths.filter { $0.hasSuffix("/migrate") }.count, 2, "one refused upload, one retry")
        XCTAssertEqual(saved().count, 1)
        XCTAssertEqual(firstSyncs, 1)
    }

    /// A 403 that is not "account pending", and any other failure, keep today's message.
    func test_promote_afterAProPurchase_aServerError_staysTheGenericMigrationFailure() async throws {
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"),
                                 then: [try Self.session(tier: "pro", isPro: true)])
        let (c, upgraded, vault) = try await boughtProWithAVault(api)
        ProStubProtocol.status = 500
        do {
            try await c.connectAccount(upgraded, target: .promote(vaultProfileID: vault.id))
            XCTFail("the upload failed")
        } catch let error as PodcastManager.PromotionError {
            guard case .uploadFailed = error else { return XCTFail("expected uploadFailed, got \(error)") }
        }
    }

    /// An account that did not buy Pro in this flow (already on the Sync tier) merges at once: no session wait.
    func test_promote_withoutAProPurchase_doesNotWait() async throws {
        let vault = try activeVaultWithALibrary()
        let api = FakeAccountAPI(session: try Self.session(tier: "sync"))
        let c = connector(api)
        guard case .ready(let account) = await c.signIn(.createForSync, email: "me@example.com", password: "pw") else {
            return XCTFail("expected ready")
        }
        try await c.connectAccount(account, target: .promote(vaultProfileID: vault.id))
        XCTAssertTrue(sleeps.values.isEmpty, "no wait")
        XCTAssertEqual(api.sessionChecks, 1, "the sign-in only")
        XCTAssertEqual(ProStubProtocol.paths.filter { $0.hasSuffix("/migrate") }.count, 1)
        XCTAssertEqual(firstSyncs, 1)
    }

    /// The listener leaves while the wait runs (a swipe-down discards the held account): the Vault profile is untouched,
    /// nothing uploads, and the flow reports that the account is gone.
    func test_EDGE_promote_afterAProPurchase_whenTheAccountIsDiscardedDuringTheWait_convertsAndUploadsNothing() async throws {
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))   // pending forever
        let (c, upgraded, vault) = try await boughtProWithAVault(api)
        // The sign-in was check 1 and the check at once was 2: the listener leaves during check 3, after the first delay.
        api.onValidate { count in if count == 3 { await c.discardHeldAccount() } }
        do {
            try await c.connectAccount(upgraded, target: .promote(vaultProfileID: vault.id))
            XCTFail("the account was discarded")
        } catch {
            XCTAssertEqual(error as? SyncSetupConnectorError, .signInAgain)
        }
        XCTAssertEqual(sleeps.values, [.seconds(2)], "the wait stopped at once")
        XCTAssertEqual(api.sessionChecks, 3)
        XCTAssertTrue(ProStubProtocol.paths.filter { $0.hasSuffix("/migrate") }.isEmpty, "nothing uploaded")
        XCTAssertEqual(saved().first?.isLocal, true, "the Vault profile is untouched")
        XCTAssertEqual(firstSyncs, 0)
    }

    // MARK: - Ultra

    private static func ultraOffer(salesOpen: Bool, sandboxOk: Bool, proVia: String? = nil) -> AccountUltraOffer {
        AccountUltraOffer(appStoreSalesOpen: salesOpen, appStoreSandboxOk: sandboxOk, proVia: proVia, subscription: nil)
    }

    /// The server allows this account's sandbox Pro purchase (`appStoreSandboxProOk`): setUp's TestFlight build may sell it Pro.
    private func allowSandboxPro(_ api: FakeAccountAPI) {
        var offer = Self.ultraOffer(salesOpen: false, sandboxOk: false)
        offer.appStoreSandboxProOk = true
        api.answerUltra(offer)
    }

    /// A pending account signed in through Ultra's account step.
    private func signedInForUltra(_ c: SyncSetupConnector) async throws -> AccountSession {
        guard case .needsUnlockOrPro(let account) = await c.signIn(.createForUltra, email: "me@example.com", password: "pw") else {
            XCTFail("expected needsUnlockOrPro")
            throw UnexpectedOutcome()
        }
        return account
    }

    /// An App Store build, sales open, the Ultra price loaded, no Ultra on the account: the held account may buy. The price is
    /// RevenueCat's, which loads in the sign-in's identity transition, so the route waits for that first.
    func test_ultraRoute_buysWhenTheHeldAccountMayBuy() async throws {
        wireEntitlements(channel: .appStore)
        rc.setOfferings(RevenueCatSessionFake.offeringsWithUltra())
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))
        api.answerUltra(Self.ultraOffer(salesOpen: true, sandboxOk: false))
        let c = connector(api)
        let account = try await signedInForUltra(c)
        let route = await c.ultraRoute(for: account)
        XCTAssertEqual(route, .buy)
        XCTAssertEqual(api.ultraFetches, 1, "the held account's own answer")
        XCTAssertFalse(entitlements.isFinishingProPurchase(account: "me@example.com"), "choosing a route buys and records nothing")
        XCTAssertFalse(rc.callLog.contains { $0.hasPrefix("purchase(") })
    }

    /// The yearly plan: Buy becomes "choose your plan", with RevenueCat's two prices, only when the server's flag is on
    /// and the `ultra` offering has the yearly product; otherwise Buy is Buy, as before. Choosing a route buys nothing.
    func test_ultraRoute_offersThePlanChoice_onlyForBuyWithTheFlagAndTheYearlyPrice() async throws {
        let choice = SetupUltraRoute.choosePlan(UltraPlanChoice(monthlyPrice: "$1.00",
                                                                yearly: UltraYearlyPrice(display: "$8.50", savingPercent: 29)))
        let rows: [(name: String, yearlyOpen: Bool?, withYearly: Bool, route: SetupUltraRoute)] = [
            ("the flag on, the yearly product loaded", true, true, choice),
            ("the flag off", false, true, .buy),
            ("no flag (an older server)", nil, true, .buy),
            ("the flag on, no yearly product", true, false, .buy),
        ]
        for row in rows {
            wireEntitlements(channel: .appStore)
            rc.setOfferings(RevenueCatSessionFake.offeringsWithUltra(withYearly: row.withYearly))
            let api = FakeAccountAPI(session: try Self.session(tier: "pending"))
            api.answerUltra(AccountUltraOffer(appStoreSalesOpen: true, appStoreSandboxOk: false, proVia: nil, subscription: nil,
                                              appStoreYearlyOpen: row.yearlyOpen))
            let c = connector(api)
            let account = try await signedInForUltra(c)
            let route = await c.ultraRoute(for: account)
            XCTAssertEqual(route, row.route, row.name)
            XCTAssertFalse(entitlements.isFinishingProPurchase(account: "me@example.com"), "\(row.name): nothing recorded")
            XCTAssertFalse(rc.callLog.contains { $0.hasPrefix("purchase(") }, "\(row.name): choosing a route buys nothing")
        }
    }

    /// RevenueCat already showing Ultra turns Buy into Connect before the yearly plan is considered: a listener who has paid is never
    /// asked to choose a plan.
    func test_ultraRoute_whenRevenueCatAlreadyShowsUltra_connects_evenWithTheYearlyPlanOffered() async throws {
        wireEntitlements(channel: .appStore)
        rc.setOfferings(RevenueCatSessionFake.offeringsWithUltra(withYearly: true))
        rc.setSnapshot(RevenueCatSessionFake.info(isPro: true, ultra: true, originalID: "uid-1"))
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))
        api.answerUltra(AccountUltraOffer(appStoreSalesOpen: true, appStoreSandboxOk: true, proVia: nil, subscription: nil,
                                          appStoreYearlyOpen: true))
        let c = connector(api)
        let account = try await signedInForUltra(c)
        let route = await c.ultraRoute(for: account)
        XCTAssertTrue(subscriptions.rcHasUltraEntitlement, "precondition: RevenueCat shows Ultra")
        XCTAssertEqual(route, .connect)
        XCTAssertFalse(rc.callLog.contains { $0.hasPrefix("purchase(") }, "never bought twice")
    }

    /// The plan the listener picks reaches the purchase: called as the flow calls it, through `SyncSetupServices`, the yearly pick buys
    /// the yearly product by its exact id and is recorded as a purchase, as monthly is.
    func test_buyUltra_buysThePlanItIsGiven_throughTheServicesProtocol() async throws {
        rc.setOfferings(RevenueCatSessionFake.offeringsWithUltra(withYearly: true))
        let info = RevenueCatCallGate()
        await info.release()
        rc.holdInfo(info, fails: true)       // the sign-in's refresh learns nothing; only the purchase shows Ultra
        rc.setSnapshot(RevenueCatSessionFake.info(isPro: true, ultra: true, originalID: "uid-1"))
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))
        let c = connector(api)
        let account = try await signedInForUltra(c)

        let services: any SyncSetupServices = c
        let outcome = await services.buyUltra(account, plan: .yearly)

        guard case .purchased(let upgraded) = outcome else { return XCTFail("expected purchased, got \(outcome)") }
        XCTAssertTrue(upgraded.isPro)
        XCTAssertEqual(rc.callLog.filter { $0.hasPrefix("purchase(") }, ["purchase(\(UltraPurchasePolicy.yearlyProductID))"])
        XCTAssertTrue(entitlements.isFinishingProPurchase(account: "me@example.com"), "recorded under the email")
    }

    /// The server's answer could not be fetched: no Buy without it, and nothing connects.
    func test_ultraRoute_isUnavailable_whenTheFetchFails() async throws {
        wireEntitlements(channel: .appStore)
        rc.setOfferings(RevenueCatSessionFake.offeringsWithUltra())
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))   // no answer scripted: the fetch fails
        let c = connector(api)
        let account = try await signedInForUltra(c)
        let route = await c.ultraRoute(for: account)
        XCTAssertEqual(route, .unavailable(.notYet))
        XCTAssertEqual(api.ultraFetches, 1, "it asked, and the fetch failed")
    }

    /// A failed fetch is not the last word: choosing Ultra again asks the server again (the card keeps Get Ultra under the "not yet"
    /// lines), and an answer that allows Buy is a Buy. On the App Store, and on TestFlight for an allowlisted account, whose failed
    /// fetch reads "not sold in this build".
    func test_ultraRoute_afterAFailedFetch_asksAgain_andCanBuy() async throws {
        let rows: [(name: String, channel: BuildChannel, failed: SetupUltraRoute, offer: AccountUltraOffer)] = [
            ("App Store", .appStore, .unavailable(.notYet), Self.ultraOffer(salesOpen: true, sandboxOk: false)),
            ("TestFlight, the account allowed", .testFlight, .unavailable(.notSoldInThisBuild),
             Self.ultraOffer(salesOpen: false, sandboxOk: true)),
        ]
        rc.setOfferings(RevenueCatSessionFake.offeringsWithUltra())
        for row in rows {
            wireEntitlements(channel: row.channel)
            let api = FakeAccountAPI(session: try Self.session(tier: "pending"))   // no answer yet: the first fetch fails
            let c = connector(api)
            let account = try await signedInForUltra(c)
            let first = await c.ultraRoute(for: account)
            XCTAssertEqual(first, row.failed, "\(row.name): the failed fetch")

            api.answerUltra(row.offer)
            let second = await c.ultraRoute(for: account)

            XCTAssertEqual(second, .buy, "\(row.name): asked again, and may buy")
            XCTAssertEqual(api.ultraFetches, 2, "\(row.name): one fetch per choice, nothing kept from the failed one")
            XCTAssertFalse(rc.callLog.contains { $0.hasPrefix("purchase(") }, "\(row.name): choosing a route buys nothing")
        }
    }

    /// The session already says Ultra: connect, never buy, though everything else would let this account buy, and whether or not
    /// RevenueCat shows Ultra too. Nothing is recorded or marked bought, so the first sync runs at once.
    func test_ultraRoute_connects_whenTheSessionSaysUltra() async throws {
        rc.setOfferings(RevenueCatSessionFake.offeringsWithUltra())
        for revenueCatShowsUltra in [false, true] {
            let name = revenueCatShowsUltra ? "RevenueCat shows Ultra too" : "RevenueCat shows no Ultra"
            wireEntitlements(channel: .testFlight)
            rc.setSnapshot(RevenueCatSessionFake.info(isPro: revenueCatShowsUltra, ultra: revenueCatShowsUltra, originalID: "uid-1"))
            let api = FakeAccountAPI(session: try Self.session(tier: "pro", isPro: true, ultra: true))
            api.answerUltra(Self.ultraOffer(salesOpen: true, sandboxOk: true, proVia: "app_store"))
            let c = connector(api)
            guard case .ready(let account) = await c.signIn(.signIn, email: "me@example.com", password: "pw") else {
                XCTFail("\(name): expected ready")
                continue
            }
            let route = await c.ultraRoute(for: account)
            XCTAssertEqual(subscriptions.rcHasUltraEntitlement, revenueCatShowsUltra, "\(name): precondition")
            XCTAssertEqual(route, .connect, name)
            XCTAssertFalse(entitlements.isFinishingProPurchase(account: "me@example.com"), "\(name): nothing was bought here")
            let syncs = firstSyncs
            try await c.connectAccount(account, target: .newProfile)
            scopedProfileIDs += saved().map(\.id)
            XCTAssertEqual(firstSyncs, syncs + 1, "\(name): the first sync runs at once, not marked bought")
            XCTAssertEqual(api.sessionChecks, 1, "\(name): the sign-in only")
        }
        XCTAssertTrue(sleeps.values.isEmpty, "no wait for the server")
    }

    /// RevenueCat already showing Ultra only turns a Buy into Connect, so the listener never buys twice. It never connects an account
    /// the card keeps: with no usable answer, or the Buy rule false, the route is the line in place of the button, and
    /// nothing is recorded or marked bought.
    func test_ultraRoute_revenueCatShowingUltra_neverConnectsWhereNothingConnects_table() async throws {
        let rows: [(name: String, channel: BuildChannel, offer: AccountUltraOffer?, route: SetupUltraRoute)] = [
            ("the fetch failed", .appStore, nil, .unavailable(.notYet)),
            ("a sandbox build, the account not allowed", .testFlight, Self.ultraOffer(salesOpen: true, sandboxOk: false),
             .unavailable(.notSoldInThisBuild)),
            ("sales closed", .appStore, Self.ultraOffer(salesOpen: false, sandboxOk: true), .unavailable(.notYet)),
            ("Pro billed some other way", .appStore, Self.ultraOffer(salesOpen: true, sandboxOk: true, proVia: "other"),
             .unavailable(.notYet)),
        ]
        rc.setOfferings(RevenueCatSessionFake.offeringsWithUltra())
        rc.setSnapshot(RevenueCatSessionFake.info(isPro: true, ultra: true, originalID: "uid-1"))   // each sign-in's refresh sees it
        for row in rows {
            wireEntitlements(channel: row.channel)
            let api = FakeAccountAPI(session: try Self.session(tier: "pending"))
            if let offer = row.offer { api.answerUltra(offer) }
            let c = connector(api)
            let account = try await signedInForUltra(c)
            let route = await c.ultraRoute(for: account)
            XCTAssertTrue(subscriptions.rcHasUltraEntitlement, "\(row.name): precondition, RevenueCat shows Ultra")
            XCTAssertEqual(route, row.route, row.name)
            XCTAssertFalse(entitlements.isFinishingProPurchase(account: "me@example.com"), "\(row.name): nothing recorded")
            // Not marked bought: connecting runs the first sync at once, with no wait for the server.
            let syncs = firstSyncs
            try await c.connectAccount(account, target: .newProfile)
            scopedProfileIDs += saved().map(\.id)
            XCTAssertEqual(firstSyncs, syncs + 1, "\(row.name): not marked bought")
            await c.waitForHeldFirstSyncForTesting()
        }
        XCTAssertTrue(sleeps.values.isEmpty, "no row waited for the server")
    }

    /// RevenueCat already shows Ultra but the server has not heard (its webhook can take over a minute), so the session still says
    /// pending. Connect, never buy twice, and record the purchase as one made here: the Vault upload waits for the server to take the
    /// account off pending, and the first sync waits for it to say pro, so neither meets `403 account pending`.
    func test_ultraRoute_whenRevenueCatAlreadyShowsUltra_connects_andWaitsForTheServer() async throws {
        let vault = try activeVaultWithALibrary()
        rc.setOfferings(RevenueCatSessionFake.offeringsWithUltra())
        rc.setSnapshot(RevenueCatSessionFake.info(isPro: true, ultra: true, originalID: "uid-1"))   // the sign-in's refresh sees it
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"),
                                 then: [try Self.session(tier: "pending"), try Self.session(tier: "pro", isPro: true)])
        api.answerUltra(Self.ultraOffer(salesOpen: true, sandboxOk: true))
        let c = connector(api)
        let account = try await signedInForUltra(c)

        let route = await c.ultraRoute(for: account)
        XCTAssertEqual(route, .connect, "paid, awaiting the server: connect")
        XCTAssertFalse(rc.callLog.contains { $0.hasPrefix("purchase(") }, "never bought twice")
        XCTAssertTrue(entitlements.isFinishingProPurchase(account: "me@example.com"), "recorded under the email, as a purchase is")

        sleeps.hook = { index in
            let uploads = ProStubProtocol.paths.filter { $0.hasSuffix("/migrate") }.count
            if index == 0 {
                XCTAssertEqual(uploads, 0, "wait 0: the library must not go up while the session says pending")
                XCTAssertEqual(ServerProfile.loadSaved(from: self.defaults).first?.isLocal, true,
                               "wait 0: the Vault profile is not converted before the server will take the upload")
            } else {
                XCTAssertEqual(uploads, 1, "wait \(index): by the held first sync the library went up, once")
            }
        }
        firstSyncDone = expectation(description: "the first sync, once the server says pro")
        try await c.connectAccount(account, target: .promote(vaultProfileID: vault.id))
        XCTAssertEqual(firstSyncs, 0, "held until the server confirms")
        await fulfillment(of: [firstSyncDone!], timeout: 5)

        XCTAssertEqual(sleeps.values, [.seconds(2), .seconds(2)],
                       "asked at once (pending) and at 2 s (pro) before the upload; then the held first sync's own first check")
        XCTAssertEqual(api.sessionChecks, 4, "the sign-in, two checks before the upload, one before the first sync")
        XCTAssertEqual(ProStubProtocol.paths.filter { $0.hasSuffix("/migrate") }.count, 1, "uploaded exactly once")
        XCTAssertEqual(saved().first?.profileType, .yourpodsPro)
        XCTAssertEqual(sleeps.lockedAtEachWait, [false, false], "the pending answers paused nothing: the purchase window is open")
        XCTAssertFalse(manager.isSyncPaused)
    }

    /// EDGE: the listener walks away while the held account's answer is in flight. RevenueCat still shows Ultra (a saved profile
    /// for the same account keeps it signed in), so everything else would record a purchase; nothing is recorded for an account the
    /// connector no longer holds.
    func test_EDGE_ultraRoute_whenTheAccountIsLeftDuringTheFetch_recordsNothing() async throws {
        try saveALiveYourPodsProfile(username: "me@example.com")
        rc.setOfferings(RevenueCatSessionFake.offeringsWithUltra())
        rc.setSnapshot(RevenueCatSessionFake.info(isPro: true, ultra: true, originalID: "uid-1"))
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))
        api.answerUltra(Self.ultraOffer(salesOpen: true, sandboxOk: true))
        let c = connector(api)
        guard case .needsUnlockOrPro(let account) = await c.signIn(.signIn, email: "me@example.com", password: "pw") else {
            return XCTFail("expected needsUnlockOrPro")
        }
        api.onUltraFetch { await c.discardHeldAccount() }

        let route = await c.ultraRoute(for: account)

        XCTAssertEqual(route, .unavailable(.notYet))
        XCTAssertEqual(api.ultraFetches, 1)
        XCTAssertTrue(subscriptions.rcHasUltraEntitlement,
                      "precondition: RevenueCat still shows Ultra, so only the held-account check stopped the record")
        XCTAssertFalse(entitlements.isFinishingProPurchase(account: "me@example.com"), "nothing recorded")
    }

    /// The purchase is recorded under the email, the session comes back Pro (so a retry after a failed connect connects and never
    /// buys again), and the first sync waits for the server, as after a Pro purchase: the Ultra product carries RevenueCat's `pro`.
    func test_buyUltra_records_andUpgradesTheSession() async throws {
        rc.setOfferings(RevenueCatSessionFake.offeringsWithUltra())
        let info = RevenueCatCallGate()
        await info.release()
        rc.holdInfo(info, fails: true)       // the sign-in's refresh learns nothing; only the purchase shows Ultra
        rc.setSnapshot(RevenueCatSessionFake.info(isPro: true, ultra: true, originalID: "uid-1"))
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"),
                                 then: [try Self.session(tier: "pending"), try Self.session(tier: "pro", isPro: true)])
        let c = connector(api)
        let account = try await signedInForUltra(c)

        let outcome = await c.buyUltra(account)
        guard case .purchased(let upgraded) = outcome else { return XCTFail("expected purchased, got \(outcome)") }
        XCTAssertTrue(upgraded.isPro)
        XCTAssertEqual(upgraded.tier, "pro")
        XCTAssertEqual(upgraded.id, account.id, "the same held account")
        XCTAssertEqual(rc.callLog.filter { $0.hasPrefix("purchase(") }, ["purchase(\(UltraPurchasePolicy.productID))"])
        XCTAssertTrue(entitlements.isFinishingProPurchase(account: "me@example.com"), "recorded under the email")
        XCTAssertFalse(entitlements.isAccountLocked("me@example.com"))
        let again = await c.buyUltra(upgraded)
        XCTAssertEqual(again, .failed(String(localized: UltraOfferCopy.purchaseFailed)), "RevenueCat already shows Ultra")
        XCTAssertEqual(rc.callLog.filter { $0.hasPrefix("purchase(") }.count, 1, "never bought twice")

        firstSyncDone = expectation(description: "the first sync, once the server says pro")
        try await c.connectAccount(upgraded, target: .newProfile)
        scopedProfileIDs += saved().map(\.id)
        XCTAssertEqual(firstSyncs, 0, "held until the server confirms")
        await fulfillment(of: [firstSyncDone!], timeout: 5)
        XCTAssertEqual(sleeps.values, [.seconds(2), .seconds(5)], "asked at 2 s (pending) and 7 s (pro)")
    }

    /// The listener walks away while the App Store sheet is up. A saved profile for the same account keeps RevenueCat signed in,
    /// so the purchase completes; nothing is recorded for, or written back to, an account the connector no longer holds.
    func test_buyUltra_forAnAccountNoLongerHeld_recordsNothing() async throws {
        try saveALiveYourPodsProfile(username: "me@example.com")
        rc.setOfferings(RevenueCatSessionFake.offeringsWithUltra())
        let info = RevenueCatCallGate()
        await info.release()
        rc.holdInfo(info, fails: true)
        rc.setSnapshot(RevenueCatSessionFake.info(isPro: true, ultra: true, originalID: "uid-1"))
        let c = connector(FakeAccountAPI(session: try Self.session(tier: "pending")))
        guard case .needsUnlockOrPro(let account) = await c.signIn(.signIn, email: "me@example.com", password: "pw") else {
            return XCTFail("expected needsUnlockOrPro")
        }
        rc.onPurchase { await c.discardHeldAccount() }   // the listener leaves while the App Store sheet is up

        let outcome = await c.buyUltra(account)

        XCTAssertEqual(outcome, .failed(SyncSetupConnector.signInAgain))
        XCTAssertEqual(rc.callLog.filter { $0.hasPrefix("purchase(") }, ["purchase(\(UltraPurchasePolicy.productID))"])
        XCTAssertFalse(rc.callLog.contains("logOut"), "precondition: RevenueCat stayed signed in, so the purchase completed")
        XCTAssertFalse(entitlements.isFinishingProPurchase(account: "me@example.com"), "nothing recorded")
        do {
            try await c.connectAccount(account, target: .newProfile)
            XCTFail("the account was discarded")
        } catch {
            XCTAssertEqual(error as? SyncSetupConnectorError, .signInAgain)
        }
    }

    /// Every ending of the Ultra purchase but a purchase maps to the flow's outcome, records nothing, and leaves the held account as
    /// it was: not marked bought, so its first sync runs at once. `test_buyUltra_records_andUpgradesTheSession` covers the purchase.
    /// Each row asserts the App Store was asked, so a refusal before the purchase (Ultra already on the snapshot) cannot pass for one.
    func test_buyUltra_mapsEveryEndingButAPurchase_andRecordsNothing_table() async throws {
        let rows: [(name: String, error: Error?, userCancelled: Bool, outcome: UltraSetupPurchaseOutcome)] = [
            ("Ask to Buy", ErrorCode.paymentPendingError, false, .pending),
            ("the sheet was dismissed", nil, true, .cancelled),
            ("another YourPods account's receipt", ErrorCode.receiptAlreadyInUseError, false,
             .failed(String(localized: UltraOfferCopy.otherAccount))),
            ("the purchase failed", ErrorCode.networkError, false, .failed(String(localized: UltraOfferCopy.purchaseFailed))),
        ]
        rc.setOfferings(RevenueCatSessionFake.offeringsWithUltra())   // the snapshot shows no Ultra, so every row reaches the App Store
        for row in rows {
            wireEntitlements(channel: .testFlight)
            rc.endPurchases(throwing: row.error, userCancelled: row.userCancelled)
            let c = connector(FakeAccountAPI(session: try Self.session(tier: "pending")))
            let account = try await signedInForUltra(c)
            let purchases = rc.callLog.filter { $0.hasPrefix("purchase(") }

            let outcome = await c.buyUltra(account)

            XCTAssertEqual(outcome, row.outcome, row.name)
            XCTAssertEqual(rc.callLog.filter { $0.hasPrefix("purchase(") }, purchases + ["purchase(\(UltraPurchasePolicy.productID))"],
                           "\(row.name): the App Store was asked, once")
            XCTAssertFalse(subscriptions.rcHasUltraEntitlement, "\(row.name): precondition, RevenueCat shows no Ultra")
            XCTAssertFalse(entitlements.isFinishingProPurchase(account: "me@example.com"), "\(row.name): nothing recorded")
            let syncs = firstSyncs
            try await c.connectAccount(account, target: .newProfile)
            scopedProfileIDs += saved().map(\.id)
            XCTAssertEqual(firstSyncs, syncs + 1, "\(row.name): not marked bought, so the first sync runs at once")
            await c.waitForHeldFirstSyncForTesting()
        }
        XCTAssertTrue(sleeps.values.isEmpty, "no row waited for the server")
    }

    /// Before a sign-in RevenueCat does not run, so the card's Ultra price is StoreKit's, for the Ultra product itself.
    func test_ultraCardPrice_readsStoreKit() async throws {
        appStore.state.withLock {
            $0.price = "$0.10"   // what any other product answers
            $0.prices[UltraPurchasePolicy.productID] = "$1.00"
        }
        let price = await entitlements.ultraCardPrice()
        XCTAssertEqual(price, "$1.00")
    }

    func test_isSandboxBuild_isDevelopmentAndTestFlight_table() throws {
        let rows: [(channel: BuildChannel, sandbox: Bool)] = [
            (.development, true), (.testFlight, true), (.appStore, false), (.unknown, false),
        ]
        for row in rows {
            wireEntitlements(channel: row.channel)
            let c = connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
            XCTAssertEqual(c.isSandboxBuild, row.sandbox, "\(row.channel)")
        }
    }

    // MARK: - Resuming a paused account's sync inside its Pro purchase window

    // Concurrency-safety: test-only; both fields are guarded by `lock`.
    private final class SyncTally: @unchecked Sendable {
        private let lock = NSLock()
        private var syncs = 0
        private var atWait: [Int] = []
        private var current = true
        var count: Int { lock.withLock { syncs } }
        /// How many syncs had run when each wait began.
        var syncsAtEachWait: [Int] { lock.withLock { atWait } }
        var isCurrent: Bool { lock.withLock { current } }
        func sync() { lock.withLock { syncs += 1 } }
        func waitBegan() { lock.withLock { atWait.append(syncs) } }
        func leave() { lock.withLock { current = false } }
    }

    /// Runs the resumed-sync decision with instant sleeps, the way `YourPodsApp` wires it.
    private func resumeSync(finishing: Bool, api: FakeAccountAPI?, leaveAtWait: Int? = nil) async -> SyncTally {
        let tally = SyncTally()
        let sleeps = self.sleeps
        await ProConfirmation.syncWhenServerConfirmsPro(
            finishingPurchase: finishing, api: api,
            sleep: { duration in
                if tally.syncsAtEachWait.count == leaveAtWait { tally.leave() }
                tally.waitBegan()
                sleeps.append(duration, locked: false)
            },
            isStillCurrent: { tally.isCurrent },
            apply: { [subscriptions] in subscriptions?.applyServerSession($0) },
            sync: { tally.sync() })
        return tally
    }

    /// A paused account that buys Pro from the Pro sheet resumes at once, and a sync then meets `403 account pending`.
    /// Inside the purchase window the sync waits for the session to say pro.
    func test_resumedSync_insideThePurchaseWindow_waitsForTheServerToSayPro() async throws {
        entitlements.recordPurchasedPro(account: "me@example.com")
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"), then: [try Self.session(tier: "pro", isPro: true)])
        let tally = await resumeSync(finishing: true, api: api)
        XCTAssertEqual(tally.syncsAtEachWait, [0, 0], "no sync before the session says pro")
        XCTAssertEqual(sleeps.values, [.seconds(2), .seconds(5)], "asked at 2 s (pending) and 7 s (pro)")
        XCTAssertEqual(api.sessionChecks, 2)
        XCTAssertEqual(tally.count, 1, "then exactly one sync")
        XCTAssertFalse(entitlements.isAccountLocked("me@example.com"), "the pending answer in between paused nothing")
    }

    /// EDGE: the server never says pro. After every delay the sync runs anyway, like the held first sync.
    func test_EDGE_resumedSync_insideThePurchaseWindow_syncsAnyway_whenTheServerNeverSaysPro() async throws {
        entitlements.recordPurchasedPro(account: "me@example.com")
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))
        let tally = await resumeSync(finishing: true, api: api)
        XCTAssertEqual(sleeps.values, SyncSetupConnector.proConfirmationDelays)
        XCTAssertEqual(api.sessionChecks, SyncSetupConnector.proConfirmationDelays.count)
        XCTAssertEqual(tally.count, 1)
        XCTAssertEqual(Set(tally.syncsAtEachWait), [0], "and only after the last delay")
    }

    func test_resumedSync_outsideThePurchaseWindow_syncsAtOnce_andAsksNothing() async throws {
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))
        let tally = await resumeSync(finishing: false, api: api)
        XCTAssertEqual(tally.count, 1)
        XCTAssertTrue(sleeps.values.isEmpty)
        XCTAssertEqual(api.sessionChecks, 0)
    }

    /// EDGE: a paused profile that is not a YourPods client has nothing to ask: it syncs at once.
    func test_EDGE_resumedSync_withNoYourPodsClient_syncsAtOnce() async throws {
        let tally = await resumeSync(finishing: true, api: nil)
        XCTAssertEqual(tally.count, 1)
        XCTAssertTrue(sleeps.values.isEmpty)
    }

    /// EDGE: the listener switches profile during the wait. Nothing is applied or synced for the account left behind.
    func test_EDGE_resumedSync_syncsNothing_whenTheProfileChangesDuringTheWait() async throws {
        entitlements.recordPurchasedPro(account: "me@example.com")
        let api = FakeAccountAPI(session: try Self.session(tier: "pending"))
        let tally = await resumeSync(finishing: true, api: api, leaveAtWait: 1)
        XCTAssertEqual(tally.count, 0)
        XCTAssertEqual(sleeps.values, [.seconds(2), .seconds(5)], "it stopped at the second check")
        XCTAssertEqual(api.sessionChecks, 1, "no session was fetched after the switch")
    }

    // MARK: - gPodder

    func test_connectServer_newProfile_checksTheConnectionFirst_andSavesNothingOnFailure() async throws {
        unlockTheDevice()
        VaultPromotionTests.PromotionStubProtocol.status = 401
        do {
            try await connector(FakeAccountAPI(session: try Self.session(tier: "sync"))).connectServer(Self.form, target: .newProfile)
            XCTFail("a refused connection check must throw")
        } catch {}
        XCTAssertTrue(saved().isEmpty)
        XCTAssertNil(manager.currentSyncClient)
        XCTAssertEqual(firstSyncs, 0)
    }

    func test_delayedPromotionCannotPublishOverANewerActiveBinding_table() async throws {
        for backend in ["gpodder", "pro"] {
            for change in ["unchanged", "switch", "round-trip"] {
                let switchBinding = change != "unchanged"
                firstSyncs = 0
                manager = PodcastManager(modelContext: container.mainContext,
                    storeURLProvider: { nil }, storeHealthCheck: { true })
                manager.syncAdmission = entitlements
                manager.settingsManager = settings
                let gate = DownloadTestGate()
                let entered = expectation(description: "\(backend) validation entered")
                let api = FakeAccountAPI(session: try Self.session(tier: "pending"),
                    then: [try Self.session(tier: "pro", isPro: true)])
                let service: SyncSetupConnector
                let account: AccountSession?
                let a: ServerProfile
                if backend == "pro" {
                    let prepared = try await boughtProWithAVault(api)
                    service = prepared.connector
                    account = prepared.account
                    a = prepared.vault
                    api.onValidate { count in
                        if count == 2 { entered.fulfill(); await gate.wait() }
                    }
                } else {
                    unlockTheDevice()
                    a = try activeVaultWithALibrary()
                    service = connector(api)
                    account = nil
                    VaultPromotionTests.PromotionStubProtocol.holdValidation = true
                    VaultPromotionTests.PromotionStubProtocol.validationEntered = entered
                }
                defer { KeychainHelper.shared.deletePassword(forProfileId: a.id) }
                // This regression is about local publication; no subscription upload is needed.
                UserDefaults.standard.set(try JSONEncoder().encode(Set<String>()), forKey: "subscriptionUrls_\(a.id)")
                let b = ServerProfile(id: "promotion-next-\(UUID().uuidString)", name: "Vault B")
                scopedProfileIDs.append(b.id)
                defaults.set(try JSONEncoder().encode([a, b]), forKey: "serverProfiles")
                manager.setSyncClient(nil, deviceId: a.deviceId)
                let aLease = try XCTUnwrap(manager.captureDiscoveryLease())
                var metadata: [String: Data] = [:]
                for profile in [a, b] {
                    let podcast = Podcast(url: "https://\(profile.id).example.test/feed", title: profile.name)
                    container.mainContext.insert(podcast)
                    let episode = Episode(guid: "same-guid", title: profile.id,
                        audioUrl: "https://cdn.example.test/\(profile.id).mp3", durationSeconds: 600, podcast: podcast)
                    let owner = EpisodeDiscoveryOwner.key(profile: profile, activeProfileID: profile.id)
                    let data = try JSONEncoder().encode(PendingEpisodeWork(eventID: UUID(), ownerKey: owner,
                        notificationBatchID: UUID()))
                    episode.pendingDiscoveryOwnerKey = owner
                    episode.pendingDiscoveryData = data
                    metadata[profile.id] = data
                    container.mainContext.insert(episode)
                }
                try container.mainContext.save()
                let before = try XCTUnwrap(defaults.data(forKey: "serverProfiles"))
                let syncDone = switchBinding ? nil : expectation(description: "valid promotion first sync")
                firstSyncDone = syncDone
                let operation = Task {
                    if let account {
                        try await service.connectAccount(account, target: .promote(vaultProfileID: a.id))
                    } else {
                        try await service.connectServer(Self.form, target: .promote(vaultProfileID: a.id))
                    }
                }
                let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
                XCTAssertEqual(reached, .completed)
                var bLease: EpisodeDiscoveryLease?
                if switchBinding {
                    do {
                        try await manager.withDiscoveryBindingPublication(profile: b, activeProfileID: b.id, client: nil) {
                            self.settings.activeProfileId = b.id
                            self.manager.switchActiveProfile(to: b.id)
                            self.manager.setSyncClient(nil, deviceId: b.deviceId)
                        }
                        if change == "round-trip" {
                            try await manager.withDiscoveryBindingPublication(profile: a, activeProfileID: a.id, client: nil) {
                                self.settings.activeProfileId = a.id
                                self.manager.switchActiveProfile(to: a.id)
                                self.manager.setSyncClient(nil, deviceId: a.deviceId)
                            }
                        }
                        bLease = try XCTUnwrap(manager.captureDiscoveryLease())
                        XCTAssertNotEqual(bLease, aLease, "returning to A does not revive its earlier lifetime")
                    } catch {
                        await gate.open()
                        VaultPromotionTests.PromotionStubProtocol.releaseValidation()
                        _ = await operation.result
                        throw error
                    }
                }
                await gate.open()
                VaultPromotionTests.PromotionStubProtocol.releaseValidation()
                let result = await operation.result
                if switchBinding {
                    if case .success = result { XCTFail("stale \(backend) promotion must be rejected") }
                    XCTAssertEqual(settings.activeProfileId, change == "round-trip" ? a.id : b.id)
                    XCTAssertNil(manager.currentSyncClient, "stale A cannot wire its client into B")
                    XCTAssertEqual(manager.episodeActionSync.effectiveProfileId, change == "round-trip" ? a.id : b.id)
                    XCTAssertEqual(manager.captureDiscoveryLease(), bLease, "the newer admitted lifetime must survive")
                    XCTAssertEqual(defaults.data(forKey: "serverProfiles"), before)
                    XCTAssertEqual(firstSyncs, 0)
                    let rows = try ModelContext(container).fetch(FetchDescriptor<Episode>())
                    for profile in [a, b] {
                        XCTAssertEqual(rows.first { $0.title == profile.id }?.pendingDiscoveryData, metadata[profile.id],
                            "stale promotion cannot retire either owner's pending metadata")
                    }
                } else {
                    if case .failure(let error) = result { XCTFail("valid \(backend) promotion: \(error)") }
                    if let syncDone { await fulfillment(of: [syncDone], timeout: 2) }
                    XCTAssertEqual(firstSyncs, 1)
                    XCTAssertFalse(saved().first { $0.id == a.id }?.isLocal ?? true)
                    XCTAssertFalse(manager.discoveryCoordinator.isCurrent(aLease))
                }
                firstSyncDone = nil
                api.onValidate { _ in }
            }
        }
    }

    func test_connectServer_keepsOldBindingVisibleUntilDiscoveryCommitDrains() async throws {
        unlockTheDevice()
        manager.settingsManager = settings
        let old = ServerProfile(id: "connector-lease-\(UUID().uuidString)", name: "Old account",
            baseUrl: "https://old.example.test", username: "old-listener", deviceId: "old-device")
        defaults.set(try JSONEncoder().encode([old]), forKey: "serverProfiles")
        settings.activeProfileId = old.id
        manager.switchActiveProfile(to: old.id)
        scopedProfileIDs.append(old.id)
        let oldClient = GPodderClient(baseUrl: try XCTUnwrap(old.baseUrl), username: try XCTUnwrap(old.username),
            password: "old-password", deviceId: old.deviceId)
        manager.setSyncClient(oldClient, deviceId: old.deviceId)
        let lease = try XCTUnwrap(manager.captureDiscoveryLease())
        XCTAssertEqual(lease.ownerKey, manager.discoveryOwnerKey)
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let gate = DownloadTestGate()
        let entered = expectation(description: "old discovery reached real owner-file commit")
        let store = DownloadSourceMetadataStore(directory: fixture.directory, acceptanceWillCommit: { _ in
            entered.fulfill()
            await gate.wait()
        })
        let payload = try DiscoveryLeaseFixtures.payload(fixture, ownerKey: lease.ownerKey)
        let coordinator = manager.discoveryCoordinator
        let oldEffect = Task { try await coordinator.withCommit(lease) { try await store.acceptRequest(payload) } }
        let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
        XCTAssertEqual(reached, .completed)
        let requested = expectation(description: "real connector reached shared publication boundary")
        coordinator.publicationRequested = { _ in requested.fulfill() }
        let service = connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
        let connect = Task { try await service.connectServer(Self.form, target: .newProfile) }
        let asked = await XCTWaiter.fulfillment(of: [requested], timeout: 2)
        XCTAssertEqual(asked, .completed)
        XCTAssertEqual(settings.activeProfileId, old.id, "ID cannot publish while the old commit is suspended")
        XCTAssertTrue(manager.currentSyncClient === oldClient)
        XCTAssertEqual(firstSyncs, 0)
        await gate.open()
        _ = try? await oldEffect.value
        do { try await connect.value } catch { XCTFail("connection failed after drain: \(error)") }
        scopedProfileIDs.append(contentsOf: saved().filter { $0.id != old.id }.map(\.id))
        let active = try XCTUnwrap(settings.activeProfile)
        XCTAssertNotEqual(active.id, old.id)
        XCTAssertEqual(active.profileType, .gpodderNet)
        let wiredUsername = await (manager.currentSyncClient as? GPodderClient)?.username
        XCTAssertEqual(wiredUsername, Self.form.username)
        XCTAssertEqual(firstSyncs, 1, "first sync follows successful active-before-client publication")
        let persisted = try await DownloadSourceMetadataStore(directory: fixture.directory)
            .acceptedRequest(guid: fixture.guid)
        XCTAssertNil(persisted, "the old discovery cannot create an accepted owner after its lifetime is cancelled")
        XCTAssertFalse(coordinator.isCurrent(lease))
    }

    func test_connectServer_newProfile_activatesThenWires_andSyncsOnce() async throws {
        unlockTheDevice()
        try await connector(FakeAccountAPI(session: try Self.session(tier: "sync"))).connectServer(Self.form, target: .newProfile)
        let profile = try XCTUnwrap(saved().first)
        scopedProfileIDs.append(profile.id)
        XCTAssertEqual(profile.profileType, .gpodderNet)
        XCTAssertEqual(settings.activeProfileId, profile.id)
        XCTAssertTrue(manager.currentSyncClient is GPodderClient)
        XCTAssertEqual(KeychainHelper.shared.password(forProfileId: profile.id), "pw")
        XCTAssertEqual(firstSyncs, 1)
    }

    func test_EDGE_connectServer_whenLocked_throwsLocked_andContactsNoServer() async throws {
        XCTAssertFalse(entitlements.syncUnlocked, "precondition: no source unlocks this device")
        do {
            try await connector(FakeAccountAPI(session: try Self.session(tier: "sync"))).connectServer(Self.form, target: .newProfile)
            XCTFail("locked")
        } catch {
            XCTAssertEqual(error as? SyncUnlockError, .locked)
        }
        XCTAssertTrue(VaultPromotionTests.PromotionStubProtocol.requests.isEmpty)
    }

    func test_connectServer_promote_convertsTheVaultProfile_andSyncsOnce() async throws {
        unlockTheDevice()
        let vault = ServerProfile(id: "connector-vault-\(UUID().uuidString)", name: "Vault Mode")
        defaults.set(try JSONEncoder().encode([vault]), forKey: "serverProfiles")
        settings.activeProfileId = vault.id
        try await connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
            .connectServer(Self.form, target: .promote(vaultProfileID: vault.id))
        XCTAssertEqual(saved().count, 1, "converted, not added")
        XCTAssertEqual(saved().first?.id, vault.id)
        XCTAssertEqual(saved().first?.profileType, .gpodderNet)
        XCTAssertTrue(manager.currentSyncClient is GPodderClient)
        XCTAssertEqual(firstSyncs, 1)
    }

    func test_EDGE_connectServer_promote_ofAProfileThatIsNotSaved_throwsAndSyncsNothing() async throws {
        unlockTheDevice()
        do {
            try await connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
                .connectServer(Self.form, target: .promote(vaultProfileID: "no-such-profile"))
            XCTFail("a missing profile cannot be promoted")
        } catch {
            XCTAssertEqual(error as? PodcastManager.PromotionError, .profileNotFound)
        }
        XCTAssertEqual(firstSyncs, 0)
    }

    /// `saveGPodderPassword` is a setting the listener keeps: a promotion whose connection check was refused changes
    /// nothing, as `.newProfile` does.
    func test_connectServer_promote_changesNoSetting_untilTheConnectionCheckPasses() async throws {
        unlockTheDevice()
        let vault = ServerProfile(id: "connector-vault-\(UUID().uuidString)", name: "Vault Mode")
        defaults.set(try JSONEncoder().encode([vault]), forKey: "serverProfiles")
        XCTAssertFalse(settings.saveGPodderPassword, "precondition")
        VaultPromotionTests.PromotionStubProtocol.status = 401
        do {
            try await connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
                .connectServer(Self.form, target: .promote(vaultProfileID: vault.id))
            XCTFail("a refused connection check must throw")
        } catch {}
        XCTAssertFalse(settings.saveGPodderPassword, "nothing was converted, so no setting changed")
        XCTAssertEqual(saved().first?.isLocal, true)

        VaultPromotionTests.PromotionStubProtocol.status = 200
        try await connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
            .connectServer(Self.form, target: .promote(vaultProfileID: vault.id))
        XCTAssertTrue(settings.saveGPodderPassword, "the check passed and the profile was converted")
    }

    /// EDGE: the upload failed after the profile was converted and its password stored, so the setting that makes the
    /// app read that password back is on.
    func test_EDGE_connectServer_promote_whenOnlyTheUploadFailed_theProfileIsConverted_andTheSettingIsOn() async throws {
        unlockTheDevice()
        let vault = try activeVaultWithALibrary()
        VaultPromotionTests.PromotionStubProtocol.uploadStatus = 500
        do {
            try await connector(FakeAccountAPI(session: try Self.session(tier: "sync")))
                .connectServer(Self.form, target: .promote(vaultProfileID: vault.id))
            XCTFail("the upload failed")
        } catch let error as PodcastManager.PromotionError {
            guard case .uploadFailed = error else { return XCTFail("expected uploadFailed, got \(error)") }
        }
        XCTAssertEqual(saved().first?.profileType, .gpodderNet, "converted")
        XCTAssertTrue(settings.saveGPodderPassword)
        XCTAssertEqual(firstSyncs, 0)
    }

    // MARK: - Connect to Sync stops the old profile's running sync

    /// A show the old profile's server lists and this device has never stored: its fetch is the long await the connect lands in.
    private static let feedX = "https://connect-cancel.example.com/x.xml"
    /// A show the new profile added on this device and has not pushed yet.
    private static let feedY = "https://connect-cancel.example.com/y.xml"

    /// Parks the fetch of one URL until released, or until the fetching task is cancelled, and answers the rest from
    /// `stubbed`. A private copy of `ProfileSwitchSyncJoinTests`' file-private `HoldingFeedFetcher`.
    private final class HeldFeedFetcher: FeedFetching, @unchecked Sendable {
        private let lock = NSLock()
        private var heldUrl: String?
        private var waiting: CheckedContinuation<Void, Never>?
        private var released = false
        private var cancelled = false
        var stubbed: [String: (podcast: ParsedPodcast, episodes: [ParsedEpisode])] = [:]

        func hold(_ url: String) { lock.withLock { heldUrl = url; released = false; cancelled = false } }
        var isHolding: Bool { lock.withLock { waiting != nil } }
        var releasedByCancellation: Bool { lock.withLock { cancelled } }

        func release() {
            let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                released = true
                defer { waiting = nil }
                return waiting
            }
            continuation?.resume()
        }

        func invalidateValidators(for urls: [String]) async {}

        func fetchFeed(url feedUrl: String, authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
            let parks = lock.withLock { feedUrl == heldUrl && !released }
            if parks {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        let resumeNow = lock.withLock { () -> Bool in
                            if released { return true }
                            waiting = continuation
                            return false
                        }
                        if resumeNow { continuation.resume() }
                    }
                } onCancel: {
                    lock.withLock { cancelled = true }
                    release()
                }
            }
            return stubbed[feedUrl]
        }
    }

    /// The old profile, its client and its sync, parked mid-pipeline.
    private struct ParkedSync {
        let old: ServerProfile
        let spy: GPodderOrchestratorSpy
        let fetcher: HeldFeedFetcher
        let sync: Task<PodcastManager.SyncRunOutcome, Never>
        /// On `UserDefaults.standard`, with the manager and the saved profiles: `PodcastManager` reads the active id, a
        /// profile's library and its pending adds from there, so a connector writing an isolated suite would never move them.
        let settings: SettingsManager
        let playerManager: PlayerManager
        let downloadManager: DownloadManager
    }

    /// Yields until `condition` holds or the bound runs out. Polling, never a sleep: the held fetch runs off the main actor.
    private func waitUntil(_ bound: Int = 100_000, _ condition: () -> Bool) async {
        for _ in 0..<bound where !condition() { await Task.yield() }
    }

    private func storedUrls(_ profileId: String) -> Set<String> {
        guard let data = UserDefaults.standard.data(forKey: "subscriptionUrls_\(profileId)"),
              let urls = try? JSONDecoder().decode(Set<String>.self, from: data) else { return [] }
        return urls
    }

    /// Makes a saved, active gPodder profile on `UserDefaults.standard` and starts its sync, returning once the sync is parked
    /// inside the fetch of the show its server listed (the long await a Connect to Sync lands in).
    private func parkAnActiveProfilesSync() async throws -> ParkedSync {
        unlockTheDevice()
        let standard = UserDefaults.standard
        for key in ["activeProfileId", "serverProfiles", "episodeActionMap", "syncConflictCounts"] { standard.removeObject(forKey: key) }
        let old = ServerProfile(id: "connector-old-\(UUID().uuidString)", name: "Old account", baseUrl: "https://old.example.test",
                                username: "old-listener", deviceId: "old-device", profileType: .gpodder)
        standardProfileIDs.append(old.id)
        standard.set(try JSONEncoder().encode([old]), forKey: "serverProfiles")
        standard.set(old.id, forKey: "activeProfileId")
        // It has synced before, so its pull is a delta and not a full list.
        standard.set(1, forKey: "lastSubscriptionSync_\(old.id)")

        let fetcher = HeldFeedFetcher()
        fetcher.stubbed[Self.feedX] = (podcast: ParsedPodcast(title: "Show X"), episodes: [])
        manager = PodcastManager(modelContext: container.mainContext, feedFetcher: fetcher,
                                 storeURLProvider: { nil }, storeHealthCheck: { true })
        manager.syncAdmission = entitlements
        let standardSettings = SettingsManager.withTestAccounts(defaults: standard)
        manager.settingsManager = standardSettings
        let playerManager = PlayerManager(audioManager: AudioManager())
        let downloadManager = DownloadManager()
        playerManager.podcastManager = manager
        playerManager.settingsManager = standardSettings
        manager.playerManager = playerManager
        manager.downloadManager = downloadManager

        let spy = GPodderOrchestratorSpy()
        await spy.setSubscriptionDelta(add: [Self.feedX], remove: [])
        manager.switchActiveProfile(to: old.id)
        manager.setSyncClient(spy, deviceId: old.deviceId)
        manager.loadSubscriptions()

        fetcher.hold(Self.feedX)
        let manager = manager!
        let sync = Task {
            await manager.refreshAndSyncReportingOutcome(playerManager: playerManager, downloadManager: downloadManager,
                                                         settingsManager: standardSettings, strategy: .serverWins,
                                                         isBackground: false)
        }
        await waitUntil { fetcher.isHolding }
        XCTAssertTrue(fetcher.isHolding, "precondition: the old profile's sync is parked in the fetch of its new show")
        return ParkedSync(old: old, spy: spy, fetcher: fetcher, sync: sync, settings: standardSettings,
                          playerManager: playerManager, downloadManager: downloadManager)
    }

    /// Connects through `connect` while the old profile's sync is parked, and checks that the connect stopped that sync before
    /// it could write anything under the new profile. The connector's own first sync is only counted here (see the next test
    /// for a real one), so a cancel that happens is the connect's own.
    private func assertConnectingCancelsTheOldProfilesParkedSync(
        _ connect: @MainActor (ParkedSync) async throws -> Void
    ) async throws {
        let parked = try await parkAnActiveProfilesSync()
        defer { parked.fetcher.release() }

        try await connect(parked)
        // Read before this test releases the fetch itself: by now only a cancel can have released it.
        await waitUntil { parked.fetcher.releasedByCancellation }
        let cancelledByTheConnect = parked.fetcher.releasedByCancellation

        let new = try XCTUnwrap(ServerProfile.loadSaved().first { $0.id != parked.old.id }, "the connect saved the new profile")
        standardProfileIDs.append(new.id)
        XCTAssertEqual(parked.settings.activeProfileId, new.id, "precondition: the connect made the new profile active")
        // The old pipeline's Step 5a pushes the ACTIVE profile's pending adds to the client it holds: seed one for the new profile.
        UserDefaults.standard.set([Self.feedY], forKey: "pendingSubscriptionAdds_\(new.id)")
        parked.fetcher.release()
        let outcome = await parked.sync.value

        XCTAssertTrue(cancelledByTheConnect, "Connect to Sync cancelled the old profile's running sync before it switched")
        XCTAssertFalse(outcome.completed, "the cancelled pipeline reports that it did not finish")
        XCTAssertFalse(storedUrls(new.id).contains(Self.feedX), "the old account's new show is never filed under the new profile")
        let pushedToTheOldAccount = await parked.spy.pushedAdds
        XCTAssertEqual(pushedToTheOldAccount, [], "the new profile's pending add is never pushed to the old profile's account")
        XCTAssertTrue(storedUrls(parked.old.id).contains(Self.feedX), "control: the old profile's show was filed under it before the connect")
    }

    func test_connectServer_newProfile_cancelsTheOldProfilesRunningSync_beforeItWritesUnderTheNewProfile() async throws {
        try await assertConnectingCancelsTheOldProfilesParkedSync { parked in
            let service = connector(FakeAccountAPI(session: try Self.session(tier: "sync")),
                                    settings: parked.settings, defaults: .standard)
            try await service.connectServer(Self.form, target: .newProfile)
        }
    }

    func test_connectAccount_newProfile_cancelsTheOldProfilesRunningSync_beforeItWritesUnderTheNewProfile() async throws {
        try await assertConnectingCancelsTheOldProfilesParkedSync { parked in
            let service = connector(FakeAccountAPI(session: try Self.session("new@example.com", tier: "sync")),
                                    settings: parked.settings, defaults: .standard)
            guard case .ready(let account) = await service.signIn(.signIn, email: "new@example.com", password: "pw") else {
                return XCTFail("expected ready")
            }
            try await service.connectAccount(account, target: .newProfile)
        }
    }

    /// The regression to rule out: the cancel must not make the connector's first sync join, or inherit, the cancelled task.
    /// It waits for the old pipeline to unwind, then runs its own against the new profile's client, and a fresh connect leaves
    /// no "Sync Error" banner behind. A guard: it passes with and without the cancel in `activate`.
    func test_connectServer_newProfile_theFirstSyncStillRunsAndCompletesForTheNewProfile_afterTheCancel() async throws {
        let parked = try await parkAnActiveProfilesSync()
        defer { parked.fetcher.release() }
        let player = parked.playerManager
        let downloads = parked.downloadManager
        let standardSettings = parked.settings
        let service = connector(FakeAccountAPI(session: try Self.session(tier: "sync")),
                                settings: standardSettings, defaults: .standard,
                                runFirstSync: { [weak self] in
            guard let self else { return }
            self.firstSyncOutcome = await self.manager.refreshAndSyncReportingOutcome(
                playerManager: player, downloadManager: downloads, settingsManager: standardSettings,
                strategy: .serverWins, isBackground: false)
        })
        try await service.connectServer(Self.form, target: .newProfile)
        let new = try XCTUnwrap(ServerProfile.loadSaved().first { $0.id != parked.old.id })
        standardProfileIDs.append(new.id)
        let oldOutcome = await parked.sync.value

        XCTAssertFalse(oldOutcome.completed, "the old profile's pipeline was cancelled, not run on")
        XCTAssertTrue(parked.fetcher.releasedByCancellation)
        XCTAssertEqual(firstSyncs, 1)
        let first = try XCTUnwrap(firstSyncOutcome, "the connector's first sync ran")
        XCTAssertTrue(first.completed, "the first sync ran its own pipeline to the end, for the new profile")
        XCTAssertNil(manager.lastSyncError, "a fresh connect leaves no Sync Error banner behind")
        XCTAssertFalse(manager.hasSyncPipelineInFlight, "nothing is left running")
        let pulledByTheOldClient = await parked.spy.pullSubscriptionsCallCount
        XCTAssertEqual(pulledByTheOldClient, 1, "only the old pipeline pulled from the old account")
        let subscriptionPulls = VaultPromotionTests.PromotionStubProtocol.requests.filter {
            $0.method == "GET" && $0.path.contains("subscriptions")
        }
        XCTAssertGreaterThanOrEqual(subscriptionPulls.count, 2,
                                    "the new client was asked twice: the connection check, then the first sync's pull")
    }

    /// `activate` is reached with a profile id minted by the connect, so a connect cannot activate the profile that is already
    /// active and the guard has no behavioral test. Pin it, and its place before the publication, from the source.
    func test_activate_cancelsTheActiveSync_onlyWhenTheProfileChanges_andBeforeThePublication() throws {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        url.appendPathComponent("YourPods/YourPods/Services/Sync/SyncSetupConnector.swift")
        let source = try String(contentsOf: url, encoding: .utf8)

        let start = try XCTUnwrap(source.range(of: "private func activate(_ profile: ServerProfile, client: (any SyncClient)?) async throws {"),
                                  "activate moved: update this guard")
        let body = String(source[start.upperBound...])
        let guardRange = try XCTUnwrap(body.range(of: "if settings.activeProfileId != profile.id {"),
                                       "the cancel is conditional on the profile changing")
        let cancel = try XCTUnwrap(body.range(of: "podcastManager.cancelActiveSync()"), "activate must cancel the active sync")
        let publication = try XCTUnwrap(body.range(of: "podcastManager.withDiscoveryBindingPublication("))
        let write = try XCTUnwrap(body.range(of: "settings.activeProfileId = profile.id"))
        XCTAssertLessThan(guardRange.lowerBound, cancel.lowerBound, "the cancel sits inside the profile-changed check")
        XCTAssertLessThan(cancel.lowerBound, publication.lowerBound, "the old sync is cancelled before the publication starts")
        XCTAssertLessThan(publication.lowerBound, write.lowerBound)
    }
}

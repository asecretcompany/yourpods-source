import os
import SwiftData
import XCTest
@testable import YourPods

/// Records and answers every request it is asked to load, whatever the host. Every client of `ConnectorUltraRig` is built on it, and
/// the rig also registers it process-wide, so nothing the connector or the coordinator sends can reach a real server: the YourPods
/// profile the connector saves carries the production address (`SyncSetupConnector.yourPodsBaseURL`).
final class ConnectorUltraWire: URLProtocol {
    struct Request: Equatable, Sendable {
        let method: String
        let host: String
        let path: String
        /// The whole URL, query included.
        let url: String
        let body: String
        let hasAuthorization: Bool
    }

    static let ourHost = "sync.yourpods.app"
    static let ownHost = "cloud.connector-ultra.invalid"
    static let firebaseUid = "uid-connector-ultra"

    /// A `POST /auth/session` answer for the rig's account.
    static func session(tier: String, isPro: Bool, ultra: Bool) -> String {
        #"{"user": {"id": "u1", "email": "Listener@Example.com", "firebaseUid": "\#(firebaseUid)"}, "accountTier": "\#(tier)", "isPro": \#(isPro), "ultra": \#(ultra)}"#
    }

    private struct State {
        var recorded: [Request] = []
        /// `POST /auth/session` answers in order; the last one repeats.
        var sessions: [String] = [ConnectorUltraWire.session(tier: "pro", isPro: true, ultra: true)]
        /// Status of every `POST …/subscriptions/add`; 200 when nil.
        var addStatus: Int?
        /// Status of every `POST …/migrate`; 200 when nil.
        var migrateStatus: Int?
        var holdPath: String?
        var onRequest: (@Sendable (Request) -> Void)?
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())
    private static let heldLock = NSLock()
    // Concurrency-safety: test-only; touched only under heldLock.
    nonisolated(unsafe) private static var held: [ConnectorUltraWire] = []

    static var requests: [Request] { state.withLock { $0.recorded } }
    /// `"METHOD path"` of every request to our server, in order.
    static var ours: [String] { requests.filter { $0.host == ourHost }.map { "\($0.method) \($0.path)" } }

    static func reset(sessions: [String] = [session(tier: "pro", isPro: true, ultra: true)], addStatus: Int? = nil,
                      migrateStatus: Int? = nil) {
        state.withLock { $0 = State(sessions: sessions, addStatus: addStatus, migrateStatus: migrateStatus) }
    }

    static func setOnRequest(_ hook: (@Sendable (Request) -> Void)?) { state.withLock { $0.onRequest = hook } }

    /// Holds every later request to `path` until `release()`; `entered` is fulfilled when the first one arrives.
    static func hold(path: String, entered: XCTestExpectation) {
        entered.assertForOverFulfill = false
        state.withLock { $0.holdPath = path }
        setOnRequest { request in if request.path.hasSuffix(path) { entered.fulfill() } }
    }

    static func release() {
        state.withLock { $0.holdPath = nil }
        let waiting = heldLock.withLock { () -> [ConnectorUltraWire] in
            defer { held = [] }
            return held
        }
        for request in waiting { request.answer() }
    }

    /// A session whose every request reaches this recorder.
    static func urlSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ConnectorUltraWire.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let entry = Request(method: request.httpMethod ?? "GET", host: url.host ?? "", path: url.path, url: url.absoluteString,
                            body: String(decoding: Self.bodyData(of: request), as: UTF8.self),
                            hasAuthorization: request.value(forHTTPHeaderField: "Authorization") != nil)
        let (hook, isHeld) = Self.state.withLock { state -> ((@Sendable (Request) -> Void)?, Bool) in
            state.recorded.append(entry)
            return (state.onRequest, state.holdPath.map { entry.path.hasSuffix($0) } ?? false)
        }
        if isHeld { Self.heldLock.withLock { Self.held.append(self) } }
        hook?(entry)
        if !isHeld { answer() }
    }

    fileprivate func answer() {
        guard let url = request.url else { return }
        let method = request.httpMethod ?? "GET"
        let path = url.path
        var status = 200
        var body = "{}"
        if url.host == Self.ownHost {
            if method == "GET", path.contains("subscriptions") {
                body = #"{"add":[],"remove":[],"timestamp":1}"#
            } else if method == "GET", path.contains("episode_action") {
                body = #"{"actions":[],"timestamp":1}"#
            } else {
                body = #"{"timestamp":1,"update_urls":[]}"#
            }
        } else if path == "/auth/session" {
            body = Self.state.withLock { state in state.sessions.count > 1 ? state.sessions.removeFirst() : state.sessions[0] }
        } else if path == "/auth/sync-unlock" {
            body = #"{"accountTier":"sync"}"#
        } else if path.hasSuffix("/subscriptions/add") {
            status = Self.state.withLock { $0.addStatus } ?? 200
        } else if path.hasSuffix("/migrate") {
            status = Self.state.withLock { $0.migrateStatus } ?? 200
            body = #"{"subscriptionsCount":1,"episodeActionsCount":0}"#
        } else if path.hasSuffix("/playback/recent") {
            body = #"{"states":[],"hasMore":false}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)
        if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        Self.heldLock.withLock { Self.held.removeAll { $0 === self } }
    }

    /// `URLSession` moves `httpBody` into a stream before the protocol sees the request.
    private static func bodyData(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// `/auth/session` and the proof route for the connector's held account, scripted, with every call counted and logged.
// Concurrency-safety: test-only; every field is guarded by `lock`.
final class ScriptedAccountAPI: YourPodsAccountAPI, UltraAccountAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [ProSessionResponse]
    private let proof: SyncUnlockProofResult
    private var validations = 0
    private var proofs = 0
    private var onCall: (@MainActor @Sendable (String) -> Void)?

    /// Session answers in order; the last one repeats.
    init(sessions: [ProSessionResponse], proof: SyncUnlockProofResult = .tier("sync")) {
        self.sessions = sessions
        self.proof = proof
    }

    var sessionChecks: Int { lock.withLock { validations } }
    var proofCalls: Int { lock.withLock { proofs } }
    /// Runs on the main actor with "validateSession" or "submitSyncUnlockProof" as each call starts.
    func onCall(_ hook: @escaping @MainActor @Sendable (String) -> Void) { lock.withLock { onCall = hook } }

    func validateSession() async throws -> ProSessionResponse {
        let hook = lock.withLock { validations += 1; return onCall }
        if let hook { await hook("validateSession") }
        return lock.withLock { sessions.count > 1 ? sessions.removeFirst() : sessions[0] }
    }

    func submitSyncUnlockProof(_ proof: SyncUnlockProof) async throws -> SyncUnlockProofResult {
        let hook = lock.withLock { proofs += 1; return onCall }
        if let hook { await hook("submitSyncUnlockProof") }
        return self.proof
    }

    func accountUltra() async throws -> AccountUltraOffer { throw URLError(.networkConnectionLost) }

    static func session(tier: String, isPro: Bool = false, ultra: Bool = false) throws -> ProSessionResponse {
        try JSONDecoder().decode(ProSessionResponse.self,
                                 from: Data(ConnectorUltraWire.session(tier: tier, isPro: isPro, ultra: ultra).utf8))
    }
}

/// Firebase as the connector sees it. A sign-in makes the account the signed-in user the resolver reads.
// Concurrency-safety: test-only; `log` is guarded by `lock`.
final class ConnectorUltraAuth: AuthProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    var calls: [String] { lock.withLock { log } }
    var signOutCalls: Int { calls.filter { $0 == "signOut" }.count }
    var onSignedIn: (@MainActor @Sendable (String) -> Void)?
    private var signedIn: String?
    var isAuthenticated: Bool { true }
    /// As Firebase's process-wide user: set by a sign-in or a sign-up, cleared by a sign-out.
    var currentUserEmail: String? { lock.withLock { signedIn } }
    /// Another account is signed in to Firebase now, as if by another screen.
    func becomeSignedIn(as email: String) { lock.withLock { signedIn = email } }
    func signIn(email: String, password: String) async throws -> String {
        lock.withLock { log.append("signIn(\(email))"); signedIn = email }
        if let onSignedIn { await onSignedIn(email) }
        return "t"
    }
    func createUser(email: String, password: String) async throws -> String {
        lock.withLock { log.append("createUser(\(email))"); signedIn = email }
        if let onSignedIn { await onSignedIn(email) }
        return "t"
    }
    func getValidToken() async throws -> String { "t" }
    func signOut() async { lock.withLock { log.append("signOut"); signedIn = nil } }
}

/// A real `SyncSetupConnector` and a real `UltraModeCoordinator` over the same parts, built as `YourPodsApp.init` and `SyncSetupView`
/// build them: the resolver over the settings and a `SavedProfileListCache` of the same defaults, the gate reading the resolver's mode,
/// the gate wired into the podcast manager, and RevenueCat identified by the session's Firebase UID. The profiles, the mode and the
/// gate's records live on a suite; `PodcastManager` reads the active id and the libraries from the standard defaults, so the active id
/// is mirrored there and restored at teardown. Every client is on `ConnectorUltraWire`.
@MainActor
final class ConnectorUltraRig {
    static let email = "listener@example.com"
    enum Role { case gPodder, vault }

    let runID = UUID().uuidString
    let gPodder: ServerProfile
    let vault: ServerProfile
    let suiteName: String
    let defaults: UserDefaults
    let settings: SettingsManager
    let container: ModelContainer
    let manager: PodcastManager
    let appStore = FakeAppStoreClient()
    let rc = RevenueCatSessionFake(identity: "$RCAnonymousID:fixture", productID: "pro_yearly")
    let entitlements: EntitlementStore
    let subscriptions: SubscriptionManager
    let cache: SavedProfileListCache
    let auth = ConnectorUltraAuth()
    private(set) var resolver: UltraAccountResolver!
    private(set) var coordinator: UltraModeCoordinator!
    /// The Firebase user the resolver reads.
    var signedIn: String? = ConnectorUltraRig.email
    /// The profiles the resolver sees; all of them unless a test hides some.
    var resolverSees: (ServerProfile) -> Bool = { _ in true }
    var verdicts = 0
    /// The `isPro` of each verdict filed for the active profile, in order.
    var verdictValues: [Bool] = []
    /// Runs inside each of the connector's confirmation delays, which are otherwise instant.
    var onSleep: (@MainActor () -> Void)?
    /// Every session `applyServerSession` applied, with or without `accountOnly` (its `onAccountTier` fires either way).
    var sessionsApplied = 0
    var firstSyncRuns = 0
    var coordinatorSyncRuns = 0
    /// What happened, in order, each with the profile state at that moment (`event(_:)`).
    private(set) var log: [String] = []
    private let directory: URL
    private let previousActiveProfileID: String?
    private var serviceReplaced = false

    init(test: XCTestCase, active: Role?, channel: BuildChannel = .appStore) throws {
        gPodder = ServerProfile(id: "cu-G-\(runID)", name: "Nextcloud", baseUrl: "https://\(ConnectorUltraWire.ownHost)",
                                username: "me", deviceId: "phone", profileType: .gpodder)
        vault = ServerProfile(id: "cu-V-\(runID)", name: "Vault Mode")
        ConnectorUltraWire.reset()
        previousActiveProfileID = UserDefaults.standard.string(forKey: "activeProfileId")
        suiteName = "SyncSetupConnectorUltraOnlyTests.\(runID)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        settings = SettingsManager(defaults: defaults)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ConnectorUltra-\(runID)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        manager = PodcastManager(modelContext: container.mainContext)
        manager.settingsManager = settings
        entitlements = EntitlementStore(defaults: defaults, appStore: appStore, channel: channel, build: "26.11.0(1)")
        let rc = rc
        subscriptions = SubscriptionManager(configureClient: { _ in rc }, currentFirebaseUID: { ConnectorUltraWire.firebaseUid })
        cache = SavedProfileListCache(defaults: defaults)
        // Registered before anything process-wide is touched (the recorder, the standard defaults), so a throw below still undoes it.
        test.addTeardownBlock { @MainActor [self] in restoreProcessState() }
        URLProtocol.registerClass(ConnectorUltraWire.self)

        let activeProfile: ServerProfile? = switch active {
        case .gPodder: gPodder
        case .vault: vault
        case nil: nil
        }
        defaults.set(try JSONEncoder().encode([activeProfile].compactMap { $0 }), forKey: "serverProfiles")
        settings.activeProfileId = activeProfile?.id
        UserDefaults.standard.set(activeProfile?.id, forKey: "activeProfileId")

        let service = EpisodeActionSyncService(
            modelContext: container.mainContext,
            subscriptionsProvider: { [weak manager] in manager?.subscriptions ?? [] },
            syncClientProvider: { [weak manager] in manager?.currentSyncClient },
            profileIdProvider: { UserDefaults.standard.string(forKey: "activeProfileId") },
            deviceIdProvider: { "phone" },
            profileTypeProvider: { [weak settings] in settings?.activeProfile?.profileType },
            syncStore: manager.syncStore,
            outboxFileURL: directory.appendingPathComponent("outbox.json"))
        manager.testableReplaceEpisodeActionSync(service)
        serviceReplaced = true
        manager.switchActiveProfile(to: activeProfile?.id)

        let cache = cache
        let settings = settings
        let entitlements = entitlements
        let manager = manager
        let subscriptions = subscriptions
        let resolver = UltraAccountResolver(dependencies: UltraAccountResolver.Dependencies(
            activeProfile: { settings.activeProfileId.flatMap { id in cache.profiles.first { $0.id == id } } },
            savedProfiles: { [unowned self] in
                let profiles = cache.profiles
                yourPodsIDsEverSeen.formUnion(profiles.filter { $0.profileType == .yourpodsPro }.map(\.id))
                return profiles.filter(resolverSees)
            },
            ultraOnlyProfileID: { settings.ultraOnlyProfileID },
            setUltraOnlyProfileID: { settings.ultraOnlyProfileID = $0 },
            wiredClient: { [weak manager] in manager?.currentSyncClient },
            signedInEmail: { [unowned self] in signedIn },
            isAccountLocked: { [weak entitlements] in entitlements?.isAccountLocked($0) ?? false },
            makeClient: { YourPodsProClient(baseUrl: $0.baseUrl ?? "", authProvider: StubAuthProvider(),
                                            session: ConnectorUltraWire.urlSession()) }))
        self.resolver = resolver
        entitlements.isPro = { [weak subscriptions] in subscriptions?.isPro ?? false }
        entitlements.profileAccounts = {
            Set(cache.profiles.filter { $0.profileType == .yourpodsPro && !$0.isLocal }.compactMap { $0.username.map(EntitlementStore.accountKey) })
        }
        entitlements.activeAccount = { EntitlementStore.yourPodsAccount(active: settings.activeProfile) }
        entitlements.ultraOnlyAccount = { resolver.ultraOnlyAccount?.email }
        subscriptions.isUltraOnlyAccount = { email in
            resolver.ultraOnlyAccount.map { EntitlementStore.isSameAccount(email, as: $0.email) } ?? false
        }
        subscriptions.onServerVerdict = { [unowned self] isPro, _ in
            verdicts += 1
            verdictValues.append(isPro)
            event("applyServerSession(full)")
        }
        subscriptions.onAccountTier = { [unowned self] tier, isPro, account in
            sessionsApplied += 1
            entitlements.recordAccountTier(tier, isPro: isPro, account: account)
        }
        subscriptions.onSignedIn = { resolver.noteAccountStateChanged() }
        resolver.onChange = { change in
            if change == .mode { entitlements.ultraOnlyModeDidChange() }
        }
        manager.syncAdmission = entitlements
        entitlements.onSyncAccessChanged = { [weak manager] in
            resolver.noteAccountStateChanged()
            guard let manager else { return }
            let result = manager.reconcileSyncAccess(activeProfile: settings.activeProfile) { SyncClientFactory.makeClient(for: $0) }
            if result == .paused { manager.cancelActiveSync() }
        }
        auth.onSignedIn = { [unowned self] email in signedIn = email.lowercased() }
        coordinator = UltraModeCoordinator(dependencies: UltraModeCoordinator.Dependencies(
            accounts: resolver, settings: settings, podcasts: manager, entitlements: entitlements, subscriptions: subscriptions,
            defaults: defaults, makeAuth: { [auth] in auth },
            makeProClient: { [unowned self] profile, auth in
                // The move builds its client for the saved profile: a profile a failed move saves and removes is seen here.
                if profile.profileType == .yourpodsPro { yourPodsIDsEverSeen.insert(profile.id) }
                return YourPodsProClient(baseUrl: profile.baseUrl ?? "", authProvider: auth, session: ConnectorUltraWire.urlSession())
            },
            runSync: { [unowned self] in
                coordinatorSyncRuns += 1
                event("coordinatorSync")
            }))
    }

    private func restoreProcessState() {
        ConnectorUltraWire.setOnRequest(nil)
        URLProtocol.unregisterClass(ConnectorUltraWire.self)
        // Only the rig's own service: before it is in place, the manager's default one writes the app's real files.
        if serviceReplaced { manager.episodeActionSync.replaceActionMap([:]) }
        for profile in saved {
            for prefix in ["subscriptionUrls_", "pendingSubscriptionAdds_", "pendingSubscriptionFetches_",
                           "pendingSubscriptionRemovals_", "lastSubscriptionSync_", "pendingHiddenPushes_",
                           "pendingFavoritePushes_", "lastEpisodeActionSync_", EpisodeActionSyncService.cursorTokenKeyPrefix] {
                UserDefaults.standard.removeObject(forKey: prefix + profile.id)
            }
            try? FileManager.default.removeItem(at: EpisodeActionSyncService.actionMapFileURL(forProfile: profile.id))
            try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: profile.id))
        }
        for id in savedIDsEverSeen.union(yourPodsIDsEverSeen) { KeychainHelper.shared.deletePassword(forProfileId: id) }
        for key in ["subscriptionUrls_", "pendingSubscriptionAdds_"] {
            UserDefaults.standard.removeObject(forKey: key + gPodder.id)
            UserDefaults.standard.removeObject(forKey: key + vault.id)
        }
        if let previousActiveProfileID {
            UserDefaults.standard.set(previousActiveProfileID, forKey: "activeProfileId")
        } else {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
        }
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    /// Every profile id a test saw saved, so a profile the connector removed again still has its Keychain item checked and cleared.
    private var savedIDsEverSeen: Set<String> = []

    /// The YourPods profiles that were saved at some point and are no longer.
    var removedYourPodsIDs: [String] {
        let now = Set(saved.map(\.id))
        return yourPodsIDsEverSeen.filter { !now.contains($0) }.sorted()
    }
    /// Read by `saved`, the resolver's list and the move's client, so a profile saved and removed inside one connector call is seen.
    private var yourPodsIDsEverSeen: Set<String> = []

    // MARK: - The connector

    /// - Parameters:
    ///   - api: the held account's `/auth/session` and proof route; a real client on the recorder when nil.
    ///   - withCoordinator: whether the connector gets the coordinator (nil is today's flow).
    func connector(api: (any YourPodsAccountAPI & UltraAccountAPI)? = nil, withCoordinator: Bool = true) -> SyncSetupConnector {
        var deps = SyncSetupConnector.Dependencies()
        deps.defaults = defaults
        let auth = auth
        deps.makeAuth = { auth }
        deps.makeAccountLink = { auth in
            let client = YourPodsProClient(baseUrl: SyncSetupConnector.yourPodsBaseURL, authProvider: auth,
                                           session: ConnectorUltraWire.urlSession())
            return YourPodsAccountLink(api: api ?? client, client: client, ultra: api ?? client)
        }
        deps.sleep = { [weak self] _ in await self?.onSleep?() }
        return SyncSetupConnector(settings: settings, podcastManager: manager, entitlements: entitlements,
                                  subscriptions: subscriptions,
                                  runFirstSync: { [weak self] in
                                      self?.firstSyncRuns += 1
                                      self?.event("firstSync")
                                  },
                                  ultraMode: withCoordinator ? coordinator : nil,
                                  dependencies: deps)
    }

    // MARK: - World

    var saved: [ServerProfile] {
        let profiles = ServerProfile.loadSaved(from: defaults)
        savedIDsEverSeen.formUnion(profiles.map(\.id))
        yourPodsIDsEverSeen.formUnion(profiles.filter { $0.profileType == .yourpodsPro }.map(\.id))
        return profiles
    }

    /// The saved YourPods profiles on a server.
    var savedYourPods: [ServerProfile] { saved.filter { $0.profileType == .yourpodsPro && !$0.isLocal } }

    /// Saves an inactive YourPods profile of the rig's account, as a profile saved before the connector ran.
    @discardableResult
    func saveTheAccountsProfile(password: String = "earlier") throws -> ServerProfile {
        let profile = ServerProfile(name: "Listener@Example.com", baseUrl: SyncSetupConnector.yourPodsBaseURL,
                                    username: "Listener@Example.com", deviceId: SyncSetupConnector.yourPodsDeviceID,
                                    profileType: .yourpodsPro, proProfileName: SyncSetupConnector.yourPodsDeviceID)
        defaults.set(try JSONEncoder().encode(saved + [profile]), forKey: "serverProfiles")
        _ = KeychainHelper.shared.save(password: password, forProfileId: profile.id)
        _ = saved
        return profile
    }

    func pendingAdds(of profileID: String) -> [String] {
        UserDefaults.standard.stringArray(forKey: "pendingSubscriptionAdds_\(profileID)") ?? []
    }

    /// This device holds a Sync Unlock it can prove to our server (the App Store has it), whether or not the gate has recorded it.
    func deviceHoldsAProof() { appStore.state.withLock { $0.current = [.syncUnlock()] } }

    /// This device holds a purchased Sync Unlock, recorded by the gate.
    func purchaseSyncUnlock() { entitlements.record(.syncUnlock()) }

    /// Wires a gPodder client on the recorder for the active gPodder profile, as a listener syncing with their own server has.
    @discardableResult
    func wireOwnClient() -> GPodderClient {
        let client = GPodderClient(baseUrl: gPodder.baseUrl ?? "", username: "me", password: "pw", deviceId: "phone",
                                   session: ConnectorUltraWire.urlSession())
        manager.setSyncClient(client, deviceId: gPodder.deviceId)
        return client
    }

    func setLibrary(_ urls: [String], of profileID: String) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(Set(urls)), forKey: "subscriptionUrls_\(profileID)")
    }

    /// Lets RevenueCat sell Ultra and show it once bought, as `SyncSetupConnectorTests.test_buyUltra_records_andUpgradesTheSession`
    /// scripts it.
    func scriptAnUltraPurchase() async {
        rc.setOfferings(RevenueCatSessionFake.offeringsWithUltra())
        let info = RevenueCatCallGate()
        await info.release()
        rc.holdInfo(info, fails: true)
        rc.setSnapshot(RevenueCatSessionFake.info(isPro: true, ultra: true, originalID: ConnectorUltraWire.firebaseUid))
    }

    /// Appends `name` with the profile state at that moment: how many YourPods profiles are saved and which kind is active.
    func event(_ name: String) {
        let profiles = ServerProfile.loadSaved(from: defaults)
        let yourPods = profiles.filter { $0.profileType == .yourpodsPro && !$0.isLocal }.count
        let active = profiles.first { $0.id == settings.activeProfileId }
        let kind = active.map { $0.isLocal ? "vault" : ($0.profileType == .yourpodsPro ? "yourPods" : "gPodder") } ?? "none"
        log.append("\(name) [saved \(yourPods), active \(kind)]")
    }
}

/// A sign-in made for Ultra beside the listener's own sync applies no Pro verdict and sends
/// no Sync Unlock proof before the listener has chosen, and the two connect targets "keep my sync" (`.ultraOnly`) and "move my library"
/// (`.moveLibrary`). With no coordinator, every path is today's (`SyncSetupConnectorTests`).
@MainActor
final class SyncSetupConnectorUltraOnlyTests: XCTestCase {

    private struct UnexpectedOutcome: Error {}

    private func signIn(_ connector: SyncSetupConnector, plan: SetupPlan?) async throws -> AccountSession {
        let intent: AccountIntent = switch plan {
        case .ultra: .createForUltra
        case .pro: .createForPro
        case nil: .signIn
        }
        switch await connector.signIn(intent, email: ConnectorUltraRig.email, password: "pw", plan: plan) {
        case .ready(let account), .needsUnlockOrPro(let account): return account
        case let other:
            XCTFail("sign-in did not hold the account: \(other)")
            throw UnexpectedOutcome()
        }
    }

    // MARK: - The deferred sign-in

    func test_signIn_deferral_table() async throws {
        let rows: [(name: String, coordinator: Bool, active: ConnectorUltraRig.Role?, plan: SetupPlan?, ultra: Bool,
                    accountOnly: Bool, proofSent: Bool, verdicts: Int)] = [
            ("Ultra plan beside gPodder", true, .gPodder, .ultra, false, true, false, 0),
            ("session says Ultra beside gPodder", true, .gPodder, nil, true, true, false, 0),
            ("Ultra plan beside Vault", true, .vault, .ultra, false, true, false, 0),
            ("no plan, no Ultra: today's path", true, .gPodder, nil, false, false, true, 1),
            ("Pro plan: today's path", true, .gPodder, .pro, false, false, true, 1),
            ("onboarding, no active profile: today's path", true, nil, .ultra, true, false, true, 1),
            ("no coordinator: today's path", false, .gPodder, .ultra, true, false, true, 1),
        ]
        for row in rows {
            let rig = try ConnectorUltraRig(test: self, active: row.active)
            rig.deviceHoldsAProof()
            let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pending", ultra: row.ultra)])
            let connector = rig.connector(api: api, withCoordinator: row.coordinator)

            let account = try await signIn(connector, plan: row.plan)

            XCTAssertEqual(rig.verdicts, row.verdicts, "\(row.name): onServerVerdict fired")
            XCTAssertEqual(api.proofCalls, row.proofSent ? 1 : 0, "\(row.name): proof sent")
            XCTAssertEqual(account.tier, row.proofSent ? "sync" : "pending", "\(row.name): the tier the connector holds")
            XCTAssertEqual(rig.sessionsApplied, 1, "\(row.name): the session was applied either way")
            await rig.subscriptions.waitForPendingIdentityTransitionForTesting()
            XCTAssertTrue(rig.rc.callLog.contains("logIn(\(ConnectorUltraWire.firebaseUid))"), "\(row.name): RevenueCat identified")
            XCTAssertTrue(rig.saved.allSatisfy { $0.profileType != .yourpodsPro }, "\(row.name): sign-in saves no profile")
            XCTAssertEqual(rig.auth.signOutCalls, 0, "\(row.name): nothing signed out")
            XCTAssertEqual(rig.verdicts == 0, row.accountOnly, "\(row.name): applied for the account only, no verdict for the active profile")
        }
    }

    // MARK: - Keep my sync (.ultraOnly)

    /// The world of "Keep my sync": gPodder active with a purchased Sync Unlock and its own client wired, the account signed in for
    /// Ultra (its session says Ultra).
    private func keptWorld() async throws -> (rig: ConnectorUltraRig, connector: SyncSetupConnector, api: ScriptedAccountAPI,
                                               account: AccountSession, own: GPodderClient) {
        let rig = try ConnectorUltraRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        let own = rig.wireOwnClient()
        let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)])
        let connector = rig.connector(api: api)
        let account = try await signIn(connector, plan: .ultra)
        XCTAssertNotNil(connector.ultraChoiceOffer(for: account), "precondition: the choice is offered")
        return (rig, connector, api, account, own)
    }

    func test_connect_ultraOnly_savesOneInactiveProfile_setsTheMode_andNeverSyncs() async throws {
        let (rig, connector, api, account, own) = try await keptWorld()
        ConnectorUltraWire.reset()

        try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: false))

        let saved = rig.saved
        XCTAssertEqual(saved.filter { $0.profileType == .yourpodsPro }.count, 1, "one YourPods profile")
        let yourPods = try XCTUnwrap(rig.savedYourPods.first)
        XCTAssertEqual(yourPods.baseUrl, SyncSetupConnector.yourPodsBaseURL, "built as .newProfile builds it")
        XCTAssertEqual(yourPods.deviceId, SyncSetupConnector.yourPodsDeviceID)
        XCTAssertEqual(KeychainHelper.shared.password(forProfileId: yourPods.id), "pw", "its password is in the Keychain")
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id, "nothing activated")
        XCTAssertTrue((rig.manager.currentSyncClient as AnyObject?) === own, "the gPodder sync keeps its own client")
        XCTAssertEqual(rig.firstSyncRuns, 0, "no first sync")
        XCTAssertEqual(rig.coordinatorSyncRuns, 0, "and no sync of the coordinator's")
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, yourPods.id, "the mode names it")
        XCTAssertNotNil(rig.resolver.ultraOnlyAccount, "and is in effect")
        XCTAssertEqual(rig.auth.signOutCalls, 0)
        XCTAssertEqual(api.proofCalls, 0, "no proof")
        XCTAssertEqual(rig.verdicts, 0, "no Pro verdict for the active profile")
        XCTAssertEqual(ConnectorUltraWire.ours, ["POST /auth/session"], "the coordinator's session check only")
        do {
            try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: false))
            XCTFail("the account is no longer held")
        } catch {
            XCTAssertEqual(error as? SyncSetupConnectorError, .signInAgain)
        }
        await connector.discardHeldAccount()
        XCTAssertEqual(rig.auth.signOutCalls, 0, "dropped without signing out: the Ultra-only profile uses the session")
    }

    /// "Keep" that would lock a working gPodder sync: no purchased Sync Unlock, and the account's own Pro session is what reads it
    /// unlocked today (a leftover session). Refused before anything is saved unless the listener confirmed
    /// with the warning on screen.
    func test_connect_ultraOnly_thatWouldLockAWorkingSync_isRefusedUnlessAcknowledged() async throws {
        let rig = try ConnectorUltraRig(test: self, active: .gPodder)
        let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)])
        let connector = rig.connector(api: api)
        let account = try await signIn(connector, plan: .ultra)
        XCTAssertEqual(rig.entitlements.status(assumingUltraOnly: ConnectorUltraRig.email), .locked,
                       "precondition: with the mode set the gPodder sync would be locked")
        XCTAssertEqual(connector.ultraChoiceOffer(for: account)?.keepNeedsSyncUnlock, true, "precondition: the warning is shown")
        ConnectorUltraWire.reset()

        do {
            try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: false))
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? UltraModeCoordinator.Failure, .needsSyncUnlockAcknowledged)
        }
        XCTAssertEqual(rig.savedYourPods, [], "nothing saved")
        XCTAssertNil(rig.settings.ultraOnlyProfileID, "the mode absent")
        XCTAssertEqual(rig.auth.signOutCalls, 0)
        XCTAssertEqual(ConnectorUltraWire.requests, [], "nothing sent")

        try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: true))
        XCTAssertEqual(rig.savedYourPods.count, 1, "the account was still held: one profile saved")
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.savedYourPods.first?.id, "the mode set")
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id)
    }

    /// A refusal the policy cannot see, made by the coordinator after the save (here the resolver does not see the new profile, so
    /// `setUltraOnly` refuses): the profile this call saved goes again, with its Keychain item, and the account stays held. A profile
    /// that was saved before the call is never removed.
    func test_connect_ultraOnly_whenTheCoordinatorRefusesAfterTheSave_removesOnlyTheProfileItSaved() async throws {
        for preSaved in [false, true] {
            let name = preSaved ? "a profile saved before" : "a profile saved by this call"
            let (rig, connector, _, account, _) = try await keptWorld()
            var before: ServerProfile?
            if preSaved {
                let profile = ServerProfile(name: "Listener@Example.com", baseUrl: SyncSetupConnector.yourPodsBaseURL,
                                            username: "Listener@Example.com", deviceId: SyncSetupConnector.yourPodsDeviceID,
                                            profileType: .yourpodsPro, proProfileName: SyncSetupConnector.yourPodsDeviceID)
                rig.defaults.set(try JSONEncoder().encode(rig.saved + [profile]), forKey: "serverProfiles")
                _ = KeychainHelper.shared.save(password: "earlier", forProfileId: profile.id)
                before = profile
            }
            rig.resolverSees = { $0.profileType != .yourpodsPro }

            do {
                try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: false))
                XCTFail("\(name): expected the coordinator's refusal")
            } catch {
                XCTAssertEqual(error as? UltraModeCoordinator.Failure, .refused(.noSuchProfile), name)
            }
            XCTAssertEqual(rig.savedYourPods, before.map { [$0] } ?? [], "\(name): only a profile this call saved is removed")
            if let before {
                XCTAssertEqual(KeychainHelper.shared.password(forProfileId: before.id), "earlier", "\(name): its password stays")
            } else {
                let removed = try XCTUnwrap(rig.removedYourPodsIDs.first, "\(name): a profile was saved and removed")
                XCTAssertNil(KeychainHelper.shared.password(forProfileId: removed), "\(name): its password went with it")
            }
            XCTAssertNil(rig.settings.ultraOnlyProfileID, "\(name): the mode absent")
            XCTAssertEqual(rig.auth.signOutCalls, 0, name)
            rig.resolverSees = { _ in true }
            try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: false))
            XCTAssertEqual(rig.savedYourPods.count, 1, "\(name): still held, and kept on the next try")
        }
    }

    /// While another call of the coordinator runs, "Keep" does nothing: it saves nothing, changes nothing, and says the coordinator is
    /// busy, which the screen shows as nothing.
    func test_connect_ultraOnly_whileACoordinatorCallRuns_isBusy_andChangesNothing() async throws {
        let (rig, connector, _, account, _) = try await keptWorld()
        let earlier = ServerProfile(name: "Listener@Example.com", baseUrl: SyncSetupConnector.yourPodsBaseURL,
                                    username: "Listener@Example.com", deviceId: SyncSetupConnector.yourPodsDeviceID,
                                    profileType: .yourpodsPro, proProfileName: SyncSetupConnector.yourPodsDeviceID)
        rig.defaults.set(try JSONEncoder().encode(rig.saved + [earlier]), forKey: "serverProfiles")
        let entered = expectation(description: "the coordinator's session check is in flight")
        ConnectorUltraWire.hold(path: "/auth/session", entered: entered)
        let running = Task { try await rig.coordinator.keep(profileID: earlier.id, acknowledgedSyncUnlock: false) }
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertTrue(rig.coordinator.isWorking, "precondition: a coordinator call runs")
        rig.settings.ultraOnlyProfileID = nil   // as if that call had not set it yet: the connector must not set it either

        do {
            try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: false))
            XCTFail("expected busy")
        } catch {
            XCTAssertEqual(error as? UltraModeCoordinator.Failure, .busy)
        }
        XCTAssertEqual(rig.savedYourPods, [earlier], "no second profile")
        XCTAssertNil(rig.settings.ultraOnlyProfileID, "the mode untouched")
        ConnectorUltraWire.release()
        _ = try? await running.value
        try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: false))
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, earlier.id, "still held: the next tap keeps, with the profile already saved")
        XCTAssertEqual(rig.savedYourPods, [earlier])
    }

    /// No choice applies (no active profile, or no coordinator): "Keep" saves nothing and connects nothing. It never falls through to
    /// today's `.newProfile`, which would activate the account and sync with it: the opposite of what was asked.
    func test_connect_ultraOnly_whereNoChoiceApplies_savesNothing_andActivatesNothing() async throws {
        let rows: [(name: String, coordinator: Bool, active: ConnectorUltraRig.Role?, expected: any Error)] = [
            ("no active profile", true, nil, UltraModeCoordinator.Failure.notNeeded),
            ("no coordinator", false, .gPodder, SyncSetupConnectorError.signInAgain),
        ]
        for row in rows {
            let rig = try ConnectorUltraRig(test: self, active: row.active)
            rig.purchaseSyncUnlock()
            let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)])
            let connector = rig.connector(api: api, withCoordinator: row.coordinator)
            let account = try await signIn(connector, plan: .ultra)
            do {
                try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: true))
                XCTFail("\(row.name): expected a refusal")
            } catch {
                XCTAssertEqual(error.localizedDescription, row.expected.localizedDescription, row.name)
                XCTAssertEqual(String(describing: error), String(describing: row.expected), row.name)
            }
            XCTAssertEqual(rig.savedYourPods, [], "\(row.name): nothing saved")
            XCTAssertEqual(rig.settings.activeProfileId, row.active == nil ? nil : rig.gPodder.id, "\(row.name): nothing activated")
            XCTAssertNil(rig.settings.ultraOnlyProfileID, row.name)
            XCTAssertEqual(rig.firstSyncRuns, 0, row.name)
        }
    }

    /// The excluded combination: the active gPodder profile is on the YourPods server itself, so only "Move" is offered.
    /// "Keep" is refused before anything is saved.
    func test_connect_ultraOnly_besideAGPodderProfileOnOurOwnServer_isRefused_andSavesNothing() async throws {
        let rig = try ConnectorUltraRig(test: self, active: .gPodder)
        let ours = ServerProfile(id: "cu-O-\(rig.runID)", name: "YourPods gPodder", baseUrl: "\(SyncSetupConnector.yourPodsBaseURL)/api/2",
                                 username: "me", deviceId: "phone", profileType: .gpodder)
        rig.defaults.set(try JSONEncoder().encode(rig.saved + [ours]), forKey: "serverProfiles")
        rig.settings.activeProfileId = ours.id
        rig.purchaseSyncUnlock()
        let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)])
        let connector = rig.connector(api: api)
        let account = try await signIn(connector, plan: .ultra)
        XCTAssertEqual(connector.ultraChoiceOffer(for: account)?.keepAllowed, false, "precondition: only Move is offered")

        do {
            try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: true))
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? UltraModeCoordinator.Failure, .refused(.activeSyncIsOnTheSameServer))
        }
        XCTAssertEqual(rig.savedYourPods, [], "nothing saved")
        XCTAssertNil(rig.settings.ultraOnlyProfileID)
        XCTAssertEqual(rig.settings.activeProfileId, ours.id)
    }

    // MARK: - Move my library (.moveLibrary)

    private static let feeds = ["https://feeds.connector-ultra.invalid/one.xml", "https://feeds.connector-ultra.invalid/two.xml"]

    /// gPodder active with a library, a purchased Sync Unlock and its own client wired; the account signed in for Ultra.
    private func moveWorld(session: ProSessionResponse? = nil) async throws
        -> (rig: ConnectorUltraRig, connector: SyncSetupConnector, api: ScriptedAccountAPI, account: AccountSession) {
        let rig = try ConnectorUltraRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        try rig.setLibrary(Self.feeds, of: rig.gPodder.id)
        rig.wireOwnClient()
        let api = ScriptedAccountAPI(sessions: [try session ?? ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)])
        let connector = rig.connector(api: api)
        let account = try await signIn(connector, plan: .ultra)
        return (rig, connector, api, account)
    }

    /// A failed upload moves nothing, and leaves nothing this call saved: the profile and its Keychain item go
    /// again, no pending adds are left under it (a failed move files none), the mode stays absent, and the account
    /// stays held and signed in. The error reaches the screen. "Keep" then saves one profile.
    func test_connect_moveLibrary_whenTheUploadFails_removesWhatItSaved_andKeepsTheAccountHeld() async throws {
        let (rig, connector, _, account) = try await moveWorld()
        ConnectorUltraWire.reset(addStatus: 500)

        do {
            try await connector.connectAccount(account, target: .moveLibrary)
            XCTFail("expected the upload to fail")
        } catch {
            guard case .upload = error as? UltraModeCoordinator.Failure else { return XCTFail("expected .upload, got \(error)") }
            XCTAssertFalse(error.localizedDescription.isEmpty, "the screen can show it")
        }
        XCTAssertTrue(ConnectorUltraWire.ours.contains("POST /api/yourpods/subscriptions/add"), "control: the upload was tried")
        XCTAssertEqual(rig.savedYourPods, [], "the profile this call saved is gone")
        let removed = try XCTUnwrap(rig.removedYourPodsIDs.first, "control: a profile was saved, then removed")
        XCTAssertNil(KeychainHelper.shared.password(forProfileId: removed), "with its Keychain item")
        XCTAssertEqual(rig.pendingAdds(of: removed), [], "and no pending adds are left under it")
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id)
        XCTAssertNil(rig.settings.ultraOnlyProfileID, "the mode absent")
        XCTAssertEqual(rig.auth.signOutCalls, 0)
        XCTAssertEqual(rig.firstSyncRuns + rig.coordinatorSyncRuns, 0, "nothing synced")

        ConnectorUltraWire.reset()
        try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: false))
        XCTAssertEqual(rig.savedYourPods.count, 1, "the account was still held: Keep saves one profile")
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.savedYourPods.first?.id)
    }

    /// A profile of the account that was saved before the call is never removed by a failed move.
    func test_connect_moveLibrary_whenTheUploadFails_keepsAProfileSavedBeforeIt() async throws {
        let (rig, connector, _, account) = try await moveWorld()
        let earlier = try rig.saveTheAccountsProfile()
        ConnectorUltraWire.reset(addStatus: 500)

        do {
            try await connector.connectAccount(account, target: .moveLibrary)
            XCTFail("expected the upload to fail")
        } catch {
            guard case .upload = error as? UltraModeCoordinator.Failure else { return XCTFail("expected .upload, got \(error)") }
        }
        XCTAssertTrue(ConnectorUltraWire.ours.contains("POST /api/yourpods/subscriptions/add"), "control: the upload was tried")
        XCTAssertEqual(rig.savedYourPods, [earlier])
        XCTAssertEqual(KeychainHelper.shared.password(forProfileId: earlier.id), "earlier")
    }

    /// A move with no active profile fails before anything is sent, and leaves no orphaned profile behind.
    func test_connect_moveLibrary_withNoActiveProfile_leavesNoProfileBehind() async throws {
        let rig = try ConnectorUltraRig(test: self, active: nil)
        rig.purchaseSyncUnlock()
        let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)])
        let connector = rig.connector(api: api)
        let account = try await signIn(connector, plan: .ultra)

        do {
            try await connector.connectAccount(account, target: .moveLibrary)
            XCTFail("expected the move to be refused")
        } catch {
            XCTAssertEqual(error as? UltraModeCoordinator.Failure, .profileNotFound)
        }
        XCTAssertEqual(rig.savedYourPods, [], "no orphan")
        XCTAssertFalse(rig.removedYourPodsIDs.isEmpty, "control: one was saved for the move")
    }

    /// An Ultra-only account does not include Sync Unlock. A failed move, or a deferred sign-in the listener walked away from,
    /// leaves no recorded verdict that unlocks sync: the gPodder profile's status is what it was before the sign-in, and stays so even
    /// once a profile of that account is saved later (the verdict was forgotten, not merely uncounted).
    func test_aFailedMoveOrAnAbandonedSignIn_leavesNoVerdictThatUnlocksSync() async throws {
        for row in ["a failed move", "an abandoned sign-in"] {
            let rig = try ConnectorUltraRig(test: self, active: .gPodder)
            try rig.setLibrary(Self.feeds, of: rig.gPodder.id)
            let before = rig.entitlements.status
            XCTAssertEqual(before, .locked, "\(row): precondition: no purchased unlock")
            // A Sync-tier account (isPro false, so no Pro arm): its own verdict is the only thing that could unlock sync.
            let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "sync", ultra: true)])
            let connector = rig.connector(api: api)
            let account = try await signIn(connector, plan: .ultra)
            if row == "a failed move" {
                ConnectorUltraWire.reset(addStatus: 500)
                try? await connector.connectAccount(account, target: .moveLibrary)
                XCTAssertFalse(rig.removedYourPodsIDs.isEmpty, "\(row): control: the move saved a profile")
            } else {
                await connector.discardHeldAccount()
            }

            XCTAssertEqual(rig.entitlements.status, before, row)
            try rig.saveTheAccountsProfile()
            XCTAssertEqual(rig.entitlements.status, before, "\(row): no stale verdict counts once a profile of the account is saved")
        }
    }

    /// The listener walks away while the move uploads: the account is no longer held when the move fails. The rollback still forgets
    /// the deferred sign-in's verdict along with the profile it saved, and, with no profile left using the account, signs it out as an
    /// abandoned account is signed out: a Pro-entitled account's verdict (`serverIsPro`) unlocks nothing afterwards.
    func test_aMoveThatFailsAfterTheListenerLeft_stillLeavesNoVerdictThatUnlocksSync() async throws {
        let rows = [("a Sync-tier account", try ScriptedAccountAPI.session(tier: "sync", ultra: true)),
                    ("a Pro-entitled account", try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true))]
        for (row, session) in rows {
            let rig = try ConnectorUltraRig(test: self, active: .gPodder)
            try rig.setLibrary(Self.feeds, of: rig.gPodder.id)
            let before = rig.entitlements.status
            XCTAssertEqual(before, .locked, "\(row): precondition: no purchased unlock")
            let api = ScriptedAccountAPI(sessions: [session])
            let connector = rig.connector(api: api)
            let account = try await signIn(connector, plan: .ultra)
            ConnectorUltraWire.reset(addStatus: 500)
            let entered = expectation(description: "\(row): the upload started")
            ConnectorUltraWire.hold(path: "/api/yourpods/subscriptions/add", entered: entered)
            let move = Task { try await connector.connectAccount(account, target: .moveLibrary) }
            await fulfillment(of: [entered], timeout: 5)
            await connector.discardHeldAccount()
            XCTAssertEqual(rig.auth.signOutCalls, 0, "\(row): precondition: the just-saved profile kept the account signed in")
            ConnectorUltraWire.release()
            _ = try? await move.value

            XCTAssertEqual(rig.savedYourPods, [], "\(row): control: the move's profile went again")
            XCTAssertFalse(rig.removedYourPodsIDs.isEmpty, "\(row): control: the move saved one")
            XCTAssertEqual(rig.auth.signOutCalls, 1, "\(row): no profile uses the account any more: signed out")
            XCTAssertEqual(rig.entitlements.status, before, "\(row): not includedWithPro, not includedWithAccount")
            try rig.saveTheAccountsProfile()
            XCTAssertEqual(rig.entitlements.status, before, "\(row): no stale verdict counts once a profile of the account is saved")
        }
    }

    /// The rollback signs out only the moved account's own session. With another account signed in to Firebase
    /// by the time the move fails, nothing is signed out (the same walk-away as above, which signs out the account's own session).
    func test_aMoveThatFailsAfterTheListenerLeft_withAnotherAccountSignedInNow_signsNothingOut() async throws {
        let rig = try ConnectorUltraRig(test: self, active: .gPodder)
        try rig.setLibrary(Self.feeds, of: rig.gPodder.id)
        let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)])
        let connector = rig.connector(api: api)
        let account = try await signIn(connector, plan: .ultra)
        ConnectorUltraWire.reset(addStatus: 500)
        let entered = expectation(description: "the upload started")
        ConnectorUltraWire.hold(path: "/api/yourpods/subscriptions/add", entered: entered)
        let move = Task { try await connector.connectAccount(account, target: .moveLibrary) }
        await fulfillment(of: [entered], timeout: 5)
        await connector.discardHeldAccount()
        rig.auth.becomeSignedIn(as: "someone-else@example.com")
        ConnectorUltraWire.release()
        _ = try? await move.value

        XCTAssertEqual(rig.savedYourPods, [], "control: the move's profile went again")
        XCTAssertFalse(rig.removedYourPodsIDs.isEmpty, "control: the move saved one")
        XCTAssertEqual(rig.auth.signOutCalls, 0, "another account's session is not signed out")
        XCTAssertFalse(rig.rc.callLog.contains("logOut"), "nor RevenueCat")
    }

    /// The same walk-away with the account's profile saved before the move: that profile still uses the account, so nothing is signed
    /// out and the profile stays.
    func test_aMoveThatFailsAfterTheListenerLeft_withTheAccountsProfileSavedBefore_signsNothingOut() async throws {
        let rig = try ConnectorUltraRig(test: self, active: .gPodder)
        try rig.setLibrary(Self.feeds, of: rig.gPodder.id)
        let earlier = try rig.saveTheAccountsProfile()
        let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)])
        let connector = rig.connector(api: api)
        let account = try await signIn(connector, plan: .ultra)
        ConnectorUltraWire.reset(addStatus: 500)
        let entered = expectation(description: "the upload started")
        ConnectorUltraWire.hold(path: "/api/yourpods/subscriptions/add", entered: entered)
        let move = Task { try await connector.connectAccount(account, target: .moveLibrary) }
        await fulfillment(of: [entered], timeout: 5)
        await connector.discardHeldAccount()
        ConnectorUltraWire.release()
        _ = try? await move.value

        XCTAssertTrue(ConnectorUltraWire.ours.contains("POST /api/yourpods/subscriptions/add"), "control: the upload was tried")
        XCTAssertEqual(rig.savedYourPods, [earlier], "the profile saved before stays")
        XCTAssertEqual(KeychainHelper.shared.password(forProfileId: earlier.id), "earlier")
        XCTAssertEqual(rig.auth.signOutCalls, 0, "it still uses the account: nothing signed out")
    }

    /// A move that switched has already applied the session, sent any proof and run one sync (the coordinator). The connector
    /// drops the held account without signing out and runs no first sync of its own, even after a purchase in this flow.
    func test_connect_moveLibrary_thatSwitches_runsExactlyOneSync_andDropsTheAccountWithoutSigningOut() async throws {
        let (rig, connector, _, held) = try await moveWorld(session: try ScriptedAccountAPI.session(tier: "pending"))
        await rig.scriptAnUltraPurchase()
        guard case .purchased(let account) = await connector.buyUltra(held) else { return XCTFail("precondition: Ultra was bought") }
        ConnectorUltraWire.reset()

        try await connector.connectAccount(account, target: .moveLibrary)
        await connector.waitForHeldFirstSyncForTesting()

        let yourPods = try XCTUnwrap(rig.savedYourPods.first)
        XCTAssertEqual(rig.savedYourPods.count, 1)
        XCTAssertEqual(rig.settings.activeProfileId, yourPods.id, "the YourPods profile syncs now")
        XCTAssertNil(rig.settings.ultraOnlyProfileID, "the mode absent")
        XCTAssertEqual(rig.coordinatorSyncRuns, 1, "the coordinator's one sync")
        XCTAssertEqual(rig.firstSyncRuns, 0, "and none of the connector's")
        XCTAssertEqual(rig.auth.signOutCalls, 0)
        do {
            try await connector.connectAccount(account, target: .moveLibrary)
            XCTFail("the account is no longer held")
        } catch {
            XCTAssertEqual(error as? SyncSetupConnectorError, .signInAgain)
        }
        await connector.discardHeldAccount()
        XCTAssertEqual(rig.auth.signOutCalls, 0, "its profile is the live sync profile: never signed out")
        XCTAssertEqual(rig.coordinatorSyncRuns + rig.firstSyncRuns, 1, "exactly one sync in all")
    }

    /// The coordinator's "sign in again" (Firebase is not this account's) is the connector's own sign-in-again error, with nothing
    /// left saved and the mode absent.
    func test_connect_moveLibrary_whenTheSessionIsAnotherAccounts_isTheConnectorsSignInAgain() async throws {
        let (rig, connector, _, account) = try await moveWorld()
        rig.signedIn = "someone-else@example.com"

        do {
            try await connector.connectAccount(account, target: .moveLibrary)
            XCTFail("expected sign in again")
        } catch {
            XCTAssertEqual(error as? SyncSetupConnectorError, .signInAgain)
        }
        XCTAssertEqual(rig.savedYourPods, [])
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id)
        XCTAssertNil(rig.settings.ultraOnlyProfileID)
    }

    // MARK: - Settling a deferred sign-in (.newProfile, .promote)

    /// The listener signed in for Ultra beside their own sync, then chose Start with Sync or Pro on the card (`.newProfile`) or
    /// "Move" from Vault (`.promote`): the deferral settles first, the session in full and then the proof for the pending account,
    /// before anything is saved; then today's lines.
    func test_connect_newProfile_afterADeferredSignIn_settlesTheVerdictAndTheProofFirst() async throws {
        let rows: [(name: String, active: ConnectorUltraRig.Role, target: (ConnectorUltraRig) -> ConnectTarget, before: String)] = [
            ("Start with Sync beside gPodder", .gPodder, { _ in .newProfile }, "gPodder"),
            ("Move from Vault", .vault, { .promote(vaultProfileID: $0.vault.id) }, "vault"),
        ]
        for row in rows {
            let rig = try ConnectorUltraRig(test: self, active: row.active)
            rig.deviceHoldsAProof()
            if row.active == .vault { try rig.setLibrary(Self.feeds, of: rig.vault.id) }
            let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pending")])
            let connector = rig.connector(api: api)
            let account = try await signIn(connector, plan: .ultra)
            XCTAssertEqual([rig.verdicts, api.proofCalls], [0, 0], "\(row.name): precondition: the sign-in was deferred")
            api.onCall { [unowned rig] call in if call == "submitSyncUnlockProof" { rig.event(call) } }

            try await connector.connectAccount(account, target: row.target(rig))

            XCTAssertEqual(rig.log, ["applyServerSession(full) [saved 0, active \(row.before)]",
                                     "submitSyncUnlockProof [saved 0, active \(row.before)]",
                                     "firstSync [saved 1, active yourPods]"], row.name)
            XCTAssertFalse(rig.entitlements.isAccountLocked(ConnectorUltraRig.email), "\(row.name): the proof's answer is on record")
        }
    }

    /// The card's own path for a pending account: Start with Sync sends the held proof first (`sendHeldProof`), then connects. The
    /// deferral settles before that proof, so the proof's unlocked answer is the last word and the connect is not paused by the sign-in's
    /// older pending answer.
    func test_connect_afterTheHeldProof_ofADeferredSignIn_isUnlocked_andSendsTheProofOnce() async throws {
        let rows: [(name: String, active: ConnectorUltraRig.Role, target: (ConnectorUltraRig) -> ConnectTarget)] = [
            ("Start with Sync beside gPodder", .gPodder, { _ in .newProfile }),
            ("Move from Vault", .vault, { .promote(vaultProfileID: $0.vault.id) }),
        ]
        for row in rows {
            let rig = try ConnectorUltraRig(test: self, active: row.active)
            rig.deviceHoldsAProof()
            if row.active == .vault { try rig.setLibrary(Self.feeds, of: rig.vault.id) }
            let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pending")])
            let connector = rig.connector(api: api)
            let held = try await signIn(connector, plan: .ultra)
            XCTAssertEqual([rig.verdicts, api.proofCalls], [0, 0], "\(row.name): precondition: the sign-in was deferred")

            guard case .ready(let account) = await connector.sendHeldProof(held) else {
                XCTFail("\(row.name): expected the held proof to unlock the account")
                continue
            }
            try await connector.connectAccount(account, target: row.target(rig))

            XCTAssertEqual(api.proofCalls, 1, "\(row.name): one proof")
            XCTAssertEqual(rig.verdicts, 1, "\(row.name): the session applied in full once")
            XCTAssertFalse(rig.entitlements.isAccountLocked(ConnectorUltraRig.email), "\(row.name): the proof's answer stands")
            XCTAssertFalse(rig.manager.isSyncPaused, "\(row.name): the YourPods client is wired, not paused")
            XCTAssertEqual(rig.firstSyncRuns, 1, "\(row.name): the first sync ran")
        }
    }

    /// After an Ultra purchase in this flow, the settle never files the sign-in's pre-purchase pending answer: it asks for a fresh
    /// one, so a paid account is never recorded locked.
    func test_connect_newProfile_afterAPurchase_settlesWithAFreshAnswer_notThePrePurchaseOne() async throws {
        let rig = try ConnectorUltraRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        await rig.scriptAnUltraPurchase()
        let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pending"),
                                                try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)])
        let connector = rig.connector(api: api)
        let held = try await signIn(connector, plan: .ultra)
        guard case .purchased(let account) = await connector.buyUltra(held) else { return XCTFail("precondition: Ultra was bought") }

        try await connector.connectAccount(account, target: .newProfile)

        XCTAssertEqual(rig.verdictValues.first, true, "the first verdict filed is the fresh pro answer, never the pending one")
        XCTAssertFalse(rig.entitlements.isAccountLocked(ConnectorUltraRig.email))
        XCTAssertFalse(rig.manager.isSyncPaused)
    }

    /// Ultra bought, then a failed move, then Start with Sync. The move's rollback pruned the purchase's verdict with its profile, so
    /// the settle's fresh answer decides: a pro answer is filed, and a still-pending one inside the purchase window files nothing.
    /// Either way one YourPods profile is saved and active, the account is not locked and the sync is not paused.
    func test_connect_newProfile_afterAPurchaseAndAFailedMove_endsWithOneActiveProfile_notLocked() async throws {
        let rows = [("a pro answer", try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)),
                    ("a still-pending answer", try ScriptedAccountAPI.session(tier: "pending"))]
        for (row, fresh) in rows {
            let rig = try ConnectorUltraRig(test: self, active: .gPodder)
            rig.purchaseSyncUnlock()
            try rig.setLibrary(Self.feeds, of: rig.gPodder.id)
            _ = rig.wireOwnClient()
            await rig.scriptAnUltraPurchase()
            let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pending"), fresh])
            let connector = rig.connector(api: api)
            let held = try await signIn(connector, plan: .ultra)
            guard case .purchased(let account) = await connector.buyUltra(held) else {
                return XCTFail("\(row): precondition: Ultra was bought")
            }
            ConnectorUltraWire.reset(addStatus: 500)
            try? await connector.connectAccount(account, target: .moveLibrary)
            XCTAssertTrue(ConnectorUltraWire.ours.contains("POST /api/yourpods/subscriptions/add"), "\(row): control: the upload was tried")
            XCTAssertEqual(rig.savedYourPods, [], "\(row): precondition: the move failed and took its profile back")
            ConnectorUltraWire.reset()

            try await connector.connectAccount(account, target: .newProfile)

            XCTAssertEqual(rig.savedYourPods.count, 1, row)
            XCTAssertEqual(rig.settings.activeProfileId, rig.savedYourPods.first?.id, "\(row): it syncs now")
            XCTAssertFalse(rig.entitlements.isAccountLocked(ConnectorUltraRig.email), row)
            XCTAssertFalse(rig.manager.isSyncPaused, row)
            await connector.waitForHeldFirstSyncForTesting()
        }
    }

    // MARK: - A saved profile of the account

    /// After "Keep", the same account signs in again and chooses Start with Sync: that is the choice to sync with YourPods, so the
    /// saved profile receives the library through the coordinator's move. Never a second YourPods profile, never activated directly.
    func test_connect_newProfile_withTheAccountsProfileSaved_movesTheLibraryIntoIt() async throws {
        let (rig, connector, _, account, _) = try await keptWorld()
        try rig.setLibrary(Self.feeds, of: rig.gPodder.id)
        try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: false))
        let kept = try XCTUnwrap(rig.savedYourPods.first)
        guard case .ready(let again) = await connector.signIn(.signIn, email: ConnectorUltraRig.email, password: "pw", plan: nil) else {
            return XCTFail("expected the same account to sign in again")
        }
        ConnectorUltraWire.reset()

        try await connector.connectAccount(again, target: .newProfile)

        XCTAssertEqual(rig.savedYourPods, [kept], "exactly one YourPods profile, the one Keep saved")
        XCTAssertEqual(rig.settings.activeProfileId, kept.id, "it syncs now")
        XCTAssertNil(rig.settings.ultraOnlyProfileID, "the mode cleared")
        XCTAssertEqual(ConnectorUltraWire.ours.filter { $0 == "POST /api/yourpods/subscriptions/add" }.count, 1, "the move ran once")
        XCTAssertEqual(rig.coordinatorSyncRuns, 1, "the move's one sync")
        XCTAssertEqual(rig.firstSyncRuns, 0, "and none of the connector's")
    }

    /// The same account signs in again after "Keep". Its profile is the one kept for Ultra only, and the listener
    /// never synced with YourPods, so the move reads "Move my library", not "Switch back". With the mode cleared and the profile still
    /// saved, inactive, it was the sync once: "Switch back", as before.
    func test_ultraChoiceOffer_afterKeep_switchesBack_onlyOnceTheModeIsCleared() async throws {
        for clearsTheMode in [false, true] {
            let name = clearsTheMode ? "the mode cleared, the profile still saved" : "the mode in effect for the kept profile"
            let (rig, connector, _, account, _) = try await keptWorld()
            try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: false))
            XCTAssertNotNil(rig.resolver.ultraOnlyAccount, "\(name): precondition, kept for Ultra only")
            if clearsTheMode { rig.resolver.clearUltraOnly() }
            XCTAssertEqual(rig.resolver.ultraOnlyAccount == nil, clearsTheMode, "\(name): precondition")
            XCTAssertEqual(rig.savedYourPods.count, 1, "\(name): precondition, the kept profile is saved")
            guard case .ready(let again) = await connector.signIn(.signIn, email: ConnectorUltraRig.email, password: "pw", plan: nil) else {
                XCTFail("\(name): expected the same account to sign in again")
                continue
            }
            let offer = try XCTUnwrap(connector.ultraChoiceOffer(for: again), "\(name): the choice is offered")
            XCTAssertEqual(offer.moveIsSwitchBack, clearsTheMode, name)
            await connector.discardHeldAccount()
        }
    }

    /// The Ultra answer remembered on this device (`SettingsManager.lastUltraAdvisory`, written by the store from
    /// a setup sign-in before any profile exists) goes when that account leaves the flow with no saved profile using its session: the
    /// held account let go, or a refused Keep taking back the profile it saved. It stays while a saved profile still uses the account,
    /// and another account's record is never touched.
    func test_leavingTheFlow_forgetsTheRememberedUltraAnswer_onlyWhenNoSavedProfileUsesTheAccount() async throws {
        enum Leave { case discard, refusedKeep }
        let rows: [(name: String, preSaved: Bool, remembered: String, leave: Leave, forgotten: Bool)] = [
            ("the held account let go, nothing saved", false, ConnectorUltraRig.email, .discard, true),
            ("a refused Keep takes back the profile it saved", false, ConnectorUltraRig.email, .refusedKeep, true),
            ("the held account let go, a profile of it saved before", true, ConnectorUltraRig.email, .discard, false),
            ("a refused Keep, a profile of it saved before", true, ConnectorUltraRig.email, .refusedKeep, false),
            ("the held account let go, another account remembered", false, "someone.else@example.com", .discard, false),
        ]
        for row in rows {
            let (rig, connector, _, account, _) = try await keptWorld()
            if row.preSaved { _ = try rig.saveTheAccountsProfile() }
            rig.settings.lastUltraAdvisory = (isUltra: true, account: row.remembered)
            switch row.leave {
            case .discard:
                await connector.discardHeldAccount()
            case .refusedKeep:
                rig.resolverSees = { $0.profileType != .yourpodsPro }
                do {
                    try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: false))
                    XCTFail("\(row.name): expected the coordinator's refusal")
                } catch {
                    XCTAssertEqual(error as? UltraModeCoordinator.Failure, .refused(.noSuchProfile), row.name)
                }
                rig.resolverSees = { _ in true }
            }
            XCTAssertEqual(rig.savedYourPods.isEmpty, !row.preSaved, "\(row.name): precondition, saved profiles")
            let remembered = SettingsManager(defaults: rig.defaults).lastUltraAdvisory
            XCTAssertEqual(remembered == nil, row.forgotten, row.name)
            if !row.forgotten { XCTAssertEqual(remembered?.account, row.remembered, "\(row.name): untouched") }
            await connector.discardHeldAccount()
        }
    }

    /// Without a coordinator, `.newProfile` is today's, a saved profile of the account or not.
    func test_connect_newProfile_withoutACoordinator_isTodays_evenWithTheAccountsProfileSaved() async throws {
        let rig = try ConnectorUltraRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        let earlier = try rig.saveTheAccountsProfile()
        let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)])
        let connector = rig.connector(api: api, withCoordinator: false)
        let account = try await signIn(connector, plan: nil)

        try await connector.connectAccount(account, target: .newProfile)

        XCTAssertEqual(rig.savedYourPods.count, 2, "today's: a new profile is appended")
        XCTAssertNotEqual(rig.settings.activeProfileId, earlier.id)
        XCTAssertEqual(rig.settings.activeProfileId, rig.savedYourPods.last?.id, "and activated")
        XCTAssertEqual(rig.firstSyncRuns, 1)
        XCTAssertEqual(rig.coordinatorSyncRuns, 0)
    }

    /// Start with Sync after "Keep" takes the move, and the move's upload fails: the profile Keep saved stays, with its Keychain item,
    /// the mode as it was, the listener's own sync active, nothing signed out, and the error reaches the card.
    func test_connect_newProfile_withTheAccountsProfileSaved_whenTheMoveFails_keepsThatProfileAndTheMode() async throws {
        let (rig, connector, _, account, _) = try await keptWorld()
        try rig.setLibrary(Self.feeds, of: rig.gPodder.id)
        try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: false))
        let kept = try XCTUnwrap(rig.savedYourPods.first)
        let keptPassword = KeychainHelper.shared.password(forProfileId: kept.id)
        guard case .ready(let again) = await connector.signIn(.signIn, email: ConnectorUltraRig.email, password: "pw", plan: nil) else {
            return XCTFail("expected the same account to sign in again")
        }
        ConnectorUltraWire.reset(addStatus: 500)

        do {
            try await connector.connectAccount(again, target: .newProfile)
            XCTFail("expected the move's upload to fail")
        } catch {
            guard case .upload = error as? UltraModeCoordinator.Failure else { return XCTFail("expected .upload, got \(error)") }
        }

        XCTAssertTrue(ConnectorUltraWire.ours.contains("POST /api/yourpods/subscriptions/add"), "control: the move was tried")
        XCTAssertEqual(rig.savedYourPods, [kept], "the profile Keep saved stays, and no second one")
        XCTAssertNotNil(keptPassword, "control: Keep saved a password")
        XCTAssertEqual(KeychainHelper.shared.password(forProfileId: kept.id), keptPassword, "with its Keychain item")
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, kept.id, "the mode as it was")
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id, "the listener's own sync still active")
        XCTAssertEqual(rig.auth.signOutCalls, 0)
        XCTAssertEqual(rig.firstSyncRuns + rig.coordinatorSyncRuns, 0, "nothing synced")
    }

    // MARK: - A saved profile of the account and "Move" from Vault

    /// With the account's YourPods profile already saved, "Move" from Vault (`.promote`) hands that profile to the coordinator's move,
    /// as `.newProfile` does: one YourPods profile after, the library moved into it, one sync (the move's).
    func test_connect_promote_withTheAccountsProfileSaved_movesTheLibraryIntoIt() async throws {
        let rig = try ConnectorUltraRig(test: self, active: .vault)
        try rig.setLibrary(Self.feeds, of: rig.vault.id)
        let earlier = try rig.saveTheAccountsProfile()
        let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)])
        let connector = rig.connector(api: api)
        let account = try await signIn(connector, plan: .ultra)
        ConnectorUltraWire.reset()

        try await connector.connectAccount(account, target: .promote(vaultProfileID: rig.vault.id))

        XCTAssertEqual(rig.savedYourPods, [earlier], "exactly one YourPods profile, the one saved before")
        XCTAssertEqual(rig.settings.activeProfileId, earlier.id, "it syncs now")
        XCTAssertEqual(ConnectorUltraWire.ours.filter { $0 == "POST /api/yourpods/subscriptions/add" }.count, 1, "the move ran once")
        XCTAssertEqual(rig.coordinatorSyncRuns, 1, "the move's one sync")
        XCTAssertEqual(rig.firstSyncRuns, 0, "and none of the connector's")
    }

    /// The move uploads the ACTIVE library, so a `.promote` whose Vault profile is not the active one never reaches it.
    /// With the account's profile already saved, today's promote would make a second YourPods profile of that Vault and switch the
    /// listener's sync to it, so it is refused before anything changes: nothing converted or
    /// added, the active profile as it was, no sync, nothing sent, and the account still held.
    func test_connect_promote_ofAVaultThatIsNotActive_neverReachesTheMove() async throws {
        let rig = try ConnectorUltraRig(test: self, active: .gPodder)
        try rig.setLibrary(Self.feeds, of: rig.gPodder.id)
        rig.defaults.set(try JSONEncoder().encode(rig.saved + [rig.vault]), forKey: "serverProfiles")
        let earlier = try rig.saveTheAccountsProfile()
        XCTAssertNotEqual(rig.settings.activeProfileId, rig.vault.id, "precondition: the Vault profile is saved but not active")
        let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)])
        let connector = rig.connector(api: api)
        let account = try await signIn(connector, plan: .ultra)
        ConnectorUltraWire.reset()

        var thrown: (any Error)?
        do {
            try await connector.connectAccount(account, target: .promote(vaultProfileID: rig.vault.id))
        } catch {
            thrown = error
        }

        XCTAssertEqual(thrown as? UltraModeCoordinator.Failure, .stopped, "refused before anything changed")
        XCTAssertEqual(ConnectorUltraWire.ours, [], "nothing of ours was sent")
        XCTAssertEqual(rig.coordinatorSyncRuns, 0, "the coordinator's move never ran")
        XCTAssertEqual(rig.firstSyncRuns, 0, "no first sync")
        XCTAssertEqual(rig.savedYourPods.map(\.id), [earlier.id], "exactly one YourPods profile, the one saved before")
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id, "the listener's own sync still active")
        XCTAssertEqual(rig.saved.first { $0.id == rig.vault.id }?.isLocal, true, "the Vault profile is still Vault")
        XCTAssertNotNil(connector.ultraChoiceOffer(for: account), "the account is still held: the choice is still offered for it")
    }

    /// With no saved profile of the account, a `.promote` of a Vault that is not active is today's promote, untouched by the refusal
    /// above: the Vault profile itself becomes the YourPods profile and syncs, and nothing moves.
    func test_connect_promote_ofAVaultThatIsNotActive_withoutTheAccountsProfileSaved_isTodays() async throws {
        let rig = try ConnectorUltraRig(test: self, active: .gPodder)
        try rig.setLibrary(Self.feeds, of: rig.gPodder.id)
        rig.defaults.set(try JSONEncoder().encode(rig.saved + [rig.vault]), forKey: "serverProfiles")
        let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)])
        let connector = rig.connector(api: api)
        let account = try await signIn(connector, plan: .ultra)
        ConnectorUltraWire.reset()

        try await connector.connectAccount(account, target: .promote(vaultProfileID: rig.vault.id))

        XCTAssertEqual(rig.savedYourPods.map(\.id), [rig.vault.id], "the Vault profile was converted in place")
        XCTAssertEqual(rig.settings.activeProfileId, rig.vault.id)
        XCTAssertFalse(ConnectorUltraWire.ours.contains("POST /api/yourpods/subscriptions/add"), "no move")
        XCTAssertEqual(rig.coordinatorSyncRuns, 0)
        XCTAssertEqual(rig.firstSyncRuns, 1, "today's first sync")
    }

    /// With no saved profile of the account, `.promote` is today's: the Vault profile itself becomes the YourPods profile, no move.
    func test_connect_promote_withoutTheAccountsProfileSaved_isTodays() async throws {
        let rig = try ConnectorUltraRig(test: self, active: .vault)
        try rig.setLibrary(Self.feeds, of: rig.vault.id)
        let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)])
        let connector = rig.connector(api: api)
        let account = try await signIn(connector, plan: .ultra)
        ConnectorUltraWire.reset()

        try await connector.connectAccount(account, target: .promote(vaultProfileID: rig.vault.id))

        XCTAssertEqual(rig.savedYourPods.map(\.id), [rig.vault.id], "the Vault profile was converted in place")
        XCTAssertEqual(rig.settings.activeProfileId, rig.vault.id)
        XCTAssertFalse(ConnectorUltraWire.ours.contains("POST /api/yourpods/subscriptions/add"), "no move")
        XCTAssertEqual(rig.coordinatorSyncRuns, 0)
        XCTAssertEqual(rig.firstSyncRuns, 1, "today's first sync")
    }

    /// Move from Vault (`.promote`) converts and activates the Vault profile before `/migrate`. When that upload
    /// fails the listener has moved: the connector offers no choice any more (the active profile is the account's YourPods profile),
    /// which is what the flow reads to stop offering Keep. Leaving then (`discardHeldAccount`) signs nothing out, and the converted
    /// profile stays active: it syncs with that session.
    func test_aPromoteThatConvertedAndFailed_offersNoChoice_andLeavingSignsNothingOut() async throws {
        let rig = try ConnectorUltraRig(test: self, active: .vault)
        try rig.setLibrary(Self.feeds, of: rig.vault.id)
        let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)])
        let connector = rig.connector(api: api)
        let account = try await signIn(connector, plan: .ultra)
        XCTAssertNotNil(connector.ultraChoiceOffer(for: account), "precondition: the choice is offered beside Vault")
        ConnectorUltraWire.reset(migrateStatus: 500)

        do {
            try await connector.connectAccount(account, target: .promote(vaultProfileID: rig.vault.id))
            XCTFail("the upload failed")
        } catch let error as PodcastManager.PromotionError {
            guard case .uploadFailed = error else { return XCTFail("expected uploadFailed, got \(error)") }
        }
        XCTAssertEqual(rig.savedYourPods.map(\.id), [rig.vault.id], "precondition: converted in place")
        XCTAssertEqual(rig.settings.activeProfileId, rig.vault.id)
        XCTAssertNil(connector.ultraChoiceOffer(for: account), "the listener has moved: no choice, so Keep is not offered")

        await connector.discardHeldAccount()
        XCTAssertEqual(rig.auth.signOutCalls, 0, "the converted profile uses the session")
        XCTAssertEqual(rig.settings.activeProfileId, rig.vault.id, "and stays active")
        XCTAssertEqual(rig.savedYourPods.map(\.id), [rig.vault.id])
    }

    /// A proof the server refuses while settling throws its message and connects nothing; the account stays held.
    func test_connect_newProfile_afterADeferredSignIn_whoseProofIsRefused_connectsNothing() async throws {
        let rig = try ConnectorUltraRig(test: self, active: .gPodder)
        rig.deviceHoldsAProof()
        let refusal = SyncUnlockProofResult.rejected(reason: "bad_signature")
        let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pending")], proof: refusal)
        let connector = rig.connector(api: api)
        let account = try await signIn(connector, plan: .ultra)

        do {
            try await connector.connectAccount(account, target: .newProfile)
            XCTFail("expected the refusal")
        } catch {
            XCTAssertEqual(error.localizedDescription, SyncUnlockProofCopy.message(for: refusal))
        }
        XCTAssertEqual(api.proofCalls, 1)
        XCTAssertEqual(rig.savedYourPods, [], "nothing saved")
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id, "nothing activated")
        XCTAssertEqual(rig.firstSyncRuns, 0)
        XCTAssertEqual(rig.auth.signOutCalls, 0, "the account stays held, signed in")
    }

    // MARK: - The confirmation waits

    /// Until the YourPods profile is active, every session the connector's waits apply for a deferred account is applied for the account
    /// only: the wait before a move's upload, and the wait after "Keep" for the server to hear of the Ultra purchase. No Pro verdict is
    /// filed for the listener's own sync across either.
    func test_theConfirmationWaits_applyAccountOnly_whileTheAccountIsDeferred() async throws {
        let rows: [(name: String, target: ConnectTarget, later: [ProSessionResponse], checks: Int)] = [
            ("the wait before a move's upload", .moveLibrary,
             [try ScriptedAccountAPI.session(tier: "pending"), try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)], 3),
            ("the wait after Keep", .ultraOnly(acknowledgedSyncUnlock: false),
             [try ScriptedAccountAPI.session(tier: "pro", isPro: true), try ScriptedAccountAPI.session(tier: "pro", isPro: true, ultra: true)], 3),
        ]
        for row in rows {
            let rig = try ConnectorUltraRig(test: self, active: .gPodder)
            rig.purchaseSyncUnlock()
            try rig.setLibrary(Self.feeds, of: rig.gPodder.id)
            rig.wireOwnClient()
            await rig.scriptAnUltraPurchase()
            let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pending")] + row.later)
            let connector = rig.connector(api: api)
            let held = try await signIn(connector, plan: .ultra)
            guard case .purchased(let account) = await connector.buyUltra(held) else {
                XCTFail("\(row.name): precondition: Ultra was bought")
                continue
            }
            let appliedBefore = rig.sessionsApplied
            ConnectorUltraWire.reset(addStatus: 500)   // a move's upload fails, so only the wait applies a session

            try? await connector.connectAccount(account, target: row.target)
            await connector.waitForUltraConfirmationForTesting()

            XCTAssertEqual(api.sessionChecks, row.checks, "\(row.name): the sign-in, then the wait until the server answered")
            XCTAssertGreaterThanOrEqual(rig.sessionsApplied - appliedBefore, 2, "\(row.name): the wait applied each answer")
            XCTAssertEqual(rig.verdicts, 0, "\(row.name): onServerVerdict never fired")
        }
    }

    /// The wait after "Keep" stops once the mode no longer names the profile: it asks nothing more for an account the listener left.
    func test_theWaitAfterKeep_stopsWhenTheModeNoLongerNamesTheProfile() async throws {
        let rig = try ConnectorUltraRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        await rig.scriptAnUltraPurchase()
        let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: "pending"),
                                                try ScriptedAccountAPI.session(tier: "pro", isPro: true)])
        let connector = rig.connector(api: api)
        let held = try await signIn(connector, plan: .ultra)
        guard case .purchased(let account) = await connector.buyUltra(held) else { return XCTFail("precondition: Ultra was bought") }
        var waits = 0
        rig.onSleep = { [unowned rig] in
            waits += 1
            rig.resolver.clearUltraOnly()
        }

        try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: false))
        await connector.waitForUltraConfirmationForTesting()

        XCTAssertEqual(waits, 1, "control: the wait started")
        XCTAssertEqual(api.sessionChecks, 1, "only the sign-in's: nothing asked once the mode was cleared")
    }

    // MARK: - The offer

    func test_ultraChoiceOffer_table() async throws {
        let email = "Listener@Example.com"
        let server = UltraChoiceOffer.CurrentSync.server(host: ConnectorUltraWire.ownHost)
        let keepBesideGPodder = { (needsUnlock: Bool) in
            UltraChoiceOffer(email: email, currentSync: server, move: .migrate, keepAllowed: true, keepNeedsSyncUnlock: needsUnlock,
                             moveIsSwitchBack: false, preselected: .keep, dismissalKeeps: !needsUnlock)
        }
        let rows: [(name: String, coordinator: Bool, active: ConnectorUltraRig.Role?, plan: SetupPlan?, tier: String, isPro: Bool,
                    ultra: Bool, buysUltra: Bool, purchasedUnlock: Bool, expected: (ConnectorUltraRig) -> UltraChoiceOffer?)] = [
            ("a Pro-only held account", true, .gPodder, .pro, "pro", true, false, false, false, { _ in nil }),
            ("the Ultra plan before anything is bought", true, .gPodder, .ultra, "pending", false, false, false, false, { _ in nil }),
            ("onboarding: no active profile", true, nil, nil, "pro", true, true, false, false, { _ in nil }),
            ("no coordinator", false, .gPodder, nil, "pro", true, true, false, false, { _ in nil }),
            ("the session says Ultra beside gPodder, no Sync Unlock", true, .gPodder, nil, "pro", true, true, false, false,
             { _ in keepBesideGPodder(true) }),
            ("the session says Ultra beside gPodder, Sync Unlock bought", true, .gPodder, nil, "pro", true, true, false, true,
             { _ in keepBesideGPodder(false) }),
            ("Ultra bought in this flow beside Vault", true, .vault, .ultra, "pending", false, false, true, false, { rig in
                UltraChoiceOffer(email: email, currentSync: .vault, move: .promoteVault(profileID: rig.vault.id), keepAllowed: true,
                                 keepNeedsSyncUnlock: false, moveIsSwitchBack: false, preselected: .move, dismissalKeeps: true)
            }),
        ]
        for row in rows {
            let rig = try ConnectorUltraRig(test: self, active: row.active)
            if row.purchasedUnlock { rig.purchaseSyncUnlock() }
            if row.buysUltra { await rig.scriptAnUltraPurchase() }
            let api = ScriptedAccountAPI(sessions: [try ScriptedAccountAPI.session(tier: row.tier, isPro: row.isPro, ultra: row.ultra)])
            let connector = rig.connector(api: api, withCoordinator: row.coordinator)
            var account = try await signIn(connector, plan: row.plan)
            if row.buysUltra {
                guard case .purchased(let upgraded) = await connector.buyUltra(account) else {
                    XCTFail("\(row.name): precondition: Ultra was bought")
                    continue
                }
                account = upgraded
            }

            XCTAssertEqual(connector.ultraChoiceOffer(for: account), row.expected(rig), row.name)
            XCTAssertNil(connector.ultraChoiceOffer(for: AccountSession.fixture(email)), "\(row.name): never for an account not held")
            await connector.discardHeldAccount()
            XCTAssertNil(connector.ultraChoiceOffer(for: account), "\(row.name): nor once the account was let go")
        }
    }
}

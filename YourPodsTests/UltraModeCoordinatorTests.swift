import os
import SwiftData
import XCTest
@testable import YourPods

/// Answers and records every request to a `*.coordinator-test.invalid` host, on any session (it is registered process-wide, so
/// the move's client, which `SyncClientFactory.accountClient` builds on `URLSession.shared`, and the gPodder client
/// `SyncClientFactory.makeClient` builds are both seen). Told apart by host: our server and the listener's own.
final class CoordinatorWireProtocol: URLProtocol {
    struct Request: Equatable, Sendable {
        let method: String
        let host: String
        let path: String
        /// The whole URL, query included.
        let url: String
        let body: String
    }

    static let ourHost = "sync.coordinator-test.invalid"
    static let ownHost = "cloud.coordinator-test.invalid"
    static let firebaseUid = "uid-coordinator-account"

    /// The account with Pro and Ultra.
    static let proUltraSession = #"{"user": {"id": "u1", "email": "Listener@Example.com", "firebaseUid": "\#(firebaseUid)"}, "accountTier": "pro", "isPro": true, "ultra": true}"#
    /// The account still pending.
    static let pendingSession = #"{"user": {"id": "u1", "email": "Listener@Example.com", "firebaseUid": "\#(firebaseUid)"}, "accountTier": "pending", "isPro": false, "ultra": false}"#

    private struct State {
        var recorded: [Request] = []
        var session = CoordinatorWireProtocol.proUltraSession
        /// Status of every `POST /subscriptions/add`; 200 when nil.
        var addStatus: Int?
        /// Called on the loading thread with each recorded request.
        var onRequest: (@Sendable (Request) -> Void)?
        /// Requests whose path is this are held until `release()`.
        var holdPath: String?
    }

    private static let heldLock = NSLock()
    // Concurrency-safety: test-only; touched only under heldLock.
    nonisolated(unsafe) private static var held: [CoordinatorWireProtocol] = []

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static var requests: [Request] { state.withLock { $0.recorded } }
    static var ours: [String] { requests.filter { $0.host == ourHost }.map { "\($0.method) \($0.path)" } }
    static var own: [Request] { requests.filter { $0.host == ownHost } }

    static func reset(session: String = proUltraSession, addStatus: Int? = nil) {
        state.withLock { $0 = State(session: session, addStatus: addStatus) }
    }

    static func setOnRequest(_ hook: (@Sendable (Request) -> Void)?) { state.withLock { $0.onRequest = hook } }

    /// Holds every later request to `path` until `release()`; `entered` is fulfilled when the first one arrives.
    static func hold(path: String, entered: XCTestExpectation) {
        entered.assertForOverFulfill = false
        state.withLock { $0.holdPath = path }
        setOnRequest { request in if request.path == path { entered.fulfill() } }
    }

    /// Answers the held requests and stops holding.
    static func release() {
        state.withLock { $0.holdPath = nil }
        let waiting = heldLock.withLock { () -> [CoordinatorWireProtocol] in
            defer { held = [] }
            return held
        }
        for request in waiting { request.answer() }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix("coordinator-test.invalid") ?? false
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let entry = Request(method: request.httpMethod ?? "GET", host: url.host ?? "", path: url.path, url: url.absoluteString,
                            body: String(decoding: Self.bodyData(of: request), as: UTF8.self))
        let (hook, isHeld) = Self.state.withLock { state -> ((@Sendable (Request) -> Void)?, Bool) in
            state.recorded.append(entry)
            return (state.onRequest, state.holdPath == entry.path)
        }
        if isHeld { Self.heldLock.withLock { Self.held.append(self) } }
        hook?(entry)
        if !isHeld { answer() }
    }

    fileprivate func answer() {
        guard let url = request.url else { return }
        let entry = Request(method: request.httpMethod ?? "GET", host: url.host ?? "", path: url.path, url: url.absoluteString, body: "")
        let (session, addStatus) = Self.state.withLock { ($0.session, $0.addStatus) }
        var status = 200
        var headers: [String: String] = [:]
        var body = "{}"
        if entry.host == Self.ownHost {
            if entry.method == "GET", entry.path.contains("subscriptions") {
                body = #"{"add":[],"remove":[],"timestamp":1}"#
            } else if entry.method == "GET", entry.path.contains("episode_action") {
                body = #"{"actions":[],"timestamp":1}"#
            } else {
                body = #"{"timestamp":1,"update_urls":[]}"#
            }
        } else if entry.path == "/auth/session" {
            body = session
        } else if entry.path.hasSuffix("/subscriptions/add") {
            status = addStatus ?? 200
            if status == 429 { headers["Retry-After"] = "120" }
            if status == 403 { body = #"{"error":"account pending"}"# }
        } else if entry.path.hasSuffix("/playback/recent") {
            body = #"{"states":[],"hasMore":false}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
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

/// A sync gate that refuses every client.
@MainActor
final class RefusingAdmission: SyncAdmission {
    func admits(_ client: any SyncClient) -> Bool { false }
    func serverReportedAccountLocked() {}
}

/// Firebase as the coordinator sees it: a sign-in with the right password makes the account the signed-in user.
// Concurrency-safety: test-only; read and written on the main actor by the test and by the coordinator's awaited calls.
final class CoordinatorTestAuth: AuthProvider, @unchecked Sendable {
    var password = "right-password"
    var signInCalls: [String] = []
    var onSignedIn: (@MainActor (String) -> Void)?
    struct WrongPassword: Error {}

    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { nil }
    func signIn(email: String, password: String) async throws -> String {
        let accepted = password == self.password
        await MainActor.run {
            signInCalls.append(email)
            if accepted { onSignedIn?(email) }
        }
        guard accepted else { throw WrongPassword() }
        return "stub-token"
    }
    func createUser(email: String, password: String) async throws -> String { "stub-token" }
    func getValidToken() async throws -> String { "stub-token" }
    func signOut() async {}
}

/// The coordinator over real parts, built as `YourPodsApp.init` builds them: the resolver over the settings and a
/// `SavedProfileListCache` of the same defaults, the gate reading the resolver's mode, and the gate wired into the podcast manager.
/// The profiles, the mode and the gate's records live on a suite. `PodcastManager` reads the active id and the libraries from the
/// standard defaults, so the active id is mirrored there (and restored at teardown), and the run's keys are removed.
@MainActor
final class CoordinatorRig {
    static let email = "listener@example.com"
    enum Role: CaseIterable { case gPodder, yourPods, ownServerGPodder, vault, blankYourPods, otherYourPods }

    let runID = UUID().uuidString
    let gPodder: ServerProfile
    let yourPods: ServerProfile
    /// A gPodder profile on our own host: the excluded combination.
    let ownServerGPodder: ServerProfile
    let vault: ServerProfile
    /// A YourPods profile on our server with a blank username: no account, but it ends the resolver's resolution.
    let blankYourPods: ServerProfile
    /// A second live YourPods account.
    let otherYourPods: ServerProfile

    func profile(_ role: Role) -> ServerProfile {
        switch role {
        case .gPodder: gPodder
        case .yourPods: yourPods
        case .ownServerGPodder: ownServerGPodder
        case .vault: vault
        case .blankYourPods: blankYourPods
        case .otherYourPods: otherYourPods
        }
    }

    let suiteName: String
    let defaults: UserDefaults
    let settings: SettingsManager
    let container: ModelContainer
    let manager: PodcastManager
    let entitlements: EntitlementStore
    let subscriptions: SubscriptionManager
    let cache: SavedProfileListCache
    var signedIn: String? = CoordinatorRig.email
    private(set) var resolver: UltraAccountResolver!
    let auth = CoordinatorTestAuth()
    var syncRuns = 0
    var verdicts = 0
    /// What happened, in order: requests to our server, mode changes, and syncs (`mark`).
    private var log: [String] = []
    private var loggedRequests = 0
    let appStore = FakeAppStoreClient()
    let revenueCat = RevenueCatSessionFake()
    var runSync: @MainActor () async -> Void = {}
    private(set) var coordinator: UltraModeCoordinator!
    var ultraAdvisory: (isUltra: Bool, account: String?) = (false, nil)
    private let directory: URL
    private let previousActiveProfileID: String?

    /// - Parameters:
    ///   - active: the active sync profile; nil for none.
    ///   - saved: the saved profiles; nil for `active` and the YourPods profile.
    ///   - modeSet: whether the stored mode names the YourPods profile.
    ///   - resolverHidesYourPods: the resolver's saved list leaves the YourPods profile out, so `setUltraOnly` refuses where the
    ///     coordinator, which reads the stored list, found it: the only way to reach the coordinator's defensive restore.
    init(test: XCTestCase, active: Role?, saved: [Role]? = nil, modeSet: Bool = false, resolverHidesYourPods: Bool = false) throws {
        gPodder = ServerProfile(id: "coord-G-\(runID)", name: "Nextcloud", baseUrl: "https://\(CoordinatorWireProtocol.ownHost)",
                                username: "me", deviceId: "phone", profileType: .gpodder)
        yourPods = ServerProfile(id: "coord-Y-\(runID)", name: "YourPods", baseUrl: "https://\(CoordinatorWireProtocol.ourHost)",
                                 username: "Listener@Example.com", deviceId: "yourpodssync", profileType: .yourpodsPro)
        ownServerGPodder = ServerProfile(id: "coord-O-\(runID)", name: "YourPods gPodder",
                                         baseUrl: "https://\(CoordinatorWireProtocol.ourHost)/api/2", username: "me",
                                         deviceId: "phone", profileType: .gpodder)
        vault = ServerProfile(id: "coord-V-\(runID)", name: "Vault Mode")
        blankYourPods = ServerProfile(id: "coord-B-\(runID)", name: "YourPods", baseUrl: "https://\(CoordinatorWireProtocol.ourHost)",
                                      username: " ", deviceId: "yourpodssync", profileType: .yourpodsPro)
        otherYourPods = ServerProfile(id: "coord-X-\(runID)", name: "Other", baseUrl: "https://\(CoordinatorWireProtocol.ourHost)",
                                      username: "other@example.com", deviceId: "yourpodssync", profileType: .yourpodsPro)
        CoordinatorWireProtocol.reset()
        URLProtocol.registerClass(CoordinatorWireProtocol.self)
        previousActiveProfileID = UserDefaults.standard.string(forKey: "activeProfileId")
        suiteName = "UltraModeCoordinatorTests.\(runID)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        settings = SettingsManager.withTestAccounts(defaults: defaults)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("Coordinator-\(runID)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        manager = PodcastManager(modelContext: container.mainContext)
        manager.settingsManager = settings
        entitlements = EntitlementStore(defaults: defaults, appStore: appStore, channel: .appStore, build: "26.11.0(1)")
        let revenueCat = revenueCat
        subscriptions = SubscriptionManager(configureClient: { _ in revenueCat }, currentFirebaseUID: { nil })
        cache = SavedProfileListCache(defaults: defaults)

        let activeProfile = active.map(profile)
        let roles = saved ?? ([active].compactMap { $0 } + (active == .yourPods ? [] : [.yourPods]))
        defaults.set(try JSONEncoder().encode(roles.map(profile)), forKey: "serverProfiles")
        settings.activeProfileId = activeProfile?.id
        UserDefaults.standard.set(activeProfile?.id, forKey: "activeProfileId")
        settings.ultraOnlyProfileID = modeSet ? yourPods.id : nil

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
        manager.switchActiveProfile(to: activeProfile?.id)

        let ids = [gPodder.id, yourPods.id, ownServerGPodder.id, vault.id, blankYourPods.id, otherYourPods.id]
        test.addTeardownBlock { @MainActor [self] in tearDown(ids: ids) }

        let cache = cache
        let settings = settings
        let entitlements = entitlements
        let manager = manager
        let hiddenID = resolverHidesYourPods ? yourPods.id : nil
        let resolver = UltraAccountResolver(dependencies: UltraAccountResolver.Dependencies(
            activeProfile: { settings.activeProfileId.flatMap { id in cache.profiles.first { $0.id == id } } },
            savedProfiles: { cache.profiles.filter { $0.id != hiddenID } },
            ultraOnlyProfileID: { settings.ultraOnlyProfileID },
            setUltraOnlyProfileID: { settings.ultraOnlyProfileID = $0 },
            wiredClient: { [weak manager] in manager?.currentSyncClient },
            signedInEmail: { [unowned self] in signedIn },
            isAccountLocked: { [weak entitlements] in entitlements?.isAccountLocked($0) ?? false },
            makeClient: { profile in
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [CoordinatorWireProtocol.self]
                return YourPodsProClient(baseUrl: profile.baseUrl ?? "", authProvider: StubAuthProvider(),
                                         session: URLSession(configuration: config))
            }))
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
        subscriptions.onServerVerdict = { [unowned self] _, _ in verdicts += 1 }
        subscriptions.onAccountTier = { [weak entitlements] tier, isPro, account in
            entitlements?.recordAccountTier(tier, isPro: isPro, account: account)
        }
        subscriptions.onSignedIn = { resolver.noteAccountStateChanged() }
        resolver.onChange = { [unowned self] change in
            if change == .mode {
                entitlements.ultraOnlyModeDidChange()
                mark(settings.ultraOnlyProfileID == nil ? "modeCleared" : "modeSet")
            }
        }
        manager.syncAdmission = entitlements
        // The gate re-applied as `YourPodsApp.init` re-applies it when the records or the mode change (no sync started here).
        entitlements.onSyncAccessChanged = { [weak manager] in
            resolver.noteAccountStateChanged()
            guard let manager else { return }
            let result = manager.reconcileSyncAccess(activeProfile: settings.activeProfile) { SyncClientFactory.makeClient(for: $0) }
            if result == .paused { manager.cancelActiveSync() }
        }
        auth.onSignedIn = { [unowned self] email in signedIn = email.lowercased() }
        rebuildCoordinator()
    }

    /// Builds the coordinator again, after a test replaced `runSync` or the advisory.
    func rebuildCoordinator() {
        let auth = auth
        coordinator = UltraModeCoordinator(dependencies: UltraModeCoordinator.Dependencies(
            accounts: resolver, settings: settings, podcasts: manager, entitlements: entitlements, subscriptions: subscriptions,
            defaults: defaults, makeAuth: { auth },
            ultraAdvisory: { [unowned self] in ultraAdvisory },
            runSync: { [unowned self] in
                syncRuns += 1
                mark("runSync")
                await runSync()
            }))
    }

    private func tearDown(ids: [String]) {
        CoordinatorWireProtocol.setOnRequest(nil)
        URLProtocol.unregisterClass(CoordinatorWireProtocol.self)
        manager.episodeActionSync.replaceActionMap([:])
        for id in ids {
            for prefix in ["subscriptionUrls_", "pendingSubscriptionAdds_", "pendingSubscriptionFetches_",
                           "pendingSubscriptionRemovals_", "lastSubscriptionSync_", "pendingHiddenPushes_",
                           "pendingFavoritePushes_", "lastEpisodeActionSync_", EpisodeActionSyncService.cursorTokenKeyPrefix] {
                UserDefaults.standard.removeObject(forKey: prefix + id)
            }
            try? FileManager.default.removeItem(at: EpisodeActionSyncService.actionMapFileURL(forProfile: id))
            try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: id))
            KeychainHelper.shared.deletePassword(forProfileId: id)
        }
        // A new Vault profile has an id of its own: its keys go too.
        for profile in ServerProfile.loadSaved(from: defaults) where !ids.contains(profile.id) {
            for prefix in ["subscriptionUrls_", "pendingSubscriptionAdds_"] { UserDefaults.standard.removeObject(forKey: prefix + profile.id) }
            try? FileManager.default.removeItem(at: EpisodeActionSyncService.actionMapFileURL(forProfile: profile.id))
            try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: profile.id))
        }
        if let previousActiveProfileID {
            UserDefaults.standard.set(previousActiveProfileID, forKey: "activeProfileId")
        } else {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
        }
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - World

    /// Wires a YourPods client for the active YourPods profile, as a listener syncing with YourPods has.
    func wireYourPodsClient() {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CoordinatorWireProtocol.self]
        let client = YourPodsProClient(baseUrl: yourPods.baseUrl ?? "", authProvider: StubAuthProvider(),
                                       session: URLSession(configuration: config))
        manager.setSyncClient(client, deviceId: yourPods.deviceId)
    }

    private(set) var player: PlayerManager?
    private(set) var downloads: DownloadManager?

    /// Attaches a player and a download manager as the app does, so a wired client starts the player's login pull, and makes
    /// `runSync` a real `refreshAndSync`.
    func attachPlayer() async throws {
        let audio = AudioManager(queueDefaults: defaults)
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio)
        player.podcastManager = manager
        player.settingsManager = settings
        manager.playerManager = player
        let downloads = DownloadManager()
        manager.downloadManager = downloads
        self.player = player
        self.downloads = downloads
        runSync = { [weak self] in
            guard let self, let player = self.player, let downloads = self.downloads else { return }
            _ = await self.manager.refreshAndSync(playerManager: player, downloadManager: downloads, settingsManager: self.settings,
                                                  strategy: .serverWins)
        }
    }

    var saved: [ServerProfile] { ServerProfile.loadSaved(from: defaults) }

    /// The account's server last said it is unlocked (a Sync or Pro account): with the mode absent its verdict unlocks sync.
    func accountVerdictUnlocked() { entitlements.recordAccountTier("sync", isPro: false, account: Self.email) }

    /// This device holds a purchased Sync Unlock.
    func purchaseSyncUnlock() { entitlements.record(.syncUnlock()) }

    func library(of profileID: String) -> Set<String> {
        UserDefaults.standard.data(forKey: "subscriptionUrls_\(profileID)")
            .flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
    }

    func setLibrary(_ urls: [String], of profileID: String) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(Set(urls)), forKey: "subscriptionUrls_\(profileID)")
    }

    func pendingAdds(of profileID: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: "pendingSubscriptionAdds_\(profileID)") ?? [])
    }

    /// Logs every request to our server recorded since the last mark, then `event`.
    func mark(_ event: String?) {
        let ours = CoordinatorWireProtocol.requests.filter { $0.host == CoordinatorWireProtocol.ourHost }
        log += ours.dropFirst(loggedRequests).map { "\($0.method) \($0.path)" }
        loggedRequests = ours.count
        if let event { log.append(event) }
    }

    /// The order log, every request up to now included.
    var order: [String] {
        mark(nil)
        return log
    }
}

@MainActor
final class UltraModeCoordinatorTests: XCTestCase {

    // MARK: - keep

    func test_keep_setsTheMode_savesNoProfile_activatesNothing_andSyncsNothing() async throws {
        // gPodder active (purchased Sync Unlock), yourPods saved inactive, signed in.
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        let own = try XCTUnwrap(SyncClientFactory.makeClient(for: rig.gPodder))
        rig.manager.setSyncClient(own, deviceId: rig.gPodder.deviceId)

        try await rig.coordinator.keep(profileID: rig.yourPods.id, acknowledgedSyncUnlock: false)

        XCTAssertTrue((rig.manager.currentSyncClient as AnyObject?) === (own as AnyObject), "the gPodder sync keeps its own client")
        XCTAssertFalse(rig.manager.isSyncPaused, "and is not paused: the purchase unlocks it")
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id)
        XCTAssertEqual(rig.saved.count, 2, "no profile saved")
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id, "nothing activated")
        XCTAssertEqual(rig.syncRuns, 0, "no sync")
        XCTAssertEqual(CoordinatorWireProtocol.ours, ["POST /auth/session"], "the session check only: no submitSyncUnlockProof")
        XCTAssertEqual(CoordinatorWireProtocol.own, [], "the listener's server is not contacted")
        XCTAssertTrue(rig.subscriptions.ultraAdvisory, "the session answered, so Ultra turns on at once")
        XCTAssertEqual(rig.verdicts, 0, "the Ultra-only account's Pro verdict is never filed for the active profile")
        XCTAssertEqual(rig.entitlements.status, .unlocked, "the purchase keeps the gPodder sync unlocked")
        XCTAssertFalse(rig.coordinator.isWorking)
    }

    func test_keep_thatWouldLockTheSync_isRefusedUntilAcknowledged() async throws {
        // No purchase; the account's verdict is unlocked, so today the gPodder sync works only through the account.
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        rig.accountVerdictUnlocked()
        XCTAssertEqual(rig.entitlements.status, .includedWithAccount, "precondition: sync works through the account today")
        let own = try XCTUnwrap(SyncClientFactory.makeClient(for: rig.gPodder))
        rig.manager.setSyncClient(own, deviceId: rig.gPodder.deviceId)
        XCTAssertFalse(rig.manager.isSyncPaused, "precondition: the gPodder client is wired")

        do {
            try await rig.coordinator.keep(profileID: rig.yourPods.id, acknowledgedSyncUnlock: false)
            XCTFail("keeping would lock the sync: the warning must be acknowledged first")
        } catch {
            XCTAssertEqual(error, .needsSyncUnlockAcknowledged)
        }
        XCTAssertNil(rig.settings.ultraOnlyProfileID, "nothing written")
        XCTAssertEqual(CoordinatorWireProtocol.requests, [], "nothing sent")
        XCTAssertEqual(rig.entitlements.status, .includedWithAccount)

        XCTAssertTrue((rig.manager.currentSyncClient as AnyObject?) === (own as AnyObject), "refused: the gPodder client is untouched")

        try await rig.coordinator.keep(profileID: rig.yourPods.id, acknowledgedSyncUnlock: true)
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id)
        XCTAssertEqual(rig.entitlements.status, .locked, "acknowledged: the gPodder sync is locked now, as the warning said")
        // Through the resolver's change hook the gate is re-applied, as the app does, and pauses the gPodder client.
        XCTAssertTrue(rig.manager.isSyncPaused)
        XCTAssertNil(rig.manager.currentSyncClient)
        let lease = try XCTUnwrap(rig.manager.captureDiscoveryLease(), "the paused gPodder binding still owns feed discovery")
        XCTAssertEqual(lease.ownerKey, EpisodeDiscoveryOwner.key(profile: rig.gPodder, activeProfileID: rig.gPodder.id))
    }

    func test_keep_passesTheResolversRefusalsThrough_andWritesNothing() async throws {
        let rows: [(name: String, active: CoordinatorRig.Role?, saved: [CoordinatorRig.Role]?, target: (CoordinatorRig) -> String,
                    expected: UltraAccountResolver.ModeRefusal)] = [
            ("the YourPods profile is the active one", .yourPods, nil, { $0.yourPods.id }, .profileIsActive),
            ("the active gPodder profile is on our server", .ownServerGPodder, nil, { $0.yourPods.id }, .activeSyncIsOnTheSameServer),
            ("an unknown id", .gPodder, nil, { _ in "no-such-profile" }, .noSuchProfile),
            ("not a YourPods account", .vault, [.vault, .gPodder, .yourPods], { $0.gPodder.id }, .notAYourPodsAccount),
        ]
        for row in rows {
            for acknowledged in [false, true] {
                let rig = try CoordinatorRig(test: self, active: row.active, saved: row.saved)
                // The sync would be locked by the mode: a refusal still outranks the warning (the same-server row).
                rig.accountVerdictUnlocked()
                let before = rig.saved
                do {
                    try await rig.coordinator.keep(profileID: row.target(rig), acknowledgedSyncUnlock: acknowledged)
                    XCTFail("\(row.name): refused")
                } catch {
                    XCTAssertEqual(error, .refused(row.expected), "\(row.name), acknowledged \(acknowledged)")
                }
                XCTAssertNil(rig.settings.ultraOnlyProfileID, row.name)
                XCTAssertEqual(rig.saved, before, row.name)
                XCTAssertEqual(CoordinatorWireProtocol.requests, [], "\(row.name): nothing sent")
                XCTAssertFalse(rig.coordinator.isWorking, row.name)
            }
        }
    }

    /// Where the policy offers no choice for the active profile, `keep` refuses and writes nothing, even where the resolver would
    /// store the mode: beside another YourPods profile on a server (the mode could never be in effect), or with no active profile.
    func test_keep_whereNoChoiceIsOffered_isNotNeeded_andWritesNothing() async throws {
        let rows: [(name: String, active: CoordinatorRig.Role?, saved: [CoordinatorRig.Role])] = [
            ("another YourPods profile on a server is active", .blankYourPods, [.blankYourPods, .yourPods]),
            ("no profile is active", nil, [.gPodder, .yourPods]),
        ]
        for row in rows {
            let rig = try CoordinatorRig(test: self, active: row.active, saved: row.saved)
            rig.purchaseSyncUnlock()
            XCTAssertNil(rig.coordinator.offer(forSavedProfile: rig.yourPods.id), "precondition, \(row.name): no choice is offered")
            do {
                try await rig.coordinator.keep(profileID: rig.yourPods.id, acknowledgedSyncUnlock: true)
                XCTFail("\(row.name): refused")
            } catch {
                XCTAssertEqual(error, .notNeeded, row.name)
            }
            XCTAssertNil(rig.settings.ultraOnlyProfileID, "\(row.name): nothing written")
            XCTAssertEqual(CoordinatorWireProtocol.requests, [], "\(row.name): nothing sent")
        }
    }

    func test_keep_findsAProfileSavedAMomentAgo_throughTheAppsOwnProfileCache() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, saved: [.gPodder])
        rig.purchaseSyncUnlock()
        XCTAssertEqual(rig.resolver.savedProfiles.map(\.id), [rig.gPodder.id], "precondition: the cache has read the list once")
        rig.defaults.set(try JSONEncoder().encode([rig.gPodder, rig.yourPods]), forKey: "serverProfiles")

        try await rig.coordinator.keep(profileID: rig.yourPods.id, acknowledgedSyncUnlock: false)

        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id, "the cache is keyed by the stored bytes, so it is fresh")
    }

    func test_keep_whenTheSessionCheckFails_keepsTheMode() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        CoordinatorWireProtocol.reset(session: "not a session")

        try await rig.coordinator.keep(profileID: rig.yourPods.id, acknowledgedSyncUnlock: false)

        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id, "the mode is set; the next foreground check retries")
        XCTAssertEqual(CoordinatorWireProtocol.ours, ["POST /auth/session"])
    }

    // MARK: - signInAgain

    func test_signInAgain_keepsTheMode_andSendsNoProof() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        rig.signedIn = nil
        var signedInReports = 0
        rig.subscriptions.onSignedIn = { [resolver = rig.resolver!] in
            signedInReports += 1
            resolver.noteAccountStateChanged()
        }
        XCTAssertTrue(rig.resolver.needsSignIn, "precondition: the Firebase session is gone")
        let saved = rig.saved

        try await rig.coordinator.signInAgain(password: "right-password")

        XCTAssertEqual(rig.auth.signInCalls, [CoordinatorRig.email], "the account's own email")
        XCTAssertEqual(CoordinatorWireProtocol.ours, ["POST /auth/session"], "the session check only: no proof")
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id, "the mode is untouched")
        XCTAssertFalse(rig.resolver.needsSignIn)
        XCTAssertEqual(rig.verdicts, 0, "no Pro verdict filed for the gPodder profile")
        XCTAssertEqual(signedInReports, 1, "the resolver hears of the sign-in")
        XCTAssertTrue(rig.subscriptions.ultraAdvisory, "Ultra turns on at once")
        XCTAssertEqual(KeychainHelper.shared.password(forProfileId: rig.yourPods.id), "right-password")
        XCTAssertEqual(rig.saved, saved, "no profile change")
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id)
        XCTAssertEqual(rig.syncRuns, 0)
    }

    func test_signInAgain_withTheWrongPassword_changesNothing() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        rig.signedIn = nil
        do {
            try await rig.coordinator.signInAgain(password: "wrong")
            XCTFail("a wrong password")
        } catch {
            XCTAssertEqual(error, .wrongPassword)
        }
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id)
        XCTAssertTrue(rig.resolver.needsSignIn)
        XCTAssertEqual(CoordinatorWireProtocol.requests, [], "nothing sent")
        XCTAssertNil(KeychainHelper.shared.password(forProfileId: rig.yourPods.id), "nothing saved")
        XCTAssertFalse(rig.coordinator.isWorking)
    }

    func test_signInAgain_isRefused_whenNoSignInIsNeeded() async throws {
        let rows: [(name: String, modeSet: Bool, signedIn: String?)] = [
            ("the account is signed in", true, CoordinatorRig.email),
            ("the mode is absent", false, nil),
        ]
        for row in rows {
            let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: row.modeSet)
            rig.signedIn = row.signedIn
            do {
                try await rig.coordinator.signInAgain(password: "right-password")
                XCTFail("\(row.name): refused")
            } catch {
                XCTAssertEqual(error, .notNeeded, row.name)
            }
            XCTAssertEqual(rig.auth.signInCalls, [], "\(row.name): Firebase is not touched")
            XCTAssertEqual(CoordinatorWireProtocol.requests, [], row.name)
            XCTAssertEqual(rig.settings.ultraOnlyProfileID, row.modeSet ? rig.yourPods.id : nil, row.name)
        }
    }

    // MARK: - moveLibrary

    private static let library = ["https://feeds.example.com/one.xml", "https://feeds.example.com/two.xml"]

    func test_moveLibrary_withoutTheAccountsSession_asksToSignInAgain_andSendsNothing() async throws {
        for signedIn in [nil, "someone-else@example.com"] as [String?] {
            let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
            try rig.setLibrary(Self.library, of: rig.gPodder.id)
            rig.signedIn = signedIn
            do {
                try await rig.coordinator.moveLibrary(profileID: rig.yourPods.id)
                XCTFail("\(String(describing: signedIn)): sign in again first")
            } catch {
                XCTAssertEqual(error, .signInAgain, String(describing: signedIn))
            }
            XCTAssertEqual(CoordinatorWireProtocol.requests, [], "nothing sent")
            XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id, "the mode is still set")
            XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id)
            XCTAssertEqual(rig.pendingAdds(of: rig.yourPods.id), [], "nothing recorded for the YourPods profile")
        }
    }

    func test_moveLibrary_clearsTheMode_settlesTheAccount_andSyncsOnce() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        try rig.setLibrary(Self.library, of: rig.gPodder.id)
        rig.purchaseSyncUnlock()
        rig.appStore.state.withLock { $0.current = [.syncUnlock()] }   // a proof is held, so a pending account would get one

        try await rig.coordinator.moveLibrary(profileID: rig.yourPods.id)

        XCTAssertEqual(rig.order, ["POST /api/yourpods/subscriptions/add", "modeCleared", "POST /auth/session", "runSync"],
                       "the move, then the mode cleared, then the session applied, then one sync; no proof for a Pro account")
        XCTAssertEqual(rig.settings.activeProfileId, rig.yourPods.id)
        XCTAssertNil(rig.settings.ultraOnlyProfileID)
        XCTAssertTrue(rig.manager.currentSyncClient is YourPodsProClient, "the account is the sync profile's client now")
        XCTAssertEqual(rig.verdicts, 1, "the session is applied in full: the Pro verdict is the sync profile's now")
        XCTAssertEqual(rig.syncRuns, 1)
        XCTAssertEqual(CoordinatorWireProtocol.own, [], "the listener's own server is not contacted")
        XCTAssertTrue(rig.library(of: rig.yourPods.id).isSuperset(of: Self.library))
        await rig.subscriptions.waitForPendingIdentityTransitionForTesting()
        XCTAssertTrue(rig.revenueCat.callLog.contains("logIn(\(CoordinatorWireProtocol.firebaseUid))"),
                      "RevenueCat is identified: \(rig.revenueCat.callLog)")
    }

    func test_moveLibrary_sendsTheProof_onlyForAPendingAccount_afterTheSwitch() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        try rig.setLibrary(Self.library, of: rig.gPodder.id)
        rig.purchaseSyncUnlock()
        rig.appStore.state.withLock { $0.current = [.syncUnlock()] }
        CoordinatorWireProtocol.reset(session: CoordinatorWireProtocol.pendingSession)

        try await rig.coordinator.moveLibrary(profileID: rig.yourPods.id)

        XCTAssertEqual(rig.order, ["POST /api/yourpods/subscriptions/add", "modeCleared", "POST /auth/session",
                                   "POST /auth/sync-unlock", "runSync"])
    }

    func test_moveLibrary_whenTheUploadFails_keepsTheModeAndTheActiveProfile() async throws {
        let rows: [(name: String, addStatus: Int?, refuseAdmission: Bool, active: CoordinatorRig.Role?, expected: (UltraModeCoordinator.Failure) -> Bool)] = [
            ("the library upload fails", 500, false, .gPodder, { if case .upload(.uploadFailed) = $0 { true } else { false } }),
            ("the account is still pending", 403, false, .gPodder, { $0 == .upload(.uploadPending) }),
            ("the sync gate refuses the client", nil, true, .gPodder, { $0 == .syncLocked }),
            ("no profile is active", nil, false, nil, { $0 == .profileNotFound }),
        ]
        for row in rows {
            let rig = try CoordinatorRig(test: self, active: row.active, modeSet: true)
            if let active = row.active { try rig.setLibrary(Self.library, of: rig.profile(active).id) }
            let refusing = RefusingAdmission()
            if row.refuseAdmission { rig.manager.syncAdmission = refusing }
            CoordinatorWireProtocol.reset(addStatus: row.addStatus)
            do {
                try await rig.coordinator.moveLibrary(profileID: rig.yourPods.id)
                XCTFail("\(row.name): fails")
            } catch {
                XCTAssertTrue(row.expected(error), "\(row.name): \(error)")
            }
            XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id, "\(row.name): the mode is still set")
            XCTAssertEqual(rig.settings.activeProfileId, row.active.map { rig.profile($0).id }, "\(row.name): nothing switched")
            XCTAssertFalse(rig.order.contains("POST /auth/session"), "\(row.name): no session applied")
            XCTAssertEqual(rig.syncRuns, 0, row.name)
            XCTAssertFalse(rig.coordinator.isWorking, row.name)
        }
    }

    func test_moveLibrary_cancelledDuringTheUpload_stops_andSwitchesNothing() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        try rig.setLibrary(Self.library, of: rig.gPodder.id)
        let entered = expectation(description: "the library upload is on the wire")
        CoordinatorWireProtocol.hold(path: "/api/yourpods/subscriptions/add", entered: entered)
        let coordinator = rig.coordinator!
        let yourPodsID = rig.yourPods.id
        let move = Task { @MainActor in try await coordinator.moveLibrary(profileID: yourPodsID) }
        await fulfillment(of: [entered], timeout: 10)
        move.cancel()
        do {
            try await move.value
            XCTFail("cancelled")
        } catch {
            XCTAssertEqual(error as? UltraModeCoordinator.Failure, .stopped)
        }
        CoordinatorWireProtocol.release()
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id)
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id)
        XCTAssertEqual(rig.syncRuns, 0)
    }

    /// Every error the move can throw, and one it cannot, mapped as designed.
    func test_moveFailure_mapsEveryErrorTheMoveThrows() {
        struct Unknown: Error {}
        let rows: [(name: String, error: any Error, expected: UltraModeCoordinator.Failure)] = [
            ("locked", SyncUnlockError.locked, .syncLocked),
            ("cancelled", CancellationError(), .stopped),
            ("profile not found", PodcastManager.PromotionError.profileNotFound, .profileNotFound),
            ("upload failed", PodcastManager.PromotionError.uploadFailed("x"), .upload(.uploadFailed("x"))),
            ("upload pending", PodcastManager.PromotionError.uploadPending, .upload(.uploadPending)),
            ("a cancelled URL task", URLError(.cancelled), .stopped),
        ]
        for row in rows {
            XCTAssertEqual(UltraModeCoordinator.failure(forMoveError: row.error), row.expected, row.name)
        }
        guard case .upload(.uploadFailed) = UltraModeCoordinator.failure(forMoveError: Unknown()) else {
            return XCTFail("an unknown error is an upload failure")
        }
    }

    /// The move's client is built for the move, never wired, so a 429 during it leaves the app's sync pause alone.
    func test_moveLibrary_a429DuringTheMove_leavesTheSyncBackoffUntouched() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        try rig.setLibrary(Self.library, of: rig.gPodder.id)
        CoordinatorWireProtocol.reset(addStatus: 429)
        do {
            try await rig.coordinator.moveLibrary(profileID: rig.yourPods.id)
            XCTFail("a 429 fails the move")
        } catch {
            guard case .upload(.uploadFailed) = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(CoordinatorWireProtocol.ours, ["POST /api/yourpods/subscriptions/add"], "precondition: the 429 was answered")
        XCTAssertEqual(rig.manager.syncBackoff.remaining(), 0, "the app's sync pause is untouched")
        XCTAssertEqual(rig.resolver.backoff.remaining(), 0, "and so is the Ultra-only client's")

        // Control: a client wired as the sync client does note a 429 there, so the zero above is a measurement.
        let wired = YourPodsProClient(baseUrl: rig.yourPods.baseUrl ?? "", authProvider: StubAuthProvider())
        rig.manager.setSyncClient(wired, deviceId: "yourpodssync")
        _ = try? await wired.pushSubscriptions(add: Self.library, remove: [], deviceId: "yourpodssync")
        XCTAssertGreaterThan(rig.manager.syncBackoff.remaining(), 0, "control: the wired client's 429 pauses sync")
    }

    // MARK: - useForUltraOnly

    private static let showA = "https://feeds.coordinator-test.invalid/a.xml"
    private static let showB = "https://feeds.coordinator-test.invalid/b.xml"

    func test_useForUltraOnly_table() async throws {
        typealias Role = CoordinatorRig.Role
        let rows: [(name: String, active: Role, target: (CoordinatorRig) -> UltraModeCoordinator.SyncTarget, purchase: Bool,
                    acknowledged: Bool, saved: [Role], expected: UltraModeCoordinator.Failure?, activeAfter: (CoordinatorRig) -> String?,
                    modeAfter: Bool, pendingAddsOfTarget: Set<String>?, syncs: Int)] = [
            ("YourPods{a,b} to gPodder{a}, purchased", .yourPods, { .profile(id: $0.gPodder.id) }, true, false, [.yourPods, .gPodder],
             nil, { $0.gPodder.id }, true, [Self.showB], 1),
            ("no purchase, not acknowledged", .yourPods, { .profile(id: $0.gPodder.id) }, false, false, [.yourPods, .gPodder],
             .needsSyncUnlockAcknowledged, { $0.yourPods.id }, false, [], 0),
            ("no purchase, acknowledged", .yourPods, { .profile(id: $0.gPodder.id) }, false, true, [.yourPods, .gPodder],
             nil, { $0.gPodder.id }, true, [Self.showB], 1),
            ("a new Vault profile", .yourPods, { _ in .newVault }, false, false, [.yourPods, .gPodder],
             nil, { rig in rig.saved.first { $0.isLocal }?.id }, true, nil, 0),
            ("our own server's gPodder", .yourPods, { .profile(id: $0.ownServerGPodder.id) }, true, false, [.yourPods, .ownServerGPodder],
             .refused(.activeSyncIsOnTheSameServer), { $0.yourPods.id }, false, [], 0),
            ("gPodder already active", .gPodder, { .profile(id: $0.gPodder.id) }, true, false, [.gPodder, .yourPods],
             nil, { $0.gPodder.id }, true, [], 1),
        ]
        for row in rows {
            let rig = try CoordinatorRig(test: self, active: row.active, saved: row.saved)
            try rig.setLibrary([Self.showA, Self.showB], of: rig.yourPods.id)
            try rig.setLibrary([Self.showA], of: rig.gPodder.id)
            try rig.setLibrary([Self.showA], of: rig.ownServerGPodder.id)
            if row.active == .yourPods { rig.wireYourPodsClient() }
            rig.accountVerdictUnlocked()
            if row.purchase { rig.purchaseSyncUnlock() }
            let savedBefore = rig.saved
            CoordinatorWireProtocol.reset()
            let target = row.target(rig)

            do {
                try await rig.coordinator.useForUltraOnly(syncWith: target, acknowledgedSyncUnlock: row.acknowledged)
                XCTAssertNil(row.expected, "\(row.name): expected \(String(describing: row.expected))")
            } catch {
                XCTAssertEqual(error, row.expected, row.name)
            }

            XCTAssertEqual(rig.settings.activeProfileId, row.activeAfter(rig), "\(row.name): the active profile")
            XCTAssertEqual(rig.settings.ultraOnlyProfileID, row.modeAfter ? rig.yourPods.id : nil, "\(row.name): the mode")
            if case .profile(let id) = target, let pending = row.pendingAddsOfTarget {
                XCTAssertEqual(rig.pendingAdds(of: id), pending, "\(row.name): the target's pending adds")
            }
            XCTAssertEqual(rig.syncRuns, row.syncs, "\(row.name): syncs")
            XCTAssertEqual(rig.saved.count, savedBefore.count + (target == .newVault && row.expected == nil ? 1 : 0),
                           "\(row.name): only a new Vault profile is saved")
            XCTAssertFalse(rig.order.contains { $0.hasPrefix("POST /api/yourpods/") || $0.hasPrefix("DELETE ") },
                           "\(row.name): nothing uploaded to or removed from our server: \(rig.order)")
            if row.expected == nil {
                XCTAssertTrue(rig.order.contains("POST /auth/session"), "\(row.name): the Ultra-only session check ran")
                XCTAssertNotNil(rig.resolver.ultraOnlyAccount, "\(row.name): the mode is in effect")
            } else {
                XCTAssertEqual(CoordinatorWireProtocol.requests, [], "\(row.name): a refusal sends nothing")
            }
            XCTAssertFalse(rig.coordinator.isWorking, row.name)
        }
    }

    /// The gPodder client is wired only once the mode is set, so a listener without Sync Unlock never reaches their own
    /// server through it: not by the wiring's login pull, not by the gate re-applied, not by the sync that follows.
    func test_useForUltraOnly_withoutSyncUnlock_neverReachesTheListenersServer() async throws {
        try await assertNeverReachesTheListenersServer(gateReapplied: false)
    }

    /// The same with the app's gate re-apply in place, as the app runs.
    func test_useForUltraOnly_withoutSyncUnlock_neverReachesTheListenersServer_withTheAppsGateReapply() async throws {
        try await assertNeverReachesTheListenersServer(gateReapplied: true)
    }

    private func assertNeverReachesTheListenersServer(gateReapplied: Bool) async throws {
        let rig = try CoordinatorRig(test: self, active: .yourPods, saved: [.yourPods, .gPodder])
        try rig.setLibrary([Self.showA, Self.showB], of: rig.yourPods.id)
        rig.wireYourPodsClient()
        rig.accountVerdictUnlocked()
        // The coordinator must be safe on its own order, not because the app re-applies the gate when the mode changes: with that
        // re-apply in place a client wired before the mode is paused again in the same main-actor turn, and this test could not
        // tell the two orders apart (found by a mutation check).
        if !gateReapplied { rig.entitlements.onSyncAccessChanged = nil }
        XCTAssertEqual(rig.entitlements.status(assumingUltraOnly: nil), .includedWithAccount,
                       "precondition: before the mode, the account's verdict would admit the gPodder client")
        try await rig.attachPlayer()
        CoordinatorWireProtocol.reset()

        try await rig.coordinator.useForUltraOnly(syncWith: .profile(id: rig.gPodder.id), acknowledgedSyncUnlock: true)
        await rig.player?.playbackSyncTask?.value
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id)
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id)
        XCTAssertEqual(rig.entitlements.status, .locked)
        XCTAssertTrue(rig.manager.isSyncPaused, "the gate refused the gPodder client")
        XCTAssertNil(rig.manager.currentSyncClient)
        // The device runs the gPodder library as Vault, as a pause made by the gate after "Keep" does: the publication's lease is
        // the gPodder binding's, and feed discovery still has an owner.
        let lease = try XCTUnwrap(rig.manager.captureDiscoveryLease(), "the paused gPodder binding owns feed discovery")
        XCTAssertEqual(lease.ownerKey, EpisodeDiscoveryOwner.key(profile: rig.gPodder, activeProfileID: rig.gPodder.id))
        XCTAssertEqual(rig.manager.discoveryOwnerKey, lease.ownerKey)
        XCTAssertEqual(rig.syncRuns, 1, "control: the sync after the switch ran")
        XCTAssertEqual(CoordinatorWireProtocol.own.map { "\($0.method) \($0.path)" }, [], "zero requests to the listener's server")
    }

    /// Control for the test above: with a purchase the same call wires the gPodder client, and its login pull and sync reach the
    /// listener's server through the same recorder, so the empty list above is a measurement.
    func test_useForUltraOnly_withSyncUnlock_wiresTheListenersServer() async throws {
        let rig = try CoordinatorRig(test: self, active: .yourPods, saved: [.yourPods, .gPodder])
        rig.wireYourPodsClient()
        rig.purchaseSyncUnlock()
        try await rig.attachPlayer()
        CoordinatorWireProtocol.reset()

        try await rig.coordinator.useForUltraOnly(syncWith: .profile(id: rig.gPodder.id), acknowledgedSyncUnlock: false)
        await rig.player?.playbackSyncTask?.value

        XCTAssertTrue(rig.manager.currentSyncClient is GPodderClient)
        XCTAssertFalse(CoordinatorWireProtocol.own.isEmpty, "the gPodder client reached its server")
    }

    /// The defensive branch of that rule: should `setUltraOnly` refuse inside the publication, the previous profile is active again, its
    /// client is still wired, its discovery lease is back, and the refusal is thrown.
    func test_useForUltraOnly_whenTheModeIsRefusedInsideTheSwitch_restoresThePreviousProfile() async throws {
        let rig = try CoordinatorRig(test: self, active: .yourPods, saved: [.yourPods, .gPodder], resolverHidesYourPods: true)
        rig.wireYourPodsClient()
        rig.purchaseSyncUnlock()
        let wired = rig.manager.currentSyncClient as AnyObject?
        let lease = rig.manager.captureDiscoveryLease()
        XCTAssertNotNil(lease, "precondition: the YourPods profile holds a discovery lease")

        do {
            try await rig.coordinator.useForUltraOnly(syncWith: .profile(id: rig.gPodder.id), acknowledgedSyncUnlock: false)
            XCTFail("refused")
        } catch {
            XCTAssertEqual(error, .refused(.noSuchProfile))
        }
        XCTAssertEqual(rig.settings.activeProfileId, rig.yourPods.id, "the previous profile is active again")
        XCTAssertNil(rig.settings.ultraOnlyProfileID)
        XCTAssertTrue((rig.manager.currentSyncClient as AnyObject?) === wired, "its client was never replaced")
        XCTAssertEqual(rig.manager.captureDiscoveryLease(), lease, "its discovery lease is back")
        XCTAssertEqual(rig.syncRuns, 0)
        XCTAssertEqual(CoordinatorWireProtocol.requests, [])
    }

    func test_useForUltraOnly_refusesATargetThatIsNotASyncProfile() async throws {
        let rig = try CoordinatorRig(test: self, active: .yourPods, saved: [.yourPods, .gPodder])
        for target in [UltraModeCoordinator.SyncTarget.profile(id: rig.yourPods.id), .profile(id: "no-such-profile")] {
            do {
                try await rig.coordinator.useForUltraOnly(syncWith: target, acknowledgedSyncUnlock: true)
                XCTFail("\(target): refused")
            } catch {
                XCTAssertEqual(error, .profileNotFound, "\(target)")
            }
            XCTAssertEqual(rig.settings.activeProfileId, rig.yourPods.id)
            XCTAssertNil(rig.settings.ultraOnlyProfileID)
        }
    }

    // MARK: - The store's wording flag

    func test_servesUltraOnly_isTheInverseOfRecordingTheTierVerdict() throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        for records in [true, false] {
            let store = UltraStore(api: { nil }, library: { [] }, isConnected: { true }, settingsManager: rig.settings,
                                   subscriptionManager: rig.subscriptions, scheduler: UltraRefreshScheduler(), defaults: rig.defaults,
                                   recordsTierVerdict: { records })
            XCTAssertEqual(store.servesUltraOnly, !records, "recordsTierVerdict \(records)")
        }
    }

    /// A Vault target carries the YourPods library; an already saved Vault profile is reused, never a second one saved.
    func test_useForUltraOnly_toVault_carriesTheLibrary_andReusesASavedVaultProfile() async throws {
        for vaultSaved in [false, true] {
            let saved: [CoordinatorRig.Role] = vaultSaved ? [.yourPods, .gPodder, .vault] : [.yourPods, .gPodder]
            let rig = try CoordinatorRig(test: self, active: .yourPods, saved: saved)
            try rig.setLibrary([Self.showA, Self.showB], of: rig.yourPods.id)
            rig.wireYourPodsClient()
            let before = rig.saved.count

            try await rig.coordinator.useForUltraOnly(syncWith: .newVault, acknowledgedSyncUnlock: false)

            let vaults = rig.saved.filter(\.isLocal)
            XCTAssertEqual(vaults.count, 1, "vault saved \(vaultSaved): one Vault profile")
            XCTAssertEqual(rig.saved.count, before + (vaultSaved ? 0 : 1), "vault saved \(vaultSaved): a second Vault profile is never saved")
            let vault = try XCTUnwrap(vaults.first)
            if vaultSaved { XCTAssertEqual(vault.id, rig.vault.id, "the saved Vault profile is reused") }
            XCTAssertEqual(rig.settings.activeProfileId, vault.id)
            XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id)
            XCTAssertEqual(rig.library(of: vault.id), [Self.showA, Self.showB], "vault saved \(vaultSaved): the library went with the listener")
            XCTAssertEqual(rig.pendingAdds(of: vault.id), [Self.showA, Self.showB])
        }
    }

    /// More than one live YourPods account: which one is the Ultra account is not known, so nothing changes.
    func test_useForUltraOnly_withTwoYourPodsAccounts_isProfileNotFound() async throws {
        let rig = try CoordinatorRig(test: self, active: .yourPods, saved: [.yourPods, .otherYourPods, .gPodder])
        rig.purchaseSyncUnlock()
        do {
            try await rig.coordinator.useForUltraOnly(syncWith: .profile(id: rig.gPodder.id), acknowledgedSyncUnlock: true)
            XCTFail("refused")
        } catch {
            XCTAssertEqual(error, .profileNotFound)
        }
        XCTAssertEqual(rig.settings.activeProfileId, rig.yourPods.id)
        XCTAssertNil(rig.settings.ultraOnlyProfileID)
        XCTAssertEqual(CoordinatorWireProtocol.requests, [])
    }

    /// Important 2: a refusal inside the switch leaves the target's library as it was, so a later activation of the gPodder profile
    /// never pushes shows from a choice that was refused; a Vault profile saved for `.newVault` goes again.
    func test_useForUltraOnly_aRefusalInsideTheSwitch_leavesTheTargetsLibraryAsItWas() async throws {
        let rig = try CoordinatorRig(test: self, active: .yourPods, saved: [.yourPods, .gPodder], resolverHidesYourPods: true)
        try rig.setLibrary([Self.showA, Self.showB], of: rig.yourPods.id)
        try rig.setLibrary([Self.showA], of: rig.gPodder.id)
        UserDefaults.standard.set(["https://feeds.coordinator-test.invalid/earlier.xml"], forKey: "pendingSubscriptionAdds_\(rig.gPodder.id)")
        rig.wireYourPodsClient()
        rig.purchaseSyncUnlock()
        let libraryBefore = rig.library(of: rig.gPodder.id)
        let pendingBefore = rig.pendingAdds(of: rig.gPodder.id)
        let savedBefore = rig.saved

        for target in [UltraModeCoordinator.SyncTarget.profile(id: rig.gPodder.id), .newVault] {
            do {
                try await rig.coordinator.useForUltraOnly(syncWith: target, acknowledgedSyncUnlock: false)
                XCTFail("\(target): refused")
            } catch {
                XCTAssertEqual(error, .refused(.noSuchProfile), "\(target)")
            }
            XCTAssertEqual(rig.library(of: rig.gPodder.id), libraryBefore, "\(target): the gPodder profile's library is as it was")
            XCTAssertEqual(rig.pendingAdds(of: rig.gPodder.id), pendingBefore, "\(target): and so are its pending adds")
            XCTAssertEqual(rig.saved, savedBefore, "\(target): no Vault profile stays saved")
            XCTAssertEqual(rig.settings.activeProfileId, rig.yourPods.id)
        }
    }

    /// The Sync Unlock rule is asked again inside the publication. A purchase revoked while the switch waits must not lock the
    /// listener's sync without the warning.
    func test_useForUltraOnly_aPurchaseRevokedWhileTheSwitchWaits_needsTheAcknowledgement() async throws {
        let rig = try CoordinatorRig(test: self, active: .yourPods, saved: [.yourPods, .gPodder])
        try rig.setLibrary([Self.showA, Self.showB], of: rig.yourPods.id)
        try rig.setLibrary([Self.showA], of: rig.gPodder.id)
        rig.wireYourPodsClient()
        rig.accountVerdictUnlocked()
        rig.purchaseSyncUnlock()
        let wired = rig.manager.currentSyncClient as AnyObject?
        let entitlements = rig.entitlements
        rig.manager.discoveryCoordinator.publicationRequested = { _ in entitlements.record(.syncUnlock(revoked: true)) }
        defer { rig.manager.discoveryCoordinator.publicationRequested = nil }

        do {
            try await rig.coordinator.useForUltraOnly(syncWith: .profile(id: rig.gPodder.id), acknowledgedSyncUnlock: false)
            XCTFail("the purchase is gone: the warning is needed")
        } catch {
            XCTAssertEqual(error, .needsSyncUnlockAcknowledged)
        }
        XCTAssertEqual(rig.entitlements.status(assumingUltraOnly: CoordinatorRig.email), .locked, "precondition: revoked")
        XCTAssertEqual(rig.settings.activeProfileId, rig.yourPods.id)
        XCTAssertNil(rig.settings.ultraOnlyProfileID)
        XCTAssertTrue((rig.manager.currentSyncClient as AnyObject?) === wired)
        XCTAssertEqual(rig.library(of: rig.gPodder.id), [Self.showA])
        XCTAssertEqual(rig.pendingAdds(of: rig.gPodder.id), [])
        XCTAssertEqual(rig.syncRuns, 0)
    }

    /// The active profile changes while the switch waits: it stops with nothing switched, carried or stored.
    func test_useForUltraOnly_whenTheActiveProfileChangesWhileTheSwitchWaits_stops() async throws {
        let rig = try CoordinatorRig(test: self, active: .yourPods, saved: [.yourPods, .gPodder, .vault])
        try rig.setLibrary([Self.showA, Self.showB], of: rig.yourPods.id)
        try rig.setLibrary([Self.showA], of: rig.gPodder.id)
        rig.wireYourPodsClient()
        rig.purchaseSyncUnlock()
        let wired = rig.manager.currentSyncClient as AnyObject?
        let settings = rig.settings
        let vaultID = rig.vault.id
        rig.manager.discoveryCoordinator.publicationRequested = { _ in settings.activeProfileId = vaultID }
        defer { rig.manager.discoveryCoordinator.publicationRequested = nil }

        do {
            try await rig.coordinator.useForUltraOnly(syncWith: .profile(id: rig.gPodder.id), acknowledgedSyncUnlock: false)
            XCTFail("stopped")
        } catch {
            XCTAssertEqual(error, .stopped)
        }
        XCTAssertEqual(rig.settings.activeProfileId, vaultID, "the coordinator switched nothing over the change")
        XCTAssertNil(rig.settings.ultraOnlyProfileID)
        XCTAssertTrue((rig.manager.currentSyncClient as AnyObject?) === wired, "the wired client is untouched")
        XCTAssertEqual(rig.library(of: rig.gPodder.id), [Self.showA], "nothing carried")
        XCTAssertEqual(rig.pendingAdds(of: rig.gPodder.id), [])
        XCTAssertEqual(rig.syncRuns, 0)
        XCTAssertEqual(CoordinatorWireProtocol.requests, [])
    }

    // MARK: - One call at a time

    func test_aSecondCall_whileOneRuns_isBusy_andChangesNothing() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        let entered = expectation(description: "the keep's session check is on the wire")
        CoordinatorWireProtocol.hold(path: "/auth/session", entered: entered)
        let coordinator = rig.coordinator!
        let yourPodsID = rig.yourPods.id
        let first = Task { @MainActor in try await coordinator.keep(profileID: yourPodsID, acknowledgedSyncUnlock: false) }
        await fulfillment(of: [entered], timeout: 10)
        XCTAssertTrue(coordinator.isWorking)

        do {
            try await coordinator.keep(profileID: yourPodsID, acknowledgedSyncUnlock: false)
            XCTFail("keep: busy")
        } catch {
            XCTAssertEqual(error, .busy, "keep")
        }
        do {
            try await coordinator.signInAgain(password: "right-password")
            XCTFail("signInAgain: busy")
        } catch {
            XCTAssertEqual(error, .busy, "signInAgain")
        }
        do {
            try await coordinator.moveLibrary(profileID: yourPodsID)
            XCTFail("moveLibrary: busy")
        } catch {
            XCTAssertEqual(error, .busy, "moveLibrary")
        }
        do {
            try await coordinator.useForUltraOnly(syncWith: .newVault, acknowledgedSyncUnlock: true)
            XCTFail("useForUltraOnly: busy")
        } catch {
            XCTAssertEqual(error, .busy, "useForUltraOnly")
        }

        CoordinatorWireProtocol.release()
        try await first.value
        XCTAssertFalse(coordinator.isWorking)
        XCTAssertEqual(CoordinatorWireProtocol.ours, ["POST /auth/session"], "the second call sent nothing")
    }

    // MARK: - What Settings and the plan card read

    func test_settingsState_offersTheAccount_onlyWhenItsOwnSessionSaidUltra() throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        let rows: [(name: String, advisory: (Bool, String?), expected: UltraAccountSettingsState)] = [
            ("this account's session said Ultra", (true, CoordinatorRig.email),
             .canUseForUltraOnly(email: CoordinatorRig.email, yourPodsIsActive: false)),
            ("another account's session said Ultra", (true, "other@example.com"), .hidden),
            ("this account's session said no Ultra", (false, CoordinatorRig.email), .hidden),
            ("no session yet", (false, nil), .hidden),
        ]
        for row in rows {
            rig.ultraAdvisory = row.advisory
            XCTAssertEqual(rig.coordinator.settingsState, row.expected, row.name)
        }
    }

    /// After a relaunch the store's advisory is empty until a session answers, and with the mode absent and the YourPods
    /// account saved but inactive nothing asks that account's session. Its own last answer, remembered on this device, keeps Settings'
    /// row. The account rule still holds: an answer about another account, or a no, offers nothing, and an answer this launch wins.
    func test_settingsState_afterARelaunch_readsTheAccountsRememberedSessionAnswer() throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        let offered = UltraAccountSettingsState.canUseForUltraOnly(email: CoordinatorRig.email, yourPodsIsActive: false)
        let email = CoordinatorRig.email
        let rows: [(name: String, inMemory: (isUltra: Bool, account: String?), remembered: (isUltra: Bool, account: String)?,
                    expected: UltraAccountSettingsState)] = [
            ("no answer this launch, this account remembered with Ultra", (false, nil), (true, email), offered),
            ("no answer this launch, this account remembered in another case", (false, nil), (true, email.uppercased()), offered),
            ("no answer this launch, another account remembered with Ultra", (false, nil), (true, "other@example.com"), .hidden),
            ("no answer this launch, this account remembered without Ultra (a 402)", (false, nil), (false, email), .hidden),
            ("no answer this launch, nothing remembered", (false, nil), nil, .hidden),
            ("this launch's answer wins: no Ultra now", (false, email), (true, email), .hidden),
            ("this launch's answer for another account wins", (true, "other@example.com"), (true, email), .hidden),
            ("this launch's answer with Ultra, nothing remembered", (true, email), nil, offered),
        ]
        for row in rows {
            rig.ultraAdvisory = row.inMemory
            rig.settings.lastUltraAdvisory = row.remembered
            XCTAssertEqual(rig.coordinator.settingsState, row.expected, row.name)
        }
    }

    /// With the YourPods profile ACTIVE the launch check asks its session, so the remembered answer is never
    /// read: while that check is pending or failed, an account whose Ultra lapsed must not be offered "Use for Ultra only" (the sheet
    /// would run `useForUltraOnly`). Only this launch's answer offers it.
    func test_settingsState_withYourPodsActive_neverReadsTheRememberedAnswer() throws {
        let email = CoordinatorRig.email
        let rows: [(name: String, inMemory: (isUltra: Bool, account: String?), remembered: (isUltra: Bool, account: String)?,
                    expected: UltraAccountSettingsState)] = [
            ("YourPods active, remembered with Ultra, no answer this launch", (false, nil), (true, email), .hidden),
            ("control: YourPods active, this launch's answer with Ultra", (true, email), nil,
             .canUseForUltraOnly(email: email, yourPodsIsActive: true)),
        ]
        let rig = try CoordinatorRig(test: self, active: .yourPods, saved: [.yourPods, .gPodder])
        for row in rows {
            rig.ultraAdvisory = row.inMemory
            rig.settings.lastUltraAdvisory = row.remembered
            XCTAssertEqual(rig.coordinator.settingsState, row.expected, row.name)
        }
    }

    /// The round trip: a real store's session answer is remembered through the settings the coordinator reads, and after a relaunch
    /// (a new store over the same device that has heard no session yet, and a new coordinator) Settings still offers the account. The
    /// relaunched store has a client and the account, so only the advisory keeps it off: the remembered answer turns nothing on.
    func test_settingsState_offersTheAccount_afterARelaunch_fromTheStoresRememberedAnswer() throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        let lastLaunch = UltraStore(api: { nil }, library: { [] }, isConnected: { true }, settingsManager: rig.settings,
                                    subscriptionManager: rig.subscriptions,
                                    scheduler: UltraRefreshScheduler(sleep: { _ in throw CancellationError() }), defaults: rig.defaults)
        lastLaunch.advisoryDidChange(isUltra: true, account: CoordinatorRig.email)

        let api = RecordingUltraAPI()
        let relaunched = UltraStore(api: { api }, library: { [] }, isConnected: { true }, settingsManager: rig.settings,
                                    subscriptionManager: rig.subscriptions,
                                    scheduler: UltraRefreshScheduler(sleep: { _ in throw CancellationError() }), defaults: rig.defaults)
        relaunched.accountDidChange(to: CoordinatorRig.email)
        rig.ultraAdvisory = relaunched.advisory
        rig.rebuildCoordinator()

        XCTAssertEqual(rig.coordinator.settingsState,
                       .canUseForUltraOnly(email: CoordinatorRig.email, yourPodsIsActive: false))
        XCTAssertFalse(relaunched.isEnabled, "the remembered answer never reaches the store")
        relaunched.advisoryDidChange(isUltra: true, account: CoordinatorRig.email)
        XCTAssertTrue(relaunched.isEnabled, "control: a session answer this launch turns it on")
    }

    func test_settingsState_showsTheModeInEffect_andTheSignInItNeeds() throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        XCTAssertEqual(rig.coordinator.settingsState,
                       .ultraOnly(email: CoordinatorRig.email, needsSignIn: false, currentSync: .server(host: CoordinatorWireProtocol.ownHost)))
        rig.signedIn = nil
        XCTAssertEqual(rig.coordinator.settingsState,
                       .ultraOnly(email: CoordinatorRig.email, needsSignIn: true, currentSync: .server(host: CoordinatorWireProtocol.ownHost)))
        let revision = rig.coordinator.revision
        rig.coordinator.noteChanged()
        XCTAssertEqual(rig.coordinator.revision, revision + 1)
    }

    func test_settingsState_withTheYourPodsProfileActive() throws {
        let rig = try CoordinatorRig(test: self, active: .yourPods, saved: [.yourPods, .gPodder])
        rig.ultraAdvisory = (true, CoordinatorRig.email)
        XCTAssertEqual(rig.coordinator.settingsState, .canUseForUltraOnly(email: CoordinatorRig.email, yourPodsIsActive: true))
    }

    /// The plan screen offers the choice by `settingsState`'s rule with the Ultra requirement lifted, so a saved,
    /// inactive YourPods account without Ultra yet can choose first and buy second. Settings stays gated on the account's own Ultra.
    func test_choiceProfileID_isTheSettingsRule_withoutTheUltraRequirement() throws {
        let rows: [(name: String, active: CoordinatorRig.Role?, saved: [CoordinatorRig.Role]?, modeSet: Bool, offered: Bool)] = [
            ("a saved, inactive account without Ultra, beside gPodder", .gPodder, nil, false, true),
            ("a saved, inactive account without Ultra, beside Vault", .vault, nil, false, true),
            ("the YourPods profile is active", .yourPods, [.yourPods, .gPodder], false, false),
            ("the mode is in effect", .gPodder, nil, true, false),
            ("two live YourPods accounts are saved", .gPodder, [.gPodder, .yourPods, .otherYourPods], false, false),
            ("the active gPodder profile is on our own server (excluded)", .ownServerGPodder, nil, false, false),
            ("another YourPods profile on a server is active", .blankYourPods, [.blankYourPods, .yourPods], false, false),
            ("no profile is active: there is no choice to make", nil, [.gPodder, .yourPods], false, false),
        ]
        for row in rows {
            let rig = try CoordinatorRig(test: self, active: row.active, saved: row.saved, modeSet: row.modeSet)
            XCTAssertEqual(rig.coordinator.choiceProfileID, row.offered ? rig.yourPods.id : nil, row.name)
            if row.name.hasPrefix("a saved, inactive") {
                XCTAssertEqual(rig.coordinator.settingsState, .hidden, "\(row.name): Settings still waits for the account's own Ultra")
            }
        }
    }

    /// Keep has no Ultra gate, so the choice made from the plan screen sets the mode for an account without Ultra; the plan
    /// screen then sells Ultra to it through the offer model, and no longer offers the choice.
    func test_keep_forAnAccountWithoutUltra_setsTheMode_andTheChoiceIsNoLongerOffered() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        rig.ultraAdvisory = (false, CoordinatorRig.email)
        XCTAssertEqual(rig.coordinator.choiceProfileID, rig.yourPods.id, "precondition: offered from the plan screen")

        try await rig.coordinator.keep(profileID: rig.yourPods.id, acknowledgedSyncUnlock: false)

        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id)
        XCTAssertNil(rig.coordinator.choiceProfileID, "the mode is in effect: nothing more to choose")
    }

    /// Settings' "Move my library to YourPods" with the mode in effect opens this offer for the kept profile. That
    /// listener never synced with YourPods, so the move is not a switch back; with the mode absent the saved, inactive profile was.
    func test_offerForASavedProfile_switchesBack_onlyWhenTheModeIsNotInEffectForIt() throws {
        let rows: [(name: String, active: CoordinatorRig.Role, modeSet: Bool, switchBack: Bool)] = [
            ("beside gPodder, the mode absent: switch back", .gPodder, false, true),
            ("beside gPodder, kept for Ultra only: move my library", .gPodder, true, false),
            ("beside Vault, the mode absent: switch back", .vault, false, true),
            ("beside Vault, kept for Ultra only: move my library", .vault, true, false),
        ]
        for row in rows {
            let rig = try CoordinatorRig(test: self, active: row.active, modeSet: row.modeSet)
            XCTAssertEqual(rig.resolver.ultraOnlyAccount != nil, row.modeSet, "\(row.name): precondition, the mode in effect or not")
            let offer = try XCTUnwrap(rig.coordinator.offer(forSavedProfile: rig.yourPods.id), row.name)
            XCTAssertEqual(offer.moveIsSwitchBack, row.switchBack, row.name)
        }
    }

    func test_offerForASavedProfile_isTheSettingsFlowsOffer() throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        rig.accountVerdictUnlocked()
        let offer = try XCTUnwrap(rig.coordinator.offer(forSavedProfile: rig.yourPods.id))
        XCTAssertEqual(offer.email, CoordinatorRig.email)
        XCTAssertEqual(offer.currentSync, .server(host: CoordinatorWireProtocol.ownHost))
        XCTAssertEqual(offer.move, .migrate)
        XCTAssertTrue(offer.keepAllowed)
        XCTAssertTrue(offer.keepNeedsSyncUnlock, "no purchase: keeping would lock the sync")
        XCTAssertTrue(offer.moveIsSwitchBack)
        XCTAssertFalse(offer.dismissalKeeps, "not the setup flow")
        rig.purchaseSyncUnlock()
        XCTAssertEqual(rig.coordinator.offer(forSavedProfile: rig.yourPods.id)?.keepNeedsSyncUnlock, false)
        XCTAssertNil(rig.coordinator.offer(forSavedProfile: rig.gPodder.id), "not a YourPods profile")
        XCTAssertNil(rig.coordinator.offer(forSavedProfile: "no-such-profile"))
    }
}

import XCTest
import SwiftData
@testable import YourPods

/// An Ultra 402 is never the loss of Pro. `{requiredTier:"ultra"}` and
/// `{reason:"credits_exhausted"}` must leave the Pro verdict and both 402 memories untouched wherever a Pro reader meets them,
/// and a Pro-shaped 402 on an Ultra route IS a Pro verdict. Readers driven: the four 402 sites of
/// `ProSyncOrchestrator.syncSettings(settingsManager:podcastManager:)` (profile GET and PATCH, per-podcast PATCH and pull; the
/// profile GET is `reconcileGlobalProfileSettings`, which is private and reached through this internal seam exactly as
/// `FreeTierSettingsWriteGateTests` does), `PlayerManager.syncQueueWithServer(attempt:)`, and `UltraStore.handle`.
///
/// RED/GREEN honesty: with the new error cases in place the two reader tables already pass (the new cases do not match
/// `isSubscriptionRequired`), so they are pins, checked by mutation. The store test is the one that goes
/// RED against an inert `handle`.
@MainActor
final class UltraTierVerdictIsolationTests: XCTestCase {

    private enum Shape: String, CaseIterable {
        case ultraRequired, creditsExhausted, proRequired
        var isUltraShape: Bool { self != .proRequired }
    }

    private static let podcastUrl = "https://example.com/ultra-isolation.xml"
    private static let standardKeys = [
        "savedQueue", "savedCurrentItem", "savedCurrentPosition",
        "proQueueVersion", "hasCompletedInitialQueuePull", "proQueueReadGated",
        "proQueueServerVerdict", "proSettingsReadGated", SettingsManager.proTierAccountKey,
        PlayerManager.proQueueSyncServerGuidsKey,
    ]

    private var suiteName: String?
    private var defaults: UserDefaults!
    private var settings: SettingsManager!
    private var subscriptions: SubscriptionManager!
    private var container: ModelContainer!
    private var podcastManager: PodcastManager!
    private var profileName = ""
    private let profileId = "ultra-isolation"

    override func setUp() async throws {
        try await super.setUp()
        try resetDevice()
    }

    override func tearDown() async throws {
        tearDownDevice()
        podcastManager = nil
        container = nil
        try await super.tearDown()
    }

    /// A fresh device signed in to a Pro-profile account (username "test"), also run between table rows.
    private func resetDevice() throws {
        tearDownDevice()
        let name = "UltraTierVerdictIsolationTests.\(UUID().uuidString)"
        suiteName = name
        defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        profileName = "ultra-isolation-\(UUID().uuidString)"
        let profile = ServerProfile(
            id: profileId, name: "Ultra isolation", baseUrl: "https://api.yourpods.app",
            username: "test", deviceId: "test-device",
            profileType: .yourpodsPro, proProfileName: profileName
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        defaults.set(profileId, forKey: "activeProfileId")
        settings = SettingsManager.withTestAccounts(defaults: defaults)
        subscriptions = SubscriptionManager()
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        podcastManager = PodcastManager(modelContext: container.mainContext)
        podcastManager.settingsManager = settings
    }

    private func tearDownDevice() {
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
        // The per-podcast confirmed-push record and the queue's bookkeeping live in the standard domain.
        if !profileName.isEmpty {
            UserDefaults.standard.removeObject(forKey: "proPodcastSettingsBase_\(profileName)")
        }
        Self.standardKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    /// One local per-podcast override, so the per-podcast PATCH has something to send.
    private func addPodcastWithALocalOverride() {
        let podcast = Podcast(url: Self.podcastUrl, title: "Ultra isolation")
        var overrides = PodcastSettings()
        overrides.skipIntroSeconds = 30
        podcast.settings = overrides
        container.mainContext.insert(podcast)
        podcastManager.subscriptions = [podcast]
    }

    // MARK: - The shapes, from the vendored fixture

    private func info(_ name: String) throws -> PaymentRequiredInfo {
        let root = try UltraFixtures.object("ultra-refusals")
        let refusals = try XCTUnwrap(root["refusals"] as? [String: Any], "ultra-refusals.json has no `refusals`")
        let entry = try XCTUnwrap(refusals[name] as? [String: Any], "ultra-refusals.json has no `\(name)`")
        let body = try XCTUnwrap(entry["body"], "ultra-refusals.json `\(name)` has no body")
        return try JSONDecoder().decode(PaymentRequiredInfo.self, from: JSONSerialization.data(withJSONObject: body))
    }

    private func error(for shape: Shape) throws -> YourPodsProError {
        switch shape {
        case .ultraRequired:
            return .ultraRequired(try info("ultra_required"))
        case .creditsExhausted:
            return .ultraCreditsExhausted(UltraCreditsRefusal(try info("credits_exhausted")))
        case .proRequired:
            // Not in the Ultra fixture (its only 402s are the two Ultra shapes), so a literal.
            let json = #"{"action":"subscribe","accountTier":"sync","requiredTier":"pro","upgradeUrl":"https://account.yourpods.app/upgrade"}"#
            return .subscriptionRequired(try JSONDecoder().decode(PaymentRequiredInfo.self, from: Data(json.utf8)))
        }
    }

    // MARK: - UltraStore.handle on an Ultra route

    func test_ultraStore_handle_recordsAProVerdict_onlyForTheProShape() throws {
        for initial in [nil, true] as [Bool?] {
            for shape in Shape.allCases {
                let label = "\(shape.rawValue) from verdict \(initial.map { String($0) } ?? "nil")"
                try resetDevice()
                if let initial { settings.recordProVerdict(isPro: initial) }
                let store = try makeEnabledStore()

                store.handle(try error(for: shape), startedIn: store.epoch)

                if shape.isUltraShape {
                    XCTAssertEqual(settings.proServerVerdict, initial, "\(label): an Ultra 402 must not record a Pro verdict")
                    XCTAssertFalse(settings.proSettingsReadGated, "\(label): ...nor raise the settings gate")
                    XCTAssertFalse(settings.proQueueReadGated, "\(label): ...nor the queue gate")
                    XCTAssertFalse(settings.proSyncWritesBlocked, "\(label): ...so Pro writes stay open")
                } else {
                    XCTAssertEqual(settings.proServerVerdict, false, "\(label): a Pro 402 on an Ultra route is a Pro verdict")
                }
                XCTAssertEqual(store.isEnabled, shape == .creditsExhausted, "\(label): only the allowance refusal leaves Ultra on")
                XCTAssertEqual(subscriptions.ultraAdvisory, shape == .creditsExhausted, "\(label): the other two revoke the advisory")
            }
        }
    }

    /// In Ultra-only mode the active sync profile is gPodder or Vault, and a verdict with no account would be filed
    /// under its login: so a store that may not record one does not record the Pro 402's (the Ultra shapes record none anyway, row
    /// above). The Pro 402 still revokes the advisory and turns Ultra off.
    func test_ultraStore_handle_recordsNoVerdict_forTheProShape_whenItMayNotRecordOne() throws {
        for initial in [nil, true] as [Bool?] {
            let label = "from verdict \(initial.map { String($0) } ?? "nil")"
            try resetDevice()
            if let initial { settings.recordProVerdict(isPro: initial) }
            let store = try makeEnabledStore(recordsTierVerdict: { false })

            store.handle(try error(for: .proRequired), startedIn: store.epoch)

            XCTAssertEqual(settings.proServerVerdict, initial, "\(label): no Pro verdict is recorded for the active profile")
            XCTAssertFalse(settings.proSettingsReadGated, "\(label): ...nor the settings gate raised")
            XCTAssertFalse(settings.proQueueReadGated, "\(label): ...nor the queue gate")
            XCTAssertFalse(settings.proSyncWritesBlocked, "\(label): ...so the active profile's writes stay open")
            XCTAssertFalse(store.isEnabled, "\(label): the Pro 402 still turns Ultra off")
            XCTAssertFalse(subscriptions.ultraAdvisory, "\(label): ...and revokes the advisory")
        }
    }

    /// A refusal of a showcase call is "no showcase this session", whatever its shape: it records no Pro
    /// verdict, raises no gate, revokes no advisory and leaves Ultra on.
    func test_ultraStore_handle_showcaseContext_recordsNoVerdict_forAnyShape() throws {
        for initial in [nil, true] as [Bool?] {
            for shape in Shape.allCases {
                let label = "\(shape.rawValue) from verdict \(initial.map { String($0) } ?? "nil")"
                try resetDevice()
                if let initial { settings.recordProVerdict(isPro: initial) }
                let store = try makeEnabledStore()

                store.handle(try error(for: shape), startedIn: store.showcaseEpoch, context: .showcase(feedKey: nil))

                XCTAssertEqual(settings.proServerVerdict, initial, "\(label): a showcase refusal must not record a Pro verdict")
                XCTAssertFalse(settings.proSettingsReadGated, "\(label): ...nor raise the settings gate")
                XCTAssertFalse(settings.proQueueReadGated, "\(label): ...nor the queue gate")
                XCTAssertTrue(store.isEnabled, "\(label): ...nor turn Ultra off")
                XCTAssertTrue(subscriptions.ultraAdvisory, "\(label): ...nor revoke the advisory")
            }
        }
    }

    /// An enabled store over an inert API: signed in as a@example.com with the Ultra advisory.
    private func makeEnabledStore(recordsTierVerdict: @escaping () -> Bool = { true }) throws -> UltraStore {
        let scheduler = UltraRefreshScheduler(sleep: { _ in throw CancellationError() })
        let inert = InertUltraAPI()
        let store = UltraStore(
            api: { inert }, library: { [] }, isConnected: { true },
            settingsManager: settings, subscriptionManager: subscriptions,
            scheduler: scheduler, defaults: defaults, recordsTierVerdict: recordsTierVerdict)
        let json = #"{"user": {"id": "u1", "email": "a@example.com", "firebaseUid": "fuid"}, "isPro": true, "ultra": true}"#
        subscriptions.applyServerSession(try JSONDecoder().decode(ProSessionResponse.self, from: Data(json.utf8)))
        store.advisoryDidChange(isUltra: true, account: "a@example.com")
        store.accountDidChange(to: "a@example.com")
        XCTAssertTrue(store.isEnabled, "precondition: the store is enabled")
        return store
    }

    // MARK: - ProSyncOrchestrator.syncSettings: the four 402 sites

    func test_proSettingsSync_takesNoUltraShapeAsAProVerdictOrAGate() async throws {
        let sites: [ScriptedProServer.Operation] = [.profileRead, .profilePatch, .podcastPatch, .podcastPull]
        for site in sites {
            for shape in Shape.allCases {
                let label = "\(site) / \(shape.rawValue)"
                try resetDevice()
                settings.playbackSpeed = 1.7       // a dirty global key: PATCH /settings/profile has something to send
                addPodcastWithALocalOverride()     // a dirty override: the per-podcast PATCH has something to send
                let server = ScriptedProServer(failing: site, with: try error(for: shape))

                await ProSyncOrchestrator(client: server).syncSettings(settingsManager: settings, podcastManager: podcastManager)

                let reached = await server.attempts
                XCTAssertTrue(reached.contains(site), "\(label): the scripted failure was never reached, so this row proves nothing")
                if shape.isUltraShape {
                    // A profile read that succeeds earlier in the cycle records `true`; a failed profile read records nothing.
                    let expected: Bool? = (site == .profileRead) ? nil : true
                    XCTAssertEqual(settings.proServerVerdict, expected, "\(label): an Ultra 402 must not record a Pro verdict")
                    XCTAssertFalse(settings.proSettingsReadGated, "\(label): an Ultra 402 must not raise the settings gate")
                    XCTAssertFalse(settings.proQueueReadGated, "\(label)")
                    XCTAssertFalse(settings.proSyncWritesBlocked, "\(label): Pro writes stay open")
                } else {
                    // The control: proves the harness reaches this reader's `isSubscriptionRequired` arm.
                    XCTAssertEqual(settings.proServerVerdict, false, "\(label): a Pro 402 is a Pro verdict")
                    XCTAssertEqual(settings.proSettingsReadGated, site == .profileRead,
                                   "\(label): only the profile read raises the settings gate")
                }
            }
        }
    }

    // MARK: - PlayerManager.syncQueueWithServer: the queue pull

    func test_proQueuePull_takesNoUltraShapeAsAProVerdictOrAGate() async throws {
        for shape in Shape.allCases {
            try resetDevice()
            let player = PlayerManager(audioManager: AudioManager())
            player.settingsManager = settings
            let server = ScriptedProServer(failing: .queuePull, with: try error(for: shape))
            player.setSyncClient(server, deviceId: "test-device")

            _ = await player.syncQueueWithServer()

            let reached = await server.attempts
            XCTAssertTrue(reached.contains(.queuePull), "\(shape.rawValue): the queue pull was never reached, so this row proves nothing")
            if shape.isUltraShape {
                XCTAssertFalse(settings.proQueueReadGated, "\(shape.rawValue): an Ultra 402 must not raise the queue gate")
                XCTAssertNil(settings.proServerVerdict, "\(shape.rawValue): an Ultra 402 must not record a Pro verdict")
                XCTAssertFalse(settings.proSettingsReadGated, shape.rawValue)
                XCTAssertFalse(player.queueWritesBlocked, "\(shape.rawValue): the queue stays writable")
            } else {
                XCTAssertTrue(settings.proQueueReadGated, "\(shape.rawValue): the control: a Pro 402 on the queue pull raises the gate")
            }
        }
    }
}

// MARK: - Fakes

/// A Pro server that answers every call well except one scripted operation, which throws `failingError`. Every operation
/// reached is recorded, so a row can tell "the harness never got there" from "the app ignored the failure". The witness
/// signatures are copied from `TieredSettingsServer` and `SubscriptionRequiredQueueSpy`.
private actor ScriptedProServer: SyncClient {
    enum Operation: Hashable, Sendable { case profileRead, profilePatch, podcastPatch, podcastPull, queuePull }

    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { true }

    private let failingOperation: Operation
    private let failingError: Error
    private(set) var attempts: [Operation] = []

    init(failing operation: Operation, with error: Error) {
        failingOperation = operation
        failingError = error
    }

    private func reach(_ operation: Operation) throws {
        attempts.append(operation)
        if operation == failingOperation { throw failingError }
    }

    func getProfileSettings(profileName: String) async throws -> ProProfileSettings? {
        try reach(.profileRead)
        return ProProfileSettings(profileName: profileName, payload: [:], updatedAt: nil)
    }

    func patchProfileSettings(profileName: String, payload: [String: AnyCodableValue]) async throws {
        try reach(.profilePatch)
    }

    func pullPodcastSettings(profileName: String, since: Date?) async throws -> [ProPodcastSetting] {
        try reach(.podcastPull)
        return []
    }

    func pushPodcastSettingsBatch(
        profileName: String,
        items: [(podcastUrl: String, payload: [String: AnyCodableValue])]
    ) async throws {
        try reach(.podcastPatch)
    }

    func getQueue() async throws -> [QueueSyncItem] {
        try reach(.queuePull)
        return []
    }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: items, droppedItems: [], version: 1)
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

/// An `UltraAPI` that is never expected to be called: these tests drive `handle` directly.
private actor InertUltraAPI: UltraAPI {
    struct NotExpected: Error {}
    func unlock(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer { throw NotExpected() }
    func feedEpisodes(feedUrl: String) async throws -> UltraFeedEpisodes { throw NotExpected() }
    func episode(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer? { throw NotExpected() }
    func requests(limit: Int) async throws -> UltraRequestsAnswer { throw NotExpected() }
    func credits() async throws -> UltraCredits { throw NotExpected() }
    func follows() async throws -> [UltraFollow] { throw NotExpected() }
    func follow(feedUrl: String) async throws -> UltraFollow { throw NotExpected() }
    func unfollow(feedUrl: String) async throws -> Bool { throw NotExpected() }
    func clipPlayed(clipId: String, at: Date) async throws { throw NotExpected() }
    func showcase() async throws -> [UltraShowcaseFeed] { throw NotExpected() }
}

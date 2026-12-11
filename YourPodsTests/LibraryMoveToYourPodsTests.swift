import SwiftData
import XCTest
@testable import YourPods

/// "Move my library to YourPods" (guard 7): the listener's library goes from their own
/// gPodder, Nextcloud or Vault profile to a saved YourPods profile, and that profile becomes the sync profile.
///
/// The server's rule for this move: no `/migrate`. The library goes up through
/// `POST /subscriptions/add` (all or nothing per request) and the history through versionless, stamped
/// `POST /playback/sync`, where an item has landed only when `accepted[]` names it. Adds only, both
/// uploads before the switch, and a failed upload switches nothing. Nothing is sent to, or filed for, the listener's own
/// server.
@MainActor
final class LibraryMoveToYourPodsTests: XCTestCase {

    // MARK: - The wire

    /// Answers the YourPods routes the move uses and records every request (the listener's own server too, by host).
    final class MoveStubProtocol: URLProtocol {
        enum PlaybackAnswer {
            /// 200, `accepted[]` names every item.
            case ackAll
            /// 200, `accepted[]` names every item but these episode URLs.
            case ackAllExcept(Set<String>)
            /// 200 with no `accepted[]` at all.
            case noAccepted
            /// That status, and the body a 403 for a pending account carries when it is 403.
            case status(Int)
        }

        struct Recorded {
            let method: String
            let host: String
            let path: String
            let body: Data
        }

        // Concurrency-safety: test-only; each test resets these in setUp and its requests run one at a time.
        nonisolated(unsafe) static var recorded: [Recorded] = []
        /// Status of the n-th `POST /subscriptions/add` (1-based); 200 when absent.
        nonisolated(unsafe) static var addStatuses: [Int: Int] = [:]
        /// Status of every `GET /playback/recent`.
        nonisolated(unsafe) static var recentStatus = 200
        /// The rows the server holds before the move: episode URL → `clientUpdatedAt`.
        nonisolated(unsafe) static var serverRows: [String: String] = [:]
        /// How the n-th `POST /playback/sync` (1-based) answers; `.ackAll` when absent.
        nonisolated(unsafe) static var playbackAnswers: [Int: PlaybackAnswer] = [:]
        /// Episode URLs no `/playback/sync` ever acknowledges.
        nonisolated(unsafe) static var neverAcknowledged: Set<String> = []
        /// The items the server acknowledged, which `GET /playback/recent` then lists.
        nonisolated(unsafe) static var landed: [[String: Any]] = []
        /// What the listener's own Nextcloud server answers to `GET episode_action`; an empty account when nil.
        nonisolated(unsafe) static var ownActionsBody: String?

        private struct Hold {
            let host: String?
            let pathSuffix: String?
            let entered: XCTestExpectation
        }

        private static let holdLock = NSLock()
        // Concurrency-safety: test-only; these two are touched only under holdLock.
        nonisolated(unsafe) private static var holds: [Hold] = []
        nonisolated(unsafe) private static var held: [(host: String, request: MoveStubProtocol)] = []

        /// Holds every request to `host` (any host when nil) whose path ends with `pathSuffix` (any path when nil) until a
        /// release; `entered` is fulfilled when the first one arrives.
        static func hold(host: String? = nil, pathSuffix: String? = nil, entered: XCTestExpectation) {
            entered.assertForOverFulfill = false
            holdLock.withLock { holds.append(Hold(host: host, pathSuffix: pathSuffix, entered: entered)) }
        }

        static func hold(pathSuffix: String, entered: XCTestExpectation) {
            hold(host: nil, pathSuffix: pathSuffix, entered: entered)
        }

        /// Lets the held requests to `host` (every held request when nil) through, and stops holding them.
        static func release(host: String? = nil) {
            let waiting = holdLock.withLock { () -> [MoveStubProtocol] in
                let matches = held.filter { host == nil || $0.host == host }.map(\.request)
                held.removeAll { host == nil || $0.host == host }
                holds.removeAll { host == nil || $0.host == host }
                return matches
            }
            for request in waiting { request.finish() }
        }

        static func reset() {
            holdLock.withLock { holds = []; held = [] }
            recorded = []; addStatuses = [:]; recentStatus = 200; serverRows = [:]
            playbackAnswers = [:]; neverAcknowledged = []; landed = []; ownActionsBody = nil
        }

        static var yourPodsRoutes: [String] {
            recorded.filter { $0.host == LibraryMoveToYourPodsTests.yourPodsHost }.map { "\($0.method) \($0.path)" }
        }

        static func bodies(endingWith suffix: String) -> [Data] {
            recorded.filter { $0.path.hasSuffix(suffix) }.map(\.body)
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let host = request.url?.host ?? ""
            let path = request.url?.path ?? ""
            let isHeld = Self.holdLock.withLock { () -> Bool in
                guard let hold = Self.holds.first(where: {
                    ($0.host == nil || $0.host == host) && ($0.pathSuffix.map { path.hasSuffix($0) } ?? true)
                }) else { return false }
                Self.held.append((host, self))
                hold.entered.fulfill()
                return true
            }
            if !isHeld { finish() }
        }

        /// A cancelled request is never answered: it leaves the held list.
        override func stopLoading() {
            Self.holdLock.withLock { Self.held.removeAll { $0.request === self } }
        }

        fileprivate func finish() {
            let method = request.httpMethod ?? "GET"
            let path = request.url?.path ?? ""
            let sent = Self.bodyData(of: request)
            Self.recorded.append(Recorded(method: method, host: request.url?.host ?? "", path: path, body: sent))
            var status = 200
            var body = "{}"
            if request.url?.host == LibraryMoveToYourPodsTests.ownHost {
                // The listener's own Nextcloud server, answering as an empty account does.
                if method == "GET", path.contains("subscriptions") {
                    body = #"{"add":[],"remove":[],"timestamp":1}"#
                } else if method == "GET", path.contains("episode_action") {
                    body = Self.ownActionsBody ?? #"{"actions":[],"timestamp":1}"#
                } else {
                    body = #"{"timestamp":1,"update_urls":[]}"#
                }
            } else if method == "POST", path.hasSuffix("/subscriptions/add") {
                let index = Self.recorded.filter { $0.path.hasSuffix("/subscriptions/add") }.count
                status = Self.addStatuses[index] ?? 200
            } else if method == "GET", path.hasSuffix("/playback/recent") {
                status = Self.recentStatus
                body = Self.recentBody()
            } else if method == "POST", path.hasSuffix("/playback/sync") {
                let index = Self.recorded.filter { $0.path.hasSuffix("/playback/sync") }.count
                (status, body) = Self.answerPlaybackSync(Self.playbackAnswers[index] ?? .ackAll, sent: sent)
            }
            if status == 403 { body = #"{"error":"account pending"}"# }
            let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: status,
                                           httpVersion: "HTTP/1.1", headerFields: nil)
            if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        private static func answerPlaybackSync(_ answer: PlaybackAnswer, sent: Data) -> (Int, String) {
            let items = (try? JSONSerialization.jsonObject(with: sent)) as? [[String: Any]] ?? []
            let skipped: Set<String>
            switch answer {
            case .status(let code): return (code, "{}")
            case .noAccepted:
                landed += items
                return (200, #"{"message":"synced","count":0}"#)
            case .ackAll: skipped = neverAcknowledged
            case .ackAllExcept(let urls): skipped = urls.union(neverAcknowledged)
            }
            let acknowledged = items.filter { !skipped.contains(($0["episode_url"] as? String) ?? "") }
            landed += acknowledged
            let accepted = acknowledged.map { ["episodeUrl": $0["episode_url"] ?? "", "version": 1] }
            let page: [String: Any] = ["message": "synced", "count": accepted.count, "accepted": accepted, "conflicts": []]
            let data = (try? JSONSerialization.data(withJSONObject: page)) ?? Data()
            return (200, String(decoding: data, as: UTF8.self))
        }

        /// One page: the rows the server held, and every item that landed since, at the event time it carried.
        private static func recentBody() -> String {
            var states = serverRows.map { ["episodeUrl": $0.key, "clientUpdatedAt": $0.value] }
            states += landed.map { ["episodeUrl": ($0["episode_url"] as? String) ?? "",
                                    "clientUpdatedAt": ($0["client_updated_at"] as? String) ?? ""] }
            let data = (try? JSONSerialization.data(withJSONObject: ["states": states, "hasMore": false])) ?? Data()
            return String(decoding: data, as: UTF8.self)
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

    // Concurrency-safety: stateless; every member returns a constant.
    private final class StubAuthProvider: AuthProvider, @unchecked Sendable {
        var isAuthenticated: Bool { true }
        var currentUserEmail: String? { "me@example.com" }
        func signIn(email: String, password: String) async throws -> String { "stub-token" }
        func createUser(email: String, password: String) async throws -> String { "stub-token" }
        func getValidToken() async throws -> String { "stub-token" }
        func signOut() async {}
    }

    // MARK: - The world

    nonisolated static let yourPodsHost = "sync.move-test.invalid"
    nonisolated static let ownHost = "cloud.move-test.invalid"

    private let runID = UUID().uuidString
    private lazy var gPodder = ServerProfile(id: "move-test-G-\(runID)", name: "Nextcloud",
                                             baseUrl: "https://\(Self.ownHost)", username: "me", deviceId: "phone",
                                             profileType: .gpodder)
    private lazy var yourPods = ServerProfile(id: "move-test-Y-\(runID)", name: "YourPods",
                                              baseUrl: "https://\(Self.yourPodsHost)", username: "me@example.com",
                                              deviceId: "yourpodssync", profileType: .yourpodsPro)
    private let library = ["https://feeds.example.com/one.xml", "https://feeds.example.com/two.xml",
                           "https://feeds.example.com/three.xml"]

    private var container: ModelContainer!
    private var manager: PodcastManager!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var settings: SettingsManager!
    private var directory: URL!
    private var own: GPodderClient!
    private var pro: YourPodsProClient!
    private var baselines: PlaybackBaselineStore!
    private var previousActiveProfileID: String?
    private var restoreGlobals: (() -> Void)?

    private var outboxURL: URL { directory.appendingPathComponent("outbox.json") }
    private var baselineURL: URL { directory.appendingPathComponent("baselines-G.json") }

    override func setUp() async throws {
        try await super.setUp()
        MoveStubProtocol.reset()
        previousActiveProfileID = UserDefaults.standard.string(forKey: "activeProfileId")
        // Production's SettingsManager writes `activeProfileId` to the standard defaults, which PodcastManager reads.
        UserDefaults.standard.set(gPodder.id, forKey: "activeProfileId")
        let globalKeys = ["hiddenEpisodeGuids", FavoriteEpisodesPersistence.guidsKey, FavoriteEpisodesPersistence.snapshotsKey]
        let prior = globalKeys.map { UserDefaults.standard.object(forKey: $0) }
        restoreGlobals = {
            for (key, value) in zip(globalKeys, prior) {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryMove-\(runID)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        manager = PodcastManager(modelContext: container.mainContext)
        suiteName = "LibraryMoveToYourPodsTests.\(runID)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(try JSONEncoder().encode([gPodder, yourPods]), forKey: "serverProfiles")
        settings = SettingsManager.withTestAccounts(defaults: defaults)
        settings.activeProfileId = gPodder.id
        manager.settingsManager = settings

        // The action outbox in this test's own file, not the simulator app's. The completion outbox keeps its per-profile
        // files (these profiles' ids are unique to the run, and tearDown removes them): one injected file would be shared.
        let service = EpisodeActionSyncService(
            modelContext: container.mainContext,
            subscriptionsProvider: { [weak manager] in manager?.subscriptions ?? [] },
            syncClientProvider: { [weak manager] in manager?.currentSyncClient },
            profileIdProvider: { UserDefaults.standard.string(forKey: "activeProfileId") },
            deviceIdProvider: { "phone" },
            profileTypeProvider: { [weak settings] in settings?.activeProfile?.profileType },
            syncStore: manager.syncStore,
            outboxFileURL: outboxURL)
        manager.testableReplaceEpisodeActionSync(service)
        baselines = PlaybackBaselineStore(fileURL: baselineURL)
        service.playbackBaselinesProvider = { [weak self] in self?.baselines }
        manager.switchActiveProfile(to: gPodder.id)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MoveStubProtocol.self]
        own = GPodderClient(baseUrl: "https://\(Self.ownHost)", username: "me", password: "pw", deviceId: "phone",
                            session: URLSession(configuration: config))
        pro = YourPodsProClient(baseUrl: "https://\(Self.yourPodsHost)", authProvider: StubAuthProvider(),
                                session: URLSession(configuration: config))
        manager.setSyncClient(own, deviceId: "phone")
    }

    override func tearDown() async throws {
        MoveStubProtocol.release()
        manager?.episodeActionSync.replaceActionMap([:])
        for id in [gPodder.id, yourPods.id] {
            for prefix in ["subscriptionUrls_", "pendingSubscriptionAdds_", "pendingSubscriptionFetches_",
                           "pendingSubscriptionRemovals_", "lastSubscriptionSync_", "pendingHiddenPushes_",
                           "pendingFavoritePushes_", "lastEpisodeActionSync_",
                           EpisodeActionSyncService.cursorTokenKeyPrefix] {
                UserDefaults.standard.removeObject(forKey: prefix + id)
            }
            try? FileManager.default.removeItem(at: EpisodeActionSyncService.actionMapFileURL(forProfile: id))
            try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: id))
        }
        restoreGlobals?()
        if let previousActiveProfileID {
            UserDefaults.standard.set(previousActiveProfileID, forKey: "activeProfileId")
        } else {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
        }
        defaults?.removePersistentDomain(forName: suiteName)
        if let directory { try? FileManager.default.removeItem(at: directory) }
        manager = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - Seeding

    private func urls(of profileID: String) -> Set<String>? {
        UserDefaults.standard.data(forKey: "subscriptionUrls_\(profileID)")
            .flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) }
    }

    private func setURLs(_ urls: [String], of profileID: String) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(Set(urls)), forKey: "subscriptionUrls_\(profileID)")
    }

    private func pendingAdds(of profileID: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: "pendingSubscriptionAdds_\(profileID)") ?? [])
    }

    private func audio(_ name: String) -> String { "https://media.example.com/\(name).mp3" }

    private func play(_ name: String, feed: String? = nil, position: Int, total: Int?, stamp: Int) -> EpisodeAction {
        EpisodeAction(podcast: feed ?? library[0], episode: audio(name), guid: name, action: "play",
                      timestamp: stamp, position: position, started: 0, total: total, device: "phone")
    }

    /// An `Episode` row in the store, played or not.
    @discardableResult
    private func row(_ name: String, feed: String? = nil, played: Bool, duration: Int? = 3600) throws -> Episode {
        let url = feed ?? library[0]
        let context = container.mainContext
        let podcast = try context.fetch(FetchDescriptor<Podcast>()).first { $0.url == url } ?? {
            let podcast = Podcast(url: url, title: url)
            context.insert(podcast)
            return podcast
        }()
        let episode = Episode(guid: name, title: name, audioUrl: audio(name), podcast: podcast)
        episode.isPlayed = played
        episode.durationSeconds = duration
        context.insert(episode)
        try context.save()
        return episode
    }

    /// The listener's library and a history of four stamped plays, one of them finished.
    private func seedWorld() throws {
        try setURLs(library, of: gPodder.id)
        try row("halfway", played: false)
        try row("finished", played: true)
        manager.episodeActionSync.replaceActionMap([
            "a": play("first", position: 100, total: 3600, stamp: 1_700_000_100),
            "b": play("halfway", position: 1800, total: 3600, stamp: 1_700_000_200),
            "c": play("finished", position: 3600, total: 3600, stamp: 1_700_000_300),
            "d": play("fourth", feed: library[1], position: 60, total: 600, stamp: 1_700_000_400),
        ])
    }

    /// Every `/playback/sync` item sent, in order.
    private func sentItems() throws -> [[String: Any]] {
        try MoveStubProtocol.bodies(endingWith: "/playback/sync").flatMap {
            try XCTUnwrap(try JSONSerialization.jsonObject(with: $0) as? [[String: Any]])
        }
    }

    private func isOwnClientWired() -> Bool { (manager.currentSyncClient as AnyObject?) === own }

    // MARK: - The move

    func test_move_uploadsAddsOnly_thenSwitches() async throws {
        try seedWorld()
        let context = container.mainContext
        let hidden = try row("hidden", feed: library[2], played: false)
        let starred = try row("starred", feed: library[2], played: false)
        _ = hidden
        let sync: EpisodeActionSyncService = manager.episodeActionSync
        _ = sync.applyHiddenChanges([HiddenStateChange(guid: "hidden", hidden: true)], origin: .localUserAction)
        _ = sync.applyFavoriteChanges([FavoriteStateChange(guid: starred.guid, favorited: true,
                                                           snapshot: FavoriteEpisodeSnapshot(episode: starred))],
                                      origin: .localUserAction)
        try context.save()
        // The world is seeded and the listener's own client is wired: nothing of it has reached our server.
        XCTAssertEqual(MoveStubProtocol.yourPodsRoutes, [], "nothing of the library is sent before the move is called")
        MoveStubProtocol.reset()

        let count = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)

        XCTAssertEqual(count, 3)
        XCTAssertEqual(MoveStubProtocol.yourPodsRoutes, ["POST /api/yourpods/subscriptions/add",
                                                         "GET /api/yourpods/playback/recent",
                                                         "POST /api/yourpods/playback/sync"],
                       "exactly the library, the pre-read and one history chunk: no /migrate, no removal")
        let addBody = try XCTUnwrap(MoveStubProtocol.bodies(endingWith: "/subscriptions/add").first)
        XCTAssertEqual(Set(try XCTUnwrap(try JSONSerialization.jsonObject(with: addBody) as? [String])), Set(library))
        XCTAssertEqual(try sentItems().count, 4)
        XCTAssertFalse(MoveStubProtocol.recorded.contains { $0.host == Self.ownHost }, "the listener's server is not contacted")
        XCTAssertEqual(settings.activeProfileId, yourPods.id)
        XCTAssertTrue((manager.currentSyncClient as AnyObject?) === pro)
        XCTAssertTrue(try XCTUnwrap(urls(of: yourPods.id)).isSuperset(of: library))
        XCTAssertTrue(pendingAdds(of: yourPods.id).isSuperset(of: library))
        XCTAssertEqual(urls(of: gPodder.id), Set(library), "the source profile's set is untouched")
        XCTAssertEqual(Set(sync.pendingHiddenPushes().keys), ["hidden"], "handed to the first YourPods sync")
        XCTAssertEqual(Set(sync.pendingFavoritePushes().keys), ["starred"])
        XCTAssertTrue(sync.completionOutbox.isEmpty, "completions went up with the history, before the switch")
    }

    /// `POST /subscriptions/add` carries at most 100 URLs, and each request is all or nothing.
    func test_aLargeLibrary_goesUpInRequestsOf100() async throws {
        let large = (1...250).map { "https://feeds.example.com/show-\($0).xml" }
        try setURLs(large, of: gPodder.id)
        manager.episodeActionSync.replaceActionMap([:])

        let count = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)

        XCTAssertEqual(count, 250)
        let batches = try MoveStubProtocol.bodies(endingWith: "/subscriptions/add").map {
            try XCTUnwrap(try JSONSerialization.jsonObject(with: $0) as? [String])
        }
        XCTAssertEqual(batches.map(\.count), [100, 100, 50])
        XCTAssertEqual(Set(batches.flatMap { $0 }), Set(large))
        XCTAssertEqual(settings.activeProfileId, yourPods.id)
    }

    func test_aFailedSecondBatch_switchesNothing_andSendsNothingElse() async throws {
        let large = (1...250).map { "https://feeds.example.com/show-\($0).xml" }
        try setURLs(large, of: gPodder.id)
        manager.episodeActionSync.replaceActionMap(["a": play("first", position: 100, total: 3600, stamp: 1_700_000_100)])
        MoveStubProtocol.addStatuses = [2: 500]

        do {
            _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)
            XCTFail("the second batch failed")
        } catch let error as PodcastManager.PromotionError {
            guard case .uploadFailed = error else { return XCTFail("expected uploadFailed, got \(error)") }
        }

        XCTAssertEqual(MoveStubProtocol.yourPodsRoutes, ["POST /api/yourpods/subscriptions/add",
                                                         "POST /api/yourpods/subscriptions/add"],
                       "no third batch, and no history")
        XCTAssertEqual(settings.activeProfileId, gPodder.id)
        XCTAssertTrue(isOwnClientWired())
        XCTAssertNil(urls(of: yourPods.id))
        XCTAssertEqual(urls(of: gPodder.id), Set(large))
    }

    /// The promotions' backstop: a locked device moves nothing and contacts no server, so `setSyncClient` can never refuse
    /// the client after an upload and leave a half switch.
    func test_EDGE_aLockedDevice_movesNothing_andContactsNoServer() async throws {
        final class Refusing: SyncAdmission {
            func admits(_ client: any SyncClient) -> Bool { false }
            func serverReportedAccountLocked() {}
        }
        try seedWorld()
        let admission = Refusing()
        manager.syncAdmission = admission

        do {
            _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)
            XCTFail("sync is locked")
        } catch let error as SyncUnlockError {
            XCTAssertEqual(error, .locked)
        }

        XCTAssertTrue(MoveStubProtocol.recorded.isEmpty)
        XCTAssertEqual(settings.activeProfileId, gPodder.id)
        XCTAssertTrue(pendingAdds(of: yourPods.id).isEmpty, "nothing is written for the YourPods profile either")
        withExtendedLifetime(admission) {}
    }

    // MARK: - Refusals, and a switch that cannot be undone halfway

    /// A client for another server resolves no discovery owner for the YourPods profile, so its publication would switch and
    /// publish no lease. Refused before anything is sent.
    func test_EDGE_aClientForAnotherServer_isRefusedBeforeAnyUpload() async throws {
        try seedWorld()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MoveStubProtocol.self]
        let elsewhere = YourPodsProClient(baseUrl: "https://elsewhere.move-test.invalid", authProvider: StubAuthProvider(),
                                          session: URLSession(configuration: config))

        do {
            _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: elsewhere, defaults: defaults)
            XCTFail("the client does not talk to the YourPods profile's server")
        } catch let error as PodcastManager.PromotionError {
            XCTAssertEqual(error, .profileNotFound)
        }

        XCTAssertTrue(MoveStubProtocol.recorded.isEmpty, "nothing sent")
        XCTAssertEqual(settings.activeProfileId, gPodder.id)
        XCTAssertTrue(isOwnClientWired())
        XCTAssertNil(urls(of: yourPods.id))
        XCTAssertTrue(pendingAdds(of: yourPods.id).isEmpty)
    }

    /// Sync Unlock revoked during the upload: the publication re-asks the gate before its first write, so the listener stays
    /// on their own profile, wired and not paused, instead of the YourPods profile becoming active and paused.
    func test_aGateThatLocksDuringTheUpload_switchesNothing() async throws {
        final class Flipping: SyncAdmission {
            var admit = true
            func admits(_ client: any SyncClient) -> Bool { admit }
            func serverReportedAccountLocked() {}
        }
        try seedWorld()
        let admission = Flipping()
        manager.syncAdmission = admission
        let entered = expectation(description: "the library upload is on the wire")
        MoveStubProtocol.hold(pathSuffix: "/subscriptions/add", entered: entered)
        let move = Task { try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults) }
        await fulfillment(of: [entered], timeout: 10)
        admission.admit = false
        MoveStubProtocol.release()

        do {
            _ = try await move.value
            XCTFail("the gate locked before the switch")
        } catch let error as SyncUnlockError {
            XCTAssertEqual(error, .locked)
        } catch {
            XCTFail("expected SyncUnlockError.locked, got \(error)")
        }
        XCTAssertEqual(settings.activeProfileId, gPodder.id, "nothing switched")
        XCTAssertTrue(isOwnClientWired(), "the listener's own client stays wired")
        XCTAssertFalse(manager.isSyncPaused, "and not paused")
        XCTAssertEqual(manager.episodeActionSync.effectiveProfileId, gPodder.id, "the action scope stays the listener's")
        XCTAssertNil(urls(of: yourPods.id))
        // Refused before the publication started: the listener's profile keeps its discovery lease, so its next refresh runs.
        admission.admit = true
        XCTAssertNotNil(manager.captureDiscoveryLease(), "the listener's profile keeps its discovery lease")
        _ = await manager.refreshAllFeeds()
        XCTAssertFalse(manager.discoveryBindingUnavailable, "a refresh of the listener's profile is not refused")
        withExtendedLifetime(admission) {}
    }

    /// The gate locks while the publication waits for entered discovery work: the publication's own check refuses before
    /// its first write. (The listener's discovery lease is closed by then.)
    func test_aGateThatLocksDuringThePublication_switchesNothing() async throws {
        final class Flipping: SyncAdmission {
            var admit = true
            func admits(_ client: any SyncClient) -> Bool { admit }
            func serverReportedAccountLocked() {}
        }
        try seedWorld()
        let admission = Flipping()
        manager.syncAdmission = admission
        manager.discoveryCoordinator.publicationRequested = { _ in admission.admit = false }
        defer { manager.discoveryCoordinator.publicationRequested = nil }

        do {
            _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)
            XCTFail("the gate locked during the publication")
        } catch let error as SyncUnlockError {
            XCTAssertEqual(error, .locked)
        } catch {
            XCTFail("expected SyncUnlockError.locked, got \(error)")
        }
        XCTAssertEqual(settings.activeProfileId, gPodder.id, "nothing switched")
        XCTAssertTrue(isOwnClientWired())
        XCTAssertFalse(manager.isSyncPaused)
        XCTAssertEqual(manager.episodeActionSync.effectiveProfileId, gPodder.id)
        XCTAssertNil(urls(of: yourPods.id))
        withExtendedLifetime(admission) {}
    }

    /// Once the switch is published the move never throws: a cancellation that lands during the switch cannot leave the
    /// YourPods profile active with its hidden and starred episodes never handed over (a retry would be refused, the
    /// profile being active by then).
    func test_aCancelDuringTheSwitch_stillHandsOverHiddenAndStarred_andReturns() async throws {
        try seedWorld()
        let starred = try row("starred", feed: library[2], played: false)
        try row("hidden", feed: library[2], played: false)
        let sync: EpisodeActionSyncService = manager.episodeActionSync
        _ = sync.applyHiddenChanges([HiddenStateChange(guid: "hidden", hidden: true)], origin: .localUserAction)
        _ = sync.applyFavoriteChanges([FavoriteStateChange(guid: starred.guid, favorited: true,
                                                           snapshot: FavoriteEpisodeSnapshot(episode: starred))],
                                      origin: .localUserAction)
        let move = Task { try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults) }
        // Cancels the move at the moment the publication writes the active profile.
        withObservationTracking({ _ = settings.activeProfileId }, onChange: { move.cancel() })

        let count = try await move.value

        XCTAssertTrue(move.isCancelled, "precondition: the move was cancelled during the switch")
        XCTAssertEqual(count, 3)
        XCTAssertEqual(settings.activeProfileId, yourPods.id)
        XCTAssertEqual(Set(sync.pendingHiddenPushes().keys), ["hidden"])
        XCTAssertEqual(Set(sync.pendingFavoritePushes().keys), ["starred"])
    }

    /// The listener's own sync is cancelled after both uploads and before the switch (brief order), not before the uploads:
    /// a sync of theirs in flight while the library goes up is left to finish.
    func test_theListenersRunningSync_isNotCancelledByTheUpload_butIsBeforeTheSwitch() async throws {
        try seedWorld()
        func isCancellation(_ result: Result<[URLRewriteConflict], Error>) -> Bool {
            if case .failure(let error) = result { return error.isCancellationError }
            return false
        }
        // 1. While the library upload is on the wire, the listener's sync is not cancelled.
        let ownEntered = expectation(description: "the listener's sync is on the wire")
        MoveStubProtocol.hold(host: Self.ownHost, entered: ownEntered)
        let ownSync = Task { () -> Result<[URLRewriteConflict], Error> in
            do { return .success(try await manager.syncSubscriptions()) } catch { return .failure(error) }
        }
        await fulfillment(of: [ownEntered], timeout: 10)
        let addEntered = expectation(description: "the library upload is on the wire")
        MoveStubProtocol.hold(pathSuffix: "/subscriptions/add", entered: addEntered)
        let move = Task { try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults) }
        await fulfillment(of: [addEntered], timeout: 10)
        MoveStubProtocol.release(host: Self.ownHost)
        let duringUpload = await ownSync.value
        XCTAssertFalse(isCancellation(duringUpload), "the upload does not cancel the listener's sync: \(duringUpload)")
        MoveStubProtocol.release()
        _ = try await move.value

        // 2. A sync of theirs still running when the uploads are done is cancelled before the switch.
        MoveStubProtocol.reset()
        settings.activeProfileId = gPodder.id
        manager.switchActiveProfile(to: gPodder.id)
        manager.setSyncClient(own, deviceId: "phone")
        UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(yourPods.id)")
        let ownEnteredAgain = expectation(description: "the listener's sync is on the wire again")
        MoveStubProtocol.hold(host: Self.ownHost, entered: ownEnteredAgain)
        let ownSyncAgain = Task { () -> Result<[URLRewriteConflict], Error> in
            do { return .success(try await manager.syncSubscriptions()) } catch { return .failure(error) }
        }
        await fulfillment(of: [ownEnteredAgain], timeout: 10)
        _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)
        let atTheSwitch = await ownSyncAgain.value
        XCTAssertTrue(isCancellation(atTheSwitch), "cancelled before the switch: \(atTheSwitch)")
        MoveStubProtocol.release()
    }

    // MARK: - A refusal inside the publication gives the listener's profile its lease back

    /// The listener's own sync state, as comparable text: library, pending pushes, cursors, the action outbox and map.
    private func ownState() throws -> [String: String] {
        let standard = UserDefaults.standard
        var state: [String: String] = [:]
        for prefix in ["subscriptionUrls_", "pendingSubscriptionAdds_", "pendingSubscriptionRemovals_", "pendingHiddenPushes_",
                       "pendingFavoritePushes_", "lastSubscriptionSync_", "lastEpisodeActionSync_",
                       EpisodeActionSyncService.cursorTokenKeyPrefix] {
            state[prefix] = standard.object(forKey: prefix + gPodder.id).map { String(describing: $0) } ?? "absent"
        }
        func sortedJSON(_ url: URL) -> String {
            guard let data = try? Data(contentsOf: url), let object = try? JSONSerialization.jsonObject(with: data),
                  let sorted = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "absent" }
            return String(decoding: sorted, as: UTF8.self)
        }
        state["outbox"] = sortedJSON(outboxURL)
        state["actionMap"] = sortedJSON(EpisodeActionSyncService.actionMapFileURL(forProfile: gPodder.id))
        state["completions"] = sortedJSON(EpisodeActionSyncService.completionOutboxFileURL(forProfile: gPodder.id))
        state["baselines"] = sortedJSON(baselineURL)
        return state
    }

    /// After the move refused inside its publication: the listener's profile is active and wired, holds a current
    /// discovery lease, nothing of it was written, and its next sync reaches its orchestrator and completes.
    private func assertTheListenersProfileRunsOn(stateBefore: [String: String], _ label: String) async throws {
        XCTAssertEqual(settings.activeProfileId, gPodder.id, "\(label): nothing switched")
        XCTAssertTrue(isOwnClientWired(), "\(label): the listener's own client stays wired")
        XCTAssertFalse(manager.isSyncPaused, "\(label): not paused")
        XCTAssertEqual(manager.episodeActionSync.effectiveProfileId, gPodder.id, "\(label)")
        XCTAssertNil(urls(of: yourPods.id), "\(label)")
        let lease = manager.captureDiscoveryLease()
        XCTAssertNotNil(lease, "\(label): the listener's profile holds its discovery lease again")
        if let lease { XCTAssertTrue(manager.discoveryCoordinator.isCurrent(lease), "\(label): a current one") }
        XCTAssertEqual(try ownState(), stateBefore, "\(label): nothing of the listener's profile was written")

        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio)
        player.podcastManager = manager
        let downloads = DownloadManager()
        manager.downloadManager = downloads
        MoveStubProtocol.reset()
        let outcome = await manager.refreshAndSyncReportingOutcome(playerManager: player, downloadManager: downloads,
                                                                   settingsManager: settings)
        XCTAssertTrue(outcome.completed, "\(label): the listener's next sync completes")
        XCTAssertTrue(MoveStubProtocol.recorded.contains { $0.host == Self.ownHost },
                      "\(label): it reached the gPodder orchestrator, which asked the listener's server")
    }

    /// The listener's profile seeded with state of its own, and a world the gPodder sync can run against offline (no
    /// `Podcast` rows, so no feed is fetched).
    private func seedListenersState() throws {
        try setURLs(library, of: gPodder.id)
        manager.episodeActionSync.replaceActionMap([
            "a": play("first", position: 100, total: 3600, stamp: 1_700_000_100),
            "b": play("second", position: 200, total: 3600, stamp: 1_700_000_200),
        ])
        manager.episodeActionSync.forcePersistActionMap()
        UserDefaults.standard.set(1234, forKey: "lastSubscriptionSync_\(gPodder.id)")
        UserDefaults.standard.set(["https://feeds.example.com/pending-removal.xml"],
                                  forKey: "pendingSubscriptionRemovals_\(gPodder.id)")
    }

    func test_aGateFlipInsideThePublication_givesTheListenersProfileItsLeaseBack() async throws {
        final class Flipping: SyncAdmission {
            var admit = true
            func admits(_ client: any SyncClient) -> Bool { admit }
            func serverReportedAccountLocked() {}
        }
        try seedListenersState()
        let admission = Flipping()
        manager.syncAdmission = admission
        let before = try ownState()
        manager.discoveryCoordinator.publicationRequested = { owner in
            if owner != nil, owner?.contains(self.yourPods.id) == true { admission.admit = false }
        }

        do {
            _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)
            XCTFail("the gate locked during the publication")
        } catch let error as SyncUnlockError {
            XCTAssertEqual(error, .locked, "the original refusal is thrown")
        }
        manager.discoveryCoordinator.publicationRequested = nil
        admission.admit = true

        try await assertTheListenersProfileRunsOn(stateBefore: before, "gate flip")
        withExtendedLifetime(admission) {}
    }

    func test_theTargetChangingInsideThePublication_givesTheListenersProfileItsLeaseBack() async throws {
        try seedListenersState()
        let before = try ownState()
        var renamed = yourPods
        renamed.name = "Renamed meanwhile"
        let edited = try JSONEncoder().encode([gPodder, renamed])
        manager.discoveryCoordinator.publicationRequested = { [defaults] owner in
            if owner?.contains(self.yourPods.id) == true { defaults?.set(edited, forKey: "serverProfiles") }
        }

        do {
            _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)
            XCTFail("the target changed during the publication")
        } catch is CancellationError {
        }
        manager.discoveryCoordinator.publicationRequested = nil

        try await assertTheListenersProfileRunsOn(stateBefore: before, "target changed")
    }

    func test_aCancelInsideThePublication_givesTheListenersProfileItsLeaseBack() async throws {
        try seedListenersState()
        let before = try ownState()
        var move: Task<Int, Error>?
        manager.discoveryCoordinator.publicationRequested = { owner in
            if owner?.contains(self.yourPods.id) == true { move?.cancel() }
        }
        move = Task { try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults) }

        do {
            _ = try await move?.value
            XCTFail("the move was cancelled during the publication")
        } catch is CancellationError {
        }
        manager.discoveryCoordinator.publicationRequested = nil

        try await assertTheListenersProfileRunsOn(stateBefore: before, "cancelled")
    }

    /// The listener switches profiles while the move's publication waits for entered discovery work. Their switch supersedes
    /// the move's publication: it completes with its own lease and is not cancelled, the move throws, and no publication of
    /// the listener's old profile follows that could take the new profile's lease or cancel its switch.
    func test_aUserSwitchDuringTheMovesPublication_completes_andNothingIsPublishedAfterIt() async throws {
        try seedListenersState()
        let other = ServerProfile(id: "move-test-Z-\(runID)", name: "Other Nextcloud", baseUrl: "https://other.move-test.invalid",
                                  username: "me", deviceId: "phone", profileType: .gpodder)
        defaults.set(try JSONEncoder().encode([gPodder, yourPods, other]), forKey: "serverProfiles")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MoveStubProtocol.self]
        let otherClient = GPodderClient(baseUrl: "https://other.move-test.invalid", username: "me", password: "pw",
                                        deviceId: "phone", session: URLSession(configuration: config))
        // An operation of the listener's profile inside a discovery commit: every publication waits for it.
        let lease = try XCTUnwrap(manager.captureDiscoveryLease())
        let gate = DownloadTestGate()
        let entered = expectation(description: "the listener's operation entered its commit")
        let held = Task { try await manager.discoveryCoordinator.withCommit(lease) { entered.fulfill(); await gate.wait() } }
        await fulfillment(of: [entered], timeout: 10)

        let yourPodsKey = EpisodeDiscoveryOwner.key(profile: yourPods, activeProfileID: yourPods.id)
        let otherKey = EpisodeDiscoveryOwner.key(profile: other, activeProfileID: other.id)
        var requested: [String?] = []
        var userSwitch: Task<EpisodeDiscoveryLease?, Error>?
        let switchRequested = expectation(description: "the user's switch is waiting too")
        manager.discoveryCoordinator.publicationRequested = { [self] owner in
            requested.append(owner)
            if owner == otherKey { switchRequested.fulfill() }
            guard owner == yourPodsKey, userSwitch == nil else { return }
            // ProfileSelectionView.commitProfile's publication (an edited profile retires its old owner, so it has a
            // preparation step), arriving while the move's waits.
            userSwitch = Task {
                try await manager.withDiscoveryBindingPublication(profile: other, activeProfileID: other.id, client: otherClient,
                                                                  retiringOwners: ["move-test-retired-\(runID)"]) {
                    guard ServerProfile.loadSaved(from: defaults).contains(other) else {
                        throw PodcastManager.DiscoveryPublicationError.savedProfilesChanged
                    }
                    settings.activeProfileId = other.id
                    manager.switchActiveProfile(to: other.id)
                    manager.setSyncClient(otherClient, deviceId: other.deviceId)
                    manager.loadSubscriptions()
                }
            }
        }
        let move = Task { try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults) }
        await fulfillment(of: [switchRequested], timeout: 10)
        await gate.open()
        _ = try? await held.value
        let moveResult = await move.result
        let switchLease = try await XCTUnwrap(userSwitch).value
        manager.discoveryCoordinator.publicationRequested = nil
        manager.switchActiveProfile(to: gPodder.id)

        if case .success = moveResult { XCTFail("the move was superseded by the user's switch") }
        XCTAssertEqual(settings.activeProfileId, other.id, "the user's switch completed")
        let current = try XCTUnwrap(switchLease, "with its own lease")
        XCTAssertTrue(manager.discoveryCoordinator.isCurrent(current), "and keeps it")
        XCTAssertEqual(requested, [yourPodsKey, otherKey], "no publication follows the user's switch")
        XCTAssertNil(urls(of: yourPods.id), "the move wrote nothing for the YourPods profile")
        try? FileManager.default.removeItem(at: EpisodeActionSyncService.actionMapFileURL(forProfile: other.id))
        try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: other.id))
    }

    func test_aFailedUpload_switchesNothing_table() async throws {
        let rows: [(name: String, arrange: () -> Void, expected: PodcastManager.PromotionError)] = [
            ("library 500", { MoveStubProtocol.addStatuses = [1: 500] }, .uploadFailed("")),
            ("library 403 pending", { MoveStubProtocol.addStatuses = [1: 403] }, .uploadPending),
            ("pre-read 500", { MoveStubProtocol.recentStatus = 500 }, .uploadFailed("")),
            ("pre-read 403 pending", { MoveStubProtocol.recentStatus = 403 }, .uploadPending),
            ("history 500", { MoveStubProtocol.playbackAnswers = [1: .status(500)] }, .uploadFailed("")),
            ("history 403 pending", { MoveStubProtocol.playbackAnswers = [1: .status(403)] }, .uploadPending),
            ("history 400", { MoveStubProtocol.playbackAnswers = [1: .status(400)] }, .uploadFailed("")),
            ("no accepted[]", { MoveStubProtocol.playbackAnswers = [1: .noAccepted, 2: .noAccepted, 3: .noAccepted] },
             .uploadFailed("")),
            ("one item never acknowledged", { MoveStubProtocol.neverAcknowledged = [self.audio("halfway")] },
             .uploadFailed("")),
        ]
        try seedWorld()
        for row in rows {
            MoveStubProtocol.reset()
            row.arrange()
            do {
                _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)
                XCTFail("\(row.name): the move must fail")
            } catch let error as PodcastManager.PromotionError {
                switch (error, row.expected) {
                case (.uploadFailed, .uploadFailed), (.uploadPending, .uploadPending): break
                default: XCTFail("\(row.name): expected \(row.expected), got \(error)")
                }
            } catch {
                XCTFail("\(row.name): expected \(row.expected), got \(error)")
            }
            XCTAssertEqual(settings.activeProfileId, gPodder.id, "\(row.name): nothing switched")
            XCTAssertTrue(isOwnClientWired(), "\(row.name): the listener's own client stays wired")
            XCTAssertNil(urls(of: yourPods.id), "\(row.name): the YourPods profile's library is unchanged")
            XCTAssertEqual(urls(of: gPodder.id), Set(library), "\(row.name): the listener's library is unchanged")
            XCTAssertFalse(MoveStubProtocol.recorded.contains { $0.host == Self.ownHost }, "\(row.name)")
            XCTAssertFalse(MoveStubProtocol.yourPodsRoutes.contains { $0.contains("migrate") || $0.contains("remove") },
                           "\(row.name)")
        }
    }

    /// The library becomes pending adds of the YourPods profile only inside the switch, so a move that fails (an
    /// upload, or a refusal inside the publication) leaves `pendingSubscriptionAdds_<profile>` exactly as it was, an earlier non-empty
    /// value included. Otherwise a later plain activation of that profile would push a library the listener did not move then. After a
    /// success the first YourPods sync still finds the adds (`test_move_uploadsAddsOnly_thenSwitches`, `test_Scenario_…`).
    func test_aFailedMove_leavesTheTargetsPendingAddsAsTheyWere() async throws {
        final class Flipping: SyncAdmission {
            var admit = true
            func admits(_ client: any SyncClient) -> Bool { admit }
            func serverReportedAccountLocked() {}
        }
        let key = "pendingSubscriptionAdds_\(yourPods.id)"
        let target = yourPods.id
        let rows: [(name: String, arrange: (Flipping) -> Void)] = [
            ("library 500", { _ in MoveStubProtocol.addStatuses = [1: 500] }),
            ("pre-read 500, after the library went up", { _ in MoveStubProtocol.recentStatus = 500 }),
            ("history 500", { _ in MoveStubProtocol.playbackAnswers = [1: .status(500)] }),
            ("the gate locks inside the publication", { [manager] admission in
                manager?.discoveryCoordinator.publicationRequested = { owner in
                    if owner?.contains(target) == true { admission.admit = false }
                }
            }),
        ]
        try seedWorld()
        let admission = Flipping()
        manager.syncAdmission = admission
        for earlier in [nil, ["https://feeds.example.com/earlier.xml"]] as [[String]?] {
            for row in rows {
                let name = "\(row.name), earlier \(earlier ?? [])"
                MoveStubProtocol.reset()
                admission.admit = true
                if let earlier { UserDefaults.standard.set(earlier, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
                row.arrange(admission)
                do {
                    _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)
                    XCTFail("\(name): the move must fail")
                } catch {}
                manager.discoveryCoordinator.publicationRequested = nil
                XCTAssertEqual(settings.activeProfileId, gPodder.id, "\(name): nothing switched")
                XCTAssertEqual(UserDefaults.standard.stringArray(forKey: key), earlier, "\(name): the target's pending adds")
            }
        }
        withExtendedLifetime(admission) {}
    }

    /// Unacknowledged items are sent again, a bounded number of times, and only they are.
    func test_anItemLeftOutOfAccepted_isSentAgain_andTheMoveSucceedsWhenItLands() async throws {
        try seedWorld()
        MoveStubProtocol.playbackAnswers = [1: .ackAllExcept([audio("halfway")])]

        _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)

        let bodies = MoveStubProtocol.bodies(endingWith: "/playback/sync")
        XCTAssertEqual(bodies.count, 2)
        let resent = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(bodies.dropFirst().first))
                                   as? [[String: Any]])
        XCTAssertEqual(resent.compactMap { $0["episode_url"] as? String }, [audio("halfway")])
        XCTAssertEqual(settings.activeProfileId, yourPods.id)
    }

    /// The resident profile's own sync state is what its own server still has to receive or resume from: the action outbox,
    /// the completion outbox, the baselines, the action map, the pending hidden, starred and subscription pushes, the
    /// cursors and the 429 pause. The move neither drains nor rewrites any of it, on success or on a failure mid-history.
    /// A hidden and a starred episode are seeded so that a hand-over filed under the wrong profile would show here.
    func test_move_leavesTheListenersOwnQueuesByteIdentical_onSuccess_andOnAFailureMidHistory() async throws {
        let hiddenRow = try row("own-hidden", played: false)
        let starredRow = try row("own-starred", played: false)
        _ = hiddenRow
        let sync: EpisodeActionSyncService = manager.episodeActionSync
        for failsMidHistory in [true, false] {
            MoveStubProtocol.reset()
            settings.activeProfileId = gPodder.id
            UserDefaults.standard.set(gPodder.id, forKey: "activeProfileId")
            manager.switchActiveProfile(to: gPodder.id)
            manager.setSyncClient(own, deviceId: "phone")
            try setURLs(library, of: gPodder.id)
            UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(yourPods.id)")
            var history: [String: EpisodeAction] = [:]
            for n in 1...60 {
                history["e\(n)"] = play("e\(n)", position: 10 * n, total: 3600, stamp: 1_700_000_000 + n)
            }
            manager.episodeActionSync.replaceActionMap(history)
            // An unsent play and an unsent completion of the listener's own profile, waiting for their server.
            let unsent = play("e7", position: 70, total: 3600, stamp: 1_700_000_007)
            sync.enqueueOutboxAction(unsent)
            sync.enqueueCompletion(PendingCompletion(
                podcastUrl: library[0], episodeUrl: audio("e9"), episodeGuid: "e9", durationSec: 3600,
                eventTime: Date(timeIntervalSince1970: 1_700_000_009), positionSec: 3600))
            sync.forcePersistActionMap()
            _ = sync.applyHiddenChanges([HiddenStateChange(guid: "own-hidden", hidden: true)], origin: .localUserAction)
            _ = sync.applyFavoriteChanges([FavoriteStateChange(guid: starredRow.guid, favorited: true,
                                                               snapshot: FavoriteEpisodeSnapshot(episode: starredRow))],
                                          origin: .localUserAction)
            baselines.recordAgreement(episodeUrl: audio("e7"), version: 3, completed: false)
            baselines.persist()
            let standard = UserDefaults.standard
            standard.set(["https://feeds.example.com/pending-add.xml"], forKey: "pendingSubscriptionAdds_\(gPodder.id)")
            standard.set(["https://feeds.example.com/pending-removal.xml"], forKey: "pendingSubscriptionRemovals_\(gPodder.id)")
            standard.set(1234, forKey: "lastSubscriptionSync_\(gPodder.id)")
            standard.set(5678, forKey: "lastEpisodeActionSync_\(gPodder.id)")
            standard.set("own-cursor", forKey: EpisodeActionSyncService.cursorTokenKeyPrefix + gPodder.id)
            let defaultsKeys = ["pendingHiddenPushes_", "pendingFavoritePushes_", "pendingSubscriptionAdds_",
                                "pendingSubscriptionRemovals_", "lastSubscriptionSync_", "lastEpisodeActionSync_",
                                EpisodeActionSyncService.cursorTokenKeyPrefix].map { $0 + gPodder.id }
            func defaultsSnapshot() -> [String: String] {
                Dictionary(uniqueKeysWithValues: defaultsKeys.map { key in
                    (key, standard.object(forKey: key).map { String(describing: $0) } ?? "absent")
                })
            }
            let mapURL = EpisodeActionSyncService.actionMapFileURL(forProfile: gPodder.id)
            let completionsURL = EpisodeActionSyncService.completionOutboxFileURL(forProfile: gPodder.id)
            func json(_ url: URL) throws -> NSObject? { try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSObject }
            let before = (outbox: try Data(contentsOf: outboxURL), baselines: try Data(contentsOf: baselineURL),
                          map: try json(mapURL), completions: try json(completionsURL), defaults: defaultsSnapshot())
            XCTAssertEqual(sync.outbox.count, 1, "precondition: one unsent play for the listener's server")
            XCTAssertEqual(sync.completionOutbox.count, 1, "precondition: one unsent completion")
            XCTAssertEqual(manager.syncBackoff.remaining(), 0, "precondition: no 429 pause")
            // A 429 mid-history: the move's client is not wired, so its Retry-After must not pause the listener's sync.
            if failsMidHistory { MoveStubProtocol.playbackAnswers = [2: .status(429)] }

            do {
                _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)
                if failsMidHistory { XCTFail("the second history chunk failed") }
            } catch {
                if !failsMidHistory { throw error }
            }

            let label = failsMidHistory ? "failure" : "success"
            XCTAssertEqual(MoveStubProtocol.bodies(endingWith: "/playback/sync").count, 2, "\(label): two chunks were sent")
            XCTAssertEqual(try Data(contentsOf: outboxURL), before.outbox, "\(label): the action outbox")
            XCTAssertEqual(try Data(contentsOf: baselineURL), before.baselines, "\(label): the baselines")
            // Every profile switch writes the outgoing profile's map and completion outbox back to their files
            // (`switchProfile`), so after a switch their bytes may be reordered: the same content, compared as JSON.
            XCTAssertEqual(try json(mapURL), before.map, "\(label): the action map")
            XCTAssertEqual(try json(completionsURL), before.completions, "\(label): the completion outbox")
            XCTAssertEqual(defaultsSnapshot(), before.defaults,
                           "\(label): pending hidden, starred and subscription pushes, and the cursors")
            XCTAssertEqual(manager.syncBackoff.remaining(), 0, "\(label): no 429 pause")
            XCTAssertFalse(MoveStubProtocol.recorded.contains { $0.host == Self.ownHost }, "\(label)")
            XCTAssertEqual(settings.activeProfileId, failsMidHistory ? gPodder.id : yourPods.id, label)
            if !failsMidHistory {
                XCTAssertEqual(Set(sync.pendingHiddenPushes().keys), ["own-hidden"], "filed under the YourPods profile")
                XCTAssertEqual(Set(sync.pendingFavoritePushes().keys), ["own-starred"])
            }
        }
    }

    /// The library landed and the history failed: nothing switched. Running the move again finishes it, and sends only
    /// the history that never landed.
    func test_aSecondMove_afterTheHistoryFailed_sendsOnlyWhatNeverLanded_andSwitches() async throws {
        try setURLs(library, of: gPodder.id)
        var history: [String: EpisodeAction] = [:]
        for n in 1...60 { history["e\(n)"] = play("e\(n)", position: n, total: 3600, stamp: 1_700_000_000 + n) }
        manager.episodeActionSync.replaceActionMap(history)
        MoveStubProtocol.playbackAnswers = [2: .status(500)]
        do {
            _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)
            XCTFail("the second history chunk failed")
        } catch let error as PodcastManager.PromotionError {
            guard case .uploadFailed = error else { return XCTFail("expected uploadFailed, got \(error)") }
        }
        XCTAssertEqual(MoveStubProtocol.bodies(endingWith: "/subscriptions/add").count, 1, "the library landed")
        XCTAssertEqual(settings.activeProfileId, gPodder.id)
        let landedFirst = MoveStubProtocol.landed.count
        XCTAssertEqual(landedFirst, 50)

        MoveStubProtocol.playbackAnswers = [:]
        let firstRunSyncs = MoveStubProtocol.bodies(endingWith: "/playback/sync").count
        _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)

        let retryBodies = MoveStubProtocol.bodies(endingWith: "/playback/sync").dropFirst(firstRunSyncs)
        let retried = try retryBodies.flatMap { try XCTUnwrap(try JSONSerialization.jsonObject(with: $0) as? [[String: Any]]) }
        XCTAssertEqual(retried.count, 10, "only the ten that never landed")
        let landed = MoveStubProtocol.landed.compactMap { $0["episode_url"] as? String }
        XCTAssertEqual(landed.count, 60, "nothing landed twice")
        XCTAssertEqual(Set(landed), Set(history.values.map(\.episode)))
        XCTAssertEqual(settings.activeProfileId, yourPods.id)
    }

    func test_EDGE_aServerRowNewerThanEveryAction_sendsNoHistory_andTheMoveSucceeds() async throws {
        try seedWorld()
        for action in manager.episodeActionSync.actionMap.values {
            MoveStubProtocol.serverRows[action.episode] = "2030-01-01T00:00:00.000Z"
        }

        let count = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)

        XCTAssertEqual(count, 3)
        XCTAssertEqual(MoveStubProtocol.yourPodsRoutes, ["POST /api/yourpods/subscriptions/add",
                                                         "GET /api/yourpods/playback/recent"])
        XCTAssertEqual(settings.activeProfileId, yourPods.id)
    }

    // MARK: - What a history item says

    /// `completed: true` follows this device's played state for a show in the moved library, at the position the device
    /// holds: a finish, one inside the completion threshold, and a hand-marked one at 0. Anything else carries no
    /// `completed` key: never `false`.
    func test_completed_isSentForEveryPlayedEpisodeOfTheLibrary_andAbsentOtherwise() async throws {
        let outside = "https://feeds.example.com/not-moved.xml"
        try setURLs(library, of: gPodder.id)
        try row("finished", played: true)
        try row("threshold", played: true)
        try row("marked", played: true)
        try row("halfway", played: false)
        try row("relistened", played: false)
        try row("outside", feed: outside, played: true)
        try row("played-unstamped", played: true)
        manager.episodeActionSync.replaceActionMap([
            "finished": play("finished", position: 3600, total: 3600, stamp: 1_700_000_100),
            "threshold": play("threshold", position: 3550, total: 3600, stamp: 1_700_000_200),
            "marked": play("marked", position: 0, total: 3600, stamp: 1_700_000_300),
            "halfway": play("halfway", position: 1800, total: 3600, stamp: 1_700_000_400),
            "relistened": play("relistened", position: 3600, total: 3600, stamp: 1_700_000_500),
            "outside": play("outside", feed: outside, position: 3600, total: 3600, stamp: 1_700_000_600),
            "played-unstamped": play("played-unstamped", position: 3600, total: 3600, stamp: 0),
        ])

        _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)

        let items = Dictionary(try sentItems().map { (($0["episode_url"] as? String) ?? "", $0) },
                               uniquingKeysWith: { first, _ in first })
        XCTAssertNil(items[audio("played-unstamped")], "no stamp is invented, and nothing goes out unstamped")
        for name in ["finished", "threshold", "marked"] {
            XCTAssertEqual(items[audio(name)]?["completed"] as? Bool, true, name)
        }
        XCTAssertEqual(items[audio("marked")]?["position_sec"] as? Double, 0, "the position the device holds")
        XCTAssertEqual(items[audio("threshold")]?["position_sec"] as? Double, 3550)
        for name in ["halfway", "relistened"] {
            let item = try XCTUnwrap(items[audio(name)], name)
            XCTAssertNil(item["completed"], "\(name): no completed key, never false")
        }
        XCTAssertNil(items[audio("outside")], "a show that is not in the moved library sends nothing, a finished episode included")
        for item in items.values {
            XCTAssertNil(item["base_version"], "versionless")
            XCTAssertNil(item["now_playing"])
            XCTAssertNotNil(item["client_updated_at"], "stamped")
        }
    }

    /// A live run: a play recorded here on a Nextcloud profile, then a sync, then Move, and no `POST /playback/sync`.
    /// Nextcloud's gpoddersync answers every verb uppercased (the test account's server answered `PLAY` on 2026-11-27), and
    /// the pull's echo guard files the server's copy of this device's own play over the local row, verb and all. The move
    /// read only `"play"`, so it found no history and returned before its pre-read.
    func test_Scenario_aPlaySyncedThroughNextcloud_goesUpWithTheMove() async throws {
        try setURLs(library, of: gPodder.id)
        try row("halfway", played: false)
        let stamp = 1_700_000_100   // 2023-11-14T22:15:00Z
        manager.episodeActionSync.enqueueOutboxAction(play("halfway", position: 300, total: 3600, stamp: stamp))
        // The listener's own server echoes the pushed play back as Nextcloud stores it: uppercased, no zone on the stamp.
        MoveStubProtocol.ownActionsBody = """
            {"actions":[{"podcast":"\(library[0])","episode":"\(audio("halfway"))","guid":"halfway","action":"PLAY",\
            "timestamp":"2023-11-14T22:15:00","position":300,"started":0,"total":3600}],"timestamp":\(stamp + 1)}
            """
        _ = try await manager.episodeActionSync.syncEpisodeActions(force: true, strategy: .serverWins)
        XCTAssertEqual(manager.episodeActionSync.actionMap.values.first { $0.episode == audio("halfway") }?.action, "PLAY",
                       "the pull filed the server's copy of the play")
        MoveStubProtocol.reset()

        _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)

        let items = try sentItems()
        XCTAssertEqual(items.count, 1, "the play goes up with the move")
        XCTAssertEqual(items.first?["episode_url"] as? String, audio("halfway"))
        XCTAssertEqual(items.first?["position_sec"] as? Double, 300)
        XCTAssertNil(items.first?["completed"], "an unfinished episode carries no completed key")
        XCTAssertFalse(MoveStubProtocol.recorded.contains { $0.host == Self.ownHost },
                       "the move sends nothing to the listener's own server")
        XCTAssertEqual(settings.activeProfileId, yourPods.id)
    }

    /// A Nextcloud or gPodder pull holds the account's whole history: plays for shows the listener no longer follows, and
    /// plays made in other apps. Only the plays of the library being moved go up. Rows: a followed show (either verb case),
    /// an unfollowed show this device still holds episodes of, and an unfollowed show it has never held.
    func test_theMoveSendsOnlyThePlaysOfTheLibraryBeingMoved() async throws {
        let unfollowed = "https://feeds.example.com/unsubscribed-years-ago.xml"
        let otherApp = "https://feeds.example.com/only-in-antennapod.xml"
        try setURLs(library, of: gPodder.id)
        try row("kept-lower", feed: library[0], played: false)
        try row("kept-upper", feed: library[1], played: false)
        try row("dropped-held", feed: unfollowed, played: true)
        var upper = play("kept-upper", feed: library[1], position: 200, total: 3600, stamp: 1_700_000_200)
        upper = EpisodeAction(podcast: upper.podcast, episode: upper.episode, guid: upper.guid, action: "PLAY",
                              timestamp: upper.timestamp, position: upper.position, started: 0, total: upper.total,
                              device: "phone")
        manager.episodeActionSync.replaceActionMap([
            "kept-lower": play("kept-lower", feed: library[0], position: 100, total: 3600, stamp: 1_700_000_100),
            "kept-upper": upper,
            "dropped-held": play("dropped-held", feed: unfollowed, position: 3600, total: 3600, stamp: 1_700_000_300),
            "dropped-other-app": play("dropped-other-app", feed: otherApp, position: 50, total: 900, stamp: 1_700_000_400),
        ])

        _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)

        XCTAssertEqual(Set(try sentItems().compactMap { $0["episode_url"] as? String }),
                       [audio("kept-lower"), audio("kept-upper")], "only plays of shows in the moved library go up")
        XCTAssertEqual(try sentItems().count, 2)
        XCTAssertFalse(MoveStubProtocol.recorded.contains { $0.host == Self.ownHost },
                       "the move sends nothing to, and changes nothing on, the listener's own server")
        XCTAssertEqual(settings.activeProfileId, yourPods.id)
    }

    /// A history made only of shows the listener does not follow leaves nothing to send: no pre-read, no upload, and the move
    /// still switches.
    func test_EDGE_aHistoryOfUnfollowedShowsOnly_sendsNoHistory_andTheMoveSucceeds() async throws {
        try setURLs(library, of: gPodder.id)
        manager.episodeActionSync.replaceActionMap([
            "gone": play("gone", feed: "https://feeds.example.com/unsubscribed-years-ago.xml", position: 60, total: 600,
                         stamp: 1_700_000_100),
        ])

        let count = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)

        XCTAssertEqual(count, 3)
        XCTAssertEqual(MoveStubProtocol.yourPodsRoutes, ["POST /api/yourpods/subscriptions/add"])
        XCTAssertEqual(settings.activeProfileId, yourPods.id)
    }

    /// An unparseable stamp is read by the server as no stamp at all, so the move encodes `clientUpdatedAt` exactly as the
    /// Force Push upload (`uploadEpisodeActionsRecordingVersions`) does.
    func test_clientUpdatedAt_isEncodedAsTheForcePushUploadEncodesIt() async throws {
        try setURLs(library, of: gPodder.id)
        let action = play("stamped", position: 42, total: 3600, stamp: 1_700_000_123)
        _ = try await pro.uploadEpisodeActionsRecordingVersions([action])
        let forcePush = try XCTUnwrap(try sentItems().first?["client_updated_at"] as? String)
        MoveStubProtocol.reset()
        manager.episodeActionSync.replaceActionMap(["stamped": action])

        _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)

        XCTAssertEqual(try sentItems().first?["client_updated_at"] as? String, forcePush)
        XCTAssertEqual(forcePush, "2023-11-14T22:15:23.000Z")
    }

    // MARK: - Edges

    func test_move_stops_whenTheActiveProfileChangesDuringTheUpload() async throws {
        try seedWorld()
        let entered = expectation(description: "the library upload is on the wire")
        MoveStubProtocol.hold(pathSuffix: "/subscriptions/add", entered: entered)
        let move = Task { try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults) }
        await fulfillment(of: [entered], timeout: 10)
        settings.activeProfileId = "move-test-another-\(runID)"
        MoveStubProtocol.release()

        do {
            _ = try await move.value
            XCTFail("the active profile changed under the move")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertEqual(settings.activeProfileId, "move-test-another-\(runID)")
        XCTAssertNil(urls(of: yourPods.id))
        XCTAssertFalse(MoveStubProtocol.yourPodsRoutes.contains { $0.contains("/playback/") }, "nothing more was sent")
    }

    func test_EDGE_anEmptyLibrary_switches_andSendsNothing() async throws {
        manager.episodeActionSync.replaceActionMap([:])

        let count = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)

        XCTAssertEqual(count, 0)
        XCTAssertEqual(MoveStubProtocol.yourPodsRoutes, [])
        XCTAssertEqual(settings.activeProfileId, yourPods.id)
    }

    func test_EDGE_aProfileThatIsNotASavedInactiveYourPodsProfile_isRefused() async throws {
        try seedWorld()
        let unsaved = ServerProfile(name: "Unsaved", baseUrl: "https://\(Self.yourPodsHost)", username: "x",
                                    profileType: .yourpodsPro)
        for target in [unsaved, gPodder] {
            do {
                _ = try await manager.moveLibraryToYourPods(profile: target, client: pro, defaults: defaults)
                XCTFail("\(target.name): refused")
            } catch let error as PodcastManager.PromotionError {
                XCTAssertEqual(error, .profileNotFound)
            }
        }
        XCTAssertEqual(MoveStubProtocol.recorded.count, 0)
        XCTAssertEqual(settings.activeProfileId, gPodder.id)
    }

    /// The moved shows are pending adds of the YourPods profile, so its first sync's full-list reconciliation (Step 5b)
    /// does not read a show the server does not list yet as deleted on another device.
    func test_Scenario_theFirstYourPodsSync_keepsAMovedShowTheServerDoesNotListYet() async throws {
        try seedWorld()
        for url in library { container.mainContext.insert(Podcast(url: url, title: url)) }
        try container.mainContext.save()

        _ = try await manager.moveLibraryToYourPods(profile: yourPods, client: pro, defaults: defaults)
        // As production's SettingsManager, which writes the standard defaults the manager reads.
        UserDefaults.standard.set(yourPods.id, forKey: "activeProfileId")
        UserDefaults.standard.set(1000, forKey: "lastSubscriptionSync_\(yourPods.id)")
        manager.setSyncClient(DriftSpySyncClient(serverSubscriptions: Array(library.prefix(2)), returnsFullList: true),
                              deviceId: "yourpodssync")
        _ = try await manager.syncSubscriptions()

        XCTAssertTrue(try XCTUnwrap(urls(of: yourPods.id)).isSuperset(of: library))
    }

    // MARK: - Carrying the library

    func test_carryLibrary_unionsTheSet_andMarksOnlyTheNewOnesPending() throws {
        let a = "https://feeds.example.com/a.xml", b = "https://feeds.example.com/b.xml"
        let c = "https://feeds.example.com/c.xml", x = "https://feeds.example.com/x.xml"
        UserDefaults.standard.set(yourPods.id, forKey: "activeProfileId")
        try setURLs([a, b, c], of: yourPods.id)
        try setURLs([a, x], of: gPodder.id)

        let added = manager.carryLibrary(toProfile: gPodder.id, defaults: defaults)

        XCTAssertEqual(added, 2)
        XCTAssertEqual(urls(of: gPodder.id), [a, b, c, x])
        XCTAssertEqual(pendingAdds(of: gPodder.id), [b, c])
        XCTAssertEqual(urls(of: yourPods.id), [a, b, c], "the active profile's set is untouched")
        XCTAssertTrue(MoveStubProtocol.recorded.isEmpty, "it sends nothing")
    }
}

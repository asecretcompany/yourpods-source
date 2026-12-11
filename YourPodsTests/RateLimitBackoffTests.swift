import XCTest
import SwiftData
@testable import YourPods

/// A 429 from the YourPods server means the whole household's IP bucket is empty (one per-IP limiter sits
/// ahead of auth, and every 429 carries `Retry-After`). Until the Retry-After has
/// passed every further sync request is another 429 that keeps the bucket empty for the other devices behind
/// the same address. `SyncBackoff` is where that "not before" is kept, and the client reports into it from
/// its response boundary (gap5-3).
final class RateLimitBackoffTests: XCTestCase {

    // MARK: - The not-before itself

    /// The clamp is 1...300 seconds: a `Retry-After: 0` must still pause, and an absurd one must not freeze
    /// sync for a day.
    func test_note_clampsRetryAfterToOneThroughThreeHundredSeconds() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let cases: [(retryAfter: Int, expectedSeconds: TimeInterval)] = [
            (-5, 1), (0, 1), (1, 1), (60, 60), (300, 300), (301, 300), (86_400, 300),
        ]
        for c in cases {
            let backoff = SyncBackoff()
            backoff.note(retryAfterSec: c.retryAfter, now: now)
            XCTAssertEqual(backoff.remaining(now: now), c.expectedSeconds, "Retry-After \(c.retryAfter)")
        }
    }

    func test_remaining_countsDown_andIsClearOncePassed() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let backoff = SyncBackoff()
        XCTAssertEqual(backoff.remaining(now: now), 0, "nothing noted: clear")
        XCTAssertFalse(backoff.isBlocked(now: now))

        backoff.note(retryAfterSec: 60, now: now)
        XCTAssertTrue(backoff.isBlocked(now: now))
        XCTAssertEqual(backoff.remaining(now: now.addingTimeInterval(45)), 15, accuracy: 0.001)
        XCTAssertFalse(backoff.isBlocked(now: now.addingTimeInterval(60)), "the not-before is a time, not a counter")
        XCTAssertEqual(backoff.remaining(now: now.addingTimeInterval(61)), 0)
    }

    /// EDGE: a shorter answer arriving later must not shorten a pause already running.
    func test_note_neverShortensAPauseThatIsAlreadyRunning() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let backoff = SyncBackoff()
        backoff.note(retryAfterSec: 120, now: now)
        backoff.note(retryAfterSec: 5, now: now.addingTimeInterval(1))
        XCTAssertEqual(backoff.remaining(now: now.addingTimeInterval(1)), 119, accuracy: 0.001)
    }

    /// The pause is a wall-clock time. A clock set back after a 429 must not stretch it: a clamp on the remaining seconds alone
    /// holds the pause at its maximum for the whole set-back. Time here moves ACROSS the set-back, not one instant read.
    func test_aClockSetBackAfterA429_doesNotKeepSyncPaused() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let backoff = SyncBackoff()
        backoff.note(retryAfterSec: 60, now: t0)
        XCTAssertTrue(backoff.isBlocked(now: t0.addingTimeInterval(10)), "before the set-back the pause holds")

        // The user sets the clock back an hour, then time runs on normally for ten minutes.
        let setBack = t0.addingTimeInterval(-3_600)
        for minute in 0...10 {
            let now = setBack.addingTimeInterval(TimeInterval(minute * 60))
            XCTAssertFalse(backoff.isBlocked(now: now), "minute \(minute) after the set-back: the pause is not stretched")
        }
    }

    /// A fresh 429 after a set-back starts its own pause from the new clock; the stale, longer one must not swallow it.
    func test_aNote_afterTheClockWasSetBack_startsAFreshPause() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let backoff = SyncBackoff()
        backoff.note(retryAfterSec: 300, now: t0)

        let setBack = t0.addingTimeInterval(-3_600)
        backoff.note(retryAfterSec: 5, now: setBack)
        XCTAssertEqual(backoff.remaining(now: setBack), 5, accuracy: 0.001)
        XCTAssertFalse(backoff.isBlocked(now: setBack.addingTimeInterval(6)))
    }

    func test_clear_liftsThePause() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let backoff = SyncBackoff()
        backoff.note(retryAfterSec: 60, now: now)
        backoff.clear()
        XCTAssertFalse(backoff.isBlocked(now: now))
    }

    // MARK: - The client reports from its response boundary

    private final class MockURLProtocol: URLProtocol {
        // Concurrency-safety: written on the test's thread before the request starts and read by
        // URLSession's loading thread only while it is in flight. Tests in this class run serially.
        nonisolated(unsafe) static var statusCode = 200
        nonisolated(unsafe) static var headers: [String: String] = [:]
        nonisolated(unsafe) static var responseBody = Data()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: Self.statusCode, httpVersion: nil, headerFields: Self.headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int] = []
        func add(_ seconds: Int) { lock.withLock { values.append(seconds) } }
        var all: [Int] { lock.withLock { values } }
    }

    private func makeClient() -> (YourPodsProClient, Reports) {
        MockURLProtocol.statusCode = 429
        MockURLProtocol.headers = [:]
        MockURLProtocol.responseBody = Data("Too Many Requests\n".utf8)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                       session: URLSession(configuration: config))
        let reports = Reports()
        client.rateLimitHook.set { reports.add($0) }
        return (client, reports)
    }

    /// The 429 on a sync route is reported with its Retry-After, and still throws `.rateLimited` as before.
    func test_429_onASyncRoute_reportsItsRetryAfter_andStillThrows() async {
        let (client, reports) = makeClient()
        MockURLProtocol.headers = ["Retry-After": "60"]
        do {
            _ = try await client.pullSubscriptionChanges(deviceId: "d", since: 0)
            XCTFail("expected a throw")
        } catch let error as YourPodsProError {
            XCTAssertEqual(error, .rateLimited(retryAfterSec: 60))
        } catch { XCTFail("unexpected \(error)") }
        XCTAssertEqual(reports.all, [60])
    }

    /// EDGE: a 429 with no (or unreadable) Retry-After is still a pause: the client's default.
    func test_429_withoutARetryAfter_reportsTheDefault() async {
        for header in [[String: String](), ["Retry-After": "soon"]] {
            let (client, reports) = makeClient()
            MockURLProtocol.headers = header
            _ = try? await client.pullSubscriptionChanges(deviceId: "d", since: 0)
            XCTAssertEqual(reports.all, [10], "headers \(header)")
        }
    }

    /// The wait is RFC 9110 delta-seconds (the Ultra parser's rule) clamped to what `SyncBackoff` applies, so the banner
    /// names the pause that actually runs.
    func test_429_retryAfter_isDeltaSeconds_clampedToTheBackoffRange_table() async {
        for (header, expected) in [("0", 1), ("-5", 10), ("3600", 300), ("60", 60), ("60.0", 10)] {
            let (client, reports) = makeClient()
            MockURLProtocol.headers = ["Retry-After": header]
            do {
                _ = try await client.pullSubscriptionChanges(deviceId: "d", since: 0)
                XCTFail("\(header): expected a throw")
            } catch let error as YourPodsProError {
                XCTAssertEqual(error, .rateLimited(retryAfterSec: expected), "Retry-After \(header)")
            } catch { XCTFail("\(header): unexpected \(error)") }
            XCTAssertEqual(reports.all, [expected], "Retry-After \(header)")
        }
    }

    /// The `/account/*` group has its own, tighter limiter (10 a minute per IP) and these are the user's own
    /// actions: a 429 there says nothing about the sync bucket, so it must not start a sync pause, and the call is
    /// never retried on its own. `/auth/*` is not sync traffic either.
    func test_429_onAccountAndAuthRoutes_isNotReported_butStillThrows() async {
        let calls: [(name: String, call: (YourPodsProClient) async throws -> Void)] = [
            ("export-data", { _ = try await $0.exportAccountData() }),
            ("delete", { try await $0.deleteAccount() }),
            ("change-password", { try await $0.changePassword(currentPassword: "a", newPassword: "b") }),
            ("auth/session", { _ = try await $0.validateSession() }),
        ]
        for c in calls {
            let (client, reports) = makeClient()
            MockURLProtocol.headers = ["Retry-After": "60"]
            do {
                try await c.call(client)
                XCTFail("\(c.name): expected a throw")
            } catch let error as YourPodsProError {
                XCTAssertEqual(error, .rateLimited(retryAfterSec: 60), c.name)
            } catch { XCTFail("\(c.name): unexpected \(error)") }
            XCTAssertEqual(reports.all, [], "\(c.name): a 429 outside the sync routes must not pause sync")
        }
    }

    /// Only a 429 is reported: a 5xx, a 401 and the account lock carry no Retry-After and set no pause.
    func test_otherStatuses_areNotReported() async {
        for status in [401, 403, 500, 503] {
            let (client, reports) = makeClient()
            MockURLProtocol.statusCode = status
            MockURLProtocol.headers = ["Retry-After": "60"]
            _ = try? await client.pullSubscriptionChanges(deviceId: "d", since: 0)
            XCTAssertEqual(reports.all, [], "status \(status)")
        }
    }

    // MARK: - Which failures end a drain

    func test_isSystemic_table() {
        let cases: [(error: Error, systemic: Bool)] = [
            (YourPodsProError.accountLocked, true),
            (YourPodsProError.unauthorized, true),
            (YourPodsProError.sessionRefreshFailed(host: "h", reason: "offline"), true),
            (YourPodsProError.rateLimited(retryAfterSec: 60), true),
            (YourPodsProError.serverError(500), true),
            (YourPodsProError.serverError(503), true),
            // The entry itself, the network, or a tier answer: the rest of a drain can still succeed.
            (YourPodsProError.subscriptionRequired(nil), false),
            (YourPodsProError.forbidden, false),
            (YourPodsProError.httpError(422), false),
            (YourPodsProError.connectionFailed(host: "h", reason: "offline"), false),
            (YourPodsProError.requestCancelled, false),
            (YourPodsProError.conflict, false),
        ]
        for c in cases {
            XCTAssertEqual(YourPodsProError.isSystemic(c.error), c.systemic, "\(c.error)")
        }
    }
}

// MARK: - The sync operations ask before they send

/// What the pause does to the queued work: the outbox flush (which the lifecycle flush and every pull reach) and
/// the completion / hide / favorite drains send nothing while it runs, stop between requests once it starts, and
/// keep every entry for the next trigger after it.
@MainActor
final class RateLimitGatingTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var outboxURL: URL!
    private var completionURL: URL!
    private let profileId = "test-rate-limit-gating"

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
        outboxURL = FileManager.default.temporaryDirectory.appendingPathComponent("rl-outbox-\(UUID().uuidString).json")
        completionURL = FileManager.default.temporaryDirectory.appendingPathComponent("rl-completion-\(UUID().uuidString).json")
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        UserDefaults.standard.removeObject(forKey: "pendingHiddenPushes_\(profileId)")
        UserDefaults.standard.removeObject(forKey: "pendingFavoritePushes_\(profileId)")
        try? FileManager.default.removeItem(at: outboxURL)
        try? FileManager.default.removeItem(at: completionURL)
        manager = nil; context = nil; container = nil
        try await super.tearDown()
    }

    private func makeService(client: any SyncClient, backoff: SyncBackoff?) -> EpisodeActionSyncService {
        let service = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [] },
            syncClientProvider: { client },
            profileIdProvider: { self.profileId },
            deviceIdProvider: { "rl-device" },
            outboxFileURL: outboxURL,
            completionOutboxFileURL: completionURL
        )
        service.syncBackoff = backoff
        return service
    }

    private func action(_ n: Int) -> EpisodeAction {
        EpisodeAction(podcast: "https://example.com/feed", episode: "https://example.com/ep-\(n).mp3",
                      guid: "g-\(n)", action: "play", timestamp: 1_700_000_000 + n, position: 10 + n, started: 0,
                      total: 3600, device: "rl-device")
    }

    private func pending(_ n: Int) -> PendingCompletion {
        PendingCompletion(podcastUrl: "https://example.com/feed", episodeUrl: "https://example.com/ep-\(n).mp3",
                          episodeGuid: "g-\(n)", durationSec: 3600, eventTime: Date(timeIntervalSince1970: 1_700_000_000 + Double(n)))
    }

    // MARK: - The pause is the YourPods server's

    /// A Pro profile's 429 must not hold a gPodder profile's flush: wiring a client that does not talk to the YourPods
    /// server lifts the pause. Re-wiring a Pro client keeps it (the same address, the same bucket).
    func test_wiringAClientThatIsNotTheYourPodsServer_liftsThePause() async {
        let spy = GatingSpy()
        manager.syncBackoff.note(retryAfterSec: 60)
        XCTAssertTrue(manager.syncBackoff.isBlocked(), "precondition")

        manager.setSyncClient(spy, deviceId: "d")        // not a YourPodsProClient: gPodder-shaped
        XCTAssertFalse(manager.syncBackoff.isBlocked())

        manager.syncBackoff.note(retryAfterSec: 60)
        manager.setSyncClient(nil, deviceId: "local")     // Vault
        XCTAssertFalse(manager.syncBackoff.isBlocked())

        manager.syncBackoff.note(retryAfterSec: 60)
        manager.setSyncClient(YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: RateLimitStubAuth()), deviceId: "d")
        XCTAssertTrue(manager.syncBackoff.isBlocked(), "the same Pro server, the same bucket: still paused")
        manager.syncBackoff.clear()
    }

    // MARK: - Outbox flush

    func test_flushOutbox_sendsNothingWhileThePauseRuns_andSendsAfterItIsLifted() async {
        let backoff = SyncBackoff()
        let spy = GatingSpy()
        let service = makeService(client: spy, backoff: backoff)
        service.enqueueOutboxAction(action(1))
        backoff.note(retryAfterSec: 60)

        await service.flushOutbox()
        let during = await spy.uploadBatches
        XCTAssertTrue(during.isEmpty, "no request while the Retry-After runs")
        XCTAssertEqual(service.outbox.count, 1, "the entry stays queued")

        backoff.clear()
        await service.flushOutbox()
        let after = await spy.uploadBatches
        XCTAssertEqual(after.count, 1)
        XCTAssertTrue(service.outbox.isEmpty)
    }

    /// The first chunk's request is the one that meets the 429; the hook arms the pause while it is in flight, and the
    /// chunks behind it must not be sent. 120 entries are three chunks of 50.
    func test_flushOutbox_stopsBetweenChunksOncePauseStarts() async {
        let backoff = SyncBackoff()
        let spy = GatingSpy(onUpload: { backoff.note(retryAfterSec: 60) })
        let service = makeService(client: spy, backoff: backoff)
        for n in 1...120 { service.enqueueOutboxAction(action(n)) }

        await service.flushOutbox()

        let batches = await spy.uploadBatches
        XCTAssertEqual(batches.count, 1, "only the chunk already in flight")
        XCTAssertEqual(service.outbox.count, 70, "the other 70 entries stay queued")
    }

    // MARK: - Completion drain

    func test_drainCompletionOutbox_sendsNothingWhileThePauseRuns() async {
        let backoff = SyncBackoff()
        let spy = GatingSpy()
        let service = makeService(client: spy, backoff: backoff)
        service.enqueueCompletion(pending(1))
        backoff.note(retryAfterSec: 60)

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        let calls = await spy.playbackCalls
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(service.completionOutbox.count, 1)
    }

    /// The pause starts during the first entry's request (a 429 arms it, the entry itself is answered): the entries
    /// behind it wait, rather than being sent into an empty bucket.
    func test_drainCompletionOutbox_stopsBetweenEntriesOncePauseStarts() async {
        let backoff = SyncBackoff()
        let spy = GatingSpy(onPlayback: { backoff.note(retryAfterSec: 60) })
        let service = makeService(client: spy, backoff: backoff)
        for n in 1...3 { service.enqueueCompletion(pending(n)) }

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        let calls = await spy.playbackCalls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(service.completionOutbox.count, 2)
    }

    // MARK: - Hide / favorite drains

    func test_drainPendingHiddenAndFavoritePushes_sendNothingWhileThePauseRuns() async {
        let backoff = SyncBackoff()
        let spy = GatingSpy()
        let service = makeService(client: spy, backoff: backoff)
        service.recordPendingHiddenPush(guid: "g-1", episodeUrl: "https://example.com/ep-1.mp3",
                                        podcastUrl: "https://example.com/feed", hidden: true)
        service.recordPendingFavoritePush(guid: "g-2", episodeUrl: "https://example.com/ep-2.mp3",
                                          podcastUrl: "https://example.com/feed", favorited: true)
        backoff.note(retryAfterSec: 60)

        await service.drainPendingHiddenAndFavoritePushes(using: spy)

        let hides = await spy.hideCalls
        let favorites = await spy.favoriteCalls
        XCTAssertEqual(hides + favorites, 0)
        XCTAssertEqual(service.pendingHiddenGuids(), ["g-1"])
        XCTAssertEqual(service.pendingFavoriteGuids(), ["g-2"])
    }

    /// The pause starts during the first unstar request (a 429 arms it, the request itself is answered): the entries
    /// behind it wait for the next sync, rather than being sent into an empty bucket.
    func test_drainPendingUnstars_stopsBetweenRequestsOncePauseStarts() async {
        let backoff = SyncBackoff()
        let spy = GatingSpy(onUnfavorite: { backoff.note(retryAfterSec: 60) })
        let service = makeService(client: spy, backoff: backoff)
        service.recordPendingFavoritePushes((0..<250).map {
            (guid: "g-\($0)", episodeUrl: "https://example.com/ep-\($0).mp3", podcastUrl: "https://example.com/feed", favorited: false)
        })

        await service.drainPendingHiddenAndFavoritePushes(using: spy)

        let unfavorites = await spy.unfavoriteBatchSizes
        XCTAssertEqual(unfavorites, [200])
        XCTAssertEqual(service.pendingFavoriteGuids().count, 50)
    }
}

/// A client that counts what reaches it and can arm a pause from inside a request, the way the real client's hook
/// does when the 429 it is answering arrives.
private actor GatingSpy: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }
    private(set) var uploadBatches: [[EpisodeAction]] = []
    private(set) var playbackCalls = 0
    private(set) var hideCalls = 0
    private(set) var favoriteCalls = 0
    private(set) var unfavoriteBatchSizes: [Int] = []
    private let onUpload: (@Sendable () -> Void)?
    private let onPlayback: (@Sendable () -> Void)?
    private let onUnfavorite: (@Sendable () -> Void)?

    init(onUpload: (@Sendable () -> Void)? = nil, onPlayback: (@Sendable () -> Void)? = nil,
         onUnfavorite: (@Sendable () -> Void)? = nil) {
        self.onUpload = onUpload
        self.onPlayback = onPlayback
        self.onUnfavorite = onUnfavorite
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        uploadBatches.append(actions)
        onUpload?()
        return []
    }

    func syncPlayback(
        podcastUrl: String, episodeUrl: String, episodeGuid: String?, positionSec: Double?, durationSec: Double?,
        nowPlaying: Bool?, completed: Bool?, deviceId: String?, clientUpdatedAt: Date?, baseVersion: Int64?,
        metadata: PlaybackRowMetadata?
    ) async throws -> ProPlaybackSyncResponse? {
        playbackCalls += 1
        onPlayback?()
        return nil
    }

    func hideEpisodes(_ episodes: [ProHideEpisodeRequest]) async throws { hideCalls += 1 }
    func favoriteEpisodes(_ episodes: [ProFavoriteEpisodeRequest]) async throws { favoriteCalls += 1 }
    func unfavoriteEpisodes(_ episodeUrls: [String]) async throws {
        unfavoriteBatchSizes.append(episodeUrls.count)
        onUnfavorite?()
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

private final class RateLimitStubAuth: AuthProvider, @unchecked Sendable {
    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { "test@example.com" }
    func signIn(email: String, password: String) async throws -> String { "stub-token" }
    func createUser(email: String, password: String) async throws -> String { "stub-token" }
    func getValidToken() async throws -> String { "stub-token" }
    func signOut() async {}
}

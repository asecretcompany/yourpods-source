import XCTest
import SwiftData
@testable import YourPods

/// Audit SYNC-13: the per-track episode-action pull stands aside while a sync pipeline runs.
///
/// `ProSyncOrchestrator` pulls `/playback/recent`, applies the window it pulled and commits that window's
/// cursor, with the feed refresh in between. `PlayerManager.syncPlaybackState` pulls the same endpoint on every
/// track change, on launch and on a warm open, and it shares the service's single "last pulled window" slot. A
/// pull that landed inside the cycle replaced the window and the pending cursor the cycle was about to commit,
/// and applied a window of its own to Up Next. `BackgroundRefreshService.shouldPerformPlayedStatePull` already
/// declines a warm-open pull while a pipeline is in flight; the per-track pull now follows the same rule.
///
/// What a skipped pull costs: the Pro staged-played apply and the Up Next prune that follow it, and the
/// `.serverWins` catch-up of the loaded episode, are skipped with it. The cycle prunes after its own pull, and a
/// skipped catch-up only leaves the local position.
@MainActor
final class TrackChangePullOverlapTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private var client: YourPodsProClient!
    private var fetcher: OrderLoggingFeedFetcher!
    private var pullReturned = false

    private let testProfileId = "test-track-change-overlap"
    private let feedUrl = "https://overlap.example.com/feed"
    private let seededCursor = "2026-09-01T00:00:00Z"
    /// The cursor of the window the sync cycle pulls (A finished elsewhere).
    private let cycleCursor = "2026-09-30T10:00:01Z"
    /// The cursor of the window any later pull would be served (B finished elsewhere).
    private let laterCursor = "2026-09-30T11:00:01Z"
    private let recentPath = "/playback/recent"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        OverlapURLProtocol.reset()
        fetcher = OrderLoggingFeedFetcher(log: OrderLog())
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        let profile = ServerProfile(id: testProfileId, name: "Pro", baseUrl: "https://api.yourpods.app",
                                    username: "test", deviceId: "test-device", profileType: .yourpodsPro,
                                    proProfileName: "trackoverlap")
        UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
        UserDefaults.standard.set(seededCursor, forKey: "lastEpisodeActionSyncToken_\(testProfileId)")
        // This profile's one-time hidden re-read is behind it, under its own account binding: with a stored cursor and no
        // flag, the cycle would read the account whole once more, a `/playback/recent` request these tests would count.
        UserDefaults.standard.set(true, forKey: EpisodeActionSyncService.hiddenRereadDoneKeyPrefix + testProfileId)
        UserDefaults.standard.set(EpisodeDiscoveryOwner.key(profile: profile, activeProfileID: testProfileId),
                                  forKey: EpisodeActionSyncService.hiddenRereadBindingKeyPrefix + testProfileId)
        UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")

        manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        settingsManager = SettingsManager.withTestAccounts()
        downloadManager = DownloadManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.settingsManager = settingsManager
        manager.playerManager = playerManager
        manager.settingsManager = settingsManager
        manager.downloadManager = downloadManager

        let podcast = Podcast(url: feedUrl, title: "Overlap Show")
        context.insert(podcast)
        for guid in ["A", "B"] {
            context.insert(Episode(guid: guid, title: "Episode \(guid)", audioUrl: audioUrl(guid),
                                   pubDate: Date(timeIntervalSinceNow: -86_400), durationSeconds: 3600,
                                   podcast: podcast))
        }
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [OverlapURLProtocol.self]
        client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: OverlapStubAuth(),
                                   session: URLSession(configuration: sessionConfig))
    }

    override func tearDown() async throws {
        OverlapURLProtocol.releaseHeld()
        playerManager?.cancelInFlightPlaybackSync()
        manager?.clearProfileData(profileId: testProfileId)
        client = nil
        fetcher = nil
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        context = nil
        container = nil
        clearTestDefaults()
        try await super.tearDown()
    }

    // MARK: - Fixture

    private func clearTestDefaults() {
        for key in ["activeProfileId", "serverProfiles", "subscriptionUrls_\(testProfileId)",
                    "lastSubscriptionSync_\(testProfileId)", "lastEpisodeActionSync_\(testProfileId)",
                    "lastEpisodeActionSyncToken_\(testProfileId)", "pendingSubscriptionAdds_\(testProfileId)",
                    EpisodeActionSyncService.hiddenRereadDoneKeyPrefix + testProfileId,
                    EpisodeActionSyncService.hiddenRereadBindingKeyPrefix + testProfileId,
                    "pendingSubscriptionFetches_\(testProfileId)", "pendingSubscriptionRemovals_\(testProfileId)",
                    "episodeActionMap", "syncConflictCounts", "syncConflictStrategy", "defaultAutoQueueMode",
                    "proQueueVersion", "hasCompletedInitialQueuePull", "proQueueSyncCompleted"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    private func audioUrl(_ guid: String) -> String { "https://overlap.example.com/\(guid).mp3" }

    private func item(_ guid: String) -> QueueItem {
        QueueItem(id: guid, title: "Episode \(guid)", podcastTitle: "Overlap Show", audioUrl: audioUrl(guid),
                  artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0, podcastUrl: feedUrl, pubDate: nil)
    }

    private func isPlayed(_ guid: String) -> Bool {
        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })
        return (try? context.fetch(descriptor).first?.isPlayed) ?? false
    }

    /// A `/playback/recent` body in which `guid` was completed elsewhere, with its cursor.
    private func completedWindow(_ guid: String, cursor: String) -> String {
        let state = #"{"podcastUrl":"\#(feedUrl)","episodeUrl":"\#(audioUrl(guid))","episodeGuid":"\#(guid)","positionSec":3600,"durationSec":3600,"updatedAt":"2026-09-30T10:00:00Z","clientUpdatedAt":"2026-09-30T10:00:00Z","completed":true}"#
        return #"{"states":[\#(state)],"timestamp":"\#(cursor)"}"#
    }

    private var storedCursor: String? {
        UserDefaults.standard.string(forKey: "lastEpisodeActionSyncToken_\(testProfileId)")
    }

    private var recentRequests: Int { OverlapURLProtocol.requestCount(forPath: recentPath) }

    /// Wires the client the way the app does, then awaits the launch pull `setSyncClient` starts (an empty
    /// window), so it cannot land inside the cycle a test measures.
    private func wireAndDrainLaunchPull() async {
        manager.setSyncClient(client, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        OverlapURLProtocol.resetRequests()
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for: \(what)"); return }
            await Task.yield()
        }
    }

    /// Parks a foreground sync cycle inside its `/playback/recent` pull, runs `pull` while it is parked, and
    /// checks what the server was asked and what the cycle applied once it is released.
    ///
    /// The first pull of the endpoint is served the window with A finished; any later one would be served a
    /// different window (B finished, another cursor), so a second pull is visible in the request count and
    /// again in what lands in Up Next and in the cursor.
    private func assertPullStandsAsideForTheCycle(_ name: String,
                                                  pull: @escaping @MainActor () async -> Void) async {
        await wireAndDrainLaunchPull()
        OverlapURLProtocol.setBodies([completedWindow("A", cursor: cycleCursor),
                                      completedWindow("B", cursor: laterCursor)], forPath: recentPath)
        audioManager.replaceQueue([item("A"), item("B")])
        OverlapURLProtocol.holdPath(recentPath)

        let cycle = Task {
            await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                         settingsManager: settingsManager, strategy: .ask, isBackground: false)
        }
        await waitUntil("[\(name)] the cycle to park inside its pull") { OverlapURLProtocol.isHolding }
        XCTAssertTrue(manager.hasSyncPipelineInFlight, "precondition [\(name)]: the cycle is a sync pipeline in flight")
        XCTAssertEqual(recentRequests, 1, "precondition [\(name)]: the cycle's own pull is the only one so far")

        // The pull under test runs against the parked cycle. If it reaches the server its request parks too,
        // so wait for it to return OR to ask, and never await it before the release.
        pullReturned = false
        let overlapping = Task {
            await pull()
            pullReturned = true
        }
        await waitUntil("[\(name)] the overlapping pull to return or to reach the server") {
            pullReturned || recentRequests >= 2
        }
        XCTAssertEqual(recentRequests, 1,
                       "[\(name)] a pull must not go to the server while a sync pipeline is pulling the same window — paths: \(OverlapURLProtocol.requestPaths)")

        OverlapURLProtocol.releaseHeld()
        _ = await cycle.value
        await overlapping.value

        XCTAssertEqual(recentRequests, 1, "[\(name)] the endpoint was pulled once in all — paths: \(OverlapURLProtocol.requestPaths)")
        XCTAssertTrue(isPlayed("A"), "[\(name)] the cycle applied the window it pulled")
        XCTAssertEqual(storedCursor, cycleCursor, "[\(name)] and committed that window's cursor, not another's")
        XCTAssertFalse(manager.episodeActionSync.hasPendingCursorToken,
                       "[\(name)] no newer pending cursor was left behind by a pull that landed in the cycle")
        XCTAssertFalse(isPlayed("B"), "[\(name)] a window the cycle never pulled was not applied")
        XCTAssertEqual(audioManager.queue.map(\.id), ["B"], "[\(name)] only A, finished elsewhere in the cycle's window, left Up Next")
    }

    // MARK: - SYNC-13

    func test_orchestratorAppliesItsOwnWindow_whenTrackChangePullOverlaps() async {
        await assertPullStandsAsideForTheCycle("track change") {
            await self.playerManager.syncPlaybackState()
        }
    }

    /// The warm-open pull is `syncPlaybackState(catchesUpToServerPosition: false)`; it stands aside the same way.
    func test_orchestratorAppliesItsOwnWindow_whenWarmOpenPullOverlaps() async {
        await assertPullStandsAsideForTheCycle("warm open") {
            await self.playerManager.refreshPlayedStateFromServer()
        }
    }

    /// Control: the guard keys on a pipeline in flight, nothing else. With none, the pull goes to the server and
    /// its prune runs (it holds the window back from the cursor, which only a cycle commits).
    func test_trackChangePull_runs_whenNoPipelineIsInFlight() async {
        await wireAndDrainLaunchPull()
        OverlapURLProtocol.setBodies([completedWindow("B", cursor: laterCursor)], forPath: recentPath)
        audioManager.replaceQueue([item("A"), item("B")])
        XCTAssertFalse(manager.hasSyncPipelineInFlight, "precondition: no pipeline is running")

        await playerManager.syncPlaybackState()

        XCTAssertEqual(recentRequests, 1, "the pull went to the server — paths: \(OverlapURLProtocol.requestPaths)")
        XCTAssertTrue(isPlayed("B"), "its prune ran: B, finished elsewhere, is played")
        XCTAssertEqual(audioManager.queue.map(\.id), ["A"], "and left Up Next")
        XCTAssertEqual(storedCursor, seededCursor, "the pull never commits the cursor")
        XCTAssertTrue(manager.episodeActionSync.hasPendingCursorToken, "the pulled window waits for a cycle to commit it")
    }
}

// MARK: - Test doubles

private final class OverlapStubAuth: AuthProvider, @unchecked Sendable {
    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { "test@example.com" }
    func signIn(email: String, password: String) async throws -> String { "stub-token" }
    func createUser(email: String, password: String) async throws -> String { "stub-token" }
    func getValidToken() async throws -> String { "stub-token" }
    func signOut() async {}
}

/// Serves path-keyed bodies (everything else answers `{}` with 200), counts requests per path, and can park
/// requests to one path until `releaseHeld()`. A path with several bodies serves them in order of arrival, the
/// last one repeating; the body is chosen when the request arrives, so a parked request keeps its place.
private final class OverlapURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var bodies: [String: [String]] = [:]
    nonisolated(unsafe) private static var paths: [String] = []
    nonisolated(unsafe) private static var heldPath: String?
    nonisolated(unsafe) private static var held: [(proto: OverlapURLProtocol, thread: Thread)] = []
    private var assignedBody = "{}"
    private var stopped = false

    static func reset() { lock.withLock { bodies = [:]; paths = []; heldPath = nil; held = [] } }
    static func resetRequests() { lock.withLock { paths = [] } }
    static func setBodies(_ list: [String], forPath path: String) { lock.withLock { bodies[path] = list } }
    static func holdPath(_ path: String) { lock.withLock { heldPath = path } }
    static var isHolding: Bool { lock.withLock { !held.isEmpty } }
    static var requestPaths: [String] { lock.withLock { paths } }
    static func requestCount(forPath path: String) -> Int { lock.withLock { paths.filter { $0.hasSuffix(path) }.count } }

    static func releaseHeld() {
        let parked: [(proto: OverlapURLProtocol, thread: Thread)] = lock.withLock {
            defer { held = []; heldPath = nil }
            return held
        }
        for entry in parked {
            entry.proto.perform(#selector(deliverParked), on: entry.thread, with: nil, waitUntilDone: false)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let park: Bool = Self.lock.withLock {
            let priorHits = Self.paths.filter { $0.hasSuffix(path) }.count
            Self.paths.append(path)
            if let list = Self.bodies.first(where: { path.hasSuffix($0.key) })?.value, !list.isEmpty {
                assignedBody = list[min(priorHits, list.count - 1)]
            }
            guard let heldPath = Self.heldPath, path.hasSuffix(heldPath) else { return false }
            Self.held.append((self, Thread.current))
            return true
        }
        if !park { deliver() }
    }

    @objc private func deliverParked() { if !stopped { deliver() } }

    private func deliver() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(assignedBody.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { stopped = true }
}

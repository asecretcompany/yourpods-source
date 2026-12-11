import XCTest
import SwiftData
@testable import YourPods

/// Nextcloud: a finish another app uploaded LATE must still reach YourPods.
///
/// Nextcloud's `since` filters on the uploader's own event time (`timestamp_epoch > since`)
/// and answers with `time()`. AntennaPod uploads 20 s to hours after the event, and Kasts
/// queues uploads while offline — so a finish stamped before YourPods' cursor, but uploaded
/// after it, was never delivered incrementally. Only Force Pull recovered it.
///
/// The fix re-requests a bounded window behind the cursor on the orchestrator's pull
/// (at most every few minutes). Only the WIRE `since` moves: the persisted cursor stays the
/// server's `time()`, and a non-zero cursor is never floored to 0. gpodder.net filters on
/// arrival and gets no lookback; the launch and play-time pulls never use one.
@MainActor
final class NextcloudLookbackTests: XCTestCase {

    private var container: ModelContainer!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!

    private let testProfileId = "test-nextcloud-lookback"
    private let feedUrl = "https://lookback.example.com/feed"
    private let cursor = 1_790_000_000

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        LookbackURLProtocol.reset(serverTime: cursor + 100)
    }

    override func tearDown() async throws {
        playerManager?.cancelInFlightPlaybackSync()
        manager?.clearProfileData(profileId: testProfileId)
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        container = nil
        clearTestDefaults()
        LookbackURLProtocol.reset(serverTime: 0)
        try await super.tearDown()
    }

    // MARK: - Fixture

    private func clearTestDefaults() {
        for key in ["activeProfileId",
                    "subscriptionUrls_\(testProfileId)",
                    "lastSubscriptionSync_\(testProfileId)",
                    "lastEpisodeActionSync_\(testProfileId)",
                    "pendingSubscriptionAdds_\(testProfileId)",
                    "pendingSubscriptionFetches_\(testProfileId)",
                    "pendingSubscriptionRemovals_\(testProfileId)",
                    "episodeActionMap", "syncConflictCounts", "syncConflictStrategy"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    /// A real GPodderClient over a scripted session, wired the way the app does. Returns
    /// the wire `since` the launch pull used.
    private func buildAndWire(flavor: GPodderClient.ServerFlavor) async -> Int? {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        let context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        UserDefaults.standard.set(cursor, forKey: "lastSubscriptionSync_\(testProfileId)")
        UserDefaults.standard.set(cursor, forKey: "lastEpisodeActionSync_\(testProfileId)")

        manager = PodcastManager(modelContext: context, feedFetcher: LookbackNoChangeFeedFetcher())
        audioManager = AudioManager()
        settingsManager = SettingsManager()
        downloadManager = DownloadManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.settingsManager = settingsManager
        manager.playerManager = playerManager
        manager.settingsManager = settingsManager
        manager.downloadManager = downloadManager

        context.insert(Podcast(url: feedUrl, title: "Lookback Show"))
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [LookbackURLProtocol.self]
        let client = GPodderClient(baseUrl: "https://nc.example.com", username: "listener",
                                   password: "secret", deviceId: "test-device", flavor: flavor,
                                   session: URLSession(configuration: sessionConfig))
        manager.setSyncClient(client, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        let launchSince = LookbackURLProtocol.actionPullSinces.first
        LookbackURLProtocol.clearRecorded()
        return launchSince
    }

    private func sync() async {
        _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                         settingsManager: settingsManager, strategy: .ask, isBackground: false)
    }

    private var storedCursor: Int {
        UserDefaults.standard.integer(forKey: "lastEpisodeActionSync_\(testProfileId)")
    }

    // MARK: - Lookback

    func test_nextcloud_orchestratorPull_reRequestsTheLookbackWindow_andKeepsTheServerCursor() async {
        let launchSince = await buildAndWire(flavor: .nextcloud)
        XCTAssertEqual(launchSince, cursor, "the launch pull never looks back")
        let cursorBefore = storedCursor
        XCTAssertEqual(cursorBefore, cursor + 100, "precondition: the launch pull stored the server's time()")

        await sync()

        XCTAssertEqual(LookbackURLProtocol.actionPullSinces,
                       [cursorBefore - SyncThresholds.nextcloudLookbackSeconds],
                       "the orchestrator pull re-requests the window behind the cursor")
        XCTAssertEqual(storedCursor, cursor + 100, "the stored cursor stays the server's time(), never the wire since")

        LookbackURLProtocol.clearRecorded()
        await sync()
        XCTAssertEqual(LookbackURLProtocol.actionPullSinces, [cursor + 100],
                       "a second sync within the minimum interval pulls from the cursor")
    }

    func test_gpodderNet_orchestratorPull_neverLooksBack() async {
        _ = await buildAndWire(flavor: .gpodderNet)

        await sync()

        XCTAssertEqual(LookbackURLProtocol.actionPullSinces, [cursor + 100],
                       "gpodder.net filters on arrival — pulling from the cursor is already complete")
    }

    func test_EDGE_lookback_neverFloorsANonZeroCursorToZero() {
        XCTAssertEqual(EpisodeActionSyncService.wireSince(since: 500, lookbackSeconds: 259_200), 1)
        XCTAssertEqual(EpisodeActionSyncService.wireSince(since: 0, lookbackSeconds: 259_200), 0,
                       "a full pull stays a full pull")
        XCTAssertEqual(EpisodeActionSyncService.wireSince(since: 1_000_000, lookbackSeconds: 0), 1_000_000)
    }
}

// MARK: - Test doubles

/// Answers the gPodder endpoints with empty deltas stamped `serverTime`, and records the
/// `since` of every episode-action pull.
private final class LookbackURLProtocol: URLProtocol {
    nonisolated(unsafe) private static var serverTime = 0
    nonisolated(unsafe) private(set) static var actionPullSinces: [Int] = []
    private static let lock = NSLock()

    static func reset(serverTime: Int) {
        lock.withLock { Self.serverTime = serverTime; actionPullSinces = [] }
    }

    static func clearRecorded() { lock.withLock { actionPullSinces = [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let path = url.path
        let isActionPull = request.httpMethod == "GET"
            && (path.hasSuffix("/episode_action") || path.contains("/api/2/episodes/"))
        let body: String
        Self.lock.lock()
        let time = Self.serverTime
        if isActionPull {
            let since = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "since" }?.value.flatMap(Int.init) ?? -1
            Self.actionPullSinces.append(since)
            body = #"{"actions":[],"timestamp":\#(time)}"#
        } else if request.httpMethod == "GET" && path.contains("subscriptions") {
            body = #"{"add":[],"remove":[],"timestamp":\#(time)}"#
        } else {
            body = "{}"
        }
        Self.lock.unlock()
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class LookbackNoChangeFeedFetcher: FeedFetching, @unchecked Sendable {
    func invalidateValidators(for urls: [String]) async {}
    func fetchFeed(url feedUrl: String,
                   authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        nil
    }
}

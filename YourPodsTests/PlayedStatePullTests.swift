import XCTest
import SwiftData
@testable import YourPods

/// iPhone and iPad: reopening the app inside the 5-minute full-sync debounce still brings
/// played state and Up Next up to date.
///
/// Before this, a warm open inside the debounce did nothing at all, so an episode finished
/// on another device or in another app stayed in Up Next until the next full sync — up to
/// five minutes, or longer if the app was closed again first. The warm open now runs the
/// same incremental pull the launch and episode-change pulls run (with their Up Next
/// prune), then the now-playing reconcile, each on its own interval, and nothing else: no
/// feed refresh, no now-playing restore, no debounce stamp.
@MainActor
final class PlayedStatePullTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private var bgService: BackgroundRefreshService!
    private var fetcher: OrderLoggingFeedFetcher!
    private var log: OrderLog!

    private let testProfileId = "test-played-state-pull"
    private let feedUrl = "https://warm-open.example.com/feed"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        log = OrderLog()
        fetcher = OrderLoggingFeedFetcher(log: log)
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")

        manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        settingsManager = SettingsManager()
        downloadManager = DownloadManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.settingsManager = settingsManager
        manager.playerManager = playerManager
        manager.settingsManager = settingsManager
        manager.downloadManager = downloadManager

        bgService = BackgroundRefreshService()
        bgService.podcastManager = manager
        bgService.audioManager = audioManager
        bgService.settingsManager = settingsManager
        bgService.downloadManager = downloadManager
        bgService.playerManager = playerManager

        let podcast = Podcast(url: feedUrl, title: "Warm Open Show")
        context.insert(podcast)
        for guid in ["A", "B"] {
            context.insert(Episode(guid: guid, title: "Episode \(guid)", audioUrl: audioUrl(guid),
                                   pubDate: Date(timeIntervalSinceNow: -86_400), durationSeconds: 3600,
                                   podcast: podcast))
        }
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
    }

    override func tearDown() async throws {
        playerManager?.cancelInFlightPlaybackSync()
        manager?.clearProfileData(profileId: testProfileId)
        bgService = nil
        fetcher = nil
        log = nil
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

    private func clearTestDefaults() {
        for key in ["activeProfileId", "subscriptionUrls_\(testProfileId)", "lastSubscriptionSync_\(testProfileId)",
                    "lastEpisodeActionSync_\(testProfileId)", "pendingSubscriptionAdds_\(testProfileId)",
                    "pendingSubscriptionFetches_\(testProfileId)", "pendingSubscriptionRemovals_\(testProfileId)", "episodeActionMap", "syncConflictCounts",
                    "syncConflictStrategy"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    private func audioUrl(_ guid: String) -> String { "https://warm-open.example.com/\(guid).mp3" }

    private func item(_ guid: String) -> QueueItem {
        QueueItem(id: guid, title: "Episode \(guid)", podcastTitle: "Warm Open Show", audioUrl: audioUrl(guid),
                  artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0, podcastUrl: feedUrl, pubDate: nil)
    }

    private func finish(_ guid: String) -> EpisodeAction {
        EpisodeAction(podcast: feedUrl, episode: audioUrl(guid), guid: guid, action: "play",
                      timestamp: Int(Date().timeIntervalSince1970) - 60,
                      position: 3600, started: 0, total: 3600, device: "antennapod-1")
    }

    // MARK: - The pull

    func test_warmOpenInsideTheDebounce_pullsAndPrunes_withoutAFeedRefresh_orAStamp() async {
        let client = OrderLoggingSyncClient(log: log)
        manager.setSyncClient(client, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        log.reset()

        await client.setServerEpisodeActions([finish("A")])
        audioManager.replaceQueue([item("A"), item("B")])
        let stamp = Date(timeIntervalSinceNow: -60)
        bgService.lastForegroundSyncDate = stamp
        XCTAssertTrue(bgService.shouldPerformPlayedStatePull(platform: .iOS),
                      "precondition: a warm open one minute after a full sync pulls")
        XCTAssertEqual(bgService.foregroundAction(platform: .iOS), .warmOpenPull(playedState: true, nowPlaying: true),
                       "the shared foreground decision picks the played-state pull for that warm open, then the reconcile")

        await playerManager.refreshPlayedStateFromServer()

        XCTAssertTrue(log.entries.contains("actions.pull"), "the warm open must pull played state — log: \(log.entries)")
        XCTAssertFalse(log.entries.contains { $0.hasPrefix("rss:") }, "and must not refresh feeds — log: \(log.entries)")
        XCTAssertEqual(audioManager.queue.map(\.id), ["B"], "A, finished in another app, leaves Up Next")
        XCTAssertEqual(bgService.lastForegroundSyncDate, stamp, "a played-state pull is not a full sync and does not stamp")
    }

    // MARK: - Never moves the episode being listened to

    /// Unlocking the phone mid-episode is a warm open. The pull is for played state; it
    /// must not jump the loaded episode to another device's position (the Server Wins
    /// catch-up the episode-change pull makes as an episode starts).
    func test_warmOpenPull_neverMovesTheLoadedEpisode_underServerWins() async {
        settingsManager.syncConflictStrategy = .serverWins
        let client = OrderLoggingSyncClient(log: log)
        manager.setSyncClient(client, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        // Loaded directly, not through playEpisode: loading fires its own episode-change
        // pull, unawaitable, which is allowed to catch up and would race this test.
        audioManager.currentItem = item("A")
        audioManager.testableSetPlaybackState(position: 100, duration: 3600)
        XCTAssertFalse(audioManager.isInEpisodeTransition, "precondition: the catch-up refuses mid-load")
        await client.setServerEpisodeActions([
            // Stamped after this device's last local change: the catch-up adopts only a row newer than it (audit 05.3).
            EpisodeAction(podcast: feedUrl, episode: audioUrl("A"), guid: "A", action: "play",
                          timestamp: Int(Date().timeIntervalSince1970) + 60,
                          position: 2000, started: 0, total: 3600, device: "ipad-1")
        ])

        await playerManager.refreshPlayedStateFromServer()
        XCTAssertEqual(audioManager.currentPosition, 100, accuracy: 0.5, "the warm-open pull moved the loaded episode")

        // Control: the episode-change pull does catch up — the harness can see a move.
        await playerManager.syncPlaybackState()
        XCTAssertEqual(audioManager.currentPosition, 2000, accuracy: 0.5, "control: the episode-change pull catches up")
    }

    // MARK: - Never while a 429's Retry-After runs (gap5-3)

    /// The played-state pull and the Mac's now-playing refocus pull are requests to the YourPods server like any other:
    /// while the pause a 429 set is running they are not made. The full sync stays what it was, because its local half
    /// (feeds, auto-queue, auto-download) needs no server and the orchestrator skips its server half itself.
    func test_foregroundPulls_waitOutARateLimitPause_butTheFullSyncStillRuns() async {
        let client = OrderLoggingSyncClient(log: log)
        manager.setSyncClient(client, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value

        // iOS debounces a full sync for 5 minutes and a Mac for 1, so one minute is a warm open on iOS and 30 seconds a
        // refocus on a Mac.
        bgService.lastForegroundSyncDate = Date(timeIntervalSinceNow: -60)
        XCTAssertEqual(bgService.foregroundAction(platform: .iOS), .warmOpenPull(playedState: true, nowPlaying: true),
                       "control: no pause")
        bgService.lastForegroundSyncDate = Date(timeIntervalSinceNow: -30)
        XCTAssertEqual(bgService.foregroundAction(platform: .mac), .nowPlayingPull, "control: no pause (Mac refocus)")

        manager.syncBackoff.note(retryAfterSec: 60)
        XCTAssertEqual(bgService.foregroundAction(platform: .mac), .none, "no now-playing refocus pull while the pause runs")
        bgService.lastForegroundSyncDate = Date(timeIntervalSinceNow: -60)
        XCTAssertEqual(bgService.foregroundAction(platform: .iOS), .none, "no warm-open pull of either kind while the pause runs")

        bgService.lastForegroundSyncDate = Date(timeIntervalSinceNow: -3_600)
        XCTAssertEqual(bgService.foregroundAction(platform: .iOS), .fullSync,
                       "a due full sync still runs: its local half needs no server")
        manager.syncBackoff.clear()
    }

    // MARK: - Never alongside another pull

    /// C10: the Mac's refocus pull (the native Mac app and the iPad app on a Mac) is skipped the same way: the full sync and
    /// the launch pull each read now-playing themselves.
    func test_warmOpenPull_isSkippedWhileAPipelineOrTheLaunchPullIsInFlight() async throws {
        let previousProfiles = UserDefaults.standard.object(forKey: "serverProfiles")
        defer { UserDefaults.standard.set(previousProfiles, forKey: "serverProfiles") }
        let profile = ServerProfile(id: testProfileId, name: "Test gPodder account",
                                    baseUrl: "https://gpodder.example.test", username: "listener",
                                    deviceId: "test-device", profileType: .gpodder)
        UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        let macPlatforms: [SyncPlatform] = [.mac, .iOSAppOnMac]
        // A full sync parked in its subscription pull.
        let pipelineClient = GatedPullSyncClient()
        manager.setSyncClient(pipelineClient, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        bgService.lastForegroundSyncDate = Date(timeIntervalSinceNow: -30)   // inside both debounces: iOS's five minutes and the Mac's one
        for platform in macPlatforms {
            XCTAssertEqual(bgService.foregroundAction(platform: platform), .nowPlayingPull, "\(platform): control, nothing in flight")
        }
        let sync = Task {
            await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                         settingsManager: settingsManager, strategy: .ask, isBackground: false)
        }
        for _ in 0..<10_000 where await !pipelineClient.isParked { await Task.yield() }
        XCTAssertFalse(bgService.shouldPerformPlayedStatePull(platform: .iOS), "a full sync is in flight")
        XCTAssertFalse(bgService.shouldPerformWarmOpenNowPlayingPull(platform: .iOS), "a full sync is in flight: it reads now-playing")
        XCTAssertEqual(bgService.foregroundAction(platform: .iOS), .none, "a full sync is in flight")
        bgService.lastForegroundSyncDate = Date(timeIntervalSinceNow: -30)
        for platform in macPlatforms {
            XCTAssertEqual(bgService.foregroundAction(platform: platform), .none,
                           "\(platform): a full sync is in flight: it reconciles now-playing itself (C10)")
        }
        await pipelineClient.release()
        _ = await sync.value
        XCTAssertTrue(bgService.shouldPerformPlayedStatePull(platform: .iOS), "control: the pipeline finished")
        XCTAssertTrue(bgService.shouldPerformWarmOpenNowPlayingPull(platform: .iOS), "control: the pipeline finished (now-playing)")
        bgService.lastForegroundSyncDate = Date(timeIntervalSinceNow: -30)
        for platform in macPlatforms {
            XCTAssertEqual(bgService.foregroundAction(platform: platform), .nowPlayingPull, "\(platform): control, the pipeline finished")
        }

        // The launch pull `setSyncClient` starts, parked in its episode-action pull.
        let launchClient = GatedPullSyncClient(gatesEpisodeActions: true)
        manager.setSyncClient(launchClient, deviceId: "test-device")
        for _ in 0..<10_000 where await !launchClient.isParked { await Task.yield() }
        XCTAssertFalse(bgService.shouldPerformPlayedStatePull(platform: .iOS), "the launch pull is in flight")
        XCTAssertFalse(bgService.shouldPerformWarmOpenNowPlayingPull(platform: .iOS), "the launch pull is in flight: it restores now-playing")
        XCTAssertEqual(bgService.foregroundAction(platform: .iOS), .none, "the launch pull is in flight")
        bgService.lastForegroundSyncDate = Date(timeIntervalSinceNow: -30)
        for platform in macPlatforms {
            XCTAssertEqual(bgService.foregroundAction(platform: platform), .none,
                           "\(platform): the launch pull is in flight: it restores now-playing (C10)")
        }
        await launchClient.release()
        await playerManager.playbackSyncTask?.value
        XCTAssertTrue(bgService.shouldPerformPlayedStatePull(platform: .iOS), "control: the launch pull finished")
        XCTAssertTrue(bgService.shouldPerformWarmOpenNowPlayingPull(platform: .iOS), "control: the launch pull finished (now-playing)")
        bgService.lastForegroundSyncDate = Date(timeIntervalSinceNow: -30)
        for platform in macPlatforms {
            XCTAssertEqual(bgService.foregroundAction(platform: platform), .nowPlayingPull, "\(platform): control, the launch pull finished")
        }
    }

    // MARK: - The warm open reconciles now-playing too (phone, then the web, then the phone)

    /// The warm open's two pulls each keep their own interval: played state at most once a minute, the now-playing reconcile on
    /// a 2-second coalesce. So a reopen inside the played-state minute still reads where another device left off, and a burst
    /// of opens reads once. The full sync, when due, reconciles itself, so it runs alone.
    func test_foregroundAction_warmOpen_decidesEachPullOnItsOwnInterval() async {
        let client = WarmOpenLoggingClient(log: log, readsNowPlaying: true)
        manager.setSyncClient(client, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        let now = Date()
        let rows: [(name: String, sinceSync: TimeInterval, sincePlayedState: TimeInterval?, sinceNowPlaying: TimeInterval?,
                    expected: ForegroundSyncAction)] = [
            ("a warm open: played state, then now-playing", 60, nil, nil, .warmOpenPull(playedState: true, nowPlaying: true)),
            ("inside the played-state minute: now-playing alone", 60, 30, 30, .warmOpenPull(playedState: false, nowPlaying: true)),
            ("a burst inside both windows: nothing", 60, 30, 1, .none),
            ("a played-state pull due inside the now-playing coalesce", 60, 61, 1, .warmOpenPull(playedState: true, nowPlaying: false)),
            ("past both windows", 60, 61, 3, .warmOpenPull(playedState: true, nowPlaying: true)),
            ("the full sync is due: it alone", 301, nil, nil, .fullSync),
        ]
        for row in rows {
            bgService.lastForegroundSyncDate = now.addingTimeInterval(-row.sinceSync)
            bgService.lastPlayedStatePullStartedAt = row.sincePlayedState.map { now.addingTimeInterval(-$0) }
            bgService.lastWarmOpenNowPlayingPullStartedAt = row.sinceNowPlaying.map { now.addingTimeInterval(-$0) }
            XCTAssertEqual(bgService.foregroundAction(platform: .iOS, now: now), row.expected, row.name)
        }
    }

    /// When a warm open makes both pulls, played state goes first and the reconcile after it, in the same task, so an episode
    /// finished elsewhere is applied before the reconcile looks at what is loaded. On a gPodder or Vault profile the reconcile
    /// makes no read: their clients have no `/playback/current` (`supportsPlaybackReconciliation`). The negative is a pin: the
    /// reconcile has always asked first.
    func test_warmOpen_pullsPlayedStateFirst_thenReadsNowPlaying_onAYourPodsAccountOnly() async {
        let rows: [(name: String, readsNowPlaying: Bool, expected: [String])] = [
            ("a YourPods account", true, ["actions.pull", "playback.current"]),
            ("gPodder: no now-playing read", false, ["actions.pull"]),
        ]
        for row in rows {
            let client = WarmOpenLoggingClient(log: log, readsNowPlaying: row.readsNowPlaying)
            manager.setSyncClient(client, deviceId: "test-device")
            await playerManager.playbackSyncTask?.value
            log.reset()
            await client.setServerEpisodeActions([finish("A")])
            audioManager.replaceQueue([item("A"), item("B")])
            bgService.lastForegroundSyncDate = Date(timeIntervalSinceNow: -60)
            bgService.lastPlayedStatePullStartedAt = nil
            bgService.lastWarmOpenNowPlayingPullStartedAt = nil
            guard case let .warmOpenPull(playedState, nowPlaying) = bgService.foregroundAction(platform: .iOS) else {
                XCTFail("[\(row.name)] precondition: a warm open inside the debounce makes the warm-open pulls")
                continue
            }

            await bgService.startWarmOpenPull(playedState: playedState, nowPlaying: nowPlaying).value

            XCTAssertEqual(log.entries, row.expected, "[\(row.name)] what the warm open read, in order")
            XCTAssertEqual(audioManager.queue.map(\.id), ["B"], "[\(row.name)] the played-state pull still prunes Up Next")
        }
    }
}

/// The warm open's reads, logged in order into the class's `OrderLog`: the played-state pull's episode-action pull
/// ("actions.pull") and the now-playing read ("playback.current"). `readsNowPlaying` stands for a YourPods account; false stands
/// for gPodder, whose client has no `/playback/current`, so a read logged there is one the reconcile should never have made.
private actor WarmOpenLoggingClient: SyncClient {
    nonisolated let log: OrderLog
    private let readsNowPlaying: Bool
    init(log: OrderLog, readsNowPlaying: Bool) {
        self.log = log
        self.readsNowPlaying = readsNowPlaying
    }

    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }
    var supportsPlaybackReconciliation: Bool { readsNowPlaying }

    private var serverEpisodeActions: [EpisodeAction] = []
    func setServerEpisodeActions(_ actions: [EpisodeAction]) { serverEpisodeActions = actions }

    /// Byte-identical to the `SyncClient` requirement: any difference binds the protocol extension's default instead, and the
    /// negative row goes vacuous.
    func getCurrentPlayback() async throws -> ProPlaybackState? {
        log.append("playback.current")
        return nil
    }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: items, droppedItems: [])
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] {
        log.append("actions.pull")
        return serverEpisodeActions
    }
}

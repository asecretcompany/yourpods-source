import XCTest
import SwiftData
@testable import YourPods

/// Nextcloud / gpodder.net: in the open app, played state from other apps lands BEFORE the
/// feed refresh, not after it.
///
/// Before this fix a foreground sync ran subscriptions → RSS → auto-queue → episode actions.
/// Every feed had to refresh before the one cheap action pull ran, so an episode finished in
/// another app stayed unplayed and in Up Next for the whole refresh — and a NEW episode the
/// user had already finished elsewhere was auto-queued first and only marked played after.
///
/// Background refresh keeps the old order on purpose: its time budget must reach RSS and
/// auto-download before the whole-map apply, which walks every podcast.
@MainActor
final class GPodderSyncOrderTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private var client: OrderLoggingSyncClient!
    private var fetcher: OrderLoggingFeedFetcher!
    private var log: OrderLog!

    private let testProfileId = "test-gpodder-sync-order"
    private let feedUrl = "https://sync-order.example.com/feed"
    private let otherDevice = "antennapod-1"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        log = OrderLog()
        client = OrderLoggingSyncClient(log: log)
        fetcher = OrderLoggingFeedFetcher(log: log)

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        let profile = ServerProfile(id: testProfileId, name: "Test gPodder account",
                                    baseUrl: "https://gpodder.example.test", username: "listener",
                                    deviceId: "test-device", profileType: .gpodder)
        UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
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

        let podcast = Podcast(url: feedUrl, title: "Order Show")
        context.insert(podcast)
        for guid in ["A", "B"] {
            context.insert(Episode(guid: guid, title: "Episode \(guid)",
                                   audioUrl: audioUrl(guid), pubDate: Date(timeIntervalSinceNow: -86_400),
                                   durationSeconds: 3600, podcast: podcast))
        }
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
    }

    override func tearDown() async throws {
        playerManager?.cancelInFlightPlaybackSync()
        manager?.clearProfileData(profileId: testProfileId)
        client = nil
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

    // MARK: - Fixture

    private func clearTestDefaults() {
        for key in ["activeProfileId", "serverProfiles",
                    "subscriptionUrls_\(testProfileId)",
                    "lastSubscriptionSync_\(testProfileId)",
                    "lastEpisodeActionSync_\(testProfileId)",
                    "pendingSubscriptionAdds_\(testProfileId)",
                    "pendingSubscriptionFetches_\(testProfileId)",
                    "pendingSubscriptionRemovals_\(testProfileId)",
                    "episodeActionMap", "syncConflictCounts", "syncConflictStrategy",
                    "defaultAutoQueueMode"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    private func audioUrl(_ guid: String) -> String { "https://sync-order.example.com/\(guid).mp3" }

    private func finish(_ guid: String) -> EpisodeAction {
        EpisodeAction(podcast: feedUrl, episode: audioUrl(guid), guid: guid, action: "play",
                      timestamp: Int(Date().timeIntervalSince1970) - 60,
                      position: 3600, started: 0, total: 3600, device: otherDevice)
    }

    private func queueItem(_ guid: String) -> QueueItem {
        QueueItem(id: guid, title: "Episode \(guid)", podcastTitle: "Order Show",
                  audioUrl: audioUrl(guid), artworkUrl: nil, durationSeconds: 3600,
                  positionSeconds: 0, podcastUrl: feedUrl, pubDate: nil)
    }

    /// Wires the client the way the app does, then drains the launch pull `setSyncClient`
    /// starts, so it cannot land inside the cycle a test measures.
    private func wireClientAndDrainLaunchPull() async {
        manager.setSyncClient(client, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        log.reset()
    }

    /// Played state through a FRESH fetch.
    private func isPlayed(_ guid: String) -> Bool {
        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })
        return (try? context.fetch(descriptor).first?.isPlayed) ?? false
    }

    // MARK: - Foreground order

    func test_foreground_finishElsewhereLandsAndPrunes_beforeTheFeedRefresh() async {
        await wireClientAndDrainLaunchPull()
        await client.setServerEpisodeActions([finish("A")])
        audioManager.replaceQueue([queueItem("A"), queueItem("B")])
        XCTAssertFalse(isPlayed("A"), "precondition")
        fetcher.onFetch = { [weak self] in
            guard let self else { return "" }
            return "A played=\(self.isPlayed("A")) queued=\(self.audioManager.queue.contains { $0.id == "A" })"
        }

        _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                         settingsManager: settingsManager, strategy: .ask, isBackground: false)

        let entries = log.entries
        let pull = entries.firstIndex(of: "actions.pull")
        let rss = entries.firstIndex { $0.hasPrefix("rss:") }
        XCTAssertNotNil(rss, "the cycle must refresh feeds — log: \(entries)")
        XCTAssertNotNil(pull, "the cycle must pull actions — log: \(entries)")
        if let pull, let rss { XCTAssertLessThan(pull, rss, "the action pull must run before RSS — log: \(entries)") }
        XCTAssertEqual(fetcher.snapshots.first, "A played=true queued=false",
                       "by the time feeds refresh, A is played and out of Up Next")
        XCTAssertEqual(audioManager.queue.map(\.id), ["B"])
    }

    func test_foreground_newEpisodeFinishedElsewhere_isMarkedPlayed_andNotAutoQueued() async {
        settingsManager.defaultAutoQueueMode = .normal
        await client.setServerEpisodeActions([finish("NEW-E")])
        await wireClientAndDrainLaunchPull()
        fetcher.stubbedResults[feedUrl] = (
            podcast: ParsedPodcast(title: "Order Show"),
            episodes: [
                ParsedEpisode(guid: "NEW-E", title: "Finished elsewhere", audioUrl: audioUrl("NEW-E"),
                              pubDate: Date(), durationSeconds: 3600),
                ParsedEpisode(guid: "NEW-F", title: "Not yet heard", audioUrl: audioUrl("NEW-F"),
                              pubDate: Date(timeIntervalSinceNow: -60), durationSeconds: 3600),
            ]
        )
        var queueHistory: Set<String> = []
        let previous = audioManager.onQueueChanged
        audioManager.onQueueChanged = { [weak self] in
            previous?()
            self?.audioManager.queue.forEach { queueHistory.insert($0.id) }
        }

        _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                         settingsManager: settingsManager, strategy: .ask, isBackground: false)

        audioManager.queue.forEach { queueHistory.insert($0.id) }
        XCTAssertTrue(isPlayed("NEW-E"), "the finish recorded elsewhere must land on the new episode")
        XCTAssertFalse(queueHistory.contains("NEW-E"), "an episode finished elsewhere must never be auto-queued")
        XCTAssertTrue(queueHistory.contains("NEW-F"), "control: auto-queue ran for the unheard new episode")
        XCTAssertFalse(isPlayed("NEW-F"))
    }

    /// A new episode another app already started: the pull, ahead of the refresh, carries
    /// its position before the episode exists here. It must still land in the same sync.
    func test_foreground_newEpisodeStartedElsewhere_getsItsPositionInTheSameSync() async {
        await client.setServerEpisodeActions([
            EpisodeAction(podcast: feedUrl, episode: audioUrl("NEW-P"), guid: "NEW-P", action: "play",
                          timestamp: Int(Date().timeIntervalSince1970) - 60,
                          position: 1200, started: 0, total: 3600, device: otherDevice)
        ])
        await wireClientAndDrainLaunchPull()
        fetcher.stubbedResults[feedUrl] = (
            podcast: ParsedPodcast(title: "Order Show"),
            episodes: [ParsedEpisode(guid: "NEW-P", title: "Started elsewhere", audioUrl: audioUrl("NEW-P"),
                                     pubDate: Date(), durationSeconds: 3600)]
        )

        _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                         settingsManager: settingsManager, strategy: .ask, isBackground: false)

        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == "NEW-P" })
        let episode = try? context.fetch(descriptor).first
        XCTAssertNotNil(episode, "precondition: the refresh inserted the episode")
        XCTAssertEqual(episode?.listenedSeconds, 1200, "the other app's position must land in the same sync")
    }

    /// A URLSession-level cancellation while the task itself is NOT cancelled (a request
    /// torn down under us) must not skip the feed refresh now that the pull runs first.
    func test_foreground_pullCancelledByURLSession_stillAppliesAndRefreshesFeeds() async {
        await wireClientAndDrainLaunchPull()
        // Recorded by an earlier cycle; seeded after the launch pull so only this cycle can apply it.
        UserDefaults.standard.set(try! JSONEncoder().encode(["A": finish("A")]), forKey: "episodeActionMap")
        manager.loadActionMap()
        await client.setPullError(URLError(.cancelled))
        XCTAssertFalse(isPlayed("A"), "precondition")

        _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                         settingsManager: settingsManager, strategy: .ask, isBackground: false)

        XCTAssertTrue(log.entries.contains("actions.pull"), "precondition: the pull ran and threw")
        XCTAssertTrue(log.entries.contains { $0.hasPrefix("rss:") }, "feeds must still refresh — log: \(log.entries)")
        XCTAssertTrue(isPlayed("A"), "the fallback apply must still land the recorded finish")
        XCTAssertNil(manager.lastSyncError, "a cancellation is not an error the user needs to see")
    }

    // MARK: - Background order

    func test_background_keepsTheFeedRefreshAheadOfTheActionPull() async {
        await wireClientAndDrainLaunchPull()
        await client.setServerEpisodeActions([finish("A")])

        _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                         settingsManager: settingsManager, strategy: .ask, isBackground: true)

        let entries = log.entries
        let pull = entries.firstIndex(of: "actions.pull")
        let rss = entries.firstIndex { $0.hasPrefix("rss:") }
        XCTAssertNotNil(rss, "log: \(entries)")
        XCTAssertNotNil(pull, "log: \(entries)")
        if let pull, let rss { XCTAssertLessThan(rss, pull, "background refresh keeps RSS first — log: \(entries)") }
        XCTAssertTrue(isPlayed("A"))
    }
}

// MARK: - Test doubles

final class OrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ entry: String) { lock.withLock { storage.append(entry) } }
    func reset() { lock.withLock { storage.removeAll() } }
    var entries: [String] { lock.withLock { storage } }
}

/// A gPodder-shaped client (not Pro, so the gPodder orchestrator runs) that logs its pulls.
actor OrderLoggingSyncClient: SyncClient {
    nonisolated let log: OrderLog
    init(log: OrderLog) { self.log = log }

    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private var serverEpisodeActions: [EpisodeAction] = []
    private var pullError: Error?

    func setServerEpisodeActions(_ actions: [EpisodeAction]) { serverEpisodeActions = actions }
    func setPullError(_ error: Error?) { pullError = error }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: items, droppedItems: [])
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        log.append("subs.pull")
        return SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] {
        log.append("actions.pull")
        if let pullError { throw pullError }
        return serverEpisodeActions
    }
}

/// Logs every feed fetch, and records a main-actor snapshot taken at the first one.
final class OrderLoggingFeedFetcher: FeedFetching, @unchecked Sendable {
    let log: OrderLog
    init(log: OrderLog) { self.log = log }

    var stubbedResults: [String: (podcast: ParsedPodcast, episodes: [ParsedEpisode])] = [:]
    var onFetch: (@MainActor () -> String)?
    private(set) var snapshots: [String] = []

    func invalidateValidators(for urls: [String]) async {}

    func fetchFeed(url feedUrl: String,
                   authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        log.append("rss:\(feedUrl)")
        if let onFetch {
            let snapshot = await MainActor.run { onFetch() }
            snapshots.append(snapshot)
        }
        return stubbedResults[feedUrl]
    }
}

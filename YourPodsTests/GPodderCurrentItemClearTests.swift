import XCTest
import SwiftData
@testable import YourPods

/// Nextcloud / gpodder.net: the episode PAUSED in YourPods' mini player and then finished in
/// another app must leave the player at the next gPodder sync, as it does on Pro — not sit
/// there until the user presses play, then play a few seconds and skip.
///
/// The evidence is the action record, not the played flag. The sync apply never marks the
/// loaded episode played through SyncStore (it is excluded from the walk), and the main-actor
/// fallback drops a finish with no guid — the shape of every gpodder.net row. So for exactly
/// this episode the flag lags the record.
///
/// The busy rule is shared with Pro's clear: never while playing, loading, advancing, or
/// while the player intends to play (a stall or stream recovery, where `isPlaying` is false).
@MainActor
final class GPodderCurrentItemClearTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private var spy: UpNextPruneSpyClient!

    private let testProfileId = "test-gpodder-current-clear"
    private let feedUrl = "https://current-clear.example.com/feed"
    private let otherDevice = "antennapod-1"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        try await buildWorld()
    }

    override func tearDown() async throws {
        tearDownWorld()
        clearTestDefaults()
        try await super.tearDown()
    }

    // MARK: - Fixture

    private func buildWorld() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")

        manager = PodcastManager(modelContext: context, feedFetcher: CurrentClearUnchangedFeedFetcher())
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
        spy = UpNextPruneSpyClient()

        let podcast = Podcast(url: feedUrl, title: "Clear Show")
        context.insert(podcast)
        for guid in ["A", "B"] {
            context.insert(Episode(guid: guid, title: "Episode \(guid)",
                                   audioUrl: audioUrl(guid),
                                   pubDate: Date(), durationSeconds: 3600, podcast: podcast))
        }
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
    }

    private func tearDownWorld() {
        playerManager?.cancelInFlightPlaybackSync()
        manager?.clearProfileData(profileId: testProfileId)
        spy = nil
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        context = nil
        container = nil
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId",
                    "subscriptionUrls_\(testProfileId)",
                    "lastSubscriptionSync_\(testProfileId)",
                    "lastEpisodeActionSync_\(testProfileId)",
                    "pendingSubscriptionAdds_\(testProfileId)",
                    "pendingSubscriptionFetches_\(testProfileId)",
                    "pendingSubscriptionRemovals_\(testProfileId)",
                    "episodeActionMap",
                    "syncConflictCounts",
                    "syncConflictStrategy",
                    "defaultAutoQueueMode"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    private func audioUrl(_ guid: String) -> String { "https://current-clear.example.com/\(guid).mp3" }

    private func episode(_ guid: String) -> Episode {
        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })
        return try! context.fetch(descriptor).first!
    }

    private func isPlayed(_ guid: String) -> Bool {
        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })
        return (try? context.fetch(descriptor).first?.isPlayed) ?? false
    }

    /// A loaded in the mini player, paused mid-episode; B in Up Next.
    private func loadPaused(_ guid: String, at position: TimeInterval) {
        var item = QueueItem.from(episode: episode(guid))!
        item.positionSeconds = Int(position)
        audioManager.currentItem = item
        audioManager.currentPosition = position
        audioManager.currentDuration = 3600
        audioManager.isPlaying = false
        audioManager.replaceQueue([QueueItem.from(episode: episode("B"))!])
    }

    private func wireClientAndDrainLaunchPull() async {
        manager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
    }

    private func runGPodderSync() async {
        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .ask,
            isBackground: false
        )
    }

    private var now: Int { Int(Date().timeIntervalSince1970) }

    private func play(_ guid: String?, url: String, position: Int, total: Int?, at timestamp: Int,
                      device: String?) -> EpisodeAction {
        EpisodeAction(podcast: feedUrl, episode: url, guid: guid, action: "play", timestamp: timestamp,
                      position: position, started: 0, total: total, device: device)
    }

    // MARK: - The paused mini-player episode

    func test_finishedElsewhereCurrentItem_clearDecision() async throws {
        struct Row {
            let name: String
            /// Server rows the next pull returns.
            let server: (GPodderCurrentItemClearTests) -> [EpisodeAction]
            /// Local state set after the launch pull, before the sync.
            let local: @MainActor (GPodderCurrentItemClearTests) -> Void
            let cleared: Bool
        }
        let rows: [Row] = [
            Row(name: "Nextcloud finish, device stripped",
                server: { t in [t.play("A", url: t.audioUrl("A"), position: 3600, total: 3600, at: t.now - 600, device: nil)] },
                local: { _ in }, cleared: true),
            Row(name: "gpodder.net finish with no guid, keyed by audio URL",
                server: { t in [t.play(nil, url: t.audioUrl("A"), position: 3600, total: 3600, at: t.now - 600, device: t.otherDevice)] },
                local: { _ in }, cleared: true),
            Row(name: "finish followed by a later delete row",
                server: { t in [
                    t.play("A", url: t.audioUrl("A"), position: 3600, total: 3600, at: t.now - 600, device: t.otherDevice),
                    EpisodeAction(podcast: t.feedUrl, episode: t.audioUrl("A"), guid: "A", action: "delete",
                                  timestamp: t.now - 300, position: nil, started: nil, total: nil, device: t.otherDevice),
                ] },
                local: { _ in }, cleared: true),
            Row(name: "this install's pause row is newer than the finish (a paused relisten)",
                server: { t in [t.play("A", url: t.audioUrl("A"), position: 3600, total: 3600, at: t.now - 600, device: t.otherDevice)] },
                local: { t in
                    t.manager.queueEpisodeAction(t.play("A", url: t.audioUrl("A"), position: 1200, total: 3600,
                                                        at: t.now - 60, device: InstallIdentity.installId))
                }, cleared: false),
            Row(name: "playing",
                server: { t in [t.play("A", url: t.audioUrl("A"), position: 3600, total: 3600, at: t.now - 600, device: t.otherDevice)] },
                local: { t in t.audioManager.isPlaying = true }, cleared: false),
            Row(name: "EDGE: stalled or recovering — paused rate, but the player intends to play",
                server: { t in [t.play("A", url: t.audioUrl("A"), position: 3600, total: 3600, at: t.now - 600, device: t.otherDevice)] },
                local: { t in t.audioManager.setWantsPlaybackForTest(true) }, cleared: false),
            Row(name: "EDGE: a peer 'finish' at the end of a total far shorter than the episode",
                server: { t in [t.play("A", url: t.audioUrl("A"), position: 600, total: 600, at: t.now - 600, device: t.otherDevice)] },
                local: { _ in }, cleared: false),
        ]

        for (index, row) in rows.enumerated() {
            if index > 0 { tearDownWorld(); clearTestDefaults(); try await buildWorld() }
            loadPaused("A", at: 1200)
            await wireClientAndDrainLaunchPull()
            await spy.setServerEpisodeActions(row.server(self))
            row.local(self)

            await runGPodderSync()

            if row.cleared {
                XCTAssertNil(audioManager.currentItem, """
                    [\(row.name)] the paused episode was finished in another app, but it is still \
                    loaded in the mini player after a gPodder sync
                    """)
                XCTAssertTrue(isPlayed("A"), "[\(row.name)] the cleared episode must end played")
                XCTAssertEqual(audioManager.queue.map(\.id), ["B"], "[\(row.name)] a sync clear never advances")
                XCTAssertFalse(audioManager.isPlaying, "[\(row.name)] a sync clear never starts audio")
            } else {
                XCTAssertEqual(audioManager.currentItem?.id, "A", "[\(row.name)] the loaded episode must stay")
            }
            audioManager.setWantsPlaybackForTest(false)
            audioManager.isPlaying = false
        }
    }

    // MARK: - Pro's clear shares the busy rule

    /// Pro Step 5c clears a played loaded episode. A stall or stream recovery reports
    /// `isPlaying == false` while the player means to play; clearing there stops audio the
    /// user is waiting on.
    func test_proClear_defersWhileThePlayerIntendsToPlay() async throws {
        let rows: [(name: String, intends: Bool, cleared: Bool)] = [
            ("EDGE: stalled — intends to play", true, false),
            ("paused — the control", false, true),
        ]
        for (index, row) in rows.enumerated() {
            if index > 0 { tearDownWorld(); clearTestDefaults(); try await buildWorld() }
            loadPaused("A", at: 1200)
            episode("A").markPlayedIfNeeded()
            try! context.save()
            audioManager.setWantsPlaybackForTest(row.intends)

            playerManager.clearPlayedEpisodesFromQueue(podcastManager: manager)

            if row.cleared {
                XCTAssertNil(audioManager.currentItem, "[\(row.name)]")
            } else {
                XCTAssertEqual(audioManager.currentItem?.id, "A", "[\(row.name)] cleared while the player intends to play")
            }
            audioManager.setWantsPlaybackForTest(false)
        }
    }
}

/// Answers "not modified" for every feed.
private final class CurrentClearUnchangedFeedFetcher: FeedFetching, @unchecked Sendable {
    func invalidateValidators(for urls: [String]) async {}

    func fetchFeed(url feedUrl: String,
                   authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        nil
    }
}

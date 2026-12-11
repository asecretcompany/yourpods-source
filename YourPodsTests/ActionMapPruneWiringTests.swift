import XCTest
import SwiftData
@testable import YourPods

/// `pruneActionMap()` was written, documented, and tested — and never called.
///
/// Two green tests (`PlaybackSyncTests.test_pruneActionMap_removesOldEntries`,
/// `..._keepsSubscribedEvenIfOld`) invoke it directly, so the *rule* is covered and the
/// coverage report is satisfied. Nothing in the app ever invoked it, so the action map
/// only ever grew: every position for every episode of every podcast the user has ever
/// unsubscribed from, decoded on launch, walked on every pull, and re-encoded to disk
/// on every persist.
///
/// That is the same shape as [[vacuous-test-guard-clause]] one level up — the unit is
/// correct and unreachable. These tests assert the *wiring*, which is the part that was
/// missing, so deleting the call site is what turns them red.
@MainActor
final class ActionMapPruneWiringTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!

    private let testProfileId = "test-prune-wiring"
    private let subscribedFeed = "https://prune-wiring.example.com/feed"
    private let abandonedFeed = "https://prune-wiring-gone.example.com/feed"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")

        manager = PodcastManager(modelContext: context, feedFetcher: SilentFeedFetcher())
        audioManager = AudioManager()
        settingsManager = SettingsManager()
        downloadManager = DownloadManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.settingsManager = settingsManager
        manager.playerManager = playerManager
        manager.settingsManager = settingsManager
        manager.downloadManager = downloadManager

        let podcast = Podcast(url: subscribedFeed, title: "Still Subscribed")
        context.insert(podcast)
        context.insert(Episode(guid: "kept-guid", title: "Kept",
                               audioUrl: "https://prune-wiring.example.com/ep.mp3",
                               pubDate: Date(), durationSeconds: 3600, podcast: podcast))
        try! context.save()
        manager.associateWithCurrentProfile(url: subscribedFeed)
        manager.loadSubscriptions()
    }

    override func tearDown() async throws {
        // `loadActionMap()` migrates the seeded UserDefaults blob into a profile-scoped
        // *file* and deletes the key, so clearing defaults alone leaks state into the
        // next class that happens to use the same profile id.
        manager?.clearProfileData(profileId: testProfileId)
        clearTestDefaults()
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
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
                    "syncConflictCounts"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    /// Seed one entry that prune must drop (unsubscribed, older than the 90-day cutoff)
    /// and one it must keep (subscribed, equally old — age alone is never enough).
    private func seedActionMap() {
        let now = Int(Date().timeIntervalSince1970)
        let ancient = now - (120 * 86400)

        let map: [String: EpisodeAction] = [
            "abandoned-guid": EpisodeAction(
                podcast: abandonedFeed, episode: "https://prune-wiring-gone.example.com/ep.mp3",
                guid: "abandoned-guid", action: "play",
                timestamp: ancient, position: 100, started: 0, total: 3600, device: "test"
            ),
            "kept-guid": EpisodeAction(
                podcast: subscribedFeed, episode: "https://prune-wiring.example.com/ep.mp3",
                guid: "kept-guid", action: "play",
                timestamp: ancient, position: 200, started: 0, total: 3600, device: "test"
            ),
        ]
        UserDefaults.standard.set(try! JSONEncoder().encode(map), forKey: "episodeActionMap")
        manager.loadActionMap()
        XCTAssertEqual(manager.actionMap.count, 2, "precondition: both entries loaded")
    }

    // MARK: - The wiring

    /// `refreshAndSync` is the single funnel every sync trigger routes through, so it
    /// is the one place a once-per-cycle sweep is guaranteed to run for every profile
    /// — Vault, gPodder and Pro alike.
    func test_refreshAndSync_prunesTheActionMap() async {
        seedActionMap()

        _ = await manager.refreshAndSync(
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager
        )

        XCTAssertNil(manager.actionMap["abandoned-guid"], """
            A sync cycle completed and the action map still holds a 120-day-old entry for \
            a podcast the user is not subscribed to. `pruneActionMap()` exists and is unit \
            tested, but nothing in the app calls it — the map only ever grows.
            """)
        XCTAssertNotNil(manager.actionMap["kept-guid"],
                        "entries for subscribed podcasts are kept regardless of age")
    }

    /// The sweep must not run on a cancelled cycle: it rewrites the action-map file,
    /// and a write straddling suspension is the 0xDEAD10CC class. Same gate every other
    /// post-orchestrator step in `refreshAndSync` already sits behind.
    func test_refreshAndSync_doesNotPrune_whenCancelled() async {
        seedActionMap()

        let task = Task { @MainActor in
            _ = await self.manager.refreshAndSync(
                playerManager: self.playerManager,
                downloadManager: self.downloadManager,
                settingsManager: self.settingsManager
            )
        }
        task.cancel()
        _ = await task.value

        XCTAssertNotNil(manager.actionMap["abandoned-guid"],
                        "a cancelled cycle must not rewrite the action map on its way out")
    }
}

// MARK: - Stub

/// Answers "nothing changed" for every feed, so `refreshAllFeeds` runs its real control
/// flow without a network or a parser in the picture.
private final class SilentFeedFetcher: FeedFetching, @unchecked Sendable {
    func invalidateValidators(for urls: [String]) async {}

    func fetchFeed(
        url feedUrl: String,
        authHeader: String?
    ) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        nil
    }
}

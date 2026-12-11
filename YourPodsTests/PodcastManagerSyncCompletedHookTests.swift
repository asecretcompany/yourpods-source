import XCTest
import SwiftData
@testable import YourPods

/// `PodcastManager.onSyncCompleted` ("A sync finished"): the one signal the Ultra scheduler takes from the sync
/// pipeline. It fires from the pipeline task's `defer`, once per pipeline, after `isSyncing` is false and the pipeline is no
/// longer in flight. The harness is `ActionMapPruneWiringTests`': a Vault profile, an in-memory store and a feed fetcher
/// that answers "nothing changed", so the real pipeline runs without a network.
@MainActor
final class PodcastManagerSyncCompletedHookTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!

    private let testProfileId = "test-sync-completed-hook"
    private let feed = "https://sync-completed-hook.example.com/feed"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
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

        let podcast = Podcast(url: feed, title: "Hook Show")
        context.insert(podcast)
        context.insert(Episode(guid: "hook-guid", title: "Hook",
                               audioUrl: "https://sync-completed-hook.example.com/ep.mp3",
                               pubDate: Date(), durationSeconds: 3600, podcast: podcast))
        try context.save()
        manager.associateWithCurrentProfile(url: feed)
        manager.loadSubscriptions()
    }

    override func tearDown() async throws {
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

    private func runASync() async {
        _ = await manager.refreshAndSync(playerManager: playerManager,
                                         downloadManager: downloadManager,
                                         settingsManager: settingsManager)
    }

    // MARK: - When it fires

    func test_aFinishedSync_firesOnSyncCompleted_once() async {
        var fired = 0
        manager.onSyncCompleted = { fired += 1 }

        await runASync()

        XCTAssertEqual(fired, 1, "refreshAndSync finished and onSyncCompleted did not fire exactly once")
    }

    func test_twoSyncsInARow_fireItTwice() async {
        var fired = 0
        manager.onSyncCompleted = { fired += 1 }

        await runASync()
        await runASync()

        XCTAssertEqual(fired, 2, "one signal per pipeline")
    }

    /// Cancelling a sync (backgrounding does) unwinds through the same `defer`. The scheduler's `kick()` is a no-op while the
    /// app is not foreground, so the signal is harmless, and the one hook site cannot miss a path out of the pipeline.
    func test_aCancelledSync_stillFiresItOnce() async {
        var fired = 0
        manager.onSyncCompleted = { fired += 1 }

        let task = Task { @MainActor in await self.runASync() }
        task.cancel()
        await task.value

        XCTAssertEqual(fired, 1, "a cancelled pipeline unwinds through the defer, so it signals once")
    }

    // MARK: - What it sees

    func test_onSyncCompleted_runsAfterTheSyncStoppedCountingAsRunning() async {
        var seen: [(isSyncing: Bool, inFlight: Bool)] = []
        manager.onSyncCompleted = { [unowned self] in
            seen.append((self.manager.isSyncing, self.manager.hasSyncPipelineInFlight))
        }

        await runASync()

        XCTAssertEqual(seen.count, 1, "precondition: the hook fires once")
        XCTAssertEqual(seen.first?.isSyncing, false, "the hook ran before isSyncing was cleared")
        XCTAssertEqual(seen.first?.inFlight, false, "the hook ran while the pipeline was still in flight")
    }
}

// MARK: - Stub

/// Answers "nothing changed" for every feed, so `refreshAllFeeds` runs its real control flow without a network or a parser.
private final class SilentFeedFetcher: FeedFetching, @unchecked Sendable {
    func invalidateValidators(for urls: [String]) async {}

    func fetchFeed(
        url feedUrl: String,
        authHeader: String?
    ) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        nil
    }
}

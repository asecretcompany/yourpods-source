import XCTest
import SwiftData
@testable import YourPods

/// When an episode finishes, its finish is the last thing this device reports about it.
///
/// Every route to the next episode flushes the outgoing one's position first
/// (`trackPreviousItem` → `forceSyncProgress`). If that flush filed a `play` row after the
/// finish, the newest row for the episode would say "1200 s of 3600", and other devices
/// and apps — which keep the newest row — would see it unfinished again.
/// `progressActionTimestamp` refuses a row for a played or just-reported episode; this
/// pins it on every path that finishes an episode with something queued after it.
@MainActor
final class CompletionIsTheLastWordTests: XCTestCase {

    /// Uploads fail, so every row stays in the action map and the outbox to be inspected.
    private actor OfflineClient: SyncClient {
        var supportsQueueSync: Bool { false }
        var supportsSettingsSync: Bool { false }
        func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
            throw URLError(.notConnectedToInternet)
        }
        func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
        func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
        func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
            SubscriptionDelta(add: [], remove: [], timestamp: 0)
        }
        func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: items, droppedItems: []) }
        func getQueue() async throws -> [QueueSyncItem] { [] }
    }

    private var container: ModelContainer!
    private var podcastManager: PodcastManager!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    private let profileId = "test-completion-last-word"
    private let feedUrl = "https://last-word.example.com/feed"

    override func setUp() async throws {
        try await super.setUp()
        clearDefaults()
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        podcastManager = PodcastManager(modelContext: container.mainContext)
        audioManager = AudioManager(urlResolver: GatedURLResolver())
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager
        podcastManager.playerManager = playerManager

        let podcast = Podcast(url: feedUrl, title: "Last Word")
        container.mainContext.insert(podcast)
        for guid in ["A", "B"] {
            container.mainContext.insert(Episode(guid: guid, title: "Episode \(guid)", audioUrl: audioUrl(guid),
                                                 pubDate: Date(), durationSeconds: 3600, podcast: podcast))
        }
        try container.mainContext.save()
        podcastManager.associateWithCurrentProfile(url: feedUrl)
        podcastManager.loadSubscriptions()

        podcastManager.setSyncClient(OfflineClient(), deviceId: "test-device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
    }

    override func tearDown() async throws {
        podcastManager?.clearProfileData(profileId: profileId)
        playerManager = nil
        audioManager = nil
        podcastManager = nil
        container = nil
        clearDefaults()
        try await super.tearDown()
    }

    private func clearDefaults() {
        for key in ["activeProfileId", "subscriptionUrls_\(profileId)", "episodeActionMap", "savedQueue",
                    "savedCurrentItem", "savedCurrentPosition"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    private func audioUrl(_ guid: String) -> String { "https://last-word.example.com/\(guid).mp3" }

    private func item(_ guid: String) -> QueueItem {
        QueueItem(id: guid, title: "Episode \(guid)", podcastTitle: "Last Word", audioUrl: audioUrl(guid),
                  artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0, podcastUrl: feedUrl, pubDate: nil)
    }

    /// A playing at `position` of 3600 s, observed this launch, with B queued after it.
    private func playA(at position: TimeInterval) async {
        await audioManager.playEpisode(item("A"))
        audioManager.replaceQueue([item("B")])
        audioManager.testableSetPlaybackState(position: position, duration: 3600)
        audioManager.testablePlayerTick(position)
    }

    private func waitForTheAdvanceToB(_ name: String) async {
        for _ in 0..<5_000 where audioManager.currentItem?.id != "B" || audioManager.isAdvancingQueue {
            await Task.yield()
        }
        XCTAssertEqual(audioManager.currentItem?.id, "B", "[\(name)] precondition: the player moved on to B")
        for _ in 0..<200 { await Task.yield() }
    }

    private var newestRowForA: EpisodeAction? {
        podcastManager.episodeActionSync.newestPlayStateAction(guid: "A", audioUrl: audioUrl("A"))
    }

    // MARK: - The finish is the last word

    func test_theOutgoingEpisodesNewestRow_isItsFinish() async {
        let rows: [(name: String, at: TimeInterval, finish: @MainActor (CompletionIsTheLastWordTests) -> Void)] = [
            ("Mark as Played mid-episode, with Up Next", 1200, { $0.playerManager.markCurrentEpisodeAsPlayed() }),
            ("the episode plays to its end", 3599, { $0.audioManager.testableDeliverEndOfItem() }),
        ]
        for row in rows {
            try! await setUp()
            await playA(at: row.at)

            row.finish(self)
            await waitForTheAdvanceToB(row.name)

            let newest = newestRowForA
            XCTAssertEqual(newest?.position, 3600, "[\(row.name)] the newest row must be the finish, not a position — got \(String(describing: newest))")
            XCTAssertEqual(newest?.total, 3600, "[\(row.name)]")
            try! await tearDown()
        }
    }

    /// Control: skipping an UNFINISHED episode does file its position — so the rows above
    /// are the refusal working, not a harness that files nothing.
    func test_control_skippingAnUnfinishedEpisode_filesItsPosition() async {
        await playA(at: 1200)

        playerManager.skipToNext()
        await waitForTheAdvanceToB("skip")

        XCTAssertEqual(newestRowForA?.position, 1200, "the skipped episode's position is reported")
        XCTAssertFalse(newestRowForA?.position == 3600)
    }
}

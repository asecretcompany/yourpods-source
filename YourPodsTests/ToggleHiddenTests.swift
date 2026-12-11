import XCTest
import SwiftData
@testable import YourPods

// MARK: - Toggle Hidden (Centralized) Tests

/// Tests for PodcastManager.toggleHidden(episode:) — the single entry point
/// for hide/unhide that replaces duplicated logic across views.
///
/// toggleHidden should:
/// 1. Toggle local hidden state via episodeActionSync
/// 2. Sync to server if a sync client is available (Pro users)
/// 3. Work safely without a sync client (non-Pro / local-only)
@MainActor
final class ToggleHiddenTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "hiddenEpisodeGuids")
        // The hide-push retry added DURABLE, profile-scoped pending-push records, and a
        // `.serverDelta` apply skips any guid still pending. A record left by an earlier test class
        // therefore turns this one's applies into silent no-ops — the failure surfaces
        // wherever it lands next, pointing away from the cause. Cleared by PREFIX because
        // the key is scoped by profile id, which differs per test.
        for pendingKey in UserDefaults.standard.dictionaryRepresentation().keys
        where pendingKey.hasPrefix("pendingHiddenPushes_") || pendingKey.hasPrefix("pendingFavoritePushes_") {
            UserDefaults.standard.removeObject(forKey: pendingKey)
        }
        UserDefaults.standard.removeObject(forKey: "episodeActionMap")

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        podcastManager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "hiddenEpisodeGuids")
        // The hide-push retry added DURABLE, profile-scoped pending-push records, and a
        // `.serverDelta` apply skips any guid still pending. A record left by an earlier test class
        // therefore turns this one's applies into silent no-ops — the failure surfaces
        // wherever it lands next, pointing away from the cause. Cleared by PREFIX because
        // the key is scoped by profile id, which differs per test.
        for pendingKey in UserDefaults.standard.dictionaryRepresentation().keys
        where pendingKey.hasPrefix("pendingHiddenPushes_") || pendingKey.hasPrefix("pendingFavoritePushes_") {
            UserDefaults.standard.removeObject(forKey: pendingKey)
        }
        UserDefaults.standard.removeObject(forKey: "episodeActionMap")
        podcastManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    /// Create the saved library rows that an explicit hide can resolve.
    private func makePodcastWithEpisodes(count: Int) -> (Podcast, [Episode]) {
        let podcast = Podcast(url: "https://example.com/feed", title: "Test Pod")
        var episodes: [Episode] = []
        for i in 0..<count {
            let ep = Episode(
                guid: "ep-\(i)",
                title: "Episode \(i)",
                audioUrl: "https://example.com/ep-\(i).mp3",
                pubDate: Calendar.current.date(byAdding: .day, value: -i, to: Date())
            )
            ep.podcast = podcast
            episodes.append(ep)
        }
        podcast.episodes = episodes
        context.insert(podcast)
        for ep in episodes { context.insert(ep) }
        XCTAssertNoThrow(try context.save())
        podcastManager.subscriptions = [podcast]
        return (podcast, episodes)
    }

    // MARK: - Single Episode Toggle

    func test_toggleHidden_hidesUnhiddenEpisode() async {
        let (_, episodes) = makePodcastWithEpisodes(count: 1)
        let episode = episodes[0]

        XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: episode.guid),
                       "Precondition: episode starts unhidden")

        _ = await podcastManager.toggleHidden(episode: episode).value

        XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episode.guid),
                      "Episode should be hidden after toggle")
        XCTAssertFalse(episode.isPlayed,
                       "Shelving an episode says nothing about listening to it — isPlayed must stay false")
    }

    func test_toggleHidden_unhidesHiddenEpisode() async {
        let (_, episodes) = makePodcastWithEpisodes(count: 1)
        let episode = episodes[0]

        // Hide first
        _ = await podcastManager.toggleHidden(episode: episode).value
        XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episode.guid),
                      "Precondition: episode is hidden")

        // Toggle again — should unhide
        _ = await podcastManager.toggleHidden(episode: episode).value

        XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: episode.guid),
                       "Episode should be unhidden after second toggle")
        XCTAssertFalse(episode.isPlayed,
                       "Never played, so still unplayed after the hide/unhide round trip")
    }

    func test_toggleHidden_roundTrip() async {
        let (_, episodes) = makePodcastWithEpisodes(count: 1)
        let episode = episodes[0]

        // hide → unhide → hide
        _ = await podcastManager.toggleHidden(episode: episode).value
        XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episode.guid))

        _ = await podcastManager.toggleHidden(episode: episode).value
        XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: episode.guid))

        _ = await podcastManager.toggleHidden(episode: episode).value
        XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episode.guid))
    }

    // MARK: - No Crash Without Sync Client

    func test_toggleHidden_noSyncClient_doesNotCrash() async {
        let (_, episodes) = makePodcastWithEpisodes(count: 1)
        let episode = episodes[0]

        // PodcastManager has no sync client by default in tests
        _ = await podcastManager.toggleHidden(episode: episode).value
        XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: episode.guid),
                      "Local hide should work without a sync client")
    }

    // MARK: - Batch Hide

    func test_hideEpisodes_hidesBatch() async {
        let (_, episodes) = makePodcastWithEpisodes(count: 5)

        let toHide = Array(episodes[2..<5])  // ep-2, ep-3, ep-4
        _ = await podcastManager.hideEpisodes(toHide).value

        for ep in toHide {
            XCTAssertTrue(podcastManager.episodeActionSync.isHidden(guid: ep.guid),
                          "\(ep.guid) should be hidden")
            XCTAssertFalse(ep.isPlayed,
                           "\(ep.guid) was shelved, not listened to — isPlayed must stay false")
        }

        // ep-0, ep-1 should remain unhidden
        for i in 0..<2 {
            XCTAssertFalse(podcastManager.episodeActionSync.isHidden(guid: episodes[i].guid),
                           "\(episodes[i].guid) should remain unhidden")
        }
    }

    func test_hideEpisodes_emptyArray_doesNothing() async {
        let (_, _) = makePodcastWithEpisodes(count: 1)
        // Should not crash or throw
        _ = await podcastManager.hideEpisodes([]).value
    }

    // MARK: - Durable discovery suppression before listener hide

    private func makePendingDiscoveryFixture(
        selected: [(guid: String, audio: String)],
        otherFeed: [(guid: String, audio: String)] = [],
        healthy: Bool = false
    ) async throws -> (PodcastManager, SyncStore, String, [Episode], [PendingEpisodeWorkSnapshot]) {
        let feed = "https://hide-discovery.example.test/feed.xml"
        let twinFeed = "https://hide-discovery-twin.example.test/feed.xml"
        let selectedPodcast = Podcast(url: feed, title: "Selected")
        context.insert(selectedPodcast)
        var feeds = [selectedPodcast]
        if !otherFeed.isEmpty {
            let twinPodcast = Podcast(url: twinFeed, title: "Twin")
            context.insert(twinPodcast)
            feeds.append(twinPodcast)
        }
        try context.save()

        func result(_ url: String, rows: [(guid: String, audio: String)]) -> FeedFetchResult {
            var parsed = ParsedPodcast()
            parsed.title = "Discovery test"
            let episodes = rows.enumerated().map { index, source -> ParsedEpisode in
                var episode = ParsedEpisode()
                episode.guid = source.guid
                episode.title = source.guid
                episode.audioUrl = source.audio
                episode.feedItemIndex = index
                return episode
            }
            return FeedFetchResult(url: url, authHeader: nil, parsed: parsed, episodes: episodes)
        }

        // A broken health probe must refuse the listener suppression transaction.
        // The same injected probe also exercises the old hidden-state save failure;
        // listener memory/UI state must not get ahead of the durable decision.
        let manager = PodcastManager(modelContext: context, storeURLProvider: { nil }, storeHealthCheck: { healthy })
        manager.subscriptions = feeds
        let owner = manager.discoveryOwnerKey ?? "legacy-vault"
        let store = SyncStore(container: container)
        var results = [result(feed, rows: selected)]
        if !otherFeed.isEmpty { results.append(result(twinFeed, rows: otherFeed)) }
        let applied = await store.applyFeedResults(results, discoveryOwner: owner)
        XCTAssertTrue(applied.persisted)
        context.refreshAllFromStore()
        let pending = await store.pendingEpisodeWork(owner: owner, limit: 100)
        let materialized = try context.fetch(FetchDescriptor<Episode>())
        let picked = selected.compactMap { source in materialized.first {
            $0.guid == source.guid && $0.podcastUrl == feed && $0.audioUrl == source.audio
        } }
        XCTAssertEqual(picked.count, selected.count)
        return (manager, store, owner, picked, pending)
    }

    func test_explicitSingleHide_refusesBeforeHiddenStateWhenDiscoverySaveIsUnavailable() async throws {
        let guid = "hide-single-\(UUID().uuidString)"
        let (manager, store, owner, episodes, initial) = try await makePendingDiscoveryFixture(
            selected: [(guid, "https://cdn.example.test/\(guid).mp3")])
        let episode = try XCTUnwrap(episodes.first)
        let event = try XCTUnwrap(initial.first { $0.episodeID == episode.persistentModelID })

        let hidden = await manager.toggleHidden(episode: episode).value

        XCTAssertFalse(hidden)
        XCTAssertFalse(manager.episodeActionSync.isHidden(guid: guid),
                       "refused listener suppression must not hide in memory or report success")
        XCTAssertFalse(episode.isPlayed)
        let after = await store.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(after.first { $0.episodeID == event.episodeID }, event,
                       "refused suppression leaves this exact event pending")
    }

    func test_explicitBulkHide_refusesWholeBatchWhenDiscoverySaveIsUnavailable() async throws {
        let first = "hide-bulk-a-\(UUID().uuidString)"
        let second = "hide-bulk-b-\(UUID().uuidString)"
        let twinAudio = "https://other-cdn.example.test/shared.mp3"
        let (manager, store, owner, episodes, initial) = try await makePendingDiscoveryFixture(
            selected: [(first, "https://cdn.example.test/\(first).mp3"),
                       (second, "https://cdn.example.test/\(second).mp3")],
            otherFeed: [(first, twinAudio)])
        XCTAssertEqual(episodes.count, 2)
        let selectedIDs = Set(episodes.map(\.persistentModelID))
        let selectedEvents = initial.filter { selectedIDs.contains($0.episodeID) }
        XCTAssertEqual(selectedEvents.count, 2)
        let twin = try XCTUnwrap(initial.first { $0.feedURL == "https://hide-discovery-twin.example.test/feed.xml" })

        let hidden = await manager.hideEpisodes(episodes).value

        XCTAssertFalse(hidden)
        XCTAssertFalse(manager.episodeActionSync.isHidden(guid: first),
                       "no prefix of a refused batch may be hidden")
        XCTAssertFalse(manager.episodeActionSync.isHidden(guid: second),
                       "no prefix of a refused batch may be hidden")
        XCTAssertTrue(episodes.allSatisfy { !$0.isPlayed })
        let after = await store.pendingEpisodeWork(owner: owner, limit: 100)
        for event in selectedEvents {
            XCTAssertEqual(after.first { $0.episodeID == event.episodeID }, event,
                           "each selected event must remain pending on batch refusal")
        }
        XCTAssertEqual(after.first { $0.episodeID == twin.episodeID }, twin,
                       "same GUID on another feed is outside the selected batch")
    }

    func test_explicitBulkHide_suppressesExactEventsAndKeepsNotificationIndependent() async throws {
        let first = "hide-saved-a-\(UUID())"
        let second = "hide-saved-b-\(UUID())"
        let (manager, store, owner, episodes, original) = try await makePendingDiscoveryFixture(
            selected: [(first, "https://cdn.example.test/\(first).mp3"),
                       (second, "https://cdn.example.test/\(second).mp3")],
            otherFeed: [(first, "https://other-cdn.example.test/shared.mp3")], healthy: true)
        let selectedIDs = Set(episodes.map(\.persistentModelID))
        let applied = await manager.hideEpisodes(episodes).value
        XCTAssertTrue(applied)
        let after = await store.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(after.count, original.count)
        for row in original {
            let saved = try XCTUnwrap(after.first { $0.eventID == row.eventID })
            if selectedIDs.contains(row.episodeID) {
                XCTAssertTrue(manager.episodeActionSync.isHidden(guid: row.episodeGUID))
                XCTAssertEqual(saved.work.queue, .suppressed)
                XCTAssertEqual(saved.work.download, .suppressed)
                XCTAssertEqual(saved.work.notification, .pending)
            } else {
                XCTAssertEqual(saved, row)
            }
        }
    }
}

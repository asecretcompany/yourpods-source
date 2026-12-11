import XCTest
import SwiftData
@testable import YourPods

/// The `for action in actions` loop in `EpisodeActionSyncService.syncEpisodeActions`.
///
/// It runs on the MainActor and, for every action whose position disagreed with the
/// stored one, called four separate helpers — `lookupDevicePosition`,
/// `lookupEpisodeMetadata`, `isEpisodePlayed`, `lookupSkipOutroSeconds` — each of
/// which walked `subscriptions × podcast.episodes` with `.first(where:)`. That is
/// four library scans per action, on the main thread, with no `Task.yield()` and no
/// cancellation check anywhere in the loop.
///
/// The index that makes all four O(1) was already built one line above the loop
/// (`buildEpisodeIndex()`) and used only to compute the action key.
@MainActor
final class EpisodeActionPullLoopTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let testProfileId = "test-profile-pull-loop"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        cleanupActionMapFile()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        clearTestDefaults()
        cleanupActionMapFile()
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        var keys = ["activeProfileId", "episodeActionMap", "syncConflictCounts",
                    "lastEpisodeActionSync_\(testProfileId)",
                    "subscriptionUrls_\(testProfileId)"]
        keys.append("pendingSubscriptionAdds_\(testProfileId)")
        keys.append("pendingSubscriptionFetches_\(testProfileId)")
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    }

    private func cleanupActionMapFile() {
        try? FileManager.default.removeItem(at: EpisodeActionSyncService.actionMapFileURL)
        try? FileManager.default.removeItem(at: EpisodeActionSyncService.actionMapFileURL(forProfile: testProfileId))
    }

    @discardableResult
    private func insertPodcast(url: String, episodeCount: Int, listenedSeconds: Int = 0) -> Podcast {
        let podcast = Podcast(url: url, title: "Pod \(url)")
        context.insert(podcast)
        for i in 0..<episodeCount {
            let ep = Episode(
                guid: "\(url)#ep-\(i)",
                title: "Episode \(i)",
                episodeDescription: nil,
                audioUrl: "\(url)/ep-\(i).mp3",
                pubDate: Date(),
                imageUrl: nil,
                durationSeconds: 3600,
                link: nil,
                chaptersUrl: nil,
                transcriptUrl: nil,
                podcast: podcast
            )
            ep.listenedSeconds = listenedSeconds
            context.insert(ep)
        }
        try! context.save()
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()
        return podcast
    }

    // MARK: - One indexed resolution replaces four library scans

    /// The resolution ladder the four helpers each re-implemented: exact GUID,
    /// case-insensitive GUID, the key used as an audio URL, then the action's
    /// separate audio URL. Every rung has to keep resolving to the same episode —
    /// a miss here is a conflict silently dropped as "unresolvable", which is
    /// indistinguishable from no conflict at all.
    func test_resolveAgainstIndex_matchesEveryRungOfTheScanLadder() {
        let url = "https://ladder.example.com/feed"
        let podcast = insertPodcast(url: url, episodeCount: 3)
        let target = podcast.episodes.first(where: { $0.guid == "\(url)#ep-1" })!
        let service = manager.episodeActionSync!
        let index = service.buildEpisodeIndex()

        let cases: [(name: String, guid: String, fallback: String?)] = [
            ("exact guid", target.guid, nil),
            ("case-insensitive guid", target.guid.uppercased(), nil),
            ("key is the audio url", target.audioUrl!, nil),
            ("audio url arrives as the fallback", "unknown-key", target.audioUrl),
        ]

        for testCase in cases {
            let resolved = service.resolveEpisode(
                guid: testCase.guid, audioUrlFallback: testCase.fallback, in: index
            )
            XCTAssertEqual(resolved?.episode.guid, target.guid, "\(testCase.name): resolved to the wrong episode")
            XCTAssertEqual(resolved?.podcast.url, url, "\(testCase.name): resolved to the wrong podcast")
        }

        XCTAssertNil(service.resolveEpisode(guid: "nothing-matches", audioUrlFallback: nil, in: index),
                     "an unknown key must stay unresolved so the conflict is skipped, not mislabelled")
    }

    // MARK: - Cancellation must not consume the delivery window

    /// A `BGAppRefreshTask` expiring mid-pull. The loop had no cancellation check, so
    /// it ran to completion and then wrote the advanced cursor — marking a window
    /// consumed that the apply step (which *does* check cancellation) never applied.
    /// The actions in it are never delivered again.
    func test_syncEpisodeActions_whenCancelled_doesNotAdvanceTheCursor() async {
        insertPodcast(url: "https://cancel-cursor.example.com/feed", episodeCount: 5, listenedSeconds: 100)

        let serverActions = manager.subscriptions.flatMap { podcast in
            podcast.episodes.map { episode in
                EpisodeAction(
                    podcast: podcast.url, episode: episode.audioUrl ?? "", guid: episode.guid,
                    action: "play", timestamp: 1_790_000_000,
                    position: 2400, started: 0, total: 3600, device: "other-device"
                )
            }
        }
        let spy = PullLoopSpyClient(actions: serverActions)
        manager.setSyncClient(spy, deviceId: "this-device")

        let cursorKey = "lastEpisodeActionSync_\(testProfileId)"
        XCTAssertEqual(UserDefaults.standard.integer(forKey: cursorKey), 0, "precondition: fresh cursor")

        // `syncEpisodeActions` is MainActor-isolated, so the body cannot start until
        // this method suspends — the cancel below is guaranteed to land first.
        let pull = Task { try await self.manager.syncEpisodeActions(force: false, strategy: .ask) }
        pull.cancel()
        _ = try? await pull.value

        XCTAssertEqual(
            UserDefaults.standard.integer(forKey: cursorKey), 0,
            """
            A cancelled pull advanced `since` past actions it never applied. The next \
            sync asks the server for changes after that point and the skipped window \
            is gone for good.
            """
        )
    }

    // MARK: - Scaling

    /// 2000 actions against a 2000-episode library, every one of them in conflict —
    /// the shape produced by a `since=0` pull against gpodder.net, whose episode-action
    /// endpoint is append-only and returns the user's entire listening history.
    func test_syncEpisodeActions_largeConflictingPull_completesQuickly() async throws {
        let podcastCount = 40
        let perPodcast = 50
        for i in 0..<podcastCount {
            insertPodcast(url: "https://scale-\(i).example.com/feed", episodeCount: perPodcast, listenedSeconds: 100)
        }
        let allEpisodes = manager.subscriptions.flatMap(\.episodes)
        XCTAssertEqual(allEpisodes.count, podcastCount * perPodcast, "precondition")

        // Seed the stored map so every incoming action takes the disagreeing-position
        // branch — the one that runs the lookups.
        var stored: [String: EpisodeAction] = [:]
        var incoming: [EpisodeAction] = []
        for podcast in manager.subscriptions {
            for episode in podcast.episodes {
                stored[episode.guid] = EpisodeAction(
                    podcast: podcast.url, episode: episode.audioUrl ?? "", guid: episode.guid,
                    action: "play", timestamp: 1_700_000_000,
                    position: 100, started: 0, total: 3600, device: "this-device"
                )
                incoming.append(EpisodeAction(
                    podcast: podcast.url, episode: episode.audioUrl ?? "", guid: episode.guid,
                    action: "play", timestamp: 1_790_000_000,
                    position: 2400, started: 0, total: 3600, device: "other-device"
                ))
            }
        }
        manager.episodeActionSync.replaceActionMap(stored)

        let spy = PullLoopSpyClient(actions: incoming)
        manager.setSyncClient(spy, deviceId: "this-device")

        let started = CFAbsoluteTimeGetCurrent()
        _ = try await manager.syncEpisodeActions(force: false, strategy: .ask)
        let elapsed = CFAbsoluteTimeGetCurrent() - started

        XCTAssertLessThan(
            elapsed, 5.0,
            """
            \(incoming.count) actions over \(allEpisodes.count) episodes took \
            \(String(format: "%.2f", elapsed))s on the main actor. Four library scans \
            per action is ~\(incoming.count * 4 * allEpisodes.count / 1_000_000)M comparisons, \
            and the user's app is frozen for all of them.
            """
        )
    }

    // MARK: - Strategy (audit 05.3)

    /// The pull loop built a conflict without reading the strategy. Under Server Wins that conflict made
    /// `PlayerManager.syncPlaybackState` skip the catch-up for the loaded episode, so the device kept its own position
    /// and its next push stamped it newest: the opposite of the setting. Device Wins keeps its pull conflicts: Force
    /// Push pulls with it on purpose and shows them (`deliverConflicts(…, bypassStrategyGate: true)`).
    func test_serverWinsPull_raisesNoConflict_butDeviceWinsStillDoes() async throws {
        for (strategy, expected) in [(SyncStrategy.serverWins, 0), (.deviceWins, 1)] {
            clearTestDefaults(); cleanupActionMapFile()
            UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
            let podcast = insertPodcast(url: "https://strategy-\(strategy).example.com/feed", episodeCount: 1, listenedSeconds: 300)
            let ep = try XCTUnwrap(podcast.episodes.first)
            manager.episodeActionSync.replaceActionMap([ep.guid: EpisodeAction(
                podcast: podcast.url, episode: ep.audioUrl ?? "", guid: ep.guid, action: "play",
                timestamp: 1_700_000_000, position: 300, started: 0, total: 3600, device: "this-device")])
            manager.setSyncClient(PullLoopSpyClient(actions: [EpisodeAction(
                podcast: podcast.url, episode: ep.audioUrl ?? "", guid: ep.guid, action: "play",
                timestamp: 1_790_000_000, position: 1500, started: 0, total: 3600, device: "other-device")]),
                deviceId: "this-device")

            let conflicts = try await manager.syncEpisodeActions(force: false, strategy: strategy)

            XCTAssertEqual(conflicts.count, expected, "\(strategy)")
            if strategy == .serverWins {
                XCTAssertNil(UserDefaults.standard.data(forKey: "syncConflictCounts"),
                             "Server Wins must not count a disagreement it never shows")
            }
        }
    }
}

// MARK: - Spy

/// Returns a fixed action list from the shared `SyncClient` pull path.
actor PullLoopSpyClient: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private let actions: [EpisodeAction]

    init(actions: [EpisodeAction]) { self.actions = actions }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: since)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { actions }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

import XCTest
import SwiftData
@testable import YourPods

/// Segment playback NEVER writes `POST /playback/sync` (the sync contract player rule 3,
/// kept for the segment engine after 26.10 retired the playlist player). Playing a
/// bounded moment of an episode must not move that episode's resume state or completion,
/// and must not touch the normal playback reconcile, queue sync or stats.
///
/// Driven through the real `PlayerManager` + `AudioManager` pair, using the engine entry
/// points (`beginSegmentSession`, `loadSegment`, `endSegmentSession`). Every hook a normal
/// episode fires (item changed, periodic progress, pause, skip, the orchestrator's
/// periodic now-playing push) is exercised while a moment is loaded. On Pro, BOTH write
/// channels land on `/playback/sync`: the now-playing CAS push (`syncPlayback`) and
/// episode actions (`uploadEpisodeActions`). So the spy records both, and the episode
/// action outbox is inspected directly, because it is flushed only on a later sync.
///
/// Moments start at 0 so no load reaches `await player.seek` on an asset that never loads.
@MainActor
final class PlaylistPlaybackIsolationTests: XCTestCase {

    /// Records every write that reaches `/playback/sync` on the Pro server.
    private actor PlaybackWriteSpy: SyncClient {
        private(set) var playbackWrites: [String] = []

        var supportsQueueSync: Bool { false }
        var supportsSettingsSync: Bool { false }
        var supportsPlaybackReconciliation: Bool { true }

        func syncPlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?, positionSec: Double?,
                          durationSec: Double?, nowPlaying: Bool?, completed: Bool?, deviceId: String?,
                          clientUpdatedAt: Date?, baseVersion: Int64?, metadata: PlaybackRowMetadata?) async throws -> ProPlaybackSyncResponse? {
            playbackWrites.append("now-playing \(episodeUrl)")
            return nil
        }

        func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
            playbackWrites.append(contentsOf: actions.map { "action \($0.action) \($0.episode)" })
            return []
        }

        /// Actor messages are processed in order; awaiting this after the calls under test
        /// lets anything they already enqueued land first.
        func barrier() {}

        func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
        func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
            SubscriptionDelta(add: [], remove: [], timestamp: 0)
        }
        func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
        func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
            QueueSyncResult(items: items, droppedItems: [], version: 1)
        }
        func getQueue() async throws -> [QueueSyncItem] { [] }
    }

    private var container: ModelContainer!
    private var podcastManager: PodcastManager!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var spy: PlaybackWriteSpy!
    private var tempDir: URL!

    private let profileId = "test-playlist-isolation"
    private let momentAUrl = "https://dts.podtrac.com/redirect.mp3/cdn.example.com/ep-a.mp3"
    private let momentBUrl = "https://cdn.example.com/ep-b.mp3"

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
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("playlist-isolation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: tempDir.appendingPathComponent("baselines.json"))

        spy = PlaybackWriteSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        // The login sync `setSyncClient` starts is not under test (and would reconcile);
        // cancelled before its body ever runs.
        playerManager.cancelInFlightPlaybackSync()
    }

    override func tearDown() async throws {
        clearDefaults()
        try? FileManager.default.removeItem(at: tempDir)
        playerManager = nil
        audioManager = nil
        podcastManager = nil
        container = nil
        spy = nil
        try await super.tearDown()
    }

    private func clearDefaults() {
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "activeProfileId", "pendingPlaylistPositions"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// A moment as the segment engine plays it: namespaced id, the episode's own audio,
    /// a 0–90 s bound that ends in a hand-off.
    private func moment(_ id: String, url: String) -> QueueItem {
        QueueItem(id: QueueItem.playlistSegmentIdPrefix + id, title: "Moment \(id)", podcastTitle: "Show",
                  audioUrl: url, artworkUrl: nil, durationSeconds: 3600,
                  podcastUrl: "https://feed.example.com/rss", pubDate: nil,
                  privacyMode: false, startSec: 0, endSec: 90)
    }

    /// Lets every `Task` the calls under test spawned on the main actor run to its first
    /// hop, then waits for the spy to have processed whatever they sent.
    private func drain() async {
        for _ in 0..<20 { await Task.yield() }
        await spy.barrier()
        for _ in 0..<20 { await Task.yield() }
        await spy.barrier()
    }

    private func outboxMentionsAMoment() -> Bool {
        let episodeUrls = podcastManager.episodeActionSync.outbox.values.map(\.action.episode)
            + podcastManager.actionMap.values.map(\.episode)
        return episodeUrls.contains { $0 == momentAUrl || $0 == momentBUrl }
    }

    // MARK: - The contract

    func test_Scenario_aWholeSegmentSession_neverWritesPlaybackSync_statsOrCompletion() async {
        playerManager.beginSegmentSession()
        await playerManager.loadSegment(moment("a", url: momentAUrl))
        XCTAssertTrue(audioManager.isInSegmentSession, "precondition: the session is open")
        XCTAssertEqual(audioManager.currentItem?.audioUrl, momentAUrl)

        // Every periodic / lifecycle writer a normal episode fires, with a moment loaded.
        audioManager.testableSetPlaybackState(position: 30, duration: 3600)
        playerManager.updateLocalProgress()
        playerManager.syncProgress()
        playerManager.forceSyncProgress()
        playerManager.pause()
        playerManager.play()
        playerManager.seek(to: 40)
        playerManager.skipToNext()                       // a segment raises .requestNext; nothing loads
        XCTAssertEqual(audioManager.currentItem?.audioUrl, momentAUrl,
                       "skip on a moment must not fall through to the ordinary next episode")

        // The engine's caller loads the next moment itself.
        await playerManager.loadSegment(moment("b", url: momentBUrl))
        XCTAssertEqual(audioManager.currentItem?.audioUrl, momentBUrl, "precondition: moment B loaded")

        audioManager.testableSetPlaybackState(position: 89.5, duration: 3600)
        audioManager.testablePlayerTick(90)              // the moment ends (.reachedEnd)

        // ProSyncOrchestrator step 5d reads whatever is loaded and pushes it.
        if let loaded = audioManager.currentItem {
            await playerManager.pushPlaybackWithCAS(item: loaded, positionSec: 90, nowPlaying: true,
                                                    completed: false, client: spy, eventTime: nil, attempt: 1)
        }
        playerManager.markCurrentEpisodeAsPlayed()
        playerManager.endSegmentSession()
        await drain()

        let writes = await spy.playbackWrites
        XCTAssertEqual(writes, [], "segment playback reached /playback/sync")
        XCTAssertFalse(outboxMentionsAMoment(), "a moment's position was queued as an episode action for /playback/sync")
        let stats = await playerManager.statsBuffer.pending
        XCTAssertEqual(stats.count, 0, "a moment was recorded as listening/skip stats")
        XCTAssertEqual(audioManager.queue.count, 0, "a moment leaked into Up Next (and so into queue sync)")
    }

    /// The normal now-playing reconcile must not replace a moment with the server's
    /// episode (or adopt a position into it) while a segment plays.
    func test_theNowPlayingReconcile_leavesAPlayingSegmentAlone() async {
        playerManager.beginSegmentSession()
        await playerManager.loadSegment(moment("a", url: momentAUrl))
        playerManager.pause()   // paused is when the reconcile would otherwise act

        // Position 0 on purpose: an ungated reconcile adopts this episode, and any other
        // position would `await player.seek` on an asset that never loads and wedge the run
        // instead of failing it.
        let server = ProPlaybackState(
            podcastUrl: "https://other.example.com/rss", episodeUrl: "https://other.example.com/ep.mp3",
            episodeGuid: "other-guid", positionSec: 0, durationSec: 3600, title: "Other",
            podcastTitle: "Other Show", artUrl: nil, updatedAt: "2026-09-25T10:00:00Z",
            nowPlaying: true, completed: false, hidden: false)
        await playerManager.reconcileNowPlayingWithServer(preFetchedState: server)

        XCTAssertEqual(audioManager.currentItem?.audioUrl, momentAUrl, "the reconcile replaced the playing moment")
        XCTAssertTrue(audioManager.isInSegmentSession, "the reconcile closed the segment session")
    }

    /// Control for the spy: an ordinary episode's pause DOES reach /playback/sync — so the
    /// empty result above is the gate working, not a harness that cannot see writes.
    func test_control_anOrdinaryEpisodesPause_isSeenByTheSpy() async {
        let episode = QueueItem(id: "ep", title: "Ep", podcastTitle: "P", audioUrl: "https://cdn.example.com/ep.mp3",
                                artworkUrl: nil, durationSeconds: 3600, podcastUrl: "https://feed.example.com/rss",
                                pubDate: nil)
        await audioManager.playEpisode(episode)
        audioManager.testableSetPlaybackState(position: 30, duration: 3600)

        playerManager.pause()
        await drain()

        let writes = await spy.playbackWrites
        XCTAssertTrue(writes.contains { $0.hasPrefix("now-playing https://cdn.example.com/ep.mp3") },
                      "the harness must see an ordinary pause's now-playing push: \(writes)")
    }

    // MARK: - Retired state

    /// 26.9 queued unsent playlist positions here, each carrying the account's username.
    /// Nothing reads the key after 26.10, so the first launch erases it.
    func test_launch_erasesTheRetiredPlaylistPositionQueue() {
        UserDefaults.standard.set(Data("[{\"slug\":\"top\",\"account\":\"a@b.com\"}]".utf8),
                                  forKey: "pendingPlaylistPositions")
        _ = PlayerManager(audioManager: AudioManager(urlResolver: GatedURLResolver()))
        XCTAssertNil(UserDefaults.standard.object(forKey: "pendingPlaylistPositions"))
    }
}

import XCTest
@testable import YourPods

// MARK: - Now-playing reconciliation vs. a load already in flight

/// `performReconciliation` decides whether to take the server's now-playing episode by
/// asking whether this device `isPlaying`. A load the user just started is not playing for
/// most of its life — it is resolving a redirect chain, then buffering — so sync could
/// start a competing `playEpisode` inside that window and win the player from the episode
/// the user had just tapped.
///
/// This is the other half of the field report behind `PlayEpisodeLoadRaceTests`: that suite
/// pins the *consistency* invariant (`currentItem` and the loaded asset always agree), and
/// this one pins *which* episode should win. Consistency alone is not enough — a device
/// that coherently plays the episode sync chose, over the one the user tapped, is still
/// wrong, just no longer silently so.
@MainActor
final class ReconcileDuringLoadTests: XCTestCase {

    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var resolver: GatedURLResolver!

    private let tappedUrl = "https://cdn.example.com/search-episode.mp3"
    private let serverUrl = "https://cdn.example.com/subscribed-episode.mp3"

    override func setUp() async throws {
        try await super.setUp()
        clearDefaults()
        resolver = GatedURLResolver()
        audioManager = AudioManager(urlResolver: resolver)
        playerManager = PlayerManager(audioManager: audioManager)
    }

    override func tearDown() async throws {
        clearDefaults()
        playerManager = nil
        audioManager = nil
        resolver = nil
        try await super.tearDown()
    }

    private func clearDefaults() {
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Fixtures

    private func tappedItem() -> QueueItem {
        QueueItem(
            id: "search-episode",
            title: "Episode From Search",
            podcastTitle: "Unsubscribed Podcast",
            audioUrl: tappedUrl,
            artworkUrl: nil,
            durationSeconds: 1800,
            positionSeconds: 0,
            podcastUrl: "https://example.com/unsubscribed/feed.xml",
            pubDate: nil
        )
    }

    /// `positionSec` defaults to 0 deliberately. These tests are about WHICH episode ends up
    /// owning the player, not about position, and a non-zero position sends `playEpisode`
    /// into `await player.seek(...)` against a remote asset that does not exist — under the
    /// simulator that completion never arrives and the whole run deadlocks rather than
    /// failing. Position reconciliation has its own coverage in `PlaybackSyncTests`.
    private func serverState(nowPlaying: Bool = true, positionSec: Double = 0) -> ProPlaybackState {
        ProPlaybackState(
            podcastUrl: "https://example.com/subscribed/feed.xml",
            episodeUrl: serverUrl,
            episodeGuid: "subscribed-episode",
            positionSec: positionSec,
            durationSec: 3600,
            title: "Old Uncompleted Episode",
            podcastTitle: "Subscribed Podcast",
            artUrl: nil,
            updatedAt: nil,
            nowPlaying: nowPlaying,
            completed: false,
            hidden: nil
        )
    }

    /// Starts a load and suspends until it has reached its redirect-resolution hold.
    private func startHeldLoad() async -> Task<Void, Never> {
        let item = tappedItem()
        await resolver.hold(item.audioUrl)
        let load = Task { await self.audioManager.playEpisode(item) }
        await resolver.waitUntilHolding(item.audioUrl)
        return load
    }

    // MARK: - Scenario: sync answers mid-load

    /// Scenario: the user taps an episode found in search; while its redirect chain is
    /// still resolving, a Pro sync cycle reports the episode this device was last playing.
    /// The tap is the newer intent and must survive.
    func test_reconcileDoesNotTakeThePlayer_whileAUserStartedLoadIsStillResolving() async {
        let load = await startHeldLoad()

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: serverState())

        await resolver.release(tappedUrl)
        _ = await load.value

        XCTAssertEqual(
            audioManager.currentItem?.id,
            "search-episode",
            "sync switched episodes out from under a load the user had already started"
        )
        XCTAssertEqual(audioManager.testableLoadedAssetUrl(), tappedUrl)
    }

    /// The deferral must be reported, not silent — a reconcile that declines has to leave a
    /// marker, or the next field report has nothing to distinguish "deferred correctly"
    /// from "never ran".
    func test_reconcileStillSwitches_whenNoLoadIsInFlight() async {
        // Nothing loading, nothing playing: the ordinary paused handoff still applies.
        await playerManager.reconcileNowPlayingWithServer(preFetchedState: serverState())

        XCTAssertEqual(
            audioManager.currentItem?.audioUrl,
            serverUrl,
            "with an idle player the server's now-playing episode should still be adopted"
        )
        XCTAssertEqual(audioManager.testableLoadedAssetUrl(), serverUrl)
    }

    /// EDGE: the same window, but the server reports the loading episode as completed.
    /// Marking played mid-load would clear the episode the user just asked for.
    func test_EDGE_reconcileDoesNotMarkPlayed_whileALoadIsInFlight() async {
        let load = await startHeldLoad()

        var completedState = serverState()
        completedState = ProPlaybackState(
            podcastUrl: completedState.podcastUrl,
            episodeUrl: tappedUrl,             // same episode the load is bringing up
            episodeGuid: "search-episode",
            positionSec: 1800,
            durationSec: 1800,
            title: completedState.title,
            podcastTitle: completedState.podcastTitle,
            artUrl: nil,
            updatedAt: nil,
            nowPlaying: false,
            completed: true,
            hidden: nil
        )

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: completedState)

        await resolver.release(tappedUrl)
        _ = await load.value

        XCTAssertEqual(
            audioManager.currentItem?.id,
            "search-episode",
            "a completed-flag reconcile cleared the episode the user was still loading"
        )
    }

    // MARK: - Scenario: sync answers while stream recovery means to play

    /// A stream-recovery backoff, or a stall, holds `isPlaying` false while the player still MEANS to play, with no
    /// load in flight. `performReconciliation` read that as idle, so Case 2 loaded the server's episode (which
    /// cancels the parked retry) and Case 1 stopped the loaded one. `loadedItemBusyReason` counts the intent; 5c
    /// already defers on it. Each row builds its own player: the control rows switch it.
    ///
    /// The Case 2 row carries event-time stamps of "now". The reconcile skips a flagged row with no stamp at all, so an
    /// unstamped row would stay on the loaded episode whether or not the deferral held, and prove nothing. The control
    /// rows, the same states with no intent to play, must act.
    func test_reconcile_defersCases1And2_whileStreamRecoveryMeansToPlay_table() async {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let case2 = ProPlaybackState(
            podcastUrl: "https://example.com/subscribed/feed.xml", episodeUrl: serverUrl,
            episodeGuid: "subscribed-episode", positionSec: 0, durationSec: 3600,
            title: "Old Uncompleted Episode", podcastTitle: "Subscribed Podcast", artUrl: nil,
            updatedAt: stamp, nowPlaying: true, completed: false, hidden: nil, clientUpdatedAt: stamp
        )
        let case1 = ProPlaybackState(
            podcastUrl: "https://example.com/unsubscribed/feed.xml", episodeUrl: tappedUrl,
            episodeGuid: "search-episode", positionSec: 1800, durationSec: 1800,
            title: "Episode From Search", podcastTitle: "Unsubscribed Podcast", artUrl: nil,
            updatedAt: stamp, nowPlaying: false, completed: true, hidden: nil, clientUpdatedAt: stamp
        )
        let rows: [(name: String, state: ProPlaybackState, wantsPlayback: Bool, expectedUrl: String?)] = [
            ("Case 2: another episode is flagged now-playing, the player means to play", case2, true, tappedUrl),
            ("Case 1: the loaded episode is completed on the server, the player means to play", case1, true, tappedUrl),
            ("control, Case 2: the same row with no intent to play switches", case2, false, serverUrl),
            ("control, Case 1: the same row with no intent to play clears the finished episode", case1, false, nil),
        ]
        for row in rows {
            clearDefaults()
            audioManager = AudioManager(urlResolver: resolver)
            playerManager = PlayerManager(audioManager: audioManager)
            audioManager.currentItem = tappedItem()
            audioManager.setWantsPlaybackForTest(row.wantsPlayback)

            await playerManager.reconcileNowPlayingWithServer(preFetchedState: row.state)

            XCTAssertEqual(audioManager.currentItem?.audioUrl, row.expectedUrl, row.name)
        }
    }

    // MARK: - Empty-player adopt: the guarantee has to hold where it is used

    /// `adoptServerNowPlayingIntoEmptyPlayer` documents that its caller guarantees an empty
    /// player, so it "never interrupts audio". `restoreNowPlayingFromProServer` establishes
    /// that guarantee *before* awaiting the network — the user can start an episode inside
    /// that await, and the remembered answer is then false.
    func test_restoreNowPlaying_doesNotAdopt_whenThePlayerFillsDuringTheFetch() async throws {
        let spy = GatedPlaybackSpy()
        // The launch pull is independent of this explicit restore. Let its nil response
        // finish before arming the one held fetch whose race this test drives.
        try await audioManager.awaitQueueRestoration()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        await spy.holdResponse(serverState())

        // Player is empty, so the guard at the top of restoreNowPlayingFromProServer passes.
        XCTAssertNil(audioManager.currentItem, "precondition: empty player")
        let restore = Task { await self.playerManager.restoreNowPlayingFromProServer() }
        let deadline = ContinuousClock.now + .seconds(5)
        while await spy.heldFetchCount == 0, ContinuousClock.now < deadline { await Task.yield() }
        let entered = await spy.heldFetchCount
        XCTAssertEqual(entered, 1, "only the explicit restore enters the armed fetch")
        guard entered > 0 else {
            restore.cancel()
            await spy.release()
            await restore.value
            return
        }

        // The user starts an episode while the fetch is still open.
        await audioManager.playEpisode(tappedItem(), preserveCurrent: false, autoPlay: false)

        await spy.release()
        _ = await restore.value
        let finalEntries = await spy.heldFetchCount
        XCTAssertEqual(finalEntries, 1, "launch work cannot satisfy the explicit restore scenario")

        XCTAssertEqual(
            audioManager.currentItem?.id,
            "search-episode",
            "the empty-player adopt ran against a player that was no longer empty"
        )
        XCTAssertEqual(audioManager.testableLoadedAssetUrl(), tappedUrl)
    }

    // MARK: - A now-playing row whose position is not a usable number of seconds

    /// `position_sec` is an unchecked double on the server. A row at `1e300` (or a non-finite value) carries no position:
    /// an empty player does not adopt it, a paused player does not switch to it, and the loaded episode keeps its place.
    /// Before the fix each of these trapped in `Int(_:)`, on every launch and foreground sync.
    func test_reconcile_neverAdoptsOrSeeksFromAnUnusablePosition_table() async {
        let loaded = QueueItem(id: "subscribed-episode", title: "Old Uncompleted Episode", podcastTitle: "Subscribed Podcast",
                               audioUrl: serverUrl, artworkUrl: nil, durationSeconds: 3600, positionSeconds: 120,
                               podcastUrl: "https://example.com/subscribed/feed.xml", pubDate: nil)
        let rows: [(name: String, local: QueueItem?, positionSec: Double, expectedUrl: String?)] = [
            ("control: an empty player adopts a usable row", nil, 0, serverUrl),
            ("empty player, 1e300", nil, 1e300, nil),
            ("empty player, infinity", nil, .infinity, nil),
            ("paused on another episode, 1e300", tappedItem(), 1e300, tappedUrl),
            ("paused on the same episode, 1e300", loaded, 1e300, serverUrl),
        ]
        for row in rows {
            audioManager.stop()
            audioManager.currentItem = row.local
            let positionBefore = row.local?.positionSeconds

            await playerManager.reconcileNowPlayingWithServer(preFetchedState: serverState(positionSec: row.positionSec))

            XCTAssertEqual(audioManager.currentItem?.audioUrl, row.expectedUrl, row.name)
            if row.local != nil {
                XCTAssertEqual(audioManager.currentItem?.positionSeconds, positionBefore, "\(row.name): the local place stands")
            }
        }
    }

    func test_wireSeconds_andTheQueueSignature_readAnUnusableValueAsNoValue() {
        XCTAssertEqual(PlayerManager.wireSeconds(1234.9), 1234)
        XCTAssertNil(PlayerManager.wireSeconds(nil))
        XCTAssertNil(PlayerManager.wireSeconds(1e300))
        XCTAssertNil(PlayerManager.wireSeconds(.nan))
        let items = [QueueSyncItem(podcastUrl: "p", episodeUrl: "a", episodeGuid: "a", sortOrder: 0, positionSec: 1e300),
                     QueueSyncItem(podcastUrl: "p", episodeUrl: "b", episodeGuid: "b", sortOrder: 1, positionSec: 42.7)]
        XCTAssertEqual(PlayerManager.queueSignature(items).map(\.positionSec), [0, 42])
    }
}

// MARK: - Test double

/// `SyncClient` whose `getCurrentPlayback()` stays open until the test releases it, so the
/// window between "the player was empty" and "the answer arrived" can be driven exactly.
actor GatedPlaybackSpy: SyncClient {
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }
    var supportsPlaybackReconciliation: Bool { true }

    private var response: ProPlaybackState?
    private var holding = false
    private(set) var heldFetchCount = 0
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []

    func holdResponse(_ state: ProPlaybackState?) {
        response = state
        heldFetchCount = 0
        holding = true
    }

    func getCurrentPlayback() async throws -> ProPlaybackState? {
        guard holding else { return response }
        heldFetchCount += 1
        await withCheckedContinuation { continuation in
            releaseContinuations.append(continuation)
        }
        return response
    }

    func release() {
        holding = false
        let waiters = releaseContinuations
        releaseContinuations.removeAll()
        for continuation in waiters { continuation.resume() }
    }

    // MARK: - Unused protocol stubs
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: items, droppedItems: [])
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func deleteQueueItem(episodeUrl: String) async throws {}
}

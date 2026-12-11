import XCTest
import SwiftData
@testable import YourPods

/// `setSyncClient` cancel-and-replaces `playbackSyncTask` on every wire-up, and the
/// comment on that line claims the swap stops "the previous profile's sync racing the
/// new one". It did not.
///
/// Cancellation is cooperative, not preemptive: a cancelled task runs to completion
/// unless something in it asks. `syncPlaybackState()` never asked, so the replaced
/// task went on to call `syncEpisodeActions` in full. Every profile switch, every
/// re-login and every cold launch that wires the client twice therefore put a second
/// concurrent pull on the wire against the same `actionMap`.
///
/// The pull loop inside `EpisodeActionSyncService` does check `Task.isCancelled`, but
/// only *per action* — after the network round-trip has already happened. The gate has
/// to be at the top of `syncPlaybackState()`, before the pull is started at all.
///
/// This is also the production half of the `ProSyncOrchestratorTests` "flake": those
/// tests carry a hand-written `drainWireUpPlaybackSync()` workaround precisely because
/// the orphaned task still reached the shared URL stub.
@MainActor
final class PlaybackSyncCancellationGateTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!

    private let testProfileId = "test-playback-cancellation-gate"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        podcastManager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager
        podcastManager.playerManager = playerManager
    }

    override func tearDown() async throws {
        clearTestDefaults()
        playerManager = nil
        audioManager = nil
        podcastManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId",
                    "subscriptionUrls_\(testProfileId)",
                    "lastEpisodeActionSync_\(testProfileId)",
                    "episodeActionMap",
                    "syncConflictCounts"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    /// Wiring a client spawns a `playbackSyncTask` of its own. Drain it before
    /// measuring, or the wire-up's own pull is counted as the one under test.
    private func drainWireUp() async {
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
    }

    // MARK: - The gate

    /// No sleeps, and no race: this test body holds the MainActor from the moment the
    /// task is created until the `await`, so the cancellation is guaranteed to land
    /// before the task body gets a chance to run. That is exactly the shape
    /// `setSyncClient` produces — cancel, then replace, without yielding.
    func test_syncPlaybackState_pullsNothing_whenItsTaskIsAlreadyCancelled() async {
        let client = CountingSyncClient()
        podcastManager.setSyncClient(client, deviceId: "test-device")
        await drainWireUp()
        await client.reset()

        let task = Task { await self.playerManager.syncPlaybackState() }
        task.cancel()
        await task.value

        let calls = await client.calls
        XCTAssertEqual(calls, [], """
            A cancelled playback sync still pulled from the server. `setSyncClient` \
            cancel-and-replaces this task on every profile switch and re-login, so the \
            outgoing profile's pull ran concurrently with the incoming one's against the \
            same action map. Calls seen: \(calls)
            """)
    }

    /// The whole point of the gate, stated as the caller sees it: wiring a second
    /// client must leave exactly one pull on the wire, not two.
    ///
    /// Both handles are captured here because the second wire-up is what *loses* the
    /// first — that is the defect. `drainWireUp()` is no use: it can only reach whatever
    /// `playbackSyncTask` currently holds, and it would cancel the replacement too.
    func test_reWiringTheClient_leavesOnlyOnePullOnTheWire() async {
        let client = CountingSyncClient()

        podcastManager.setSyncClient(client, deviceId: "device-a")
        let orphaned = playerManager.playbackSyncTask
        podcastManager.setSyncClient(client, deviceId: "device-b")
        let live = playerManager.playbackSyncTask

        await orphaned?.value
        await live?.value

        let pulls = await client.calls.filter { $0 == "getEpisodeActions" }.count
        XCTAssertEqual(pulls, 1, """
            Two wire-ups produced \(pulls) pull(s). The first task is cancelled and \
            unreachable — `playbackSyncTask` now holds the second — so nothing awaits it \
            and, without the gate, nothing stops it either: the outgoing profile's pull \
            runs concurrently with the incoming one's.
            """)
    }

    /// Guard against fixing this by gating too hard: an ordinary, uncancelled sync
    /// must still pull. Without this the test above passes on a `syncPlaybackState`
    /// that returns unconditionally.
    func test_syncPlaybackState_stillPulls_whenNotCancelled() async {
        let client = CountingSyncClient()
        podcastManager.setSyncClient(client, deviceId: "test-device")
        await drainWireUp()
        await client.reset()

        await playerManager.syncPlaybackState()

        let calls = await client.calls
        XCTAssertTrue(calls.contains("getEpisodeActions"),
                      "the ordinary path must still reach the server (calls: \(calls))")
    }
}

// MARK: - Stub

/// Records every call and returns immediately. Deliberately non-blocking: the
/// contract under test is *whether* the call happens, not how long it takes, and a
/// blocking stub would need a real-time sleep to observe — which would drop this class
/// out of the Smoke plan.
private actor CountingSyncClient: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private(set) var calls: [String] = []

    func reset() { calls = [] }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] {
        calls.append("pushSubscriptions")
        return []
    }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        calls.append("pullSubscriptionChanges")
        return SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        calls.append("uploadEpisodeActions")
        return []
    }

    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] {
        calls.append("getEpisodeActions")
        return []
    }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        calls.append("syncQueue")
        return QueueSyncResult(items: [], droppedItems: [])
    }

    func getQueue() async throws -> [QueueSyncItem] {
        calls.append("getQueue")
        return []
    }
}

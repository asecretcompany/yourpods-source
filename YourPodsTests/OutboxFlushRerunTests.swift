import XCTest
import SwiftData
@testable import YourPods

/// A flush requested while another flush is in flight must run — not be dropped.
///
/// Before this fix the in-flight guard returned 0 and logged that the running flush
/// "includes this one". It did not: the running flush works from a snapshot taken before
/// the new row existed. A pause row filed during an unrelated upload waited for the next
/// flush of any kind — on gPodder, the next sync — so another app's later finish could be
/// overwritten by it.
@MainActor
final class OutboxFlushRerunTests: XCTestCase {

    private var container: ModelContainer!
    private var manager: PodcastManager!
    private var client: HeldUploadClient!

    private let testProfileId = "test-outbox-rerun"
    private let feedUrl = "https://rerun.example.com/feed"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: container.mainContext)
        client = HeldUploadClient()
    }

    override func tearDown() async throws {
        manager?.clearProfileData(profileId: testProfileId)
        manager = nil
        container = nil
        client = nil
        clearTestDefaults()
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId", "subscriptionUrls_\(testProfileId)", "episodeActionMap",
                    "lastEpisodeActionSync_\(testProfileId)"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func row(_ guid: String, position: Int) -> EpisodeAction {
        EpisodeAction(podcast: feedUrl, episode: "https://rerun.example.com/\(guid).mp3", guid: guid,
                      action: "play", timestamp: Int(Date().timeIntervalSince1970), position: position,
                      started: 0, total: 3600, device: InstallIdentity.installId)
    }

    private func poll(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<2_000 {
            if await condition() { return true }
            await Task.yield()
        }
        return await condition()
    }

    func test_flushRequestedWhileAnotherIsInFlight_runsWhenTheFlightLands() async {
        let sync = manager.episodeActionSync!
        manager.setSyncClient(client, deviceId: "test-device")
        _ = sync.enqueueOutboxAction(row("X", position: 100))

        let first = Task { await sync.flushOutboxReturningCount() }
        let held = await poll { await self.client.heldCount == 1 }
        XCTAssertTrue(held, "precondition: the first flush must be held in flight")

        // The pause row arrives mid-flight, and its own flush meets the guard.
        _ = sync.enqueueOutboxAction(row("Y", position: 900))
        let secondCount = await sync.flushOutboxReturningCount()
        XCTAssertEqual(secondCount, 0, "precondition: the overlapping flush returns at the guard")

        await client.release()
        let pushed = await first.value

        let uploaded = await client.uploadedGuids
        XCTAssertTrue(uploaded.contains("Y"), """
            The row filed during the in-flight flush was never uploaded: the guard dropped the \
            request, and the running flush worked from its old snapshot. Uploaded: \(uploaded)
            """)
        XCTAssertEqual(pushed, 2, "the running flush reports every pass")
        XCTAssertTrue(sync.outbox.isEmpty, "nothing may be left behind: \(sync.outbox.keys.sorted())")
    }

    /// A row replaced under the SAME key while its upload is held must survive the flush: the flush
    /// removes an entry only while it is still the one it snapshotted (`uploadOutboxSnapshot`).
    func test_aRowReplacedUnderTheSameKeyWhileItsUploadIsHeld_survivesTheFlush() async {
        let sync = manager.episodeActionSync!
        manager.setSyncClient(client, deviceId: "test-device")
        let key = sync.enqueueOutboxAction(row("R", position: 100))

        let flight = Task { await sync.flushOutboxReturningCount() }
        let held = await poll { await self.client.heldCount == 1 }
        XCTAssertTrue(held, "precondition: the upload must be held in flight")

        // No flush is requested here: a re-run pass would upload and remove the newer row by itself.
        let replacedKey = sync.enqueueOutboxAction(row("R", position: 500))
        XCTAssertEqual(replacedKey, key, "precondition: the newer row is filed under the same key")

        await client.release()
        _ = await flight.value

        XCTAssertEqual(sync.outbox[key]?.action.position, 500, "the flush deleted the row filed while its upload was in flight")
        let uploaded = await client.uploadedGuids
        XCTAssertEqual(uploaded, ["R"], "only the snapshotted row went out")
    }

    /// Control: a flush with nothing requested during it makes exactly one upload.
    func test_flushWithNoOverlap_uploadsOnce() async {
        let sync = manager.episodeActionSync!
        manager.setSyncClient(client, deviceId: "test-device")
        await client.release()   // never hold
        _ = sync.enqueueOutboxAction(row("X", position: 100))

        let pushed = await sync.flushOutboxReturningCount()

        XCTAssertEqual(pushed, 1)
        let calls = await client.uploadCalls
        XCTAssertEqual(calls, 1)
    }
}

/// A gPodder-shaped client whose FIRST upload is held until `release()`.
actor HeldUploadClient: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private(set) var uploadedGuids: [String] = []
    private(set) var uploadCalls = 0
    private(set) var heldCount = 0
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?

    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        uploadCalls += 1
        if !released && heldCount == 0 {
            heldCount += 1
            await withCheckedContinuation { waiter = $0 }
        }
        uploadedGuids.append(contentsOf: actions.compactMap(\.guid))
        return []
    }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: items, droppedItems: [])
    }

    func getQueue() async throws -> [QueueSyncItem] { [] }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }

    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

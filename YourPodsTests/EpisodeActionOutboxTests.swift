import XCTest
import SwiftData
@testable import YourPods

/// Tests for the episode action outbox + push-before-pull.
///
/// Root cause R1: sendEpisodeAction does `_ = try? await ...` — swallowed,
/// never retried. The outbox ensures every action eventually reaches the server.
@MainActor
final class EpisodeActionOutboxTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let testProfileId = "test-outbox"
    private let testDeviceId = "test-device-outbox"
    private var testOutboxURL: URL!

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)

        // Use a temp file for outbox isolation
        testOutboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-outbox-\(UUID().uuidString).json")
    }

    override func tearDown() async throws {
        clearTestDefaults()
        try? FileManager.default.removeItem(at: testOutboxURL)
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        let keys = [
            "activeProfileId",
            "subscriptionUrls_\(testProfileId)",
            "lastSubscriptionSync_\(testProfileId)",
            "lastEpisodeActionSync_\(testProfileId)",
            "episodeActionMap",
            "syncConflictCounts",
        ]
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    }

    // MARK: - Helpers

    private func makeService(
        client: SyncClient? = nil,
        outboxURL: URL? = nil
    ) -> EpisodeActionSyncService {
        let url = outboxURL ?? testOutboxURL
        return EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [weak self] in self?.manager.subscriptions ?? [] },
            syncClientProvider: { client },
            profileIdProvider: { self.testProfileId },
            deviceIdProvider: { self.testDeviceId },
            outboxFileURL: url
        )
    }

    private func makeAction(guid: String, position: Int, timestamp: Int? = nil) -> EpisodeAction {
        EpisodeAction(
            podcast: "https://example.com/pod1",
            episode: "https://example.com/ep-\(guid).mp3",
            guid: guid,
            action: "play",
            timestamp: timestamp ?? Int(Date().timeIntervalSince1970),
            position: position,
            started: 0,
            total: 3600,
            device: testDeviceId
        )
    }

    @discardableResult
    private func insertPodcast(url: String = "https://example.com/pod1") -> Podcast {
        let podcast = Podcast(url: url, title: "Test Podcast")
        context.insert(podcast)
        let ep = Episode(
            guid: "ep-1",
            title: "Episode 1",
            audioUrl: "https://example.com/ep-ep-1.mp3",
            pubDate: Date(),
            durationSeconds: 3600,
            podcast: podcast
        )
        context.insert(ep)
        try! context.save()
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()
        return podcast
    }

    // MARK: - 1.1 Outbox API

    /// sendEpisodeAction must keep the action in the outbox when upload throws.
    func test_sendEpisodeAction_keepsActionInOutbox_whenUploadThrows() async {
        let failClient = OutboxMockSyncClient(shouldFail: true)
        let service = makeService(client: failClient)

        let action = makeAction(guid: "fail-guid", position: 300)
        await service.sendEpisodeAction(action)

        XCTAssertFalse(service.outbox.isEmpty,
                       "Action must remain in outbox after upload failure")
        XCTAssertEqual(service.outbox["fail-guid"]?.action.position, 300)
    }

    /// sendEpisodeAction must clear the outbox entry when upload succeeds.
    func test_sendEpisodeAction_clearsOutboxEntry_whenUploadSucceeds() async {
        let successClient = OutboxMockSyncClient(shouldFail: false)
        let service = makeService(client: successClient)

        let action = makeAction(guid: "ok-guid", position: 300)
        await service.sendEpisodeAction(action)

        XCTAssertTrue(service.outbox.isEmpty,
                      "Outbox must be empty after successful upload")
    }

    // MARK: - 1.2 Flush algorithm

    /// Outbox must restore from file across service reinit.
    func test_outbox_restoresFromFile_acrossServiceReinit() {
        // Use a specific file path to ensure both services share it
        let sharedURL = testOutboxURL!
        let dummyClient = OutboxMockSyncClient(shouldFail: true)
        let service1 = makeService(client: dummyClient, outboxURL: sharedURL)

        let action = makeAction(guid: "persist-guid", position: 400)
        service1.enqueueOutboxAction(action)

        // Verify the file was written
        XCTAssertTrue(FileManager.default.fileExists(atPath: sharedURL.path),
                      "Outbox file must exist after enqueue")

        // New service instance with the same outbox file
        let service2 = makeService(client: dummyClient, outboxURL: sharedURL)
        service2.loadOutbox()

        XCTAssertEqual(service2.outbox["persist-guid"]?.action.position, 400,
                       "Outbox must survive service reinit via file persistence")
    }

    /// flushOutbox must skip network when the task is cancelled.
    func test_outboxFlush_skipsNetwork_whenTaskCancelled() async {
        let trackingClient = OutboxMockSyncClient(shouldFail: false)
        let service = makeService(client: trackingClient)

        let action = makeAction(guid: "cancel-guid", position: 200)
        service.enqueueOutboxAction(action)

        // Create and immediately cancel the task
        let flushTask = Task {
            await service.flushOutbox()
        }
        flushTask.cancel()
        await flushTask.value

        // Action must still be in outbox (not uploaded)
        XCTAssertFalse(service.outbox.isEmpty,
                       "Cancelled flush must not remove outbox entries")
        let uploaded = await trackingClient.uploadedActions
        XCTAssertTrue(uploaded.isEmpty,
                      "Cancelled flush must not call uploadEpisodeActions")
    }

    /// flushOutbox must only upload entries for the active profile.
    func test_outboxFlush_onlyUploadsActiveProfileEntries() async {
        let trackingClient = OutboxMockSyncClient(shouldFail: false)
        
        // Service 1: enqueue for "other-profile"
        let otherService = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [weak self] in self?.manager.subscriptions ?? [] },
            syncClientProvider: { trackingClient },
            profileIdProvider: { "other-profile" },
            deviceIdProvider: { self.testDeviceId },
            outboxFileURL: testOutboxURL
        )
        let otherAction = makeAction(guid: "other-guid", position: 200)
        otherService.enqueueOutboxAction(otherAction)
        
        // Service 2: enqueue for the active profile and flush
        let service = makeService(client: trackingClient)
        service.loadOutbox() // picks up the other-profile entry from disk
        
        let action1 = makeAction(guid: "active-guid", position: 100)
        service.enqueueOutboxAction(action1)

        await service.flushOutbox()

        // Only the active profile's entry should have been uploaded
        let uploaded = await trackingClient.uploadedActions
        XCTAssertEqual(uploaded.count, 1)
        XCTAssertEqual(uploaded.first?.guid, "active-guid")

        // The other-profile entry must remain
        XCTAssertNotNil(service.outbox["other-guid"],
                        "Other-profile entries must not be removed by flush")
    }

    /// Vault mode (no sync client) must not enqueue actions.
    func test_vaultMode_doesNotEnqueue_whenNoSyncClient() {
        let service = makeService(client: nil)

        let action = makeAction(guid: "vault-guid", position: 100)
        service.enqueueOutboxAction(action)

        XCTAssertTrue(service.outbox.isEmpty,
                      "Vault mode must not enqueue outbox actions")

        // But actionMap should still be updated
        XCTAssertEqual(service.actionMap["vault-guid"]?.position, 100,
                       "Vault mode must still update actionMap locally")
    }

    /// Force pull must preserve and flush outbox entries.
    func test_forcePull_preservesAndFlushesOutboxEntries() async throws {
        insertPodcast()
        let trackingClient = OutboxMockSyncClient(shouldFail: false)
        let service = makeService(client: trackingClient)
        service.loadActionMap()

        // Enqueue an action before sync
        let action = makeAction(guid: "pre-sync-guid", position: 300)
        service.enqueueOutboxAction(action)

        // Run sync (force=true) — outbox should be flushed as first step
        _ = try await service.syncEpisodeActions(force: true, strategy: .serverWins)

        // Outbox should be empty after successful flush
        XCTAssertTrue(service.outbox.isEmpty,
                      "Outbox must be empty after sync flushes it")

        // The action should have been uploaded
        let uploaded = await trackingClient.uploadedActions
        XCTAssertTrue(uploaded.contains(where: { $0.guid == "pre-sync-guid" }),
                      "Sync must flush outbox as push-before-pull")
    }

    /// Outbox must cap at maxEntries, dropping oldest.
    func test_outbox_dropsOldestEntry_beyondCap() {
        let service = makeService(client: OutboxMockSyncClient(shouldFail: true))
        // The production cap is 5 000 (a bulk "Mark as Played" on a back catalog must fit); the behaviour at the cap is the same.
        service.outboxCap = 500

        // Fill up to max + 1 with distinct timestamps
        let max = 500
        for i in 0...max {
            let action = makeAction(guid: "cap-\(i)", position: i, timestamp: i)
            service.enqueueOutboxAction(action)
        }

        XCTAssertLessThanOrEqual(service.outbox.count, max,
                                 "Outbox must cap at \(max) entries")

        // The oldest entry (timestamp 0) should have been dropped
        XCTAssertNil(service.outbox["cap-0"],
                     "Oldest entry must be dropped when cap exceeded")

        // The newest entry should exist
        XCTAssertNotNil(service.outbox["cap-\(max)"],
                        "Newest entry must survive cap enforcement")
    }

    /// Summary's pushedCount must reflect the outbox flush.
    func test_syncEpisodeActions_recordsPushedCount_fromOutboxFlush() async throws {
        insertPodcast()
        let trackingClient = OutboxMockSyncClient(shouldFail: false)
        let service = makeService(client: trackingClient)
        service.loadActionMap()

        let action1 = makeAction(guid: "push-1", position: 100)
        let action2 = makeAction(guid: "push-2", position: 200)
        service.enqueueOutboxAction(action1)
        service.enqueueOutboxAction(action2)

        _ = try await service.syncEpisodeActions(force: true, strategy: .serverWins)

        let summary = service.lastSyncSummary
        XCTAssertNotNil(summary)
        XCTAssertEqual(summary?.pushedCount, 2,
                       "pushedCount must reflect the number of outbox entries flushed")
    }

    // MARK: - Conflict resolution is a durable push

    /// Resolving a conflict is the ONE push where the user explicitly chose the
    /// position. A fire-and-forget upload loses that choice on any transient
    /// failure, silently — and the next sync re-detects the same conflict because
    /// the server still holds the position the user rejected.
    ///
    /// The resolution must land in the outbox (and on disk) *before* the network is
    /// touched, so it survives a failed upload and is retried next cycle.
    func test_resolveConflict_keepsResolutionInOutbox_whenUploadFails() async {
        insertPodcast()
        let attempted = expectation(description: "upload attempted")
        let client = ResolutionSpyClient(shouldFail: true, onUpload: { attempted.fulfill() })
        let service = makeService(client: client)
        service.loadActionMap()

        await service.resolveConflict(makeConflict(guid: "ep-1"), chosenPosition: 900)

        // Durable ACROSS a failed upload: the user's choice is written and enqueued
        // before the network is touched, so a refusal cannot lose it.
        XCTAssertEqual(service.outbox["ep-1"]?.action.position, 900,
                       "The user's chosen position must be queued before the upload is attempted")
        XCTAssertEqual(onDiskOutbox()["ep-1"]?.action.position, 900,
                       "The queued resolution must be persisted, so it survives a process kill")

        await fulfillment(of: [attempted], timeout: 5)
        _ = await poll { service.outbox["ep-1"] == nil }

        // Survives the failure: still queued, still carrying the user's choice.
        XCTAssertEqual(service.outbox["ep-1"]?.action.position, 900,
                       "A failed resolution upload must stay queued for the next sync cycle")
        XCTAssertEqual(onDiskOutbox()["ep-1"]?.action.position, 900,
                       "A failed resolution upload must stay persisted")
    }

    /// Positive control for the test above: the same observation window (the same
    /// poll, the same expectation) DOES see the entry leave the outbox when the
    /// upload succeeds. Without this, "still there" is equally consistent with a
    /// harness that never observes a removal.
    ///
    /// What it does not prove: it cannot distinguish "removed after a successful
    /// flush" from "never enqueued" — that is exactly what the failing-upload test
    /// above pins down, and why both are needed.
    func test_resolveConflict_clearsOutboxAndPushesChosenPosition_whenUploadSucceeds() async {
        insertPodcast()
        let attempted = expectation(description: "upload attempted")
        let client = ResolutionSpyClient(shouldFail: false, onUpload: { attempted.fulfill() })
        let service = makeService(client: client)
        service.loadActionMap()

        await service.resolveConflict(makeConflict(guid: "ep-1"), chosenPosition: 900)

        await fulfillment(of: [attempted], timeout: 5)
        let drained = await poll { service.outbox["ep-1"] == nil }
        XCTAssertTrue(drained, "A successfully uploaded resolution must leave the outbox")

        let uploaded = await client.uploadedActions
        XCTAssertEqual(uploaded.filter { $0.guid == "ep-1" }.map(\.position), [900],
                       "The resolution push must carry the position the user chose, exactly once")
    }

    // MARK: - The resolution is written to disk even when the throttle is closed

    /// `enqueueOutboxAction` persists the action map through a 60-second throttle, which
    /// is right for hot playback writes and wrong for this one: a conflict resolution is
    /// a critical save point, so `resolveConflict` force-persists as well.
    ///
    /// A fresh service starts with `lastActionMapPersistTime = .distantPast`, so the
    /// throttled write always fires and the force-persist looks redundant — which is why
    /// deleting it survived every test. Mid-playback, which is when a conflict sheet is
    /// actually answered, the throttle is closed and the force-persist is the only thing
    /// that writes. This primes the throttle first, so it is testing the case that
    /// matters.
    ///
    /// What it pins: that a write happens. That the write is *durable* is pinned
    /// separately by `test_outbox_restoresFromFile_acrossServiceReinit`.
    func test_resolveConflict_persistsTheActionMap_evenWhenTheThrottleIsClosed() async {
        insertPodcast()
        let service = makeService(client: OutboxMockSyncClient(shouldFail: true))
        service.loadActionMap()

        // Close the throttle: this write sets lastActionMapPersistTime to now, so the
        // throttled write inside the next enqueue is suppressed.
        service.enqueueOutboxAction(makeAction(guid: "ep-1", position: 10))
        let persistsBefore = service.actionMapPersistCount

        await service.resolveConflict(makeConflict(guid: "ep-1"), chosenPosition: 900)

        XCTAssertEqual(service.actionMapPersistCount, persistsBefore + 1,
                       "A conflict resolution must write the action map even inside the throttle window")
        XCTAssertEqual(service.getLatestAction(for: "ep-1")?.position, 900,
                       "…and the position written must be the one the user chose")
    }

    // MARK: - An entry can only be removed by the key it was filed under

    /// `enqueueOutboxAction` files an entry under `canonicalActionKey`, which resolves
    /// the action's guid against the local episode index. The flush recomputed
    /// `action.guid ?? action.episode` instead. The two diverge whenever the action's own
    /// guid is not a local episode guid but its audio URL still resolves — and then the
    /// removal is a silent no-op, so the entry survives its own **successful** push and
    /// is re-uploaded on every sync for the life of the install.
    ///
    /// Table-driven over both divergent shapes. The straightforward shape (guid IS the
    /// local episode guid) is covered by the existing
    /// `test_sendEpisodeAction_clearsOutboxEntry_whenUploadSucceeds`.
    func test_outboxFlush_removesEntriesFiledUnderACanonicalKey_afterASuccessfulPush() async {
        insertPodcast()
        let cases: [(name: String, guid: String?)] = [
            // The server-originated conflict shape: YourPodsProClient documents that the
            // guid IS the episode URL when the server reports no guid of its own.
            ("guid is the episode URL", "https://example.com/ep-ep-1.mp3"),
            // gpodder.net strips guids entirely.
            ("no guid at all", nil),
        ]

        for c in cases {
            let client = OutboxMockSyncClient(shouldFail: false)
            let service = makeService(
                client: client,
                outboxURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("test-outbox-\(UUID().uuidString).json")
            )
            let action = EpisodeAction(
                podcast: "https://example.com/pod1",
                episode: "https://example.com/ep-ep-1.mp3",
                guid: c.guid,
                action: "play",
                timestamp: Int(Date().timeIntervalSince1970),
                position: 300,
                started: 0,
                total: 3600,
                device: testDeviceId
            )

            service.enqueueOutboxAction(action)
            XCTAssertNotNil(service.outbox["ep-1"],
                            "\(c.name): precondition — the entry is filed under the local episode's guid")

            await service.flushOutbox()

            let uploaded = await client.uploadedActions
            XCTAssertEqual(uploaded.count, 1, "\(c.name): the push must actually have happened")
            XCTAssertTrue(service.outbox.isEmpty,
                          "\(c.name): a successfully pushed entry must not survive its own success — got \(service.outbox.keys.sorted())")
        }
    }

    /// The same divergence, on the path conflict resolution newly routes into the outbox. A
    /// Pro account with a gPodder/Nextcloud bridge builds server-originated conflicts as
    /// `episodeGuid: sc.episodeGuid ?? sc.episodeUrl`, so for the normal case — the server
    /// reporting no guid — the conflict's guid *is* the episode URL. Before that change this
    /// path never touched the outbox at all, so that change owns what happens once it does.
    func test_resolveConflict_serverOriginatedShape_leavesNothingQueued_afterASuccessfulPush() async {
        insertPodcast()
        let episodeUrl = "https://example.com/ep-ep-1.mp3"
        let attempted = expectation(description: "upload attempted")
        let client = ResolutionSpyClient(shouldFail: false, onUpload: { attempted.fulfill() })
        let service = makeService(client: client)
        service.loadActionMap()

        let conflict = SyncConflict(
            episodeGuid: episodeUrl,          // the server sent no guid of its own
            episodeTitle: "Episode 1",
            podcastTitle: "Test Podcast",
            podcastUrl: "https://example.com/pod1",
            artworkUrl: nil,
            audioUrl: episodeUrl,
            localPosition: 900,
            serverPosition: 60,
            serverTimestamp: Int(Date().timeIntervalSince1970),
            totalDuration: 3600,
            occurrenceCount: 1,
            isServerOriginated: true
        )
        await service.resolveConflict(conflict, chosenPosition: 900)

        await fulfillment(of: [attempted], timeout: 5)
        let drained = await poll { service.outbox.isEmpty }

        XCTAssertTrue(drained,
                      "A server-originated resolution that pushed successfully must leave the outbox — got \(service.outbox.keys.sorted())")
    }

    // MARK: - A 200 is not proof of persistence for every entry pushed

    /// The core fix, stated as the adversarial case: the server acks ONE of two
    /// pushed entries (a partial success under the sync contract — the server's CAS
    /// upsert can early-return on a store error partway through a batch). A double that
    /// echoes back everything it was handed is structurally incapable of failing
    /// this test; `AckControlledSyncClient` here truncates the accepted array.
    func test_outboxFlush_retainsEntry_absentFromAcceptedArray() async {
        let action1 = makeAction(guid: "ep-acked", position: 100)
        let action2 = makeAction(guid: "ep-not-acked", position: 200)
        let client = AckControlledSyncClient(acceptedEpisodeUrls: [action1.episode])
        let service = makeService(client: client)
        service.enqueueOutboxAction(action1)
        service.enqueueOutboxAction(action2)

        let pushed = await service.flushOutboxReturningCount()

        XCTAssertNil(service.outbox["ep-acked"], "the acked entry must be removed")
        XCTAssertNotNil(service.outbox["ep-not-acked"],
                        "an entry absent from accepted[] must be RETAINED, not removed on the strength of the 200 alone")
        XCTAssertEqual(pushed, 1, "only the actually-accepted entry counts as pushed")
    }

    /// A present but EMPTY `accepted[]` is a real, authoritative answer (an
    /// all-conflict batch) — not the same as no information at all. Every entry
    /// sent must be retained.
    func test_outboxFlush_retainsEverything_whenAcceptedArrayIsPresentButEmpty() async {
        let action = makeAction(guid: "ep-1", position: 100)
        let client = AckControlledSyncClient(acceptedEpisodeUrls: [])
        let service = makeService(client: client)
        service.enqueueOutboxAction(action)

        let pushed = await service.flushOutboxReturningCount()

        XCTAssertNotNil(service.outbox["ep-1"],
                        "a present-but-empty accepted[] means the server accepted none of this chunk")
        XCTAssertEqual(pushed, 0)
    }

    /// Regression guard for the fix's own warning: a double that returns `nil`
    /// (no ack info — decode failure against a request the server already
    /// committed) must NOT be read as "nothing accepted". The old trust-the-send
    /// behavior must be preserved for this population, or every such push would
    /// be retried forever despite the server having already recorded it.
    func test_outboxFlush_trustsTheSend_whenAckInfoIsUnavailable() async {
        let action1 = makeAction(guid: "ep-1", position: 100)
        let action2 = makeAction(guid: "ep-2", position: 200)
        let client = AckControlledSyncClient(acceptedEpisodeUrls: nil)
        let service = makeService(client: client)
        service.enqueueOutboxAction(action1)
        service.enqueueOutboxAction(action2)

        let pushed = await service.flushOutboxReturningCount()

        XCTAssertTrue(service.outbox.isEmpty,
                      "with no ack info at all, both entries must still be removed — trusting the send, as before this fix")
        XCTAssertEqual(pushed, 2)
    }

    /// Same regression guard against the REAL no-ack-channel population: a
    /// client that only implements `uploadEpisodeActions` (gPodder shape)
    /// inherits the protocol default, which now returns `nil`. Must behave
    /// identically to before the ack fix.
    func test_outboxFlush_trustsTheSend_forAClientWithNoAckChannel() async {
        let action = makeAction(guid: "ep-1", position: 100)
        let client = OutboxMockSyncClient(shouldFail: false)
        let service = makeService(client: client)
        service.enqueueOutboxAction(action)

        let pushed = await service.flushOutboxReturningCount()

        XCTAssertTrue(service.outbox.isEmpty, "a client with no ack channel at all must still have its push trusted")
        XCTAssertEqual(pushed, 1)
    }

    // MARK: - Conflict-resolution helpers

    private func makeConflict(guid: String) -> SyncConflict {
        SyncConflict(
            episodeGuid: guid,
            episodeTitle: "Episode 1",
            podcastTitle: "Test Podcast",
            podcastUrl: "https://example.com/pod1",
            artworkUrl: nil,
            audioUrl: "https://example.com/ep-\(guid).mp3",
            localPosition: 900,
            serverPosition: 60,
            serverTimestamp: Int(Date().timeIntervalSince1970),
            totalDuration: 3600,
            occurrenceCount: 1
        )
    }

    private func onDiskOutbox() -> [String: OutboxEntry] {
        guard let data = try? Data(contentsOf: testOutboxURL),
              let decoded = try? JSONDecoder().decode([String: OutboxEntry].self, from: data)
        else { return [:] }
        return decoded
    }

    /// Yield-based wait — never a real-time sleep (a project rule bans those in tests).
    /// Returns the condition's final value so callers can assert on it.
    @discardableResult
    private func poll(iterations: Int = 2_000, until condition: () -> Bool) async -> Bool {
        for _ in 0..<iterations {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }
}

// MARK: - Spy: records upload attempts for conflict resolution

/// Counts and reports upload attempts so a test can observe the fire-and-forget
/// push without sleeping. `shouldFail` selects the transient-failure case.
private actor ResolutionSpyClient: SyncClient {
    let shouldFail: Bool
    private let onUpload: @Sendable () -> Void
    private(set) var uploadedActions: [EpisodeAction] = []

    init(shouldFail: Bool, onUpload: @escaping @Sendable () -> Void) {
        self.shouldFail = shouldFail
        self.onUpload = onUpload
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        defer { onUpload() }
        if shouldFail {
            throw NSError(domain: "test", code: 500,
                          userInfo: [NSLocalizedDescriptionKey: "Upload failed"])
        }
        uploadedActions.append(contentsOf: actions)
        return []
    }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    var supportsQueueSync: Bool { false }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    var supportsSettingsSync: Bool { false }
}

// MARK: - Mock SyncClient

actor OutboxMockSyncClient: SyncClient {
    let shouldFail: Bool
    private(set) var uploadedActions: [EpisodeAction] = []

    init(shouldFail: Bool) {
        self.shouldFail = shouldFail
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        if shouldFail {
            throw NSError(domain: "test", code: 500, userInfo: [NSLocalizedDescriptionKey: "Upload failed"])
        }
        uploadedActions.append(contentsOf: actions)
        return []
    }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    var supportsQueueSync: Bool { false }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    var supportsSettingsSync: Bool { false }
}

// MARK: - Ack-controlled spy

/// Answers the batch upload with a scripted `accepted[]` — or `nil` for "no ack
/// info available" (decode failure / no network call), distinct from a present
/// but empty array (server determined nothing was accepted). This is the
/// distinction the ack fix depends on; `OutboxMockSyncClient` above cannot make it
/// since it has no ack channel at all (always falls to the protocol default).
private actor AckControlledSyncClient: SyncClient {
    /// `nil` = no ack info; non-nil (possibly empty) = the server's authoritative
    /// accepted episodeUrls for whatever gets pushed.
    private let acceptedEpisodeUrls: [String]?
    private(set) var uploadedBatches: [[EpisodeAction]] = []

    init(acceptedEpisodeUrls: [String]?) {
        self.acceptedEpisodeUrls = acceptedEpisodeUrls
    }

    func uploadEpisodeActionsRecordingVersions(
        _ actions: [EpisodeAction]
    ) async throws -> [ProPlaybackSyncResponse.Accepted]? {
        uploadedBatches.append(actions)
        return acceptedEpisodeUrls?.map { ProPlaybackSyncResponse.Accepted(episodeUrl: $0, version: 1) }
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    var supportsQueueSync: Bool { false }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: [], droppedItems: [])
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    var supportsSettingsSync: Bool { false }
}

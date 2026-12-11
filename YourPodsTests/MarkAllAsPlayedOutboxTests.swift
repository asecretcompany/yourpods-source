import XCTest
import SwiftData
@testable import YourPods

/// "Mark All as Played" (and a multi-select Mark as Played) wrote the plays only into the local action map and then
/// uploaded from an unstructured `Task` with `try?`: batches of 50 through `uploadEpisodeActions`, then one
/// `syncPlayback(completed: true)` per episode, errors swallowed, "Uploaded N play actions" logged unconditionally, nothing
/// stopping at a 429. Any request that failed, or a phone locked mid-loop, lost its play for good: the local map said played,
/// the server never learned, and no later sync re-sent it (gap5-5).
///
/// Every episode the action touches now goes through the two durable queues the single-episode path already uses (the action
/// outbox and the completion outbox), stamped with the moment of the tap, and one flush plus one drain send them: the flush
/// batches 50 actions per request, the drain sends one completion per request, and both stop at the first systemic failure.
/// What fails stays queued for the next sync.
@MainActor
final class MarkAllAsPlayedOutboxTests: XCTestCase {

    private actor BulkSpy: SyncClient {
        var supportsQueueSync: Bool { false }
        var supportsSettingsSync: Bool { false }
        /// When set, every request throws it.
        private var failure: Error?
        private(set) var uploadAttempts = 0
        private(set) var uploadBatches: [[EpisodeAction]] = []
        private(set) var playbackAttempts = 0
        struct Playback { let episodeUrl: String; let completed: Bool?; let clientUpdatedAt: Date?; let positionSec: Double? }
        private(set) var playbacks: [Playback] = []

        func setFailure(_ error: Error?) { failure = error }

        /// Parks the next upload until released (a request on the wire when backgrounding cancels sync work).
        private var parkUploads = false
        private var uploadGate: CheckedContinuation<Void, Never>?
        private(set) var uploadParked = false
        func setParkUploads(_ value: Bool) { parkUploads = value }
        func releaseUpload() { uploadGate?.resume(); uploadGate = nil }

        func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
            uploadAttempts += 1
            if parkUploads {
                uploadParked = true
                await withCheckedContinuation { (gate: CheckedContinuation<Void, Never>) in uploadGate = gate }
                uploadParked = false
            }
            if let failure { throw failure }
            uploadBatches.append(actions)
            return []
        }

        func syncPlayback(
            podcastUrl: String, episodeUrl: String, episodeGuid: String?, positionSec: Double?, durationSec: Double?,
            nowPlaying: Bool?, completed: Bool?, deviceId: String?, clientUpdatedAt: Date?, baseVersion: Int64?,
            metadata: PlaybackRowMetadata?
        ) async throws -> ProPlaybackSyncResponse? {
            playbackAttempts += 1
            if let failure { throw failure }
            playbacks.append(Playback(episodeUrl: episodeUrl, completed: completed, clientUpdatedAt: clientUpdatedAt, positionSec: positionSec))
            return nil
        }

        func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
        func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
            SubscriptionDelta(add: [], remove: [], timestamp: 0)
        }
        func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
        func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
        func getQueue() async throws -> [QueueSyncItem] { [] }
    }

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let profileId = "bulk-played-profile"

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
        activateYourPodsTestProfile(id: profileId, on: manager)   // completions queue only for a YourPods profile (audit 05.15)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        UserDefaults.standard.removeObject(forKey: "serverProfiles")
        try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: profileId))
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: appSupport.appendingPathComponent("pendingActionOutbox.json"))
        }
        manager = nil; context = nil; container = nil
        try await super.tearDown()
    }

    private func makePodcast(episodeCount: Int) -> Podcast {
        let podcast = Podcast(url: "https://example.com/bulk-feed.xml", title: "Bulk Show")
        context.insert(podcast)
        for n in 1...episodeCount {
            context.insert(Episode(guid: "bulk-\(n)", title: "Episode \(n)", audioUrl: "https://example.com/bulk-\(n).mp3",
                                   pubDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(n)), durationSeconds: 1800 + n,
                                   podcast: podcast))
        }
        try! context.save()
        manager.subscriptions = [podcast]
        return podcast
    }

    private func wire(_ spy: BulkSpy) {
        manager.setSyncClient(spy, deviceId: "bulk-device")
    }

    // MARK: - Queued, not fire-and-forget

    func test_everyAffectedEpisode_isQueuedInBothOutboxes_withTheStampOfTheTap() async {
        let podcast = makePodcast(episodeCount: 3)
        let spy = BulkSpy()
        await spy.setFailure(YourPodsProError.connectionFailed(host: "h", reason: "offline"))   // nothing reaches the server
        wire(spy)
        let before = Int(Date().timeIntervalSince1970)

        manager.markAllEpisodesAsPlayed(for: podcast)
        await manager.bulkPlayedUploadTask?.value
        let after = Int(Date().timeIntervalSince1970)

        XCTAssertEqual(manager.episodeActionSync.outbox.count, 3, "the plays wait in the action outbox, not in a dropped Task")
        XCTAssertEqual(manager.episodeActionSync.completionOutbox.count, 3, "and the completions in the completion outbox")
        let stamps = Set(manager.episodeActionSync.outbox.values.map(\.action.timestamp))
        XCTAssertEqual(stamps.count, 1, "one tap, one observation time")
        XCTAssertTrue((before...after).contains(stamps.first ?? 0), "the stamp is the moment of the tap")
        for pending in manager.episodeActionSync.completionOutbox.values {
            XCTAssertEqual(Int(pending.eventTime.timeIntervalSince1970), stamps.first, "completions carry the tap's time too")
        }
        for episode in podcast.episodes { XCTAssertTrue(episode.isPlayed) }
    }

    /// The failure that used to be permanent: the first push fails, a later sync delivers all of it, with the original stamps.
    func test_whatFailed_isDeliveredByTheNextSync_withTheOriginalStamps() async {
        let podcast = makePodcast(episodeCount: 3)
        let spy = BulkSpy()
        await spy.setFailure(YourPodsProError.connectionFailed(host: "h", reason: "offline"))
        wire(spy)

        manager.markAllEpisodesAsPlayed(for: podcast)
        await manager.bulkPlayedUploadTask?.value
        let queuedStamp = manager.episodeActionSync.completionOutbox.values.first?.eventTime

        await spy.setFailure(nil)
        await manager.flushPendingEpisodeActions()
        await manager.drainCompletionOutbox(using: spy, baselines: nil)

        let playbacks = await spy.playbacks
        XCTAssertEqual(playbacks.count, 3)
        XCTAssertTrue(playbacks.allSatisfy { $0.completed == true })
        XCTAssertEqual(Set(playbacks.compactMap(\.clientUpdatedAt)), Set([queuedStamp].compactMap { $0 }),
                       "sent at the moment of the tap, not at the moment of the retry")
        XCTAssertTrue(manager.episodeActionSync.outbox.isEmpty)
        XCTAssertTrue(manager.episodeActionSync.completionOutbox.isEmpty)
    }

    // MARK: - Fewer, batched requests

    func test_actionsGoOutFiftyToARequest_completionsOnePerRequest() async {
        let podcast = makePodcast(episodeCount: 120)
        let spy = BulkSpy()
        wire(spy)

        manager.markAllEpisodesAsPlayed(for: podcast)
        await manager.bulkPlayedUploadTask?.value

        let batches = await spy.uploadBatches
        XCTAssertEqual(batches.map(\.count), [50, 50, 20])
        let playbacks = await spy.playbacks
        XCTAssertEqual(playbacks.count, 120)
        XCTAssertTrue(manager.episodeActionSync.outbox.isEmpty)
        XCTAssertTrue(manager.episodeActionSync.completionOutbox.isEmpty, "everything that was sent is gone from the queues")
    }

    // MARK: - A 429 or an outage ends the push

    /// 306 serial requests for a 300-episode tap, all 429 once the bucket was empty. Now the first systemic answer ends
    /// the push, and the rest stays queued.
    func test_aRateLimit_endsThePushAtTheFirstRequest_andKeepsEverythingQueued() async {
        let podcast = makePodcast(episodeCount: 120)
        let spy = BulkSpy()
        await spy.setFailure(YourPodsProError.rateLimited(retryAfterSec: 60))
        wire(spy)

        manager.markAllEpisodesAsPlayed(for: podcast)
        await manager.bulkPlayedUploadTask?.value

        let uploads = await spy.uploadAttempts
        let playbacks = await spy.playbackAttempts
        XCTAssertEqual(uploads, 1, "the first 429 ends the batch uploads")
        XCTAssertLessThanOrEqual(playbacks, 1, "and at most one completion probes the same wall")
        XCTAssertEqual(manager.episodeActionSync.outbox.count, 120)
        XCTAssertEqual(manager.episodeActionSync.completionOutbox.count, 120)
    }

    func test_whileARetryAfterRuns_nothingIsSent_butEverythingIsQueued() async {
        let podcast = makePodcast(episodeCount: 5)
        let spy = BulkSpy()
        wire(spy)
        manager.syncBackoff.note(retryAfterSec: 60)

        manager.markAllEpisodesAsPlayed(for: podcast)
        await manager.bulkPlayedUploadTask?.value

        let uploads = await spy.uploadAttempts
        let playbacks = await spy.playbackAttempts
        XCTAssertEqual(uploads + playbacks, 0)
        XCTAssertEqual(manager.episodeActionSync.outbox.count, 5)
        XCTAssertEqual(manager.episodeActionSync.completionOutbox.count, 5)
        manager.syncBackoff.clear()
    }

    // MARK: - Backgrounding cancels the delivery (rv-9)

    /// The bulk delivery is a sync operation like any other: tracked, so `cancelActiveSync()` (scenePhase `.background`)
    /// reaches it. Cancelled while its flush is on the wire, it does not go on to drain the completions; what it did not
    /// send stays queued for the next sync.
    func test_backgroundingCancelsTheBulkDelivery_andLeavesTheCompletionsQueued() async {
        let podcast = makePodcast(episodeCount: 5)
        let spy = BulkSpy()
        await spy.setParkUploads(true)
        wire(spy)

        manager.markAllEpisodesAsPlayed(for: podcast)
        for _ in 0..<20_000 where !(await spy.uploadParked) { await Task.yield() }
        let parked = await spy.uploadParked
        XCTAssertTrue(parked, "precondition: the flush is on the wire")

        manager.cancelActiveSync()
        await spy.setParkUploads(false)
        await spy.releaseUpload()
        await manager.bulkPlayedUploadTask?.value

        let playbacks = await spy.playbackAttempts
        XCTAssertEqual(playbacks, 0, "the cancelled delivery did not go on to drain the completions")
        XCTAssertEqual(manager.episodeActionSync.completionOutbox.count, 5, "they wait for the next sync")
    }

    // MARK: - One persist per bulk mark (rv-5)

    /// Seeding each episode's baseline wrote the whole baselines file (a full JSON encode and an atomic write, on the main
    /// actor) once per episode: 800 rewrites for an 800-episode mark. One bulk mark writes it once.
    func test_aBulkMark_writesTheBaselinesOnce_notOncePerEpisode() async throws {
        let podcast = makePodcast(episodeCount: 50)
        let spy = BulkSpy()
        await spy.setFailure(YourPodsProError.connectionFailed(host: "h", reason: "offline"))   // no drain: nothing else persists
        wire(spy)
        let player = PlayerManager(audioManager: AudioManager())
        let store = PlaybackBaselineStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("bulk-baselines-\(UUID().uuidString).json"))
        player.playbackBaselines = store
        manager.playerManager = player
        let before = store.persistCount

        manager.markAllEpisodesAsPlayed(for: podcast)
        await manager.bulkPlayedUploadTask?.value

        XCTAssertEqual(store.persistCount - before, 1, "one write for the whole bulk mark")
        XCTAssertEqual(store.count, 50)
        for episode in podcast.episodes {
            let url = try XCTUnwrap(episode.audioUrl)
            XCTAssertEqual(store.baseline(for: url)?.syncedCompleted, false, "each episode is seeded with its pre-action value")
        }
    }

    // MARK: - The outbox caps are not a limit on a bulk mark (rv-1)

    /// A back catalog of 700 episodes: the old 500-entry caps dropped 200 plays and 200 completions without a word (the oldest
    /// entries first, then an arbitrary slice of the batch, since the whole batch shares one stamp). Every one is delivered.
    func test_aBulkMarkOfSevenHundredEpisodes_deliversEveryPlayAndEveryCompletion() async {
        let podcast = makePodcast(episodeCount: 700)
        let spy = BulkSpy()
        wire(spy)

        manager.markAllEpisodesAsPlayed(for: podcast)
        XCTAssertEqual(manager.episodeActionSync.outbox.count, 700, "all queued")
        XCTAssertEqual(manager.episodeActionSync.completionOutbox.count, 700)
        await manager.bulkPlayedUploadTask?.value

        let batches = await spy.uploadBatches
        XCTAssertEqual(batches.map(\.count).reduce(0, +), 700, "all 700 plays delivered")
        XCTAssertEqual(batches.count, 14)
        let playbacks = await spy.playbacks
        XCTAssertEqual(Set(playbacks.map(\.episodeUrl)).count, 700, "and all 700 completions")
        XCTAssertTrue(manager.episodeActionSync.outbox.isEmpty)
        XCTAssertTrue(manager.episodeActionSync.completionOutbox.isEmpty)
    }

    /// Entries queued for other reasons (offline positions) are not the bulk mark's to evict.
    func test_aBulkMark_neverEvictsUnrelatedQueuedEntries() async {
        let podcast = makePodcast(episodeCount: 600)
        let spy = BulkSpy()
        await spy.setFailure(YourPodsProError.connectionFailed(host: "h", reason: "offline"))
        wire(spy)
        for n in 1...20 {
            manager.episodeActionSync.enqueueOutboxAction(EpisodeAction(
                podcast: "https://example.com/other.xml", episode: "https://example.com/other-\(n).mp3", guid: "other-\(n)",
                action: "play", timestamp: 1_700_000_000 + n, position: 42, started: 0, total: 3600, device: "d"))
        }

        manager.markAllEpisodesAsPlayed(for: podcast)
        await manager.bulkPlayedUploadTask?.value

        XCTAssertEqual(manager.episodeActionSync.outbox.count, 620, "the 20 earlier entries and the 600 plays")
        XCTAssertNotNil(manager.episodeActionSync.outbox["other-1"])
        XCTAssertEqual(manager.episodeActionSync.completionOutbox.count, 600)
    }

    // MARK: - Vault

    /// NEGATIVE: Vault has no server and no profile: the local map and flags are updated, and nothing is queued.
    func test_vault_marksLocally_andQueuesNothing() async {
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        let podcast = makePodcast(episodeCount: 3)

        manager.markAllEpisodesAsPlayed(for: podcast)
        await manager.bulkPlayedUploadTask?.value

        XCTAssertTrue(manager.episodeActionSync.outbox.isEmpty)
        XCTAssertTrue(manager.episodeActionSync.completionOutbox.isEmpty)
        XCTAssertEqual(manager.episodeActionSync.actionMap.count, 3, "the local action map still records the plays")
        for episode in podcast.episodes { XCTAssertTrue(episode.isPlayed) }
    }
}

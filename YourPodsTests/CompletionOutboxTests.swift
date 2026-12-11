import XCTest
import SwiftData
@testable import YourPods

/// TDD tests for the durable completion outbox.
///
/// Root cause: `syncCompletedEpisodeToProServer` and `markEpisodeAsPlayed` used
/// fire-and-forget `Task { try? ... }` — an App Check 403, network failure, or
/// background cancellation silently dropped the completion push. The outbox ensures
/// every `completed: true` eventually reaches the server (retried each sync cycle).
@MainActor
final class CompletionOutboxTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var testCompletionOutboxURL: URL!
    private let testProfileId = "test-completion-outbox"
    private let testDeviceId = "test-device-completion"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)

        testCompletionOutboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-completion-outbox-\(UUID().uuidString).json")
    }

    override func tearDown() async throws {
        clearTestDefaults()
        try? FileManager.default.removeItem(at: testCompletionOutboxURL)
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        let keys = [
            "activeProfileId",
            "subscriptionUrls_\(testProfileId)",
            "lastEpisodeActionSync_\(testProfileId)",
            "episodeActionMap",
        ]
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    }

    // MARK: - Helpers

    private func makeService(client: (any SyncClient)? = nil) -> EpisodeActionSyncService {
        EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [] },
            syncClientProvider: { client },
            profileIdProvider: { self.testProfileId },
            deviceIdProvider: { self.testDeviceId },
            completionOutboxFileURL: self.testCompletionOutboxURL
        )
    }

    private func makePending(
        guid: String = "test-guid-1",
        eventTime: Date = Date()
    ) -> PendingCompletion {
        PendingCompletion(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-\(guid).mp3",
            episodeGuid: guid,
            durationSec: 3600,
            eventTime: eventTime
        )
    }

    // MARK: - 1. Enqueue persists to outbox

    /// enqueueCompletion must add the entry to the in-memory outbox.
    func test_enqueueCompletion_addsToOutbox() {
        let service = makeService()
        let pending = makePending(guid: "ep-enqueue")

        service.enqueueCompletion(pending)

        XCTAssertEqual(service.completionOutbox.count, 1,
                       "Completion outbox must contain 1 entry after enqueue")
        XCTAssertNotNil(service.completionOutbox["ep-enqueue"],
                        "Outbox must be keyed by episodeGuid")
    }

    /// enqueueCompletion without a guid must fall back to episodeUrl as the key.
    func test_enqueueCompletion_usesEpisodeUrlWhenGuidNil() {
        let service = makeService()
        let pending = PendingCompletion(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/no-guid.mp3",
            episodeGuid: nil,
            durationSec: nil,
            eventTime: Date()
        )

        service.enqueueCompletion(pending)

        XCTAssertEqual(service.completionOutbox.count, 1)
        XCTAssertNotNil(service.completionOutbox["https://example.com/no-guid.mp3"],
                        "When guid is nil the key must be episodeUrl")
    }

    // MARK: - 2. pendingCompletionGuids

    /// pendingCompletionGuids returns GUIDs of pending completions.
    func test_pendingCompletionGuids_returnsEnqueuedGuids() {
        let service = makeService()
        service.enqueueCompletion(makePending(guid: "g1"))
        service.enqueueCompletion(makePending(guid: "g2"))

        let guids = service.pendingCompletionGuids()

        XCTAssertTrue(guids.contains("g1"), "g1 must be in pendingCompletionGuids")
        XCTAssertTrue(guids.contains("g2"), "g2 must be in pendingCompletionGuids")
    }

    // MARK: - 3. Drain: retry on failure, remove on success

    /// Drain retains the entry when syncPlayback throws, then removes it on success.
    func test_drainCompletionOutbox_retainsOnFailureThenRemovesOnSuccess() async {
        let spy = CompletionOutboxSpy(failCount: 1)
        let service = makeService(client: spy)

        let eventTime = Date(timeIntervalSince1970: 1_000_000)
        let pending = PendingCompletion(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-retry.mp3",
            episodeGuid: "guid-retry",
            durationSec: 1800,
            eventTime: eventTime
        )
        service.enqueueCompletion(pending)

        // First drain — spy throws once
        await service.drainCompletionOutbox(using: spy, baselines: nil)
        XCTAssertEqual(service.completionOutbox.count, 1,
                       "Entry must remain in outbox after first failed drain")

        // Second drain — spy succeeds
        await service.drainCompletionOutbox(using: spy, baselines: nil)
        XCTAssertEqual(service.completionOutbox.count, 0,
                       "Entry must be removed from outbox after successful drain")
    }

    /// Drain calls syncPlayback with completed:true and the original eventTime.
    func test_drainCompletionOutbox_callsSyncPlaybackWithCompletedTrueAndOriginalEventTime() async {
        let spy = CompletionOutboxSpy(failCount: 0)
        let service = makeService(client: spy)

        let fixedEventTime = Date(timeIntervalSince1970: 1_700_000_000)
        let pending = PendingCompletion(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-event.mp3",
            episodeGuid: "guid-event",
            durationSec: 2700,
            eventTime: fixedEventTime
        )
        service.enqueueCompletion(pending)

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        let calls = await spy.syncPlaybackCalls
        XCTAssertEqual(calls.count, 1, "syncPlayback must be called once")
        let call = calls[0]
        XCTAssertEqual(call.completed, true, "completed must be true")
        XCTAssertEqual(call.clientUpdatedAt, fixedEventTime,
                       "clientUpdatedAt must match the original eventTime")
        XCTAssertEqual(call.episodeUrl, "https://example.com/ep-event.mp3")
        XCTAssertEqual(call.episodeGuid, "guid-event")
    }

    // MARK: - 3b. Drain pushes an observed position, never a fabricated one

    /// `PendingCompletion` carried no position, so the drain sent `durationSec ?? 0` — a
    /// number nobody measured. When the duration is unknown that is a literal `positionSec:
    /// 0`, and the versionless merge writes it: the event-time predicate passes (this push
    /// is newest) and `(EXCLUDED.now_playing OR NOT playback_states.now_playing)` is true
    /// for a paused row, so the `THEN EXCLUDED.position_sec` branch takes it and the stored
    /// playhead becomes 0. Marking a duration-less episode played erased where you were in
    /// it, which surfaces on relisten and in the conflict sheet's "this device / other
    /// device" copy.
    func test_drainCompletionOutbox_pushesTheRecordedPosition_notAFabricatedOne() async {
        let spy = CompletionOutboxSpy(failCount: 0)
        let service = makeService(client: spy)

        service.enqueueCompletion(PendingCompletion(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-pos.mp3",
            episodeGuid: "guid-pos",
            durationSec: nil,           // feed never declared one
            eventTime: Date(timeIntervalSince1970: 1_700_000_000),
            positionSec: 2167           // where the user actually was
        ))

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        let calls = await spy.syncPlaybackCalls
        XCTAssertEqual(calls.first?.positionSec ?? -1, 2167, accuracy: 0.001,
                       "a duration-less completion pushed positionSec 0 and the merge wrote it over the real playhead")
    }

    /// Entries written by an earlier build have no `positionSec` on disk. Decoding one must
    /// keep working and must keep its old behaviour — position at the duration — rather than
    /// collapsing to 0 because the new key is missing.
    func test_drainCompletionOutbox_entryWithNoRecordedPosition_fallsBackToDuration() async {
        let spy = CompletionOutboxSpy(failCount: 0)
        let service = makeService(client: spy)

        service.enqueueCompletion(PendingCompletion(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-legacy.mp3",
            episodeGuid: "guid-legacy",
            durationSec: 1800,
            eventTime: Date(timeIntervalSince1970: 1_700_000_000)
        ))

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        let calls = await spy.syncPlaybackCalls
        XCTAssertEqual(calls.first?.positionSec ?? -1, 1800, accuracy: 0.001)
    }

    /// The new field has to survive the disk round-trip, or the fix works exactly until the
    /// app is killed before the next sync — which is the case the outbox exists for.
    func test_pendingCompletion_positionSurvivesPersistence() {
        let service = makeService(client: CompletionOutboxSpy(failCount: 0))
        service.enqueueCompletion(PendingCompletion(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-persist.mp3",
            episodeGuid: "guid-persist",
            durationSec: nil,
            eventTime: Date(timeIntervalSince1970: 1_700_000_000),
            positionSec: 934
        ))

        let restored = makeService(client: CompletionOutboxSpy(failCount: 0))
        restored.loadCompletionOutbox()

        XCTAssertEqual(restored.completionOutbox["guid-persist"]?.positionSec, 934)
    }

    // MARK: - 3b. Poison entries: an empty episodeUrl can never be accepted

    /// EDGE: marking played a feed item with no `<enclosure>` produced a completion with
    /// `episodeUrl: ""`. The drain pushes one item per request, so the server always saw
    /// an all-invalid batch → 400 → the entry stayed and was re-sent every sync, forever.
    func test_EDGE_enqueueCompletion_rejectsEmptyEpisodeUrl() {
        let service = makeService(client: CompletionOutboxSpy(failCount: 0))

        service.enqueueCompletion(PendingCompletion(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "",
            episodeGuid: "guid-text-post",
            durationSec: nil,
            eventTime: Date()
        ))

        XCTAssertTrue(service.completionOutbox.isEmpty,
                      "A completion with no episode URL can never be accepted by the server")
    }

    /// An empty-URL entry already persisted by an earlier build is purged at drain
    /// without a request — the enqueue guard alone would leave existing devices stuck.
    func test_EDGE_drainCompletionOutbox_purgesPersistedEmptyUrlEntry_withoutSending() async throws {
        let stuck = ["guid-text-post": PendingCompletion(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "",
            episodeGuid: "guid-text-post",
            durationSec: nil,
            eventTime: Date()
        )]
        try JSONEncoder().encode(stuck).write(to: testCompletionOutboxURL)
        let spy = CompletionOutboxSpy(failCount: 0)
        let service = makeService(client: spy)
        service.loadCompletionOutbox()
        XCTAssertEqual(service.completionOutbox.count, 1, "Precondition: the stuck entry loaded")

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        let calls = await spy.syncPlaybackCalls
        XCTAssertTrue(calls.isEmpty, "An empty episodeUrl must never be sent")
        XCTAssertTrue(service.completionOutbox.isEmpty, "The poison entry must be purged")
        let reloaded = makeService(client: spy)
        reloaded.loadCompletionOutbox()
        XCTAssertTrue(reloaded.completionOutbox.isEmpty, "The purge must be persisted")
    }

    /// A 400 is the server rejecting the item itself — resending it gets the same
    /// answer forever. Drop it; transient failures (5xx, network) still retry.
    func test_drainCompletionOutbox_dropsEntryOnPermanent4xx_keepsOnTransient() async {
        let cases: [(error: Error, expectKept: Bool)] = [
            (YourPodsProError.httpError(400), false),
            (YourPodsProError.httpError(422), false),
            (YourPodsProError.serverError(500), true),
            (YourPodsProError.rateLimited(retryAfterSec: 30), true),
            (YourPodsProError.unauthorized, true),
            (YourPodsProError.connectionFailed(host: "h", reason: "offline"), true),
        ]
        for (i, c) in cases.enumerated() {
            let spy = CompletionOutboxSpy(failCount: 1, failure: c.error)
            let service = makeService(client: spy)
            service.enqueueCompletion(makePending(guid: "guid-\(i)"))

            await service.drainCompletionOutbox(using: spy, baselines: nil)

            XCTAssertEqual(service.completionOutbox.count, c.expectKept ? 1 : 0,
                           "case \(i) \(c.error): kept=\(c.expectKept)")
            try? FileManager.default.removeItem(at: testCompletionOutboxURL)
        }
    }

    /// A systemic failure (the account is locked or its session refused, the per-IP bucket is empty, the server is
    /// failing) is the answer to every remaining entry too: the drain stops at the first one instead of sending one
    /// doomed request per queued completion (gap5-1, widened by gap5-3 with the Retry-After pause). Entries stay for
    /// the next sync. A failure specific to the entry or the network still lets the rest go.
    func test_drainCompletionOutbox_stopsAtTheFirstSystemicError_butContinuesPastAnEntrySpecificOne() async {
        let cases: [(error: Error, expectedAttempts: Int)] = [
            (YourPodsProError.accountLocked, 1),
            (YourPodsProError.unauthorized, 1),
            (YourPodsProError.rateLimited(retryAfterSec: 30), 1),
            // A 5xx is systemic too, but only a run of them is an outage (see the tests below): one entry that always
            // answers 500 must not block the rest.
            // Not systemic: the network dropped, or the entry itself was refused.
            (YourPodsProError.connectionFailed(host: "h", reason: "offline"), 3),
            (YourPodsProError.httpError(422), 3),
        ]
        for (i, c) in cases.enumerated() {
            let spy = CompletionOutboxSpy(failCount: 99, failure: c.error)
            let service = makeService(client: spy)
            for n in 0..<3 { service.enqueueCompletion(makePending(guid: "guid-\(i)-\(n)")) }

            await service.drainCompletionOutbox(using: spy, baselines: nil)

            let attempts = await spy.attempts
            XCTAssertEqual(attempts, c.expectedAttempts, "\(c.error)")
            if c.expectedAttempts == 1 {
                XCTAssertEqual(service.completionOutbox.count, 3, "\(c.error): every entry stays for the next sync")
            }
            try? FileManager.default.removeItem(at: testCompletionOutboxURL)
        }
    }

    // MARK: - One entry that always answers 500 cannot starve the others (rv-6)

    /// The drain stopped at the first 5xx and iterated a dictionary whose order is fixed for the life of the process: one entry
    /// the server always answers 500 blocked every entry behind it, every sync, until the app restarted. Entries now go oldest
    /// first, those that have failed go behind those that have not, and the drain stops only after three 5xx in a row.
    func test_drain_oneEntryThatAlwaysAnswers500_doesNotStarveTheOthers() async {
        let spy = CompletionOutboxSpy(failCount: 0, failure: YourPodsProError.serverError(500))
        let service = makeService(client: spy)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        for n in 0..<5 { service.enqueueCompletion(makePending(guid: "g\(n)", eventTime: t0.addingTimeInterval(Double(n)))) }
        await spy.setAlwaysFailing(["https://example.com/ep-g0.mp3"])        // the OLDEST entry is the bad one

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        XCTAssertEqual(Set(service.completionOutbox.keys), ["g0"], "the four healthy entries were delivered; the bad one waits")
    }

    /// A real outage still ends the pass: three 5xx in a row, however many entries are queued.
    func test_drain_anOutage_stopsAfterThreeConsecutive500s() async {
        let spy = CompletionOutboxSpy(failCount: 99, failure: YourPodsProError.serverError(503))
        let service = makeService(client: spy)
        for n in 0..<8 { service.enqueueCompletion(makePending(guid: "o\(n)", eventTime: Date(timeIntervalSince1970: 1_700_000_000 + Double(n)))) }

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        let attempts = await spy.attempts
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(service.completionOutbox.count, 8, "every entry stays for the next sync")
    }

    /// Four poison entries at the front: the first pass stops after three of them, and the next pass puts what has failed
    /// behind what has not, so the healthy entries behind them are delivered.
    func test_drain_poisonEntriesAtTheFront_donNotStarveTheRest_overTwoPasses() async {
        let spy = CompletionOutboxSpy(failCount: 0, failure: YourPodsProError.serverError(500))
        let service = makeService(client: spy)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        for n in 0..<7 { service.enqueueCompletion(makePending(guid: "p\(n)", eventTime: t0.addingTimeInterval(Double(n)))) }
        await spy.setAlwaysFailing(Set((0..<4).map { "https://example.com/ep-p\($0).mp3" }))

        await service.drainCompletionOutbox(using: spy, baselines: nil)
        XCTAssertEqual(service.completionOutbox.count, 7, "pass one: three bad entries in a row ended it")
        await service.drainCompletionOutbox(using: spy, baselines: nil)

        XCTAssertEqual(Set(service.completionOutbox.keys), ["p0", "p1", "p2", "p3"], "pass two delivered the three healthy ones")
    }

    // MARK: - 4. Cancellation: cancelled drain must not clear entries

    /// A drain that starts with Task.isCancelled must leave all entries intact.
    func test_drainCompletionOutbox_cancelledDrainDoesNotClearEntries() async {
        let spy = CompletionOutboxSpy(failCount: 0)
        let service = makeService(client: spy)
        service.enqueueCompletion(makePending(guid: "guid-cancel"))

        // Cancel the task before it runs the drain
        let task = Task {
            await service.drainCompletionOutbox(using: spy, baselines: nil)
        }
        task.cancel()
        await task.value

        // After cancellation the outbox must still have the entry
        XCTAssertEqual(service.completionOutbox.count, 1,
                       "Cancelled drain must not remove outbox entries")
        let calls = await spy.syncPlaybackCalls
        XCTAssertEqual(calls.count, 0, "syncPlayback must not be called when drain is cancelled")
    }

    // MARK: - 4b. Mid-drain cancellation: second entry must survive

    /// When a drain is cancelled after the first entry succeeds, the second entry
    /// must remain in the outbox. Exercises the `guard !Task.isCancelled` inside the loop.
    func test_drainCompletionOutbox_midDrainCancelLeavesSecondEntryIntact() async {
        // CancelBox (shared test helper) lets the spy cancel the outer Task without
        // a data-race: Task.cancel() is safe from any thread; we assign the task
        // before the Task body can run far enough to invoke afterEachCall.
        let cancelBox = CancelBox()
        let spy = CompletionOutboxSpy(failCount: 0, afterEachCall: {
            cancelBox.task?.cancel()
        })
        let service = makeService(client: spy)

        // Enqueue two distinct completions.
        service.enqueueCompletion(makePending(guid: "mid-drain-1"))
        service.enqueueCompletion(makePending(guid: "mid-drain-2"))
        XCTAssertEqual(service.completionOutbox.count, 2, "Precondition: two entries in outbox")

        let task = Task {
            await service.drainCompletionOutbox(using: spy, baselines: nil)
        }
        cancelBox.task = task   // set before the loop can call afterEachCall
        await task.value

        // Exactly one call must have been made and one entry must remain.
        let calls = await spy.syncPlaybackCalls
        XCTAssertEqual(calls.count, 1, "Only the first entry must be processed before cancel")
        XCTAssertEqual(service.completionOutbox.count, 1,
                       "Second entry must remain in outbox after mid-drain cancel")
    }

    // MARK: - 5. Persistence: load from disk restores entries

    /// Entries written to disk by enqueueCompletion must be readable on a new instance.
    func test_enqueueCompletion_persistsToFile_restoredOnNewInstance() {
        let service1 = makeService()
        let pending = makePending(guid: "persisted-guid")
        service1.enqueueCompletion(pending)

        // Create a new instance pointing to the same file — simulates app restart
        let service2 = makeService()
        service2.loadCompletionOutbox()

        XCTAssertEqual(service2.completionOutbox.count, 1,
                       "Outbox must be restored from disk after app restart")
        XCTAssertNotNil(service2.completionOutbox["persisted-guid"])
    }

    // MARK: - 6. The position the listener actually reached

    /// The `/playback` row is the one the web player and every other device read
    /// back, and it derived its position from the duration alone
    /// (`positionSec: durationSec ?? 0`). An episode that completes with no
    /// `<itunes:duration>` and an asset whose duration never loaded therefore
    /// reported position 0 — "restart from the beginning" — while the gPodder
    /// action for the same completion reported where the listener actually got to.
    func test_drainCompletionOutbox_sendsThePositionTheListenerReached_whenNoDurationIsUsable() async {
        let spy = CompletionOutboxSpy(failCount: 0)
        let service = makeService(client: spy)

        service.enqueueCompletion(PendingCompletion(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-noduration.mp3",
            episodeGuid: "guid-noduration",
            durationSec: nil,
            eventTime: Date(timeIntervalSince1970: 1_700_000_000),
            positionSec: 1800
        ))

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        let calls = await spy.syncPlaybackCalls
        XCTAssertEqual(calls.count, 1, "the completion must be pushed")
        XCTAssertEqual(calls[0].positionSec, 1800,
                       "the /playback row must carry the same position the gPodder "
                       + "action carries — 0 reads as restart from the beginning on the "
                       + "one wire the web player reads")
        XCTAssertNil(calls[0].durationSec,
                     "and it must NOT invent a duration out of the position: a short "
                     + "duration is what lets the server false-complete a mid-episode "
                     + "position in the first place")
    }

    /// A completion enqueued by the previous build is sitting in the outbox file
    /// when the user updates. Those records have no `positionSec` key at all, so
    /// the field must decode as absent rather than throwing away the whole outbox —
    /// a throw here loses every pending completion the user's device had queued.
    func test_loadCompletionOutbox_decodesRecordsWrittenBeforePositionSecExisted() async {
        // Exactly the shape the shipped build persists — no `positionSec` key.
        let legacyJSON = """
        {"guid-legacy":{"podcastUrl":"https://example.com/feed.xml",\
        "episodeUrl":"https://example.com/ep-legacy.mp3",\
        "episodeGuid":"guid-legacy","durationSec":2400,\
        "eventTime":747000000.0}}
        """
        try? Data(legacyJSON.utf8).write(to: testCompletionOutboxURL)

        let spy = CompletionOutboxSpy(failCount: 0)
        let service = makeService(client: spy)
        service.loadCompletionOutbox()

        XCTAssertEqual(service.completionOutbox.count, 1,
                       "a record written before `positionSec` existed must still decode "
                       + "— a throw here drops every pending completion on disk")

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        let calls = await spy.syncPlaybackCalls
        XCTAssertEqual(calls.count, 1, "the migrated completion must still be pushed")
        XCTAssertEqual(calls[0].positionSec, 2400,
                       "with no recorded position, an old record falls back to the "
                       + "duration exactly as the shipped build did")
    }

    // MARK: - 7. Batched drain

    private func enqueueCompletions(_ count: Int, into service: EpisodeActionSyncService) -> [PendingCompletion] {
        let list = (1...count).map { n in
            PendingCompletion(podcastUrl: "https://example.com/feed.xml", episodeUrl: "https://example.com/batch-\(n).mp3",
                              episodeGuid: "batch-\(n)", durationSec: 1800,
                              eventTime: Date(timeIntervalSince1970: 1_700_000_000 + Double(n)), positionSec: 1800)
        }
        service.enqueueCompletions(list)
        return list
    }

    /// Mark as Played over a back catalogue queues one completion per episode, and the drain sent each as its own request:
    /// thousands of sequential requests into the per-IP bucket the household shares. A client that takes `/playback/sync`
    /// as an array gets them 50 a request, each still a stamped completion.
    func test_bulkMarkPlayed_sendsOneBatchedRequest() async throws {
        let spy = BatchCompletionSpy()
        let service = makeService(client: spy)
        let queued = enqueueCompletions(120, into: service)

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        let batches = await spy.batches
        XCTAssertEqual(batches.map(\.count), [50, 50, 20], "ceil(120 / 50) requests")
        let single = await spy.singleCalls
        XCTAssertEqual(single, 0, "no request per episode")
        let items = batches.flatMap { $0 }
        XCTAssertEqual(items.map(\.episodeUrl), queued.map(\.episodeUrl), "oldest first")
        XCTAssertTrue(items.allSatisfy { $0.completed == true && $0.baseVersion == nil })
        XCTAssertEqual(items.map(\.clientUpdatedAt), queued.map { Optional($0.eventTime) }, "each at its own event time")
        XCTAssertEqual(items.map(\.positionSec), queued.map(\.positionSec))
        XCTAssertTrue(service.completionOutbox.isEmpty)
    }

    /// Each item is written on its own: one the answer does not name in `accepted[]` did not land, and stays.
    func test_batchedDrain_keepsAnEntryAbsentFromAccepted() async {
        let spy = BatchCompletionSpy()
        await spy.setNotAccepted(["https://example.com/batch-2.mp3"])
        let service = makeService(client: spy)
        _ = enqueueCompletions(3, into: service)

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        XCTAssertEqual(Set(service.completionOutbox.keys), ["batch-2"])
    }

    /// `/playback/sync` refuses only a whole body, so a refused batch is sent again one entry at a time, as the outbox flush
    /// does: the entry refused on its own is dropped once a sibling has landed, and the others land.
    func test_batchedDrain_aRefusedBatch_dropsOnlyTheEntryRefusedOnItsOwn() async {
        let spy = BatchCompletionSpy()
        await spy.setRefused(["https://example.com/batch-2.mp3"])
        let service = makeService(client: spy)
        _ = enqueueCompletions(3, into: service)

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        XCTAssertTrue(service.completionOutbox.isEmpty, "two landed, one dropped")
        let landed = await spy.batches.flatMap { $0 }.map(\.episodeUrl)
        XCTAssertEqual(landed, ["https://example.com/batch-1.mp3", "https://example.com/batch-3.mp3"])
    }

    /// A batch refused when nothing else can land (every entry refused alone) proves nothing about any entry: all are kept.
    func test_batchedDrain_aBatchRefusedThroughout_dropsNothing() async {
        let spy = BatchCompletionSpy()
        let service = makeService(client: spy)
        let queued = enqueueCompletions(5, into: service)
        await spy.setRefused(Set(queued.map(\.episodeUrl)))

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        XCTAssertEqual(service.completionOutbox.count, 5)
        let attempts = await spy.attempts
        XCTAssertEqual(attempts, 1 + 3, "the batch, then three refused alone in a row: systemic, stop")
    }

    /// A server error fails every item of the batch (the server's rule: resend the whole batch). The drain keeps it and
    /// stops: the rest would meet the same answer.
    func test_batchedDrain_aServerError_keepsTheBatchAndStops() async {
        let spy = BatchCompletionSpy()
        await spy.setFailure(YourPodsProError.serverError(500))
        let service = makeService(client: spy)
        _ = enqueueCompletions(120, into: service)

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        XCTAssertEqual(service.completionOutbox.count, 120)
        let attempts = await spy.attempts
        XCTAssertEqual(attempts, 1)
    }

    /// A completion with neither an observed position nor a duration has no position to send. `0` is not "unknown" to the
    /// versionless merge: it writes it and erases the stored playhead. Absent leaves it alone; a known
    /// position, or the duration of an entry written before positions were recorded, still goes out.
    func test_batchedDrain_omitsAPositionNobodyObserved() async {
        let spy = BatchCompletionSpy()
        let service = makeService(client: spy)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        service.enqueueCompletions([
            PendingCompletion(podcastUrl: "https://example.com/feed.xml", episodeUrl: "https://example.com/unknown.mp3",
                              episodeGuid: "unknown", durationSec: nil, eventTime: stamp, positionSec: nil),
            PendingCompletion(podcastUrl: "https://example.com/feed.xml", episodeUrl: "https://example.com/duration.mp3",
                              episodeGuid: "duration", durationSec: 2400, eventTime: stamp, positionSec: nil),
        ])

        await service.drainCompletionOutbox(using: spy, baselines: nil)

        let items = await spy.batches.flatMap { $0 }
        let sent = Dictionary(uniqueKeysWithValues: items.map { ($0.episodeUrl, $0.positionSec) })
        XCTAssertEqual(sent["https://example.com/unknown.mp3"], .some(nil), "omitted, never 0")
        XCTAssertEqual(sent["https://example.com/duration.mp3"], .some(2400))
    }

    /// The batch's acks keep each episode's baseline current, as the per-entry drain's do: without them the next versioned
    /// push conflicts with the device's own completion.
    func test_batchedDrain_recordsEachAcksVersion() async {
        let spy = BatchCompletionSpy()
        let service = makeService(client: spy)
        let queued = enqueueCompletions(2, into: service)
        let store = PlaybackBaselineStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("batch-baselines-\(UUID().uuidString).json"))

        await service.drainCompletionOutbox(using: spy, baselines: store)

        for pending in queued {
            XCTAssertEqual(store.baseline(for: pending.episodeUrl), PlaybackBaseline(syncedVersion: 5, syncedCompleted: true))
        }
    }
}

// MARK: - Test Spy

/// Spy that fails the first N syncPlayback calls then succeeds.
///
/// `afterEachCall`: optional hook invoked (on the actor) after each *successful* syncPlayback call.
/// Used by the mid-drain-cancel test to cancel the enclosing Task after the first push.
actor CompletionOutboxSpy: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private let failCount: Int
    private let failure: Error?
    private var callsMade = 0
    private let afterEachCall: (@Sendable () -> Void)?
    /// Episode URLs whose syncPlayback always throws `failure` (one entry that always answers 500).
    private var alwaysFailing: Set<String> = []
    func setAlwaysFailing(_ urls: Set<String>) { alwaysFailing = urls }
    /// The episode URLs of the requests made, in order, failed or not.
    private(set) var attemptedUrls: [String] = []

    struct SyncPlaybackCall {
        let episodeUrl: String
        let episodeGuid: String?
        let positionSec: Double?
        let durationSec: Double?
        let completed: Bool?
        let clientUpdatedAt: Date?
        /// What the push said about its episode.
        let rowMetadata: PlaybackRowMetadata?
    }

    private(set) var syncPlaybackCalls: [SyncPlaybackCall] = []

    /// Every `syncPlayback` request made, failed or not.
    var attempts: Int { callsMade }

    init(failCount: Int, failure: Error? = nil, afterEachCall: (@Sendable () -> Void)? = nil) {
        self.failCount = failCount
        self.failure = failure
        self.afterEachCall = afterEachCall
    }

    func syncPlayback(
        podcastUrl: String,
        episodeUrl: String,
        episodeGuid: String?,
        positionSec: Double?,
        durationSec: Double?,
        nowPlaying: Bool?,
        completed: Bool?,
        deviceId: String?,
        clientUpdatedAt: Date?,
        baseVersion: Int64?,
        metadata: PlaybackRowMetadata?
    ) async throws -> ProPlaybackSyncResponse? {
        callsMade += 1
        attemptedUrls.append(episodeUrl)
        if alwaysFailing.contains(episodeUrl) {
            throw failure ?? NSError(domain: "test", code: 500, userInfo: [NSLocalizedDescriptionKey: "Simulated syncPlayback failure"])
        }
        if callsMade <= failCount {
            if let failure { throw failure }
            throw NSError(domain: "test", code: 500,
                          userInfo: [NSLocalizedDescriptionKey: "Simulated syncPlayback failure"])
        }
        syncPlaybackCalls.append(SyncPlaybackCall(
            episodeUrl: episodeUrl,
            episodeGuid: episodeGuid,
            positionSec: positionSec,
            durationSec: durationSec,
            completed: completed,
            clientUpdatedAt: clientUpdatedAt,
            rowMetadata: metadata
        ))
        afterEachCall?()
        return nil
    }

    // Minimal SyncClient conformance
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: [], droppedItems: [])
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

/// A client that takes `/playback/sync` items as one array (`supportsPlaybackBatch`). Every accepted item is acked at
/// version 5 with `completed: true`.
actor BatchCompletionSpy: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }
    var supportsPlaybackBatch: Bool { true }

    /// The batches that landed, in order.
    private(set) var batches: [[ProPlaybackSyncRequest]] = []
    /// Every batch request made, landed or not.
    private(set) var attempts = 0
    private(set) var singleCalls = 0
    /// A batch carrying one of these episode URLs is refused (400), as a whole.
    private var refused: Set<String> = []
    /// Landed but left out of `accepted[]`.
    private var notAccepted: Set<String> = []
    private var failure: Error?
    /// The `nowPlaying` every ack carries. `nil`, the default, is a server that sends none.
    private var ackNowPlaying: Bool?
    func setRefused(_ urls: Set<String>) { refused = urls }
    func setNotAccepted(_ urls: Set<String>) { notAccepted = urls }
    func setFailure(_ error: Error?) { failure = error }
    func setAckNowPlaying(_ value: Bool?) { ackNowPlaying = value }

    func syncPlaybackBatch(_ items: [ProPlaybackSyncRequest]) async throws -> ProPlaybackSyncResponse? {
        attempts += 1
        if let failure { throw failure }
        if items.contains(where: { refused.contains($0.episodeUrl) }) { throw YourPodsProError.httpError(400) }
        batches.append(items)
        let accepted = items.filter { !notAccepted.contains($0.episodeUrl) }.map {
            ProPlaybackSyncResponse.Accepted(
                episodeUrl: $0.episodeUrl, version: 5, completed: true, positionSec: nil, nowPlaying: ackNowPlaying)
        }
        return ProPlaybackSyncResponse(count: accepted.count, accepted: accepted, conflicts: [])
    }

    func syncPlayback(
        podcastUrl: String, episodeUrl: String, episodeGuid: String?, positionSec: Double?, durationSec: Double?,
        nowPlaying: Bool?, completed: Bool?, deviceId: String?, clientUpdatedAt: Date?, baseVersion: Int64?,
        metadata: PlaybackRowMetadata?
    ) async throws -> ProPlaybackSyncResponse? {
        singleCalls += 1
        return nil
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: [], droppedItems: [])
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

/// Push-chunking and clean-gating tests for `ProSyncOrchestrator.syncAnnotations`.
///
/// Three separate defects lived in the same unchunked push:
///
/// 1. Every dirty annotation shipped in ONE request. The server caps a push
///    at 200 items (`capAnnotationSync`) and reports overflow via `dropped`.
///    The realistic trigger is the free→Pro upgrade: notes are local-first
///    for every tier and the push is Pro-gated, so a user's entire lifetime
///    backlog — potentially thousands of notes — ships unchunked the moment
///    they subscribe.
/// 2. `markAllClean()` ran unconditionally after any 200 response, ignoring
///    `dropped` entirely. Because `dirtyAnnotations()` has no stable sort,
///    the server's 200-item cap silently and permanently drops whichever
///    notes land past the cap — observed in the field as the *newest* notes
///    (the rowid tail) vanishing.
/// 3. `markAllClean()` **re-queries** dirty rows rather than working from
///    the set that was actually pushed, so a note the user saves during the
///    in-flight `await` is marked clean without ever having been in the
///    request payload — silent loss with no cap involved at all.
///
/// These drive the real `ProSyncOrchestrator.syncAnnotations` against a
/// dedicated fake client that can (a) record every chunk it receives, (b)
/// answer with a configurable `dropped` count per call, and (c) suspend a
/// specific call mid-flight so a test can mutate local state while the
/// request is outstanding — the exact window `markAllClean()`'s re-query
/// used to lose.
import XCTest
import SwiftData
@testable import YourPods

@MainActor
final class AnnotationPushChunkingTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var settingsManager: SettingsManager!
    private let testProfileId = "test-profile-annotation-chunking"

    private static let podcastUrl = "https://example.com/feed.xml"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, Annotation.self, configurations: config)
        context = container.mainContext

        let proProfile = ServerProfile(
            id: testProfileId,
            name: "Pro Test",
            baseUrl: "https://api.yourpods.app",
            username: "test",
            deviceId: "test-device",
            profileType: .yourpodsPro,
            proProfileName: "testpro"
        )
        UserDefaults.standard.set(try! JSONEncoder().encode([proProfile]), forKey: "serverProfiles")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")

        manager = PodcastManager(modelContext: context)
        settingsManager = SettingsManager.withTestAccounts()
    }

    override func tearDown() async throws {
        clearTestDefaults()
        settingsManager = nil
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId", "serverProfiles", SettingsManager.annotationsCursorKey(profileId: testProfileId),
                    "subscriptionUrls_\(testProfileId)"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    @discardableResult
    private func makeNote(_ index: Int, service: AnnotationService) -> Annotation {
        service.createAnnotation(
            episodeUrl: "https://example.com/ep\(index).mp3",
            podcastUrl: Self.podcastUrl,
            timestampSec: Double(index),
            noteText: "Note \(index)"
        )!
    }

    // MARK: - 1. Chunking

    /// THE REGRESSION (unchunked push). A backlog larger than the server's
    /// 200-item cap must ship as multiple requests, none exceeding 200 — not
    /// one request the server silently truncates.
    func test_syncAnnotations_chunksPushAt200Items() async throws {
        let service = manager.annotationService!
        for i in 0..<450 {
            makeNote(i, service: service)
        }
        XCTAssertEqual(service.dirtyAnnotations().count, 450, "precondition")

        let client = ChunkTrackingAnnotationClient()
        let orchestrator = ProSyncOrchestrator(client: client)
        await orchestrator.syncAnnotations(podcastManager: manager, settingsManager: settingsManager, bindingAtStart: settingsManager.activeProfile?.id)

        let chunkSizes = await client.pushedChunks.map(\.count)
        XCTAssertEqual(chunkSizes, [200, 200, 50],
                       "450 dirty notes must ship as three requests capped at 200 — an unchunked push is what silently drops the newest notes on a free→Pro upgrade")
    }

    /// THE REGRESSION (a count cap is not a byte cap). The server reads at most 1 MiB of body
    /// (`http.MaxBytesReader`) and answers 400 beyond it — on every sync, since the notes stay dirty.
    /// A note's first push carries an episode snapshot, whose `description` can run to kilobytes, so
    /// 200 of them pass 1 MiB long before the 200-item cap. The push splits on bytes too.
    func test_notesWithLargeSnapshots_neverPushABodyOver1MiB() async throws {
        let service = manager.annotationService!
        for i in 0..<200 {
            service.createAnnotation(
                episodeUrl: "https://example.com/ep\(i).mp3",
                podcastUrl: Self.podcastUrl,
                timestampSec: Double(i),
                noteText: "Note \(i)",
                podcastTitle: "Show",
                episodeTitle: "Episode \(i)",
                episodeDescription: String(repeating: "d", count: 10_000)
            )
        }
        XCTAssertEqual(service.dirtyAnnotations().count, 200, "precondition")

        let client = ChunkTrackingAnnotationClient()
        let orchestrator = ProSyncOrchestrator(client: client)
        await orchestrator.syncAnnotations(podcastManager: manager, settingsManager: settingsManager, bindingAtStart: settingsManager.activeProfile?.id)

        let chunks = await client.pushedChunks
        XCTAssertEqual(chunks.flatMap { $0 }.first?.snapshot?.description?.count, 10_000,
                       "precondition: the snapshot, description and all, reached the wire — otherwise the bodies below prove nothing")
        XCTAssertGreaterThan(chunks.count, 1, "about 2 MB of snapshots cannot go up in one request")
        for (index, chunk) in chunks.enumerated() {
            let body = try YourPodsProClient.encodeAnnotationSyncBody(chunk)
            XCTAssertLessThan(body.count, 1_048_576, "push \(index + 1) of \(chunks.count) is \(body.count) bytes: the server's 1 MiB limit answers it 400")
        }
        let stored = try context.fetch(FetchDescriptor<Annotation>()).map(\.annotationId)
        XCTAssertEqual(chunks.flatMap { $0 }.map(\.id).sorted(), stored.sorted(),
                       "every note goes up once, none dropped between the chunks")
        XCTAssertEqual(service.dirtyAnnotations().count, 0, "every chunk the server accepted is marked clean")
    }

    // MARK: - 1b. Where the chunks are cut

    /// The cut points: at most `maxItems` per chunk and at most `maxBytes` per chunk by the notes' own encoded size, and a
    /// note larger than `maxBytes` alone goes by itself (it cannot be made smaller, and never rides with a neighbour).
    func test_chunkRanges_table() {
        let maxBytes = ProSyncOrchestrator.annotationPushMaxBytes
        let rows: [(name: String, sizes: [Int], maxItems: Int, maxBytes: Int, expected: [Range<Int>])] = [
            ("two notes that together pass the byte cap split; the small one rides with the second",
             [300_000, 300_000, 10], 200, maxBytes, [0..<1, 1..<3]),
            ("a backlog of small notes is cut on the item cap", Array(repeating: 10, count: 450), 200, maxBytes,
             [0..<200, 200..<400, 400..<450]),
            ("a note over the byte cap goes alone", [600_000], 200, maxBytes, [0..<1]),
            ("EDGE: nothing to push", [], 200, maxBytes, []),
            ("EDGE: an oversize note in the middle is isolated on both sides", [10, 600_000, 10], 200, maxBytes,
             [0..<1, 1..<2, 2..<3]),
            ("EDGE: a chunk may fill the byte cap exactly", [262_144, 262_144, 1], 200, maxBytes, [0..<2, 2..<3]),
            ("EDGE: one byte past the cap starts a new chunk", [262_144, 262_145], 200, maxBytes, [0..<1, 1..<2]),
            ("EDGE: the item cap binds before the byte cap", [1, 1, 1, 1, 1], 2, maxBytes, [0..<2, 2..<4, 4..<5]),
        ]
        for row in rows {
            XCTAssertEqual(ProSyncOrchestrator.annotationChunkRanges(itemSizes: row.sizes, maxItems: row.maxItems, maxBytes: row.maxBytes),
                           row.expected, row.name)
        }
    }

    // MARK: - 2. Gate on `dropped`, not `synced == count`

    /// THE REGRESSION (unconditional clean). When the server reports
    /// `dropped > 0` for a chunk (the 200-item cap overflowed), that chunk's
    /// notes must stay dirty so the next sync retries them — marking them
    /// clean loses them permanently, since nothing else will ever re-push a
    /// note the app itself believes already synced.
    func test_syncAnnotations_leavesNotesDirty_whenServerReportsDropped() async throws {
        let service = manager.annotationService!
        let note = makeNote(1, service: service)
        XCTAssertEqual(service.dirtyAnnotations().count, 1, "precondition")

        let client = ChunkTrackingAnnotationClient(droppedPerCall: [1])
        let orchestrator = ProSyncOrchestrator(client: client)
        await orchestrator.syncAnnotations(podcastManager: manager, settingsManager: settingsManager, bindingAtStart: settingsManager.activeProfile?.id)

        XCTAssertTrue(note.isDirty,
                      "dropped > 0 means the server's cap overflowed this chunk — the note must stay dirty for retry, not be marked clean on the strength of a 200 response")
    }

    /// Non-regression: the ordinary case (nothing dropped) must still mark
    /// pushed notes clean — chunking and the drop gate must not wedge a
    /// healthy push into a permanent retry loop.
    func test_syncAnnotations_marksNotesClean_whenNothingDropped() async throws {
        let service = manager.annotationService!
        let note = makeNote(1, service: service)

        let client = ChunkTrackingAnnotationClient(droppedPerCall: [0])
        let orchestrator = ProSyncOrchestrator(client: client)
        await orchestrator.syncAnnotations(podcastManager: manager, settingsManager: settingsManager, bindingAtStart: settingsManager.activeProfile?.id)

        XCTAssertFalse(note.isDirty, "a chunk the server fully accepted must be marked clean")
        XCTAssertNotNil(note.syncedAt)
    }

    // MARK: - 3. Snapshot the pushed id set before the await

    /// THE REGRESSION (re-query race). `markAllClean()` used to re-query
    /// `dirtyAnnotations()` AFTER the push's `await` completed. A note
    /// created while that request was in flight was never in the payload,
    /// but the re-query would still find it dirty and clear the flag — the
    /// user's note would look synced, and nothing would ever push it.
    func test_syncAnnotations_doesNotCleanNote_createdWhileFirstPushInFlight() async throws {
        let service = manager.annotationService!
        makeNote(1, service: service)
        XCTAssertEqual(service.dirtyAnnotations().count, 1, "precondition")

        let client = ChunkTrackingAnnotationClient(droppedPerCall: [0])
        await client.armGate(atCallIndex: 0)
        let orchestrator = ProSyncOrchestrator(client: client)

        let task = Task { @MainActor in
            await orchestrator.syncAnnotations(podcastManager: manager, settingsManager: settingsManager, bindingAtStart: settingsManager.activeProfile?.id)
        }

        // Wait until the push has actually been recorded (parked on the gate)
        // before mutating local state — a poll, not a sleep, per house style.
        while await client.pushedChunks.isEmpty {
            await Task.yield()
        }

        // Simulate the user saving a brand-new note while that request is
        // still outstanding.
        let midFlight = makeNote(2, service: service)
        XCTAssertTrue(midFlight.isDirty, "precondition: the mid-flight note starts dirty")

        await client.releaseGate()
        await task.value

        XCTAssertTrue(midFlight.isDirty,
                      "a note created during the in-flight push must stay dirty — it was never in the payload that produced this success response")
        XCTAssertEqual(service.dirtyAnnotations().count, 1)
        XCTAssertEqual(service.dirtyAnnotations().first?.annotationId, midFlight.annotationId)
    }

    /// The same window for a note that WAS in the payload: re-edited while its push is in
    /// flight, it is no longer the note that was pushed. Marking it clean by id left the new
    /// edit on this device only, never sent. It stays dirty and goes out on the next sync,
    /// stamped with its own, later edit time.
    func test_syncAnnotations_keepsNoteDirty_whenReEditedWhileItsPushIsInFlight() async throws {
        let service = manager.annotationService!
        let id = makeNote(1, service: service).annotationId
        let context = self.context!
        let stored = { try? context.fetch(FetchDescriptor<Annotation>(predicate: #Predicate { $0.annotationId == id })).first }

        let client = ChunkTrackingAnnotationClient(droppedPerCall: [0])
        await client.armGate(atCallIndex: 0)
        let orchestrator = ProSyncOrchestrator(client: client)
        let task = Task { @MainActor in
            await orchestrator.syncAnnotations(podcastManager: manager, settingsManager: settingsManager, bindingAtStart: settingsManager.activeProfile?.id)
        }
        while await client.pushedChunks.isEmpty {
            await Task.yield()
        }
        XCTAssertTrue(service.updateAnnotation(id: id, noteText: "Edited mid-flight", color: nil, tags: []))
        await client.releaseGate()
        await task.value

        XCTAssertEqual(stored()?.isDirty, true, "the mid-flight edit was never sent — it must not be marked clean")
        XCTAssertEqual(stored()?.noteText, "Edited mid-flight")

        await orchestrator.syncAnnotations(podcastManager: manager, settingsManager: settingsManager, bindingAtStart: settingsManager.activeProfile?.id)
        let chunks = await client.pushedChunks
        XCTAssertEqual(chunks.count, 2, "the next sync pushes the mid-flight edit")
        XCTAssertEqual(chunks.last?.first?.noteText, "Edited mid-flight")
        XCTAssertEqual(stored()?.isDirty, false, "once pushed unchanged, it is clean")
    }
}

// MARK: - Test Support

/// Records every push chunk it receives and answers with a per-call
/// configurable `dropped` count (the last entry repeats for any further
/// call). Can suspend one specific call mid-flight via `armGate`/
/// `releaseGate` so a test can mutate local state while that request is
/// outstanding.
actor ChunkTrackingAnnotationClient: SyncClient, AnnotationSyncCapable {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private(set) var pushedChunks: [[SyncAnnotationItem]] = []
    private let droppedPerCall: [Int]
    private var gateArmedForCallIndex: Int?
    private var gateContinuation: CheckedContinuation<Void, Never>?

    init(droppedPerCall: [Int] = [0]) {
        self.droppedPerCall = droppedPerCall.isEmpty ? [0] : droppedPerCall
    }

    func armGate(atCallIndex callIndex: Int) {
        gateArmedForCallIndex = callIndex
    }

    func releaseGate() {
        gateContinuation?.resume()
        gateContinuation = nil
    }

    func syncAnnotations(_ items: [SyncAnnotationItem]) async throws -> AnnotationSyncResponse {
        let index = pushedChunks.count
        pushedChunks.append(items)
        if gateArmedForCallIndex == index {
            gateArmedForCallIndex = nil
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                self.gateContinuation = continuation
            }
        }
        let dropped = droppedPerCall[min(index, droppedPerCall.count - 1)]
        let synced = items.count - dropped
        return AnnotationSyncResponse(synced: synced, dropped: dropped, annotations: [], syncedAt: "2026-09-02T00:00:00Z")
    }

    func pullAnnotations(since: String?) async throws -> AnnotationSyncResponse {
        AnnotationSyncResponse(synced: nil, dropped: nil, annotations: [], syncedAt: nil)
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

// MARK: - Notes sync is Pro in both directions

/// `POST /annotations/sync` and
/// `GET /annotations` have always answered 402 to a free account, and a free 26.9
/// device re-pushed every dirty note, in chunks of 200, on every tick. A non-Pro
/// account now sends neither, and one 402 is enough to stop it. Notes keep working
/// locally, and a note written or edited while free goes out once the account is Pro.
@MainActor
final class FreeTierNotesWriteGateTests: XCTestCase {

    private var device: NotesDevice!

    override func setUp() async throws {
        try await super.setUp()
        device = NotesDevice()
    }

    override func tearDown() async throws {
        device.tearDown()
        device = nil
        try await super.tearDown()
    }

    // MARK: - Nothing is sent unless the account may sync notes

    func test_syncAnnotations_sendsNothing_unlessTheAccountMaySyncNotes() async {
        let rows: [(name: String, verdict: Bool?, settingsGated: Bool, queueGated: Bool, mayWrite: Bool)] = [
            ("server says free", false, false, false, false),
            ("settings read 402'd, verdict unknown", nil, true, false, false),
            ("queue read 402'd, verdict unknown", nil, false, true, false),
            ("verdict unknown, never gated", nil, false, false, true),
            ("server says Pro", true, false, false, true),
        ]
        for row in rows {
            device.tearDown()
            device = NotesDevice()
            if let verdict = row.verdict { device.settings.recordProVerdict(isPro: verdict) }
            device.settings.proSettingsReadGated = row.settingsGated
            device.settings.proQueueReadGated = row.queueGated
            let note = device.writeNote(1)
            let server = FakeAnnotationServer(isPro: row.mayWrite)

            await device.sync(server)

            let requests = await server.requestCount
            if row.mayWrite {
                XCTAssertEqual(requests, 1, "\(row.name): one push")
                XCTAssertFalse(note.isDirty, "\(row.name): a pushed note is clean")
            } else {
                XCTAssertEqual(requests, 0,
                               "\(row.name): a free account must send neither POST /annotations/sync nor GET /annotations")
                XCTAssertTrue(note.isDirty, "\(row.name): the note stays dirty for an upgrade")
                XCTAssertEqual(device.service.getAllAnnotations().count, 1, "\(row.name): notes keep working locally")
            }
        }
    }

    /// Field merge: the pull before a push is part of the notes sync, so it is gated like it. A partly edited note
    /// on an account that may not sync notes sends no `GET /annotations` either.
    func test_syncAnnotations_whileProWritesAreBlocked_neverPullsFirst() async throws {
        device.settings.recordProVerdict(isPro: false)
        let server = FakeAnnotationServer(isPro: false)
        let id = device.writeNote(1, text: "Original").annotationId
        device.service.markAllClean()
        XCTAssertTrue(device.service.updateAnnotation(id: id, noteText: "Edited while free", color: nil, tags: []))
        XCTAssertEqual(device.note(id)?.editedFields, [.text], "precondition: a partial edit, which would pull first on Pro")

        await device.sync(server)

        let calls = await server.calls
        XCTAssertEqual(calls, [], "no pull before a push that is never sent")
        XCTAssertEqual(device.note(id)?.isDirty, true)
        XCTAssertEqual(device.note(id)?.editedFields, [.text], "the set survives for the first Pro sync")
    }

    // MARK: - A 402 stops it; it does not re-send every tick

    func test_a402OnThePushOrThePull_stopsFurtherNoteRequests() async {
        let rows: [(name: String, hasDirtyNote: Bool)] = [
            ("POST /annotations/sync 402'd", true),
            ("GET /annotations 402'd", false),
        ]
        for row in rows {
            device.tearDown()
            device = NotesDevice()
            let note = row.hasDirtyNote ? device.writeNote(1) : nil
            let server = FakeAnnotationServer(isPro: false)

            await device.sync(server)
            let firstTick = await server.requestCount
            XCTAssertEqual(firstTick, 1, "\(row.name): first tick")
            XCTAssertEqual(device.settings.proServerVerdict, false, "\(row.name): a 402 is the server's verdict")

            await device.sync(server)
            let secondTick = await server.requestCount
            XCTAssertEqual(secondTick, firstTick, "\(row.name): the next tick must send nothing")
            if let note { XCTAssertTrue(note.isDirty, "\(row.name): the note stays dirty") }
        }
    }

    /// A 402 is the verdict on the account whose request got it. When the active profile changed while the pull was in
    /// flight, filing it would mark the new account free (the same rule as the translation pull and push).
    func test_a402OnTheNotesPull_afterTheProfileChanged_recordsNoVerdict() async {
        for switched in [false, true] {
            device.tearDown()
            device = NotesDevice()
            let suite = device.suiteName
            let client = PullAnswers402Client { if switched { UserDefaults(suiteName: suite)?.set("another-profile", forKey: "activeProfileId") } }
            await device.sync(client)
            XCTAssertEqual(device.settings.proServerVerdict, switched ? nil : false,
                           switched ? "the 402 belongs to an account that is no longer the active one" : "control: the same 402 on the active account is its verdict")
        }
    }

    // MARK: - Scenarios: notes from a free period survive the upgrade

    /// Scenario: a note written while free → no request → the account is Pro again →
    /// the next sync pushes it.
    func test_Scenario_aNoteWrittenWhileFree_isPushedAfterUpgrade() async {
        device.settings.recordProVerdict(isPro: false)
        let server = FakeAnnotationServer(isPro: false)
        let note = device.writeNote(1, text: "Written while free")

        await device.sync(server)
        let freeRequests = await server.requestCount
        XCTAssertEqual(freeRequests, 0, "no request while free")

        await server.setPro(true)
        device.settings.recordProVerdict(isPro: true)
        await device.sync(server)

        let serverText = await server.noteText(id: note.annotationId)
        XCTAssertEqual(serverText, "Written while free", "the first Pro sync must push the note")
        XCTAssertFalse(note.isDirty)
        XCTAssertEqual(note.noteText, "Written while free")
    }

    /// Scenario: 201 notes synced while Pro, all edited while free, then the upgrade.
    /// The push goes out in two chunks, and the first chunk's response is full server
    /// state — which still carries the OLD copy of the note waiting in the second chunk.
    /// Applying it over that note overwrote the edit and marked it clean, so the second
    /// chunk pushed the old text back and the edit was gone on both sides.
    func test_Scenario_notesEditedWhileFree_surviveAChunkedUpgradePush() async {
        let server = FakeAnnotationServer()
        let notes = (0..<201).map { device.writeNote($0) }
        await device.sync(server)
        XCTAssertTrue(device.service.dirtyAnnotations().isEmpty, "precondition: the Pro period synced every note")

        // The account lapses; every note is edited while free.
        await server.setPro(false)
        device.settings.recordProVerdict(isPro: false)
        for note in notes {
            XCTAssertTrue(device.service.updateAnnotation(id: note.annotationId, noteText: "Edited \(note.annotationId)",
                                                          color: nil, tags: []))
        }
        await device.sync(server)

        // Pro again.
        await server.setPro(true)
        device.settings.recordProVerdict(isPro: true)
        await device.sync(server)

        for note in notes {
            let expected = "Edited \(note.annotationId)"
            XCTAssertEqual(note.noteText, expected, "the local edit must survive the upgrade push")
            let serverText = await server.noteText(id: note.annotationId)
            XCTAssertEqual(serverText, expected, "the server must end up with the edit")
        }
        XCTAssertTrue(device.service.dirtyAnnotations().isEmpty, "every edit went out")
    }

    /// Scenario: this device holds 201 unpushed edits; another device deleted every one of
    /// them LATER. The first chunk's 200 go out before this device can know. Before stamped
    /// pushes the server was last-push-wins, so those 200 resurrected the notes (a known
    /// limit then); now each edit carries its time and the server refuses all 200 as `stale`.
    /// The first chunk's response carries the later delete of the note
    /// waiting in the second chunk while it is still dirty; it is not applied over the edit
    /// (the row's time is its arrival, not its edit time), so that note is pushed too, and
    /// refused the same way. Every note ends deleted, on both sides.
    func test_Scenario_aLaterDeleteFromAnotherDevice_isNotResurrectedByALaterChunk() async {
        let server = FakeAnnotationServer()
        let notes = (0..<201).map { device.writeNote($0) }
        await device.sync(server)
        XCTAssertTrue(device.service.dirtyAnnotations().isEmpty, "precondition: every note synced")

        for note in notes {
            XCTAssertTrue(device.service.updateAnnotation(id: note.annotationId, noteText: "Stale edit",
                                                          color: nil, tags: []))
        }
        let ids = notes.map(\.annotationId)
        await server.setClock(Date().addingTimeInterval(3600))   // another device, later
        for id in ids { await server.seedDelete(id: id) }
        let chunksBefore = await server.pushedChunks.count

        await device.sync(server)

        let pushed = await server.pushedChunks.dropFirst(chunksBefore).map(\.count)
        XCTAssertEqual(pushed, [200, 1], "the note left for the second chunk is pushed as well — the server decides it")
        let stale = await server.staleServed.suffix(2)
        XCTAssertEqual(Array(stale), [200, 1], "every edit older than the delete is refused")
        let live = await server.liveNoteCount
        XCTAssertEqual(live, 0, "a stale edit no longer resurrects a note deleted later elsewhere")
        XCTAssertEqual(device.service.getAllAnnotations().count, 0, "the later delete is applied here too")
        XCTAssertTrue(device.service.dirtyAnnotations().isEmpty, "the refused edits are settled, not retried")
    }
}

// MARK: - The notes step is bound to the profile that was active as the sync started

/// The notes step used to bind nothing at the sync's start: only the pull read the active profile, and read it when its own
/// window opened, so a switch earlier in the step (during a push) moved the binding with it. A 402 is the verdict on the account
/// whose request got it, so every gate here compares the profile active NOW with `bindingAtStart`, the profile the cycle began
/// for. The translation steps already work this way (`syncTranslations(bindingAtStart:)`).
///
/// The "account switched" device is a second Pro profile with another username, so a verdict filed under it would read back as
/// `false` for the account now active; a nonexistent profile id would make `activeProfile` nil and test a different thing.
@MainActor
final class NotesSyncStartBindingTests: XCTestCase {

    private var device: NotesDevice!

    override func setUp() async throws {
        try await super.setUp()
        device = NotesDevice()
    }

    override func tearDown() async throws {
        device.tearDown()
        device = nil
        try await super.tearDown()
    }

    private func sync(_ client: any SyncClient, bindingAtStart: String?) async {
        await ProSyncOrchestrator(client: client).syncAnnotations(
            podcastManager: device.manager, settingsManager: device.settings, bindingAtStart: bindingAtStart)
    }

    /// (a) A switch before the notes step: nothing is sent, in either direction. The note is partly edited, so on the
    /// unswitched row the step pulls first and then pushes, which is what the switched row must not do.
    func test_syncAnnotations_afterAProfileSwitch_sendsNothing_neitherPullNorPush() async {
        for switched in [false, true] {
            device.tearDown()
            device = NotesDevice()
            let server = FakeAnnotationServer()
            let id = device.writeNote(1, text: "Original").annotationId
            device.service.markAllClean()
            XCTAssertTrue(device.service.updateAnnotation(id: id, noteText: "Edited", color: nil, tags: []))
            let bindingAtStart = device.settings.activeProfile?.id
            if switched { NotesDevice.switchToAnotherProAccount(inSuite: device.suiteName) }

            await sync(server, bindingAtStart: bindingAtStart)

            let calls = await server.calls
            XCTAssertEqual(calls, switched ? [] : ["pull", "push"],
                           switched ? "the cycle began for another profile: no GET and no POST /annotations"
                                    : "control: the same step on the profile it began for pulls, then pushes")
            if switched { XCTAssertEqual(device.note(id)?.isDirty, true, "the edit stays dirty for the profile that owns it") }
        }
    }

    /// (b), (c), (d): a 402 files a verdict only while the profile that began the cycle is still the active one.
    /// `switchesAt` names the request during which the account is switched.
    func test_a402_recordsAVerdict_onlyWhileTheSyncStartProfileIsActive() async {
        enum SwitchAt { case never, duringThePush, duringThePull }
        let rows: [(name: String, push402: Bool, switchAt: SwitchAt, verdict: Bool?, pulls: Int)] = [
            // (d) positive controls: the binding never moved, so the 402 is the account's verdict.
            ("(d) push 402, no switch", true, .never, false, 0),
            ("(d) pull 402 after a capped push, no switch", false, .never, false, 1),
            // (b) the account switched while the push was in flight: the 402 is not the new account's verdict.
            ("(b) push 402 after a switch during the push", true, .duringThePush, nil, 0),
            // (c) the push succeeded and asked for the delta, but the account had switched before the pull window opened:
            // the pull is not sent, and nothing can be filed under the new account.
            ("(c) pull after a switch during the push", false, .duringThePush, nil, 0),
            // The switch lands during the pull itself: the 402 answers for the account that sent it.
            ("pull 402 after a switch during the pull", false, .duringThePull, nil, 1),
        ]
        for row in rows {
            device.tearDown()
            device = NotesDevice()
            let suite = device.suiteName
            device.writeNote(1)
            let switchAt = row.switchAt
            let push402 = row.push402
            let switchNow: @Sendable () -> Void = { NotesDevice.switchToAnotherProAccount(inSuite: suite) }
            let client = SwitchingNotesClient(
                onPush: { _ in
                    if switchAt == .duringThePush { switchNow() }
                    if push402 { throw YourPodsProError.subscriptionRequired(nil) }
                    // A capped push response: the rest of the delta is waiting, so the step pulls next.
                    return AnnotationSyncResponse(synced: 1, dropped: 0, annotations: [], syncedAt: "2026-10-23T00:00:00.000001Z", hasMore: true)
                },
                onPull: { _ in
                    if switchAt == .duringThePull { switchNow() }
                    throw YourPodsProError.subscriptionRequired(nil)
                })

            await sync(client, bindingAtStart: device.settings.activeProfile?.id)

            XCTAssertEqual(device.settings.proServerVerdict, row.verdict, row.name)
            let pulls = await client.pullCount
            XCTAssertEqual(pulls, row.pulls, "\(row.name): GET /annotations requests")
            let pushes = await client.pushCount
            XCTAssertEqual(pushes, 1, "\(row.name): the push itself went out")
        }
    }

    /// The gate before each push chunk: a switch while chunk 1 is in flight ends the step. The notes of chunk 2 stay dirty for
    /// the profile that owns them; they are not sent through the old account's client.
    func test_aSwitchBetweenPushChunks_stopsBeforeTheNextChunk() async {
        for switched in [false, true] {
            device.tearDown()
            device = NotesDevice()
            let suite = device.suiteName
            for i in 0..<250 { device.writeNote(i) }
            let client = SwitchingNotesClient(
                onPush: { index in
                    if index == 0, switched { NotesDevice.switchToAnotherProAccount(inSuite: suite) }
                    return AnnotationSyncResponse(synced: 200, dropped: 0, annotations: [], syncedAt: nil)
                },
                onPull: { _ in AnnotationSyncResponse(synced: nil, dropped: nil, annotations: [], syncedAt: nil) })

            await sync(client, bindingAtStart: device.settings.activeProfile?.id)

            let pushes = await client.pushCount
            XCTAssertEqual(pushes, switched ? 1 : 2, switched ? "chunk 2 is never sent after the switch" : "control: both chunks go out")
            XCTAssertEqual(device.service.dirtyAnnotations().count, switched ? 50 : 0,
                           switched ? "the 50 notes of chunk 2 stay dirty" : "control: nothing is left dirty")
        }
    }

    /// The gate before each pull page: a switch while page 1 is in flight ends the drain before page 2.
    func test_aSwitchBetweenPullPages_stopsBeforeTheNextPage() async {
        for switched in [false, true] {
            device.tearDown()
            device = NotesDevice()
            let suite = device.suiteName
            let client = SwitchingNotesClient(
                onPush: { _ in AnnotationSyncResponse(synced: 0, dropped: 0, annotations: [], syncedAt: nil) },
                onPull: { index in
                    if index == 0, switched { NotesDevice.switchToAnotherProAccount(inSuite: suite) }
                    // Page 1 is capped and its cursor advances; page 2 ends the delta.
                    return AnnotationSyncResponse(synced: nil, dropped: nil, annotations: [],
                                                  syncedAt: "2026-10-23T00:00:0\(index + 1)Z", hasMore: index == 0)
                })

            await sync(client, bindingAtStart: device.settings.activeProfile?.id)

            let pulls = await client.pullCount
            XCTAssertEqual(pulls, switched ? 1 : 2, switched ? "page 2 is never requested after the switch" : "control: the drain reads both pages")
        }
    }
}

// MARK: - m-3: the notes pull cursor belongs to a profile

/// `SettingsManager.lastAnnotationSyncedAt` was one defaults key for every profile, so after a switch from YourPods account A to
/// account B, B's first `GET /annotations?since=` was a delta from A's cursor and B's notes older than it never arrived on this
/// device. The cursor is now per profile, the way the translations cursor is (`annotationsSyncedAt(profileId:)`), and a profile
/// with no cursor of its own makes the full pull the server sanctions for an empty `since=`.
@MainActor
final class NotesCursorPerProfileTests: XCTestCase {

    private var device: NotesDevice!

    override func setUp() async throws {
        try await super.setUp()
        device = NotesDevice()
    }

    override func tearDown() async throws {
        device.tearDown()
        device = nil
        try await super.tearDown()
    }

    private var cursorA: String? { device.settings.annotationsSyncedAt(profileId: NotesDevice.profileId) }
    private var cursorB: String? { device.settings.annotationsSyncedAt(profileId: NotesDevice.otherProfileId) }

    /// Scenario: A syncs; the person switches to B; B's first pull is a full one even though A has a cursor, and B's notes older
    /// than A's cursor arrive; back on A, the next pull sends A's own cursor, not B's. The two accounts' servers run on clocks a
    /// year apart, so their cursors differ and every leak is visible.
    func test_Scenario_eachAccountPullsFromItsOwnCursor_acrossASwitchAndBack() async {
        let suite = device.suiteName
        let serverA = FakeAnnotationServer(clock: Date(timeIntervalSince1970: 1_798_000_000))
        let serverB = FakeAnnotationServer(clock: Date(timeIntervalSince1970: 1_767_225_600))   // 2026-01-01
        await serverA.seed(id: "note-of-a", text: "A's note")
        await serverB.seed(id: "note-of-b", text: "B's note, older than A's cursor")

        await device.sync(serverA)
        let cursorOfA = cursorA
        let servedByA = await serverA.cursorsServed
        let sentToA = await serverA.sinceSent
        XCTAssertEqual(sentToA, [nil], "A's first pull is a full one")
        XCTAssertNotNil(cursorOfA, "precondition: A's pull stored a cursor")
        XCTAssertEqual(cursorOfA, servedByA.last, "and it is the page's, verbatim")

        NotesDevice.switchToAnotherProAccount(inSuite: suite)
        await device.sync(serverB)
        let sentToB = await serverB.sinceSent
        let servedByB = await serverB.cursorsServed
        XCTAssertEqual(sentToB, [nil], "B's first pull is a full one: A's cursor is not B's position")
        XCTAssertTrue(device.service.getAllAnnotations().map(\.annotationId).contains("note-of-b"),
                      "B's note, older than A's cursor, arrived: a delta from A's cursor would have skipped it")
        XCTAssertEqual(cursorB, servedByB.last, "B's pull stored B's cursor")
        XCTAssertNotEqual(cursorB, cursorOfA, "precondition: the two cursors differ, so a leak between them shows")
        XCTAssertEqual(cursorA, cursorOfA, "B's sync left A's cursor alone")

        NotesDevice.switchBackToOwnAccount(inSuite: suite)
        await device.sync(serverA)
        let sentToAAgain = await serverA.sinceSent
        XCTAssertEqual(sentToAAgain, [nil, cursorOfA], "back on A, the pull sends A's own cursor, not B's")
        XCTAssertEqual(cursorB, servedByB.last, "and B's cursor is untouched by A's sync")
    }

    /// A reply that lands after a switch (`SyncSetupConnector.activate` does not cancel the sync) is the answer of the account
    /// whose request got it: its cursor goes under the profile the sync started for, never under the one active now. The push
    /// row is a dirty note whose push reply lands after the switch; the pull row is a pull whose page does.
    func test_aReplyThatLandsAfterASwitch_storesItsCursorUnderTheSyncStartProfile() async {
        enum Reply { case push, pull }
        for reply in [Reply.push, .pull] {
            device.tearDown()
            device = NotesDevice()
            let suite = device.suiteName
            if reply == .push { device.writeNote(1) }
            let client = SwitchingNotesClient(
                onPush: { _ in
                    NotesDevice.switchToAnotherProAccount(inSuite: suite)
                    return AnnotationSyncResponse(synced: 1, dropped: 0, annotations: [], syncedAt: "cursor-of-the-push-reply")
                },
                onPull: { _ in
                    NotesDevice.switchToAnotherProAccount(inSuite: suite)
                    return AnnotationSyncResponse(synced: nil, dropped: nil, annotations: [], syncedAt: "cursor-of-the-pull-reply", hasMore: false)
                })
            let bindingAtStart = device.settings.activeProfile?.id
            XCTAssertEqual(bindingAtStart, NotesDevice.profileId, "precondition: the sync starts for the device's own account")

            await ProSyncOrchestrator(client: client).syncAnnotations(
                podcastManager: device.manager, settingsManager: device.settings, bindingAtStart: bindingAtStart)

            XCTAssertEqual(device.settings.activeProfile?.id, NotesDevice.otherProfileId, "\(reply): precondition: the switch happened")
            let requests = await (reply == .push ? client.pushCount : client.pullCount)
            XCTAssertEqual(requests, 1, "\(reply): precondition: the request whose reply lands after the switch was made")
            XCTAssertEqual(cursorA, reply == .push ? "cursor-of-the-push-reply" : "cursor-of-the-pull-reply",
                           "\(reply): the cursor is stored under the profile the sync started for")
            XCTAssertNil(cursorB, "\(reply): and never under the profile that became active")
        }
    }

    /// Deleting a profile (and an account deletion, which goes through the same cleanup) forgets its notes cursor, like the
    /// translations cursor beside it: a profile recreated with the same id would otherwise pull a delta against an account it
    /// has never applied. Another profile's cursor stays.
    func test_clearProfileData_forgetsThatProfilesNotesCursor_andOnlyThat() {
        let settings = SettingsManager.withTestAccounts()
        let doomed = "notes-cursor-profile-doomed", kept = "notes-cursor-profile-kept"
        defer { for id in [doomed, kept] { UserDefaults.standard.removeObject(forKey: SettingsManager.annotationsCursorKey(profileId: id)) } }
        settings.setAnnotationsSyncedAt("2026-10-27T10:00:00.000001Z", profileId: doomed)
        settings.setAnnotationsSyncedAt("2026-10-27T11:00:00.000001Z", profileId: kept)

        device.manager.clearProfileData(profileId: doomed)

        XCTAssertNil(settings.annotationsSyncedAt(profileId: doomed), "the deleted profile's cursor is removed, not zeroed")
        XCTAssertEqual(settings.annotationsSyncedAt(profileId: kept), "2026-10-27T11:00:00.000001Z", "another profile's cursor stays")
    }

    // MARK: - Where the cursors are cleared

    /// Seeds two profiles' cursors, the retired global one, and a neighbour that must survive (a translations cursor, which is
    /// also per profile and has its own clearing).
    private func seedCursors(into defaults: UserDefaults) {
        defaults.set("cursor-of-a", forKey: SettingsManager.annotationsCursorKey(profileId: "clear-a"))
        defaults.set("cursor-of-b", forKey: SettingsManager.annotationsCursorKey(profileId: "clear-b"))
        defaults.set("legacy-global-cursor", forKey: SettingsManager.legacyAnnotationCursorKey)
        defaults.set("translations-cursor-of-a", forKey: SettingsManager.translationsCursorKey(profileId: "clear-a"))
    }

    private func assertNotesCursorsGone(in defaults: UserDefaults, _ context: String, file: StaticString = #filePath, line: UInt = #line) {
        for key in [SettingsManager.annotationsCursorKey(profileId: "clear-a"), SettingsManager.annotationsCursorKey(profileId: "clear-b"),
                    SettingsManager.legacyAnnotationCursorKey] {
            XCTAssertNil(defaults.object(forKey: key), "\(context): \(key) must be removed (not zeroed)", file: file, line: line)
        }
    }

    /// The one-time resync heal re-dirties every note and resets the pull cursor so the push's full state re-imports what was
    /// hard-deleted. The cursor is every profile's now, and the retired global one goes with them.
    func test_theResyncHeal_clearsEveryProfilesNotesCursor_andTheRetiredGlobalOne() {
        let defaults = UserDefaults(suiteName: device.suiteName)!
        seedCursors(into: defaults)
        XCTAssertFalse(device.settings.didHealAnnotationSyncCasing, "precondition: the heal has not run")

        YourPodsApp.healAnnotationSyncCasingIfNeeded(settings: device.settings, annotationService: device.service)

        assertNotesCursorsGone(in: defaults, "after the heal")
        XCTAssertEqual(defaults.string(forKey: SettingsManager.translationsCursorKey(profileId: "clear-a")), "translations-cursor-of-a",
                       "only the notes cursors go")
        XCTAssertTrue(device.settings.didHealAnnotationSyncCasing)

        // One time: a cursor stored after the heal survives the next launch's call.
        defaults.set("cursor-after-the-heal", forKey: SettingsManager.annotationsCursorKey(profileId: "clear-a"))
        YourPodsApp.healAnnotationSyncCasingIfNeeded(settings: device.settings, annotationService: device.service)
        XCTAssertEqual(defaults.string(forKey: SettingsManager.annotationsCursorKey(profileId: "clear-a")), "cursor-after-the-heal",
                       "EDGE: the heal runs once")
    }

    /// Store recovery deletes every `Annotation` row, so a surviving cursor of any profile would make its next pull a delta that
    /// never re-delivers the older notes. Every profile's goes, and the retired global one.
    func test_storeRecovery_clearsEveryProfilesNotesCursor_andTheRetiredGlobalOne() {
        let defaults = UserDefaults.standard
        defer { for key in [SettingsManager.annotationsCursorKey(profileId: "clear-a"), SettingsManager.annotationsCursorKey(profileId: "clear-b"),
                            SettingsManager.legacyAnnotationCursorKey, SettingsManager.translationsCursorKey(profileId: "clear-a")] {
            defaults.removeObject(forKey: key)
        } }
        seedCursors(into: defaults)

        YourPodsApp.clearSyncStateForStoreRecovery()

        assertNotesCursorsGone(in: defaults, "after store recovery")
    }

    /// The key names are the stored format: a rename strands every installed cursor.
    func test_cursorKeys_areTheStoredFormat() {
        XCTAssertEqual(SettingsManager.annotationsCursorKey(profileId: "p-1"), "annotationsSyncedAt_p-1")
        XCTAssertEqual(SettingsManager.legacyAnnotationCursorKey, "lastAnnotationSyncedAt")
        XCTAssertNil(device.settings.annotationsSyncedAt(profileId: "p-1"), "a profile with no cursor pulls in full")
        device.settings.setAnnotationsSyncedAt("c", profileId: "p-1")
        XCTAssertEqual(device.settings.annotationsSyncedAt(profileId: "p-1"), "c")
        XCTAssertNil(device.settings.annotationsSyncedAt(profileId: "p-2"), "and it is that profile's alone")
    }
}

// MARK: - The notes delta pages until `hasMore` is false

/// `GET /annotations?since=` is capped at 1000 rows,
/// oldest first, and reports `hasMore`; `POST /annotations/sync` answers with the same
/// capped page read from the ZERO cursor, not with "the library". So the client pulls
/// again, immediately, with each response's `syncedAt` echoed verbatim, until `hasMore`
/// is false — bounded, so a server bug cannot spin it forever. The fake server here uses
/// a small page cap so a few notes exercise it.
@MainActor
final class AnnotationDeltaPagingTests: XCTestCase {

    private var device: NotesDevice!

    override func setUp() async throws {
        try await super.setUp()
        device = NotesDevice()
    }

    override func tearDown() async throws {
        device.tearDown()
        device = nil
        try await super.tearDown()
    }

    /// A library larger than one page arrives in full, and each `since` is exactly the
    /// previous page's `syncedAt` — fractional seconds and all.
    func test_pull_pagesUntilHasMoreIsFalse_echoingEachCursorVerbatim() async {
        let server = FakeAnnotationServer(pageCap: 3)
        for i in 1...7 { await server.seed(id: "other-\(i)", text: "From another device \(i)") }

        await device.sync(server)

        XCTAssertEqual(Set(device.service.getAllAnnotations().map(\.annotationId)),
                       Set((1...7).map { "other-\($0)" }), "every page must arrive")
        let sent = await server.sinceSent
        let served = await server.cursorsServed
        XCTAssertEqual(sent.count, 4, "7 rows, 3 per page, inclusive cursor: 4 pages")
        XCTAssertEqual(Array(sent.dropFirst()), served.dropLast().map { Optional($0) },
                       "each `since` must be the previous page's `syncedAt`, verbatim")
        XCTAssertEqual(device.settings.annotationsSyncedAt(profileId: NotesDevice.profileId), served.last, "the stored cursor is the last page's")
    }

    /// The push response is the OLDEST page of the library, not the library: the client
    /// pages on from its `syncedAt`, and a local note the response left out is kept.
    func test_pushResponse_isOnlyTheOldestPage_soTheClientPagesOn_andKeepsTheNotesItOmits() async {
        let server = FakeAnnotationServer(pageCap: 3)
        for i in 1...4 { await server.seed(id: "other-\(i)", text: "From another device \(i)") }
        let synced = device.writeNote(1, text: "Synced earlier")
        device.service.markAllClean()
        await server.seed(id: synced.annotationId, text: "Synced earlier")
        let fresh = device.writeNote(2, text: "Written now")

        await device.sync(server)

        let pushes = await server.pushedChunks.count
        XCTAssertEqual(pushes, 1, "the new note is pushed")
        XCTAssertEqual(Set(device.service.getAllAnnotations().map(\.annotationId)),
                       Set((1...4).map { "other-\($0)" } + [synced.annotationId, fresh.annotationId]),
                       "notes past the push response's page must be paged in, and no local note dropped")
        XCTAssertFalse(fresh.isDirty)
    }

    /// The loop is bounded: an older server (no `hasMore`) is one page; a cursor that does
    /// not advance stops at once instead of re-serving the same page forever; and a server
    /// that always says `hasMore` stops at the per-cycle page cap.
    func test_EDGE_pagingStops_onAnOlderServer_aStuckCursor_andThePageCap() async {
        let stuck = "2026-09-25T10:00:00.000001Z"
        let rows: [(name: String, respond: @Sendable (Int, String?) -> AnnotationSyncResponse, pulls: Int)] = [
            ("hasMore absent — an older server", { _, _ in
                AnnotationSyncResponse(synced: nil, dropped: nil, annotations: [], syncedAt: stuck)
            }, 1),
            ("hasMore with a cursor that does not advance", { _, _ in
                AnnotationSyncResponse(synced: nil, dropped: nil, annotations: [], syncedAt: stuck, hasMore: true)
            }, 2),
            ("hasMore forever, the cursor always advancing", { call, _ in
                AnnotationSyncResponse(synced: nil, dropped: nil, annotations: [],
                                       syncedAt: String(format: "2026-09-25T10:00:00.%06dZ", call + 1), hasMore: true)
            }, ProSyncOrchestrator.maxAnnotationPagesPerCycle),
        ]
        for row in rows {
            device.tearDown()
            device = NotesDevice()
            let pager = ScriptedAnnotationPager(respond: row.respond)

            await device.sync(pager)

            let pulls = await pager.pullCount
            XCTAssertEqual(pulls, row.pulls, row.name)
        }
    }

    /// Cancellation stops the loop between pages: a cancelled sync applies nothing and
    /// pulls no second page, even when the first said `hasMore`.
    func test_pull_stopsPaging_whenCancelled() async {
        let pager = ScriptedAnnotationPager { call, _ in
            AnnotationSyncResponse(synced: nil, dropped: nil, annotations: [],
                                   syncedAt: String(format: "2026-09-25T10:00:00.%06dZ", call + 1), hasMore: true)
        }
        let device = self.device!
        let task = Task { @MainActor in await device.sync(pager) }
        task.cancel()
        await task.value

        let pulls = await pager.pullCount
        XCTAssertEqual(pulls, 1, "no page after the first once the sync is cancelled")
        XCTAssertNil(device.settings.annotationsSyncedAt(profileId: NotesDevice.profileId), "the cursor must not advance past a page never applied")
    }
}

// MARK: - A notes push carries the edit time, and a stale push loses

/// Every item of a
/// `POST /annotations/sync` push carries `updatedAt`, the moment the user last edited or
/// deleted that note on this device. The server refuses an edit older than its stored edit or
/// delete, and a delete older than its stored edit, and counts them in `stale`. The client
/// lets the server copy win: a refused note ends with the server's text, or
/// stays deleted, clean, and is never pushed again.
@MainActor
final class AnnotationStalePushTests: XCTestCase {

    private enum Write { case edit, delete }

    private var device: NotesDevice!

    override func setUp() async throws {
        try await super.setUp()
        device = NotesDevice()
    }

    override func tearDown() async throws {
        device.tearDown()
        device = nil
        try await super.tearDown()
    }

    /// An edit to a note's time and clip goes out on the next push with the edit's own
    /// stamp. The push's echo, applied over the note it just cleaned, still holds the clip; a later `.cleared` then
    /// pushes no bounds, keeps the quote, and the server's echo agrees.
    func test_anEditedTimeAndClip_goOutOnTheNextPush_withTheEditsStamp() async throws {
        let server = FakeAnnotationServer(clock: Date())
        let note = try XCTUnwrap(device.service.createAnnotation(
            episodeUrl: "https://example.com/ep1.mp3", podcastUrl: "https://example.com/feed.xml",
            timestampSec: 125, noteText: "Note",
            transcriptText: "The quoted line", transcriptStartSec: 100, transcriptEndSec: 130,
            color: "green", tags: ["idea"]
        ))
        let id = note.annotationId
        device.service.markAllClean()

        XCTAssertTrue(device.service.updateAnnotation(id: id, noteText: "Note", color: "green", tags: ["idea"],
                                                      timestampSec: 200, clip: .set(startSec: 190, endSec: 215)))
        let firstEditStamp = try XCTUnwrap(device.note(id)).updatedAt
        await device.sync(server)

        let firstChunks = await server.pushedChunks
        let first = try XCTUnwrap(firstChunks.last?.first)
        XCTAssertEqual(first.timestampSec, 200)
        XCTAssertEqual(first.transcriptStartSec, 190)
        XCTAssertEqual(first.transcriptEndSec, 215)
        XCTAssertEqual(first.updatedAt, firstEditStamp, "the push carries the edit's own time")
        let serverClip = await server.clip(id: id)
        XCTAssertEqual(serverClip?.0, 190)
        XCTAssertEqual(serverClip?.1, 215)
        let afterFirst = try XCTUnwrap(device.note(id))
        XCTAssertFalse(afterFirst.isDirty)
        XCTAssertEqual(afterFirst.transcriptStartSec, 190, "the echo applied over the clean note still holds the clip")
        XCTAssertEqual(afterFirst.transcriptEndSec, 215)
        XCTAssertEqual(afterFirst.color, "green", "the echo keeps the colour it was pushed with")
        XCTAssertEqual(afterFirst.tags, ["idea"])

        XCTAssertTrue(device.service.updateAnnotation(id: id, noteText: "Note", color: "green", tags: ["idea"],
                                                      clip: .cleared))
        let secondEditStamp = try XCTUnwrap(device.note(id)).updatedAt
        await device.sync(server)

        let secondChunks = await server.pushedChunks
        XCTAssertEqual(secondChunks.count, 2)
        let second = try XCTUnwrap(secondChunks.last?.first)
        XCTAssertNil(second.transcriptStartSec)
        XCTAssertNil(second.transcriptEndSec)
        XCTAssertEqual(second.transcriptText, "The quoted line", "a cleared clip keeps its quote")
        XCTAssertEqual(second.timestampSec, 200, "the time stays where the first edit put it")
        XCTAssertEqual(second.updatedAt, secondEditStamp)
        XCTAssertGreaterThan(secondEditStamp, firstEditStamp)
        let clearedOnServer = await server.clip(id: id)
        XCTAssertNil(clearedOnServer)
        let afterSecond = try XCTUnwrap(device.note(id))
        XCTAssertNil(afterSecond.transcriptStartSec)
        XCTAssertEqual(afterSecond.transcriptText, "The quoted line")
        XCTAssertFalse(afterSecond.isDirty)
    }

    /// A note synced before stamped pushes (so the server holds no stamp for it), then written on this
    /// device at `E` and on another device stamped `E + thereOffset` (`nil` = exactly the
    /// stamp this device will send), arriving at the server at `E + arrival`. The server clock
    /// then reads `E + 2 min` for this device's push.
    private func arrangeConflict(here: Write, there: Write, thereOffset: TimeInterval?,
                                 arrival: TimeInterval) async -> (id: String, server: FakeAnnotationServer) {
        let server = FakeAnnotationServer(clock: Date())
        let id = device.writeNote(1, text: "Original").annotationId
        device.service.markAllClean()
        await server.seed(id: id, text: "Original")

        switch here {
        case .edit:
            XCTAssertTrue(device.service.updateAnnotation(id: id, noteText: "This device's edit", color: nil, tags: []))
        case .delete:
            XCTAssertTrue(device.service.deleteAnnotation(id: id))
        }
        let writtenHere = device.note(id)!.updatedAt
        let stampThere = thereOffset.map { writtenHere.addingTimeInterval($0) }
            ?? FakeAnnotationServer.asSentOnTheWire(writtenHere)
        await server.setClock(writtenHere.addingTimeInterval(arrival))
        switch there {
        case .edit:
            await server.seed(id: id, text: "Another device's edit", clientUpdatedAt: stampThere)
        case .delete:
            await server.seedDelete(id: id, at: stampThere)
        }
        await server.setClock(writtenHere.addingTimeInterval(120))
        return (id, server)
    }

    // MARK: - The wire

    /// Every item carries the stamp, in one mixed batch — a new note, an
    /// edit, a note last edited long before this build, and a delete, whose stamp is the
    /// moment of the delete and not of the edit before it. An RFC 3339 string with
    /// milliseconds under the camelCase key; never a number, which the server reads as "no
    /// stamp" and so as the unconditional write this exists to replace.
    func test_everyPushedItem_carriesItsLocalEditTime_asAnRFC3339String() async throws {
        let server = FakeAnnotationServer()
        let edited = device.writeNote(1, text: "Synced").annotationId
        let deleted = device.writeNote(2, text: "Synced, then edited, then deleted").annotationId
        device.service.markAllClean()

        let created = device.writeNote(3, text: "Written now").annotationId
        device.note(created)!.updatedAt = Date(timeIntervalSince1970: 1_790_330_400.5)
        XCTAssertTrue(device.service.updateAnnotation(id: edited, noteText: "Edited", color: nil, tags: []))
        device.note(edited)!.updatedAt = Date(timeIntervalSince1970: 1_790_330_461.25)
        let old = device.writeNote(4, text: "Last edited before this build").annotationId
        device.note(old)!.updatedAt = Date(timeIntervalSince1970: 1_735_689_600)
        XCTAssertTrue(device.service.updateAnnotation(id: deleted, noteText: "Edited first", color: nil, tags: []))
        device.note(deleted)!.updatedAt = Date(timeIntervalSince1970: 1_735_689_600)
        let beforeDelete = Date()
        XCTAssertTrue(device.service.deleteAnnotation(id: deleted))
        let afterDelete = Date()

        await device.sync(server)

        let pushed = await server.pushedChunks.flatMap { $0 }
        let body = try YourPodsProClient.encodeAnnotationSyncBody(pushed)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let wire = try XCTUnwrap(json["annotations"] as? [[String: Any]])
        let byId = Dictionary(uniqueKeysWithValues: wire.map { ($0["id"] as? String ?? "", $0) })
        XCTAssertEqual(byId.count, 4, "all four dirty notes go out in one batch")

        let rows: [(name: String, id: String, stamp: String)] = [
            ("a note written on this device", created, "2026-09-25T10:00:00.500Z"),
            ("an edit to a synced note", edited, "2026-09-25T10:01:01.250Z"),
            ("a note last edited before this build", old, "2025-01-01T00:00:00.000Z"),
        ]
        for row in rows {
            let item = try XCTUnwrap(byId[row.id], row.name)
            XCTAssertEqual(item["updatedAt"] as? String, row.stamp, "\(row.name): the local edit time, RFC 3339")
            XCTAssertFalse(item["updatedAt"] is NSNumber, "\(row.name): never a number")
            XCTAssertNil(item["updated_at"], "\(row.name): camelCase only")
        }

        let tombstone = try XCTUnwrap(byId[deleted])
        XCTAssertEqual(tombstone["deleted"] as? Bool, true)
        let raw = try XCTUnwrap(tombstone["updatedAt"] as? String, "a tombstone carries its stamp too")
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = try XCTUnwrap(formatter.date(from: raw), "an RFC 3339 string: \(raw)")
        XCTAssertGreaterThanOrEqual(stamp.timeIntervalSince1970, beforeDelete.timeIntervalSince1970 - 0.001,
                                    "the tombstone carries the moment of the delete, not of the edit before it")
        XCTAssertLessThanOrEqual(stamp.timeIntervalSince1970, afterDelete.timeIntervalSince1970 + 0.001)
    }

    // MARK: - Scenarios: the later write wins on both sides, and a refused note settles

    /// Scenario: the same note written here and on another device.
    /// The later write, by the time each device made it and not by when it reached the
    /// server, is what BOTH sides end with. This device ends clean, and a second sync pushes
    /// nothing, so a refused note can never be re-pushed and refused on every tick.
    ///
    /// The server delivers a row's `updatedAt` as its ARRIVAL time, in whole seconds. The
    /// second row arrives in the same second as this device's edit (the other device's clock
    /// ran ahead): a refused note must settle without anything comparing that stamp.
    func test_Scenario_theLaterWriteWins_onBothSides_andARefusedNoteIsNeverPushedAgain() async throws {
        let rows: [(name: String, here: Write, there: Write, thereOffset: TimeInterval?, arrival: TimeInterval, hereIsLater: Bool)] = [
            ("another device's later edit beats this device's older edit", .edit, .edit, 60, 61, false),
            ("EDGE: the later edit arrived in the same second as this device's edit", .edit, .edit, 60, 0, false),
            ("this device's later edit beats an older edit that reached the server after it", .edit, .edit, -60, 1, true),
            ("EDGE: the same instant — a tie applies the push", .edit, .edit, nil, 1, true),
            ("an older edit loses to a later delete — the note stays deleted", .edit, .delete, 60, 61, false),
            ("a later edit revives a note deleted earlier", .edit, .delete, -60, 1, true),
            ("an older delete loses to a later edit — the note comes back", .delete, .edit, 60, 61, false),
            ("a later delete beats an older edit", .delete, .edit, -60, 1, true),
        ]
        for row in rows {
            device.tearDown()
            device = NotesDevice()
            let (id, server) = await arrangeConflict(here: row.here, there: row.there,
                                                     thereOffset: row.thereOffset, arrival: row.arrival)

            await device.sync(server)

            let winner = row.hereIsLater ? row.here : row.there
            let expected: String? = winner == .delete ? nil
                : (row.hereIsLater ? "This device's edit" : "Another device's edit")
            let local = device.service.getAllAnnotations().first { $0.annotationId == id }
            XCTAssertEqual(local?.noteText, expected, "\(row.name): this device")
            let serverText = await server.noteText(id: id)
            XCTAssertEqual(serverText, expected, "\(row.name): the server")
            let stale = await server.staleServed
            XCTAssertEqual(stale, [row.hereIsLater ? 0 : 1],
                           "\(row.name): the server \(row.hereIsLater ? "applies" : "refuses") this device's push")
            XCTAssertTrue(device.service.dirtyAnnotations().isEmpty, "\(row.name): settled, nothing left dirty")

            let pushes = await server.pushedChunks.count
            await device.sync(server)
            let pushesAfter = await server.pushedChunks.count
            XCTAssertEqual(pushesAfter, pushes, "\(row.name): a second sync pushes nothing")
            XCTAssertEqual(device.service.getAllAnnotations().first { $0.annotationId == id }?.noteText, expected,
                           "\(row.name): and changes nothing here")
        }
    }

    /// Scenario: 300 notes synced before stamped pushes, all edited here at `E`, then each written again
    /// on another device — the odd ones LATER than `E`, the even ones EARLIER than `E` (that
    /// device was offline), and every one of those writes reaching the server after `E`. The
    /// 300 dirty notes go out in two chunks. The first chunk's response is full server state,
    /// so it carries the other device's copy of the 100 notes still waiting for chunk 2 while
    /// they are dirty, and by arrival time every one of those copies looks newer than the edit.
    /// The server decides by edit time instead: a later edit elsewhere refuses the push and
    /// wins; an earlier one loses to the push. Both sides agree, nothing loops.
    func test_Scenario_aNoteWaitingInALaterChunk_isDecidedByEditTime_notByArrivalTime() async throws {
        let server = FakeAnnotationServer(clock: Date())
        let ids = (0..<300).map { device.writeNote($0, text: "Original").annotationId }
        device.service.markAllClean()
        for id in ids { await server.seed(id: id, text: "Original") }
        for id in ids {
            XCTAssertTrue(device.service.updateAnnotation(id: id, noteText: "Edited here", color: nil, tags: []))
        }
        let edits = ids.map { device.note($0)!.updatedAt }
        let (firstEdit, lastEdit) = (edits.min()!, edits.max()!)
        let laterElsewhere = Set(ids.enumerated().filter { $0.offset % 2 == 1 }.map(\.element))
        await server.setClock(lastEdit.addingTimeInterval(61))
        for id in ids {
            let later = laterElsewhere.contains(id)
            await server.seed(id: id, text: later ? "Later elsewhere" : "Earlier elsewhere",
                              clientUpdatedAt: later ? lastEdit.addingTimeInterval(60) : firstEdit.addingTimeInterval(-60))
        }
        await server.setClock(lastEdit.addingTimeInterval(120))

        await device.sync(server)

        let chunks = await server.pushedChunks
        XCTAssertEqual(chunks.map(\.count), [200, 100], "every note is pushed; the server decides each one")
        let secondChunk = Set(chunks.dropFirst().first?.map(\.id) ?? [])
        XCTAssertFalse(secondChunk.isDisjoint(with: laterElsewhere), "precondition: chunk 2 holds notes edited later elsewhere")
        XCTAssertFalse(secondChunk.isSubset(of: laterElsewhere), "precondition: and notes edited earlier elsewhere")
        let stale = await server.staleServed.reduce(0, +)
        XCTAssertEqual(stale, 150, "each note edited later elsewhere is refused once, in whichever chunk it went")
        for id in ids {
            let expected = laterElsewhere.contains(id) ? "Later elsewhere" : "Edited here"
            let chunk = secondChunk.contains(id) ? "chunk 2" : "chunk 1"
            XCTAssertEqual(device.note(id)?.noteText, expected, "\(chunk): this device")
            let serverText = await server.noteText(id: id)
            XCTAssertEqual(serverText, expected, "\(chunk): the server")
        }
        XCTAssertTrue(device.service.dirtyAnnotations().isEmpty, "every note settled")
        await device.sync(server)
        let pushesAfter = await server.pushedChunks.count
        XCTAssertEqual(pushesAfter, 2, "a second sync pushes nothing")
    }

    /// Scenario: the one-time resync heal (the snake_case push regression) re-sends every
    /// note. It must send each with its real edit time: stamping them all "now" would outrank
    /// every newer edit from another device across the whole library. A note another
    /// device edited later keeps that edit, on both sides; a note that never reached the
    /// server — what the heal is for — is still pushed.
    func test_Scenario_theResyncHeal_sendsRealEditTimes_soALaterEditElsewhereSurvives() async {
        let now = Date()
        let rows: [(name: String, onServer: Bool, laterEditElsewhere: Bool, expected: String, stale: Int)] = [
            ("a note another device edited later keeps that edit", true, true, "Another device's edit", 1),
            ("a note that never reached the server is pushed", false, false, "Written here", 0),
        ]
        for row in rows {
            device.tearDown()
            device = NotesDevice()
            let server = FakeAnnotationServer(clock: now.addingTimeInterval(-3600))
            let id = device.writeNote(1, text: "Written here").annotationId
            device.service.markAllClean()   // the broken window marked it clean without it arriving
            device.note(id)!.updatedAt = now.addingTimeInterval(-3600)
            if row.onServer { await server.seed(id: id, text: "Written here") }
            if row.laterEditElsewhere {
                await server.setClock(now.addingTimeInterval(-1799))
                await server.seed(id: id, text: "Another device's edit", clientUpdatedAt: now.addingTimeInterval(-1800))
            }
            await server.setClock(now)

            YourPodsApp.healAnnotationSyncCasingIfNeeded(settings: device.settings, annotationService: device.service)
            await device.sync(server)

            XCTAssertEqual(device.note(id)?.noteText, row.expected, "\(row.name): this device")
            let serverText = await server.noteText(id: id)
            XCTAssertEqual(serverText, row.expected, "\(row.name): the server")
            let stale = await server.staleServed
            XCTAssertEqual(stale, [row.stale], "\(row.name): stale")
            XCTAssertTrue(device.service.dirtyAnnotations().isEmpty, "\(row.name): settled")
            let pushes = await server.pushedChunks.count
            await device.sync(server)
            let pushesAfter = await server.pushedChunks.count
            XCTAssertEqual(pushesAfter, pushes, "\(row.name): a second sync pushes nothing")
        }
    }

    // MARK: - Field merge: an edit here keeps the fields it did not touch

    /// Scenario: the web moved the note's time to 99; this device, not yet synced, then edits the text. The
    /// pull before the push brings the web's time into the note, so the whole-row push carries both changes.
    /// The server replaces the whole row on `/annotations/sync`.
    func test_Scenario_aTextEditHere_afterTheWebMovedTheTime_keepsBoth() async throws {
        let now = Date()
        let server = FakeAnnotationServer(clock: now)
        let id = device.writeNote(10, text: "Original").annotationId
        device.service.markAllClean()
        await server.seed(id: id, text: "Original", timestampSec: 10)
        await server.seed(id: id, text: "Original", clientUpdatedAt: now.addingTimeInterval(-120), timestampSec: 99)
        XCTAssertTrue(device.service.updateAnnotation(id: id, noteText: "This device's edit", color: nil, tags: []))
        let editedAt = try XCTUnwrap(device.note(id)).updatedAt
        await server.setClock(editedAt.addingTimeInterval(120))

        await device.sync(server)

        let serverText = await server.noteText(id: id)
        XCTAssertEqual(serverText, "This device's edit")
        let serverTime = await server.timestampSec(id: id)
        XCTAssertEqual(serverTime, 99, "the web's move survives the push")
        XCTAssertEqual(device.note(id)?.timestampSec, 99)
        XCTAssertEqual(device.note(id)?.noteText, "This device's edit")
        let calls = await server.calls
        XCTAssertEqual(calls, ["pull", "push"], "a partial edit pulls first")
        XCTAssertTrue(device.service.dirtyAnnotations().isEmpty)
    }

    /// Scenario: the web removed the note's clip; this device then changes only the colour. The clip stays removed.
    func test_Scenario_aClipRemovedOnTheWeb_staysRemoved_whenThisDeviceChangesTheColour() async throws {
        let now = Date()
        let server = FakeAnnotationServer(clock: now)
        let id = try XCTUnwrap(device.service.createAnnotation(
            episodeUrl: "https://example.com/ep10.mp3", podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10, noteText: "Note",
            transcriptText: "The quoted line", transcriptStartSec: 40, transcriptEndSec: 60, color: "green"
        )).annotationId
        device.service.markAllClean()
        await server.seed(id: id, text: "Note", timestampSec: 10, clip: (40, 60), color: "green", quote: "The quoted line")
        await server.seed(id: id, text: "Note", clientUpdatedAt: now.addingTimeInterval(-120), timestampSec: 10, color: "green",
                          quote: "The quoted line")
        XCTAssertTrue(device.service.updateAnnotation(id: id, noteText: "Note", color: "blue", tags: []))
        XCTAssertEqual(device.note(id)?.editedFields, [.color])
        let editedAt = try XCTUnwrap(device.note(id)).updatedAt
        await server.setClock(editedAt.addingTimeInterval(120))

        await device.sync(server)

        let serverClip = await server.clip(id: id)
        XCTAssertNil(serverClip, "the clip stays removed")
        let serverColor = await server.color(id: id)
        XCTAssertEqual(serverColor, "blue")
        XCTAssertNil(device.note(id)?.transcriptStartSec)
        XCTAssertNil(device.note(id)?.transcriptEndSec)
        XCTAssertEqual(device.note(id)?.color, "blue")
        let chunks = await server.pushedChunks
        let pushed = try XCTUnwrap(chunks.last?.first)
        XCTAssertNil(pushed.transcriptStartSec, "a cleared clip goes as both ends absent")
        XCTAssertNil(pushed.transcriptEndSec)
        XCTAssertEqual(pushed.transcriptText, "The quoted line", "a removed clip keeps its quote")
    }

    /// Scenario: the web changed the text and the clip; this device changed only the time. The pushed body carries
    /// the web's text and clip with this device's time: `/annotations/sync` replaces the whole row. Asserted on the body the
    /// fake recorded (`pushedChunks`), and on the row the server then stores.
    func test_Scenario_aWebTextAndClipChange_withATimeEditHere_goOutTogether() async throws {
        let now = Date()
        let server = FakeAnnotationServer(clock: now)
        let id = try XCTUnwrap(device.service.createAnnotation(
            episodeUrl: "https://example.com/ep10.mp3", podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10, noteText: "Original", transcriptText: "Old quote")).annotationId
        device.service.markAllClean()
        await server.seed(id: id, text: "Original", timestampSec: 10, quote: "Old quote")
        await server.seed(id: id, text: "Web text", clientUpdatedAt: now.addingTimeInterval(-120), timestampSec: 10, clip: (30, 50),
                          quote: "Web quote")
        XCTAssertTrue(device.service.updateAnnotation(id: id, noteText: "Original", color: nil, tags: [], timestampSec: 77))
        XCTAssertEqual(device.note(id)?.editedFields, [.time])
        let editedAt = try XCTUnwrap(device.note(id)).updatedAt
        await server.setClock(editedAt.addingTimeInterval(120))

        await device.sync(server)

        let chunks = await server.pushedChunks
        let pushed = try XCTUnwrap(chunks.last?.first)
        XCTAssertEqual(pushed.noteText, "Web text", "the pushed body carries the web's text")
        XCTAssertEqual(pushed.transcriptStartSec, 30, "and the web's clip")
        XCTAssertEqual(pushed.transcriptEndSec, 50)
        XCTAssertEqual(pushed.timestampSec, 77, "with this device's time")
        XCTAssertEqual(pushed.transcriptText, "Web quote", "and the server's quote, not this device's older copy")
        let serverText = await server.noteText(id: id)
        XCTAssertEqual(serverText, "Web text")
        let serverClip = await server.clip(id: id)
        XCTAssertEqual(serverClip?.0, 30)
        XCTAssertEqual(serverClip?.1, 50)
        let serverTime = await server.timestampSec(id: id)
        XCTAssertEqual(serverTime, 77)
    }

    /// Scenario, what the merge does not fix: this device's text edit is stamped BEFORE the web's later time
    /// move. The push is refused as stale and the note settles to the server's copy, this device's edit lost, although the
    /// two devices changed different fields. A refused note is never re-sent.
    func test_Scenario_anOlderEditHere_stillLosesToTheWebsLaterChange() async throws {
        let server = FakeAnnotationServer(clock: Date())
        let id = device.writeNote(10, text: "Original").annotationId
        device.service.markAllClean()
        await server.seed(id: id, text: "Original", timestampSec: 10)
        XCTAssertTrue(device.service.updateAnnotation(id: id, noteText: "This device's edit", color: nil, tags: []))
        let editedAt = try XCTUnwrap(device.note(id)).updatedAt
        await server.setClock(editedAt.addingTimeInterval(61))
        await server.seed(id: id, text: "Original", clientUpdatedAt: editedAt.addingTimeInterval(60), timestampSec: 99)
        await server.setClock(editedAt.addingTimeInterval(120))

        await device.sync(server)

        let stale = await server.staleServed
        XCTAssertEqual(stale, [1], "the server refuses the older edit")
        XCTAssertEqual(device.note(id)?.noteText, "Original", "this device ends with the server's copy")
        XCTAssertEqual(device.note(id)?.timestampSec, 99)
        let serverText = await server.noteText(id: id)
        XCTAssertEqual(serverText, "Original")
        XCTAssertTrue(device.service.dirtyAnnotations().isEmpty)
        let pushes = await server.pushedChunks.count
        XCTAssertEqual(pushes, 1, "never re-sent")
    }

    /// A new note (`.all`) and a delete have nothing to merge, so they push without a pull first.
    func test_aNewNoteOrADelete_pushesWithoutAPullFirst() async throws {
        for deleteInstead in [false, true] {
            device.tearDown()
            device = NotesDevice()
            let server = FakeAnnotationServer(clock: Date())
            let id = device.writeNote(1, text: "Note").annotationId
            if deleteInstead {
                // A dirty tombstone that still carries a partial set: only its soft-delete keeps it out of the pre-pull.
                device.service.markAllClean()
                await server.seed(id: id, text: "Note")
                XCTAssertTrue(device.service.updateAnnotation(id: id, noteText: "Edited", color: nil, tags: []))
                XCTAssertTrue(device.service.deleteAnnotation(id: id))
                XCTAssertEqual(device.note(id)?.editedFields, [.text], "precondition: a partial set on the tombstone")
            }
            await server.setClock(Date().addingTimeInterval(120))

            await device.sync(server)

            let calls = await server.calls
            XCTAssertEqual(calls, ["push"], deleteInstead ? "a delete" : "a new note")
        }
    }

    // MARK: - `stale` means pull, not retry

    /// `stale` says the server holds something newer: the push is followed by
    /// `GET /annotations?since=`, and the refused item is not retried. A push the server
    /// applied, whose response was the whole library, needs no pull — as before.
    ///
    /// The edit is a partial one (`[.text]`), so every sync pulls once BEFORE its push (field merge): a refused push
    /// is followed by a second pull and an applied push by none, so the counts are 2 and 1.
    func test_aRefusedPush_isFollowedByAPull_andAnAppliedPushIsNot() async {
        let rows: [(name: String, thereOffset: TimeInterval, pulls: Int)] = [
            ("refused — the other device's edit is later", 60, 2),
            ("applied — this device's edit is later", -60, 1),
        ]
        for row in rows {
            device.tearDown()
            device = NotesDevice()
            let (_, server) = await arrangeConflict(here: .edit, there: .edit, thereOffset: row.thereOffset, arrival: 61)

            await device.sync(server)

            let pulls = await server.sinceSent.count
            XCTAssertEqual(pulls, row.pulls, "\(row.name): pulls")
            let pushes = await server.pushedChunks.count
            XCTAssertEqual(pushes, 1, "\(row.name): the refused item is not retried")
        }
    }
}

// MARK: - Notes-sync test support

/// One device for the notes-sync tests: an in-memory store and a Pro-profile account in
/// its own `UserDefaults` suite, so no verdict or cursor leaks between tests or rows.
@MainActor
final class NotesDevice {
    let container: ModelContainer
    let manager: PodcastManager
    let settings: SettingsManager
    let suiteName: String

    /// The device's own account, and the one `switchToAnotherProAccount(inSuite:)` makes active.
    nonisolated static let profileId = "notes-device"
    nonisolated static let otherProfileId = "notes-device-other"

    var service: AnnotationService { manager.annotationService! }

    init() {
        suiteName = "NotesDevice.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let profile = ServerProfile(
            id: "notes-device", name: "Notes", baseUrl: "https://api.yourpods.app",
            username: "test", deviceId: "test-device",
            profileType: .yourpodsPro, proProfileName: "notes-\(UUID().uuidString)"
        )
        defaults.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
        defaults.set("notes-device", forKey: "activeProfileId")
        settings = SettingsManager.withTestAccounts(defaults: defaults)
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, Annotation.self, configurations: config)
        manager = PodcastManager(modelContext: container.mainContext)
    }

    func tearDown() {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }

    /// Makes another Pro account (its own username) the active profile in `suiteName`'s defaults, the way the profile
    /// picker does, adding its profile to the stored list. Callable from a client's `@Sendable` closure while a request is in
    /// flight.
    nonisolated static func switchToAnotherProAccount(inSuite suiteName: String) {
        guard let defaults = UserDefaults(suiteName: suiteName),
              let data = defaults.data(forKey: "serverProfiles"),
              var profiles = try? JSONDecoder().decode([ServerProfile].self, from: data) else { return }
        let other = ServerProfile(
            id: "notes-device-other", name: "Other", baseUrl: "https://api.yourpods.app",
            username: "other", deviceId: "test-device",
            profileType: .yourpodsPro, proProfileName: "notes-other"
        )
        if !profiles.contains(where: { $0.id == other.id }) {
            profiles.append(other)
            defaults.set(try? JSONEncoder().encode(profiles), forKey: "serverProfiles")
        }
        defaults.set(other.id, forKey: "activeProfileId")
    }

    /// Makes the device's own account (`profileId`) the active profile again, the way the profile picker does after
    /// `switchToAnotherProAccount(inSuite:)`.
    nonisolated static func switchBackToOwnAccount(inSuite suiteName: String) {
        UserDefaults(suiteName: suiteName)?.set(profileId, forKey: "activeProfileId")
    }

    @discardableResult
    func writeNote(_ index: Int, text: String? = nil) -> Annotation {
        service.createAnnotation(
            episodeUrl: "https://example.com/ep\(index).mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: Double(index),
            noteText: text ?? "Note \(index)"
        )!
    }

    func sync(_ client: any SyncClient) async {
        await ProSyncOrchestrator(client: client).syncAnnotations(podcastManager: manager, settingsManager: settings, bindingAtStart: settings.activeProfile?.id)
    }

    /// The stored note, fetched by id. Arrange and read through this, not through the reference
    /// `writeNote` returned: once the service has fetched and saved the same note, that
    /// reference can read stale values (`deleted` among them) and a write through it saves
    /// them back.
    func note(_ id: String) -> Annotation? {
        try? container.mainContext.fetch(FetchDescriptor<Annotation>(
            predicate: #Predicate { $0.annotationId == id })).first
    }
}

/// A notes server that behaves like the real one where these tests need it to:
/// upsert by id; every row stamped from a server clock; full state from the zero cursor on
/// `POST /annotations/sync`; an inclusive `>=` on `GET /annotations?since=`; oldest first; a
/// page cap; `syncedAt` = the newest row delivered at full precision (a clock reading on an
/// empty page); a row's own `updatedAt` in WHOLE seconds, as the server formats it;
/// `hasMore` = a full page. Every request from a free account answers 402. The clock starts
/// on 2026-01-01, before any note a test writes, unless a test moves it.
///
/// The stamped-write rules, as the server's upsert and conditional delete
/// implement them. The item's `updatedAt` is read from the ENCODED request, the way the handler
/// reads it: only an RFC 3339 string counts; a number or a missing key is "no stamp".
/// - No stamp: unconditional, last push wins, and a live push clears a delete.
/// - A stamped live push applies only if the stored client edit time and the stored delete
///   time are both null or not newer. A stamped tombstone applies only if the stored
///   client edit time is null or not newer, and stamps the delete with its own time.
///   A refused item changes nothing and is counted in `stale`, not in `synced`.
/// - The compare is `<=` at microsecond precision, so a tie applies; a stamp is
///   clamped to the server clock + 2 minutes.
/// - A tombstone for an id with no live row changes nothing (`WHERE deleted_at IS NULL`): it
///   counts as `stale` when stamped and `synced` when not.
actor FakeAnnotationServer: SyncClient, AnnotationSyncCapable {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private struct Row {
        let id: String
        /// `nil` = a tombstone (the delta omits a tombstone's body).
        var body: AnnotationBody?
        let episodeUrl: String
        /// Microseconds since 1970: the server's `updated_at` (arrival time, the delta cursor).
        var updatedMicros: Int64
        /// `client_updated_at`. `nil` while only unstamped writes have touched the row.
        var clientMicros: Int64?
        /// `deleted_at`.
        var deletedMicros: Int64?
    }

    private var rows: [String: Row] = [:]
    private var clockMicros: Int64
    private let pageCap: Int
    private var isPro: Bool
    private(set) var pushedChunks: [[SyncAnnotationItem]] = []
    /// Each push's refused-item count, in order (0 where the response omits `stale`).
    private(set) var staleServed: [Int] = []
    /// The `since` of every GET, exactly as the client sent it.
    private(set) var sinceSent: [String?] = []
    /// The `syncedAt` of every GET response, in order.
    private(set) var cursorsServed: [String] = []
    /// Every request in the order it arrived: `"push"` or `"pull"`, a failed pull included.
    private(set) var calls: [String] = []
    private var pullsFail = false

    init(pageCap: Int = 1000, isPro: Bool = true,
         clock: Date = Date(timeIntervalSince1970: 1_767_225_600)) {
        self.pageCap = pageCap
        self.isPro = isPro
        self.clockMicros = Self.micros(clock)
    }

    var requestCount: Int { pushedChunks.count + sinceSent.count }
    var liveNoteCount: Int { rows.values.filter { $0.body != nil }.count }

    func setPro(_ pro: Bool) { isPro = pro }
    func setClock(_ date: Date) { clockMicros = Self.micros(date) }
    /// While on, `GET /annotations` fails with a network error (recorded in `calls`; not a 402).
    func failPulls(_ on: Bool) { pullsFail = on }

    func noteText(id: String) -> String? { rows[id.lowercased()]?.body?.noteText }
    /// The clip range the server holds for the note, `nil` when it holds none (or has no live row).
    func clip(id: String) -> (Double, Double)? {
        guard let body = rows[id.lowercased()]?.body,
              let start = body.transcriptStartSec, let end = body.transcriptEndSec else { return nil }
        return (start, end)
    }
    /// The time the server holds for the note, `nil` when it has no live row.
    func timestampSec(id: String) -> Double? { rows[id.lowercased()]?.body?.timestampSec }
    /// The colour the server holds for the note, `nil` when it holds none (or has no live row).
    func color(id: String) -> String? { rows[id.lowercased()]?.body?.color }
    /// `nil` when the server has no row for the id.
    func isDeleted(id: String) -> Bool? { rows[id.lowercased()].map { $0.body == nil } }

    /// A note another device wrote, arriving now. `clientUpdatedAt` is that device's edit
    /// stamp as stored; `nil` is a write from a client that sends none (every build before
    /// stamped pushes), which leaves the stored stamp as it was.
    func seed(id: String, text: String, clientUpdatedAt: Date? = nil, timestampSec: Double = 0,
              clip: (Double, Double)? = nil, color: String? = nil, quote: String? = nil) {
        let key = id.lowercased()
        upsert(id: id, text: text, timestampSec: timestampSec,
               episodeUrl: "https://example.com/\(id).mp3", podcastUrl: "https://example.com/feed.xml",
               at: tick(), clientMicros: clientUpdatedAt.map(Self.micros) ?? rows[key]?.clientMicros,
               color: color, clip: clip, quote: quote)
    }

    /// A note another device deleted, arriving now, deleted at `at` (its stamp). `nil` is a
    /// delete stamped with the server clock, as the REST delete and an unstamped push both are.
    func seedDelete(id: String, at: Date? = nil) {
        let key = id.lowercased()
        guard let row = rows[key] else { return }
        let now = tick()
        let deletedAt = at.map(Self.micros) ?? now
        rows[key] = Row(id: key, body: nil, episodeUrl: row.episodeUrl, updatedMicros: now,
                        clientMicros: deletedAt, deletedMicros: deletedAt)
    }

    func syncAnnotations(_ items: [SyncAnnotationItem]) async throws -> AnnotationSyncResponse {
        pushedChunks.append(items)
        calls.append("push")
        guard isPro else { throw YourPodsProError.subscriptionRequired(nil) }
        var synced = 0, stale = 0
        for (item, stamp) in zip(items, Self.stampsOnTheWire(items)) {
            let key = item.id.lowercased()
            let now = tick()
            let clamped = stamp.map { min($0, now + 120_000_000) }
            if item.deleted {
                guard let row = rows[key], row.deletedMicros == nil,
                      clamped == nil || row.clientMicros == nil || row.clientMicros! <= clamped! else {
                    if clamped == nil { synced += 1 } else { stale += 1 }
                    continue
                }
                rows[key] = Row(id: key, body: nil, episodeUrl: row.episodeUrl, updatedMicros: now,
                                clientMicros: clamped ?? now, deletedMicros: clamped ?? now)
                synced += 1
            } else if !item.noteText.isEmpty {
                if let row = rows[key], let clamped {
                    let editIsNotNewer = row.clientMicros.map { $0 <= clamped } ?? true
                    let deleteIsNotNewer = row.deletedMicros.map { $0 <= clamped } ?? true
                    guard editIsNotNewer && deleteIsNotNewer else {
                        stale += 1
                        continue
                    }
                }
                upsert(id: item.id, text: item.noteText, timestampSec: item.timestampSec,
                       episodeUrl: item.episodeUrl, podcastUrl: item.podcastUrl,
                       at: now, clientMicros: clamped ?? rows[key]?.clientMicros,
                       color: item.color, clip: item.transcriptStartSec.flatMap { start in item.transcriptEndSec.map { (start, $0) } },
                       pushed: item)
                synced += 1
            }
        }
        staleServed.append(stale)
        let state = page(since: nil)
        return AnnotationSyncResponse(synced: synced, dropped: 0, annotations: state.annotations,
                                      syncedAt: state.syncedAt, hasMore: state.hasMore,
                                      stale: stale > 0 ? stale : nil)
    }

    func pullAnnotations(since: String?) async throws -> AnnotationSyncResponse {
        sinceSent.append(since)
        calls.append("pull")
        if pullsFail { throw URLError(.notConnectedToInternet) }
        guard isPro else { throw YourPodsProError.subscriptionRequired(nil) }
        let response = page(since: since)
        cursorsServed.append(response.syncedAt ?? "")
        return response
    }

    /// `date` exactly as the RFC 3339 millisecond stamp on the wire carries it, for a test
    /// that needs a server-side stamp equal to one the client sent.
    static func asSentOnTheWire(_ date: Date) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: formatter.string(from: date))!
    }

    /// Each item's edit stamp, read from the encoded request as the handler reads it:
    /// `updatedAt` (or `updated_at`) as an RFC 3339 string; anything else is no stamp.
    private static func stampsOnTheWire(_ items: [SyncAnnotationItem]) -> [Int64?] {
        guard let body = try? YourPodsProClient.encodeAnnotationSyncBody(items),
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let wire = json["annotations"] as? [[String: Any]], wire.count == items.count else {
            return items.map { _ in nil }
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let whole = ISO8601DateFormatter()
        whole.formatOptions = [.withInternetDateTime]
        return wire.map { item in
            for key in ["updatedAt", "updated_at"] {
                guard let raw = item[key] as? String,
                      let date = fractional.date(from: raw) ?? whole.date(from: raw) else { continue }
                return micros(date)
            }
            return nil
        }
    }

    private static func micros(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000_000).rounded())
    }

    /// RFC 3339, UTC: full precision (the cursor) or whole seconds (a row's `updatedAt`).
    private static func stamp(_ micros: Int64, fractional: Bool) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let whole = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(micros / 1_000_000)))
        guard fractional else { return whole }
        return String(whole.dropLast()) + String(format: ".%06dZ", Int(micros % 1_000_000))
    }

    private func tick() -> Int64 {
        clockMicros += 1
        return clockMicros
    }

    /// `pushed` is the item a client sent: the server stores its colour, tags, chapter, quote and clip range, and the
    /// delta echoes them back, so a client applying that echo over the note it just pushed sees what it pushed. A
    /// cleared clip arrives with no bounds, which the delta then omits.
    private func upsert(id: String, text: String, timestampSec: Double, episodeUrl: String, podcastUrl: String,
                        at micros: Int64, clientMicros: Int64?, color: String? = nil, clip: (Double, Double)? = nil,
                        quote: String? = nil, pushed: SyncAnnotationItem? = nil) {
        let key = id.lowercased()
        let seconds = Self.stamp(micros, fractional: false)
        let body = AnnotationBody(
            id: key, timestampSec: timestampSec, noteText: text,
            chapterTitle: pushed?.chapterTitle, chapterStartSec: pushed?.chapterStartSec,
            transcriptText: pushed.map { $0.transcriptText } ?? quote,
            transcriptStartSec: clip?.0, transcriptEndSec: clip?.1,
            color: color, tags: pushed?.tags,
            createdAt: seconds, updatedAt: seconds,
            episode: AnnotationEpisodeInfo(episodeUrl: episodeUrl, podcastUrl: podcastUrl)
        )
        rows[key] = Row(id: key, body: body, episodeUrl: episodeUrl, updatedMicros: micros,
                        clientMicros: clientMicros, deletedMicros: nil)
    }

    private func page(since: String?) -> AnnotationSyncResponse {
        let queriedAt = Self.stamp(clockMicros, fractional: true)
        let cursor = since ?? ""
        let delivered = rows.values
            .filter { cursor.isEmpty || Self.stamp($0.updatedMicros, fractional: true) >= cursor }
            .sorted { $0.updatedMicros < $1.updatedMicros }
            .prefix(pageCap)
        let items = delivered.map {
            AnnotationDeltaItem(id: $0.id, deleted: $0.body == nil,
                                updatedAt: Self.stamp($0.updatedMicros, fractional: false),
                                episodeUrl: $0.episodeUrl, annotation: $0.body)
        }
        return AnnotationSyncResponse(synced: nil, dropped: nil, annotations: items,
                                      syncedAt: delivered.last.map { Self.stamp($0.updatedMicros, fractional: true) } ?? queriedAt,
                                      hasMore: delivered.count == pageCap)
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

/// Answers every `GET /annotations?since=` from a script — `respond(callIndex, since)` —
/// and counts the calls. It does not fail on a cancelled task, so a test can reach the
/// loop's own cancellation gate with a response in hand.
actor ScriptedAnnotationPager: SyncClient, AnnotationSyncCapable {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private let respond: @Sendable (Int, String?) -> AnnotationSyncResponse
    private(set) var pullCount = 0

    init(respond: @escaping @Sendable (Int, String?) -> AnnotationSyncResponse) {
        self.respond = respond
    }

    func syncAnnotations(_ items: [SyncAnnotationItem]) async throws -> AnnotationSyncResponse {
        AnnotationSyncResponse(synced: items.count, dropped: 0, annotations: [], syncedAt: nil)
    }

    func pullAnnotations(since: String?) async throws -> AnnotationSyncResponse {
        defer { pullCount += 1 }
        return respond(pullCount, since)
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

/// A notes client scripted per request: `onPush(callIndex)` / `onPull(callIndex)` answer or throw, and run any side effect a test
/// wants while the request is in flight (a profile switch). It counts both kinds of request.
actor SwitchingNotesClient: SyncClient, AnnotationSyncCapable {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }
    private let onPush: @Sendable (Int) throws -> AnnotationSyncResponse
    private let onPull: @Sendable (Int) throws -> AnnotationSyncResponse
    private(set) var pushCount = 0
    private(set) var pullCount = 0

    init(onPush: @escaping @Sendable (Int) throws -> AnnotationSyncResponse,
         onPull: @escaping @Sendable (Int) throws -> AnnotationSyncResponse) {
        self.onPush = onPush
        self.onPull = onPull
    }

    func syncAnnotations(_ items: [SyncAnnotationItem]) async throws -> AnnotationSyncResponse {
        defer { pushCount += 1 }
        return try onPush(pushCount)
    }
    func pullAnnotations(since: String?) async throws -> AnnotationSyncResponse {
        defer { pullCount += 1 }
        return try onPull(pullCount)
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

/// A notes client whose `GET /annotations` answers 402, after running `whileAnswering` (a test's way to change the active
/// profile while the request is in flight).
actor PullAnswers402Client: SyncClient, AnnotationSyncCapable {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }
    private let whileAnswering: @Sendable () -> Void

    init(whileAnswering: @escaping @Sendable () -> Void) { self.whileAnswering = whileAnswering }

    func syncAnnotations(_ items: [SyncAnnotationItem]) async throws -> AnnotationSyncResponse {
        throw YourPodsProError.subscriptionRequired(nil)
    }
    func pullAnnotations(since: String?) async throws -> AnnotationSyncResponse {
        whileAnswering()
        throw YourPodsProError.subscriptionRequired(nil)
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

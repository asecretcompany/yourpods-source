import XCTest
import SwiftData
import Observation
import os
@testable import YourPods

/// The sync contract (since iOS 26.10.1): `POST /annotations/sync` names every note it
/// refused. A note refused for the account's episode limit used to be marked clean like any other, so a heavy note-taker lost
/// notes without a word. It is now kept dirty, its episode is parked so the sync stops pushing it, and Notes says so.
///
/// Three groups. `NotesLimitParking` on its own (isolated defaults). The real client against the server's own
/// `annotations-sync-response.json`. And the real `ProSyncOrchestrator.syncAnnotations`, driven by a fake client that answers
/// each push and pull from a script, for every parking rule: which refusals keep a note dirty, what parks, what
/// releases, and that the push response's full state never releases.
@MainActor
final class NotesLimitParkingTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var settingsManager: SettingsManager!
    private var suite: UserDefaults!
    private var suiteName: String!
    private let profileId = "test-profile-notes-limit-parking"
    private let otherProfileId = "test-profile-notes-limit-parking-other"

    private nonisolated static let podcastUrl = "https://example.com/feed.xml"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        suiteName = "NotesLimitParkingTests-\(UUID().uuidString)"
        suite = UserDefaults(suiteName: suiteName)
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, Annotation.self, configurations: config)
        context = container.mainContext

        let proProfile = ServerProfile(
            id: profileId, name: "Pro Test", baseUrl: "https://api.yourpods.app", username: "test",
            deviceId: "test-device", profileType: .yourpodsPro, proProfileName: "testpro"
        )
        UserDefaults.standard.set(try JSONEncoder().encode([proProfile]), forKey: "serverProfiles")
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")

        // Built after the park key is cleared: the service loads the blob when it is made.
        manager = PodcastManager(modelContext: context)
        settingsManager = SettingsManager.withTestAccounts()
    }

    override func tearDown() async throws {
        suite.removePersistentDomain(forName: suiteName)
        suite = nil
        clearTestDefaults()
        settingsManager = nil
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId", "serverProfiles", SettingsManager.annotationsCursorKey(profileId: profileId),
                    SettingsManager.annotationsCursorKey(profileId: otherProfileId), NotesLimitParking.defaultsKey,
                    "subscriptionUrls_\(profileId)", "subscriptionUrls_\(otherProfileId)"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Helpers

    private var service: AnnotationService { manager.annotationService }
    private var parking: NotesLimitParking { manager.annotationService.limitParking }
    private var parkedNow: Set<String> { parking.parkedEpisodeUrls(profileId: profileId) }

    private nonisolated static func episodeUrl(_ number: Int) -> String { "https://example.com/ep\(number).mp3" }

    @discardableResult
    private func makeNote(_ number: Int, episode: Int) -> Annotation {
        service.createAnnotation(
            episodeUrl: Self.episodeUrl(episode), podcastUrl: Self.podcastUrl,
            timestampSec: Double(number), noteText: "Note \(number)"
        )!
    }

    /// A note that was deleted before it was pushed: a dirty tombstone.
    @discardableResult
    private func makeTombstone(_ number: Int, episode: Int) -> Annotation {
        let note = makeNote(number, episode: episode)
        XCTAssertTrue(service.deleteAnnotation(id: note.annotationId), "precondition: the delete was recorded")
        return note
    }

    /// An answer. `syncedAt` is the server's cursor string, kept verbatim; pass `nil` for an answer without one.
    private nonisolated static func answer(
        synced: Int? = nil, dropped: Int? = nil, annotations: [AnnotationDeltaItem] = [], stale: Int? = nil,
        refused: [AnnotationRefusal]? = nil, hasMore: Bool? = nil, syncedAt: String? = "2026-10-23T00:00:00Z"
    ) -> AnnotationSyncResponse {
        AnnotationSyncResponse(synced: synced, dropped: dropped, annotations: annotations,
                               syncedAt: syncedAt, hasMore: hasMore, stale: stale, refused: refused)
    }

    private nonisolated static func deletedRow(_ id: String, episode: Int) -> AnnotationDeltaItem {
        AnnotationDeltaItem(id: id, deleted: true, updatedAt: "2026-10-23T00:00:00Z", episodeUrl: episodeUrl(episode), annotation: nil)
    }

    private nonisolated static func liveRow(_ id: String, episode: Int) -> AnnotationDeltaItem {
        AnnotationDeltaItem(
            id: id, deleted: false, updatedAt: "2026-10-23T00:00:00Z", episodeUrl: episodeUrl(episode),
            annotation: AnnotationBody(id: id, timestampSec: 1, noteText: "From the server", createdAt: "2026-10-23T00:00:00Z",
                                       updatedAt: "2026-10-23T00:00:00Z",
                                       episode: AnnotationEpisodeInfo(episodeUrl: episodeUrl(episode), podcastUrl: podcastUrl))
        )
    }

    private func sync(_ client: ParkingAnnotationClient) async {
        await ProSyncOrchestrator(client: client).syncAnnotations(podcastManager: manager, settingsManager: settingsManager, bindingAtStart: settingsManager.activeProfile?.id)
    }

    // MARK: - The server's fixture, through the real client

    /// `annotations-sync-response.json` (the server's, vendored byte for byte) served to the real client: the
    /// response decodes with its `refused` list. This is a pin and not a RED: the synthesized `Codable` is the
    /// implementation, so it passes the moment `refused` exists. The mutation check that backs it serves the same body with
    /// the key renamed.
    func test_fixture_decodesRefused() async throws {
        CapturingURLProtocol.reset(responseBody: try ServerFixtures.data("annotations-sync-response"))
        let client: any AnnotationSyncCapable = YourPodsProClient(
            baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(), session: CapturingURLProtocol.session())
        defer { CapturingURLProtocol.reset() }

        let pushed = SyncAnnotationItem(
            id: "a3f1c2d4-5b6e-4f70-8a91-b2c3d4e5f607", episodeUrl: Self.episodeUrl(1), podcastUrl: Self.podcastUrl,
            timestampSec: 1, noteText: "A note", tags: [], deleted: false, updatedAt: Date())
        let response = try await client.syncAnnotations([pushed])

        let sent = try CapturingURLProtocol.sentObject(from: "syncAnnotations")
        XCTAssertEqual((sent["annotations"] as? [[String: Any]])?.count, 1, "precondition: the push reached the wire")
        XCTAssertEqual(CapturingURLProtocol.requests.first?.path, "/api/yourpods/annotations/sync")
        XCTAssertEqual(response.refused, [
            AnnotationRefusal(id: "a3f1c2d4-5b6e-4f70-8a91-b2c3d4e5f607", code: "episode_limit"),
            AnnotationRefusal(id: "0d9e8f7a-6b5c-4d3e-9f2a-1b0c9d8e7f6a", code: "invalid"),
        ])
        XCTAssertEqual(response.synced, 1)
        XCTAssertEqual(response.annotations.count, 1, "the answer's own state is read as before")
    }

    func test_responseWithoutRefused_decodesAsNone() throws {
        let body = Data(#"{"synced":2,"annotations":[],"syncedAt":"2026-10-23T00:00:00Z"}"#.utf8)
        let response = try JSONDecoder().decode(AnnotationSyncResponse.self, from: body)
        XCTAssertNil(response.refused, "absent is none: the key is present only when an item was refused")
        XCTAssertEqual(response.synced, 2)
    }

    // MARK: - NotesLimitParking on its own

    func test_parking_isPerProfile_andPersists() {
        let first = NotesLimitParking(defaults: suite)
        first.park(episodeUrls: [Self.episodeUrl(1), Self.episodeUrl(2)], profileId: profileId)
        first.park(episodeUrls: [Self.episodeUrl(2), Self.episodeUrl(3)], profileId: profileId)
        first.park(episodeUrls: [Self.episodeUrl(9)], profileId: otherProfileId)

        XCTAssertEqual(first.parkedEpisodeUrls(profileId: profileId), [Self.episodeUrl(1), Self.episodeUrl(2), Self.episodeUrl(3)],
                       "parking adds to what is parked")
        XCTAssertEqual(first.parkedEpisodeUrls(profileId: otherProfileId), [Self.episodeUrl(9)])
        XCTAssertEqual(first.parkedEpisodeUrls(profileId: "global"), [])

        let reloaded = NotesLimitParking(defaults: suite)
        XCTAssertEqual(reloaded.parkedEpisodeUrls(profileId: profileId),
                       [Self.episodeUrl(1), Self.episodeUrl(2), Self.episodeUrl(3)], "a relaunch reads the blob")
        XCTAssertEqual(reloaded.parkedEpisodeUrls(profileId: otherProfileId), [Self.episodeUrl(9)])
    }

    /// A cleared blob is removed, never rewritten as an empty value, and one profile's release leaves the others' parks.
    func test_releaseAll_editsTheBlob_andRemovesTheKeyWhenTheLastProfileIsReleased() {
        let parking = NotesLimitParking(defaults: suite)
        parking.park(episodeUrls: [Self.episodeUrl(1)], profileId: profileId)
        parking.park(episodeUrls: [Self.episodeUrl(2)], profileId: otherProfileId)

        parking.releaseAll(profileId: profileId)
        XCTAssertEqual(parking.parkedEpisodeUrls(profileId: profileId), [])
        XCTAssertEqual(parking.parkedEpisodeUrls(profileId: otherProfileId), [Self.episodeUrl(2)],
                       "releasing one profile does not touch another's park")
        XCTAssertNotNil(suite.object(forKey: NotesLimitParking.defaultsKey), "the blob still holds the other profile")
        XCTAssertEqual(NotesLimitParking(defaults: suite).parkedEpisodeUrls(profileId: profileId), [], "the release was persisted")

        parking.releaseAll(profileId: otherProfileId)
        XCTAssertNil(suite.object(forKey: NotesLimitParking.defaultsKey), "with nothing parked the key is removed, not zeroed")
    }

    /// The release that follows a confirmed delete is not scoped to a profile.
    func test_releaseEverything_releasesEveryProfile_andRemovesTheKey() {
        let parking = NotesLimitParking(defaults: suite)
        parking.park(episodeUrls: [Self.episodeUrl(1)], profileId: profileId)
        parking.park(episodeUrls: [Self.episodeUrl(2)], profileId: otherProfileId)

        parking.releaseEverything()

        XCTAssertEqual(parking.parkedEpisodeUrls(profileId: profileId), [])
        XCTAssertEqual(parking.parkedEpisodeUrls(profileId: otherProfileId), [])
        XCTAssertNil(suite.object(forKey: NotesLimitParking.defaultsKey), "removed, not rewritten as an empty value")
        parking.releaseEverything()      // nothing parked: a no-op, not a write
        XCTAssertNil(suite.object(forKey: NotesLimitParking.defaultsKey))
    }

    func test_aBlobThatIsNotTheParkShape_readsAsNothingParked() {
        for blob: Data in [Data("not json".utf8), Data(#"["a"]"#.utf8), Data(#"{"p":"not an array"}"#.utf8)] {
            suite.set(blob, forKey: NotesLimitParking.defaultsKey)
            XCTAssertEqual(NotesLimitParking(defaults: suite).parkedEpisodeUrls(profileId: "p"), [],
                           "a blob this build cannot read must never crash the sync or park anything")
        }
    }

    /// The Notes footer and icon read the parking while they render; they re-render only if the read is tracked.
    func test_parkedEpisodeUrls_isObservable() {
        let parking = NotesLimitParking(defaults: suite)
        let changes = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = parking.parkedEpisodeUrls(profileId: profileId) } onChange: { changes.withLock { $0 += 1 } }
        parking.park(episodeUrls: [Self.episodeUrl(1)], profileId: profileId)
        XCTAssertEqual(changes.withLock { $0 }, 1, "parking an episode invalidates a view that read the parked set")

        withObservationTracking { _ = parking.parkedEpisodeUrls(profileId: profileId) } onChange: { changes.withLock { $0 += 1 } }
        parking.releaseAll(profileId: profileId)
        XCTAssertEqual(changes.withLock { $0 }, 2, "so does releasing it")
    }

    // MARK: - Step 5.1: which refusals leave a note dirty

    func test_responseWithoutRefused_behavesExactlyAsBefore() async {
        let a = makeNote(1, episode: 1), b = makeNote(2, episode: 2)
        let client = ParkingAnnotationClient { _, items in Self.answer(synced: items.count) }

        await sync(client)

        let chunks = await client.pushedChunks
        XCTAssertEqual(chunks.map { $0.count }, [2], "precondition: both notes went out")
        XCTAssertFalse(a.isDirty)
        XCTAssertFalse(b.isDirty)
        XCTAssertEqual(parkedNow, [], "nothing was refused, so nothing is parked")
    }

    func test_episodeLimit_keepsTheNoteDirty_andParksItsEpisode() async {
        let refusedNote = makeNote(1, episode: 1), acceptedNote = makeNote(2, episode: 2)
        let refusedId = refusedNote.annotationId
        let client = ParkingAnnotationClient { _, items in
            Self.answer(synced: items.count - 1, refused: [AnnotationRefusal(id: refusedId, code: "episode_limit")])
        }

        await sync(client)

        let chunks = await client.pushedChunks
        XCTAssertEqual(chunks.map { $0.count }, [2], "precondition: both notes went out in one push")
        XCTAssertTrue(refusedNote.isDirty, "a note refused for the limit is not synced: it stays dirty")
        XCTAssertFalse(acceptedNote.isDirty, "the note the server wrote is settled")
        XCTAssertEqual(parkedNow, [Self.episodeUrl(1)], "its episode is parked")
        XCTAssertEqual(parking.parkedEpisodeUrls(profileId: otherProfileId), [], "the park is the active profile's")
    }

    func test_parkedEpisodesLiveNotes_areNotPushed_untilReleased() async {
        parking.park(episodeUrls: [Self.episodeUrl(1)], profileId: profileId)
        let parkedNote = makeNote(1, episode: 1), otherNote = makeNote(2, episode: 2)
        let client = ParkingAnnotationClient { _, items in Self.answer(synced: items.count) }

        await sync(client)

        var chunks = await client.pushedChunks
        XCTAssertEqual(chunks.map { $0.map(\.id) }, [[otherNote.annotationId]], "the parked episode's live note is left out of the push")
        XCTAssertTrue(parkedNote.isDirty)

        parking.releaseAll(profileId: profileId)
        await sync(client)

        chunks = await client.pushedChunks
        XCTAssertEqual(chunks.map { $0.map(\.id) }, [[otherNote.annotationId], [parkedNote.annotationId]],
                       "released, the note goes out with the next push")
    }

    /// Field merge: a partly edited note on a parked episode is not pushed, so the pull before a push is not made
    /// for it either. Otherwise every sync would cost one `GET` for a note that is never sent.
    func test_aPartialEditOnAParkedEpisode_doesNotPullFirst() async {
        let note = makeNote(1, episode: 1)
        service.markAllClean()
        XCTAssertTrue(service.updateAnnotation(id: note.annotationId, noteText: "Edited", color: nil, tags: []))
        XCTAssertEqual(note.editedFields, [.text], "precondition: a partial edit, which would pull first")
        parking.park(episodeUrls: [Self.episodeUrl(1)], profileId: profileId)
        let client = ParkingAnnotationClient { _, items in Self.answer(synced: items.count) }

        await sync(client)

        let pulls = await client.pullCount
        let chunks = await client.pushedChunks
        // A sync with nothing to push ends with its usual pull; a pull BEFORE the push for the parked note would be a second.
        XCTAssertEqual(pulls, 1, "only the usual pull of a sync with nothing to push, none before it for the parked note")
        XCTAssertEqual(chunks.count, 0)
        XCTAssertTrue(note.isDirty)
    }

    /// A tombstone is never refused for the limit and is how a slot is freed, so a parked episode never holds one back.
    func test_aTombstoneOnAParkedEpisode_stillPushes() async {
        parking.park(episodeUrls: [Self.episodeUrl(1)], profileId: profileId)
        let live = makeNote(1, episode: 1)
        // Read before the sync: a confirmed tombstone is swept from the store, and a swept model cannot be read.
        let tombstoneId = makeTombstone(2, episode: 1).annotationId
        let client = ParkingAnnotationClient { _, items in Self.answer(synced: items.count) }

        await sync(client)

        let chunks = await client.pushedChunks
        XCTAssertEqual(chunks.map { $0.map(\.id) }, [[tombstoneId]], "only the tombstone goes out")
        XCTAssertEqual(chunks.first?.first?.deleted, true)
        XCTAssertTrue(live.isDirty, "the live note on the parked episode stays")
    }

    func test_retry_keepsTheNoteDirty_andResendsItNextSync() async {
        let note = makeNote(1, episode: 1)
        let id = note.annotationId
        let client = ParkingAnnotationClient { _, _ in Self.answer(synced: 0, refused: [AnnotationRefusal(id: id, code: "retry")]) }

        await sync(client)
        XCTAssertTrue(note.isDirty, "a server-side failure writing the note: not synced")
        XCTAssertEqual(parkedNow, [], "a retry is not parked")

        await sync(client)
        let chunks = await client.pushedChunks
        XCTAssertEqual(chunks.map { $0.map(\.id) }, [[id], [id]], "it is resent on the next sync")
    }

    func test_invalid_isSettled_andNotResent() async {
        let note = makeNote(1, episode: 1)
        let id = note.annotationId
        let client = ParkingAnnotationClient { _, _ in Self.answer(synced: 0, refused: [AnnotationRefusal(id: id, code: "invalid")]) }

        await sync(client)
        XCTAssertFalse(note.isDirty, "terminal for that body: settled, as before")
        XCTAssertEqual(parkedNow, [])

        await sync(client)
        let chunks = await client.pushedChunks
        XCTAssertEqual(chunks.count, 1, "the body is not resent unchanged")
    }

    func test_unknownCode_isTreatedAsRetry() async {
        let note = makeNote(1, episode: 1)
        let id = note.annotationId
        let client = ParkingAnnotationClient { _, _ in
            Self.answer(synced: 0, refused: [AnnotationRefusal(id: id, code: "a_code_from_a_later_server")])
        }

        await sync(client)
        XCTAssertTrue(note.isDirty, "a code this build does not know is not read as written")
        XCTAssertEqual(parkedNow, [], "and not read as the limit either")

        await sync(client)
        let chunks = await client.pushedChunks
        XCTAssertEqual(chunks.count, 2, "it is resent")
    }

    /// The server names a well-formed id in lowercase; a malformed one as it was sent. The local id is lowercase, so the match
    /// is on the lowercased spelling.
    func test_aRefusalIsMatchedOnTheLowercasedId() async {
        let note = makeNote(1, episode: 1)
        let shouted = note.annotationId.uppercased()
        let client = ParkingAnnotationClient { _, _ in Self.answer(synced: 0, refused: [AnnotationRefusal(id: shouted, code: "episode_limit")]) }

        await sync(client)

        XCTAssertTrue(note.isDirty)
        XCTAssertEqual(parkedNow, [Self.episodeUrl(1)])
    }

    // MARK: - Step 5.1 and the answer's other fields

    /// `stale` and `dropped` items are not named in `refused`: the old rules for them stand, and nothing is parked.
    func test_staleAndDroppedItems_areNotReadFromRefused() async {
        // Stale: the answer counts it and carries no refused list. Both notes settle to the server's copy, as before.
        let a = makeNote(1, episode: 1), b = makeNote(2, episode: 2)
        let staleClient = ParkingAnnotationClient { _, items in Self.answer(synced: items.count - 1, stale: 1) }
        await sync(staleClient)
        XCTAssertFalse(a.isDirty)
        XCTAssertFalse(b.isDirty, "a stale push is settled by adopting the server's copy, not kept dirty")
        XCTAssertEqual(parkedNow, [])

        // Dropped: the chunk is left dirty for the next sync; nothing in it is parked or cleaned.
        let c = makeNote(3, episode: 3), d = makeNote(4, episode: 4)
        let droppedClient = ParkingAnnotationClient { _, items in Self.answer(synced: items.count - 2, dropped: 2) }
        await sync(droppedClient)
        XCTAssertTrue(c.isDirty)
        XCTAssertTrue(d.isDirty)
        XCTAssertEqual(parkedNow, [])

        // A refusal for an id this push did not carry names no episode of ours: nothing is parked.
        let e = makeNote(5, episode: 5)
        let strayClient = ParkingAnnotationClient { _, items in
            Self.answer(synced: items.count, refused: [AnnotationRefusal(id: "11111111-1111-1111-1111-111111111111", code: "episode_limit")])
        }
        await sync(strayClient)
        XCTAssertFalse(e.isDirty, "the pushed note was not named, so it is settled")
        XCTAssertEqual(parkedNow, [])
    }

    func test_dropped_leavesTheWholeChunkDirty_andStillParks() async {
        let refusedNote = makeNote(1, episode: 1), other = makeNote(2, episode: 2)
        let tombstone = makeTombstone(3, episode: 9)
        let refusedId = refusedNote.annotationId
        let client = ParkingAnnotationClient { _, _ in
            Self.answer(synced: 0, dropped: 1, refused: [AnnotationRefusal(id: refusedId, code: "episode_limit")])
        }

        await sync(client)

        XCTAssertTrue(refusedNote.isDirty)
        XCTAssertTrue(other.isDirty, "the dropped branch leaves the whole chunk dirty")
        XCTAssertTrue(tombstone.isDirty, "the tombstone too: the cap dropped it, so the server did not confirm it")
        XCTAssertEqual(parkedNow, [Self.episodeUrl(1)], "step 2 still applies, and the unconfirmed tombstone releases nothing")
    }

    /// The server's `…NewerThanTheDeleteIsLimited` case: an edit made after another device deleted the episode's last note
    /// revives it, needs a slot, and is refused, while the answer's own state carries that delete as a tombstone. The refusal
    /// is not reconciled against the answer's list: the dirty note is the user's, and the tombstone does not reach it.
    func test_aLaterEditRefusedForTheLimit_survivesTheTombstoneInTheSameAnswer() async {
        let edit = makeNote(1, episode: 1)
        let id = edit.annotationId
        let client = ParkingAnnotationClient { _, _ in
            Self.answer(synced: 0, annotations: [Self.deletedRow(id, episode: 1)],
                        refused: [AnnotationRefusal(id: id, code: "episode_limit")])
        }

        await sync(client)

        XCTAssertFalse(edit.isSoftDeleted, "the answer's tombstone does not delete the note the server refused")
        XCTAssertTrue(edit.isDirty)
        XCTAssertEqual(parkedNow, [Self.episodeUrl(1)])
    }

    // MARK: - Step 5.3: release

    func test_aConfirmedPushedTombstone_releasesTheParkedEpisodes() async {
        parking.park(episodeUrls: [Self.episodeUrl(1), Self.episodeUrl(3)], profileId: profileId)
        parking.park(episodeUrls: [Self.episodeUrl(7)], profileId: otherProfileId)
        makeTombstone(1, episode: 9)
        let client = ParkingAnnotationClient { _, items in Self.answer(synced: items.count) }

        await sync(client)

        let chunks = await client.pushedChunks
        XCTAssertEqual(chunks.map { $0.count }, [1], "precondition: the tombstone was pushed")
        XCTAssertEqual(parkedNow, [], "a delete the server confirmed may have freed a slot: every parked episode is tried again")
        XCTAssertEqual(parking.parkedEpisodeUrls(profileId: otherProfileId), [],
                       "and the limit is the ACCOUNT's, with notes shared by every local profile: another profile's park is released too")
    }

    func test_aTombstoneTheServerRefused_doesNotRelease() async {
        parking.park(episodeUrls: [Self.episodeUrl(1)], profileId: profileId)
        let tombstone = makeTombstone(1, episode: 9)
        let id = tombstone.annotationId
        let client = ParkingAnnotationClient { _, _ in Self.answer(synced: 0, refused: [AnnotationRefusal(id: id, code: "retry")]) }

        await sync(client)

        XCTAssertTrue(tombstone.isDirty, "an unconfirmed delete stays to be resent")
        XCTAssertEqual(parkedNow, [Self.episodeUrl(1)], "and frees nothing")
    }

    func test_aDeletedRowInAPulledDeltaPage_releasesTheParkedEpisodes() async {
        parking.park(episodeUrls: [Self.episodeUrl(1)], profileId: profileId)
        let waiting = makeNote(1, episode: 1)
        // Each page carries its own cursor: a page whose cursor did not move is the boundary row served again, which is not news.
        let client = ParkingAnnotationClient(
            onPush: { _, items in Self.answer(synced: items.count) },
            onPull: { index in
                // The first pull brings only a live row; the second brings a delete.
                index == 0 ? Self.answer(annotations: [Self.liveRow("22222222-2222-2222-2222-222222222222", episode: 5)],
                                         syncedAt: "2026-10-23T00:00:01.000001Z")
                           : Self.answer(annotations: [Self.deletedRow("33333333-3333-3333-3333-333333333333", episode: 6)],
                                         syncedAt: "2026-10-23T00:00:02.000002Z")
            })

        await sync(client)
        var pulls = await client.pullCount
        XCTAssertEqual(pulls, 1, "precondition: the sync pulled")
        XCTAssertEqual(parkedNow, [Self.episodeUrl(1)], "a page of live rows frees no slot")

        await sync(client)
        pulls = await client.pullCount
        let chunks = await client.pushedChunks
        XCTAssertEqual(pulls, 2, "precondition: it pulled the page with the delete")
        XCTAssertEqual(chunks.count, 0, "nothing was pushed: the parked note was left out and nothing else was dirty")
        XCTAssertEqual(parkedNow, [], "a delete from another device may have freed a slot")
        XCTAssertTrue(waiting.isDirty)
    }

    /// `GET /annotations?since=` is inclusive (`updated_at >= since`) and the answer's cursor sits on the newest row it
    /// returned, so that row, a tombstone when the last write was a delete, is served again on every pull until a newer write
    /// moves the cursor. Releasing on it each time would send the parked notes, have them refused and parked again, every
    /// other sync. A page releases only when its cursor moved: the two strings are the server's, compared verbatim.
    func test_aReservedBoundaryTombstone_releasesOnlyOnce() async {
        parking.park(episodeUrls: [Self.episodeUrl(1)], profileId: profileId)
        makeNote(1, episode: 1)
        let sameCursor = "2026-10-23T00:00:07.123456Z"
        let client = ParkingAnnotationClient(
            onPush: { _, items in Self.answer(synced: items.count) },
            onPull: { _ in
                Self.answer(annotations: [Self.deletedRow("55555555-5555-5555-5555-555555555555", episode: 6)], syncedAt: sameCursor)
            })

        await sync(client)
        var pulls = await client.pullCount
        XCTAssertEqual(pulls, 1, "precondition: the first sync pulled the tombstone")
        XCTAssertEqual(parkedNow, [], "the first pull has no cursor to compare with: a full pull is news, so the park is released")

        // The released note was sent, refused and parked again; then the same boundary row is served once more.
        parking.park(episodeUrls: [Self.episodeUrl(1)], profileId: profileId)
        XCTAssertEqual(settingsManager.annotationsSyncedAt(profileId: profileId), sameCursor, "precondition: the cursor the second pull sends")
        await sync(client)

        pulls = await client.pullCount
        let chunks = await client.pushedChunks
        XCTAssertEqual(pulls, 2, "precondition: the second sync pulled the same page")
        XCTAssertEqual(chunks.count, 0, "nothing was pushed: the parked note was left out")
        XCTAssertEqual(parkedNow, [Self.episodeUrl(1)], "the same tombstone behind the same cursor is not news: the park holds")
    }

    /// A page fetched with no cursor stored is a full pull and counts as news even when the answer carries no cursor either.
    func test_aFullPullPageWithNoCursor_countsAsNews() async {
        parking.park(episodeUrls: [Self.episodeUrl(1)], profileId: profileId)
        XCTAssertNil(settingsManager.annotationsSyncedAt(profileId: profileId), "precondition: no cursor is stored")
        let client = ParkingAnnotationClient(
            onPush: { _, items in Self.answer(synced: items.count) },
            onPull: { _ in Self.answer(annotations: [Self.deletedRow("66666666-6666-6666-6666-666666666666", episode: 6)], syncedAt: nil) })

        await sync(client)

        let pulls = await client.pullCount
        XCTAssertEqual(pulls, 1, "precondition: the sync pulled")
        XCTAssertEqual(parkedNow, [], "a full pull is news")
    }

    /// The pull-side twin of `test_aConfirmedPushedTombstone_releasesTheParkedEpisodes`. This reverses an earlier "only
    /// the active profile" rule: the server's limit is per account (it has no profile),
    /// the notes are device-global, and a second local profile on the same account would otherwise never
    /// see this delete. Over-releasing costs at most one refused push for a profile on another account.
    func test_aPulledNewsTombstone_releasesEveryProfilesPark() async {
        parking.park(episodeUrls: [Self.episodeUrl(1)], profileId: profileId)
        parking.park(episodeUrls: [Self.episodeUrl(2)], profileId: otherProfileId)
        let client = ParkingAnnotationClient(
            onPush: { _, items in Self.answer(synced: items.count) },
            onPull: { _ in
                Self.answer(annotations: [Self.deletedRow("77777777-7777-7777-7777-777777777777", episode: 6)],
                            syncedAt: "2026-10-23T00:00:09.000009Z")
            })

        await sync(client)

        let pulls = await client.pullCount
        XCTAssertEqual(pulls, 1, "precondition: the sync pulled")
        XCTAssertEqual(parkedNow, [], "the active profile's park is released")
        XCTAssertEqual(parking.parkedEpisodeUrls(profileId: otherProfileId), [], "and so is every other profile's: the limit is per account")
        XCTAssertNil(UserDefaults.standard.object(forKey: NotesLimitParking.defaultsKey), "with nothing parked the blob is removed")
    }

    /// The push response is the server's capped full state from the zero cursor, so it carries old tombstones on every push.
    /// Releasing on those would send every parked note on every sync.
    func test_thePushResponsesFullState_neverReleases() async {
        parking.park(episodeUrls: [Self.episodeUrl(1)], profileId: profileId)
        makeNote(2, episode: 2)
        let client = ParkingAnnotationClient { _, items in
            Self.answer(synced: items.count, annotations: [Self.deletedRow("44444444-4444-4444-4444-444444444444", episode: 8)])
        }

        await sync(client)

        let chunks = await client.pushedChunks
        XCTAssertEqual(chunks.count, 1, "precondition: a push happened and its answer carried a tombstone")
        XCTAssertEqual(parkedNow, [Self.episodeUrl(1)], "the answer's full state is not a delete this device made or was told of")
    }

    func test_aRefusedAgainNote_isParkedAgain() async {
        let note = makeNote(1, episode: 1)
        let id = note.annotationId
        let client = ParkingAnnotationClient { _, _ in Self.answer(synced: 0, refused: [AnnotationRefusal(id: id, code: "episode_limit")]) }

        await sync(client)
        XCTAssertEqual(parkedNow, [Self.episodeUrl(1)], "precondition: parked by the first refusal")
        parking.releaseAll(profileId: profileId)

        await sync(client)

        let chunks = await client.pushedChunks
        XCTAssertEqual(chunks.count, 2, "released, it went out again")
        XCTAssertEqual(parkedNow, [Self.episodeUrl(1)], "and refused again, it is parked again")
        XCTAssertTrue(note.isDirty)
    }

    /// Items are applied in request order, so a slot freed by a tombstone counts only for the items after it. A
    /// note refused in a push that also freed a slot would fit now, so it is sent again on the next push, not parked.
    func test_aNoteRefusedInThePushThatFreedASlot_isResentOnTheNextPush() async {
        let note = makeNote(1, episode: 1)
        makeTombstone(2, episode: 9)
        let id = note.annotationId
        let client = ParkingAnnotationClient { _, items in
            Self.answer(synced: items.count - 1, refused: [AnnotationRefusal(id: id, code: "episode_limit")])
        }

        await sync(client)

        var chunks = await client.pushedChunks
        XCTAssertEqual(chunks.map { $0.count }, [2], "precondition: the note and the tombstone went out together")
        XCTAssertTrue(note.isDirty)
        XCTAssertEqual(parkedNow, [], "the release comes after the park, so the freed slot is tried at once")

        await sync(client)
        chunks = await client.pushedChunks
        XCTAssertEqual(chunks.map { $0.map(\.id) }, [chunks[0].map(\.id), [id]], "the next push carries the refused note again")
    }

    // MARK: - What VoiceOver hears on a note row

    /// The note row is a `Button` with its own accessibility label, and a label set on a button replaces what its children
    /// say: the icon's "Not synced" and "Not synced: notes limit reached" were never spoken. The state is the Button's
    /// value instead, and the note's colour is read first. A UI test is the only thing that can hear the row, so
    /// this pins the producer and, in the next test, that the row uses it.
    func test_theNoteRowValue_namesTheSyncState() {
        let rows: [(color: String, dirty: Bool, parked: Bool, spoken: String)] = [
            ("", false, false, ""),
            ("", false, true, ""),
            ("", true, false, "Not synced"),
            ("", true, true, "Not synced: notes limit reached"),
            ("Blue", false, false, "Blue"),
            ("Blue", true, false, "Blue, Not synced"),
            ("Blue", true, true, "Blue, Not synced: notes limit reached"),
            ("Yellow", false, false, "Yellow"),
            ("Yellow", true, false, "Yellow, Not synced"),
        ]
        for row in rows {
            XCTAssertEqual(NotesRowAccessibility.value(colorName: row.color, isDirty: row.dirty, isLimitParked: row.parked), row.spoken,
                           "colour \(row.color.isEmpty ? "none" : row.color), dirty \(row.dirty), parked \(row.parked)")
        }
    }

    func test_theNoteRowButton_carriesTheSyncStateAsItsAccessibilityValue() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()   // …/YourPodsTests
        root.deleteLastPathComponent()   // repo root
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/NotesView.swift"), encoding: .utf8)
        let compact = source.filter { !$0.isWhitespace }
        let wiring = ".accessibilityValue(NotesRowAccessibility.value(colorName:spokenColorName(of:annotation),"
            + "isDirty:annotation.isDirty,isLimitParked:isLimitParked))"
        XCTAssertEqual(compact.components(separatedBy: wiring).count - 1, 1, "the row's Button must speak its sync state through the value")
        XCTAssertFalse(compact.contains(".accessibilityValue(colorName(of:annotation))"),
                       "a second value on the same Button would replace the sync state")
    }

    // MARK: - Profile cleanup

    func test_parking_isClearedWithTheProfile() {
        parking.park(episodeUrls: [Self.episodeUrl(1)], profileId: profileId)
        parking.park(episodeUrls: [Self.episodeUrl(2)], profileId: otherProfileId)

        manager.clearProfileData(profileId: profileId)

        XCTAssertEqual(parking.parkedEpisodeUrls(profileId: profileId), [], "the removed profile's park goes with it")
        XCTAssertEqual(parking.parkedEpisodeUrls(profileId: otherProfileId), [Self.episodeUrl(2)], "another profile's park stays")
        XCTAssertNotNil(UserDefaults.standard.object(forKey: NotesLimitParking.defaultsKey), "the blob is edited, not deleted for every profile")

        manager.clearProfileData(profileId: otherProfileId)
        XCTAssertNil(UserDefaults.standard.object(forKey: NotesLimitParking.defaultsKey), "the last release removes the key")
    }
}

/// Answers each `POST /annotations/sync` and `GET /annotations?since=` from a script and records them. Both closures get the
/// call's index, so a test can answer the first push one way and the second another.
actor ParkingAnnotationClient: SyncClient, AnnotationSyncCapable {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private(set) var pushedChunks: [[SyncAnnotationItem]] = []
    private(set) var pullCount = 0
    private let onPush: @Sendable (Int, [SyncAnnotationItem]) -> AnnotationSyncResponse
    private let onPull: @Sendable (Int) -> AnnotationSyncResponse

    init(
        onPush: @escaping @Sendable (Int, [SyncAnnotationItem]) -> AnnotationSyncResponse,
        onPull: @escaping @Sendable (Int) -> AnnotationSyncResponse = { _ in
            AnnotationSyncResponse(synced: nil, dropped: nil, annotations: [], syncedAt: nil)
        }
    ) {
        self.onPush = onPush
        self.onPull = onPull
    }

    func syncAnnotations(_ items: [SyncAnnotationItem]) async throws -> AnnotationSyncResponse {
        let index = pushedChunks.count
        pushedChunks.append(items)
        return onPush(index, items)
    }

    func pullAnnotations(since: String?) async throws -> AnnotationSyncResponse {
        defer { pullCount += 1 }
        return onPull(pullCount)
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

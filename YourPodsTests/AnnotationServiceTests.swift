import XCTest
import SwiftData
@testable import YourPods

/// Tests for `AnnotationService` — CRUD, tag normalization, dirty tracking,
/// delta apply with nested episode flattening, and tombstone management.
@MainActor
final class AnnotationServiceTests: XCTestCase {

    private var modelContainer: ModelContainer!
    private var modelContext: ModelContext!
    private var service: AnnotationService!

    override func setUp() async throws {
        try await super.setUp()
        let schema = Schema([Annotation.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        modelContainer = try! ModelContainer(for: schema, configurations: [config])
        modelContext = modelContainer.mainContext
        service = AnnotationService(modelContext: modelContext)
    }

    override func tearDown() async throws {
        modelContainer = nil
        modelContext = nil
        service = nil
        try await super.tearDown()
    }

    // MARK: - Create

    @MainActor
    func test_createAnnotation_insertsWithDirtyFlag() throws {
        let annotation = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/episode.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 125.5,
            noteText: "Great point about testing"
        ), "createAnnotation returns nil only when the save was skipped or failed")

        XCTAssertFalse(annotation.annotationId.isEmpty)
        XCTAssertEqual(annotation.episodeUrl, "https://example.com/episode.mp3")
        XCTAssertEqual(annotation.noteText, "Great point about testing")
        XCTAssertEqual(annotation.timestampSec, 125.5)
        XCTAssertTrue(annotation.isDirty, "New annotations must be marked dirty for sync")
        XCTAssertFalse(annotation.isSoftDeleted)
        XCTAssertNil(annotation.syncedAt)
    }

    @MainActor
    func test_createAnnotation_withOptionalFields() throws {
        let annotation = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/episode.mp3",
            podcastUrl: "https://example.com/feed.xml",
            episodeGuid: "guid-123",
            timestampSec: 60,
            noteText: "Note with extras",
            chapterTitle: "Chapter 2",
            chapterStartSec: 55,
            transcriptText: "The speaker said something interesting",
            transcriptStartSec: 58,
            transcriptEndSec: 65,
            color: "blue",
            tags: ["idea", "Research"],
            podcastTitle: "Test Podcast",
            episodeTitle: "Episode 1"
        ))

        XCTAssertEqual(annotation.chapterTitle, "Chapter 2")
        XCTAssertEqual(annotation.chapterStartSec, 55)
        XCTAssertEqual(annotation.transcriptText, "The speaker said something interesting")
        XCTAssertEqual(annotation.color, "blue")
        XCTAssertEqual(annotation.tags, ["idea", "research"], "Tags must be normalized to lowercase")
        XCTAssertEqual(annotation.podcastTitle, "Test Podcast")
        XCTAssertEqual(annotation.episodeTitle, "Episode 1")
    }

    // MARK: - Update

    @MainActor
    func test_updateAnnotation_changesEditableFields() throws {
        let annotation = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "Original note",
            color: "blue",
            tags: ["idea"]
        ))
        // Clear dirty flag to verify update re-dirties
        annotation.isDirty = false

        XCTAssertTrue(service.updateAnnotation(
            id: annotation.annotationId,
            noteText: "Updated note",
            color: "green",
            tags: ["research", "highlight"]
        ), "A committed update reports success")

        XCTAssertEqual(annotation.noteText, "Updated note")
        XCTAssertEqual(annotation.color, "green")
        XCTAssertEqual(annotation.tags, ["research", "highlight"])
        XCTAssertTrue(annotation.isDirty, "Update must re-dirty for sync")
    }

    /// A note stored the way the editor finds it: clean, with a clip, a chapter and a quote, written in the past.
    @MainActor
    private func makeClippedNote() throws -> Annotation {
        let note = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3", podcastUrl: "https://example.com/feed.xml",
            timestampSec: 125, noteText: "Original note",
            chapterTitle: "Chapter 2", chapterStartSec: 100,
            transcriptText: "The quoted line", transcriptStartSec: 120, transcriptEndSec: 140
        ))
        note.isDirty = false
        note.updatedAt = Date(timeIntervalSinceNow: -3_600)
        return note
    }

    /// Web `noteEditChanges` and the sync contract: a moved time and a set or cleared clip are stored and sent on the
    /// next push; a cleared or moved clip keeps its quote, and a moved time keeps its chapter.
    @MainActor
    func test_updateAnnotation_timeAndClip_table() throws {
        let rows: [(name: String, text: String, time: Double?, clip: NoteClipEdit,
                    expectTime: Double, expectClip: (Double, Double)?)] = [
            ("move to 200", "Original note", 200, .unchanged, 200, (120, 140)),
            ("set 190–215", "Original note", nil, .set(startSec: 190, endSec: 215), 125, (190, 215)),
            ("cleared", "Original note", nil, .cleared, 125, nil),
            ("time and clip together", "Original note", 200, .set(startSec: 190, endSec: 215), 200, (190, 215)),
            ("a new text only", "New text", nil, .unchanged, 125, (120, 140)),
        ]
        for row in rows {
            let note = try makeClippedNote()
            let before = note.updatedAt
            XCTAssertTrue(service.updateAnnotation(id: note.annotationId, noteText: row.text, color: nil, tags: [],
                                                   timestampSec: row.time, clip: row.clip), row.name)
            XCTAssertEqual(note.noteText, row.text, "\(row.name): text")
            XCTAssertEqual(note.timestampSec, row.expectTime, "\(row.name): time")
            XCTAssertEqual(note.transcriptStartSec, row.expectClip?.0, "\(row.name): clip start")
            XCTAssertEqual(note.transcriptEndSec, row.expectClip?.1, "\(row.name): clip end")
            XCTAssertEqual(note.transcriptText, "The quoted line", "\(row.name): the quote stays")
            XCTAssertEqual(note.chapterTitle, "Chapter 2", "\(row.name): the chapter stays")
            XCTAssertEqual(note.chapterStartSec, 100, "\(row.name): the chapter stays")
            XCTAssertTrue(note.isDirty, "\(row.name): re-dirtied for sync")
            XCTAssertGreaterThan(note.updatedAt, before, "\(row.name): the edit time moves, so the push carries its own stamp")
        }
    }

    /// A note stored with a zero-length clip (a transcript line with no duration, or a web save) opens, is edited
    /// in its text only, and saves with the clip exactly as stored. Setting a new invalid clip on it is still refused.
    @MainActor
    func test_editingOnlyTheText_ofANoteWithADegenerateClip_leavesTheClipAsStored() throws {
        let note = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3", podcastUrl: "https://example.com/feed.xml",
            timestampSec: 5, noteText: "Original note",
            transcriptText: "A line with no length", transcriptStartSec: 0, transcriptEndSec: 0
        ))
        note.isDirty = false
        let original = NoteEditDraft(timestampSec: note.timestampSec, transcriptStartSec: note.transcriptStartSec,
                                     transcriptEndSec: note.transcriptEndSec, durationSec: nil)

        let untouched = original.changes(from: original)
        XCTAssertTrue(original.canSave(against: original), "Save is not blocked by a clip nobody touched")
        XCTAssertNil(untouched.timestampSec)
        XCTAssertEqual(untouched.clip, .unchanged)
        XCTAssertTrue(service.updateAnnotation(id: note.annotationId, noteText: "New text", color: nil, tags: [],
                                               timestampSec: untouched.timestampSec, clip: untouched.clip))
        XCTAssertEqual(note.noteText, "New text")
        XCTAssertEqual(note.transcriptStartSec, 0, "the clip is left as stored")
        XCTAssertEqual(note.transcriptEndSec, 0)
        XCTAssertEqual(note.transcriptText, "A line with no length")
        XCTAssertTrue(note.isDirty)

        var invalid = original
        invalid.clipStartSec = 5
        let moved = invalid.changes(from: original)
        XCTAssertFalse(invalid.canSave(against: original), "a newly set invalid clip is still refused by the editor")
        XCTAssertFalse(service.updateAnnotation(id: note.annotationId, noteText: "Newer", color: nil, tags: [],
                                                timestampSec: moved.timestampSec, clip: moved.clip),
                       "and by the service")
        XCTAssertEqual(note.noteText, "New text")
        XCTAssertEqual(note.transcriptStartSec, 0)
    }

    @MainActor
    func test_updateAnnotation_refusesAnInvalidTimeOrClip_andWritesNothing() throws {
        let rows: [(name: String, text: String, time: Double?, clip: NoteClipEdit)] = [
            ("negative time", "New text", -1, .unchanged),
            ("nan time", "New text", .nan, .unchanged),
            ("infinite time", "New text", .infinity, .unchanged),
            ("empty range", "New text", nil, .set(startSec: 10, endSec: 10)),
            ("backwards range", "New text", nil, .set(startSec: 10, endSec: 9)),
            ("negative start", "New text", nil, .set(startSec: -1, endSec: 5)),
            ("nan start", "New text", nil, .set(startSec: .nan, endSec: 5)),
            ("infinite end", "New text", nil, .set(startSec: 5, endSec: .infinity)),
            ("a valid clip beside an invalid time", "New text", -1, .set(startSec: 190, endSec: 215)),
        ]
        for row in rows {
            let note = try makeClippedNote()
            let before = note.updatedAt
            XCTAssertFalse(service.updateAnnotation(id: note.annotationId, noteText: row.text, color: "red", tags: ["x"],
                                                    timestampSec: row.time, clip: row.clip), row.name)
            XCTAssertEqual(note.noteText, "Original note", "\(row.name): nothing written")
            XCTAssertNil(note.color, "\(row.name): nothing written")
            XCTAssertEqual(note.tags, [], "\(row.name): nothing written")
            XCTAssertEqual(note.timestampSec, 125, "\(row.name)")
            XCTAssertEqual(note.transcriptStartSec, 120, "\(row.name)")
            XCTAssertEqual(note.transcriptEndSec, 140, "\(row.name)")
            XCTAssertEqual(note.updatedAt, before, "\(row.name)")
            XCTAssertFalse(note.isDirty, "\(row.name): not dirty")
        }
    }

    @MainActor
    func test_updateAnnotation_nonexistentId_reportsFailure() {
        XCTAssertFalse(service.updateAnnotation(id: "nonexistent", noteText: "x", color: nil, tags: []),
                       "Nothing was written, so the editor must not be told the edit landed")
    }

    // MARK: - Delete

    @MainActor
    func test_deleteAnnotation_softDeletes() {
        let _ = service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "To be deleted"
        )
        
        // Fetch via query to get a reliable annotationId
        let beforeDelete = service.getAnnotationsForEpisode(episodeUrl: "https://example.com/ep.mp3")
        XCTAssertEqual(beforeDelete.count, 1, "Should have 1 annotation before delete")
        let aid = beforeDelete.first!.annotationId

        XCTAssertTrue(service.deleteAnnotation(id: aid), "A committed soft-delete reports success")

        // After delete, it should be excluded from non-deleted queries
        let afterDelete = service.getAnnotationsForEpisode(episodeUrl: "https://example.com/ep.mp3")
        XCTAssertEqual(afterDelete.count, 0, "Soft-deleted annotation should be excluded from queries")
        
        // Verify the annotation exists as a tombstone (deleted=true) via predicate
        let tombstonePredicate = #Predicate<Annotation> { $0.isSoftDeleted }
        let tombstoneDescriptor = FetchDescriptor<Annotation>(predicate: tombstonePredicate)
        let tombstones = try! modelContext.fetch(tombstoneDescriptor)
        XCTAssertEqual(tombstones.count, 1, "Should have exactly one tombstone")
        
        // Verify it's also dirty for sync push
        let dirtyPredicate = #Predicate<Annotation> { $0.isDirty }
        let dirtyDescriptor = FetchDescriptor<Annotation>(predicate: dirtyPredicate)
        let dirtyAnnotations = try! modelContext.fetch(dirtyDescriptor)
        XCTAssertEqual(dirtyAnnotations.count, 1, "Tombstone must be dirty for sync push")
    }

    @MainActor
    func test_deleteAnnotation_excludedFromQueries() throws {
        let _ = service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "Will be deleted"
        )
        let kept = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 20,
            noteText: "Will be kept"
        ))

        let all = service.getAnnotationsForEpisode(episodeUrl: "https://example.com/ep.mp3")
        XCTAssertTrue(service.deleteAnnotation(id: all.first!.annotationId))

        let remaining = service.getAnnotationsForEpisode(episodeUrl: "https://example.com/ep.mp3")
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining.first?.annotationId, kept.annotationId)
    }

    // MARK: - Queries

    @MainActor
    func test_getAnnotationsForEpisode_sortsByTimestamp() {
        let _ = service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 300,
            noteText: "Third"
        )
        let _ = service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 100,
            noteText: "First"
        )
        let _ = service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 200,
            noteText: "Second"
        )

        let results = service.getAnnotationsForEpisode(episodeUrl: "https://example.com/ep.mp3")
        XCTAssertEqual(results.map(\.noteText), ["First", "Second", "Third"])
    }

    @MainActor
    func test_getAllAnnotations_filtersByTag() {
        let _ = service.createAnnotation(
            episodeUrl: "https://example.com/ep1.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "Tagged idea",
            tags: ["idea"]
        )
        let _ = service.createAnnotation(
            episodeUrl: "https://example.com/ep2.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 20,
            noteText: "Tagged research",
            tags: ["research"]
        )

        let ideaResults = service.getAllAnnotations(filterTag: "idea")
        XCTAssertEqual(ideaResults.count, 1)
        XCTAssertEqual(ideaResults.first?.noteText, "Tagged idea")
    }

    @MainActor
    func test_getAllTags_returnsUniqueSortedTags() {
        let _ = service.createAnnotation(
            episodeUrl: "https://example.com/ep1.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "A",
            tags: ["idea", "research"]
        )
        let _ = service.createAnnotation(
            episodeUrl: "https://example.com/ep2.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 20,
            noteText: "B",
            tags: ["research", "quote"]
        )

        let tags = service.getAllTags()
        XCTAssertEqual(tags, ["idea", "quote", "research"])
    }

    @MainActor
    func test_dirtyAnnotations_returnsOnlyDirty() throws {
        let a1 = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "Dirty"
        ))
        let a2 = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 20,
            noteText: "Clean"
        ))
        a2.isDirty = false
        try? modelContext.save()

        let dirty = service.dirtyAnnotations()
        XCTAssertEqual(dirty.count, 1)
        XCTAssertEqual(dirty.first?.annotationId, a1.annotationId)
    }

    @MainActor
    func test_annotatedEpisodeCount() {
        let _ = service.createAnnotation(
            episodeUrl: "https://example.com/ep1.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "A"
        )
        let _ = service.createAnnotation(
            episodeUrl: "https://example.com/ep1.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 20,
            noteText: "B"
        )
        let _ = service.createAnnotation(
            episodeUrl: "https://example.com/ep2.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "C"
        )

        XCTAssertEqual(service.annotatedEpisodeCount(), 2, "Two unique episode URLs")
    }

    @MainActor
    func test_needsSnapshot_trueWhenNoSyncedAnnotations() {
        let _ = service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "Never synced"
        )

        XCTAssertTrue(service.needsSnapshot(for: "https://example.com/ep.mp3"))
    }

    @MainActor
    func test_needsSnapshot_falseWhenSyncedAnnotationExists() throws {
        let annotation = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "Synced"
        ))
        annotation.syncedAt = Date()
        try? modelContext.save()

        XCTAssertFalse(service.needsSnapshot(for: "https://example.com/ep.mp3"))
    }

    // MARK: - Tag Normalization

    @MainActor
    func test_tagNormalization_basic() {
        XCTAssertEqual(AnnotationService.normalizeTag("  My Tag  "), "my-tag")
        XCTAssertEqual(AnnotationService.normalizeTag("UPPERCASE"), "uppercase")
        XCTAssertEqual(AnnotationService.normalizeTag("spaces here"), "spaces-here")
    }

    @MainActor
    func test_tagNormalization_stripsNonAlphanumeric() {
        XCTAssertEqual(AnnotationService.normalizeTag("hello@world!"), "helloworld")
        XCTAssertEqual(AnnotationService.normalizeTag("tag#with$special"), "tagwithspecial")
    }

    @MainActor
    func test_tagNormalization_stripsLeadingTrailingHyphens() {
        XCTAssertEqual(AnnotationService.normalizeTag("--hyphen--"), "hyphen")
        XCTAssertEqual(AnnotationService.normalizeTag("-start"), "start")
        XCTAssertEqual(AnnotationService.normalizeTag("end-"), "end")
    }

    @MainActor
    func test_tagNormalization_multipleSpacesBecomeSingleHyphen() {
        XCTAssertEqual(AnnotationService.normalizeTag("too   many   spaces"), "too-many-spaces")
    }

    @MainActor
    func test_tagNormalization_emptyResultFiltered() throws {
        let annotation = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "Test",
            tags: ["valid", "---", "!!!"]
        ))
        XCTAssertEqual(annotation.tags, ["valid"], "Empty-normalizing tags should be filtered out")
    }

    // MARK: - Delta Apply

    @MainActor
    func test_applyDelta_createsNewAnnotation() {
        let deltaItems: [AnnotationDeltaItem] = [
            AnnotationDeltaItem(
                id: "server-id-1",
                deleted: false,
                updatedAt: "2026-06-15T12:00:00Z",
                episodeUrl: "https://example.com/ep.mp3",
                annotation: AnnotationBody(
                    id: "server-id-1",
                    timestampSec: 42,
                    noteText: "From server",
                    chapterTitle: "Intro",
                    color: "purple",
                    tags: ["quote"],
                    createdAt: "2026-06-15T12:00:00Z",
                    updatedAt: "2026-06-15T12:00:00Z",
                    episode: AnnotationEpisodeInfo(
                        episodeUrl: "https://example.com/ep.mp3",
                        podcastUrl: "https://example.com/feed.xml",
                        episodeTitle: "Server Episode",
                        podcastTitle: "Server Podcast",
                        artUrl: "https://example.com/art.jpg",
                        durationSec: 3600
                    )
                )
            )
        ]

        service.applyDelta(deltaItems)

        let results = service.getAnnotationsForEpisode(episodeUrl: "https://example.com/ep.mp3")
        XCTAssertEqual(results.count, 1)
        let annotation = results.first!
        XCTAssertEqual(annotation.annotationId, "server-id-1")
        XCTAssertEqual(annotation.noteText, "From server")
        XCTAssertEqual(annotation.color, "purple")
        XCTAssertFalse(annotation.isDirty, "Server annotations should not be dirty")
        XCTAssertNotNil(annotation.syncedAt)

        // Verify flattened episode metadata
        XCTAssertEqual(annotation.podcastTitle, "Server Podcast")
        XCTAssertEqual(annotation.episodeTitle, "Server Episode")
        XCTAssertEqual(annotation.artUrl, "https://example.com/art.jpg")
        XCTAssertEqual(annotation.durationSec, 3600)
    }

    @MainActor
    func test_applyDelta_updatesExistingAnnotation() throws {
        let local = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 42,
            noteText: "Old text"
        ))
        let localId = local.annotationId
        local.isDirty = false
        try? modelContext.save()

        let deltaItems: [AnnotationDeltaItem] = [
            AnnotationDeltaItem(
                id: localId,
                deleted: false,
                updatedAt: "2026-06-15T13:00:00Z",
                episodeUrl: "https://example.com/ep.mp3",
                annotation: AnnotationBody(
                    id: localId,
                    timestampSec: 42,
                    noteText: "Updated from server",
                    color: "green",
                    tags: ["research"],
                    createdAt: "2026-06-15T12:00:00Z",
                    updatedAt: "2026-06-15T13:00:00Z",
                    episode: nil
                )
            )
        ]

        service.applyDelta(deltaItems)

        let results = service.getAnnotationsForEpisode(episodeUrl: "https://example.com/ep.mp3")
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.noteText, "Updated from server")
        XCTAssertEqual(results.first?.color, "green")
        XCTAssertFalse(results.first!.isDirty)
    }

    @MainActor
    func test_applyDelta_tombstoneSoftDeletesLocal() throws {
        let local = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 42,
            noteText: "Will be tombstoned"
        ))
        let localId = local.annotationId
        local.isDirty = false
        try? modelContext.save()

        let deltaItems: [AnnotationDeltaItem] = [
            AnnotationDeltaItem(
                id: localId,
                deleted: true,
                updatedAt: "2026-06-15T13:00:00Z",
                episodeUrl: "https://example.com/ep.mp3",
                annotation: nil
            )
        ]

        service.applyDelta(deltaItems)

        let results = service.getAnnotationsForEpisode(episodeUrl: "https://example.com/ep.mp3")
        XCTAssertEqual(results.count, 0, "Tombstoned annotation should not appear in queries")
    }

    @MainActor
    func test_applyDelta_ignoresUnknownTombstone() {
        let deltaItems: [AnnotationDeltaItem] = [
            AnnotationDeltaItem(
                id: "unknown-id",
                deleted: true,
                updatedAt: "2026-06-15T13:00:00Z",
                episodeUrl: "https://example.com/ep.mp3",
                annotation: nil
            )
        ]

        service.applyDelta(deltaItems)

        let results = service.getAnnotationsForEpisode(episodeUrl: "https://example.com/ep.mp3")
        XCTAssertEqual(results.count, 0)
    }

    /// A note with an unpushed local change — an edit or a delete — keeps that change against a
    /// server row, whatever the row's `updatedAt` says. It stays dirty and is pushed with its
    /// own edit time, and the server decides: it applies the push, or
    /// refuses it and the pushed note settles to the server's copy. A partly edited note now takes
    /// the row's value for the fields it did not edit (field merge): here the edit is the
    /// text, so the row's `42` time, nil clip and `[]` tags merge in harmlessly, and the text
    /// stays this device's. A delete is a change to the whole note and takes nothing from a row.
    /// The row's `updatedAt` is
    /// the server's ARRIVAL time, not an edit time, so it cannot order two edits: a
    /// last-writer-wins on it dropped a genuinely newer local edit whenever an older edit from
    /// an offline device reached the server after it. The rows here are the ones that
    /// comparison used to decide both ways.
    ///
    /// A dirty tombstone is not swept either, although it may carry a `syncedAt` from an
    /// earlier sync: sweeping it before its push lost the delete.
    ///
    /// Every note is arranged and read through FETCHED instances, as production reads them.
    /// (The "stale reference" once blamed here was the flag's old name, `deleted`, colliding
    /// with `NSManagedObject.isDeleted` — see `ModelAttributeNameGuardTests`.)
    @MainActor
    func test_applyDelta_neverOverwritesADirtyNote_whateverTheRowsUpdatedAt() throws {
        // The local change happened at 10:00:00.600 UTC.
        let localChange = Date(timeIntervalSince1970: 1_790_330_400.6)
        let rows: [(name: String, localDelete: Bool, remoteDeleted: Bool, remoteUpdatedAt: String?)] = [
            ("remote edit a minute newer", false, false, "2026-09-25T10:01:00Z"),
            ("remote edit a minute older", false, false, "2026-09-25T09:59:00Z"),
            ("remote tombstone a minute newer", false, true, "2026-09-25T10:01:00Z"),
            ("remote tombstone a minute older", false, true, "2026-09-25T09:59:00Z"),
            ("EDGE: equal — the same whole second", false, false, "2026-09-25T10:00:00Z"),
            ("EDGE: the next second, nanosecond fraction", false, false, "2026-09-25T10:00:01.123456789Z"),
            ("EDGE: no timestamp on the row", false, false, nil),
            ("EDGE: an unreadable timestamp", false, true, "yesterday"),
            ("an unpushed delete meets a newer live row — not revived", true, false, "2026-09-25T10:01:00Z"),
            ("an unpushed delete meets an older live row", true, false, "2026-09-25T09:59:00Z"),
            ("an unpushed delete meets a newer tombstone", true, true, "2026-09-25T10:01:00Z"),
        ]
        for (index, row) in rows.enumerated() {
            let id = try XCTUnwrap(service.createAnnotation(
                episodeUrl: "https://example.com/dirty-\(index).mp3",
                podcastUrl: "https://example.com/feed.xml",
                timestampSec: 42,
                noteText: "Original"
            )).annotationId
            // Synced once, then changed here: a `syncedAt` from that earlier sync, and dirty. (The text really changes:
            // a save that changes nothing writes nothing and leaves the note clean.)
            service.markAllClean()
            if row.localDelete {
                XCTAssertTrue(service.deleteAnnotation(id: id))
            } else {
                XCTAssertTrue(service.updateAnnotation(id: id, noteText: "Local edit", color: nil, tags: []))
            }
            let local = try XCTUnwrap(stored(id))
            local.updatedAt = localChange
            try modelContext.save()
            XCTAssertEqual(local.isDirty, true, "precondition: the change has not been pushed")
            XCTAssertNotNil(local.syncedAt, "precondition: synced once before")

            service.applyDelta([AnnotationDeltaItem(
                id: id,
                deleted: row.remoteDeleted,
                updatedAt: row.remoteUpdatedAt,
                episodeUrl: local.episodeUrl,
                annotation: row.remoteDeleted ? nil : AnnotationBody(id: id, timestampSec: 42,
                                                                     noteText: "Server copy",
                                                                     updatedAt: row.remoteUpdatedAt)
            )])
            service.hardDeleteSyncedTombstones()

            let after = try stored(id)
            XCTAssertNotNil(after, "\(row.name): still in the store — neither overwritten nor swept")
            XCTAssertEqual(after?.noteText, row.localDelete ? "Original" : "Local edit", "\(row.name): the local change survives")
            XCTAssertEqual(after?.isSoftDeleted, row.localDelete, "\(row.name): deleted only if deleted here")
            XCTAssertEqual(after?.isDirty, true, "\(row.name): still waiting to be pushed, for the server to decide")
        }
    }

    private func stored(_ id: String) throws -> Annotation? {
        try modelContext.fetch(FetchDescriptor<Annotation>(predicate: #Predicate { $0.annotationId == id })).first
    }

    /// A live row for a note this device holds as a SETTLED tombstone — a delete it pushed and
    /// the server refused — is the later write that beat it: an edit made after
    /// the delete revives the note. Applying the row set the text but left `deleted` set, so
    /// the tombstone sweep purged the note: live on the server, gone here, and never
    /// re-offered once the cursor moved past it. (An UNPUSHED delete is never revived by a
    /// row — see `test_applyDelta_neverOverwritesADirtyNote_whateverTheRowsUpdatedAt`.)
    ///
    /// The tombstone is arranged through a FETCHED instance, as production reads it. While
    /// the flag was named `deleted` it read `false` after any save (a name collision with
    /// `NSManagedObject.isDeleted`), and a write through the note saved that back — which
    /// un-deleted it before the apply ran.
    @MainActor
    func test_applyDelta_liveRow_revivesALocalTombstone() throws {
        let rows: [(name: String, pushed: Bool)] = [
            ("a delete the server refused — pushed, so clean", true),
        ]
        for (index, row) in rows.enumerated() {
            let id = try XCTUnwrap(service.createAnnotation(
                episodeUrl: "https://example.com/revive-\(index).mp3",
                podcastUrl: "https://example.com/feed.xml",
                timestampSec: 42,
                noteText: "Before the delete"
            )).annotationId
            XCTAssertTrue(service.deleteAnnotation(id: id))
            let tombstone = try XCTUnwrap(modelContext.fetch(FetchDescriptor<Annotation>(
                predicate: #Predicate { $0.annotationId == id })).first)
            XCTAssertTrue(tombstone.isSoftDeleted, "precondition: a local tombstone")
            tombstone.updatedAt = Date(timeIntervalSince1970: 1_790_330_400)   // deleted at 10:00:00 UTC
            if row.pushed {
                tombstone.isDirty = false
                tombstone.syncedAt = Date()
            }
            try modelContext.save()
            XCTAssertEqual(try modelContext.fetchCount(FetchDescriptor<Annotation>(
                predicate: #Predicate { $0.annotationId == id && $0.isSoftDeleted })), 1, "precondition: stored as a tombstone")

            service.applyDelta([AnnotationDeltaItem(
                id: id,
                deleted: false,
                updatedAt: "2026-09-25T10:01:00Z",
                episodeUrl: tombstone.episodeUrl,
                annotation: AnnotationBody(id: id, timestampSec: 42,
                                           noteText: "Edited after the delete",
                                           updatedAt: "2026-09-25T10:01:00Z")
            )])
            service.hardDeleteSyncedTombstones()

            let stored = try modelContext.fetch(FetchDescriptor<Annotation>(
                predicate: #Predicate { $0.annotationId == id })).first
            XCTAssertEqual(stored?.noteText, "Edited after the delete", "\(row.name): the later edit is applied")
            XCTAssertEqual(stored?.isSoftDeleted, false, "\(row.name): the note is live again, not swept")
            XCTAssertEqual(stored?.isDirty, false, "\(row.name): settled")
            XCTAssertEqual(service.getAllAnnotations().filter { $0.annotationId == id }.count, 1,
                           "\(row.name): it shows in the library")
        }
    }

    // MARK: - Tombstone Cleanup

    @MainActor
    func test_hardDeleteSyncedTombstones_removesConfirmedDeletions() throws {
        let annotation = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "To be hard-deleted"
        ))
        annotation.isSoftDeleted = true
        annotation.isDirty = false   // the delete was pushed and confirmed
        annotation.syncedAt = Date()
        try? modelContext.save()

        service.hardDeleteSyncedTombstones()

        let predicate = #Predicate<Annotation> { _ in true }
        let descriptor = FetchDescriptor<Annotation>(predicate: predicate)
        let all = try? modelContext.fetch(descriptor)
        XCTAssertEqual(all?.count ?? 0, 0, "Hard delete should remove from SwiftData entirely")
    }

    @MainActor
    func test_hardDeleteSyncedTombstones_preservesUnsyncedDeletions() throws {
        let annotation = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "Deleted but not synced"
        ))
        annotation.isSoftDeleted = true
        annotation.syncedAt = nil
        try? modelContext.save()

        service.hardDeleteSyncedTombstones()

        let predicate = #Predicate<Annotation> { _ in true }
        let descriptor = FetchDescriptor<Annotation>(predicate: predicate)
        let all = try? modelContext.fetch(descriptor)
        XCTAssertEqual(all?.count ?? 0, 1, "Unsynced tombstones must be preserved for future sync push")
    }

    // MARK: - Mark All Clean

    @MainActor
    func test_markAllClean_clearsDirtyFlags() throws {
        let a1 = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "Dirty 1"
        ))
        let a2 = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 20,
            noteText: "Dirty 2"
        ))

        XCTAssertTrue(a1.isDirty)
        XCTAssertTrue(a2.isDirty)

        service.markAllClean()

        XCTAssertFalse(a1.isDirty)
        XCTAssertFalse(a2.isDirty)
        XCTAssertNotNil(a1.syncedAt)
        XCTAssertNotNil(a2.syncedAt)
    }

    /// One-time heal for the snake_case push regression: re-dirty every local
    /// annotation so notes that were marked clean (but never reached the server
    /// during the broken window) re-push. Must also re-dirty tombstones —
    /// preserving the `deleted` flag — so pending deletes re-push too.
    @MainActor
    func test_markAllDirtyForResync_redirtiesCleanNotesForRepush() {
        // The broken window marked notes clean (pushed but never reached the
        // server). The heal must re-dirty every annotation so the next sync
        // re-pushes them. (`deleted` is never assigned by the heal, so tombstones
        // re-push as deletes without resurrecting — verified by code inspection;
        // the in-memory test store can't arrange a stable tombstone.)
        _ = service.createAnnotation(
            episodeUrl: "https://example.com/ep1.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "iOS-only note A"
        )
        _ = service.createAnnotation(
            episodeUrl: "https://example.com/ep2.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 20,
            noteText: "iOS-only note B"
        )
        service.markAllClean()
        XCTAssertTrue(service.dirtyAnnotations().isEmpty, "precondition: broken window left nothing dirty")
        // Last edited long ago — read back through fetched instances, not the references
        // `createAnnotation` returned.
        let editedAt = Date(timeIntervalSince1970: 1_735_689_600)
        for note in service.getAllAnnotations() { note.updatedAt = editedAt }
        try? modelContext.save()

        let count = service.markAllDirtyForResync()

        XCTAssertEqual(count, 2, "all clean notes re-dirtied")
        XCTAssertEqual(service.dirtyAnnotations().count, 2, "both re-push on the next sync")
        XCTAssertEqual(service.getAllAnnotations().count, 2, "no notes lost")
        // The push carries `updatedAt` and the server keeps the later
        // write. Stamping every note "now" would outrank every newer edit from another device
        // across the whole library; the heal re-sends each note with its real edit time.
        XCTAssertEqual(service.dirtyAnnotations().map(\.updatedAt), [editedAt, editedAt],
                       "the heal marks notes dirty without making their edits look new")
    }

    // MARK: - ID Casing
    //
    // iOS minted `UUID().uuidString` (uppercase); the server parses ids
    // case-insensitively but always renders them lowercase in responses.
    // `fetchAnnotation(id:)` compared with a case-sensitive `#Predicate`, so
    // every server round-trip of an iOS-authored note missed the local row
    // and inserted a permanent duplicate.

    /// THE REGRESSION (mint side). A freshly-minted id must already be
    /// lowercase — matching what the server will echo back — or the very
    /// first sync round-trip duplicates the note.
    @MainActor
    func test_annotationInit_defaultId_isLowercase() {
        let annotation = Annotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 1,
            noteText: "fresh note"
        )
        XCTAssertEqual(annotation.annotationId, annotation.annotationId.lowercased(),
                       "freshly minted ids must be lowercase — Foundation's UUID().uuidString is uppercase by default, and the server always echoes lowercase")
    }

    /// THE REGRESSION (lookup side). `fetchAnnotation` (driving
    /// `updateAnnotation`/`deleteAnnotation`/`applyDelta`) must match an id
    /// regardless of the caller's casing — the server is case-insensitive on
    /// input and canonical-lowercase on output, so any caller-supplied case
    /// must still resolve to the one local row.
    @MainActor
    func test_updateAnnotation_matchesId_caseInsensitively() throws {
        // Bypass the default initializer so this test isolates the lookup
        // behavior alone — the stored row already has a lowercase id here,
        // as it will after the mint fix and the one-time migration.
        let local = Annotation(
            annotationId: "abcdef12-3456-7890-abcd-ef1234567890",
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "Original"
        )
        modelContext.insert(local)
        XCTAssertTrue(modelContext.safeSave())

        let updated = service.updateAnnotation(
            id: "ABCDEF12-3456-7890-ABCD-EF1234567890",
            noteText: "Edited",
            color: nil,
            tags: []
        )

        XCTAssertTrue(updated, "a caller-supplied id differing only by case must still resolve to the existing row")
        XCTAssertEqual(local.noteText, "Edited")
        XCTAssertEqual(service.getAllAnnotations().count, 1, "must not have inserted or left behind a second row")
    }

    /// THE REGRESSION (applyDelta insert side). A brand-new annotation
    /// inserted from a server delta must store a lowercased id even if the
    /// wire payload's id was not already normalized — defense in depth
    /// alongside the mint-side and lookup-side fixes.
    @MainActor
    func test_applyDelta_newAnnotation_storesLowercasedId() {
        let deltaItems: [AnnotationDeltaItem] = [
            AnnotationDeltaItem(
                id: "ABCDEF12-3456-7890-ABCD-EF1234567890",
                deleted: false,
                updatedAt: "2026-06-15T12:00:00Z",
                episodeUrl: "https://example.com/ep.mp3",
                annotation: AnnotationBody(
                    id: "ABCDEF12-3456-7890-ABCD-EF1234567890",
                    timestampSec: 5,
                    noteText: "From server",
                    createdAt: "2026-06-15T12:00:00Z",
                    updatedAt: "2026-06-15T12:00:00Z"
                )
            )
        ]

        service.applyDelta(deltaItems)

        let results = service.getAllAnnotations()
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.annotationId, "abcdef12-3456-7890-abcd-ef1234567890")
    }

    /// THE MIGRATION. A row minted before the fix shipped still carries an
    /// uppercase id on disk; the one-time migration must lowercase it in
    /// place so future lookups (always lowercase, from mint or from the
    /// server) match it.
    @MainActor
    func test_migrateAnnotationIdCasing_lowercasesStoredIds() throws {
        let stale = Annotation(
            annotationId: "ABCDEF12-3456-7890-ABCD-EF1234567890",
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 1,
            noteText: "pre-fix note"
        )
        modelContext.insert(stale)
        try modelContext.save()

        let result = service.migrateAnnotationIdCasing()

        XCTAssertEqual(result.migrated, 1)
        XCTAssertEqual(result.merged, 0)
        XCTAssertEqual(stale.annotationId, "abcdef12-3456-7890-abcd-ef1234567890")
    }

    /// THE COLLISION. Two rows already exist differing only by id case — the
    /// exact shape the bug produces on disk today (one authored locally
    /// pre-fix, one inserted by `applyDelta` from the server's lowercase
    /// echo). Lowercasing both would violate `@Attribute(.unique)`, so the
    /// migration must merge them, keeping the newer `updatedAt` and
    /// discarding the other.
    @MainActor
    func test_migrateAnnotationIdCasing_mergesCollision_keepingNewerUpdatedAt() throws {
        let older = Annotation(
            annotationId: "ABCDEF12-3456-7890-ABCD-EF1234567890",
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 1,
            noteText: "stale duplicate",
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        let newer = Annotation(
            annotationId: "abcdef12-3456-7890-abcd-ef1234567890",
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 1,
            noteText: "server-synced copy",
            updatedAt: Date(timeIntervalSince1970: 2_000)
        )
        modelContext.insert(older)
        modelContext.insert(newer)
        try modelContext.save()
        XCTAssertEqual(service.getAllAnnotations().count, 2, "precondition: both duplicate rows exist, exactly as the bug leaves them")

        let result = service.migrateAnnotationIdCasing()

        XCTAssertEqual(result.merged, 1)
        let all = service.getAllAnnotations()
        XCTAssertEqual(all.count, 1, "the collision must be merged down to one row")
        XCTAssertEqual(all.first?.noteText, "server-synced copy", "the newer updatedAt must win")
        XCTAssertEqual(all.first?.annotationId, "abcdef12-3456-7890-abcd-ef1234567890")
    }

    // MARK: - Transcript highlights

    @MainActor
    func test_transcriptHighlights_onlyLiveNotesWithAClip_inTimeOrder() throws {
        let episode = "https://example.com/episode.mp3"
        func make(_ text: String, at sec: Double, clip: (Double, Double)?, url: String? = nil, color: String? = nil) throws -> Annotation {
            try XCTUnwrap(service.createAnnotation(
                episodeUrl: url ?? episode, podcastUrl: "https://example.com/feed.xml", timestampSec: sec, noteText: text,
                transcriptText: clip == nil ? nil : "quoted", transcriptStartSec: clip?.0, transcriptEndSec: clip?.1, color: color))
        }
        let late = try make("late", at: 50, clip: (40, 60), color: "red")
        let early = try make("early", at: 20, clip: (10, 30))
        _ = try make("no clip", at: 25, clip: nil)
        let deleted = try make("deleted", at: 30, clip: (28, 34))
        XCTAssertTrue(service.deleteAnnotation(id: deleted.annotationId))
        _ = try make("elsewhere", at: 35, clip: (30, 40), url: "https://example.com/other.mp3")
        _ = try make("empty clip", at: 30, clip: (30, 30))
        let half = try make("half a clip", at: 45, clip: (44, 46))
        half.transcriptEndSec = nil

        let result = service.transcriptHighlights(episodeUrl: episode)

        XCTAssertEqual(result, [
            TranscriptNoteHighlight(annotationId: early.annotationId, colorName: nil, noteText: "early", startSec: 10, endSec: 30),
            TranscriptNoteHighlight(annotationId: late.annotationId, colorName: "red", noteText: "late", startSec: 40, endSec: 60),
        ])
    }

    @MainActor
    func test_annotationById_returnsLiveNotesOnly() throws {
        let live = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/episode.mp3", podcastUrl: "https://example.com/feed.xml", timestampSec: 1, noteText: "live"))
        let gone = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/episode.mp3", podcastUrl: "https://example.com/feed.xml", timestampSec: 2, noteText: "gone"))
        XCTAssertTrue(service.deleteAnnotation(id: gone.annotationId))

        XCTAssertTrue(service.annotation(id: live.annotationId) === live)
        XCTAssertTrue(service.annotation(id: live.annotationId.uppercased()) === live, "the lookup is case-insensitive like every other")
        XCTAssertNil(service.annotation(id: gone.annotationId), "a soft-deleted note is not live")
        XCTAssertNil(service.annotation(id: "no-such-id"))
    }
}

// MARK: - Declined Suspension Assertion

/// What the whole task is for: when iOS grants no background budget,
/// `SuspensionGuard` DECLINES the assertion and `safeSave()` skips the write
/// rather than letting a commit straddle suspension. Every mutation must then
/// report failure, because the callers speak: Siri says "Bookmarked at…" and
/// the note sheet dismisses itself on a `true` it was handed.
///
/// The assertion is injectable — `SuspensionGuard.shared` is a `var`, and
/// `SuspensionGuardTests` / `SyncStoreTests` / `SyncWriteCancellationGateTests`
/// all swap it — so the declined branch is reachable under XCTest and there is
/// no excuse for leaving it unmeasured.
@MainActor
final class AnnotationServiceDeclinedSaveTests: XCTestCase {

    private var modelContainer: ModelContainer!
    private var modelContext: ModelContext!
    private var service: AnnotationService!
    private var savedGuard: SuspensionGuard!
    private var seeded: Annotation!

    override func setUp() async throws {
        try await super.setUp()
        savedGuard = SuspensionGuard.shared
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        modelContainer = try! ModelContainer(for: Schema([Annotation.self]), configurations: [config])
        modelContext = modelContainer.mainContext
        service = AnnotationService(modelContext: modelContext)

        // Seed while the assertion is still granted, so the fixture is really
        // committed and the failures below can only come from the decline.
        seeded = service.createAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "Committed before the decline"
        )

        // acquire returns nil = the OS granted no background time (DECLINED).
        // `@Sendable`: safeSave() may call this from any thread, so it carries no main-actor isolation.
        SuspensionGuard.shared = SuspensionGuard(acquire: { @Sendable _ in nil })
    }

    override func tearDown() async throws {
        SuspensionGuard.shared = savedGuard
        savedGuard = nil
        seeded = nil
        service = nil
        modelContext = nil
        modelContainer = nil
        try await super.tearDown()
    }

    /// Every mutation reports the skipped write instead of a silent success.
    func test_everyMutation_reportsFailure_whenSuspensionAssertionIsDeclined() throws {
        let id = try XCTUnwrap(seeded, "precondition: the fixture must commit while the assertion is granted").annotationId

        let outcomes: [(mutation: String, succeeded: Bool)] = [
            ("createAnnotation", service.createAnnotation(
                episodeUrl: "https://example.com/ep.mp3",
                podcastUrl: "https://example.com/feed.xml",
                timestampSec: 20,
                noteText: "Never lands") != nil),
            ("updateAnnotation", service.updateAnnotation(
                id: id, noteText: "Edited", color: "green", tags: ["research"])),
            ("deleteAnnotation", service.deleteAnnotation(id: id)),
        ]

        for outcome in outcomes {
            XCTAssertFalse(outcome.succeeded, """
            \(outcome.mutation) reported success for a write SuspensionGuard skipped. \
            Siri would speak "Bookmarked…" and the note sheet would dismiss on a note that never reached disk.
            """)
        }
    }

    /// A skipped create must leave nothing behind. Otherwise the retry — the
    /// sheet's Save button, or a second "bookmark this moment" — adds a second
    /// pending insert and the next successful save commits both.
    func test_createAnnotation_leavesNothingPending_soARetryIsNotADuplicate() throws {
        let declined = service.createAnnotation(
            episodeUrl: "https://example.com/ep2.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 30,
            noteText: "Retry me"
        )
        XCTAssertNil(declined, "precondition: the declined assertion must skip the write")

        // The user taps Save again; this time the assertion is granted.
        SuspensionGuard.shared = savedGuard
        let retried = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://example.com/ep2.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 30,
            noteText: "Retry me"
        ))

        let notes = service.getAnnotationsForEpisode(episodeUrl: "https://example.com/ep2.mp3")
        XCTAssertEqual(notes.count, 1, "the discarded first attempt must not resurface as a duplicate note")
        XCTAssertEqual(notes.first?.annotationId, retried.annotationId)
    }
}

// MARK: - Cancellation Gate

/// The Pro annotation sync step runs inside BGAppRefreshTask windows, where the
/// background-execution assertion can expire mid-step. Its local writes
/// (`markAllClean`, `applyDelta`, `hardDeleteSyncedTombstones`) must therefore
/// stop at the cancellation boundary like every other orchestrator step — a
/// commit that straddles suspension is a 0xDEAD10CC kill, and advancing the
/// cursor past a delta that was never applied loses it permanently.
@MainActor
final class AnnotationSyncCancellationTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var settingsManager: SettingsManager!
    private let testProfileId = "test-profile-annotation-cancel"

    private static let episodeUrl = "https://example.com/ep.mp3"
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

    /// A server item that would tombstone whatever local annotation it names —
    /// so if the apply runs, the local note is soft-deleted and then swept.
    private func tombstoneResponse(for id: String) -> AnnotationSyncResponse {
        AnnotationSyncResponse(
            synced: 1,
            dropped: 0,
            annotations: [AnnotationDeltaItem(
                id: id,
                deleted: true,
                updatedAt: "2026-07-24T12:00:00Z",
                episodeUrl: Self.episodeUrl,
                annotation: nil
            )],
            syncedAt: "2026-07-24T12:00:00Z"
        )
    }

    // MARK: - Push branch

    func test_syncAnnotations_skipsLocalApply_whenCancelledAfterPush() async throws {
        let service = manager.annotationService!
        let local = try XCTUnwrap(service.createAnnotation(
            episodeUrl: Self.episodeUrl,
            podcastUrl: Self.podcastUrl,
            timestampSec: 10,
            noteText: "Pending push"
        ))
        XCTAssertEqual(service.dirtyAnnotations().count, 1, "precondition: the push branch needs a dirty note")

        let client = FakeAnnotationSyncClient(response: tombstoneResponse(for: local.annotationId))
        let orchestrator = ProSyncOrchestrator(client: client)

        let task = Task { @MainActor in
            await orchestrator.syncAnnotations(podcastManager: manager, settingsManager: settingsManager, bindingAtStart: settingsManager.activeProfile?.id)
        }
        task.cancel()
        await task.value

        let pushed = await client.pushCount
        XCTAssertEqual(pushed, 1, "the push itself still happened — only the local apply is gated")
        XCTAssertEqual(service.dirtyAnnotations().count, 1,
                       "markAllClean must not run after cancellation — the note would look pushed and never re-push")
        XCTAssertEqual(service.getAllAnnotations().count, 1,
                       "applyDelta/hardDeleteSyncedTombstones must not run after cancellation")
        XCTAssertNil(settingsManager.annotationsSyncedAt(profileId: testProfileId),
                     "the cursor must not advance past a delta that was never applied")
    }

    // MARK: - Pull branch

    func test_syncAnnotations_skipsLocalApply_whenCancelledAfterPull() async throws {
        let service = manager.annotationService!
        _ = try XCTUnwrap(service.createAnnotation(
            episodeUrl: Self.episodeUrl,
            podcastUrl: Self.podcastUrl,
            timestampSec: 10,
            noteText: "Already synced"
        ))
        service.markAllClean()
        XCTAssertTrue(service.dirtyAnnotations().isEmpty, "precondition: the pull branch runs only with nothing to push")

        let incoming = AnnotationSyncResponse(
            synced: 0,
            dropped: 0,
            annotations: [AnnotationDeltaItem(
                id: "server-only-id",
                deleted: false,
                updatedAt: "2026-07-24T12:00:00Z",
                episodeUrl: Self.episodeUrl,
                annotation: AnnotationBody(
                    id: "server-only-id",
                    timestampSec: 90,
                    noteText: "From another device",
                    createdAt: "2026-07-24T11:00:00Z",
                    updatedAt: "2026-07-24T12:00:00Z"
                )
            )],
            syncedAt: "2026-07-24T12:00:00Z"
        )
        let client = FakeAnnotationSyncClient(response: incoming)
        let orchestrator = ProSyncOrchestrator(client: client)

        let task = Task { @MainActor in
            await orchestrator.syncAnnotations(podcastManager: manager, settingsManager: settingsManager, bindingAtStart: settingsManager.activeProfile?.id)
        }
        task.cancel()
        await task.value

        let pulled = await client.pullCount
        XCTAssertEqual(pulled, 1, "the pull itself still happened — only the local apply is gated")
        XCTAssertEqual(service.getAllAnnotations().count, 1,
                       "applyDelta must not insert the server note after cancellation")
        XCTAssertNil(settingsManager.annotationsSyncedAt(profileId: testProfileId),
                     "the cursor must not advance past a delta that was never applied")
    }
}

// MARK: - Test Support

/// Annotation-capable sync client that answers immediately and, unlike
/// URLSession, does **not** fail on a cancelled task — so the step reaches the
/// gate with a successful response in hand, which is the state the gate exists
/// for.
actor FakeAnnotationSyncClient: SyncClient, AnnotationSyncCapable {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private let response: AnnotationSyncResponse
    private(set) var pushCount = 0
    private(set) var pullCount = 0

    init(response: AnnotationSyncResponse) {
        self.response = response
    }

    func syncAnnotations(_ items: [SyncAnnotationItem]) async throws -> AnnotationSyncResponse {
        pushCount += 1
        return response
    }

    func pullAnnotations(since: String?) async throws -> AnnotationSyncResponse {
        pullCount += 1
        return response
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

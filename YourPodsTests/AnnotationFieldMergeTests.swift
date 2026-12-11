import XCTest
import SwiftData
@testable import YourPods

/// Field merge before push. A note edited on this device remembers WHICH fields it changed
/// (`editedFieldsRaw`); the pull that now precedes its push fills in the rest from the server's row, so a whole-row push
/// (`POST /annotations/sync` replaces the whole row on the server) does not put an older value
/// back over another device's later change. The wire is unchanged; `AnnotationStalePushTests` drives the whole exchange.
@MainActor
final class AnnotationFieldMergeTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var service: AnnotationService!

    override func setUp() async throws {
        try await super.setUp()
        container = try ModelContainer(for: Annotation.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        service = AnnotationService(modelContext: context)
    }

    override func tearDown() async throws {
        service = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private static let episodeUrl = "https://example.com/ep.mp3"

    /// A note as the editor finds it: a time, a colour, a tag, a chapter and a quoted clip.
    @discardableResult
    private func makeNote(withClip: Bool = true, episodeUrl: String = AnnotationFieldMergeTests.episodeUrl) throws -> String {
        try XCTUnwrap(service.createAnnotation(
            episodeUrl: episodeUrl, podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10, noteText: "Original", chapterTitle: "Chapter", chapterStartSec: 5,
            transcriptText: "The quote",
            transcriptStartSec: withClip ? 100 : nil, transcriptEndSec: withClip ? 130 : nil,
            color: "red", tags: ["a"], episodeTitle: "Episode"
        )).annotationId
    }

    private func stored(_ id: String) throws -> Annotation {
        let match = try context.fetch(FetchDescriptor<Annotation>(predicate: #Predicate { $0.annotationId == id })).first
        return try XCTUnwrap(match)
    }

    private func webRow(_ id: String, text: String = "Web text", time: Double = 99, color: String? = "blue",
                     tags: [String]? = ["web"], clip: (Double, Double)? = (200, 230), quote: String? = "Web quote",
                     deleted: Bool = false) -> AnnotationDeltaItem {
        AnnotationDeltaItem(
            id: id, deleted: deleted, updatedAt: "2026-10-25T10:00:00Z", episodeUrl: Self.episodeUrl,
            annotation: deleted ? nil : AnnotationBody(
                id: id, timestampSec: time, noteText: text, chapterTitle: "Web chapter", chapterStartSec: 1,
                transcriptText: quote, transcriptStartSec: clip?.0, transcriptEndSec: clip?.1, color: color, tags: tags,
                createdAt: "2026-10-25T09:00:00Z", updatedAt: "2026-10-25T10:00:00Z",
                episode: AnnotationEpisodeInfo(episodeUrl: Self.episodeUrl, podcastUrl: "https://example.com/feed.xml",
                                               episodeTitle: "Web episode")
            )
        )
    }

    // MARK: - Which fields a save changed

    private struct SetRow {
        let name: String
        var withClip = true
        var cleanFirst = true
        let steps: [(AnnotationService, String) -> Void]
        let expected: AnnotationEditedFields
        /// The last step changes nothing, so it must write nothing: the note keeps its flag, set and edit time.
        var lastStepWritesNothing = false
    }

    func test_editedFields_table() throws {
        let rows: [SetRow] = [
            SetRow(name: "a new note is all of it", cleanFirst: false, steps: [], expected: .all),
            SetRow(name: "markClean(pushedAt:) forgets the set", cleanFirst: false, steps: [{ service, id in
                let note = service.annotation(id: id)!
                service.markClean(pushedAt: [id: note.updatedAt])
            }], expected: []),
            SetRow(name: "markAllClean forgets the set", cleanFirst: false, steps: [{ service, _ in service.markAllClean() }], expected: []),
            SetRow(name: "text only", steps: [{ $0.edit($1, text: "New") }], expected: [.text]),
            SetRow(name: "colour only", steps: [{ $0.edit($1, color: "blue") }], expected: [.color]),
            SetRow(name: "tags only", steps: [{ $0.edit($1, tags: ["b"]) }], expected: [.tags]),
            SetRow(name: "EDGE: tags that normalize to the stored ones change nothing",
                   steps: [{ $0.edit($1, tags: ["A"]) }], expected: [], lastStepWritesNothing: true),
            SetRow(name: "EDGE: stored tags the web left unnormalized, saved unchanged, change nothing",
                   steps: [{ service, id in service.annotation(id: id)!.tags = [" a", "Work Stuff"] },
                           { $0.edit($1, tags: ["a", "work-stuff"]) }],
                   expected: [], lastStepWritesNothing: true),
            SetRow(name: "EDGE: stored text with trailing whitespace, saved trimmed, changes nothing",
                   steps: [{ service, id in service.annotation(id: id)!.noteText = "Original \n" },
                           { $0.edit($1) }],
                   expected: [], lastStepWritesNothing: true),
            SetRow(name: "time only", steps: [{ $0.edit($1, time: 20) }], expected: [.time]),
            SetRow(name: "clip set to a different pair", steps: [{ $0.edit($1, clip: .set(startSec: 190, endSec: 215)) }], expected: [.clip]),
            SetRow(name: "clip cleared from an existing pair", steps: [{ $0.edit($1, clip: .cleared) }], expected: [.clip]),
            SetRow(name: "text and tags", steps: [{ $0.edit($1, text: "New", tags: ["b"]) }], expected: [.text, .tags]),
            SetRow(name: "two saves add up", steps: [{ $0.edit($1, text: "New") }, { $0.edit($1, time: 20) }], expected: [.text, .time]),
            SetRow(name: "EDGE: the same text saved again changes nothing", steps: [{ $0.edit($1) }], expected: [],
                   lastStepWritesNothing: true),
            SetRow(name: "EDGE: the same time given changes nothing", steps: [{ $0.edit($1, time: 10) }], expected: [],
                   lastStepWritesNothing: true),
            SetRow(name: "EDGE: the same clip set again changes nothing",
                   steps: [{ $0.edit($1, clip: .set(startSec: 100, endSec: 130)) }], expected: [], lastStepWritesNothing: true),
            SetRow(name: "EDGE: clearing a clip the note does not have changes nothing", withClip: false,
                   steps: [{ $0.edit($1, clip: .cleared) }], expected: [], lastStepWritesNothing: true),
            SetRow(name: "EDGE: a save that changes nothing keeps the set of an earlier edit",
                   steps: [{ $0.edit($1, text: "New") }, { $0.edit($1, text: "New") }], expected: [.text],
                   lastStepWritesNothing: true),
            SetRow(name: "the resync heal pushes a note whole: it clears the set",
                   steps: [{ $0.edit($1, text: "New") }, { service, _ in service.markAllDirtyForResync() }], expected: []),
            SetRow(name: "an unknown set stays unknown through an edit (the heal's note is pushed whole)",
                   steps: [{ service, _ in service.markAllDirtyForResync() }, { $0.edit($1, text: "New") }], expected: []),
            SetRow(name: "a delete leaves the set alone",
                   steps: [{ $0.edit($1, text: "New") }, { service, id in _ = service.deleteAnnotation(id: id) }], expected: [.text]),
        ]
        for row in rows {
            let id = try makeNote(withClip: row.withClip)
            if row.cleanFirst { service.markAllClean() }
            for (index, step) in row.steps.enumerated() {
                if index == row.steps.count - 1, row.lastStepWritesNothing {
                    let before = try stored(id)
                    let (updatedAt, dirty, raw) = (before.updatedAt, before.isDirty, before.editedFieldsRaw)
                    step(service, id)
                    let after = try stored(id)
                    XCTAssertEqual(after.updatedAt, updatedAt, "\(row.name): the edit time did not move")
                    XCTAssertEqual(after.isDirty, dirty, "\(row.name): the flag did not move")
                    XCTAssertEqual(after.editedFieldsRaw, raw, "\(row.name): the set did not move")
                } else {
                    step(service, id)
                }
            }
            XCTAssertEqual(try stored(id).editedFields, row.expected, row.name)
            if row.expected.isEmpty, row.lastStepWritesNothing {
                XCTAssertFalse(try stored(id).isDirty, "\(row.name): and the note stays clean")
            }
            // Next row starts from an empty store.
            for note in try context.fetch(FetchDescriptor<Annotation>()) { context.delete(note) }
            try context.save()
        }
    }

    func test_editedFieldsOptionSet() {
        XCTAssertEqual(AnnotationEditedFields.all.rawValue, 31)
        XCTAssertFalse(AnnotationEditedFields([]).isPartial, "none is not partial")
        XCTAssertFalse(AnnotationEditedFields.all.isPartial, "all is not partial")
        XCTAssertTrue(AnnotationEditedFields.text.isPartial)
        XCTAssertTrue(AnnotationEditedFields([.text, .color, .tags, .time]).isPartial)
    }

    // MARK: - Is there a note a pulled row can merge into

    func test_hasMergeableEdits_table() throws {
        let parked = "https://example.com/parked.mp3"
        let rows: [(name: String, arrange: (String) throws -> Void, expected: Bool)] = [
            ("a partly edited note", { _ in }, true),
            ("a clean note", { id in self.service.markAllClean(); _ = id }, false),
            ("a new note (all fields)", { id in try self.stored(id).editedFields = .all }, false),
            ("a note dirtied by an older build or the heal (unknown set)", { id in try self.stored(id).editedFields = [] }, false),
            ("a deleted note", { id in _ = self.service.deleteAnnotation(id: id) }, false),
            ("a partly edited note on a parked episode", { id in try self.stored(id).episodeUrl = parked }, false),
        ]
        for row in rows {
            let id = try makeNote()
            service.markAllClean()
            XCTAssertTrue(service.updateAnnotation(id: id, noteText: "Edited", color: "red", tags: ["a"]), row.name)
            try row.arrange(id)
            XCTAssertEqual(service.hasMergeableEdits(excludingEpisodeUrls: [parked]), row.expected, row.name)
            for note in try context.fetch(FetchDescriptor<Annotation>()) { context.delete(note) }
            try context.save()
        }
    }

    // MARK: - applyDelta: the fields this device did not touch come from the row

    private struct MergeRow {
        let name: String
        let edited: AnnotationEditedFields
        var webClip: (Double, Double)? = (200, 230)
    }

    func test_applyDelta_mergesTheFieldsThisDeviceDidNotTouch() throws {
        let rows = [
            MergeRow(name: "text edited here", edited: [.text]),
            MergeRow(name: "time edited here", edited: [.time]),
            MergeRow(name: "clip and colour edited here", edited: [.clip, .color]),
            MergeRow(name: "text edited here, clip removed on the web", edited: [.text], webClip: nil),
            MergeRow(name: "tags edited here", edited: [.tags]),
        ]
        for row in rows {
            let id = try makeNote()
            service.markAllClean()
            let note = try stored(id)
            let (syncedAt, updatedAt) = (note.syncedAt, Date(timeIntervalSince1970: 1_790_330_400))
            note.updatedAt = updatedAt
            note.isDirty = true
            note.editedFields = row.edited
            try context.save()

            let merged = service.applyDelta([self.webRow(id, clip: row.webClip)])

            let after = try stored(id)
            XCTAssertEqual(merged, 1, "\(row.name): one note merged")
            XCTAssertEqual(after.noteText, row.edited.contains(.text) ? "Original" : "Web text", "\(row.name): text")
            XCTAssertEqual(after.color, row.edited.contains(.color) ? "red" : "blue", "\(row.name): colour")
            XCTAssertEqual(after.tags, row.edited.contains(.tags) ? ["a"] : ["web"], "\(row.name): tags")
            XCTAssertEqual(after.timestampSec, row.edited.contains(.time) ? 10 : 99, "\(row.name): time")
            let clip = row.edited.contains(.clip) ? (100.0, 130.0) as (Double, Double)? : row.webClip
            XCTAssertEqual(after.transcriptStartSec, clip?.0, "\(row.name): clip start")
            XCTAssertEqual(after.transcriptEndSec, clip?.1, "\(row.name): clip end")
            XCTAssertEqual(after.transcriptText, "Web quote", "\(row.name): the quote is the server's (R-31e: the push replaces the whole row)")
            XCTAssertTrue(after.isDirty, "\(row.name): still to be pushed")
            XCTAssertEqual(after.updatedAt, updatedAt, "\(row.name): the edit time is this device's")
            XCTAssertEqual(after.editedFields, row.edited, "\(row.name): the set is unchanged")
            XCTAssertEqual(after.syncedAt, syncedAt, "\(row.name): not marked synced")
            XCTAssertEqual(after.chapterTitle, "Chapter", "\(row.name): the chapter is left alone")
            XCTAssertEqual(after.episodeTitle, "Episode", "\(row.name): the episode snapshot is left alone")
            for note in try context.fetch(FetchDescriptor<Annotation>()) { context.delete(note) }
            try context.save()
        }
    }

    func test_applyDelta_leavesADirtyNoteWhole_whenItsSetIsEmptyOrAll() throws {
        for edited in [AnnotationEditedFields([]), .all] {
            let id = try makeNote()
            let note = try stored(id)
            note.editedFields = edited
            try context.save()

            let merged = service.applyDelta([webRow(id)])

            let after = try stored(id)
            XCTAssertEqual(merged, 0, "set \(edited.rawValue): nothing merged")
            XCTAssertEqual(after.noteText, "Original", "set \(edited.rawValue): the note is untouched")
            XCTAssertEqual(after.timestampSec, 10)
            XCTAssertEqual(after.color, "red")
            XCTAssertEqual(after.transcriptStartSec, 100)
            XCTAssertTrue(after.isDirty)
            XCTAssertEqual(after.editedFields, edited)
            for note in try context.fetch(FetchDescriptor<Annotation>()) { context.delete(note) }
            try context.save()
        }
    }

    func test_applyDelta_neverMergesATombstone_eitherWay() throws {
        // A local tombstone against a live row: not revived, not merged.
        let deletedId = try makeNote()
        service.markAllClean()
        XCTAssertTrue(service.updateAnnotation(id: deletedId, noteText: "Edited", color: "red", tags: ["a"]))
        XCTAssertTrue(service.deleteAnnotation(id: deletedId))
        XCTAssertEqual(try stored(deletedId).editedFields, [.text], "precondition: a partial set on a tombstone")
        XCTAssertEqual(service.applyDelta([webRow(deletedId)]), 0)
        let tombstone = try stored(deletedId)
        XCTAssertTrue(tombstone.isSoftDeleted, "still deleted here")
        XCTAssertEqual(tombstone.noteText, "Edited", "and not merged")
        XCTAssertEqual(tombstone.timestampSec, 10)
        XCTAssertTrue(tombstone.isDirty)

        // A live partial edit against a tombstone row: kept, not deleted by the row.
        let liveId = try makeNote(episodeUrl: "https://example.com/other.mp3")
        service.markAllClean()
        XCTAssertTrue(service.updateAnnotation(id: liveId, noteText: "Edited", color: "red", tags: ["a"]))
        XCTAssertEqual(service.applyDelta([webRow(liveId, deleted: true)]), 0)
        let live = try stored(liveId)
        XCTAssertFalse(live.isSoftDeleted)
        XCTAssertEqual(live.noteText, "Edited")
        XCTAssertTrue(live.isDirty)
        XCTAssertEqual(live.editedFields, [.text])
    }

    /// R-31(c): `GET /annotations?since=` is inclusive (`updated_at >= since`), so the newest row comes back on the next
    /// pull. Merging it again changes nothing and is not counted as a merge.
    func test_applyDelta_reapplyingTheSameRow_changesNothing() throws {
        let id = try makeNote()
        service.markAllClean()
        XCTAssertTrue(service.updateAnnotation(id: id, noteText: "Local edit", color: "red", tags: ["a"]))
        let edited = try stored(id)
        let updatedAt = edited.updatedAt

        XCTAssertEqual(service.applyDelta([webRow(id)]), 1, "the first apply merges")
        let afterFirst = try stored(id)
        let snapshot = (afterFirst.timestampSec, afterFirst.color, afterFirst.tags, afterFirst.transcriptStartSec, afterFirst.transcriptText)

        XCTAssertEqual(service.applyDelta([webRow(id)]), 0, "the same row again is not a second merge")
        let afterSecond = try stored(id)
        XCTAssertEqual(afterSecond.noteText, "Local edit", "the local edit is kept")
        XCTAssertEqual(afterSecond.editedFields, [.text], "and so is its set")
        XCTAssertEqual(afterSecond.updatedAt, updatedAt)
        XCTAssertTrue(afterSecond.isDirty)
        XCTAssertEqual(afterSecond.timestampSec, snapshot.0)
        XCTAssertEqual(afterSecond.color, snapshot.1)
        XCTAssertEqual(afterSecond.tags, snapshot.2)
        XCTAssertEqual(afterSecond.transcriptStartSec, snapshot.3)
        XCTAssertEqual(afterSecond.transcriptText, snapshot.4)
    }
}

private extension AnnotationService {
    /// `updateAnnotation` with the stored note's own values for whatever the caller leaves out: a save that changes
    /// only what the caller names. The fixture is `makeNote`'s: "Original", red, tag `a`.
    @discardableResult
    func edit(_ id: String, text: String = "Original", color: String? = "red", tags: [String] = ["a"],
              time: Double? = nil, clip: NoteClipEdit = .unchanged) -> Bool {
        updateAnnotation(id: id, noteText: text, color: color, tags: tags, timestampSec: time, clip: clip)
    }
}

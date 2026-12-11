import XCTest
import SwiftData
@testable import YourPods

/// A soft-delete is the only record that a note was deleted until the server confirms it, so
/// it has to read back from any instance and survive every later save of the same note.
@MainActor
final class AnnotationSoftDeleteStorageTests: XCTestCase {

    private var modelContainer: ModelContainer!
    private var modelContext: ModelContext!

    override func setUp() async throws {
        try await super.setUp()
        modelContainer = try! ModelContainer(
            for: Schema([Annotation.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        modelContext = modelContainer.mainContext
    }

    override func tearDown() async throws {
        modelContainer = nil
        modelContext = nil
        try await super.tearDown()
    }

    @MainActor
    func test_aSoftDelete_readsBackEverywhere_andSurvivesALaterSaveOfTheNote() throws {
        modelContext.insert(Annotation(episodeUrl: "https://example.com/ep.mp3",
                                       podcastUrl: "https://example.com/feed.xml",
                                       timestampSec: 42, noteText: "Note"))
        try modelContext.save()

        let note = try XCTUnwrap(modelContext.fetch(FetchDescriptor<Annotation>()).first)
        note.isSoftDeleted = true
        try modelContext.save()

        XCTAssertTrue(note.isSoftDeleted, "the instance just saved")
        XCTAssertTrue(try XCTUnwrap(modelContext.fetch(FetchDescriptor<Annotation>()).first).isSoftDeleted,
                      "a refetch in the same context")
        XCTAssertTrue(try XCTUnwrap(ModelContext(modelContainer).fetch(FetchDescriptor<Annotation>()).first).isSoftDeleted,
                      "a fresh context")

        note.isDirty = false   // what a push confirmation does
        try modelContext.save()
        XCTAssertEqual(try ModelContext(modelContainer).fetchCount(FetchDescriptor<Annotation>(
            predicate: #Predicate { $0.isSoftDeleted })), 1, "a later save of the note keeps it deleted")
    }
}

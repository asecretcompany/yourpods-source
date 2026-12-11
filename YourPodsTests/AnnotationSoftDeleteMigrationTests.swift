import XCTest
import SwiftData
@testable import YourPods

/// `Annotation.deleted` became `isSoftDeleted` (26.9). The store is migrated by SwiftData's
/// automatic lightweight migration, and a container that fails to open with a migration error
/// makes `YourPodsApp.openStore` delete the WHOLE store — podcasts, episodes and notes — so the
/// upgrade is proven here, on disk, from the schema the previous build shipped.
final class AnnotationSoftDeleteMigrationTests: XCTestCase {

    private var storeDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        storeDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnnotationSoftDeleteMigration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: storeDirectory)
        storeDirectory = nil
        try super.tearDownWithError()
    }

    @MainActor
    func test_Scenario_upgradingAStoreFromTheDeletedNamedSchema_keepsEveryNoteAndItsSoftDelete() throws {
        let storeURL = storeDirectory.appendingPathComponent("default.store")
        let notes: [(id: String, softDeleted: Bool, dirty: Bool)] = [
            ("an unpushed delete", true, true),
            ("a delete the server confirmed", true, false),
            ("a live note", false, false),
        ]

        // The previous build's schema: the same Podcast and Episode, and Annotation as it was.
        do {
            let previous = try ModelContainer(
                for: Schema([Podcast.self, Episode.self, AnnotationSchemaBeforeSoftDeleteRename.Annotation.self]),
                configurations: [ModelConfiguration(url: storeURL)]
            )
            XCTAssertTrue(previous.schema.entities.contains { $0.name == "Annotation" },
                          "precondition: the fixture is the same entity the store holds")
            let context = previous.mainContext
            context.insert(Podcast(url: "https://example.com/feed.xml", title: "Show"))
            context.insert(Episode(guid: "episode-1", title: "Episode"))
            for note in notes {
                context.insert(AnnotationSchemaBeforeSoftDeleteRename.Annotation(
                    annotationId: note.id, deleted: note.softDeleted, isDirty: note.dirty))
            }
            try context.save()
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<AnnotationSchemaBeforeSoftDeleteRename.Annotation>(
                predicate: #Predicate { $0.deleted })), 2, "precondition: the old store holds two tombstones")
        }

        // This build's schema — the one `YourPodsApp` opens.
        let upgraded = try ModelContainer(
            for: Schema(YourPodsApp.persistentModelTypes),
            configurations: [ModelConfiguration(url: storeURL)]
        )
        let context = ModelContext(upgraded)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Podcast>()), 1, "the library survives the upgrade")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Episode>()), 1, "the library survives the upgrade")
        let migrated = try context.fetch(FetchDescriptor<Annotation>())
        for note in notes {
            let row = migrated.first { $0.annotationId == note.id }
            XCTAssertNotNil(row, "\(note.id): still in the store")
            XCTAssertEqual(row?.isSoftDeleted, note.softDeleted, "\(note.id): its soft-delete carried over")
            XCTAssertEqual(row?.isDirty, note.dirty, "\(note.id): its push state carried over")
        }
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Annotation>(predicate: #Predicate { $0.isSoftDeleted })), 2,
                       "the store column itself carried over")
    }
}

/// `Annotation` exactly as an earlier 26.9 build shipped it — a frozen fixture: never edit it to track the model.
enum AnnotationSchemaBeforeSoftDeleteRename {
    @Model
    final class Annotation {
        @Attribute(.unique) var annotationId: String
        var episodeUrl: String
        var podcastUrl: String
        var episodeGuid: String?
        var timestampSec: Double
        var noteText: String
        var chapterTitle: String?
        var chapterStartSec: Double?
        var transcriptText: String?
        var transcriptStartSec: Double?
        var transcriptEndSec: Double?
        var color: String?
        var tags: [String]
        var deleted: Bool
        var isDirty: Bool
        var createdAt: Date
        var updatedAt: Date
        var syncedAt: Date?
        var podcastTitle: String?
        var episodeTitle: String?
        var artUrl: String?
        var episodeDescription: String?
        var durationSec: Double?
        var transcriptUrl: String?

        init(annotationId: String, deleted: Bool, isDirty: Bool) {
            self.annotationId = annotationId
            self.episodeUrl = "https://example.com/ep.mp3"
            self.podcastUrl = "https://example.com/feed.xml"
            self.timestampSec = 42
            self.noteText = annotationId
            self.tags = []
            self.deleted = deleted
            self.isDirty = isDirty
            self.createdAt = Date()
            self.updatedAt = Date()
        }
    }
}

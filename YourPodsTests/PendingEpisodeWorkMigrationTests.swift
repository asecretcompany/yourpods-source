import XCTest
import SwiftData
@testable import YourPods

@MainActor
final class PendingEpisodeWorkMigrationTests: XCTestCase {
    func test_realPreDiscoverySchemaMigrates_withoutReplayingHistoricEpisodes() async throws {
        // This database was produced by the actual pre-change YourPods model. Never regenerate it
        // with today's Episode type: that would test reopening, not upgrading a shipped store.
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "legacy-discoveries", withExtension: "store"))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DiscoveryMigration-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("legacy.store")
        try FileManager.default.copyItem(at: fixture, to: storeURL)
        let schema = Schema(YourPodsApp.persistentModelTypes)
        let episodeSchema = try XCTUnwrap(schema.entities.first { $0.name == "Episode" })
        XCTAssertTrue(episodeSchema.properties.contains { $0.name == "pendingDiscoveryOwnerKey" },
                      "the new owner marker must be an optional persisted field, not a transient default")
        XCTAssertTrue(episodeSchema.properties.contains { $0.name == "pendingDiscoveryData" },
                      "the new payload must survive a fresh container")
        let migrated = try ModelContainer(for: schema, configurations: [ModelConfiguration(url: storeURL)])
        let context = ModelContext(migrated)
        let episodes = try context.fetch(FetchDescriptor<Episode>())
        XCTAssertEqual(episodes.count, 2)
        let expected: [(String, Int, Int, Bool)] = [
            ("legacy-progress", 321, 900, false), ("legacy-finished", 600, 600, true)
        ]
        for (guid, position, duration, played) in expected {
            let episode = try XCTUnwrap(episodes.first { $0.guid == guid })
            XCTAssertEqual(episode.listenedSeconds, position)
            XCTAssertEqual(episode.durationSeconds, duration)
            XCTAssertEqual(episode.isPlayed, played)
            XCTAssertEqual(episode.podcastUrl, "https://migration.example.test/feed.xml")
            XCTAssertNil(episode.pendingDiscoveryOwnerKey)
            XCTAssertNil(episode.pendingDiscoveryData)
        }
        let work = await SyncStore(container: migrated).pendingEpisodeWork(owner: "legacy-vault", limit: 100)
        XCTAssertTrue(work.isEmpty, "upgrading cannot auto-queue, download or notify the existing library")
    }
}

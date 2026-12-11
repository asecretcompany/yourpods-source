import XCTest
@testable import YourPods

// MARK: - Position Persistence Tests

@MainActor
final class PositionPersistenceTests: XCTestCase {

    private var fixture: AudioPersistenceFixture?
    private let queueKey = "savedQueue"
    private let currentItemKey = "savedCurrentItem"
    private let positionKey = "savedCurrentPosition"

    override func setUp() async throws {
        try await super.setUp()
        fixture = try AudioPersistenceFixture()
    }

    override func tearDown() async throws {
        try fixture?.cleanUp()
        fixture = nil
        try await super.tearDown()
    }

    private func makeItem(id: String, title: String = "Episode", positionSeconds: Int = 0) -> QueueItem {
        QueueItem(
            id: id,
            title: title,
            podcastTitle: "Podcast",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: positionSeconds,
            podcastUrl: "https://example.com/feed",
            pubDate: nil
        )
    }

    func test_persistQueue_updatesCurrentItemPositionSeconds() async throws {
        let fixture = try XCTUnwrap(fixture)
        // GIVEN: An AudioManager with a currentItem at positionSeconds=0
        // but currentPosition advanced to 500
        let manager = try await fixture.makeManager()
        manager.currentItem = makeItem(id: "ep-1", positionSeconds: 0)
        manager.testableSetPlaybackState(position: 500, duration: 3600)

        // WHEN: Triggering persist by mutating the queue
        manager.appendToQueue([makeItem(id: "ep-2")])

        // THEN: The saved currentItem should have positionSeconds=500
        _ = try await manager.flushQueuePersistence()
        let restored = try await fixture.makeManager()
        try await restored.restoreQueue()
        XCTAssertEqual(restored.currentItem?.positionSeconds, 500,
                       "persistQueue must update currentItem.positionSeconds from currentPosition before encoding")
    }

    func test_persistQueueToDisk_savesLatestPosition() async throws {
        let fixture = try XCTUnwrap(fixture)
        // GIVEN: An AudioManager with currentPosition at 750
        let manager = try await fixture.makeManager()
        manager.currentItem = makeItem(id: "ep-1")
        manager.testableSetPlaybackState(position: 750, duration: 3600)

        // WHEN: persistQueueToDisk is called
        manager.persistQueueToDisk()

        // THEN: the saved position should be 750 (or close)
        _ = try await manager.flushQueuePersistence()
        let restored = try await fixture.makeManager()
        try await restored.restoreQueue()
        XCTAssertEqual(restored.currentPosition, 750, accuracy: 1.0,
                       "persistQueueToDisk must save the latest position")
    }
}

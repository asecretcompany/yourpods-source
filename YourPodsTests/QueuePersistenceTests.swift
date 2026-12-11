import XCTest
@testable import YourPods

// MARK: - Queue Persistence Tests

@MainActor
final class QueuePersistenceTests: XCTestCase {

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

    private func makeItem(id: String, title: String = "Episode") -> QueueItem {
        QueueItem(
            id: id,
            title: title,
            podcastTitle: "Podcast",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 0,
            podcastUrl: "https://example.com/feed",
            pubDate: nil
        )
    }

    // MARK: - Round-trip

    func test_persistAndRestoreQueue_roundTrip() async throws {
        let fixture = try XCTUnwrap(fixture)
        // GIVEN: An AudioManager with items in the queue
        let manager = try await fixture.makeManager()
        let item1 = makeItem(id: "ep-1", title: "First Episode")
        let item2 = makeItem(id: "ep-2", title: "Second Episode")
        manager.appendToQueue([item1, item2])

        _ = try await manager.flushQueuePersistence()

        // WHEN: A fresh AudioManager restores the queue
        let restored = try await fixture.makeManager()
        try await restored.restoreQueue()

        // THEN: The restored queue matches
        XCTAssertEqual(restored.queue.count, 2, "Queue should survive persist/restore cycle")
        XCTAssertEqual(restored.queue[0].id, "ep-1")
        XCTAssertEqual(restored.queue[1].id, "ep-2")
        XCTAssertEqual(restored.queue[0].title, "First Episode")
    }

    // MARK: - CurrentItem preservation (the specific bug)

    func test_restoreQueue_doesNotDeleteCurrentItem() async throws {
        let fixture = try XCTUnwrap(fixture)
        // GIVEN: Both a queue and a currentItem are saved to UserDefaults
        let encoder = JSONEncoder()
        let queueItems = [makeItem(id: "q-1"), makeItem(id: "q-2")]
        let currentItem = makeItem(id: "current-1", title: "Now Playing")

        fixture.defaults.set(try encoder.encode(queueItems), forKey: queueKey)
        fixture.defaults.set(try encoder.encode(currentItem), forKey: currentItemKey)
        fixture.defaults.set(120.5, forKey: positionKey)

        // WHEN: restoreQueue is called
        let manager = try await fixture.makeManager()
        try await manager.restoreQueue()

        // THEN: Both queue AND currentItem should be restored
        XCTAssertEqual(manager.queue.count, 2, "Queue should be restored")
        XCTAssertNotNil(manager.currentItem, "currentItem must NOT be erased during restore")
        XCTAssertEqual(manager.currentItem?.id, "current-1")
        XCTAssertEqual(manager.currentItem?.title, "Now Playing")
    }

    // MARK: - Position persistence

    func test_persistQueue_savesCurrentItemAndPosition() async throws {
        let fixture = try XCTUnwrap(fixture)
        // GIVEN: An AudioManager with a currentItem
        let manager = try await fixture.makeManager()
        manager.currentItem = makeItem(id: "playing-1", title: "Active Episode")
        // Trigger persist by mutating the queue
        manager.appendToQueue([makeItem(id: "next-1")])

        // WHEN: The real write completes and a fresh manager reads it
        _ = try await manager.flushQueuePersistence()
        let restored = try await fixture.makeManager()
        try await restored.restoreQueue()

        // THEN: currentItem is persisted
        XCTAssertNotNil(restored.currentItem, "currentItem should be persisted")
        XCTAssertEqual(restored.currentItem?.id, "playing-1")
    }
}

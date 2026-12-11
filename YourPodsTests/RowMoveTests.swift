import XCTest
@testable import YourPods

@MainActor
final class RowMoveTests: XCTestCase {

    private func item(_ id: String) -> QueueItem {
        QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Podcast",
                  audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
                  durationSeconds: 3600, positionSeconds: 0,
                  podcastUrl: "https://example.com/feed", pubDate: nil)
    }

    override func setUp() async throws {
        try await super.setUp()
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDown() async throws {
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        try await super.tearDown()
    }

    func test_arguments_atTheEdgesAndTheMiddle() {
        // (index, direction, count) -> the `to` offset, or nil when the row can't move that way.
        // `to` counts positions before the row is taken out, so moving down one place is index + 2.
        let rows: [(Int, RowMove.Direction, Int, Int?)] = [
            (0, .up, 5, nil),       // EDGE: the first row can't go up
            (1, .up, 5, 0),
            (4, .up, 5, 3),
            (0, .down, 5, 2),
            (3, .down, 5, 5),
            (4, .down, 5, nil),     // EDGE: the last row can't go down
            (0, .down, 1, nil),     // EDGE: a one-row list
            (0, .up, 1, nil),
            (-1, .down, 5, nil),    // EDGE: not in the list
            (5, .up, 5, nil),
            (0, .down, 0, nil),     // EDGE: an empty list
        ]
        for (index, direction, count, to) in rows {
            let move = RowMove.arguments(at: index, direction, count: count)
            XCTAssertEqual(move?.to, to, "index \(index) \(direction) of \(count)")
            if to != nil { XCTAssertEqual(move?.from, IndexSet(integer: index), "index \(index) \(direction) of \(count)") }
        }
    }

    func test_available_listsTheDirectionsARowCanMove() {
        let rows: [(Int, Int, [RowMove.Direction])] = [
            (0, 3, [.down]), (1, 3, [.up, .down]), (2, 3, [.up]), (0, 1, []), (0, 0, []), (7, 3, []),
        ]
        for (index, count, expected) in rows {
            XCTAssertEqual(RowMove.available(at: index, count: count), expected, "index \(index) of \(count)")
        }
    }

    /// Scenario: applying the arguments to a real queue reorders it and never touches what is playing.
    func test_aMoveReordersTheQueue_andLeavesTheCurrentItemAlone() async throws {
        let manager = AudioManager()
        try await manager.awaitQueueRestoration()
        manager.currentItem = item("playing")
        manager.appendToQueue([item("a"), item("b"), item("c")])

        // (index, direction, the queue's ids afterwards)
        let steps: [(Int, RowMove.Direction, [String])] = [
            (1, .up, ["b", "a", "c"]),
            (0, .down, ["a", "b", "c"]),
            (2, .down, ["a", "b", "c"]),    // EDGE: the last row, no change
            (0, .up, ["a", "b", "c"]),      // EDGE: the first row, no change
            (2, .up, ["a", "c", "b"]),
        ]
        for (index, direction, expected) in steps {
            if let move = RowMove.arguments(at: index, direction, count: manager.queue.count) {
                manager.moveQueueItems(from: move.from, to: move.to)
            }
            XCTAssertEqual(manager.queue.map(\.id), expected, "index \(index) \(direction)")
            XCTAssertEqual(manager.currentItem?.id, "playing", "a move must not touch the playing item")
        }
    }

    /// Identity gestures resolve against the live queue and use its existing notification path.
    func test_identityMove_reordersUpcomingItemsAndNotifiesOnce() async throws {
        let manager = AudioManager()
        try await manager.awaitQueueRestoration()
        manager.currentItem = item("playing")
        manager.appendToQueue([item("a"), item("b"), item("c")])

        var membershipChanges = 0
        manager.onQueueMembershipChanged = { membershipChanges += 1 }
        let liveIDs = manager.queue.map(\.id)
        let currentItemBeforeMove = manager.currentItem
        guard let move = IdentityReorder.arguments(moving: ["c"], before: "a", in: liveIDs) else {
            XCTFail("Expected the current queue identities to map")
            return
        }

        manager.moveQueueItems(from: move.from, to: move.to)

        XCTAssertEqual(manager.queue.map(\.id), ["c", "a", "b"])
        XCTAssertEqual(manager.currentItem, currentItemBeforeMove)
        XCTAssertEqual(membershipChanges, 1)
    }

    func test_staleAndNoOpIdentityMoves_doNotNotifyOrChangeTheQueue() async throws {
        let manager = AudioManager()
        try await manager.awaitQueueRestoration()
        let currentItem = item("playing")
        manager.currentItem = currentItem
        manager.appendToQueue([item("a"), item("b"), item("c")])

        var membershipChanges = 0
        manager.onQueueMembershipChanged = { membershipChanges += 1 }
        let originalIDs = manager.queue.map(\.id)
        let currentItemBeforeRejectedEvents = manager.currentItem
        let rejectedEvents: [([String], String?)] = [(["removed"], nil), (["b"], "c")]
        for (sources, destination) in rejectedEvents {
            if let move = IdentityReorder.arguments(moving: sources, before: destination, in: manager.queue.map(\.id)) {
                manager.moveQueueItems(from: move.from, to: move.to)
            }
        }

        XCTAssertEqual(manager.queue.map(\.id), originalIDs)
        XCTAssertEqual(manager.currentItem, currentItemBeforeRejectedEvents)
        XCTAssertEqual(manager.currentItem, currentItem)
        XCTAssertEqual(membershipChanges, 0)
    }
}

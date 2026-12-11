import XCTest
@testable import YourPods

final class QueueDropPlacementMacTests: XCTestCase {
    private func item(_ id: String, feed: String = "https://example.com/feed") -> QueueItem {
        QueueItem(id: id, title: id, podcastTitle: "Podcast", audioUrl: "https://example.com/\(id).mp3",
                  artworkUrl: nil, durationSeconds: 600, podcastUrl: feed, pubDate: nil)
    }

    func test_mixedDrop_preservesIncomingOrderAndSavedTwin() {
        let a = item("a"), b = item("b"), x = item("x")
        var twin = item("c")
        twin.positionSeconds = 123
        twin.localFileUrl = URL(fileURLWithPath: "/saved/c.mp3")
        twin.authHeaders = ["Authorization": "Basic saved"]
        twin.chaptersJSON = "[]"
        twin.transcriptUrl = "https://example.com/c.vtt"
        twin.playbackSpeed = 1.5
        twin.privacyMode = true
        twin.startSec = 10
        twin.endSec = 30
        XCTAssertEqual(QueueDropPlacement.result(in: [a, b, twin], incoming: [item("c"), x],
            before: "b", currentID: "current"), [a, twin, x, b])
    }

    func test_endDrop_movesExistingBatchInSourceOrderAndAcceptsEmptyQueue() {
        let a = item("a"), b = item("b"), c = item("c"), x = item("x")
        XCTAssertEqual(QueueDropPlacement.result(in: [a, b, c], incoming: [a, c],
            before: nil, currentID: nil), [b, a, c])
        XCTAssertEqual(QueueDropPlacement.result(in: [], incoming: [x],
            before: nil, currentID: nil), [x])
    }

    func test_invalidOrUnchangedDrop_isRejectedAtomically() {
        let a = item("a"), b = item("b"), c = item("c"), x = item("x")
        var segment = item("segment")
        segment.startSec = 10
        segment.endSec = 30
        let cases: [([QueueItem], [QueueItem], String?, String?)] = [
            ([a, b, c], [], "b", nil),
            ([a, b, c], [x, x], "b", nil),
            ([a, b, a], [x], "b", nil),
            ([a, b, c], [x, segment], "b", nil),
            ([a, b, c], [x, item("current")], "b", "current"),
            ([a, b, c], [x], "gone", nil),
            ([a, b, c], [x, b], "b", nil),
            ([a, b, c], [x, item("c", feed: "https://other.example/feed")], "b", nil),
            ([a, b, c], [c], nil, nil)
        ]
        for (queue, incoming, destination, current) in cases {
            XCTAssertNil(QueueDropPlacement.result(in: queue, incoming: incoming,
                before: destination, currentID: current))
        }
    }
}

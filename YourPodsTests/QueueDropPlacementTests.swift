import XCTest
@testable import YourPods

final class QueueDropPlacementTests: XCTestCase {
    private func item(_ id: String, feed: String = "https://example.com/feed") -> QueueItem {
        QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Podcast",
                  audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
                  durationSeconds: 600, podcastUrl: feed, pubDate: nil)
    }

    // Catches reversed incoming order, wrong insertion anchors and removal-index errors.
    func test_placement_preservesIncomingAndUntouchedOrder() {
        let a = item("a"), b = item("b"), c = item("c"), x = item("x"), y = item("y")
        let cases: [(String, [QueueItem], [QueueItem], String?, [QueueItem])] = [
            ("new batch before b", [a, b, c], [x, y], "b", [a, x, y, b, c]),
            ("existing c before b", [a, b, c], [c], "b", [a, c, b]),
            ("mixed existing and new", [a, b, c], [c, x], "b", [a, c, x, b]),
            ("existing batch to end", [a, b, c], [a, c], nil, [b, a, c]),
            ("empty queue", [], [x], nil, [x])
        ]
        for (name, queue, incoming, destination, expected) in cases {
            XCTAssertEqual(QueueDropPlacement.result(in: queue, incoming: incoming,
                before: destination, currentID: nil), expected, name)
        }
    }

    // Catches partial commits and every invalid event that must leave the live queue alone.
    func test_invalidAndUnchangedEvents_areRejectedAtomically() {
        let a = item("a"), b = item("b"), c = item("c"), x = item("x")
        var segment = item("segment")
        segment.startSec = 10
        segment.endSec = 30
        let collision = item("c", feed: "https://other.example/feed")
        let cases: [(String, [QueueItem], [QueueItem], String?, String?)] = [
            ("empty incoming", [a, b, c], [], "b", nil),
            ("duplicate incoming", [a, b, c], [x, x], "b", nil),
            ("duplicate queue", [a, b, a], [x], "b", nil),
            ("incoming segment", [a, b, c], [x, segment], "b", nil),
            ("current source", [a, b, c], [x, item("current")], "b", "current"),
            ("unknown destination", [a, b, c], [x], "gone", nil),
            ("destination among existing sources", [a, b, c], [x, b], "b", nil),
            ("destination among new sources", [a, b, c], [x], "x", nil),
            ("different-feed GUID collision", [a, b, c], [x, collision], "b", nil),
            ("unchanged c to end", [a, b, c], [c], nil, nil)
        ]
        for (name, queue, incoming, destination, current) in cases {
            XCTAssertNil(QueueDropPlacement.result(in: queue, incoming: incoming,
                before: destination, currentID: current), name)
        }
    }

    // Catches replacing a queued twin with freshly prepared metadata or progress.
    func test_existingTwin_isPreservedVerbatimIncludingRuntimeFieldsAndClipBounds() throws {
        let a = item("a"), b = item("b")
        var twin = QueueItem(id: "c", title: "Saved title", podcastTitle: "Saved podcast",
            audioUrl: "https://saved.example/audio.mp3", artworkUrl: "https://saved.example/art.jpg",
            durationSeconds: 900, positionSeconds: 123, podcastUrl: "https://example.com/feed",
            pubDate: Date(timeIntervalSince1970: 123456), podcastAuthor: "Author",
            chaptersUrl: "https://saved.example/chapters.json", transcriptUrl: "https://saved.example/transcript.vtt",
            transcriptType: "text/vtt", episodeDescription: "Saved description", chaptersJSON: "[]",
            skipIntroSeconds: 12, skipOutroSeconds: 34, playbackSpeed: 1.75, privacyMode: true,
            fallbackArtworkUrl: "https://saved.example/logo.jpg", startSec: 10, endSec: 30)
        twin.localFileUrl = URL(fileURLWithPath: "/saved/c.mp3")
        twin.authHeaders = ["Authorization": "Basic saved"]
        twin.isPlayed = true
        let candidate = item("c")
        XCTAssertNil(candidate.startSec)
        XCTAssertNil(candidate.endSec)
        let result = try XCTUnwrap(QueueDropPlacement.result(in: [a, b, twin],
            incoming: [candidate], before: "b", currentID: nil))
        XCTAssertEqual(result, [a, twin, b])
    }

    func test_matchingTwinAlreadyAtDestination_isUnchangedDespiteCandidateMetadata() {
        var twin = item("c")
        twin.positionSeconds = 120
        XCTAssertNil(QueueDropPlacement.result(in: [item("a"), twin], incoming: [item("c")],
            before: nil, currentID: nil))
    }
}

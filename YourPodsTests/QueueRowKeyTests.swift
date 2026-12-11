import XCTest
@testable import YourPods

final class QueueRowKeyTests: XCTestCase {

    private let source = UltraRunSource(
        episodeGuid: "ep-1", podcastUrl: "https://feed.example.com/rss", audioUrl: "https://cdn.example.com/ep1.mp3",
        episodeTitle: "The Episode", podcastTitle: "The Show", artworkUrl: nil, durationSeconds: 3600)

    private func clip(_ id: String, start: Int) throws -> QueueClip {
        try XCTUnwrap(QueueClip(id: id, title: "c", startSec: start, endSec: start + 60, parts: nil, episodeGuid: "ep-1"))
    }

    func test_rowKey_isTheClipIdForAClipRow_andTheIdOtherwise() throws {
        let episodeRow = QueueItem(id: "ep-1", title: "The Episode", podcastTitle: "The Show",
                                   audioUrl: source.audioUrl, artworkUrl: nil, durationSeconds: 3600,
                                   podcastUrl: source.podcastUrl, pubDate: nil)
        let first = QueueItem.clipRow(try clip("ultra-moment:a", start: 10), source: source)
        let second = QueueItem.clipRow(try clip("ultra-moment:b", start: 200), source: source)

        XCTAssertEqual(QueueRowKey.of(episodeRow), "ep-1")
        XCTAssertEqual(QueueRowKey.of(first), "ultra-moment:a")
        XCTAssertEqual(first.audioUrl, episodeRow.audioUrl, "the same episode")
        XCTAssertEqual(Set([QueueRowKey.of(episodeRow), QueueRowKey.of(first), QueueRowKey.of(second)]).count, 3,
                       "an episode and two of its clips are three rows")
    }
}

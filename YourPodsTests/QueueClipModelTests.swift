import XCTest
@testable import YourPods

/// The clip row model: a clip is a `QueueItem` carrying a `queueClip`,
/// keyed by its clip id, never a segment and never a run part.
final class QueueClipModelTests: XCTestCase {

    private let audio = "https://cdn.example.com/ep1.mp3"

    private var source: UltraRunSource {
        UltraRunSource(episodeGuid: "ep-guid-1", podcastUrl: "https://feed.example.com/rss", audioUrl: audio,
                       episodeTitle: "The Episode", podcastTitle: "The Show",
                       artworkUrl: "https://cdn.example.com/art.jpg", durationSeconds: 3600)
    }

    private func moment(guid: String? = "ep-guid-1") throws -> QueueClip {
        try XCTUnwrap(QueueClip(id: "ultra-moment:m1", title: "A moment", startSec: 110, endSec: 420,
                                parts: nil, episodeGuid: guid))
    }

    private func topic(guid: String? = "ep-guid-1") throws -> QueueClip {
        try XCTUnwrap(QueueClip(id: "ultra-topic:t1", title: "A topic", startSec: 110, endSec: 2100,
                                parts: [QueueClipPart(startSec: 110, endSec: 420),
                                        QueueClipPart(startSec: 1800, endSec: 2100)],
                                episodeGuid: guid))
    }

    // MARK: - Persistence

    func test_aClipRow_roundTripsThroughPersistence() throws {
        let rows = [QueueItem.clipRow(try moment(), source: source), QueueItem.clipRow(try topic(), source: source)]
        let data = try JSONEncoder().encode(rows)
        let back = try JSONDecoder().decode([QueueItem].self, from: data)
        XCTAssertEqual(back, rows)
        XCTAssertEqual(back.map { $0.queueClip?.kind }, [.moment, .topic])
        XCTAssertEqual(back[1].queueClip?.parts?.count, 2)
    }

    func test_aQueueItemSavedBeforeClips_decodesWithNoClip() throws {
        let json = """
        {"id":"ep-1","title":"T","podcastTitle":"P","audioUrl":"https://x.example.com/a.mp3",
         "durationSeconds":60,"positionSeconds":5,"podcastUrl":"https://x.example.com/feed"}
        """
        let item = try JSONDecoder().decode(QueueItem.self, from: Data(json.utf8))
        XCTAssertNil(item.queueClip)
        XCTAssertFalse(item.isClipRow)
        XCTAssertEqual(item.upNextTitle, "T")
        XCTAssertNil(item.episodeOfClip)
    }

    // MARK: - What a clip row is not

    func test_aClipRow_isNotASegment_norARunPart() throws {
        let row = QueueItem.clipRow(try topic(), source: source)
        XCTAssertTrue(row.isClipRow)
        XCTAssertEqual(row.id, "ultra-topic:t1")
        XCTAssertFalse(row.isPlaylistSegment)
        XCTAssertFalse(row.isUltraRunPart)
        XCTAssertNil(row.startSec)
        XCTAssertNil(row.endSec)
        XCTAssertNil(row.pubDate)
        XCTAssertFalse(row.privacyMode)
        var publicRow = row
        publicRow.isPrivateFeed = false
        XCTAssertFalse(publicRow.canPublishSystemFeedIdentity, "a clip row never publishes a system feed identity")
        var episode = QueueItem.clipRow(try topic(), source: source).episodeOfClip
        episode?.isPrivateFeed = false
        XCTAssertEqual(episode?.canPublishSystemFeedIdentity, true, "its episode still can")
    }

    func test_aClipRow_takesItsEpisodeFieldsFromTheSource_andItsTitleFromTheClip() throws {
        let row = QueueItem.clipRow(try moment(), source: source)
        XCTAssertEqual(row.title, "The Episode")
        XCTAssertEqual(row.upNextTitle, "A moment")
        XCTAssertEqual(row.podcastTitle, "The Show")
        XCTAssertEqual(row.audioUrl, audio)
        XCTAssertEqual(row.podcastUrl, "https://feed.example.com/rss")
        XCTAssertEqual(row.artworkUrl, "https://cdn.example.com/art.jpg")
        XCTAssertEqual(row.durationSeconds, 3600)
    }

    // MARK: - The kind comes from the prefix

    func test_queueClipInit_kindComesFromThePrefix() {
        let cases: [(id: String, kind: QueueClip.Kind?)] = [
            ("ultra-moment:a", .moment), ("ultra-topic:b", .topic),
            ("", nil), ("playback-segment:x", nil), ("ultra-chapter:c", nil),
        ]
        for c in cases {
            let clip = QueueClip(id: c.id, title: "t", startSec: 0, endSec: 10, parts: nil, episodeGuid: nil)
            XCTAssertEqual(clip?.kind, c.kind, "id \"\(c.id)\"")
        }
    }

    // MARK: - Conversion to a run

    func test_ultraRunFromQueueClip() {
        let parts = { (ranges: [(Int, Int)]) in ranges.map { QueueClipPart(startSec: $0.0, endSec: $0.1) } }
        let cases: [(name: String, clip: QueueClip?, partCount: Int?)] = [
            ("valid moment", QueueClip(id: "ultra-moment:a", title: "m", startSec: 10, endSec: 20, parts: nil, episodeGuid: nil), 1),
            ("valid topic", QueueClip(id: "ultra-topic:b", title: "t", startSec: 110, endSec: 2100,
                                      parts: parts([(110, 420), (1800, 2100)]), episodeGuid: nil), 2),
            ("moment end == start", QueueClip(id: "ultra-moment:a", title: "m", startSec: 10, endSec: 10, parts: nil, episodeGuid: nil), nil),
            ("moment negative start", QueueClip(id: "ultra-moment:a", title: "m", startSec: -1, endSec: 10, parts: nil, episodeGuid: nil), nil),
            ("topic out of order", QueueClip(id: "ultra-topic:b", title: "t", startSec: 0, endSec: 900,
                                             parts: parts([(500, 900), (0, 100)]), episodeGuid: nil), nil),
            ("topic seven parts", QueueClip(id: "ultra-topic:b", title: "t", startSec: 0, endSec: 700,
                                            parts: parts((0..<7).map { ($0 * 100, $0 * 100 + 50) }), episodeGuid: nil), nil),
            ("topic no parts", QueueClip(id: "ultra-topic:b", title: "t", startSec: 0, endSec: 700, parts: nil, episodeGuid: nil), nil),
        ]
        for c in cases {
            guard let clip = c.clip else { XCTFail("\(c.name): clip did not build"); continue }
            let run = UltraRun(queueClip: clip)
            XCTAssertEqual(run?.parts.count, c.partCount, c.name)
            if let run {
                XCTAssertEqual(run.clipId, clip.id, c.name)
                XCTAssertEqual(run.title, clip.title, c.name)
                XCTAssertEqual(run.kind, clip.kind == .moment ? .moment : .topic, c.name)
            }
        }
    }

    func test_queueClipFromRun_takesOuterBoundsFromTheParts() throws {
        let topicRun = try XCTUnwrap(UltraRun(queueClip: try topic()))
        let fromTopic = QueueClip(run: topicRun, episodeGuid: "g")
        XCTAssertEqual(fromTopic, try topic(guid: "g"))

        let momentRun = try XCTUnwrap(UltraRun(queueClip: try moment()))
        let fromMoment = QueueClip(run: momentRun, episodeGuid: nil)
        XCTAssertEqual(fromMoment, try moment(guid: nil))
        XCTAssertNil(fromMoment.parts, "a moment carries no parts")
    }

    // MARK: - The episode behind a clip

    func test_EDGE_aClipRowWithNoEpisodeGuid_namesItsEpisodeByAudioUrl() throws {
        let row = QueueItem.clipRow(try moment(guid: nil), source: source)
        XCTAssertEqual(UltraRunSource(queueItem: row)?.episodeGuid, audio)
        XCTAssertEqual(row.episodeOfClip?.id, audio)
    }

    func test_aClipRowWithAnEpisodeGuid_namesItsEpisodeByThatGuid() throws {
        var row = QueueItem.clipRow(try moment(), source: source)
        row.positionSeconds = 77
        let episode = try XCTUnwrap(row.episodeOfClip)
        XCTAssertEqual(episode.id, "ep-guid-1")
        XCTAssertNil(episode.queueClip)
        XCTAssertFalse(episode.isClipRow)
        XCTAssertEqual(episode.positionSeconds, 0)
        XCTAssertEqual(episode.audioUrl, audio)
        XCTAssertEqual(episode.title, "The Episode")

        let runSource = try XCTUnwrap(UltraRunSource(queueItem: row))
        XCTAssertEqual(runSource.episodeGuid, "ep-guid-1")
        XCTAssertEqual(runSource.audioUrl, audio)
        XCTAssertEqual(runSource.episodeTitle, "The Episode")
        XCTAssertEqual(runSource.podcastTitle, "The Show")
        XCTAssertEqual(runSource.podcastUrl, "https://feed.example.com/rss")
        XCTAssertEqual(runSource.durationSeconds, 3600)
        XCTAssertNil(runSource.measuredDurationSec)
    }

    func test_runSourceFromQueueItem_isNilForAnEpisodeRow_andForAClipWithNoAudio() throws {
        let episodeRow = QueueItem(id: "e", title: "T", podcastTitle: "P", audioUrl: audio, artworkUrl: nil,
                                   durationSeconds: nil, podcastUrl: "u", pubDate: nil)
        XCTAssertNil(UltraRunSource(queueItem: episodeRow))
        var noAudio = QueueItem(id: "x", title: "T", podcastTitle: "P", audioUrl: "", artworkUrl: nil,
                                durationSeconds: nil, podcastUrl: "u", pubDate: nil)
        noAudio.queueClip = try moment()
        XCTAssertNil(UltraRunSource(queueItem: noAudio))
    }

    // MARK: - Text

    func test_clipText() throws {
        let times: [(Int, String)] = [(0, "0:00"), (65, "1:05"), (3599, "59:59"), (3600, "1:00:00"),
                                      (3725, "1:02:05"), (-4, "0:00")]
        for (seconds, expected) in times {
            XCTAssertEqual(QueueClipText.time(seconds), expected, "\(seconds)s")
        }
        let clip = try topic()
        XCTAssertEqual(QueueClipText.range(clip), "1:50\u{2013}35:00")
        XCTAssertEqual(QueueClipText.range(startSec: 0, endSec: 3600), "0:00\u{2013}1:00:00")
        XCTAssertEqual(clip.listenSeconds, 610)
        XCTAssertEqual(try moment().listenSeconds, 310)
        XCTAssertTrue(QueueClipText.length(clip).contains("10"), "10 min 10 s: \(QueueClipText.length(clip))")
    }

    func test_EDGE_listenSeconds_neverBelowZero_andFallsBackToTheOuterSpan() throws {
        let noParts = try XCTUnwrap(QueueClip(id: "ultra-topic:t", title: "t", startSec: 100, endSec: 400,
                                              parts: nil, episodeGuid: nil))
        XCTAssertEqual(noParts.listenSeconds, 300)
        let backwards = try XCTUnwrap(QueueClip(id: "ultra-moment:m", title: "m", startSec: 500, endSec: 100,
                                                parts: nil, episodeGuid: nil))
        XCTAssertEqual(backwards.listenSeconds, 0)
    }
}

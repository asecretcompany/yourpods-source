import XCTest
@testable import YourPods

/// The episode map's geometry, row for row from the web's `episodeMap.test.ts`, with
/// percent read as a fraction (10% is 0.1). Doubles are compared with accuracy 1e-9, never with exact equality.
/// The file also holds the port's own rows, which have no web counterpart: frame, ticks, playhead, spans,
/// summary and the NaN split row. `UltraMapLiveTests` (below) holds the live-state rows.
/// Pure: functions of their arguments. `YourPodsMacTests` compiles this file too (it runs inside the real Mac
/// app), so it names no writer.
final class UltraEpisodeMapGeometryTests: XCTestCase {

    private let accuracy = 1e-9
    private typealias Map = UltraEpisodeMap

    private func span(_ start: Double, _ end: Double) -> UltraMapSpan { UltraMapSpan(startSec: start, endSec: end) }

    // MARK: - firstLength

    func test_firstLength_takesTheFirstFiniteLengthAboveZero() {
        let rows: [(candidates: [Double?], expected: Double?)] = [
            ([10887, 10900], 10887),
            ([nil, 3541], 3541),
            ([0, 3541], 3541),
            ([.nan, nil, .infinity, -5, 120], 120),
            ([], nil),
            ([nil, 0, .nan], nil),
        ]
        for row in rows {
            XCTAssertEqual(Map.firstLength(row.candidates), row.expected, "\(row.candidates)")
        }
    }

    // MARK: - box

    func test_box_matchesTheWebsRows() {
        let rows: [(span: UltraMapSpan, length: Double, expected: UltraMapBox?)] = [
            (span(100, 200), 1000, UltraMapBox(left: 0.1, width: 0.1)),
            (span(900, 1200), 1000, UltraMapBox(left: 0.9, width: 0.1)),   // clipped to the length
            (span(1000, 1100), 1000, nil),                                  // starts at the length
            (span(1500, 1600), 1000, nil),                                  // starts after it
            (span(300, 300), 1000, nil),                                    // empty
            (span(400, 300), 1000, nil),                                    // backwards
            (span(-50, 100), 1000, UltraMapBox(left: 0, width: 0.1)),       // a negative start reads as 0
        ]
        for row in rows {
            let got = Map.box(row.span, length: row.length)
            switch (got, row.expected) {
            case (nil, nil): break
            case (let g?, let e?):
                XCTAssertEqual(g.left, e.left, accuracy: accuracy, "\(row.span) left")
                XCTAssertEqual(g.width, e.width, accuracy: accuracy, "\(row.span) width")
            default:
                XCTFail("\(row.span) on \(row.length): got \(String(describing: got)), expected \(String(describing: row.expected))")
            }
        }
    }

    // MARK: - pin

    func test_pin_matchesTheWebsRows() {
        let rows: [(box: UltraMapBox, leading: Bool, inset: Double)] = [
            (UltraMapBox(left: 0.1, width: 0.05), true, 0.1),          // left half: by the left edge
            (UltraMapBox(left: 0.5, width: 0.1), true, 0.5),           // exactly the middle keeps the left edge
            (UltraMapBox(left: 0.6, width: 0.1), false, 0.3),          // past the middle: by the right edge
            (UltraMapBox(left: 0.505, width: 0.0025), false, 0.4925),
        ]
        for row in rows {
            switch Map.pin(row.box) {
            case .leading(let x):
                XCTAssertTrue(row.leading, "\(row.box) pinned leading")
                XCTAssertEqual(x, row.inset, accuracy: accuracy, "\(row.box)")
            case .trailing(let x):
                XCTAssertFalse(row.leading, "\(row.box) pinned trailing")
                XCTAssertEqual(x, row.inset, accuracy: accuracy, "\(row.box)")
            }
        }
    }

    /// A box that ends with the episode has a right inset of 0, never negative (the web's "never -0").
    func test_pin_givesABoxThatEndsWithTheEpisode_anInsetOfZero_neverNegative() {
        let boxes = [UltraMapBox(left: 0.99724, width: 0.00276),
                     UltraMapBox(left: 1 - 1.0 / 3.0 / 100.0, width: 1.0 / 3.0 / 100.0)]
        for box in boxes {
            guard case .trailing(let x) = Map.pin(box) else { return XCTFail("\(box) should pin trailing") }
            XCTAssertGreaterThanOrEqual(x, 0, "\(box)")
            XCTAssertLessThan(x, 1e-9, "\(box)")
        }
        // The sum of two fractions can land a hair past 1: the clamp keeps the inset at 0.
        guard case .trailing(let x) = Map.pin(UltraMapBox(left: 0.9, width: 0.1000000001)) else {
            return XCTFail("should pin trailing")
        }
        XCTAssertEqual(x, 0)
    }

    // MARK: - frame

    func test_frame_growsAMinimumBlockAwayFromItsPinnedEdge() {
        let rows: [(box: UltraMapBox, pin: UltraMapPin, x: Double, width: Double)] = [
            // Ends with the episode: the 2 pt minimum grows to the left, so it stays inside the track.
            (UltraMapBox(left: 0.99995, width: 0.00005), .trailing(0), 198, 2),
            // Starts at 10%: grows to the right.
            (UltraMapBox(left: 0.1, width: 0.001), .leading(0.1), 20, 2),
            // A wide box keeps its own width.
            (UltraMapBox(left: 0.1, width: 0.5), .leading(0.1), 20, 100),
            (UltraMapBox(left: 0.4, width: 0.5), .trailing(0.1), 80, 100),
        ]
        for row in rows {
            let f = Map.frame(row.box, pin: row.pin, trackWidth: 200, minWidth: 2)
            XCTAssertEqual(f.x, row.x, accuracy: accuracy, "\(row.box) x")
            XCTAssertEqual(f.width, row.width, accuracy: accuracy, "\(row.box) width")
        }
    }

    // MARK: - axisTicks

    func test_axisTicks_matchTheWebsTwelveRows() {
        let rows: [(length: Double, steps: [Double])] = [
            (10888, [3600]),       // 3:01:28: 2:00:00 is 34% from the end
            (8500, [3600]),        // 2:21:40: 2:00:00 is 15% from the end
            (6400, [3600]),        // 1:46:40: 15-min steps double to 1 h, the first 30% of the length
            (4500, [1800]),        // 75 min: 15-min steps would put 15:00 over 0:00 on a phone
            (3541, [1800]),
            (3600, [1800]),
            (3000, [900, 1800]),   // 50 min: 30:00 is exactly 40% from the end, and is kept
            (1500, [600]),
            (36000, [14400]),
            (900, [300]),
            (480, []),             // 5:00 is 37.5% from the end
            (240, []),
        ]
        for row in rows {
            XCTAssertEqual(Map.axisTicks(length: row.length), row.steps, "\(row.length) s")
        }
    }

    func test_axisTicks_neverIncludeTheEnd() {
        XCTAssertEqual(Map.axisTicks(length: 7200), [3600])
        XCTAssertEqual(Map.axisTicks(length: 1800), [900])
    }

    // MARK: - laneStyle, colourSlot

    func test_laneStyle_byTopicCount() {
        let rows: [(count: Int, height: Double, numbered: Bool)] = [
            (6, 8, true), (8, 8, true),         // 8 pt numbered lanes up to 8 topics
            (9, 5, false), (16, 5, false),      // 5 pt, no numbers, for 9 to 16
            (20, 3, false), (30, 3, false),     // 3 pt above 16
        ]
        for row in rows {
            XCTAssertEqual(Map.laneStyle(topicCount: row.count), UltraMapLaneStyle(height: row.height, numbered: row.numbered),
                           "\(row.count) topics")
        }
    }

    func test_colourSlot_wrapsAfterSix() {
        XCTAssertEqual([0, 1, 5, 6, 7, 29].map { Map.colourSlot(index: $0) }, [1, 2, 6, 1, 2, 6])
    }

    // MARK: - clippedSeconds

    func test_clippedSeconds_matchesTheWebsRows() {
        let rows: [(spans: [UltraMapSpan], expected: Double)] = [
            ([span(0, 60), span(100, 130.5)], 90.5),
            ([], 0),
            ([span(900, 1200)], 100),    // only the part inside the episode counts
            ([span(1500, 1600)], 0),
        ]
        for row in rows {
            XCTAssertEqual(Map.clippedSeconds(row.spans, length: 1000), row.expected, accuracy: accuracy, "\(row.spans)")
        }
    }

    // MARK: - split

    func test_split_atBeforeStartInsideEndAfter() {
        let part = span(100, 200)
        let rows: [(at: Double, expected: [UltraMapPiece])] = [
            (50, [UltraMapPiece(span: part, heard: false)]),
            (100, [UltraMapPiece(span: part, heard: false)]),
            (130, [UltraMapPiece(span: span(100, 130), heard: true), UltraMapPiece(span: span(130, 200), heard: false)]),
            (200, [UltraMapPiece(span: part, heard: true)]),
            (900, [UltraMapPiece(span: part, heard: true)]),
            (.nan, [UltraMapPiece(span: part, heard: false)]),   // NaN is nothing heard, never a NaN piece
        ]
        for row in rows {
            XCTAssertEqual(Map.split(part, at: row.at), row.expected, "at \(row.at)")
        }
    }

    // MARK: - tickFractions, visibleChapterStarts

    /// Review Focus 2: duplicates are kept, and zero and the end are dropped.
    func test_tickFractions_keepDuplicates_andDropZeroAndTheEnd() {
        let got = Map.tickFractions(chapterStarts: [0, 831, 831, 1366, 10888, 11000], length: 10888)
        let expected = [831.0 / 10888, 831.0 / 10888, 1366.0 / 10888]
        XCTAssertEqual(got.count, expected.count)
        for (g, e) in zip(got, expected) { XCTAssertEqual(g, e, accuracy: accuracy) }
    }

    func test_visibleChapterStarts_dropHiddenRows() {
        let chapters = [Chapter(startTime: 0, title: "a"),
                        Chapter(startTime: 500, title: "b", isHidden: true),
                        Chapter(startTime: 831, title: "c")]
        XCTAssertEqual(Map.visibleChapterStarts(chapters), [0, 831])
    }

    // MARK: - playhead

    func test_playhead_clampsToTheTrack() {
        let rows: [(seconds: Double, length: Double, expected: Double)] = [
            (-5, 100, 0), (150, 100, 1), (.nan, 100, 0), (25, 100, 0.25), (25, 0, 0),
        ]
        for row in rows {
            XCTAssertEqual(Map.playhead(row.seconds, length: row.length), row.expected, accuracy: accuracy, "\(row.seconds)")
        }
    }

    // MARK: - spans

    func test_spans_andSpan_readTheWireSeconds_inOrder() {
        XCTAssertEqual(Map.spans([UltraPart(startSec: 950, endSec: 1172), UltraPart(startSec: 2334, endSec: 2466)]),
                       [span(950, 1172), span(2334, 2466)])
        XCTAssertEqual(Map.spans([]), [])
        let moment = UltraMoment(id: "ultra-moment:m1", startSec: 2864, endSec: 2901, title: "t", quote: nil)
        XCTAssertEqual(Map.span(moment), span(2864, 2901))
    }

    // MARK: - summary

    func test_summary_byRowsAndData() {
        let webTopics = [[span(950, 1172), span(2334, 2466)], [span(3000, 3600)]]
        let webMoments = [span(2864, 2901), span(5000, 5060)]
        let rows: [(name: String, rows: UltraMapRows, topics: [[UltraMapSpan]], moments: [UltraMapSpan],
                    length: Double?, expected: UltraMapSummary?)] = [
            ("no length", .all, webTopics, webMoments, nil, nil),
            ("chapters alone never draw one", .all, [], [], 10888, nil),
            ("topics rows with moments only", .topics, [], webMoments, 10888, nil),
            ("moments rows with topics only", .moments, webTopics, [], 10888, nil),
            ("the web's data on all", .all, webTopics, webMoments, 10888,
             UltraMapSummary(showTopics: true, showMoments: true, topicCount: 2, momentCount: 2,
                             topicSeconds: 954, momentSeconds: 97, length: 10888)),
            ("a moment running past the length", .all, webTopics, [span(10000, 12000)], 10888,
             UltraMapSummary(showTopics: true, showMoments: true, topicCount: 2, momentCount: 1,
                             topicSeconds: 954, momentSeconds: 888, length: 10888)),
            ("topics rows leave moments out", .topics, webTopics, webMoments, 10888,
             UltraMapSummary(showTopics: true, showMoments: false, topicCount: 2, momentCount: 2,
                             topicSeconds: 954, momentSeconds: 97, length: 10888)),
            ("moments rows leave topics out", .moments, webTopics, webMoments, 10888,
             UltraMapSummary(showTopics: false, showMoments: true, topicCount: 2, momentCount: 2,
                             topicSeconds: 954, momentSeconds: 97, length: 10888)),
        ]
        for row in rows {
            let got = Map.summary(rows: row.rows, topics: row.topics, moments: row.moments, length: row.length)
            switch (got, row.expected) {
            case (nil, nil): break
            case (let g?, let e?):
                XCTAssertEqual(g.showTopics, e.showTopics, "\(row.name) showTopics")
                XCTAssertEqual(g.showMoments, e.showMoments, "\(row.name) showMoments")
                XCTAssertEqual(g.topicCount, e.topicCount, "\(row.name) topicCount")
                XCTAssertEqual(g.momentCount, e.momentCount, "\(row.name) momentCount")
                XCTAssertEqual(g.topicSeconds, e.topicSeconds, accuracy: accuracy, "\(row.name) topicSeconds")
                XCTAssertEqual(g.momentSeconds, e.momentSeconds, accuracy: accuracy, "\(row.name) momentSeconds")
                XCTAssertEqual(g.length, e.length, accuracy: accuracy, "\(row.name) length")
            default:
                XCTFail("\(row.name): got \(String(describing: got)), expected \(String(describing: row.expected))")
            }
        }
    }

    /// Review Focus 3: a hostile wire value (`Int.max`) is harmless; the part is clipped to the length.
    func test_EDGE_summary_clipsAPartEndingAtIntMax_toTheLength() throws {
        let topics = [Map.spans([UltraPart(startSec: 0, endSec: .max)])]
        let got = try XCTUnwrap(Map.summary(rows: .all, topics: topics, moments: [], length: 3600))
        XCTAssertEqual(got.topicSeconds, 3600, accuracy: accuracy)
    }
}

/// The map's live state from the run player: which row lights, and where its playhead is.
/// Each "at rest" row also asserts a lit control built the same way, so it can fail against a `.rest` stub.
final class UltraMapLiveTests: XCTestCase {

    private typealias Map = UltraEpisodeMap
    private let accuracy = 1e-9
    private let topicIds = ["t1", "t2"], momentIds = ["m1", "m2"]
    private let t2Parts = [UltraPart(startSec: 100, endSec: 200), UltraPart(startSec: 400, endSec: 500)]
    private let m1Parts = [UltraPart(startSec: 2864, endSec: 2901)]

    private func topicRun(_ id: String = "t2", parts: [UltraPart]? = nil) throws -> UltraRun {
        try XCTUnwrap(UltraRun(topic: UltraTopic(id: id, title: "A topic", summary: nil, parts: parts ?? t2Parts,
                                                 totalSec: nil, played: false)))
    }

    private func momentRun(_ id: String = "m1") throws -> UltraRun {
        try XCTUnwrap(UltraRun(moment: UltraMoment(id: id, startSec: 2864, endSec: 2901, title: "A moment", quote: nil)))
    }

    private func mapRun(_ run: UltraRun, status: UltraRunPlayer.Status = .playing, origin: UltraRunOrigin = .screen,
                        partIndex: Int = 0) -> UltraMapRun? {
        Map.mapRun(status: status, origin: origin, run: run, partIndex: partIndex)
    }

    private func live(_ rows: UltraMapRows, _ run: UltraMapRun?, at position: Double) -> UltraMapLive {
        Map.live(rows: rows, topicIds: topicIds, momentIds: momentIds, run: run, filePosition: position)
    }

    // MARK: - mapRun

    func test_mapRun_isNil_whenIdleFailedOrWithoutARun() throws {
        let run = try topicRun()
        XCTAssertNil(Map.mapRun(status: .idle, origin: .screen, run: run, partIndex: 0))
        XCTAssertNil(Map.mapRun(status: .failed, origin: .screen, run: run, partIndex: 0))
        XCTAssertNil(Map.mapRun(status: .playing, origin: .screen, run: nil, partIndex: 0))
        // The control: the same run plays, and the player's own fields come through.
        let got = try XCTUnwrap(Map.mapRun(status: .playing, origin: .upNext(rowId: "r"), run: run, partIndex: 1))
        XCTAssertEqual(got, UltraMapRun(clipId: "t2", origin: .upNext(rowId: "r"), isJumping: false, partIndex: 1,
                                        parts: t2Parts))
    }

    func test_mapRun_isJumping_onlyForTheJumpingStatus() throws {
        let run = try topicRun()
        let rows: [(status: UltraRunPlayer.Status, jumping: Bool)] = [
            (.loading, false), (.playing, false), (.paused, false), (.jumping, true),
        ]
        for row in rows {
            let got = try XCTUnwrap(Map.mapRun(status: row.status, origin: .screen, run: run, partIndex: 0),
                                    "\(row.status)")
            XCTAssertEqual(got.isJumping, row.jumping, "\(row.status)")
        }
    }

    // MARK: - live

    func test_live_aTopicLights_inAllAndInTopics_butNotInMoments() throws {
        let run = mapRun(try topicRun())
        XCTAssertEqual(live(.all, run, at: 150), .topic(index: 1, playheadSec: 150))
        XCTAssertEqual(live(.topics, run, at: 150), .topic(index: 1, playheadSec: 150))
        XCTAssertEqual(live(.moments, run, at: 150), .rest)
    }

    func test_live_aMomentLights_inAllAndInMoments_butNotInTopics() throws {
        let run = mapRun(try momentRun())
        XCTAssertEqual(live(.all, run, at: 2870), .moment(index: 0, playheadSec: 2870))
        XCTAssertEqual(live(.moments, run, at: 2870), .moment(index: 0, playheadSec: 2870))
        XCTAssertEqual(live(.topics, run, at: 2870), .rest)
    }

    func test_live_aPausedRunStaysLit() throws {
        let playing = mapRun(try topicRun(), status: .playing)
        let paused = mapRun(try topicRun(), status: .paused)
        XCTAssertEqual(live(.all, paused, at: 150), .topic(index: 1, playheadSec: 150))
        XCTAssertEqual(live(.all, paused, at: 150), live(.all, playing, at: 150))
    }

    func test_live_anUnknownClip_orNoRun_isAtRest() throws {
        // The lit control: the known clip lights.
        XCTAssertEqual(live(.all, mapRun(try topicRun("t2")), at: 150), .topic(index: 1, playheadSec: 150))
        XCTAssertEqual(live(.all, mapRun(try momentRun("m2")), at: 2870), .moment(index: 1, playheadSec: 2870))
        XCTAssertEqual(live(.all, mapRun(try topicRun("other-episode")), at: 150), .rest)
        XCTAssertEqual(live(.all, mapRun(try momentRun("other-episode")), at: 2870), .rest)
        XCTAssertEqual(live(.all, nil, at: 150), .rest)
    }

    func test_live_anUpNextRun_lightsNothing_evenForThisResultsTopic() throws {
        let allRows: [UltraMapRows] = [.all, .topics, .moments]
        for rows in allRows {
            let screen = mapRun(try topicRun("t2"), origin: .screen)
            let upNext = mapRun(try topicRun("t2"), origin: .upNext(rowId: "r"))
            let screenMoment = mapRun(try momentRun("m1"), origin: .screen)
            let upNextMoment = mapRun(try momentRun("m1"), origin: .upNext(rowId: "r"))
            // The lit controls: the same runs from the screen light where the rows allow.
            XCTAssertEqual(live(rows, screen, at: 150), rows == .moments ? .rest : .topic(index: 1, playheadSec: 150), "\(rows)")
            XCTAssertEqual(live(rows, screenMoment, at: 2870),
                           rows == .topics ? .rest : .moment(index: 0, playheadSec: 2870), "\(rows)")
            XCTAssertEqual(live(rows, upNext, at: 150), .rest, "\(rows)")
            XCTAssertEqual(live(rows, upNextMoment, at: 2870), .rest, "\(rows)")
        }
    }

    func test_live_aJumpHoldsAtTheEndOfThePartThatEnded() throws {
        // `jump(from:)` has already moved `partIndex` on; the position is wherever the paused load landed.
        let jumping = mapRun(try topicRun(), status: .jumping, partIndex: 1)
        XCTAssertEqual(live(.all, jumping, at: 405), .topic(index: 1, playheadSec: 200))
        // The control: the same part, not jumping, follows the position.
        let playing = mapRun(try topicRun(), status: .playing, partIndex: 1)
        XCTAssertEqual(live(.all, playing, at: 405), .topic(index: 1, playheadSec: 405))
        // A jump with no part before it (partIndex 0) reads the position, clamped.
        let first = mapRun(try topicRun(), status: .jumping, partIndex: 0)
        XCTAssertEqual(live(.all, first, at: 150), .topic(index: 1, playheadSec: 150))
    }

    func test_live_aStalePositionWhileLoading_isClampedIntoThePart() throws {
        let run = mapRun(try topicRun(), status: .loading, partIndex: 0)
        let rows: [(position: Double, expected: Double)] = [(3000, 200), (10, 100), (.nan, 100), (150, 150)]
        for row in rows {
            guard case .topic(let index, let playhead) = live(.all, run, at: row.position) else {
                return XCTFail("\(row.position) did not light the topic")
            }
            XCTAssertEqual(index, 1)
            XCTAssertEqual(playhead, row.expected, accuracy: accuracy, "\(row.position)")
        }
    }

    func test_live_aPartIndexOutsideTheRun_isAtRest() throws {
        // The lit control: the in-range indexes light.
        XCTAssertEqual(live(.all, mapRun(try topicRun(), partIndex: 1), at: 450), .topic(index: 1, playheadSec: 450))
        XCTAssertEqual(live(.all, mapRun(try topicRun(), partIndex: 5), at: 450), .rest)
        XCTAssertEqual(live(.all, mapRun(try topicRun(), partIndex: -1), at: 450), .rest)
        XCTAssertEqual(live(.all, mapRun(try topicRun(), status: .jumping, partIndex: 5), at: 450), .rest)
    }

    func test_playheadSeconds_rows() {
        let rows: [(name: String, index: Int, jumping: Bool, position: Double, expected: Double?)] = [
            ("inside", 0, false, 150, 150),
            ("jump at 2 holds part 1's end", 1, true, 0, 200),
            ("past the end", 1, false, 9999, 500),
            ("before the start", 1, false, -4, 400),
            ("index equal to count", 2, false, 450, nil),
            ("negative index", -1, false, 450, nil),
        ]
        for row in rows {
            let got = Map.playheadSeconds(parts: t2Parts, partIndex: row.index, isJumping: row.jumping,
                                          filePosition: row.position)
            switch (got, row.expected) {
            case (nil, nil): break
            case (let g?, let e?): XCTAssertEqual(g, e, accuracy: accuracy, row.name)
            default: XCTFail("\(row.name): got \(String(describing: got))")
            }
        }
    }
}

// MARK: - The episode strip

/// The strip under an Up Next clip's time line: its model, as plain values. The run is the topic
/// `[[950,1172],[2334,2466]]` (354 s) from Up Next row "r", on an episode the row calls 3600 s and Ultra measured at 3541 s.
/// `YourPodsMacTests` compiles this file too, so it names no writer.
final class UltraStripTests: XCTestCase {

    private typealias Map = UltraEpisodeMap
    private let accuracy = 1e-9
    private let upNext = UltraRunOrigin.upNext(rowId: "r")
    private let parts = [UltraPart(startSec: 950, endSec: 1172), UltraPart(startSec: 2334, endSec: 2466)]

    private func topicRun() throws -> UltraRun {
        try XCTUnwrap(UltraRun(topic: UltraTopic(id: "ultra-topic:t", title: "A topic", summary: nil, parts: parts,
                                                 totalSec: nil, played: false)))
    }

    private func momentRun() throws -> UltraRun {
        try XCTUnwrap(UltraRun(moment: UltraMoment(id: "ultra-moment:m", startSec: 2864, endSec: 2901, title: "A moment", quote: nil)))
    }

    private func source(duration: Int? = 3600, measured: Int? = 3541) -> UltraRunSource {
        UltraRunSource(episodeGuid: "g", podcastUrl: "https://feed.example.com/rss", audioUrl: "https://cdn.example.com/g.mp3",
                       episodeTitle: "Episode", podcastTitle: "Pod", artworkUrl: nil, durationSeconds: duration,
                       measuredDurationSec: measured)
    }

    private func strip(_ run: UltraRun, origin: UltraRunOrigin? = nil, source: UltraRunSource?, partIndex: Int = 0,
                       isJumping: Bool = false, loaded: Double = 10888, position: Double = 1000) -> UltraStripModel? {
        Map.strip(origin: origin ?? upNext, run: run, source: source, partIndex: partIndex, isJumping: isJumping,
                  loadedDuration: loaded, filePosition: position)
    }

    func test_strip_isNilForAScreenRun() throws {
        XCTAssertNotNil(strip(try topicRun(), source: source()), "the control: the same run from Up Next draws")
        XCTAssertNil(strip(try topicRun(), origin: .screen, source: source()))
        XCTAssertNil(strip(try momentRun(), origin: .screen, source: source()))
    }

    func test_strip_aTopicLightsItsParts_onTheLoadedLength() throws {
        let model = try XCTUnwrap(strip(try topicRun(), source: source()))
        XCTAssertEqual(model.kind, .topic)
        XCTAssertEqual(model.spans, [UltraMapSpan(startSec: 950, endSec: 1172), UltraMapSpan(startSec: 2334, endSec: 2466)])
        XCTAssertEqual(model.lengthSec, 10888, accuracy: accuracy)
        XCTAssertEqual(model.positionSec, 1000, accuracy: accuracy)
        XCTAssertEqual(model.runSec, 354.0, accuracy: accuracy)
    }

    func test_strip_aMomentLightsItsOneSpan() throws {
        let model = try XCTUnwrap(strip(try momentRun(), source: source(), position: 2870))
        XCTAssertEqual(model.kind, .moment)
        XCTAssertEqual(model.spans, [UltraMapSpan(startSec: 2864, endSec: 2901)])
        XCTAssertEqual(model.positionSec, 2870, accuracy: accuracy)
        XCTAssertEqual(model.runSec, 37.0, accuracy: accuracy)
    }

    /// Review focus 5: the loaded file's length, else the row's, else Ultra's measure; none, no strip.
    func test_strip_lengthFallsBackFromTheLoadedFile_toTheRow_toTheMeasure_andIsNilWithNone() throws {
        let run = try topicRun()
        let rows: [(name: String, loaded: Double, source: UltraRunSource?, expected: Double?)] = [
            ("the loaded file wins", 10888, source(), 10888),
            ("loaded 0: the row's", 0, source(), 3600),
            ("loaded 0, no row length: the measure", 0, source(duration: nil), 3541),
            ("loaded NaN: the row's", .nan, source(), 3600),
            ("loaded negative: the row's", -5, source(), 3600),
            ("nothing known", 0, source(duration: nil, measured: nil), nil),
            ("no source at all", 0, nil, nil),
            ("a source with a zero length", 0, source(duration: 0, measured: 0), nil),
        ]
        for row in rows {
            let model = strip(run, source: row.source, loaded: row.loaded)
            if let expected = row.expected {
                XCTAssertEqual(try XCTUnwrap(model, row.name).lengthSec, expected, accuracy: accuracy, row.name)
            } else {
                XCTAssertNil(model, row.name)
            }
        }
        // A loaded file with no source still draws: the web's chain starts at the loaded file.
        XCTAssertEqual(strip(run, source: nil, loaded: 10888)?.lengthSec, 10888)
    }

    func test_strip_duringAJump_holdsAtTheEndOfThePartThatEnded() throws {
        let run = try topicRun()
        let jumping = try XCTUnwrap(strip(run, source: source(), partIndex: 1, isJumping: true, position: 2340))
        XCTAssertEqual(jumping.positionSec, 1172, accuracy: accuracy)
        let playing = try XCTUnwrap(strip(run, source: source(), partIndex: 1, isJumping: false, position: 2340))
        XCTAssertEqual(playing.positionSec, 2340, accuracy: accuracy, "the control: not jumping follows the file")
    }

    func test_strip_aPartIndexOutsideTheRun_isNil() throws {
        let run = try topicRun()
        XCTAssertNotNil(strip(run, source: source(), partIndex: 1))
        XCTAssertNil(strip(run, source: source(), partIndex: 2))
        XCTAssertNil(strip(run, source: source(), partIndex: -1))
        XCTAssertNil(strip(run, source: source(), partIndex: 5, isJumping: true))
    }

    /// A strip piece is at least 2 pt (topic) or 4 pt (moment) wide, and one in the right half is pinned by its right edge, so
    /// neither grows past the track's end.
    func test_strip_minimumWidths_andRightHalfPinning() throws {
        let moment = UltraMapSpan(startSec: 10000, endSec: 10001)
        let box = try XCTUnwrap(Map.box(moment, length: 10888))
        let pin = Map.pin(box)
        guard case .trailing = pin else { return XCTFail("a piece in the right half pins to the right edge, got \(pin)") }
        let frame = Map.frame(box, pin: pin, trackWidth: 300, minWidth: Map.stripMomentMinWidth)
        XCTAssertEqual(frame.width, 4, accuracy: accuracy)
        XCTAssertLessThanOrEqual(frame.x + frame.width, 300 + accuracy, "it ends inside the track")
        let topic = Map.frame(box, pin: pin, trackWidth: 300, minWidth: Map.blockMinWidth)
        XCTAssertEqual(topic.width, 2, accuracy: accuracy, "a topic piece's minimum is 2")
        // A piece in the left half pins to the left edge and grows right.
        let early = try XCTUnwrap(Map.box(UltraMapSpan(startSec: 100, endSec: 101), length: 10888))
        guard case .leading = Map.pin(early) else { return XCTFail("a left-half piece pins leading") }
    }
}

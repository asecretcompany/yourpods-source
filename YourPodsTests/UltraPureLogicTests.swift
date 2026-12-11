import SwiftUI
import XCTest
@testable import YourPods

/// Ultra's pure logic: functions of their arguments, with no store, clock, defaults or files behind them.
/// The file names no writer on purpose. `YourPodsMacTests` compiles it and runs inside the
/// developer's real Mac app, where `MacHostedTestsReadOnlyGuardTests` rejects any test that could write.
/// Later Ultra features add their rows here too.
final class UltraPureLogicTests: XCTestCase {

    // MARK: - UltraPolling.nextDelay

    func test_nextDelay_followsTheClampTable() {
        let rows: [(retryAfterSec: Int?, isProcessing: Bool, expected: Int, why: String)] = [
            (nil, true, 15, "processing and the server named no pace: 15"),
            (3, true, 5, "a pace under the floor is raised to 5"),
            (5, true, 5, "the floor itself"),
            (15, true, 15, "the server's own Retry-After"),
            (20, true, 20, "inside the clamp: kept"),
            (300, true, 300, "the ceiling itself"),
            (301, true, 300, "one over the ceiling"),
            (900, true, 300, "a pace over the ceiling is lowered to 300"),
            (0, true, 5, "zero is under the floor"),
            (-1, true, 5, "a negative pace is under the floor"),
            (Int.max, true, 300, "the clamp does not overflow"),
            (Int.min, true, 5, "the clamp does not underflow"),
            (nil, false, 300, "idle: 300"),
            (15, false, 300, "idle ignores a Retry-After"),
            (3, false, 300, "idle ignores a short Retry-After"),
        ]
        for row in rows {
            XCTAssertEqual(UltraPolling.nextDelay(retryAfterSec: row.retryAfterSec, isProcessing: row.isProcessing),
                           row.expected, row.why)
        }
    }

    func test_polling_constantsAreTheDocumentedPaces() {
        XCTAssertEqual(UltraPolling.idleSec, 300, "web's five-minute tick")
        XCTAssertEqual(UltraPolling.defaultProcessingSec, 15, "the server's Retry-After is always 15")
    }

    // MARK: - UltraEntryPoint.isVisible

    func test_isVisible_needsAProClient_andTheAdvisory() {
        let rows: [(hasUltraAPI: Bool, advisory: Bool, visible: Bool, why: String)] = [
            (true, true, true, "an Ultra account client and the advisory"),
            (true, false, false, "an Ultra account client without the advisory: not offered"),
            (false, true, false, "no Ultra account client: a stale advisory offers nothing"),
            (false, false, false, "neither"),
        ]
        for row in rows {
            XCTAssertEqual(UltraEntryPoint.isVisible(hasUltraAPI: row.hasUltraAPI, ultraAdvisory: row.advisory),
                           row.visible, row.why)
        }
    }

    // MARK: - UltraRun

    private static let partA = UltraPart(startSec: 754, endSec: 1201)
    private static let partB = UltraPart(startSec: 6020, endSec: 6262)

    private static func topic(_ parts: [UltraPart], id: String = "ultra-topic:t1", title: String = "The topic") -> UltraTopic {
        UltraTopic(id: id, title: title, summary: nil, parts: parts, totalSec: nil, played: false)
    }

    func test_runFromATopic_isNilWhenThePartsAreInvalid_andKeepsThePartsOtherwise() {
        let rows: [(parts: [UltraPart], valid: Bool, why: String)] = [
            ([], false, "no parts"),
            ([Self.partB, Self.partA], false, "out of order"),
            ([UltraPart(startSec: 0, endSec: 100), UltraPart(startSec: 99, endSec: 200)], false, "overlapping"),
            ([UltraPart(startSec: 10, endSec: 10)], false, "empty"),
            ([UltraPart(startSec: -1, endSec: 10)], false, "negative start"),
            (Array((0..<7).map { UltraPart(startSec: $0 * 10, endSec: $0 * 10 + 5) }), false, "more than six"),
            ([UltraPart(startSec: 0, endSec: 100), UltraPart(startSec: 100, endSec: 200)], true, "touching is allowed"),
            ([Self.partA], true, "a one-part topic"),
            (Array((0..<6).map { UltraPart(startSec: $0 * 10, endSec: $0 * 10 + 5) }), true, "six parts"),
        ]
        for row in rows {
            let run = UltraRun(topic: Self.topic(row.parts))
            XCTAssertEqual(run != nil, row.valid, row.why)
            if row.valid {
                XCTAssertEqual(run?.parts, row.parts, row.why)
                XCTAssertEqual(run?.kind, .topic, row.why)
                XCTAssertEqual(run?.clipId, "ultra-topic:t1", row.why)
                XCTAssertEqual(run?.title, "The topic", row.why)
            }
        }
    }

    func test_runFromAMoment_isNilForAnEmptyOrBackwardsRange_orANegativeStart() {
        let rows: [(start: Int, end: Int, valid: Bool, why: String)] = [
            (100, 160, true, "an ordinary moment"),
            (0, 1, true, "from the very start, one second"),
            (100, 100, false, "end == start"),
            (160, 100, false, "end < start"),
            (-1, 10, false, "a negative start"),
        ]
        for row in rows {
            let moment = UltraMoment(id: "ultra-moment:m1", startSec: row.start, endSec: row.end, title: "M", quote: nil)
            let run = UltraRun(moment: moment)
            XCTAssertEqual(run != nil, row.valid, row.why)
            if row.valid {
                XCTAssertEqual(run?.kind, .moment, row.why)
                XCTAssertEqual(run?.parts, [UltraPart(startSec: row.start, endSec: row.end)], row.why)
                XCTAssertEqual(run?.clipId, "ultra-moment:m1", row.why)
                XCTAssertEqual(run?.totalSec, row.end - row.start, row.why)
            }
        }
    }

    func test_totalSec_andJumpTicks_countTheJoinedParts() throws {
        let rows: [(parts: [UltraPart], total: Int, ticks: [Int], why: String)] = [
            ([Self.partA, Self.partB], 689, [447], "two parts: one tick where part 2 begins"),
            ([Self.partA], 447, [], "a one-part run has no jump"),
            ([UltraPart(startSec: 0, endSec: 10), UltraPart(startSec: 10, endSec: 30), UltraPart(startSec: 50, endSec: 55)],
             35, [10, 30], "three parts: the running totals before parts 2 and 3"),
        ]
        for row in rows {
            let run = try XCTUnwrap(UltraRun(topic: Self.topic(row.parts)), row.why)
            XCTAssertEqual(run.totalSec, row.total, row.why)
            XCTAssertEqual(run.jumpTicks, row.ticks, row.why)
        }
    }

    func test_partItemId_andPartIndex_roundTrip_andRejectEveryOtherId() throws {
        let run = try XCTUnwrap(UltraRun(topic: Self.topic([Self.partA, Self.partB])))
        XCTAssertEqual(run.partItemId(0), "ultra-topic:t1#1")
        XCTAssertEqual(run.partItemId(1), "ultra-topic:t1#2")
        XCTAssertEqual(run.partIndex(forItemId: "ultra-topic:t1#1"), 0)
        XCTAssertEqual(run.partIndex(forItemId: "ultra-topic:t1#2"), 1)
        let rejected = ["ultra-topic:t1#3", "ultra-topic:t1#0", "ultra-topic:t1#01", "ultra-topic:t1#", "ultra-topic:t1",
                        "ultra-topic:t1#1x", "ultra-topic:t1#-1", "ultra-topic:t2#1", "ultra-topic:t1 #1", "", "#1"]
        for id in rejected {
            XCTAssertNil(run.partIndex(forItemId: id), "\"\(id)\" is not one of this run's parts")
        }
    }

    func test_joinedSeconds_andLocation_roundTrip_andABoundaryGoesToTheNextPart() throws {
        let run = try XCTUnwrap(UltraRun(topic: Self.topic([Self.partA, Self.partB])))
        let rows: [(joined: TimeInterval, part: Int, fileSec: TimeInterval, why: String)] = [
            (0, 0, 754, "the very start"),
            (100, 0, 854, "inside part 1"),
            (446.5, 0, 1200.5, "just before the tick"),
            (447, 1, 6020, "on the boundary: the next part's start"),
            (500, 1, 6073, "inside part 2"),
            (689, 1, 6262, "the very end lands on the last part's end"),
            (-5, 0, 754, "before zero clamps to the start"),
            (900, 1, 6262, "past the end clamps to the end"),
            (.nan, 0, 754, "not a number reads as the start"),
        ]
        for row in rows {
            let there = run.location(forJoined: row.joined)
            XCTAssertEqual(there.part, row.part, row.why)
            XCTAssertEqual(there.fileSec, row.fileSec, accuracy: 0.0001, row.why)
        }
        for joined in stride(from: 0.0, through: 688.0, by: 37.5) {
            let there = run.location(forJoined: joined)
            XCTAssertEqual(run.joinedSeconds(part: there.part, filePosition: there.fileSec), joined, accuracy: 0.0001,
                           "joined \(joined) round-trips through its part")
        }

        let clamped: [(part: Int, position: TimeInterval, expected: TimeInterval, why: String)] = [
            (0, 754, 0, "part 1 at its start"),
            (0, 1000, 246, "inside part 1"),
            (0, 500, 0, "before part 1's start clamps to it"),
            (0, 9999, 447, "past part 1's end clamps to its end"),
            (1, 6020, 447, "part 2 at its start is the tick"),
            (1, 6100, 527, "inside part 2"),
            (1, 100, 447, "before part 2's start clamps to the tick"),
            (1, 99999, 689, "past the last end is the total"),
            (7, 6100, 527, "an index past the last part reads the last part"),
            (-1, 800, 46, "a negative index reads the first part"),
            (0, .nan, 0, "not a number reads as the part's start"),
        ]
        for row in clamped {
            XCTAssertEqual(run.joinedSeconds(part: row.part, filePosition: row.position), row.expected, accuracy: 0.0001, row.why)
        }
    }

    func test_ultraPart_writesTheEnclosureVerbatim_withNoPrivacyMode_andTheRunsWindow() throws {
        let run = try XCTUnwrap(UltraRun(topic: Self.topic([Self.partA, Self.partB], title: "")))
        let source = UltraRunSource(
            episodeGuid: "ep-guid", podcastUrl: "https://feed.example.com/rss",
            audioUrl: "https://dts.podtrac.com/redirect.mp3/cdn.example.com/ep.mp3?utm_source=x",
            episodeTitle: "The Episode", podcastTitle: "The Show", artworkUrl: "https://art.example.com/a.jpg",
            durationSeconds: 7200)

        let first = QueueItem.ultraPart(run: run, index: 0, source: source, localFile: nil)
        XCTAssertEqual(first.id, "ultra-topic:t1#1")
        XCTAssertEqual(first.title, "The Episode", "an empty run title falls back to the episode's")
        XCTAssertEqual(first.podcastTitle, "The Show")
        XCTAssertEqual(first.audioUrl, source.audioUrl, "the enclosure plays verbatim: P3 is never applied to a part")
        XCTAssertFalse(first.privacyMode)
        XCTAssertEqual(first.artworkUrl, "https://art.example.com/a.jpg")
        XCTAssertEqual(first.durationSeconds, 7200)
        XCTAssertEqual(first.podcastUrl, "https://feed.example.com/rss")
        XCTAssertNil(first.pubDate)
        XCTAssertEqual(first.positionSeconds, 754)
        XCTAssertEqual(first.startSec, 754)
        XCTAssertEqual(first.endSec, 1201)
        XCTAssertNil(first.localFileUrl)
        XCTAssertTrue(first.isPlaylistSegment)
        XCTAssertTrue(first.isUltraRunPart)

        let file = URL(fileURLWithPath: "/tmp/ep.mp3")
        let second = QueueItem.ultraPart(run: run, index: 1, source: source, startAt: 6100, localFile: file)
        XCTAssertEqual(second.id, "ultra-topic:t1#2")
        XCTAssertEqual(second.positionSeconds, 6100, "startAt overrides where the part begins, not the window")
        XCTAssertEqual(second.startSec, 6020)
        XCTAssertEqual(second.endSec, 6262)
        XCTAssertEqual(second.localFileUrl, file)

        let titled = QueueItem.ultraPart(run: try XCTUnwrap(UltraRun(topic: Self.topic([Self.partA]))), index: 0,
                                         source: source, localFile: nil)
        XCTAssertEqual(titled.title, "The topic")
    }

    func test_isUltraRunPart_needsTheSegmentWindowAndAnUltraPrefix() {
        func item(_ id: String, start: Int?, end: Int?) -> QueueItem {
            QueueItem(id: id, title: "t", podcastTitle: "p", audioUrl: "https://a/x.mp3", artworkUrl: nil,
                      durationSeconds: nil, podcastUrl: "u", pubDate: nil, startSec: start, endSec: end)
        }
        let rows: [(item: QueueItem, expected: Bool, why: String)] = [
            (item("ultra-moment:m#1", start: 1, end: 2), true, "a moment part"),
            (item("ultra-topic:t#2", start: 1, end: 2), true, "a topic part"),
            (item("ultra-topic:t#2", start: nil, end: nil), false, "no window: not a segment"),
            (item("ultra-topic:t#2", start: 5, end: 5), false, "an empty window: not a segment"),
            (item("playback-segment:x", start: 1, end: 2), false, "another kind of segment"),
            (item("an-episode-guid", start: nil, end: nil), false, "an ordinary episode"),
        ]
        for row in rows {
            XCTAssertEqual(row.item.isUltraRunPart, row.expected, row.why)
        }
    }

    // MARK: - UltraFollowMath and UltraDate (ported from the web app's tests)

    private static func fixtureCredits() throws -> UltraCredits {
        try JSONDecoder().decode(UltraCredits.self, from: UltraFixtures.data("ultra-credits-response"))
    }

    private static func followRequest(
        _ id: String, feedUrl: String = "https://feeds.example.com/show.xml", state: UltraState = .ready,
        source: String? = "follow", createdAt: Date? = Date(timeIntervalSince1970: 1_791_194_400)   // 2026-10-05T10:00:00Z
    ) -> UltraRequest {
        UltraRequest(id: id, feedUrl: feedUrl, guid: "g", enclosureUrl: nil, title: "t", state: state, stage: nil,
                     delayed: nil, reason: nil, source: source, createdAt: createdAt, settledAt: nil,
                     charged: 40, cacheHit: false)
    }

    func test_followMath_autoState_offOnPaused_overTheFollowsFixture() throws {
        let follows = try JSONDecoder().decode(UltraFollowsAnswer.self, from: UltraFixtures.data("ultra-follows-response")).follows
        XCTAssertEqual(follows.count, 2)
        XCTAssertEqual(UltraFollowMath.autoState(follow: nil), .off)
        XCTAssertEqual(UltraFollowMath.autoState(follow: follows[0]), .on)
        XCTAssertEqual(UltraFollowMath.autoState(follow: follows[1]), .paused)
    }

    func test_followMath_usage_countsFinishedFollowRequestsOfThisFeedInThisPeriod() throws {
        let credits = try Self.fixtureCredits()
        let fixture = try JSONDecoder().decode(UltraRequestsAnswer.self, from: UltraFixtures.data("ultra-requests-response")).requests
        XCTAssertEqual(UltraFollowMath.usage(requests: fixture, feedUrl: "https://feeds.example.com/show.xml", periodStart: credits.periodStart), 0,
                       "the fixture's one follow request is still processing")

        let list = [
            Self.followRequest("a"),
            Self.followRequest("b"),
            Self.followRequest("tap", source: "tap"),
            Self.followRequest("other", feedUrl: "https://feeds.example.com/other.xml"),
            Self.followRequest("failed", state: .failed),
            Self.followRequest("last-period", createdAt: Date(timeIntervalSince1970: 1_790_809_200)),   // 2026-09-30T23:00:00Z
        ]
        let feed = "http://FEEDS.example.com/show.xml/"
        XCTAssertEqual(UltraFollowMath.usage(requests: list, feedUrl: feed, periodStart: credits.periodStart), 2,
                       "finished follow requests of this feed key this period; the key ignores scheme, host case and a trailing slash")
        XCTAssertEqual(UltraFollowMath.usage(requests: list, feedUrl: feed, periodStart: nil), 3,
                       "a period that is not known counts every finished follow request of the feed, last period's included")
        XCTAssertEqual(UltraFollowMath.usage(requests: [Self.followRequest("a"), Self.followRequest("old", createdAt: Date(timeIntervalSince1970: 0))],
                                             feedUrl: feed, periodStart: nil), 2, "an old one counts when the period is not known")
        XCTAssertEqual(UltraFollowMath.usage(requests: [Self.followRequest("undated", createdAt: nil)],
                                             feedUrl: feed, periodStart: credits.periodStart), 0,
                       "EDGE: no createdAt under a known period is not counted")
        XCTAssertEqual(UltraFollowMath.usage(requests: list, feedUrl: "not a url", periodStart: nil), 0)
    }

    func test_ultraDate_namesTheMonth_inEveryLocale() {
        let date = Date(timeIntervalSince1970: 1_793_523_600)   // 2026-11-01T09:00:00Z
        XCTAssertEqual(UltraDate.named(date, locale: Locale(identifier: "en_US"), timeZone: .gmt), "Nov 1, 2026")
        XCTAssertEqual(UltraDate.named(date, locale: Locale(identifier: "en_GB"), timeZone: .gmt), "1 Nov 2026")
        let german = UltraDate.named(date, locale: Locale(identifier: "de_DE"), timeZone: .gmt)
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "de")
        XCTAssertTrue(german.contains(calendar.shortMonthSymbols[10]), "the month is named, not numbered: \(german)")
        XCTAssertFalse(german.contains("/"), german)
        XCTAssertNil(german.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression), "not an all-digit date: \(german)")
    }

    func test_creditsBody_usesTheNamedDate() {
        let date = Date(timeIntervalSince1970: 1_793_523_600)
        let locale = Locale(identifier: "en_US")
        let body = UltraReasonCopy.creditsBody(refillAt: date, locale: locale, timeZone: .gmt)
        XCTAssertTrue(body.contains(UltraDate.named(date, locale: locale, timeZone: .gmt)), body)
    }

    // MARK: - The allowance meter (Settings)

    @MainActor
    func test_EDGE_creditMeter_saysThePercentLeft_neverAFigure_andNothingWithoutAnAllowance() throws {
        let fixture = try Self.fixtureCredits()
        let renews = Date(timeIntervalSince1970: 1_793_523_600)
        func credits(balance: Double, allowance: Double?, refillAt: Date? = nil) -> UltraCredits {
            UltraCredits(balance: balance, allowance: allowance, periodStart: nil, refillAt: refillAt, creditsPerMinute: 1.1,
                         cacheHitFraction: nil, minCharge: 0, defaultEstimateMin: 60, supportedLanguages: nil)
        }
        let en = Locale(identifier: "en_US")
        XCTAssertEqual(UltraCreditMeter.lines(fixture, locale: en, timeZone: .gmt), ["97% left", "Renews on Nov 1, 2026"])
        XCTAssertEqual(UltraCreditMeter.lines(credits(balance: -5, allowance: 2000), locale: en, timeZone: .gmt), ["0% left"],
                       "one line: never 'Renews on .' or a placeholder")
        XCTAssertEqual(UltraCreditMeter.lines(credits(balance: 2500, allowance: 2000), locale: en, timeZone: .gmt), ["100% left"])
        XCTAssertEqual(UltraCreditMeter.lines(credits(balance: 100, allowance: nil, refillAt: renews), locale: en, timeZone: .gmt), [],
                       "EDGE: no allowance: no meter at all, not even the date")
        XCTAssertEqual(UltraCreditMeter.lines(credits(balance: 100, allowance: 0, refillAt: renews), locale: en, timeZone: .gmt), [])
        XCTAssertFalse(UltraCreditMeter.lines(fixture, locale: en, timeZone: .gmt).joined().contains("1,934"), "no figure of what is left")
        XCTAssertEqual(UltraPageCopy.refill(renews, locale: Locale(identifier: "en_GB"), timeZone: .gmt), "Renews on 1 Nov 2026")
        XCTAssertEqual(UltraGaugeLevel.ok.tint, Color.accentColor)
        XCTAssertEqual(UltraGaugeLevel.low.tint, Color.orange)
        XCTAssertEqual(UltraGaugeLevel.critical.tint, Color.red)
    }

    // MARK: - The public preview's limits (the web's `ultraBetaLimits`)

    func test_limits_areEightAndFiveBullets_nestedOnlyUnderOptOutAndTimes() {
        XCTAssertEqual(UltraLimits.preview.count, 8)
        XCTAssertEqual(UltraLimits.processed.count, 5)
        guard UltraLimits.preview.count == 8, UltraLimits.processed.count == 5 else { return }
        XCTAssertEqual(UltraLimits.preview.enumerated().filter { !$0.element.sub.isEmpty }.map(\.offset), [4],
                       "only the opt-out bullet carries bullets of its own")
        XCTAssertEqual(UltraLimits.preview[4].sub.count, 2, "robots and the host's refusal")
        XCTAssertEqual(UltraLimits.processed.enumerated().filter { !$0.element.sub.isEmpty }.map(\.offset), [0],
                       "only the times caveat carries one")
        XCTAssertEqual(UltraLimits.processed[0].sub.count, 1, "dynamically inserted ads")
        XCTAssertEqual(UltraLimits.processed[0].text, UltraResultsCopy.caveatTimes, "the caveat is the sentence the results carry")
        XCTAssertEqual(UltraLimits.processed[1].text, UltraResultsCopy.caveatAI)
        XCTAssertEqual(UltraLimits.processed[2].text, UltraResultsCopy.caveatSpeakers)
    }

    // MARK: - The follow switch

    /// The refusal sentence under the switch (R-11): a reason the card knows reads as the card's sentence, the server's `follow_limit` as
    /// its own, a transport failure and any word this build has never seen as "That didn't work". `not_in_library` is not a server answer
    /// (the server never returns it): the web's client generates it, so here it is only a mapping row for a word the store could hold.
    /// Never the card's "Something went wrong while processing this episode": no episode was involved.
    @MainActor
    func test_followRefusal_mapsEachReasonWord() {
        XCTAssertNil(UltraPageCopy.followRefusal(nil), "no refusal, no line")
        XCTAssertEqual(UltraPageCopy.followRefusal("follow_limit"), UltraPageCopy.followLimit)
        XCTAssertEqual(UltraPageCopy.followRefusal("not_in_library"), UltraPageCopy.notInLibrary, "a mapping row, not a server answer")
        for word in ["private_feed", "blocked", "unsupported_language", "feed_unreachable", "feed_gone", "robots_disallow"] {
            let sentence = String(localized: UltraReasonCopy.sentence(for: word))
            XCTAssertFalse(sentence.isEmpty, word)
            XCTAssertEqual(UltraPageCopy.followRefusal(word), sentence, word)
        }
        let failed = UltraResultsCopy.tryAgainFailed
        for word in [UltraStore.genericFailureReason, "someFutureWord", ""] {
            XCTAssertEqual(UltraPageCopy.followRefusal(word), failed, "[\(word)] the follow route's own failed line")
        }
        let generic = String(localized: UltraReasonCopy.sentence(for: "someFutureWord"))
        XCTAssertNotEqual(failed, generic, "the two generic lines are different sentences")
        XCTAssertNotEqual(UltraPageCopy.followRefusal("follow_limit"), failed)
    }

    /// One list of the card's reasons (R-11): `sentence(for:)` is `knownSentence(for:)` or the generic one.
    func test_knownSentence_isTheOneListOfReasons() {
        let generic = String(localized: UltraReasonCopy.sentence(for: nil))
        for word in ["private_feed", "unsupported_language", "no_guid", "not_in_feed", "guid_not_in_feed", "blocked", "too_large",
                     "robots_disallow", "enclosure_unavailable", "feed_gone", "feed_unreachable", "worker_unavailable"] {
            let known = UltraReasonCopy.knownSentence(for: word)
            XCTAssertNotNil(known, word)
            XCTAssertEqual(known.map { String(localized: $0) }, String(localized: UltraReasonCopy.sentence(for: word)), word)
            XCTAssertNotEqual(String(localized: UltraReasonCopy.sentence(for: word)), generic, "\(word) has its own sentence")
        }
        for word in [nil, "", "someFutureWord", "attempt_timeout", "client_failed"] as [String?] {
            XCTAssertNil(UltraReasonCopy.knownSentence(for: word), "[\(word ?? "nil")]")
            XCTAssertEqual(String(localized: UltraReasonCopy.sentence(for: word)), generic, "[\(word ?? "nil")]")
        }
    }

    func test_followWhy_table() throws {
        let private_ = UltraFeedInfo(supported: false, reason: "private_feed")
        let weird = UltraFeedInfo(supported: false, reason: "weird")
        let noReason = UltraFeedInfo(supported: false, reason: nil)
        let supported = UltraFeedInfo(supported: true, reason: nil)
        let privateSentence = String(localized: UltraReasonCopy.sentence(for: "private_feed"))
        let rows: [(feed: UltraFeedInfo?, inLibrary: Bool, expected: String?, why: String)] = [
            (private_, true, privateSentence, "a private feed says why"),
            (private_, false, privateSentence, "the feed's own reason outranks the library (the web's order)"),
            (weird, true, UltraPageCopy.cannotProcess, "a reason this build does not know cannot be tried again"),
            (noReason, true, UltraPageCopy.cannotProcess, "unsupported with no reason"),
            (supported, false, UltraPageCopy.notInLibrary, "supported but not in the library"),
            (supported, true, nil, "supported and in the library: nothing to say"),
            (nil, true, nil, "no read yet and in the library: nothing to say"),
            (nil, false, UltraPageCopy.notInLibrary, "no read yet, not in the library"),
        ]
        for row in rows {
            XCTAssertEqual(UltraFollowGate.why(feed: row.feed, inLibrary: row.inLibrary), row.expected, row.why)
        }
        XCTAssertNotEqual(privateSentence, UltraPageCopy.cannotProcess)
        XCTAssertNotEqual(UltraPageCopy.notInLibrary, UltraPageCopy.cannotProcess)
    }

    func test_followNotes_refusalFirst_whyOnlyWhileOff_neverTwice() {
        let rows: [(refusal: String?, why: String?, isOn: Bool, expected: [String], name: String)] = [
            ("r", "w", false, ["r", "w"], "the last tap's result first, then why the switch is unavailable"),
            ("r", "w", true, ["r"], "an On switch is never blocked, so the sentence would be false under it"),
            (nil, "w", false, ["w"], "why alone"),
            (nil, "w", true, [], "why alone, while on: nothing"),
            ("x", "x", false, ["x"], "the same sentence is not said twice"),
            (nil, nil, false, [], "nothing to say"),
            ("r", nil, true, ["r"], "a refusal alone"),
        ]
        for row in rows {
            XCTAssertEqual(UltraFollowGate.notes(refusal: row.refusal, why: row.why, isOn: row.isOn), row.expected, row.name)
        }
    }

    func test_followSwitch_isInert_table() {
        // (busy, blocked, isOn, connected, rateLimited) -> inert
        let rows: [(Bool, Bool, Bool, Bool, Bool, Bool, String)] = [
            (false, false, false, true, false, false, "free to switch on"),
            (false, false, true, true, false, false, "free to switch off"),
            (true, false, false, true, false, true, "an answer is outstanding"),
            (true, false, true, true, false, true, "an answer is outstanding, while on"),
            (false, true, false, true, false, true, "blocked and off"),
            (false, true, true, true, false, false, "blocked but on: a follow that exists can always be switched off"),
            (false, false, false, false, false, true, "offline"),
            (false, false, true, false, false, true, "offline, while on"),
            (false, false, false, true, true, true, "rate limited"),
            (false, false, true, true, true, true, "rate limited, while on"),
        ]
        for row in rows {
            XCTAssertEqual(UltraFollowGate.isInert(busy: row.0, blocked: row.1, isOn: row.2, connected: row.3, rateLimited: row.4), row.5, row.6)
        }
    }

    /// Switching on a podcast removed on another device sends nothing; switching off still sends.
    func test_EDGE_switchingOn_requiresTheLibraryAtTheTap_switchingOff_doesNot() {
        XCTAssertFalse(UltraFollowGate.shouldSend(turningOn: true, inert: false, inLibraryNow: false), "on, and the show has left the library")
        XCTAssertTrue(UltraFollowGate.shouldSend(turningOn: true, inert: false, inLibraryNow: true))
        XCTAssertTrue(UltraFollowGate.shouldSend(turningOn: false, inert: false, inLibraryNow: false), "off still sends: a follow the server still holds must always be reachable")
        XCTAssertTrue(UltraFollowGate.shouldSend(turningOn: false, inert: false, inLibraryNow: true))
        for turningOn in [true, false] {
            for inLibrary in [true, false] {
                XCTAssertFalse(UltraFollowGate.shouldSend(turningOn: turningOn, inert: true, inLibraryNow: inLibrary), "inert sends nothing")
            }
        }
    }

    /// No estimate of episodes left, anywhere, the per-podcast automatic switch included.
    func test_followCost_isAlwaysThePlainSentence() {
        XCTAssertEqual(UltraPageCopy.costUnknown, "Each episode uses part of your allowance. How much depends on its length.")
    }

    /// The chip says the state in words, never by colour alone, and each label starts with the product's untranslated name.
    func test_chipLabel_saysTheStateInWords() {
        XCTAssertEqual(UltraPageCopy.chipLabel(.on), "Ultra: auto")
        XCTAssertEqual(UltraPageCopy.chipLabel(.off), "Ultra: off")
        XCTAssertEqual(UltraPageCopy.chipLabel(.paused), "Ultra: paused")
        XCTAssertEqual(UltraPageCopy.chipHint, "Automatic processing. Opens this podcast's settings.")
    }

    /// The spoken value (R-07): every branch is a localized word, the On/Off ones through the app's helper, so English VoiceOver never
    /// speaks a key.
    func test_followValue_isASpokenWordInEveryBranch() {
        XCTAssertEqual(UltraPageCopy.followValue(busy: true, inert: true, isOn: true), String(localized: "ultra.auto.a11y.busy"))
        XCTAssertEqual(UltraPageCopy.followValue(busy: true, inert: false, isOn: false), String(localized: "ultra.auto.a11y.busy"))
        XCTAssertEqual(UltraPageCopy.followValue(busy: false, inert: true, isOn: false), String(localized: "ultra.auto.a11y.unavailable"))
        XCTAssertEqual(UltraPageCopy.followValue(busy: false, inert: false, isOn: true), SettingStateAccessibility.value(isOn: true))
        XCTAssertEqual(UltraPageCopy.followValue(busy: false, inert: false, isOn: false), SettingStateAccessibility.value(isOn: false))
        let spoken = [true, false].flatMap { busy in [true, false].flatMap { inert in [true, false].map { UltraPageCopy.followValue(busy: busy, inert: inert, isOn: $0) } } }
        for word in spoken {
            XCTAssertFalse(word.contains("."), "a spoken word, never a catalog key: \(word)")
            XCTAssertFalse(word.isEmpty)
        }
        XCTAssertEqual(Set(spoken), ["Updating", "Not available", "On", "Off"])
    }

    func test_pausedLine_namesTheRenewalMonth() {
        let date = Date(timeIntervalSince1970: 1_793_523_600)
        XCTAssertEqual(UltraPageCopy.paused(renewsOn: date, locale: Locale(identifier: "en_US"), timeZone: .gmt),
                       "Paused: not enough allowance left. Renews on Nov 1, 2026.")
        XCTAssertEqual(UltraPageCopy.paused(renewsOn: date, locale: Locale(identifier: "en_GB"), timeZone: .gmt),
                       "Paused: not enough allowance left. Renews on 1 Nov 2026.")
    }

    // MARK: - UltraMarkTint

    /// WCAG 2.1 contrast of the pill text on its own 14% tint over the row: white, and the grouped-list gray, in light mode; black and
    /// the dark elevated gray in dark mode. 9pt bold text needs 4.5:1.
    func test_markTint_meetsAA_onItsOwnTint_inBothSchemes() {
        func luminance(_ c: UltraMarkTint.RGB) -> Double {
            func lin(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
        }
        func ratio(_ text: UltraMarkTint.RGB, over row: UltraMarkTint.RGB) -> Double {
            let tinted: UltraMarkTint.RGB = (text.r * 0.14 + row.r * 0.86, text.g * 0.14 + row.g * 0.86, text.b * 0.14 + row.b * 0.86)
            let a = luminance(text), b = luminance(tinted)
            return (max(a, b) + 0.05) / (min(a, b) + 0.05)
        }
        let rows: [(text: UltraMarkTint.RGB, row: UltraMarkTint.RGB, why: String)] = [
            (UltraMarkTint.light, (1, 1, 1), "light on white"),
            (UltraMarkTint.light, (242 / 255, 242 / 255, 247 / 255), "light on grouped gray"),
            (UltraMarkTint.dark, (0, 0, 0), "dark on black"),
            (UltraMarkTint.dark, (28 / 255, 28 / 255, 30 / 255), "dark on elevated gray"),
        ]
        for r in rows {
            let value = ratio(r.text, over: r.row)
            XCTAssertGreaterThanOrEqual(value, 4.5, "\(r.why): \(value)")
        }
    }

    // MARK: - UltraMarkState.resolve

    func test_markState_resolve_table() throws {
        func row(_ json: String) throws -> UltraEpisodeState {
            try JSONDecoder().decode(UltraEpisodeState.self, from: Data(json.utf8))
        }
        let rows: [(json: String?, expected: UltraMarkState?, why: String)] = [
            (#"{"guid":"g","state":"ready"}"#, .ready, "ready: the unlocked mark"),
            (#"{"guid":"g","state":"processing","stage":"transcribing"}"#, .working(stage: "transcribing"), "processing carries the server's stage word"),
            (#"{"guid":"g","state":"processing"}"#, .working(stage: "queued"), "processing with no stage reads as queued"),
            (#"{"guid":"g","state":"available","estimatedCredits":14}"#, nil, "available: nothing was asked for, no mark"),
            (#"{"guid":"g","state":"failed","reason":"enclosure_unavailable"}"#, nil, "failed: no mark"),
            (#"{"guid":"g","state":"unavailable","reason":"too_large"}"#, nil, "unavailable: no mark"),
            (#"{"guid":"g","state":"x"}"#, nil, "an unknown state word draws nothing"),
            (nil, nil, "no row at all"),
        ]
        for r in rows {
            let state = try r.json.map(row)
            XCTAssertEqual(UltraMarkState.resolve(state), r.expected, r.why)
        }
    }

    // MARK: - UltraSeen (ported from the web app's tests)

    /// The server's requests fixture, newest first: 411 processing (automatic), 412 ready, 410 ready (already processed), 409 failed (by hand).
    private static func seenFixture() throws -> (r411: UltraRequest, r412: UltraRequest, r410: UltraRequest, r409: UltraRequest, all: [UltraRequest]) {
        let all = try JSONDecoder().decode(UltraRequestsAnswer.self, from: UltraFixtures.data("ultra-requests-response")).requests
        XCTAssertEqual(all.map(\.guid), ["ep-411", "ep-412", "ep-410", "ep-409"], "the fixture's order is the test's premise")
        return (all[0], all[1], all[2], all[3], all)
    }

    private static func seenFollows() throws -> (paused: [UltraFollow], notPaused: [UltraFollow]) {
        let follows = try JSONDecoder().decode(UltraFollowsAnswer.self, from: UltraFixtures.data("ultra-follows-response")).follows
        return (follows, follows.filter { $0.pausedSince == nil })
    }

    private static let seenPeriod = Date(timeIntervalSince1970: 1_790_845_200)   // 2026-10-01T09:00:00Z
    private static let seenEmpty = UltraSeenRecord(announced: [], opened: [], pausedPeriod: nil)

    private static func seenPlan(_ seen: UltraSeenRecord?, _ requests: [UltraRequest], follows: [UltraFollow], period: Date? = seenPeriod,
                                 open: Set<UltraEpisodeKey> = []) -> UltraNoticePlan {
        UltraSeen.plan(seen: seen, requests: requests, follows: follows, periodStart: period, openKeys: open)
    }

    func test_seenPlan_onADeviceWithNoRecord_announcesNothing_andRecordsEverySettledRequest() throws {
        let f = try Self.seenFixture()
        let follows = try Self.seenFollows()
        let plan = Self.seenPlan(nil, f.all, follows: follows.paused)
        XCTAssertEqual(plan.ready, [])
        XCTAssertEqual(plan.failed, [])
        XCTAssertFalse(plan.paused)
        XCTAssertEqual(plan.next.announced, [f.r412.id, f.r410.id, f.r409.id], "every settled request, newest first; the processing one is left")
        XCTAssertEqual(plan.next.opened, [f.r412.id, f.r410.id], "every ready one counts as opened")
        XCTAssertEqual(plan.next.pausedPeriod, Self.seenPeriod, "the pause that is already there is old news too")
        XCTAssertNil(Self.seenPlan(nil, f.all, follows: follows.notPaused).next.pausedPeriod, "no paused follow: no pause on record")
    }

    func test_seenPlan_aRequestStillProcessing_isLeftToBeAnnouncedWhenItFinishes() throws {
        let f = try Self.seenFixture()
        let follows = try Self.seenFollows()
        let first = Self.seenPlan(nil, f.all, follows: follows.notPaused)
        let finished = f.all.map { $0.id == f.r411.id ? UltraRequest(id: $0.id, feedUrl: $0.feedUrl, guid: $0.guid, enclosureUrl: $0.enclosureUrl,
                                                                      title: $0.title, state: .ready, stage: nil, delayed: nil, reason: nil,
                                                                      source: $0.source, createdAt: $0.createdAt, settledAt: nil, charged: 52,
                                                                      cacheHit: false) : $0 }
        let second = Self.seenPlan(first.next, finished, follows: follows.notPaused)
        XCTAssertEqual(second.ready.map(\.id), [f.r411.id])
    }

    func test_seenPlan_withARecord_announcesWhatBecameReadyOnce_andHandsBackSeveral() throws {
        let f = try Self.seenFixture()
        let follows = try Self.seenFollows()
        let first = Self.seenPlan(Self.seenEmpty, [f.r412], follows: follows.notPaused)
        XCTAssertEqual(first.ready, [f.r412])
        XCTAssertEqual(first.next.announced, [f.r412.id])
        XCTAssertEqual(first.next.opened, [])
        let again = Self.seenPlan(first.next, [f.r412], follows: follows.notPaused)
        XCTAssertEqual(again.ready, [])
        XCTAssertEqual(again.next, first.next, "nothing changed: the same record, so the caller writes nothing")
        XCTAssertEqual(Self.seenPlan(Self.seenEmpty, [f.r412, f.r410], follows: follows.notPaused).ready, [f.r412, f.r410],
                       "several are handed back for the caller to collapse into one notice")
        XCTAssertEqual(Self.seenPlan(Self.seenEmpty, [f.r411], follows: follows.notPaused).ready, [], "still processing: nothing to announce")
        XCTAssertEqual(Self.seenPlan(Self.seenEmpty, [f.r411], follows: follows.notPaused).next, Self.seenEmpty, "and nothing to record")
    }

    func test_seenPlan_anOpenSheet_suppressesItsNotice_andCountsAsOpened_foundByGuidOrByAudio() throws {
        let f = try Self.seenFixture()
        let follows = try Self.seenFollows()
        let keys = UltraSeen.requestKeys(f.r412)
        guard keys.count == 2 else { return XCTFail("a request has its guid key and its audio key: \(keys)") }
        let rows: [(open: Set<UltraEpisodeKey>, why: String)] = [
            (Set(keys), "both keys"),
            ([keys[0]], "the guid key"),
            ([keys[1]], "a row with no guid found by its audio address"),
        ]
        for row in rows {
            let plan = Self.seenPlan(Self.seenEmpty, [f.r412], follows: follows.notPaused, open: row.open)
            XCTAssertEqual(plan.ready, [], row.why)
            XCTAssertEqual(plan.next.announced, [f.r412.id], row.why)
            XCTAssertEqual(plan.next.opened, [f.r412.id], row.why)
        }
        let elsewhere = Self.seenPlan(Self.seenEmpty, [f.r412], follows: follows.notPaused, open: Set(UltraSeen.requestKeys(f.r410)))
        XCTAssertEqual(elsewhere.ready, [f.r412], "another episode's open sheet suppresses nothing")
    }

    /// A failure is announced once, whether it was unlocked by hand or came from a followed podcast (only the listener's Try again
    /// retries either, as on the web), and never while its episode's sheet is open.
    func test_seenPlan_aFailureIsAnnounced_byHandOrFollowed_onceAndNeverWhileItsSheetIsOpen() throws {
        let f = try Self.seenFixture()
        let follows = try Self.seenFollows()
        func failure(_ id: String, source: String?, state: UltraState = .failed) -> UltraRequest {
            UltraRequest(id: id, feedUrl: f.r409.feedUrl, guid: f.r409.guid, enclosureUrl: f.r409.enclosureUrl, title: f.r409.title,
                         state: state, stage: nil, delayed: nil, reason: f.r409.reason, source: source, createdAt: nil, settledAt: nil,
                         charged: 0, cacheHit: false)
        }
        let automatic = failure("auto-failed", source: "follow")

        let byHand = Self.seenPlan(Self.seenEmpty, [f.r409], follows: follows.notPaused)
        XCTAssertEqual(byHand.failed, [f.r409])
        XCTAssertEqual(byHand.ready, [])
        XCTAssertEqual(byHand.next.announced, [f.r409.id])

        let followed = Self.seenPlan(Self.seenEmpty, [automatic], follows: follows.notPaused)
        XCTAssertEqual(followed.failed, [automatic], "a followed podcast's failure is announced")
        XCTAssertEqual(followed.next.announced, ["auto-failed"])
        XCTAssertEqual(Self.seenPlan(followed.next, [automatic], follows: follows.notPaused).failed, [], "once")

        let unsourced = failure("unsourced-failed", source: nil)
        XCTAssertEqual(Self.seenPlan(Self.seenEmpty, [unsourced], follows: follows.notPaused).failed, [unsourced],
                       "a row with no source (an older server, another writer) is announced too")

        let second = failure("auto-failed-2", source: "follow")
        XCTAssertEqual(Self.seenPlan(Self.seenEmpty, [automatic, second], follows: follows.notPaused).failed.map(\.id),
                       ["auto-failed", "auto-failed-2"], "several in one read: each, in the server's order")

        for request in [f.r409, automatic] {
            let open = Self.seenPlan(Self.seenEmpty, [request], follows: follows.notPaused, open: Set(UltraSeen.requestKeys(request)))
            XCTAssertEqual(open.failed, [], "\(request.id): a failure whose sheet is open is on its card already")
            XCTAssertEqual(open.next.announced, [request.id], "\(request.id): and recorded, so it never comes back")
        }

        let quiet = Self.seenPlan(Self.seenEmpty, [failure("auto-unavailable", source: "follow", state: .unavailable)], follows: follows.notPaused)
        XCTAssertEqual(quiet.failed, [], "an unavailable request is never announced")
        XCTAssertEqual(quiet.next, Self.seenEmpty, "nor recorded: only ready and failed are settled")

        let fresh = Self.seenPlan(nil, [automatic], follows: follows.notPaused)
        XCTAssertEqual(fresh.failed, [], "a device with no record announces nothing")
        XCTAssertEqual(fresh.next.announced, ["auto-failed"])
    }

    func test_seenPlan_aPauseIsAnnouncedOncePerPeriod_andNeverWithoutAPausedFollowOrAKnownPeriod() throws {
        let follows = try Self.seenFollows()
        let first = Self.seenPlan(Self.seenEmpty, [], follows: follows.paused)
        XCTAssertTrue(first.paused)
        XCTAssertEqual(first.next.pausedPeriod, Self.seenPeriod)
        XCTAssertFalse(Self.seenPlan(first.next, [], follows: follows.paused).paused, "the same period: once")
        let nextPeriod = Date(timeIntervalSince1970: 1_793_523_600)   // 2026-11-01T09:00:00Z
        XCTAssertTrue(Self.seenPlan(first.next, [], follows: follows.paused, period: nextPeriod).paused, "a new period announces again")

        XCTAssertFalse(Self.seenPlan(Self.seenEmpty, [], follows: follows.notPaused).paused, "no paused follow")
        XCTAssertFalse(Self.seenPlan(Self.seenEmpty, [], follows: follows.paused, period: nil).paused, "no known period")
        let shown = UltraSeenRecord(announced: [], opened: [], pausedPeriod: Self.seenPeriod)
        XCTAssertFalse(Self.seenPlan(shown, [], follows: follows.paused, period: nil).paused)
        XCTAssertEqual(Self.seenPlan(shown, [], follows: follows.paused, period: nil).next, shown)
    }

    func test_seenPlan_keepsTheNewest400_andForgetsTheOldest() throws {
        let f = try Self.seenFixture()
        let follows = try Self.seenFollows()
        XCTAssertEqual(UltraSeen.cap, 400)
        let many = (0..<(UltraSeen.cap + 50)).map { "old-\($0)" }
        let plan = Self.seenPlan(UltraSeenRecord(announced: many, opened: many, pausedPeriod: nil), [f.r412], follows: follows.notPaused,
                                 open: Set(UltraSeen.requestKeys(f.r412)))
        XCTAssertEqual(plan.next.announced.count, UltraSeen.cap)
        XCTAssertEqual(plan.next.announced.first, f.r412.id)
        XCTAssertEqual(plan.next.opened.count, UltraSeen.cap)
        XCTAssertEqual(plan.next.opened.first, f.r412.id)
        let first = Self.seenPlan(nil, (0..<(UltraSeen.cap + 5)).map { i in
            UltraRequest(id: "r-\(i)", feedUrl: f.r412.feedUrl, guid: "g-\(i)", enclosureUrl: nil, title: nil, state: .ready, stage: nil,
                         delayed: nil, reason: nil, source: "tap", createdAt: nil, settledAt: nil, charged: nil, cacheHit: nil)
        }, follows: [])
        XCTAssertEqual(first.next.announced.count, UltraSeen.cap, "a first read caps too")
        XCTAssertEqual(first.next.announced.first, "r-0", "newest first: the oldest are the ones forgotten")
    }

    func test_seenPlan_aReadyRequestAlreadyOpened_isRecordedAsAnnounced_butNotAnnounced() throws {
        let f = try Self.seenFixture()
        let follows = try Self.seenFollows()
        let plan = Self.seenPlan(UltraSeenRecord(announced: [], opened: [f.r412.id], pausedPeriod: nil), [f.r412], follows: follows.notPaused)
        XCTAssertEqual(plan.ready, [])
        XCTAssertEqual(plan.next.announced, [f.r412.id])
        XCTAssertEqual(plan.next.opened, [f.r412.id])
    }

    func test_seenIsNew_table() throws {
        let f = try Self.seenFixture()
        let opened = UltraSeenRecord(announced: [], opened: [f.r412.id], pausedPeriod: nil)
        let rows: [(seen: UltraSeenRecord?, request: UltraRequest, expected: Bool, why: String)] = [
            (Self.seenEmpty, f.r412, true, "a ready request this device has not opened"),
            (opened, f.r412, false, "opened"),
            (Self.seenEmpty, f.r411, false, "processing"),
            (Self.seenEmpty, f.r409, false, "failed"),
            (nil, f.r412, false, "before a record exists"),
        ]
        for row in rows {
            XCTAssertEqual(UltraSeen.isNew(seen: row.seen, request: row.request), row.expected, row.why)
        }
    }

    func test_seenMarkOpened_addsTheEpisodesReadyRequests_andReturnsTheSameRecordWhenThereIsNothingToAdd() throws {
        let f = try Self.seenFixture()
        let next = UltraSeen.markOpened(seen: Self.seenEmpty, requests: f.all, keys: Set(UltraSeen.requestKeys(f.r412)))
        XCTAssertEqual(next?.opened, [f.r412.id])
        let seen = UltraSeenRecord(announced: [], opened: [f.r412.id], pausedPeriod: nil)
        XCTAssertEqual(UltraSeen.markOpened(seen: seen, requests: f.all, keys: Set(UltraSeen.requestKeys(f.r412))), seen, "already opened")
        XCTAssertEqual(UltraSeen.markOpened(seen: seen, requests: f.all, keys: Set(UltraSeen.requestKeys(f.r411))), seen, "not ready")
        XCTAssertEqual(UltraSeen.markOpened(seen: seen, requests: f.all, keys: []), seen, "no keys")
        XCTAssertNil(UltraSeen.markOpened(seen: nil, requests: f.all, keys: Set(UltraSeen.requestKeys(f.r412))), "nothing before a record exists")
        let full = UltraSeenRecord(announced: [], opened: (0..<UltraSeen.cap).map { "old-\($0)" }, pausedPeriod: nil)
        let capped = UltraSeen.markOpened(seen: full, requests: f.all, keys: Set(UltraSeen.requestKeys(f.r412)))
        XCTAssertEqual(capped?.opened.count, UltraSeen.cap)
        XCTAssertEqual(capped?.opened.first, f.r412.id)
        XCTAssertEqual(capped?.opened.last, "old-\(UltraSeen.cap - 2)", "the oldest is the one forgotten")
    }

    func test_seenRequestKeys_areTheGuidKeyThenTheAudioKey_underTheRequestsFeedKey() throws {
        let f = try Self.seenFixture()
        XCTAssertEqual(UltraSeen.requestKeys(f.r412).map(\.raw), [
            "feeds.example.com/show.xml\ng\nep-412",
            "feeds.example.com/show.xml\na\nhttps://cdn.example.com/412.mp3",
        ])
        let noFeed = UltraRequest(id: "x", feedUrl: "not a url", guid: "g", enclosureUrl: nil, title: nil, state: .ready, stage: nil, delayed: nil,
                                  reason: nil, source: nil, createdAt: nil, settledAt: nil, charged: nil, cacheHit: nil)
        XCTAssertEqual(UltraSeen.requestKeys(noFeed), [], "a feed URL with no feed key has no keys")
    }

    func test_notices_collapseSeveralReadyIntoOne_thenFailures_thenThePause() throws {
        let f = try Self.seenFixture()
        let refill = Date(timeIntervalSince1970: 1_793_523_600)
        func plan(ready: [UltraRequest], failed: [UltraRequest], paused: Bool) -> UltraNoticePlan {
            UltraNoticePlan(ready: ready, failed: failed, paused: paused, next: Self.seenEmpty)
        }
        let rows: [(plan: UltraNoticePlan, expected: [UltraNotice], why: String)] = [
            (plan(ready: [], failed: [], paused: false), [], "nothing"),
            (plan(ready: [f.r412], failed: [], paused: false), [.ready(f.r412)], "one ready names its request"),
            (plan(ready: [f.r412, f.r410], failed: [], paused: false), [.readyMany(count: 2)], "several collapse into one"),
            (plan(ready: [f.r412, f.r410], failed: [f.r409], paused: true),
             [.readyMany(count: 2), .failed(f.r409), .paused(refillAt: refill)], "ready, then each failure, then the pause"),
            (plan(ready: [], failed: [f.r409, f.r409], paused: false), [.failed(f.r409), .failed(f.r409)], "each failure has its own notice"),
        ]
        for row in rows {
            XCTAssertEqual(UltraSeen.notices(for: row.plan, refillAt: refill), row.expected, row.why)
        }
    }

    func test_notices_twoSameCountNotices_haveDifferentIds_andAreNotEqual() throws {
        let f = try Self.seenFixture()
        let kinds: [(notice: UltraNotice, why: String)] = [
            (.readyMany(count: 2), "readyMany"), (.ready(f.r412), "ready"), (.failed(f.r409), "failed"), (.paused(refillAt: nil), "paused"),
        ]
        for kind in kinds {
            let first = kind.notice.stamped(1)
            let second = kind.notice.stamped(2)
            XCTAssertNotEqual(first.id, second.id, "\(kind.why): `.task(id: head.id)` must restart for the next head")
            XCTAssertNotEqual(first, second, "\(kind.why): expireNotice drops the notice it was started for, not its twin")
            XCTAssertEqual(first, kind.notice.stamped(1), "\(kind.why): the same stamp is the same notice")
            XCTAssertEqual(first.seq, 1)
        }
        XCTAssertEqual(UltraNotice.ready(f.r412, seq: 3).id, UltraNotice.readyMany(count: 2, seq: 3).id,
                       "a ready merged into a ready keeps its entry's id")
    }

    func test_EDGE_theRecordRoundTrips_aFractionalPeriodStart() throws {
        let follows = try Self.seenFollows()
        let fractional = Date(timeIntervalSince1970: 1_790_845_200.512)   // 2026-10-01T09:00:00.512Z
        let recorded = Self.seenPlan(Self.seenEmpty, [], follows: follows.paused, period: fractional).next
        XCTAssertEqual(recorded.pausedPeriod, Self.seenPeriod, "stored as whole seconds")
        for (name, configure) in [("default dates", { (_: JSONEncoder, _: JSONDecoder) in }),
                                  ("ISO 8601 dates", { (e: JSONEncoder, d: JSONDecoder) in e.dateEncodingStrategy = .iso8601; d.dateDecodingStrategy = .iso8601 })] {
            let encoder = JSONEncoder()
            let decoder = JSONDecoder()
            configure(encoder, decoder)
            let restored = try decoder.decode(UltraSeenRecord.self, from: encoder.encode(recorded))
            XCTAssertEqual(restored, recorded, name)
            XCTAssertFalse(Self.seenPlan(restored, [], follows: follows.paused, period: fractional).paused, "\(name): the same period plans no pause")
        }
    }

    // MARK: - The notice sentences (the web's English notice copy)

    /// Open (as on the web): a ready notice and a failure notice open the Ultra page at their
    /// request, where a failure's card offers Try again; a collapsed ready notice opens the page alone; a pause has nowhere to go.
    func test_notice_opensThePage_atItsRequest_forReadyAndFailed() throws {
        let f = try Self.seenFixture()
        let rows: [(notice: UltraNotice, opens: Bool, id: String?, why: String)] = [
            (.ready(f.r412), true, f.r412.id, "one ready result"),
            (.readyMany(count: 2), true, nil, "a collapsed notice opens the page alone"),
            (.failed(f.r409), true, f.r409.id, "a failure opens its own request"),
            (.failed(f.r409, seq: 7), true, f.r409.id, "the queue's sequence number changes nothing"),
            (.paused(refillAt: nil), false, nil, "a pause is told and dismissed"),
        ]
        for row in rows {
            XCTAssertEqual(row.notice.opensThePage, row.opens, row.why)
            XCTAssertEqual(row.notice.requestIDToOpen, row.id, row.why)
        }
    }


    private static func noticeRequest(from request: UltraRequest, title: String?, reason: String?) -> UltraRequest {
        UltraRequest(id: request.id, feedUrl: request.feedUrl, guid: request.guid, enclosureUrl: request.enclosureUrl, title: title,
                     state: request.state, stage: nil, delayed: nil, reason: reason, source: request.source, createdAt: nil, settledAt: nil,
                     charged: nil, cacheHit: nil)
    }

    func test_noticeText_table() throws {
        let f = try Self.seenFixture()
        let en = Locale(identifier: "en_US")
        let renews = Date(timeIntervalSince1970: 1_793_523_600)   // 2026-11-01T09:00:00Z
        let rows: [(notice: UltraNotice, expected: String, why: String)] = [
            (.ready(f.r412), "Ready: 412: The Long Road to Fusion", "one ready episode, by its title"),
            (.ready(Self.noticeRequest(from: f.r412, title: nil, reason: nil)), "Ready: Untitled episode", "no title"),
            (.ready(Self.noticeRequest(from: f.r412, title: "  \n", reason: nil)), "Ready: Untitled episode", "a blank title is none"),
            (.readyMany(count: 3), "3 episodes are ready", "several, collapsed"),
            (.readyMany(count: 2), "2 episodes are ready", "the smallest collapse"),
            (.failed(f.r409), "Couldn't process \u{201C}409: Tritium\u{201D}. The podcast's server refused our download. You were not charged.",
             "a known reason's sentence in the middle"),
            (.failed(Self.noticeRequest(from: f.r409, title: f.r409.title, reason: "someFutureWord")),
             "Couldn't process \u{201C}409: Tritium\u{201D}. Something went wrong while processing this episode. You were not charged.",
             "a reason this build has never seen reads as the generic sentence"),
            (.failed(Self.noticeRequest(from: f.r409, title: f.r409.title, reason: "worker_unavailable")),
             "Couldn't process \u{201C}409: Tritium\u{201D}. Ultra was unavailable for a while, so this episode wasn't processed. Try again now. You were not charged.",
             "worker_unavailable has its own sentence"),
            (.failed(Self.noticeRequest(from: f.r409, title: nil, reason: nil)),
             "Couldn't process \u{201C}Untitled episode\u{201D}. Something went wrong while processing this episode. You were not charged.",
             "no title and no reason"),
            (.paused(refillAt: renews), "Automatic processing is paused: not enough allowance left. Renews on Nov 1, 2026.", "paused, with its renewal date"),
            (.paused(refillAt: nil), "Automatic processing is paused: not enough allowance left.", "paused with no date never says \"Renews on .\""),
        ]
        for row in rows {
            XCTAssertEqual(UltraPageCopy.noticeText(row.notice, locale: en, timeZone: .gmt), row.expected, row.why)
        }
        XCTAssertEqual(UltraPageCopy.noticeText(.readyMany(count: 3, seq: 9), locale: en, timeZone: .gmt), "3 episodes are ready",
                       "the queue's sequence number changes no word")
    }

    func test_noticeText_readyMany_takesBothPluralCases_andTheOpenAndNewWords() {
        let en = Locale(identifier: "en_US")
        XCTAssertEqual(UltraPageCopy.noticeText(.readyMany(count: 1), locale: en, timeZone: .gmt), "1 episode is ready",
                       "the singular case, for a count the planner never builds but a merge could")
        XCTAssertEqual(UltraPageCopy.noticeText(.readyMany(count: 0), locale: en, timeZone: .gmt), "0 episodes are ready")
        XCTAssertEqual(UltraPageCopy.noticeOpen, "Open")
        XCTAssertEqual(UltraPageCopy.noticeOpenHint, "Opens the Ultra page.")
        XCTAssertEqual(UltraPageCopy.newMark, "New")
    }
}

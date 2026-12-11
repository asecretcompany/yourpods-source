import XCTest
@testable import YourPods

/// 2026-11-01T09:00:00Z, the refill date of `ultra-credits-response.json`.
private let renews = Date(timeIntervalSince1970: 1_793_523_600)
/// 2026-12-01T08:00:00Z: a later date, so a refusal's own date can be told from the credits' date.
private let renewsLater = Date(timeIntervalSince1970: 1_796_112_000)

/// The rates of `ultra-credits-response.json` (1.1 a minute, no minimum, 60 minutes when the feed states no length) and
/// a balance of 1,000 unless a row says otherwise.
private func ultraCredits(balance: Double = 1000, perMinute: Double = 1.1, minCharge: Int = 0, defaultMin: Int = 60,
                          refillAt: Date? = renews) -> UltraCredits {
    UltraCredits(balance: balance, allowance: 2000, periodStart: nil, refillAt: refillAt, creditsPerMinute: perMinute,
                 cacheHitFraction: 0.2, minCharge: minCharge, defaultEstimateMin: defaultMin, supportedLanguages: ["en"])
}

private func ultraEpisode(_ state: UltraState, stage: String? = nil, delayed: Bool? = nil, estimated: Int? = nil,
                          reason: String? = nil, charged: Int? = nil) -> UltraEpisodeState {
    UltraEpisodeState(guid: "ep-412", enclosureUrl: nil, state: state, stage: stage, delayed: delayed,
                      estimatedCredits: estimated, reason: reason, generation: nil, language: nil,
                      measuredDurationSec: nil, contentLength: nil, summary: nil, keyPoints: nil, moments: nil,
                      transcriptUrl: nil, chaptersUrl: nil, charged: charged, cacheHit: nil)
}

/// The pure logic behind the Ultra unlock card: the cost estimate, the twelve-row card resolver and
/// the words for a reason, a stage, the allowance figure and the renewal date.
///
/// Functions of their arguments: no store, clock, defaults or files. The file names no writer.
final class UltraCardLogicTests: XCTestCase {

    // MARK: - UltraEstimate

    func test_estimate_isIntegerMaths_withTheServersRounding() {
        let rows: [(why: String, durationSec: Int?, perMinute: Double, minCharge: Int, defaultMin: Int, credits: Int, known: Bool)] = [
            ("one hour at 1.1 is 66, never 67", 3600, 1.1, 0, 60, 66, true),
            ("one second rounds up to 1", 1, 1.1, 0, 60, 1, true),
            ("one minute at 1.1 is 1.1, rounded up to 2", 60, 1.1, 0, 60, 2, true),
            ("61 seconds at 1.0 is 1.02, rounded up to 2", 61, 1.0, 0, 60, 2, true),
            ("five minutes at 2.0 is exactly 10", 300, 2.0, 0, 60, 10, true),
            ("minCharge floors a normal episode", 3600, 1.1, 100, 60, 100, true),
            ("minCharge floors a tiny one", 1, 1.1, 5, 60, 5, true),
            ("a zero rate costs minCharge", 3600, 0.0, 4, 60, 4, true),
            ("exactly 48 hours is a known length", 172_800, 1.1, 0, 60, 3168, true),
            ("one second over 48 hours is no stated length", 172_801, 1.1, 0, 60, 66, false),
            ("nil is no stated length: the default estimate", nil, 1.1, 0, 60, 66, false),
            ("zero is no stated length", 0, 1.1, 0, 60, 66, false),
            ("a negative length is no stated length", -1, 1.1, 0, 60, 66, false),
            ("Int.min is no stated length", Int.min, 1.1, 0, 60, 66, false),
            ("Int.max is no stated length", Int.max, 1.1, 0, 60, 66, false),
            ("defaultEstimateMin sets the guess", nil, 1.1, 0, 30, 33, false),
            ("a zero default estimate leaves only minCharge", nil, 2.0, 7, 0, 7, false),
        ]
        for row in rows {
            let result = UltraEstimate.cost(durationSec: row.durationSec,
                                            rates: ultraCredits(perMinute: row.perMinute, minCharge: row.minCharge, defaultMin: row.defaultMin))
            XCTAssertEqual(result.credits, row.credits, row.why)
            XCTAssertEqual(result.lengthKnown, row.known, row.why)
        }
    }

    func test_estimate_maxStatedSec_isFortyEightHours() {
        XCTAssertEqual(UltraEstimate.maxStatedSec, 172_800)
    }

    /// A hostile rates body must not trap the integer maths (`Int(_:)` traps on a non-finite or huge `Double`).
    func test_estimate_neverTraps_onHostileRates() {
        // An hour's default estimate at the clamp (1,000,000 a minute): 3600 s x 1,000,000,000 / 60,000.
        let atTheClamp = 60_000_000
        let rows: [(why: String, perMinute: Double, defaultMin: Int, minCharge: Int, exactly: Int?)] = [
            ("a rate far above any real one clamps", 1e300, 60, 0, atTheClamp),
            ("infinity clamps the same way, not to a zero rate", .infinity, 60, 0, atTheClamp),
            ("negative infinity reads as a zero rate", -.infinity, 60, 3, 3),
            ("not a number reads as a zero rate", .nan, 60, 3, 3),
            ("a negative rate reads as a zero rate", -2, 60, 3, 3),
            ("a default estimate of Int.max minutes", 1.1, Int.max, 0, nil),
            ("a negative default estimate reads as none", 1.1, -60, 3, 3),
        ]
        for row in rows {
            let result = UltraEstimate.cost(durationSec: nil,
                                            rates: ultraCredits(perMinute: row.perMinute, minCharge: row.minCharge, defaultMin: row.defaultMin))
            XCTAssertGreaterThanOrEqual(result.credits, row.minCharge, row.why)
            XCTAssertFalse(result.lengthKnown, row.why)
            if let exactly = row.exactly { XCTAssertEqual(result.credits, exactly, row.why) }
        }
    }

    // MARK: - UltraCardState.resolve

    /// One resolver case. Only what a row is about is spelled out: the defaults are a supported feed, the rates of
    /// `ultra-credits-response.json` with a balance of 1,000, a one-hour episode, no episode state, no attempt.
    private struct ResolveRow {
        let why: String
        var feed: UltraFeedInfo? = UltraFeedInfo(supported: true, reason: nil)
        var episode: UltraEpisodeState?
        var durationSec: Int? = 3600
        var credits: UltraCredits? = ultraCredits()
        var sawUnready = false
        var attempt: UltraAttempt?
        let expected: UltraCardState
    }

    private func assertRows(_ rows: [ResolveRow], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(rows.isEmpty, "a table with no rows proves nothing", file: file, line: line)
        for row in rows {
            let card = UltraCardState.resolve(feed: row.feed, episode: row.episode, credits: row.credits,
                                              durationSec: row.durationSec, sawUnready: row.sawUnready, attempt: row.attempt)
            XCTAssertEqual(card, row.expected, row.why, file: file, line: line)
        }
    }

    func test_resolve_rows1and2_drawNothingUntilBothReads_andShowReadyOnlyAfterSeeingItNotReady() {
        let refusedForAllowance = UltraAttemptRefusal.allowance(UltraCreditsRefusal(balance: 10, needed: 66, refillAt: renewsLater))
        assertRows([
            ResolveRow(why: "1: no feed read yet draws nothing", feed: nil, expected: .hidden),
            ResolveRow(why: "1: no rates yet draws nothing", credits: nil, expected: .hidden),
            ResolveRow(why: "1: neither yet", feed: nil, credits: nil, expected: .hidden),
            ResolveRow(why: "1: beats a ready episode that was seen unready", feed: nil, episode: ultraEpisode(.ready),
                       sawUnready: true, expected: .hidden),
            ResolveRow(why: "2: ready and seen unready: ready, with the server's charged", episode: ultraEpisode(.ready, charged: 12),
                       sawUnready: true, expected: .ready(charged: 12)),
            ResolveRow(why: "2: ready with no charge in the answer: nil, never 0", episode: ultraEpisode(.ready),
                       sawUnready: true, expected: .ready(charged: nil)),
            ResolveRow(why: "2: ready from the start (unlocked before the sheet opened): no card",
                       episode: ultraEpisode(.ready, charged: 12), sawUnready: false, expected: .hidden),
            ResolveRow(why: "2: beats a submitting attempt", episode: ultraEpisode(.ready), sawUnready: true,
                       attempt: UltraAttempt(submitting: true), expected: .ready(charged: nil)),
            ResolveRow(why: "2: beats a held refusal: the unlock that failed was tried again and finished",
                       episode: ultraEpisode(.ready, charged: 12), sawUnready: true,
                       attempt: UltraAttempt(refusal: .reason(nil)), expected: .ready(charged: 12)),
            ResolveRow(why: "2: beats a held allowance refusal, even while the balance is still short of its need",
                       episode: ultraEpisode(.ready), credits: ultraCredits(balance: 10), sawUnready: true,
                       attempt: UltraAttempt(refusal: refusedForAllowance), expected: .ready(charged: nil)),
            ResolveRow(why: "2: a held refusal does not show a Ready card the sheet never saw coming",
                       episode: ultraEpisode(.ready), sawUnready: false,
                       attempt: UltraAttempt(refusal: .reason("blocked")), expected: .hidden),
            ResolveRow(why: "2: ready and never seen unready stays hidden, even while an attempt is submitting",
                       episode: ultraEpisode(.ready), sawUnready: false, attempt: UltraAttempt(submitting: true), expected: .hidden),
            ResolveRow(why: "sawUnready changes nothing on an episode that is not ready", sawUnready: true,
                       expected: .unlock(cost: 66, lengthKnown: true, already: false, balance: 1000)),
        ])
    }

    func test_resolve_rows3and4_progressOutranksEverythingThatFollows() {
        let refused = UltraAttemptRefusal.allowance(UltraCreditsRefusal(balance: 10, needed: 66, refillAt: renewsLater))
        assertRows([
            ResolveRow(why: "3: a tap in flight on an episode the server does not know: queued",
                       attempt: UltraAttempt(submitting: true), expected: .working(stage: "queued", delayed: false)),
            ResolveRow(why: "3: beats a failed episode (Try again was just tapped)",
                       episode: ultraEpisode(.failed, reason: "enclosure_unavailable"),
                       attempt: UltraAttempt(submitting: true), expected: .working(stage: "queued", delayed: false)),
            ResolveRow(why: "3: beats a held refusal", attempt: UltraAttempt(submitting: true, refusal: .reason(nil)),
                       expected: .working(stage: "queued", delayed: false)),
            ResolveRow(why: "3: beats a processing episode's own stage",
                       episode: ultraEpisode(.processing, stage: "transcribing", delayed: true),
                       attempt: UltraAttempt(submitting: true), expected: .working(stage: "queued", delayed: false)),
            ResolveRow(why: "4: processing carries its stage and delayed",
                       episode: ultraEpisode(.processing, stage: "transcribing", delayed: true),
                       expected: .working(stage: "transcribing", delayed: true)),
            ResolveRow(why: "4: no stage reads queued", episode: ultraEpisode(.processing),
                       expected: .working(stage: "queued", delayed: false)),
            ResolveRow(why: "4: delayed false", episode: ultraEpisode(.processing, stage: "analysing", delayed: false),
                       expected: .working(stage: "analysing", delayed: false)),
            ResolveRow(why: "4: a stage word this build does not know passes through (UltraReasonCopy.stageWord reads it as Queued)",
                       episode: ultraEpisode(.processing, stage: "reticulating"),
                       expected: .working(stage: "reticulating", delayed: false)),
            ResolveRow(why: "4: beats a held refusal", episode: ultraEpisode(.processing, stage: "analysing"),
                       attempt: UltraAttempt(refusal: .reason(nil)), expected: .working(stage: "analysing", delayed: false)),
            ResolveRow(why: "4: beats a held allowance refusal", episode: ultraEpisode(.processing, stage: "analysing"),
                       credits: ultraCredits(balance: 10), attempt: UltraAttempt(refusal: refused),
                       expected: .working(stage: "analysing", delayed: false)),
        ])
    }

    func test_resolve_row5_anAllowanceRefusalIsHistoryOnceTheBalanceCoversIt() {
        let needs66 = UltraAttemptRefusal.allowance(UltraCreditsRefusal(balance: 10, needed: 66, refillAt: renewsLater))
        let noDate = UltraAttemptRefusal.allowance(UltraCreditsRefusal(balance: 10, needed: 66, refillAt: nil))
        let noNeed = UltraAttemptRefusal.allowance(UltraCreditsRefusal(balance: 10, needed: nil, refillAt: nil))
        assertRows([
            ResolveRow(why: "5: the refusal's need beats the balance, with the refusal's own date",
                       credits: ultraCredits(balance: 10), attempt: UltraAttempt(refusal: needs66),
                       expected: .credits(balance: 10, needed: 66, refillAt: renewsLater)),
            ResolveRow(why: "5: no date in the refusal: the credits' date", credits: ultraCredits(balance: 10),
                       attempt: UltraAttempt(refusal: noDate), expected: .credits(balance: 10, needed: 66, refillAt: renews)),
            ResolveRow(why: "5: no date anywhere: nil, for the card to say it without one",
                       credits: ultraCredits(balance: 10, refillAt: nil), attempt: UltraAttempt(refusal: noDate),
                       expected: .credits(balance: 10, needed: 66, refillAt: nil)),
            ResolveRow(why: "5: no need in the refusal: the card's own cost (66 for an hour)", credits: ultraCredits(balance: 10),
                       attempt: UltraAttempt(refusal: noNeed), expected: .credits(balance: 10, needed: 66, refillAt: renews)),
            ResolveRow(why: "5: no need, an already-processed episode: its estimatedCredits",
                       episode: ultraEpisode(.available, estimated: 14), credits: ultraCredits(balance: 10),
                       attempt: UltraAttempt(refusal: noNeed), expected: .credits(balance: 10, needed: 14, refillAt: renews)),
            ResolveRow(why: "5: a free delivery and a balance of 0: the refusal's need of 0 is covered, so the card unlocks",
                       episode: ultraEpisode(.available, estimated: 0), credits: ultraCredits(balance: 0),
                       attempt: UltraAttempt(refusal: noNeed), expected: .unlock(cost: 0, lengthKnown: true, already: true, balance: 0)),
            ResolveRow(why: "5: a free delivery against a negative balance keeps the server's own refusal, with a need of 0 (row 11's "
                       + "`cost > 0` is not in row 5; a negative balance never reaches the client)",
                       episode: ultraEpisode(.available, estimated: 0), credits: ultraCredits(balance: -3.5),
                       attempt: UltraAttempt(refusal: noNeed), expected: .credits(balance: -3.5, needed: 0, refillAt: renews)),
            ResolveRow(why: "5: the balance covers the need again: the refusal is history, the card unlocks",
                       credits: ultraCredits(balance: 100), attempt: UltraAttempt(refusal: needs66),
                       expected: .unlock(cost: 66, lengthKnown: true, already: false, balance: 100)),
            ResolveRow(why: "5: a balance equal to the need covers it", credits: ultraCredits(balance: 66),
                       attempt: UltraAttempt(refusal: needs66),
                       expected: .unlock(cost: 66, lengthKnown: true, already: false, balance: 66)),
            ResolveRow(why: "5: a fractional balance under the need is still short", credits: ultraCredits(balance: 65.5),
                       attempt: UltraAttempt(refusal: needs66), expected: .credits(balance: 65.5, needed: 66, refillAt: renewsLater)),
            ResolveRow(why: "5: beats a failed episode while the balance is short",
                       episode: ultraEpisode(.failed, reason: "enclosure_unavailable"), credits: ultraCredits(balance: 10),
                       attempt: UltraAttempt(refusal: needs66), expected: .credits(balance: 10, needed: 66, refillAt: renewsLater)),
            ResolveRow(why: "5: skipped once covered, so a failed episode shows its own state",
                       episode: ultraEpisode(.failed, reason: "enclosure_unavailable"), credits: ultraCredits(balance: 100),
                       attempt: UltraAttempt(refusal: needs66), expected: .failed(reason: "enclosure_unavailable")),
            ResolveRow(why: "5: skipped once covered, so an unsupported feed shows its own state",
                       feed: UltraFeedInfo(supported: false, reason: "private_feed"), credits: ultraCredits(balance: 100),
                       attempt: UltraAttempt(refusal: needs66), expected: .unavailable(reason: "private_feed")),
        ])
    }

    func test_permanentReasons_areTheEightOfSpec6_2() {
        XCTAssertEqual(UltraCardState.permanentReasons,
                       ["private_feed", "blocked", "unsupported_language", "no_guid",
                        "not_in_feed", "guid_not_in_feed", "too_large", "robots_disallow"])
    }

    func test_resolve_rows6and7_theServersAnswerToTheLastTapOutranksTheFeedAndTheEpisode() {
        var rows: [ResolveRow] = []
        for reason in UltraCardState.permanentReasons.sorted() {
            rows.append(ResolveRow(why: "6: \(reason) cannot be tried again", attempt: UltraAttempt(refusal: .reason(reason)),
                                   expected: .unavailable(reason: reason)))
        }
        let retryable: [String?] = [nil, "", "enclosure_unavailable", "feed_unreachable", "feed_gone", "attempt_timeout",
                                    "download_stalled", "client_failed", "PRIVATE_FEED", "a_reason_from_a_newer_server"]
        for reason in retryable {
            rows.append(ResolveRow(why: "7: \(reason ?? "nil") can be tried again", attempt: UltraAttempt(refusal: .reason(reason)),
                                   expected: .failed(reason: reason)))
        }
        rows += [
            ResolveRow(why: "6: beats an unsupported feed's own reason", feed: UltraFeedInfo(supported: false, reason: "blocked"),
                       attempt: UltraAttempt(refusal: .reason("private_feed")), expected: .unavailable(reason: "private_feed")),
            ResolveRow(why: "6: beats a failed episode", episode: ultraEpisode(.failed, reason: "enclosure_unavailable"),
                       attempt: UltraAttempt(refusal: .reason("blocked")), expected: .unavailable(reason: "blocked")),
            ResolveRow(why: "7: beats an unavailable episode", episode: ultraEpisode(.unavailable, reason: "too_large"),
                       attempt: UltraAttempt(refusal: .reason(nil)), expected: .failed(reason: nil)),
            ResolveRow(why: "7: beats an unsupported feed", feed: UltraFeedInfo(supported: false, reason: "private_feed"),
                       attempt: UltraAttempt(refusal: .reason(nil)), expected: .failed(reason: nil)),
            ResolveRow(why: "7: beats a known length the balance cannot cover", credits: ultraCredits(balance: 10),
                       attempt: UltraAttempt(refusal: .reason(nil)), expected: .failed(reason: nil)),
        ]
        assertRows(rows)
    }

    func test_resolve_rows8to10_whatTheServerSaysAboutTheFeedAndTheEpisode() {
        assertRows([
            ResolveRow(why: "8: an unsupported feed is unavailable with the feed's reason",
                       feed: UltraFeedInfo(supported: false, reason: "private_feed"), expected: .unavailable(reason: "private_feed")),
            ResolveRow(why: "8: with no reason", feed: UltraFeedInfo(supported: false, reason: nil), expected: .unavailable(reason: nil)),
            ResolveRow(why: "8: beats a failed episode", feed: UltraFeedInfo(supported: false, reason: "blocked"),
                       episode: ultraEpisode(.failed, reason: "enclosure_unavailable"), expected: .unavailable(reason: "blocked")),
            ResolveRow(why: "9: an unavailable episode", episode: ultraEpisode(.unavailable, reason: "too_large"),
                       expected: .unavailable(reason: "too_large")),
            ResolveRow(why: "9: with no reason", episode: ultraEpisode(.unavailable), expected: .unavailable(reason: nil)),
            ResolveRow(why: "10: a failed episode may be tried again, with the episode's reason",
                       episode: ultraEpisode(.failed, reason: "enclosure_unavailable"), expected: .failed(reason: "enclosure_unavailable")),
            ResolveRow(why: "10: with no reason", episode: ultraEpisode(.failed), expected: .failed(reason: nil)),
            ResolveRow(why: "10: worker_unavailable is not permanent: the card offers Try again",
                       episode: ultraEpisode(.failed, reason: "worker_unavailable"), expected: .failed(reason: "worker_unavailable")),
            ResolveRow(why: "10: beats a balance too low for a known length", episode: ultraEpisode(.failed, reason: "feed_gone"),
                       credits: ultraCredits(balance: 10), expected: .failed(reason: "feed_gone")),
            ResolveRow(why: "a state word this build does not know falls through to the live rows",
                       episode: ultraEpisode(.unknown("paused")),
                       expected: .unlock(cost: 66, lengthKnown: true, already: false, balance: 1000)),
        ])
    }

    func test_resolve_row11_blocksOnlyAKnownLength_againstTheRawBalance() {
        assertRows([
            ResolveRow(why: "11: a known length the balance cannot cover", credits: ultraCredits(balance: 10),
                       expected: .credits(balance: 10, needed: 66, refillAt: renews)),
            ResolveRow(why: "11: no date known: nil", credits: ultraCredits(balance: 10, refillAt: nil),
                       expected: .credits(balance: 10, needed: 66, refillAt: nil)),
            ResolveRow(why: "11: a balance equal to the cost covers it", credits: ultraCredits(balance: 66),
                       expected: .unlock(cost: 66, lengthKnown: true, already: false, balance: 66)),
            ResolveRow(why: "11: the raw balance is compared: 66.4 covers 66", credits: ultraCredits(balance: 66.4),
                       expected: .unlock(cost: 66, lengthKnown: true, already: false, balance: 66.4)),
            ResolveRow(why: "11: the raw balance is compared: 65.5 does not cover 66", credits: ultraCredits(balance: 65.5),
                       expected: .credits(balance: 65.5, needed: 66, refillAt: renews)),
            ResolveRow(why: "11: 66.4 does not cover 67", credits: ultraCredits(balance: 66.4, minCharge: 67),
                       expected: .credits(balance: 66.4, needed: 67, refillAt: renews)),
            ResolveRow(why: "11: a negative balance is compared as it is, and kept raw", credits: ultraCredits(balance: -3.5),
                       expected: .credits(balance: -3.5, needed: 66, refillAt: renews)),
            ResolveRow(why: "11: an unknown length never blocks: the estimate is a guess", durationSec: nil,
                       credits: ultraCredits(balance: 10),
                       expected: .unlock(cost: 66, lengthKnown: false, already: false, balance: 10)),
            ResolveRow(why: "11: a zero length is unknown", durationSec: 0, credits: ultraCredits(balance: 10),
                       expected: .unlock(cost: 66, lengthKnown: false, already: false, balance: 10)),
            ResolveRow(why: "11: a negative length is unknown", durationSec: -5, credits: ultraCredits(balance: 10),
                       expected: .unlock(cost: 66, lengthKnown: false, already: false, balance: 10)),
            ResolveRow(why: "11: one second over 48 hours is unknown", durationSec: 172_801, credits: ultraCredits(balance: 10),
                       expected: .unlock(cost: 66, lengthKnown: false, already: false, balance: 10)),
            ResolveRow(why: "11: exactly 48 hours is known", durationSec: 172_800, credits: ultraCredits(balance: 10),
                       expected: .credits(balance: 10, needed: 3168, refillAt: renews)),
            ResolveRow(why: "11: an already-processed episode is a known length even with no duration",
                       episode: ultraEpisode(.available, estimated: 14), durationSec: nil, credits: ultraCredits(balance: 10),
                       expected: .credits(balance: 10, needed: 14, refillAt: renews)),
            ResolveRow(why: "11: a free delivery (estimatedCredits 0) is never short, even against a negative balance",
                       episode: ultraEpisode(.available, estimated: 0), credits: ultraCredits(balance: -3.5),
                       expected: .unlock(cost: 0, lengthKnown: true, already: true, balance: -3.5)),
        ])
    }

    func test_resolve_row12_unlock_takesTheLowerChargeOfAnAlreadyProcessedEpisode() {
        assertRows([
            ResolveRow(why: "12: an episode the server does not know: the estimate from the feed's length",
                       expected: .unlock(cost: 66, lengthKnown: true, already: false, balance: 1000)),
            ResolveRow(why: "12: an already-processed episode takes estimatedCredits",
                       episode: ultraEpisode(.available, estimated: 14),
                       expected: .unlock(cost: 14, lengthKnown: true, already: true, balance: 1000)),
            ResolveRow(why: "12: estimatedCredits wins over a stated length and needs none",
                       episode: ultraEpisode(.available, estimated: 14), durationSec: nil,
                       expected: .unlock(cost: 14, lengthKnown: true, already: true, balance: 1000)),
            ResolveRow(why: "12: an already-processed episode with no estimatedCredits uses the estimate, still known",
                       episode: ultraEpisode(.available), durationSec: nil,
                       expected: .unlock(cost: 66, lengthKnown: true, already: true, balance: 1000)),
            ResolveRow(why: "12: estimatedCredits 0 is a cost of 0, not a missing one",
                       episode: ultraEpisode(.available, estimated: 0),
                       expected: .unlock(cost: 0, lengthKnown: true, already: true, balance: 1000)),
            ResolveRow(why: "12: minCharge applies", durationSec: 1, credits: ultraCredits(minCharge: 5),
                       expected: .unlock(cost: 5, lengthKnown: true, already: false, balance: 1000)),
            ResolveRow(why: "12: the balance is carried raw", credits: ultraCredits(balance: 49_937.9),
                       expected: .unlock(cost: 66, lengthKnown: true, already: false, balance: 49_937.9)),
        ])
    }

    // MARK: - UltraUnlockFigures (the block that rows 5, 11 and 12 share, and that Try again's confirmation reuses)

    /// `UltraCardState.resolve` takes its already / cost / lengthKnown from this function, so an `.unlock` card and a Try again of the
    /// same episode name the same figures (a `.failed` state carries none). They follow the episode and the rates, never a failure.
    func test_unlockFigures_takeTheEpisodeFirst_thenTheEstimate_andCarryTheRawBalance() {
        let rows: [(why: String, episode: UltraEpisodeState?, durationSec: Int?, balance: Double, expected: UltraUnlockFigures)] = [
            ("never processed, one hour: the estimate from the stated length", nil, 3600, 1000,
             UltraUnlockFigures(cost: 66, lengthKnown: true, already: false, balance: 1000)),
            ("never processed, half an hour", nil, 1800, 1000,
             UltraUnlockFigures(cost: 33, lengthKnown: true, already: false, balance: 1000)),
            ("never processed, no stated length: the default estimate, a guess", nil, nil, 1000,
             UltraUnlockFigures(cost: 66, lengthKnown: false, already: false, balance: 1000)),
            ("never processed, one second over 48 hours: a guess too", nil, 172_801, 1000,
             UltraUnlockFigures(cost: 66, lengthKnown: false, already: false, balance: 1000)),
            ("available takes estimatedCredits, and its length is known", ultraEpisode(.available, estimated: 14), 3600, 1000,
             UltraUnlockFigures(cost: 14, lengthKnown: true, already: true, balance: 1000)),
            ("available needs no stated length", ultraEpisode(.available, estimated: 14), nil, 1000,
             UltraUnlockFigures(cost: 14, lengthKnown: true, already: true, balance: 1000)),
            ("available without a figure uses the estimate, still known", ultraEpisode(.available), 3600, 1000,
             UltraUnlockFigures(cost: 66, lengthKnown: true, already: true, balance: 1000)),
            ("estimatedCredits 0 is a cost of 0, not a missing one", ultraEpisode(.available, estimated: 0), 3600, 1000,
             UltraUnlockFigures(cost: 0, lengthKnown: true, already: true, balance: 1000)),
            ("a state word this build does not know is not already processed", ultraEpisode(.unknown("later")), 1800, 1000,
             UltraUnlockFigures(cost: 33, lengthKnown: true, already: false, balance: 1000)),
            ("a failed episode is not already processed: Try again names a fresh unlock's figures",
             ultraEpisode(.failed, reason: "feed_gone"), 3600, 40,
             UltraUnlockFigures(cost: 66, lengthKnown: true, already: false, balance: 40)),
            ("the balance is carried raw", nil, 3600, 49_937.9,
             UltraUnlockFigures(cost: 66, lengthKnown: true, already: false, balance: 49_937.9)),
        ]
        for row in rows {
            let figures = UltraUnlockFigures.resolve(episode: row.episode, credits: ultraCredits(balance: row.balance),
                                                     durationSec: row.durationSec)
            XCTAssertEqual(figures, row.expected, row.why)
        }
    }

    // MARK: - UltraReasonCopy

    func test_sentence_mapsEveryServerReasonToItsKey_andAnythingElseToGeneric() {
        let generic = "ultra.reasons.generic"
        let rows: [(reason: String?, key: String)] = [
            ("private_feed", "ultra.reasons.privateFeed"),
            ("unsupported_language", "ultra.reasons.unsupportedLanguage"),
            ("no_guid", "ultra.reasons.noGuid"),
            ("not_in_feed", "ultra.reasons.notInFeed"),
            ("guid_not_in_feed", "ultra.reasons.notInFeed"),
            ("blocked", "ultra.reasons.blocked"),
            ("too_large", "ultra.reasons.tooLarge"),
            ("robots_disallow", "ultra.reasons.robotsDisallow"),
            ("enclosure_unavailable", "ultra.reasons.enclosureUnavailable"),
            ("feed_gone", "ultra.reasons.feedUnreachable"),
            ("feed_unreachable", "ultra.reasons.feedUnreachable"),
            ("worker_unavailable", "ultra.reasons.serviceUnavailable"),
            (nil, generic),
            ("", generic),
            ("attempt_timeout", generic),
            ("lease_expired", generic),
            ("download_stalled", generic),
            ("client_failed", generic),
            ("unknown", generic),
            ("PRIVATE_FEED", generic),
            ("a_reason_from_a_newer_server", generic),
        ]
        for row in rows {
            XCTAssertEqual(UltraReasonCopy.sentence(for: row.reason).key, row.key, "reason \(row.reason ?? "nil")")
        }
    }

    func test_sentence_everyPermanentReasonHasItsOwnSentence_notTheGenericOne() {
        for reason in UltraCardState.permanentReasons {
            XCTAssertNotEqual(UltraReasonCopy.sentence(for: reason).key, "ultra.reasons.generic", reason)
        }
        XCTAssertFalse(UltraCardState.permanentReasons.isEmpty)
    }

    func test_stageWord_mapsTheFiveStages_andAnUnknownStageReadsQueued() {
        let rows: [(stage: String, key: String)] = [
            ("queued", "ultra.stages.queued"),
            ("downloading", "ultra.stages.downloading"),
            ("transcribing", "ultra.stages.transcribing"),
            ("analysing", "ultra.stages.analysing"),
            ("uploading", "ultra.stages.uploading"),
            ("", "ultra.stages.queued"),
            ("Transcribing", "ultra.stages.queued"),
            ("reticulating", "ultra.stages.queued"),
        ]
        for row in rows {
            XCTAssertEqual(UltraReasonCopy.stageWord(for: row.stage).key, row.key, "stage \(row.stage.debugDescription)")
        }
    }

    // MARK: creditsBody(refillAt:)

    func test_creditsBody_namesTheMonthOfTheRenewalDate_inTheUsersLocale() throws {
        let sentence = "This episode needs more than you have left. Your allowance renews on"
        XCTAssertEqual(UltraReasonCopy.creditsBody(refillAt: renews, locale: Locale(identifier: "en_US"), timeZone: .gmt),
                       "\(sentence) Nov 1, 2026.")
        XCTAssertEqual(UltraReasonCopy.creditsBody(refillAt: renews, locale: Locale(identifier: "en_GB"), timeZone: .gmt),
                       "\(sentence) 1 Nov 2026.")
        let german = UltraReasonCopy.creditsBody(refillAt: renews, locale: Locale(identifier: "de_DE"), timeZone: .gmt)
        XCTAssertTrue(german.contains("Nov") && german.contains("2026"), "the month is named, not numbered: \(german)")

        // The date is the listener's own day: 01:00 UTC on 1 November is still 31 October in Los Angeles.
        let lateOctoberInLosAngeles = Date(timeIntervalSince1970: 1_793_494_800)
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        XCTAssertEqual(UltraReasonCopy.creditsBody(refillAt: lateOctoberInLosAngeles, locale: Locale(identifier: "en_US"), timeZone: losAngeles),
                       "\(sentence) Oct 31, 2026.")
        XCTAssertEqual(UltraReasonCopy.creditsBody(refillAt: lateOctoberInLosAngeles, locale: Locale(identifier: "en_US"), timeZone: .gmt),
                       "\(sentence) Nov 1, 2026.")
    }

    /// No date means the sentence without one, never "renews on ." or a placeholder.
    func test_creditsBody_withNoDate_isTheDatelessSentence() {
        let body = UltraReasonCopy.creditsBody(refillAt: nil, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(body, "This episode needs more than you have left.")
        for fragment in ["renews", " on.", "%@", "()", "nil", "null", "1970", "Jan 1"] {
            XCTAssertFalse(body.localizedCaseInsensitiveContains(fragment), "\(fragment.debugDescription) in: \(body)")
        }
    }

    // MARK: - The free unlock of a showcase podcast

    /// With `free`, rows 5 and 11 (the two that read the allowance) are skipped and row 12 names a cost of zero on a known length, so
    /// the card offers an unlock the press of which asks nothing (`UltraUnlockAction.decide` answers `.unlockNow`).
    func test_aFreeUnlock_costsNothing_skipsTheAllowanceRows_andUnlocksWithoutAsking() {
        let feed = UltraFeedInfo(supported: true, reason: nil)
        let short = UltraAttemptRefusal.allowance(UltraCreditsRefusal(balance: -5, needed: 66, refillAt: renewsLater))
        let rows: [(why: String, episode: UltraEpisodeState?, attempt: UltraAttempt?, free: Bool, expected: UltraCardState)] = [
            ("row 11: a negative balance and a known length", nil, nil, true,
             .unlock(cost: 0, lengthKnown: true, already: false, balance: -5)),
            ("row 11, not free: the same inputs say there is not enough", nil, nil, false,
             .credits(balance: -5, needed: 66, refillAt: renews)),
            ("row 5: a held allowance refusal is skipped", nil, UltraAttempt(refusal: short), true,
             .unlock(cost: 0, lengthKnown: true, already: false, balance: -5)),
            ("row 5, not free: it is kept", nil, UltraAttempt(refusal: short), false,
             .credits(balance: -5, needed: 66, refillAt: renewsLater)),
            ("an already processed episode is still `already`", ultraEpisode(.available, estimated: 7), nil, true,
             .unlock(cost: 0, lengthKnown: true, already: true, balance: -5)),
            ("a rate-limited or failed attempt still outranks it (row 6)", nil, UltraAttempt(refusal: .reason(nil)), true,
             .failed(reason: nil)),
            ("a permanent refusal still outranks it (row 7)", nil, UltraAttempt(refusal: .reason("blocked")), true,
             .unavailable(reason: "blocked")),
            ("a submitting attempt is still working (row 3)", nil, UltraAttempt(submitting: true), true,
             .working(stage: "queued", delayed: false)),
            ("a processing episode is still working (row 4)", ultraEpisode(.processing, stage: "analysing"), nil, true,
             .working(stage: "analysing", delayed: false)),
            ("a failed episode is still failed (row 10)", ultraEpisode(.failed, reason: "enclosure_unavailable"), nil, true,
             .failed(reason: "enclosure_unavailable")),
            ("an unavailable episode is still unavailable (row 9)", ultraEpisode(.unavailable, reason: "too_large"), nil, true,
             .unavailable(reason: "too_large")),
        ]
        for row in rows {
            let card = UltraCardState.resolve(feed: feed, episode: row.episode, credits: ultraCredits(balance: -5), durationSec: 3600,
                                              sawUnready: false, attempt: row.attempt, free: row.free)
            XCTAssertEqual(card, row.expected, row.why)
        }
        // An unsupported feed is still unavailable (row 8), and nothing is drawn before the reads (row 1).
        XCTAssertEqual(UltraCardState.resolve(feed: UltraFeedInfo(supported: false, reason: "private_feed"), episode: nil,
                                              credits: ultraCredits(balance: -5), durationSec: 3600, sawUnready: false, attempt: nil,
                                              free: true), .unavailable(reason: "private_feed"))
        XCTAssertEqual(UltraCardState.resolve(feed: nil, episode: nil, credits: ultraCredits(balance: -5), durationSec: 3600,
                                              sawUnready: false, attempt: nil, free: true), .hidden)

        // And a press asks nothing, with the confirmation on: the figures are a cost of zero on a known length.
        let free = UltraCardState.resolve(feed: feed, episode: nil, credits: ultraCredits(balance: -5), durationSec: 3600,
                                          sawUnready: false, attempt: nil, free: true)
        XCTAssertEqual(UltraUnlockAction.decide(state: free, instant: false, rateLimited: false), .unlockNow)
        XCTAssertEqual(UltraUnlockAction.decide(state: free, instant: false, rateLimited: true), .none, "a rate limit still stops it")
    }

    /// The Try again of a free card passes figures of a cost of zero on a known length, so it does not ask either, where the same
    /// failed card of an ordinary episode (no figures of its own) asks first.
    func test_aFreeTryAgain_unlocksWithoutAsking() {
        let credits = ultraCredits(balance: -5)
        let failed = ultraEpisode(.failed, reason: "enclosure_unavailable")
        let free = UltraUnlockFigures.resolve(episode: failed, credits: credits, durationSec: 3600, free: true)
        XCTAssertEqual(free, UltraUnlockFigures(cost: 0, lengthKnown: true, already: false, balance: -5))
        XCTAssertEqual(UltraUnlockAction.decide(state: .failed(reason: nil), instant: false, rateLimited: false, retryFigures: free), .unlockNow)

        let ordinary = UltraUnlockFigures.resolve(episode: failed, credits: credits, durationSec: 3600)
        XCTAssertEqual(ordinary, UltraUnlockFigures(cost: 66, lengthKnown: true, already: false, balance: -5), "free defaults to false")
        XCTAssertEqual(UltraUnlockAction.decide(state: .failed(reason: nil), instant: false, rateLimited: false, retryFigures: ordinary),
                       .confirm(cost: 66, lengthKnown: true, already: false, balance: -5))
    }
}

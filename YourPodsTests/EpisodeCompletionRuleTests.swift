import XCTest
@testable import YourPods

/// The one definition of "finished", extracted so this device's own listening can ask it.
///
/// The app has always owned a threshold — 95% of the episode, lowered by a configured
/// outro, floored at 80% — but it lived on `EpisodeActionSyncService` and was consulted
/// **only while applying inbound sync**. Local playback never measured itself against it,
/// which is half of why leaving an episode two minutes from the end was never a finish.
///
/// This phase moves the rule and changes nothing. `completionRemainingSeconds` is accepted
/// and defaulted to `0`, which makes its clause `total - 0 == total` and therefore unable
/// to bind — so every existing answer is preserved by construction, and the real proof is
/// that `SmartCompletionThresholdTests` passes **unchanged** against the forwarded symbols.
/// A behaviour change in an extraction commit is indistinguishable from a mistake.
///
/// ## Four rules the web client mirrors exactly
///
/// These are a cross-client contract, not local detail, and the web player is **deployed
/// to production** against them. Any change here is a change to shipped behaviour on
/// another platform and has to be agreed before it lands, not after:
///
/// 1. `totalDuration <= 60` returns **the duration itself**, not a fraction — so a short
///    item only completes at a genuine 100%.
/// 2. Both conversions **truncate**. `Math.floor` on the other side, never `round`.
/// 3. The floor is applied **last**: `max(floor, min(...))`.
/// 4. An unknown or non-positive duration is unanswerable, never zero.
final class EpisodeCompletionRuleTests: XCTestCase {

    // MARK: - The threshold

    /// One table rather than a method per case. Rows are chosen so that each of the four
    /// contract rules above has at least one row that fails if it is broken.
    ///
    /// Every row passes `completionRemainingSeconds: 0` — the clause switched off — so this
    /// table is the app's pre-`completionRemainingSec` behaviour, preserved. The table at
    /// the shipped default lives in `test_effectiveCompletionThreshold_atTheDefaultRemaining_matrix`,
    /// and the two together are what make the change legible: this one says what did not
    /// move, that one says what did.
    func test_effectiveCompletionThreshold_matrix() {
        // total, skipOutro, expected, why
        let cases: [(Int, Int, Int, String)] = [
            // Rule 1 — at or under a minute the threshold IS the duration.
            (60, 0, 60, "EDGE: exactly a minute — the guard returns the duration itself"),
            (60, 30, 60, "EDGE: a minute with an outro set — still the duration, outro ignored"),
            (30, 0, 30, "EDGE: half a minute"),
            (61, 0, 57, "EDGE: one second over the guard — 95% applies (0.95 x 61 = 57.95 -> 57)"),

            // The ordinary band: 95% wins, outro does not reach it.
            (1200, 0, 1140, "20:00, no outro — 95%"),
            (3600, 0, 3420, "60:00, no outro — 95%"),
            (10800, 0, 10260, "3:00:00, no outro — 95%"),
            (1200, 30, 1140, "20:00, 30s outro — 95% is still the lower of the two"),

            // The outro clause binds.
            (1200, 90, 1110, "20:00, 90s outro — total minus outro is lower than 95%"),
            (3600, 600, 3000, "60:00, 10m outro"),

            // Rule 3 — the floor is applied last and overrides a generous outro.
            (1200, 300, 960, "20:00, 5m outro — floor binds at 80%"),
            (1200, 1200, 960, "EDGE: outro equal to the whole episode — floor still binds"),
            (1200, 5000, 960, "EDGE: absurd outro — floor still binds, never negative"),
            (240, 300, 192, "EDGE: outro longer than the episode — floor binds, still positive"),

            // Rule 2 — truncation, in the rows where rounding would disagree.
            (1021, 0, 969, "TRUNCATION: 0.95 x 1021 = 969.95 -> 969, not 970"),
            (256, 60, 204, "TRUNCATION: floor 0.80 x 256 = 204.8 -> 204, not 205, and it binds here"),

            // Negative input is not a real state, but the rule must not invent one.
            (1200, -50, 1140, "EDGE: negative outro is clamped to zero, not added to the total"),
        ]

        for (total, outro, expected, why) in cases {
            XCTAssertEqual(
                EpisodeCompletionRule.effectiveCompletionThreshold(
                    totalDuration: total, skipOutroSeconds: outro, completionRemainingSeconds: 0
                ),
                expected,
                "total=\(total) outro=\(outro) — \(why)"
            )
        }
    }

    /// Two properties of the clause that no single row of a table can state.
    ///
    /// The old version of this test compared an explicit `0` against *omitting* the
    /// argument, which was the proof that the extraction commit was inert. The parameter no
    /// longer has a default, so that comparison can no longer be written — and a test that
    /// can no longer fail is worse than no test. These two replace it with the properties
    /// the clause actually has to hold, both of which a table of literals would only sample:
    ///
    /// 1. **Monotonic.** Asking for more seconds of slack can never move the bar *up*. This
    ///    is the property a user relies on when they turn the number up and expect episodes
    ///    to complete sooner, and it is the one an ill-considered `max`/`min` swap breaks.
    /// 2. **`0` is off, and negative is `0`.** Not merely "small" — genuinely neutral, which
    ///    is what lets the setting be switched off rather than only turned down.
    func test_moreRemaining_neverRaisesTheBar_andZeroIsOff() {
        for total in [30, 61, 120, 240, 300, 600, 1021, 1200, 3600, 14400] {
            for outro in [0, 30, 90, 300, 5000] {
                func threshold(_ remaining: Int) -> Int {
                    EpisodeCompletionRule.effectiveCompletionThreshold(
                        totalDuration: total, skipOutroSeconds: outro, completionRemainingSeconds: remaining
                    )
                }

                var previous = threshold(0)
                for remaining in [15, 30, 60, 120, 300, 5000] {
                    let current = threshold(remaining)
                    XCTAssertLessThanOrEqual(
                        current, previous,
                        "total=\(total) outro=\(outro) remaining=\(remaining) — more slack must never raise the bar"
                    )
                    previous = current
                }

                XCTAssertEqual(threshold(-50), threshold(0),
                               "total=\(total) outro=\(outro) — a negative remaining clamps to off, it does not add to the total")
            }
        }
    }

    /// The shipped default is one number, read by the setting and by both sync fallbacks.
    ///
    /// Three call paths need a value when no user preference is reachable, and if they ever
    /// disagree the disagreement is invisible — each one still returns a plausible
    /// threshold, and the only symptom is a device completing episodes at a moment the user
    /// never chose. Pinning the literal here is what makes a drift a test failure.
    func test_theDefaultRemaining_isSixtySeconds() {
        XCTAssertEqual(EpisodeCompletionRule.defaultCompletionRemainingSeconds, 60)
    }

    // MARK: - The floor

    func test_minimumCompletionFraction_is80Percent() {
        XCTAssertEqual(EpisodeCompletionRule.minimumCompletionFraction, 0.80, accuracy: .ulpOfOne,
                       "one number with one meaning — the threshold's floor and the credibility bar a reported total must clear")
    }

    func test_minimumCompletionFloor_truncates() {
        // 80% of a whole-second duration is fractional for four in five durations, and
        // rounding up would make the credibility bar a second stricter than the floor it
        // has to agree with.
        XCTAssertEqual(EpisodeCompletionRule.minimumCompletionFloor(of: 256), 204, "204.8 truncates to 204")
        XCTAssertEqual(EpisodeCompletionRule.minimumCompletionFloor(of: 1021), 816, "816.8 truncates to 816")
        XCTAssertEqual(EpisodeCompletionRule.minimumCompletionFloor(of: 1200), 960, "exact, no truncation to do")
    }

    // MARK: - The forwarders

    /// `EpisodeActionSyncService` keeps all three symbols, and they must answer identically.
    ///
    /// Six call sites still reach the rule through the sync service — and only three of
    /// them are gated off for Pro accounts, so this is not a formality: the two `.ask`
    /// position resolutions and the conflict-sheet suppression run for every account type.
    /// If a forwarder drifts, the sheet a Pro user sees drifts with it.
    func test_theSyncServiceForwards_ratherThanKeepingItsOwnCopy() {
        for total in [30, 60, 61, 240, 256, 1021, 1200, 3600, 10800] {
            for outro in [0, 30, 90, 300, 1200, 5000] {
                for remaining in [0, 60, 120, 5000] {
                    XCTAssertEqual(
                        EpisodeActionSyncService.effectiveCompletionThreshold(
                            totalDuration: total, skipOutroSeconds: outro,
                            completionRemainingSeconds: remaining
                        ),
                        EpisodeCompletionRule.effectiveCompletionThreshold(
                            totalDuration: total, skipOutroSeconds: outro,
                            completionRemainingSeconds: remaining
                        ),
                        "total=\(total) outro=\(outro) remaining=\(remaining) — the sync service must forward, not restate"
                    )
                }
            }
        }

        XCTAssertEqual(EpisodeActionSyncService.minimumCompletionFraction,
                       EpisodeCompletionRule.minimumCompletionFraction, accuracy: .ulpOfOne)
        for duration in [61, 256, 1021, 1200] {
            XCTAssertEqual(EpisodeActionSyncService.minimumCompletionFloor(of: duration),
                           EpisodeCompletionRule.minimumCompletionFloor(of: duration),
                           "duration=\(duration)")
        }
    }

    // MARK: - The third clause, at the shipped default

    /// The C=60 table, pinned so the numbers users actually get cannot move unnoticed.
    ///
    /// Every row here is also a row in the web client's table — this is the same arithmetic
    /// running on two platforms, and the two were derived independently before being
    /// compared. Three properties are worth reading off it rather than trusting prose:
    ///
    /// - **Nothing at or above 20:00 moves at all.** The crossover is `total < 20 * C`, so
    ///   at C=60 that is 1200s, where the 95% clause and the `total - C` clause are exactly
    ///   equal. Above it, 95% is already the more generous of the two and `total - C` never
    ///   binds. The 20:00 row therefore reads identically before and after the change, and
    ///   is here precisely because it cannot distinguish them: it is the boundary.
    /// - **The largest shift anywhere is 45 seconds**, at exactly 5:00. For `5C <= T < 20C`
    ///   the shift is `C - 0.05 * T`, maximised at `T = 5C` where it equals `0.75 * C`;
    ///   below `5C` the floor binds and the shift is `0.15 * T`. Both branches meet at 45s.
    /// - **The reported bug is not fixed by this constant.** A 60:00 episode's threshold is
    ///   57:00 at C=60, at C=120, and today. Leaving at 58:30 gets recorded because the rule
    ///   is finally asked about this device's own listening, which is a later phase. The
    ///   setting is a separate, smaller generosity adjustment riding along.
    func test_effectiveCompletionThreshold_atTheDefaultRemaining_matrix() {
        // total, skipOutro, completionRemaining, expected, why
        let cases: [(Int, Int, Int, Int, String)] = [
            // Long episodes: 95% is already more generous. Nothing moves.
            (14400, 0, 60, 13680, "4:00:00 — unchanged, 95% binds"),
            (3600, 0, 60, 3420, "60:00 — unchanged, 95% binds"),
            (2400, 0, 60, 2280, "40:00 — unchanged, 95% binds"),
            (1200, 0, 60, 1140, "20:00 — THE CROSSOVER: 95% and total-60 are exactly equal"),

            // Below the crossover the new clause binds, and the shift grows then reverses.
            (900, 0, 60, 840, "15:00 — was 855, moves 15s"),
            (600, 0, 60, 540, "10:00 — was 570, moves 30s"),
            (300, 0, 60, 240, "5:00 — was 285, moves 45s: the maximum shift anywhere"),
            (240, 0, 60, 192, "4:00 — was 228; the floor binds and caps the shift at 36s"),
            (120, 0, 60, 96, "2:00 — was 114; the floor binds, shift 18s"),

            // Rule 1 survives the new clause: at or under a minute the threshold IS the duration.
            (60, 0, 60, 60, "EDGE: exactly a minute — the guard returns before any clause"),
            (30, 0, 60, 30, "EDGE: half a minute — still the duration itself"),
            (61, 0, 60, 48, "EDGE: one second over the guard — total-60 is 1s, so the 80% floor binds hard"),

            // Most-generous-wins, across both configurable clauses.
            (600, 30, 60, 540, "10:00 with a 30s outro — the global clause is the more generous"),
            (600, 120, 60, 480, "10:00 with a 2m outro — the per-show clause is the more generous"),

            // Rule 3 — the floor is still applied last, with the new clause present.
            (1200, 300, 60, 960, "20:00 with a 5m outro — floor binds over both clauses"),
            (1200, 0, 5000, 960, "EDGE: an absurd remaining cannot push below the 80% floor"),
            (1200, 0, -50, 1140, "EDGE: a negative remaining is clamped, not added to the total"),

            // Rule 2 — truncation, in rows where rounding would disagree.
            (4001, 0, 60, 3800, "TRUNCATION: 0.95 x 4001 = 3800.95 -> 3800, and it binds above the crossover"),
            (256, 0, 60, 204, "TRUNCATION: floor 0.80 x 256 = 204.8 -> 204, and the floor binds here"),

            // Zero means off: the answer is exactly today's.
            (600, 0, 0, 570, "10:00 with the clause off — today's answer, unchanged"),
            (300, 0, 0, 285, "5:00 with the clause off — today's answer, unchanged"),
        ]

        for (total, outro, remaining, expected, why) in cases {
            XCTAssertEqual(
                EpisodeCompletionRule.effectiveCompletionThreshold(
                    totalDuration: total, skipOutroSeconds: outro, completionRemainingSeconds: remaining
                ),
                expected,
                "total=\(total) outro=\(outro) remaining=\(remaining) — \(why)"
            )
        }
    }

    // MARK: - Leaving an episode

    /// `leavingImpliesCompletion` is the question local playback asks, and it is the half
    /// the app has never had. The threshold above answers "where is the line"; this answers
    /// "did this listener cross it", and it is the only entry point that takes the `Double`
    /// seconds the audio layer actually holds.
    ///
    /// The conversion is where the danger is. `AVPlayerItem.duration` is `NaN` until the
    /// asset loads, and `Int(Double.nan)` is a **runtime trap**, not a wrong answer — the
    /// same trap `PlayerManager.authoritativePushDuration` exists to avoid. Every guard here
    /// runs before any `Int` conversion.
    func test_leavingImpliesCompletion_matrix() {
        // position, duration, skipOutro, remaining, expected, why
        let cases: [(Double, Double, Int, Int, Bool, String)] = [
            // The reported bug, and the row this whole change exists for.
            (3510, 3600, 0, 60, true, "58:30 of 60:00 — the case users reported as never marked played"),
            (1800, 3600, 0, 60, false, "30:00 of 60:00 — half way is not finishing, and must stay that way"),
            (3419, 3600, 0, 60, false, "EDGE: one second short of the 57:00 bar"),
            (3420, 3600, 0, 60, true, "EDGE: exactly on the bar — the control for the row above"),

            // The new clause is what moves short episodes.
            (545, 600, 0, 60, true, "10:00 episode left at 9:05 — clears 9:00, would not clear 9:30"),
            (545, 600, 0, 0, false, "the same listen with the clause off — the bar is 9:30"),

            // Per-show outro still participates, still most-generous-wins.
            (480, 600, 120, 60, true, "a 2m outro is the more generous clause here"),
            (479, 600, 120, 60, false, "EDGE: one second short of that outro bar"),

            // NaN and infinity: these are states, not hypotheticals. An unloaded asset
            // yields NaN for both, and `Int(NaN)` traps rather than answering wrongly.
            (.nan, 3600, 0, 60, false, "EDGE: NaN position — an unloaded asset, must not trap"),
            (3510, .nan, 0, 60, false, "EDGE: NaN duration — the same asset state"),
            (.infinity, 3600, 0, 60, false, "EDGE: infinite position"),
            (3510, .infinity, 0, 60, false, "EDGE: a live stream has no end to be near"),

            // The row the plan singled out: the one input where a missing guard reads as
            // "finished" rather than as a crash. A zero duration gives a zero threshold,
            // which EVERY position clears — including zero.
            (0, 0, 0, 60, false, "EDGE: unknown duration is unanswerable, NOT complete"),
            (0, 3600, 0, 60, false, "EDGE: not a second played"),
            (100, 0, 0, 60, false, "EDGE: a position with no duration to measure it against"),
            (-5, 3600, 0, 60, false, "EDGE: a negative position is not a finish"),

            // Rule 1, at the boundary: a short item completes only at a genuine 100%.
            (44, 45, 0, 60, false, "EDGE: 44s of a 45s episode — under a minute, the bar is the duration itself"),
            (45, 45, 0, 60, true, "EDGE: the whole 45s — a genuine 100%"),
        ]

        for (position, duration, outro, remaining, expected, why) in cases {
            XCTAssertEqual(
                EpisodeCompletionRule.leavingImpliesCompletion(
                    positionSeconds: position, durationSeconds: duration,
                    skipOutroSeconds: outro, completionRemainingSeconds: remaining
                ),
                expected,
                "position=\(position) duration=\(duration) outro=\(outro) remaining=\(remaining) — \(why)"
            )
        }
    }

    /// It must be the same rule, not a second one that agrees today.
    ///
    /// Two functions that both decide completion is the exact defect this whole change
    /// removes — the app already had one definition in the sync layer and a different,
    /// implicit one in playback. So this sweeps whole-second positions across a duration
    /// and asserts the answer flips at precisely the threshold the other entry point names.
    func test_leavingImpliesCompletion_flipsExactlyAtTheThreshold_neverNearIt() {
        for duration in [61, 240, 600, 1021, 3600] {
            for outro in [0, 90, 300] {
                for remaining in [0, 60, 120] {
                    let bar = EpisodeCompletionRule.effectiveCompletionThreshold(
                        totalDuration: duration, skipOutroSeconds: outro,
                        completionRemainingSeconds: remaining
                    )
                    for position in 0...duration {
                        XCTAssertEqual(
                            EpisodeCompletionRule.leavingImpliesCompletion(
                                positionSeconds: Double(position), durationSeconds: Double(duration),
                                skipOutroSeconds: outro, completionRemainingSeconds: remaining
                            ),
                            position >= bar,
                            "duration=\(duration) outro=\(outro) remaining=\(remaining) position=\(position) bar=\(bar)"
                        )
                    }
                }
            }
        }
    }
}

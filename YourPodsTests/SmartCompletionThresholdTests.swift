import XCTest
@testable import YourPods

/// Tests for the smart completion threshold that accounts for skipOutroSeconds.
///
/// The static 95% threshold can miss episodes with large outros — if a user
/// has skipOutroSeconds = 300 on a 3600s episode, position 3300 means they've
/// heard all the content (91.7%). The smart threshold lowers it accordingly.
///
/// ## Why every expectation below survived the `completionRemainingSec` change unchanged
///
/// These calls now pass the shipped default explicitly, and **not one expected value
/// moved.** That is not luck: the new clause only binds below `20 * C` — 20:00 at the
/// default 60 — and every duration in this file (1560, 2400, 2421, 2550, 2700, 3600) is
/// above it, where 95% is already the more generous clause. So this file is now also the
/// evidence for the claim in the release notes: nothing at or above twenty minutes moves.
/// If a future change to the constant makes one of these rows fail, the claim has stopped
/// being true and the notes need rewriting, not the test.
@MainActor
final class SmartCompletionThresholdTests: XCTestCase {

    // MARK: - effectiveCompletionThreshold tests

    /// With no skipOutro, default is 95%.
    func test_threshold_noSkipOutro_returns95Percent() {
        let threshold = EpisodeActionSyncService.effectiveCompletionThreshold(
            totalDuration: 3600, skipOutroSeconds: 0,
            completionRemainingSeconds: EpisodeCompletionRule.defaultCompletionRemainingSeconds
        )
        XCTAssertEqual(threshold, Int(3600.0 * 0.95),
                       "Without skipOutro, threshold should be 95% of total duration")
    }

    /// With skipOutro = 300s on a 3600s episode (8.3%), the threshold should be
    /// total - skipOutro = 3300 (lower than 95% = 3420).
    func test_threshold_withSkipOutro_lowersThreshold() {
        let threshold = EpisodeActionSyncService.effectiveCompletionThreshold(
            totalDuration: 3600, skipOutroSeconds: 300,
            completionRemainingSeconds: EpisodeCompletionRule.defaultCompletionRemainingSeconds
        )
        XCTAssertEqual(threshold, 3300,
                       "With 300s skipOutro on 3600s episode, threshold should be 3300 (not 3420)")
    }

    /// When skipOutro would lower the threshold below 80%, clamp at 80%.
    func test_threshold_largeSkipOutro_clampsAt80Percent() {
        // skipOutro = 1000 on 3600s → threshold would be 2600 (72.2%)
        // Should be clamped to 80% = 2880
        let threshold = EpisodeActionSyncService.effectiveCompletionThreshold(
            totalDuration: 3600, skipOutroSeconds: 1000,
            completionRemainingSeconds: EpisodeCompletionRule.defaultCompletionRemainingSeconds
        )
        XCTAssertEqual(threshold, Int(3600.0 * 0.80),
                       "Threshold must never go below 80% even with large skipOutro")
    }

    /// When skipOutro is small (e.g. 30s on 3600s episode), 95% threshold
    /// is already lower — keep the standard 95%.
    func test_threshold_smallSkipOutro_keeps95Percent() {
        // skipOutro = 30 on 3600s → total - 30 = 3570 > 95% (3420)
        // 95% is lower so use 95%
        let threshold = EpisodeActionSyncService.effectiveCompletionThreshold(
            totalDuration: 3600, skipOutroSeconds: 30,
            completionRemainingSeconds: EpisodeCompletionRule.defaultCompletionRemainingSeconds
        )
        XCTAssertEqual(threshold, Int(3600.0 * 0.95),
                       "Small skipOutro should not affect the standard 95% threshold")
    }

    /// Very short episodes (<=60s) should never trigger the threshold.
    func test_threshold_shortEpisode_returnsTotal() {
        let threshold = EpisodeActionSyncService.effectiveCompletionThreshold(
            totalDuration: 45, skipOutroSeconds: 0,
            completionRemainingSeconds: EpisodeCompletionRule.defaultCompletionRemainingSeconds
        )
        XCTAssertEqual(threshold, 45,
                       "Short episodes should return total duration (never auto-complete)")
    }

    // MARK: - positionImpliesCompletion (duration-source robustness)

    /// The completion inference must judge against the LARGER of the server-reported
    /// `actionTotal` and the locally-known `episodeDuration`, so a short/stale server
    /// total (e.g. echoed from a frozen QueueItem duration) cannot falsely complete a
    /// mid-episode position. Regression for "paused mid-episode marked played after sync".
    func test_positionImpliesCompletion_durationSourceMatrix() {
        struct Case {
            let name: String
            let position: Int?
            let actionTotal: Int?
            let episodeDuration: Int?
            let skipOutro: Int
            let expected: Bool
        }
        let cases: [Case] = [
            // THE BUG: paused at 1507s (62%) of a real 2421s episode, but the server echoed
            // a short total (1560s ≈ frozen QueueItem duration). Must NOT be complete.
            .init(name: "short server total must not override longer local duration",
                  position: 1507, actionTotal: 1560, episodeDuration: 2421, skipOutro: 0, expected: false),
            // Genuine completion near the real end still fires.
            .init(name: "near real end completes",
                  position: 2300, actionTotal: 2421, episodeDuration: 2421, skipOutro: 0, expected: true),
            // Server total longer than local (rare) — larger wins, still completes at its end.
            .init(name: "longer server total completes at its end",
                  position: 2400, actionTotal: 2421, episodeDuration: 1560, skipOutro: 0, expected: true),
            .init(name: "longer server total, mid-episode not complete",
                  position: 1507, actionTotal: 2421, episodeDuration: 1560, skipOutro: 0, expected: false),
            // gPodder-style: no server total → fall back to local feed duration.
            .init(name: "no action total, mid-episode of long feed not complete",
                  position: 1507, actionTotal: nil, episodeDuration: 2421, skipOutro: 0, expected: false),
            .init(name: "no action total, near end of feed completes",
                  position: 1500, actionTotal: nil, episodeDuration: 1560, skipOutro: 0, expected: true),
            // Outro-aware: content ends at total-outro; larger duration still used.
            .init(name: "outro boundary of real duration completes",
                  position: 2301, actionTotal: 1560, episodeDuration: 2421, skipOutro: 120, expected: true),
            // Guards.
            .init(name: "nil position never completes",
                  position: nil, actionTotal: 1560, episodeDuration: 2421, skipOutro: 0, expected: false),
            .init(name: "position <= 60 never completes",
                  position: 60, actionTotal: 100, episodeDuration: 100, skipOutro: 0, expected: false),
            .init(name: "no usable duration never completes",
                  position: 1507, actionTotal: nil, episodeDuration: nil, skipOutro: 0, expected: false),
            .init(name: "total <= 60 never completes",
                  position: 61, actionTotal: 50, episodeDuration: nil, skipOutro: 0, expected: false),

            // ── Cross-device finish at the reported total's end ──
            // gPodder has no explicit "completed" flag, so a finish from another client
            // arrives only as position == that client's own total. When the local feed
            // duration overstates the real audio by more than 5% (rounded-up
            // <itunes:duration>, ad-stripped feeds), the max-based threshold can never
            // be cleared and the episode stays unplayed forever.
            // Feed says 45:00, real audio is 42:30; AntennaPod uploads 2550/2550.
            .init(name: "finish at the reported total's end completes when the feed overstates duration",
                  position: 2550, actionTotal: 2550, episodeDuration: 2700, skipOutro: 0, expected: true),
            // A position PAST the reported total is not a finish — it is the signature of
            // a stale/short total paired with a live position, so the total tells us
            // nothing and we fall back to the max-based rule.
            .init(name: "position past the reported total is not a finish",
                  position: 1500, actionTotal: 1440, episodeDuration: 2400, skipOutro: 0, expected: false),
            // Credibility: a reported total far below the locally-known duration is not
            // this episode's length. Without this, any client that pushes total==position
            // on every progress update would complete an episode at any position.
            .init(name: "reported total far below the local duration is not credible",
                  position: 1200, actionTotal: 1200, episodeDuration: 2400, skipOutro: 0, expected: false),
            // Boundary: the credibility bar is the same 80% floor the completion
            // threshold already uses — 80% of 2400 is 1920.
            .init(name: "EDGE: reported total exactly at the 80% credibility floor completes",
                  position: 1920, actionTotal: 1920, episodeDuration: 2400, skipOutro: 0, expected: true),
            .init(name: "EDGE: reported total one second below the credibility floor refuses",
                  position: 1919, actionTotal: 1919, episodeDuration: 2400, skipOutro: 0, expected: false),
            // 80% of 2421 is 1936.8 — fractional, as it is for 4 in 5 durations. The bar
            // truncates to 1936, matching the completion threshold's own floor; rounding
            // it up instead would refuse this finish.
            .init(name: "EDGE: fractional credibility floor truncates (80% of 2421 = 1936.8 -> 1936)",
                  position: 1936, actionTotal: 1936, episodeDuration: 2421, skipOutro: 0, expected: true),

            // ── The "exactly at, never past" boundary, pinned in both directions ──
            // These three share one CREDIBLE reported total (2200 of a 2700s episode is
            // 81.5%, above the 2160 bar) and all sit below the max-based threshold
            // (2565), so the ONLY thing deciding them is the equality. The middle row is
            // the positive control: without it, two falses would be equally consistent
            // with a rule that refuses everything at 2200.
            // Any tolerance — in either direction, of any size — flips one of the falses.
            .init(name: "EDGE: one second PAST a credible reported total is not a finish",
                  position: 2201, actionTotal: 2200, episodeDuration: 2700, skipOutro: 0, expected: false),
            .init(name: "EDGE: exactly at a credible reported total is a finish (control for the two EDGE rows either side)",
                  position: 2200, actionTotal: 2200, episodeDuration: 2700, skipOutro: 0, expected: true),
            .init(name: "EDGE: one second SHORT of a credible reported total is not a finish",
                  position: 2199, actionTotal: 2200, episodeDuration: 2700, skipOutro: 0, expected: false),
        ]

        for c in cases {
            let result = EpisodeActionSyncService.positionImpliesCompletion(
                position: c.position,
                actionTotal: c.actionTotal,
                episodeDuration: c.episodeDuration,
                skipOutroSeconds: c.skipOutro,
                completionRemainingSeconds: EpisodeCompletionRule.defaultCompletionRemainingSeconds
            )
            XCTAssertEqual(result, c.expected, "positionImpliesCompletion — \(c.name)")
        }
    }
}

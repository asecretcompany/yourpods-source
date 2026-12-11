import XCTest
@testable import YourPods

/// The "episodes finished" tile has to mean the same thing as "the app marked it played".
///
/// `ListeningStatsService` carried a third hand-written copy of the completion rule —
/// `pos >= Int(Double(total) * 0.95)` — with no 80% floor and no configurable clause. Nothing
/// compared it against what the app actually records, so the two could disagree indefinitely
/// and both numbers would look plausible: a user is simply told they finished fewer episodes
/// than they did, and there is no screen anywhere that shows the discrepancy.
///
/// Two ways it was already wrong, one old and one new:
///
/// - **Old.** A show with a Skip Outro above 5% of its duration is marked played at the 80%
///   floor and was counted here at 95%. That has been true since long before this work.
/// - **New.** `completionRemainingSec` moves the played-line on episodes under twenty
///   minutes. At the shipped default a 10:00 episode is marked played at 9:00, and the old
///   rule would not have counted it.
///
/// So the tests below are not "the new parameter is threaded"; they are "the two definitions
/// answer the same question", asserted by driving both and comparing.
final class StatsCompletionAgreesWithPlayednessTests: XCTestCase {

    private func action(guid: String, position: Int, total: Int) -> EpisodeAction {
        EpisodeAction(podcast: "https://example.com/feed",
                      episode: "https://example.com/\(guid).mp3",
                      guid: guid,
                      action: "play",
                      timestamp: 1_700_000_000,
                      position: position,
                      started: 0,
                      total: total,
                      device: "test-device")
    }

    /// The headline disagreement, in both directions off one fixture.
    ///
    /// 540s of 600 is past the 540s bar the app uses at the shipped default and short of the
    /// 570s bar it uses with the clause off. Counting it is only correct if this screen is
    /// reading the same setting the playback rule reads.
    func test_theTileCounts_exactlyWhatTheAppWouldHaveMarkedPlayed() {
        let actions = [action(guid: "ep-1", position: 540, total: 600)]

        for remaining in [0, 15, 30, 60, 120, 300] {
            let counted = ListeningStatsService.computeStats(
                actions: actions, subscriptions: [], completionRemainingSeconds: remaining
            ).episodesCompleted

            let appWouldMarkPlayed = EpisodeCompletionRule.leavingImpliesCompletion(
                positionSeconds: 540, durationSeconds: 600,
                skipOutroSeconds: 0, completionRemainingSeconds: remaining
            )

            XCTAssertEqual(counted == 1, appWouldMarkPlayed,
                           "completionRemaining=\(remaining): the tile counted \(counted) and the "
                           + "app would\(appWouldMarkPlayed ? "" : " not") have marked it played")
        }
    }

    /// A sweep, because one row proves the parameter is read and a sweep proves the two
    /// definitions are the same function. Positions either side of every bar, at three
    /// settings, across durations that bracket the twenty-minute crossover.
    func test_theTwoDefinitionsAgree_atEveryBoundary() {
        for total in [120, 240, 600, 1200, 3600] {
            for remaining in [0, 60, 300] {
                let bar = EpisodeCompletionRule.effectiveCompletionThreshold(
                    totalDuration: total, skipOutroSeconds: 0, completionRemainingSeconds: remaining
                )
                for position in [bar - 1, bar, bar + 1] where position > 0 {
                    let counted = ListeningStatsService.computeStats(
                        actions: [action(guid: "ep", position: position, total: total)],
                        subscriptions: [],
                        completionRemainingSeconds: remaining
                    ).episodesCompleted
                    XCTAssertEqual(counted, position >= bar ? 1 : 0,
                                   "total=\(total) remaining=\(remaining) position=\(position) bar=\(bar)")
                }
            }
        }
    }

    /// EDGE: the default must be the shipped value, not `0`.
    ///
    /// `0` is the tempting default for a new parameter and it is wrong in the quiet way: the
    /// screen would keep reporting the old, stricter count for every caller that has not been
    /// updated — which, for anyone who never opens Settings, is the only count they see.
    func test_omittingTheParameter_usesTheShippedDefault_notZero() {
        let actions = [action(guid: "ep-1", position: 540, total: 600)]

        XCTAssertEqual(ListeningStatsService.computeStats(actions: actions, subscriptions: []).episodesCompleted,
                       ListeningStatsService.computeStats(
                           actions: actions, subscriptions: [],
                           completionRemainingSeconds: EpisodeCompletionRule.defaultCompletionRemainingSeconds
                       ).episodesCompleted,
                       "the default must equal the shipped value")
        XCTAssertEqual(ListeningStatsService.computeStats(actions: actions, subscriptions: []).episodesCompleted, 1,
                       "and at that value this listen counts — at 0 it would not, which is the "
                       + "silent wrong answer this asserts against")
    }

    /// No fourth copy. A source scan, because the defect this file exists for was not a wrong
    /// number — it was a second place that nobody knew was deciding the same question.
    ///
    /// Scoped to a completion comparison rather than the literal alone: `0.95` is a perfectly
    /// ordinary number and a guard that fires on innocent code gets deleted, taking the real
    /// check with it.
    ///
    /// **What this does NOT prove, stated because a scan reads like a proof and isn't one.**
    /// It fails open on a copy that computes the same answer by a different spelling —
    /// `total - total / 20`, a named constant, a fraction assembled from two variables. It is
    /// a **ratchet against duplication**, not evidence of a single source of truth. The tests
    /// above are the ones that check agreement; this one only makes the cheapest way to
    /// re-introduce a fourth copy fail loudly.
    func test_noProductionFileRestatesTheThreshold() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()

        let ruleFile = "EpisodeCompletionRule.swift"
        var offenders: [String] = []
        var scanned = 0

        for target in ["YourPods/YourPods", "YourPodsWatch", "YourPodsWidgets"] {
            let dir = root.appendingPathComponent(target)
            guard let walker = FileManager.default.enumerator(atPath: dir.path) else { continue }
            for case let relative as String in walker where relative.hasSuffix(".swift") {
                guard !relative.hasSuffix(ruleFile) else { continue }
                let path = dir.appendingPathComponent(relative)
                guard let text = try? String(contentsOf: path, encoding: .utf8) else { continue }
                scanned += 1
                for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("///"), !trimmed.hasPrefix("*") else { continue }
                    // A percentage of a duration, compared against a position: the shape of a
                    // restated threshold, not of an arbitrary 0.95 somewhere in the codebase.
                    guard trimmed.contains("0.95") || trimmed.contains("0.80") else { continue }
                    guard trimmed.contains("total") || trimmed.contains("duration") || trimmed.contains("Duration") else { continue }
                    offenders.append("\(target)/\(relative):\(i + 1): \(trimmed)")
                }
            }
        }

        XCTAssertGreaterThan(scanned, 100,
                             "the scan found almost no Swift files — it stopped resolving and a clean "
                             + "result means nothing. Check the path arithmetic before trusting this")
        XCTAssertEqual(offenders, [],
                       "a completion threshold is restated outside EpisodeCompletionRule. "
                       + "Three copies of this rule is how the stats tile came to disagree with "
                       + "played-ness for years:\n" + offenders.joined(separator: "\n"))
    }
}

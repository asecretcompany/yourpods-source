import XCTest
@testable import YourPods

/// The 2 MB speed test of `EpisodeNoteBuilder`, in a class of its own so that the Smoke test plan can skip it
/// (`TestPlans/Smoke.xctestplan`), as it skips `EpisodeExportHTMLSpeedTests`. It runs in Full, which is the merge gate.
/// It uses no `Task.sleep` and no `measure {}`: the note is built once and compared with a fixed ceiling.
final class EpisodeExportBuilderSpeedTests: XCTestCase {

    /// One note whose summary is 40,000 lines, about 2.2 MB, each line holding words with a double space and a run of
    /// blanks at its end. The pass that removes trailing blanks holds every run of blanks back until the next word and
    /// then writes it. When that write was `out.append(contentsOf:)`, which copies the whole output on each call, this
    /// note took 83 s in a Debug build on the simulator (a 9 MB note took five minutes in a release build). Linear code
    /// builds it in under a second, so the ceiling of 5 s fails a quadratic builder and not a loaded machine. The
    /// output stays within a fixed factor of the input: it is a little shorter, because the line ends are trimmed.
    func test_build_aTwoMegabyteSummary_finishesInLinearTime() {
        let line = "alpha beta gamma delta epsilon zeta eta  theta iota \t \n"
        var content = EpisodeNoteContent(podcastTitle: "Hard Fork", episodeTitle: "The AI Election", feed: "https://feeds.example.com/hardfork")
        content.summary = String(repeating: line, count: 40_000)
        let input = content.summary?.utf8.count ?? 0
        XCTAssertGreaterThan(input, 2_000_000, "the note is about 2 MB")

        var output = ""
        let elapsed = seconds {
            output = EpisodeNoteBuilder.build(content, sections: [.summary], wording: .english, linkBase: .app,
                                              exportedOn: Date(timeIntervalSince1970: 0), timeZone: .gmt)
        }
        XCTAssertLessThan(elapsed, 5, "\(input) bytes took \(elapsed) s")
        XCTAssertLessThan(output.utf8.count, 4 * input, "the output is more than 4 times the input")
        XCTAssertGreaterThan(output.utf8.count, input / 2, "the output is less than half the input")
    }

    // MARK: - Helpers

    /// Seconds `body` takes by the monotonic clock. There is no sleeping and no `measure {}` baseline: the note is
    /// built once and compared with a fixed ceiling.
    private func seconds(_ body: () -> Void) -> Double {
        let start = ContinuousClock.now
        body()
        let elapsed = start.duration(to: .now)
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }
}

import XCTest
@testable import YourPods

/// The 1 MB speed test of `EpisodeNoteHTML`, in a class of its own so that the Smoke test plan
/// can skip it (`TestPlans/Smoke.xctestplan`). It runs in Full, which is the merge gate. It uses no
/// `Task.sleep` and no `measure {}`: each input runs once against a fixed ceiling.
final class EpisodeExportHTMLSpeedTests: XCTestCase {

    /// Every input is about 1 MB, run once, and must finish under a ceiling far above what linear work needs, even
    /// in a Debug build on a loaded simulator (about 2 s for the slowest here, against 60 s). An earlier
    /// converter took 15 s to more than a minute, in a release build, for the first two shapes, the three
    /// nested-container shapes and the pre of blank lines (it rescanned its open tags, its prefixes and its blank
    /// lines for every tag). The output may be longer than the input, because a deep block carries its prefix,
    /// but only by a fixed factor.
    ///
    /// Three more shapes are dense in `<`: the escaper wrote `&lt;` with `append(contentsOf:)`, which
    /// copies the whole output for each call, so 1 MB of `<` took 26 s and 1 MB of `<%` took 8 s, both under the 60 s
    /// ceiling. They are 2 MB each and have a ceiling of 5 s (about 0.7 s for the code that is linear, in a Debug
    /// build here; 13 to 27 s, 32 to 49 s and 112 to 125 s for the quadratic code), so a quadratic escaper fails them.
    func test_html_oneMegabyteInputs_finishInLinearTime() {
        let quotes = String(repeating: "<blockquote>", count: 16)
        let shapes: [(name: String, input: String)] = [
            ("unclosed bold", Self.megabyte(of: "<b>")),
            ("unclosed italic with text", Self.megabyte(of: "<i>a")),
            ("closed emphasis then unclosed bold", Self.megabyte(of: "<em>a</em><b>")),
            ("unclosed links", Self.megabyte(of: "<a href=\"https://e.com/x\">")),
            ("a list item opened in a new list each time", Self.megabyte(of: "<ul><li>a")),
            ("a numbered item opened in a new list each time", Self.megabyte(of: "<ol><li>a")),
            ("blockquotes, then paragraphs", Self.megabyte(of: "<p>x", head: String(repeating: "<blockquote>", count: 20_000))),
            ("a pre that starts with blank lines", Self.megabyte(of: "\n", head: "<pre>", tail: "x</pre>")),
            ("a pre of blank lines inside sixteen quotes", Self.megabyte(of: "a\n\n", head: quotes + "<pre>", tail: "</pre>")),
            ("a pre of backtick runs", Self.megabyte(of: "``\n", head: "<pre>", tail: "</pre>")),
            ("line breaks at the end of bold", Self.megabyte(of: "<br>", head: "<b>x", tail: "</b>")),
            ("adjacent code spans", Self.megabyte(of: "<code>a</code>")),
            ("one code span of backticks", Self.megabyte(of: "`", head: "<code>", tail: "</code>")),
            ("an href of control characters", Self.megabyte(of: "\n", head: "<a href=\"https://e.com/", tail: "\">x</a>")),
            ("closed links", Self.megabyte(of: "<a href=\"https://e.com/x\">y</a>")),
            ("bare URLs each followed by a code span", Self.megabyte(of: "https://x.example/a<code>b</code> ")),
            ("an href of brackets", Self.megabyte(of: "[", head: "<a href=\"http://[::1]/", tail: "\">x</a>")),
            ("entities", Self.megabyte(of: "&amp;&#1;&#x41;")),
            ("plain text lines", Self.megabyte(of: "# line\n")),
        ]
        let lessThanDense: [(name: String, input: String)] = [
            ("a less-than sign each byte", Self.megabyte(of: "<", megabytes: 2)),
            ("a less-than sign and a percent sign", Self.megabyte(of: "<%", megabytes: 2)),
            ("a processing instruction that is not a tag", Self.megabyte(of: "<?x>", megabytes: 2)),
        ]
        for (group, ceiling) in [(shapes, 60.0), (lessThanDense, 5.0)] {
            for shape in group {
                var output = ""
                let elapsed = seconds { output = EpisodeNoteHTML.markdown(from: shape.input) }
                XCTAssertLessThan(elapsed, ceiling, "\(shape.name): \(shape.input.utf8.count) bytes took \(elapsed) s")
                XCTAssertLessThan(output.utf8.count, 64 * shape.input.utf8.count, "\(shape.name): the output is more than 64 times the input")
            }
        }
    }


    // MARK: - Helpers

    /// Seconds `body` takes by the monotonic clock. There is no sleeping and no `measure {}` baseline: each input
    /// runs once and is compared with a fixed ceiling.
    private func seconds(_ body: () -> Void) -> Double {
        let start = ContinuousClock.now
        body()
        let elapsed = start.duration(to: .now)
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    /// `head`, then `unit` repeated until the whole is about `megabytes` MB, then `tail`.
    private static func megabyte(of unit: String, head: String = "", tail: String = "", megabytes: Int = 1) -> String {
        let room = megabytes * 1_000_000 - head.utf8.count - tail.utf8.count
        return head + String(repeating: unit, count: max(1, room / unit.utf8.count)) + tail
    }
}

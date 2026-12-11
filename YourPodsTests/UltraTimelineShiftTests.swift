import XCTest
@testable import YourPods

/// Times are approximate for this copy (ultra sources, task 14; parity doc U7). Ultra measures each episode's length. When the copy the
/// listener has loaded differs from that length by more than two seconds, every Ultra time is labelled approximate, as on the web
/// (`isTimelineShifted`): the transcript's, the chapters', the moments' and the topic parts', and the run block's.
final class UltraTimelineShiftTests: XCTestCase {

    // MARK: - The web's rule

    func test_isShifted_matchesTheWebsRule() {
        let rows: [(loaded: TimeInterval, measured: Int?, matches: Bool, expected: Bool, why: String)] = [
            (3541, 3541, true, false, "the same length"),
            (3544, 3541, true, true, "three seconds longer is shifted"),
            (3538, 3541, true, true, "three seconds shorter is shifted too"),
            (3543, 3541, true, false, "EDGE: two seconds apart is within the tolerance"),
            (3539, 3541, true, false, "EDGE: two seconds apart the other way"),
            (3543.5, 3541, true, true, "EDGE: two and a half seconds is over it"),
            (0, 3541, true, false, "nothing loaded yet reads as no answer, not a shift"),
            (3600, nil, true, false, "Ultra measured nothing"),
            (3600, 0, true, false, "a measured length of zero is no measurement"),
            (.infinity, 3541, true, false, "an infinite duration (a live stream) is not a copy to compare"),
            (.nan, 3541, true, false, "a NaN duration is not a copy to compare"),
            (-5, 3541, true, false, "EDGE: a negative duration is no duration"),
            (9999, 3541, false, false, "the loaded copy is another episode"),
        ]
        for row in rows {
            XCTAssertEqual(UltraTimelineShift.isShifted(loadedDuration: row.loaded, measuredDurationSec: row.measured,
                                                        loadedMatches: row.matches),
                           row.expected, "\(row.why): loaded \(row.loaded), measured \(row.measured.map(String.init) ?? "nil"), matches \(row.matches)")
        }
    }

    // MARK: - The copy

    func test_caveat_saysApproximate_onlyWithTimes() {
        let ai = "Ultra features are made by AI and not human reviewed. Names and details can be wrong."
        let speakers = "Speaker labels can be wrong, and some voices are unnamed."
        let ads = "Times may be a few seconds off where ads are inserted."
        let approximate = "Times are approximate for this copy of the episode."
        let rows: [(times: Bool, speakers: Bool, approximate: Bool, expected: String)] = [
            (true, false, true, "\(ai) \(approximate)"),
            (true, false, false, "\(ai) \(ads)"),
            (false, false, true, ai),
            (false, false, false, ai),
            (true, true, true, "\(ai) \(speakers) \(approximate)"),
            (true, true, false, "\(ai) \(speakers) \(ads)"),
            (false, true, true, "\(ai) \(speakers)"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsCopy.caveat(times: row.times, speakers: row.speakers, approximate: row.approximate), row.expected,
                           "times \(row.times), speakers \(row.speakers), approximate \(row.approximate)")
        }
        XCTAssertEqual(UltraResultsCopy.caveatApproximate, approximate, "the run block draws this sentence alone")
    }

    // MARK: - Every times caveat says whether the times are approximate

    /// The code of every `UltraCaveatView(` construction in `source` that passes `times: true`, with its argument list squeezed.
    private static func timesCaveatArguments(in source: String) -> [String] {
        let code = SourceScanning.masked(source)
        var found: [String] = []
        for at in SourceScanning.indices(of: "UltraCaveatView(", in: code) {
            // A declaration (`struct UltraCaveatView`) has no `(`; a member (`.UltraCaveatView(`) is not this type.
            if at > 0, SourceScanning.isIdentifier(code[at - 1]) || code[at - 1] == "." { continue }
            let open = at + "UltraCaveatView".count
            guard let close = SourceScanning.matching(code, open: open) else { continue }
            let arguments = String(code[(open + 1)..<close]).filter { !$0.isWhitespace }
            if arguments.contains("times:true") { found.append(arguments) }
        }
        return found
    }

    /// The constructions that name the time sentence but not whether it is approximate: a caveat that always says "ads" would tell a
    /// listener on a shifted copy that the times are nearly right.
    private static func timesCaveatsWithoutApproximate(in source: String) -> [String] {
        timesCaveatArguments(in: source).filter { !$0.contains("approximate:") }
    }

    func test_everyTimesCaveat_passesApproximate() throws {
        var total = 0
        var offenders: [String] = []
        for file in try SourceScanning.swiftSources(under: ["YourPods/YourPods"]) {
            total += Self.timesCaveatArguments(in: file.text).count
            offenders += Self.timesCaveatsWithoutApproximate(in: file.text).map { "\(file.path): UltraCaveatView(\($0))" }
        }
        // The reader, the three chapter-sheet callers (full player, mini player, Home card), the episode sheet's chapter caveat, and the
        // topics and moments caveats of the results view. The summary's caveat (`times: false`) shows no time.
        XCTAssertGreaterThanOrEqual(total, 7, "the scan found only \(total) times caveats: it has stopped matching")
        XCTAssertEqual(offenders, [], "a caveat that shows times must say whether they are approximate for the loaded copy")
    }

    func test_theCaveatScan_seesAMissingApproximate_andOnlyThen() {
        func missing(_ source: String) -> Int { Self.timesCaveatsWithoutApproximate(in: source).count }
        XCTAssertEqual(missing("let v = UltraCaveatView(times: true)"), 1, "the control: a times caveat with nothing else fails")
        XCTAssertEqual(missing("let v = UltraCaveatView(times: true, speakers: access.hasSpeakers)"), 1, "speakers are not approximate")
        XCTAssertEqual(missing("let v = UltraCaveatView(\n    times: true,\n    speakers: x,\n    approximate: UltraTimelineShift.isShifted(loadedDuration: d, measuredDurationSec: m, loadedMatches: true))"), 0,
                       "a call that passes it, over several lines, is clean")
        XCTAssertEqual(missing("let v = UltraCaveatView(times: true, approximate: f(a: (1, 2)))"), 0, "nested parentheses do not end the argument list early")
        XCTAssertEqual(missing("let v = UltraCaveatView(times: false)"), 0, "a caveat with no times says nothing about them")
        XCTAssertEqual(missing("// UltraCaveatView(times: true)\nlet s = \"UltraCaveatView(times: true)\""), 0, "a comment and a string are not constructions")
        XCTAssertEqual(missing("struct UltraCaveatView: View { var times = false }"), 0, "the declaration is not a construction")
        XCTAssertEqual(Self.timesCaveatArguments(in: "let v = UltraCaveatView(times: true, approximate: a)").count, 1,
                       "the scan counts the clean one, so a count of zero would be a scan that stopped matching")
    }
}

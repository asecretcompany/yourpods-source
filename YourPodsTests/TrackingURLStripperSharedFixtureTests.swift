import XCTest
@testable import YourPods

/// Holds the P3 tracking-parameter strip to the list iOS and the web player share (the server's
/// `p3-query-strip.json` sync-contract fixture).
/// The fixture was written by hand from the agreed rule, not captured from either client, so a case that fails here is a
/// disagreement between the two players, not a stale snapshot. Every case runs through `TrackingURLStripper.strip`, the
/// entry point playback and downloads use.
final class TrackingURLStripperSharedFixtureTests: XCTestCase {

    private struct Fixture: Decodable {
        let cases: [Case]
    }

    private struct Case: Decodable {
        let input: String
        let output: String
        let why: String
    }

    func test_strip_matchesEverySharedFixtureCase() throws {
        let fixture = try JSONDecoder().decode(Fixture.self, from: ServerFixtures.data("p3-query-strip"))
        XCTAssertEqual(fixture.cases.count, 24, "the vendored fixture holds 24 cases")

        for testCase in fixture.cases {
            let result = TrackingURLStripper.strip(testCase.input)
            XCTAssertEqual(result.url, testCase.output, "\(testCase.why): \(testCase.input)")
            XCTAssertEqual(result.queryParamsStripped, testCase.input != testCase.output,
                           "\(testCase.why): queryParamsStripped for \(testCase.input)")
        }
    }
}

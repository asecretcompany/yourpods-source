import XCTest
@testable import YourPods

final class FeedDateParserTests: XCTestCase {
    func test_parsesAllRealWorldShapes() {
        let inputs = [
            "Sat, 07 Sep 2002 00:00:01 GMT", "Wed, 02 Oct 2002 08:00:00 EST",
            "Mon, 6 Sep 2010 08:00:00 -0500", "07 Sep 2002 00:00:01 GMT",
            "Sat, 07 Sep 2002 00:00 GMT", "Sat, 07 September 2002 00:00:01 +0000",
            "Tue Sep 07 00:00:01 2002", "2002-09-07T00:00:01Z",
            "2002-09-07T00:00:01+02:00", "2002-09-07T00:00:01.123Z",
            "2002-09-07 00:00:01", "2026-06-12",
        ]
        for input in inputs {
            XCTAssertNotNil(FeedDateParser.parse(input), "should parse: \(input)")
        }
    }
    func test_namedZone_resolvesToCorrectInstant() {
        let est = FeedDateParser.parse("Wed, 02 Oct 2002 08:00:00 EST")
        let utc = FeedDateParser.parse("Wed, 02 Oct 2002 13:00:00 GMT")
        XCTAssertEqual(est, utc, "EST 08:00 == UTC 13:00")
    }
    func test_garbage_returnsNil() { XCTAssertNil(FeedDateParser.parse("not a date")) }
    func test_empty_returnsNil() { XCTAssertNil(FeedDateParser.parse("   ")) }

    // MARK: - Formatters and patterns are built once

    func test_parse_returnsTheExactInstant_table() {
        let cases: [(String, TimeInterval)] = [
            ("Sat, 07 Sep 2002 00:00:01 GMT", 1_031_356_801), ("Sat, 07 Sept 2002 00:00:01 GMT", 1_031_356_801),
            ("Mon, 6 Sep 2010 08:00:00 -0500", 1_283_778_000), ("Wed, 02 Oct 2002 08:00:00 EST", 1_033_563_600),
            ("2002-09-07T00:00:01+02:00", 1_031_349_601), ("2002-09-07T00:00:01.123Z", 1_031_356_801.123),
            ("Tue Sep 07 00:00:01 2002", 1_031_356_801), ("2026-06-12", 1_781_222_400),
            ("Thursday, 01 Jan 2026 10:00:00 +0000", 1_767_261_600),
        ]
        for (input, epoch) in cases {
            XCTAssertEqual(FeedDateParser.parse(input)?.timeIntervalSince1970 ?? .nan, epoch, accuracy: 0.001, input)
        }
    }

    func test_parse_buildsNoFormatterAndCompilesNoPatternPerCall() throws {
        let url = LocalizationCatalogFixture.repositoryRoot.appendingPathComponent("YourPods/YourPods/Networking/FeedDateParser.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        for name in ["parse", "normalize"] {
            let body = try XCTUnwrap(MainActorLibraryTraversalGuardTests.functionBody(named: name, in: source), name)
            XCTAssertFalse(body.contains("DateFormatter()"), "\(name) builds a formatter on every call")
            XCTAssertFalse(body.contains(".regularExpression"), "\(name) compiles a pattern on every call")
        }
    }
}

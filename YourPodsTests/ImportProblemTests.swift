// YourPodsTests/ImportProblemTests.swift
import XCTest
@testable import YourPods

/// One pure mapping from a fetch failure to what the user is told. It matches the web's
/// `problem` classes for `GET /api/yourpods/podcast`, so the app and
/// the web label a failed address the same way.
final class ImportProblemTests: XCTestCase {

    func test_classify_mapsEachFailureToItsProblem() {
        let cases: [(name: String, error: any Error, status: Int?, expected: ImportProblem)] = [
            ("401", RSSError.httpError(401), nil, .needsPassword),
            ("403", RSSError.httpError(403), nil, .needsPassword),
            ("auth required", RSSError.authRequired, nil, .needsPassword),
            ("404", RSSError.httpError(404), nil, .notFound),
            ("410", RSSError.httpError(410), nil, .notFound),
            // Other 4xx mean "this address is wrong", as on the web.
            ("400", RSSError.httpError(400), nil, .notFound),
            ("451", RSSError.httpError(451), nil, .notFound),
            ("an explicit status wins", URLError(.timedOut), 404, .notFound),
            ("cannot find host", URLError(.cannotFindHost), nil, .notFound),
            ("DNS", URLError(.dnsLookupFailed), nil, .notFound),
            ("bad URL", URLError(.badURL), nil, .notFound),
            ("invalid URL", RSSError.invalidURL, nil, .notFound),
            ("timeout", URLError(.timedOut), nil, .unreachable),
            ("offline", URLError(.notConnectedToInternet), nil, .unreachable),
            ("connection lost", URLError(.networkConnectionLost), nil, .unreachable),
            ("429", RSSError.httpError(429), nil, .unreachable),
            ("500", RSSError.httpError(500), nil, .unreachable),
            ("503", RSSError.httpError(503), nil, .unreachable),
            ("not a feed", RSSError.parseFailed("x"), nil, .notAPodcast),
            ("anything else", NSError(domain: "test", code: 1), nil, .unreachable),
        ]
        for c in cases {
            XCTAssertEqual(ImportProblem.classify(c.error, httpStatus: c.status), c.expected, c.name)
        }
    }

    func test_displayTitle_prefersTheTitle_thenTheAddress() {
        XCTAssertEqual(ImportCandidate(feedURL: "https://a.example.com/feed", title: "Show", origin: .link).displayTitle, "Show")
        XCTAssertEqual(ImportCandidate(feedURL: "https://a.example.com/feed", title: "  ", origin: .link).displayTitle,
                       "https://a.example.com/feed")
        XCTAssertEqual(ImportCandidate(appleID: 42, origin: .link).displayTitle, "id42")
    }
}

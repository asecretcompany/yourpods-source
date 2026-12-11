import XCTest
@testable import YourPods

/// A web page that names its feed.
final class FeedPageDiscoveryTests: XCTestCase {
    private let base = URL(string: "https://show.example.com/podcast/")!

    func test_feedURL_readsTheFirstAlternateFeedLink() {
        let cases: [(name: String, html: String, expected: String?)] = [
            ("rss, absolute", #"<link rel="alternate" type="application/rss+xml" href="https://cdn.example.com/feed.xml">"#,
             "https://cdn.example.com/feed.xml"),
            ("atom, relative", #"<link rel="alternate" type="application/atom+xml" href="atom.xml" />"#,
             "https://show.example.com/podcast/atom.xml"),
            ("root-relative", #"<link type="application/rss+xml" rel="alternate" href="/feed">"#, "https://show.example.com/feed"),
            ("capitals and extra rel tokens", #"<LINK REL="Alternate Home" TYPE="Application/RSS+XML" HREF="/rss">"#,
             "https://show.example.com/rss"),
            ("&amp; decoded", #"<link rel="alternate" type="application/rss+xml" href="/feed?a=1&amp;b=2">"#,
             "https://show.example.com/feed?a=1&b=2"),
            ("the first of two wins", #"<link rel="alternate" type="application/rss+xml" href="/one"><link rel="alternate" type="application/rss+xml" href="/two">"#,
             "https://show.example.com/one"),
            ("a stylesheet is not a feed", #"<link rel="stylesheet" type="text/css" href="/s.css">"#, nil),
            ("alternate HTML is not a feed", #"<link rel="alternate" type="text/html" href="/fr/">"#, nil),
            ("non-http feed link refused", #"<link rel="alternate" type="application/rss+xml" href="javascript:alert(1)">"#, nil),
            ("no links", "<html><body>hi</body></html>", nil),
        ]
        for c in cases {
            XCTAssertEqual(FeedPageDiscovery.feedURL(inHTML: c.html, base: base), c.expected, c.name)
        }
    }

    func test_looksLikeHTML() {
        XCTAssertTrue(FeedPageDiscovery.looksLikeHTML(Data("\n<!DOCTYPE html><html>".utf8)))
        XCTAssertTrue(FeedPageDiscovery.looksLikeHTML(Data("<html lang=\"en\">".utf8)))
        XCTAssertFalse(FeedPageDiscovery.looksLikeHTML(Data(#"<?xml version="1.0"?><rss>"#.utf8)))
    }
}

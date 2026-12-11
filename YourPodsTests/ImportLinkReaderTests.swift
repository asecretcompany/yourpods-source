// YourPodsTests/ImportLinkReaderTests.swift
import XCTest
@testable import YourPods

/// What pasted text becomes.
final class ImportLinkReaderTests: XCTestCase {

    private struct Row: Equatable {
        var feedURL: String?
        var appleID: Int?
        var problem: ImportProblem?
    }

    private func rows(_ text: String) -> [Row] {
        ImportLinkReader.read(text, origin: .link).map { Row(feedURL: $0.feedURL, appleID: $0.appleID, problem: $0.problem) }
    }

    func test_read_turnsEachLinkIntoItsRow() {
        let over = "https://e.com/" + String(repeating: "a", count: FeedURLLimit.maxBytes - 13)
        let cases: [(name: String, text: String, expected: [Row])] = [
            ("an Apple show link", "https://podcasts.apple.com/us/podcast/the-daily/id1200361736",
             [Row(appleID: 1200361736)]),
            ("an Apple episode link", "https://podcasts.apple.com/us/podcast/the-daily/id1200361736?i=1000600000000",
             [Row(appleID: 1200361736)]),
            ("an old iTunes link", "https://itunes.apple.com/us/podcast/id617416468?mt=2", [Row(appleID: 617416468)]),
            ("www. is fine", "https://www.podcasts.apple.com/podcast/id5", [Row(appleID: 5)]),
            ("an Overcast iTunes link", "https://overcast.fm/itunes617416468/accidental-tech-podcast", [Row(appleID: 617416468)]),
            ("an Overcast share link", "https://overcast.fm/+abc123", [Row(problem: .unsupportedLink(.shortLink))]),
            ("a Spotify show", "https://open.spotify.com/show/2MAi0BvDc6GTFvKFPXnkCL", [Row(problem: .unsupportedLink(.spotify))]),
            ("a Spotify episode", "https://open.spotify.com/episode/abc", [Row(problem: .unsupportedLink(.spotify))]),
            ("a Pocket Casts short link", "https://pca.st/abcd", [Row(problem: .unsupportedLink(.shortLink))]),
            ("a Castro link", "https://castro.fm/podcast/abc", [Row(problem: .unsupportedLink(.shortLink))]),
            ("a feed address", "https://example.com/feed.xml", [Row(feedURL: "https://example.com/feed.xml")]),
            ("feed: family", "feed://example.com/rss", [Row(feedURL: "https://example.com/rss")]),
            ("an over-limit address", over, [Row(feedURL: over, problem: .notFound)]),
            ("words are ignored", "here are my shows, enjoy", []),
            ("punctuation around a link is trimmed", "(<https://example.com/a.xml>),", [Row(feedURL: "https://example.com/a.xml")]),
            ("duplicates once", "https://example.com/a.xml https://example.com/a.xml id1 https://podcasts.apple.com/podcast/id7 https://podcasts.apple.com/x/id7",
             [Row(feedURL: "https://example.com/a.xml"), Row(appleID: 7)]),
            ("mixed, one per line, in order", """
             https://podcasts.apple.com/us/podcast/x/id11
             https://example.com/b.xml
             https://open.spotify.com/show/zzz
             """, [Row(appleID: 11), Row(feedURL: "https://example.com/b.xml"), Row(problem: .unsupportedLink(.spotify))]),
        ]
        for c in cases {
            XCTAssertEqual(rows(c.text), c.expected, c.name)
        }
    }

    func test_unsupportedRows_carryTheLinkAsTheirTitle() {
        XCTAssertEqual(ImportLinkReader.read("https://pca.st/abcd", origin: .link).first?.title, "https://pca.st/abcd")
    }

    /// Final review m2: the row's title is read aloud and shown on Can't Add, so it is the address the app would store,
    /// never the raw token: a pasted `https://user:password@…` link would otherwise show its password.
    func test_anUnsupportedRow_neverShowsAPasswordFromTheLink() {
        let titles = ImportLinkReader.read("https://bob:pw@open.spotify.com/show/x", origin: .link).map(\.title)
        XCTAssertEqual(titles, ["https://open.spotify.com/show/x"])
        XCTAssertFalse(titles.compactMap { $0 }.joined().contains("pw"))
    }

    func test_pastedOPML_isReadAsAFile() {
        let text = #"<?xml version="1.0"?><opml version="2.0"><body><outline text="A" xmlUrl="https://a.example.com/feed"/></body></opml>"#
        let candidates = ImportLinkReader.read(text, origin: .link)
        XCTAssertEqual(candidates.map(\.feedURL), ["https://a.example.com/feed"])
        XCTAssertEqual(candidates.map(\.title), ["A"])
    }
}

import XCTest
@testable import YourPods

/// `WatchFeedHead` reads the first playable episodes of a podcast feed on the Apple Watch, from a
/// body that may be cut off anywhere. `WatchFeedHeadParityTests` checks it against the iPhone's parser.
final class WatchFeedHeadTests: XCTestCase {

    private static let itunes = #"xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd""#

    private func feed(_ items: String, namespaces: String = WatchFeedHeadTests.itunes) -> Data {
        Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" \(namespaces)><channel><title>Show</title>
        \(items)
        </channel></rss>
        """.utf8)
    }

    /// A playable item dated `day` October 2026.
    private func item(_ n: Int, day: Int = 1, extra: String = "") -> String {
        "<item><title>Episode \(n)</title><guid>g\(n)</guid>"
            + "<pubDate>\(String(format: "%02d", day)) Oct 2026 10:00:00 GMT</pubDate>"
            + "<enclosure url=\"https://example.com/\(n).mp3\" type=\"audio/mpeg\"/>\(extra)</item>"
    }

    // MARK: - Fields

    func test_parse_readsTheFieldsTheWatchShows() {
        let xml = feed("""
        <item><title>Long Title</title><itunes:title>Short</itunes:title><guid> abc-1 </guid>
          <pubDate>Mon, 05 Oct 2026 10:00:00 +0000</pubDate><itunes:duration>1:05:58</itunes:duration>
          <itunes:image href="https://example.com/ep.jpg"/>
          <enclosure url="https://example.com/a.mp3" type="audio/mpeg"/></item>
        """)
        let head = WatchFeedHead.parse(xml, limit: 3)
        XCTAssertTrue(head.isFeed)
        XCTAssertEqual(head.items, [WatchFeedHead.Item(
            guid: "abc-1", title: "Short", audioUrl: "https://example.com/a.mp3",
            pubDate: Date(timeIntervalSince1970: 1_791_194_400), durationSeconds: 3958,
            imageUrl: "https://example.com/ep.jpg")])
    }

    func test_parse_guid_isTrimmed_andFallsBackToTheEnclosureURL() {
        let cases: [(name: String, guidTag: String, expected: String)] = [
            ("guid present", "<guid>abc</guid>", "abc"),
            ("whitespace around the guid is trimmed", "<guid>\n  abc  \n</guid>", "abc"),
            ("no guid: the enclosure URL", "", "https://example.com/1.mp3"),
            ("empty guid: the enclosure URL", "<guid> </guid>", "https://example.com/1.mp3"),
            ("a guid in another namespace counts, as on the iPhone",
             #"<podcast:guid xmlns:podcast="https://podcastindex.org/namespace/1.0">ns-guid</podcast:guid>"#, "ns-guid"),
        ]
        for c in cases {
            let xml = feed("<item><title>T</title>\(c.guidTag)"
                + "<enclosure url=\"https://example.com/1.mp3\" type=\"audio/mpeg\"/></item>")
            XCTAssertEqual(WatchFeedHead.parse(xml, limit: 3).items.first?.guid, c.expected, c.name)
        }
    }

    func test_parse_skipsItemsTheWatchCannotPlay_andDoesNotCountThem() {
        let xml = feed("""
        <item><title>No enclosure</title><guid>none</guid></item>
        <item><title>Video</title><guid>video</guid><enclosure url="https://example.com/v.mp4" type="video/mp4"/></item>
        <item><title>No type</title><guid>untyped</guid><enclosure url="https://example.com/u.mp3"/></item>
        \(item(1, day: 3))\(item(2, day: 2))\(item(3, day: 1))
        """)
        XCTAssertEqual(WatchFeedHead.parse(xml, limit: 3).items.map(\.guid), ["g1", "g2", "g3"])
    }

    /// EDGE: includes clock times that overflow an Int, which give no duration.
    func test_parse_duration_matchesTheIPhonesFormats() {
        let cases: [(text: String, expected: Int?)] = [
            ("3600", 3600), ("59:30", 3570), ("1:05:58", 3958), (" 42 ", 42),
            ("1234.5", nil), ("1:2:3:4", nil), ("", nil),
            ("9999999999999999:00:00", nil), ("0:1:9223372036854775807", nil),
        ]
        for c in cases {
            let xml = feed(item(1, extra: "<itunes:duration>\(c.text)</itunes:duration>"))
            XCTAssertEqual(WatchFeedHead.parse(xml, limit: 3).items.first?.durationSeconds, c.expected, "'\(c.text)'")
        }
    }

    // MARK: - Reading a head

    func test_parse_stopsAtTheLimit() {
        let xml = feed((1...5).map { item($0, day: 10 - $0) }.joined())
        XCTAssertEqual(WatchFeedHead.parse(xml, limit: 3).items.map(\.guid), ["g1", "g2", "g3"])
    }

    /// EDGE: a body cut off mid-item keeps the items completed before the cut.
    func test_parse_keepsTheCompleteItems_whenTheBodyIsCutMidItem() {
        let text = #"<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel><title>Show</title>"#
            + item(1, day: 3) + item(2, day: 2) + "<item><title>Episode 3</title><guid>g3</gu"
        let head = WatchFeedHead.parse(Data(text.utf8), limit: 3)
        XCTAssertTrue(head.isFeed)
        XCTAssertEqual(head.items.map(\.guid), ["g1", "g2"])
    }

    /// EDGE: CDATA holding the text "</item>" does not end the item.
    func test_parse_cdataContainingTheClosingTagText_doesNotEndTheItem() {
        let xml = feed("<item><title><![CDATA[Why </item> breaks parsers]]></title><guid>g1</guid>"
            + "<enclosure url=\"https://example.com/1.mp3\" type=\"audio/mpeg\"/></item>")
        XCTAssertEqual(WatchFeedHead.closedItemCount(in: xml), 2, "the hint over-reports")
        XCTAssertEqual(WatchFeedHead.parse(xml, limit: 3).items.map(\.title), ["Why </item> breaks parsers"])
    }

    func test_parse_skipsNamespacedItems_likeAcastsPaywalledOnes() {
        let xml = feed("""
        \(item(1, day: 3))
        <podaccess:item locked="true"><itunes:title>Premium</itunes:title><guid>premium</guid>
          <enclosure url="https://example.com/p.mp3" type="audio/mpeg"/></podaccess:item>
        \(item(2, day: 2))
        """, namespaces: Self.itunes + #" xmlns:podaccess="https://access.acast.com/schema/1.0/""#)
        XCTAssertEqual(WatchFeedHead.closedItemCount(in: xml), 2, "</podaccess:item> is not </item>")
        XCTAssertEqual(WatchFeedHead.parse(xml, limit: 3).items.map(\.guid), ["g1", "g2"])
    }

    func test_parse_ordersNewestFirst_undatedLast_documentOrderOnTies() {
        let undated = "<item><title>U</title><guid>undated</guid>"
            + "<enclosure url=\"https://example.com/u.mp3\" type=\"audio/mpeg\"/></item>"
        let xml = feed(item(1, day: 1) + undated + item(2, day: 5) + item(3, day: 5))
        XCTAssertEqual(WatchFeedHead.parse(xml, limit: 4).items.map(\.guid), ["g2", "g3", "g1", "undated"])
    }

    /// A feed that lists its oldest episode first showed its first three items, its oldest. Once the first
    /// three ascend, the parser reads on and keeps the newest.
    func test_parse_returnsNewestItems_whenFeedIsOldestFirst() {
        let head = WatchFeedHead.parse(feed((1...6).map { item($0, day: $0) }.joined()), limit: 3)
        XCTAssertEqual(head.items.map(\.guid), ["g6", "g5", "g4"])
        XCTAssertTrue(head.complete)
    }

    /// EDGE: an oldest-first body cut off (at the 512 KB cap) keeps the newest items it read, and is not complete.
    func test_parse_oldestFirstFeed_cutOff_keepsTheNewestRead_andIsIncomplete() {
        let text = #"<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel><title>Show</title>"#
            + (1...5).map { item($0, day: $0) }.joined() + "<item><title>Episode 6</title><guid>g6</gu"
        let head = WatchFeedHead.parse(Data(text.utf8), limit: 3)
        XCTAssertEqual(head.items.map(\.guid), ["g5", "g4", "g3"])
        XCTAssertFalse(head.complete)
    }

    /// EDGE: a feed that declares ISO-8859-1 decodes as on the iPhone.
    func test_parse_readsAFeedThatDeclaresISO8859_1() {
        let text = """
        <?xml version="1.0" encoding="ISO-8859-1"?>
        <rss version="2.0"><channel><title>Show</title>
        <item><title>Café</title><guid>g1</guid><enclosure url="https://example.com/1.mp3" type="audio/mpeg"/></item>
        </channel></rss>
        """
        let data = text.data(using: .isoLatin1)!
        XCTAssertEqual(WatchFeedHead.parse(data, limit: 3).items.first?.title, "Café")
    }

    func test_parse_tellsAFeedFromAnotherPage() {
        let cases: [(name: String, body: String, isFeed: Bool)] = [
            ("HTML sign-in page",
             "<!DOCTYPE html><html><head><title>Wi-Fi Login</title></head><body><p>Sign in</p></body></html>", false),
            ("plain text", "Service Unavailable", false),
            ("a feed with no items",
             #"<?xml version="1.0"?><rss version="2.0"><channel><title>Empty</title></channel></rss>"#, true),
        ]
        for c in cases {
            let head = WatchFeedHead.parse(Data(c.body.utf8), limit: 3)
            XCTAssertEqual(head.isFeed, c.isFeed, c.name)
            XCTAssertTrue(head.items.isEmpty, c.name)
        }
    }

    /// EDGE: `complete` tells a body that parsed to its end from one cut off or broken, and the
    /// parser's own stop at the limit counts as complete.
    func test_parse_complete_onlyWhenTheBodyParsedToItsEnd() {
        let start = #"<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel><title>Show</title>"#
        let cases: [(name: String, body: Data, complete: Bool)] = [
            ("nothing playable", feed("<item><title>Text</title><guid>t1</guid></item>"), true),
            ("fewer than the limit", feed(item(1) + item(2)), true),
            ("stopped at the limit", feed((1...5).map { item($0) }.joined()), true),
            ("cut off mid-item", Data((start + item(1) + "<item><title>Episode 2</title><guid>g2</gu").utf8), false),
            ("an XML error after <channel>", Data((start + "<item><title>E1</wrong></item></channel></rss>").utf8), false),
        ]
        for c in cases {
            XCTAssertEqual(WatchFeedHead.parse(c.body, limit: 3).complete, c.complete, c.name)
        }
    }

    // MARK: - Hint

    func test_closedItemCount_countsTheClosingTagBytes() {
        XCTAssertEqual(WatchFeedHead.closedItemCount(in: Data()), 0)
        XCTAssertEqual(WatchFeedHead.closedItemCount(in: feed("")), 0)
        XCTAssertEqual(WatchFeedHead.closedItemCount(in: feed(item(1) + item(2))), 2)
        XCTAssertEqual(WatchFeedHead.closedItemCount(in: Data("<item></it".utf8)), 0, "a tag cut in half is not counted")
    }
}

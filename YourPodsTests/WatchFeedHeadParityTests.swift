import XCTest
@testable import YourPods

/// The Watch's feed-head parser must give each episode the identity and fields the iPhone's parser
/// gives it, or a play on the Watch names an episode the phone does not recognise. Every feed here
/// goes through both `RSSService.parseFeedData` and `WatchFeedHead.parse`. Never use a feed with an
/// item that has neither a guid nor an enclosure: the iPhone gives that item a synthetic (stable)
/// id the Watch, which drops audio-less items, never produces.
final class WatchFeedHeadParityTests: XCTestCase {

    private struct Fields: Equatable {
        let guid: String
        let title: String
        let audioUrl: String?
        let pubDate: Date?
        let durationSeconds: Int?
        let imageUrl: String?
    }

    /// The iPhone's view of the same head: its first `limit` items with audio, in document order,
    /// then the Watch's ordering (newest first, undated last, document order on ties).
    private func phoneHead(_ data: Data, limit: Int) throws -> [Fields] {
        let (_, episodes) = try RSSService.parseFeedData(data)
        let playable = Array(episodes.filter { $0.audioUrl != nil }.prefix(limit))
        return playable.enumerated().sorted { a, b in
            let ad = a.element.pubDate ?? .distantPast, bd = b.element.pubDate ?? .distantPast
            if ad != bd { return ad > bd }
            return a.offset < b.offset
        }.map { Fields(guid: $0.element.guid, title: $0.element.title, audioUrl: $0.element.audioUrl,
                       pubDate: $0.element.pubDate, durationSeconds: $0.element.durationSeconds,
                       imageUrl: $0.element.imageUrl) }
    }

    private func watchHead(_ data: Data, limit: Int) -> [Fields] {
        WatchFeedHead.parse(data, limit: limit).items.map {
            Fields(guid: $0.guid, title: $0.title, audioUrl: $0.audioUrl, pubDate: $0.pubDate,
                   durationSeconds: $0.durationSeconds, imageUrl: $0.imageUrl)
        }
    }

    private func assertParity(_ data: Data, _ name: String, limit: Int = 3,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        let phone = try phoneHead(data, limit: limit)
        XCTAssertFalse(phone.isEmpty, "[\(name)] precondition: the iPhone found episodes", file: file, line: line)
        XCTAssertEqual(watchHead(data, limit: limit), phone, "[\(name)]", file: file, line: line)
    }

    private func rss(_ namespaces: String, _ items: String) -> Data {
        Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" \(namespaces)><channel><title>Show</title>
        \(items)
        </channel></rss>
        """.utf8)
    }

    private static let itunes = #"xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd""#

    // MARK: - Titles (the cases of RSSParserTests.test_title_prefersItunesTitle_unlessEmptyOrMisEscaped)

    func test_parity_titles() throws {
        let declared = Self.itunes + #" xmlns:media="http://search.yahoo.com/mrss/""#
        let cases: [(name: String, namespaces: String, itemTags: String)] = [
            ("double-escaped itunes:title (libsyn)", declared,
             "<title>Early &amp; AI</title><itunes:title>Early &amp;amp; AI&#38;#39;s</itunes:title>"),
            ("clean itunes:title (ATP)", declared,
             "<title>710: Mouse Pad</title><itunes:title>Mouse Pad</itunes:title>"),
            ("clean itunes:title first", declared,
             "<itunes:title>Mouse Pad</itunes:title><title>710: Mouse Pad</title>"),
            ("a plain ampersand", declared,
             "<title>Long &amp; Full</title><itunes:title>Hormones &amp; Status</itunes:title>"),
            ("media:title is ignored", declared,
             "<title>Full Title</title><media:title>Media Title</media:title>"),
            ("undeclared itunes: prefix, double-escaped", "",
             "<title>Full Title</title><itunes:title>Short &amp;amp; x</itunes:title>"),
            ("undeclared itunes: prefix, clean", "",
             "<title>Full Title</title><itunes:title>Short</itunes:title>"),
            ("empty itunes:title", declared,
             "<title>Full Title</title><itunes:title> </itunes:title>"),
            ("itunes:title only", declared, "<itunes:title>Only iTunes</itunes:title>"),
            ("undeclared itunes:title only", "", "<itunes:title>Only iTunes</itunes:title>"),
            ("CDATA and entities", declared,
             "<title><![CDATA[A & B]]></title><itunes:title>Caf&#233; &lt;3</itunes:title>"),
        ]
        for c in cases {
            let xml = rss(c.namespaces, "<item>\(c.itemTags)<guid>ep1</guid>"
                + "<enclosure url=\"https://example.com/ep1.mp3\" type=\"audio/mpeg\"/></item>")
            try assertParity(xml, c.name)
        }
    }

    // MARK: - Identity and enclosures

    func test_parity_identityAndEnclosures() throws {
        let xml = rss(Self.itunes + #" xmlns:podcast="https://podcastindex.org/namespace/1.0""#, """
          <item><title>No guid</title><pubDate>Mon, 05 Oct 2026 10:00:00 GMT</pubDate>
            <enclosure url="https://example.com/no-guid.mp3?a=1&amp;b=2" type="audio/mpeg"/></item>
          <item><title>Spaced guid</title><guid isPermaLink="false">
              spaced-guid
            </guid><pubDate>Sun, 04 Oct 2026 10:00:00 GMT</pubDate>
            <enclosure url="https://example.com/v.mp4" type="video/mp4"/>
            <enclosure url="https://example.com/spaced.mp3" type="audio/mpeg"/></item>
          <item><title>Video only</title><guid>video</guid><enclosure url="https://example.com/v2.mp4" type="video/mp4"/></item>
          <item><title>Untyped</title><guid>untyped</guid><enclosure url="https://example.com/u.mp3"/></item>
          <item><title>Podcast guid</title><guid>outer</guid><podcast:guid>inner</podcast:guid>
            <itunes:image href="https://example.com/ep.jpg"/>
            <enclosure url="https://example.com/pg.mp3" type="audio/mpeg"/></item>
          <item><title>Two audio</title><guid>two-audio</guid>
            <enclosure url="https://example.com/first.mp3" type="audio/mpeg"/>
            <enclosure url="https://example.com/second.mp3" type="audio/mpeg"/></item>
          <item><title>Fourth</title><guid>fourth</guid><enclosure url="https://example.com/4.mp3" type="audio/mpeg"/></item>
        """)
        // Five playable items: the last audio enclosure wins on both sides ("Two audio").
        try assertParity(xml, "identity and enclosures", limit: 5)
    }

    func test_parity_acastPaywalledItems() throws {
        let xml = rss(Self.itunes + #" xmlns:podaccess="https://access.acast.com/schema/1.0/""#, """
          <item><title>The Delian League: Ancient NATO?</title><guid isPermaLink="false">free-episode-guid</guid>
            <enclosure url="https://sphinx.acast.com/p/acast/s/the-ancients/e/abc/media.mp3?tk=TOKEN&amp;sig=SIG" length="95207029" type="audio/mpeg"/>
            <itunes:duration>1:05:58</itunes:duration></item>
          <podaccess:item locked="true" tier="abc123" premium="true">
            <itunes:title>After Ancients: Ben Kane (Premium)</itunes:title>
            <pubDate>Fri, 13 Mar 2026 03:00:00 GMT</pubDate><itunes:duration>19:40</itunes:duration>
            <guid isPermaLink="false">premium-episode-guid</guid>
            <enclosure url="https://example.com/premium.mp3" type="audio/mpeg"/></podaccess:item>
          <item><title>Second free</title><guid>free-2</guid>
            <enclosure url="https://example.com/free2.mp3" type="audio/mpeg"/></item>
        """)
        try assertParity(xml, "Acast podaccess:item")
    }

    // MARK: - Dates, durations, encodings

    func test_parity_dateShapes() throws {
        let dates = ["Mon, 05 Oct 2026 10:00:00 GMT", "2026-10-04T09:30:00Z", "2026-10-03",
                     "Fri, 2 Oct 2026 08:00:00 PDT", "Thursday, 01 Oct 2026 07:00:00 +0200", "not a date"]
        let items = dates.enumerated().map { i, d in
            "<item><title>E\(i)</title><guid>d\(i)</guid><pubDate>\(d)</pubDate>"
                + "<enclosure url=\"https://example.com/d\(i).mp3\" type=\"audio/mpeg\"/></item>"
        }.joined()
        try assertParity(rss("", items), "date shapes", limit: dates.count)
    }

    func test_parity_durations() throws {
        let durations = ["3600", "59:30", "1:05:58", "1234.5", "1:xx:30", "-5", "9999999999999999:00:00", "1:2:3:4"]
        let items = durations.enumerated().map { i, d in
            "<item><title>E\(i)</title><guid>t\(i)</guid><itunes:duration>\(d)</itunes:duration>"
                + "<enclosure url=\"https://example.com/t\(i).mp3\" type=\"audio/mpeg\"/></item>"
        }.joined()
        try assertParity(rss(Self.itunes, items), "durations", limit: durations.count)
    }

    func test_parity_latin1AndWindowsLineEndings() throws {
        let text = "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?>\r\n<rss version=\"2.0\"><channel><title>Show</title>\r\n"
            + "<item><title>Caf\u{E9} cr\u{E8}me</title>\r\n<guid>latin-1</guid>\r\n"
            + "<enclosure url=\"https://example.com/l.mp3\" type=\"audio/mpeg\"/></item>\r\n</channel></rss>"
        try assertParity(text.data(using: .isoLatin1)!, "ISO-8859-1 with CRLF")
    }

    func test_parity_limitTakesTheFirstPlayableItemsInDocumentOrder() throws {
        let items = (1...6).map { n in
            "<item><title>E\(n)</title><guid>l\(n)</guid><pubDate>\(String(format: "%02d", 10 - n)) Oct 2026 10:00:00 GMT</pubDate>"
                + "<enclosure url=\"https://example.com/l\(n).mp3\" type=\"audio/mpeg\"/></item>"
        }.joined()
        try assertParity(rss("", items), "limit")
    }
}

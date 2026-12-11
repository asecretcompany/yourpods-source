// YourPodsTests/OPMLReaderTests.swift
import XCTest
@testable import YourPods

/// The OPML reader, over every app's export and the hand-made inputs that break other importers.
final class OPMLReaderTests: XCTestCase {

    // MARK: - Helpers

    /// The fixtures are read from the source tree, not the bundle: this file's directory is `YourPodsTests`.
    private func fixture(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/OPML/\(name)")
        return try Data(contentsOf: url)
    }

    private func opml(_ body: String) -> Data {
        Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0"><head><title>t</title></head><body>
        \(body)
        </body></opml>
        """.utf8)
    }

    private func address(bytes: Int) -> String {
        let prefix = "https://e.com/"
        return prefix + String(repeating: "a", count: bytes - prefix.utf8.count)
    }

    // MARK: - Every app's export

    func test_fixtures_readTheWayEachAppMeansThem() throws {
        let cases: [(file: String, groups: [String], grouped: [String: [String]], ungrouped: [String],
                     titles: [String: String])] = [
            // Episode entries skipped; the playlists folder pruned, then the lone "feeds" wrapper dropped.
            ("overcast-extended.opml", [], [:],
             ["https://atp.fm/rss", "https://www.relay.fm/connected/feed"],
             ["https://atp.fm/rss": "Accidental Tech Podcast", "https://www.relay.fm/connected/feed": "Connected"]),
            // Pocket Casts' "feeds" wrapper is not a folder.
            ("pocketcasts.opml", [], [:],
             ["https://feeds.simplecast.com/54nAGcIl", "https://feeds.simplecast.com/l2i9YnTd"],
             ["https://feeds.simplecast.com/54nAGcIl": "The Daily", "https://feeds.simplecast.com/l2i9YnTd": "Hard Fork"]),
            ("castro.opml", [], [:],
             ["https://www.relay.fm/rd/feed", "https://www.relay.fm/upgrade/feed"],
             ["https://www.relay.fm/rd/feed": "Reconcilable Differences", "https://www.relay.fm/upgrade/feed": "Upgrade"]),
            ("antennapod.opml", [], [:],
             ["https://feeds.fireside.fm/linuxunplugged/rss", "https://latenightlinux.com/feed/mp3"],
             ["https://feeds.fireside.fm/linuxunplugged/rss": "Linux Unplugged",
              "https://latenightlinux.com/feed/mp3": "Late Night Linux"]),
            // An outline with no name has no title; the row shows its address until the feed arrives.
            ("gpodder-net.opml", [], [:],
             ["http://feeds.feedburner.com/linuxoutlaws", "https://example.org/no-title.xml"],
             ["http://feeds.feedburner.com/linuxoutlaws": "Linux Outlaws"]),
            // Innermost folder wins; folders keep their opening order; the empty folder is dropped.
            ("nested-folders.opml", ["Tech", "Apple"],
             ["Apple": ["https://atp.fm/rss"], "Tech": ["https://feeds.megaphone.fm/recodedecode"]],
             ["https://example.com/loose.xml"],
             ["https://atp.fm/rss": "ATP", "https://feeds.megaphone.fm/recodedecode": "Decoder",
              "https://example.com/loose.xml": "Loose"]),
            // Our own export: its one folder is kept (Review Focus 2).
            ("yourpods-export.opml", ["Morning"],
             ["Morning": ["https://feeds.npr.org/510318/podcast.xml"]], [],
             ["https://feeds.npr.org/510318/podcast.xml": "Up First"]),
        ]
        for c in cases {
            let result = OPMLReader.read(try fixture(c.file))
            XCTAssertEqual(result.groups.map(\.name), c.groups, c.file)
            XCTAssertEqual(result.groups.map(\.sortOrder), Array(0..<c.groups.count), c.file)
            XCTAssertEqual(result.groupedUrls, c.grouped, c.file)
            XCTAssertEqual(result.ungroupedUrls, c.ungrouped, c.file)
            XCTAssertEqual(result.titles, c.titles, c.file)
            XCTAssertNil(result.recoveredCount, "\(c.file) is well formed")
        }
    }

    func test_ourOwnExport_keepsItsPerPodcastSettings() throws {
        let result = OPMLReader.read(try fixture("yourpods-export.opml"))
        let settings = try XCTUnwrap(result.podcastSettings["https://feeds.npr.org/510318/podcast.xml"])
        XCTAssertEqual(settings.playbackSpeed, 1.5)
        XCTAssertEqual(settings.skipIntroSeconds, 30)
        XCTAssertEqual(settings.autoQueueMode, .priority)
    }

    // MARK: - Hand-made inputs

    func test_handMadeInputs_addressesAndFolders() {
        let cases: [(name: String, body: String, groups: [String], grouped: [String: [String]], ungrouped: [String])] = [
            ("XMLURL in capitals", #"<outline type="rss" text="A" XMLURL="https://a.example.com/feed"/>"#,
             [], [:], ["https://a.example.com/feed"]),
            ("type=rss with url", #"<outline type="rss" text="B" url="https://b.example.com/feed"/>"#,
             [], [:], ["https://b.example.com/feed"]),
            ("url without type=rss is a link, not a feed", #"<outline type="link" text="C" url="https://c.example.com/"/>"#,
             [], [:], []),
            ("feed:// maps to https", #"<outline text="D" xmlUrl="feed://d.example.com/rss"/>"#, [], [:], ["https://d.example.com/rss"]),
            ("pcast://", #"<outline text="E" xmlUrl="pcast://e.example.com/rss"/>"#, [], [:], ["https://e.example.com/rss"]),
            ("itpc://", #"<outline text="F" xmlUrl="itpc://f.example.com/rss"/>"#, [], [:], ["https://f.example.com/rss"]),
            ("podcast://", #"<outline text="G" xmlUrl="podcast://g.example.com/rss"/>"#, [], [:], ["https://g.example.com/rss"]),
            ("feed:https://", #"<outline text="H" xmlUrl="feed:https://h.example.com/rss"/>"#, [], [:], ["https://h.example.com/rss"]),
            ("the same feed in two folders keeps the first",
             #"<outline text="One"><outline xmlUrl="https://i.example.com/feed"/></outline><outline text="Two"><outline xmlUrl="https://i.example.com/feed"/></outline>"#,
             ["One"], ["One": ["https://i.example.com/feed"]], []),
            ("an empty body", "", [], [:], []),
            ("a wrapper named Feeds, any case",
             #"<outline text="Feeds"><outline xmlUrl="https://j.example.com/feed"/></outline>"#, [], [:], ["https://j.example.com/feed"]),
            ("EDGE: single non-wrapper folder kept",
             #"<outline text="Comedy"><outline xmlUrl="https://k.example.com/feed"/></outline>"#,
             ["Comedy"], ["Comedy": ["https://k.example.com/feed"]], []),
            ("a childless label is not a folder",
             #"<outline text="Separator"/><outline xmlUrl="https://l.example.com/feed"/>"#, [], [:], ["https://l.example.com/feed"]),
            ("an unnamed folder passes its shows up",
             #"<outline><outline xmlUrl="https://m.example.com/feed"/></outline>"#, [], [:], ["https://m.example.com/feed"]),
        ]
        for c in cases {
            let result = OPMLReader.read(opml(c.body))
            XCTAssertEqual(result.groups.map(\.name), c.groups, c.name)
            XCTAssertEqual(result.groupedUrls, c.grouped, c.name)
            XCTAssertEqual(result.ungroupedUrls, c.ungrouped, c.name)
        }
    }

    func test_credentialsInTheAddress_moveOut() {
        let result = OPMLReader.read(opml(#"<outline text="Private" xmlUrl="https://alice:pw@private.example.com/feed"/>"#))
        XCTAssertEqual(result.ungroupedUrls, ["https://private.example.com/feed"])
        XCTAssertEqual(result.credentials["https://private.example.com/feed"], FeedCredentials(username: "alice", password: "pw"))
    }

    /// The reader keeps over-limit addresses; the import's mapping sends them to Can't Add with their names.
    func test_addressesAtAndOverTheLimit_areBothRead() {
        let at = address(bytes: FeedURLLimit.maxBytes)
        let over = address(bytes: FeedURLLimit.maxBytes + 1)
        let result = OPMLReader.read(opml(#"<outline text="At" xmlUrl="\#(at)"/><outline text="Over" xmlUrl="\#(over)"/>"#))
        XCTAssertEqual(result.ungroupedUrls, [at, over])
    }

    // MARK: - Damaged files

    func test_damagedFiles_areRecovered_andSayHowMany() {
        let cases: [(name: String, text: String, ungrouped: [String], titles: [String: String], recovered: Int)] = [
            // Google Takeout writes a bare & in query strings.
            ("an unescaped ampersand",
             #"<?xml version="1.0"?><opml version="2.0"><body><outline text="Q" xmlUrl="https://q.example.com/feed?a=1&b=2"/></body></opml>"#,
             ["https://q.example.com/feed?a=1&b=2"], ["https://q.example.com/feed?a=1&b=2": "Q"], 1),
            ("a truncated file",
             #"<?xml version="1.0"?><opml version="2.0"><body><outline text="R" xmlUrl="https://r.example.com/feed"/><outline text="S" xmlUrl="https://s.exa"#,
             ["https://r.example.com/feed"], ["https://r.example.com/feed": "R"], 1),
            ("EDGE: forgiving scan decodes entities",
             #"<opml><body><broken <outline text="Tom &amp; Jerry&#39;s &#x27;Show&#x27;" xmlUrl="https://t.example.com/feed?x=1&amp;y=2"/></body></opml>"#,
             ["https://t.example.com/feed?x=1&y=2"], ["https://t.example.com/feed?x=1&y=2": "Tom & Jerry's 'Show'"], 1),
            ("an unclosed folder still owns its shows",
             #"<opml><body><outline text="News"><outline text="U" xmlUrl="https://u.example.com/feed"/>"#,
             [], ["https://u.example.com/feed": "U"], 1),
        ]
        for c in cases {
            let result = OPMLReader.read(Data(c.text.utf8))
            XCTAssertEqual(result.ungroupedUrls, c.ungrouped, c.name)
            XCTAssertEqual(result.titles, c.titles, c.name)
            XCTAssertEqual(result.recoveredCount, c.recovered, c.name)
        }
        XCTAssertEqual(OPMLReader.read(Data(#"<opml><body><outline text="News"><outline text="U" xmlUrl="https://u.example.com/feed"/>"#.utf8)).groupedUrls,
                       ["News": ["https://u.example.com/feed"]])
    }

    func test_anHTMLPage_hasNoShows() {
        let html = #"<!doctype html><html><head><title>My Show</title><link rel="alternate" type="application/rss+xml" href="/feed"></head><body><p>Hi</body></html>"#
        let result = OPMLReader.read(Data(html.utf8))
        XCTAssertTrue(result.ungroupedUrls.isEmpty && result.groupedUrls.isEmpty)
    }

    // MARK: - Hostile input

    /// Ten thousand unclosed folders: libxml2 gives up near 256 levels, so the forgiving scan reads this
    /// file. It must cap its own depth, or the recursive folder walk and the node deinit overflow the stack.
    func test_EDGE_deeplyNestedOpens_doNotCrash_andKeepTheShow() {
        let opens = String(repeating: #"<outline text="f">"#, count: 10_000)
        let show = #"<outline text="Deep" xmlUrl="https://deep.example.com/feed"/>"#
        let result = OPMLReader.read(opml(opens + show))
        XCTAssertEqual(result.groupedUrls.values.flatMap { $0 } + result.ungroupedUrls, ["https://deep.example.com/feed"])
        XCTAssertEqual(result.titles["https://deep.example.com/feed"], "Deep")

        // The scan itself never builds a tree deeper than its cap.
        var depth = 0
        var level = ForgivingOutlineScanner.scan(opens + show)
        while let node = level.first(where: { !$0.children.isEmpty }) {
            depth += 1
            level = node.children
        }
        XCTAssertLessThanOrEqual(depth, ForgivingOutlineScanner.maxDepth)
        XCTAssertGreaterThan(depth, 0)
    }

    /// An outline start with no `>` anywhere after it can never become a tag; scanning for each one
    /// from scratch is quadratic. Under `-test-timeouts-enabled` a quadratic scan times out.
    func test_EDGE_manyOpensWithNoClosingBracket_finish() {
        let text = String(repeating: #"<outline xmlUrl="https://a.example.com/x"#, count: 50_000)
        let result = OPMLReader.read(Data(text.utf8))
        XCTAssertTrue(result.ungroupedUrls.isEmpty && result.groupedUrls.isEmpty)
    }

    /// The encoding declaration is edited only at the start of the file; a file of repeated `<?xml` with no
    /// `>` must not rescan to the end from every one of them.
    func test_EDGE_manyXMLDeclarationsWithNoClosingBracket_finish() {
        executionTimeAllowance = 30    // rounded up to a minute: linear code takes milliseconds, quadratic takes minutes
        let text = String(repeating: #"<?xml version="1.0""#, count: 50_000)
        let result = OPMLReader.read(Data(text.utf8))
        XCTAssertTrue(result.ungroupedUrls.isEmpty && result.groupedUrls.isEmpty)
    }

    /// A Latin-1 file is decoded to text and parsed as UTF-8, so its declared encoding has to go.
    func test_declaredEncoding_isDropped_soALatin1FileStillReads() throws {
        let text = #"<?xml version="1.0" encoding="ISO-8859-1"?><opml version="2.0"><body><outline text="Café" xmlUrl="https://w.example.com/feed"/></body></opml>"#
        let data = try XCTUnwrap(text.data(using: .isoLatin1))
        let result = OPMLReader.read(data)
        XCTAssertEqual(result.titles["https://w.example.com/feed"], "Café")
        XCTAssertNil(result.recoveredCount)
    }

    // MARK: - Encodings

    func test_EDGE_UTF8BOM_and_EDGE_UTF16_readLikePlainUTF8() throws {
        let text = #"<?xml version="1.0" encoding="UTF-8"?><opml version="2.0"><body><outline text="Café" xmlUrl="https://v.example.com/feed"/></body></opml>"#
        let withBOM = Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)
        let utf16 = try XCTUnwrap(text.data(using: .utf16))     // Foundation writes a BOM
        for (name, data) in [("UTF-8 BOM", withBOM), ("UTF-16", utf16)] {
            let result = OPMLReader.read(data)
            XCTAssertEqual(result.ungroupedUrls, ["https://v.example.com/feed"], name)
            XCTAssertEqual(result.titles["https://v.example.com/feed"], "Café", name)
            XCTAssertNil(result.recoveredCount, "\(name): the strict pass reads it")
        }
    }

    // MARK: - Settings values that are not usable numbers

    func test_settings_refusesASpeedThatIsNotAPositiveNumber() {
        for raw in ["0", "-1", "nan", "inf", "-inf"] {
            XCTAssertNil(OPMLReader.settings(from: ["yourpods:playbackSpeed": raw]).playbackSpeed, raw)
        }
        XCTAssertEqual(OPMLReader.settings(from: ["yourpods:playbackSpeed": "1.5"]).playbackSpeed, 1.5, "control")
    }

    func test_forgivingScan_keepsEveryShow_whenATitleContainsGreaterThan() {
        let rows = [
            #"<outline type="rss" text="A > B" xmlUrl="https://a.example/feed"/><outline type="rss" text="C" xmlUrl="https://c.example/feed"/>"#,
            #"<outline type="rss" xmlUrl="https://a.example/feed" text="A > B"/><outline type="rss" text="C" xmlUrl="https://c.example/feed"/>"#,
        ]
        for row in rows {
            let nodes = ForgivingOutlineScanner.scan(row)
            XCTAssertEqual(nodes.map { $0.attribute("xmlUrl") }, ["https://a.example/feed", "https://c.example/feed"], row)
        }
    }

    /// A stray quote must not carry into the next tags and swallow the good shows between two damaged ones.
    func test_forgivingScan_aStrayQuote_doesNotSwallowTheFollowingShows() {
        let row = #"<outline type="rss" text="5" Vinyl" xmlUrl="https://a.example/feed"/>"#
            + #"<outline type="rss" text="B" xmlUrl="https://b.example/feed"/>"#
            + #"<outline type="rss" text="12" Single" xmlUrl="https://c.example/feed"/>"#
            + #"<outline type="rss" text="D" xmlUrl="https://d.example/feed"/>"#
        let urls = ForgivingOutlineScanner.scan(row).compactMap { $0.attribute("xmlUrl") }
        XCTAssertTrue(urls.contains("https://b.example/feed"), "\(urls)")
        XCTAssertTrue(urls.contains("https://d.example/feed"), "\(urls)")
    }
}

import XCTest
@testable import YourPods

/// The News file (JSON Feed 1.1 with the `_yourpods` extension), decoded
/// with the real decoder from the site's vendored fixture and from hostile inline JSON, and the rule for which items show: not
/// expired at `now`, a `target` this build can read and that admits this platform and version, and not dismissed. Unknown fields
/// are ignored everywhere except inside `target`, where anything unknown or of the wrong type hides the item.
final class AnnouncementNewsFeedTests: XCTestCase {

    private static func instant(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text) ?? .distantPast
    }

    private let now = AnnouncementNewsFeedTests.instant("2026-12-05T12:00:00Z")

    private func fixture() throws -> NewsFeed {
        try XCTUnwrap(NewsFeed.decode(ServerFixtures.data("news-contract")), "the site's fixture did not decode")
    }

    private func decode(_ json: String) -> NewsFeed? { NewsFeed.decode(Data(json.utf8)) }

    /// A feed holding `items` (each the text of one JSON object).
    private func feed(_ items: [String]) -> String {
        #"{"version":"https://jsonfeed.org/version/1.1","title":"YourPods News","items":["# + items.joined(separator: ",") + "]}"
    }

    /// The date every inline item's `id` starts with: an `id` is `YYYY-MM-DD-slug` (the contract's form), so the tables name items
    /// by their slug and `item(_:)` adds the date.
    private static let day = "2026-12-01-"

    /// One item whose `id` is `day` + `name`, with `extra` appended inside the object (start it with a comma).
    private func item(_ name: String, _ extra: String = "") -> String {
        let id = Self.day + name
        return #"{"id":""# + id + #"","url":"https://yourpods.app/news/#"# + id + #"","title":"Title "# + name
            + #"","content_text":"Text "# + name + #"","date_published":"2026-12-01T00:00:00Z""# + extra + "}"
    }

    /// `ids` with the inline items' date taken off, so they compare with the tables' slugs; the fixture's ids are left whole.
    private func names(_ ids: [String]) -> [String] {
        ids.map { $0.hasPrefix(Self.day) ? String($0.dropFirst(Self.day.count)) : $0 }
    }

    private func shown(_ feed: NewsFeed, platform: AnnouncementPlatform = .ios, version: String = "26.11.0", at: Date? = nil,
                       dismissed: Set<String> = [], ultra: Bool = false) -> [String] {
        names(NewsVisibility.visibleItems(in: feed, platform: platform, appVersion: version, now: at ?? now, dismissed: dismissed,
                                          accountHasUltra: ultra).map(\.id))
    }

    // MARK: - The site's fixture

    func test_fixture_decodesEveryItem() throws {
        let feed = try fixture()
        XCTAssertEqual(feed.items.map(\.id), [
            "2026-12-05-fixture-targeted", "2026-12-05-fixture-web-only", "2026-12-05-fixture-web-and-versioned-apps",
            "2026-12-04-fixture-unknown-target-key", "2026-12-03-fixture-version-window", "2026-01-02-fixture-expired",
            "2026-01-01-fixture-plain",
        ])
        let targeted = try XCTUnwrap(feed.items.first)
        XCTAssertEqual(targeted.title, "Fixture: targeted notice")
        XCTAssertEqual(targeted.text, "Shown on iPhone, iPad and Mac from version 26.11.0 up, until it expires in 2099.")
        XCTAssertEqual(targeted.datePublished, Self.instant("2026-12-05T00:00:00Z"))
        XCTAssertEqual(targeted.dateModified, Self.instant("2026-12-06T09:30:00Z"))
        XCTAssertEqual(targeted.targeting, .readable(expires: Self.instant("2099-01-01T00:00:00Z"), platforms: ["ios", "mac"],
                                                     minVersion: "26.11.0", maxVersion: nil))
    }

    /// The site's own expected results for news-contract.json at 2026-12-05T12:00:00Z with nothing dismissed, plus iOS on
    /// 26.10.0, which proves the version bounds compare numerically in both directions.
    func test_fixture_matchesTheSitesExpectedResults() throws {
        let feed = try fixture()
        let rows: [(why: String, platform: AnnouncementPlatform, version: String, shown: [String])] = [
            ("iPhone on 26.11.0", .ios, "26.11.0",
             ["2026-12-05-fixture-targeted", "2026-12-05-fixture-web-and-versioned-apps", "2026-01-01-fixture-plain"]),
            ("Mac on 26.11.0", .mac, "26.11.0",
             ["2026-12-05-fixture-targeted", "2026-01-01-fixture-plain"]),
            ("iPhone on 26.10.0", .ios, "26.10.0",
             ["2026-12-03-fixture-version-window", "2026-01-01-fixture-plain"]),
        ]
        for row in rows {
            XCTAssertEqual(shown(feed, platform: row.platform, version: row.version), row.shown, row.why)
        }
    }

    func test_fixture_itemLinks_areOffered() throws {
        let items = NewsVisibility.visibleItems(in: try fixture(), platform: .ios, appVersion: "26.11.0", now: now, dismissed: [],
                                                accountHasUltra: false)
        XCTAssertEqual(items.first?.link, URL(string: "https://yourpods.app/news/#2026-12-05-fixture-targeted"))
    }

    // MARK: - Dismissal

    func test_dismissal_isByID_andSurvivesAnEdit() throws {
        let feed = try fixture()
        // The targeted item carries date_modified: a dismissal by id still hides it.
        XCTAssertEqual(shown(feed, dismissed: ["2026-12-05-fixture-targeted"]),
                       ["2026-12-05-fixture-web-and-versioned-apps", "2026-01-01-fixture-plain"])
        XCTAssertEqual(shown(feed, dismissed: ["2026-12-05-fixture-targeted", "unrelated"]).count, 2)
    }

    // MARK: - Expiry

    func test_expiry_isEnforcedByTheReader() throws {
        let decoded = try XCTUnwrap(decode(feed([item("ends-at-noon", #","_yourpods":{"expires":"2026-12-05T12:00:00Z"}"#),
                                                  item("plain")])))
        let rows: [(why: String, at: Date, shown: [String])] = [
            ("a second before it expires", now.addingTimeInterval(-1), ["ends-at-noon", "plain"]),
            ("EDGE: at the instant it expires", now, ["plain"]),
            ("after it expires", now.addingTimeInterval(60), ["plain"]),
        ]
        for row in rows {
            XCTAssertEqual(shown(decoded, at: row.at), row.shown, row.why)
        }
    }

    // MARK: - target: anything this build can't read hides the item

    func test_targetAndExpires_thatCannotBeRead_hideTheItem() throws {
        let rows: [(id: String, yourpods: String, shownOnIOS: Bool)] = [
            ("target-string", #"{"target":"ios"}"#, false),
            ("target-null", #"{"target":null}"#, false),
            ("target-array", #"{"target":["ios"]}"#, false),
            ("target-unknown-key", #"{"target":{"platforms":["ios"],"tier":"pro"}}"#, false),
            ("platforms-string", #"{"target":{"platforms":"ios"}}"#, false),
            ("platforms-null", #"{"target":{"platforms":null}}"#, false),
            ("platforms-number-element", #"{"target":{"platforms":["ios",1]}}"#, false),
            // A version-bounded item lists its platforms, so every bound row below names iOS: each hides (or shows) for its bound.
            ("min-number", #"{"target":{"platforms":["ios"],"minVersion":26}}"#, false),
            ("min-unparseable", #"{"target":{"platforms":["ios"],"minVersion":"26.x"}}"#, false),
            ("max-unparseable", #"{"target":{"platforms":["ios"],"maxVersion":"latest"}}"#, false),
            ("max-bool", #"{"target":{"platforms":["ios"],"maxVersion":true}}"#, false),
            // A bound is read only as two or three dot-separated runs of ASCII digits, exactly ^[0-9]+(\.[0-9]+){1,2}$ (the site's
            // contract). Anything else hides the item rather than being read loosely.
            ("min-leading-space", #"{"target":{"platforms":["ios"],"minVersion":" 26.0"}}"#, false),
            ("max-trailing-newline", #"{"target":{"platforms":["ios"],"maxVersion":"27.0\n"}}"#, false),
            ("min-trailing-space", #"{"target":{"platforms":["ios"],"minVersion":"26.9.0 "}}"#, false),
            ("min-one-component", #"{"target":{"platforms":["ios"],"minVersion":"26"}}"#, false),
            ("min-four-components", #"{"target":{"platforms":["ios"],"minVersion":"26.9.0.1"}}"#, false),
            ("min-four-zero-components", #"{"target":{"platforms":["ios"],"minVersion":"26.0.0.0"}}"#, false),
            ("min-empty-component", #"{"target":{"platforms":["ios"],"minVersion":"26..0"}}"#, false),
            ("min-empty", #"{"target":{"platforms":["ios"],"minVersion":""}}"#, false),
            ("min-v-prefix", #"{"target":{"platforms":["ios"],"minVersion":"v26.9.0"}}"#, false),
            ("max-banana", #"{"target":{"platforms":["ios"],"maxVersion":"banana"}}"#, false),
            ("min-fullwidth-digits", #"{"target":{"platforms":["ios"],"minVersion":"\u0032\u0036.\uFF19"}}"#, false),
            // The site's own rows.
            ("site-min-one-component", #"{"target":{"platforms":["ios","web"],"minVersion":"26"}}"#, false),
            ("site-max-banana", #"{"target":{"platforms":["ios","mac","web"],"maxVersion":"banana"}}"#, false),
            // A version-bounded item with no platforms key hides (the contract says it must list them). Only a non-null bound
            // counts: both bounds null is no bound, so every platform sees it.
            ("min-without-platforms", #"{"target":{"minVersion":"26.11.0"}}"#, false),
            ("max-without-platforms", #"{"target":{"maxVersion":"26.10.5"}}"#, false),
            ("null-bounds-without-platforms", #"{"target":{"minVersion":null,"maxVersion":null}}"#, true),
            // Two or three components, leading zeros allowed: read, and compared numerically.
            ("min-two-components", #"{"target":{"platforms":["ios"],"minVersion":"26.9"}}"#, true),
            ("min-three-components", #"{"target":{"platforms":["ios"],"minVersion":"26.11.0"}}"#, true),
            ("min-leading-zero-component", #"{"target":{"platforms":["ios"],"minVersion":"26.09"}}"#, true),
            ("min-leading-zero", #"{"target":{"platforms":["ios"],"minVersion":"026.0"}}"#, true),
            ("max-leading-zero-component", #"{"target":{"platforms":["ios"],"maxVersion":"27.01"}}"#, true),
            ("min-above-this-version", #"{"target":{"platforms":["ios"],"minVersion":"26.12"}}"#, false),
            ("expires-number", #"{"expires":4102444800}"#, false),
            ("expires-null", #"{"expires":null}"#, false),
            ("expires-date-only", #"{"expires":"2099-01-01"}"#, false),
            ("expires-fractional", #"{"expires":"2099-01-01T00:00:00.000Z"}"#, false),
            ("expires-offset", #"{"expires":"2099-01-01T00:00:00+01:00"}"#, false),
            ("expires-garbage", #"{"expires":"soon"}"#, false),
            // The exact form YYYY-MM-DDTHH:MM:SSZ only, and a real date (the web player reads it the same way).
            ("expires-year-only", #"{"expires":"2099"}"#, false),
            ("expires-no-z", #"{"expires":"2099-01-01T00:00:00"}"#, false),
            ("expires-offset-zero", #"{"expires":"2099-01-01T00:00:00+00:00"}"#, false),
            ("expires-impossible-day", #"{"expires":"2099-02-31T00:00:00Z"}"#, false),
            ("expires-impossible-month", #"{"expires":"2099-13-01T00:00:00Z"}"#, false),
            ("expires-impossible-hour", #"{"expires":"2099-01-01T24:00:00Z"}"#, false),
            ("expires-lowercase-z", #"{"expires":"2099-01-01T00:00:00z"}"#, false),
            ("expires-lowercase-t", #"{"expires":"2099-01-01t00:00:00Z"}"#, false),
            ("expires-leading-space", #"{"expires":" 2099-01-01T00:00:00Z"}"#, false),
            ("expires-trailing-newline", #"{"expires":"2099-01-01T00:00:00Z\n"}"#, false),
            ("expires-space-separator", #"{"expires":"2099-01-01 00:00:00Z"}"#, false),
            ("yourpods-string", #""ios""#, false),
            ("yourpods-null", "null", false),
            // Controls: what a reader may read is read.
            ("max-null-is-unbounded", #"{"target":{"platforms":["ios"],"minVersion":"26.0","maxVersion":null}}"#, true),
            ("min-three-components-with-zeros", #"{"target":{"platforms":["ios"],"minVersion":"26.0.0","maxVersion":"27.0"}}"#, true),
            ("min-null-is-unbounded", #"{"target":{"platforms":["ios"],"minVersion":null,"maxVersion":"27.0"}}"#, true),
            ("empty-target-is-everyone", #"{"target":{}}"#, true),
            ("unknown-key-outside-target-is-ignored", #"{"pinned":true,"target":{"platforms":["ios"]}}"#, true),
            ("unknown-platform-beside-ios", #"{"target":{"platforms":["tv","ios"]}}"#, true),
            ("unknown-platform-only", #"{"target":{"platforms":["tv"]}}"#, false),
            ("expires-later", #"{"expires":"2099-01-01T00:00:00Z"}"#, true),
            ("expires-leap-day", #"{"expires":"2096-02-29T23:59:59Z"}"#, true),
            ("empty-extension", "{}", true),
        ]
        let items = rows.map { item($0.id, #","_yourpods":"# + $0.yourpods) } + [item("plain")]
        let decoded = try XCTUnwrap(decode(feed(items)), "one unreadable item must not make the file unusable")
        XCTAssertEqual(decoded.items.count, rows.count + 1, "every item decodes: the reader hides, it does not drop")
        XCTAssertEqual(shown(decoded), rows.filter(\.shownOnIOS).map(\.id) + ["plain"])
    }

    func test_versionBounds_areInclusive_andNumeric() throws {
        let window = #","_yourpods":{"target":{"platforms":["ios"],"minVersion":"26.9.0","maxVersion":"26.10.5"}}"#
        let decoded = try XCTUnwrap(decode(feed([item("window", window)])))
        let rows: [(version: String, shown: Bool)] = [
            ("26.8.9", false), ("26.9.0", true), ("26.9", true), ("26.10.0", true), ("26.10.5", true), ("26.10.6", false),
            ("26.11.0", false), ("garbage", false), ("", false),
        ]
        for row in rows {
            XCTAssertEqual(shown(decoded, version: row.version) == ["window"], row.shown, row.version)
        }
        // Control: an item with no bounds shows on an unreadable version.
        XCTAssertEqual(shown(try XCTUnwrap(decode(feed([item("plain")]))), version: "garbage"), ["plain"])
    }

    // MARK: - Unusable files and bad items

    func test_unusableFiles_decodeToNil() {
        let usable = feed([item("plain")])
        XCTAssertNotNil(decode(usable), "control: the well-formed file decodes")
        let table: [(why: String, json: String)] = [
            ("JSON Feed 1.0", usable.replacingOccurrences(of: "version/1.1", with: "version/1")),
            ("version missing", #"{"items":[]}"#),
            ("version a number", #"{"version":1.1,"items":[]}"#),
            ("items missing", #"{"version":"https://jsonfeed.org/version/1.1"}"#),
            ("items not an array", #"{"version":"https://jsonfeed.org/version/1.1","items":{}}"#),
            ("top level an array", "[\(usable)]"),
            ("not JSON", "<html><body>404 Not Found</body></html>"),
            ("empty", ""),
        ]
        for row in table {
            XCTAssertNil(decode(row.json), row.why)
        }
    }

    /// An item is dropped (the rest kept) when its `id` is missing or not `YYYY-MM-DD-slug` (exactly
    /// `^[0-9]{4}-[0-9]{2}-[0-9]{2}-[a-z0-9]+(-[a-z0-9]+)*$`), or its `title` or `content_text` is missing, not a string, or empty
    /// (zero length: not trimmed, so a single space is kept).
    func test_aBadItem_isDroppedAndTheRestKept() throws {
        func withID(_ id: String) -> String {
            item("x").replacingOccurrences(of: #""id":"\#(Self.day)x""#, with: #""id":"# + id)
        }
        let rows: [(why: String, json: String, kept: Bool)] = [
            ("no id", item("no-id").replacingOccurrences(of: #""id":"\#(Self.day)no-id","#, with: ""), false),
            ("id a number", withID("20261201"), false),
            ("id null", withID("null"), false),
            ("id empty", withID(#""""#), false),
            ("id with no date", withID(#""plain""#), false),
            ("id with a short date", withID(#""2026-12-1-x""#), false),
            ("id with no slug", withID(#""2026-12-01""#), false),
            ("id with an empty slug", withID(#""2026-12-01-""#), false),
            ("id with a capital", withID(#""2026-12-01-Upper""#), false),
            ("id with a trailing hyphen", withID(#""2026-12-01-trailing-""#), false),
            ("id with a doubled hyphen", withID(#""2026-12-01--double""#), false),
            ("id with an underscore", withID(#""2026-12-01-snake_case""#), false),
            ("id with a trailing space", withID(#""2026-12-01-space ""#), false),
            ("id with a trailing newline", withID(#""2026-12-01-newline\n""#), false),
            ("id with fullwidth digits", withID(#""\uFF12026-12-01-x""#), false),
            ("no title", item("no-title").replacingOccurrences(of: #""title":"Title no-title","#, with: ""), false),
            ("title a number", item("title-number").replacingOccurrences(of: #""Title title-number""#, with: "7"), false),
            ("title null", item("title-null").replacingOccurrences(of: #""Title title-null""#, with: "null"), false),
            ("title empty", item("title-empty").replacingOccurrences(of: #""Title title-empty""#, with: #""""#), false),
            ("no content_text", item("no-text").replacingOccurrences(of: #""content_text":"Text no-text","#, with: ""), false),
            ("content_text an array", item("text-array").replacingOccurrences(of: #""Text text-array""#, with: #"["x"]"#), false),
            ("content_text empty", item("text-empty").replacingOccurrences(of: #""Text text-empty""#, with: #""""#), false),
            ("not an object", #""not an item""#, false),
            // Kept: the id's slug may hold digits and single hyphens; a title or text of one space is not empty.
            ("a slug of digits and hyphens", item("2-part-slug-9"), true),
            ("a title of one space", item("space-title").replacingOccurrences(of: #""Title space-title""#, with: #"" ""#), true),
            ("a text of one space", item("space-text").replacingOccurrences(of: #""Text space-text""#, with: #"" ""#), true),
            ("plain", item("plain"), true),
        ]
        let decoded = try XCTUnwrap(decode(feed(rows.map(\.json))))
        XCTAssertEqual(names(decoded.items.map(\.id)), ["2-part-slug-9", "space-title", "space-text", "plain"],
                       "kept: \(rows.filter(\.kept).map(\.why))")
        XCTAssertEqual(decoded.items.map(\.title), ["Title 2-part-slug-9", " ", "Title space-text", "Title plain"])
    }

    /// An item's `url` that is missing, not a string, or not an https page on yourpods.app keeps the item: it shows with no link.
    func test_anItemWithoutAUsableURL_isKept_andShownWithNoLink() throws {
        let rows: [(name: String, url: String?)] = [
            ("url-missing", nil), ("url-number", "7"), ("url-null", "null"), ("url-object", #"{"href":"https://yourpods.app/news/"}"#),
            ("url-empty", #""""#), ("url-other-host", #""https://evil.example/news/""#), ("url-http", #""http://yourpods.app/news/""#),
        ]
        let items = rows.map { row in
            let original = #""url":"https://yourpods.app/news/#\#(Self.day)\#(row.name)""#
            return item(row.name).replacingOccurrences(of: original + ",", with: row.url.map { #""url":"# + $0 + "," } ?? "")
        } + [item("plain")]
        let decoded = try XCTUnwrap(decode(feed(items)))
        XCTAssertEqual(names(decoded.items.map(\.id)), rows.map(\.name) + ["plain"], "every item is kept")
        let visible = NewsVisibility.visibleItems(in: decoded, platform: .ios, appVersion: "26.11.0", now: now, dismissed: [],
                                                  accountHasUltra: false)
        XCTAssertEqual(names(visible.map(\.id)), rows.map(\.name) + ["plain"], "and shown")
        XCTAssertEqual(visible.map { $0.link?.absoluteString }, rows.map { _ in nil } + ["https://yourpods.app/news/#\(Self.day)plain"],
                       "with no link, except the control")
    }

    /// `date_published` and `date_modified` are only shown, never used to hide or order items (the file's order is kept), so they are
    /// read leniently: an unreadable or missing one is nil and the item stays; an offset or fractional seconds still read.
    func test_publishedAndModifiedDates_areReadLeniently_andNeverHideAnItem() throws {
        let rows: [(id: String, published: String?, expected: Date?)] = [
            ("utc", "2026-12-01T00:00:00Z", Self.instant("2026-12-01T00:00:00Z")),
            ("offset", "2026-12-01T01:00:00+01:00", Self.instant("2026-12-01T00:00:00Z")),
            ("fractional", "2026-12-01T00:00:00.500Z", Self.instant("2026-12-01T00:00:00Z").addingTimeInterval(0.5)),
            ("garbage", "yesterday", nil),
            ("missing", nil, nil),
            // The site's row: a number is not a date; the item stays, with no date.
            ("number", "NUMBER", nil),
        ]
        let items = rows.map { row in
            switch row.published {
            case "NUMBER": item(row.id).replacingOccurrences(of: #""2026-12-01T00:00:00Z""#, with: "20261116")
            case let published?: item(row.id).replacingOccurrences(of: "2026-12-01T00:00:00Z", with: published)
            case nil: item(row.id).replacingOccurrences(of: #","date_published":"2026-12-01T00:00:00Z""#, with: "")
            }
        }
        let decoded = try XCTUnwrap(decode(feed(items)))
        XCTAssertEqual(names(decoded.items.map(\.id)), rows.map(\.id), "no item is dropped or reordered for its date")
        for (row, decodedItem) in zip(rows, decoded.items) {
            XCTAssertEqual(decodedItem.datePublished, row.expected, row.id)
        }
        XCTAssertEqual(shown(decoded), rows.map(\.id))
    }

    func test_unknownFields_areIgnored_outsideTarget() throws {
        let json = feed([item("plain", #","tags":["x"],"_other":{"a":1},"image":"https://evil.example/i.png""#)])
            .replacingOccurrences(of: #""title":"YourPods News""#, with: #""title":"YourPods News","hubs":[],"_future":1"#)
        XCTAssertEqual(shown(try XCTUnwrap(decode(json))), ["plain"])
    }

    func test_anUnreadableDateModified_isIgnored() throws {
        let decoded = try XCTUnwrap(decode(feed([item("edited", #","date_modified":"last week""#)])))
        XCTAssertNil(decoded.items.first?.dateModified)
        XCTAssertEqual(shown(decoded), ["edited"])
    }

    // MARK: - Text only

    func test_contentHTML_isNeverRead_andMarkupStaysLiteral() throws {
        let markup = item("markup", #","content_html":"<p>HTML</p>""#)
            .replacingOccurrences(of: #""Title markup""#, with: #""<b>Bold</b> &amp; <script>alert(1)</script>""#)
            .replacingOccurrences(of: #""Text markup""#, with: #""Line\n<i>two</i>""#)
        let htmlOnly = #"{"id":"2026-12-01-html-only","url":"https://yourpods.app/news/","title":"T","content_html":"<p>Only HTML</p>","date_published":"2026-12-01T00:00:00Z"}"#
        let decoded = try XCTUnwrap(decode(feed([markup, htmlOnly])))
        let items = NewsVisibility.visibleItems(in: decoded, platform: .ios, appVersion: "26.11.0", now: now, dismissed: [],
                                                accountHasUltra: false)
        XCTAssertEqual(names(items.map(\.id)), ["markup"], "an item with no content_text is dropped: content_html is never read")
        XCTAssertEqual(items.first?.title, "<b>Bold</b> &amp; <script>alert(1)</script>")
        XCTAssertEqual(items.first?.text, "Line\n<i>two</i>")
    }

    // MARK: - Links

    func test_itemLinks_offeredOnlyWhenThePolicyAccepts() throws {
        let rows: [(id: String, url: String, withUltra: String?, withoutUltra: String?)] = [
            ("site", "https://yourpods.app/news/#site", "https://yourpods.app/news/#site", "https://yourpods.app/news/#site"),
            ("other-host", "https://evil.example/news/", nil, nil),
            ("subdomain", "https://news.yourpods.app/", nil, nil),
            ("http", "http://yourpods.app/news/", nil, nil),
            ("javascript", "javascript:alert(1)", nil, nil),
            // An item's url is its page on the site: only https on yourpods.app, never an in-app link (only links.app may be one).
            ("screen-ultra", "yourpods://screen?name=ultra", nil, nil),
            ("screen-downloads", "yourpods://screen?name=downloads", nil, nil),
        ]
        let items = rows.map { row in
            item(row.id).replacingOccurrences(of: "https://yourpods.app/news/#\(Self.day)\(row.id)", with: row.url)
        }
        let decoded = try XCTUnwrap(decode(feed(items)))
        for (ultra, expected) in [(true, rows.map(\.withUltra)), (false, rows.map(\.withoutUltra))] {
            let visible = NewsVisibility.visibleItems(in: decoded, platform: .ios, appVersion: "26.11.0", now: now, dismissed: [],
                                                      accountHasUltra: ultra)
            XCTAssertEqual(names(visible.map(\.id)), rows.map(\.id), "a rejected link leaves the item shown (ultra=\(ultra))")
            XCTAssertEqual(visible.map { $0.link?.absoluteString }, expected, "ultra=\(ultra)")
        }
    }
}

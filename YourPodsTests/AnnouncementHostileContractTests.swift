import XCTest
@testable import YourPods

/// The site's hostile What's New and News fixtures (files the site must never publish), decoded with the real decoders and run
/// through the real display rules, row by row. Source: the site's `contract/fixtures/hostile/`,
/// vendored as `news-hostile-contract.json` and `whats-new-hostile-contract.json` (pinned in `AnnouncementContractFixtureTests`).
/// Every expected result is a literal taken from the site's `contract/README.md` ("When a reader gets a bad file") and the row's own
/// text, and for News it agrees with the web player's results for the same file: the same four items show, and the other eleven
/// decode and are hidden (none is dropped: each has a well-formed id, title and content_text).
final class AnnouncementHostileContractTests: XCTestCase {

    private static func instant(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text) ?? .distantPast
    }

    /// December 2026: before every 2099 `expires`, so a lenient reading of any of them would show the item.
    private let now = AnnouncementHostileContractTests.instant("2026-12-05T12:00:00Z")

    private func news() throws -> NewsFeed {
        try XCTUnwrap(NewsFeed.decode(ServerFixtures.data("news-hostile-contract")), "the site's hostile news fixture did not decode")
    }

    private func whatsNew() throws -> WhatsNewFile {
        try XCTUnwrap(WhatsNewFile.decode(ServerFixtures.data("whats-new-hostile-contract")),
                      "the site's hostile What's New fixture did not decode")
    }

    private func visible(_ feed: NewsFeed, on platform: AnnouncementPlatform, ultra: Bool = false) -> [NewsCardItem] {
        NewsVisibility.visibleItems(in: feed, platform: platform, appVersion: "26.11.0", now: now, dismissed: [], accountHasUltra: ultra)
    }

    // MARK: - News

    /// How each row decodes, in the file's order. `unreadable` rows are hidden at decode time (the reason string is not pinned);
    /// the two bound rows read, and are hidden by the display rule because their bound is not two or three dot-separated numbers.
    private enum Decoded: Equatable {
        case everyone
        case unreadable
        case readable(platforms: [String], minVersion: String?, maxVersion: String?)
    }

    /// The whole table, one row per item in file order: how it decodes, and whether it shows on iOS and on Mac (26.11.0, December
    /// 2026, nothing dismissed).
    private let newsTable: [(id: String, decoded: Decoded, shows: Bool)] = [
        // `url` on another host: shown, with no link.
        ("2026-12-05-hostile-foreign-url", .everyone, true),
        // `expires` is "next tuesday".
        ("2026-12-04-hostile-unparseable-expires", .unreadable, false),
        // `platforms` is a string and `minVersion` a number.
        ("2026-12-03-hostile-target-wrong-type", .unreadable, false),
        // Markup stays literal text; `content_html` is never read.
        ("2026-12-02-hostile-html", .everyone, true),
        // `expires` not exactly YYYY-MM-DDTHH:MM:SSZ naming a real date: "2099", "12/31/2099", no Z, fractional seconds, +00:00,
        // and 31 February (the right form, not a real date).
        ("2026-11-30-hostile-expires-year-only", .unreadable, false),
        ("2026-11-29-hostile-expires-us-date", .unreadable, false),
        ("2026-11-28-hostile-expires-no-z", .unreadable, false),
        ("2026-11-27-hostile-expires-fractional-seconds", .unreadable, false),
        ("2026-11-26-hostile-expires-numeric-offset", .unreadable, false),
        ("2026-11-25-hostile-expires-impossible-date", .unreadable, false),
        // `platforms` holds a number beside real names: a wrong type, hidden on every platform.
        ("2026-11-20-hostile-platform-not-a-string", .unreadable, false),
        // `minVersion` "26": hidden. On Mac `platforms` alone already hides it (it lists ios and web), so only the iOS row
        // exercises the bound rule.
        ("2026-11-19-hostile-bound-one-component", .readable(platforms: ["ios", "web"], minVersion: "26", maxVersion: nil), false),
        // `maxVersion` "banana": hidden on iOS and on Mac, both of which it lists.
        ("2026-11-18-hostile-bound-not-a-version", .readable(platforms: ["ios", "mac", "web"], minVersion: nil, maxVersion: "banana"), false),
        // `date_published` missing, and a number: kept, shown without a date.
        ("2026-11-17-hostile-date-published-missing", .everyone, true),
        ("2026-11-16-hostile-date-published-not-a-string", .everyone, true),
    ]

    func test_hostileNews_everyRowDecodes_inTheFilesOrder_noneDropped() throws {
        let feed = try news()
        XCTAssertEqual(feed.items.map(\.id), newsTable.map(\.id))
        for (item, row) in zip(feed.items, newsTable) {
            let decoded: Decoded
            switch item.targeting {
            case .unreadable:
                decoded = .unreadable
            case .readable(nil, nil, nil, nil):
                decoded = .everyone
            case .readable(_, let platforms, let minVersion, let maxVersion):
                decoded = .readable(platforms: platforms ?? [], minVersion: minVersion, maxVersion: maxVersion)
            }
            XCTAssertEqual(decoded, row.decoded, row.id)
        }
    }

    func test_hostileNews_showsTheSameFourRowsAsTheWebSession_onIOSAndMac() throws {
        let feed = try news()
        let expected = newsTable.filter(\.shows).map(\.id)
        XCTAssertEqual(expected, [
            "2026-12-05-hostile-foreign-url", "2026-12-02-hostile-html",
            "2026-11-17-hostile-date-published-missing", "2026-11-16-hostile-date-published-not-a-string",
        ])
        for platform in [AnnouncementPlatform.ios, .mac] {
            for ultra in [false, true] {
                XCTAssertEqual(visible(feed, on: platform, ultra: ultra).map(\.id), expected, "\(platform) ultra \(ultra)")
            }
        }
    }

    func test_hostileNews_shownRows_drawAsTheContractSays() throws {
        let items = Dictionary(uniqueKeysWithValues: visible(try news(), on: .ios).map { ($0.id, $0) })

        let foreign = try XCTUnwrap(items["2026-12-05-hostile-foreign-url"])
        XCTAssertNil(foreign.link, "a url on another host is never offered")
        XCTAssertEqual(foreign.title, "Hostile: url on another host")
        XCTAssertEqual(foreign.datePublished, Self.instant("2026-12-05T00:00:00Z"))

        let html = try XCTUnwrap(items["2026-12-02-hostile-html"])
        XCTAssertEqual(html.title, "Hostile: <b>markup</b> in text")
        XCTAssertEqual(html.text, "<script>alert(1)</script> Show every character as text; never interpret it as HTML.")
        XCTAssertEqual(html.link, URL(string: "https://yourpods.app/news/#2026-12-02-hostile-html"))

        for id in ["2026-11-17-hostile-date-published-missing", "2026-11-16-hostile-date-published-not-a-string"] {
            let item = try XCTUnwrap(items[id])
            XCTAssertNil(item.datePublished, id)
            XCTAssertEqual(item.text, "date_published is only displayed. Keep the item and show it without a date.", id)
            XCTAssertEqual(item.link, URL(string: "https://yourpods.app/news/#" + id), id)
        }
    }

    // MARK: - What's New

    func test_hostileWhatsNew_decodes_withNoWebLinkRead() throws {
        let file = try whatsNew()
        XCTAssertEqual(file.locale, "en")
        let release = try XCTUnwrap(file.releases.first)
        XCTAssertEqual(file.releases.map(\.version), ["26.9.0"])
        XCTAssertEqual(release.dateText, "October 2026")
        XCTAssertNil(release.footnote)
        XCTAssertEqual(release.highlights.map(\.id), [
            "26.9.0-hostile-protocol-relative-web-link", "26.9.0-hostile-backslash-web-link", "26.9.0-hostile-absolute-web-link",
            "26.9.0-hostile-app-link-scheme",
        ])
        XCTAssertEqual(release.highlights.map(\.platforms), [["ios", "web"], ["ios", "web"], ["ios", "web"], ["ios", "mac"]])
        XCTAssertEqual(release.highlights.map(\.appLink), [nil, nil, nil, "https://evil.example/open"])
        // `links.web` is the web player's: no part of it reaches the app's model.
        for highlight in release.highlights.prefix(3) {
            XCTAssertFalse(String(describing: highlight).contains("evil.example"), highlight.id)
        }
    }

    /// At the release's version, iOS shows all four highlights and Mac only the one that lists `mac`; neither offers a link: not the
    /// release `url` on another host ("Full release notes"), and not the `links.app` in another scheme ("Open").
    func test_hostileWhatsNew_card_onIOSAndMac_offersNoLink() throws {
        let file = try whatsNew()
        let table: [(platform: AnnouncementPlatform, shown: [String])] = [
            (.ios, ["26.9.0-hostile-protocol-relative-web-link", "26.9.0-hostile-backslash-web-link",
                    "26.9.0-hostile-absolute-web-link", "26.9.0-hostile-app-link-scheme"]),
            (.mac, ["26.9.0-hostile-app-link-scheme"]),
        ]
        for row in table {
            for ultra in [false, true] {
                let why = "\(row.platform) ultra \(ultra)"
                let card = try XCTUnwrap(WhatsNewHighlights.card(from: file, appVersion: "26.9.0", platform: row.platform,
                                                                 accountHasUltra: ultra), why)
                XCTAssertEqual(card.version, "26.9.0", why)
                XCTAssertEqual(card.highlights.map(\.id), row.shown, why)
                XCTAssertNil(card.notesLink, why)
                XCTAssertEqual(card.highlights.map(\.link), row.shown.map { _ in nil }, why)
                XCTAssertNil(card.footnote, why)
            }
        }
    }

    func test_hostileWhatsNew_links_areRefusedByTheLinkRules() throws {
        let release = try XCTUnwrap(whatsNew().releases.first)
        XCTAssertNil(AnnouncementLinks.offeredWebPage(release.url))
        for ultra in [false, true] {
            XCTAssertNil(AnnouncementLinks.offeredAppLink(release.highlights.last?.appLink, accountHasUltra: ultra))
        }
        // Control: the same rules offer the site's own page.
        XCTAssertNotNil(AnnouncementLinks.offeredWebPage("https://yourpods.app/whats-new/#v26-9-0"))
    }
}

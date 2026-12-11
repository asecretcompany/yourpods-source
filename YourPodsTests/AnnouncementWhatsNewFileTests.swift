import XCTest
@testable import YourPods

/// The What's New file, decoded with the real decoder from the site's
/// vendored fixture and from hostile inline JSON, and the rule for which highlights the card shows: the release whose version is
/// this build's marketing version (compared numerically), its highlights that list this platform, and the release footnote only
/// when a shown highlight is marked for it. Links are offered only when `AnnouncementLinkPolicy` accepts them.
final class AnnouncementWhatsNewFileTests: XCTestCase {

    private func fixture() throws -> WhatsNewFile {
        try XCTUnwrap(WhatsNewFile.decode(ServerFixtures.data("whats-new-contract")), "the site's fixture did not decode")
    }

    private func decode(_ json: String) -> WhatsNewFile? { WhatsNewFile.decode(Data(json.utf8)) }

    /// A file with one release `26.11.0` holding `highlights` (JSON array text).
    private func file(highlights: String, releaseExtra: String = "") -> String {
        #"{"schema":1,"locale":"en","releases":[{"version":"26.11.0","url":"https://yourpods.app/whats-new/#v26-11-0""#
            + releaseExtra + #","highlights":"# + highlights + "}]}"
    }

    private let plainHighlight = #"{"id":"plain","icon":"*","title":"Plain","description":"Text.","platforms":["ios"]}"#

    // MARK: - The site's fixture

    func test_fixture_decodesEveryRelease() throws {
        let file = try fixture()
        XCTAssertEqual(file.locale, "en")
        XCTAssertEqual(file.releases.map(\.version), ["26.9.0", "2.0.1", "2.0"])
        let first = try XCTUnwrap(file.releases.first)
        XCTAssertEqual(first.date, "2026-10")
        XCTAssertEqual(first.dateText, "October 2026")
        XCTAssertEqual(first.highlights.map(\.id), ["26.9.0-make-yourpods-yours", "26.9.0-favorite-episodes", "26.9.0-a-real-downloads-screen"])
        XCTAssertEqual(first.highlights.map(\.footnote), [true, true, false])
        XCTAssertEqual(first.highlights[0].appLink, "yourpods://screen?name=fixture-home-screen")
        XCTAssertNil(file.releases[2].date)
        XCTAssertNil(file.releases[2].dateText)
        XCTAssertEqual(file.releases[1].highlights, [])
    }

    func test_fixture_onIOS_showsThreeHighlightsAndTheFootnote_withNoTappableFixtureLinks() throws {
        let card = try XCTUnwrap(WhatsNewHighlights.card(from: fixture(), appVersion: "26.9.0", platform: .ios, accountHasUltra: true))
        XCTAssertEqual(card.version, "26.9.0")
        XCTAssertEqual(card.dateText, "October 2026")
        XCTAssertEqual(card.highlights.map(\.title), ["Make YourPods Yours", "Favorite Episodes", "A Real Downloads Screen"])
        XCTAssertEqual(card.highlights.first?.icon, "🏠")
        XCTAssertEqual(card.footnote?.hasPrefix("None of these need an account or a subscription."), true)
        XCTAssertEqual(card.notesLink, URL(string: "https://yourpods.app/whats-new/#v26-9-0"))
        // The fixture's link targets are deliberately unknown screens: neither may be offered.
        XCTAssertEqual(card.highlights.map(\.link), [nil, nil, nil])
    }

    func test_fixture_onMac_showsNothing() throws {
        XCTAssertNil(WhatsNewHighlights.card(from: try fixture(), appVersion: "26.9.0", platform: .mac, accountHasUltra: false))
        // Control: the same file shows on iOS.
        XCTAssertNotNil(WhatsNewHighlights.card(from: try fixture(), appVersion: "26.9.0", platform: .ios, accountHasUltra: false))
    }

    /// The footnote shows only when a shown highlight is marked for it: on the watch only the unmarked Downloads highlight shows.
    func test_footnote_showsOnlyWhenAShownHighlightIsMarked() throws {
        let card = try XCTUnwrap(WhatsNewHighlights.card(from: try fixture(), appVersion: "26.9.0", platform: .watch, accountHasUltra: false))
        XCTAssertEqual(card.highlights.map(\.id), ["26.9.0-a-real-downloads-screen"])
        XCTAssertNil(card.footnote)
    }

    // MARK: - Which release

    func test_release_isMatchedNumerically_andNoMatchShowsNothing() throws {
        let table: [(appVersion: String, shows: Bool)] = [
            ("26.9.0", true),
            ("26.9", true),          // 26.9 is 26.9.0
            ("26.9.0.0", true),
            ("26.09.0", true),       // numeric per component
            ("26.11.0", false),      // no release for this version
            ("26.9.1", false),
            ("", false),
            ("garbage", false),
        ]
        for row in table {
            let card = WhatsNewHighlights.card(from: try fixture(), appVersion: row.appVersion, platform: .ios, accountHasUltra: false)
            XCTAssertEqual(card != nil, row.shows, row.appVersion)
        }
    }

    func test_releaseWithNoHighlights_showsNothing() throws {
        XCTAssertNil(WhatsNewHighlights.card(from: try fixture(), appVersion: "2.0.1", platform: .ios, accountHasUltra: false))
    }

    // MARK: - Unusable files

    func test_unusableFiles_decodeToNil() {
        let usable = file(highlights: "[\(plainHighlight)]")
        XCTAssertNotNil(decode(usable), "control: the well-formed file decodes")
        let table: [(why: String, json: String)] = [
            ("schema 2", usable.replacingOccurrences(of: #""schema":1"#, with: #""schema":2"#)),
            ("schema as a string", usable.replacingOccurrences(of: #""schema":1"#, with: #""schema":"1""#)),
            ("schema missing", usable.replacingOccurrences(of: #""schema":1,"#, with: "")),
            ("releases missing", #"{"schema":1,"locale":"en"}"#),
            ("releases not an array", #"{"schema":1,"locale":"en","releases":{}}"#),
            ("top level an array", "[\(usable)]"),
            ("not JSON", "<html><body>404 Not Found</body></html>"),
            ("empty", ""),
        ]
        for row in table {
            XCTAssertNil(decode(row.json), row.why)
        }
    }

    // MARK: - One bad element keeps the rest

    func test_aBadHighlightOrRelease_isDroppedAndTheRestKept() throws {
        let noTitle = #"{"id":"bad","icon":"*","description":"No title.","platforms":["ios"]}"#
        let titleNumber = #"{"id":"bad2","icon":"*","title":3,"description":"x","platforms":["ios"]}"#
        let json = #"{"schema":1,"locale":"en","releases":["#
            + #"{"url":"https://yourpods.app/whats-new/","highlights":[]},"#                          // no version
            + #"{"version":"26.11.0","url":"https://yourpods.app/whats-new/#v26-11-0","highlights":["#
            + noTitle + "," + plainHighlight + "," + titleNumber + "]},"
            + #""not a release"]}"#
        let decoded = try XCTUnwrap(decode(json))
        XCTAssertEqual(decoded.releases.map(\.version), ["26.11.0"])
        XCTAssertEqual(decoded.releases.first?.highlights.map(\.id), ["plain"])
    }

    func test_unknownFields_areIgnored() throws {
        let highlight = #"{"id":"plain","icon":"*","title":"Plain","description":"Text.","platforms":["ios"],"later":{"x":1}}"#
        let json = file(highlights: "[\(highlight)]", releaseExtra: #","channel":"beta""#)
            .replacingOccurrences(of: #""locale":"en""#, with: #""locale":"en","snapshot":true,"futureTop":[1,2]"#)
        let card = try XCTUnwrap(decode(json).flatMap {
            WhatsNewHighlights.card(from: $0, appVersion: "26.11.0", platform: .ios, accountHasUltra: false)
        })
        XCTAssertEqual(card.highlights.map(\.id), ["plain"])
    }

    // MARK: - Hostile strings and links

    // That a file's markup is drawn as literal text is pinned where it is drawn: `WhatsNewCardSourceTests.test_fileStrings_areLiteralText`.

    func test_highlightLinks_offeredOnlyWhenThePolicyAccepts_andUltraOnlyWithUltra() throws {
        func highlight(_ id: String, _ links: String) -> String {
            #"{"id":""# + id + #"","icon":"*","title":"T","description":"D","platforms":["ios"],"links":"# + links + "}"
        }
        let rows: [(id: String, links: String, withUltra: String?, withoutUltra: String?)] = [
            ("downloads", #"{"app":"yourpods://screen?name=downloads","web":"/settings/x"}"#,
             "yourpods://screen?name=downloads", "yourpods://screen?name=downloads"),
            ("ultra", #"{"app":"yourpods://screen?name=ultra"}"#, "yourpods://screen?name=ultra", nil),
            ("unknown-screen", #"{"app":"yourpods://screen?name=fixture-favorites"}"#, nil, nil),
            ("https-elsewhere", #"{"app":"https://evil.example/x"}"#, nil, nil),
            // links.app is a yourpods:// link by contract: even the site's own https pages are not offered from it.
            ("https-site", #"{"app":"https://yourpods.app/whats-new/"}"#, nil, nil),
            ("javascript", #"{"app":"javascript:alert(1)"}"#, nil, nil),
            ("share-link", #"{"app":"yourpods://podcast?feed=https%3A%2F%2Ff%2Fs.xml"}"#, nil, nil),
            // links.web is for the web player only: never offered by the app.
            ("web-only", #"{"web":"/settings/home"}"#, nil, nil),
            ("app-wrong-type", #"{"app":42}"#, nil, nil),
            ("links-wrong-type", #""yourpods://screen?name=downloads""#, nil, nil),
        ]
        let json = file(highlights: "[" + rows.map { highlight($0.id, $0.links) }.joined(separator: ",") + "]")
        let decoded = try XCTUnwrap(decode(json))
        for (ultra, expected) in [(true, rows.map(\.withUltra)), (false, rows.map(\.withoutUltra))] {
            let card = try XCTUnwrap(WhatsNewHighlights.card(from: decoded, appVersion: "26.11.0", platform: .ios, accountHasUltra: ultra))
            XCTAssertEqual(card.highlights.map(\.id), rows.map(\.id), "every highlight shows, linked or not (ultra=\(ultra))")
            XCTAssertEqual(card.highlights.map { $0.link?.absoluteString }, expected, "ultra=\(ultra)")
        }
    }

    /// The release `url` is its page on the site: offered only as https on yourpods.app. Anything else, an in-app link included
    /// (only `links.app` may be one), leaves the card shown without "Full Release Notes".
    func test_releaseURL_offeredOnlyAsAPageOnTheSite_butTheCardStillShows() throws {
        let rows: [(url: String, expected: String?)] = [
            ("https://yourpods.app/whats-new/#v26-11-0", "https://yourpods.app/whats-new/#v26-11-0"),
            ("https://evil.example/whats-new/", nil),
            ("http://yourpods.app/whats-new/", nil),
            ("yourpods://screen?name=downloads", nil),
            ("yourpods://screen?name=ultra", nil),
        ]
        for row in rows {
            let json = file(highlights: "[\(plainHighlight)]").replacingOccurrences(
                of: "https://yourpods.app/whats-new/#v26-11-0", with: row.url)
            let card = try XCTUnwrap(decode(json).flatMap {
                WhatsNewHighlights.card(from: $0, appVersion: "26.11.0", platform: .ios, accountHasUltra: true)
            }, row.url)
            XCTAssertEqual(card.notesLink?.absoluteString, row.expected, row.url)
            XCTAssertEqual(card.highlights.map(\.id), ["plain"], row.url)
        }
    }

    // MARK: - Optional fields

    func test_optionalFields_readDefensively() throws {
        let rows: [(why: String, highlightExtra: String, releaseExtra: String, footnote: Bool, date: String?, dateText: String?)] = [
            ("footnote true, date and dateText together", #","footnote":true"#, #","date":"2026-12","dateText":"December 2026""#,
             true, "2026-12", "December 2026"),
            ("footnote false reads as unmarked", #","footnote":false"#, "", false, nil, nil),
            ("footnote of the wrong type reads as unmarked", #","footnote":"yes""#, "", false, nil, nil),
            ("date without dateText: neither", "", #","date":"2026-12""#, false, nil, nil),
            ("dateText without date: neither", "", #","dateText":"December 2026""#, false, nil, nil),
        ]
        for row in rows {
            let highlight = #"{"id":"h","icon":"*","title":"T","description":"D","platforms":["ios"]"# + row.highlightExtra + "}"
            let json = file(highlights: "[\(highlight)]", releaseExtra: row.releaseExtra + #","footnote":"Fine print.""#)
            let decoded = try XCTUnwrap(decode(json), row.why)
            let release = try XCTUnwrap(decoded.releases.first, row.why)
            XCTAssertEqual(release.highlights.first?.footnote, row.footnote, row.why)
            XCTAssertEqual(release.date, row.date, row.why)
            XCTAssertEqual(release.dateText, row.dateText, row.why)
            let card = WhatsNewHighlights.card(from: decoded, appVersion: "26.11.0", platform: .ios, accountHasUltra: false)
            XCTAssertEqual(card?.footnote, row.footnote ? "Fine print." : nil, row.why)
        }
    }

    /// Contract README, "When a reader gets a bad file": a release `url` that is missing or not a string shows the release
    /// without the notes link; it never drops the release.
    func test_aReleaseWithNoUsableURL_stillShows_withoutTheNotesLink() throws {
        for (why, urlField) in [("missing", ""), ("a number", #","url":7"#), ("null", #","url":null"#)] {
            let json = #"{"schema":1,"locale":"en","releases":[{"version":"26.11.0""# + urlField
                + #","highlights":["# + plainHighlight + "]}]}"
            let decoded = try XCTUnwrap(decode(json), why)
            let card = try XCTUnwrap(
                WhatsNewHighlights.card(from: decoded, appVersion: "26.11.0", platform: .ios, accountHasUltra: false), why)
            XCTAssertEqual(card.highlights.map(\.id), ["plain"], why)
            XCTAssertNil(card.notesLink, why)
        }
    }

    func test_unknownPlatformStrings_areNotThisPlatform_andDoNotBreakDecoding() throws {
        let highlights = "["
            + #"{"id":"tv-and-ios","icon":"*","title":"T","description":"D","platforms":["tv","ios"]},"#
            + #"{"id":"tv-only","icon":"*","title":"T","description":"D","platforms":["tv"]},"#
            + #"{"id":"ios-and-number","icon":"*","title":"T","description":"D","platforms":[7,"ios"]}"#
            + "]"
        let card = try XCTUnwrap(decode(file(highlights: highlights)).flatMap {
            WhatsNewHighlights.card(from: $0, appVersion: "26.11.0", platform: .ios, accountHasUltra: false)
        })
        // An unknown name is ignored; a non-string element drops that highlight (the web player reads it the same way).
        XCTAssertEqual(card.highlights.map(\.id), ["tv-and-ios"])
    }

    // MARK: - This platform

    /// `ios` on iPhone and iPad, `mac` for the iOS app on a Mac (and the native Mac app): the same split the User-Agent makes.
    func test_currentPlatform_agreesWithTheUserAgentsPlatform() {
        let onMac = HTTPUserAgent.platformDescriptor == "macOS podcast app"
        XCTAssertEqual(AnnouncementPlatform.current, onMac ? .mac : .ios)
    }
}

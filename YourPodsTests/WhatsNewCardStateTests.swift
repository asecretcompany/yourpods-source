import XCTest
@testable import YourPods

/// What the What's New card draws, from settings, the store's copies, the clock, the platform and Ultra.
final class WhatsNewCardStateTests: XCTestCase {

    private static let now = Date(timeIntervalSince1970: 1_796_558_400)   // 2026-12-05T12:00:00Z

    private static func whatsNew(platforms: String = #"["ios","mac"]"#, link: String? = nil) -> WhatsNewFile? {
        let links = link.map { #","links":{"app":""# + $0 + #""}"# } ?? ""
        return WhatsNewFile.decode(Data((#"{"schema":1,"locale":"en","releases":[{"version":"26.11.0","#
            + #""url":"https://yourpods.app/whats-new/#v26-11-0","highlights":[{"id":"h1","icon":"*","title":"Auto-Hide","#
            + #""description":"Show by show.","platforms":"# + platforms + links + "}]}]}").utf8))
    }

    /// Every news `id` is `YYYY-MM-DD-slug`; the tables name items by slug.
    private static let day = "2026-12-01-"

    private static func news(_ slugs: [String], titles: [String]? = nil) -> NewsFeed? {
        let items = slugs.enumerated().map { index, slug in
            let id = day + slug
            return #"{"id":""# + id + #"","url":"https://yourpods.app/news/#"# + id + #"","title":""# + (titles?[index] ?? "Title \(slug)")
                + #"","content_text":"Text","date_published":"2026-12-01T00:00:00Z"}"#
        }
        return NewsFeed.decode(Data((#"{"version":"https://jsonfeed.org/version/1.1","title":"YourPods News","items":["#
            + items.joined(separator: ",") + "]}").utf8))
    }

    private func inputs(showOnHome: Bool = true, lastSeen: String? = "26.10.0", onboarded: Bool = true,
                        whatsNew: WhatsNewFile? = WhatsNewCardStateTests.whatsNew(), news: NewsFeed? = nil, gateOpen: Bool = true,
                        dismissed: Set<String> = [], platform: AnnouncementPlatform = .ios, ultra: Bool = false) -> WhatsNewCardState.Inputs {
        .init(showOnHome: showOnHome, lastSeenVersion: lastSeen, hasCompletedOnboarding: onboarded, appVersion: "26.11.0",
              whatsNew: whatsNew, news: news, newsGateOpen: gateOpen, dismissed: Set(dismissed.map { Self.day + $0 }), now: Self.now, platform: platform,
              accountHasUltra: ultra)
    }

    func test_table() {
        let rows: [(why: String, inputs: WhatsNewCardState.Inputs, highlights: [String]?, news: [String], title: WhatsNewCardState.Title?)] = [
            ("an updater sees this build's highlights", inputs(), ["h1"], [], .whatsNew),
            ("highlights and news together", inputs(news: Self.news(["n1", "n2"])), ["h1"], ["n1", "n2"], .whatsNew),
            ("after Got It only news remains, under the News title", inputs(lastSeen: "26.11.0", news: Self.news(["n1"])), nil, ["n1"], .news),
            ("after Got It and with no news: nothing", inputs(lastSeen: "26.11.0"), nil, [], nil),
            ("the switch off hides the whole card, news too", inputs(showOnHome: false, news: Self.news(["n1"])), nil, [], nil),
            ("a fresh install never sees the version it installed", inputs(lastSeen: nil, onboarded: false), nil, [], nil),
            ("an onboarded install with no marker sees them", inputs(lastSeen: nil, onboarded: true), ["h1"], [], .whatsNew),
            ("the gate closed: no news, but the snapshot's highlights still show",
             inputs(news: Self.news(["n1"]), gateOpen: false), ["h1"], [], .whatsNew),
            ("the gate closed after Got It: nothing", inputs(lastSeen: "26.11.0", news: Self.news(["n1"]), gateOpen: false), nil, [], nil),
            ("no file at all: news only", inputs(whatsNew: nil, news: Self.news(["n1"])), nil, ["n1"], .news),
            ("a dismissed item stays hidden", inputs(news: Self.news(["n1", "n2"]), dismissed: ["n1"]), ["h1"], ["n2"], .whatsNew),
            ("a repeated id shows once, the first", inputs(news: Self.news(["n1", "n2", "n1"])), ["h1"], ["n1", "n2"], .whatsNew),
            ("highlights for another platform only: none", inputs(whatsNew: Self.whatsNew(platforms: #"["mac"]"#)), nil, [], nil),
            ("the Mac sees its own", inputs(whatsNew: Self.whatsNew(platforms: #"["mac"]"#), platform: .mac), ["h1"], [], .whatsNew),
        ]
        for row in rows {
            let state = WhatsNewCardState.resolve(row.inputs)
            XCTAssertEqual(state.highlights?.highlights.map(\.id), row.highlights, row.why)
            XCTAssertEqual(state.news.map { String($0.id.dropFirst(Self.day.count)) }, row.news, row.why)
            XCTAssertEqual(state.isEmpty, row.title == nil, row.why)
            if let title = row.title { XCTAssertEqual(state.title, title, row.why) }
        }
    }

    func test_repeatedIDs_keepTheFirstItemsText() {
        let state = WhatsNewCardState.resolve(inputs(news: Self.news(["n1", "n1"], titles: ["First", "Second"])))
        XCTAssertEqual(state.news.map(\.title), ["First"])
    }

    /// The time news is judged by is read again on appearance, when the news changes, and when the scene becomes active, so an item
    /// that expired while Home stayed on screen in the background is gone when the listener comes back. Leaving `.active` reads
    /// nothing.
    func test_theClock_isReadAgain_onAppearance_newsChange_andActive() {
        let rows: [(event: WhatsNewCardState.ClockEvent, refreshes: Bool)] = [
            (.appeared, true), (.newsChanged, true), (.sceneBecameActive, true), (.sceneLeftActive, false),
        ]
        for row in rows {
            XCTAssertEqual(WhatsNewCardState.refreshesClock(on: row.event), row.refreshes, "\(row.event)")
        }
    }

    /// An item that expires while Home stays on screen: drawn at the clock read before, gone at the one read on `.active`.
    func test_anItemThatExpiredMeanwhile_isGone_atTheClockReadOnActive() {
        let feed = NewsFeed.decode(Data((#"{"version":"https://jsonfeed.org/version/1.1","items":[{"id":"2026-12-01-ends","#
            + #""url":"https://yourpods.app/news/","title":"T","content_text":"X","_yourpods":{"expires":"2026-12-06T13:00:00Z"}}]}"#).utf8))
        var input = inputs(news: feed)
        XCTAssertEqual(WhatsNewCardState.resolve(input).news.count, 1, "drawn at noon")
        XCTAssertTrue(WhatsNewCardState.refreshesClock(on: .sceneBecameActive))
        input.now = Self.now.addingTimeInterval(2 * 3600)
        XCTAssertTrue(WhatsNewCardState.resolve(input).news.isEmpty, "gone at the clock read on .active, two hours later")
    }

    /// The Open link comes only from the display types: an Ultra screen link only for an account with Ultra.
    func test_openLink_followsUltra() {
        let file = Self.whatsNew(link: "yourpods://screen?name=ultra")
        XCTAssertNil(WhatsNewCardState.resolve(inputs(whatsNew: file, ultra: false)).highlights?.highlights.first?.link)
        XCTAssertEqual(WhatsNewCardState.resolve(inputs(whatsNew: file, ultra: true)).highlights?.highlights.first?.link?.absoluteString,
                       "yourpods://screen?name=ultra")
    }
}

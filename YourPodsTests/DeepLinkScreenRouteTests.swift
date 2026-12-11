import XCTest
@testable import YourPods

/// The `yourpods://screen?name=<id>` route: a fixed allow-list of screens a What's New or News link
/// may open. An unknown name parses to nothing, so the app does nothing (never the failure alert); Ultra opens only for an account
/// with Ultra, because its page draws nothing for anyone else.
final class DeepLinkScreenRouteTests: XCTestCase {

    private let tabBar: [TabDestination] = [.home, .library, .upNext, .addPodcasts, .settings]

    private func router(ultraEnabled: Bool) -> DeepLinkRouter {
        DeepLinkRouter(resolver: FakeFeedResolver(episodes: [], podcast: nil),
                       isEpisodeKnown: { _ in false }, isPodcastKnown: { _ in false },
                       isUltraEnabled: { ultraEnabled })
    }

    // MARK: - Parsing

    func test_parse_screenLinks() {
        let table: [(url: String, expected: SharedLink?)] = [
            ("yourpods://screen?name=downloads", .screen(.downloads)),
            ("yourpods://screen?name=ultra", .screen(.ultra)),
            // A screen link needs no feed, and a feed on one changes nothing.
            ("yourpods://screen?name=downloads&feed=https%3A%2F%2Ff%2Fshow.xml", .screen(.downloads)),
            // Not on the allow-list (home layout and auto-hide are not wired), or not a name at all.
            ("yourpods://screen?name=homeLayout", nil),
            ("yourpods://screen?name=autoHide", nil),
            ("yourpods://screen?name=nope", nil),
            ("yourpods://screen?name=Downloads", nil),
            ("yourpods://screen?name=", nil),
            ("yourpods://screen", nil),
            ("yourpods://screen?feed=https%3A%2F%2Ff%2Fshow.xml", nil),
            // Not our scheme.
            ("https://yourpods.app/screen?name=downloads", nil),
        ]
        for row in table {
            guard let url = URL(string: row.url) else { return XCTFail("fixture is not a URL: \(row.url)") }
            XCTAssertEqual(DeepLinkParser.parse(url), row.expected, row.url)
        }
    }

    // MARK: - Routing

    func test_router_screenOutcomes() async {
        let table: [(why: String, screen: DeepLinkScreen, ultraEnabled: Bool, expected: DeepLinkOutcome)] = [
            ("downloads, no Ultra", .downloads, false, .screen(.downloads)),
            ("downloads, Ultra", .downloads, true, .screen(.downloads)),
            ("Ultra with Ultra", .ultra, true, .screen(.ultra)),
            ("Ultra without Ultra: its page would be empty, so nothing opens", .ultra, false, .ignored),
        ]
        for row in table {
            let outcome = await router(ultraEnabled: row.ultraEnabled).resolve(.screen(row.screen))
            XCTAssertEqual(outcome, row.expected, row.why)
        }
    }

    /// A router built without the Ultra predicate (the free example card's) never opens Ultra.
    func test_router_withoutUltraPredicate_ignoresUltra() async {
        let plain = DeepLinkRouter(resolver: FakeFeedResolver(episodes: [], podcast: nil),
                                   isEpisodeKnown: { _ in false }, isPodcastKnown: { _ in false })
        let outcome = await plain.resolve(.screen(.ultra))
        XCTAssertEqual(outcome, .ignored)
    }

    // MARK: - Where the Ultra answer comes from

    /// A `NavigationState` nobody wired (a test, a preview, a scene ContentView never drew in) never opens Ultra.
    @MainActor
    func test_navigationState_reportsNoUltra_untilWired() {
        let nav = NavigationState(startPage: "home", visible: tabBar)
        XCTAssertFalse(nav.isUltraEnabled())
        nav.isUltraEnabled = { true }
        XCTAssertTrue(nav.isUltraEnabled(), "control: the wired answer is the one read")
    }

    /// The app root never names the store for this: `.onOpenURL` asks `NavigationState.isUltraEnabled`, which `ContentView` wires
    /// from the optional `@Environment(\.ultraStore)` key (`UltraDarkGuardTests`).
    func test_onOpenURL_asksNavigationState_andContentViewWiresItFromTheOptionalKey() throws {
        let root = SourceScanning.repoRoot()
        let app = String(SourceScanning.masked(try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"),
                                                          encoding: .utf8))).filter { !$0.isWhitespace }
        XCTAssertTrue(app.contains("lethasUltra=navigationState.isUltraEnabled()"), ".onOpenURL reads the wired answer")
        XCTAssertTrue(app.contains("router.isUltraEnabled={hasUltra}"), "and hands it to the router")
        let content = String(SourceScanning.masked(try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/ContentView.swift"),
                                                              encoding: .utf8))).filter { !$0.isWhitespace }
        XCTAssertTrue(content.contains("navigationState.isUltraEnabled={[ultraStore]inultraStore?.isEnabled??false}"),
                      "ContentView wires the answer from the optional key")
    }

    // MARK: - Presenting

    @MainActor
    func test_applyScreen_opensItsDestination() {
        let table: [(why: String, screen: DeepLinkScreen, visible: [TabDestination], tab: TabDestination, modal: TabDestination?)] = [
            ("downloads hidden from the tab bar opens in a sheet", .downloads, tabBar, .home, .downloads),
            ("downloads in the tab bar selects its tab", .downloads, tabBar + [.downloads], .downloads, nil),
            ("Ultra hidden from the tab bar opens in a sheet", .ultra, tabBar, .home, .ultra),
            ("Ultra in the tab bar selects its tab", .ultra, tabBar + [.ultra], .ultra, nil),
        ]
        for row in table {
            let nav = NavigationState(startPage: "home", visible: row.visible)
            nav.apply(.screen(row.screen))
            XCTAssertEqual(nav.selectedTab, row.tab, row.why)
            XCTAssertEqual(nav.modalDestination, row.modal, row.why)
            XCTAssertFalse(nav.deepLinkFailed, row.why)
        }
    }

    @MainActor
    func test_applyIgnored_changesNothing_andRaisesNoAlert() {
        let nav = NavigationState(startPage: "home", visible: tabBar)
        nav.apply(.ignored)
        XCTAssertEqual(nav.selectedTab, .home)
        XCTAssertNil(nav.modalDestination)
        XCTAssertFalse(nav.deepLinkFailed)
        XCTAssertNil(nav.pendingSharedEpisode); XCTAssertNil(nav.pendingSharedPodcast)
        XCTAssertNil(nav.deepLinkEpisode); XCTAssertNil(nav.knownPodcastFeedToOpen)
    }

    // MARK: - One allow-list

    /// Every allow-listed name parses, passes the link policy, routes (for an account with Ultra), and reaches a screen. A name added
    /// to the list without wiring fails here.
    func test_everyAllowListedScreen_parsesPassesThePolicyAndOpens() async {
        XCTAssertEqual(Set(DeepLinkScreen.allCases.map(\.rawValue)), ["downloads", "ultra"])
        for screen in DeepLinkScreen.allCases {
            guard let url = URL(string: "yourpods://screen?name=\(screen.rawValue)") else { return XCTFail(screen.rawValue) }
            XCTAssertEqual(DeepLinkParser.parse(url), .screen(screen), screen.rawValue)
            XCTAssertTrue(AnnouncementLinkPolicy.allows(url), screen.rawValue)
            let outcome = await router(ultraEnabled: true).resolve(.screen(screen))
            XCTAssertEqual(outcome, .screen(screen), screen.rawValue)
            let opened = await MainActor.run { [tabBar] () -> TabDestination? in
                let nav = NavigationState(startPage: "home", visible: tabBar)
                nav.apply(outcome)
                return nav.modalDestination
            }
            XCTAssertNotNil(opened, "\(screen.rawValue) opened nothing")
        }
    }
}

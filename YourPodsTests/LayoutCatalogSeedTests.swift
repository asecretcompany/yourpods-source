import XCTest
@testable import YourPods

/// The seeds reproduce today's app exactly and are shared byte-for-byte with
/// web, which render-skips what it cannot draw. Hidden entries are asserted
/// too: nothing visible would reveal a mismatch in their ordering, so a fixture
/// that checked only the rendered prefix would pass while the invariant it
/// exists to protect was broken.
final class LayoutCatalogSeedTests: XCTestCase {

    // MARK: - homeSections: the complete array

    /// Byte-identical on both platforms, visibility included. iOS draws
    /// positions 2, 4, 5; web draws 1-5. The three hidden filters are pinned in
    /// this exact order — otherwise "byte-identical" silently degrades to
    /// "same-ordered where it shows", and surfaces months later as a spurious diff.
    func test_homeSectionsSeed_isTheAgreedArray() {
        XCTAssertEqual(LayoutCatalog.homeSections, [
            LayoutItem("upNext", visible: true),
            LayoutItem("recentlyUpdated", visible: true),
            LayoutItem("allEpisodes", visible: true),
            LayoutItem("nowPlaying", visible: true),
            LayoutItem("quickActions", visible: true),
            LayoutItem("filter", visible: false, param: "inProgress"),
            LayoutItem("filter", visible: false, param: "unplayed"),
            LayoutItem("filter", visible: false, param: "downloaded"),
            // Appended at the tail so every index above stays byte-stable.
            // Agreed with web at index 8, hidden by default.
            LayoutItem("filter", visible: false, param: "favorites"),
            // Tail append at index 9: visible, drawn only for an Ultra account.
            LayoutItem("ultraAllowance", visible: true)
        ])
    }

    /// The server's hand-written seeds (`fixtures/layout-seeds.json`, vendored from the server): the iOS seed is its `ios`
    /// column, in its order, hidden entries included. iOS used to assert only a hand-typed array, so a server-side change went unseen.
    func test_seeds_equalTheServersLayoutSeedsFixture_includingHiddenEntries() throws {
        let fixture = try ServerFixtures.object("layout-seeds")
        for (key, seed) in [("homeSections", LayoutCatalog.homeSections), ("navItems", LayoutCatalog.navItems)] {
            let rows = try XCTUnwrap(fixture[key] as? [[String: Any]], "layout-seeds.json has no \(key)")
            XCTAssertFalse(rows.isEmpty, "\(key): the fixture has been emptied")
            let expected = try rows.map { row in
                LayoutItem(try XCTUnwrap(row["type"] as? String), visible: try XCTUnwrap(row["ios"] as? Bool),
                           param: try XCTUnwrap(row["param"] as? String))
            }
            XCTAssertEqual(seed, expected, "\(key): the iOS seed is the fixture's ios column, in its order")
        }
    }

    /// The migration promise: an upgrading user's Home is Recently Updated →
    /// Now Playing → Quick Actions, in that order, with nothing new enabled.
    ///
    /// Through the resolver, because `HomeSectionType.renderable` alone knows nothing of the account: it would draw the Ultra allowance
    /// section for everyone (drawn only for an Ultra account).
    func test_homeSectionsSeed_rendersTodaysHomeOnIOS() {
        XCTAssertEqual(HomeSectionResolver.sections(from: LayoutCatalog.homeSections, context: NavLayout.RenderContext(ultra: false)).map(\.type),
                       ["recentlyUpdated", "nowPlaying", "quickActions"])
        XCTAssertEqual(HomeSectionResolver.sections(from: LayoutCatalog.homeSections, context: NavLayout.RenderContext(ultra: true)).map(\.type),
                       ["recentlyUpdated", "nowPlaying", "quickActions", "ultraAllowance"])
    }

    // MARK: - navItems: the complete array

    func test_navItemsSeed_isTheAgreedArray() {
        XCTAssertEqual(LayoutCatalog.navItems, [
            LayoutItem("home", visible: true),
            LayoutItem("library", visible: true),
            LayoutItem("upNext", visible: true),
            LayoutItem("playlists", visible: true),
            LayoutItem("addPodcasts", visible: true),
            LayoutItem("notes", visible: false),
            LayoutItem("stats", visible: true),
            LayoutItem("downloads", visible: false),
            LayoutItem("settings", visible: true),
            LayoutItem("history", visible: false),
            LayoutItem("player", visible: false),
            // Tail append, agreed with web at index 11, hidden by default —
            // the iPhone bar already holds its five, so a visible sixth would
            // land in the overflow bucket and appear nowhere.
            LayoutItem("favorites", visible: false),
            // Tail append at index 12: seeded
            // VISIBLE, as web seeds it. `visible` is user intent only, so a hidden
            // seed would put `ultra: false` in the array a first layout edit pushes
            // and hide the entry on web for an Ultra account.
            LayoutItem("ultra", visible: true),
            // Tail append at index 13, seeded VISIBLE as web
            // seeds it, for the reason `ultra` is: `visible` is user intent only. Unlike `ultra`
            // it is drawn for every account. It is the sixth drawable entry, so on iPhone it is
            // reached through Home's touch-and-hold All Screens list, and on Mac it is in the sidebar.
            LayoutItem("lists", visible: true)
        ])
    }

    /// Through the same gate the app uses, with the flag off and the iPhone cap. A direct `.visible`
    /// filter over the seed would now yield seven: `ultra` is seeded visible but not drawn for an
    /// account without it, and `lists` is drawn for everyone but past the five a compact bar holds.
    func test_navItemsSeed_rendersTodaysFiveTabsOnIOS() {
        let drawn = NavLayout.visibleTabs(from: LayoutCatalog.navItems, capped: NavLayout.phoneCap,
                                          context: NavLayout.RenderContext(ultra: false))
        XCTAssertEqual(drawn, [.home, .library, .upNext, .addPodcasts, .settings])
    }

    // MARK: - quickActions: the complete array

    /// The complete Quick Actions seed, hidden entries included. Asserting only
    /// the visible prefix would pass while a reorder or rename of the nine
    /// hidden cases went unnoticed — and their order is what the editor lists.
    func test_quickActionsSeed_isTheAgreedArray() {
        XCTAssertEqual(LayoutCatalog.quickActions, [
            LayoutItem("refreshSync", visible: true),
            LayoutItem("addPodcast", visible: true),
            LayoutItem("search", visible: false),
            LayoutItem("importOPML", visible: false),
            LayoutItem("resume", visible: false),
            LayoutItem("sleepTimer", visible: false),
            LayoutItem("shuffleUpNext", visible: false),
            LayoutItem("notes", visible: false),
            LayoutItem("downloads", visible: false),
            LayoutItem("history", visible: false),
            LayoutItem("listeningStats", visible: false)
        ])
    }

    /// Pass-through entries seed at the value that is correct WHERE THEY RENDER,
    /// never at false merely because iOS cannot draw them. Seeding them hidden
    /// would encode a capability limit into `visible` — and the first propagated
    /// edit would delete four destinations from the user's web sidebar.
    func test_passThroughEntries_seedAtWebsValues_notHidden() {
        for type in ["playlists", "stats"] {
            XCTAssertEqual(LayoutCatalog.navItems.first { $0.type == type }?.visible, true,
                           "\(type) is invisible on iOS either way; hiding it costs web four destinations")
            XCTAssertNil(TabDestination(rawValue: type), "\(type) must NOT be iOS-renderable")
        }
        XCTAssertEqual(LayoutCatalog.homeSections.first { $0.type == "allEpisodes" }?.visible, true)
        XCTAssertEqual(LayoutCatalog.homeSections.first { $0.type == "upNext" }?.visible, true)
    }

    // MARK: - Structural invariants

    func test_seeds_containNoDuplicateEntries() {
        for (name, seed) in [("homeSections", LayoutCatalog.homeSections), ("navItems", LayoutCatalog.navItems)] {
            XCTAssertEqual(Set(seed.map(\.id)).count, seed.count, "\(name) has a duplicate entry")
        }
    }

    /// `settings` is pinned, so a seed that shipped it hidden would be a
    /// contradiction the reconciler would silently paper over.
    func test_settingsSeedsVisible() {
        XCTAssertEqual(LayoutCatalog.navItems.first { $0.type == TabDestination.settings.rawValue }?.visible, true)
    }

    /// Every iOS-renderable type must appear in its seed, or the user can never
    /// enable it — the editor lists what the array holds.
    func test_everyRenderableTabAppearsInTheNavSeed() {
        for destination in TabDestination.allCases {
            XCTAssertTrue(LayoutCatalog.navItems.contains { $0.type == destination.rawValue },
                          "\(destination.rawValue) is renderable but absent from the seed")
        }
    }

    func test_everyRenderableHomeSectionAppearsInTheHomeSeed() {
        // `group` is exempt — dynamic, created only by user action.
        for type in HomeSectionType.allCases where type != .group {
            XCTAssertTrue(LayoutCatalog.homeSections.contains { $0.type == type.rawValue },
                          "\(type.rawValue) is renderable but absent from the seed")
        }
    }

    // MARK: - Codec round-trip

    func test_seed_roundTripsThroughJSON() throws {
        let data = try JSONEncoder().encode(LayoutCatalog.homeSections)
        XCTAssertEqual(try JSONDecoder().decode([LayoutItem].self, from: data), LayoutCatalog.homeSections)
    }

    /// The wire shape is exactly three keys. A renamed or extra key is a break.
    func test_layoutItem_encodesExactlyTypeVisibleParam() throws {
        let data = try JSONEncoder().encode(LayoutItem("filter", visible: false, param: "unplayed"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["type", "visible", "param"])
        XCTAssertEqual(json["type"] as? String, "filter")
        XCTAssertEqual(json["visible"] as? Bool, false)
        XCTAssertEqual(json["param"] as? String, "unplayed")
    }

    /// `param` is non-optional with "" for none: both clients diff these arrays
    /// structurally, and an optional key makes deep equality fiddly on each side.
    func test_param_isAlwaysPresent_neverOmitted() throws {
        let data = try JSONEncoder().encode(LayoutItem("home", visible: true))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["param"] as? String, "")
    }

    // MARK: - Renderability

    func test_filterSection_isRenderableOnlyForTheThreeKnownParams() {
        for param in ["downloaded", "unplayed", "inProgress"] {
            XCTAssertEqual(HomeSectionType.renderable(LayoutItem("filter", visible: true, param: param)), .filter,
                           "filter/\(param) must render")
        }
        XCTAssertNil(HomeSectionType.renderable(LayoutItem("filter", visible: true, param: "starred")),
                     "an unrecognized param must render-skip, not crash or fall through to a default filter")
        XCTAssertNil(HomeSectionType.renderable(LayoutItem("filter", visible: true, param: "")))
    }

    func test_groupSection_isRenderableWithAnyNonEmptyParam() {
        XCTAssertEqual(HomeSectionType.renderable(LayoutItem("group", visible: true, param: "some-uuid")), .group)
        XCTAssertNil(HomeSectionType.renderable(LayoutItem("group", visible: true, param: "")),
                     "a group section with no UUID has nothing to render")
    }

    func test_foreignHomeTypes_areNotRenderable() {
        for type in ["upNext", "allEpisodes", "somethingNew"] {
            XCTAssertNil(HomeSectionType.renderable(LayoutItem(type, visible: true)))
        }
    }

    func test_libraryFilterMapping_coversTheThreeParams() {
        XCTAssertEqual(HomeSectionType.libraryFilter(forParam: "downloaded"), .downloaded)
        XCTAssertEqual(HomeSectionType.libraryFilter(forParam: "unplayed"), .unplayed)
        XCTAssertEqual(HomeSectionType.libraryFilter(forParam: "inProgress"), .inProgress)
        XCTAssertNil(HomeSectionType.libraryFilter(forParam: "Downloaded"),
                     "the wire spelling is camelCase; LibraryFilter's own raw values are display-cased and must not leak")
        XCTAssertNil(HomeSectionType.libraryFilter(forParam: "groups"))
        XCTAssertNil(HomeSectionType.libraryFilter(forParam: "all"))
    }

    /// `param(for:)` and `libraryFilter(forParam:)` must round-trip. Testing
    /// only one direction lets the two spellings drift apart silently.
    func test_filterParam_roundTrips() throws {
        for f in [LibraryView.LibraryFilter.downloaded, .unplayed, .inProgress] {
            let param = try XCTUnwrap(HomeSectionType.param(for: f))
            XCTAssertEqual(HomeSectionType.libraryFilter(forParam: param), f)
        }
        XCTAssertNil(HomeSectionType.param(for: .all))
        XCTAssertNil(HomeSectionType.param(for: .groups))
    }
}

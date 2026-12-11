import XCTest
@testable import YourPods

/// Tab identity used to be a positional `Int` matched to `.tag(0…4)`. The moment
/// tabs can be hidden or reordered, a positional integer points at the wrong
/// screen — silently, with no crash and no warning. These tests pin the enum's
/// raw values, which double as the `type` strings in the synced `navItems` array.
final class TabDestinationTests: XCTestCase {

    // MARK: - Raw values are wire values

    /// These strings ship to the server and to web. Changing one is a wire break,
    /// not a rename.
    func test_rawValues_areStableWireStrings() {
        XCTAssertEqual(TabDestination.home.rawValue, "home")
        XCTAssertEqual(TabDestination.library.rawValue, "library")
        XCTAssertEqual(TabDestination.upNext.rawValue, "upNext")
        XCTAssertEqual(TabDestination.addPodcasts.rawValue, "addPodcasts")
        XCTAssertEqual(TabDestination.settings.rawValue, "settings")
        XCTAssertEqual(TabDestination.notes.rawValue, "notes")
        XCTAssertEqual(TabDestination.downloads.rawValue, "downloads")
        XCTAssertEqual(TabDestination.history.rawValue, "history")
        XCTAssertEqual(TabDestination.player.rawValue, "player")
        // Through `init(rawValue:)` rather than `.ultra.rawValue`: the wire string
        // `ultra` must decode to a destination.
        XCTAssertEqual(TabDestination(rawValue: "ultra")?.rawValue, "ultra")
        // `lists`, never `playlists`: that is the retired add-on's web-only entry, which iOS must keep decoding to nothing.
        XCTAssertEqual(TabDestination(rawValue: "lists")?.rawValue, "lists")
        XCTAssertNil(TabDestination(rawValue: "playlists"))
    }

    func test_allCases_containsExactlyTheTwelveDestinations() {
        XCTAssertEqual(TabDestination.allCases.count, 12)
    }

    func test_lists_hasItsTitleIconAndStackRule() throws {
        let lists = try XCTUnwrap(TabDestination(rawValue: "lists"), "the lists case must exist")
        XCTAssertEqual(lists.systemImage, "music.note.list")
        XCTAssertTrue(lists.needsNavigationStack,
                      "SavedListsView owns no NavigationStack, so both presenters must supply one")
        XCTAssertEqual(String(localized: lists.title), "Playlists")
    }

    func test_ultra_hasItsTitleIconAndStackRule() throws {
        let ultra = try XCTUnwrap(TabDestination(rawValue: "ultra"), "the ultra case must exist")
        XCTAssertEqual(ultra.systemImage, "sparkles")
        XCTAssertTrue(ultra.needsNavigationStack,
                      "UltraPageView owns no NavigationStack, so both presenters must supply one")
        XCTAssertEqual(String(localized: ultra.title), "Ultra")
    }

    func test_id_isRawValue() {
        for destination in TabDestination.allCases {
            XCTAssertEqual(destination.id, destination.rawValue)
        }
    }

    // MARK: - Start page mapping

    /// `defaultStartPage` keeps its own local vocabulary (`home`/`library`/`upnext`)
    /// and its existing wire translation, which already syncs. Only the mapping
    /// into a destination is new — note `upnext` is lowercase here and `upNext`
    /// on the wire.
    func test_forStartPage_mapsTheThreeStoredValues() {
        XCTAssertEqual(TabDestination.forStartPage("home"), .home)
        XCTAssertEqual(TabDestination.forStartPage("library"), .library)
        XCTAssertEqual(TabDestination.forStartPage("upnext"), .upNext)
    }

    func test_forStartPage_fallsBackToHome_whenUnrecognized() {
        XCTAssertEqual(TabDestination.forStartPage("nonsense"), .home)
        XCTAssertEqual(TabDestination.forStartPage(""), .home)
    }

    // MARK: - Hidden start page

    func test_resolvedStartTab_usesTheStartPage_whenItIsVisible() {
        let visible: [TabDestination] = [.home, .library, .upNext, .addPodcasts, .settings]
        XCTAssertEqual(TabDestination.resolvedStartTab(startPage: "library", visible: visible), .library)
    }

    /// EDGE: the saved start page has been hidden by the user. Falling back to
    /// the first visible tab is what keeps launch from landing on a blank tag.
    func test_resolvedStartTab_fallsBackToFirstVisible_whenStartPageHidden() {
        let visible: [TabDestination] = [.upNext, .addPodcasts, .settings]
        XCTAssertEqual(TabDestination.resolvedStartTab(startPage: "library", visible: visible), .upNext)
    }

    /// EDGE: nothing visible at all should be unreachable (settings is pinned),
    /// but the function must still return something rather than trap.
    func test_resolvedStartTab_returnsSettings_whenNothingIsVisible() {
        XCTAssertEqual(TabDestination.resolvedStartTab(startPage: "home", visible: []), .settings)
    }
}

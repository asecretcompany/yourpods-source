import XCTest
@testable import YourPods

/// Where an import sends the user: Library after Add, Search from Can't Add.
final class ImportNavigationTests: XCTestCase {
    func test_switchToLibrary_selectsTheLibraryTab() {
        let nav = NavigationState()
        nav.selectedTab = .home
        nav.switchToLibrary()
        XCTAssertEqual(nav.selectedTab, .library)
    }

    func test_searchForPodcast_leavesTheNameForSearch_andOpensIt() {
        let nav = NavigationState()
        nav.selectedTab = .library
        nav.searchForPodcast(named: "Hard Fork")
        XCTAssertEqual(nav.searchQueryToApply, "Hard Fork")
        XCTAssertEqual(nav.selectedTab, .addPodcasts)
    }

    /// P18: an Apple show with no name opens Search empty rather than searching for a number. Search keeps its
    /// field and results between visits, so "empty" is a query of `""` that clears them, and it replaces a stale
    /// pending query rather than leaving it to be applied.
    func test_searchForPodcast_withNoName_opensSearchWithAnEmptyQuery() {
        let nav = NavigationState()
        nav.searchQueryToApply = "old"
        nav.searchForPodcast(named: nil)
        XCTAssertEqual(nav.searchQueryToApply, "")
        XCTAssertEqual(nav.selectedTab, .addPodcasts)
    }

    func test_searchForPodcast_whenTheTabIsHidden_presentsSearch() {
        let nav = NavigationState()
        nav.visibleDestinations = [.home, .library, .settings]
        nav.searchForPodcast(named: "Hard Fork")
        XCTAssertEqual(nav.modalDestination, .addPodcasts)
    }
}

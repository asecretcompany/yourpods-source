import XCTest
@testable import YourPods

/// What the Home loop actually draws, given a layout. The resolver is pure so
/// this needs no view hierarchy.
final class HomeSectionDispatchTests: XCTestCase {

    // MARK: - Render-skip

    func test_sections_dropsHiddenEntries() {
        let layout = [
            LayoutItem("recentlyUpdated", visible: true),
            LayoutItem("nowPlaying", visible: false),
            LayoutItem("quickActions", visible: true)
        ]
        XCTAssertEqual(HomeSectionResolver.sections(from: layout, context: NavLayout.RenderContext(ultra: false)).map(\.type),
                       ["recentlyUpdated", "quickActions"])
    }

    /// Foreign types are stored and ordered but never drawn. This is the whole
    /// mechanism that lets one seed array serve both platforms.
    func test_sections_dropsForeignTypesEvenWhenVisible() {
        let layout = [
            LayoutItem("upNext", visible: true),        // web's Home queue preview
            LayoutItem("recentlyUpdated", visible: true),
            LayoutItem("allEpisodes", visible: true),   // web only
            LayoutItem("sponsorBanner", visible: true)  // some future client
        ]
        XCTAssertEqual(HomeSectionResolver.sections(from: layout, context: NavLayout.RenderContext(ultra: false)).map(\.type), ["recentlyUpdated"])
    }

    func test_sections_dropsAFilterWithAnUnrecognizedParam() {
        let layout = [LayoutItem("filter", visible: true, param: "starred")]
        XCTAssertTrue(HomeSectionResolver.sections(from: layout, context: NavLayout.RenderContext(ultra: false)).isEmpty)
    }

    /// The order the user chose is the order drawn.
    func test_sections_preserveLayoutOrder() {
        let layout = [
            LayoutItem("quickActions", visible: true),
            LayoutItem("recentlyUpdated", visible: true),
            LayoutItem("nowPlaying", visible: true)
        ]
        XCTAssertEqual(HomeSectionResolver.sections(from: layout, context: NavLayout.RenderContext(ultra: false)).map(\.type),
                       ["quickActions", "recentlyUpdated", "nowPlaying"])
    }

    /// The seed draws today's Home, in today's order. The migration promise,
    /// asserted through the code path that actually renders it.
    func test_sections_ofTheSeed_areTodaysThreeSections() {
        XCTAssertEqual(HomeSectionResolver.sections(from: LayoutCatalog.homeSections, context: NavLayout.RenderContext(ultra: false)).map(\.type),
                       ["recentlyUpdated", "nowPlaying", "quickActions"])
    }

    // MARK: - Titles and sources

    func test_filterSection_resolvesToItsFilterAndLocalizedTitle() {
        let resolved = HomeSectionResolver.sourceAndTitle(
            for: LayoutItem("filter", visible: true, param: "downloaded"), groupNames: [:])
        XCTAssertEqual(resolved?.0, .filter(.downloaded))
        XCTAssertEqual(resolved?.1, LibraryView.LibraryFilter.downloaded.displayName,
                       "the section title must reuse the Library's own localized filter name")
    }

    func test_groupSection_resolvesToItsGroupAndTheGroupsName() {
        let resolved = HomeSectionResolver.sourceAndTitle(
            for: LayoutItem("group", visible: true, param: "g1"), groupNames: ["g1": "Morning Shows"])
        XCTAssertEqual(resolved?.0, .group(id: "g1"))
        XCTAssertEqual(resolved?.1, "Morning Shows")
    }

    /// An unresolved group UUID renders NOTHING — not an empty state with a
    /// blank heading. Distinct from a resolved-but-empty group, which does get
    /// the one-line empty state.
    func test_groupSection_withAnUnresolvedUUID_rendersNothing() {
        XCTAssertNil(HomeSectionResolver.sourceAndTitle(
            for: LayoutItem("group", visible: true, param: "gone"), groupNames: [:]))
    }

    func test_nonEpisodeSections_haveNoSourceAndTitle() {
        for type in ["recentlyUpdated", "nowPlaying", "quickActions"] {
            XCTAssertNil(HomeSectionResolver.sourceAndTitle(for: LayoutItem(type, visible: true), groupNames: [:]))
        }
    }

    // MARK: - EDGE

    func test_sections_ofAnEmptyLayout_areEmpty() {
        XCTAssertTrue(HomeSectionResolver.sections(from: [], context: NavLayout.RenderContext(ultra: false)).isEmpty)
    }

    /// Every section is individually hideable, so an empty Home is reachable and
    /// must not crash. The pinned banners still render.
    func test_sections_ofAnAllHiddenLayout_areEmpty() {
        let hidden = LayoutCatalog.homeSections.map { LayoutItem($0.type, visible: false, param: $0.param) }
        XCTAssertTrue(HomeSectionResolver.sections(from: hidden, context: NavLayout.RenderContext(ultra: false)).isEmpty)
    }
}

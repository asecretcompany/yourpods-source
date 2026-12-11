import XCTest
@testable import YourPods

/// Nothing used to reconcile `selectedTab` against the tabs actually rendered.
/// A `selectedTab` naming a destination with no matching `.tag` was reachable
/// both at cold launch (a hidden `defaultStartPage`) and mid-session (a layout
/// edit that hides the currently-selected tab). A simulator run
/// observed this directly — with `home` hidden, the app landed on Library —
/// and that was SwiftUI silently falling back to the first rendered tab, not
/// an app safeguard. This file pins the two places that now do the
/// reconciling on purpose: `NavigationState.init(startPage:visible:)` at cold
/// launch, and `NavigationState.publish(visibleDestinations:)` live.
final class NavigationStateReconciliationTests: XCTestCase {

    // MARK: - Cold launch: init(startPage:visible:)

    @MainActor
    func test_init_opensOnTheStartPage_whenItIsVisible() {
        let visible: [TabDestination] = [.home, .library, .upNext, .addPodcasts, .settings]
        let nav = NavigationState(startPage: "library", visible: visible)
        XCTAssertEqual(nav.selectedTab, .library)
    }

    /// EDGE: the saved start page has since been hidden. Falling back to the
    /// first visible tab is what keeps launch from selecting a tag no
    /// `TabView` child carries.
    @MainActor
    func test_init_fallsBackToFirstVisible_whenTheStartPageIsHidden() {
        let visible: [TabDestination] = [.upNext, .addPodcasts, .settings]
        let nav = NavigationState(startPage: "library", visible: visible)
        XCTAssertEqual(nav.selectedTab, .upNext)
    }

    @MainActor
    func test_init_seedsVisibleDestinations_soGoToDoesNotTreatEarlyNavigationAsUnknown() {
        let visible: [TabDestination] = [.home, .settings]
        let nav = NavigationState(startPage: "home", visible: visible)
        XCTAssertEqual(nav.visibleDestinations, visible)
    }

    /// Regression test for the specific hazard `init(startPage:visible:)` was
    /// written to avoid: calling `TabDestination.resolvedStartTab` with an
    /// *empty* `visible` (rather than the real one) returns `.settings`
    /// unconditionally — see
    /// `TabDestinationTests.test_resolvedStartTab_returnsSettings_whenNothingIsVisible`.
    /// The plain, no-argument `init()` — used at every other call site in this
    /// test target — must keep opening on the ordinary start page instead of
    /// being rewired to funnel through that empty-visible path.
    @MainActor
    func test_defaultInit_stillOpensOnAnOrdinaryStartPage_notSettings() {
        let key = "defaultStartPage"
        let previous = UserDefaults.standard.string(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        UserDefaults.standard.removeObject(forKey: key) // → "home" default

        XCTAssertEqual(NavigationState().selectedTab, .home,
                       "the no-argument init must not route through resolvedStartTab with an empty " +
                       "visible set — that would open every cold launch on Settings")
    }

    // MARK: - Live: publish(visibleDestinations:)

    @MainActor
    func test_publish_leavesSelectedTab_whenItIsStillRendered() {
        let nav = NavigationState()
        nav.selectedTab = .home
        nav.publish(visibleDestinations: [.home, .library, .settings])
        XCTAssertEqual(nav.selectedTab, .home)
    }

    /// The scenario a code review flagged: the user hides the tab they're
    /// currently on. Nothing SwiftUI does here is a rule the app can rely on —
    /// this is the actual fix.
    @MainActor
    /// The move still happens — it just no longer happens in the same commit.
    /// `publish` records the decision and `applyPendingSelection()` applies it
    /// on a later update pass, which is the 26.9 crash fix; the two-step
    /// contract itself is pinned by `NavigationStateDeferredSelectionTests`.
    func test_publish_movesSelectedTab_whenTheLayoutHidesIt() {
        let nav = NavigationState()
        nav.selectedTab = .library
        nav.publish(visibleDestinations: [.home, .settings])
        nav.applyPendingSelection()
        XCTAssertEqual(nav.selectedTab, .home, "moves to the first tab still rendered")
    }

    @MainActor
    func test_publish_alwaysUpdatesVisibleDestinations() {
        let nav = NavigationState()
        nav.selectedTab = .home
        nav.publish(visibleDestinations: [.home, .library])
        XCTAssertEqual(nav.visibleDestinations, [.home, .library])
    }

    /// EDGE: an empty publish (not yet known, or a call site that never
    /// resolved a real set) must not be read as "nothing is visible" — the
    /// same reading `NavigationRoute.route(to:visible:)` gives an empty
    /// `visible`. Moving `selectedTab` here would fight the modal-routing rule
    /// instead of matching it.
    @MainActor
    func test_publish_doesNotMoveSelectedTab_whenTheNewSetIsEmpty() {
        let nav = NavigationState()
        nav.selectedTab = .library
        nav.publish(visibleDestinations: [])
        XCTAssertEqual(nav.selectedTab, .library)
        XCTAssertEqual(nav.visibleDestinations, [], "the property itself still reflects what was published")
    }

    // MARK: - The modal sheet vs. a layout edit

    /// The tab bar editor is the one place a hidden destination can become
    /// visible while its sheet is still up. Leaving the sheet there strands the
    /// user in a modal copy of a screen that now has its own tab, with no
    /// signal the world changed underneath them.
    @MainActor
    func test_publish_dismissesTheSheet_whenItsDestinationBecomesATabAgain() {
        let nav = NavigationState()
        nav.publish(visibleDestinations: [.home, .settings])
        nav.go(to: .downloads)
        XCTAssertEqual(nav.modalDestination, .downloads, "hidden destination presents modally")

        nav.publish(visibleDestinations: [.home, .downloads, .settings])

        XCTAssertNil(nav.modalDestination, "the sheet is redundant once the tab is back")

        // Deferred, not dropped: dismissing the sheet and switching tabs in one
        // commit is the 26.9 crash. The user still lands on the tab.
        nav.applyPendingSelection()
        XCTAssertEqual(nav.selectedTab, .downloads, "and the user lands where the sheet had them")
    }

    /// …but a destination that is still hidden keeps its sheet. Dismissing
    /// unconditionally on every publish would close the sheet the moment any
    /// unrelated layout edit landed.
    @MainActor
    func test_publish_leavesTheSheetUp_whenItsDestinationIsStillHidden() {
        let nav = NavigationState()
        nav.publish(visibleDestinations: [.home, .settings])
        nav.go(to: .downloads)

        nav.publish(visibleDestinations: [.home, .library, .settings])

        XCTAssertEqual(nav.modalDestination, .downloads)
    }

    /// EDGE: an empty publish is "not known yet", so it must not be read as
    /// "the destination is hidden" OR as "it is visible" — the sheet is
    /// untouched, matching how the same call leaves `selectedTab` alone.
    @MainActor
    func test_publish_leavesTheSheetUp_whenTheNewSetIsEmpty() {
        let nav = NavigationState()
        nav.publish(visibleDestinations: [.home, .settings])
        nav.go(to: .downloads)

        nav.publish(visibleDestinations: [])

        XCTAssertEqual(nav.modalDestination, .downloads)
    }

    // MARK: - goClosingModal(to:): a screen opened from inside the hidden-destination sheet

    /// Settings shown in the sheet (a hidden Settings tab) opens Ultra: with the Ultra tab visible the sheet closes and the tab is
    /// selected; with it hidden too, the sheet shows Ultra instead (it is not closed, then reopened).
    @MainActor
    func test_goClosingModal_closesTheSheetForAVisibleTab_andSwapsItForAHiddenOne() {
        let cases: [(visible: [TabDestination], selected: TabDestination, modal: TabDestination?)] = [
            ([.home, .ultra], .ultra, nil),
            ([.home], .home, .ultra),
        ]
        for c in cases {
            let nav = NavigationState(startPage: "home", visible: [.home])
            nav.publish(visibleDestinations: c.visible)
            nav.modalDestination = .settings
            nav.goClosingModal(to: .ultra)
            XCTAssertEqual(nav.selectedTab, c.selected, "\(c.visible)")
            XCTAssertEqual(nav.modalDestination, c.modal, "\(c.visible)")
        }
    }

    /// EDGE: with no sheet showing, it is `go(to:)` and nothing is presented.
    @MainActor
    func test_goClosingModal_withNoSheet_isGoTo() {
        let nav = NavigationState(startPage: "home", visible: [.home, .ultra])
        nav.goClosingModal(to: .ultra)
        XCTAssertEqual(nav.selectedTab, .ultra)
        XCTAssertNil(nav.modalDestination)
    }
}

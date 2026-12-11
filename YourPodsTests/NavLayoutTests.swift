import XCTest
@testable import YourPods

/// Tab bar render-time resolution. The iPhone cap lives here and nowhere else —
/// it is a presentation constraint applied on top of the array, never a write
/// back into it. If iOS wrote `visible: false` to satisfy its own cap, that item
/// would vanish on web and iPad too: a hide the user never asked for, on devices
/// with no such limit.
final class NavLayoutTests: XCTestCase {

    private func layout(_ pairs: [(String, Bool)]) -> [LayoutItem] {
        pairs.map { LayoutItem($0.0, visible: $0.1) }
    }

    /// The Ultra gate: every call states which user the list is for.
    private let off = NavLayout.RenderContext(ultra: false)
    private let on = NavLayout.RenderContext(ultra: true)

    // MARK: - The seed is today's tab bar

    func test_visibleTabs_ofTheSeed_areTodaysFiveTabs() {
        XCTAssertEqual(NavLayout.visibleTabs(from: LayoutCatalog.navItems, capped: NavLayout.phoneCap, context: off),
                       [.home, .library, .upNext, .addPodcasts, .settings])
    }

    /// An uncapped container (the iPad and Mac sidebar) has room for Playlists, which `lists` draws for every account.
    func test_visibleTabs_ofTheSeed_onIPad_areTodaysFivePlusPlaylists() {
        XCTAssertEqual(NavLayout.visibleTabs(from: LayoutCatalog.navItems, capped: nil, context: off),
                       [.home, .library, .upNext, .addPodcasts, .settings, .lists])
    }

    // MARK: - Cap arithmetic runs over renderable ∩ visible

    /// The invariant with no local failure mode. Counting the whole visible
    /// array is the obvious implementation and reads correctly — it just
    /// quietly spends an iPhone slot on something that draws nothing. This
    /// fixture deliberately contains a NON-RENDERABLE VISIBLE entry, because a
    /// fixture built only from iOS-renderable types cannot tell the two
    /// implementations apart.
    func test_cap_doesNotCountForeignVisibleEntries() {
        let stored = layout([
            ("home", true),
            ("playlists", true),      // web-only, visible, renders nothing here
            ("library", true),
            ("stats", true),          // web-only, visible, renders nothing here
            ("upNext", true),
            ("addPodcasts", true),
            ("notes", true),
            ("settings", true)
        ])
        let visible = NavLayout.visibleTabs(from: stored, capped: NavLayout.phoneCap, context: off)
        // Renderable-and-visible candidates are [home, library, upNext,
        // addPodcasts, notes, settings] — 6, not 8: the two web entries were
        // correctly excluded before the cap ever ran. That leaves exactly one
        // excess entry, and it is `settings` (last in stored order), so the
        // "Settings is never lost to the cap" rule swaps it into the last
        // slot in place of `notes`, matching
        // test_settings_isSwappedIntoTheLastSlot_whenItWouldFallOutside below.
        XCTAssertEqual(visible, [.home, .library, .upNext, .addPodcasts, .settings],
                       "the two web entries must not consume iPhone slots, and settings must not be lost to the cap")
        XCTAssertEqual(visible.count, 5)
    }

    func test_renderable_dropsForeignAndUnknownTypes() {
        let stored = layout([("home", true), ("playlists", true), ("fromTheFuture", true), ("library", true)])
        XCTAssertEqual(NavLayout.renderable(stored, context: off), [.home, .library])
    }

    func test_visibleTabs_dropsHiddenEntries() {
        let stored = layout([("home", true), ("library", false), ("upNext", true), ("settings", true)])
        XCTAssertEqual(NavLayout.visibleTabs(from: stored, capped: NavLayout.phoneCap, context: off), [.home, .upNext, .settings])
    }

    func test_visibleTabs_preserveLayoutOrder() {
        let stored = layout([("settings", true), ("upNext", true), ("home", true)])
        XCTAssertEqual(NavLayout.visibleTabs(from: stored, capped: NavLayout.phoneCap, context: off), [.settings, .upNext, .home])
    }

    func test_visibleTabs_filtersVisibilityBeforeDeduplicatingDestinationTags() {
        let stored = [LayoutItem("notes", visible: false, param: "hidden"),
                      LayoutItem("notes", visible: true, param: "visible"),
                      LayoutItem("settings", visible: true)]
        XCTAssertEqual(NavLayout.visibleTabs(from: stored, capped: nil, context: off), [.notes, .settings])
    }

    // MARK: - Dedupe by destination — see Correction 1

    /// `LayoutItem` identity is (type, param), so `settings#x` and `settings#`
    /// are two distinct stored entries that both resolve to `.settings`. Without
    /// dedupe, that renders two TabView children with the same tag — an
    /// ambiguous selection target that also burns two of the five iPhone slots.
    /// First wins, matching the reconciler's own duplicate rule.
    func test_renderable_collapsesTwoItemsThatResolveToTheSameDestination() {
        let stored = [
            LayoutItem("settings", visible: true, param: "x"),
            LayoutItem("settings", visible: true, param: "")
        ]
        let destinations = NavLayout.renderable(stored, context: off)
        XCTAssertEqual(destinations, [.settings])
    }

    // MARK: - Settings is never lost to the cap

    /// A layout synced in from iPad or web can push Settings past position five.
    /// It is swapped into the fifth slot rather than dropped — it is the only
    /// route back to the editor.
    func test_settings_isSwappedIntoTheLastSlot_whenItWouldFallOutside() {
        let stored = layout([
            ("home", true), ("library", true), ("upNext", true),
            ("addPodcasts", true), ("notes", true), ("downloads", true),
            ("settings", true)
        ])
        let visible = NavLayout.visibleTabs(from: stored, capped: NavLayout.phoneCap, context: off)
        XCTAssertEqual(visible.count, 5)
        XCTAssertEqual(visible.last, .settings)
        XCTAssertEqual(visible, [.home, .library, .upNext, .addPodcasts, .settings])
    }

    func test_settings_isNotMoved_whenItAlreadyFits() {
        let stored = layout([("settings", true), ("home", true), ("library", true)])
        XCTAssertEqual(NavLayout.visibleTabs(from: stored, capped: NavLayout.phoneCap, context: off).first, .settings,
                       "Settings keeps the position the user chose when the cap is not in play")
    }

    // MARK: - Overflow is surfaced, not silently dropped

    func test_overflow_listsTheItemsTheCapExcluded() {
        let stored = layout([
            ("home", true), ("library", true), ("upNext", true),
            ("addPodcasts", true), ("notes", true), ("downloads", true),
            ("settings", true)
        ])
        XCTAssertEqual(NavLayout.overflow(from: stored, capped: NavLayout.phoneCap, context: off), [.notes, .downloads],
                       "the two displaced by the cap and the Settings swap")
    }

    func test_overflow_isEmpty_whenEverythingFits() {
        let stored = layout([("home", true), ("library", true), ("upNext", true), ("addPodcasts", true), ("settings", true)])
        XCTAssertTrue(NavLayout.overflow(from: stored, capped: NavLayout.phoneCap, context: off).isEmpty)
    }

    /// The seed holds six drawable entries for every account (`lists` is the sixth), so on a compact bar the one the cap
    /// excludes is Playlists, reached through the All Screens list.
    func test_overflow_ofTheSeed_isOnlyPlaylists_onACompactBar() {
        XCTAssertEqual(NavLayout.overflow(from: LayoutCatalog.navItems, capped: NavLayout.phoneCap, context: off), [.lists])
    }

    func test_overflow_isEmpty_whenUncapped() {
        let stored = layout(TabDestination.allCases.map { ($0.rawValue, true) })
        for context in [off, on] {
            XCTAssertTrue(NavLayout.overflow(from: stored, capped: nil, context: context).isEmpty)
        }
    }

    /// visible ∪ overflow must equal every renderable visible entry — nothing
    /// falls into a gap between the two lists.
    func test_visibleAndOverflow_partitionTheRenderableVisibleSet() {
        let stored = layout(TabDestination.allCases.map { ($0.rawValue, true) })
        let visible = NavLayout.visibleTabs(from: stored, capped: NavLayout.phoneCap, context: on)
        let overflow = NavLayout.overflow(from: stored, capped: NavLayout.phoneCap, context: on)
        XCTAssertEqual(Set(visible).union(overflow), Set(TabDestination.allCases))
        XCTAssertTrue(Set(visible).isDisjoint(with: Set(overflow)))
    }

    /// With the flag off `.ultra` is not renderable, so it is in neither list.
    func test_visibleAndOverflow_partitionTheRenderableVisibleSet_withoutUltra() {
        let stored = layout(TabDestination.allCases.map { ($0.rawValue, true) })
        let visible = NavLayout.visibleTabs(from: stored, capped: NavLayout.phoneCap, context: off)
        let overflow = NavLayout.overflow(from: stored, capped: NavLayout.phoneCap, context: off)
        XCTAssertEqual(Set(visible).union(overflow), Set(TabDestination.allCases).subtracting([.ultra]))
        XCTAssertTrue(Set(visible).isDisjoint(with: Set(overflow)))
        XCTAssertFalse(visible.contains(.ultra) || overflow.contains(.ultra))
    }

    // MARK: - EDGE

    /// Reconciliation coerces `settings` visible, so this should be
    /// unreachable — but the renderer must still produce a usable tab bar
    /// rather than an empty one.
    func test_visibleTabs_fallBackToSettings_whenNothingIsVisible() {
        XCTAssertEqual(NavLayout.visibleTabs(from: layout([("home", false)]), capped: NavLayout.phoneCap, context: off),
                       [.settings])
    }

    func test_visibleTabs_ofAnEmptyLayout_areSettingsAlone() {
        XCTAssertEqual(NavLayout.visibleTabs(from: [], capped: NavLayout.phoneCap, context: off), [.settings])
    }

    /// EDGE: a non-positive cap is "no room" — not reachable through today's
    /// one production caller (`NavLayout.phoneCap` or `nil`), but a public
    /// function over any `Int` must not trap on one. `capped: 0` with
    /// `.settings` present would otherwise assign `shown[shown.count - 1]`
    /// into an empty array (`shown[-1]`, a fatal error) once `prefix(cap)`
    /// emptied `shown` out from under it.
    func test_visibleTabs_ofANonPositiveCap_fallsBackToSettings_whenSettingsIsPresent() {
        let stored = layout([("home", true), ("library", true), ("settings", true)])
        XCTAssertEqual(NavLayout.visibleTabs(from: stored, capped: 0, context: off), [.settings])
    }

    /// EDGE: the same non-positive-cap fallback, but with no `.settings`
    /// entry in the stored layout at all — proving the fallback doesn't
    /// depend on `.settings` being among the candidates. Reconciliation
    /// coerces `settings` visible in practice, so this layout shape shouldn't
    /// occur, but `visibleTabs` doesn't get to assume its input was
    /// reconciled.
    func test_visibleTabs_ofANonPositiveCap_fallsBackToSettings_whenSettingsIsAbsent() {
        let stored = layout([("home", true), ("library", true)])
        XCTAssertEqual(NavLayout.visibleTabs(from: stored, capped: 0, context: off), [.settings])
    }

    /// EDGE: a negative cap traps one line earlier than zero does
    /// (`prefix(_:)` itself), so it needs its own coverage rather than
    /// trusting that the `cap == 0` case generalizes.
    func test_visibleTabs_ofANegativeCap_fallsBackToSettings() {
        let stored = layout([("home", true), ("library", true), ("settings", true)])
        XCTAssertEqual(NavLayout.visibleTabs(from: stored, capped: -1, context: off), [.settings])
    }

    /// EDGE: exactly at the cap, nothing is displaced.
    func test_cap_isInclusive() {
        let stored = layout([("home", true), ("library", true), ("upNext", true),
                             ("addPodcasts", true), ("settings", true)])
        XCTAssertEqual(NavLayout.visibleTabs(from: stored, capped: NavLayout.phoneCap, context: off).count, 5)
        XCTAssertTrue(NavLayout.overflow(from: stored, capped: NavLayout.phoneCap, context: off).isEmpty)
    }

    // MARK: - Every destination is presentable

    func test_everyDestination_hasATitleAndIcon() {
        for destination in TabDestination.allCases {
            XCTAssertFalse(String(localized: destination.title).isEmpty, "\(destination.rawValue) has no title")
            XCTAssertFalse(destination.systemImage.isEmpty, "\(destination.rawValue) has no icon")
        }
    }
}

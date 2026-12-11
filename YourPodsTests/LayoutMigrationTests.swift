import XCTest
@testable import YourPods

/// The migration promise, asserted end to end: an upgrading user sees exactly
/// today's app, with nothing new enabled. These run against the same properties
/// the views read, so they cannot pass while the screen differs.
final class LayoutMigrationTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "LayoutMigrationTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    /// A store with the settings a 26.8 user would have, and no layout keys.
    private func upgradedStore() -> SettingsManager {
        defaults.set(1.5, forKey: "playbackSpeed")
        defaults.set("library", forKey: "defaultStartPage")
        defaults.set(true, forKey: "hasCompletedOnboarding")
        return SettingsManager(defaults: defaults)
    }

    // MARK: - Home

    func test_upgrade_homeIsRecentlyUpdatedThenNowPlayingThenQuickActions() {
        let drawn = HomeSectionResolver.sections(from: upgradedStore().homeSectionsLayout, context: NavLayout.RenderContext(ultra: false)).map(\.type)
        XCTAssertEqual(drawn, ["recentlyUpdated", "nowPlaying", "quickActions"])
    }

    func test_freshInstall_homeMatchesTheUpgradePath() {
        XCTAssertEqual(HomeSectionResolver.sections(from: SettingsManager(defaults: defaults).homeSectionsLayout, context: NavLayout.RenderContext(ultra: false)),
                       HomeSectionResolver.sections(from: upgradedStore().homeSectionsLayout, context: NavLayout.RenderContext(ultra: false)))
    }

    func test_upgrade_enablesNoNewHomeSections() {
        let layout = upgradedStore().homeSectionsLayout
        XCTAssertTrue(layout.filter { $0.type == "filter" }.allSatisfy { !$0.visible },
                      "no Library filter section may be on by default")
        XCTAssertFalse(layout.contains { $0.type == "group" },
                       "no group section may be added automatically")
    }

    // MARK: - Tab bar

    func test_upgrade_tabBarIsTodaysFiveTabs() {
        XCTAssertEqual(NavLayout.visibleTabs(from: upgradedStore().navItemsLayout, capped: NavLayout.phoneCap,
                                             context: NavLayout.RenderContext(ultra: false)),
                       [.home, .library, .upNext, .addPodcasts, .settings])
    }

    func test_upgrade_doesNotEnableNotesOrDownloadsAsTabs() {
        let layout = upgradedStore().navItemsLayout
        XCTAssertEqual(layout.first { $0.type == "notes" }?.visible, false)
        XCTAssertEqual(layout.first { $0.type == "downloads" }?.visible, false)
    }

    /// The existing start-page preference still decides the launch tab.
    func test_upgrade_preservesTheSavedStartPage() {
        let m = upgradedStore()
        XCTAssertEqual(TabDestination.resolvedStartTab(startPage: m.defaultStartPage,
                                                        visible: NavLayout.visibleTabs(from: m.navItemsLayout,
                                                                                        capped: NavLayout.phoneCap,
                                                                                        context: NavLayout.RenderContext(ultra: false))),
                       .library)
    }

    // MARK: - Quick Actions and the grid

    func test_upgrade_quickActionsAreTodaysTwoButtons() {
        XCTAssertEqual(QuickActionType.visibleActions(from: upgradedStore().quickActionsLayout),
                       [.refreshSync, .addPodcast])
    }

    func test_upgrade_recentGridIsTwoRowsAtDefaultArtwork() {
        let m = upgradedStore()
        XCTAssertEqual(m.recentRows, 2)
        XCTAssertEqual(m.recentArtworkSize, .default)
    }

    // MARK: - Existing settings are untouched

    func test_upgrade_doesNotDisturbUnrelatedSettings() {
        XCTAssertEqual(upgradedStore().playbackSpeed, 1.5)
    }

    // MARK: - Nothing is transmitted

    /// A migrated user's first sync must carry no layout at all — otherwise the
    /// upgrade itself would rewrite their web sidebar.
    func test_upgrade_pushesNoLayout() {
        let push = upgradedStore().applyFromProfileConfirmingPush(nil, profileName: "default")
        XCTAssertNil(push["homeSections"])
        XCTAssertNil(push["navItems"])
    }

    // MARK: - No down-migration hazard

    /// An older build reading a newer layout ignores keys it does not know, and
    /// never wrote them, so it never clobbers them. Asserted from this side: a
    /// future entry survives a full read/write cycle.
    func test_aFutureEntrySurvivesThisBuild() throws {
        var stored = LayoutCatalog.navItems
        stored.insert(LayoutItem("someFutureTab", visible: true), at: 3)
        defaults.set(try JSONEncoder().encode(stored), forKey: "navItemsLayout")
        let m = SettingsManager(defaults: defaults)
        m.navItemsLayout = m.navItemsLayout
        XCTAssertEqual(SettingsManager(defaults: defaults).navItemsLayout, stored)
    }
}

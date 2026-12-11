import XCTest
@testable import YourPods

/// The tab bar editor. Two behaviors the Home editor has no equivalent for:
/// `settings` cannot be switched off, and the screens past a compact tab bar's
/// capacity are listed. They are no longer blocked: they live in the Home tab's
/// long-press list (`AllScreensTests`).
final class TabBarEditorTests: XCTestCase {

    private func layout(_ pairs: [(String, Bool)]) -> [LayoutItem] {
        pairs.map { LayoutItem($0.0, visible: $0.1) }
    }

    /// The Ultra gate: every call states which user the editor is for.
    private let off = NavLayout.RenderContext(ultra: false)
    private let on = NavLayout.RenderContext(ultra: true)

    func test_editor_usesTheCurrentContainerCapacity() throws {
        let root = SourceScanning.repoRoot(from: #filePath)
        let source = try String(contentsOf: root.appendingPathComponent(
            "YourPods/YourPods/Views/Settings/TabBarLayoutSettingsView.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("@Environment(\\.navigationPresentation)"))
        XCTAssertFalse(source.contains("NavLayout.currentPlatformCap"))
        XCTAssertTrue(source.contains("capped: navigationPresentation.capacity"))
    }

    // MARK: - Rows

    func test_rows_excludeWebOnlyDestinations() {
        let rows = TabBarLayoutSettingsView.rows(layout: LayoutCatalog.navItems, context: off)
        XCTAssertFalse(rows.contains { $0.item.type == "playlists" })
        XCTAssertFalse(rows.contains { $0.item.type == "stats" })
        XCTAssertFalse(rows.contains { $0.item.type == "ultra" },
                       "an account without Ultra must not be offered a toggle that would push visible:false to web")
        XCTAssertEqual(rows.count, TabDestination.allCases.count - 1)

        let withUltra = TabBarLayoutSettingsView.rows(layout: LayoutCatalog.navItems, context: on)
        XCTAssertTrue(withUltra.contains { $0.item.type == "ultra" })
        XCTAssertEqual(withUltra.count, TabDestination.allCases.count)
    }

    func test_rows_preserveLayoutOrder() {
        let stored = layout([("settings", true), ("home", true), ("library", true)])
        XCTAssertEqual(TabBarLayoutSettingsView.rows(layout: stored, context: off).map(\.item.type),
                       ["settings", "home", "library"])
    }

    /// `settings` renders with a disabled toggle and an explanation rather than
    /// no toggle at all, so the state is legible instead of merely absent.
    func test_settingsRow_isPinned() {
        let rows = TabBarLayoutSettingsView.rows(layout: LayoutCatalog.navItems, context: off)
        XCTAssertEqual(rows.first { $0.item.type == "settings" }?.isPinned, true)
        XCTAssertTrue(rows.filter { $0.item.type != "settings" }.allSatisfy { !$0.isPinned })
    }

    // MARK: - Over-cap items are surfaced

    /// A layout synced in from iPad or web can exceed five. The over-cap items
    /// stay enabled and keep rendering elsewhere; the editor is where the user
    /// learns this and can reorder to change which five appear.
    func test_overflowRows_listWhatThisIPhoneIsNotShowing() {
        let stored = layout([("home", true), ("library", true), ("upNext", true),
                             ("addPodcasts", true), ("notes", true), ("downloads", true),
                             ("settings", true)])
        XCTAssertEqual(TabBarLayoutSettingsView.overflowRows(layout: stored, capped: NavLayout.phoneCap, context: off)
            .map(\.item.type), ["notes", "downloads"])
    }

    /// The seed's sixth drawable entry is `lists`, drawn for every account, so a compact bar's one overflow row is Playlists
    /// (the editor lists it under "Not Shown in This Tab Bar"); a sidebar has no overflow.
    func test_overflowRows_areOnlyPlaylists_inTheNormalCase() {
        XCTAssertEqual(TabBarLayoutSettingsView.overflowRows(layout: LayoutCatalog.navItems,
                                                             capped: NavLayout.phoneCap, context: off).map(\.item.type), ["lists"])
        XCTAssertTrue(TabBarLayoutSettingsView.overflowRows(layout: LayoutCatalog.navItems, capped: nil, context: off).isEmpty)
    }

    // MARK: - Scenario: an edit never writes capacity into the array

    /// The rule with the widest blast radius. Whatever the editor does, it must
    /// not persist a hide the user did not ask for — that would remove the tab
    /// on iPad and web too.
    func test_editing_neverHidesAnEntryTheUserDidNotToggle() {
        let over = layout([("home", true), ("library", true), ("upNext", true),
                           ("addPodcasts", true), ("notes", true), ("downloads", true),
                           ("settings", true)])
        let reordered = LayoutEditorModel.move(over,
                                               editableRowIDs: TabBarLayoutSettingsView.rows(layout: over, context: off).map(\.id),
                                               from: IndexSet(integer: 0), to: 3)
        XCTAssertEqual(reordered.filter(\.visible).count, over.filter(\.visible).count,
                       "reordering must not hide anything to satisfy the iPhone cap")
    }
}

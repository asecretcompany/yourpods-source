import XCTest
@testable import YourPods

/// The CarPlay control-row editor. Unlike the tab bar's per-platform cap,
/// three is fixed everywhere CarPlay runs, so `canEnable`/`overflowRows` bake
/// in `CarPlayControlType.maxVisible` rather than taking a `capped` parameter.
final class CarPlayControlsEditorTests: XCTestCase {

    private func layout(_ pairs: [(String, Bool)]) -> [LayoutItem] {
        pairs.map { LayoutItem($0.0, visible: $0.1) }
    }

    // MARK: - Rows

    func test_rows_includeEveryCatalogueEntry() {
        let rows = CarPlayControlsSettingsView.rows(layout: LayoutCatalog.carPlayControls)
        XCTAssertEqual(rows.count, CarPlayControlType.allCases.count)
    }

    func test_rows_preserveLayoutOrder() {
        let stored = layout([("markPlayed", true), ("playbackRate", true), ("favorite", false)])
        XCTAssertEqual(CarPlayControlsSettingsView.rows(layout: stored).map(\.item.type),
                       ["markPlayed", "playbackRate", "favorite"])
    }

    /// A control this build does not recognize (synced in from a newer
    /// client) is stored and reordered, but never offered — a toggle for a
    /// button this build cannot draw would be worse than no toggle.
    func test_rows_excludeForeignEntries() {
        let stored = layout([("playbackRate", true), ("someFutureControl", true)])
        XCTAssertEqual(CarPlayControlsSettingsView.rows(layout: stored).map(\.item.type), ["playbackRate"])
    }

    /// No row is pinned — unlike the tab bar's Settings tab, every CarPlay
    /// control can be switched off.
    func test_rows_noneArePinned() {
        let rows = CarPlayControlsSettingsView.rows(layout: LayoutCatalog.carPlayControls)
        XCTAssertTrue(rows.allSatisfy { !$0.isPinned })
    }

    // MARK: - The cap is enforced, not silently applied

    func test_canEnable_isFalse_whenThreeControlsAreAlreadyShown() {
        XCTAssertFalse(CarPlayControlsSettingsView.canEnable("favorite#", in: LayoutCatalog.carPlayControls),
                       "enabling a fourth control must be blocked with an explanation, not silently dropped")
    }

    func test_canEnable_isTrue_whenASlotIsFree() {
        let stored = layout([("playbackRate", true), ("nextChapter", false), ("markPlayed", false),
                             ("favorite", false)])
        XCTAssertTrue(CarPlayControlsSettingsView.canEnable("favorite#", in: stored))
    }

    /// Disabling is never blocked — only enabling past the cap is.
    func test_canEnable_isAlwaysTrue_whenHiding() {
        XCTAssertTrue(CarPlayControlsSettingsView.canEnable("playbackRate#", in: LayoutCatalog.carPlayControls),
                      "an already-visible row must stay togglable so the user can turn it off")
    }

    /// A foreign visible entry draws nothing in the row and must not consume a
    /// slot the driver cannot see used — the count that matters is
    /// known-type-and-visible, not merely visible.
    func test_canEnable_ignoresForeignEntries() {
        let stored = layout([("playbackRate", true), ("nextChapter", true), ("someFutureControl", true),
                             ("favorite", false)])
        XCTAssertTrue(CarPlayControlsSettingsView.canEnable("favorite#", in: stored),
                      "only two known controls are visible; the foreign entry must not count toward the cap")
    }

    // MARK: - The more-sheet footer agrees with CarPlayControlRow.resolve

    func test_overflowRows_matchTheResolvedOverflow_inCatalogueOrder() {
        let overflow = CarPlayControlsSettingsView.overflowRows(layout: LayoutCatalog.carPlayControls)
        XCTAssertEqual(overflow.map(\.item.type),
                       CarPlayControlRow.resolve(LayoutCatalog.carPlayControls).overflow.map(\.rawValue))
    }

    func test_overflowRows_recomputeAfterASelectionChange() {
        let stored = LayoutEditorModel.setVisible(
            LayoutEditorModel.setVisible(LayoutCatalog.carPlayControls, id: "markPlayed#", visible: false),
            id: "favorite#", visible: true)
        let overflow = CarPlayControlsSettingsView.overflowRows(layout: stored)
        XCTAssertEqual(overflow.map(\.item.type),
                       CarPlayControlRow.resolve(stored).overflow.map(\.rawValue))
        XCTAssertTrue(overflow.contains { $0.item.type == "markPlayed" })
        XCTAssertFalse(overflow.contains { $0.item.type == "favorite" })
    }

    // MARK: - Scenario: an edit never writes capacity into the array

    /// The rule with the widest blast radius. Reordering must not silently
    /// hide anything to keep the array under the cap — the cap is enforced at
    /// the toggle, never at the reorder.
    ///
    /// The trailing entry is a type this build does not know — the shape a
    /// control RETIRED since the layout was stored leaves behind, which is the
    /// same shape as one added by a future build. It must be carried, ordered
    /// and re-emitted exactly like the foreign entry above, never drawn.
    func test_editing_neverHidesAnEntryTheUserDidNotToggle() {
        let stored = layout([("playbackRate", true), ("nextChapter", true), ("markPlayed", true),
                             ("previousChapter", false), ("trimSilence", false), ("volumeBoost", false),
                             ("favorite", false), ("sleepTimer", false), ("someRetiredControl", false)])
        let reordered = LayoutEditorModel.move(stored,
            editableRowIDs: CarPlayControlsSettingsView.rows(layout: stored).map(\.id),
            from: IndexSet(integer: 0), to: 3)
        XCTAssertEqual(reordered.filter(\.visible).count, stored.filter(\.visible).count,
                       "reordering must not change which controls are visible")
    }
}

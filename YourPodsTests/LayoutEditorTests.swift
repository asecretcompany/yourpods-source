import XCTest
@testable import YourPods

/// Editing operates on the renderable subset while the stored array keeps every
/// entry, including ones this build cannot draw. Mapping a drag on the visible
/// subset back onto the full array is the part that is easy to get wrong and
/// impossible to see going wrong.
final class LayoutEditorTests: XCTestCase {

    /// A layout with a foreign entry wedged in the middle — the case that
    /// distinguishes a correct implementation from one that reorders the
    /// editable rows and writes them back as if they were the whole array.
    private let mixed: [LayoutItem] = [
        LayoutItem("recentlyUpdated", visible: true),
        LayoutItem("allEpisodes", visible: true),      // foreign: not editable here
        LayoutItem("nowPlaying", visible: true),
        LayoutItem("quickActions", visible: true)
    ]

    private var editableIDs: [String] {
        mixed.filter { HomeSectionType.renderable($0) != nil }.map(\.id)
    }

    // MARK: - Reordering

    func test_move_reordersTheEditableRows() {
        let result = LayoutEditorModel.move(mixed, editableRowIDs: editableIDs,
                                            from: IndexSet(integer: 2), to: 0)
        let editable = result.filter { HomeSectionType.renderable($0) != nil }.map(\.type)
        XCTAssertEqual(editable, ["quickActions", "recentlyUpdated", "nowPlaying"])
    }

    /// The foreign entry is neither dropped nor duplicated, and it keeps a
    /// sensible place in the array. Losing it here would delete a section from
    /// the user's web Home on the next push.
    func test_move_preservesForeignEntries() {
        let result = LayoutEditorModel.move(mixed, editableRowIDs: editableIDs,
                                            from: IndexSet(integer: 2), to: 0)
        XCTAssertEqual(result.count, mixed.count, "no entry may be added or dropped by a reorder")
        XCTAssertEqual(result.filter { $0.type == "allEpisodes" }.count, 1)
    }

    func test_move_isANoOp_whenSourceEqualsDestination() {
        let result = LayoutEditorModel.move(mixed, editableRowIDs: editableIDs,
                                            from: IndexSet(integer: 1), to: 1)
        XCTAssertEqual(result, mixed)
    }

    func test_move_toTheEnd_worksAtTheBoundary() {
        let result = LayoutEditorModel.move(mixed, editableRowIDs: editableIDs,
                                            from: IndexSet(integer: 0), to: 3)
        let editable = result.filter { HomeSectionType.renderable($0) != nil }.map(\.type)
        XCTAssertEqual(editable, ["nowPlaying", "quickActions", "recentlyUpdated"])
    }

    // MARK: - EDGE: the accessibility move actions' arithmetic
    //
    // `.onMove`'s `toOffset` is interpreted against the PRE-removal array, so
    // "move down" passes `index + 2` and "move up" passes `index - 1` — an
    // asymmetry that is correct, not a bug. A wrong constant compiles, looks
    // plausible, and silently no-ops, so these drive the exact arithmetic the
    // accessibility actions use rather than reasoning about it.

    /// `editableIDs` is [recentlyUpdated, nowPlaying, quickActions]. Moving
    /// recentlyUpdated (index 0) "down" must land it AFTER nowPlaying.
    func test_moveDown_usingTheAccessibilityActionArithmetic_movesOneRowLater() {
        let index = 0
        let result = LayoutEditorModel.move(mixed, editableRowIDs: editableIDs,
                                            from: IndexSet(integer: index), to: index + 2)
        let editable = result.filter { HomeSectionType.renderable($0) != nil }.map(\.type)
        XCTAssertEqual(editable, ["nowPlaying", "recentlyUpdated", "quickActions"],
                       "recentlyUpdated must land one position later, not stay put")
    }

    /// Moving nowPlaying (index 1) "up" must land it BEFORE recentlyUpdated.
    func test_moveUp_usingTheAccessibilityActionArithmetic_movesOneRowEarlier() {
        let index = 1
        let result = LayoutEditorModel.move(mixed, editableRowIDs: editableIDs,
                                            from: IndexSet(integer: index), to: index - 1)
        let editable = result.filter { HomeSectionType.renderable($0) != nil }.map(\.type)
        XCTAssertEqual(editable, ["nowPlaying", "recentlyUpdated", "quickActions"],
                       "nowPlaying must land one position earlier, not stay put")
    }

    /// Control: `index + 1` is the wrong constant a naive "simplification" of
    /// the move-down action would pass. It must be a no-op — which is exactly
    /// what makes the real off-by-one so easy to ship unnoticed.
    func test_moveDown_withTheNaiveOffPlusOne_wouldBeANoOp() {
        let index = 0
        let result = LayoutEditorModel.move(mixed, editableRowIDs: editableIDs,
                                            from: IndexSet(integer: index), to: index + 1)
        XCTAssertEqual(result, mixed, "control: proves index+2 (not index+1) is what actually moves the row")
    }

    /// Control: `index` (not `index - 1`) is the wrong constant a naive
    /// move-up action would pass. It must be a no-op.
    func test_moveUp_withTheNaiveIndex_wouldBeANoOp() {
        let index = 1
        let result = LayoutEditorModel.move(mixed, editableRowIDs: editableIDs,
                                            from: IndexSet(integer: index), to: index)
        XCTAssertEqual(result, mixed, "control: proves index-1 (not index) is what actually moves the row")
    }

    // MARK: - EDGE: duplicate IDs must not trap
    //
    // `move` builds a `[id: LayoutItem]` dictionary from the stored array. The
    // reconciler collapses duplicate (type, param) pairs on both read and
    // write, so this is unreachable through the app today — but `move` is a
    // public pure function with no precondition of its own, and a duplicate
    // must not crash it.

    func test_move_toleratesDuplicateIDsInTheStoredArray_firstOccurrenceWins() {
        let duplicated = [
            LayoutItem("nowPlaying", visible: true),
            LayoutItem("quickActions", visible: true),
            LayoutItem("nowPlaying", visible: false)   // duplicate id "nowPlaying#"
        ]
        let rows = HomeLayoutSettingsView.rows(layout: duplicated, groupNames: [:], context: NavLayout.RenderContext(ultra: false))
        XCTAssertEqual(rows.count, 3, "the rows layer does not dedupe either — that is the reconciler's job")

        let result = LayoutEditorModel.move(duplicated, editableRowIDs: rows.map(\.id),
                                            from: IndexSet(integer: 0), to: 3)
        XCTAssertEqual(result.count, duplicated.count, "a duplicate-ID layout must not be pruned or crash")
    }

    // MARK: - Visibility

    func test_setVisible_flipsExactlyOneEntry() {
        let result = LayoutEditorModel.setVisible(mixed, id: "nowPlaying#", visible: false)
        XCTAssertEqual(result.first { $0.type == "nowPlaying" }?.visible, false)
        XCTAssertEqual(result.filter(\.visible).count, mixed.filter(\.visible).count - 1)
    }

    /// Identity is (type, param), so hiding one filter must not touch another.
    func test_setVisible_distinguishesEntriesSharingAType() {
        let layout = [
            LayoutItem("filter", visible: true, param: "unplayed"),
            LayoutItem("filter", visible: true, param: "downloaded")
        ]
        let result = LayoutEditorModel.setVisible(layout, id: "filter#unplayed", visible: false)
        XCTAssertEqual(result.first { $0.param == "unplayed" }?.visible, false)
        XCTAssertEqual(result.first { $0.param == "downloaded" }?.visible, true)
    }

    func test_setVisible_leavesPositionsAlone() {
        let result = LayoutEditorModel.setVisible(mixed, id: "recentlyUpdated#", visible: false)
        XCTAssertEqual(result.map(\.id), mixed.map(\.id),
                       "hiding is a flag, not a removal — toggling off and on restores position")
    }

    func test_setVisible_ofAnUnknownID_changesNothing() {
        XCTAssertEqual(LayoutEditorModel.setVisible(mixed, id: "nope#", visible: false), mixed)
    }

    // MARK: - Rows shown to the user

    func test_rows_excludeForeignTypes() {
        let rows = HomeLayoutSettingsView.rows(layout: mixed, groupNames: [:], context: NavLayout.RenderContext(ultra: false))
        XCTAssertFalse(rows.contains { $0.item.type == "allEpisodes" },
                       "a toggle that enables nothing must never be shown")
        XCTAssertEqual(rows.count, 3)
    }

    func test_rows_useTheLibrarysOwnFilterNames() {
        let rows = HomeLayoutSettingsView.rows(
            layout: [LayoutItem("filter", visible: false, param: "downloaded")], groupNames: [:], context: NavLayout.RenderContext(ultra: false))
        XCTAssertEqual(rows.first?.title, LibraryView.LibraryFilter.downloaded.displayName)
    }

    func test_rows_useTheGroupsOwnName() {
        let rows = HomeLayoutSettingsView.rows(
            layout: [LayoutItem("group", visible: true, param: "g1")], groupNames: ["g1": "Morning Shows"], context: NavLayout.RenderContext(ultra: false))
        XCTAssertEqual(rows.first?.title, "Morning Shows")
    }

    /// A group section whose UUID no longer resolves still gets a row, so the
    /// user can see it and remove it deliberately. It is never pruned for them —
    /// group deletion has no tombstone, so an unknown UUID may simply be a group
    /// that has not synced to this device yet.
    func test_rows_includeAnUnresolvedGroupWithAnExplicitLabel() {
        let rows = HomeLayoutSettingsView.rows(
            layout: [LayoutItem("group", visible: true, param: "gone")], groupNames: [:], context: NavLayout.RenderContext(ultra: false))
        XCTAssertEqual(rows.count, 1)
        XCTAssertFalse(rows[0].title.isEmpty)
        XCTAssertNotEqual(rows[0].title, "gone", "the raw UUID must not be shown to the user")
    }

    func test_rows_haveNoPinnedEntriesOnHome() {
        XCTAssertTrue(HomeLayoutSettingsView.rows(layout: LayoutCatalog.homeSections, groupNames: [:], context: NavLayout.RenderContext(ultra: false))
            .allSatisfy { !$0.isPinned },
            "every Home section is hideable; only the banners are pinned, and they are not rows")
    }

    /// Only group sections can be removed deliberately — everything else is
    /// only shown or hidden, never removed from the editor.
    func test_rows_markOnlyGroupRowsAsRemovable() {
        let rows = HomeLayoutSettingsView.rows(
            layout: [LayoutItem("group", visible: true, param: "g1")], groupNames: ["g1": "Morning Shows"], context: NavLayout.RenderContext(ultra: false))
        XCTAssertEqual(rows.first?.isRemovable, true)
    }

    func test_rows_nonGroupRowsAreNotRemovable() {
        XCTAssertTrue(HomeLayoutSettingsView.rows(layout: LayoutCatalog.homeSections, groupNames: [:], context: NavLayout.RenderContext(ultra: false))
            .allSatisfy { !$0.isRemovable })
    }

    /// `visible` is user intent only. A non-Ultra account's editor never lists the section, and a move or a toggle of
    /// another row keeps it stored, visible, and after the rows it followed.
    func test_aMoveWithTheFlagOff_keepsTheHiddenUltraSectionStoredAndVisible() {
        let layout = LayoutCatalog.homeSections
        let rows = HomeLayoutSettingsView.rows(layout: layout, groupNames: [:], context: NavLayout.RenderContext(ultra: false))
        XCTAssertFalse(rows.contains { $0.item.type == "ultraAllowance" })
        let moved = LayoutEditorModel.move(layout, editableRowIDs: rows.map(\.id), from: IndexSet(integer: 0), to: rows.count)
        let toggled = LayoutEditorModel.setVisible(moved, id: rows[0].id, visible: false)
        // `move` keeps every entry the editor does not list at its own index, so the section stays where the catalog seeds it: the tail,
        // after all the rows it followed. (The two coincide because the section is last: the rule is "keeps its index".)
        XCTAssertEqual(layout.firstIndex { $0.type == "ultraAllowance" }, layout.count - 1, "the catalog seeds the section at the tail")
        XCTAssertNotEqual(moved, layout, "the move changed the order of the listed rows, so the hidden section's place below is not a no-op")
        for result in [moved, toggled] {
            XCTAssertEqual(result.filter { $0.type == "ultraAllowance" }, [LayoutItem("ultraAllowance", visible: true)])
            XCTAssertEqual(result.count, layout.count)
            XCTAssertEqual(result.firstIndex { $0.type == "ultraAllowance" }, layout.count - 1,
                           "the hidden section is still after every row it followed")
        }
    }

    // MARK: - Duplicate group IDs must not trap

    /// `PodcastGroup.loadGroups` decodes `[PodcastGroup]` straight from
    /// UserDefaults and enforces nothing about `id` uniqueness — `saveGroups`
    /// writes back whatever array it is handed, and groups arrive by sync. A
    /// trapping `Dictionary(uniqueKeysWithValues:)` over that input takes the
    /// whole Settings screen down, which "log and continue — never crash"
    /// forbids. First occurrence wins, matching `move`'s duplicate rule and
    /// `NavLayout`'s dedupe.
    ///
    /// This is a crash test: against the trapping initializer it does not fail,
    /// it aborts the process.
    func test_groupNames_toleratesDuplicateGroupIDs_firstOccurrenceWins() {
        let names = HomeLayoutSettingsView.groupNames(from: [
            ("dupe", "Morning Shows"),
            ("other", "Weekend"),
            ("dupe", "Morning Shows (copy)")
        ])
        XCTAssertEqual(names["dupe"], "Morning Shows", "first occurrence wins")
        XCTAssertEqual(names["other"], "Weekend")
        XCTAssertEqual(names.count, 2)
    }

    func test_groupNames_ofAnEmptyListIsEmpty() {
        XCTAssertTrue(HomeLayoutSettingsView.groupNames(from: []).isEmpty)
    }

    // MARK: - Adding a group section

    func test_addableGroups_excludeGroupsAlreadyInTheLayout() {
        let layout = [LayoutItem("group", visible: true, param: "g1")]
        let addable = HomeLayoutSettingsView.addableGroups(layout: layout,
                                                           groups: [("g1", "One"), ("g2", "Two")])
        XCTAssertEqual(addable.map(\.0), ["g2"], "a group may appear at most once")
    }

    func test_addGroup_appendsAVisibleSection() {
        let result = HomeLayoutSettingsView.addGroup(id: "g2", to: LayoutCatalog.homeSections)
        XCTAssertEqual(result.last, LayoutItem("group", visible: true, param: "g2"))
        XCTAssertEqual(result.count, LayoutCatalog.homeSections.count + 1)
    }

    func test_removeGroup_dropsOnlyThatSection() {
        var layout = LayoutCatalog.homeSections
        layout.append(LayoutItem("group", visible: true, param: "g2"))
        let result = HomeLayoutSettingsView.removeGroup(id: "g2", from: layout)
        XCTAssertEqual(result, LayoutCatalog.homeSections)
    }

    // MARK: - Removal wiring
    //
    // `LayoutEditorList` cannot be unit tested directly — this project has no
    // view-inspection dependency — so `LayoutEditorModel.removeAction` IS the
    // removal wiring: it is the exact closure the view's Remove swipe button
    // and its `.accessibilityAction(named:)` both invoke. A swipe action alone
    // is unreachable by VoiceOver, so the accessibility action existing (and
    // only existing on a removable row) is the real requirement here, not the
    // swipe affordance.

    private let removableRow = LayoutEditorRow(
        id: "group#g1", item: LayoutItem("group", visible: true, param: "g1"),
        title: "Morning Shows", systemImage: "folder.fill", isRemovable: true)

    private let nonRemovableRow = LayoutEditorRow(
        id: "recentlyUpdated#", item: LayoutItem("recentlyUpdated", visible: true),
        title: "Recently Updated", systemImage: "sparkles", isRemovable: false)

    /// A row the editor never offers removal for (every catalog section today)
    /// must expose NO removal action at all — not a disabled one — so
    /// VoiceOver's rotor never lists "Remove" for it.
    func test_removeAction_isNilWhenRowIsNotRemovable() {
        XCTAssertNil(LayoutEditorModel.removeAction(for: nonRemovableRow, onRemove: { _ in }))
    }

    /// `onRemove` is `nil` by default on `LayoutEditorList` (its callers
    /// pass nothing). Even a row marked `isRemovable` must not expose an
    /// action with nothing behind it.
    func test_removeAction_isNilWhenNoOnRemoveIsProvided() {
        XCTAssertNil(LayoutEditorModel.removeAction(for: removableRow, onRemove: nil))
    }

    /// The returned closure is the actual removal wiring: calling it must
    /// invoke `onRemove` with the row's id, exactly as both the swipe button
    /// and the accessibility action do.
    func test_removeAction_invokesOnRemoveWithTheRowID_whenRowIsRemovable() {
        var removedID: String?
        let action = LayoutEditorModel.removeAction(for: removableRow, onRemove: { removedID = $0 })
        XCTAssertNotNil(action, "a removable row with an onRemove handler must expose a removal action")
        action?()
        XCTAssertEqual(removedID, "group#g1")
    }

    // MARK: - Toggle and move wiring
    //
    // Same reasoning as removal above, and the same reason it matters: an
    // action attached unconditionally and guarded INSIDE its closure is still
    // ADVERTISED to VoiceOver. The user hears it, selects it, and gets silence.
    // Observed on the simulator before this existed: the pinned Settings row
    // offered "Hide" while its own hint said it could not be hidden, and the
    // first row of every editor offered a "Move up" that did nothing. So these
    // must return nil rather than return a closure that no-ops.

    private let pinnedRow = LayoutEditorRow(
        id: "settings#", item: LayoutItem("settings", visible: true),
        title: "Settings", systemImage: "gear", isPinned: true)

    private var threeRows: [LayoutEditorRow] {
        [nonRemovableRow, pinnedRow, removableRow]
    }

    /// The pinned row's toggle is disabled on screen. Its accessibility action
    /// must be absent for the same reason — not present-but-inert.
    func test_toggleAction_isNil_forAPinnedRow() {
        XCTAssertNil(LayoutEditorModel.toggleAction(for: pinnedRow, onToggle: { _, _ in }))
    }

    func test_toggleAction_flipsVisibility_forAnOrdinaryRow() {
        var got: (String, Bool)?
        let action = LayoutEditorModel.toggleAction(for: nonRemovableRow, onToggle: { got = ($0, $1) })
        XCTAssertNotNil(action)
        action?()
        XCTAssertEqual(got?.0, "recentlyUpdated#")
        XCTAssertEqual(got?.1, false, "a visible row's toggle action hides it")
    }

    /// EDGE: a hidden row's action shows it — the closure reads the row's
    /// current state rather than assuming one direction.
    func test_toggleAction_showsAHiddenRow() {
        let hidden = LayoutEditorRow(
            id: "unplayed", item: LayoutItem("filter", visible: false, param: "unplayed"),
            title: "Unplayed", systemImage: "circle")
        var got: (String, Bool)?
        LayoutEditorModel.toggleAction(for: hidden, onToggle: { got = ($0, $1) })?()
        XCTAssertEqual(got?.1, true)
    }

    func test_moveUpAction_isNil_forTheFirstRow() {
        XCTAssertNil(LayoutEditorModel.moveUpAction(for: nonRemovableRow, in: threeRows, onMove: { _, _ in }),
                     "the first row cannot move up, so it must not advertise that it can")
    }

    func test_moveDownAction_isNil_forTheLastRow() {
        XCTAssertNil(LayoutEditorModel.moveDownAction(for: removableRow, in: threeRows, onMove: { _, _ in }))
    }

    /// EDGE: a row that is not in the list at all yields neither action rather
    /// than trapping on a nil index.
    func test_moveActions_areNil_forARowNotInTheList() {
        let stranger = LayoutEditorRow(
            id: "nope", item: LayoutItem("nope", visible: true), title: "?", systemImage: "x")
        XCTAssertNil(LayoutEditorModel.moveUpAction(for: stranger, in: threeRows, onMove: { _, _ in }))
        XCTAssertNil(LayoutEditorModel.moveDownAction(for: stranger, in: threeRows, onMove: { _, _ in }))
    }

    /// The offsets handed to `.onMove` are SwiftUI's, so they are pinned here:
    /// moving up targets `index - 1`, moving down targets `index + 2`. The
    /// asymmetry is real — a downward move's destination is evaluated before
    /// the row is removed — and getting it wrong silently moves by the wrong
    /// amount rather than failing.
    func test_moveUpAction_targetsThePrecedingIndex() {
        var got: (IndexSet, Int)?
        LayoutEditorModel.moveUpAction(for: pinnedRow, in: threeRows, onMove: { got = ($0, $1) })?()
        XCTAssertEqual(got?.0, IndexSet(integer: 1))
        XCTAssertEqual(got?.1, 0)
    }

    func test_moveDownAction_targetsTwoPastTheCurrentIndex() {
        var got: (IndexSet, Int)?
        LayoutEditorModel.moveDownAction(for: pinnedRow, in: threeRows, onMove: { got = ($0, $1) })?()
        XCTAssertEqual(got?.0, IndexSet(integer: 1))
        XCTAssertEqual(got?.1, 3)
    }
}

// MARK: - Integration: the write path through SettingsManager

/// Every pure function above preserves entries this build cannot draw. None of
/// that is provable in isolation, because `SettingsManager.homeSectionsLayout`'s
/// setter is not a plain store — it runs `writeLayout` → `LayoutReconciler.reconcile`
/// on every write. Composing editor + reconciler + storage is the only way to
/// answer "does an edit lose a foreign entry or an unresolved group?", and nothing
/// else exercises that composition.
///
/// An unresolved group UUID may simply belong to a group made on another device
/// that has not synced here yet. Pruning it would let this device permanently
/// delete a section another device just created.
final class LayoutEditorIntegrationTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "LayoutEditorIntegrationTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func manager() -> SettingsManager { SettingsManager(defaults: defaults) }

    /// Seeds the store DIRECTLY — never through the Swift setter, which enforces
    /// the very rule under test and would make this pass even with the editor's
    /// preservation logic deleted. `LayoutStorageTests` establishes this pattern.
    ///
    /// Contains both a foreign entry (a `type` this build does not render) and a
    /// `group` entry whose UUID resolves to nothing.
    @discardableResult
    private func seed() throws -> [LayoutItem] {
        var stored = LayoutCatalog.homeSections
        stored.insert(LayoutItem("sponsorBanner", visible: true, param: "x"), at: 1)
        stored.append(LayoutItem("group", visible: true, param: "not-synced-yet"))
        defaults.set(try JSONEncoder().encode(stored), forKey: "homeSectionsLayout")
        return stored
    }

    /// Reads the raw persisted bytes directly, bypassing the getter's own
    /// reconciliation — which would mask a write-side bug the same way
    /// `LayoutStorageTests.test_write_coercesSettingsVisible` documents.
    private func rawStoredLayout() throws -> [LayoutItem] {
        let data = try XCTUnwrap(defaults.data(forKey: "homeSectionsLayout"))
        return try JSONDecoder().decode([LayoutItem].self, from: data)
    }

    /// Scenario: move, setVisible and addGroup are each applied and written back
    /// through the REAL setter — not a bare array assignment — and the
    /// foreign entry and the unresolved group both survive every one of them.
    func test_editOperations_throughTheRealSetter_neverLoseAForeignEntryOrAnUnresolvedGroup() throws {
        let stored = try seed()
        let sponsorIndex = try XCTUnwrap(stored.firstIndex { $0.type == "sponsorBanner" })
        let m = manager()

        // 1) move — drag the first editable row to the end.
        var layout = m.homeSectionsLayout
        let rows = HomeLayoutSettingsView.rows(layout: layout, groupNames: [:], context: NavLayout.RenderContext(ultra: false))
        layout = LayoutEditorModel.move(layout, editableRowIDs: rows.map(\.id),
                                        from: IndexSet(integer: 0), to: rows.count)
        m.homeSectionsLayout = layout

        // 2) setVisible — hide nowPlaying.
        layout = m.homeSectionsLayout
        layout = LayoutEditorModel.setVisible(layout, id: "nowPlaying#", visible: false)
        m.homeSectionsLayout = layout

        // 3) addGroup — add a second, resolvable group.
        layout = m.homeSectionsLayout
        layout = HomeLayoutSettingsView.addGroup(id: "another-group", to: layout)
        m.homeSectionsLayout = layout

        let raw = try rawStoredLayout()

        XCTAssertEqual(raw.firstIndex { $0.type == "sponsorBanner" }, sponsorIndex,
                       "a foreign entry keeps its absolute position through move, setVisible and addGroup")
        XCTAssertEqual(raw.filter { $0.type == "sponsorBanner" }.count, 1,
                       "a foreign entry must survive a write through the real setter, not just the pure functions")
        XCTAssertTrue(raw.contains { $0.type == "group" && $0.param == "not-synced-yet" },
                      "an unresolved group UUID must never be pruned by an editor write, even after three of them")
        XCTAssertTrue(raw.contains { $0.type == "group" && $0.param == "another-group" },
                      "the group actually added must also be present")
    }
}

// MARK: - Guard: the row's VoiceOver hint must be true

/// `rowHint` promises every non-pinned row "Double tap to show or hide this
/// item". `rowView` is a bare `HStack` whose only control is a
/// `labelsHidden()` `Toggle` behind a `Spacer`, and the whole row is
/// `.accessibilityElement(children: .ignore)` — so the toggle is not reachable
/// and the row has no default activation at all. A VoiceOver double tap did
/// nothing; only the four NAMED rotor actions worked, and the hint was a lie.
///
/// `LayoutEditorList` is a SwiftUI `View` struct with no host XCTest can drive,
/// so — the same idiom as `LibraryPendingFilterDrainGuardTests` and
/// `EpisodeDetailSheetEnvironmentParityTests` — the wiring is enforced against
/// the source text. The behaviour behind it is already covered by
/// `test_toggleAction_isNil_forAPinnedRow` and friends: this only pins that
/// `rowView` actually attaches it, and attaches it conditionally.
final class LayoutEditorRowActivationGuardTests: XCTestCase {

    private static let helper = "withDefaultToggle"

    private static func editorSource() throws -> String {
        let thisFile = URL(fileURLWithPath: #filePath)
        let repo = thisFile.deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: repo.appendingPathComponent(
            "YourPods/YourPods/Views/Settings/LayoutEditorList.swift"), encoding: .utf8)
    }

    /// The brace-matched block that follows `marker`.
    private static func block(after marker: String, in source: String) throws -> String {
        guard let found = source.range(of: marker),
              let open = source[found.upperBound...].firstIndex(of: "{") else {
            throw GuardError.markerNotFound(marker)
        }
        var depth = 1
        var index = source.index(after: open)
        while depth > 0, index < source.endIndex {
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" { depth -= 1 }
            index = source.index(after: index)
        }
        guard depth == 0 else { throw GuardError.unbalancedBraces }
        return String(source[open..<index])
    }

    // MARK: - The real source

    func test_rowView_attachesADefaultActivationAction() throws {
        let source = try Self.editorSource()
        XCTAssertTrue(source.contains("private static func rowHint"),
                      "positive control: the scan must prove it read LayoutEditorList.swift")
        let rowView = try Self.block(after: "private func rowView", in: source)
        XCTAssertTrue(rowView.contains("\(Self.helper)("),
                      """
                      rowView must compose \(Self.helper)(…) into the row, or the hint \
                      "Double tap to show or hide this item" describes an interaction \
                      that does nothing — the row ignores its children, so the Toggle \
                      is unreachable and there is no default action to run.
                      """)
    }

    func test_theDefaultActionIsAttachedOnlyWhenTheRowCanToggle() throws {
        let helper = try Self.block(after: "private func \(Self.helper)", in: try Self.editorSource())
        XCTAssertTrue(helper.contains("LayoutEditorModel.toggleAction("),
                      """
                      \(Self.helper) must gate on LayoutEditorModel.toggleAction(for:onToggle:), \
                      which already returns nil for a pinned row. An .accessibilityAction attached \
                      unconditionally is ADVERTISED unconditionally — guarding inside the closure \
                      makes it silent, not absent, which is exactly what the pinned row's own hint \
                      says must not happen.
                      """)
        XCTAssertTrue(helper.contains(".accessibilityAction(.default,"),
                      "the action must be the DEFAULT one — that is what a VoiceOver double tap runs")
    }

    /// It must stay nameless. A named action would add a string literal that
    /// `LocalizationAccessibilityGuardTests` has to see at the point of use;
    /// the default action takes no name, so it adds nothing to translate.
    func test_theDefaultActionCarriesNoName() throws {
        let helper = try Self.block(after: "private func \(Self.helper)", in: try Self.editorSource())
        XCTAssertFalse(helper.contains("accessibilityAction(named:"))
    }

    // MARK: - Self-check: the scanner must be able to fail

    func test_scanner_reportsAHelperThatAttachesUnconditionally() throws {
        let fixture = """
        struct Fixture: View {
            private func withDefaultToggle(_ view: some View, _ row: Row) -> some View {
                view.accessibilityAction(.default) { onToggle(row.id, !row.item.visible) }
            }
        }
        """
        let helper = try Self.block(after: "private func withDefaultToggle", in: fixture)
        XCTAssertFalse(helper.contains("LayoutEditorModel.toggleAction("))
    }

    func test_scanner_reportsARowViewThatNeverComposesTheHelper() throws {
        let fixture = """
        struct Fixture: View {
            private func rowView(_ row: Row) -> some View {
                withRemove(withToggle(base, row), row, nil)
            }
        }
        """
        let rowView = try Self.block(after: "private func rowView", in: fixture)
        XCTAssertFalse(rowView.contains("withDefaultToggle("))
    }

    private enum GuardError: Error {
        case markerNotFound(String)
        case unbalancedBraces
    }
}

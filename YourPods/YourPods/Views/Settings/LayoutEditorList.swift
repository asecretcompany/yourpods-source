import SwiftUI

/// One row in a layout editor.
struct LayoutEditorRow: Identifiable {
    let id: String
    let item: LayoutItem
    let title: String
    let systemImage: String
    /// Reorderable but not hideable. The toggle renders disabled with an
    /// explanation rather than being absent, so the state is legible.
    var isPinned: Bool = false
    /// Whether this row can be permanently removed from the layout (as opposed
    /// to hidden). Only entries with no fixed catalog slot — today, only a
    /// podcast group section — are removable; removal is a distinct action from
    /// visibility and is never offered for a catalog entry.
    var isRemovable: Bool = false
}

/// Pure editing operations over a stored layout.
///
/// Separate from the view because the hard part is not the `List` — it is that
/// the user drags a *subset* of the array (foreign types are never shown) and
/// the result has to map back onto the whole thing without dropping what was
/// hidden from them.
enum LayoutEditorModel {

    /// Apply a `.onMove` over the editable rows to the full stored array.
    ///
    /// Editable entries are reordered among themselves; every other entry keeps
    /// its index. Dropping a foreign entry here would delete a section from the
    /// other client's screen on the next push.
    static func move(_ layout: [LayoutItem],
                     editableRowIDs: [String],
                     from source: IndexSet,
                     to destination: Int) -> [LayoutItem] {
        var order = editableRowIDs
        order.move(fromOffsets: source, toOffset: destination)
        guard order != editableRowIDs else { return layout }

        // First occurrence wins on a duplicate id, matching the reconciler's own
        // rule (`LayoutReconciler` collapses duplicates to the first). A plain
        // `uniqueKeysWithValues` init traps on a duplicate id; nothing upstream
        // of this pure function guarantees the array it is handed is already
        // deduplicated.
        let byID = Dictionary(layout.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let editableSlots = layout.indices.filter { editableRowIDs.contains(layout[$0].id) }

        var result = layout
        for (slot, id) in zip(editableSlots, order) {
            guard let item = byID[id] else { continue }
            result[slot] = item
        }
        return result
    }

    /// Set one entry's visibility, identified by `(type, param)`.
    /// Position is untouched: hiding is a flag, not a removal.
    static func setVisible(_ layout: [LayoutItem], id: String, visible: Bool) -> [LayoutItem] {
        layout.map { $0.id == id ? LayoutItem($0.type, visible: visible, param: $0.param) : $0 }
    }

    /// The closure both the Remove swipe button and the Remove
    /// `.accessibilityAction` invoke — `nil` when removal is not offered, so
    /// the row exposes no such affordance at all (not a disabled one) for
    /// VoiceOver to find.
    ///
    /// Extracted as a pure function because the view itself cannot be unit
    /// tested here — this project has no view-inspection dependency — so this
    /// function IS the removal wiring the view calls, not a stand-in for it.
    static func removeAction(for row: LayoutEditorRow, onRemove: ((String) -> Void)?) -> (() -> Void)? {
        guard row.isRemovable, let onRemove else { return nil }
        return { onRemove(row.id) }
    }

    /// The visibility closure, or `nil` for a pinned row.
    ///
    /// `nil` rather than a closure that returns early, because an
    /// `.accessibilityAction` attached unconditionally is ADVERTISED
    /// unconditionally — guarding inside the closure hides nothing from
    /// VoiceOver, it just makes the advertised action silent. The pinned row's
    /// toggle is already disabled on screen; this is the same statement to the
    /// accessibility tree.
    static func toggleAction(for row: LayoutEditorRow,
                             onToggle: @escaping (String, Bool) -> Void) -> (() -> Void)? {
        guard !row.isPinned else { return nil }
        return { onToggle(row.id, !row.item.visible) }
    }

    /// Move one position earlier, or `nil` at the top of the list.
    static func moveUpAction(for row: LayoutEditorRow,
                             in rows: [LayoutEditorRow],
                             onMove: @escaping (IndexSet, Int) -> Void) -> (() -> Void)? {
        guard let index = rows.firstIndex(where: { $0.id == row.id }), index > 0 else { return nil }
        return { onMove(IndexSet(integer: index), index - 1) }
    }

    /// Move one position later, or `nil` at the bottom of the list.
    ///
    /// The destination is `index + 2`, not `index + 1`: SwiftUI evaluates a
    /// move's destination against the array BEFORE the row is lifted out of it,
    /// so `+ 1` is the row's own slot and moves nothing. The asymmetry with
    /// `moveUpAction` is real, and getting it wrong fails silently rather than
    /// loudly — hence a test pinning both offsets.
    static func moveDownAction(for row: LayoutEditorRow,
                               in rows: [LayoutEditorRow],
                               onMove: @escaping (IndexSet, Int) -> Void) -> (() -> Void)? {
        guard let index = rows.firstIndex(where: { $0.id == row.id }),
              index < rows.count - 1 else { return nil }
        return { onMove(IndexSet(integer: index), index + 2) }
    }
}

/// A reorderable list with a visibility toggle per row.
///
/// Shared by the Home, tab bar and Quick Actions editors so the three cannot
/// drift in behavior or accessibility. `onRemove` is `nil` by default: only a
/// row with `isRemovable` true ever gets a remove affordance, so callers with no
/// removable rows (Tasks 13 and 14, today) pass nothing and inherit none.
struct LayoutEditorList<Footer: View>: View {
    let rows: [LayoutEditorRow]
    let onMove: (IndexSet, Int) -> Void
    let onToggle: (String, Bool) -> Void
    var onRemove: ((String) -> Void)?
    @ViewBuilder var footer: () -> Footer

    var body: some View {
        List {
            Section {
                ForEach(rows) { row in
                    rowView(row)
                }
                .onMove(perform: onMove)
            }
            footer()
        }
        .miniPlayerScrollInset()
        // `EditMode` / `\.editMode` do not exist on native macOS — this forces
        // iOS's reorder handles on without a separate Edit button, since this
        // list IS the dedicated editor screen. macOS shows drag reordering by
        // default with no equivalent gate needed.
        #if os(iOS)
        .environment(\.editMode, .constant(.active))
        #endif
    }

    // MARK: - Row

    @ViewBuilder
    private func rowView(_ row: LayoutEditorRow) -> some View {
        // Computed once and shared by the swipe button and the accessibility
        // action below, so the two affordances can never drift apart on
        // whether removal is offered.
        let removal = LayoutEditorModel.removeAction(for: row, onRemove: onRemove)

        let base = HStack {
            Image(systemName: row.systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 28)
            Text(row.title)
            Spacer()
            // An empty label VIEW, never `Toggle("")`. The string form extracts a
            // degenerate "" key into the catalog, and every unrelated control that
            // happens to want no label then shares that one entry, one comment and
            // one translation. Nothing is lost for VoiceOver: this control is
            // `.labelsHidden()` and the row carries the real label below.
            Toggle(isOn: Binding(
                get: { row.item.visible },
                set: { onToggle(row.id, $0) }
            )) {
                EmptyView()
            }
            .labelsHidden()
            .disabled(row.isPinned)
        }
        // MARK: VoiceOver
        // Reorder lists are a known VoiceOver weak spot, so each row carries
        // explicit move actions as well as its label, and removal gets its own
        // named action because a swipe action is not reachable by VoiceOver at
        // all.
        //
        // Every one of those actions is attached CONDITIONALLY, via the
        // `with…` helpers below. An `.accessibilityAction` guarded inside its
        // closure is still advertised: VoiceOver lists it, the user selects it,
        // and nothing happens. Observed on the simulator when this was written
        // the other way — the pinned Settings row offered "Hide" while its own
        // hint said it could not be hidden, and the first row of every editor
        // offered a "Move up" that did nothing.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.rowLabel(row))
        .accessibilityHint(Self.rowHint(row))
        .swipeActions(edge: .trailing) {
            if let removal {
                Button(role: .destructive, action: removal) {
                    Label(Self.removeTitle, systemImage: "trash")
                }
            }
        }
        #if os(macOS)
        // A Mac list row has no swipe: right-click, or touch and hold on a touch display, removes it.
        .contextMenu {
            if let removal {
                Button(role: .destructive, action: removal) {
                    Label(Self.removeTitle, systemImage: "trash")
                }
            }
        }
        #endif

        withRemove(withToggle(withMoveDown(withMoveUp(withDefaultToggle(base, row), row), row), row), row, removal)
    }

    // MARK: - Conditional accessibility actions
    //
    // One small helper per action rather than one generic one: each keeps its
    // own string literal at the point of use, which is what
    // `LocalizationAccessibilityGuardTests` scans for. A generic
    // `action(_:named:_:)` taking the title as a parameter would pass a
    // variable to `.accessibilityAction(named:)` and make all four rows
    // invisible to that guard — a hole exactly like one an earlier change opened.

    @ViewBuilder
    private func withMoveUp(_ view: some View, _ row: LayoutEditorRow) -> some View {
        if let run = LayoutEditorModel.moveUpAction(for: row, in: rows, onMove: onMove) {
            view.accessibilityAction(named: String(localized: "layout.editor.moveUp",
                                                   defaultValue: "Move up",
                                                   comment: "VoiceOver action that moves a list item one position earlier."),
                                     run)
        } else {
            view
        }
    }

    @ViewBuilder
    private func withMoveDown(_ view: some View, _ row: LayoutEditorRow) -> some View {
        if let run = LayoutEditorModel.moveDownAction(for: row, in: rows, onMove: onMove) {
            view.accessibilityAction(named: String(localized: "layout.editor.moveDown",
                                                   defaultValue: "Move down",
                                                   comment: "VoiceOver action that moves a list item one position later."),
                                     run)
        } else {
            view
        }
    }

    /// The DEFAULT action — what a VoiceOver double tap actually runs.
    ///
    /// Without it `rowHint` is a promise the row cannot keep. `rowView` is a
    /// bare `HStack` whose only control is a `labelsHidden()` `Toggle` behind a
    /// `Spacer`, and the row is `.accessibilityElement(children: .ignore)`, so
    /// the toggle is not reachable and the element has no default activation at
    /// all. Only the four NAMED rotor actions worked, while every non-pinned
    /// row's hint said "Double tap to show or hide this item".
    ///
    /// Conditional for the same reason as every other helper here, and
    /// deliberately routed through the same
    /// `LayoutEditorModel.toggleAction(for:onToggle:)` as the named Show/Hide
    /// action so the two can never disagree about which rows can toggle. A
    /// pinned row keeps no default action: its hint already says it can be
    /// moved but not hidden, and an advertised action that silently does
    /// nothing is the exact failure this file's other helpers exist to avoid.
    ///
    /// Nameless by construction — the default action takes no title — so it
    /// adds no string for `LocalizationAccessibilityGuardTests` to scan.
    @ViewBuilder
    private func withDefaultToggle(_ view: some View, _ row: LayoutEditorRow) -> some View {
        if let run = LayoutEditorModel.toggleAction(for: row, onToggle: onToggle) {
            view.accessibilityAction(.default, run)
        } else {
            view
        }
    }

    @ViewBuilder
    private func withToggle(_ view: some View, _ row: LayoutEditorRow) -> some View {
        if let run = LayoutEditorModel.toggleAction(for: row, onToggle: onToggle) {
            view.accessibilityAction(named: Self.toggleActionTitle(row), run)
        } else {
            view
        }
    }

    @ViewBuilder
    private func withRemove(_ view: some View, _ row: LayoutEditorRow, _ removal: (() -> Void)?) -> some View {
        if let removal {
            view.accessibilityAction(named: Self.removeTitle, removal)
        } else {
            view
        }
    }

    /// VoiceOver hint for a row, by whether its toggle is operable.
    ///
    /// A named helper rather than a ternary inline in the modifier chain: the
    /// accessibility-copy guard scans line by line, so a multi-line ternary
    /// hides its `String(localized:)` arms from it and reads as an unlocalized
    /// `String`. Extracting it makes the localization visible to the guard
    /// instead of requiring an allowlist entry that waves the whole expression
    /// through.
    private static func rowHint(_ row: LayoutEditorRow) -> String {
        if row.isPinned {
            return String(localized: "layout.editor.pinnedHint",
                          defaultValue: "This item can be reordered but not hidden",
                          comment: "VoiceOver hint on a layout editor row the user may move but not switch off.")
        }
        #if os(macOS)
        return String(localized: "Shows or hides this item")
        #else
        return String(localized: "layout.editor.toggleHint",
                      defaultValue: "Double tap to show or hide this item",
                      comment: "VoiceOver hint on a layout editor row the user may switch on or off.")
        #endif
    }

    /// Name of the show/hide VoiceOver action, by current state. Named for the
    /// same reason as `rowHint(_:)`.
    private static func toggleActionTitle(_ row: LayoutEditorRow) -> String {
        row.item.visible
            ? String(localized: "layout.editor.hide", defaultValue: "Hide",
                     comment: "VoiceOver action that switches a layout item off.")
            : String(localized: "layout.editor.show", defaultValue: "Show",
                     comment: "VoiceOver action that switches a layout item on.")
    }

    private static var removeTitle: String {
        String(localized: "layout.editor.remove", defaultValue: "Remove",
               comment: "Destructive action that permanently removes a layout editor row the user added themselves, such as a podcast group section — as opposed to hiding it, which keeps it in place. Shown as a swipe action and as a VoiceOver action; only offered for rows the user can remove.")
    }

    private static func rowLabel(_ row: LayoutEditorRow) -> String {
        row.item.visible
            ? String(localized: "layout.editor.rowShown", defaultValue: "\(row.title), shown",
                     comment: "VoiceOver label for a layout editor row that is currently switched on. Argument 1 is the item's name.")
            : String(localized: "layout.editor.rowHidden", defaultValue: "\(row.title), hidden",
                     comment: "VoiceOver label for a layout editor row that is currently switched off. Argument 1 is the item's name.")
    }
}

import SwiftUI

/// Editor for CarPlay's Now Playing control row.
///
/// Unlike the tab bar's cap, three is fixed everywhere CarPlay runs — there is
/// no per-platform variant to read — so `canEnable`/`overflowRows` bake in
/// `CarPlayControlType.maxVisible` rather than taking a `capped` parameter.
struct CarPlayControlsSettingsView: View {
    @Environment(SettingsManager.self) private var settingsManager
    @State private var capAlert = false

    var body: some View {
        let layout = settingsManager.carPlayControlsLayout
        let rows = Self.rows(layout: layout)
        let overflow = Self.overflowRows(layout: layout)

        LayoutEditorList(
            rows: rows,
            onMove: { source, destination in
                settingsManager.carPlayControlsLayout = LayoutEditorModel.move(
                    layout, editableRowIDs: rows.map(\.id), from: source, to: destination)
            },
            onToggle: { id, visible in
                // Blocked with an explanation rather than silently dropped: a
                // toggle that flips back is indistinguishable from a bug.
                guard !visible || Self.canEnable(id, in: layout) else {
                    capAlert = true
                    return
                }
                settingsManager.carPlayControlsLayout = LayoutEditorModel.setVisible(layout, id: id, visible: visible)
            },
            footer: {
                if !overflow.isEmpty {
                    Section {
                        ForEach(overflow) { row in
                            Label(row.title, systemImage: row.systemImage)
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text(String(localized: "carplay.layout.overflowHeader",
                                    defaultValue: "Under More in CarPlay",
                                    comment: "Heading above the CarPlay controls not chosen for the three-button row. They are still reachable behind the system's own More button — nothing here is switched off in the car."))
                    } footer: {
                        Text(String(localized: "carplay.layout.overflowFooter",
                                    defaultValue: "CarPlay shows three controls at a time. These are still available — tap More to reach them.",
                                    comment: "Explains that controls not chosen for the three-button row are not disabled, only moved behind CarPlay's built-in More button."))
                    }
                }
            }
        )
        .navigationTitle(String(localized: "settings.carplay.layout",
                                defaultValue: "CarPlay",
                                comment: "Title of the settings screen where the user chooses which three controls appear on CarPlay's Now Playing screen and in what order."))
        .alert(String(localized: "carplay.layout.capTitle",
                      defaultValue: "Three Controls Maximum",
                      comment: "Title of an alert shown when the user tries to switch on a fourth CarPlay control."),
               isPresented: $capAlert) {
            Button(String(localized: "common.ok", defaultValue: "OK",
                          comment: "Button that dismisses an informational alert.")) {}
        } message: {
            Text(String(localized: "carplay.layout.capMessage",
                        defaultValue: "CarPlay shows three controls at a time. Switch one off to make room for this one.",
                        comment: "Body of the alert explaining the CarPlay three-control limit and what to do about it."))
        }
    }

    // MARK: - Pure

    /// Rows for every recognized CarPlay control. Unlike the tab bar, nothing
    /// here is platform-restricted or pinned — every control can be switched
    /// off, and every control this build recognizes is offered.
    static func rows(layout: [LayoutItem]) -> [LayoutEditorRow] {
        layout.compactMap { item in
            guard let type = CarPlayControlType(rawValue: item.type) else { return nil }
            return LayoutEditorRow(id: item.id, item: item,
                                   title: String(localized: type.title),
                                   systemImage: type.icon)
        }
    }

    /// Whether switching this entry on would exceed the three-visible cap.
    ///
    /// Counts known-type visible entries only, mirroring the tab bar's own
    /// rule: a foreign entry (synced from a build that added a tenth control)
    /// draws nothing in the row and must not consume a slot the driver cannot
    /// see used.
    static func canEnable(_ id: String, in layout: [LayoutItem]) -> Bool {
        guard let entry = layout.first(where: { $0.id == id }) else { return false }
        if entry.visible { return true }   // already on; hiding is never blocked
        let visibleKnownCount = layout.filter { $0.visible && CarPlayControlType(rawValue: $0.type) != nil }.count
        return visibleKnownCount < CarPlayControlType.maxVisible
    }

    /// Controls that will live under CarPlay's "more" button.
    ///
    /// Delegates to `CarPlayControlRow.resolve(_:)` rather than re-deriving
    /// the split, so the settings screen and the car can never disagree about
    /// which controls are in the row versus behind "more".
    static func overflowRows(layout: [LayoutItem]) -> [LayoutEditorRow] {
        let overflow = CarPlayControlRow.resolve(layout).overflow
        // First occurrence wins on a duplicate type, matching the reconciler's
        // own rule (`LayoutReconciler` collapses duplicates to the first) and
        // the identical defense `LayoutEditorModel.move` already carries. A
        // plain `uniqueKeysWithValues` init TRAPS on a duplicate; nothing
        // upstream of this pure function guarantees the array it is handed is
        // deduplicated, and a trap is not an option under "log and continue".
        let byType = Dictionary(
            rows(layout: layout).compactMap { row in
                CarPlayControlType(rawValue: row.item.type).map { ($0, row) }
            },
            uniquingKeysWith: { first, _ in first }
        )
        return overflow.compactMap { byType[$0] }
    }
}

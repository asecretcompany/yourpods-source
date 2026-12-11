import SwiftUI

/// Editor for the Home screen's Quick Action buttons.
///
/// Writes go through `SettingsManager.quickActionsLayout`'s setter, which is what marks
/// the row as deliberately edited — the only thing that lets `quickActionButtons` sync
/// out from this device.
struct QuickActionsSettingsView: View {
    @Environment(SettingsManager.self) private var settingsManager

    var body: some View {
        let layout = settingsManager.quickActionsLayout
        let rows = Self.rows(layout: layout)

        LayoutEditorList(
            rows: rows,
            onMove: { source, destination in
                settingsManager.quickActionsLayout = LayoutEditorModel.move(
                    layout, editableRowIDs: rows.map(\.id), from: source, to: destination)
            },
            onToggle: { id, visible in
                settingsManager.quickActionsLayout = LayoutEditorModel.setVisible(layout, id: id, visible: visible)
            },
            footer: { EmptyView() }
        )
        .navigationTitle(String(localized: "settings.quickActions",
                                defaultValue: "Quick Actions",
                                comment: "Title of the settings screen where the user chooses which shortcut buttons appear on Home."))
    }

    // MARK: - Pure

    static func rows(layout: [LayoutItem]) -> [LayoutEditorRow] {
        layout.compactMap { item in
            guard let action = QuickActionType(rawValue: item.type) else { return nil }
            return LayoutEditorRow(id: item.id, item: item,
                                   title: String(localized: action.title),
                                   systemImage: action.icon)
        }
    }
}

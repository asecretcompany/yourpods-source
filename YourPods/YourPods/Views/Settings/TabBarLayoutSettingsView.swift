import SwiftUI

/// Editor for the tab bar.
struct TabBarLayoutSettingsView: View {
    @Environment(\.navigationPresentation) private var navigationPresentation
    @Environment(SettingsManager.self) private var settingsManager
    // Read through the optional key: a missing key reads nil
    // and hides the Ultra row, where a missing `@Observable` manager would trap.
    @Environment(\.ultraStore) private var ultraStore

    var body: some View {
        let layout = settingsManager.navItemsLayout
        let context = NavLayout.RenderContext(ultra: ultraStore?.isEnabled ?? false)
        let rows = Self.rows(layout: layout, context: context)
        let overflow = Self.overflowRows(layout: layout, capped: navigationPresentation.capacity, context: context)

        LayoutEditorList(
            rows: rows,
            onMove: { source, destination in
                settingsManager.navItemsLayout = LayoutEditorModel.move(
                    layout, editableRowIDs: rows.map(\.id), from: source, to: destination)
            },
            onToggle: { id, visible in
                // Never blocked: on an iPhone, a screen switched on past the tab bar's five lives in the list a long press on
                // Home opens, as the web's phone layout puts it under "More".
                settingsManager.navItemsLayout = LayoutEditorModel.setVisible(layout, id: id, visible: visible)
            },
            footer: {
                if !overflow.isEmpty {
                    Section {
                        ForEach(overflow) { row in
                            Label(row.title, systemImage: row.systemImage)
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text(String(localized: "tabbar.layout.overflowHeader",
                                    defaultValue: "Not Shown in This Tab Bar",
                                    comment: "Heading above enabled destinations that do not fit the current compact tab bar."))
                    } footer: {
                        Text(String(localized: "tabbar.layout.overflowFooter",
                                    defaultValue: "This tab bar shows five destinations. These are still on: touch and hold Home to open them. They also appear in the sidebar and on the web. Drag the list above to change which five show here.",
                                    comment: "Explains that enabled destinations beyond the compact tab bar capacity stay on: the user opens them by touching and holding the Home tab, and they also appear in the sidebar and on the web."))
                    }
                }
            }
        )
        .navigationTitle(String(localized: "settings.tabbar.layout",
                                defaultValue: "Tab Bar",
                                comment: "Title of the settings screen where the user chooses which tabs appear at the bottom of the app and in what order."))
    }

    // MARK: - Pure

    /// Rows for destinations this user can draw only. `playlists` and `stats` are
    /// stored and ordered but never offered: a toggle that enables nothing on
    /// this device would be worse than no toggle. The same holds for `ultra`
    /// without the add-on, with a sharper edge: the toggle would push
    /// `visible: false` to web for an account that later gains Ultra.
    static func rows(layout: [LayoutItem], context: NavLayout.RenderContext) -> [LayoutEditorRow] {
        layout.compactMap { item in
            guard let destination = TabDestination(rawValue: item.type),
                  NavLayout.isRenderable(destination, in: context) else { return nil }
            return LayoutEditorRow(id: item.id, item: item,
                                   title: String(localized: destination.title),
                                   systemImage: destination.systemImage,
                                   isPinned: destination == TabDestination.pinned)
        }
    }

    /// Switched-on destinations the cap is not showing on this device.
    static func overflowRows(layout: [LayoutItem], capped: Int?,
                             context: NavLayout.RenderContext) -> [LayoutEditorRow] {
        let hidden = Set(NavLayout.overflow(from: layout, capped: capped, context: context))
        return rows(layout: layout, context: context).filter { row in
            TabDestination(rawValue: row.item.type).map(hidden.contains) ?? false
        }
    }
}

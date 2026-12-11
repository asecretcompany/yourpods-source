import SwiftUI

/// Editor for the Home screen's sections.
struct HomeLayoutSettingsView: View {
    @Environment(SettingsManager.self) private var settingsManager
    @Environment(\.ultraStore) private var ultraStore

    var body: some View {
        @Bindable var editableSettings = settingsManager
        let layout = settingsManager.homeSectionsLayout
        let names = groupNames
        let rows = Self.rows(layout: layout, groupNames: names,
                             context: NavLayout.RenderContext(ultra: ultraStore?.isEnabled ?? false))
        let addable = Self.addableGroups(layout: layout, groups: groups)

        LayoutEditorList(
            rows: rows,
            onMove: { source, destination in
                settingsManager.homeSectionsLayout = LayoutEditorModel.move(
                    layout, editableRowIDs: rows.map(\.id), from: source, to: destination)
            },
            onToggle: { id, visible in
                settingsManager.homeSectionsLayout = LayoutEditorModel.setVisible(layout, id: id, visible: visible)
            },
            onRemove: { id in
                // Only group rows are ever `isRemovable`, so `param` is that
                // group's id. removeGroup is the ONLY route by which a section
                // leaves the layout — never automatic cleanup.
                guard let param = rows.first(where: { $0.id == id })?.item.param else { return }
                settingsManager.homeSectionsLayout = Self.removeGroup(id: param, from: layout)
            },
            footer: {
                Section {
                    Toggle(isOn: $editableSettings.showTopShowsOnHome) {
                        Text(TopShowsSection.title)
                    }
                }
                // The What's New card: off hides the whole card, news included.
                Section {
                    Toggle(isOn: $editableSettings.showWhatsNewOnHome) {
                        Text(WhatsNewCopy.title)
                    }
                } footer: {
                    Text(WhatsNewCopy.showOnHomeFooter)
                }
                if !addable.isEmpty {
                    Section {
                        ForEach(addable, id: \.0) { id, name in
                            Button {
                                settingsManager.homeSectionsLayout = Self.addGroup(id: id, to: layout)
                            } label: {
                                Label(name, systemImage: "plus.circle")
                            }
                            .accessibilityLabel(String(localized: "home.layout.addGroup",
                                                        defaultValue: "Add a section for \(name)",
                                                        comment: "Button that adds a Home section showing the latest episodes from one of the user's own podcast groups. Argument 1 is the group's name, which the user chose."))
                        }
                    } header: {
                        Text(String(localized: "home.layout.addGroupHeader",
                                    defaultValue: "Add a Group Section",
                                    comment: "Heading above a list of the user's podcast groups they can add to their Home screen as sections."))
                    }
                }
                if rows.count > 20 {
                    // Advisory, not a limit — there is no hard cap.
                    Text(String(localized: "home.layout.longHomeAdvisory",
                                defaultValue: "A long Home screen may scroll more slowly.",
                                comment: "Gentle, non-blocking note shown when the user has added a lot of sections to their Home screen. It is advice, not an error — nothing is prevented."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        )
        .navigationTitle(String(localized: "settings.home.layout",
                                defaultValue: "Home Screen",
                                comment: "Title of the settings screen where the user chooses which sections appear on Home and in what order."))
    }

    private var groups: [(String, String)] {
        guard let profileId = settingsManager.activeProfileId else { return [] }
        return PodcastGroup.loadGroups(forProfileId: profileId).map { ($0.id, $0.name) }
    }

    private var groupNames: [String: String] { Self.groupNames(from: groups) }

    /// Name lookup keyed by group id, tolerant of duplicate ids.
    ///
    /// `PodcastGroup.loadGroups` decodes `[PodcastGroup]` straight from
    /// UserDefaults and enforces nothing about `id` uniqueness — `saveGroups`
    /// writes back whatever array it is handed, and groups arrive by sync. So a
    /// duplicate id is representable, and `Dictionary(uniqueKeysWithValues:)`
    /// would not degrade on one: it traps, taking the whole Settings screen
    /// with it. First occurrence wins, matching `LayoutEditorModel.move`'s
    /// duplicate rule and `NavLayout`'s destination dedupe.
    static func groupNames(from groups: [(String, String)]) -> [String: String] {
        Dictionary(groups, uniquingKeysWith: { first, _ in first })
    }

    // MARK: - Pure row construction

    /// Rows for the renderable entries only. Foreign types are stored, ordered
    /// and re-emitted, but never offered: a toggle that enables nothing is worse
    /// than no toggle. The Ultra allowance section is offered only for an account
    /// with Ultra; for any other it stays stored and visible.
    static func rows(layout: [LayoutItem], groupNames: [String: String],
                     context: NavLayout.RenderContext) -> [LayoutEditorRow] {
        layout.compactMap { item in
            guard let type = HomeSectionType.renderable(item),
                  HomeSectionType.isRenderable(type, in: context) else { return nil }
            return LayoutEditorRow(id: item.id, item: item,
                                   title: title(for: item, type: type, groupNames: groupNames),
                                   systemImage: icon(for: type),
                                   isRemovable: type == .group)
        }
    }

    private static func title(for item: LayoutItem,
                              type: HomeSectionType,
                              groupNames: [String: String]) -> String {
        switch type {
        case .recentlyUpdated:
            return String(localized: "home.section.recentlyUpdated", defaultValue: "Recently Updated",
                          comment: "Name of the Home section showing the newest episodes across all the user's shows.")
        case .nowPlaying:
            return String(localized: "home.section.nowPlaying", defaultValue: "Now Playing",
                          comment: "Name of the Home section showing the episode currently playing.")
        case .quickActions:
            return String(localized: "home.section.quickActions", defaultValue: "Quick Actions",
                          comment: "Name of the Home section holding shortcut buttons such as Refresh and Add Podcast.")
        case .filter:
            // Reuse the Library's own localized name — the two screens must not
            // disagree about what a filter is called.
            return HomeSectionType.libraryFilter(forParam: item.param)?.displayName ?? item.param
        case .ultraAllowance:
            return UltraPageCopy.allowanceHeading
        case .group:
            // An unresolved UUID still gets a row so the user can remove it
            // deliberately. Never show the raw UUID.
            return groupNames[item.param] ?? String(localized: "home.section.unknownGroup",
                                                     defaultValue: "Group (not on this device)",
                                                     comment: "Row label for a Home section pointing at a podcast group this device does not know about — usually a group made on another device that has not synced yet. Keep it short.")
        }
    }

    private static func icon(for type: HomeSectionType) -> String {
        switch type {
        case .recentlyUpdated: return "sparkles"
        case .nowPlaying:      return "play.circle"
        case .quickActions:    return "bolt"
        case .filter:          return "line.3.horizontal.decrease.circle"
        case .group:           return "folder.fill"
        case .ultraAllowance:  return "gauge.with.dots.needle.33percent"
        }
    }

    // MARK: - Group sections

    /// Groups not yet on Home. A group may appear at most once.
    static func addableGroups(layout: [LayoutItem], groups: [(String, String)]) -> [(String, String)] {
        let present = Set(layout.filter { $0.type == "group" }.map(\.param))
        return groups.filter { !present.contains($0.0) }
    }

    /// Appended visible: adding one is a deliberate user action, so it should
    /// appear immediately.
    static func addGroup(id: String, to layout: [LayoutItem]) -> [LayoutItem] {
        layout + [LayoutItem("group", visible: true, param: id)]
    }

    /// The ONLY route by which a group section leaves a layout — a deliberate
    /// user action. Never on the render path, and never as automatic cleanup of
    /// an unresolved UUID.
    static func removeGroup(id: String, from layout: [LayoutItem]) -> [LayoutItem] {
        layout.filter { !($0.type == "group" && $0.param == id) }
    }
}

import SwiftUI

/// CRUD screen for managing podcast groups (create, rename, delete, reorder).
struct ManageGroupsView: View {
    @Environment(SettingsManager.self) private var settingsManager
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(\.dismiss) private var dismiss
    
    @State private var groups: [PodcastGroup] = []
    @State private var showAddGroup = false
    @State private var editingGroup: PodcastGroup? = nil
    @State private var newGroupName = ""
    @State private var newGroupIcon = "folder.fill"
    @State private var genrePreview: GenrePreview?
    @State private var showGenreConfirmation = false
    @State private var genreOrganizationStatus: String?
    @State private var didOpenGenrePreview = false

    /// Opens with the genre preview and its confirmation already asked (the groups tip's "Organize by Genre").
    private let opensGenrePreview: Bool

    init(opensGenrePreview: Bool = false) {
        self.opensGenrePreview = opensGenrePreview
    }

    private struct GenrePreview {
        let profileId: String?
        let count: Int
    }

    private var profileId: String {
        settingsManager.activeProfileId ?? "global"
    }
    
    private static let iconOptions = [
        "folder.fill", "star.fill", "heart.fill", "bolt.fill",
        "flame.fill", "leaf.fill", "book.fill", "mic.fill",
        "headphones", "sparkles", "globe", "desktopcomputer",
        "gamecontroller.fill", "theatermasks.fill", "sportscourt.fill",
        "newspaper.fill", "brain.head.profile", "waveform"
    ]
    
    var body: some View {
        NavigationStack {
            groupList
                .navigationTitle("Manage Groups")
                .inlineNavigationBarTitle()
                .toolbar { toolbarContent }
                .onAppear {
                    loadGroups()
                    // The groups tip's "Organize by Genre": the existing preview and its confirmation, asked once.
                    if opensGenrePreview && !didOpenGenrePreview {
                        didOpenGenrePreview = true
                        previewGenreOrganization()
                    }
                }
                .onChange(of: podcastManager.groupLibraryRevision) { loadGroups() }
                .onChange(of: profileId) {
                    showGenreConfirmation = false
                    genrePreview = nil
                    genreOrganizationStatus = nil
                    showAddGroup = false
                    editingGroup = nil
                    loadGroups()
                }
                .alert(Self.organizeTitle, isPresented: $showGenreConfirmation, presenting: genrePreview) { preview in
                    Button("Cancel", role: .cancel) {}
                    Button(String(localized: "library.groups.organizeConfirm", defaultValue: "Organize",
                                  comment: "Confirmation button to file ungrouped shows by genre.")) {
                        organizeByGenre(preview)
                    }
                } message: { preview in
                    Text(String(localized: "library.groups.organizePreview",
                                defaultValue: "\(preview.count) ungrouped shows can be filed using their feed genres.",
                                comment: "Confirmation message before existing shows are organized by feed genre. Argument 1 is the count."))
                }
                // Both editors were `.alert`s, which can only host a
                // TextField + buttons — there was structurally no way to fit an
                // icon grid in either one. Promoted to `.sheet`s so BOTH create
                // and rename can choose an icon; create previously always wrote
                // "folder.fill" regardless of the (declared, unused) icon list.
                .sheet(isPresented: $showAddGroup) {
                    GroupEditorSheet(
                        title: String(localized: "New Group", comment: "Title of the sheet for creating a new podcast group."),
                        name: $newGroupName,
                        iconName: $newGroupIcon,
                        onSave: { createGroup(); showAddGroup = false },
                        onCancel: { showAddGroup = false }
                    )
                }
                .sheet(item: $editingGroup) { group in
                    GroupEditorSheet(
                        title: String(localized: "Edit Group", comment: "Title of the sheet for renaming/re-iconing an existing podcast group."),
                        name: $newGroupName,
                        iconName: $newGroupIcon,
                        onSave: { saveEditedGroup(group) },
                        onCancel: { editingGroup = nil }
                    )
                }
            #if os(macOS)
            .frame(minWidth: 400, minHeight: 350)
            #endif
        }
    }
    
    private var groupList: some View {
        List {
            Section {
                Button {
                    previewGenreOrganization()
                } label: {
                    Label(Self.organizeTitle, systemImage: "folder.badge.plus")
                }

                if let genreOrganizationStatus {
                    Text(genreOrganizationStatus)
                        .foregroundStyle(.secondary)
                }
            }
            if groups.isEmpty {
                ContentUnavailableView(
                    "No Groups",
                    systemImage: "folder.badge.plus",
                    description: Text("Create groups to organize your podcast library.")
                )
            } else {
                ForEach(groups) { group in
                    groupRow(group)
                        #if os(macOS)
                        // Swipe-to-delete is the only other way, and a Mac has no swipe on a list row:
                        // right-click, or touch and hold on a touch display, opens this.
                        .contextMenu {
                            Button(role: .destructive) {
                                deleteGroup(group)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                        .accessibilityAction(named: "Delete") {
                            deleteGroup(group)
                        }
                        #endif
                }
                .onDelete(perform: deleteGroups)
                .onMove(perform: moveGroups)
            }
        }
    }
    
    private static var organizeTitle: String {
        String(localized: "library.groups.organizeByGenre", defaultValue: "Organize Ungrouped Shows by Genre",
               comment: "Manage Groups action and alert title that offer to file ungrouped podcasts into folders using their RSS genres.")
    }

    private static var organizeUnavailable: String {
        String(localized: "library.groups.organizeUnavailable",
               defaultValue: "Your folders couldn’t be saved. Your subscriptions are still available. Try organizing again later.",
               comment: "Displayed when the existing library could not be organized. Podcast subscriptions remain available.")
    }

    private func previewGenreOrganization() {
        guard let count = podcastManager.genreOrganizationPreview() else {
            showGenreStatus(Self.organizeUnavailable)
            return
        }
        guard count > 0 else {
            showGenreStatus(String(localized: "library.groups.organizeEmpty",
                                   defaultValue: "No ungrouped shows with a feed genre are available to organize.",
                                   comment: "Displayed when there are no ungrouped subscribed shows with genre information."))
            return
        }
        genrePreview = GenrePreview(profileId: podcastManager.activeProfileId, count: count)
        showGenreConfirmation = true
    }

    private func organizeByGenre(_ preview: GenrePreview) {
        guard let count = podcastManager.organizeUngroupedShowsByGenre(forProfile: preview.profileId) else {
            showGenreStatus(Self.organizeUnavailable)
            return
        }
        TipsCenter.shared.featureUsed(.groups)
        showGenreStatus(String(localized: "library.groups.organizeResult", defaultValue: "Filed \(count) shows by genre.",
                               comment: "Result after organizing. Argument 1 is the number of shows successfully filed."))
    }

    private func showGenreStatus(_ message: String) {
        genreOrganizationStatus = message
        AccessibilityNotification.Announcement(message).post()
    }

    private func groupRow(_ group: PodcastGroup) -> some View {
        Button {
            editingGroup = group
            newGroupName = group.name
            newGroupIcon = group.iconName ?? "folder.fill"
        } label: {
            HStack(spacing: 12) {
                Image(systemName: group.iconName ?? "folder.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 32)
                
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.name)
                        .font(.body.weight(.medium))
                    
                    let count = podcastManager.subscriptions.filter { $0.groupId == group.id }.count
                    Text(String(localized: "library.group.podcastCount",
                                defaultValue: "\(count) podcasts",
                                comment: "How many podcasts are in a group, shown under the group name. Argument 1 is the count. Plural rules live in the catalog."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                
                Spacer()
                
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .tint(.primary)
    }
    
    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { dismiss() }
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                newGroupName = ""
                newGroupIcon = "folder.fill"
                showAddGroup = true
            } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel(String(localized: "a11y.groups.newGroup",
                                       defaultValue: "New Group",
                                       comment: "VoiceOver name for the button that creates a new podcast group."))
            .macTooltip(String(localized: "a11y.groups.newGroup", defaultValue: "New Group"))
        }
    }
    
    private func loadGroups() {
        groups = PodcastGroup.loadGroups(forProfileId: profileId)
    }

    /// Runs one edit against the saved list and shows the result.
    private func edit(_ change: (inout ManageGroupsEditor) -> Void) {
        var editor = ManageGroupsEditor(profileId: profileId)
        change(&editor)
        groups = editor.groups
        podcastManager.groupLibraryDidChange()
    }

    private func createGroup() {
        let trimmed = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Previously always "folder.fill" — `newGroupIcon` is now
        // reachable and settable via `GroupEditorSheet`'s icon grid.
        let icon = newGroupIcon
        edit { $0.create(name: trimmed, icon: icon) }
        TipsCenter.shared.featureUsed(.groups)
    }

    private func saveEditedGroup(_ editing: PodcastGroup) {
        defer { editingGroup = nil }
        let trimmed = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let icon = newGroupIcon
        edit { $0.rename(id: editing.id, to: trimmed, icon: icon) }
    }
    
    private func deleteGroup(_ group: PodcastGroup) {
        guard let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        deleteGroups(at: IndexSet(integer: index))
    }

    private func deleteGroups(at offsets: IndexSet) {
        // Clear groupId on all podcasts in the deleted groups. A person's act, so it goes through `setGroupFromUser`: ungrouping
        // the last grouped show is what lets the next assignments push be an empty replace.
        let deletedIds = Set(offsets.map { groups[$0].id })
        podcastManager.setGroupFromUser(nil, for: podcastManager.subscriptions.filter { deletedIds.contains($0.groupId ?? "") })
        // The server keeps its assignment rows for a deleted folder unless a person's deletion says to take them away.
        podcastManager.recordGroupsDeletedByUser(deletedIds, profileId: profileId)
        var outcome = (hadGroups: false, nowEmpty: false)
        edit { outcome = $0.delete(ids: deletedIds) }
        if outcome.hadGroups && outcome.nowEmpty {
            // The only legitimate source of `allowEmpty: true` on the next
            // `POST /groups/sync` — see `PodcastManager.syncGroupsPushThenPull`.
            // A durable flag because this view only writes UserDefaults; the
            // actual push happens later, out-of-process, via the sync orchestrator.
            podcastManager.recordGroupsDeliberatelyEmptied(profileId: profileId)
        }
        try? podcastManager.saveContext()
    }
    
    private func moveGroups(from source: IndexSet, to destination: Int) {
        let shown = groups
        edit { $0.move(from: source, to: destination, in: shown) }
    }

    // MARK: - Icon picker sheet

    /// Name + icon editor shared by both create and rename. Replaces the two
    /// `.alert`s, which — being alerts — could only ever host a `TextField`:
    /// there was no way to fit `iconOptions` (declared, never referenced) into
    /// either one, so create always wrote `"folder.fill"` and rename couldn't
    /// change it either.
    private struct GroupEditorSheet: View {
        let title: String
        @Binding var name: String
        @Binding var iconName: String
        let onSave: () -> Void
        let onCancel: () -> Void

        private let columns = [GridItem(.adaptive(minimum: 56), spacing: 12)]

        var body: some View {
            NavigationStack {
                Form {
                    Section {
                        TextField("Group Name", text: $name)
                    }
                    Section {
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(ManageGroupsView.iconOptions, id: \.self) { icon in
                                iconButton(icon)
                            }
                        }
                        .padding(.vertical, 4)
                    } header: {
                        Text(String(localized: "library.group.chooseIcon", defaultValue: "Choose Icon",
                                    comment: "Section header above the icon grid when creating or renaming a podcast group."))
                    }
                }
                .navigationTitle(title)
                .inlineNavigationBarTitle()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        AdaptiveToolbarButton("Cancel", systemImage: "xmark", semantic: .cancel) { onCancel() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        AdaptiveToolbarButton("Save", systemImage: "checkmark", semantic: .confirm) { onSave() }
                            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 420, minHeight: 420)
            #endif
        }

        private func iconButton(_ icon: String) -> some View {
            let isSelected = icon == iconName
            return Button {
                iconName = icon
            } label: {
                Image(systemName: icon)
                    .font(.title2)
                    .frame(width: 52, height: 52)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(isSelected ? Color.accentColor.opacity(0.2) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
                    )
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Self.accessibilityLabel(forIcon: icon))
            .macTooltip(Self.accessibilityLabel(forIcon: icon))
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        }

        /// A VoiceOver-legible name for each SF Symbol option — reading the raw
        /// symbol name ("desktopcomputer", "brain.head.profile") aloud would be
        /// unusable. Falls back to the raw name for a future icon added to
        /// `iconOptions` without a matching case here, rather than crashing or
        /// reading nothing.
        private static func accessibilityLabel(forIcon icon: String) -> String {
            switch icon {
            case "folder.fill":
                return String(localized: "a11y.groups.icon.folder", defaultValue: "Folder", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "star.fill":
                return String(localized: "a11y.groups.icon.star", defaultValue: "Star", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "heart.fill":
                return String(localized: "a11y.groups.icon.heart", defaultValue: "Heart", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "bolt.fill":
                return String(localized: "a11y.groups.icon.bolt", defaultValue: "Lightning Bolt", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "flame.fill":
                return String(localized: "a11y.groups.icon.flame", defaultValue: "Flame", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "leaf.fill":
                return String(localized: "a11y.groups.icon.leaf", defaultValue: "Leaf", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "book.fill":
                return String(localized: "a11y.groups.icon.book", defaultValue: "Book", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "mic.fill":
                return String(localized: "a11y.groups.icon.mic", defaultValue: "Microphone", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "headphones":
                return String(localized: "a11y.groups.icon.headphones", defaultValue: "Headphones", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "sparkles":
                return String(localized: "a11y.groups.icon.sparkles", defaultValue: "Sparkles", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "globe":
                return String(localized: "a11y.groups.icon.globe", defaultValue: "Globe", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "desktopcomputer":
                return String(localized: "a11y.groups.icon.computer", defaultValue: "Computer", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "gamecontroller.fill":
                return String(localized: "a11y.groups.icon.gameController", defaultValue: "Game Controller", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "theatermasks.fill":
                return String(localized: "a11y.groups.icon.masks", defaultValue: "Theater Masks", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "sportscourt.fill":
                return String(localized: "a11y.groups.icon.sports", defaultValue: "Sports", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "newspaper.fill":
                return String(localized: "a11y.groups.icon.newspaper", defaultValue: "Newspaper", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "brain.head.profile":
                return String(localized: "a11y.groups.icon.brain", defaultValue: "Brain", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            case "waveform":
                return String(localized: "a11y.groups.icon.waveform", defaultValue: "Waveform", comment: "VoiceOver name for an icon option when choosing a podcast group icon.")
            default:
                return icon
            }
        }
    }
}

// MARK: - Editor

/// Manage Groups' edits, each applied to the saved list rather than the copy loaded when the sheet opened: a sync can
/// merge a group in from another device while the sheet is open (`PodcastManager.applyServerGroups`), and writing the
/// stale copy back would drop it, and the next Pro sync would push the shorter list.
struct ManageGroupsEditor {
    let profileId: String
    /// What the sheet shows: the saved list as of the last load or edit.
    private(set) var groups: [PodcastGroup] = []

    init(profileId: String) { self.profileId = profileId }

    mutating func load() { groups = PodcastGroup.loadGroups(forProfileId: profileId) }

    mutating func create(name: String, icon: String) {
        load()
        groups.append(PodcastGroup(name: name, sortOrder: groups.count, iconName: icon))
        save()
    }

    mutating func rename(id: String, to name: String, icon: String) {
        load()
        guard let idx = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[idx].name = name
        groups[idx].iconName = icon
        save()
    }

    /// Removes `ids` from the saved list. `nowEmpty` (only with `hadGroups`) is a deliberate empty: judged on the saved
    /// list, so a group a sync added keeps it from reading as one.
    mutating func delete(ids: Set<String>) -> (hadGroups: Bool, nowEmpty: Bool) {
        load()
        let hadGroups = !groups.isEmpty
        groups.removeAll { ids.contains($0.id) }
        save()
        return (hadGroups, groups.isEmpty)
    }

    /// Applies a drag in the list the sheet shows (`shown`, `List.onMove` offsets) to the saved list, by id: the moved
    /// groups go before the first unmoved group shown at or after `destination`, else after the last unmoved group
    /// shown before it, else to the end. A group the sheet never showed keeps its place.
    mutating func move(from source: IndexSet, to destination: Int, in shown: [PodcastGroup]) {
        let moving = source.compactMap { shown.indices.contains($0) ? shown[$0].id : nil }
        let split = min(max(destination, 0), shown.count)
        let before = shown[split...].first { !moving.contains($0.id) }?.id
        let after = shown[..<split].last { !moving.contains($0.id) }?.id
        load()
        let moved = moving.compactMap { id in groups.first { $0.id == id } }
        groups.removeAll { moving.contains($0.id) }
        let insertAt = before.flatMap { id in groups.firstIndex { $0.id == id } }
            ?? after.flatMap { id in groups.firstIndex { $0.id == id }.map { $0 + 1 } }
            ?? groups.endIndex
        groups.insert(contentsOf: moved, at: insertAt)
        save()
    }

    /// Renumbers `sortOrder` to the list's order and saves it.
    private mutating func save() {
        for i in groups.indices { groups[i].sortOrder = i }
        PodcastGroup.saveGroups(groups, forProfileId: profileId)
    }
}

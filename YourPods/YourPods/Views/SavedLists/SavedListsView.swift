import SwiftUI
import OSLog

/// The Playlists screen: every playlist this device holds, a New Playlist button, and a row that opens each one.
///
/// It reads the lists from `\.savedListLibrary`, an optional key (a missing `@Observable` environment object traps in a Mac sheet
/// window), and the account from `SettingsManager` and the player manager's engine (`SavedListAccountKey`, R37), each read the
/// optional way, so a host that injects none of them draws the empty state and never traps. It draws no navigation stack of its
/// own: whoever places it gives it one.
struct SavedListsView: View {
    @Environment(\.savedListLibrary) private var library
    @Environment(SettingsManager.self) private var settingsManager: SettingsManager?
    @Environment(PlayerManager.self) private var playerManager: PlayerManager?

    @State private var showingNewPlaylist = false
    @State private var newName = ""
    @State private var showingLimitAlert = false
    @State private var pendingDelete: SavedList?

    private static let log = Logger(subsystem: "com.yourpods", category: "lists")

    var body: some View {
        let lists = library?.lists ?? []
        let account = playerManager?.savedListEngine?.accountKey(for: settingsManager?.activeProfile)
        let platform = SyncChoiceDevice.current

        List {
            ForEach(lists) { list in
                NavigationLink {
                    SavedListDetailView(listId: list.id)
                } label: {
                    SavedListIndexRow(list: list, caption: savedListCaption(list, account: account, platform: platform))
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) { pendingDelete = list } label: { Label("Delete", systemImage: "trash") }
                }
                .contextMenu {
                    Button(role: .destructive) { pendingDelete = list } label: { Label("Delete", systemImage: "trash") }
                }
            }
        }
        .listStyle(.plain)
        .overlay {
            if lists.isEmpty {
                ContentUnavailableView("No Playlists", systemImage: "music.note.list",
                                       description: Text("Add episodes from an episode's menu with Add to Playlist."))
            }
        }
        .miniPlayerScrollInset()
        .navigationTitle("Playlists")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    newName = ""
                    showingNewPlaylist = true
                } label: {
                    Label("New Playlist", systemImage: "plus")
                }
                .disabled(library == nil)
                .macTooltip("New Playlist")
            }
        }
        .alert("New Playlist", isPresented: $showingNewPlaylist) {
            TextField("Name", text: $newName)
            Button("Create") { create() }
                .disabled(SavedListRules.normalizedName(newName) == nil)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Playlist Limit Reached", isPresented: $showingLimitAlert) {
            Button("OK") {}
        } message: {
            Text("You have 100 playlists. Delete one to make another.")
        }
        .confirmationDialog("Delete Playlist?", isPresented: isConfirmingDelete, titleVisibility: .visible, presenting: pendingDelete) { list in
            Button("Delete", role: .destructive) { library?.delete(list.id) }
            Button("Cancel", role: .cancel) {}
        }
        // R24: a launch before first unlock can leave the library unread; the screen reads it when it opens.
        .task {
            if let library, !library.isLoaded { await library.load() }
        }
    }

    /// True while a playlist waits for the listener to confirm its deletion.
    private var isConfirmingDelete: Binding<Bool> {
        Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
    }

    /// Makes an empty playlist with the typed name. The Create button is disabled while the name is not one the library accepts, so
    /// only the 100-playlist limit can refuse here, and that tells the listener.
    private func create() {
        guard let library else { return }
        do throws(SavedListError) {
            try library.create(name: newName, drafts: [])
        } catch {
            switch error {
            case .tooManyLists:
                showingLimitAlert = true
            case .invalidName, .listFull, .unstorableItem, .notFound:
                Self.log.error("Saved lists: a new playlist was refused: \(String(describing: error), privacy: .public)")
            }
        }
    }
}

// MARK: - Row

/// One playlist in the index: its name and item count on one line, and under them, in secondary style, the one caption that
/// applies, if any. One VoiceOver element that reads them in that order.
private struct SavedListIndexRow: View {
    let list: SavedList
    let caption: SavedListCaption?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(list.name)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Text("\(list.items.count) items")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            if let caption {
                Text(caption.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

import SwiftUI
import OSLog

// MARK: - What an add came to

/// What Add to Playlist did with one item.
enum AddToSavedListResult: Equatable {
    /// The item went on the end of the playlist.
    case added(listName: String)
    /// The playlist already held the item, so nothing was written.
    case alreadyThere(listName: String)
    /// The playlist holds `SavedListRules.maxItems` items already.
    case full(listName: String)
    /// A new playlist was made, and it holds the item.
    case created(listName: String)
    /// The library refused the edit for another reason: no such playlist, an invalid name, 100 playlists already, or an
    /// item the server would refuse.
    case failed(SavedListError)
}

/// Adds `draft` to the end of the playlist `listId`. The names in the result are the playlist's own, as the library holds them.
@MainActor
func addToSavedList(_ draft: SavedListItemDraft, listId: String, library: SavedListLibrary) -> AddToSavedListResult {
    guard let list = library.list(listId) else { return .failed(.notFound) }
    do throws(SavedListError) {
        switch try library.add(draft, to: listId) {
        case .added: return .added(listName: list.name)
        case .alreadyThere: return .alreadyThere(listName: list.name)
        }
    } catch {
        return error == .listFull ? .full(listName: list.name) : .failed(error)
    }
}

/// Makes a playlist called `name` that already holds `draft`. The name in the result is the one the library kept (trimmed).
@MainActor
func createSavedList(named name: String, with draft: SavedListItemDraft, library: SavedListLibrary) -> AddToSavedListResult {
    do throws(SavedListError) {
        let list = try library.create(name: name, drafts: [draft])
        return .created(listName: list.name)
    } catch {
        return .failed(error)
    }
}

// MARK: - Words

/// The words Add to Playlist says. Every body is one `String(localized:)`.
enum AddToSavedListCopy {
    /// What VoiceOver says when the sheet closes after a success, or nil where the result has an alert (or nothing) instead. A
    /// new playlist reads like an add; only a press that changed nothing says the item was already there.
    static func announcement(for result: AddToSavedListResult) -> String? {
        switch result {
        case .added(let listName), .created(let listName):
            String(localized: "savedLists.add.added", defaultValue: "Added to \(listName)",
                   comment: "Spoken by VoiceOver after the listener adds an episode, topic or moment to a playlist, or makes a new playlist for it. Argument 1 is the playlist's name, chosen by the listener. Spoken, so it must sound complete.")
        case .alreadyThere(let listName):
            String(localized: "savedLists.add.alreadyThere", defaultValue: "Already in \(listName)",
                   comment: "Spoken by VoiceOver when the listener tries to add an episode, topic or moment to a playlist that already holds it, so nothing changes. Argument 1 is the playlist's name, chosen by the listener. Spoken, so it must sound complete.")
        case .full, .failed:
            nil
        }
    }

    /// The title of the alert that says a playlist cannot take another item. The 500 is `SavedListRules.maxItems`.
    static func fullTitle(listName: String) -> String {
        String(localized: "savedLists.add.full", defaultValue: "\(listName) is full (500 items)",
               comment: "Alert title when the listener adds to a playlist that already holds the most items a playlist can hold, 500, so the item was not added. Argument 1 is the playlist's name, chosen by the listener. The number 500 stays.")
    }
}

// MARK: - The row the full player is playing

extension SavedListItemDraft {
    /// The draft for what the full player is playing. A moment or topic plays as a run, whose parts are segment items that name no
    /// clip, so while a run owns the player (`runOwnsPlayer`) the draft is the run's own clip, from the run and source the player
    /// holds. Otherwise it is the current item as an episode. Nil for a segment when no run owns the player, and when nothing is
    /// playing. Nil too while a run owns the player and its clip is read-only (`clipReadOnly`: the player passes
    /// `!canQueueClips`, the clip menu's own guard, which covers a showcase podcast's moment or topic played by an account without
    /// Ultra), with no fallback to its episode.
    static func playing(_ item: QueueItem?, run: UltraRun?, source: UltraRunSource?, runOwnsPlayer: Bool,
                        clipReadOnly: Bool) -> SavedListItemDraft? {
        if runOwnsPlayer, clipReadOnly { return nil }
        if runOwnsPlayer, let run, let source { return .clip(run, source: source) }
        return item.flatMap { SavedListItemDraft.episode($0) }
    }
}

// MARK: - The presentation token

/// What `.sheet(item:)` presents the Add to Playlist sheet with. A fresh `id` for every construction, as for
/// `EpisodeSheetItem`, so a second press builds a fresh sheet rather than reusing a dismissed one.
struct SavedListSheetItem: Identifiable {
    let id = UUID()
    let draft: SavedListItemDraft
}

extension SavedListSheetItem {
    private static let log = Logger(subsystem: "com.yourpods", category: "lists")

    /// The token for a stored episode, or nil, logged, when there is no library to add to (a Mac sheet window nobody seeded the
    /// key in, whose host then does nothing), when the episode has no audio address, or when its row cannot be a playlist item.
    /// The episode row is read without auth headers: the draft needs no credentials, and that read goes to the Keychain.
    init?(episode: Episode, library: SavedListLibrary?) {
        guard library != nil else {
            Self.log.notice("Add to Playlist: this window holds no playlist library, so the action does nothing")
            return nil
        }
        guard let row = QueueItem.from(episode: episode, includeAuthHeaders: false),
              let draft = SavedListItemDraft.episode(row) else {
            Self.log.notice("Add to Playlist: an episode with no audio address can't be added to a playlist")
            return nil
        }
        self.init(draft: draft)
    }

    /// The token for an episode held as a queue row, for the places that browse episodes the library does not store: a download of
    /// a show the listener does not subscribe to, a search preview. Nil, logged, when there is no library to add to or the row
    /// cannot be a playlist item (a clip or a segment).
    init?(queueItem: QueueItem, library: SavedListLibrary?) {
        guard library != nil else {
            Self.log.notice("Add to Playlist: this window holds no playlist library, so the action does nothing")
            return nil
        }
        guard let draft = SavedListItemDraft.episode(queueItem) else {
            Self.log.notice("Add to Playlist: a queue row that is a clip or a segment can't be added as an episode")
            return nil
        }
        self.init(draft: draft)
    }
}

// MARK: - The sheet

/// Add to Playlist: every playlist this device holds by name, then New Playlist. Choosing a playlist adds the item to it, says
/// so, and closes the sheet; a playlist that is full says so in an alert and the sheet stays.
///
/// It reads the library from `\.savedListLibrary`, an optional key (a missing `@Observable` environment object traps in a Mac
/// sheet window), and nothing else from the environment but `\.dismiss`. Whoever presents it seeds the key: a Mac sheet is a
/// window that inherits none.
struct AddToSavedListSheet: View {
    let draft: SavedListItemDraft

    @Environment(\.savedListLibrary) private var library
    @Environment(\.dismiss) private var dismiss

    @State private var showingNewPlaylist = false
    @State private var newName = ""
    @State private var showingLimitAlert = false
    /// The name of the playlist that was full, while its alert shows.
    @State private var fullListName: String?

    private static let log = Logger(subsystem: "com.yourpods", category: "lists")

    var body: some View {
        NavigationStack {
            List {
                ForEach(library?.lists ?? []) { list in
                    Button { add(to: list) } label: {
                        HStack(alignment: .firstTextBaseline) {
                            Text(list.name)
                                .lineLimit(2)
                            Spacer(minLength: 8)
                            Text("\(list.items.count) items")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize()
                        }
                        .contentShape(Rectangle())
                    }
                }
                Button {
                    newName = ""
                    showingNewPlaylist = true
                } label: {
                    Label("New Playlist", systemImage: "plus")
                }
                .disabled(library == nil)
            }
            .navigationTitle("Add to Playlist")
            .inlineNavigationBarTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    AdaptiveToolbarButton("Cancel", systemImage: "xmark", semantic: .cancel) { dismiss() }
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
            .alert(AddToSavedListCopy.fullTitle(listName: fullListName ?? ""), isPresented: isShowingFullAlert) {
                Button("OK") {}
            }
            // R24: a launch before first unlock can leave the library unread; the sheet reads it when it opens.
            .task {
                guard let library else {
                    Self.log.notice("Add to Playlist: this window holds no playlist library, so there is nothing to add to")
                    return
                }
                if !library.isLoaded { await library.load() }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(minWidth: 360)
        #endif
    }

    /// True while the alert for a full playlist shows.
    private var isShowingFullAlert: Binding<Bool> {
        Binding(get: { fullListName != nil }, set: { if !$0 { fullListName = nil } })
    }

    private func add(to list: SavedList) {
        guard let library else { return }
        finish(addToSavedList(draft, listId: list.id, library: library))
    }

    private func create() {
        guard let library else { return }
        finish(createSavedList(named: newName, with: draft, library: library))
    }

    /// A success is announced and closes the sheet. A full playlist and the 100-playlist limit are alerts, and the sheet stays.
    /// Any other refusal (no such playlist, a name the Create button already refuses, an item the server would refuse) has no
    /// words of its own: it is logged and the sheet stays.
    private func finish(_ result: AddToSavedListResult) {
        switch result {
        case .added, .alreadyThere, .created:
            if let words = AddToSavedListCopy.announcement(for: result) {
                AccessibilityNotification.Announcement(words).post()
            }
            dismiss()
        case .full(let listName):
            fullListName = listName
        case .failed(.tooManyLists):
            showingLimitAlert = true
        case .failed(let error):
            Self.log.error("Add to Playlist was refused: \(String(describing: error), privacy: .public)")
        }
    }
}

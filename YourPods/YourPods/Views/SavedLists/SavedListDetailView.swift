import SwiftUI
import OSLog

/// One playlist: its items in order, with Rename and Delete in the toolbar menu, and Play and Add to Up Next above the rows.
///
/// The screen holds the playlist's id and reads the playlist from the library each time it draws, so a rename, a reorder or a sync
/// shows at once, and a playlist deleted elsewhere closes the screen. Reordering is `.adaptiveReorderable`, wired as Up Next's is
/// (drag on iOS, Move Up and Move Down with ⌥↑ and ⌥↓ on the Mac). Play and Add to Up Next, above the rows and on each playable row
/// (its context menu and its VoiceOver actions), go through `SavedListQueueRunner`; VoiceOver then says what happened.
struct SavedListDetailView: View {
    let listId: String

    @Environment(\.savedListLibrary) private var library
    @Environment(PlayerManager.self) private var playerManager: PlayerManager?
    @Environment(SettingsManager.self) private var settingsManager: SettingsManager?
    @Environment(\.dismiss) private var dismiss

    @State private var showingRename = false
    @State private var renameText = ""
    @State private var showingDelete = false
    @State private var notice: UnavailableNotice?
    /// A Play or Add to Up Next is still out: the controls are disabled, and another press does nothing.
    @State private var queueRunIsOut = false

    private static let log = Logger(subsystem: "com.yourpods", category: "lists")

    /// The alert a tap or click on an unavailable row shows: the row's title and why it cannot play.
    private struct UnavailableNotice {
        let title: String
        let reason: SavedListUnavailableReason
    }

    var body: some View {
        let list = library?.list(listId)
        let canQueueClips = playerManager?.canQueueClips ?? false
        let noticeTitle = notice?.title ?? ""
        let screenTitle = list?.name ?? ""

        List {
            if let list {
                headerSection(list, canQueueClips: canQueueClips)
                itemsSection(list, canQueueClips: canQueueClips)
            }
        }
        .listStyle(.plain)
        .adaptiveReorderContainer(for: SavedListItem.self, itemID: \.id, isEnabled: true) { sourceIDs, destinationID in
            let liveIDs = library?.list(listId)?.items.map(\.id) ?? []
            guard let move = IdentityReorder.arguments(moving: sourceIDs, before: destinationID, in: liveIDs) else {
                Self.log.debug("⟦reorder⟧ playlist rejected sources=\(sourceIDs.count, privacy: .public) reason=stale-or-invalid-or-no-op")
                return
            }
            library?.move(in: listId, fromOffsets: move.from, toOffset: move.to)
            Self.log.debug("⟦reorder⟧ playlist accepted sources=\(sourceIDs.count, privacy: .public) items=\(liveIDs.count, privacy: .public)")
        }
        .miniPlayerScrollInset()
        .navigationTitle(screenTitle)
        .toolbar {
            if let list {
                // Below iOS 27 `.adaptiveReorderable` falls back to `.onMove`, which shows its drag handles only in edit mode, so
                // without this button an iOS 18 to 26 listener cannot reorder a playlist (as in Up Next). It does not exist on the Mac.
                #if os(iOS)
                if !list.items.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        EditButton()
                    }
                }
                #endif
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            renameText = list.name
                            showingRename = true
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        Button(role: .destructive) { showingDelete = true } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    } label: {
                        Label("More Actions", systemImage: "ellipsis.circle")
                    }
                    .macTooltip("More Actions")
                }
            }
        }
        .alert("Rename Playlist", isPresented: $showingRename) {
            TextField("Name", text: $renameText)
            Button("Rename") { rename() }
                .disabled(SavedListRules.normalizedName(renameText) == nil)
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete Playlist?", isPresented: $showingDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                // The screen closes through the `.onChange` below, once: a second `dismiss()` here closed the Playlists sheet too.
                library?.delete(listId)
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert(noticeTitle, isPresented: isShowingNotice, presenting: notice) { _ in
            Button("OK") {}
        } message: { notice in
            Text(notice.reason.message)
        }
        // A playlist deleted elsewhere (a sync purges it) closes the screen.
        .onChange(of: list == nil) { _, isGone in
            if isGone, library?.isLoaded == true { dismiss() }
        }
        // A launch before first unlock can leave the library unread; the screen reads it when it opens. Then, as the web does on
        // every open, it asks for a pass when this playlist has synced with the current account: the pass re-reads only lists
        // whose version moved or that are marked for re-read. Without a gate on the engine this does nothing.
        .task {
            guard let library else { return }
            if !library.isLoaded { await library.load() }
            guard let live = library.list(listId) else {
                if library.isLoaded { dismiss() }
                return
            }
            if let account = listAccount, live.bases[account] != nil {
                playerManager?.savedListEngine?.requestPass()
            }
        }
    }

    // MARK: - Sections

    /// How many items the playlist holds, the caption that applies, and Play and Add to Up Next, disabled while a run is out or
    /// when no item can play.
    private func headerSection(_ list: SavedList, canQueueClips: Bool) -> some View {
        let caption = savedListCaption(list, account: listAccount, platform: SyncChoiceDevice.current)
        let canRun = !queueRunIsOut && list.items.contains { SavedListItemState.of($0, canQueueClips: canQueueClips) == .playable }
        return Section {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(list.items.count) items")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let caption {
                        Text(caption.text)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                // Stacked, each as wide as the row. Never side by side: a long translation (German "Add to Up Next") or a large
                // text size wraps its label, and the labels are free to wrap here.
                VStack(spacing: 8) { queueButtons(canRun: canRun) }
            }
            .listRowSeparator(.hidden)
        }
    }

    /// Play and Add to Up Next, each as wide as the row. A label that wraps makes its own button taller, and that is fine stacked.
    @ViewBuilder
    private func queueButtons(canRun: Bool) -> some View {
        Button { runQueue(.play) } label: {
            Label("Play", systemImage: "play.fill")
                // In a List row the automatic style draws the icon in the tint, the very colour of this fill.
                .labelStyle(.titleAndIcon)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canRun)
        Button { runQueue(.add) } label: {
            Label("Add to Up Next", systemImage: "text.badge.plus")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .disabled(!canRun)
    }

    /// The rows, or the empty state. `.onDelete` comes before `.adaptiveReorderable`, as in Up Next.
    @ViewBuilder
    private func itemsSection(_ list: SavedList, canQueueClips: Bool) -> some View {
        Section {
            if list.items.isEmpty {
                ContentUnavailableView("Empty Playlist", systemImage: "music.note.list",
                                       description: Text("Add episodes from an episode's menu with Add to Playlist."))
                    .listRowSeparator(.hidden)
            } else {
                let positions = Dictionary(list.items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
                ForEach(list.items) { item in
                    let state = SavedListItemState.of(item, canQueueClips: canQueueClips)
                    let position = positions[item.id] ?? 0
                    // A row offers Play and Add to Up Next only while it can play and no run is out (a nil action is not offered).
                    let canRun = state == .playable && !queueRunIsOut
                    SavedListItemRow(
                        item: item,
                        state: state,
                        canMoveUp: position > 0,
                        canMoveDown: position < list.items.count - 1,
                        onActivate: activation(for: item, state: state),
                        onPlay: canRun ? { runQueue(.play, itemIds: [item.id]) } : nil,
                        onAddToUpNext: canRun ? { runQueue(.add, itemIds: [item.id]) } : nil,
                        onRemove: { library?.remove(itemId: item.id, from: listId) },
                        onMove: { direction in move(item.id, direction) }
                    )
                }
                .onDelete { offsets in
                    let ids = offsets.compactMap { list.items.indices.contains($0) ? list.items[$0].id : nil }
                    for id in ids { library?.remove(itemId: id, from: listId) }
                }
                .adaptiveReorderable(legacyMove: { from, to in
                    library?.move(in: listId, fromOffsets: from, toOffset: to)
                })
            }
        }
    }

    // MARK: - Actions

    /// Plays the playlist, or adds it to Up Next: all of it, or the rows `itemIds` names. One run at a time: the controls are
    /// disabled while one is out, and a press that still arrives (a VoiceOver action reaches a disabled control) does nothing.
    /// The playlist is read when the action runs, not when the screen drew it. VoiceOver says what happened, when anything needs
    /// saying (`savedListQueueAnnouncement`).
    private func runQueue(_ mode: SavedListQueueRunner.Mode, itemIds: [String]? = nil) {
        guard !queueRunIsOut else {
            Self.log.info("⟦LISTQUEUE⟧ a press while a run is out: ignored")
            return
        }
        guard let playerManager, let list = library?.list(listId) else {
            Self.log.error("⟦LISTQUEUE⟧ no player or no playlist \(listId, privacy: .public): nothing to run")
            return
        }
        queueRunIsOut = true
        let runner = SavedListQueueRunner(player: playerManager, library: playerManager.podcastManager, account: listAccount)
        Task {
            let outcome = await runner.run(mode, list: list, itemIds: itemIds)
            queueRunIsOut = false
            if let announcement = savedListQueueAnnouncement(mode, outcome) {
                AccessibilityNotification.Announcement(announcement).post()
            }
        }
    }

    /// What a tap or click on the row does: for an unavailable row, the alert that says why. A playable row has no activation: its
    /// Play and Add to Up Next are in its context menu and its VoiceOver actions.
    private func activation(for item: SavedListItem, state: SavedListItemState) -> (() -> Void)? {
        guard case .unavailable(let reason) = state else { return nil }
        return { notice = UnavailableNotice(title: savedListRowTitle(item), reason: reason) }
    }

    /// The account the bases are read by: the active profile's key (`SavedListAccountKey`), as the Pro sync step keys them.
    /// Nil with no YourPods server profile or no Firebase user signed in.
    private var listAccount: String? {
        playerManager?.savedListEngine?.accountKey(for: settingsManager?.activeProfile)
    }

    private var isShowingNotice: Binding<Bool> {
        Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })
    }

    /// Moves the item one place. The index is found when the action runs, not when the row draws.
    private func move(_ itemId: String, _ direction: RowMove.Direction) {
        guard let library, let live = library.list(listId),
              let index = live.items.firstIndex(where: { $0.id == itemId }),
              let step = RowMove.arguments(at: index, direction, count: live.items.count) else { return }
        library.move(in: listId, fromOffsets: step.from, toOffset: step.to)
    }

    /// Renames the playlist. The Rename button is disabled while the name is not one the library accepts, so nothing is refused here.
    private func rename() {
        guard let library else { return }
        do throws(SavedListError) {
            try library.rename(listId, to: renameText)
        } catch {
            Self.log.error("Saved lists: a rename was refused: \(String(describing: error), privacy: .public)")
        }
    }
}

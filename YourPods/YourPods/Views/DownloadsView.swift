import SwiftUI
import SwiftData

/// Every episode you have on disk, ready to play offline.
///
/// This screen was built as a page under Settings → Storage, and it showed:
/// it opened on "Total Size" and "Delete All Downloads", it listed orphaned
/// files as raw GUID strings, and its rows were a static `HStack` with no tap
/// target — you could delete a downloaded episode here but never play one.
/// Coherent for a storage page; wrong for the place you open on a plane.
///
/// So the rows are now the app's shared `EpisodeRow` (play, listen progress,
/// queue, star, swipe actions, the full VoiceOver label), and the housekeeping
/// moved into the toolbar menu where it stays reachable without being the first
/// thing you see. `DownloadsScreenTests.test_downloadsScreen_rowsArePlayable`
/// is what keeps the rows from regressing to a bespoke, unplayable list.
struct DownloadsView: View {
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    @Environment(SettingsManager.self) private var settingsManager
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.modelContext) private var modelContext
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    @Environment(\.transcriptTools) private var transcriptTools
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.ultraRun) private var ultraRun
    @Environment(\.savedListLibrary) private var savedListLibrary

    @State private var showDeleteAllConfirm = false
    @State private var showDeleteOrphansConfirm = false
    @State private var episodeSheetItem: EpisodeSheetItem?
    @State private var savedListSheetItem: SavedListSheetItem?

    /// Library, not-subscribed and unknown downloads.
    private var library: DownloadsLibrary {
        DownloadsLibrary.make(
            downloadedGuids: Set(downloadManager.downloadedFiles.keys),
            libraryGuids: Set(podcastManager.subscriptions.flatMap { $0.episodes.map(\.guid) }),
            records: downloadManager.records)
    }

    /// Not-subscribed downloads, newest first.
    private func notSubscribedSorted(_ library: DownloadsLibrary) -> [DownloadRecord] {
        DownloadsOrder.sorted(library.notSubscribed, guid: \.guid, by: .dateAdded,
                              downloadDate: downloadManager.downloadDate(for:),
                              fileSize: downloadManager.fileSize(for:))
    }

    /// One row in a flat (by date / by size) list.
    private enum FlatItem: Identifiable {
        case library(Episode)
        case record(DownloadRecord)
        var guid: String {
            switch self {
            case .library(let episode): episode.guid
            case .record(let record): record.guid
            }
        }
        var id: String { guid }
    }

    private var downloadedEpisodes: [Episode] {
        let downloadedGuids = Set(downloadManager.downloadedFiles.keys)
        return podcastManager.subscriptions
            .flatMap { $0.episodes }
            .filter { downloadedGuids.contains($0.guid) }
    }

    /// Group downloaded episode GUIDs by their podcast.
    private var groupedDownloads: [(podcast: Podcast, episodes: [Episode])] {
        var result: [(podcast: Podcast, episodes: [Episode])] = []

        let downloadedGuids = Set(downloadManager.downloadedFiles.keys)

        for podcast in podcastManager.subscriptions {
            let downloaded = podcast.episodes.filter { downloadedGuids.contains($0.guid) }
            if !downloaded.isEmpty {
                result.append((podcast: podcast, episodes: downloaded))
            }
        }

        return result.sorted { $0.podcast.title < $1.podcast.title }
    }

    /// The combined size of the unknown files: GUIDs that match no library episode and have no download record.
    private func orphanedSize(of guids: [String]) -> Int64 {
        guids.reduce(0) { $0 + downloadManager.fileSize(for: $1) }
    }

    var body: some View {
        // Once per pass, handed to everything below that needs it: walking the library's episodes faults every
        // subscribed show, and this body re-runs on every download record write.
        let library = self.library
        // Up Next only: the playing row is read by each row, so the ~5 s position tick re-runs rows, not this list.
        let upNext = playerManager.upNextEpisodeGuids
        List {
            // Its own view: it reads the per-tick progress, which this screen's body must not.
            ActiveDownloadsSection()

            // Under the Downloading section while something is in flight, at the top when nothing is (the section
            // renders nothing then).
            if downloadManager.autoDownloadsPausedForStorage {
                Section {
                } footer: {
                    Text("Storage limit reached. Automatic downloads are paused until there's room. Delete played episodes or raise the limit in Settings.")
                }
            }

            if groupedDownloads.isEmpty && library.notSubscribed.isEmpty && library.unknownGuids.isEmpty
                && downloadManager.inFlightGuids.isEmpty {
                ContentUnavailableView(
                    "No Downloads",
                    systemImage: "arrow.down.circle",
                    description: Text("Downloaded episodes will appear here.")
                )
            } else {
                // Flat modes: one section, library episodes and not-subscribed
                // records ordered together. These mix shows together, so every
                // row names its podcast.
                // Only when something is on disk: with downloads in flight and nothing downloaded yet, this
                // branch is reached with nothing to list, and the header would sit over an empty section.
                if settingsManager.downloadsGrouping != .podcast
                    && !(groupedDownloads.isEmpty && library.notSubscribed.isEmpty) {
                    Section {
                        ForEach(DownloadsOrder.sorted(
                                    downloadedEpisodes.map(FlatItem.library) + library.notSubscribed.map(FlatItem.record),
                                    guid: \.guid, by: settingsManager.downloadsGrouping,
                                    downloadDate: downloadManager.downloadDate(for:),
                                    fileSize: downloadManager.fileSize(for:))) { item in
                            switch item {
                            case .library(let episode): episodeRow(episode, showPodcastTitle: true, upNext: upNext)
                            case .record(let record): recordRow(record)
                            }
                        }
                    } header: {
                        Text(settingsManager.downloadsGrouping.displayName)
                    }
                }

                // Per-podcast sections — the section header already names the
                // show, so the rows do not repeat it.
                if settingsManager.downloadsGrouping == .podcast {
                    ForEach(groupedDownloads, id: \.podcast.id) { group in
                        Section {
                            ForEach(group.episodes) { episode in
                                episodeRow(episode, showPodcastTitle: false, upNext: upNext)
                            }
                        } header: {
                            HStack {
                                Text(group.podcast.title)
                                Spacer()
                                Text("\(group.episodes.count) episodes")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        } footer: {
                            Button(role: .destructive) {
                                let guids = Set(group.episodes.map(\.guid))
                                downloadManager.deleteDownloads(guids: guids)
                            } label: {
                                Text("Delete All for \(group.podcast.title)")
                                    .font(.caption)
                            }
                        }
                    }

                    // Downloads of shows the user doesn't subscribe to, drawn from their records.
                    let notSubscribed = notSubscribedSorted(library)
                    if !notSubscribed.isEmpty {
                        Section {
                            ForEach(notSubscribed, id: \.guid) { record in recordRow(record) }
                        } header: {
                            Text("Not Subscribed")
                        }
                    }
                }

                // Orphaned downloads — files on disk matching no known episode.
                //
                // A real recovery path (they eat storage and nothing else will
                // ever clean them up), but a maintenance one. The old screen
                // listed each raw GUID as its own row, which is debug output,
                // not a destination. One summary row and one action instead.
                if !library.unknownGuids.isEmpty {
                    let summary = orphanedSummary(count: library.unknownGuids.count)
                    let size = formatSize(orphanedSize(of: library.unknownGuids))
                    Section {
                        Button(role: .destructive) {
                            showDeleteOrphansConfirm = true
                        } label: {
                            HStack {
                                Label(summary, systemImage: "questionmark.folder")
                                Spacer()
                                Text(size)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        // A download with an episode but no record yet looks unknown until the record backfill
                        // has run, and deleting "unknown" files would delete it.
                        .disabled(!downloadManager.recordsBackfilled)
                        .accessibilityLabel(Self.orphanedAccessibilityLabel(summary: summary, size: size))
                    } footer: {
                        Text("Files left behind by episodes that are no longer in any of your feeds.")
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Picker("Group By", selection: Bindable(settingsManager).downloadsGrouping) {
                        ForEach(DownloadsGrouping.allCases, id: \.self) { grouping in
                            Label(grouping.displayName, systemImage: grouping.systemImage)
                                .tag(grouping)
                        }
                    }
                    .pickerStyle(.inline)

                    // Storage housekeeping lives here rather than at the top of
                    // the list: this is a screen for listening, and a tab that
                    // opens on "Delete All" reads as a warning, not a library.
                    // The size is the section's header rather than a `Label`
                    // row of its own: a `Menu` renders controls, and a bare
                    // non-interactive label in one is not reliably shown. A
                    // section header always is.
                    Section(totalSizeSummary) {
                        Button(role: .destructive) {
                            showDeleteAllConfirm = true
                        } label: {
                            Label("Delete All Downloads", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel(String(localized: "downloads.options.menu",
                                           defaultValue: "Downloads Options",
                                           comment: "VoiceOver name for the toolbar button on the Downloads screen. The menu it opens holds the grouping options — by podcast, by date, by size — and the storage actions."))
                .macTooltip(String(localized: "downloads.options.menu", defaultValue: "Downloads Options"))
            }
        }
        .miniPlayerScrollInset()
        .navigationTitle("Downloads")
        #if os(iOS)
        .inlineNavigationBarTitle()
        #endif
        .sheet(item: $episodeSheetItem) { item in
            EpisodeDetailSheet(episode: item.episode)
                .environment(playerManager)
                .environment(podcastManager)
                .environment(downloadManager)
                .environment(settingsManager)
                .environment(navigationState)
                .environment(\.transcriptPresentation, transcriptPresentation)
                .environment(\.transcriptTools, transcriptTools)
                .environment(\.ultraStore, ultraStore)
                .environment(\.ultraRun, ultraRun)
                .environment(\.savedListLibrary, savedListLibrary)
                .modelContext(modelContext)
        }
        .sheet(item: $savedListSheetItem) { item in
            AddToSavedListSheet(draft: item.draft)
                .environment(\.savedListLibrary, savedListLibrary)
        }
        .confirmationDialog("Delete All Downloads?", isPresented: $showDeleteAllConfirm, titleVisibility: .visible) {
            Button("Delete All", role: .destructive) {
                downloadManager.deleteAllDownloads()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This frees up \(formatSize(downloadManager.totalDownloadSize)). Episodes stay in your library and can be downloaded again.")
        }
        .confirmationDialog("Delete Unknown Files?", isPresented: $showDeleteOrphansConfirm, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                downloadManager.deleteDownloads(guids: Set(library.unknownGuids))
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This frees up \(formatSize(orphanedSize(of: library.unknownGuids))). These downloads have no episode details YourPods can find, so they can't be played from this list.")
        }
    }

    // MARK: - Rows

    /// One downloaded episode, as the same row the rest of the app uses.
    ///
    /// `isDownloading` / `isDownloadFailed` are deliberately left at their
    /// defaults instead of being read from `DownloadManager.activeDownloads`:
    /// every episode on this screen is already on disk, so neither can be true
    /// of it, and reading `activeDownloads` here would put a property mutated at
    /// download-progress frequency inside this view's tracked scope — re-running
    /// the whole filter and sort, filesystem size reads included, on every tick
    /// of an unrelated download elsewhere in the app. `LibraryEpisodeListView`
    /// and `PodcastDetailView` each needed a wrapper view to escape exactly
    /// that; this screen avoids needing one.
    ///
    /// The playing state is read by `DownloadsEpisodeRow` itself, for the same reason: the ~5 s position tick
    /// reassigns the current item, and read here it would re-run this whole list (audit 11.3).
    private func episodeRow(_ episode: Episode, showPodcastTitle: Bool, upNext: Set<String>) -> some View {
        DownloadsEpisodeRow(
            episode: episode,
            isHidden: podcastManager.episodeActionSync.isHidden(guid: episode.guid),
            isInUpNext: upNext.contains(episode.guid),
            isFavorite: podcastManager.episodeActionSync.isFavorite(guid: episode.guid),
            ultraMark: ultraStore?.mark(for: UltraSubject(episode: episode)),
            onDelete: { downloadManager.deleteDownload(guid: episode.guid) },
            onMenuAction: { action in handleMenuAction(action, for: episode) },
            onTap: { episodeSheetItem = EpisodeSheetItem(episode: episode) },
            showPodcastTitle: showPodcastTitle,
            sizeLabel: formatSize(downloadManager.fileSize(for: episode.guid))
        )
    }

    /// A not-subscribed download, from its record.
    private func recordRow(_ record: DownloadRecord) -> some View {
        DownloadedRecordListRow(record: record, onAddToPlaylist: savedListLibrary == nil ? nil : { item in
            savedListSheetItem = SavedListSheetItem(queueItem: item, library: savedListLibrary)
        }) { episode in
            episodeSheetItem = EpisodeSheetItem(episode: episode)
        }
    }

    private func handleMenuAction(_ action: EpisodeMenuAction, for episode: Episode) {
        switch action {
        case .play:
            playerManager.playEpisode(episode,
                                      position: EpisodePlayHelper.startPosition(isPlayed: episode.isPlayed))
        case .favorite:        podcastManager.toggleFavorite(episode: episode)
        case .playNext:        playerManager.addToQueue(episode, playNext: true)
        case .addToQueue:      playerManager.addToQueue(episode)
        case .removeFromQueue:
            if let item = playerManager.audioManager.queue.first(where: { $0.id == episode.guid }) {
                playerManager.removeFromQueue(item)
            } else if playerManager.audioManager.currentItem?.id == episode.guid {
                playerManager.removeCurrentEpisodeFromQueue()
            }
        // Faithfully mirrors `LibraryEpisodeListView.handleMenuAction`, including
        // the currently-playing branch: marking the playing episode played has
        // to go through `PlayerManager` so the queue advances, and routing it to
        // `PodcastManager` instead would record the play but strand the player.
        case .markPlayed:
            if let podcastUrl = episode.podcastUrl {
                if episode.isPlayed {
                    podcastManager.markEpisodeAsUnplayed(podcastUrl: podcastUrl, episodeGuid: episode.guid)
                } else if EpisodeDetailSheetHelper.shouldUsePlayerManager(
                    episodeGuid: episode.guid,
                    currentEpisodeGuid: playerManager.currentEpisodeGuid
                ) {
                    playerManager.markCurrentEpisodeAsPlayed()
                } else {
                    podcastManager.markEpisodeAsPlayed(podcastUrl: podcastUrl, episodeGuid: episode.guid)
                }
            }
        case .hide:            podcastManager.toggleHidden(episode: episode)
        case .details:         episodeSheetItem = EpisodeSheetItem(episode: episode)
        case .addToPlaylist:   savedListSheetItem = SavedListSheetItem(episode: episode, library: savedListLibrary)
        // The only download this screen can do is undo one.
        case .download:        downloadManager.deleteDownload(guid: episode.guid)
        }
    }

    // MARK: - Summaries

    private var totalSizeSummary: String {
        let limit = settingsManager.downloadStorageLimitBytes
        guard limit > 0 else {
            return String(localized: "downloads.totalSize",
                          defaultValue: "\(formatSize(downloadManager.totalDownloadSize)) on this device",
                          comment: "Row in the Downloads screen's options menu showing how much space downloads take up. Argument 1 is an already-formatted size such as '1.2 GB'.")
        }
        return String(localized: "downloads.storageUsed",
                      defaultValue: "\(formatSize(downloadManager.totalDownloadSize)) of \(formatSize(limit)) used",
                      comment: "Row in the Downloads screen's options menu when a storage limit is set. Argument 1 is how much downloads use and argument 2 the limit, both already-formatted sizes such as '3.2 GB'.")
    }

    private func orphanedSummary(count: Int) -> String {
        String(localized: "downloads.orphaned.count",
               defaultValue: "\(count) unknown files",
               comment: "Label for the row on the Downloads screen summarising downloaded files that match no episode in any subscribed feed. Argument 1 is how many such files there are. Needs a plural form: 1 file, 2 files.")
    }

    // MARK: - VoiceOver

    /// VoiceOver label for the orphaned-files row.
    ///
    /// A whole-sentence template rather than parts joined with ", " in Swift, so
    /// a language can order the pieces and punctuate them its own way — the same
    /// lesson the row label this file used to carry was rewritten for.
    ///
    /// Takes the already-pluralized `summary` rather than a raw count: a key
    /// that pluralized on one argument *and* interpolated another would need
    /// xcstrings substitutions, and the count is pluralized once already in
    /// `downloads.orphaned.count`. One plural, one place.
    private static func orphanedAccessibilityLabel(summary: String, size: String) -> String {
        String(localized: "a11y.downloads.orphaned",
               defaultValue: "\(summary), \(size), delete",
               comment: "VoiceOver label for the Downloads screen row that deletes downloaded files matching no known episode. Argument 1 is an already-pluralized count such as '3 unknown files', 2 their combined size such as '120 MB'. 'delete' names what activating the row does.")
    }

    // MARK: - Formatting

    private func formatSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

// MARK: - Downloaded episode row

/// A downloaded episode's `EpisodeRow`, which reads the playing state in its own tracked scope so the ~5 s position
/// tick re-runs this cheap row instead of `DownloadsView`'s whole list (audit 11.3). Declared outside `DownloadsView`,
/// like the other screens' row wrappers.
private struct DownloadsEpisodeRow: View {
    @Environment(PlayerManager.self) private var playerManager

    let episode: Episode
    let isHidden: Bool
    let isInUpNext: Bool
    let isFavorite: Bool
    let ultraMark: UltraMarkState?
    let onDelete: () -> Void
    let onMenuAction: (EpisodeMenuAction) -> Void
    let onTap: () -> Void
    let showPodcastTitle: Bool
    let sizeLabel: String

    var body: some View {
        let isCurrent = playerManager.currentEpisodeGuid == episode.guid
        EpisodeRow(
            episode: episode,
            isPlaying: isCurrent,
            isDownloaded: true,
            isHidden: isHidden,
            isInQueue: isInUpNext || isCurrent,
            isFavorite: isFavorite,
            ultraMark: ultraMark,
            onDownloadTap: onDelete,
            onMenuAction: onMenuAction,
            onTap: onTap,
            showQueueButton: true,
            showPodcastTitle: showPodcastTitle,
            sizeLabel: sizeLabel
        )
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }
}

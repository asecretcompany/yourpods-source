import SwiftUI
import SwiftData

/// The Library's Episode lens: a flat, filterable, capped episode list across all shows.
/// Filtering/sorting/capping is delegated to `LibraryEpisodeList`; sectioning to `EpisodeArranger`.
struct LibraryEpisodeListView: View {
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(\.requestDownload) private var requestDownload
    @Environment(SettingsManager.self) private var settingsManager
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.modelContext) private var modelContext
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    @Environment(\.transcriptTools) private var transcriptTools
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.ultraRun) private var ultraRun
    @Environment(\.savedListLibrary) private var savedListLibrary

    let filter: LibraryView.LibraryFilter
    /// Defaulted so a caller that has no search field — the Favorites tab —
    /// omits it rather than passing a bare `""`.
    var searchText: String = ""

    @State private var episodeSheetItem: EpisodeSheetItem?
    @State private var savedListSheetItem: SavedListSheetItem?
    /// The starred library episodes, fetched in `.task(id:)` once per change rather than on every body pass (a
    /// main-actor SwiftData fetch; audit 11.9). Nil until the first fetch, so the list never flashes every star as
    /// "Not in Your Library" before it lands.
    @State private var favoriteEpisodes: [Episode]?

    /// What the Favorites fetch depends on: the filter (Library keeps this view when its filter picker changes, so
    /// switching to Favorites must rerun the task), the stars, the subscriptions, and a refresh ending (which may have
    /// materialised starred rows).
    private struct FavoritesFetchKey: Equatable {
        let isFavorites: Bool
        let guids: Set<String>
        let subscriptionCount: Int
        let isRefreshing: Bool
    }

    var body: some View {
        // Favorites is built from the stars, not the feed: one bounded
        // fetch of the starred episodes, plus fallback rows for stars with no Episode.
        // Every other filter still reads the whole library, and only it pays for that.
        let favorites: FavoritesList.Result? = filter == .favorites ? favoriteEpisodes.map(favoritesResult) : nil
        let result = favorites?.live ?? LibraryEpisodeList.build(
            episodes: podcastManager.subscriptions.flatMap { $0.episodes },
            filter: filter,
            titleQuery: searchText,
            isDownloaded: downloadManager.isDownloaded,
            isHidden: { podcastManager.episodeActionSync.isHidden(guid: $0) },
            isFavorite: { podcastManager.episodeActionSync.isFavorite(guid: $0) }
        )
        let stored = favorites?.stored ?? []
        // Up Next only: the playing row is read by each row, so the ~5 s position tick re-runs rows, not this list.
        let upNext = playerManager.upNextEpisodeGuids
        let sections = EpisodeArranger.sections(
            episodes: result.episodes,
            arrangement: settingsManager.libraryEpisodeArrangement
        )
        return Group {
            if filter == .favorites && favoriteEpisodes == nil {
                // The first fetch has not landed: neither the empty state nor every star as "Not in Your Library".
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if result.episodes.isEmpty && stored.isEmpty {
                ContentUnavailableView(
                    "No Episodes",
                    systemImage: "list.bullet",
                    description: Text(String(localized: "library.empty.noEpisodesForFilter",
                                             defaultValue: "No episodes match the \(filter.displayName) filter.",
                                             comment: "Empty-state message when the chosen library filter matches nothing. Argument 1 is the filter's own name — All, Groups, Downloaded, Unplayed or In Progress — already localized, so translate this sentence around it."))
                )
            } else {
                List {
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.episodes) { episode in
                                episodeRow(episode, upNext: upNext)
                            }
                        } header: {
                            if let title = section.title { Text(title) }
                        }
                    }

                    // Stars whose Episode is gone — unsubscribed, pruned from the feed,
                    // or starred on another device — drawn from what each remembers.
                    if !stored.isEmpty {
                        Section {
                            ForEach(stored) { entry in
                                StoredFavoriteEntryRow(entry: entry)
                            }
                        } header: {
                            Text(String(localized: "favorites.stored.section",
                                        defaultValue: "Not in Your Library",
                                        comment: "Section header in the Favorites list above starred episodes that are no longer in the user's library — the show was unsubscribed, the episode left the feed, or it was starred on another device. They can still be played and unstarred. Short: iOS may render section headers in capitals."))
                        }
                    }

                    if result.overflowCount > 0 {
                        Text("Showing newest \(result.episodes.count) — \(result.overflowCount) older hidden")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .listRowSeparator(.hidden)
                            .accessibilityLabel("Showing the newest \(result.episodes.count) episodes. \(result.overflowCount) older episodes are hidden.")
                    }
                }
                .listStyle(.plain)
                .miniPlayerScrollInset()
            }
        }
        .task(id: favoritesFetchKey) {
            guard filter == .favorites else { return }
            favoriteEpisodes = podcastManager.favoriteLibraryEpisodes()
        }
        .refreshable {
            let strategy = settingsManager.syncConflictStrategy
            let conflicts = await podcastManager.refreshAndSync(
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                strategy: strategy
            )
            playerManager.deliverConflicts(conflicts, strategy: strategy)
        }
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
    }

    private var favoritesFetchKey: FavoritesFetchKey {
        FavoritesFetchKey(isFavorites: filter == .favorites,
                          guids: podcastManager.episodeActionSync.favoriteEpisodeGuids,
                          subscriptionCount: podcastManager.subscriptions.count,
                          isRefreshing: podcastManager.isRefreshing)
    }

    /// The Favorites list: starred library episodes from the last fetch, and the stars that have no library episode
    /// at all. Built in `body` (in memory) so it sees live download and hidden state.
    private func favoritesResult(_ fetched: [Episode]) -> FavoritesList.Result {
        let sync: EpisodeActionSyncService = podcastManager.episodeActionSync
        return FavoritesList.build(
            favoriteGuids: sync.favoriteEpisodeGuids,
            snapshots: sync.favoriteSnapshots,
            // Held across syncs: reading a model deleted since the fetch traps, so drop those until the refetch.
            liveEpisodes: fetched.filter { $0.modelContext != nil && !$0.isDeleted },
            titleQuery: searchText,
            isDownloaded: downloadManager.isDownloaded,
            isHidden: { sync.isHidden(guid: $0) }
        )
    }

    /// The row is a separate `View` type (`DownloadObservingLibraryEpisodeRow`)
    /// so the `activeDownloads` read happens in *its* tracked scope, not this
    /// one — see that type's doc comment.
    @ViewBuilder
    private func episodeRow(_ episode: Episode, upNext: Set<String>) -> some View {
        DownloadObservingLibraryEpisodeRow(
            episode: episode,
            isDownloaded: downloadManager.isDownloaded(episode.guid),
            isHidden: podcastManager.episodeActionSync.isHidden(guid: episode.guid),
            isFavorite: podcastManager.episodeActionSync.isFavorite(guid: episode.guid),
            isInUpNext: upNext.contains(episode.guid),
            ultraMark: ultraStore?.mark(for: UltraSubject(episode: episode)),
            onDownloadTap: { downloadAction(episode) },
            onMenuAction: { action in handleMenuAction(action, for: episode) },
            onTap: { episodeSheetItem = EpisodeSheetItem(episode: episode) },
            showQueueButton: true,
            swipeLeading: settingsManager.episodeSwipeLeading,
            swipeTrailing: settingsManager.episodeSwipeTrailing
        )
    }

    private func downloadAction(_ episode: Episode) {
        if downloadManager.isDownloaded(episode.guid) {
            downloadManager.deleteDownload(guid: episode.guid)
        } else if let request = DownloadRequest.make(episode: episode, p3Default: settingsManager.p3Enabled) {
            requestDownload(request, using: downloadManager)
        }
    }

    private func handleMenuAction(_ action: EpisodeMenuAction, for episode: Episode) {
        switch action {
        case .play:            playerManager.playEpisode(episode, position: EpisodePlayHelper.startPosition(isPlayed: episode.isPlayed))
        case .favorite:        podcastManager.toggleFavorite(episode: episode)
        case .playNext:        playerManager.addToQueue(episode, playNext: true)
        case .addToQueue:      playerManager.addToQueue(episode)
        case .removeFromQueue:
            // Find the matching QueueItem by GUID and remove it
            if let item = playerManager.audioManager.queue.first(where: { $0.id == episode.guid }) {
                playerManager.removeFromQueue(item)
            } else if playerManager.audioManager.currentItem?.id == episode.guid {
                playerManager.removeCurrentEpisodeFromQueue()
            }
        case .markPlayed:
            if let podcastUrl = episode.podcastUrl {
                if episode.isPlayed {
                    podcastManager.markEpisodeAsUnplayed(podcastUrl: podcastUrl, episodeGuid: episode.guid)
                } else if EpisodeDetailSheetHelper.shouldUsePlayerManager(
                    episodeGuid: episode.guid,
                    currentEpisodeGuid: playerManager.currentEpisodeGuid
                ) {
                    // Currently playing: mark played + advance the queue
                    playerManager.markCurrentEpisodeAsPlayed()
                } else {
                    podcastManager.markEpisodeAsPlayed(podcastUrl: podcastUrl, episodeGuid: episode.guid)
                }
            }
        case .hide:            podcastManager.toggleHidden(episode: episode)
        case .details:         episodeSheetItem = EpisodeSheetItem(episode: episode)
        case .addToPlaylist:   savedListSheetItem = SavedListSheetItem(episode: episode, library: savedListLibrary)
        case .download:        downloadAction(episode)
        }
    }
}

// MARK: - Download-observing row

/// `EpisodeRow` with the live download state attached.
///
/// A separate `View`-conforming type rather than an `EpisodeRow` built inside
/// `LibraryEpisodeListView`'s own view-building scope. `DownloadManager
/// .activeDownloads` is mutated at progress-tick frequency, and `body` plus
/// every `@ViewBuilder` method it calls is ONE tracked scope — so the read that
/// used to sit in `episodeRow(_:)` re-ran this screen's whole filter/sort on
/// every tick of every download.
///
/// Mirrors `PodcastDetailView.DownloadObservingEpisodeRow`, with its caveat:
/// `@Observable` tracks the `activeDownloads` property rather than the
/// subscripted key, so every row's (cheap) body still re-runs on a tick — the
/// parent's does not.
private struct DownloadObservingLibraryEpisodeRow: View {
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(PlayerManager.self) private var playerManager

    let episode: Episode
    let isDownloaded: Bool
    let isHidden: Bool
    let isFavorite: Bool
    let isInUpNext: Bool
    let ultraMark: UltraMarkState?
    let onDownloadTap: () -> Void
    let onMenuAction: (EpisodeMenuAction) -> Void
    let onTap: () -> Void
    let showQueueButton: Bool
    let swipeLeading: EpisodeSwipeAction?
    let swipeTrailing: EpisodeSwipeAction?

    var body: some View {
        // Busy means actively downloading, not "has an entry" — a failed
        // entry is never removed (DownloadManager.swift:126), so mirroring
        // `!= nil` left the spinner + disabled control forever.
        let activeDownload = downloadManager.activeDownloads[episode.guid]
        let isCurrent = playerManager.currentEpisodeGuid == episode.guid
        EpisodeRow(
            episode: episode,
            isPlaying: isCurrent,
            isDownloaded: isDownloaded,
            isDownloading: EpisodeDownloadHelper.isDownloadInProgress(activeDownload),
            isDownloadFailed: EpisodeDownloadHelper.isDownloadFailed(activeDownload),
            isHidden: isHidden,
            isInQueue: isInUpNext || isCurrent,
            isFavorite: isFavorite,
            ultraMark: ultraMark,
            onDownloadTap: onDownloadTap,
            onMenuAction: onMenuAction,
            onTap: onTap,
            showQueueButton: showQueueButton,
            swipeLeading: swipeLeading,
            swipeTrailing: swipeTrailing
        )
    }
}

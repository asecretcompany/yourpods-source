import SwiftUI
import SwiftData

/// A capped preview of episodes from a Library filter or a podcast group.
///
/// Its own `View` struct, and it reads `podcastManager.subscriptions` itself
/// rather than taking the flattened list as a parameter. Hoisting that scan into
/// `HomeView` would make the parent read `subscriptions`, so every feed refresh
/// would invalidate the whole screen including sections that never touch
/// episodes — precisely the failure mode this structure exists to
/// prevent. Several enabled sections therefore repeat the scan; that is the
/// accepted cost, and the sections that share it are the ones that would
/// invalidate together anyway. If profiling on a large library shows it matters,
/// the fix is a memoized flattened-episode cache on `PodcastManager` invalidated
/// by a revision counter — explicitly out of scope until measured.
struct EpisodePreviewSection: View {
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

    let source: HomeEpisodeSource
    let title: String

    @State private var episodeSheetItem: EpisodeSheetItem?
    @State private var savedListSheetItem: SavedListSheetItem?

    var body: some View {
        // A Favorites section is built from the stars, exactly as the Favorites list is,
        // so a star with no Episode shows here too, and the section costs one bounded
        // fetch instead of the library scan below.
        let favorites: FavoritesList.Result? = source == .filter(.favorites) ? favoritesPreview : nil
        // Bind once per body evaluation — this is a full-library scan.
        let episodes = favorites?.live.episodes ?? HomeEpisodeSource.preview(
            episodes: podcastManager.subscriptions.flatMap { $0.episodes },
            source: source,
            groupPodcastUrls: groupPodcastUrls,
            isDownloaded: downloadManager.isDownloaded,
            isHidden: { podcastManager.episodeActionSync.isHidden(guid: $0) },
            isFavorite: { podcastManager.episodeActionSync.isFavorite(guid: $0) }
        )
        // Fallback rows fill whatever of the preview the live ones leave.
        let stored = favorites.map {
            Array($0.stored.prefix(max(0, HomeEpisodeSource.previewCap - $0.live.episodes.count)))
        } ?? []
        // Not-subscribed downloads fill what the library rows leave, as stored favorites do. The
        // list (a second library flatten and a file stat per record) is built only when it can show.
        let downloadedPreview = Self.downloadedPreview(
            source: source, libraryCount: episodes.count, storedCount: stored.count,
            notSubscribed: DownloadsOrder.sorted(
                DownloadsLibrary.make(
                    downloadedGuids: Set(downloadManager.downloadedFiles.keys),
                    libraryGuids: Set(podcastManager.subscriptions.flatMap { $0.episodes.map(\.guid) }),
                    records: downloadManager.records).notSubscribed,
                guid: \.guid, by: .dateAdded,
                downloadDate: downloadManager.downloadDate(for:),
                fileSize: downloadManager.fileSize(for:)))

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if !episodes.isEmpty || !stored.isEmpty {
                    Button {
                        navigationState.openLibrary(filter: source.seeAllFilter)
                    } label: {
                        Text("See All")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel(String(localized: "home.section.seeAll",
                                               defaultValue: "See all in \(title)",
                                               comment: "VoiceOver label for the See All button at the top of a Home section. Argument 1 is the section's own name, which is either a filter name (Downloaded, Unplayed, In Progress) or a group name the user chose."))
                }
            }
            .padding(.horizontal)

            if downloadedPreview.isEmpty {
                Text(String(localized: "home.section.empty",
                            defaultValue: "Nothing here yet.",
                            comment: "One-line placeholder shown in a Home section that has no episodes to show. Keep it short — it sits under the section heading."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            } else {
                // The rows are their OWN View type, and that is the point: they
                // read the playback state, which the 5s progress tick
                // reassigns. Reading it here would put it in the same tracked
                // scope as the full-library scan above and re-run that scan
                // every five seconds throughout playback.
                HomeEpisodePreviewRows(
                    episodes: episodes,
                    onDownloadTap: { downloadAction($0) },
                    onMenuAction: { handleMenuAction($1, for: $0) },
                    onTap: { episodeSheetItem = EpisodeSheetItem(episode: $0) }
                )
                // Each is its own View, so the playback read stays out of this scope.
                VStack(spacing: 0) {
                    ForEach(stored) { entry in
                        StoredFavoriteEntryRow(entry: entry)
                            .padding(.horizontal)
                    }
                    ForEach(downloadedPreview.records, id: \.guid) { record in
                        DownloadedRecordListRow(record: record, onAddToPlaylist: savedListLibrary == nil ? nil : { item in
                            savedListSheetItem = SavedListSheetItem(queueItem: item, library: savedListLibrary)
                        }) { episode in
                            episodeSheetItem = EpisodeSheetItem(episode: episode)
                        }
                        .padding(.horizontal)
                        .padding(.vertical, 4)
                    }
                }
            }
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

    /// Not-subscribed downloads that fit after `libraryCount` library rows.
    static func downloadedRecordFill(libraryCount: Int, notSubscribed: [DownloadRecord]) -> [DownloadRecord] {
        Array(notSubscribed.prefix(max(0, HomeEpisodeSource.previewCap - libraryCount)))
    }

    /// The Downloaded preview's record rows, and whether the whole section is empty.
    ///
    /// Only the Downloaded source draws record rows, and only in the slots the library rows leave.
    /// `notSubscribed` (sorted, newest first) is an autoclosure so the library flatten and the file
    /// stats behind it are skipped for every other source and when the library already fills the
    /// preview. The section is empty only when it has no library, stored or record rows.
    static func downloadedPreview(source: HomeEpisodeSource, libraryCount: Int, storedCount: Int,
                                  notSubscribed: @autoclosure () -> [DownloadRecord])
        -> (records: [DownloadRecord], isEmpty: Bool) {
        let hasSlots = HomeEpisodeSource.previewCap - libraryCount > 0
        let records = source == .filter(.downloaded) && hasSlots
            ? downloadedRecordFill(libraryCount: libraryCount, notSubscribed: notSubscribed())
            : []
        return (records, libraryCount == 0 && storedCount == 0 && records.isEmpty)
    }

    /// The Favorites preview — the Favorites list's own builder, capped for Home.
    private var favoritesPreview: FavoritesList.Result {
        let sync: EpisodeActionSyncService = podcastManager.episodeActionSync
        return FavoritesList.build(
            favoriteGuids: sync.favoriteEpisodeGuids,
            snapshots: sync.favoriteSnapshots,
            liveEpisodes: podcastManager.favoriteLibraryEpisodes(),
            cap: HomeEpisodeSource.previewCap,
            isDownloaded: downloadManager.isDownloaded,
            isHidden: { sync.isHidden(guid: $0) }
        )
    }

    /// Feed URLs belonging to this section's group. Empty for filter sections.
    ///
    /// An unresolved group UUID yields an empty set, so the section renders its
    /// empty state — it is never pruned from the layout. Group deletion is a
    /// hard delete with no tombstone, so "deleted elsewhere" and "not yet synced
    /// to me" are indistinguishable, and dropping the reference would let one
    /// device permanently delete a section another just created.
    private var groupPodcastUrls: Set<String> {
        guard case .group(let id) = source else { return [] }
        return Set(podcastManager.subscriptions.filter { $0.groupId == id }.map(\.url))
    }

    /// Mirrors `LibraryEpisodeListView.downloadAction` verbatim — same helper,
    /// same predicates, so the two screens' download affordance cannot drift.
    private func downloadAction(_ episode: Episode) {
        if downloadManager.isDownloaded(episode.guid) {
            downloadManager.deleteDownload(guid: episode.guid)
        } else if let request = DownloadRequest.make(episode: episode, p3Default: settingsManager.p3Enabled) {
            requestDownload(request, using: downloadManager)
        }
    }

    /// Mirrors `LibraryEpisodeListView.handleMenuAction` verbatim — same
    /// action set, same routing, so a preview row's context menu and VoiceOver
    /// custom actions behave identically to the full Library list.
    private func handleMenuAction(_ action: EpisodeMenuAction, for episode: Episode) {
        switch action {
        case .play:            playerManager.playEpisode(episode, position: EpisodePlayHelper.startPosition(isPlayed: episode.isPlayed))
        case .favorite:        podcastManager.toggleFavorite(episode: episode)
        case .playNext:        playerManager.addToQueue(episode, playNext: true)
        case .addToQueue:      playerManager.addToQueue(episode)
        case .removeFromQueue:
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

// MARK: - Rows

/// The section's rows, in a tracked scope of their own.
///
/// `EpisodePreviewSection.body` runs a full-library scan. `body` and every
/// `@ViewBuilder` method it calls are ONE Observation scope, so a playback read
/// left up there — even in a `@ViewBuilder` row helper, because an eager
/// `VStack` evaluates it during the parent's own body pass — makes the 5s
/// progress timer re-run that scan for as long as anything is playing.
/// `currentEpisodeGuid` and `queuedEpisodeGuids` both resolve to
/// `audioManager.currentItem`, which that timer reassigns. This is the
/// `HomeView` scoping rule, in its `EpisodePreviewSection` form.
///
/// `queuedEpisodeGuids` is bound ONCE here for the whole list rather than per
/// row: it is a computed property that builds a new `Set` from the entire Up
/// Next queue on every access — the same shape, fixed the same way, as in
/// `PodcastDetailView`.
private struct HomeEpisodePreviewRows: View {
    @Environment(\.ultraStore) private var ultraStore
    @Environment(PlayerManager.self) private var playerManager
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(DownloadManager.self) private var downloadManager

    let episodes: [Episode]
    let onDownloadTap: (Episode) -> Void
    let onMenuAction: (Episode, EpisodeMenuAction) -> Void
    let onTap: (Episode) -> Void

    var body: some View {
        let currentGuid = playerManager.currentEpisodeGuid
        let queuedGuids = playerManager.queuedEpisodeGuids

        VStack(spacing: 0) {
            ForEach(episodes) { episode in
                DownloadObservingHomeEpisodeRow(
                    episode: episode,
                    isPlaying: episode.guid == currentGuid,
                    isDownloaded: downloadManager.isDownloaded(episode.guid),
                    isHidden: podcastManager.episodeActionSync.isHidden(guid: episode.guid),
                    isFavorite: podcastManager.episodeActionSync.isFavorite(guid: episode.guid),
                    isInQueue: queuedGuids.contains(episode.guid),
                    ultraMark: ultraStore?.mark(for: UltraSubject(episode: episode)),
                    onDownloadTap: { onDownloadTap(episode) },
                    onMenuAction: { onMenuAction(episode, $0) },
                    onTap: { onTap(episode) }
                )
            }
        }
    }
}

// MARK: - Download-observing row

/// `EpisodeRow` with the live download state attached, mirroring
/// `LibraryEpisodeListView.DownloadObservingLibraryEpisodeRow` — see that
/// type's doc comment for why this is a separate `View`-conforming type
/// rather than a `@ViewBuilder` method on `EpisodePreviewSection`.
private struct DownloadObservingHomeEpisodeRow: View {
    @Environment(DownloadManager.self) private var downloadManager

    let episode: Episode
    let isPlaying: Bool
    let isDownloaded: Bool
    let isHidden: Bool
    let isFavorite: Bool
    let isInQueue: Bool
    let ultraMark: UltraMarkState?
    let onDownloadTap: () -> Void
    let onMenuAction: (EpisodeMenuAction) -> Void
    let onTap: () -> Void

    var body: some View {
        let activeDownload = downloadManager.activeDownloads[episode.guid]
        EpisodeRow(
            episode: episode,
            isPlaying: isPlaying,
            isDownloaded: isDownloaded,
            isDownloading: EpisodeDownloadHelper.isDownloadInProgress(activeDownload),
            isDownloadFailed: EpisodeDownloadHelper.isDownloadFailed(activeDownload),
            isHidden: isHidden,
            isInQueue: isInQueue,
            isFavorite: isFavorite,
            ultraMark: ultraMark,
            onDownloadTap: onDownloadTap,
            onMenuAction: onMenuAction,
            onTap: onTap,
            showQueueButton: true
        )
    }
}

import SwiftUI
import SwiftData

/// Full-screen list of all recently updated episodes (unfiltered by the home limit).
/// Navigated to from the "+N others" overflow card on the Home screen.
struct AllRecentEpisodesView: View {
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

    @State private var episodeSheetItem: EpisodeSheetItem?
    @State private var savedListSheetItem: SavedListSheetItem?

    /// Every reachable recent episode, respecting each show's cap.
    private var allRecentEpisodes: [Episode] {
        RecentlyUpdatedFilter.filter(
            episodes: podcastManager.subscriptions.flatMap { $0.episodes },
            preferences: settingsManager.recentEpisodePreferences,
            surface: .all,
            isHidden: { podcastManager.episodeActionSync.isHidden(guid: $0.guid) }
        ).episodes
    }
    
    var body: some View {
        // Up Next only: the playing row is read by each row, so the ~5 s position tick re-runs rows, not this list.
        let upNext = playerManager.upNextEpisodeGuids
        List {
            ForEach(allRecentEpisodes) { episode in
                DownloadObservingRecentEpisodeRow(
                    episode: episode,
                    isDownloaded: downloadManager.isDownloaded(episode.guid),
                    isHidden: podcastManager.episodeActionSync.isHidden(guid: episode.guid),
                    isFavorite: podcastManager.episodeActionSync.isFavorite(guid: episode.guid),
                    isInUpNext: upNext.contains(episode.guid),
                    ultraMark: ultraStore?.mark(for: UltraSubject(episode: episode)),
                    onDownloadTap: {
                        downloadAction(episode)
                    },
                    onMenuAction: { action in
                        handleMenuAction(action, for: episode)
                    },
                    onTap: {
                        episodeSheetItem = EpisodeSheetItem(episode: episode)
                    },
                    swipeLeading: settingsManager.episodeSwipeLeading,
                    swipeTrailing: settingsManager.episodeSwipeTrailing
                )
            }
        }
        .listStyle(.plain)
        .miniPlayerScrollInset()
        .navigationTitle("All Recent Episodes")
        .refreshable {
            // The strategy is not passed in: `performRefreshAndSync` reads it from
            // settings itself and then delivers the conflicts the sync returned, so a
            // caller cannot forget either half.
            await Self.performRefreshAndSync(
                podcastManager: podcastManager,
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager
            )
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

    private func downloadAction(_ episode: Episode) {
        if downloadManager.isDownloaded(episode.guid) {
            downloadManager.deleteDownload(guid: episode.guid)
        } else if let request = DownloadRequest.make(episode: episode, p3Default: settingsManager.p3Enabled) {
            requestDownload(request, using: downloadManager)
        }
    }

    private func handleMenuAction(_ action: EpisodeMenuAction, for episode: Episode) {
        switch action {
        case .play:
            playerManager.playEpisode(episode, position: EpisodePlayHelper.startPosition(isPlayed: episode.isPlayed))
        case .favorite:
            podcastManager.toggleFavorite(episode: episode)
        case .playNext:
            playerManager.addToQueue(episode, playNext: true)
        case .addToQueue:
            playerManager.addToQueue(episode)
        case .markPlayed:
            if episode.isPlayed {
                podcastManager.markEpisodeAsUnplayed(podcastUrl: episode.podcastUrl ?? "", episodeGuid: episode.guid)
            } else if EpisodeDetailSheetHelper.shouldUsePlayerManager(
                episodeGuid: episode.guid,
                currentEpisodeGuid: playerManager.currentEpisodeGuid
            ) {
                // Currently playing: mark played + advance the queue
                playerManager.markCurrentEpisodeAsPlayed()
            } else {
                podcastManager.markEpisodeAsPlayed(podcastUrl: episode.podcastUrl ?? "", episodeGuid: episode.guid)
            }
        case .hide:
            podcastManager.toggleHidden(episode: episode)
        case .details:
            episodeSheetItem = EpisodeSheetItem(episode: episode)
        case .addToPlaylist:
            savedListSheetItem = SavedListSheetItem(episode: episode, library: savedListLibrary)
        case .download:
            // The ⋯ menu item and the VoiceOver action arrive here; only the visible glyph uses `onDownloadTap`.
            downloadAction(episode)
        case .removeFromQueue:
            // Find the matching QueueItem by GUID and remove it
            if let item = playerManager.audioManager.queue.first(where: { $0.id == episode.guid }) {
                playerManager.removeFromQueue(item)
            } else if playerManager.audioManager.currentItem?.id == episode.guid {
                playerManager.removeCurrentEpisodeFromQueue()
            }
        }
    }

    /// Testable seam: the `.refreshable` closure above calls this and
    /// nothing else, so a test exercising this static function exercises the
    /// production call site without needing to render the view (its
    /// `@Environment` properties can't be populated outside of SwiftUI). Mirrors
    /// `HomeView`'s refresh pattern verbatim — reads `settingsManager.syncConflictStrategy`
    /// and forwards it, then delivers any returned conflicts, instead of silently
    /// inheriting `refreshAndSync`'s `.serverWins` signature default.
    static func performRefreshAndSync(
        podcastManager: PodcastManager,
        playerManager: PlayerManager,
        downloadManager: DownloadManager,
        settingsManager: SettingsManager
    ) async {
        let strategy = settingsManager.syncConflictStrategy
        let conflicts = await podcastManager.refreshAndSync(
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            strategy: strategy
        )
        playerManager.deliverConflicts(conflicts, strategy: strategy)
    }
}

// MARK: - Download-observing row

/// `EpisodeRow` with the live download state attached.
///
/// A separate `View`-conforming type, not an inline `EpisodeRow` in
/// `AllRecentEpisodesView.body`: `DownloadManager.activeDownloads` is mutated at
/// progress-tick frequency, and `body` here rebuilds `allRecentEpisodes` — a
/// `flatMap` over every subscription's episodes, filtered and sorted, up to 500
/// rows — on every pass. Reading the ticking property in that same tracked
/// scope re-runs the whole thing on every tick of every download.
///
/// Mirrors `PodcastDetailView.DownloadObservingEpisodeRow`, with its caveat:
/// `@Observable` tracks the `activeDownloads` property rather than the
/// subscripted key, so every row's (cheap) body still re-runs on a tick — the
/// parent's does not.
private struct DownloadObservingRecentEpisodeRow: View {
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
    let swipeLeading: EpisodeSwipeAction?
    let swipeTrailing: EpisodeSwipeAction?

    var body: some View {
        // Busy means actively downloading — a failed entry is never
        // removed (only success removes one, DownloadManager.swift:126), so
        // "has an entry" would leave the spinner up forever.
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
            swipeLeading: swipeLeading,
            swipeTrailing: swipeTrailing
        )
    }
}

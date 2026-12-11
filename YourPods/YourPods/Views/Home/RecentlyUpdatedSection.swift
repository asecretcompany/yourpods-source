import SwiftUI
import SwiftData

/// The Recently Updated grid, in its own tracked scope.
///
/// Reading `podcastManager.subscriptions` here rather than in `HomeView.body`
/// is the whole point: `body` and every `@ViewBuilder` method it calls are ONE
/// Observation scope, so a read left in the parent re-runs the full-library
/// filter — and re-evaluates every other section — on every feed refresh.
struct RecentlyUpdatedSection: View {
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
    @Environment(\.savedListLibrary) private var savedListLibrary
    @Environment(\.ultraRun) private var ultraRun

    @State private var episodeSheetItem: EpisodeSheetItem?
    @State private var savedListSheetItem: SavedListSheetItem?
    /// The grid's own width, measured; nil before the first layout pass.
    @State private var gridWidth: CGFloat?

    /// A computed property, not a cache — every *access* re-runs the full-library
    /// filter. `body` must bind it to a local once and reuse that binding;
    /// reading it (or per-field accessors derived from it) more than once per
    /// body evaluation re-filters the entire library that many times over
    /// (it was once 5 separate reads in a single render).
    private var recentFilterResult: RecentlyUpdatedFilter.FilterResult {
        RecentlyUpdatedFilter.filter(
            episodes: podcastManager.subscriptions.flatMap { $0.episodes },
            preferences: settingsManager.recentEpisodePreferences,
            surface: .home,
            isHidden: { podcastManager.episodeActionSync.isHidden(guid: $0.guid) }
        )
    }

    var body: some View {
        // Bind once — see `recentFilterResult`'s doc comment.
        let result = recentFilterResult
        let rows = settingsManager.recentRows
        let artwork = settingsManager.recentArtworkSize

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Recently Updated")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                // Persistent entry to the full new-episodes list. Shows
                // "+N more" when the settings limit hides some, else
                // "See All" so the full list is always reachable.
                if !result.episodes.isEmpty {
                    NavigationLink {
                        AllRecentEpisodesView()
                    } label: {
                        Group {
                            if result.overflowCount > 0 {
                                Text("+\(result.overflowCount) more")
                            } else {
                                Text("See All")
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal)

            if result.episodes.isEmpty {
                HStack {
                    Spacer()
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title)
                            .foregroundStyle(.green)
                        Text("You're all caught up!")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 24)
                    Spacer()
                }
            } else {
                recentEpisodesGrid(episodes: result.episodes, rows: rows, artwork: artwork)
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

    /// Determines if an episode is "new" based on the podcast's markedPlayedBefore date.
    private func isNewEpisode(_ episode: Episode) -> Bool {
        guard let podcast = episode.podcast else { return false }
        // Guard: podcast may be mid-deletion (deleted from context but SwiftUI hasn't
        // refreshed its @Query yet). effectiveSettings is safe to call here now.
        guard !podcast.isDeleted else { return false }
        guard let markedBefore = podcast.effectiveSettings.markedPlayedBefore else { return true }
        guard let pubDate = episode.pubDate else { return false }
        return pubDate > markedBefore
    }

    /// Dynamically chooses centered grid or horizontal scroll based on available width.
    @ViewBuilder
    private func recentEpisodesGrid(episodes: [Episode], rows: Int, artwork: RecentArtworkSize) -> some View {
        GeometryReader { geo in
            let containerWidth = geo.size.width
            let columnsPerRow = RecentGridLayout.columnsPerRow(availableWidth: containerWidth, artwork: artwork)

            if RecentGridLayout.fitsOnScreen(episodeCount: episodes.count, availableWidth: containerWidth,
                                             rows: rows, artwork: artwork) {
                // All episodes fit in the chosen row count — centered grid
                let columns = Array(repeating: GridItem(.flexible(), spacing: RecentGridLayout.cardSpacing),
                                    count: columnsPerRow)
                LazyVGrid(columns: columns, spacing: RecentGridLayout.rowSpacing) {
                    ForEach(episodes) { episode in
                        recentEpisodeButton(for: episode, artwork: artwork)
                    }
                }
                .padding(.horizontal)
            } else {
                // More episodes than fit — horizontally scrollable grid
                ScrollView(.horizontal, showsIndicators: false) {
                    let gridRows = Array(
                        repeating: GridItem(.fixed(RecentGridLayout.rowHeight(artwork: artwork)),
                                            spacing: RecentGridLayout.cardSpacing),
                        count: RecentGridLayout.clampRows(rows))
                    LazyHGrid(rows: gridRows, spacing: RecentGridLayout.cardSpacing) {
                        ForEach(episodes) { episode in
                            recentEpisodeButton(for: episode, artwork: artwork)
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
        // A GeometryReader fills its parent, so its height is set from outside
        // it: from the same width the grid lays out at, measured here. Never the
        // screen's width. In a Mac window, Split View or Stage Manager the window
        // is narrower, the grid wraps to more rows than that height reserves, and
        // the extra row draws over the next section.
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
        .frame(height: gridWidth.map {
            RecentGridLayout.gridHeight(episodeCount: episodes.count, availableWidth: $0,
                                        rows: rows, artwork: artwork)
        })
    }

    @ViewBuilder
    private func recentEpisodeButton(for episode: Episode, artwork: RecentArtworkSize) -> some View {
        RecentEpisodeButton(
            episode: episode,
            isNew: isNewEpisode(episode),
            artwork: artwork,
            onPlay: { playerManager.playEpisode(episode) },
            onPlayNext: { playerManager.addToQueue(episode, playNext: true) },
            onAddToQueue: { playerManager.addToQueue(episode) },
            onAddToPlaylist: { savedListSheetItem = SavedListSheetItem(episode: episode, library: savedListLibrary) },
            onDownload: { downloadAction(episode) },
            onMarkPlayed: { markEpisodePlayed(episode) },
            onToggleHidden: { podcastManager.toggleHidden(episode: episode) },
            onDetails: { episodeSheetItem = EpisodeSheetItem(episode: episode) }
        )
        .adaptiveEpisodeDragSource { .episode(episode) }
    }

    /// Mark an episode played. If it is the one currently playing, route through
    /// PlayerManager so playback advances to the next queued episode (or stops when
    /// Up Next is empty) instead of leaving a played episode playing — the same
    /// gate EpisodeDetailSheet uses.
    private func markEpisodePlayed(_ episode: Episode) {
        if EpisodeDetailSheetHelper.shouldUsePlayerManager(
            episodeGuid: episode.guid,
            currentEpisodeGuid: playerManager.currentEpisodeGuid
        ) {
            playerManager.markCurrentEpisodeAsPlayed()
        } else {
            podcastManager.markEpisodeAsPlayed(
                podcastUrl: episode.podcastUrl ?? "",
                episodeGuid: episode.guid
            )
        }
    }

    /// Toggle download state for an episode from context menu.
    private func downloadAction(_ episode: Episode) {
        if downloadManager.isDownloaded(episode.guid) {
            downloadManager.deleteDownload(guid: episode.guid)
        } else if let request = DownloadRequest.make(episode: episode, p3Default: settingsManager.p3Enabled) {
            requestDownload(request, using: downloadManager)
        }
    }
}

// MARK: - Recent Episode Button

/// The Recently Updated card, its context menu, and its VoiceOver actions.
///
/// A genuinely separate `View`-conforming type rather than a `@ViewBuilder`
/// method of `HomeView`, and that is the whole point. The download affordance
/// has to read `DownloadManager.activeDownloads` to know the last attempt
/// failed, and that property is mutated at progress-tick frequency.
/// `HomeView.body` binds `recentFilterResult` — a filter+sort over every
/// episode of every subscription — once per pass, and `body` plus every
/// `@ViewBuilder` method it calls is ONE tracked scope: a read left in
/// `recentEpisodeButton(for:)` would re-run that full-library pass on every
/// tick of every download (the per-section scoping's cost, re-introduced by the
/// affordance fix).
///
/// Mirrors `PodcastDetailView.DownloadObservingEpisodeRow`, caveat included:
/// under `@Observable` the dependency is on the `activeDownloads` property, not
/// the subscripted key, so every card's (cheap) body still re-runs on a tick.
/// The parent's does not, which is the whole win.
private struct RecentEpisodeButton: View {
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(DownloadManager.self) private var downloadManager
    /// Optional key, read only to decide whether the menu offers Add to Playlist.
    @Environment(\.savedListLibrary) private var savedListLibrary

    let episode: Episode
    let isNew: Bool
    let artwork: RecentArtworkSize
    let onPlay: () -> Void
    let onPlayNext: () -> Void
    let onAddToQueue: () -> Void
    let onAddToPlaylist: () -> Void
    let onDownload: () -> Void
    let onMarkPlayed: () -> Void
    let onToggleHidden: () -> Void
    let onDetails: () -> Void

    var body: some View {
        let isDownloaded = downloadManager.isDownloaded(episode.guid)
        // A failed entry is never removed from activeDownloads (only
        // success removes one, DownloadManager.swift:126), so this is the
        // state the user sits in until they retry.
        let isDownloadFailed = EpisodeDownloadHelper.isDownloadFailed(
            downloadManager.activeDownloads[episode.guid])
        let isHidden = podcastManager.episodeActionSync.isHidden(guid: episode.guid)

        Button(action: onDetails) {
            RecentEpisodeCard(
                episode: episode,
                isNew: isNew,
                artwork: artwork,
                podcastArtworkUrl: episode.podcast?.logoUrl
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(action: onPlay) {
                Label("Play", systemImage: "play.fill")
            }
            Button(action: onPlayNext) {
                Label("Play Next", systemImage: "text.insert")
            }
            Button(action: onAddToQueue) {
                Label("Add to Queue", systemImage: "text.append")
            }
            if savedListLibrary != nil {
                Button(action: onAddToPlaylist) {
                    Label("Add to Playlist…", systemImage: "text.badge.plus")
                }
            }
            Divider()
            Button(action: onDownload) {
                Label(
                    EpisodeDownloadHelper.downloadLabel(isDownloaded: isDownloaded, isFailed: isDownloadFailed),
                    systemImage: EpisodeDownloadHelper.downloadIcon(isDownloaded: isDownloaded, isFailed: isDownloadFailed)
                )
            }
            Button(action: onMarkPlayed) {
                Label("Mark as Played", systemImage: "checkmark.circle")
            }
            Button(action: onToggleHidden) {
                Label(isHidden ? "Unhide" : "Hide", systemImage: isHidden ? "eye" : "eye.slash")
            }
            Divider()
            Button(action: onDetails) {
                Label("Details", systemImage: "info.circle")
            }
        }
        // MARK: VoiceOver - Recent Episodes
        .accessibilityAction(named: "Play") { onPlay() }
        .accessibilityAction(named: "Play Next") { onPlayNext() }
        .accessibilityAction(named: "Add to Queue") { onAddToQueue() }
        .accessibilityActions {
            if savedListLibrary != nil {
                Button("Add to Playlist", action: onAddToPlaylist)
            }
        }
        .accessibilityAction(named: EpisodeDownloadHelper.accessibilityActionName(isDownloaded: isDownloaded, isFailed: isDownloadFailed)) { onDownload() }
        .accessibilityAction(named: "Mark as Played") { onMarkPlayed() }
        .accessibilityAction(named: isHidden ? "Unhide" : "Hide") { onToggleHidden() }
        .accessibilityAction(named: "Details") { onDetails() }
    }
}

// MARK: - Recent Episode Card

private struct RecentEpisodeCard: View {
    let episode: Episode
    let isNew: Bool
    let artwork: RecentArtworkSize
    var podcastArtworkUrl: String?

    var body: some View {
        let width = RecentGridLayout.cardWidth(artwork: artwork)
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                // Episode art, fallback to podcast art
                let imageUrl = episode.imageUrl ?? podcastArtworkUrl ?? episode.podcast?.logoUrl
                CachedAsyncImage(url: URL(string: imageUrl ?? "")) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(.quaternary)
                        .overlay {
                            Image(systemName: "waveform")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                        }
                }
                .frame(width: width, height: width)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 10))

                // NEW badge
                if isNew {
                    Text(String(localized: "episode.badge.new",
                                defaultValue: "NEW",
                                comment: "Small badge on an episode the user has not seen yet. English styles it all-caps; use your language's normal badge convention rather than copying the capitalisation."))
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.accentColor)
                        .clipShape(Capsule())
                        .padding(4)
                }
            }
            Text(episode.title)
                .font(.caption.bold())
                .foregroundStyle(.primary)
                .lineLimit(2)
                .frame(width: width, alignment: .leading)
            if let podcastTitle = episode.podcastTitle {
                Text(podcastTitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: width, alignment: .leading)
            }
        }
        .frame(width: width)
        // MARK: VoiceOver
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(EpisodeAccessibility.cardLabel(
            title: episode.title,
            podcastTitle: episode.podcastTitle,
            isNew: isNew
        ))
    }
}

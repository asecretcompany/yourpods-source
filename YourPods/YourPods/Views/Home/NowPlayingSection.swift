import SwiftUI

// MARK: - Now Playing Section

/// Wraps the conditional "Now Playing" header + card. Reading
/// `playerManager.audioManager.currentItem` here — rather than inline in
/// `HomeView.body` — scopes that read (and its ~5s position-tick
/// invalidation) to this view's own body evaluation. See `HomeView`.
struct NowPlayingSection: View {
    @Environment(PlayerManager.self) private var playerManager

    var body: some View {
        if let item = playerManager.audioManager.currentItem {
            VStack(alignment: .leading, spacing: 12) {
                Text("Now Playing")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal)

                NowPlayingCard(item: item)
                    .padding(.horizontal)
            }
        }
    }
}

// MARK: - Now Playing Card

private struct NowPlayingCard: View {
    let item: QueueItem
    @Environment(PlayerManager.self) private var playerManager
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(ChapterCoordinator.self) private var chapterCoordinator
    /// Read only to hand on to the chapter list, whose note editor opens the episode page
    /// in its own macOS sheet window.
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(SettingsManager.self) private var settings
    @Environment(NavigationState.self) private var navigationState
    @State private var showChapters = false

    /// Chapters for the currently-playing item, owned by `ChapterCoordinator`
    /// — the same resolved (embedded-first) list the mini player and CarPlay
    /// show. This card is the now-playing card (it renders the current
    /// `item`), so it's a currently-playing surface and reads the coordinator directly rather than running its own
    /// feed-only `ChapterService.fetchAllChapters`, which showed nothing for
    /// episodes whose chapters are embedded in the audio file.
    private var chapters: [Chapter] { chapterCoordinator.visibleChapters }

    /// Artwork size — 15% smaller than the original 60pt.
    private static let artworkSize: CGFloat = 51

    /// Current chapter based on playback position.
    private var currentChapter: Chapter? {
        guard !chapters.isEmpty else { return nil }
        let pos = playerManager.currentPosition
        return chapters.last(where: { $0.startTime <= pos })
    }

    var body: some View {
        Button {
            playerManager.togglePlayPause()
        } label: {
            VStack(spacing: 0) {
                // Album art
                CachedAsyncImage(url: URL(string: item.displayArtworkUrl ?? "")) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                }
                .frame(width: Self.artworkSize, height: Self.artworkSize)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .padding(.top, 10)
                .padding(.bottom, 6)

                // Thin info strip below artwork
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        // Title
                        Text(item.title)
                            .font(.caption.bold())
                            .lineLimit(1)

                        // Condensed metadata: podcast · date · duration/progress
                        HStack(spacing: 4) {
                            Text(item.podcastTitle)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            let meta = NowPlayingCardHelper.condensedMetadata(
                                pubDate: item.pubDate,
                                durationSeconds: item.durationSeconds,
                                position: playerManager.currentPosition,
                                totalDuration: playerManager.currentDuration
                            )
                            if !meta.isEmpty {
                                Text(verbatim: "·")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                Text(meta)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                        }

                        // Chapter indicator
                        if let chapter = currentChapter {
                            Text(chapter.title)
                                .font(.system(size: 9))
                                .foregroundStyle(Color.accentColor)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    // `displaysPlaying`, not `isPlaying`: the tap is `togglePlayPause()`, which pauses during a topic's jump
                    // so the glyph and the spoken state follow what the tap will do.
                    Image(systemName: playerManager.displaysPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.tint)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            .yourPodsGlass(role: .card, cornerRadius: 12)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showChapters) {
            ChapterListSheet(
                chapters: chapters,
                currentPosition: playerManager.currentPosition,
                sourceSwitch: chapterCoordinator.sourceSwitch(for: playerManager.audioManager.currentItem),
                ultraCaveat: chapterCoordinator.source == .ultra
                    ? UltraCaveatView(times: true, approximate: UltraTimelineShift.isShifted(
                        loadedDuration: playerManager.currentDuration,
                        measuredDurationSec: chapterCoordinator.ultraChoice?.measuredDurationSec, loadedMatches: true))
                    : nil,
                ultraRating: chapterCoordinator.source == .ultra
                    ? chapterCoordinator.ultraRatingTarget.map { UltraRatingRow(target: $0, shownLanguage: nil) }
                    : nil
            ) { chapter in
                playerManager.seek(to: chapter.startTime)
                showChapters = false
            }
            // macOS sheets are separate windows and inherit no @Observable
            // environment — see AppEnvironmentModifier.swift.
            .environment(playerManager)
            .environment(podcastManager)
            .environment(downloadManager)
            .environment(settings)
            .environment(navigationState)
            .environment(\.ultraVotes, chapterCoordinator.ultraVoteBook)
            .presentationDetents([.medium, .large])
        }
        .simultaneousGesture(
            // Long-press opens chapters if available
            LongPressGesture().onEnded { _ in
                if !chapters.isEmpty {
                    showChapters = true
                }
            }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(EpisodeAccessibility.nowPlayingLabel(
            title: item.title,
            podcastTitle: item.podcastTitle,
            isPlaying: playerManager.displaysPlaying
        ))
        #if os(macOS)
        .accessibilityHint(playerManager.displaysPlaying ? "Pauses playback" : "Plays the episode")
        #else
        .accessibilityHint(playerManager.displaysPlaying ? "Double tap to pause" : "Double tap to play")
        #endif
        .accessibilityActions {
            if !chapters.isEmpty { Button("Chapters") { showChapters = true } }
        }
    }
}

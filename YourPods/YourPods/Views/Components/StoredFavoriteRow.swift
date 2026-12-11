import SwiftUI

/// `StoredFavoriteRow` wired to the managers, in a tracked scope of its own.
///
/// Its own `View` so the playback read (`currentEpisodeGuid`, which the progress timer
/// reassigns) re-evaluates this row alone — not the list or Home section above it, whose
/// body runs the favorites fetch. Same reason `HomeEpisodePreviewRows` exists.
struct StoredFavoriteEntryRow: View {
    @Environment(PlayerManager.self) private var playerManager
    @Environment(PodcastManager.self) private var podcastManager

    let entry: FavoritesList.StoredEntry

    var body: some View {
        StoredFavoriteRow(
            entry: entry,
            isPlaying: playerManager.currentEpisodeGuid == entry.id,
            onPlay: { playerManager.playStoredFavorite(entry) },
            onUnfavorite: { podcastManager.unfavoriteStored(guid: entry.id) }
        )
        .adaptiveEpisodeDragSource { .favorite(guid: entry.id) }
    }
}

/// A favorite whose `Episode` row is gone, drawn from what the star remembers.
///
/// Laid out like `EpisodeRow` so the Favorites list reads as one list, but with only the
/// two actions that still mean something without an `Episode`: play it (when an audio URL
/// is known — it streams through the ordinary play path) and unstar it. Download,
/// hide and mark-played still need an `Episode` row. The entry wrapper also supports
/// dragging into Up Next when the live star remembers both feed and audio identity.
struct StoredFavoriteRow: View {
    let entry: FavoritesList.StoredEntry
    let isPlaying: Bool
    let onPlay: () -> Void
    let onUnfavorite: () -> Void

    private var canPlay: Bool { entry.audioUrl != nil }

    var body: some View {
        Button {
            if canPlay { onPlay() }
        } label: {
            HStack(spacing: 10) {
                artwork

                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.snapshot?.displayTitle ?? FavoriteEpisodeSnapshot.placeholderTitle)
                        .font(.subheadline.bold())
                        .foregroundColor(titleColor)
                        .lineLimit(2)

                    if let subtitle = Self.subtitle(for: entry) {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                if canPlay {
                    Image(systemName: isPlaying ? "speaker.wave.2.fill" : "play.circle")
                        .font(.body)
                        .foregroundColor(isPlaying ? .accentColor : .secondary)
                        .accessibilityHidden(true)
                }

                Button(action: onUnfavorite) {
                    Image(systemName: "star.fill")
                        .font(.body)
                        .foregroundColor(.yellow)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove from Favorites")
                .macTooltip("Remove from Favorites")
            }
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4)
        // MARK: VoiceOver — one element, like EpisodeRow, with its actions as custom actions.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(for: entry))
        .accessibilityHint(Self.accessibilityHint(canPlay: canPlay))
        .accessibilityAddTraits(canPlay ? .startsMediaSession : [])
        .accessibilityActions {
            if canPlay {
                Button("Play", action: onPlay)
            }
            Button("Remove from Favorites", action: onUnfavorite)
        }
        .contextMenu {
            if canPlay {
                Button(action: onPlay) {
                    Label("Play", systemImage: "play.fill")
                }
            }
            Button(action: onUnfavorite) {
                Label("Remove from Favorites", systemImage: "star.slash")
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(action: onUnfavorite) {
                // Localised by value — `Label(_:systemImage:)` with a String does not reach
                // the catalog on its own. Same key and comment as `EpisodeRow`'s swipe.
                Label(String(localized: "episode.swipe.unfavorite",
                             defaultValue: "Unfavorite",
                             comment: "Swipe action label on an episode row that is already starred; swiping removes the star. Pairs with 'Favorite'. Keep it short — it sits in a narrow swipe tray under a small glyph."),
                      systemImage: "star.slash")
            }
            .tint(.yellow)
        }
    }

    private var titleColor: Color {
        if entry.title == nil { return .secondary }
        return isPlaying ? .accentColor : .primary
    }

    private var artwork: some View {
        CachedAsyncImage(url: URL(string: entry.snapshot?.artworkUrl ?? "")) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                .overlay {
                    Image(systemName: "star")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
    }

    // MARK: - Copy

    /// Show title, falling back to the audio host so a bare star still says where it is
    /// from. Nil when there is nothing at all to say.
    static func subtitle(for entry: FavoritesList.StoredEntry) -> String? {
        if let show = entry.snapshot?.podcastTitle, !show.isEmpty { return show }
        return entry.audioUrl.flatMap { URL(string: $0)?.host }
    }

    static func accessibilityLabel(for entry: FavoritesList.StoredEntry) -> String {
        let title = entry.snapshot?.displayTitle ?? FavoriteEpisodeSnapshot.placeholderTitle
        if let show = entry.snapshot?.podcastTitle, !show.isEmpty {
            return String(localized: "favorites.stored.a11y",
                          defaultValue: "\(title), \(show). Favorited, not in your library.",
                          comment: "VoiceOver label for a favorited episode whose feed entry is gone, so it is drawn from what the star saved. Argument 1 is the episode title, argument 2 the show's name. Spoken, so full sentences.")
        }
        return String(localized: "favorites.stored.a11y.noShow",
                      defaultValue: "\(title). Favorited, not in your library.",
                      comment: "VoiceOver label for a favorited episode whose feed entry is gone and whose show is not known. Argument 1 is the episode title (or 'Untitled Episode'). Spoken, so full sentences.")
    }

    /// Empty when there is nothing to play: a row with no audio URL does nothing on
    /// activation, and a hint promising playback would be a lie.
    static func accessibilityHint(canPlay: Bool) -> String {
        guard canPlay else { return "" }
        return String(localized: "favorites.stored.a11y.hint",
                      defaultValue: "Plays the episode.",
                      comment: "VoiceOver hint for a favorited episode that is no longer in the library but can still be streamed. Spoken after the row's label, so a short sentence.")
    }
}

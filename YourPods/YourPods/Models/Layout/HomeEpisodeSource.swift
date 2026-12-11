import Foundation

/// What an episode preview section on Home draws from.
///
/// `filter` and `group` share one implementation parameterized by source, which
/// is why they share one catalog `type` and differ only by `param`.
enum HomeEpisodeSource: Hashable {
    case filter(LibraryView.LibraryFilter)
    case group(id: String)

    /// Episodes shown before "See All". Deliberately small: Home is a set of
    /// previews, and the full list is one tap away.
    static let previewCap = 5

    /// The Library lens "See All" routes to.
    var seeAllFilter: LibraryView.LibraryFilter {
        switch self {
        case .filter(let filter): return filter
        case .group:              return .groups
        }
    }

    /// Build the capped preview.
    ///
    /// Filter sections delegate to `LibraryEpisodeList.build`, so Home and the
    /// Library cannot drift on what "unplayed" means. Group sections cannot:
    /// `LibraryFilter.groups` is podcast-only and returns no episodes by design,
    /// so a group draws its own membership and applies only the hide rule —
    /// deliberately including played episodes, since a group section is a lens
    /// on the group rather than another unplayed filter.
    static func preview(
        episodes: [Episode],
        source: HomeEpisodeSource,
        groupPodcastUrls: Set<String>,
        cap: Int = previewCap,
        isDownloaded: (String) -> Bool,
        isHidden: (String) -> Bool,
        isFavorite: (String) -> Bool
    ) -> [Episode] {
        switch source {
        case .filter(let filter):
            return LibraryEpisodeList.build(
                episodes: episodes,
                filter: filter,
                cap: cap,
                isDownloaded: isDownloaded,
                isHidden: isHidden,
                isFavorite: isFavorite
            ).episodes

        case .group:
            let matched = episodes.filter { episode in
                guard !isHidden(episode.guid) else { return false }
                guard !episode.isStale else { return false }
                guard let url = episode.podcastUrl ?? episode.podcast?.url else { return false }
                return groupPodcastUrls.contains(url)
            }
            let sorted = matched.sorted(by: episodesByFeedOrder)
            return Array(sorted.prefix(cap))
        }
    }
}

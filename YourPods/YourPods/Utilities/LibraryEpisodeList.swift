import Foundation

/// Builds the flat, capped episode list for the Library's Episode lens.
/// Filter predicates are shared with the podcast lens via `EpisodeFilterPredicate`.
enum LibraryEpisodeList {

    /// Newest-N cap for the episode lens (spec: guards an unbounded "All").
    static let defaultCap = 200

    struct Result {
        let episodes: [Episode]
        /// Matches beyond the cap (drives the "older hidden" footer). 0 when nothing hidden.
        let overflowCount: Int
    }

    /// The single per-episode membership rule for a Library filter.
    ///
    /// Both lenses go through here — the podcast lens asks "does any episode of this
    /// show match?", the episode lens "which episodes match?" — so the design's
    /// parity requirement holds structurally rather than by two call sites
    /// remembering to stay in step. Sharing only `EpisodeFilterPredicate` was not
    /// enough: the hide check sat in the episode lens alone, so a show whose only
    /// download (or only started episode) had been shelved still qualified under
    /// Downloaded / In Progress and then opened to an empty list.
    /// - Parameter isFavorite: Required, deliberately not defaulted. A defaulted
    ///   `{ _ in false }` would make the Favorites lens render an empty list at
    ///   any call site that forgot to pass it — indistinguishable, on screen,
    ///   from "you have not starred anything yet". Making it required is what
    ///   forces the compiler to enumerate every site instead, the same reasoning
    ///   `TabDestination` gives for being an enum rather than an `Int`.
    static func matches(
        _ ep: Episode,
        filter: LibraryView.LibraryFilter,
        isDownloaded: (String) -> Bool,
        isHidden: (String) -> Bool,
        isFavorite: (String) -> Bool
    ) -> Bool {
        // Respect the user's hide action first, matching podcast detail.
        guard !isHidden(ep.guid) else { return false }
        switch filter {
        case .all:        return !ep.isStale
        case .downloaded: return EpisodeFilterPredicate.isDownloaded(ep, isDownloaded: isDownloaded)
        case .unplayed:   return EpisodeFilterPredicate.isUnplayed(ep, isHidden: { isHidden($0.guid) })
        case .inProgress: return EpisodeFilterPredicate.isInProgress(ep)
        case .groups:     return false   // Groups is podcast-only — no episode lens.
        // Starring is an explicit user act, so a favorited episode stays in the
        // lens whatever its played state — unlike Unplayed, this list is not
        // supposed to drain as the user listens.
        case .favorites:  return isFavorite(ep.guid)
        }
    }

    static func build(
        episodes: [Episode],
        filter: LibraryView.LibraryFilter,
        titleQuery: String = "",
        cap: Int = defaultCap,
        isDownloaded: (String) -> Bool,
        isHidden: (String) -> Bool,
        isFavorite: (String) -> Bool
    ) -> Result {
        // 1. Shared membership rule (hide check included).
        var matched = episodes.filter {
            matches($0, filter: filter, isDownloaded: isDownloaded, isHidden: isHidden, isFavorite: isFavorite)
        }

        // 2. Optional text query on episode title or podcast title.
        let query = titleQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            matched = matched.filter {
                $0.title.localizedCaseInsensitiveContains(query)
                    || ($0.podcastTitle?.localizedCaseInsensitiveContains(query) ?? false)
            }
        }

        // 3. Newest-first by pubDate.
        let sorted = matched.sorted(by: episodesByFeedOrder)

        // 4. Cap and report overflow.
        return Result(
            episodes: Array(sorted.prefix(cap)),
            overflowCount: max(0, sorted.count - cap)
        )
    }
}

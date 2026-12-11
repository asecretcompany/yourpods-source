import Foundation

/// Builds the Favorites list from the stars themselves, not from the feed.
///
/// Before this, Favorites was `subscriptions.flatMap { $0.episodes }` filtered by the
/// star — a feed join — so a star whose `Episode` row was gone (unsubscribed show, a star
/// made on another device for an episode this one never fetched, a server star keyed by
/// an audio URL) silently fell out of the list while the star itself survived. Now the
/// star set drives the list: a star with a live `Episode` draws that episode's full row,
/// and one without draws a fallback row from its `FavoriteEpisodeSnapshot`.
///
/// Pure, so membership is tested without SwiftUI. The caller supplies the live episodes
/// from one bounded fetch of the starred GUIDs — never a walk of the whole library.
enum FavoritesList {

    /// A star with no live `Episode` behind it.
    struct StoredEntry: Identifiable, Equatable {
        /// The star's key — normally the episode GUID, an audio URL for a star that
        /// arrived from the server with no GUID.
        let id: String
        /// What the star remembers; nil for a legacy star nothing has backfilled yet.
        let snapshot: FavoriteEpisodeSnapshot?

        /// The remembered title, or nil when the row must draw a placeholder.
        var title: String? { snapshot?.title.flatMap { $0.isEmpty ? nil : $0 } }
        /// Playable when an audio URL is known.
        var audioUrl: String? { snapshot?.episodeUrl.flatMap { $0.isEmpty ? nil : $0 } }
    }

    struct Result {
        /// Starred episodes that are in the library, by the Library's own rules.
        let live: LibraryEpisodeList.Result
        /// Stars with no live episode, drawn from what they remember.
        let stored: [StoredEntry]

        var isEmpty: Bool { live.episodes.isEmpty && stored.isEmpty }
    }

    static func build(
        favoriteGuids: Set<String>,
        snapshots: [String: FavoriteEpisodeSnapshot],
        liveEpisodes: [Episode],
        titleQuery: String = "",
        cap: Int = LibraryEpisodeList.defaultCap,
        isDownloaded: (String) -> Bool,
        isHidden: (String) -> Bool
    ) -> Result {
        let live = LibraryEpisodeList.build(
            episodes: liveEpisodes,
            filter: .favorites,
            titleQuery: titleQuery,
            cap: cap,
            isDownloaded: isDownloaded,
            isHidden: isHidden,
            isFavorite: { favoriteGuids.contains($0) }
        )

        // Every starred key a live episode answers for — by GUID, and by audio URL for a
        // star the server keyed by URL. Taken from ALL live episodes, not the capped page,
        // so an episode past the cap is never redrawn as a fallback row.
        var answered = Set<String>()
        for episode in liveEpisodes {
            answered.insert(episode.guid)
            if let audioUrl = episode.audioUrl { answered.insert(audioUrl) }
        }

        let query = titleQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let stored = favoriteGuids
            .filter { !answered.contains($0) && !isHidden($0) }
            .map { StoredEntry(id: $0, snapshot: snapshots[$0]) }
            .filter { entry in
                guard let url = entry.audioUrl else { return true }
                return !answered.contains(url)
            }
            .filter { entry in
                guard !query.isEmpty else { return true }
                return (entry.snapshot?.title?.localizedCaseInsensitiveContains(query) ?? false)
                    || (entry.snapshot?.podcastTitle?.localizedCaseInsensitiveContains(query) ?? false)
            }
            .sorted(by: storedOrder)

        return Result(live: live, stored: Array(stored.prefix(cap)))
    }

    /// Newest first like the live rows, undated last, then by title and key so the order
    /// is stable from one render to the next.
    private static func storedOrder(_ a: StoredEntry, _ b: StoredEntry) -> Bool {
        switch (a.snapshot?.pubDate, b.snapshot?.pubDate) {
        case let (lhs?, rhs?) where lhs != rhs: return lhs > rhs
        case (.some, nil): return true
        case (nil, .some): return false
        default:
            let lhs = a.title ?? "", rhs = b.title ?? ""
            if lhs != rhs { return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending }
            return a.id < b.id
        }
    }
}

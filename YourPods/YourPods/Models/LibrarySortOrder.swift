import Foundation

/// How the Library orders the subscribed podcasts.
///
/// The raw values are English, stable, and **shared with the web player** —
/// `custom` / `title` / `recent` / `unplayed`. They are
/// persisted and compared, so a rename here silently resets every user's chosen
/// sort; display strings live in `displayName` instead. Same rule
/// `LibraryView.LibraryFilter` documents for its own raw values.
///
/// The selection is **device-local and deliberately unsynced.** Library manual
/// order is local by construction on both platforms — subscriptions are bare
/// URLs on the wire, there is no `sort_order` column and no reorder endpoint, so
/// `Podcast.sortOrder` never leaves the device. Syncing the *selection* "Custom"
/// without the *order* would make two devices show visibly different lists while
/// claiming to be in sync: strictly worse than an honest divergence. Sharing the
/// spelling with web is what keeps a future audit from reading that divergence
/// as a forgotten port.
enum LibrarySortOrder: String, CaseIterable {
    /// The user's hand-built drag order, held in `Podcast.sortOrder`.
    case custom
    /// Alphabetical by title.
    case title
    /// Most recently published episode first.
    case recent
    /// Largest unplayed backlog first — badge-count order.
    case unplayed

    var displayName: String {
        switch self {
        case .custom:
            return String(localized: "library.sort.custom",
                          defaultValue: "Custom",
                          comment: "Library sort option that keeps the user's own hand-arranged order of podcasts, set by dragging. Sits beside A–Z, Recently Updated and Most Unplayed in a picker.")
        case .title:
            return String(localized: "library.sort.title",
                          defaultValue: "A–Z",
                          comment: "Library sort option ordering podcasts alphabetically by title. Use the alphabet range natural to the language (German 'A–Z', Spanish 'A–Z'); keep it very short — it sits in a picker row.")
        case .recent:
            return String(localized: "library.sort.recent",
                          defaultValue: "Recently Updated",
                          comment: "Library sort option putting the podcasts that published most recently at the top. 'Updated' refers to a new episode arriving, not to the app updating.")
        case .unplayed:
            return String(localized: "library.sort.unplayed",
                          defaultValue: "Most Unplayed",
                          comment: "Library sort option putting the podcasts with the largest backlog of unlistened episodes at the top — the 'what should I listen to next' order. Counts unplayed episodes, not played ones.")
        }
    }
}

/// Applies a `LibrarySortOrder` to a list of podcasts.
///
/// **Never writes.** Sorting is a view concern; `Podcast.sortOrder` is only ever
/// rewritten by an explicit drag through `PodcastManager.reorderSubscriptions`.
/// If choosing A–Z renormalised `sortOrder`, the user's hand-built order would
/// be destroyed the first time they glanced at the alphabetical view and Custom
/// could never come back — which is the claim `LibrarySortOrderTests` leads with.
enum LibrarySort {

    /// - Parameter newestEpisodeDate: the key for `.recent`; read once per podcast.
    /// - Parameter unplayedCount: the key for `.unplayed`; read once per podcast.
    ///
    /// Both keys walk a podcast's whole episode list. The comparator used to ask for them on both sides of
    /// every comparison (n log n times over, on every Library render); they are now read once per podcast
    /// and the sort compares the stored values.
    static func sorted(_ podcasts: [Podcast], by order: LibrarySortOrder,
                       newestEpisodeDate: (Podcast) -> Date? = LibrarySort.newestEpisodeDate,
                       unplayedCount: (Podcast) -> Int = LibrarySort.unplayedCount) -> [Podcast] {
        switch order {
        case .custom:
            return podcasts.sorted { $0.sortOrder < $1.sortOrder }

        case .title:
            return podcasts.sorted { lhs, rhs in
                // `localizedStandardCompare` is what Finder uses: case- and
                // diacritic-insensitive, and digit-aware, so "Episode 10" sorts
                // after "Episode 9". A raw `<` would sort every capital ahead of
                // every lowercase and strand accented titles at the end — which
                // matters directly for the five languages this app ships.
                let comparison = lhs.title.localizedStandardCompare(rhs.title)
                if comparison != .orderedSame { return comparison == .orderedAscending }
                // Deterministic tiebreak, so equal titles do not reshuffle
                // themselves between redraws.
                return lhs.sortOrder < rhs.sortOrder
            }

        case .recent:
            return podcasts.map { (podcast: $0, date: newestEpisodeDate($0)) }.sorted { lhs, rhs in
                switch (lhs.date, rhs.date) {
                case let (l?, r?):
                    if l != r { return l > r }
                    return lhs.podcast.sortOrder < rhs.podcast.sortOrder
                // A podcast with no episodes yet (just subscribed, not yet
                // refreshed) has no date. It sorts LAST rather than as
                // distantPast-equivalent — an unknown date must not claim the
                // top slot, and must not displace shows that have real episodes.
                case (nil, _?): return false
                case (_?, nil): return true
                case (nil, nil): return lhs.podcast.sortOrder < rhs.podcast.sortOrder
                }
            }.map(\.podcast)

        case .unplayed:
            return podcasts.map { (podcast: $0, count: unplayedCount($0)) }.sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.podcast.sortOrder < rhs.podcast.sortOrder
            }.map(\.podcast)
        }
    }

    static func newestEpisodeDate(_ podcast: Podcast) -> Date? {
        podcast.episodes.compactMap(\.pubDate).max()
    }

    /// Unplayed count — web's `unplayedCount`, not a played count. The two are
    /// inverses, so getting this backwards makes the same menu item mean
    /// opposite things on the two platforms.
    static func unplayedCount(_ podcast: Podcast) -> Int {
        podcast.episodes.reduce(into: 0) { total, episode in
            if !episode.isPlayed { total += 1 }
        }
    }
}

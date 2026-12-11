import Foundation

/// Deterministic, total ordering for episodes. pubDate desc (nil last) → season desc
/// → episode desc → feedItemIndex asc (stable feed order) → guid asc → feed URL asc.
/// Identical to today for distinct pubDates; only ties become deterministic.
func episodesByFeedOrder(_ a: Episode, _ b: Episode) -> Bool {
    let ad = a.pubDate ?? .distantPast, bd = b.pubDate ?? .distantPast
    if ad != bd { return ad > bd }
    if (a.seasonNumber ?? -1) != (b.seasonNumber ?? -1) { return (a.seasonNumber ?? -1) > (b.seasonNumber ?? -1) }
    if (a.episodeNumber ?? -1) != (b.episodeNumber ?? -1) { return (a.episodeNumber ?? -1) > (b.episodeNumber ?? -1) }
    if (a.feedItemIndex ?? Int.max) != (b.feedItemIndex ?? Int.max) { return (a.feedItemIndex ?? Int.max) < (b.feedItemIndex ?? Int.max) }
    if a.guid != b.guid { return a.guid < b.guid }
    // The same feed subscribed twice (http and https) repeats every guid; the feed URL keeps the order total.
    return (a.podcastUrl ?? "") < (b.podcastUrl ?? "")
}

/// Season then episode number, ascending — "listen in order".
///
/// Untagged episodes sort *last* rather than first: a trailer or a bonus with
/// no season/number should not wedge itself ahead of episode 1. Within the
/// untagged group the order is oldest-first, matching the intent of the sort.
/// Falls through to feed index and then guid so the result is a total order.
func episodesBySeasonThenNumber(_ a: Episode, _ b: Episode) -> Bool {
    let aSeason = a.seasonNumber ?? Int.max, bSeason = b.seasonNumber ?? Int.max
    if aSeason != bSeason { return aSeason < bSeason }

    let aNumber = a.episodeNumber ?? .infinity, bNumber = b.episodeNumber ?? .infinity
    if aNumber != bNumber { return aNumber < bNumber }

    let aDate = a.pubDate ?? .distantFuture, bDate = b.pubDate ?? .distantFuture
    if aDate != bDate { return aDate < bDate }

    if (a.feedItemIndex ?? Int.max) != (b.feedItemIndex ?? Int.max) {
        return (a.feedItemIndex ?? Int.max) < (b.feedItemIndex ?? Int.max)
    }
    return a.guid < b.guid
}

/// Unplayed ahead of played, newest-first inside each group.
func episodesByUnplayedThenNewest(_ a: Episode, _ b: Episode) -> Bool {
    if a.isPlayed != b.isPlayed { return !a.isPlayed }
    return episodesByFeedOrder(a, b)
}

/// Applies a podcast's chosen episode order.
enum EpisodeOrdering {
    /// Whether one episode precedes another in the selected display order.
    static func precedes(_ lhs: Episode, _ rhs: Episode, by order: EpisodeSortOrder) -> Bool {
        switch order {
        case .newestFirst: episodesByFeedOrder(lhs, rhs)
        case .oldestFirst: episodesByFeedOrder(rhs, lhs)
        case .seasonEpisode: episodesBySeasonThenNumber(lhs, rhs)
        case .unplayedFirst: episodesByUnplayedThenNewest(lhs, rhs)
        }
    }

    /// Sort `episodes` for display.
    ///
    /// Every case is a *total* order — each comparator ends in a guid
    /// tie-break — so the same episodes always come back in the same sequence.
    /// A comparator that can tie makes `sorted(by:)` order-dependent, which
    /// shows up as the list reshuffling itself on an unrelated refresh.
    static func sorted(_ episodes: [Episode], by order: EpisodeSortOrder) -> [Episode] {
        switch order {
        case .newestFirst:
            return episodes.sorted(by: episodesByFeedOrder)
        case .oldestFirst:
            // The exact inverse of newestFirst, rather than a hand-written
            // ascending comparator that could disagree with it on a tie. One
            // visible consequence, pinned by test: an episode with no pubDate
            // sorts last under newestFirst, so it comes first here.
            return episodes.sorted(by: episodesByFeedOrder).reversed()
        case .seasonEpisode:
            return episodes.sorted(by: episodesBySeasonThenNumber)
        case .unplayedFirst:
            return episodes.sorted(by: episodesByUnplayedThenNewest)
        }
    }
}

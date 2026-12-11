import Foundation

/// Filters episodes for the "Recently Updated" section.
/// Applies a recency cutoff with per-podcast guarantees to ensure diversity —
/// each podcast's newest episode gets a guaranteed slot before extras fill remaining capacity.
enum RecentlyUpdatedFilter {

    /// Result of the filter operation, including overflow count for the "+N others" card.
    struct FilterResult {
        let episodes: [Episode]
        let overflowCount: Int
    }

    enum Surface {
        case home, all, carPlay, watch
    }

    struct Preferences: Equatable, Sendable {
        static let totalChoices = [9, 15, 21, 27, 36]
        static let defaultTotal = 27
        static let perPodcastChoices = 1...10
        static let defaultPerPodcast = 2

        var total = Self.defaultTotal
        var perPodcast = Self.defaultPerPodcast
        var feedOverrides: [String: Int] = [:]

        static func clampPerPodcast(_ limit: Int) -> Int {
            min(max(limit, perPodcastChoices.lowerBound), perPodcastChoices.upperBound)
        }

        func limit(for feedURL: String?) -> Int {
            feedURL.flatMap { feedOverrides[$0] } ?? perPodcast
        }
    }

    static func filter(
        episodes: [Episode],
        preferences: Preferences,
        surface: Surface,
        isHidden: (Episode) -> Bool,
        now: Date = Date()
    ) -> FilterResult {
        let limit = switch surface {
        case .home: preferences.total
        case .all: episodes.count
        case .carPlay: min(preferences.total, 20)
        case .watch: min(preferences.total, 10)
        }
        return filter(episodes: episodes, limit: limit, perPodcastLimit: preferences.limit(for:),
                      isHidden: isHidden, now: now)
    }

    /// Filter episodes for the Recently Updated section.
    ///
    /// Algorithm (v2):
    /// 1. 3-month window cutoff.
    /// 2. Eligible = unplayed, **not hidden**, un-interacted, non-stale, has
    ///    pubDate within window.
    /// 3. Group by podcast identity (podcastGuid → URL fallback).
    /// 4. Keep up to each podcast's cap and give its newest episode priority.
    /// 5. Fill remaining slots with eligible extras, newest first.
    /// 6. Count additional rows reachable in All Recent Episodes.
    ///
    /// - Parameters:
    ///   - episodes: All episodes to consider (from all subscriptions).
    ///   - limit: Maximum number of episodes to return.
    ///   - perPodcastLimit: Returns the cap for a show's feed URL if present.
    ///   - isHidden: Whether the user has shelved an episode. **Required, with
    ///     no default, on purpose.** Hidden-ness lives in
    ///     `EpisodeActionSyncService`, not on the model, so a caller that
    ///     forgets it cannot be caught by reading this file — and until this
    ///     build, hiding wrote `isPlayed = true`, so every hidden episode fell
    ///     out of the `!isPlayed` test below for free. Separating the axes
    ///     removes that accident: an auto-hidden episode is now genuinely
    ///     unplayed, un-interacted and recent, i.e. exactly what this filter
    ///     selects for. A default would let the next caller reintroduce the
    ///     "shelved back catalogue floods Home" bug silently; a required
    ///     parameter makes it a compile error.
    ///   - now: Current date (injectable for testing).
    /// - Returns: FilterResult with episodes (newest first) and overflow count.
    static func filter(
        episodes: [Episode],
        limit: Int,
        perPodcastLimit: (String?) -> Int = { _ in Preferences.defaultPerPodcast },
        isHidden: (Episode) -> Bool,
        now: Date = Date()
    ) -> FilterResult {
        let limit = max(0, limit)
        let cutoff = Calendar.current.date(byAdding: .month, value: -3, to: now) ?? now

        // Step 1: Filter eligible episodes
        let eligible = episodes.filter { episode in
            !episode.isPlayed
            && !isHidden(episode)
            && !episode.isInteracted
            && !episode.isStale
            && (episode.pubDate.map { $0 >= cutoff } ?? false)
        }

        // Step 2: Group by podcast identity (podcastGuid → URL fallback). Orphaned go to extras.
        var grouped: [String: [Episode]] = [:]
        var extras: [Episode] = []
        for ep in eligible {
            if let podcast = ep.podcast {
                let key = podcast.podcastGuid ?? podcast.url
                grouped[key, default: []].append(ep)
            } else {
                extras.append(ep)
            }
        }

        var primaries: [Episode] = []
        for group in grouped.values {
            // Duplicate publisher GUIDs share one representative and one show cap.
            // If a feed has a higher override it can raise that cap, while each
            // feed's own rows remain within its selected limit.
            let feedURLs = Set(group.map(\.podcastUrl))
            var remainingByFeed = Dictionary(uniqueKeysWithValues: feedURLs.map { url in
                (url, Preferences.clampPerPodcast(perPodcastLimit(url)))
            })
            guard let showCap = remainingByFeed.values.max() else { continue }

            var kept: [Episode] = []
            for episode in group.sorted(by: episodesByFeedOrder) {
                let url = episode.podcastUrl
                guard let remaining = remainingByFeed[url], remaining > 0 else { continue }
                kept.append(episode)
                if kept.count == showCap { break }
                remainingByFeed[url] = remaining - 1
            }
            if let newest = kept.first {
                primaries.append(newest)
                extras.append(contentsOf: kept.dropFirst())
            }
        }

        let reachableCount = primaries.count + extras.count
        let selected: [Episode]
        if reachableCount <= limit {
            selected = (primaries + extras).sorted(by: episodesByFeedOrder)
        } else if primaries.count >= limit {
            // More podcasts than slots — take the newest primaries
            selected = primaries
                .sorted(by: episodesByFeedOrder)
                .prefix(limit)
                .map { $0 }
        } else {
            // All primaries fit — fill remaining slots with newest extras
            let remaining = limit - primaries.count
            let extrasFill = extras
                .sorted(by: episodesByFeedOrder)
                .prefix(remaining)
            selected = (primaries + extrasFill)
                .sorted(by: episodesByFeedOrder)
        }

        return FilterResult(
            episodes: selected,
            overflowCount: reachableCount - selected.count
        )
    }
}

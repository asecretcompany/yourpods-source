import Foundation

/// The Ultra page's lists, decided from the store's reads (the web's `UltraPage`). Pure: the page hands in what the store
/// holds and what it has drawn so far on this visit.
struct UltraPageSections: Equatable {
    /// Requests being processed, in the server's order.
    let working: [UltraRequest]
    /// Requests that settled, ready or failed, in the server's order. A request in any other state (`unavailable`, `available`, or one
    /// this build does not know) is in neither list.
    let recent: [UltraRequest]
    /// The Automatic rows: every podcast drawn on this visit first, then the follows not drawn yet.
    let autoFeeds: [String]
    /// Both reads have answered and there is nothing to show: no request and no Automatic row. An empty list that never arrived is not
    /// "nothing yet".
    let firstVisit: Bool

    static func build(requests: [UltraRequest], follows: [UltraFollow], drawn: [String],
                      requestsLoaded: Bool, followsLoaded: Bool) -> UltraPageSections {
        let autoFeeds = Self.drawn(drawn, adding: follows)
        return UltraPageSections(
            working: requests.filter { $0.state == .processing },
            recent: requests.filter { $0.state == .ready || $0.state == .failed },
            autoFeeds: autoFeeds,
            firstVisit: requestsLoaded && followsLoaded && requests.isEmpty && autoFeeds.isEmpty)
    }

    /// `drawn` followed by every follow it does not hold yet, compared by feed key (a follow with no key is compared as it is). A podcast
    /// the listener switched off keeps its row in place, off, so it can be switched back on; one address in two spellings is one row.
    static func drawn(_ drawn: [String], adding follows: [UltraFollow]) -> [String] {
        var known = Set(drawn.map { UltraFeedKey.key($0) ?? $0 })
        var next = drawn
        for follow in follows where known.insert(UltraFeedKey.key(follow.feedUrl) ?? follow.feedUrl).inserted {
            next.append(follow.feedUrl)
        }
        return next
    }

    /// Whether the episode a lookup found belongs to the request's own feed: both addresses reduce to the same Ultra feed key (one address
    /// in two spellings is one feed). The lookup matches a guid or an audio address across the whole library, so another podcast's copy of
    /// an episode can answer; this is what drops it. An address with no key matches nothing.
    static func resolvesToItsOwnFeed(podcastUrl: String, requestFeedUrl: String) -> Bool {
        guard let podcast = UltraFeedKey.key(podcastUrl), let request = UltraFeedKey.key(requestFeedUrl) else { return false }
        return podcast == request
    }

    /// The guid a row looks its episode up by: the request's, trimmed (the queue holds the feed's own guid).
    static func lookupGuid(_ request: UltraRequest) -> String {
        request.guid.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the request's episode is in Up Next already, by its trimmed guid. A request with no guid is never queued.
    static func isQueued(_ request: UltraRequest, queuedGuids: Set<String>) -> Bool {
        let guid = lookupGuid(request)
        return !guid.isEmpty && queuedGuids.contains(guid)
    }

    /// Appends the episode to Up Next and says whether it is there afterwards. `PlayerManager.addToQueue` returns nothing and does nothing for
    /// an episode with no audio address, so the page asks the queue itself rather than trusting the call. (An episode that is playing now
    /// counts as queued, as it does for every other list.)
    @MainActor
    static func addToUpNext(_ episode: Episode, player: PlayerManager) async throws -> Bool {
        try await player.audioManager.performQueueMutation { [weak player] in
            guard let player else { throw CancellationError() }
            player.addToQueue(episode)
            return player.queuedEpisodeGuids.contains(episode.guid)
        }
    }

    /// The name a podcast is shown by: the library's title, else the server's `podcastTitle`, else the feed's
    /// host. A blank one is skipped; nil when none is left.
    static func podcastName(library: String?, served: String?, feedUrl: String) -> String? {
        func named(_ text: String?) -> String? {
            text.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
        return named(library) ?? named(served) ?? host(of: feedUrl)
    }

    /// A podcast the library does not list is named by its host: never the whole feed URL, which can carry a private token in its path or
    /// query. nil when no host can be read (an address with no scheme, or none at all), and the page draws no name.
    static func host(of feedUrl: String) -> String? {
        guard let host = URL(string: feedUrl)?.host(percentEncoded: false), !host.isEmpty else { return nil }
        return host
    }
}

/// The public preview's limits, as bullets (the web's `ultraBetaLimits`): what the preview cannot do, then what to know
/// about an episode once it is processed. A bullet can carry bullets of its own. The three caveats are the sentences the results carry.
enum UltraLimits {
    struct Bullet: Equatable {
        let text: String
        let sub: [String]
    }

    static var preview: [Bullet] {
        [
            Bullet(text: UltraPageCopy.betaPublicOnly, sub: []),
            Bullet(text: UltraPageCopy.betaEnglish, sub: []),
            Bullet(text: UltraPageCopy.betaNeedsId, sub: []),
            Bullet(text: UltraPageCopy.betaInFeed, sub: []),
            Bullet(text: UltraPageCopy.betaOptOut, sub: [UltraPageCopy.betaRobots, UltraPageCopy.betaHostRefused]),
            Bullet(text: UltraPageCopy.betaTooLong, sub: []),
            Bullet(text: UltraPageCopy.betaNotGuaranteed, sub: []),
            Bullet(text: UltraPageCopy.betaNextEpisode, sub: []),
        ]
    }

    static var processed: [Bullet] {
        [
            Bullet(text: UltraResultsCopy.caveatTimes, sub: [UltraPageCopy.betaDynamicAds]),
            Bullet(text: UltraResultsCopy.caveatAI, sub: []),
            Bullet(text: UltraResultsCopy.caveatSpeakers, sub: []),
            Bullet(text: UltraPageCopy.betaSources, sub: []),
            Bullet(text: UltraPageCopy.betaOffline, sub: []),
        ]
    }
}

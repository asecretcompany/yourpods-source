import Foundation
import SwiftData
import YourPodsAgentKit

/// Resolves library objects on its own executor. SwiftData models and contexts never leave a request.
actor MacAgentLibraryReader {
    struct Projection: Sendable {
        let item: QueueItem
        let listened: Int
    }
    struct Page: Sendable {
        let items: [Projection]
        let nextRevision: Int?
    }

    private let container: ModelContainer
    init(container: ModelContainer) { self.container = container }

    private func readContext() -> ModelContext {
        let store = ModelContext(container)
        store.autosaveEnabled = false
        return store
    }

    private func exact(in store: ModelContext, feed: String, guid: String) throws -> Episode {
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate {
            $0.podcast?.url == feed && $0.guid == guid && !$0.isStale
        })
        descriptor.fetchLimit = 2
        let matches = try store.fetch(descriptor)
        guard matches.count == 1, let item = matches.first, let show = item.podcast, !show.requiresAuth,
              show.feedUsername == nil, MacAgentVisibility.publicEnclosure(item.audioUrl) else {
            throw AgentToolError.unavailable
        }
        return item
    }

    private func project(_ episode: Episode) throws -> Projection {
        guard var item = QueueItem.from(episode: episode, includeAuthHeaders: false) else { throw AgentToolError.unavailable }
        item.isPlayed = episode.isPlayed
        return .init(item: item, listened: episode.listenedSeconds)
    }

    func episode(feed: String, guid: String) throws -> Projection {
        try project(exact(in: readContext(), feed: feed, guid: guid))
    }

    func latest(feed: String) throws -> QueueItem {
        let store = readContext()
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.podcast?.url == feed && $0.audioUrl != nil },
                                                  sortBy: [SortDescriptor(\.pubDate, order: .reverse)])
        descriptor.fetchLimit = 1
        guard let latest = try store.fetch(descriptor).first else { throw AgentToolError.unavailable }
        // Match Play Latest's actual selection even when a protected enclosure heads the show.
        return try project(exact(in: store, feed: feed, guid: latest.guid)).item
    }

    private func requireBudget(_ deadline: ContinuousClock.Instant) throws {
        guard !Task.isCancelled, ContinuousClock.now < deadline else { throw AgentToolError.unavailable }
    }

    func search(feeds: [String], query: String, descriptions: Bool, limit: Int,
                deadline: ContinuousClock.Instant) throws -> [Projection] {
        try requireBudget(deadline)
        let store = readContext()
        let shows = try store.fetch(FetchDescriptor<Podcast>(predicate: #Predicate { feeds.contains($0.url) }))
            .filter { !$0.requiresAuth && $0.feedUsername == nil }
        let results = LibrarySearchService.searchEpisodes(query: query, subscriptions: shows,
            includeDescriptions: descriptions, maxResults: limit, eligible: { item in
                guard let feed = item.podcastUrl, MacAgentVisibility.publicEnclosure(item.audioUrl) else { return false }
                return (try? self.exact(in: store, feed: feed, guid: item.guid)) != nil
            }, shouldContinue: { !Task.isCancelled && ContinuousClock.now < deadline })
        try requireBudget(deadline)
        return try results.map {
            try requireBudget(deadline)
            return try project($0.episode)
        }
    }

    /// Confirm the library's current enclosure for each visible row in a single read context.
    func matchingSources(_ items: [QueueItem], deadline: ContinuousClock.Instant) throws -> Set<MacAgentVerifiedSource> {
        try requireBudget(deadline)
        let store = readContext()
        let verified: Set<MacAgentVerifiedSource> = Set(try items.compactMap { item in
            try requireBudget(deadline)
            let source = item.episodeOfClip ?? item
            guard source.canPublishSystemFeedIdentity,
                  let episode = try? exact(in: store, feed: source.podcastUrl, guid: source.id),
                  episode.audioUrl == source.audioUrl else { return nil }
            try requireBudget(deadline)
            return MacAgentVerifiedSource(feed: source.podcastUrl, guid: source.id, audioURL: source.audioUrl)
        })
        try requireBudget(deadline)
        return verified
    }

    /// Each pass uses the store's primary display order. Resolve ties with the UI's full comparator.
    /// The common newest-first case stops as soon as the store has passed the page's last date.
    func browse(feed: String, order: EpisodeSortOrder, hidePlayed: Bool, hidden: Set<String>,
                showHidden: Bool, after: String?, expected: Int?, limit: Int,
                deadline: ContinuousClock.Instant) throws -> Page {
        try requireBudget(deadline)
        let store = readContext()
        func visible(_ item: Episode) -> Bool {
            !EpisodeVisibility.visible([item], hidePlayed: hidePlayed, showHidden: showHidden,
                isHidden: { hidden.contains($0.guid) }).isEmpty
        }
        func revision(_ item: Episode) -> Int {
            var hash = Hasher()
            hash.combine(order.rawValue)
            hash.combine(showHidden)
            hash.combine(hidePlayed)
            hash.combine(item.pubDate)
            hash.combine(item.isPlayed)
            hash.combine(item.seasonNumber)
            hash.combine(item.episodeNumber)
            hash.combine(item.feedItemIndex)
            return hash.finalize()
        }
        var anchor: Episode?
        if let after {
            let item = try exact(in: store, feed: feed, guid: after)
            guard visible(item), revision(item) == expected else { throw AgentToolError.unavailable }
            anchor = item
        }
        let predicates: [Predicate<Episode>]
        let sort: [SortDescriptor<Episode>]
        switch order {
        case .newestFirst, .oldestFirst:
            predicates = [#Predicate { $0.podcast?.url == feed && !$0.isStale }]
            sort = [SortDescriptor(\.pubDate, order: order == .newestFirst ? .reverse : .forward), SortDescriptor(\.guid)]
        case .unplayedFirst:
            predicates = [#Predicate { $0.podcast?.url == feed && !$0.isStale && !$0.isPlayed },
                          #Predicate { $0.podcast?.url == feed && !$0.isStale && $0.isPlayed }]
            sort = [SortDescriptor(\.pubDate, order: .reverse), SortDescriptor(\.guid)]
        case .seasonEpisode:
            // Untagged seasons come last in this order, irrespective of SQLite's NULL-first default.
            predicates = [#Predicate { $0.podcast?.url == feed && !$0.isStale && $0.seasonNumber != nil },
                          #Predicate { $0.podcast?.url == feed && !$0.isStale && $0.seasonNumber == nil }]
            sort = [SortDescriptor(\.seasonNumber), SortDescriptor(\.guid)]
        }
        let batchSize = 64
        var found: [Episode] = []
        passes: for predicate in predicates {
            var offset = 0
            var descriptor = FetchDescriptor<Episode>(predicate: predicate, sortBy: sort)
            descriptor.fetchLimit = batchSize
            while true {
                try requireBudget(deadline)
                descriptor.fetchOffset = offset
                let chunk = try store.fetch(descriptor)
                let candidates = try chunk.filter { item in
                    try requireBudget(deadline)
                    if let anchor, !EpisodeOrdering.precedes(anchor, item, by: order) { return false }
                    return visible(item) && MacAgentVisibility.publicEnclosure(item.audioUrl)
                }
                let sorted = EpisodeOrdering.sorted(found + candidates, by: order)
                found = []
                for item in sorted {
                    try requireBudget(deadline)
                    // Look up only rows that might make the page. Reject duplicate (show, GUID) pairs.
                    guard (try? exact(in: store, feed: feed, guid: item.guid)) != nil else { continue }
                    found.append(item)
                    if found.count > limit { break }
                }
                if found.count > limit, let last = found.last, let fetched = chunk.last {
                    let sameGroup = order == .seasonEpisode ? last.seasonNumber == fetched.seasonNumber
                                                            : last.pubDate == fetched.pubDate
                    if !sameGroup || chunk.count < batchSize { break passes }
                }
                if chunk.count < batchSize { break }
                offset += chunk.count
            }
            if found.count > limit { break }
        }
        let result = found.prefix(limit)
        let next = found.count > limit ? result.last.map(revision) : nil
        let items = try result.map { item in
            try requireBudget(deadline)
            return try project(item)
        }
        try requireBudget(deadline)
        return Page(items: items, nextRevision: next)
    }
}

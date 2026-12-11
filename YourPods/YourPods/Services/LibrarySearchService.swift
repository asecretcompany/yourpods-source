import Foundation
import OSLog
import SwiftData

// MARK: - Library Search Result

struct EpisodeSearchResult {
    let episode: Episode
    let matchType: EpisodeMatchType
    let snippet: String?
    
    enum EpisodeMatchType {
        case title
        case description
    }
}

// MARK: - Library Search Service

/// Pure search logic for finding episodes across the user's podcast library.
/// Stateless — all inputs are passed as parameters, making it fully testable.
private let searchLogger = Logger(subsystem: "com.yourpods", category: "library")

enum LibrarySearchService {
    
    /// Minimum query length before search fires.
    static let minimumQueryLength = 3
    
    /// Search episodes across all subscriptions by title (and optionally description).
    ///
    /// Bounded queries, not a walk of every subscription's `episodes`: the old loop faulted the relationship
    /// of every podcast (one fetch each, every episode materialised) and ran a locale-aware substring test
    /// over every title and description, on the main actor, per query. The store finds the matches now
    /// (`localizedStandardContains` is case- and diacritic-insensitive, a superset of the old test), newest
    /// first, a page at a time, and only the matches are read.
    ///
    /// - Parameters:
    ///   - query: The search string (must be ≥ `minimumQueryLength` characters).
    ///   - subscriptions: The user's current podcast subscriptions.
    ///   - includeDescriptions: When true, also searches `episodeDescription`.
    ///   - maxResults: Maximum number of results to return.
    ///   - onFetch: Called with the number of rows each fetch returned (a test seam).
    /// - Returns: Ranked search results — title matches first, then description matches.
    static func searchEpisodes(
        query: String,
        subscriptions: [Podcast],
        includeDescriptions: Bool = false,
        maxResults: Int = 20,
        onFetch: ((Int) -> Void)? = nil
    ) -> [EpisodeSearchResult] {
        searchEpisodes(query: query, subscriptions: subscriptions, includeDescriptions: includeDescriptions,
                       maxResults: maxResults, eligible: { _ in true }, onFetch: onFetch)
    }

    static func searchEpisodes(
        query: String, subscriptions: [Podcast], includeDescriptions: Bool = false, maxResults: Int = 20,
        eligible: (Episode) -> Bool, shouldContinue: () -> Bool = { true }, onFetch: ((Int) -> Void)? = nil
    ) -> [EpisodeSearchResult] {
        guard query.count >= minimumQueryLength, maxResults > 0,
              let context = subscriptions.lazy.compactMap({ $0.modelContext }).first else { return [] }
        let subscribedURLs = Set(subscriptions.map(\.url))

        let titleMatches = newestFirst(
            #Predicate<Episode> { !$0.isStale && $0.title.localizedStandardContains(query) },
            in: context, subscribedURLs: subscribedURLs, limit: maxResults, eligible: eligible,
            shouldContinue: shouldContinue, onFetch: onFetch)
        var results = titleMatches.map { EpisodeSearchResult(episode: $0, matchType: .title, snippet: nil) }

        // Descriptions are only read when the titles leave room, and never for an episode a title already matched.
        if includeDescriptions, results.count < maxResults, shouldContinue() {
            let descriptionMatches = newestFirst(
                #Predicate<Episode> { !$0.isStale && !$0.title.localizedStandardContains(query)
                    && $0.episodeDescription?.localizedStandardContains(query) == true },
                in: context, subscribedURLs: subscribedURLs, limit: maxResults - results.count, eligible: eligible,
                shouldContinue: shouldContinue, onFetch: onFetch)
            results += descriptionMatches.map {
                EpisodeSearchResult(episode: $0, matchType: .description,
                                    snippet: $0.episodeDescription.flatMap { extractSnippet(from: $0, query: query) })
            }
        }
        return results
    }

    /// The first `limit` episodes matching `predicate` that belong to a subscribed show, newest first. Fetched in
    /// pages so a library with unsubscribed rows in it (other profiles') still fills the result.
    private static func newestFirst(_ predicate: Predicate<Episode>, in context: ModelContext, subscribedURLs: Set<String>,
                                    limit: Int, eligible: (Episode) -> Bool, shouldContinue: () -> Bool,
                                    onFetch: ((Int) -> Void)?) -> [Episode] {
        let pageSize = max(limit * 4, 50)
        var found: [Episode] = []
        var offset = 0
        while found.count < limit, shouldContinue() {
            var descriptor = FetchDescriptor<Episode>(predicate: predicate,
                                                      sortBy: [SortDescriptor(\.pubDate, order: .reverse), SortDescriptor(\.guid)])
            descriptor.fetchLimit = pageSize
            descriptor.fetchOffset = offset
            guard let page = try? context.fetch(descriptor) else {
                searchLogger.error("Library episode search fetch failed")
                break
            }
            onFetch?(page.count)
            for episode in page {
                guard shouldContinue() else { return found }
                guard episode.podcast.map({ subscribedURLs.contains($0.url) }) == true,
                      eligible(episode) else { continue }
                found.append(episode)
                if found.count == limit { break }
            }
            if page.count < pageSize { break }
            offset += pageSize
        }
        return found
    }

    /// Extracts a snippet of text around the first occurrence of `query` in `text`.
    /// Returns nil if no match is found. HTML is stripped before extraction.
    static func extractSnippet(from text: String, query: String, maxLength: Int = 120) -> String? {
        let stripped = text.strippingHTML()
        
        guard let range = stripped.range(of: query, options: .caseInsensitive) else {
            return nil
        }
        
        let matchStart = stripped.distance(from: stripped.startIndex, to: range.lowerBound)
        let halfWindow = maxLength / 2
        
        // Center the snippet around the match
        let snippetStartOffset = max(0, matchStart - halfWindow)
        let snippetStart = stripped.index(stripped.startIndex, offsetBy: snippetStartOffset)
        let snippetEnd = stripped.index(snippetStart, offsetBy: min(maxLength, stripped.distance(from: snippetStart, to: stripped.endIndex)))
        
        var snippet = String(stripped[snippetStart..<snippetEnd])
        
        // Add ellipsis if truncated
        if snippetStartOffset > 0 { snippet = "…" + snippet }
        if snippetEnd < stripped.endIndex { snippet = snippet + "…" }
        
        return snippet
    }
}

import Foundation
import os

/// What an import fetches through. `RSSService` conforms. It is kept apart from `FeedFetching`, so no existing
/// fake changes (P3).
protocol ImportFeedFetching: Sendable {
    func invalidateValidators(for urls: [String]) async
    func fetchFeed(url feedUrl: String, authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])?
    func fetchPage(url: String) async throws -> Data
}

/// A show that checked out: the address to store, and the feed as fetched.
struct ImportedFeed: Sendable {
    let feedURL: String
    let podcast: ParsedPodcast
    let episodes: [ParsedEpisode]
    /// The parsed episodes' rough size in memory, counted once here (in the check's task group, off the main actor) so
    /// the review's cache can be bounded by size.
    let approximateBytes: Int

    init(feedURL: String, podcast: ParsedPodcast, episodes: [ParsedEpisode]) {
        self.feedURL = feedURL
        self.podcast = podcast
        self.episodes = episodes
        self.approximateBytes = episodes.reduce(0) { total, episode in
            let text = [episode.title, episode.description, episode.audioUrl, episode.link, episode.imageUrl,
                        episode.chaptersUrl, episode.transcriptUrl]
            return total + 256 + text.reduce(0) { $0 + ($1?.utf8.count ?? 0) }
                + 64 * ((episode.inlineChapters?.count ?? 0) + episode.persons.count)
        }
    }
}

/// Checks one address.
enum ImportFeedCheck {
    private static let logger = Logger(subsystem: "com.yourpods", category: "import")

    /// A 304 after the validators were dropped: the server answered nothing usable.
    private struct NothingUsable: Error {}

    static func check(feedURL: String, credentials: FeedCredentials?,
                      fetcher: any ImportFeedFetching) async -> Result<ImportedFeed, ImportProblem> {
        // The credential the current address was fetched with. Dropped for a page's feed: it was typed for the page.
        var feedAuth = credentials?.basicAuthHeader
        var address = feedURL
        var fetched: (podcast: ParsedPodcast, episodes: [ParsedEpisode])
        do {
            fetched = try await fetchUnconditionally(address, auth: feedAuth, fetcher: fetcher)
            if fetched.podcast.title.isEmpty && fetched.episodes.isEmpty {
                throw RSSError.parseFailed("no channel")    // something parsed, but it isn't a feed
            }
        } catch let error where isNotAFeed(error) {
            // Maybe a web page that names its feed. Credentials are never sent to the address it names.
            let discovered: String
            do {
                guard let found = try await discover(from: address, fetcher: fetcher) else { return .failure(.notAPodcast) }
                discovered = found
            } catch {
                return .failure(.unreachable)    // cancelled while reading the page
            }
            do {
                fetched = try await fetchUnconditionally(discovered, auth: nil, fetcher: fetcher)
                address = discovered
                feedAuth = nil
            } catch {
                return .failure(ImportProblem.classify(error))
            }
        } catch {
            return .failure(ImportProblem.classify(error))
        }
        // A feed with items, none of them audio, isn't a podcast. A feed with no items is a new show.
        guard hasAudio(fetched.episodes) else { return .failure(.notAPodcast) }

        if let moved = movedAddress(fetched.podcast.newFeedUrl, from: address) {
            // The same rule a redirect follows: same host, and never https down to http.
            let movedAuth = RedirectAuthPolicy.allowsAuthHeader(from: URL(string: address), to: URL(string: moved)) ? feedAuth : nil
            do {
                let newer = try await fetchUnconditionally(moved, auth: movedAuth, fetcher: fetcher)
                if hasAudio(newer.episodes) {
                    logger.info("Import: followed a feed to its new address")
                    return .success(ImportedFeed(feedURL: moved, podcast: newer.podcast, episodes: newer.episodes))
                }
            } catch where isCancellation(error) {
                // Not a verdict on the new address, and not a reason to store the old one.
                return .failure(.unreachable)
            } catch {
                // Any other failure: the original address stands.
            }
        }
        return .success(ImportedFeed(feedURL: address, podcast: fetched.podcast, episodes: fetched.episodes))
    }

    /// Validators go first, as in `addSubscription`, so a `304` can't hide a feed.
    private static func fetchUnconditionally(_ url: String, auth: String?,
                                             fetcher: any ImportFeedFetching) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode]) {
        await fetcher.invalidateValidators(for: [url])
        guard let result = try await fetcher.fetchFeed(url: url, authHeader: auth) else { throw NothingUsable() }
        return result
    }

    private static func isNotAFeed(_ error: Error) -> Bool {
        if let rss = error as? RSSError, case .parseFailed = rss { return true }
        return false
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// Nil when the address isn't a page that names a feed. Throws only for cancellation.
    private static func discover(from url: String, fetcher: any ImportFeedFetching) async throws -> String? {
        guard let base = URL(string: url) else { return nil }
        let page: Data
        do {
            page = try await fetcher.fetchPage(url: url)
        } catch where isCancellation(error) {
            throw error
        } catch {
            return nil
        }
        guard FeedPageDiscovery.looksLikeHTML(page),
              let found = FeedPageDiscovery.feedURL(inHTML: OPMLReader.decodedText(page), base: base),
              found != url, FeedAddress.isAddable(found) else { return nil }
        return found
    }

    private static func hasAudio(_ episodes: [ParsedEpisode]) -> Bool {
        episodes.isEmpty || episodes.contains { !($0.audioUrl ?? "").isEmpty }
    }

    private static func movedAddress(_ raw: String?, from address: String) -> String? {
        guard let raw, let normalized = FeedAddress.normalize(raw),
              normalized.address != address, FeedAddress.isAddable(normalized.address) else { return nil }
        return normalized.address
    }
}

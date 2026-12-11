import Foundation
import os
import CryptoKit

private let rssLogger = Logger(subsystem: "com.yourpods", category: "RSSService")

/// RSS feed parser and fetcher.
/// Uses XMLParser to parse RSS feeds with support for iTunes and Podcasting 2.0 namespaces.
/// Supports auth-required feeds via injected Basic auth headers.
///
/// Not an actor: it holds only immutable Sendable state, and its instance members are `async`, so each
/// `fetchFeed` (and its synchronous XML parse) runs on the global concurrent executor. As an actor it
/// parsed every feed in a refresh one at a time.
final class RSSService: Sendable {
    private let logger = Logger(subsystem: "com.yourpods", category: "RSSService")
    private let session: URLSession
    
    init(session: URLSession = .shared) {
        self.session = session
    }
    
    /// Conditional-request metadata for one feed URL — what the server last told us
    /// identifies the body this app actually read and stored.
    ///
    /// The map itself lives in `FeedValidatorStore`, not in any one `RSSService`;
    /// see that type for why a per-instance copy was unsafe.
    struct ConditionalCacheEntry: Codable {
        let etag: String?
        let lastModified: String?
        /// When this pair was stored. Entries age out so a validator that somehow
        /// became wrong cannot silence a feed forever.
        var storedAt: Date = Date()
        /// Which credential earned this validator — a digest prefix, never the header.
        ///
        /// The cache is keyed by URL alone, so without this a feed fetched with one
        /// profile's credentials hands its ETag to a fetch made with another's. The
        /// server answers 304 about a body this caller has never seen, `fetchFeed`
        /// returns `nil`, the caller reads that as "unchanged", and the second
        /// profile's copy of that podcast silently never fills. A mismatch is treated
        /// as "no validator", which costs one unconditional fetch — the safe direction.
        var authFingerprint: String?

        init(etag: String?, lastModified: String?, storedAt: Date = Date(), authFingerprint: String? = nil) {
            self.etag = etag
            self.lastModified = lastModified
            self.storedAt = storedAt
            self.authFingerprint = authFingerprint
        }

        /// Written by hand rather than synthesized: a blob persisted by a build that
        /// predates either added field must still decode, or an upgrade silently drops
        /// every validator and the first refresh after it re-downloads the whole library.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            etag = try c.decodeIfPresent(String.self, forKey: .etag)
            lastModified = try c.decodeIfPresent(String.self, forKey: .lastModified)
            storedAt = try c.decodeIfPresent(Date.self, forKey: .storedAt) ?? Date()
            authFingerprint = try c.decodeIfPresent(String.self, forKey: .authFingerprint)
        }
    }

    /// Non-reversible stand-in for the credential a fetch used, so the validator blob
    /// can be scoped by credential without `UserDefaults` ever holding one.
    static func authFingerprint(_ authHeader: String?) -> String? {
        guard let authHeader, !authHeader.isEmpty else { return nil }
        return String(SHA256.hash(data: Data(authHeader.utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    /// Where the conditional-request validators persist between launches.
    static let validatorDefaultsKey = "rssConditionalValidators"

    /// Idle timeout for one feed request.
    ///
    /// `URLRequest(url:)` inherits `URLSession`'s 60-second default, which is long
    /// enough that a handful of stalled hosts dominate an entire refresh — each one
    /// holds a slot in the fetch window for a full minute. Going much *below* this is
    /// the more damaging mistake: a slow-but-healthy feed cut off mid-body throws, and
    /// the podcast simply stops updating with nothing to say so.
    static let requestTimeout: TimeInterval = 30

    /// Validators age out, so one that somehow became wrong cannot silence a feed
    /// forever. Now that they survive a launch, the blast radius of a bad entry is no
    /// longer bounded by the app session.
    static let validatorMaxAge: TimeInterval = 30 * 24 * 60 * 60

    /// Parse raw RSS feed data without network fetch. Useful for testing.
    static func parseFeedData(_ data: Data) throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode]) {
        let parser = RSSXMLParser(data: data)
        return try parser.parse()
    }
    
    /// Fetch and parse an RSS feed, returning podcast metadata and episodes.
    /// Returns `nil` when the server responds with 304 Not Modified (feed unchanged).
    func fetchFeed(
        url feedUrl: String,
        authHeader: String? = nil
    ) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        let sanitizedUrl = URLSanitizer.sanitize(feedUrl)
        guard let url = URL(string: sanitizedUrl) else {
            throw RSSError.invalidURL
        }
        
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeout)
        request.applyYourPodsUserAgent()
        if let authHeader {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }

        // Conditional request headers — skip re-download if feed is unchanged.
        // Scoped by credential: a validator earned under a different Authorization
        // header describes a body this caller has never read.
        let authFingerprint = Self.authFingerprint(authHeader)
        if let cached = await FeedValidatorStore.shared.validator(for: sanitizedUrl,
                                                                 authFingerprint: authFingerprint) {
            if let etag = cached.etag {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            if let lastModified = cached.lastModified {
                request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
            }
        }
        
        // Use a delegate that handles auth challenges and re-attaches
        // the Authorization header on redirects (URLSession strips it by default)
        let delegate = authHeader.map { FeedAuthDelegate(authHeader: $0) }
        let (data, response) = try await session.data(for: request, delegate: delegate)

        var freshEtag: String?
        var freshLastModified: String?

        if let http = response as? HTTPURLResponse {
            // 304 Not Modified — feed hasn't changed since last fetch. The stored
            // validators produced this answer and must survive it; a 304 carries
            // neither a body nor a replacement pair.
            if http.statusCode == 304 {
                return nil
            }

            guard (200...299).contains(http.statusCode) else {
                // Whatever this server is doing, the validators we hold no longer
                // describe anything we can verify — don't let them gate the recovery
                // fetch.
                await FeedValidatorStore.shared.forget(sanitizedUrl)
                if http.statusCode == 401 || http.statusCode == 403 {
                    throw RSSError.authRequired
                }
                throw RSSError.httpError(http.statusCode)
            }

            freshEtag = http.value(forHTTPHeaderField: "ETag")
            freshLastModified = http.value(forHTTPHeaderField: "Last-Modified")
        }
        
        let parser = RSSXMLParser(data: data)
        let result: (podcast: ParsedPodcast, episodes: [ParsedEpisode])
        do {
            result = try parser.parse()
        } catch {
            // The validators are only earned by a body this app actually read.
            //
            // Storing them before the parse meant a feed that answered 200 and then
            // failed to parse still had its ETag cached: every later fetch sent
            // `If-None-Match`, took the 304 branch above, and returned `nil`. The feed
            // stopped updating and nothing anywhere said so — and now that the cache
            // outlives the process, it would have stopped updating permanently.
            await FeedValidatorStore.shared.forget(sanitizedUrl)
            throw error
        }

        if freshEtag != nil || freshLastModified != nil {
            await FeedValidatorStore.shared.remember(
                ConditionalCacheEntry(etag: freshEtag, lastModified: freshLastModified,
                                      authFingerprint: authFingerprint),
                for: sanitizedUrl
            )
        }

        return result
    }

    // MARK: - Validator persistence

    /// The cache used to live only in memory, so it was empty on every cold launch —
    /// which is precisely the state a `BGAppRefreshTask` runs in. The one mechanism
    /// that makes a refresh cheap therefore never applied where it mattered most:
    /// every background refresh re-downloaded every feed body in full.
    ///
    /// The map lives in `FeedValidatorStore` rather than in this type, because there
    /// is more than one `RSSService` alive at a time.

    /// `async` is not decoration: the protocol requirement is `async`, and a
    /// non-async method is a near-enough witness that the compiler accepts the
    /// conformance while calls through `any FeedFetching` fall to the extension's
    /// no-op instead. Exactly the failure `syncclient-witness-signatures-must-match`
    /// records. `RefreshAllFeedsWindowTests` asserts the call arrives at the fake, so
    /// a future drift back to the no-op shows up as a red test rather than as feeds
    /// that quietly stop updating.
    func invalidateValidators(for urls: [String]) async {
        // The store is keyed by the sanitized URL, the same form `fetchFeed` writes
        // under — callers hand back the URL they asked for.
        let removed = await FeedValidatorStore.shared.invalidate(urls.map { URLSanitizer.sanitize($0) })
        guard removed > 0 else { return }
        logger.debug("Dropped conditional validators for \(removed) feed(s) whose content never reached the store")
    }
}

// MARK: - Validator store

/// The single authority for conditional-request validators.
///
/// `RSSService` is constructed in three places — the long-lived one `PodcastManager`
/// holds, a fresh one per search preview in `PodcastSearchView`, and `DeepLinkRouter`'s
/// — and each used to keep its own copy of the whole blob and write all of it back.
/// Whichever instance persisted last silently replaced the others' entries.
///
/// The harmless direction is a *lost* validator: one wasted unconditional fetch. The
/// dangerous direction is resurrection. `invalidateValidators` drops a validator
/// precisely because the body it described never reached the store; if another
/// instance's stale snapshot writes that entry back, the feed answers 304 from then
/// on and those episodes are never persisted at all. Holding the map in one place
/// removes the possibility instead of narrowing the window.
actor FeedValidatorStore {
    static let shared = FeedValidatorStore()

    private let defaults: UserDefaults
    /// `nil` until first use — the blob is read once per process, not once per fetch.
    private var entries: [String: RSSService.ConditionalCacheEntry]?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func loaded() -> [String: RSSService.ConditionalCacheEntry] {
        if let entries { return entries }
        guard let data = defaults.data(forKey: RSSService.validatorDefaultsKey),
              let decoded = try? JSONDecoder()
                  .decode([String: RSSService.ConditionalCacheEntry].self, from: data)
        else {
            entries = [:]
            return [:]
        }
        let cutoff = Date().addingTimeInterval(-RSSService.validatorMaxAge)
        let fresh = decoded.filter { $0.value.storedAt > cutoff }
        entries = fresh
        return fresh
    }

    func validator(for url: String, authFingerprint: String?) -> RSSService.ConditionalCacheEntry? {
        guard let entry = loaded()[url] else { return nil }
        guard entry.authFingerprint == authFingerprint else { return nil }
        return entry
    }

    func remember(_ entry: RSSService.ConditionalCacheEntry, for url: String) {
        var map = loaded()
        // A server that does not honour conditional requests re-sends the same
        // validators with every 200. Rewriting the whole blob each time would put back
        // the cost this cache exists to remove.
        if let existing = map[url],
           existing.etag == entry.etag,
           existing.lastModified == entry.lastModified,
           existing.authFingerprint == entry.authFingerprint {
            return
        }
        map[url] = entry
        entries = map
        persist(map)
    }

    func forget(_ url: String) {
        var map = loaded()
        guard map.removeValue(forKey: url) != nil else { return }
        entries = map
        persist(map)
    }

    /// - Returns: how many entries were actually dropped, so the caller can stay quiet
    ///   when there was nothing to drop.
    @discardableResult
    func invalidate(_ urls: [String]) -> Int {
        var map = loaded()
        var removed = 0
        for url in urls where map.removeValue(forKey: url) != nil { removed += 1 }
        guard removed > 0 else { return 0 }
        entries = map
        persist(map)
        return removed
    }

    /// Drop everything, in memory and on disk. Tests only: the shared instance outlives
    /// an `XCTestCase`, so without this one test's validators decide what another test
    /// sees on the wire.
    func removeAll() {
        // `nil`, not `[:]` — an empty map is a *loaded* map, and the next `loaded()`
        // would hand it back instead of re-reading. A test that seeds the defaults key
        // directly would then see none of it.
        entries = nil
        defaults.removeObject(forKey: RSSService.validatorDefaultsKey)
    }

    private func persist(_ map: [String: RSSService.ConditionalCacheEntry]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: RSSService.validatorDefaultsKey)
    }
}

// MARK: - URLSession Delegate for Feed Auth

/// Handles HTTP authentication challenges and re-attaches the Authorization
/// header on redirects—URLSession strips it by default, which breaks many
/// password-protected feeds that redirect (e.g., HTTP→HTTPS).
final class FeedAuthDelegate: NSObject, URLSessionTaskDelegate {
    private let authHeader: String
    
    init(authHeader: String) {
        self.authHeader = authHeader
    }
    
    // Re-attach the Authorization header when the server redirects
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // The header may only follow the redirect when the host is unchanged and
        // the transport is not downgraded — see `RedirectAuthPolicy`. Without
        // this, a redirect to a CDN or tracker (server-chosen, so
        // attacker-influenceable) received the feed's credentials.
        guard RedirectAuthPolicy.allowsAuthHeader(from: task.originalRequest?.url, to: request.url) else {
            rssLogger.debug("Feed redirect crosses host or downgrades transport — dropping Authorization")
            var stripped = request
            stripped.setValue(nil, forHTTPHeaderField: "Authorization")
            completionHandler(stripped)
            return
        }
        var redirectedRequest = request
        redirectedRequest.setValue(authHeader, forHTTPHeaderField: "Authorization")
        completionHandler(redirectedRequest)
    }
    
    // Respond to HTTP Basic/Digest auth challenges with our credentials
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        // Only handle HTTP Basic/Digest — not server trust or other challenge types
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPBasic ||
              challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPDigest else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        // ...and only from the host the user actually gave these credentials to.
        // A redirect chain ending at a foreign host that returns 401 would
        // otherwise be answered with the feed's username and password — the same
        // leak as the header re-attach above, by a different route.
        guard RedirectAuthPolicy.allowsCredentials(forChallengeHost: challenge.protectionSpace.host,
                                                   challengeProtocol: challenge.protectionSpace.protocol,
                                                   originalURL: task.originalRequest?.url) else {
            rssLogger.debug("Auth challenge from a host outside the original feed host, or after an HTTPS→HTTP downgrade — declining")
            completionHandler(.performDefaultHandling, nil)
            return
        }
        
        // Parse username:password from the Basic auth header
        let base64 = authHeader.replacingOccurrences(of: "Basic ", with: "")
        guard let credData = Data(base64Encoded: base64),
              let credString = String(data: credData, encoding: .utf8) else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        
        let parts = credString.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        
        let credential = URLCredential(
            user: String(parts[0]),
            password: String(parts[1]),
            persistence: .forSession
        )
        completionHandler(.useCredential, credential)
    }
}

// MARK: - Parsed Models (intermediate, before SwiftData persistence)

struct ParsedPodcast: Sendable {
    var title: String = ""
    var description: String?
    var logoUrl: String?
    var website: String?
    var author: String?
    
    // RSS 2.0
    var language: String?
    var copyright: String?
    
    // iTunes 1.x
    var categories: [String] = []
    var subcategory: String?
    var explicit: Bool?
    var showType: String?
    var isComplete: Bool = false
    var newFeedUrl: String?
    
    // Podcasting 2.0
    var podcastGuid: String?
    var fundingUrl: String?
    var fundingLabel: String?
    var publisher: String?
    var supportsValue4Value: Bool = false
    var hasLiveItem: Bool = false
    var liveItemStatus: String?
    var liveItemStart: Date?
    var liveItemContentLink: String?
    /// `<podcast:person>` credits on the channel, outside any `<podcast:liveItem>`.
    var persons: [FeedPerson] = []
}

/// A single Podlove Simple Chapter parsed from inline `<psc:chapter>` XML.
struct InlineChapter: Sendable {
    let startTime: Double
    let title: String
    let href: String?
    let image: String?
}

struct ParsedEpisode: Sendable {
    var guid: String = ""
    var title: String = ""
    var description: String?
    var audioUrl: String?
    var pubDate: Date?
    var imageUrl: String?
    var durationSeconds: Int?
    var link: String?
    var chaptersUrl: String?
    var transcriptUrl: String?
    /// MIME type from `<podcast:transcript type="...">`, belonging to `transcriptUrl`.
    var transcriptType: String?

    // Podlove Simple Chapters (inline XML)
    var inlineChapters: [InlineChapter]?
    
    // iTunes 1.x / Podcasting 2.0
    var seasonNumber: Int?
    var seasonName: String?
    var episodeNumber: Double?
    var episodeDisplay: String?
    var episodeType: String?
    var explicit: Bool?
    
    /// Position of this episode in the feed's document order (0-based).
    var feedItemIndex: Int?

    /// `<podcast:person>` credits on this item.
    var persons: [FeedPerson] = []
}

// MARK: - Feed Fetching Abstraction

/// Abstraction over RSS feed fetching.
///
/// Lets callers (e.g. `PodcastManager`) be unit-tested with a fake that returns
/// canned feeds — and that can observe concurrency — without hitting the network.
/// `RSSService` is the production conformer.
protocol FeedFetching: Sendable {
    func fetchFeed(
        url feedUrl: String,
        authHeader: String?
    ) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])?

    /// Forget the conditional-request validators for these feeds, so the next fetch of
    /// each is unconditional.
    ///
    /// Called for feed bodies that were fetched and parsed but never persisted — a
    /// refresh cancelled by `BGAppRefreshTask` expiry, or a store that refused the
    /// write. Without this they answer 304 next time, `fetchFeed` returns `nil`, the
    /// caller reads that as "unchanged", and the episodes in them are lost for good.
    func invalidateValidators(for urls: [String]) async
}

extension FeedFetching {
    /// A fetcher that caches nothing has nothing to forget.
    func invalidateValidators(for urls: [String]) async {}

    /// Convenience for call sites that don't pass auth (the protocol requirement
    /// has no default argument, unlike `RSSService.fetchFeed`).
    func fetchFeed(
        url feedUrl: String
    ) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        try await fetchFeed(url: feedUrl, authHeader: nil)
    }
}

extension RSSService: FeedFetching {}

extension RSSService: ImportFeedFetching {
    /// One GET of a web page, for feed discovery during an import. The same user agent and timeout as
    /// a feed fetch. No credentials: a page's feed link is a different address.
    func fetchPage(url: String) async throws -> Data {
        guard let pageURL = URL(string: URLSanitizer.sanitize(url)) else { throw RSSError.invalidURL }
        var request = URLRequest(url: pageURL, timeoutInterval: Self.requestTimeout)
        request.applyYourPodsUserAgent()
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw RSSError.httpError(http.statusCode)
        }
        return data
    }
}

// MARK: - XML Parser

/// The two titles a feed can give one item (or the channel), resolved by one rule
/// regardless of document order.
///
/// A clean `<itunes:title>` wins: it is the short title meant to sit beside the "Ep N"
/// badge (ATP's "That New Mouse Pad Feeling" vs `<title>` "710: That New Mouse Pad
/// Feeling"). `<title>` takes over when the iTunes one is empty or still carries an
/// escaped entity: libsyn double-escapes it ("&amp;amp;"), which decodes once to a
/// literal "&amp;". This rule was chosen on 2026-09-30. The server and web read
/// `<title>` only, so a show with a clean iTunes title reads differently there.
private struct TitleCandidates {
    var core: String?
    var itunes: String?

    var resolved: String {
        if let itunes, !itunes.isEmpty,
           itunes.range(of: #"&(#[0-9]+|#[xX][0-9a-fA-F]+|[A-Za-z][A-Za-z0-9]*);"#,
                        options: .regularExpression) == nil {
            return itunes
        }
        if let core, !core.isEmpty { return core }
        return itunes ?? ""
    }
}

/// Custom XMLParser delegate that handles RSS 2.0, iTunes, and Podcasting 2.0 namespaces.
private final class RSSXMLParser: NSObject, XMLParserDelegate {
    private let data: Data
    
    private var podcast = ParsedPodcast()
    private var episodes: [ParsedEpisode] = []
    
    private var currentEpisode: ParsedEpisode?
    private var currentText = ""
    private var isInChannel = false
    private var isInItem = false
    private var currentTranscriptType: String?  // track type for preference logic
    /// `<title>` / `<itunes:title>` seen so far in the current item, and in the channel.
    private var itemTitles = TitleCandidates()
    private var channelTitles = TitleCandidates()
    private var isInLiveItem = false  // tracking podcast:liveItem context
    /// Inside the channel's core RSS `<image>` block, whose `<title>` and `<link>` describe the logo, not the show.
    private var isInChannelImage = false
    private var itunesCategoryDepth = 0
    private var isInPSCChapters = false  // tracking psc:chapters context
    private var currentInlineChapters: [InlineChapter] = []
    /// Attributes of the `<podcast:person>` being read, kept only where its credit belongs to the show
    /// or the item (never inside a `<podcast:liveItem>`). Nil outside such an element.
    private var pendingPersonAttributes: [String: String]?
    
    /// Incrementing counter for feed document order (feedItemIndex).
    private var itemCounter = 0
    
    /// Depth counter for skipping namespaced elements whose local names collide with
    /// core RSS 2.0 names (e.g. Acast's <podaccess:item> and <podaccess:channel>).
    /// When > 0, all element events are ignored until the skip block exits.
    private var skipDepth = 0
    
    // Namespace URIs
    private let itunesNS = "http://www.itunes.com/dtds/podcast-1.0.dtd"
    private let podcastNS = "https://podcastindex.org/namespace/1.0"
    private let pscNS = "http://podlove.org/simple-chapters"
    
    init(data: Data) {
        self.data = data
    }
    
    func parse() throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode]) {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        
        guard parser.parse() else {
            throw RSSError.parseFailed(parser.parserError?.localizedDescription ?? "Unknown error")
        }
        
        return (podcast, episodes)
    }
    
    // MARK: - XMLParserDelegate
    
    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        currentText = ""
        
        // If we're inside a skipped namespaced block, just count depth so we know
        // when to exit. Don't process any element events inside the block.
        if skipDepth > 0 {
            skipDepth += 1
            return
        }
        
        // Detect elements whose local name matches a key RSS name but are in a
        // non-null namespace — these must be skipped to prevent content inside them
        // (like <itunes:title>) from polluting channel or episode state.
        // Example: Acast's <podaccess:item> wraps premium episodes and contains an
        // <itunes:title> that would otherwise overwrite the podcast channel title.
        let isNamespaced = !(namespaceURI?.isEmpty ?? true)
        let isNamespacedItemLike = isNamespaced && elementName == "item"
        if isNamespacedItemLike {
            skipDepth = 1
            return
        }
        
        switch elementName {
        case "channel":
            isInChannel = true
            
        case "item" where (namespaceURI?.isEmpty ?? true) && (qualifiedName == nil || qualifiedName == "item"):
            // Guard: Only treat core RSS 2.0 <item> as an episode entry point.
            // Namespaced elements like <podaccess:item> are already handled above
            // by the skipDepth mechanism before we even reach the switch.
            isInItem = true
            currentEpisode = ParsedEpisode()
            itemTitles = TitleCandidates()

        case "enclosure" where isInItem:
            // <enclosure url="..." type="audio/mpeg" />
            if let url = attributes["url"],
               let type = attributes["type"],
               type.hasPrefix("audio") {
                currentEpisode?.audioUrl = url
            }
            
        case "image" where isInItem && (namespaceURI == itunesNS || qualifiedName == "itunes:image"):
            // <itunes:image href="..." />
            if let href = attributes["href"] {
                currentEpisode?.imageUrl = href
            }
            
        case "image" where !isInItem && isInChannel && !isInLiveItem && isCoreRSS(namespaceURI, qualifiedName, "image"):
            // Core RSS <image><url/><title/><link/></image>: its children are ignored until </image>.
            isInChannelImage = true

        case "image" where !isInItem && isInChannel && !isInLiveItem && (namespaceURI == itunesNS || qualifiedName == "itunes:image"):
            // Channel-level <itunes:image href="..." />
            if let href = attributes["href"] {
                podcast.logoUrl = href
            }
            
        case "chapters" where isInItem && (namespaceURI == podcastNS || qualifiedName == "podcast:chapters"):
            // <podcast:chapters url="..." type="application/json+chapters" />
            if let url = attributes["url"] {
                currentEpisode?.chaptersUrl = url
            }
            
        case "transcript" where isInItem && (namespaceURI == podcastNS || qualifiedName == "podcast:transcript"):
            // <podcast:transcript url="..." type="text/srt" />
            // Prefer SRT > VTT > JSON when multiple transcript tags exist
            if let url = attributes["url"] {
                let type = attributes["type"] ?? ""
                let newPriority = transcriptPriority(type)
                let existingPriority = transcriptPriority(currentTranscriptType ?? "")
                if currentEpisode?.transcriptUrl == nil || newPriority > existingPriority {
                    currentEpisode?.transcriptUrl = url
                    // Carry the winning tag's type through — it is the only reliable
                    // format signal, since transcript URLs often lack an extension.
                    currentEpisode?.transcriptType = type.isEmpty ? nil : type
                    currentTranscriptType = type
                }
            }
            
        // MARK: iTunes 1.x tags
            
        case "category" where !isInItem && isInChannel && !isInChannelImage && !isInLiveItem
            && (namespaceURI == itunesNS || qualifiedName == "itunes:category"):
            if let text = attributes["text"] {
                if itunesCategoryDepth == 0 {
                    // The view keys rows by name, so keep a repeated top-level category once.
                    if !podcast.categories.contains(text) { podcast.categories.append(text) }
                } else {
                    podcast.subcategory = text
                }
            }
            // Even a nameless parent keeps its children beneath the show's top-level categories.
            itunesCategoryDepth += 1
            
        // MARK: Podcasting 2.0 channel-level tags
            
        case "funding" where !isInItem && isInChannel && !isInLiveItem && (namespaceURI == podcastNS || qualifiedName == "podcast:funding"):
            // <podcast:funding url="https://...">Support this show!</podcast:funding>
            if let url = attributes["url"] {
                podcast.fundingUrl = url
            }
            
        case "guid" where !isInItem && isInChannel && (namespaceURI == podcastNS || qualifiedName == "podcast:guid"):
            // <podcast:guid>... text content ...</podcast:guid>
            break  // text content handled in didEndElement
            
        case "value" where isInChannel && !isInLiveItem && (namespaceURI == podcastNS || qualifiedName == "podcast:value"):
            // <podcast:value type="lightning" ...> — just flag presence
            podcast.supportsValue4Value = true
            
        case "liveItem" where isInChannel && (namespaceURI == podcastNS || qualifiedName == "podcast:liveItem"):
            // <podcast:liveItem status="live" start="..." end="...">
            podcast.hasLiveItem = true
            isInLiveItem = true
            podcast.liveItemStatus = attributes["status"]
            if let startStr = attributes["start"] {
                podcast.liveItemStart = parseISO8601(startStr)
            }
            
        case "contentLink" where isInLiveItem && (namespaceURI == podcastNS || qualifiedName == "podcast:contentLink"):
            // <podcast:contentLink href="https://...">Watch Live</podcast:contentLink>
            if let href = attributes["href"] {
                podcast.liveItemContentLink = href
            }
            
        case "person" where (namespaceURI == podcastNS || qualifiedName == "podcast:person")
                && (isInItem || (isInChannel && !isInLiveItem)):
            // <podcast:person role="guest" group="cast" img="..." href="...">Name</podcast:person>
            // The name is text content, handled in didEndElement.
            pendingPersonAttributes = attributes

        // MARK: Podcasting 2.0 item-level tags
            
        case "season" where isInItem && (namespaceURI == podcastNS || qualifiedName == "podcast:season"):
            // <podcast:season name="Season Name">1</podcast:season>
            if let name = attributes["name"] {
                currentEpisode?.seasonName = name
            }
            // Number is text content, handled in didEndElement
            
        case "episode" where isInItem && (namespaceURI == podcastNS || qualifiedName == "podcast:episode"):
            // <podcast:episode display="S1E3">3</podcast:episode>
            if let display = attributes["display"] {
                currentEpisode?.episodeDisplay = display
            }
            // Number is text content, handled in didEndElement
            
        // MARK: Podlove Simple Chapters (inline XML)
            
        case "chapters" where isInItem && (namespaceURI == pscNS || qualifiedName == "psc:chapters"):
            // <psc:chapters> — begin collecting inline chapters
            isInPSCChapters = true
            currentInlineChapters = []
            
        case "chapter" where isInPSCChapters && (namespaceURI == pscNS || qualifiedName == "psc:chapter"):
            // <psc:chapter start="00:00:00.000" title="Intro" href="..." image="..." />
            if let startStr = attributes["start"], let title = attributes["title"] {
                // Guard: skip chapters with empty/unparseable timestamps instead of crashing
                guard let startTime = parsePodloveTimestamp(startStr) else {
                    rssLogger.warning("Skipping chapter '\(title)': unparseable start timestamp '\(startStr)'")
                    break
                }
                let chapter = InlineChapter(
                    startTime: startTime,
                    title: title,
                    href: attributes["href"],
                    image: attributes["image"]
                )
                currentInlineChapters.append(chapter)
            }
            
        default:
            break
        }
    }
    
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard skipDepth == 0 else { return }
        currentText += string
    }
    
    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName: String?) {
        // If we're exiting a skipped namespaced block, decrement depth and return.
        if skipDepth > 0 {
            skipDepth -= 1
            return
        }
        
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        
        if isInItem {
            switch elementName {
            // With namespace processing on, <itunes:title> and <media:title> also arrive as
            // "title", and whichever came last used to win. See `TitleCandidates`.
            case "title" where isCoreRSS(namespaceURI, qualifiedName, "title"):
                itemTitles.core = text
                currentEpisode?.title = itemTitles.resolved
            case "title" where namespaceURI == itunesNS || qualifiedName == "itunes:title":
                itemTitles.itunes = text
                currentEpisode?.title = itemTitles.resolved
            case "description", "summary": 
                if currentEpisode?.description == nil { currentEpisode?.description = text }
            case "encoded" where namespaceURI == "http://purl.org/rss/1.0/modules/content/" || qualifiedName == "content:encoded":
                // <content:encoded> — prefer over <description> since it usually has richer content,
                // but an empty one must neither erase nor block the description.
                if !text.isEmpty { currentEpisode?.description = text }
            case "guid": currentEpisode?.guid = text
            // `<atom:link/>` also arrives as "link", with empty text.
            case "link" where isCoreRSS(namespaceURI, qualifiedName, "link"): currentEpisode?.link = text
            case "pubDate":
                currentEpisode?.pubDate = parseRSSDate(text)
            case "duration" where namespaceURI == itunesNS || qualifiedName == "itunes:duration":
                currentEpisode?.durationSeconds = parseDuration(text)
                
            // iTunes 1.x item tags
            case "season" where namespaceURI == itunesNS || qualifiedName == "itunes:season":
                if let num = Int(text) { currentEpisode?.seasonNumber = num }
            case "episode" where namespaceURI == itunesNS || qualifiedName == "itunes:episode":
                if let num = Double(text) { currentEpisode?.episodeNumber = num }
            case "episodeType" where namespaceURI == itunesNS || qualifiedName == "itunes:episodeType":
                currentEpisode?.episodeType = text.lowercased()
            case "explicit" where namespaceURI == itunesNS || qualifiedName == "itunes:explicit":
                currentEpisode?.explicit = parseExplicit(text)
                
            // Podcasting 2.0 item tags (text content)
            case "season" where namespaceURI == podcastNS || qualifiedName == "podcast:season":
                if let num = Int(text) { currentEpisode?.seasonNumber = num }
            case "episode" where namespaceURI == podcastNS || qualifiedName == "podcast:episode":
                if let num = Double(text) { currentEpisode?.episodeNumber = num }
                
            case "person" where namespaceURI == podcastNS || qualifiedName == "podcast:person":
                if let person = finishPerson(named: text) {
                    if (currentEpisode?.persons.count ?? 0) < FeedPerson.maxPerOwner {
                        currentEpisode?.persons.append(person)
                    } else {
                        rssLogger.debug("Dropped an episode's podcast:person beyond the \(FeedPerson.maxPerOwner) kept")
                    }
                }

            // Podlove Simple Chapters end
            case "chapters" where namespaceURI == pscNS || qualifiedName == "psc:chapters":
                if !currentInlineChapters.isEmpty {
                    currentEpisode?.inlineChapters = currentInlineChapters
                }
                isInPSCChapters = false
                currentInlineChapters = []
                
            case "item" where (namespaceURI?.isEmpty ?? true) && (qualifiedName == nil || qualifiedName == "item"):
                // Mirror of the start-element guard: only close item-parsing mode for
                // core RSS 2.0 </item>. Namespaced closers like </podaccess:item> are ignored.
                if var episode = currentEpisode {
                    // Fallback: use audioUrl as guid if none provided, else a synthetic id derived
                    // from the item itself, so it is the same on every parse.
                    if episode.guid.isEmpty {
                        episode.guid = episode.audioUrl ?? Self.syntheticGuid(for: episode)
                    }
                    episode.feedItemIndex = itemCounter
                    itemCounter += 1
                    episodes.append(episode)
                }
                currentEpisode = nil
                currentTranscriptType = nil
                isInPSCChapters = false
                currentInlineChapters = []
                isInItem = false
            default: break
            }
        } else if isInChannel && isInChannelImage {
            // The RSS image block's title and link are the logo's, never the show's.
            if elementName == "image" && isCoreRSS(namespaceURI, qualifiedName, "image") {
                isInChannelImage = false
            }
        } else if isInChannel && isInLiveItem {
            // A <podcast:liveItem>'s own title, link, description, author… belong to the live item, never to the show.
            // The only tag read in here is the one that ends it.
            if elementName == "liveItem" && (namespaceURI == podcastNS || qualifiedName == "podcast:liveItem") {
                isInLiveItem = false
            }
        } else if isInChannel {
            switch elementName {
            case "title" where isCoreRSS(namespaceURI, qualifiedName, "title"):
                channelTitles.core = text
                podcast.title = channelTitles.resolved
            case "title" where namespaceURI == itunesNS || qualifiedName == "itunes:title":
                channelTitles.itunes = text
                podcast.title = channelTitles.resolved
            case "description":
                if podcast.description == nil { podcast.description = text }
            case "link" where isCoreRSS(namespaceURI, qualifiedName, "link"): podcast.website = text
            case "author" where namespaceURI == itunesNS:
                podcast.author = text
            case "language": podcast.language = text
            case "copyright": podcast.copyright = text
                
            // iTunes 1.x channel tags
            case "explicit" where namespaceURI == itunesNS || qualifiedName == "itunes:explicit":
                podcast.explicit = parseExplicit(text)
            case "type" where namespaceURI == itunesNS || qualifiedName == "itunes:type":
                podcast.showType = text.lowercased()
            case "complete" where namespaceURI == itunesNS || qualifiedName == "itunes:complete":
                podcast.isComplete = text.lowercased() == "yes"
            case "new-feed-url" where namespaceURI == itunesNS || qualifiedName == "itunes:new-feed-url":
                podcast.newFeedUrl = text
            case "category" where namespaceURI == itunesNS || qualifiedName == "itunes:category":
                itunesCategoryDepth = max(0, itunesCategoryDepth - 1)
                
            // Podcasting 2.0 channel tags (text content)
            case "guid" where namespaceURI == podcastNS || qualifiedName == "podcast:guid":
                podcast.podcastGuid = text
            case "funding" where namespaceURI == podcastNS || qualifiedName == "podcast:funding":
                if !text.isEmpty { podcast.fundingLabel = text }
            case "publisher" where namespaceURI == podcastNS || qualifiedName == "podcast:publisher":
                podcast.publisher = text
            case "person" where namespaceURI == podcastNS || qualifiedName == "podcast:person":
                if let person = finishPerson(named: text) {
                    if podcast.persons.count < FeedPerson.maxPerOwner {
                        podcast.persons.append(person)
                    } else {
                        rssLogger.debug("Dropped a show's podcast:person beyond the \(FeedPerson.maxPerOwner) kept")
                    }
                }
            case "channel":
                isInChannel = false
            default: break
            }
        }
        
        currentText = ""
    }
    
    // MARK: - Helpers

    /// A stable identity for an item with neither a `<guid>` nor an audio enclosure (a video episode, an
    /// announcement). A random id here gave the item a new identity on every refresh, so `SyncStore` inserted
    /// it again each time. Two items with the same title and date collapse to one; that is accepted.
    private static func syntheticGuid(for episode: ParsedEpisode) -> String {
        let date = episode.pubDate.map { String($0.timeIntervalSince1970) } ?? ""
        let digest = SHA256.hash(data: Data((episode.title + "\u{1F}" + date).utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "yourpods-synthetic:" + hex.prefix(32)
    }

    /// Builds the credit from the attributes recorded at the start tag and the element's text, and clears them.
    /// Nil when no attributes were recorded (a live item's person) or the name is blank.
    private func finishPerson(named name: String) -> FeedPerson? {
        defer { pendingPersonAttributes = nil }
        guard let attributes = pendingPersonAttributes else { return nil }
        return FeedPerson(name: name, role: attributes["role"], group: attributes["group"],
                          img: attributes["img"], href: attributes["href"])
    }

    /// The un-namespaced RSS 2.0 element: no namespace URI and no prefix. An undeclared
    /// prefix (`<itunes:title>` with no xmlns) also arrives with an empty URI, so the
    /// qualified name is what tells it apart. Same shape as the `</item>` guard.
    private func isCoreRSS(_ namespaceURI: String?, _ qualifiedName: String?, _ name: String) -> Bool {
        (namespaceURI?.isEmpty ?? true) && (qualifiedName == nil || qualifiedName == name)
    }

    /// Returns a priority value for transcript formats: SRT > VTT > JSON > plain/html > unknown
    private func transcriptPriority(_ type: String) -> Int {
        switch type {
        case "application/x-subrip", "application/srt": return 4
        case "text/vtt": return 3
        case "application/json": return 2
        case "text/plain", "text/html": return 1
        default: return 0
        }
    }
    
    /// Parse itunes:explicit values: "yes"/"true"/"explicit" → true, others → false
    private func parseExplicit(_ text: String) -> Bool {
        let lower = text.lowercased().trimmingCharacters(in: .whitespaces)
        return lower == "yes" || lower == "true" || lower == "explicit"
    }
    
    /// Parse RSS date strings — delegates to FeedDateParser for comprehensive format support.
    private func parseRSSDate(_ string: String) -> Date? {
        FeedDateParser.parse(string)
    }
    
    /// Parse ISO 8601 dates with optional fractional seconds.
    /// Handles dates like "2024-09-26T07:30:00.000-0600" where the default
    /// ISO8601DateFormatter fails because it doesn't expect milliseconds.
    private func parseISO8601(_ string: String) -> Date? {
        // Try with fractional seconds first (most common in podcast feeds)
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) {
            return date
        }
        // Fall back to standard ISO 8601, then FeedDateParser for edge cases
        return ISO8601DateFormatter().date(from: string) ?? FeedDateParser.parse(string)
    }
    
    /// Parse iTunes duration strings: "HH:MM:SS", "MM:SS", or plain seconds
    private func parseDuration(_ text: String) -> Int? {
        // Plain seconds
        if let seconds = Int(text) { return seconds }
        
        // HH:MM:SS or MM:SS
        let parts = text.split(separator: ":").compactMap { Int($0) }
        switch parts.count {
        case 2, 3: return clockSeconds(parts)
        default: return nil
        }
    }

    /// `[H, M, S]`, `[M, S]` or `[S]` as total seconds, or nil when the total doesn't fit
    /// in an `Int`. Feed text is remote input: `9999999999999999:00:00` trapped here.
    private func clockSeconds(_ parts: [Int]) -> Int? {
        var total = 0
        for part in parts {
            let (scaled, scaleOverflow) = total.multipliedReportingOverflow(by: 60)
            let (sum, sumOverflow) = scaled.addingReportingOverflow(part)
            guard !scaleOverflow, !sumOverflow else {
                rssLogger.debug("Clock time \(parts) overflows an Int — dropped")
                return nil
            }
            total = sum
        }
        return total
    }
    
    /// Parse Podlove NPT (Normal Play Time) timestamps: "HH:MM:SS.mmm", "HH:MM:SS", "MM:SS"
    /// Returns nil for empty or unparseable input instead of crashing.
    private func parsePodloveTimestamp(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        // Guard: empty or whitespace-only strings have no timestamp to parse
        guard !trimmed.isEmpty else {
            rssLogger.debug("parsePodloveTimestamp called with empty string")
            return nil
        }
        
        // Split off optional milliseconds
        let parts = trimmed.split(separator: ".")
        // Guard: split can return empty if input is just dots
        guard let firstPart = parts.first else {
            rssLogger.debug("parsePodloveTimestamp: no segments in '\(text)'")
            return nil
        }
        let timePart = String(firstPart)
        let millis = parts.count > 1 ? (Double("0." + parts[1]) ?? 0) : 0
        
        let segments = timePart.split(separator: ":").compactMap { Int($0) }
        switch segments.count {
        case 1...3: return clockSeconds(segments).map { Double($0) + millis }
        default: return millis > 0 ? millis : nil
        }
    }
}

// MARK: - Errors

enum RSSError: LocalizedError {
    case invalidURL
    case authRequired
    case httpError(Int)
    case parseFailed(String)
    case emptyFeed
    
    var errorDescription: String? {
        switch self {
        case .invalidURL: return NetworkErrorCopy.feedInvalidURL
        case .authRequired: return NetworkErrorCopy.feedAuthRequired
        case .httpError(let code): return NetworkErrorCopy.feedRequestFailed(String(code))
        case .parseFailed(let msg): return NetworkErrorCopy.feedParseFailed(msg)
        case .emptyFeed: return NetworkErrorCopy.feedEmpty
        }
    }
}

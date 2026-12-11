import Foundation
import os

/// The redirect-chain resolution `AudioManager.playEpisode` depends on.
///
/// Exists so the resolution step is injectable. It is one of the two points where
/// `playEpisode` suspends, and the gap between them is where an older load can be
/// overtaken by a newer one — a test can only drive that interleaving deterministically
/// if it can hold a resolution open. Declared with no defaulted parameters: this repo has
/// a documented bug class where a defaulted argument stops a method witnessing a protocol
/// requirement and the call silently falls through to a no-op default
/// (see `SyncClient` witness signatures).
protocol EpisodeURLResolving: Sendable {
    func resolveUrl(_ originalUrl: String, headers: [String: String]?) async -> String
    func invalidate(_ url: String) async
}

/// Resolves podcast tracking/ad-insertion redirect chains to the final CDN URL.
///
/// Podcast episode URLs often pass through multiple tracking hops
/// (pscrb.fm → mgln.ai → swap.fm → art19 → CDN) before reaching the actual
/// audio file. Each hop adds latency and the final CDN URL may include
/// time-limited validation tokens that expire after hours.
///
/// This service:
/// - Follows HTTP 3xx redirect chains using lightweight HEAD requests
/// - Caches resolved URLs with a configurable TTL (default 2 hours)
/// - Falls back to the original URL on any error, without caching the failure
/// - Skips resolution for local file paths
actor URLResolver: EpisodeURLResolving {
    private let logger = Logger(subsystem: "com.yourpods", category: "URLResolver")
    
    private var cache: [String: CacheEntry] = [:]
    private var activeTasks: [String: Task<Resolution?, Never>] = [:]
    private let cacheTTL: TimeInterval
    private let resolveTimeout: TimeInterval = 5.0
    /// Test seam: when set, used instead of the HEAD-based `doResolve`.
    private let resolveOverride: (@Sendable (String, [String: String]?) async throws -> String)?
    /// Test seam: the HEAD session's configuration, so a test can stub the transport and still run `doResolve`.
    private let makeConfiguration: @Sendable () -> URLSessionConfiguration
    
    struct CacheEntry {
        let resolvedUrl: String
        let resolvedAt: Date
        /// Whether an HTTP status below 400 ended the chain. `resolveUrl` uses any entry, as it always has;
        /// `resolveUrlIfPossible` only a confirmed one.
        let confirmed: Bool
        
        func isExpired(ttl: TimeInterval) -> Bool {
            Date().timeIntervalSince(resolvedAt) > ttl
        }
    }

    /// Where a chain ended, and whether an HTTP status below 400 said so.
    private struct Resolution: Sendable {
        let url: String
        let confirmed: Bool
    }
    
    init(
        cacheTTL: TimeInterval = 2 * 60 * 60,  // 2 hours
        resolve: (@Sendable (String, [String: String]?) async throws -> String)? = nil,
        configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral }
    ) {
        self.cacheTTL = cacheTTL
        self.resolveOverride = resolve
        self.makeConfiguration = configuration
    }
    
    /// Resolve [originalUrl] through its redirect chain, returning the final
    /// destination URL. Returns the original URL on any error.
    func resolveUrl(_ originalUrl: String, headers: [String: String]? = nil) async -> String {
        await resolution(of: originalUrl, headers: headers, acceptsUnconfirmed: true)?.url ?? originalUrl
    }

    /// Like `resolveUrl`, but nil unless the chain was positively resolved: an HTTP status below 400 ended it. So nil
    /// for a thrown error or a timeout, an HTTP error (`data(for:)` doesn't throw on a 405, 429 or 503), a URL that
    /// doesn't parse, or a local path. A chain with no redirect resolves to `originalUrl` itself.
    ///
    /// For a caller that must tell "no redirect" from "unknown". `resolveUrl`'s fallback makes them look the same, and
    /// the Watch attaches a feed login only to a positively resolved chain.
    /// An unconfirmed cache entry is never its answer: it resolves again, as an uncached failure would, so a
    /// transient 503 doesn't hold for the whole TTL. Only the Watch calls it; the iPhone's `resolveUrl` never pays for
    /// that extra request.
    func resolveUrlIfPossible(_ originalUrl: String, headers: [String: String]?) async -> String? {
        guard let resolution = await resolution(of: originalUrl, headers: headers, acceptsUnconfirmed: false),
              resolution.confirmed else { return nil }
        return resolution.url
    }

    /// The shared body of both: nil for a local path or a thrown error. Every answer `doResolve` returns is cached,
    /// confirmed or not, as it always was; `acceptsUnconfirmed: false` resolves again past an unconfirmed entry.
    private func resolution(of originalUrl: String, headers: [String: String]?,
                            acceptsUnconfirmed: Bool) async -> Resolution? {
        // Skip local file paths
        guard !originalUrl.hasPrefix("/") else { return nil }
        
        // Check cache
        if let cached = cache[originalUrl], !cached.isExpired(ttl: cacheTTL), cached.confirmed || acceptsUnconfirmed {
            logger.debug("Cache hit for \(originalUrl, privacy: .private(mask: .hash)) → \(cached.resolvedUrl, privacy: .private(mask: .hash))")
            return Resolution(url: cached.resolvedUrl, confirmed: cached.confirmed)
        }
        
        // Coalesce duplicate concurrent requests for the same URL
        if let activeTask = activeTasks[originalUrl] {
            logger.debug("Coalescing duplicate resolution request for \(originalUrl, privacy: .private(mask: .hash))")
            return await activeTask.value
        }
        
        // nil = the resolution failed. A failure is not cached: one HEAD timeout in a dead zone must not
        // disable resolution for this episode for the whole TTL.
        let task = Task<Resolution?, Never> {
            do {
                if let resolveOverride {
                    return Resolution(url: try await resolveOverride(originalUrl, headers), confirmed: true)
                }
                return try await doResolve(originalUrl, headers: headers)
            } catch {
                logger.warning("Resolution failed for \(originalUrl, privacy: .private(mask: .hash)) (falling back, not cached): \(error.localizedDescription)")
                return nil
            }
        }
        
        activeTasks[originalUrl] = task
        let resolved = await task.value
        activeTasks.removeValue(forKey: originalUrl)
        
        guard let resolved else { return nil }

        // Cache every successful resolution, redirected or not, to avoid re-requesting.
        cache[originalUrl] = CacheEntry(resolvedUrl: resolved.url, resolvedAt: Date(), confirmed: resolved.confirmed)
        
        if resolved.url != originalUrl {
            logger.info("Resolved \(originalUrl, privacy: .private(mask: .hash)) → \(resolved.url, privacy: .private(mask: .hash))")
        }
        
        return resolved
    }
    
    /// Clear the cached entry for a URL, forcing re-resolution next time.
    /// Call before stream recovery retries to get a fresh CDN token.
    ///
    /// Also drops the entry for the URL's P3-stripped form: playback resolves the stripped URL, while stream
    /// recovery invalidates the episode's raw `audioUrl`.
    func invalidate(_ url: String) {
        cache.removeValue(forKey: url)
        cache.removeValue(forKey: TrackingURLStripper.strip(url).url)
        logger.debug("Invalidated cache for \(url, privacy: .private(mask: .hash))")
    }
    
    // MARK: - Private
    
    private func doResolve(_ urlString: String, headers: [String: String]?) async throws -> Resolution {
        guard let url = URL(string: urlString) else { return Resolution(url: urlString, confirmed: false) }
        
        // Create a session that does NOT follow redirects automatically
        // so we can track the chain manually.
        let config = makeConfiguration()
        config.timeoutIntervalForRequest = resolveTimeout
        
        // Use a delegate that follows redirects, records the final URL,
        // and protects auth headers from leaking on cross-host redirects.
        let delegate = RedirectTracker(authHeader: headers?["Authorization"])
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.applyYourPodsUserAgent()
        
        // Forward auth headers (for protected feeds)
        if let headers {
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
        
        let (_, response) = try await session.data(for: request)
        
        // The final URL after all redirects. Only a status below 400 confirms it: `data(for:)` doesn't
        // throw on an HTTP error, so a HEAD answered 405, 429 or 503 lands here too.
        if let httpResponse = response as? HTTPURLResponse,
           let finalUrl = httpResponse.url {
            let confirmed = httpResponse.statusCode < 400
            if !confirmed {
                logger.info("Resolution ended on HTTP \(httpResponse.statusCode): cached for playback, not confirmed")
            }
            return Resolution(url: finalUrl.absoluteString, confirmed: confirmed)
        }
        
        // If we tracked redirects via the delegate, use the last one. No status confirmed it.
        if let lastRedirect = delegate.finalURL {
            return Resolution(url: lastRedirect.absoluteString, confirmed: false)
        }
        
        return Resolution(url: urlString, confirmed: false)
    }
}

/// Tracks redirects through the URLSession delegate to capture the final URL.
/// Strips Authorization headers on cross-host or HTTPS→HTTP downgrade redirects
/// to prevent credential leakage through tracking/CDN redirect chains.
final class RedirectTracker: NSObject, URLSessionTaskDelegate {
    /// The last redirect target. The delegate writes it on the session's queue and the
    /// resolver reads it after the task completes: the task completing orders the write
    /// before the read, and the lock makes the cross-thread access race-free.
    private let lastRedirect = OSAllocatedUnfairLock<URL?>(initialState: nil)
    var finalURL: URL? { lastRedirect.withLock { $0 } }
    private let authHeader: String?
    
    init(authHeader: String? = nil) {
        self.authHeader = authHeader
    }
    
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lastRedirect.withLock { $0 = request.url }
        
        // Re-attach the Authorization header only when the host is unchanged and
        // the transport is not downgraded. The checks that used to be inline here
        // now live in `RedirectAuthPolicy`, shared with `RSSService`'s
        // `FeedAuthDelegate` — which re-implemented this re-attach WITHOUT them
        // and leaked feed credentials to any redirect target until 2026-08-19.
        guard let authHeader,
              RedirectAuthPolicy.allowsAuthHeader(from: task.originalRequest?.url, to: request.url) else {
            // Fail closed: never rely on CFNetwork to drop a header we set explicitly.
            var stripped = request
            stripped.setValue(nil, forHTTPHeaderField: "Authorization")
            completionHandler(stripped)
            return
        }

        var redirectedRequest = request
        redirectedRequest.setValue(authHeader, forHTTPHeaderField: "Authorization")
        completionHandler(redirectedRequest)
    }
}

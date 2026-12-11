import XCTest
import os
@testable import YourPods

// MARK: - URL Resolver Cache Tests

/// Tests URLResolver cache entry TTL logic.
final class URLResolverCacheTests: XCTestCase {
    
    func test_cacheEntry_notExpired_withinTTL() {
        let entry = URLResolver.CacheEntry(
            resolvedUrl: "https://cdn.example.com/audio.mp3",
            resolvedAt: Date(),
            confirmed: true
        )
        XCTAssertFalse(entry.isExpired(ttl: 7200),
                       "Entry created just now should not be expired with 2h TTL")
    }
    
    func test_cacheEntry_expired_afterTTL() {
        let entry = URLResolver.CacheEntry(
            resolvedUrl: "https://cdn.example.com/audio.mp3",
            resolvedAt: Date().addingTimeInterval(-7201),  // 2h + 1s ago
            confirmed: true
        )
        XCTAssertTrue(entry.isExpired(ttl: 7200),
                      "Entry older than TTL should be expired")
    }
    
    func test_cacheEntry_notExpired_atExactTTL() {
        let entry = URLResolver.CacheEntry(
            resolvedUrl: "https://cdn.example.com/audio.mp3",
            resolvedAt: Date().addingTimeInterval(-7199),  // Just under 2h
            confirmed: true
        )
        XCTAssertFalse(entry.isExpired(ttl: 7200),
                       "Entry at TTL boundary should not be expired")
    }

    // MARK: - Failure is not cached

    private actor Attempts { private var count = 0; func next() -> Int { count += 1; return count } }

    func test_failedResolution_isRetriedOnTheNextCall() async {
        let attempts = Attempts()
        let resolver = URLResolver(resolve: { _, _ in
            if await attempts.next() == 1 { throw URLError(.timedOut) }
            return "https://cdn.example.com/final.mp3"
        })
        let first = await resolver.resolveUrl("https://track.example.com/ep.mp3", headers: nil)
        let second = await resolver.resolveUrl("https://track.example.com/ep.mp3", headers: nil)
        XCTAssertEqual(first, "https://track.example.com/ep.mp3", "a failure still falls back to the original URL")
        XCTAssertEqual(second, "https://cdn.example.com/final.mp3", "the failure must not be cached for the TTL")
    }

    func test_successfulResolution_isCachedForTheTTL() async {
        let attempts = Attempts()
        let resolver = URLResolver(resolve: { _, _ in
            _ = await attempts.next()
            return "https://cdn.example.com/final.mp3"
        })
        _ = await resolver.resolveUrl("https://track.example.com/ep.mp3", headers: nil)
        let second = await resolver.resolveUrl("https://track.example.com/ep.mp3", headers: nil)
        XCTAssertEqual(second, "https://cdn.example.com/final.mp3")
        let calls = await attempts.next() - 1
        XCTAssertEqual(calls, 1, "a success stays cached: the second call must not resolve again")
    }

    /// Playback resolves the P3-stripped URL, but stream recovery invalidates the episode's raw `audioUrl`. The
    /// invalidation must reach the stripped key too, or every recovery replays the cached (expired) CDN URL.
    func test_invalidatingTheUnstrippedURL_dropsTheStrippedEntry() async {
        let raw = "https://dts.podtrac.com/redirect.mp3/cdn.example.com/ep.mp3"
        let stripped = TrackingURLStripper.strip(raw).url
        XCTAssertNotEqual(stripped, raw, "precondition: the stripper must change this URL")
        let attempts = Attempts()
        let resolver = URLResolver(resolve: { _, _ in
            _ = await attempts.next()
            return "https://cdn.example.com/final.mp3?token=1"
        })
        _ = await resolver.resolveUrl(stripped, headers: nil)
        await resolver.invalidate(raw)
        _ = await resolver.resolveUrl(stripped, headers: nil)
        let calls = await attempts.next() - 1
        XCTAssertEqual(calls, 2, "invalidating the raw audioUrl must force a fresh resolve of its stripped form")
    }

    // MARK: - Reporting a failure

    /// `resolveUrlIfPossible` tells "the chain ends where it started" from "the chain is unknown". The Watch attaches a
    /// feed login only to a positively resolved chain. `resolveUrl`, which the
    /// iPhone uses, keeps falling back to the original URL.
    func test_resolveUrlIfPossible_reportsAFailureAsNil_table() async {
        let original = "https://track.example.com/ep.mp3"
        let final = "https://cdn.example.com/final.mp3"
        // name, URL, what the resolution answers (nil: it throws), expected from IfPossible, expected from resolveUrl
        let rows: [(String, String, String?, String?, String)] = [
            ("a redirect", original, final, final, final),
            ("no redirect: the chain ends where it started", original, original, original, original),
            ("a failure (a timeout)", original, nil, nil, original),
            ("a local path is never resolved", "/var/mobile/ep.mp3", final, nil, "/var/mobile/ep.mp3"),
        ]
        for (name, url, answer, expectedIfPossible, expectedResolve) in rows {
            let resolve: @Sendable (String, [String: String]?) async throws -> String = { _, _ in
                guard let answer else { throw URLError(.timedOut) }
                return answer
            }
            // A resolver each: a success is cached, so one call must not read the other's answer.
            let ifPossible = await URLResolver(resolve: resolve).resolveUrlIfPossible(url, headers: nil)
            let fallback = await URLResolver(resolve: resolve).resolveUrl(url, headers: nil)
            XCTAssertEqual(ifPossible, expectedIfPossible, name)
            XCTAssertEqual(fallback, expectedResolve, "\(name): resolveUrl's fallback is unchanged")
        }
    }

    func test_resolveUrlIfPossible_retriesAFailure_andAnswersACachedSuccess() async {
        let attempts = Attempts()
        let resolver = URLResolver(resolve: { _, _ in
            if await attempts.next() == 1 { throw URLError(.notConnectedToInternet) }
            return "https://cdn.example.com/final.mp3"
        })
        let url = "https://track.example.com/ep.mp3"
        let offline = await resolver.resolveUrlIfPossible(url, headers: nil)
        let online = await resolver.resolveUrlIfPossible(url, headers: nil)
        let cached = await resolver.resolveUrlIfPossible(url, headers: nil)
        XCTAssertNil(offline, "offline, the chain is unknown: not the original URL")
        XCTAssertEqual(online, "https://cdn.example.com/final.mp3")
        XCTAssertEqual(cached, "https://cdn.example.com/final.mp3")
        let calls = await attempts.next() - 1
        XCTAssertEqual(calls, 2, "the failure was not cached; the success was")
    }

    // MARK: - An HTTP error is not a resolution, through the real doResolve

    override func setUp() {
        super.setUp()
        ResolverStubProtocol.reset()
    }

    /// `session.data(for:)` doesn't throw on an HTTP error, so a HEAD answered 405, 429 or 503 came back as "resolved
    /// to itself", and the Watch attached the login to the raw enclosure URL. These run the real `doResolve` over a
    /// stubbed transport, never `resolveOverride`. `resolveUrl`, the iPhone's, keeps today's answer on every row.
    func test_anHTTPErrorIsNotAResolution_overTheRealTransport_table() async {
        // name, routes, requested URL, expected from resolveUrlIfPossible, expected from resolveUrl
        let rows: [(String, [String: ResolverStubProtocol.Answer], String, String?, String)] = [
            ("200, no redirect", ["https://r23-a.example.com/ep.mp3": .status(200)],
             "https://r23-a.example.com/ep.mp3", "https://r23-a.example.com/ep.mp3", "https://r23-a.example.com/ep.mp3"),
            ("302 → 200", ["https://r23-b.example.com/ep.mp3": .redirect("https://cdn.r23.example.net/b.mp3"),
                           "https://cdn.r23.example.net/b.mp3": .status(200)],
             "https://r23-b.example.com/ep.mp3", "https://cdn.r23.example.net/b.mp3", "https://cdn.r23.example.net/b.mp3"),
            ("503", ["https://r23-c.example.com/ep.mp3": .status(503)],
             "https://r23-c.example.com/ep.mp3", nil, "https://r23-c.example.com/ep.mp3"),
            ("405: the host refuses HEAD", ["https://r23-d.example.com/ep.mp3": .status(405)],
             "https://r23-d.example.com/ep.mp3", nil, "https://r23-d.example.com/ep.mp3"),
            ("302 → 503 at the CDN: resolveUrl keeps today's answer, the CDN URL",
             ["https://r23-e.example.com/ep.mp3": .redirect("https://cdn.r23.example.net/e.mp3"),
              "https://cdn.r23.example.net/e.mp3": .status(503)],
             "https://r23-e.example.com/ep.mp3", nil, "https://cdn.r23.example.net/e.mp3"),
            ("EDGE: not a URL at all (the unparsable fallback)", [:], "", nil, ""),
        ]
        for (name, routes, url, expectedIfPossible, expectedResolve) in rows {
            ResolverStubProtocol.route(routes)
            // A resolver each: every answer is cached, so one call must not read the other's.
            let ifPossible = await URLResolver(configuration: ResolverStubProtocol.configuration)
                .resolveUrlIfPossible(url, headers: nil)
            let fallback = await URLResolver(configuration: ResolverStubProtocol.configuration).resolveUrl(url, headers: nil)
            XCTAssertEqual(ifPossible, expectedIfPossible, name)
            XCTAssertEqual(fallback, expectedResolve, "\(name): resolveUrl's answer is today's")
        }
    }

    /// The iPhone's `resolveUrl` caches an HTTP-error answer exactly as today, so it makes no extra request. The Watch's
    /// `resolveUrlIfPossible` never takes that entry for an answer and asks again, so a transient 503 doesn't keep a
    /// protected stream from its login for the whole TTL.
    func test_afterAnHTTPError_resolveUrlKeepsTodaysCache_andIfPossibleAsksAgain() async {
        let url = "https://r23-f.example.com/ep.mp3"
        ResolverStubProtocol.route([url: .status(503)])
        let resolver = URLResolver(configuration: ResolverStubProtocol.configuration)

        let first = await resolver.resolveUrl(url, headers: nil)
        let second = await resolver.resolveUrl(url, headers: nil)
        XCTAssertEqual(first, url)
        XCTAssertEqual(second, url)
        XCTAssertEqual(ResolverStubProtocol.hits(url), 1, "resolveUrl caches the 503's answer, as today: no second HEAD")

        let unconfirmed = await resolver.resolveUrlIfPossible(url, headers: nil)
        XCTAssertNil(unconfirmed, "a cached 503 is not a resolution")
        XCTAssertEqual(ResolverStubProtocol.hits(url), 2, "IfPossible asks again past an unconfirmed entry")
        let third = await resolver.resolveUrl(url, headers: nil)
        XCTAssertEqual(third, url)
        XCTAssertEqual(ResolverStubProtocol.hits(url), 2, "resolveUrl still answers from the cache")

        ResolverStubProtocol.route([url: .status(200)])  // the host recovered
        let recovered = await resolver.resolveUrlIfPossible(url, headers: nil)
        let cached = await resolver.resolveUrlIfPossible(url, headers: nil)
        XCTAssertEqual(recovered, url, "a transient 503 doesn't stick for the TTL")
        XCTAssertEqual(cached, url)
        XCTAssertEqual(ResolverStubProtocol.hits(url), 3, "a confirmed answer is cached")
    }
}

/// A transport for `URLResolver`'s real `doResolve` and `EnclosureLoginProbe`: answers each URL with a status or a
/// 302, counts requests, and records each request it was given.
final class ResolverStubProtocol: URLProtocol {
    enum Answer: Sendable {
        case status(Int)
        case redirect(String)
        /// Sends the status line and headers, then never finishes the body: a server that ignores `Range`.
        case headersThenStall(Int)
        /// Never answers at all: no headers, no body, no error. The caller's own timeout is the only way out.
        case neverAnswers
    }

    private struct State: Sendable {
        var routes: [String: Answer] = [:]
        var hits: [String: Int] = [:]
        var recordedRequests: [URLRequest] = []
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    /// A fresh configuration each call, as `URLSessionConfiguration.ephemeral` is.
    static let configuration: @Sendable () -> URLSessionConfiguration = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResolverStubProtocol.self]
        return configuration
    }

    static func reset() { state.withLock { $0 = State() } }
    static func route(_ routes: [String: Answer]) { state.withLock { $0.routes.merge(routes) { _, new in new } } }
    static func hits(_ url: String) -> Int { state.withLock { $0.hits[url, default: 0] } }
    /// Every request the stub was asked to load since `reset()`, in order (a redirect's next hop is one too).
    /// The stub builds a redirect's next hop from the target URL and the method alone, so that hop carries none of the
    /// first request's headers: assert on headers only for a request the client itself sent, never for a hop.
    static var recordedRequests: [URLRequest] { state.withLock { $0.recordedRequests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let received = request
        let answer = Self.state.withLock { state -> Answer? in
            state.hits[url.absoluteString, default: 0] += 1
            state.recordedRequests.append(received)
            return state.routes[url.absoluteString]
        }
        switch answer {
        case .status(let code)?:
            if let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil) {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            client?.urlProtocolDidFinishLoading(self)
        case .headersThenStall(let code)?:
            // Content-Type and Content-Length, as a file server that ignores `Range` sends: without a Content-Type
            // the URL loading system sniffs the first bytes of the body, and holds the response back until they come.
            let fields = ["Content-Type": "audio/mpeg", "Content-Length": "1000000"]
            if let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: fields) {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
        case .neverAnswers?:
            break
        case .redirect(let target)?:
            guard let next = URL(string: target),
                  let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Location": target]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            var redirected = URLRequest(url: next)
            redirected.httpMethod = request.httpMethod
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            client?.urlProtocolDidFinishLoading(self)
        case nil:
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
        }
    }

    override func stopLoading() {}
}

import XCTest
@testable import YourPods

/// `RSSService`'s conditional-request layer — the three defects that made feed
/// refresh both slow and, in one case, silently wrong.
///
/// 1. **No request timeout.** `URLRequest(url:)` inherits `URLSession.shared`'s
///    60-second *idle* default. A feed host that trickles bytes holds a slot in
///    the refresh window for a minute; five of them across a 200-subscription
///    library is minutes of wall clock per sync.
/// 2. **The ETag was cached before the body was parsed.** A feed that answered
///    200 and then failed to parse still had its validator stored, so every
///    later fetch sent `If-None-Match`, took the 304 branch, and returned `nil`.
///    The feed stopped updating and nothing said so.
/// 3. **The cache was in-memory only.** It was empty on every cold launch, which
///    is exactly the state a `BGAppRefreshTask` runs in — so the one mechanism
///    that makes a refresh cheap never applied where it mattered most.
final class RSSConditionalRequestTests: XCTestCase {

    private static let feedURL = "https://example.com/conditional-feed.xml"

    private static let validFeed = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0"><channel><title>Stub Podcast</title>
    <item><title>Episode One</title><guid>stub-guid-1</guid></item>
    </channel></rss>
    """

    /// `FeedValidatorStore.shared` outlives an `XCTestCase`, so clearing the defaults
    /// key alone is not enough — the in-memory map would still decide what goes on the
    /// wire in the next test.
    override func setUp() async throws {
        try await super.setUp()
        RSSStubProtocol.reset()
        await FeedValidatorStore.shared.removeAll()
    }

    override func tearDown() async throws {
        RSSStubProtocol.reset()
        await FeedValidatorStore.shared.removeAll()
        try await super.tearDown()
    }

    private func makeService() -> RSSService {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RSSStubProtocol.self]
        return RSSService(session: URLSession(configuration: config))
    }

    // MARK: - 1. Request timeout

    /// Asserts a *range*, not the constant. Too high and a stalled host keeps its
    /// slot; too low and a slow-but-healthy feed is cut off mid-body and the
    /// podcast silently stops updating — the more damaging of the two failures,
    /// which is why the floor is asserted as well as the ceiling.
    func test_fetchFeed_setsABoundedRequestTimeout() async throws {
        RSSStubProtocol.body = Data(Self.validFeed.utf8)

        _ = try await makeService().fetchFeed(url: Self.feedURL)

        let observed = try XCTUnwrap(RSSStubProtocol.requests.first?.timeoutInterval,
                                     "the stub saw no request at all")
        XCTAssertLessThan(observed, 60.0,
                          "an RSS fetch must not inherit URLSession's 60s default — it holds a refresh slot")
        XCTAssertGreaterThanOrEqual(observed, 20.0,
                                    "too aggressive a timeout silently strands slow-but-healthy feeds")
    }

    // MARK: - 2. Validators are earned by a successful parse

    func test_fetchFeed_doesNotCacheValidators_whenTheBodyFailsToParse() async {
        RSSStubProtocol.body = Data("<<< this is not xml".utf8)
        RSSStubProtocol.headers = ["ETag": "\"v1\""]
        let service = makeService()

        do {
            _ = try await service.fetchFeed(url: Self.feedURL)
            XCTFail("a malformed body must throw")
        } catch {
            // expected
        }

        RSSStubProtocol.body = Data(Self.validFeed.utf8)
        _ = try? await service.fetchFeed(url: Self.feedURL)

        XCTAssertNil(
            RSSStubProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"),
            """
            The 200 that failed to parse cached its ETag, so the retry asked the server \
            to confirm content this app never actually read. The server answers 304, \
            fetchFeed returns nil, and the feed stops updating for the rest of the session.
            """
        )
    }

    func test_fetchFeed_dropsValidators_whenTheServerReturnsAnError() async {
        RSSStubProtocol.body = Data(Self.validFeed.utf8)
        RSSStubProtocol.headers = ["ETag": "\"v1\""]
        let service = makeService()
        _ = try? await service.fetchFeed(url: Self.feedURL)

        RSSStubProtocol.statusCode = 500
        _ = try? await service.fetchFeed(url: Self.feedURL)

        RSSStubProtocol.statusCode = 200
        _ = try? await service.fetchFeed(url: Self.feedURL)

        XCTAssertNil(
            RSSStubProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"),
            "a validator that has outlived an error response must not gate the recovery fetch"
        )
    }

    // MARK: - 3. Validators survive a cold launch

    /// The `BGAppRefreshTask` case. Two separate `RSSService` instances stand in for
    /// two app launches: an in-memory-only cache makes the second fetch unconditional,
    /// so the background refresh re-downloads every feed body in full.
    func test_fetchFeed_conditionalValidators_surviveANewServiceInstance() async throws {
        RSSStubProtocol.body = Data(Self.validFeed.utf8)
        RSSStubProtocol.headers = ["ETag": "\"v1\"", "Last-Modified": "Wed, 17 Sep 2026 10:00:00 GMT"]

        _ = try await makeService().fetchFeed(url: Self.feedURL)
        _ = try await makeService().fetchFeed(url: Self.feedURL)

        XCTAssertEqual(RSSStubProtocol.requests.count, 2, "precondition: two fetches reached the stub")
        XCTAssertEqual(RSSStubProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"), "\"v1\"",
                       "a cold launch must still be able to ask the server 'has this changed?'")
        XCTAssertEqual(RSSStubProtocol.requests.last?.value(forHTTPHeaderField: "If-Modified-Since"),
                       "Wed, 17 Sep 2026 10:00:00 GMT")
    }

    /// A 304 carries no body and no new validators. The stored pair has to survive it,
    /// or the feed alternates between a conditional and a full fetch forever.
    func test_fetchFeed_keepsValidators_acrossA304() async throws {
        RSSStubProtocol.body = Data(Self.validFeed.utf8)
        RSSStubProtocol.headers = ["ETag": "\"v1\""]
        let service = makeService()
        _ = try await service.fetchFeed(url: Self.feedURL)

        RSSStubProtocol.statusCode = 304
        RSSStubProtocol.headers = [:]
        RSSStubProtocol.body = Data()
        let unchanged = try await service.fetchFeed(url: Self.feedURL)
        XCTAssertNil(unchanged, "304 means 'unchanged' — the caller must see nil, not an empty feed")

        _ = try? await service.fetchFeed(url: Self.feedURL)
        XCTAssertEqual(RSSStubProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"), "\"v1\"",
                       "a 304 must not erase the validator that produced it")
    }

    // MARK: - 4. Validators can be revoked when the content never reached the store

    /// The other half of the persistence change, and the dangerous half. A feed body
    /// that was fetched and parsed but never committed — a cancelled background refresh,
    /// or a store that refused the write — has an ETag recorded for it all the same.
    /// Left standing it answers 304 from then on and those episodes are simply lost.
    func test_invalidateValidators_makesTheNextFetchUnconditional() async throws {
        RSSStubProtocol.body = Data(Self.validFeed.utf8)
        RSSStubProtocol.headers = ["ETag": "\"v1\""]
        let service = makeService()
        _ = try await service.fetchFeed(url: Self.feedURL)

        await service.invalidateValidators(for: [Self.feedURL])
        _ = try await service.fetchFeed(url: Self.feedURL)

        XCTAssertNil(RSSStubProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"),
                     "a revoked validator must not gate the re-fetch")
    }

    /// Revocation has to outlive the process too, or a cold launch resurrects a
    /// validator for content that was never saved.
    func test_invalidateValidators_survivesANewServiceInstance() async throws {
        RSSStubProtocol.body = Data(Self.validFeed.utf8)
        RSSStubProtocol.headers = ["ETag": "\"v1\""]
        _ = try await makeService().fetchFeed(url: Self.feedURL)

        await makeService().invalidateValidators(for: [Self.feedURL])
        _ = try await makeService().fetchFeed(url: Self.feedURL)

        XCTAssertNil(RSSStubProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"))
    }

    // MARK: - 5. One store, not one per instance

    /// There are three `RSSService`s in the app: the long-lived one `PodcastManager`
    /// holds, a fresh one per search preview, and `DeepLinkRouter`'s. Each used to load
    /// the whole blob once and write all of it back, so whichever persisted last
    /// silently replaced the others' entries.
    ///
    /// This asserts the dangerous direction. A revocation is the app saying "the body
    /// this validator describes never reached the store"; if a second instance's stale
    /// snapshot puts it back, that feed answers 304 from then on and its episodes are
    /// never persisted at all.
    func test_aSecondInstance_cannotResurrectARevokedValidator() async throws {
        RSSStubProtocol.body = Data(Self.validFeed.utf8)
        RSSStubProtocol.headers = ["ETag": "\"v1\""]

        // Both instances are alive and both have loaded the blob, exactly as in the app.
        let mainInstance = makeService()
        let previewInstance = makeService()
        _ = try await mainInstance.fetchFeed(url: Self.feedURL)
        _ = try await previewInstance.fetchFeed(url: "https://example.com/other-feed.xml")

        // The refresh that fetched this body was cancelled before it could be saved.
        await mainInstance.invalidateValidators(for: [Self.feedURL])

        // The preview instance now stores something of its own, which used to rewrite
        // the entire blob from its own stale copy — putting the revoked entry back.
        RSSStubProtocol.headers = ["ETag": "\"other-v1\""]
        _ = try await previewInstance.fetchFeed(url: "https://example.com/third-feed.xml")

        RSSStubProtocol.headers = ["ETag": "\"v1\""]
        _ = try await mainInstance.fetchFeed(url: Self.feedURL)

        XCTAssertNil(RSSStubProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"),
                     """
                     Another instance's stale snapshot resurrected a revoked validator. \
                     The feed now answers 304 forever and those episodes are never stored.
                     """)
    }

    // MARK: - 6. Validators are scoped to the credential that earned them

    /// A private feed subscribed under two profiles with two different credentials.
    /// Keyed by URL alone, the first profile's ETag gates the second profile's very
    /// first fetch: the server answers 304, `fetchFeed` returns nil, the caller reads
    /// that as "unchanged", and that profile's copy of the podcast never fills.
    func test_fetchFeed_doesNotReuseAValidatorEarnedByADifferentCredential() async throws {
        RSSStubProtocol.body = Data(Self.validFeed.utf8)
        RSSStubProtocol.headers = ["ETag": "\"v1\""]
        let service = makeService()

        _ = try await service.fetchFeed(url: Self.feedURL, authHeader: "Basic YWxpY2U6cHc=")
        _ = try await service.fetchFeed(url: Self.feedURL, authHeader: "Basic Ym9iOnB3")

        XCTAssertNil(RSSStubProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"),
                     "a validator earned under one credential must not gate a fetch made under another")
    }

    func test_fetchFeed_reusesTheValidator_forTheSameCredential() async throws {
        RSSStubProtocol.body = Data(Self.validFeed.utf8)
        RSSStubProtocol.headers = ["ETag": "\"v1\""]
        let service = makeService()

        _ = try await service.fetchFeed(url: Self.feedURL, authHeader: "Basic YWxpY2U6cHc=")
        _ = try await service.fetchFeed(url: Self.feedURL, authHeader: "Basic YWxpY2U6cHc=")

        XCTAssertEqual(RSSStubProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"), "\"v1\"",
                       "scoping must not disable conditional requests for the ordinary case")
    }

    /// The credential itself must never reach `UserDefaults` — the whole point of the
    /// fingerprint being a digest.
    func test_persistedValidators_doNotContainTheCredential() async throws {
        RSSStubProtocol.body = Data(Self.validFeed.utf8)
        RSSStubProtocol.headers = ["ETag": "\"v1\""]
        let secret = "Basic YWxpY2U6c3VwZXItc2VjcmV0"

        _ = try await makeService().fetchFeed(url: Self.feedURL, authHeader: secret)

        let blob = UserDefaults.standard.data(forKey: RSSService.validatorDefaultsKey) ?? Data()
        let text = String(decoding: blob, as: UTF8.self)
        XCTAssertFalse(text.contains(secret), "the Authorization header must never be persisted")
        XCTAssertFalse(text.contains("YWxpY2U6c3VwZXItc2VjcmV0"), "nor the encoded credential")
    }

    // MARK: - 7. Upgrade safety

    /// A blob written by a build that predates `storedAt` and `authFingerprint` must
    /// still decode. Synthesized `Codable` would throw on the missing keys, and every
    /// validator would be dropped on upgrade — the first refresh after it re-downloads
    /// the whole library.
    func test_validators_writtenByAnOlderBuild_stillDecode() async throws {
        let legacy = ["https://example.com/legacy.xml": ["etag": "\"legacy-v1\""]]
        UserDefaults.standard.set(try JSONSerialization.data(withJSONObject: legacy),
                                  forKey: RSSService.validatorDefaultsKey)

        RSSStubProtocol.body = Data(Self.validFeed.utf8)
        _ = try await makeService().fetchFeed(url: "https://example.com/legacy.xml")

        XCTAssertEqual(RSSStubProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match"),
                       "\"legacy-v1\"",
                       "an upgrade must not throw away validators it can still understand")
    }
}

// MARK: - Stub

/// Captures every `URLRequest` that reaches the transport, so the tests can assert
/// what was actually put on the wire rather than what the code intended to send.
final class RSSStubProtocol: URLProtocol {
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var headers: [String: String] = [:]
    nonisolated(unsafe) static var statusCode = 200
    nonisolated(unsafe) static var requests: [URLRequest] = []

    static func reset() {
        body = Data()
        headers = [:]
        statusCode = 200
        requests = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.append(request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: Self.statusCode, httpVersion: nil, headerFields: Self.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

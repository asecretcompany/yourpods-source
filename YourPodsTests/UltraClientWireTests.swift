import XCTest
@testable import YourPods

/// The Ultra client on the wire.
///
/// Every case drives the REAL `YourPodsProClient` over a stub `URLProtocol`, so the path, the method, the
/// body keys, the query encoding and the decoders are the production ones. Request bodies are compared with
/// the `canonical` object of the vendored fixtures (`ultra-unlock-request.json`, `ultra-follow-request.json`),
/// never with what the app meant to send: both sides were green on `POST /sync-conflicts/resolve` while the
/// server rejected every request. Fixtures are vendored from the server; a later server change is re-vendored.
@MainActor
final class UltraClientWireTests: XCTestCase {

    // MARK: - Mock URLProtocol
    //
    // The shape of `SyncConflictFetchWireTests.MockURLProtocol` (static reply, `canInit` always true),
    // extended with a status, headers and a transport error, and with request recording. The body drain is
    // shared with the wire-test stubs: URLSession hands a URLProtocol the body as
    // `httpBodyStream`, never as `httpBody`.

    private final class MockURLProtocol: URLProtocol {
        struct Recorded {
            let method: String
            let url: URL
            let headers: [String: String]
            let body: Data?
        }

        struct Reply {
            var status = 200
            var headers: [String: String] = [:]
            var body = Data()
            var transportError: URLError?
        }

        // Concurrency-safety: a test sets these before its call and reads them after it returns; the
        // URLProtocol loader thread touches them only in between, while the test is awaiting.
        nonisolated(unsafe) static var reply = Reply()
        // Concurrency-safety: as `reply`. Per-route replies, keyed "METHOD /path"; a route not listed gets `reply`.
        nonisolated(unsafe) static var repliesByRoute: [String: Reply] = [:]
        // Concurrency-safety: as `reply`.
        nonisolated(unsafe) static var recorded: [Recorded] = []

        static func reset() {
            reply = Reply()
            repliesByRoute = [:]
            recorded = []
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let method = request.httpMethod ?? ""
            let body = request.httpBody ?? request.httpBodyStream.map(Self.drain)
            Self.recorded.append(Recorded(method: method, url: url,
                                          headers: request.allHTTPHeaderFields ?? [:], body: body))
            let reply = Self.repliesByRoute["\(method) \(url.path)"] ?? Self.reply
            if let error = reply.transportError {
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
            guard let response = HTTPURLResponse(url: url, statusCode: reply.status,
                                                 httpVersion: nil, headerFields: reply.headers) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        private static func drain(_ stream: InputStream) -> Data {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                guard n > 0 else { break }
                data.append(buffer, count: n)
            }
            return data
        }
    }

    private var client: YourPodsProClient!

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: URLSession(configuration: config)
        )
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        client = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private static let feedUrl = "https://feeds.example.com/show.xml"

    private func respond(_ status: Int = 200, headers: [String: String] = [:], text: String = "{}") {
        MockURLProtocol.reply = .init(status: status, headers: headers, body: Data(text.utf8))
    }

    private func respond(_ status: Int = 200, headers: [String: String] = [:], body: Data) {
        MockURLProtocol.reply = .init(status: status, headers: headers, body: body)
    }

    /// The call's result, so a failure is an assertion with a message instead of an uncaught throw.
    private func outcome<T>(_ work: () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await work()) } catch { return .failure(error) }
    }

    /// The error `work` threw, or nil (after failing the test) when it returned a value.
    private func thrownError<T>(_ work: () async throws -> T,
                                file: StaticString = #filePath, line: UInt = #line) async -> Error? {
        switch await outcome(work) {
        case .success:
            XCTFail("expected a throw, got a value", file: file, line: line)
            return nil
        case .failure(let error):
            return error
        }
    }

    /// Names a thrown error's case, with the payload where a row needs it, so a table can compare cases.
    private func label(_ error: Error?) -> String {
        guard let error else { return "no error" }
        if let refusal = error as? UltraRefusal { return "UltraRefusal \(refusal.status) \(refusal.reason)" }
        guard let pro = error as? YourPodsProError else { return "other \(type(of: error))" }
        switch pro {
        case .subscriptionRequired: return "subscriptionRequired"
        case .ultraRequired: return "ultraRequired"
        case .ultraCreditsExhausted: return "ultraCreditsExhausted"
        case .connectionFailed: return "connectionFailed"
        default: return String(describing: pro)
        }
    }

    private func sentJSON(_ recorded: MockURLProtocol.Recorded,
                          file: StaticString = #filePath, line: UInt = #line) throws -> NSDictionary {
        let body = try XCTUnwrap(recorded.body, "the request carried no body", file: file, line: line)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? NSDictionary,
                             "the request body was not a JSON object", file: file, line: line)
    }

    private func queryItems(_ recorded: MockURLProtocol.Recorded) -> [URLQueryItem] {
        URLComponents(url: recorded.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    }

    // MARK: - Private and paid feeds never reach Ultra

    /// Every address the server's own rule calls private (`private-feed-cases.json`, `ultra.IsPrivateFeed`) is private to Ultra too,
    /// as a feed and as an episode's address. On top of that rule: a feed with a login and the paid-feed hosts. A public feed is not,
    /// a query string or a UUID path included (Omny, a Squarespace `?format=rss`): the server serves those.
    func test_ultraFeedPrivacy_coversTheServersRule_aLoginAndThePaidHosts() throws {
        let fixture = try ServerFixtures.object("private-feed-cases")
        let cases = try XCTUnwrap(fixture["cases"] as? [[String: Any]], "private-feed-cases.json has no `cases`")
        XCTAssertFalse(cases.isEmpty)
        for row in cases where row["private"] as? Bool == true {
            let url = try XCTUnwrap(row["url"] as? String)
            XCTAssertTrue(UltraFeedPrivacy.isPrivateFeed(url), "feed \(url): \(row["why"] ?? "")")
            XCTAssertTrue(UltraFeedPrivacy.isPrivateAddress(url), "episode address \(url): \(row["why"] ?? "")")
        }
        let feed = Self.feedUrl
        XCTAssertFalse(UltraFeedPrivacy.isPrivateFeed(feed))
        XCTAssertFalse(UltraFeedPrivacy.isPrivateFeed("https://www.example.com/podcast?format=rss"), "a public query string")
        XCTAssertFalse(UltraFeedPrivacy.isPrivateFeed(
            "https://www.omnycontent.com/d/playlist/e73c998e-6e60-432f-8610-ae210140c5b1/a91018a4-ea4f-4130-bf55-ae270180c327/44710ecc-10bb-48d1-93c7-ae270180c33e/podcast.rss"),
            "a public UUID path")
        XCTAssertTrue(UltraFeedPrivacy.isPrivateFeed(feed, requiresLogin: true), "a feed with a login")
        XCTAssertTrue(UltraFeedPrivacy.isPrivateFeed("https://www.patreon.com/rss/show"), "a paid-feed host")
        XCTAssertFalse(UltraFeedPrivacy.isPrivateAddress(nil))
        XCTAssertFalse(UltraFeedPrivacy.isPrivateAddress("https://cdn.example.com/episode.mp3"))
    }

    /// The client refuses a private feed or episode address with the server's own refusal (`private_feed`), before any request: the
    /// feed read, the episode read, the unlock and the follow. So no path, the outboxes included, sends one. Public ones still go.
    func test_aPrivateFeedOrEpisodeAddress_isRefusedOnTheDevice_beforeAnyRequest() async {
        let privateFeed = "https://user:pass@feeds.example.com/show.xml"
        let privateAudio = "https://cdn.example.com/episode.mp3?token=abc123secret"
        let rows: [(name: String, call: () async throws -> Void)] = [
            ("feed read", { _ = try await self.client.feedEpisodes(feedUrl: privateFeed) }),
            ("episode read, private feed", { _ = try await self.client.episode(feedUrl: privateFeed, guid: "g", enclosureUrl: nil) }),
            ("episode read, private audio", { _ = try await self.client.episode(feedUrl: Self.feedUrl, guid: "g", enclosureUrl: privateAudio) }),
            ("unlock, private feed", { _ = try await self.client.unlock(feedUrl: privateFeed, guid: "g", enclosureUrl: nil) }),
            ("unlock, private audio", { _ = try await self.client.unlock(feedUrl: Self.feedUrl, guid: "g", enclosureUrl: privateAudio) }),
            ("follow", { _ = try await self.client.follow(feedUrl: privateFeed) }),
        ]
        for row in rows {
            MockURLProtocol.reset()
            respond(text: "{}")
            let error = await thrownError(row.call)
            XCTAssertEqual(error as? UltraRefusal, UltraRefusal(status: 400, reason: "private_feed"), row.name)
            XCTAssertTrue(MockURLProtocol.recorded.isEmpty, "\(row.name): nothing was sent")
        }
        MockURLProtocol.reset()
        respond(text: "{}")
        _ = await outcome { try await self.client.unlock(feedUrl: Self.feedUrl, guid: "g", enclosureUrl: "https://cdn.example.com/episode.mp3") }
        XCTAssertEqual(MockURLProtocol.recorded.count, 1, "a public feed and audio address still go out")
    }

    /// The library Ultra reads (`UltraStore`'s `library`) leaves private and paid feeds out, so the store never asks about them.
    func test_theUltraLibrary_leavesPrivateFeedsOut() throws {
        let app = try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"),
                             encoding: .utf8)
        XCTAssertTrue(app.contains("UltraFeedPrivacy.isPrivateFeed(subscription.url, requiresLogin: subscription.requiresAuth)"))
    }

    // MARK: - ultraRequest: routing by status

    func test_ultraRequest_returnsTheDataAndTheResponse_forEvery2xx() async {
        for status in [200, 201, 202, 204, 299] {
            respond(status, headers: ["Retry-After": "15"], text: #"{"ok":true}"#)

            let result = await outcome {
                try await client.ultraRequest(method: "GET", path: "/api/yourpods/ultra/credits")
            }

            guard case .success(let (data, http)) = result else {
                XCTFail("status \(status): expected (Data, HTTPURLResponse), got \(result)")
                continue
            }
            XCTAssertEqual(http.statusCode, status)
            XCTAssertEqual(String(data: data, encoding: .utf8), #"{"ok":true}"#, "status \(status)")
            XCTAssertEqual(http.value(forHTTPHeaderField: "Retry-After"), "15",
                           "the caller reads Retry-After from the returned response")
        }
    }

    func test_ultraRequest_sendsTheMethod_theBody_theBearerToken_andTheUserAgent() async throws {
        let body = Data(#"{"feedUrl":"x"}"#.utf8)

        _ = await outcome { try await client.ultraRequest(method: "POST", path: "/api/yourpods/ultra/follows", body: body) }
        _ = await outcome { try await client.ultraRequest(method: "GET", path: "/api/yourpods/ultra/credits") }

        XCTAssertEqual(MockURLProtocol.recorded.count, 2)
        let post = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(post.method, "POST")
        XCTAssertEqual(post.url.absoluteString, "https://api.yourpods.app/api/yourpods/ultra/follows")
        XCTAssertEqual(post.body, body)
        XCTAssertEqual(post.headers["Authorization"], "Bearer stub-token")
        XCTAssertEqual(post.headers["Content-Type"], "application/json")
        XCTAssertFalse(post.headers["User-Agent"]?.isEmpty ?? true, "buildRequest applies the YourPods User-Agent")
        let get = try XCTUnwrap(MockURLProtocol.recorded.last)
        XCTAssertEqual(get.method, "GET")
        XCTAssertTrue(get.body?.isEmpty ?? true, "a GET carries no body")
    }

    /// 401, 429 and (next test) 402 always reach `validateResponse`, even when the body carries a `reason`:
    /// a rate limit or a lapsed session is never an Ultra refusal, and a 429 body is plain text. (Not on the two fetch-limited
    /// routes' 429, which `ultraRequest` throws itself: see the fetch-limited 429 tests below.)
    func test_ultraRequest_unauthorizedAndRateLimited_alwaysReachValidateResponse() async {
        let rows: [(status: Int, headers: [String: String], body: String, expected: String)] = [
            (401, [:], #"{"error":"unauthorized"}"#, "unauthorized"),
            (401, [:], #"{"error":"x","reason":"private_feed"}"#, "unauthorized"),
            (429, ["Retry-After": "60"], "Too Many Requests", "rateLimited(retryAfterSec: 60)"),
            (429, ["Retry-After": "60"], #"{"error":"slow down","reason":"follow_limit"}"#, "rateLimited(retryAfterSec: 60)"),
            // The arm's own default when the header is missing, today's behaviour on every Pro route.
            (429, [:], "Too Many Requests", "rateLimited(retryAfterSec: 10)"),
        ]
        for row in rows {
            respond(row.status, headers: row.headers, text: row.body)

            let error = await thrownError {
                try await client.ultraRequest(method: "GET", path: "/api/yourpods/ultra/credits")
            }

            XCTAssertEqual(label(error), row.expected, "status \(row.status), body \(row.body)")
        }
    }

    // MARK: - The two fetch-limited routes keep their 429 off the sync backoff

    // Concurrency-safety: the hook closure appends from the client's executor and the test reads after the awaited call has
    // returned; the lock guards both.
    private final class HookReports: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int] = []
        func add(_ seconds: Int) { lock.withLock { values.append(seconds) } }
        var all: [Int] { lock.withLock { values } }
    }

    /// Every `UltraAPI` route. The server's `ultraFetchLimit` guards `POST /ultra/episodes` and `PUT /ultra/follows` only.
    private enum RateLimitedRoute: CaseIterable {
        case unlock, follow, feedEpisodes, episode, requests, credits, follows, unfollow, clipPlayed, showcase

        var isFetchLimited: Bool { self == .unlock || self == .follow }
    }

    private func callRoute(_ route: RateLimitedRoute) async throws {
        let feed = Self.feedUrl
        switch route {
        case .unlock: _ = try await client.unlock(feedUrl: feed, guid: "ep-411", enclosureUrl: "https://cdn.example.com/411.mp3")
        case .follow: _ = try await client.follow(feedUrl: feed)
        case .feedEpisodes: _ = try await client.feedEpisodes(feedUrl: feed)
        case .episode: _ = try await client.episode(feedUrl: feed, guid: "ep-412", enclosureUrl: nil)
        case .requests: _ = try await client.requests(limit: 200)
        case .credits: _ = try await client.credits()
        case .follows: _ = try await client.follows()
        case .showcase: _ = try await client.showcase()
        case .unfollow: _ = try await client.unfollow(feedUrl: feed)
        case .clipPlayed:
            try await client.clipPlayed(clipId: "ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11", at: Date(timeIntervalSince1970: 1_791_241_262))
        }
    }

    func test_isUltraFetchLimited_isTrueOnlyForTheTwoRoutesTheServersFetchLimiterGuards() {
        let rows: [(method: String, path: String, limited: Bool)] = [
            ("POST", "/api/yourpods/ultra/episodes", true),
            ("POST", "/api/yourpods/ultra/episodes?x=1", true),
            ("PUT", "/api/yourpods/ultra/follows", true),
            ("PUT", "/api/yourpods/ultra/follows?feedUrl=https%3A%2F%2Ffeeds.example.com%2Fshow.xml", true),
            // The same paths with another method, and other routes: every one keeps today's behaviour.
            ("GET", "/api/yourpods/ultra/episodes?feedUrl=https%3A%2F%2Ffeeds.example.com%2Fshow.xml", false),
            ("GET", "/api/yourpods/ultra/episodes", false),
            ("PUT", "/api/yourpods/ultra/episodes", false),
            ("POST", "/api/yourpods/ultra/follows", false),
            ("DELETE", "/api/yourpods/ultra/follows?feedUrl=https%3A%2F%2Ffeeds.example.com%2Fshow.xml", false),
            ("GET", "/api/yourpods/ultra/follows", false),
            ("POST", "/api/yourpods/ultra/episodes/extra", false),
            ("POST", "/api/yourpods/ultra/episodesX", false),
            ("PUT", "/api/yourpods/ultra/followsX", false),
            ("PUT", "/api/yourpods/ultra/follows/extra", false),
            ("GET", "/api/yourpods/ultra/episode?feedUrl=x&guid=y", false),
            ("GET", "/api/yourpods/ultra/requests?limit=200", false),
            ("GET", "/api/yourpods/ultra/credits", false),
            ("POST", "/api/yourpods/ultra/clips/played", false),
            ("POST", "/api/yourpods/subscriptions/changes", false),
            ("PUT", "/api/yourpods/settings/profile", false),
            ("", "", false),
        ]
        for row in rows {
            XCTAssertEqual(YourPodsProClient.isUltraFetchLimited(method: row.method, path: row.path), row.limited,
                           "\(row.method) \(row.path)")
        }
    }

    func test_a429_reportsToTheSyncBackoff_exceptOnTheTwoFetchLimitedRoutes() async throws {
        for route in RateLimitedRoute.allCases {
            let reports = HookReports()
            client.rateLimitHook.set { reports.add($0) }
            MockURLProtocol.recorded = []
            respond(429, headers: ["Retry-After": "60"], text: "Too Many Requests")

            let error = await thrownError { try await callRoute(route) }

            XCTAssertEqual(error as? YourPodsProError, YourPodsProError.rateLimited(retryAfterSec: 60), "\(route): still a rate limit")
            XCTAssertEqual(reports.all, route.isFetchLimited ? [] : [60],
                           "\(route): only the fetch-limited routes keep their 429 off the app-wide sync backoff")
            let sent = try XCTUnwrap(MockURLProtocol.recorded.last, "\(route): a request was sent")
            XCTAssertEqual(YourPodsProClient.isUltraFetchLimited(method: sent.method, path: sent.url.path), route.isFetchLimited,
                           "\(route): isUltraFetchLimited agrees with the request the client really sent (\(sent.method) \(sent.url.path))")
        }
    }

    func test_aFetchLimitedRoute_429_throwsRateLimited_withTheRetryAfterOrTheDefaultOfTen() async {
        let waits: [(headers: [String: String], expected: Int)] = [
            (["Retry-After": "60"], 60),
            ([:], 10),
            (["Retry-After": "soon"], 10),
        ]
        for route in RateLimitedRoute.allCases where route.isFetchLimited {
            for wait in waits {
                let reports = HookReports()
                client.rateLimitHook.set { reports.add($0) }
                respond(429, headers: wait.headers, text: "Too Many Requests")

                let error = await thrownError { try await callRoute(route) }

                XCTAssertEqual(error as? YourPodsProError, YourPodsProError.rateLimited(retryAfterSec: wait.expected),
                               "\(route), \(wait.headers): same wait the other routes read")
                XCTAssertEqual(reports.all, [], "\(route), \(wait.headers): not reported to the sync backoff")
            }
        }
    }

    func test_ultraRequest_paymentRequired_isNeverAnUltraRefusal() async {
        let rows: [(body: String, expected: String)] = [
            (#"{"error":"credits exhausted","reason":"credits_exhausted","balance":12,"needed":66,"refillAt":"2026-11-01T09:00:00Z"}"#,
             "ultraCreditsExhausted"),
            // The allowance wins over any tier.
            (#"{"error":"x","reason":"credits_exhausted","requiredTier":"pro"}"#, "ultraCreditsExhausted"),
            (#"{"error":"ultra tier required","requiredTier":"ultra"}"#, "ultraRequired"),
            // A 402 whose reason is not the allowance is the ordinary Pro 402, never an `UltraRefusal`.
            (#"{"error":"x","reason":"private_feed"}"#, "subscriptionRequired"),
            ("not json", "subscriptionRequired"),
        ]
        for row in rows {
            respond(402, text: row.body)

            let error = await thrownError {
                try await client.ultraRequest(method: "POST", path: "/api/yourpods/ultra/episodes")
            }

            XCTAssertEqual(label(error), row.expected, "body \(row.body)")
        }
    }

    /// Every non-402 entry of `ultra-refusals.json` (422, 502, 404, 400, 403, 409) is an `UltraRefusal` carrying its
    /// own status and reason, on any route: only `UltraAPI.episode` turns `not_unlocked` into nil.
    func test_ultraRequest_throwsUltraRefusal_forEveryNon402FixtureEntry() async throws {
        let fixture = try UltraFixtures.object("ultra-refusals")
        let refusals = try XCTUnwrap(fixture["refusals"] as? [String: [String: Any]])
        XCTAssertGreaterThanOrEqual(refusals.count, 15, "the fixture lost entries")
        var replayed = 0
        for name in refusals.keys.sorted() {
            let entry = try XCTUnwrap(refusals[name])
            let status = try XCTUnwrap(entry["status"] as? Int, "\(name): no status")
            let body = try XCTUnwrap(entry["body"] as? [String: Any], "\(name): no body")
            guard status != 402 else { continue }
            XCTAssertEqual(body["reason"] as? String, name, "the fixture's key is the reason word")
            respond(status, body: try JSONSerialization.data(withJSONObject: body))

            let error = await thrownError {
                try await client.ultraRequest(method: "GET", path: "/api/yourpods/ultra/credits")
            }

            XCTAssertEqual(label(error), "UltraRefusal \(status) \(name)")
            replayed += 1
        }
        XCTAssertEqual(replayed, 13, "422 x7, 502, 404, 400 x2, 403 and 409 are the thirteen non-402 entries")
    }

    /// The refusal decode comes before `validateResponse` translates the status: a 502 with a reason is
    /// `feed_unreachable`, not `.serverError(502)`.
    func test_ultraRequest_throwsUltraRefusal_beforeTheStatusIsTranslated() async {
        let rows: [(status: Int, body: String, expected: String)] = [
            (400, #"{"error":"invalid feed url","reason":"invalid_feed_url"}"#, "UltraRefusal 400 invalid_feed_url"),
            (502, #"{"error":"the feed could not be read","reason":"feed_unreachable"}"#, "UltraRefusal 502 feed_unreachable"),
            (500, #"{"error":"x","reason":"transcription_failed"}"#, "UltraRefusal 500 transcription_failed"),
            (403, #"{"reason":"anything"}"#, "UltraRefusal 403 anything"),
        ]
        for row in rows {
            respond(row.status, text: row.body)

            let error = await thrownError {
                try await client.ultraRequest(method: "GET", path: "/api/yourpods/ultra/credits")
            }

            XCTAssertEqual(label(error), row.expected, "status \(row.status)")
        }
    }

    func test_ultraRequest_fallsBackToValidateResponse_whenThereIsNoUsableReason() async {
        let rows: [(status: Int, body: String, expected: String)] = [
            // The contract's one reason-less 400.
            (400, #"{"error":"invalid json"}"#, "httpError(400)"),
            (400, #"{"error":"x","reason":""}"#, "httpError(400)"),
            (400, #"{"error":"x","reason":7}"#, "httpError(400)"),
            (404, "", "httpError(404)"),
            (422, #"{"error":"x"}"#, "httpError(422)"),
            (403, "not json", "forbidden"),
            (409, "{}", "conflict"),
            (500, "<html>boom</html>", "serverError(500)"),
            (502, #"{"error":"bad gateway"}"#, "serverError(502)"),
        ]
        for row in rows {
            respond(row.status, text: row.body)

            let error = await thrownError {
                try await client.ultraRequest(method: "GET", path: "/api/yourpods/ultra/credits")
            }

            XCTAssertEqual(label(error), row.expected, "status \(row.status), body \(row.body)")
        }
    }

    func test_ultraRequest_translatesTransportFailures() async {
        let rows: [(code: URLError.Code, expected: String)] = [
            (.notConnectedToInternet, "connectionFailed"),
            (.timedOut, "connectionFailed"),
            (.cancelled, "requestCancelled"),
        ]
        for row in rows {
            MockURLProtocol.reply = .init(transportError: URLError(row.code))

            let error = await thrownError {
                try await client.ultraRequest(method: "GET", path: "/api/yourpods/ultra/credits")
            }

            XCTAssertEqual(label(error), row.expected, "URLError \(row.code.rawValue)")
        }
    }

    // MARK: - unlock

    func test_unlock_sendsTheFixtureCanonicalBody_withKeyOrderNormalised() async throws {
        let fixture = try UltraFixtures.object("ultra-unlock-request")
        let canonical = try XCTUnwrap(fixture["canonical"] as? [String: String])
        let feedUrl = try XCTUnwrap(canonical["feedUrl"])
        let guid = try XCTUnwrap(canonical["guid"])
        let enclosureUrl = try XCTUnwrap(canonical["enclosureUrl"])
        respond(body: try UltraFixtures.data("ultra-episode-processing-response"))

        let result = await outcome { try await client.unlock(feedUrl: feedUrl, guid: guid, enclosureUrl: enclosureUrl) }

        guard case .success(let answer) = result else { return XCTFail("unlock failed: \(result)") }
        XCTAssertEqual(MockURLProtocol.recorded.count, 1)
        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.url.path, "/api/yourpods/ultra/episodes")
        XCTAssertEqual(try sentJSON(sent), NSDictionary(dictionary: canonical),
                       "the body must equal the fixture's canonical object (camelCase; legacySnake is never sent)")
        XCTAssertEqual(answer.state.guid, "ep-411", "the processing fixture is the canned reply")
        XCTAssertEqual(answer.state.state, .processing)
        XCTAssertEqual(answer.state.stage, "transcribing")
    }

    func test_unlock_omitsAnAbsentOrEmptyGuid_andAnAbsentEnclosureUrl() async throws {
        let rows: [(guid: String?, enclosureUrl: String?, keys: [String])] = [
            ("ep-1", "https://cdn.example.com/1.mp3", ["enclosureUrl", "feedUrl", "guid"]),
            (nil, "https://cdn.example.com/1.mp3", ["enclosureUrl", "feedUrl"]),
            ("", "https://cdn.example.com/1.mp3", ["enclosureUrl", "feedUrl"]),
            ("ep-1", nil, ["feedUrl", "guid"]),
        ]
        for row in rows {
            MockURLProtocol.recorded = []
            respond(body: try UltraFixtures.data("ultra-episode-processing-response"))

            _ = await outcome { try await client.unlock(feedUrl: Self.feedUrl, guid: row.guid, enclosureUrl: row.enclosureUrl) }

            let sent = try XCTUnwrap(MockURLProtocol.recorded.first,
                                     "no request for guid \(String(describing: row.guid))")
            XCTAssertEqual((try sentJSON(sent).allKeys as? [String])?.sorted(), row.keys,
                           "guid \(String(describing: row.guid)), enclosure \(String(describing: row.enclosureUrl))")
        }
    }

    // MARK: - clipPlayed (topic form)

    /// A body of the fixture (`canonical` for a moment, `canonicalTopic` for a topic) and the `Date` its `clientUpdatedAt` stands for.
    private func clipPlayedFixture(_ key: String = "canonical") throws -> (canonical: [String: String], at: Date) {
        let fixture = try UltraFixtures.object("ultra-clip-played-request")
        let canonical = try XCTUnwrap(fixture[key] as? [String: String], "the fixture has no `\(key)`")
        let stamp = try XCTUnwrap(canonical["clientUpdatedAt"])
        let at = try XCTUnwrap(ISO8601DateFormatter().date(from: stamp), "the fixture's time must be RFC 3339")
        return (canonical, at)
    }

    func test_clipPlayed_sendsTheFixtureCanonicalBody_withKeyOrderNormalised() async throws {
        let (canonical, at) = try clipPlayedFixture()
        let momentId = try XCTUnwrap(canonical["momentId"])
        respond(204, text: "")

        let result = await outcome { try await client.clipPlayed(clipId: momentId, at: at) }

        if case .failure = result { XCTFail("a 204 is success: \(result)") }
        XCTAssertEqual(MockURLProtocol.recorded.count, 1)
        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.url.path, "/api/yourpods/ultra/clips/played")
        XCTAssertEqual(try sentJSON(sent), NSDictionary(dictionary: canonical),
                       "the body must equal the fixture's canonical object (camelCase; legacySnake is never sent)")
        XCTAssertEqual(sent.headers["Authorization"], "Bearer stub-token")
    }

    /// A topic's mark: `topicId` and no `momentId`, exactly the fixture's `canonicalTopic`.
    func test_clipPlayed_aTopicId_sendsTheFixtureCanonicalTopicBody_withKeyOrderNormalised() async throws {
        let (canonicalTopic, at) = try clipPlayedFixture("canonicalTopic")
        let topicId = try XCTUnwrap(canonicalTopic["topicId"])
        respond(204, text: "")

        let result = await outcome { try await client.clipPlayed(clipId: topicId, at: at) }

        if case .failure = result { XCTFail("a 204 is success: \(result)") }
        XCTAssertEqual(MockURLProtocol.recorded.count, 1)
        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(sent.method, "POST")
        XCTAssertEqual(sent.url.path, "/api/yourpods/ultra/clips/played")
        XCTAssertEqual(try sentJSON(sent), NSDictionary(dictionary: canonicalTopic),
                       "the body must equal the fixture's canonicalTopic object: topicId and the time, no momentId")
    }

    func test_clipPlayed_clientUpdatedAt_isTheTimeTheEndWasReached_inWholeSecondsUTC() async throws {
        let (canonical, at) = try clipPlayedFixture()
        let momentId = try XCTUnwrap(canonical["momentId"])
        for fraction in [0.0, 0.4, 0.999] {
            MockURLProtocol.recorded = []
            respond(204, text: "")

            _ = await outcome { try await client.clipPlayed(clipId: momentId, at: at.addingTimeInterval(fraction)) }

            let sent = try XCTUnwrap(MockURLProtocol.recorded.first, "fraction \(fraction)")
            XCTAssertEqual(try sentJSON(sent)["clientUpdatedAt"] as? String, canonical["clientUpdatedAt"],
                           "fraction \(fraction): RFC 3339 UTC with no fractional seconds, like the fixture")
        }
    }

    /// What `clipPlayed` throws is what the outbox classifies: a refusal with a reason word is an `UltraRefusal`,
    /// one without is `.httpError`, a 5xx is `.serverError`. A server older than topics
    /// answers a topic's mark `400 moment_required`.
    func test_clipPlayed_failures_arriveAsTheErrorsTheOutboxClassifies() async throws {
        let (canonical, at) = try clipPlayedFixture()
        let momentId = try XCTUnwrap(canonical["momentId"])
        let rows: [(status: Int, body: String, expected: String)] = [
            (400, #"{"error":"moment required","reason":"moment_required"}"#, "UltraRefusal 400 moment_required"),
            (404, #"{"error":"not found","reason":"not_found"}"#, "UltraRefusal 404 not_found"),
            (400, #"{"error":"moment_required"}"#, "httpError(400)"),
            (404, "404 page not found", "httpError(404)"),
            (402, "{}", "subscriptionRequired"),
            (503, "Service Unavailable", "serverError(503)"),
        ]
        for row in rows {
            respond(row.status, text: row.body)

            let error = await thrownError { try await client.clipPlayed(clipId: momentId, at: at) }

            XCTAssertEqual(label(error), row.expected, "status \(row.status), body \(row.body)")
        }
    }

    // MARK: - follow and unfollow

    func test_follow_sendsTheFixtureCanonicalBody_andDecodesTheFollow() async throws {
        let fixture = try UltraFixtures.object("ultra-follow-request")
        let canonical = try XCTUnwrap(fixture["canonical"] as? [String: String])
        let feedUrl = try XCTUnwrap(canonical["feedUrl"])
        respond(text: #"{"feedUrl":"https://feeds.example.com/show.xml","createdAt":"2026-10-01T17:40:00Z","pausedSince":null}"#)

        let result = await outcome { try await client.follow(feedUrl: feedUrl) }

        guard case .success(let follow) = result else { return XCTFail("follow failed: \(result)") }
        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(MockURLProtocol.recorded.count, 1)
        XCTAssertEqual(sent.method, "PUT")
        XCTAssertEqual(sent.url.path, "/api/yourpods/ultra/follows")
        XCTAssertEqual(try sentJSON(sent), NSDictionary(dictionary: canonical))
        XCTAssertEqual(follow.feedUrl, feedUrl)
        XCTAssertNotNil(follow.createdAt)
        XCTAssertNil(follow.pausedSince)
    }

    func test_unfollow_isADeleteWithTheFeedUrlInTheQuery_andNoBody_andReturnsRemoved() async throws {
        let feed = "https://a.example/f?x=1&y=2#f"
        for removed in [true, false] {
            MockURLProtocol.recorded = []
            respond(text: #"{"removed":\#(removed)}"#)

            let result = await outcome { try await client.unfollow(feedUrl: feed) }

            // `false` means there was nothing to remove: a value, not an error.
            guard case .success(let value) = result else { return XCTFail("unfollow failed: \(result)") }
            XCTAssertEqual(value, removed)
            let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
            XCTAssertEqual(sent.method, "DELETE")
            XCTAssertEqual(sent.url.path, "/api/yourpods/ultra/follows")
            XCTAssertEqual(queryItems(sent), [URLQueryItem(name: "feedUrl", value: feed)])
            XCTAssertTrue(sent.body?.isEmpty ?? true, "DELETE /ultra/follows has no body")
        }
    }

    // MARK: - episode

    func test_episode_sendsBothKeysInCamelCase_inOrder() async throws {
        respond(body: try UltraFixtures.data("ultra-episode-ready-response"))

        let result = await outcome {
            try await client.episode(feedUrl: Self.feedUrl, guid: "ep-412", enclosureUrl: "https://cdn.example.com/412.mp3")
        }

        guard case .success(let answer?) = result else { return XCTFail("episode failed: \(result)") }
        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(sent.method, "GET")
        XCTAssertEqual(sent.url.path, "/api/yourpods/ultra/episode")
        XCTAssertEqual(queryItems(sent), [
            URLQueryItem(name: "feedUrl", value: Self.feedUrl),
            URLQueryItem(name: "guid", value: "ep-412"),
            URLQueryItem(name: "enclosureUrl", value: "https://cdn.example.com/412.mp3"),
        ])
        XCTAssertEqual(answer.state.state, .ready)
        XCTAssertEqual(answer.state.generation, 1)
        XCTAssertEqual(answer.state.moments?.count, 3)
    }

    func test_episode_omitsAnAbsentOrEmptyGuid_andAnAbsentEnclosureUrl() async throws {
        let rows: [(guid: String?, enclosureUrl: String?, names: [String])] = [
            ("ep-1", "https://cdn.example.com/1.mp3", ["feedUrl", "guid", "enclosureUrl"]),
            (nil, "https://cdn.example.com/1.mp3", ["feedUrl", "enclosureUrl"]),
            ("", "https://cdn.example.com/1.mp3", ["feedUrl", "enclosureUrl"]),
            ("ep-1", nil, ["feedUrl", "guid"]),
            (nil, nil, ["feedUrl"]),
        ]
        for row in rows {
            MockURLProtocol.recorded = []
            respond(body: try UltraFixtures.data("ultra-episode-ready-response"))

            _ = await outcome { try await client.episode(feedUrl: Self.feedUrl, guid: row.guid, enclosureUrl: row.enclosureUrl) }

            let sent = try XCTUnwrap(MockURLProtocol.recorded.first,
                                     "no request for guid \(String(describing: row.guid))")
            XCTAssertEqual(queryItems(sent).map(\.name), row.names,
                           "guid \(String(describing: row.guid)), enclosure \(String(describing: row.enclosureUrl))")
        }
    }

    func test_episode_returnsNil_onTheFixture404NotUnlocked() async throws {
        let fixture = try UltraFixtures.object("ultra-refusals")
        let refusals = try XCTUnwrap(fixture["refusals"] as? [String: [String: Any]])
        let entry = try XCTUnwrap(refusals["not_unlocked"])
        let status = try XCTUnwrap(entry["status"] as? Int)
        let body = try XCTUnwrap(entry["body"] as? [String: Any])
        XCTAssertEqual(status, 404)
        respond(status, body: try JSONSerialization.data(withJSONObject: body))

        let result = await outcome { try await client.episode(feedUrl: Self.feedUrl, guid: "ep-1", enclosureUrl: nil) }

        guard case .success(let answer) = result else { return XCTFail("episode must return nil, got \(result)") }
        XCTAssertNil(answer)
    }

    func test_episode_propagatesEveryOtherRefusal() async {
        let rows: [(status: Int, body: String, expected: String)] = [
            (404, #"{"error":"x","reason":"other"}"#, "UltraRefusal 404 other"),
            (422, #"{"error":"this episode cannot be processed","reason":"no_guid"}"#, "UltraRefusal 422 no_guid"),
            (502, #"{"error":"x","reason":"feed_unreachable"}"#, "UltraRefusal 502 feed_unreachable"),
            // A 404 with no reason is not `not_unlocked`: it stays the ordinary error.
            (404, #"{"error":"not found"}"#, "httpError(404)"),
        ]
        for row in rows {
            respond(row.status, text: row.body)

            let error = await thrownError {
                try await client.episode(feedUrl: Self.feedUrl, guid: "ep-1", enclosureUrl: nil)
            }

            XCTAssertEqual(label(error), row.expected, "status \(row.status), body \(row.body)")
        }
    }

    // MARK: - Query encoding

    /// `https://a.example/f?x=1&y=2#f` carries `?`, `&`, `=` and `#`: through `encodedQueryValue(_:)` it is
    /// ONE `feedUrl` item on every route that puts a feed in the query.
    func test_feedUrlWithQueryAndFragment_arrivesAsOneQueryItem_onEveryRoute() async throws {
        let feed = "https://a.example/f?x=1&y=2#f"
        let expectedQuery = "feedUrl=https%3A%2F%2Fa.example%2Ff%3Fx%3D1%26y%3D2%23f"

        _ = await outcome { try await client.feedEpisodes(feedUrl: feed) }
        _ = await outcome { try await client.episode(feedUrl: feed, guid: nil, enclosureUrl: nil) }
        _ = await outcome { try await client.unfollow(feedUrl: feed) }

        XCTAssertEqual(MockURLProtocol.recorded.count, 3)
        for sent in MockURLProtocol.recorded {
            XCTAssertEqual(URLComponents(url: sent.url, resolvingAgainstBaseURL: false)?.percentEncodedQuery,
                           expectedQuery, "\(sent.method) \(sent.url.path)")
            XCTAssertEqual(queryItems(sent), [URLQueryItem(name: "feedUrl", value: feed)])
        }
    }

    func test_episode_percentEncodesAGuidAndAnEnclosureUrl_asOneItemEach() async throws {
        let guid = "ep 1/+&?#=é"
        let enclosure = "https://cdn.example.com/a.mp3?id=a+b&x=1#t"   // not a credential parameter: a private one never leaves

        _ = await outcome { try await client.episode(feedUrl: Self.feedUrl, guid: guid, enclosureUrl: enclosure) }

        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(queryItems(sent).map(\.name), ["feedUrl", "guid", "enclosureUrl"])
        XCTAssertEqual(queryItems(sent).map(\.value), [Self.feedUrl, guid, enclosure])
        let raw = URLComponents(url: sent.url, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? ""
        XCTAssertTrue(raw.contains("guid=ep%201%2F%2B%26%3F%23%3D%C3%A9&"), raw)
        XCTAssertTrue(raw.hasSuffix("enclosureUrl=https%3A%2F%2Fcdn.example.com%2Fa.mp3%3Fid%3Da%2Bb%26x%3D1%23t"), raw)
    }

    // MARK: - Reads

    func test_feedEpisodes_decodesTheFixture() async throws {
        respond(body: try UltraFixtures.data("ultra-episodes-response"))

        let result = await outcome { try await client.feedEpisodes(feedUrl: Self.feedUrl) }

        guard case .success(let feed) = result else { return XCTFail("feedEpisodes failed: \(result)") }
        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(sent.method, "GET")
        XCTAssertEqual(sent.url.path, "/api/yourpods/ultra/episodes")
        XCTAssertTrue(feed.following)
        XCTAssertEqual(feed.episodes.map(\.state), [.ready, .processing, .available, .failed, .unavailable])
        XCTAssertEqual(feed.feed, UltraFeedInfo(supported: true, reason: nil), "an absent `feed` means supported")
    }

    func test_requests_sendsTheLimit_andDecodesTheFixture() async throws {
        respond(body: try UltraFixtures.data("ultra-requests-response"))

        let result = await outcome { try await client.requests(limit: 200) }

        guard case .success(let answer) = result else { return XCTFail("requests failed: \(result)") }
        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(sent.method, "GET")
        XCTAssertEqual(sent.url.path, "/api/yourpods/ultra/requests")
        XCTAssertEqual(queryItems(sent), [URLQueryItem(name: "limit", value: "200")])
        XCTAssertEqual(answer.requests.map(\.state), [.processing, .ready, .ready, .failed])
        XCTAssertEqual(answer.timestamp, UltraTime.parse("2026-10-01T18:05:00Z"))
        XCTAssertNil(answer.retryAfterSec, "no Retry-After header, no pace")
    }

    func test_credits_decodesTheFixture() async throws {
        respond(body: try UltraFixtures.data("ultra-credits-response"))

        let result = await outcome { try await client.credits() }

        guard case .success(let credits) = result else { return XCTFail("credits failed: \(result)") }
        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(sent.method, "GET")
        XCTAssertEqual(sent.url.path, "/api/yourpods/ultra/credits")
        XCTAssertNil(sent.url.query)
        XCTAssertEqual(credits.balance, 1934)
        XCTAssertEqual(credits.creditsPerMinute, 1.1)
        XCTAssertEqual(credits.minCharge, 0)
        XCTAssertEqual(credits.defaultEstimateMin, 60)
    }

    func test_follows_decodesTheFixture() async throws {
        respond(body: try UltraFixtures.data("ultra-follows-response"))

        let result = await outcome { try await client.follows() }

        guard case .success(let follows) = result else { return XCTFail("follows failed: \(result)") }
        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(sent.method, "GET")
        XCTAssertEqual(sent.url.path, "/api/yourpods/ultra/follows")
        XCTAssertEqual(follows.map(\.feedUrl), ["https://feeds.example.com/show.xml", "https://feeds.example.com/other.xml"])
        XCTAssertNil(follows.first?.pausedSince)
        XCTAssertNotNil(follows.last?.pausedSince)
    }

    /// An element that does not decode is dropped, never the list. A missing `feedUrl`, a
    /// number and a string are all undecodable follows; the one after them must still arrive.
    /// (`UltraFollowsAnswer` does the work; this pins that `follows()` decodes through it.)
    func test_follows_dropsAnUndecodableElement_notTheList() async {
        respond(text: """
        {"follows":[{"feedUrl":"https://a.example/f"},{"nope":1},5,"text",{"feedUrl":"https://b.example/f"}]}
        """)

        let result = await outcome { try await client.follows() }

        guard case .success(let follows) = result else { return XCTFail("follows failed: \(result)") }
        XCTAssertEqual(follows.map(\.feedUrl), ["https://a.example/f", "https://b.example/f"])
    }

    func test_EDGE_follows_aBodyWithoutAUsableList_readsAsNone() async {
        for body in ["{}", #"{"follows":null}"#, #"{"follows":{}}"#] {
            respond(text: body)

            let result = await outcome { try await client.follows() }

            guard case .success(let follows) = result else {
                XCTFail("\(body) must read as no follows: \(result)")
                continue
            }
            XCTAssertEqual(follows, [], body)
        }
    }

    func test_showcase_isAGetOfTheShowcaseRoute_andDecodesTheFixture() async throws {
        respond(body: try UltraFixtures.data("ultra-showcase-response"))
        let result = await outcome { try await client.showcase() }
        guard case .success(let feeds) = result else { return XCTFail("showcase failed: \(result)") }
        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(sent.method, "GET")
        XCTAssertEqual(sent.url.path, "/api/yourpods/ultra/showcase")
        XCTAssertNil(sent.url.query)
        XCTAssertEqual(feeds.map(\.title), ["Showcase Show"])
    }

    // MARK: - Retry-After

    private enum PacedRoute: CaseIterable {
        case unlock, episode, requests

        var fixture: String {
            switch self {
            case .unlock: "ultra-episode-processing-response"
            case .episode: "ultra-episode-ready-response"
            case .requests: "ultra-requests-response"
            }
        }
    }

    private func retryAfterSec(on route: PacedRoute) async throws -> Int? {
        switch route {
        case .unlock:
            return try await client.unlock(feedUrl: Self.feedUrl, guid: "ep-411", enclosureUrl: nil).retryAfterSec
        case .episode:
            return try await client.episode(feedUrl: Self.feedUrl, guid: "ep-412", enclosureUrl: nil)?.retryAfterSec
        case .requests:
            return try await client.requests(limit: 200).retryAfterSec
        }
    }

    /// The header is read on the three routes that send it, as whole seconds: digits only.
    /// Absent, empty, signed, fractional, an HTTP date or too large for an `Int` all read as no pace.
    func test_retryAfter_isWholeSeconds_onUnlockEpisodeAndRequests() async throws {
        let rows: [(header: String?, expected: Int?)] = [
            ("15", 15),
            (" 15 ", 15),
            ("0", 0),
            (nil, nil),
            ("", nil),
            ("15.5", nil),
            ("-5", nil),
            ("Wed, 21 Oct 2026 07:28:00 GMT", nil),
            ("99999999999999999999", nil),
        ]
        for route in PacedRoute.allCases {
            for row in rows {
                respond(headers: row.header.map { ["Retry-After": $0] } ?? [:],
                        body: try UltraFixtures.data(route.fixture))

                let result = await outcome { try await retryAfterSec(on: route) }

                guard case .success(let value) = result else {
                    XCTFail("\(route) with Retry-After \(String(describing: row.header)) failed: \(result)")
                    continue
                }
                XCTAssertEqual(value, row.expected, "\(route) with Retry-After \(String(describing: row.header))")
            }
        }
    }

    // MARK: - The protocol witness

    /// A witness whose labels differ from its requirement is a silent no-op when the protocol has a default
    /// implementation (memory: protocol witness signatures must match). So every method is called through
    /// `any UltraAPI`, and the METHOD and path of each request is asserted: POST and GET share a path.
    func test_everyUltraAPIMethod_isReachedThroughTheProtocol_atItsMethodAndPath() async throws {
        MockURLProtocol.repliesByRoute = [
            "POST /api/yourpods/ultra/episodes": .init(body: try UltraFixtures.data("ultra-episode-processing-response")),
            "GET /api/yourpods/ultra/episodes": .init(body: try UltraFixtures.data("ultra-episodes-response")),
            "GET /api/yourpods/ultra/episode": .init(body: try UltraFixtures.data("ultra-episode-ready-response")),
            "GET /api/yourpods/ultra/requests": .init(body: try UltraFixtures.data("ultra-requests-response")),
            "GET /api/yourpods/ultra/credits": .init(body: try UltraFixtures.data("ultra-credits-response")),
            "GET /api/yourpods/ultra/follows": .init(body: try UltraFixtures.data("ultra-follows-response")),
            "PUT /api/yourpods/ultra/follows": .init(body: Data(#"{"feedUrl":"https://feeds.example.com/show.xml"}"#.utf8)),
            "DELETE /api/yourpods/ultra/follows": .init(body: Data(#"{"removed":true}"#.utf8)),
            "POST /api/yourpods/ultra/clips/played": .init(status: 204),
            "GET /api/yourpods/ultra/showcase": .init(body: try UltraFixtures.data("ultra-showcase-response")),
        ]
        let api: any UltraAPI = client
        let feed = Self.feedUrl

        let failures = [
            await failure("unlock") { _ = try await api.unlock(feedUrl: feed, guid: "ep-411", enclosureUrl: "https://cdn.example.com/411.mp3") },
            await failure("feedEpisodes") { _ = try await api.feedEpisodes(feedUrl: feed) },
            await failure("episode") { _ = try await api.episode(feedUrl: feed, guid: "ep-412", enclosureUrl: nil) },
            await failure("requests") { _ = try await api.requests(limit: 200) },
            await failure("credits") { _ = try await api.credits() },
            await failure("follows") { _ = try await api.follows() },
            await failure("follow") { _ = try await api.follow(feedUrl: feed) },
            await failure("unfollow") { _ = try await api.unfollow(feedUrl: feed) },
            await failure("clipPlayed") { try await api.clipPlayed(clipId: "ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11", at: Date(timeIntervalSince1970: 1_791_241_262)) },
            await failure("showcase") { _ = try await api.showcase() },
        ].compactMap { $0 }

        XCTAssertEqual(failures, [])
        XCTAssertEqual(MockURLProtocol.recorded.map { "\($0.method) \($0.url.path)" }, [
            "POST /api/yourpods/ultra/episodes",
            "GET /api/yourpods/ultra/episodes",
            "GET /api/yourpods/ultra/episode",
            "GET /api/yourpods/ultra/requests",
            "GET /api/yourpods/ultra/credits",
            "GET /api/yourpods/ultra/follows",
            "PUT /api/yourpods/ultra/follows",
            "DELETE /api/yourpods/ultra/follows",
            "POST /api/yourpods/ultra/clips/played",
            "GET /api/yourpods/ultra/showcase",
        ])
    }

    /// A one-line failure description, or nil when `work` returned.
    private func failure(_ name: String, _ work: () async throws -> Void) async -> String? {
        do { try await work(); return nil } catch { return "\(name): \(label(error))" }
    }

    // MARK: - Ratings

    private static let tapped = Date(timeIntervalSince1970: 1_793_902_800)   // 2026-11-05T18:20:00Z, the fixture's clientUpdatedAt

    private func ratingVote(_ target: UltraVoteTarget, _ rating: UltraRating?, comment: String? = nil, locale: String = "",
                            shown: String? = nil, at: Date = UltraClientWireTests.tapped) -> UltraVote {
        UltraVote(target: target, rating: rating, comment: comment, locale: locale, shownLanguage: shown, updatedAt: at)
    }

    /// The sent body as `ServerFixtures.assertMatchesCanonical` takes it, through the file's own `sentJSON`.
    private func sentObject(_ recorded: MockURLProtocol.Recorded) throws -> [String: Any] {
        try XCTUnwrap(try sentJSON(recorded) as? [String: Any], "the body is not a JSON object with string keys")
    }

    /// The REAL client's encoder against the server's hand-written bodies.
    func test_submitVote_aVote_sendsTheFixturesCanonicalBody_andReadsTheVoteNowStored() async throws {
        let fixture = try UltraFixtures.object("ultra-feedback-request")
        let canonical = try XCTUnwrap(fixture["canonical"] as? [String: Any])
        let canonicalAudio = try XCTUnwrap(fixture["canonicalAudio"] as? [String: Any])
        let byGuid = UltraVoteTarget(feedUrl: Self.feedUrl, guid: "ep-412", enclosureUrl: nil, generation: 1, kind: .moments)
        let both = UltraVoteTarget(feedUrl: Self.feedUrl, guid: "ep-412", enclosureUrl: "https://cdn.example.com/412.mp3", generation: 1, kind: .moments)
        let byAudio = UltraVoteTarget(feedUrl: Self.feedUrl, guid: nil, enclosureUrl: "https://cdn.example.com/412.mp3", generation: 1, kind: .summary)
        let reason = "The quote was cut off in the middle of a sentence."
        let rows: [(name: String, vote: UltraVote, expected: [String: Any])] = [
            ("by guid, a reason, both languages", ratingVote(byGuid, .down, comment: reason, locale: "de-DE", shown: "de"), canonical),
            ("a target holding both addresses sends the guid alone", ratingVote(both, .down, comment: reason, locale: "de-DE", shown: "de"), canonical),
            ("by audio, no reason, no language", ratingVote(byAudio, .up), canonicalAudio),
            ("a fraction of a second is cut, never rounded", ratingVote(byAudio, .up, at: Self.tapped.addingTimeInterval(0.999)), canonicalAudio),
        ]
        for row in rows {
            MockURLProtocol.recorded = []
            respond(body: try UltraFixtures.data("ultra-feedback-response"))

            let result = await outcome { try await client.submitVote(row.vote) }

            let sent = try XCTUnwrap(MockURLProtocol.recorded.first, row.name)
            XCTAssertEqual(MockURLProtocol.recorded.count, 1, row.name)
            XCTAssertEqual(sent.method, "POST", row.name)
            XCTAssertEqual(sent.url.path, "/api/yourpods/ultra/feedback", row.name)
            XCTAssertNil(sent.url.query, "\(row.name): a POST carries everything in its body")
            ServerFixtures.assertMatchesCanonical(try sentObject(sent), row.expected)
            XCTAssertEqual(sent.headers["Authorization"], "Bearer stub-token", row.name)
            XCTAssertEqual(try result.get(), UltraFeedbackVote(kind: .moments, rating: .down, comment: reason, clientUpdatedAt: Self.tapped),
                           "\(row.name): the answer is the vote now stored")
        }
    }

    /// A clear is a DELETE with no body; its keys ride the query, camelCase and bare (`kind`, never `target[kind]`), each value through the
    /// unreserved-set encoder so `+`, `&` and `:` survive.
    func test_submitVote_aClear_isADeleteWithTheContractsQueryKeys_eachValuePercentEncoded() async throws {
        let cleared = Date(timeIntervalSince1970: 1_793_902_860)   // 18:21:00Z
        let rows: [(name: String, target: UltraVoteTarget, items: [String: String], raw: [String])] = [
            ("by guid", UltraVoteTarget(feedUrl: "https://feeds.example.com/show.xml?a=1&b=2", guid: "ep+412&x=1", enclosureUrl: nil, generation: 3, kind: .summary),
             ["feedUrl": "https://feeds.example.com/show.xml?a=1&b=2", "guid": "ep+412&x=1", "generation": "3", "kind": "summary",
              "clientUpdatedAt": "2026-11-05T18:21:00Z"],
             ["guid=ep%2B412%26x%3D1", "feedUrl=https%3A%2F%2Ffeeds.example.com%2Fshow.xml%3Fa%3D1%26b%3D2", "clientUpdatedAt=2026-11-05T18%3A21%3A00Z"]),
            ("by audio", UltraVoteTarget(feedUrl: Self.feedUrl, guid: nil, enclosureUrl: "https://cdn.example.com/412.mp3?t=a+b", generation: 1, kind: .transcript),
             ["feedUrl": Self.feedUrl, "enclosureUrl": "https://cdn.example.com/412.mp3?t=a+b", "generation": "1", "kind": "transcript",
              "clientUpdatedAt": "2026-11-05T18:21:00Z"],
             ["enclosureUrl=https%3A%2F%2Fcdn.example.com%2F412.mp3%3Ft%3Da%2Bb"]),
        ]
        for row in rows {
            MockURLProtocol.recorded = []
            respond(body: try UltraFixtures.data("ultra-feedback-cleared-response"))

            let result = await outcome { try await client.submitVote(ratingVote(row.target, nil, comment: "ignored", locale: "de", shown: "fr", at: cleared)) }

            let sent = try XCTUnwrap(MockURLProtocol.recorded.first, row.name)
            XCTAssertEqual(sent.method, "DELETE", row.name)
            XCTAssertEqual(sent.url.path, "/api/yourpods/ultra/feedback", row.name)
            XCTAssertTrue(sent.body?.isEmpty ?? true, "\(row.name): a DELETE has no body")
            let items = queryItems(sent)
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") }), row.items,
                           "\(row.name): exactly these keys; rating, comment, locale and shownLanguage are not read from a DELETE")
            let query = sent.url.query(percentEncoded: true) ?? ""
            for piece in row.raw { XCTAssertTrue(query.contains(piece), "\(row.name): \(piece) in \(query)") }
            XCTAssertEqual(try result.get(), UltraFeedbackVote(kind: .summary, rating: nil, comment: nil, clientUpdatedAt: cleared))
        }
    }

    /// Each of these would be `400 feedback_invalid` and cost the vote (up to 35 bytes, no U+0000), so it is left out instead.
    func test_submitVote_leavesOutWhatTheServerWouldRefuse_table() async throws {
        let target = UltraVoteTarget(feedUrl: Self.feedUrl, guid: "ep-412", enclosureUrl: nil, generation: 1, kind: .summary)
        let rows: [(locale: String, shown: String?, comment: String?, sentLocale: String?, sentShown: String?, sentComment: String?)] = [
            ("", nil, nil, nil, nil, nil),
            ("de", "", nil, "de", nil, nil),
            (String(repeating: "a", count: 35), "zh-Hant-TW", nil, String(repeating: "a", count: 35), "zh-Hant-TW", nil),
            (String(repeating: "a", count: 36), "fr", nil, nil, "fr", nil),
            (String(repeating: "ä", count: 18), nil, nil, nil, nil, nil),        // 36 bytes
            ("de\u{0}", "f\u{0}r", "a\u{0}b", nil, nil, "ab"),
        ]
        for row in rows {
            MockURLProtocol.recorded = []
            respond(body: try UltraFixtures.data("ultra-feedback-response"))
            _ = await outcome { try await client.submitVote(ratingVote(target, .up, comment: row.comment, locale: row.locale, shown: row.shown)) }
            let body = try sentObject(try XCTUnwrap(MockURLProtocol.recorded.first))
            XCTAssertEqual(body["locale"] as? String, row.sentLocale, "locale \(row.locale.debugDescription)")
            XCTAssertEqual(body["shownLanguage"] as? String, row.sentShown, "shown \(String(describing: row.shown))")
            XCTAssertEqual(body["comment"] as? String, row.sentComment, "comment \(String(describing: row.comment))")
        }
    }

    /// The four ratings refusals reach the drain as `UltraRefusal`s with their status and reason word, and the server-wide 429 as
    /// `.rateLimited` with its wait.
    func test_submitVote_theFourRatingsRefusals_areUltraRefusals_andA429KeepsItsWait() async throws {
        let refusals = try XCTUnwrap(UltraFixtures.object("ultra-refusals")["refusals"] as? [String: [String: Any]])
        let target = UltraVoteTarget(feedUrl: Self.feedUrl, guid: "ep-412", enclosureUrl: nil, generation: 1, kind: .summary)
        for name in ["feedback_invalid", "comment_too_long", "ratings_closed", "stale_generation"] {
            let entry = try XCTUnwrap(refusals[name], name)
            let status = try XCTUnwrap(entry["status"] as? Int)
            respond(status, body: try JSONSerialization.data(withJSONObject: try XCTUnwrap(entry["body"])))
            let thrown = await thrownError { try await client.submitVote(ratingVote(target, .down)) }
            XCTAssertEqual(label(thrown), "UltraRefusal \(status) \(name)")
        }
        respond(429, headers: ["Retry-After": "30"], text: "Too Many Requests")
        let limited = await thrownError { try await client.submitVote(ratingVote(target, nil)) }
        XCTAssertEqual(limited as? YourPodsProError, .rateLimited(retryAfterSec: 30))
    }

    func test_episode_readsRatingsOpenAndTheServedVotes_fromTheServersFixture() async throws {
        respond(body: try UltraFixtures.data("ultra-episode-feedback-response"))
        let reply = try await client.episode(feedUrl: Self.feedUrl, guid: "ep-412", enclosureUrl: nil)
        let answer = try XCTUnwrap(reply, "a 200 with a state object is an answer")
        XCTAssertTrue(answer.state.ratingsOpen)
        XCTAssertEqual(answer.state.feedback?.map(\.kind), [.moments, .summary])
    }
}

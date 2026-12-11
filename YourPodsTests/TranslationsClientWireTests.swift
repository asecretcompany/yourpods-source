import XCTest
@testable import YourPods

/// The three translation routes on the REAL `YourPodsProClient` over a stub `URLProtocol`:
/// the path, the method, the query encoding, the body
/// keys and the decoders are the production ones.
///
/// The bodies are pinned against the server's own fixtures by `TranslationsFixtureWireTests`. These cases pin the
/// routes, the query encoding and how a failure is classified, plus the key set of a push: camelCase keys, a nil
/// field omitted rather than sent as `null`, and the server's cursor never pushed.
@MainActor
final class TranslationsClientWireTests: XCTestCase {

    // MARK: - Mock URLProtocol
    //
    // File-private copy of `UltraClientWireTests.MockURLProtocol` (its statics must not be shared across classes),
    // trimmed to what these cases use: one static reply and request recording. The body drain is the same:
    // URLSession hands a URLProtocol the body as `httpBodyStream`, never as `httpBody`.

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
        }

        // Concurrency-safety: a test sets these before its call and reads them after it returns; the
        // URLProtocol loader thread touches them only in between, while the test is awaiting.
        nonisolated(unsafe) static var reply = Reply()
        // Concurrency-safety: as `reply`.
        nonisolated(unsafe) static var recorded: [Recorded] = []

        static func reset() {
            reply = Reply()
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
            let reply = Self.reply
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

    // Concurrency-safety: every access to `values` is under `lock`.
    private final class HookReports: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int] = []
        func add(_ seconds: Int) { lock.withLock { values.append(seconds) } }
        var all: [Int] { lock.withLock { values } }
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

    private func respond(_ status: Int = 200, headers: [String: String] = [:], text: String = "{}") {
        MockURLProtocol.reply = .init(status: status, headers: headers, body: Data(text.utf8))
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

    // MARK: - GET /translations

    func test_pull_alwaysSendsTheSinceKey_emptyForAFullPull_andTheCursorVerbatim() async throws {
        respond(text: #"{"items":[],"syncedAt":"2026-10-16T18:02:11.412345Z","hasMore":false}"#)
        _ = try await client.pullTranslations(since: nil)
        _ = try await client.pullTranslations(since: "2026-10-16T18:02:11.412345Z")
        XCTAssertEqual(MockURLProtocol.recorded.map(\.url.absoluteString), [
            "https://api.yourpods.app/api/yourpods/translations?since=",
            "https://api.yourpods.app/api/yourpods/translations?since=2026-10-16T18%3A02%3A11.412345Z",
        ])
    }

    func test_pull_decodesItemsCursorAndHasMore_leniently() async throws {
        respond(text: #"{"items":[{"feedUrl":"f","enclosureUrl":"e","kind":"translation","lang":"nl"},{"kind":"bogus"}],"syncedAt":"c1","hasMore":true}"#)
        let page = try await client.pullTranslations(since: nil)
        XCTAssertEqual(page.items.map(\.lang), ["nl"]); XCTAssertEqual(page.skipped, 1)
        XCTAssertEqual(page.syncedAt, "c1"); XCTAssertEqual(page.hasMore, true)
    }

    // MARK: - GET /translations/episode

    func test_episode_sendsTheFeedAndOnlyTheEpisodeFieldsItHas() async throws {
        respond(text: #"{"items":[]}"#)
        _ = try await client.episodeTranslations(feedUrl: "https://example.com/feed.xml", guid: "ep 412", enclosureUrl: nil)
        _ = try await client.episodeTranslations(feedUrl: "https://example.com/feed.xml", guid: nil, enclosureUrl: "https://cdn.example.com/a.mp3")
        let queries = MockURLProtocol.recorded.map { Dictionary(uniqueKeysWithValues: queryItems($0).map { ($0.name, $0.value ?? "") }) }
        XCTAssertEqual(queries, [["feedUrl": "https://example.com/feed.xml", "guid": "ep 412"],
                                 ["feedUrl": "https://example.com/feed.xml", "enclosureUrl": "https://cdn.example.com/a.mp3"]])
        XCTAssertEqual(MockURLProtocol.recorded.first?.url.path, "/api/yourpods/translations/episode")
    }

    /// A feed URL, a GUID and an enclosure URL are whole strings with their own `?`, `&`, `+`, `#` and non-ASCII
    /// characters. Each must arrive as ONE query value (`encodedQueryValue`), never split or truncate the query.
    func test_episode_keepsEveryValueWhole_whenItCarriesItsOwnQueryDelimiters() async throws {
        respond(text: #"{"items":[]}"#)
        let feed = "https://example.com/feed.xml?a=1&b=2"
        let guid = "tag:example.com,2026:ep/412 & más"
        let enclosure = "https://cdn.example.com/a.mp3?token=a+b&x=1#frag"
        _ = try await client.episodeTranslations(feedUrl: feed, guid: guid, enclosureUrl: enclosure)
        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(queryItems(sent).map(\.name), ["feedUrl", "guid", "enclosureUrl"])
        XCTAssertEqual(queryItems(sent).map { $0.value ?? "" }, [feed, guid, enclosure])
        // `URLComponents` hands a raw `+` back as a `+`, but the server's Go query parser reads it as a space. So the
        // bytes on the wire are held too: a `+` is `%2B` and an `=` is `%3D`, and no raw `+` is sent at all.
        let raw = URLComponents(url: sent.url, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? ""
        XCTAssertTrue(raw.contains("enclosureUrl=https%3A%2F%2Fcdn.example.com%2Fa.mp3%3Ftoken%3Da%2Bb%26x%3D1%23frag"), raw)
        XCTAssertTrue(raw.contains("%2B") && raw.contains("%3D"), raw)
        XCTAssertFalse(raw.contains("+"), "a raw + would be read as a space by the server: \(raw)")
    }

    // MARK: - POST /translations/sync

    func test_push_postsCamelCaseItems_withNilsOmitted_andNoServerCursor() async throws {
        respond(text: #"{"synced":1,"syncedAt":"c2"}"#)
        var record = TranslationRecord(feedUrl: "f", enclosureUrl: "e", kind: .translation, lang: "nl", updatedAt: "2026-10-16T18:02:11.412Z", text: TranslationText(title: "T"))
        record.serverUpdatedAt = "c1"
        let reply = try await client.pushTranslations([record])
        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(sent.method, "POST"); XCTAssertEqual(sent.url.path, "/api/yourpods/translations/sync")
        let items = try XCTUnwrap(try sentJSON(sent)["items"] as? [[String: Any]])
        XCTAssertEqual(Set(items[0].keys), ["feedUrl", "enclosureUrl", "kind", "lang", "updatedAt", "text"])
        XCTAssertEqual(reply.synced, 1); XCTAssertEqual(reply.syncedAt, "c2")
    }

    /// `dropped` is what the overflow accounting reads (`dropped` minus the named `errors`), so it is decoded
    /// from the wire here, not only built by a fake.
    func test_push_decodesSyncedStaleDroppedErrorsAndTheCursor() async throws {
        respond(text: #"{"synced":1,"stale":1,"dropped":2,"errors":[{"index":2,"code":"too_large"},{"index":3,"code":"translation_limit"}],"syncedAt":"c3"}"#)
        let reply = try await client.pushTranslations([])
        XCTAssertEqual(reply.synced, 1); XCTAssertEqual(reply.stale, 1); XCTAssertEqual(reply.dropped, 2)
        XCTAssertEqual(reply.errors, [.init(index: 2, code: "too_large"), .init(index: 3, code: "translation_limit")])
        XCTAssertEqual(reply.syncedAt, "c3")
    }

    // MARK: - Failures and the protocol

    /// A `413` is a push status (the body is what is too large), so that row goes through `pushTranslations`; the rest are
    /// answered to a pull.
    func test_failures_arriveAsTheErrorsTheStepClassifies() async {
        let cases: [(status: Int, body: String, viaPush: Bool, matches: (YourPodsProError) -> Bool)] = [
            (402, #"{"error":"subscription required","requiredTier":"pro"}"#, false, { $0.isSubscriptionRequired }),
            (404, "", false, { $0 == .httpError(404) }),
            (413, #"{"error":"request body too large"}"#, true, { $0 == .httpError(413) }),
            (429, "", false, { if case .rateLimited = $0 { return true }; return false }),
            (503, "", false, { $0 == .serverError(503) }),
        ]
        for row in cases {
            MockURLProtocol.reset(); respond(row.status, text: row.body)
            do {
                if row.viaPush { _ = try await client.pushTranslations([]) } else { _ = try await client.pullTranslations(since: nil) }
                XCTFail("\(row.status) did not throw")
            } catch let error as YourPodsProError {
                XCTAssertTrue(row.matches(error), "\(row.status) → \(error)")
            } catch {
                XCTFail("\(row.status) → \(error)")
            }
        }
    }

    /// All three routes sit under the sync prefix, so a `429` on any of them is told to the app-wide sync backoff with its
    /// `Retry-After`, not only thrown. The server's 429 comes from one per-IP limiter shared by every route, so pausing the sync is the right reaction.
    func test_a429_isReportedToTheSyncBackoffWithItsRetryAfter_onEveryTranslationRoute() async throws {
        let api = try XCTUnwrap(client)
        let routes: [(name: String, call: () async throws -> Void)] = [
            ("pullTranslations", { _ = try await api.pullTranslations(since: nil) }),
            ("episodeTranslations", { _ = try await api.episodeTranslations(feedUrl: "f", guid: "g", enclosureUrl: nil) }),
            ("pushTranslations", { _ = try await api.pushTranslations([]) }),
        ]
        for route in routes {
            MockURLProtocol.reset()
            let reports = HookReports()
            api.rateLimitHook.set { reports.add($0) }
            respond(429, headers: ["Retry-After": "60"], text: "Too Many Requests")
            do {
                try await route.call()
                XCTFail("\(route.name): a 429 did not throw")
            } catch {
                XCTAssertEqual(error as? YourPodsProError, .rateLimited(retryAfterSec: 60), route.name)
            }
            XCTAssertEqual(reports.all, [60], "\(route.name): told to the sync backoff once, with the server's Retry-After")
        }
    }

    /// Protocol witness signatures must match, or the call silently reaches nothing.
    func test_everyMethod_isReachedThroughTheProtocol() async throws {
        let api: any TranslationSyncCapable = client
        respond(text: #"{"items":[],"synced":0}"#)
        _ = try await api.pullTranslations(since: nil)
        _ = try await api.episodeTranslations(feedUrl: "f", guid: "g", enclosureUrl: nil)
        _ = try await api.pushTranslations([])
        XCTAssertEqual(MockURLProtocol.recorded.map { "\($0.method) \($0.url.path)" },
                       ["GET /api/yourpods/translations", "GET /api/yourpods/translations/episode", "POST /api/yourpods/translations/sync"])
    }
}

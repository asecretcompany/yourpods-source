import XCTest
import SwiftData
@testable import YourPods

/// Wire-format and semantic pin for `POST /api/yourpods/sync-conflicts/resolve-url-rewrite`.
///
/// ```go
/// var body struct {
///     OldURL string `json:"oldUrl"`
///     NewURL string `json:"newUrl"`
///     Accept bool   `json:"accept"` // true = accept new URL, false = keep local
/// }
/// if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.OldURL == "" {
///     writeJSON(w, http.StatusBadRequest, errResp("oldUrl required"))
///     return
/// }
///
/// if body.Accept && body.NewURL != "" {
///     _ = h.store.UpsertSubscription(r.Context(), user.ID, "web", body.OldURL, true)
///     _ = h.store.UpsertSubscription(r.Context(), user.ID, "web", body.NewURL, false)
/// }
/// // else: keep local URL unchanged
///
/// conflictKey := "url_rewrite:" + body.OldURL
/// _ = h.store.DeleteSyncConflict(r.Context(), user.ID, conflictKey)
///
/// action := "rejected"
/// if body.Accept { action = "accepted" }
/// writeJSON(w, http.StatusOK, map[string]string{"message": "url rewrite " + action})
/// ```
///
/// Three independent defects, all of which had to be fixed together:
///
/// 1. **Casing.** The client encoded `ProResolveUrlRewriteRequest` with the shared
///    `.convertToSnakeCase` encoder, so the wire carried `old_url` / `new_url`.
///    Go zero-fills unknown keys, so `OldURL == ""` and the handler 400'd before
///    running a single statement — including `DeleteSyncConflict`, which is the
///    only thing that stops the server re-reporting the same rewrite on every
///    subsequent `getSyncConflicts()`.
///
/// 2. **The `accept` flag was never on the wire at all**, because the Swift
///    request struct had no such property. Fixing (1) alone would therefore have
///    been *worse* than the 400: `body.Accept` decodes as Go's zero value
///    `false`, so the handler would take the `else` branch — clearing the
///    conflict but never performing the subscription swap, and answering
///    `"url rewrite rejected"` for a rewrite the user had explicitly accepted.
///    iOS rewrites the local feed URL before the request is even made
///    (`PodcastManager.acceptUrlRewrite`), so device and server would have
///    disagreed about the feed URL permanently and silently. None of that ever
///    happened — defect (1) meant no such request was ever decoded — but it is
///    what the FIRST request to get through would have done, which is why the
///    two fixes could not be separated. Hence
///    `test_acceptUrlRewrite_sendsAcceptTrue_…`, which is the assertion to keep
///    if any is dropped.
///
/// 3. **The response could not decode.** `ProResolveUrlRewriteResponse` had a
///    non-optional `affected: Int` that the handler has never sent — its 200 body
///    is `{"message": …}` and nothing else. No 200 ever reached it either, for
///    the same reason, but the first success would have thrown `keyNotFound`.
///    Invisible to any test that only inspects the request bytes, which is why
///    the round-trip is asserted here.
///
/// These tests drive the REAL client method and the REAL caller through a stubbed
/// `URLProtocol` and read the captured request body.
/// `YourPodsProClientConflictTests.test_resolveUrlRewriteRequest_encodesCorrectly`
/// (that file has since been deleted in full, its last three tests
/// being fixture-only decode tests for a response shape the server never sent)
/// asserted the same camelCase keys against a `JSONEncoder()` it constructed
/// itself, and stayed green for the endpoint's entire broken life; re-encoding a
/// model can never see a client-encoder bug.
@MainActor
final class ProUrlRewriteWireFormatTests: XCTestCase {

    // MARK: - Mock URLProtocol (records URL/method/body before dispatching)

    /// Recording happens before any response is produced, so assertions can live
    /// after the `await` in the test body rather than inside a closure that may
    /// never run. `onRequest` exists because the caller-level tests go through
    /// `PodcastManager.acceptUrlRewrite`, whose server push is an unstructured
    /// `Task` — the hook is what the test waits on instead of sleeping.
    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var requestURLs: [URL] = []
        nonisolated(unsafe) static var requestMethods: [String] = []
        nonisolated(unsafe) static var requestBodies: [Data] = []
        nonisolated(unsafe) static var responseStatusCode = 200
        /// Default is the handler's real accept-path 200 body, verbatim.
        nonisolated(unsafe) static var responseBody = Data(#"{"message":"url rewrite accepted"}"#.utf8)
        nonisolated(unsafe) static var onRequest: (@Sendable () -> Void)?

        static func reset() {
            requestURLs = []
            requestMethods = []
            requestBodies = []
            responseStatusCode = 200
            responseBody = Data(#"{"message":"url rewrite accepted"}"#.utf8)
            onRequest = nil
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if let url = request.url { Self.requestURLs.append(url) }
            Self.requestMethods.append(request.httpMethod ?? "")
            // URLSession hands URLProtocol the body as a stream, not as
            // `httpBody`. Read both so the capture cannot silently come up empty.
            if let body = request.httpBody {
                Self.requestBodies.append(body)
            } else if let stream = request.httpBodyStream {
                stream.open()
                Self.requestBodies.append(Data(readingStream: stream))
                stream.close()
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: Self.responseStatusCode,
                httpVersion: nil,
                headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
            Self.onRequest?()
        }

        override func stopLoading() {}
    }

    private var session: URLSession!
    private var client: YourPodsProClient!
    private var container: ModelContainer!
    private var context: ModelContext!
    private let testProfileId = "test-profile-url-rewrite"

    // MARK: - Fixtures

    private static let path = "/api/yourpods/sync-conflicts/resolve-url-rewrite"

    /// How long to watch the stub before concluding a dispatched request is not
    /// coming. Calibrated against a measured same-shape dispatch, not guessed:
    /// `test_acceptUrlRewrite_sendsAcceptTrue_withTheRewrittenUrls` puts a
    /// `Task { … }` push on the wire in well under 0.6s including URLSession
    /// warm-up, and the positive control at the end of the reject guard re-proves
    /// that inside this same window on every run.
    private static let dispatchWindow: TimeInterval = 2
    private static let oldUrl = "https://old.cdn.test/feed.xml"
    private static let newUrl = "https://new.cdn.test/feed.xml"

    private static func rewrite(
        oldUrl: String = oldUrl, newUrl: String = newUrl
    ) -> URLRewriteConflict {
        URLRewriteConflict(
            oldUrl: oldUrl,
            newUrl: newUrl,
            podcastTitle: "Feed",
            artworkUrl: nil
        )
    }

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.reset()
        clearTestDefaults()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        session = URLSession(configuration: config)
        client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: session
        )

        let storeConfig = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: storeConfig)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        clearTestDefaults()
        session = nil
        client = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        let keys = [
            "activeProfileId",
            "subscriptionUrls_\(testProfileId)",
        ]
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    }

    // MARK: - Helpers

    /// The single captured request body, as raw bytes.
    ///
    /// Count-checked and hard-unwrapped on purpose: a request that was never
    /// sent must FAIL here, not silently skip every assertion after it.
    private func capturedBody(file: StaticString = #filePath, line: UInt = #line) throws -> Data {
        XCTAssertEqual(
            MockURLProtocol.requestBodies.count, 1,
            "expected exactly one request body to have been sent",
            file: file, line: line
        )
        return try XCTUnwrap(
            MockURLProtocol.requestBodies.first, "No request body captured",
            file: file, line: line
        )
    }

    /// The captured body decoded as a JSON object.
    private func capturedObject(
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> [String: Any] {
        let data = try capturedBody(file: file, line: line)
        return try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any],
            """
            body was not a JSON object: \
            \(String(data: data, encoding: .utf8) ?? "<non-UTF8>")
            """,
            file: file, line: line
        )
    }

    // MARK: - Request: the keys the handler decodes

    /// Fires the endpoint for its request bytes alone.
    ///
    /// The `try?` is deliberate and is the reason the three defects can fail
    /// independently: the request is on the wire whether or not the *response*
    /// decodes, so a response-model regression must not mask a casing
    /// regression. `capturedBody()` still hard-fails if nothing was sent, and
    /// `test_resolveUrlRewrite_decodesTheServersActualResponseBody` carries the
    /// no-throw assertion on its own.
    private func fireForRequestBytes(accept: Bool = true) async {
        _ = try? await client.resolveUrlRewrite(
            oldUrl: Self.oldUrl, newUrl: Self.newUrl, accept: accept
        )
    }

    func test_resolveUrlRewrite_emitsTheFieldsTheHandlerDecodes() async throws {
        await fireForRequestBytes()

        let object = try capturedObject()
        let keys = object.keys.sorted().joined(separator: ", ")

        XCTAssertEqual(
            object["oldUrl"] as? String, Self.oldUrl,
            """
            'oldUrl' must be on the wire. The handler decodes json:"oldUrl" and \
            rejects an empty one outright — that 400 is what every resolution got, \
            so the DeleteSyncConflict on "url_rewrite:"+OldURL never ran and the \
            server re-reported the rewrite on every sync. Body keys: \(keys)
            """
        )
        XCTAssertEqual(
            object["newUrl"] as? String, Self.newUrl,
            """
            'newUrl' must be on the wire — it is the URL the handler subscribes \
            the account to. An empty NewURL skips the swap entirely, even with \
            Accept true. Body keys: \(keys)
            """
        )
    }

    /// **The mutation that matters most.** Every URL can be spelled correctly and
    /// the endpoint still do the opposite of what the user asked: `Accept`
    /// decodes as Go's zero value `false` when the key is absent, so the handler
    /// clears the conflict without performing the subscription swap and reports
    /// `"url rewrite rejected"`. iOS has already rewritten the URL locally by
    /// then, so the two ends diverge silently and permanently.
    func test_resolveUrlRewrite_carriesTheAcceptFlagItWasGiven() async throws {
        let cases: [(accept: Bool, why: String)] = [
            (true, "the accept path: the handler swaps the subscription only when this is true"),
            (false, "the reject shape: the flag must be carried, not hard-coded to true"),
        ]

        for testCase in cases {
            MockURLProtocol.reset()

            await fireForRequestBytes(accept: testCase.accept)

            let object = try capturedObject()
            let keys = object.keys.sorted().joined(separator: ", ")

            XCTAssertEqual(
                object["accept"] as? Bool, testCase.accept,
                """
                'accept' must be on the wire carrying \(testCase.accept) — \(testCase.why). \
                Absent, Go decodes false and the handler takes the else branch: conflict \
                deleted, subscription NOT swapped, response "url rewrite rejected" — for a \
                rewrite the user explicitly accepted. Body keys: \(keys)
                """
            )
        }
    }

    /// The load-bearing absence check: an encoder that emits BOTH spellings
    /// passes every presence assertion above.
    func test_resolveUrlRewrite_omitsSnakeCaseKeys() async throws {
        await fireForRequestBytes()

        let object = try capturedObject()
        let keys = object.keys.sorted().joined(separator: ", ")

        for stale in ["old_url", "new_url"] {
            XCTAssertNil(
                object[stale],
                """
                '\(stale)' must NOT be on the wire — the handler has no snake_case \
                field, so Go zero-fills it and the request 400s on an empty OldURL. \
                Body keys: \(keys)
                """
            )
        }
        XCTAssertEqual(
            Set(object.keys), ["oldUrl", "newUrl", "accept"],
            "the resolve-url-rewrite body carries exactly the three fields the handler decodes. Body keys: \(keys)"
        )
    }

    func test_resolveUrlRewrite_postsToTheResolveUrlRewriteEndpoint() async throws {
        await fireForRequestBytes()

        XCTAssertEqual(MockURLProtocol.requestURLs.count, 1, "expected exactly one request")
        let url = try XCTUnwrap(MockURLProtocol.requestURLs.first, "No request URL captured")
        XCTAssertEqual(url.path, Self.path, "wrong endpoint")
        XCTAssertEqual(MockURLProtocol.requestMethods.first, "POST", "the resolve-url-rewrite endpoint is POST")
    }

    // MARK: - Response: the body the handler actually returns

    /// Defect (3), invisible to a request-only test. The handler's 200 body is
    /// `map[string]string{"message": …}` — two literal strings, and no `affected`
    /// key has ever been sent. With a non-optional `affected: Int` on the
    /// response model, the first success would have thrown `keyNotFound` and the
    /// caller would have logged it as "Failed to resolve URL rewrite on server"
    /// — a success reported as a failure. It never got that far in practice:
    /// the request 400'd on its casing first, so no 200 was ever decoded.
    func test_resolveUrlRewrite_decodesTheServersActualResponseBody() async throws {
        let cases: [(body: String, message: String, why: String)] = [
            (
                #"{"message":"url rewrite accepted"}"#,
                "url rewrite accepted",
                "the accept branch's literal 200 body"
            ),
            (
                #"{"message":"url rewrite rejected"}"#,
                "url rewrite rejected",
                "the reject branch's literal 200 body — the same shape, so it must decode too"
            ),
        ]

        for testCase in cases {
            MockURLProtocol.reset()
            MockURLProtocol.responseBody = Data(testCase.body.utf8)

            let response = try await client.resolveUrlRewrite(
                oldUrl: Self.oldUrl, newUrl: Self.newUrl, accept: true
            )

            XCTAssertEqual(
                response.message, testCase.message,
                """
                \(testCase.body) must decode — \(testCase.why). Any non-optional \
                field the handler does not send makes a perfect 200 throw keyNotFound.
                """
            )
        }
    }

    /// A failed resolution must stay non-fatal in shape: it throws, and the one
    /// caller catches and logs. Pinning it stops a "fix" that swallows the error
    /// inside the client, which would make the next regression invisible again.
    func test_resolveUrlRewrite_throws_whenTheServerRejectsTheBody() async {
        MockURLProtocol.responseStatusCode = 400
        MockURLProtocol.responseBody = Data(#"{"error":"oldUrl required"}"#.utf8)

        do {
            _ = try await client.resolveUrlRewrite(
                oldUrl: Self.oldUrl, newUrl: Self.newUrl, accept: true
            )
            XCTFail("a 400 must not be reported as success")
        } catch {
            XCTAssertEqual(MockURLProtocol.requestBodies.count, 1, "the request must actually have been sent")
        }
    }

    // MARK: - Caller: PodcastManager.acceptUrlRewrite / rejectUrlRewrite
    //
    // Moved to `URLRewriteResolveTests`, which owns the caller-level behaviour
    // because a later change CHANGED it — and the three tests that
    // used to live here asserted the behaviour it replaced:
    //
    //   * `test_acceptUrlRewrite_rewritesTheLocalUrl_evenWhenTheServerCallFails`
    //     pinned the fire-and-forget shape: rename locally, push afterwards, ignore
    //     the outcome. That is the defect. A rename committed against a push that
    //     never landed is undone by the next `syncSubscriptions` (the account's list
    //     is authoritative for a full-list client) and the conflict re-prompts. The
    //     rename now commits ONLY after the server confirms, and `acceptUrlRewrite`
    //     returns `false` so the caller keeps the prompt pending —
    //     `URLRewriteResolveTests.test_acceptUrlRewrite_leavesTheLibraryUntouched_whenTheServerFails`.
    //
    //   * `test_rejectUrlRewrite_recordsLocalSuppressionWithoutCallingTheServer`
    //     pinned Reject as session-local. Reject now calls the endpoint with
    //     `accept: false` so the server records the durable rejection;
    //     without it the bridge re-detects the same pair and re-prompts every sync
    //     cycle, so "no" only ever meant "not right now". The local session
    //     suppression still happens either way, before the call —
    //     `URLRewriteResolveTests.test_rejectUrlRewrite_sendsAcceptFalse`.
    //
    //   * `test_acceptUrlRewrite_sendsAcceptTrue_withTheRewrittenUrls` is
    //     `URLRewriteResolveTests.test_acceptUrlRewrite_sendsAcceptTrue`.
    //
    // Both callers are now `async -> Bool`. What stays here is the client-level wire
    // format: the keys, the casing, the endpoint and the response decode.

}

// MARK: - Data helper for reading InputStream

private extension Data {
    init(readingStream stream: InputStream) {
        self.init()
        let bufferSize = 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let bytesRead = stream.read(buffer, maxLength: bufferSize)
            if bytesRead > 0 {
                self.append(buffer, count: bytesRead)
            } else {
                break
            }
        }
    }
}

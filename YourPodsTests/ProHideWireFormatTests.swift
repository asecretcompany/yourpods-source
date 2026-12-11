import XCTest
@testable import YourPods

/// Wire-format pin for `POST /api/yourpods/episodes/hide` and `/episodes/unhide`
/// (found by the casing audit).
///
/// `YourPodsProClient.hideEpisodes` encoded `[ProHideEpisodeRequest]`, and
/// `unhideEpisode` its inline `UnhideRequest`, with the shared `encoder` — whose
/// `keyEncodingStrategy` is `.convertToSnakeCase`. Both handlers decode strict
/// **camelCase**:
///
/// ```go
/// // HideEpisodes — accepts a single object or an array of these
/// type hideReq struct {
///     EpisodeURL string `json:"episodeUrl"`
///     PodcastURL string `json:"podcastUrl"`
/// }
///
/// // UnhideEpisode — array first, single object as the fallback
/// type unhideReq struct {
///     EpisodeURL string `json:"episodeUrl"`
/// }
/// ```
///
/// ⚠️ **Unhide became symmetric with hide on 2026-08-23** and this file said
/// otherwise for a week: it asserted the handler "decodes a single object only —
/// it never tries an array", which was true when written and is not now. The
/// batch tests below are the adoption; the single-object tests stay, because
/// that form is unchanged and pinned by the server's own test.
///
/// Go's `encoding/json` silently zero-fills unknown keys, so `episode_url` left
/// `EpisodeURL == ""` on every item. Hide then filtered every item out
/// (`if it.EpisodeURL == "" { continue }`) and 400'd with "no valid
/// episodes"; unhide 400'd with "episodeUrl required". Every call site
/// pushes with a bare `try?`, so both failures
/// were completely silent: hidden state never left the device, and the server's
/// stale hidden flags could re-assert onto it on the next pull.
///
/// These tests drive the REAL `hideEpisodes` / `unhideEpisode` and inspect the
/// bytes on the wire. `HiddenEpisodesModelTests` already asserted the camelCase
/// spelling — but against a plain `JSONEncoder()` it constructs itself, not the
/// encoder the client actually uses, so it stayed green through the whole
/// outage. Re-encoding the model cannot see this bug; only the request body can.
@MainActor
final class ProHideWireFormatTests: XCTestCase {

    // MARK: - Mock URLProtocol (captures the POST body from the request stream)

    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var requestBodies: [Data] = []
        nonisolated(unsafe) static var requestPaths: [String] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.requestPaths.append(request.url?.path ?? "")
            if let body = request.httpBodyStream {
                body.open()
                var data = Data()
                let bufferSize = 1024
                var buffer = [UInt8](repeating: 0, count: bufferSize)
                while body.hasBytesAvailable {
                    let bytesRead = body.read(&buffer, maxLength: bufferSize)
                    if bytesRead > 0 { data.append(buffer, count: bytesRead) }
                }
                body.close()
                Self.requestBodies.append(data)
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var session: URLSession!
    private var client: YourPodsProClient!

    private let episodeUrl = "https://cdn.example.com/ep1.mp3"
    private let podcastUrl = "https://feeds.example.com/podcast.xml"

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.requestBodies = []
        MockURLProtocol.requestPaths = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        session = URLSession(configuration: config)
        client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: session
        )
    }

    override func tearDown() async throws {
        MockURLProtocol.requestBodies = []
        MockURLProtocol.requestPaths = []
        session = nil
        client = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    /// The single captured body, as raw bytes. Hard-unwrapped on purpose: a body
    /// that was never captured must FAIL, not silently skip every assertion after
    /// it (see `ChangePasswordTests.swift:85` for the anti-pattern).
    private func capturedBody(file: StaticString = #filePath, line: UInt = #line) throws -> Data {
        XCTAssertEqual(
            MockURLProtocol.requestBodies.count, 1,
            "expected exactly one request", file: file, line: line
        )
        return try XCTUnwrap(MockURLProtocol.requestBodies.first, "No request body captured")
    }

    /// The hide body decoded as the JSON **array** the endpoint tries first.
    private func capturedHideRows() throws -> [[String: Any]] {
        let data = try capturedBody()
        return try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
            """
            /episodes/hide body was not a JSON array of objects: \
            \(String(data: data, encoding: .utf8) ?? "<non-UTF8>")
            """
        )
    }

    /// The unhide body decoded as the JSON **array** the endpoint now tries first.
    private func capturedUnhideRows() throws -> [[String: Any]] {
        let data = try capturedBody()
        return try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
            """
            /episodes/unhide body was not a JSON array of objects: \
            \(String(data: data, encoding: .utf8) ?? "<non-UTF8>")
            """
        )
    }

    /// The unhide body decoded as the single JSON object the singular method sends.
    private func capturedUnhideObject() throws -> [String: Any] {
        let data = try capturedBody()
        return try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any],
            """
            /episodes/unhide body was not a JSON object: \
            \(String(data: data, encoding: .utf8) ?? "<non-UTF8>")
            """
        )
    }

    // MARK: - Hide: casing

    /// Both keys the server reads must be present in camelCase, carrying the
    /// values passed in. An empty `episodeUrl` is exactly what the handler drops.
    func test_hideEpisodes_emitsCamelCaseKeys_theServerReads() async throws {
        try await client.hideEpisodes([
            ProHideEpisodeRequest(episodeUrl: episodeUrl, podcastUrl: podcastUrl)
        ])

        XCTAssertEqual(
            MockURLProtocol.requestPaths.first, "/api/yourpods/episodes/hide",
            "the captured body must be the one that reached the hide endpoint"
        )

        let row = try XCTUnwrap(try capturedHideRows().first, "expected one hide row")

        XCTAssertEqual(
            row["episodeUrl"] as? String, episodeUrl,
            """
            'episodeUrl' must be on the wire with the episode's audio URL. The server's \
            hideReq decodes strict camelCase; any other spelling leaves EpisodeURL == "", \
            the item is filtered out, and the request 400s with "no valid episodes". \
            Row keys: \(row.keys.sorted().joined(separator: ", "))
            """
        )
        XCTAssertEqual(
            row["podcastUrl"] as? String, podcastUrl,
            """
            'podcastUrl' must be on the wire. It is not the drop condition, but under any \
            other spelling the row is stored with an empty podcast URL. \
            Row keys: \(row.keys.sorted().joined(separator: ", "))
            """
        )
    }

    /// The other half of the pin: the snake_case spellings must be GONE.
    /// Asserting only that the camelCase keys exist would pass on an encoder that
    /// emitted BOTH spellings — which is the mutation that survives a
    /// presence-only test.
    func test_hideEpisodes_emitsNoSnakeCaseKeys() async throws {
        try await client.hideEpisodes([
            ProHideEpisodeRequest(episodeUrl: episodeUrl, podcastUrl: podcastUrl)
        ])

        let row = try XCTUnwrap(try capturedHideRows().first, "expected one hide row")

        for key in ["episode_url", "podcast_url"] {
            XCTAssertNil(
                row[key],
                """
                '\(key)' is on the wire — the shared `.convertToSnakeCase` encoder is back on \
                the hide endpoint. The server reads camelCase only and discards every item. \
                Row keys: \(row.keys.sorted().joined(separator: ", "))
                """
            )
        }
    }

    /// Shape pin: the handler tries `[]hideReq` first, so a batch must go up as a
    /// JSON array with one row per episode — not as a single object, and not
    /// collapsed. Each row must independently carry a non-empty `episodeUrl`,
    /// since the filter runs per item and a batch whose rows all drop 400s whole.
    func test_hideEpisodes_sendsJSONArray_withOneNonEmptyRowPerEpisode() async throws {
        let urls = [
            "https://cdn.example.com/ep1.mp3",
            "https://cdn.example.com/ep2.mp3",
            "https://cdn.example.com/ep3.mp3",
        ]

        try await client.hideEpisodes(
            urls.map { ProHideEpisodeRequest(episodeUrl: $0, podcastUrl: podcastUrl) }
        )

        let rows = try capturedHideRows()
        XCTAssertEqual(rows.count, urls.count, "one row per episode")

        for (index, expected) in urls.enumerated() {
            XCTAssertEqual(
                rows[index]["episodeUrl"] as? String, expected,
                "row \(index) must carry its own non-empty episodeUrl — the server filters per item"
            )
        }
    }

    /// `hideEpisodes` sent the whole batch in one request regardless of
    /// size, unlike its `unhideEpisodes` sibling below (which chunks at 200
    /// against the same 1MB `MaxBytesReader` wall — see
    /// `test_unhideEpisodes_chunksAboveTheServersBodyCap`). `ProHideEpisodeRequest`
    /// carries `podcastUrl` on top of `episodeUrl`, so it is never smaller
    /// per-item than an unhide row — the same chunk size is not looser here.
    func test_hideEpisodes_chunksAboveTheServersBodyCap() async throws {
        let requests = (1...450).map {
            ProHideEpisodeRequest(episodeUrl: "https://cdn.example.com/ep\($0).mp3", podcastUrl: podcastUrl)
        }

        try await client.hideEpisodes(requests)

        XCTAssertEqual(
            MockURLProtocol.requestPaths.count, 3,
            "450 episodes must go up as 3 requests of at most 200, got \(MockURLProtocol.requestPaths.count)"
        )
        XCTAssertTrue(
            MockURLProtocol.requestPaths.allSatisfy { $0 == "/api/yourpods/episodes/hide" },
            "every chunk must go to the hide endpoint"
        )

        let sent = try MockURLProtocol.requestBodies.flatMap { body -> [String] in
            let rows = try XCTUnwrap(
                JSONSerialization.jsonObject(with: body) as? [[String: Any]],
                "each chunk must be a JSON array"
            )
            return rows.compactMap { $0["episodeUrl"] as? String }
        }
        XCTAssertEqual(sent, requests.map(\.episodeUrl), "the chunks must reassemble to the original list, in order")

        let sizes = try MockURLProtocol.requestBodies.map { body -> Int in
            try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [[String: Any]]).count
        }
        XCTAssertTrue(sizes.allSatisfy { $0 <= 200 }, "no chunk may exceed 200 rows; got \(sizes)")
    }

    /// The server answers a chunk whose items all have an empty `episodeUrl` with a permanent 400 "no valid
    /// episodes" (Go's `strings.TrimSpace`, `it.EpisodeURL == ""`), and the pending-hide drain would resend that chunk
    /// forever. So an item with a blank address is left out; what is left is chunked as before, and nothing left is
    /// no request at all. The caller then clears the entries as pushed, which is right: a resend can never succeed.
    func test_hideEpisodes_leavesOutBlankEpisodeUrls() async throws {
        let ok = ProHideEpisodeRequest(episodeUrl: episodeUrl, podcastUrl: podcastUrl)
        let ok2 = ProHideEpisodeRequest(episodeUrl: "https://cdn.example.com/ep2.mp3", podcastUrl: podcastUrl)
        let blank = ProHideEpisodeRequest(episodeUrl: "", podcastUrl: podcastUrl)
        let whitespace = ProHideEpisodeRequest(episodeUrl: " \n\t ", podcastUrl: podcastUrl)

        let cases: [(name: String, input: [ProHideEpisodeRequest], sent: [[String]])] = [
            ("[blank, ok]: one item", [blank, ok], [[ok.episodeUrl]]),
            ("[ok, whitespace, ok2]: the two usable ones", [ok, whitespace, ok2], [[ok.episodeUrl, ok2.episodeUrl]]),
            ("[blank]: no request", [blank], []),
            ("[whitespace]: no request", [whitespace], []),
            ("[ok, ok2]: unchanged", [ok, ok2], [[ok.episodeUrl, ok2.episodeUrl]]),
        ]
        for c in cases {
            MockURLProtocol.requestBodies = []
            MockURLProtocol.requestPaths = []
            try await client.hideEpisodes(c.input)
            let sent = try MockURLProtocol.requestBodies.map { body -> [String] in
                let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [[String: Any]], c.name)
                return rows.compactMap { $0["episodeUrl"] as? String }
            }
            XCTAssertEqual(sent, c.sent, c.name)
            XCTAssertEqual(MockURLProtocol.requestPaths.count, c.sent.count, c.name)
        }
    }

    /// An empty batch must not reach the network at all.
    func test_hideEpisodes_withNoEpisodes_sendsNoRequest() async throws {
        try await client.hideEpisodes([])

        XCTAssertTrue(MockURLProtocol.requestPaths.isEmpty, "an empty batch must not push")
    }

    // MARK: - Unhide: casing

    /// Unhide reads exactly one key. Under any other spelling the handler's
    /// `req.EpisodeURL == ""` check 400s with "episodeUrl required" and the
    /// episode stays hidden on the server forever.
    func test_unhideEpisode_emitsCamelCaseEpisodeUrl() async throws {
        try await client.unhideEpisode(episodeUrl: episodeUrl)

        XCTAssertEqual(
            MockURLProtocol.requestPaths.first, "/api/yourpods/episodes/unhide",
            "the captured body must be the one that reached the unhide endpoint"
        )

        let body = try capturedUnhideObject()

        XCTAssertEqual(
            body["episodeUrl"] as? String, episodeUrl,
            """
            'episodeUrl' must be on the wire with the episode's audio URL — it is the only \
            field unhide reads, and an empty one is an immediate 400. \
            Body keys: \(body.keys.sorted().joined(separator: ", "))
            """
        )
    }

    /// Absence half of the unhide pin — catches an encoder that emits both spellings.
    func test_unhideEpisode_emitsNoSnakeCaseKey() async throws {
        try await client.unhideEpisode(episodeUrl: episodeUrl)

        let body = try capturedUnhideObject()

        XCTAssertNil(
            body["episode_url"],
            """
            'episode_url' is on the wire — the shared `.convertToSnakeCase` encoder is back on \
            the unhide endpoint. The server reads 'episodeUrl' only and rejects the request. \
            Body keys: \(body.keys.sorted().joined(separator: ", "))
            """
        )
    }

    /// Shape pin for the SINGLE-episode method. The handler now tries an array
    /// first, so an array here would no longer 400 — but this method's whole
    /// contract is one episode, and the single-object form is the one the
    /// server pins by test. Batching belongs to `unhideEpisodes`, below.
    func test_unhideEpisode_sendsSingleObject_notArray() async throws {
        try await client.unhideEpisode(episodeUrl: episodeUrl)

        let data = try capturedBody()
        XCTAssertNil(
            try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
            """
            /episodes/unhide body must be a single JSON object — one episode, one object. \
            The batch form has its own method. Body: \
            \(String(data: data, encoding: .utf8) ?? "<non-UTF8>")
            """
        )
        XCTAssertNotNil(
            try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            "/episodes/unhide body must be a single JSON object"
        )
    }

    // MARK: - Unhide: the batch form

    /// The point of the whole entry: N episodes must cost ONE round trip.
    ///
    /// `PodcastManager.unhideEpisodes` looped `unhideEpisode` per episode, so
    /// "Unhide All Episodes (665)" issued 665 sequential requests — in exactly
    /// the case the button was added for. `capturedBody()` already asserts a
    /// single request, but assert the count explicitly here so the failure names
    /// the fan-out rather than "expected exactly one request".
    func test_unhideEpisodes_sendsOneRequest_forManyEpisodes() async throws {
        let urls = (1...5).map { "https://cdn.example.com/ep\($0).mp3" }

        try await client.unhideEpisodes(urls)

        XCTAssertEqual(
            MockURLProtocol.requestPaths, ["/api/yourpods/episodes/unhide"],
            "\(urls.count) episodes must cost one request, not \(urls.count)"
        )
    }

    /// Shape + casing in one: a JSON array, one camelCase row per episode, in
    /// order. The handler filters per item on `it.EpisodeURL == ""`, so a row
    /// that loses its key is dropped silently while the request still 200s.
    func test_unhideEpisodes_sendsJSONArray_withOneCamelCaseRowPerEpisode() async throws {
        let urls = [
            "https://cdn.example.com/ep1.mp3",
            "https://cdn.example.com/ep2.mp3",
            "https://cdn.example.com/ep3.mp3",
        ]

        try await client.unhideEpisodes(urls)

        let rows = try capturedUnhideRows()
        XCTAssertEqual(rows.count, urls.count, "one row per episode")

        for (index, expected) in urls.enumerated() {
            XCTAssertEqual(
                rows[index]["episodeUrl"] as? String, expected,
                """
                row \(index) must carry its own non-empty episodeUrl in camelCase — the \
                handler drops empty rows per item and answers 200 for the rest, so a \
                mis-spelled key unhides nothing and reports success. \
                Row keys: \(rows[index].keys.sorted().joined(separator: ", "))
                """
            )
        }
    }

    /// Absence half of the batch pin — a presence-only test passes on an encoder
    /// that emits both spellings.
    func test_unhideEpisodes_emitsNoSnakeCaseKeys() async throws {
        try await client.unhideEpisodes(["https://cdn.example.com/ep1.mp3"])

        let row = try XCTUnwrap(try capturedUnhideRows().first, "expected one unhide row")

        XCTAssertNil(
            row["episode_url"],
            """
            'episode_url' is on the wire — the shared `.convertToSnakeCase` encoder is back \
            on the unhide endpoint. Row keys: \(row.keys.sorted().joined(separator: ", "))
            """
        )
    }

    /// The 1MB wall, and why the batch is chunked rather than sent whole.
    ///
    /// The server's entry point wraps the ROOT router in
    /// `http.MaxBytesReader(w, r.Body, 1<<20)`, so the cap applies to every
    /// route. `UnhideEpisode` reads with a plain `io.ReadAll`; when the reader
    /// trips, that returns an error and the handler answers **400 "invalid
    /// request body"** — indistinguishable from malformed JSON. Whether a real
    /// unhide-all fits depends on URL length, so it would pass here and fail on
    /// a library whose feeds carry chained tracking prefixes (~1500 bytes/URL ×
    /// 665 ≈ 1.01MB).
    ///
    /// 200 per request stays far under the cap at any plausible URL length and
    /// still turns 665 sequential round trips into 4.
    func test_unhideEpisodes_chunksAboveTheServersBodyCap() async throws {
        let urls = (1...450).map { "https://cdn.example.com/ep\($0).mp3" }

        try await client.unhideEpisodes(urls)

        XCTAssertEqual(
            MockURLProtocol.requestPaths.count, 3,
            """
            450 episodes must go up as 3 requests of at most 200. Got \
            \(MockURLProtocol.requestPaths.count). One request would risk the 1MB \
            MaxBytesReader on a library with long URLs, and 450 would be the fan-out \
            this change removes.
            """
        )
        XCTAssertTrue(
            MockURLProtocol.requestPaths.allSatisfy { $0 == "/api/yourpods/episodes/unhide" },
            "every chunk must go to the unhide endpoint"
        )

        // Every URL must appear exactly once across the chunks, in order — a
        // chunker that drops or duplicates a tail is the obvious way to get this
        // wrong, and the request count alone cannot see it.
        let sent = try MockURLProtocol.requestBodies.flatMap { body -> [String] in
            let rows = try XCTUnwrap(
                JSONSerialization.jsonObject(with: body) as? [[String: Any]],
                "each chunk must be a JSON array"
            )
            return rows.compactMap { $0["episodeUrl"] as? String }
        }
        XCTAssertEqual(sent, urls, "the chunks must reassemble to the original list, in order")

        let sizes = try MockURLProtocol.requestBodies.map { body -> Int in
            try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [[String: Any]]).count
        }
        XCTAssertTrue(sizes.allSatisfy { $0 <= 200 }, "no chunk may exceed 200 rows; got \(sizes)")
    }

    /// The witness pin, and the reason it is worth a test of its own.
    ///
    /// `SyncClient` carries a default `unhideEpisodes` that loops the singular
    /// call, so a signature that stops witnessing the requirement does not fail
    /// to compile and does not fail to work — it silently goes back to one
    /// request per episode. Calling through `any SyncClient` and counting
    /// requests is what tells the two apart: witnessed = 1, fallen back = 3.
    /// This class of bug has shipped twice in this repo.
    func test_unhideEpisodes_witnessesTheProtocolRequirement_ratherThanFallingBack() async throws {
        let viaProtocol: any SyncClient = client

        try await viaProtocol.unhideEpisodes([
            "https://cdn.example.com/ep1.mp3",
            "https://cdn.example.com/ep2.mp3",
            "https://cdn.example.com/ep3.mp3",
        ])

        XCTAssertEqual(
            MockURLProtocol.requestPaths.count, 1,
            """
            Called through `any SyncClient` this made \(MockURLProtocol.requestPaths.count) \
            requests. YourPodsProClient.unhideEpisodes is not witnessing the protocol \
            requirement — dispatch fell through to the default, which loops the singular \
            call. Check the signature matches the declaration exactly: no extra parameter, \
            no default value, no differing argument label.
            """
        )
    }
}

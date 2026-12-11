import XCTest
@testable import YourPods

/// Wire-format pin for the two sync-conflict resolution endpoints.
///
/// ## A. `POST /api/yourpods/sync-conflicts/resolve`
///
/// ```go
/// var body struct {
///     EpisodeURL  string  `json:"episodeUrl"`
///     PodcastURL  string  `json:"podcastUrl"`
///     EpisodeGUID *string `json:"episodeGuid"`
///     Position    float64 `json:"position"`
///     Duration    float64 `json:"duration"`
/// }
/// if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.EpisodeURL == "" {
///     writeJSON(w, http.StatusBadRequest, errResp("episodeUrl and position required"))
///     return
/// }
/// ```
///
/// **Per the sync contract** the client sends the authoritative
/// four-field shape — `{episodeUrl, podcastUrl?, position, duration?}` — and no
/// longer sends `episodeGuid` at all. The handler still accepts the field; the
/// client withholding it is what closes the `COALESCE` overwrite hazard. `duration`
/// is *omitted* when unknown rather than zeroed, because `0` is a duration every
/// position exceeds and would re-arm the server's `position >= duration`
/// auto-complete. The server accepts both casings permanently (older builds send
/// snake_case forever); camelCase remains the contract and is what this file pins.
///
/// The client sent `{"episode_url": …, "resolution": "local"|"server"}` — the
/// shared `.convertToSnakeCase` encoder over a two-field model. `resolution` is
/// not a field the handler has ever had, and `episode_url` left `EpisodeURL ==
/// ""`, so **every** resolution 400'd. The one thing the endpoint exists to do —
/// `DeleteSyncConflict(user.ID, body.EpisodeURL)`, the only single-conflict
/// delete in the store (the other callers are the two bulk clears) —
/// therefore never ran, and the server re-reported the same
/// conflict on the next `getSyncConflicts()` forever.
///
/// **Casing alone would have been worse than the 400.** With only the keys
/// renamed, `resolution` stays a field the handler discards and `Position`
/// decodes as Go's zero value, so the handler would `UpsertPlaybackState` at
/// **position 0** and insert a `play @ 0` action attributed to `"web"` — sending
/// every other device to the start of an episode the user had just resolved in
/// favour of their real position. Hence `test_…_sendsTheChosenPosition_…`, which
/// is the assertion to keep if any is dropped.
///
/// ## B. `POST /api/yourpods/sync-conflicts/resolve-all`
///
/// ```go
/// var body struct {
///     Strategy string `json:"strategy"` // "local" or "server"
/// }
/// ...
/// if body.Strategy != "local" && body.Strategy != "server" {
///     writeJSON(w, http.StatusBadRequest, errResp("strategy must be 'local' or 'server'"))
///     return
/// }
/// ```
///
/// Here the encoder was **not** the bug: `resolution` is a single lowercase word,
/// so `.convertToSnakeCase` left it verbatim and the wire key really was
/// `resolution`. The Swift property was simply named for the wrong thing. The
/// values `"local"`/`"server"` were already right — key strategies rewrite keys,
/// not values — so this suite pins the values too, which nothing did before.
///
/// Both suites drive the REAL client methods through a stubbed `URLProtocol` and
/// read the captured bytes. A test that re-encodes a model with its own
/// `JSONEncoder` can never see a client-encoder bug — that is precisely what
/// `YourPodsProClientConflictTests.test_resolveConflictRequest_encodesCorrectly`
/// did, and it passed green for the endpoint's entire broken life. (That file
/// has since been deleted in full, its remaining decode tests having
/// been fixtures for a `GET /sync-conflicts` shape the server never sent; see
/// `ProSyncConflictsWireFormatTests`.)
@MainActor
final class ProConflictWireFormatTests: XCTestCase {

    // MARK: - Mock URLProtocol (records URL/method/body before dispatching)

    /// Recording happens before any response is produced and regardless of
    /// whether a handler is set, so assertions can live *after* the `await` in
    /// the test body rather than inside a closure that may never be invoked.
    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var requestURLs: [URL] = []
        nonisolated(unsafe) static var requestMethods: [String] = []
        nonisolated(unsafe) static var requestBodies: [Data] = []
        nonisolated(unsafe) static var responseStatusCode = 200

        static func reset() {
            requestURLs = []
            requestMethods = []
            requestBodies = []
            responseStatusCode = 200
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
                Self.requestBodies.append(Data(reading: stream))
                stream.close()
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: Self.responseStatusCode,
                httpVersion: nil,
                headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"message":"conflict resolved"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var session: URLSession!
    private var client: YourPodsProClient!

    // MARK: - Fixtures

    private static let resolvePath = "/api/yourpods/sync-conflicts/resolve"
    private static let resolveAllPath = "/api/yourpods/sync-conflicts/resolve-all"

    private static let audioUrl = "https://e.test/ep1.mp3"
    private static let feedUrl = "https://f.test/feed.xml"

    // The `SyncConflict` fixture this file used to build is gone with the
    // conflict-object overload it fed. The contract passes loose fields, and the
    // conflict → `episodeUrl` derivation it used to exercise now lives in
    // `EpisodeActionSyncService.conflictResolutionIdentifier`, pinned by
    // `ConflictResolutionWireTests.test_identifier_*`.

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.reset()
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
        MockURLProtocol.reset()
        session = nil
        client = nil
        try await super.tearDown()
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

    /// JSON numbers arrive as `NSNumber`; go through it explicitly rather than
    /// `as? Double`, whose bridging has produced false greens in this repo.
    private func number(_ object: [String: Any], _ key: String) -> Double? {
        (object[key] as? NSNumber)?.doubleValue
    }

    // MARK: - A. resolveConflict — keys the server reads

    /// The sync contract's authoritative shape: four loose fields, no `episodeGuid`, and a
    /// `duration` that is *omitted* rather than zeroed when unknown.
    private func resolve(
        episodeUrl: String = audioUrl,
        podcastUrl: String? = feedUrl,
        position: Int = 1234,
        duration: Int? = 3600
    ) async throws {
        try await client.resolveConflict(
            episodeUrl: episodeUrl,
            podcastUrl: podcastUrl,
            position: position,
            duration: duration
        )
    }

    func test_resolveConflict_emitsTheFieldsTheHandlerDecodes() async throws {
        try await resolve()

        let object = try capturedObject()
        let keys = object.keys.sorted().joined(separator: ", ")

        XCTAssertEqual(
            object["episodeUrl"] as? String, Self.audioUrl,
            """
            'episodeUrl' must be on the wire. The handler decodes json:"episodeUrl" \
            and rejects an empty one outright — that 400 is what every resolution \
            got, so DeleteSyncConflict never ran. Body keys: \(keys)
            """
        )
        XCTAssertEqual(
            object["podcastUrl"] as? String, Self.feedUrl,
            """
            'podcastUrl' must be on the wire — it is written straight into the \
            playback-state row and the recorded episode action. Body keys: \(keys)
            """
        )
        XCTAssertEqual(
            number(object, "position"), 1234,
            """
            'position' must carry the position the user chose. Body keys: \(keys)
            """
        )
        XCTAssertEqual(
            number(object, "duration"), 3600,
            """
            'duration' must carry the episode duration when one is known — it is the \
            server's only evidence that the position is short of the end, and \
            therefore the only thing that can clear a stale `completed`. \
            Body keys: \(keys)
            """
        )
    }

    /// The load-bearing absence check: an encoder that emits BOTH spellings
    /// passes every presence assertion above.
    ///
    /// The server accepts both casings permanently because older builds
    /// send snake_case forever — but camelCase is the contract, and this is the
    /// pin that keeps the client on it. `ProWireCasingAuditTests` allowlists the
    /// shared `.convertToSnakeCase` encoder only for endpoints whose Go tags are
    /// genuinely snake_case; this endpoint's are not.
    func test_resolveConflict_omitsSnakeCaseKeysAndTheObsoleteResolutionKey() async throws {
        try await resolve()

        let object = try capturedObject()
        let keys = object.keys.sorted().joined(separator: ", ")

        for stale in ["episode_url", "podcast_url", "episode_guid"] {
            XCTAssertNil(
                object[stale],
                """
                '\(stale)' must NOT be on the wire — the handler has no snake_case \
                field, so Go zero-fills it and the request 400s on an empty \
                EpisodeURL. Body keys: \(keys)
                """
            )
        }
        XCTAssertNil(
            object["resolution"],
            """
            'resolution' must NOT be on the wire — the handler has never had a \
            field by that name. It was the client's whole idea of the payload, and \
            the server silently discarded it. Body keys: \(keys)
            """
        )
        XCTAssertEqual(
            Set(object.keys), ["episodeUrl", "podcastUrl", "position", "duration"],
            "the resolve body carries exactly the four fields of the authoritative shape. Body keys: \(keys)"
        )
    }

    /// **The mutation that matters most.** Every key can be spelled correctly
    /// and the endpoint still be actively harmful if the position is zero: the
    /// handler would upsert playback state at 0 and record `play @ 0` as `"web"`,
    /// propagating the start of the episode to every other device. Table-driven
    /// over both branches the sheet can produce.
    func test_resolveConflict_sendsTheChosenPosition_neverZero() async throws {
        let cases: [(chosen: Int, why: String)] = [
            (1234, "'Use Device' passes the local position"),
            (300, "'Use Server' passes the server position"),
            (1, "a one-second position is still not the zero value"),
            (7200, "a position past the known duration is still the user's choice"),
        ]

        for testCase in cases {
            MockURLProtocol.reset()

            try await resolve(position: testCase.chosen)

            let object = try capturedObject()
            XCTAssertEqual(
                number(object, "position"), Double(testCase.chosen),
                """
                position must be the resolved position — \(testCase.why). Anything \
                else (notably Go's zero value for a field the client omits) rewrites \
                the server, and every other device, to that number.
                """
            )
            XCTAssertNotEqual(
                number(object, "position"), 0,
                "position must never be 0 for a resolution at \(testCase.chosen) — \(testCase.why)"
            )
        }
    }

    /// The sync contract changed how an unknown duration travels: **omit the key**,
    /// never send 0.
    /// `0` is not "missing" to the handler's `position >= duration` comparison —
    /// it is a duration every position exceeds, so a zeroed duration re-arms the
    /// very auto-complete this endpoint exists to correct.
    func test_resolveConflict_omitsDuration_whenUnknown_ratherThanSendingZero() async throws {
        let cases: [(duration: Int?, expected: Double?, why: String)] = [
            (3600, 3600, "a known duration travels so the server can prove the position is short of the end"),
            (nil, nil, "unknown duration is OMITTED — 0 would satisfy position >= duration and re-complete the episode"),
        ]

        for testCase in cases {
            MockURLProtocol.reset()

            try await resolve(duration: testCase.duration)

            let object = try capturedObject()
            if let expected = testCase.expected {
                XCTAssertEqual(number(object, "duration"), expected, testCase.why)
            } else {
                XCTAssertNil(object["duration"], testCase.why)
            }
        }
    }

    // MARK: - A. resolveConflict — episodeGuid is structurally gone

    /// The handler writes `episode_guid = COALESCE(EXCLUDED.episode_guid,
    /// playback_states.episode_guid)` (in `UpsertPlaybackState`), so a
    /// non-null GUID **overwrites** the stored one — and the old client synthesised
    /// that GUID from the episode URL whenever the server reported none, stamping a
    /// URL into the `episode_guid` column.
    ///
    /// The sync contract closes the hazard by construction: the request has no `episodeGuid`
    /// field at all, and the server keys its delete on `episodeUrl`. This pins the
    /// absence so the field cannot be reintroduced "for completeness".
    func test_resolveConflict_neverSendsAnEpisodeGuid() async throws {
        try await resolve()

        let object = try capturedObject()
        XCTAssertNil(
            object["episodeGuid"],
            """
            episodeGuid must never be sent — COALESCE lets a non-null value overwrite \
            the real stored GUID, and the delete matches on episodeUrl regardless. \
            Body keys: \(object.keys.sorted().joined(separator: ", "))
            """
        )
        XCTAssertEqual(
            object["episodeUrl"] as? String, Self.audioUrl,
            "the URL travels as episodeUrl — that is the key DeleteSyncConflict matches on"
        )
    }

    /// A conflict with no podcast URL must still resolve. `podcastUrl` is optional
    /// in the authoritative shape, so it is omitted rather than sent as `""` — and the
    /// handler's `DO UPDATE` clause does not touch `podcast_url` anyway.
    func test_resolveConflict_omitsPodcastUrl_whenNoneIsKnown() async throws {
        try await resolve(podcastUrl: nil)

        let object = try capturedObject()
        XCTAssertNil(
            object["podcastUrl"],
            "podcastUrl is optional — an unknown feed URL is omitted, not sent as an empty string"
        )
        XCTAssertEqual(
            number(object, "position"), 1234,
            "a missing podcast URL must not cost the position"
        )
    }

    // MARK: - A. resolveConflict — endpoint

    func test_resolveConflict_postsToTheResolveEndpoint() async throws {
        try await resolve()

        XCTAssertEqual(MockURLProtocol.requestURLs.count, 1, "expected exactly one request")
        let url = try XCTUnwrap(MockURLProtocol.requestURLs.first, "No request URL captured")
        XCTAssertEqual(url.path, Self.resolvePath, "wrong endpoint")
        XCTAssertEqual(MockURLProtocol.requestMethods.first, "POST", "the resolve endpoint is POST")
    }

    /// A failed resolution must stay non-fatal in shape: it throws, and the one
    /// caller catches and logs. Pinning it stops a "fix" that swallows the error
    /// inside the client, which would make the next regression invisible again.
    func test_resolveConflict_throws_whenTheServerRejectsTheBody() async {
        MockURLProtocol.responseStatusCode = 400

        do {
            try await resolve()
            XCTFail("a 400 must not be reported as success")
        } catch {
            XCTAssertEqual(MockURLProtocol.requestBodies.count, 1, "the request must actually have been sent")
        }
    }

    // MARK: - B. resolveAllConflicts

    /// Both the key and the two accepted values, in one table. The values matter
    /// independently: a key strategy rewrites keys, not values, so a future
    /// encoder change cannot break them — but a rename of the Swift enum-ish
    /// strings could, and nothing pinned them before.
    func test_resolveAllConflicts_emitsStrategy_withTheServersTwoAcceptedValues() async throws {
        let cases: [(strategy: String, why: String)] = [
            ("local", "'All from Device' — the handler applies each conflict's LocalPosition"),
            ("server", "'All from Server' — the handler applies each conflict's ServerPosition"),
        ]

        for testCase in cases {
            MockURLProtocol.reset()

            try await client.resolveAllConflicts(strategy: testCase.strategy)

            let object = try capturedObject()
            let keys = object.keys.sorted().joined(separator: ", ")

            XCTAssertEqual(
                object["strategy"] as? String, testCase.strategy,
                """
                'strategy' must be on the wire carrying '\(testCase.strategy)' — \(testCase.why). \
                The handler 400s anything that is not exactly 'local' or 'server'. Body keys: \(keys)
                """
            )
        }
    }

    func test_resolveAllConflicts_omitsTheObsoleteResolutionKey() async throws {
        try await client.resolveAllConflicts(strategy: "local")

        let object = try capturedObject()
        let keys = object.keys.sorted().joined(separator: ", ")

        XCTAssertNil(
            object["resolution"],
            """
            'resolution' must NOT be on the wire. This was never a casing bug — \
            .convertToSnakeCase leaves a single lowercase word alone, so the wire \
            key really was 'resolution' and the server read Strategy == "". \
            Body keys: \(keys)
            """
        )
        XCTAssertEqual(
            Set(object.keys), ["strategy"],
            "the resolve-all body is exactly one field. Body keys: \(keys)"
        )
    }

    func test_resolveAllConflicts_postsToTheResolveAllEndpoint() async throws {
        try await client.resolveAllConflicts(strategy: "server")

        XCTAssertEqual(MockURLProtocol.requestURLs.count, 1, "expected exactly one request")
        let url = try XCTUnwrap(MockURLProtocol.requestURLs.first, "No request URL captured")
        XCTAssertEqual(url.path, Self.resolveAllPath, "wrong endpoint")
        XCTAssertEqual(MockURLProtocol.requestMethods.first, "POST", "the resolve-all endpoint is POST")
    }
}

// MARK: - Data helper for reading InputStream

private extension Data {
    init(reading stream: InputStream) {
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

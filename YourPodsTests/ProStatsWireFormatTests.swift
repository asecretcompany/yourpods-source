import XCTest
@testable import YourPods

/// Wire-format pin for `POST /api/yourpods/stats/events` (found by the casing audit).
///
/// `YourPodsProClient.pushStatsEvents` encoded `[ProStatsEvent]` with the shared
/// `encoder`, which sets `keyEncodingStrategy = .convertToSnakeCase`. The server's
/// `IngestStatsEvents` handler decodes a strict **camelCase** struct:
///
/// ```go
/// type eventItem struct {
///     PodcastURL     string  `json:"podcastUrl"`
///     EpisodeURL     string  `json:"episodeUrl"`
///     EpisodeGUID    *string `json:"episodeGuid"`
///     EventType      string  `json:"eventType"`
///     FromPosSec     float64 `json:"fromPosSec"`
///     ToPosSec       float64 `json:"toPosSec"`
///     DurationSec    float64 `json:"durationSec"`
///     ContentSec     float64 `json:"contentSec"`
///     Speed          float64 `json:"speed"`
///     DeviceID       string  `json:"deviceId"`
///     ActuallyPlayed bool    `json:"actuallyPlayed"`
///     ClientUUID     string  `json:"clientUuid"`
/// }
/// ```
///
/// Go's `encoding/json` silently zero-fills unknown keys, so every snake_case row
/// arrived with `EpisodeURL == ""` and `EventType == ""`. The handler drops those
/// (`if !validTypes[item.EventType] || item.EpisodeURL == "" { continue }`)
/// and 400s with "no valid events" — so the batch was restored by
/// `ProSyncOrchestrator` and re-POSTed every ~30s forever, and no iOS listening
/// ever reached the Stats dashboard.
///
/// Separately iOS sent its dedup UUID under `id`; the server reads `clientUuid`
/// (the `ON CONFLICT (client_uuid)` dedup key), so a retried
/// batch would double-count even once the casing was fixed.
///
/// These tests drive the REAL `pushStatsEvents` and inspect the bytes on the wire.
/// A test that re-encodes the model with its own `JSONEncoder()` cannot see this
/// bug at all — which is exactly how it hid (see `ProStatsEventSchemaTests`).
@MainActor
final class ProStatsWireFormatTests: XCTestCase {

    // MARK: - Mock URLProtocol (captures the POST body from the request stream)

    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var requestBodies: [Data] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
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

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.requestBodies = []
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
        session = nil
        client = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeEvent(
        type: ProStatsEventType = .listen,
        episodeUrl: String = "https://cdn.example.com/ep1.mp3"
    ) -> ProStatsEvent {
        ProStatsEvent(
            podcastUrl: "https://feeds.example.com/podcast.xml",
            episodeUrl: episodeUrl,
            episodeGuid: "abc-123",
            eventType: type,
            fromPosSec: 12.5,
            toPosSec: 130.25,
            durationSec: 58.75,
            contentSec: 117.75,
            speed: 2.0,
            deviceId: "yourpods-ios"
        )
    }

    /// The captured body decoded as the JSON **array** the endpoint expects.
    private func capturedRows() throws -> [[String: Any]] {
        let data = try XCTUnwrap(MockURLProtocol.requestBodies.first, "No request body captured")
        return try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
            "Request body was not a JSON array of objects"
        )
    }

    // MARK: - Casing

    /// Every key the server actually reads must be present in camelCase.
    func test_pushStatsEvents_emitsCamelCaseKeys_theServerReads() async throws {
        try await client.pushStatsEvents([makeEvent()])

        let row = try XCTUnwrap(try capturedRows().first, "expected one event row")

        for key in [
            "podcastUrl", "episodeUrl", "episodeGuid", "eventType",
            "fromPosSec", "toPosSec", "durationSec", "contentSec",
            "speed", "deviceId", "clientUuid",
        ] {
            XCTAssertNotNil(
                row[key],
                """
                Missing '\(key)' on the wire. The server's eventItem decodes strict camelCase; \
                any other spelling zero-fills the field and the row is dropped by \
                `!validTypes[EventType] || EpisodeURL == ""`. Row keys: \
                \(row.keys.sorted().joined(separator: ", "))
                """
            )
        }
    }

    /// The other half of the pin: the snake_case spellings must be GONE.
    /// Asserting only that the camelCase keys exist would pass on an encoder that
    /// emitted both spellings, and would not catch a re-introduced shared encoder
    /// if someone also hand-added camelCase aliases.
    func test_pushStatsEvents_emitsNoSnakeCaseKeys() async throws {
        try await client.pushStatsEvents([makeEvent()])

        let row = try XCTUnwrap(try capturedRows().first, "expected one event row")

        for key in [
            "podcast_url", "episode_url", "episode_guid", "event_type",
            "from_pos_sec", "to_pos_sec", "duration_sec", "content_sec",
            "device_id", "client_uuid", "actually_played",
        ] {
            XCTAssertNil(
                row[key],
                """
                '\(key)' is on the wire — the shared `.convertToSnakeCase` encoder is back on \
                the stats endpoint. The server reads camelCase only and drops every row. \
                Row keys: \(row.keys.sorted().joined(separator: ", "))
                """
            )
        }
    }

    // MARK: - Dedup key

    /// The dedup UUID must ship as `clientUuid` — the server's `ON CONFLICT
    /// (client_uuid)` key. Under `id` it is discarded and a retried batch
    /// (the orchestrator restores and re-pushes on failure) double-counts.
    func test_pushStatsEvents_shipsDedupUuid_asClientUuid_notId() async throws {
        let event = makeEvent()
        try await client.pushStatsEvents([event])

        let row = try XCTUnwrap(try capturedRows().first, "expected one event row")

        XCTAssertEqual(
            row["clientUuid"] as? String, event.id,
            "the client-generated dedup UUID must ship under 'clientUuid'"
        )
        XCTAssertNil(
            row["id"],
            """
            The dedup UUID is still under 'id'. The server has no 'id' key — it dedups on \
            'clientUuid' — so retried batches insert duplicate listening events.
            """
        )
    }

    // MARK: - Enum raw values

    /// `.convertToSnakeCase` rewrites KEYS, not VALUES, so the event-type raw
    /// values were always correct — but nothing asserted it, and they are
    /// load-bearing: `validTypes = {listen, skip_manual, skip_auto, skip_chapter}`
    /// and an unrecognised type drops the row exactly like an empty episodeUrl.
    func test_pushStatsEvents_pinsEventTypeRawValues_theServerWhitelists() async throws {
        let cases: [(ProStatsEventType, String)] = [
            (.listen, "listen"),
            (.skipManual, "skip_manual"),
            (.skipAuto, "skip_auto"),
            (.skipChapter, "skip_chapter"),
        ]

        try await client.pushStatsEvents(cases.map { makeEvent(type: $0.0) })

        let rows = try capturedRows()
        XCTAssertEqual(rows.count, cases.count, "one row per event")

        for (index, expected) in cases.enumerated() {
            XCTAssertEqual(
                rows[index]["eventType"] as? String, expected.1,
                "eventType must serialise as '\(expected.1)' — the server whitelists that exact string"
            )
        }
    }

    // MARK: - actuallyPlayed

    /// `actuallyPlayed` documents "true = real listening, false = manual
    /// mark-played or skip" on the server. iOS never sent it, so every real
    /// iOS listen was stored `false`. Derived from the event type, which is the
    /// only thing that distinguishes the two at the point events are produced.
    func test_pushStatsEvents_derivesActuallyPlayed_fromEventType() async throws {
        let cases: [(ProStatsEventType, Bool)] = [
            (.listen, true),
            (.skipManual, false),
            (.skipAuto, false),
            (.skipChapter, false),
        ]

        try await client.pushStatsEvents(cases.map { makeEvent(type: $0.0) })

        let rows = try capturedRows()
        XCTAssertEqual(rows.count, cases.count, "one row per event")

        for (index, expected) in cases.enumerated() {
            XCTAssertEqual(
                rows[index]["actuallyPlayed"] as? Bool, expected.1,
                """
                \(cases[index].0.rawValue) must ship actuallyPlayed=\(expected.1). A real listen \
                stored as not-actually-played is silently wrong today and disappears from the \
                dashboard the moment the server filters on the column.
                """
            )
        }
    }

    // MARK: - The shared camelCase encoder itself

    /// This fix builds `camelCaseEncoder()` for the whole family of camelCase
    /// endpoints. `ProStatsEvent` has no `Date` property, so the stats path does
    /// not exercise the date strategy — but the sibling endpoints do, and a `Date`
    /// encoded with the default `.deferredToDate` becomes a JSON **number**, which
    /// the server's RFC3339-only `parseTime` drops to nil. That is the exact shape
    /// of a bug that has shipped before, so pin it here rather than waiting
    /// for a later endpoint to trip over it.
    func test_camelCaseEncoder_encodesDates_asFractionalRFC3339Strings() throws {
        struct Probe: Encodable { let clientUpdatedAt: Date }

        let instant = Date(timeIntervalSince1970: 1_774_000_000.25)
        let data = try YourPodsProClient.camelCaseEncoder().encode(Probe(clientUpdatedAt: instant))
        let json = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any],
            "probe did not encode to a JSON object"
        )

        let raw = json["clientUpdatedAt"]
        let string = try XCTUnwrap(
            raw as? String,
            """
            Dates must encode as RFC3339 STRINGS on Pro camelCase endpoints. Got \
            \(type(of: raw as Any)): \(String(describing: raw)). A JSON number falls through \
            the server's parseTime to nil.
            """
        )

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let parsed = try XCTUnwrap(
            fractional.date(from: string),
            "'\(string)' must parse as fractional-second RFC3339 (the server's RFC3339Nano acceptor)"
        )
        XCTAssertEqual(
            parsed.timeIntervalSince1970, instant.timeIntervalSince1970,
            accuracy: 0.01,
            "the sub-second component must survive — that is the point of the fractional form"
        )
    }

    /// The encoder must NOT carry a key strategy. Setting `.convertToSnakeCase`
    /// here would be the original bug reintroduced at the shared helper, breaking
    /// all six camelCase endpoints at once.
    func test_camelCaseEncoder_doesNotRewriteKeys() throws {
        struct Probe: Encodable { let fromPosSec: Double }

        let data = try YourPodsProClient.camelCaseEncoder().encode(Probe(fromPosSec: 1))
        let json = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any],
            "probe did not encode to a JSON object"
        )

        XCTAssertNotNil(json["fromPosSec"], "property names must reach the wire verbatim")
        XCTAssertNil(json["from_pos_sec"], "camelCaseEncoder() must not set a keyEncodingStrategy")
    }

    /// Guard the boundary this fix deliberately did NOT cross. The Pro API's
    /// casing is per-endpoint: subscriptions really are snake_case
    /// (`POST /subscriptions/remove` takes `{"podcast_url": …}`), so the shared
    /// `encoder` must keep its `.convertToSnakeCase` strategy and keep serving
    /// them. A blanket sweep of the file's 17 `encoder.encode(` sites onto the
    /// new camelCase encoder would break these — this fails if that happens.
    func test_sharedEncoder_stillSnakeCases_theSubscriptionsEndpoint() async throws {
        try await client.removeSubscription(podcastUrl: "https://feeds.example.com/podcast.xml")

        let data = try XCTUnwrap(MockURLProtocol.requestBodies.first, "No request body captured")
        let body = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any],
            "subscriptions/remove body was not a JSON object"
        )
        XCTAssertNotNil(
            body["podcast_url"],
            "subscriptions/remove is a snake_case endpoint — the shared encoder must still serve it"
        )
        XCTAssertNil(
            body["podcastUrl"],
            "the camelCase encoder must not have been swept across the whole file"
        )
    }
}

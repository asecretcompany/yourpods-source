import XCTest
@testable import YourPods

/// Wire-format pin for the "paused mid-episode falsely marked played" bug.
///
/// `YourPodsProClient.syncPlayback` must serialize `clientUpdatedAt` as an RFC3339
/// **string** (`client_updated_at`), never a JSON number. The shared `encoder` sets
/// `keyEncodingStrategy = .convertToSnakeCase` but historically did NOT set
/// `dateEncodingStrategy`, so a raw `Date` defaulted to `.deferredToDate` — a numeric
/// reference-date offset. The server only accepts a string
/// (parsed as RFC3339); a number falls through to `nil`, so the
/// server stored `client_updated_at = nil` for every iOS playback push.
///
/// A nil client event time makes an iOS push indistinguishable from a gPodder write,
/// so it is NOT exempt from the server's `ClientUpdatedAt == nil`-gated
/// `position >= duration` auto-complete — a paused mid-episode whose pushed duration
/// is stale/short gets falsely completed and dropped from Up Next. (It also silently
/// disabled event-time ordering for all iOS pushes.)
///
/// This test drives the REAL `syncPlayback` and inspects the bytes on the wire — a
/// separate test-only encoder could diverge from production (exactly how this hid).
@MainActor
final class ProPlaybackWireFormatTests: XCTestCase {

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

    /// Parse the way the server's `parseTime` does: RFC3339Nano (fractional) first,
    /// then RFC3339 (no fractional).
    private static func parseRFC3339(_ s: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFractional.date(from: s) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: s)
    }

    private func capturedBody() throws -> [String: Any] {
        let data = try XCTUnwrap(MockURLProtocol.requestBodies.first, "No request body captured")
        return try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any],
            "Request body was not a JSON object"
        )
    }

    // MARK: - Tests

    /// The completion drain holds its client as `any SyncClient`, so the Pro client's batch method has to witness the
    /// protocol requirement exactly: a near-miss signature dispatches to the no-op default and sends nothing (shipped twice
    /// for other methods). Through the existential: one request, one JSON array, each item a stamped completion.
    func test_syncPlaybackBatch_throughAnySyncClient_sendsOneArrayOfItems() async throws {
        let existential: any SyncClient = try XCTUnwrap(client)
        let supportsBatch = await existential.supportsPlaybackBatch
        XCTAssertTrue(supportsBatch)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        let items = (1...3).map { n in
            ProPlaybackSyncRequest(podcastUrl: "https://example.com/feed.xml", episodeUrl: "https://example.com/\(n).mp3",
                                   episodeGuid: "g\(n)", positionSec: 1800, durationSec: 1800, nowPlaying: false,
                                   completed: true, deviceId: "d", clientUpdatedAt: stamp, baseVersion: nil)
        }

        _ = try await existential.syncPlaybackBatch(items)

        XCTAssertEqual(MockURLProtocol.requestBodies.count, 1, "one request for the batch")
        let body = try XCTUnwrap(MockURLProtocol.requestBodies.first)
        let array = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [[String: Any]], "a JSON array")
        XCTAssertEqual(array.map { $0["episode_url"] as? String }, items.map(\.episodeUrl))
        XCTAssertEqual(array.map { $0["completed"] as? Bool }, [true, true, true])
        XCTAssertEqual(array.map { ($0["client_updated_at"] as? String).flatMap(Self.parseRFC3339) }, [stamp, stamp, stamp])
        XCTAssertTrue(array.allSatisfy { $0["base_version"] == nil }, "versionless, as every completion push")
    }

    /// The load-bearing assertion: `client_updated_at` must be a JSON STRING, and it
    /// must round-trip through the server's RFC3339 acceptor to the same instant.
    func test_syncPlayback_encodesClientUpdatedAt_asRFC3339String() async throws {
        let eventTime = Date(timeIntervalSince1970: 1_774_000_000)

        try await client.syncPlayback(
            podcastUrl: "https://feeds.example.com/podcast",
            episodeUrl: "https://example.com/ep.mp3",
            episodeGuid: "guid-1",
            positionSec: 1507,
            durationSec: 2421,
            nowPlaying: true,
            completed: false,
            deviceId: "device-1",
            clientUpdatedAt: eventTime,
            // The CAS exchange added `baseVersion` to the SyncClient requirement, non-defaulted so
            // the signature keeps witnessing it. `nil` = legacy last-write-wins, which
            // is what this test is about; CAS is pinned by `PlaybackCASWireTests`.
            baseVersion: nil,
            metadata: nil
        )

        let body = try capturedBody()
        let cua = body["client_updated_at"]

        XCTAssertTrue(
            cua is String,
            """
            client_updated_at must be an RFC3339 STRING on the wire. The server's parseTime \
            accepts only a string; a JSON number is dropped to nil, which routes the iOS push \
            through the gPodder-only position>=duration auto-complete. \
            Got \(type(of: cua as Any)): \(String(describing: cua))
            """
        )

        let str = try XCTUnwrap(cua as? String, "client_updated_at was not a String")
        let parsed = Self.parseRFC3339(str)
        XCTAssertNotNil(parsed, "client_updated_at '\(str)' must be RFC3339-parseable by the server")
        XCTAssertEqual(
            parsed?.timeIntervalSince1970 ?? -1,
            eventTime.timeIntervalSince1970,
            accuracy: 1.0,
            "round-trip must preserve the client event instant"
        )
    }

    /// Regression guard: a nil `clientUpdatedAt` stays omitted (legacy arrival-time
    /// behavior) — the fix must not start emitting a bogus timestamp for nil.
    func test_syncPlayback_omitsClientUpdatedAt_whenNil() async throws {
        try await client.syncPlayback(
            podcastUrl: "https://feeds.example.com/podcast",
            episodeUrl: "https://example.com/ep.mp3",
            episodeGuid: nil,
            positionSec: 10,
            durationSec: 100,
            nowPlaying: true,
            completed: false,
            deviceId: nil,
            clientUpdatedAt: nil,
            baseVersion: nil,
            metadata: nil
        )

        let body = try capturedBody()
        XCTAssertNil(
            body["client_updated_at"],
            "nil clientUpdatedAt must be omitted from the wire, not encoded as a placeholder"
        )
    }
}

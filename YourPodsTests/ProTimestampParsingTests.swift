import XCTest
@testable import YourPods

// MARK: - Pro Server Timestamp Parsing

/// The YourPods Pro client used a bare `ISO8601DateFormatter` to read server
/// timestamps, and turned the resulting `nil` into `Int(Date().timeIntervalSince1970)`.
///
/// A default `ISO8601DateFormatter` is `[.withInternetDateTime]`, which **rejects
/// fractional seconds** — and the Pro server sends fractional seconds on
/// essentially every response: `GetRecentPlayback` / `GetSubscriptions` marshal Go
/// `time.Time` values as RFC3339**Nano**, and `updatedAt` originates from a
/// Postgres `timestamptz` (microsecond precision). So every pulled action was
/// stamped "now", which
///
///   * defeats the staleness guard in `EpisodeActionSyncService` (a stale server
///     row masquerades as newest and overwrites newer local progress), and
///   * corrupts the since-cursor fallback (the newest-action fallback is dragged
///     to wall clock, so genuinely newer rows are skipped next cycle).
///
/// Nothing caught it because **no test asserted on a Pro-path `EpisodeAction.timestamp`
/// at all.** Eight pre-existing call sites drive `parseRecentResponse`
/// (`BidirectionalCompletionTests` ×5, `CompletedStateSyncTests`,
/// `CrossDevicePlayedQueueSyncTests` ×2); every one omits `updatedAt` from its
/// JSON entirely and asserts only the `completed`/`uncompleted` side-channels —
/// the single mention of `actions` anywhere is a `.count` check. The one
/// *captured* server response in the suite that does carry microseconds,
/// `GetCurrentPlaybackDispatchTests` (`updatedAt: "2026-06-19T16:27:11.734393Z"`),
/// decodes to `ProPlaybackState`, where `updatedAt` stays a `String` and is never
/// parsed. **These cases use the fractional shapes the live server emits.**
///
/// Parsing is delegated to `EpisodeAction.parseTimestamp`, the same chain the
/// gPodder/Nextcloud profile uses. One parser, both profiles.
final class ProTimestampParsingTests: XCTestCase {

    /// `2026-06-12T10:00:01Z`. Derived independently:
    /// `date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "2026-06-12T10:00:01Z" "+%s"` → 1781258401,
    /// cross-checked against Python `datetime(2026,6,12,10,0,1,tzinfo=utc).timestamp()`.
    private static let epoch = 1_781_258_401

    // MARK: - GET /playback/recent → EpisodeAction.timestamp

    /// `updatedAtLiteral` and `clientUpdatedAtLiteral` are spliced in as **raw JSON**, so
    /// callers can pass a quoted string or the bare literal `null`. A `nil`
    /// `clientUpdatedAtLiteral` leaves the key out of the row altogether.
    private func recentResponse(updatedAtLiteral: String, clientUpdatedAtLiteral: String? = nil) -> Data {
        let clientUpdatedAtMember = clientUpdatedAtLiteral.map { "\"clientUpdatedAt\": \($0)," } ?? ""
        return """
        {
          "states": [
            {
              "podcastUrl": "https://example.com/feed",
              "episodeUrl": "https://example.com/ep1.mp3",
              "episodeGuid": "guid-1",
              "positionSec": 300,
              "durationSec": 3600,
              "updatedAt": \(updatedAtLiteral),
              \(clientUpdatedAtMember)
              "completed": null,
              "hidden": null
            }
          ],
          "timestamp": "2026-06-12T10:00:01.123456Z"
        }
        """.data(using: .utf8)!
    }

    /// Every wire shape the Pro server actually emits for `updatedAt` must land on
    /// the real instant. Sub-second precision truncates (`Int(timeIntervalSince1970)`),
    /// it never rounds.
    func test_parseRecentResponse_parsesEveryServerWireShape() throws {
        let cases: [(String, Int)] = [
            ("2026-06-12T10:00:01Z",           Self.epoch),  // whole second (the hand-written fixture shape)
            ("2026-06-12T10:00:01.123456789Z", Self.epoch),  // Go RFC3339Nano — time.Now().UTC()
            ("2026-06-12T10:00:01.123456Z",    Self.epoch),  // Postgres timestamptz (microseconds)
            ("2026-06-12T10:00:01.5Z",         Self.epoch),  // truncates, never rounds
        ]

        for (wire, expected) in cases {
            let parsed = try YourPodsProClient.parseRecentResponse(
                recentResponse(updatedAtLiteral: "\"\(wire)\"")
            )
            XCTAssertEqual(
                parsed.actions.first?.timestamp, expected,
                "updatedAt '\(wire)' must parse to the real instant, not wall clock"
            )
        }
    }

    /// EDGE: an `updatedAt` the client cannot read must sort **OLDEST**, never
    /// "now". `null` is a modeled server shape (see `HiddenEpisodesTests`), and a
    /// garbled value must never outrank local state in the staleness comparison
    /// nor drag the since-cursor forward.
    func test_parseRecentResponse_unusableUpdatedAt_sortsOldest() throws {
        let literals = [
            "null",           // modeled server shape — updatedAt is String?
            "\"not-a-date\"", // garbled
        ]

        for literal in literals {
            let parsed = try YourPodsProClient.parseRecentResponse(
                recentResponse(updatedAtLiteral: literal)
            )
            XCTAssertEqual(
                parsed.actions.first?.timestamp, 0,
                "updatedAt \(literal) must sort oldest (0), never default to now"
            )
        }
    }

    /// The sync contract: a pulled row is gated on `clientUpdatedAt`, the time its position was
    /// last heard. `updatedAt` is only when the server last touched the row: it moves on a
    /// rejected write, a bare star or hide, and every merge. A row with no usable stamp has
    /// nothing else to go on, so it falls back to `updatedAt`, and a row with neither sorts oldest.
    func test_parseRecentResponse_prefersTheEventTime_table() throws {
        let updatedAt = "\"2026-06-12T10:00:00Z\""
        let cases: [(name: String, clientUpdatedAt: String, updatedAt: String, expected: Int)] = [
            ("event time leads", "\"2026-06-12T09:59:51.077Z\"", updatedAt, 1_781_258_391),
            // A device clock ahead of the server, or MarkPlaybackUncompleted (it stores the client's time while setting
            // updated_at = NOW()): the stamp is the event time even when it is later than updatedAt, never the smaller of the two.
            ("EDGE: stamp later than updatedAt still wins", "\"2026-06-12T10:00:09.500Z\"", updatedAt, 1_781_258_409),
            ("EDGE: null stamp falls back to updatedAt", "null", updatedAt, 1_781_258_400),
            ("EDGE: empty stamp falls back to updatedAt", "\"\"", updatedAt, 1_781_258_400),
            ("EDGE: unreadable stamp falls back to updatedAt", "\"garbage\"", updatedAt, 1_781_258_400),
            ("EDGE: no stamp and no updatedAt sorts oldest", "null", "null", 0),
        ]

        for testCase in cases {
            let parsed = try YourPodsProClient.parseRecentResponse(
                recentResponse(updatedAtLiteral: testCase.updatedAt, clientUpdatedAtLiteral: testCase.clientUpdatedAt)
            )
            XCTAssertEqual(
                parsed.actions.first?.timestamp, testCase.expected,
                "\(testCase.name): clientUpdatedAt \(testCase.clientUpdatedAt), updatedAt \(testCase.updatedAt)"
            )
        }
    }

    // MARK: - GET /subscriptions → SubscriptionDelta.timestamp

    /// The subscriptions response timestamp becomes the persisted subscription
    /// cursor. Driven end-to-end through the real `pullSubscriptionChanges` with a
    /// stubbed transport, because the wall-clock fallback lived at that call site.
    func test_pullSubscriptionChanges_parsesFractionalServerTimestamp() async throws {
        StubURLProtocol.responseBody = """
        {
          "subscriptions": ["https://example.com/feed"],
          "timestamp": "2026-06-12T10:00:01.082783Z"
        }
        """.data(using: .utf8)!

        let delta = try await makeClient().pullSubscriptionChanges(deviceId: "dev", since: 0)

        XCTAssertEqual(
            delta.timestamp, Self.epoch,
            "the subscription cursor must come from the server's fractional-second timestamp, not wall clock"
        )
    }

    /// EDGE: a missing subscriptions timestamp must yield `0`, not wall clock.
    /// `0` means "re-pull everything" — the fail-safe direction; a wall-clock
    /// cursor would silently skip changes the client never saw.
    func test_pullSubscriptionChanges_missingTimestamp_doesNotStampWallClock() async throws {
        StubURLProtocol.responseBody = """
        { "subscriptions": ["https://example.com/feed"] }
        """.data(using: .utf8)!

        let delta = try await makeClient().pullSubscriptionChanges(deviceId: "dev", since: 0)

        XCTAssertEqual(
            delta.timestamp, 0,
            "a missing server timestamp must not be replaced with wall clock"
        )
    }

    // MARK: - Transport stub

    private func makeClient() -> YourPodsProClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: URLSession(configuration: config)
        )
    }

    private final class StubURLProtocol: URLProtocol {
        nonisolated(unsafe) static var responseBody = Data()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

}

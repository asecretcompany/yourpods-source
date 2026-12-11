import XCTest
@testable import YourPods

// MARK: - gPodder Subscription Cursor

/// `GPodderClient.getSubscriptionChanges` derived `SubscriptionDelta.timestamp` from the
/// **client clock** whenever the server's own timestamp was missing, non-`Int`, or the
/// response was one of the two flat-list (full-sync) shapes.
///
/// That value is the subscription cursor: `PodcastManager.syncSubscriptionsBody()` persists it
/// to `lastSubscriptionSync_<profileId>` (`PodcastManager.swift:2326`) and reads it back as
/// `since` (`:2115`), which is sent to the server on every pull —
/// `/index.php/apps/gpoddersync/subscriptions?since=` (Nextcloud) and
/// `/api/2/subscriptions/{user}/{device}.json?since=` (gpodder.net). Unlike the YourPods Cloud
/// subscriptions endpoint, gPodder servers genuinely honour `since`, so a cursor stamped from
/// the client clock makes the server skip subscription changes this device never received —
/// permanently, because each sync pushes the cursor further past them.
///
/// The dict branch also cast `as? Int` only, so a server sending an ISO-8601 **string**
/// timestamp — a shape already seen in the wild from Nextcloud gpoddersync, which emits PHP
/// `format("Y-m-d\TH:i:s")` — failed the cast and fell to wall clock too.
///
/// Parsing now delegates to `EpisodeAction.parseTimestamp`, the same chain the gPodder episode
/// actions and the YourPods Cloud client use. One parser, all three call sites.
///
/// These drive the real `pullSubscriptionChanges` through `any SyncClient` (the protocol
/// witness, so a signature drift would also show up here) over a stubbed `URLProtocol` — never
/// a spy or a copy of the parsing.
final class GPodderSubscriptionCursorTests: XCTestCase {

    /// `2026-06-12T10:00:01Z`. Derived independently:
    /// `date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "2026-06-12T10:00:01Z" "+%s"` → 1781258401,
    /// cross-checked against Python
    /// `datetime(2026,6,12,10,0,1,tzinfo=timezone.utc).timestamp()` → 1781258401.
    private static let epoch = 1_781_258_401

    override func tearDown() {
        StubProtocol.reset()
        super.tearDown()
    }

    // MARK: - Cursor transmission

    /// The other half of the cursor contract, and it was untested: deriving the value
    /// correctly is worthless if it never reaches the server. A reviewer mutated
    /// `?since=\(since)` to `?since=0` here and in both episode-action flavours and the suite
    /// stayed green. Asserts the whole query string, so it pins the *value* — a "contains
    /// since=" check would survive that mutation on every first sync, when the cursor is 0.
    func test_pullSubscriptionChanges_sendsTheCursorAsTheSinceQueryParameter() async throws {
        let cursor = 1_753_300_042

        for flavor in [GPodderClient.ServerFlavor.nextcloud, .gpodderNet] {
            StubProtocol.reset()
            StubProtocol.responseBody = Data(#"{"add":[],"remove":[],"timestamp":1}"#.utf8)

            let client: any SyncClient = makeClient(flavor: flavor)
            _ = try await client.pullSubscriptionChanges(deviceId: "dev-1", since: cursor)

            // gpodder.net also runs login + device registration through the same stub.
            let subscriptionURLs = StubProtocol.requestedURLs.filter {
                $0.path.contains("subscriptions")
            }
            XCTAssertEqual(subscriptionURLs.count, 1,
                           "\(flavor.rawValue): expected exactly one subscriptions request, got \(StubProtocol.requestedURLs.map(\.absoluteString))")

            XCTAssertEqual(
                subscriptionURLs.first?.query, "since=\(cursor)",
                """
                \(flavor.rawValue): the subscription cursor must be sent to the server as \
                `since`. Got \(subscriptionURLs.first?.query ?? "no query").
                """
            )
        }
    }

    // MARK: - Cursor derivation

    /// Every response shape the gPodder API returns. `add` is asserted alongside the cursor so
    /// each row is pinned to the branch it is meant to exercise — a payload that silently fell
    /// through to a different branch cannot produce a coincidentally-correct timestamp.
    func test_pullSubscriptionChanges_cursorComesFromServer_neverWallClock() async throws {
        let cases: [(name: String, body: String, timestamp: Int, add: [String])] = [
            (
                "dict, integer timestamp",
                #"{"add":["https://example.com/a"],"remove":["https://example.com/b"],"timestamp":1753300000}"#,
                1_753_300_000,
                ["https://example.com/a"]
            ),
            (
                "dict, ISO-8601 string timestamp (Z)",
                #"{"add":["https://example.com/a"],"remove":[],"timestamp":"2026-06-12T10:00:01Z"}"#,
                Self.epoch,
                ["https://example.com/a"]
            ),
            (
                "dict, timezone-less ISO-8601 string (Nextcloud gpoddersync PHP shape)",
                #"{"add":["https://example.com/a"],"remove":[],"timestamp":"2026-06-12T10:00:01"}"#,
                Self.epoch,
                ["https://example.com/a"]
            ),
            (
                "dict, no timestamp at all",
                #"{"add":["https://example.com/a"],"remove":[]}"#,
                0,
                ["https://example.com/a"]
            ),
            (
                "dict, garbled timestamp",
                #"{"add":["https://example.com/a"],"remove":[],"timestamp":"yesterday"}"#,
                0,
                ["https://example.com/a"]
            ),
            (
                "flat dict list (full sync)",
                #"[{"url":"https://example.com/flat-dict"}]"#,
                0,
                ["https://example.com/flat-dict"]
            ),
            (
                "flat string list (full sync)",
                #"["https://example.com/flat-string"]"#,
                0,
                ["https://example.com/flat-string"]
            )
        ]

        for c in cases {
            StubProtocol.responseBody = Data(c.body.utf8)

            let client: any SyncClient = makeClient()
            let delta = try await client.pullSubscriptionChanges(deviceId: "dev-1", since: 0)

            XCTAssertEqual(
                delta.add, c.add,
                "\(c.name): payload must be read by the branch this row exercises"
            )
            XCTAssertEqual(
                delta.timestamp, c.timestamp,
                """
                \(c.name): the subscription cursor must come from the server, never the client \
                clock. Got \(delta.timestamp) (now is ~\(Int(Date().timeIntervalSince1970))).
                """
            )
        }
    }

    // MARK: - Transport stub

    /// `.nextcloud` so `ensureAuthenticated()` is a no-op and the only request the stub has to
    /// serve is the subscriptions GET.
    private func makeClient(flavor: GPodderClient.ServerFlavor = .nextcloud) -> GPodderClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return GPodderClient(
            baseUrl: "https://cloud.example.com",
            username: "user",
            password: "pass",
            deviceId: "test-device",
            flavor: flavor,
            session: URLSession(configuration: config)
        )
    }

    private final class StubProtocol: URLProtocol {
        nonisolated(unsafe) static var responseBody = Data()
        /// Every URL actually put on the wire. Without it these tests prove only what the
        /// client does with the cursor it receives, never that it sends one back.
        nonisolated(unsafe) static var requestedURLs: [URL] = []

        static func reset() {
            responseBody = Data()
            requestedURLs = []
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if let url = request.url { Self.requestedURLs.append(url) }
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

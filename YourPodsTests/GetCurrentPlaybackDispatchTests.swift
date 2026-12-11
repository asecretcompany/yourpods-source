import XCTest
@testable import YourPods

/// Regression: `getCurrentPlayback()` must dispatch to the REAL networked
/// implementation when called through the `any SyncClient` protocol.
///
/// The bug: `YourPodsProClient.getCurrentPlayback(episodeUrl: String? = nil)`
/// carried an extra defaulted parameter, so its declaration name was
/// `getCurrentPlayback(episodeUrl:)` — which does NOT witness the protocol
/// requirement `getCurrentPlayback()`. A defaulted argument lets you *call* the
/// method as `getCurrentPlayback()` on the CONCRETE type, but it does not
/// satisfy the protocol requirement. Every production call site holds the
/// client as `any SyncClient` (`ProSyncOrchestrator.client`,
/// `PlayerManager.syncClient`), so the call dispatched to the protocol
/// extension's default no-op (`SyncClient.getCurrentPlayback()` → `return nil`)
/// and the now-playing read was silently dropped on every sync — web→iOS
/// handoff never delivered the playing episode.
///
/// These tests pin the dispatch by upcasting to `any SyncClient` BEFORE the
/// call. Do not "simplify" the upcast away — calling on the concrete type
/// would mask the regression.
@MainActor
final class GetCurrentPlaybackDispatchTests: XCTestCase {

    // MARK: - Mock URLProtocol

    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var handler: ((URLRequest) -> (Data, HTTPURLResponse))?
        nonisolated(unsafe) static var requestedPaths: [String] = []
        nonisolated(unsafe) static var requestedQueries: [String] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.requestedPaths.append(request.url?.path ?? "<none>")
            Self.requestedQueries.append(request.url?.query ?? "")
            guard let handler = Self.handler else {
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            let (data, response) = handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var session: URLSession!
    private var client: YourPodsProClient!

    /// The exact shape the server returns for GET /api/yourpods/playback/current
    /// (camelCase keys, `{ "state": { ... } }` wrapper) — captured from a real
    /// web session playing an in-progress, non-completed episode.
    private let activeStateBody = #"""
    {
        "state": {
            "artUrl": "https://example.com/art.jpg",
            "completed": false,
            "durationSec": 1871.255425,
            "episodeGuid": "5f605634-bfe5-11f0-8a48-3fbebc80a7c1",
            "episodeUrl": "https://traffic.megaphone.fm/VMP5240459148.mp3",
            "nowPlaying": true,
            "podcastTitle": "Prof G Markets",
            "podcastUrl": "https://feeds.megaphone.fm/profgmarkets",
            "positionSec": 975.752997,
            "title": "Snap's Crucible Moment Flops On Wall Street",
            "updatedAt": "2026-06-19T16:27:11.734393Z"
        }
    }
    """#

    /// The per-episode shape (`GET /playback/current?episodeUrl=`): the same envelope, with the row's
    /// event time and CAS version, and no `fallback` flag.
    private let episodeRowBody = #"""
    {
        "state": {
            "completed": false,
            "durationSec": 1871.255425,
            "episodeUrl": "https://traffic.megaphone.fm/VMP5240459148.mp3",
            "nowPlaying": false,
            "podcastUrl": "https://feeds.megaphone.fm/profgmarkets",
            "positionSec": 975.752997,
            "title": "Snap's Crucible Moment Flops On Wall Street",
            "updatedAt": "2026-10-22T10:00:01.000Z",
            "clientUpdatedAt": "2026-10-22T10:00:00.000Z",
            "version": 7
        }
    }
    """#

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.requestedPaths = []
        MockURLProtocol.requestedQueries = []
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
        MockURLProtocol.handler = nil
        MockURLProtocol.requestedPaths = []
        MockURLProtocol.requestedQueries = []
        session = nil
        client = nil
        try await super.tearDown()
    }

    // MARK: - Tests

    /// Calling through `any SyncClient` must hit the network and decode the
    /// server's state — not silently return the protocol-default no-op nil.
    func test_getCurrentPlayback_throughSyncClientProtocol_returnsDecodedState() async throws {
        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200,
                httpVersion: nil, headerFields: nil
            )!
            return (self.activeStateBody.data(using: .utf8)!, response)
        }

        // Upcast to the protocol — this is how every production call site holds
        // the client. The bug only manifests through the witness table.
        let syncClient: any SyncClient = client

        let state = try await syncClient.getCurrentPlayback()

        // The no-op default makes NO network request and returns nil. The real
        // implementation requests /playback/current and decodes the body.
        XCTAssertTrue(
            MockURLProtocol.requestedPaths.contains("/api/yourpods/playback/current"),
            "getCurrentPlayback() through the protocol must reach the network — got requests: \(MockURLProtocol.requestedPaths)"
        )
        let unwrapped = try XCTUnwrap(
            state,
            "getCurrentPlayback() through `any SyncClient` returned nil — it dispatched to the no-op default instead of the real implementation"
        )
        XCTAssertEqual(unwrapped.episodeUrl, "https://traffic.megaphone.fm/VMP5240459148.mp3")
        XCTAssertEqual(unwrapped.podcastUrl, "https://feeds.megaphone.fm/profgmarkets")
        XCTAssertEqual(unwrapped.nowPlaying, true)
        XCTAssertEqual(unwrapped.completed, false)
        XCTAssertEqual(Int(unwrapped.positionSec), 975)
    }

    /// `getPlaybackState(episodeUrl:)` is a `SyncClient` requirement (the loaded-episode reconcile reads the loaded
    /// episode's own row). `YourPodsProClient`'s method must witness it exactly: any difference in label,
    /// `async`, `throws` or optionality silently binds the protocol extension's `nil` default instead,
    /// and the read vanishes. Same failure as `getCurrentPlayback`, so the same upcast.
    func test_getPlaybackState_throughAnySyncClient_reachesTheRealClient() async throws {
        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200,
                httpVersion: nil, headerFields: nil
            )!
            return (self.episodeRowBody.data(using: .utf8)!, response)
        }

        let syncClient: any SyncClient = client
        let state = try await syncClient.getPlaybackState(
            episodeUrl: "https://traffic.megaphone.fm/VMP5240459148.mp3"
        )

        XCTAssertTrue(
            MockURLProtocol.requestedPaths.contains("/api/yourpods/playback/current"),
            "getPlaybackState(episodeUrl:) through the protocol must reach the network - got requests: \(MockURLProtocol.requestedPaths)"
        )
        XCTAssertTrue(
            MockURLProtocol.requestedQueries.contains { $0.contains("episodeUrl=") },
            "the read must be scoped to the episode - got queries: \(MockURLProtocol.requestedQueries)"
        )
        let unwrapped = try XCTUnwrap(
            state,
            "getPlaybackState(episodeUrl:) through `any SyncClient` returned nil - it dispatched to the no-op default instead of the real implementation"
        )
        XCTAssertEqual(unwrapped.clientUpdatedAt, "2026-10-22T10:00:00.000Z")
        XCTAssertEqual(unwrapped.version, 7)
    }
}

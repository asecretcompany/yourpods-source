import XCTest
@testable import YourPods

/// Decode-direction wire pin for `GET /api/yourpods/sync-conflicts`.
///
/// The handler builds its two arrays from anonymous structs:
///
/// ```go
/// type positionConflict struct {
///     EpisodeURL      string  `json:"episodeUrl"`
///     EpisodeGUID     *string `json:"episodeGuid,omitempty"`
///     PodcastURL      string  `json:"podcastUrl"`
///     LocalPosition   float64 `json:"localPosition"`
///     ServerPosition  float64 `json:"serverPosition"`
///     Duration        float64 `json:"duration"`
///     OccurrenceCount int     `json:"occurrenceCount"`
///     UpdatedAt       string  `json:"updatedAt"`
///     EpisodeTitle    string  `json:"episodeTitle,omitempty"`
///     PodcastTitle    string  `json:"podcastTitle,omitempty"`
///     ArtURL          string  `json:"artUrl,omitempty"`
/// }
///
/// type urlRewrite struct {
///     OldURL          string `json:"oldUrl"`
///     NewURL          string `json:"newUrl"`
///     OccurrenceCount int    `json:"occurrenceCount"`
///     UpdatedAt       string `json:"updatedAt"`
/// }
/// ```
///
/// `ProServerConflict` was declared against a shape the server has never
/// emitted — verified across every revision of the handler, which has had
/// `localPosition`/`serverPosition`/`updatedAt` from the first commit and no
/// `id` in any of them. Four separate defects, none of them casing:
///
/// 1. **A non-optional `id: Int` for a key that does not exist.** Every
///    non-empty response threw `keyNotFound("id")`, which
///    `ProSyncOrchestrator` step 5f catches and logs — so server conflicts
///    were silently absent, not visibly broken.
/// 2. **`urlRewrites` decoded with the *position-conflict* model**, which
///    additionally requires `episodeUrl`. The rewrite items carry
///    `oldUrl`/`newUrl` and neither `id` nor `episodeUrl`, so that array could
///    never decode either.
/// 3. **Wrong names on two more fields**: `devicePosition` for the server's
///    `localPosition`, `createdAt` for its `updatedAt`. Both underscore-free,
///    so `.convertFromSnakeCase` left them alone and no casing sweep could see
///    them; both would have decoded as `nil` even once `id` was fixed.
/// 4. **Wrong JSON types**: `localPosition`/`serverPosition`/`duration` are Go
///    `float64` and marshal with a decimal part whenever the stored position
///    has one. Decoding those into `Int?` throws `typeMismatch` — a present
///    key of the wrong type is an error, not a `nil`.
///
/// Because the fetch threw, everything downstream of it was unreachable: the
/// Sync Conflicts sheet never showed a server-side position conflict, the
/// URL-rewrite prompt never showed a server-side rewrite, and neither
/// `resolveConflict` nor `resolveUrlRewrite` could be invoked at all
/// — their only call paths are gated on data from this response.
///
/// These tests drive the REAL client method through a stubbed `URLProtocol`
/// with the handler's own response shape. A test that decodes an invented
/// fixture proves only that the fixture matches the model — which is exactly
/// how `YourPodsProClientConflictTests` stayed green while feeding itself
/// `{"id": 1, …, "devicePosition": 120, …, "createdAt": …}`, a body the server
/// has never produced.
@MainActor
final class ProSyncConflictsWireFormatTests: XCTestCase {

    // MARK: - Mock URLProtocol

    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var requestURLs: [URL] = []
        nonisolated(unsafe) static var responseStatusCode = 200
        nonisolated(unsafe) static var responseBody = Data("{}".utf8)

        static func reset() {
            requestURLs = []
            responseStatusCode = 200
            responseBody = Data("{}".utf8)
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if let url = request.url { Self.requestURLs.append(url) }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: Self.responseStatusCode,
                httpVersion: nil, headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var session: URLSession!
    private var client: YourPodsProClient!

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

    // MARK: - Fixtures

    /// The handler's own output shape, field for field, with fractional
    /// positions — which is what a `float64` seconds column marshals to
    /// whenever the stored position is not a whole second.
    private static let serverBody = """
    {
      "conflicts": [
        {
          "episodeUrl": "https://e.test/ep1.mp3",
          "episodeGuid": "guid-ep-1",
          "podcastUrl": "https://f.test/feed.xml",
          "localPosition": 120.5,
          "serverPosition": 300.25,
          "duration": 3600.75,
          "occurrenceCount": 2,
          "updatedAt": "2026-07-24T10:00:00Z",
          "episodeTitle": "Episode One",
          "podcastTitle": "The Feed",
          "artUrl": "https://f.test/art.jpg"
        }
      ],
      "urlRewrites": [
        {
          "oldUrl": "https://old.cdn.test/feed.xml",
          "newUrl": "https://new.cdn.test/feed.xml",
          "occurrenceCount": 1,
          "updatedAt": "2026-07-24T10:00:00Z"
        }
      ],
      "total": 2
    }
    """

    private func stub(_ body: String) {
        MockURLProtocol.responseBody = Data(body.utf8)
    }

    // MARK: - The response the handler actually sends

    func test_getSyncConflicts_decodesTheHandlersRealPositionConflict() async throws {
        stub(Self.serverBody)

        let response = try await client.getSyncConflicts()

        XCTAssertEqual(response.total, 2)
        XCTAssertEqual(
            response.conflicts.count, 1,
            """
            The handler's real position-conflict item must decode. It carries no \
            'id' key — no revision of the server's conflicts handler has ever emitted one — so a \
            non-optional id made every non-empty response throw keyNotFound, which \
            ProSyncOrchestrator step 5f catches and logs.
            """
        )
        let conflict = try XCTUnwrap(response.conflicts.first)
        XCTAssertEqual(conflict.episodeUrl, "https://e.test/ep1.mp3")
        XCTAssertEqual(conflict.episodeGuid, "guid-ep-1")
        XCTAssertEqual(conflict.podcastUrl, "https://f.test/feed.xml")
        XCTAssertEqual(
            conflict.localPosition, 120.5,
            """
            The device-side position arrives as json:"localPosition", a float64. \
            The model read 'devicePosition' — an underscore-free name that \
            .convertFromSnakeCase leaves untouched, so it decoded nil and every \
            surfaced conflict would have offered position 0 as the local choice.
            """
        )
        XCTAssertEqual(conflict.serverPosition, 300.25)
        XCTAssertEqual(conflict.duration, 3600.75)
        XCTAssertEqual(conflict.occurrenceCount, 2)
        XCTAssertEqual(
            conflict.updatedAt, "2026-07-24T10:00:00Z",
            "the timestamp key is 'updatedAt'; the model read 'createdAt', which the server has never sent"
        )
        XCTAssertEqual(
            conflict.episodeTitle, "Episode One",
            """
            The server enriches conflicts with episode/podcast metadata precisely \
            so clients stop showing raw hashed filenames. \
            The model had no field for any of it.
            """
        )
        XCTAssertEqual(conflict.podcastTitle, "The Feed")
        XCTAssertEqual(conflict.artUrl, "https://f.test/art.jpg")
    }

    func test_getSyncConflicts_decodesTheHandlersRealUrlRewrite() async throws {
        stub(Self.serverBody)

        let response = try await client.getSyncConflicts()

        XCTAssertEqual(
            response.urlRewrites.count, 1,
            """
            URL rewrites are their own shape — {oldUrl, newUrl, occurrenceCount, \
            updatedAt}. Decoding them with the position-conflict model additionally \
            demanded 'episodeUrl', which the rewrite item does not carry.
            """
        )
        let rewrite = try XCTUnwrap(response.urlRewrites.first)
        XCTAssertEqual(
            rewrite.oldUrl, "https://old.cdn.test/feed.xml",
            """
            'oldUrl' arrives already stripped of the server's internal \
            "url_rewrite:" prefix — the handler slices it off before marshalling. \
            The client reconstructed the old URL by string-replacing that prefix out \
            of a field named 'episodeUrl' that is not in the payload.
            """
        )
        XCTAssertEqual(rewrite.newUrl, "https://new.cdn.test/feed.xml")
        XCTAssertEqual(rewrite.occurrenceCount, 1)
        XCTAssertEqual(rewrite.updatedAt, "2026-07-24T10:00:00Z")
    }

    /// The `omitempty` fields really are omitted when the server has no
    /// enrichment for a conflict, so every one of them must be optional.
    func test_getSyncConflicts_decodesAConflictWithEveryOmitemptyFieldAbsent() async throws {
        stub("""
        {
          "conflicts": [
            {
              "episodeUrl": "https://e.test/bare.mp3",
              "podcastUrl": "https://f.test/feed.xml",
              "localPosition": 0,
              "serverPosition": 0,
              "duration": 0,
              "occurrenceCount": 1,
              "updatedAt": "2026-07-24T10:00:00Z"
            }
          ],
          "urlRewrites": [],
          "total": 1
        }
        """)

        let response = try await client.getSyncConflicts()
        let conflict = try XCTUnwrap(response.conflicts.first)
        XCTAssertNil(conflict.episodeGuid)
        XCTAssertNil(conflict.episodeTitle)
        XCTAssertNil(conflict.podcastTitle)
        XCTAssertNil(conflict.artUrl)
    }

    /// The no-external-links early return, which is what most accounts get.
    func test_getSyncConflicts_decodesTheEmptyEnvelope() async throws {
        stub(#"{"conflicts": [], "urlRewrites": [], "total": 0}"#)

        let response = try await client.getSyncConflicts()
        XCTAssertTrue(response.conflicts.isEmpty)
        XCTAssertTrue(response.urlRewrites.isEmpty)
        XCTAssertEqual(response.total, 0)
    }

    func test_getSyncConflicts_getsTheSyncConflictsEndpoint() async throws {
        stub(#"{"conflicts": [], "urlRewrites": [], "total": 0}"#)
        _ = try await client.getSyncConflicts()

        XCTAssertEqual(MockURLProtocol.requestURLs.count, 1)
        let url = try XCTUnwrap(MockURLProtocol.requestURLs.first)
        XCTAssertEqual(url.path, "/api/yourpods/sync-conflicts")
    }

    // MARK: - What the orchestrator does with the decoded rows

    /// The decode is only half the fix. `mergedServerPositionConflicts` is what
    /// turns a decoded row into a sheet entry, and the fields it reads are the
    /// ones the model was getting wrong — so a decode-only fix would surface
    /// conflicts offering position 0 with no title.
    func test_mergedServerPositionConflicts_carriesThePositionsAndMetadataTheServerSent() async throws {
        stub(Self.serverBody)
        let response = try await client.getSyncConflicts()

        let merged = ProSyncOrchestrator.mergedServerPositionConflicts(
            local: [], server: response.conflicts
        )

        XCTAssertEqual(merged.count, 1)
        let conflict = try XCTUnwrap(merged.first)
        XCTAssertEqual(
            conflict.localPosition, 120,
            "the sheet's 'this device' choice comes from the server's localPosition, not from 0"
        )
        XCTAssertEqual(conflict.serverPosition, 300)
        XCTAssertEqual(conflict.totalDuration, 3600)
        XCTAssertEqual(conflict.occurrenceCount, 2)
        XCTAssertEqual(
            conflict.episodeTitle, "Episode One",
            "the server's enrichment is why the sheet shows a title instead of a hashed filename"
        )
        XCTAssertEqual(conflict.podcastTitle, "The Feed")
        XCTAssertEqual(conflict.artworkUrl, "https://f.test/art.jpg")
        XCTAssertTrue(
            conflict.isServerOriginated,
            """
            The resolution push in EpisodeActionSyncService is gated on this flag: \
            without it the user's choice is applied locally, the server row is never \
            deleted, and the same conflict re-prompts on every subsequent sync. It \
            used to be gated on a server conflict id — a field this endpoint has \
            never sent.
            """
        )
    }

    /// The GUID the server sends is a real episode GUID, and passing it through
    /// is what lets local resolution find the episode at all. When the server
    /// has none, the episode URL stands in — which `resolveConflict` then
    /// withholds from the wire so COALESCE cannot overwrite a stored GUID.
    func test_mergedServerPositionConflicts_prefersTheServersGuid_andFallsBackToTheEpisodeUrl() async throws {
        stub(Self.serverBody)
        let withGuid = try await client.getSyncConflicts()
        XCTAssertEqual(
            ProSyncOrchestrator.mergedServerPositionConflicts(local: [], server: withGuid.conflicts)
                .first?.episodeGuid,
            "guid-ep-1"
        )

        MockURLProtocol.reset()
        stub("""
        {
          "conflicts": [
            {"episodeUrl": "https://e.test/bare.mp3", "podcastUrl": "https://f.test/feed.xml",
             "localPosition": 0, "serverPosition": 0, "duration": 0,
             "occurrenceCount": 1, "updatedAt": "2026-07-24T10:00:00Z"}
          ],
          "urlRewrites": [], "total": 1
        }
        """)
        let withoutGuid = try await client.getSyncConflicts()
        XCTAssertEqual(
            ProSyncOrchestrator.mergedServerPositionConflicts(local: [], server: withoutGuid.conflicts)
                .first?.episodeGuid,
            "https://e.test/bare.mp3",
            "with no server GUID the episode URL stands in, as it always has"
        )
    }
}

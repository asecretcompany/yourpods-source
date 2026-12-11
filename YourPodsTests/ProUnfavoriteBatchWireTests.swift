import XCTest
@testable import YourPods

/// Wire pin for the batch form of `POST /api/yourpods/episodes/unfavorite`, against the server's own fixture.
///
/// The drain unstarred one episode per request: a back catalogue un-starred at once was hundreds of requests into the
/// bucket the whole household shares. The handler takes a single object or an array, like `/episodes/favorite`.
/// The server decodes each item as:
///
/// ```go
/// type episodeRef struct {
///     EpisodeURL string `json:"episodeUrl"`
///     ...
/// }
/// ```
///
/// The body is held against `episodes-unfavorite-request.json` (the server's fixture, vendored in
/// `Fixtures/`) through the real `YourPodsProClient.unfavoriteEpisodes(_:)`, held as `any SyncClient`. The fixture is
/// hand-written by the server side. Its note says the handler "reads `episodeUrl` only": `podcastUrl` and the display
/// metadata a star carries are ignored there, "so a client may send the same episodeRef shape it stars with". This client
/// sends the address alone, so those three keys of the fixture's items are allowed to be missing from what it sent
/// (`allowedMissingKeys`), and `episodeUrl`, the one key the handler reads, must equal the fixture's item for item.
///
/// `SyncClient` carries a default `unfavoriteEpisodes` that loops the singular call, so a signature that stops
/// witnessing the requirement does not fail to compile and does not fail to work: it silently goes back to one request
/// per episode. Every test calls through `any SyncClient` and counts requests for that reason.
@MainActor
final class ProUnfavoriteBatchWireTests: XCTestCase {

    /// The keys of the fixture's items the handler does not read, so the client may leave them out.
    private static let ignoredByTheHandler: Set<String> = ["podcastUrl", "episodeGuid", "title"]

    private var client: (any SyncClient)!

    override func setUp() async throws {
        try await super.setUp()
        CapturingURLProtocol.reset()
        client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                   session: CapturingURLProtocol.session())
    }

    override func tearDown() async throws {
        CapturingURLProtocol.reset()
        client = nil
        try await super.tearDown()
    }

    /// The fixture's `canonical` body: an array of two items, the second carrying the metadata the handler ignores.
    private func canonicalItems() throws -> [[String: Any]] {
        let items = try XCTUnwrap(ServerFixtures.object("episodes-unfavorite-request")["canonical"] as? [[String: Any]],
                                  "episodes-unfavorite-request.json has no canonical array")
        XCTAssertEqual(items.count, 2)
        return items
    }

    /// The server's own example of this body, through the real client: sent to the fixture's method and path, an array with
    /// one item per address, each equal to the fixture's item on `episodeUrl` and carrying nothing else (key order aside).
    func test_unfavoriteEpisodes_encodesTheFixturesCanonical() async throws {
        let canonical = try canonicalItems()
        let urls = try canonical.map { try XCTUnwrap($0["episodeUrl"] as? String, "a fixture item without episodeUrl") }

        try await client.unfavoriteEpisodes(urls)

        try CapturingURLProtocol.assertSentToFixtureEndpoint("episodes-unfavorite-request", from: "unfavoriteEpisodes(_:)")
        XCTAssertEqual(CapturingURLProtocol.requests.count, 1)
        let sent = try CapturingURLProtocol.sentArray(from: "unfavoriteEpisodes(_:)")
        XCTAssertEqual(sent.count, canonical.count)
        for (item, expected) in zip(sent, canonical) {
            ServerFixtures.assertMatchesCanonical(item, expected, allowedMissingKeys: Self.ignoredByTheHandler)
            XCTAssertEqual(Set(item.keys), ["episodeUrl"], "the client sends the address and nothing the handler ignores")
        }
    }

    /// 450 URLs go up as 200, 200 and 50, each an array of objects with exactly the key `episodeUrl`, and the batches
    /// reassemble to the original list in order. Through `any SyncClient`: a fall to the default would send 450.
    func test_unfavoriteEpisodes_throughAnySyncClient_sends200PerRequest() async throws {
        let urls = (1...450).map { "https://cdn.example.com/ep\($0).mp3" }

        try await client.unfavoriteEpisodes(urls)

        let requests = CapturingURLProtocol.requests
        XCTAssertEqual(requests.count, 3, "450 unstars must go up as 3 requests; the default would send 450")
        for index in requests.indices {
            try CapturingURLProtocol.assertSentToFixtureEndpoint("episodes-unfavorite-request", index, from: "unfavoriteEpisodes(_:)")
        }
        let batches = try requests.indices.map { try CapturingURLProtocol.sentArray($0, from: "unfavoriteEpisodes(_:)") }
        XCTAssertEqual(batches.map(\.count), [200, 200, 50])
        XCTAssertTrue(batches.joined().allSatisfy { Set($0.keys) == ["episodeUrl"] },
                      "exactly the camelCase key the handler reads: a snake_case key zero-fills it and the batch answers 400")
        XCTAssertEqual(batches.joined().compactMap { $0["episodeUrl"] as? String }, urls,
                       "the chunks must reassemble to the original list, in order")
    }

    func test_unfavoriteEpisodes_withNoUrls_sendsNoRequest() async throws {
        try await client.unfavoriteEpisodes([])

        XCTAssertTrue(CapturingURLProtocol.requests.isEmpty)
    }
}

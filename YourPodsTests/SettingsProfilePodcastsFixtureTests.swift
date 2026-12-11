import XCTest
@testable import YourPods

/// The real `YourPodsProClient` reading the server's own `GET /settings/profile/podcasts` answer,
/// `settings-profile-podcasts-response.json` (vendored in `Fixtures/`).
///
/// The fixture is hand-written by the server side and pinned there by `TestContract_SettingsProfilePodcastsResponseFixture`:
/// a row with values and a key this build has never heard of, then a row whose every key was cleared (`payload: {}`, which
/// stays and reads as "no per-podcast values", not as an error), newest first, and a `timestamp` that is the newest
/// `updatedAt` delivered. The fixture is served to the client by a stub transport, through `any SyncClient`: a
/// `pullPodcastSettingsPage` that stopped witnessing the requirement would fall to the protocol's default, which answers
/// no cursor, and the cursor test fails on that rather than skipping.
///
/// Expectations come from the fixture where the fixture states them (row count, order, keys, the cursor), and are pinned
/// literally where the test is about how a value decodes (`1.25` is a double, `true` a bool).
@MainActor
final class SettingsProfilePodcastsFixtureTests: XCTestCase {

    private static let fixtureName = "settings-profile-podcasts-response"
    private var client: (any SyncClient)!

    override func setUp() async throws {
        try await super.setUp()
        CapturingURLProtocol.reset(responseBody: try ServerFixtures.data(Self.fixtureName))
        client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                   session: CapturingURLProtocol.session())
    }

    override func tearDown() async throws {
        CapturingURLProtocol.reset()
        client = nil
        try await super.tearDown()
    }

    private func fixtureRows() throws -> [[String: Any]] {
        try XCTUnwrap(ServerFixtures.object(Self.fixtureName)["settings"] as? [[String: Any]], "the fixture has no settings array")
    }

    private func fixtureTimestamp() throws -> String {
        try XCTUnwrap(ServerFixtures.object(Self.fixtureName)["timestamp"] as? String, "the fixture has no timestamp")
    }

    // MARK: - A full pull

    /// Every row of the fixture comes back, in the order served (newest first), each under its feed URL exactly as written,
    /// with its `updatedAt`, and the payload's keys and values, an unknown key included.
    func test_aFullPull_decodesEveryRowOfTheFixture() async throws {
        let rows = try fixtureRows()

        let page = try await client.pullPodcastSettingsPage(profileName: "yourpodspro", since: nil)

        XCTAssertEqual(page.settings.count, rows.count)
        XCTAssertEqual(page.settings.map(\.podcastUrl), rows.compactMap { $0["podcastUrl"] as? String },
                       "the rows keep the order the server sent (newest first) and the feed URL exactly as written")
        XCTAssertEqual(page.settings.map(\.updatedAt), rows.compactMap { $0["updatedAt"] as? String })
        for (decoded, row) in zip(page.settings, rows) {
            let payload = try XCTUnwrap(row["payload"] as? [String: Any], "a fixture row without a payload object")
            XCTAssertEqual(Set(decoded.resolvedPayload.keys), Set(payload.keys), "\(decoded.podcastUrl): the payload's keys")
        }

        let values = try XCTUnwrap(page.settings.first, "no first row").resolvedPayload
        XCTAssertEqual(values["playbackSpeed"], .double(1.25))
        XCTAssertEqual(values["archiveOnComplete"], .bool(true))
        XCTAssertEqual(values["futureKey"], .string("preserved"), "a key this build has never heard of is carried through")
    }

    /// A row whose every key was cleared stays in the answer as `payload: {}`. It decodes as an empty payload, not as a
    /// missing one and not as a dropped row: "no per-podcast values", which is how a cleared podcast reads.
    func test_aClearedRow_staysAsAnEmptyPayload() async throws {
        let page = try await client.pullPodcastSettingsPage(profileName: "yourpodspro", since: nil)

        let cleared = try XCTUnwrap(page.settings.last, "no last row")
        XCTAssertEqual(cleared.podcastUrl, "https://feeds.example.com/the-long-road.xml")
        XCTAssertEqual(cleared.payload, [:], "payload: {} is an empty object, not an absent one")
        XCTAssertTrue(cleared.resolvedPayload.isEmpty)
    }

    /// The `timestamp` is the cursor: it comes back exactly as the server wrote it, ready to echo as `?since=`,
    /// and is the newest `updatedAt` delivered.
    func test_theCursor_isTheFixturesTimestamp_exactlyAsReceived() async throws {
        let timestamp = try fixtureTimestamp()

        let page = try await client.pullPodcastSettingsPage(profileName: "yourpodspro", since: nil)

        XCTAssertEqual(page.timestamp, timestamp)
        XCTAssertEqual(page.timestamp, page.settings.first?.updatedAt, "the newest updatedAt delivered")
    }

    // MARK: - The request

    /// A full pull is a GET of the partition, with no `since` (the profile is read from the query).
    func test_aFullPull_asksForTheProfile_withNoSince() async throws {
        _ = try await client.pullPodcastSettingsPage(profileName: "yourpodspro", since: nil)

        let request = try XCTUnwrap(CapturingURLProtocol.requests.first, "pullPodcastSettingsPage(profileName:since:) never reached the network")
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.path, "/api/yourpods/settings/profile/podcasts")
        XCTAssertEqual(request.query, "profileName=yourpodspro")
        XCTAssertTrue(request.body.isEmpty, "a body is never read on a GET")
    }

    /// The cursor goes back verbatim as `?since=`: the delta is inclusive and read as RFC 3339, so the value
    /// reaches the server unchanged once the query is decoded.
    func test_theCursor_goesBackVerbatimAsSince() async throws {
        let timestamp = try fixtureTimestamp()
        let page = try await client.pullPodcastSettingsPage(profileName: "yourpodspro", since: nil)

        _ = try await client.pullPodcastSettingsPage(profileName: "yourpodspro", since: page.timestamp)

        XCTAssertEqual(CapturingURLProtocol.requests.count, 2)
        let query = try XCTUnwrap(CapturingURLProtocol.requests.last?.query, "the delta pull sent no query")
        let items = URLComponents(string: "?\(query)")?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "profileName" }?.value, "yourpodspro")
        XCTAssertEqual(items.first { $0.name == "since" }?.value, timestamp, "the cursor is echoed unchanged")
    }
}

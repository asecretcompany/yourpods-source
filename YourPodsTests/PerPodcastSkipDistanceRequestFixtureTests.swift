import XCTest
@testable import YourPods

/// The per-podcast skip distances, sent by the real `YourPodsProClient` and compared with the server's request fixture
/// `settings-profile-podcasts-request.json` (vendored byte for byte from the server; see its `.provenance.json`). iOS sends both shapes the handler accepts: Pro sync's batch
/// (`pushPodcastSettingsBatch`, `items[]`, from `ProSyncOrchestrator`) and the single form (`pushPodcastSetting`). Both go
/// through `any SyncClient`, so a signature that stopped witnessing the requirement would send nothing and fail here.
///
/// The payloads come from production code, not from literals: a set override through `PodcastSettings.toServerPayload()`, and a
/// cleared one through `PodcastSettingsPushPayload.forPush`, which is what turns a reset into the explicit `null`.
@MainActor
final class PerPodcastSkipDistanceRequestFixtureTests: XCTestCase {

    private static let fixture = "settings-profile-podcasts-request"
    private static let endpoint = "/api/yourpods/settings/profile/podcasts"

    private struct StubAuthProvider: AuthProvider {
        var isAuthenticated: Bool { true }
        var currentUserEmail: String? { "test@example.com" }
        func signIn(email: String, password: String) async throws -> String { "stub-token" }
        func createUser(email: String, password: String) async throws -> String { "stub-token" }
        func getValidToken() async throws -> String { "stub-token" }
        func signOut() async {}
    }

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

    // MARK: - Payloads, from production code

    /// A show set to 60 forward and 20 back.
    private static var setPayload: [String: AnyCodableValue] {
        var settings = PodcastSettings()
        settings.skipForwardSeconds = 60
        settings.skipBackwardSeconds = 20
        return settings.toServerPayload()
    }

    /// A show whose 60-second forward override was set back to Global Setting, after the server had confirmed the 60.
    private static var resetPayload: [String: AnyCodableValue] {
        PodcastSettingsPushPayload.forPush(current: PodcastSettings().toServerPayload(),
                                           lastPushed: ["skipForwardSec": .int(60)],
                                           clearable: PodcastSettings.syncedWireKeys)
    }

    // MARK: - Helpers

    private func expected(_ key: String) throws -> [String: Any] {
        try XCTUnwrap(ServerFixtures.object(Self.fixture)[key] as? [String: Any], "\(Self.fixture).json has no \(key) object")
    }

    private func string(_ object: [String: Any], _ key: String) throws -> String {
        try XCTUnwrap(object[key] as? String, "the fixture has no string \(key)")
    }

    /// The one request went to the per-podcast endpoint as a PATCH, its body equals `key` (parsed, key order ignored), and the
    /// raw bytes carry each distance as a JSON integer (`60`, never `60.0`).
    private func assertSent(equals key: String, from method: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let request = try XCTUnwrap(CapturingURLProtocol.requests.first, "\(method) never reached the network", file: file, line: line)
        XCTAssertEqual(CapturingURLProtocol.requests.count, 1, file: file, line: line)
        XCTAssertEqual(request.method, "PATCH", file: file, line: line)
        XCTAssertEqual(request.path, Self.endpoint, file: file, line: line)
        let sent = try CapturingURLProtocol.sentObject(from: method, file: file, line: line)
        let canonical = try expected(key)
        XCTAssertTrue(ServerFixtures.jsonValuesEqual(sent, canonical), "\(method): sent \(sent), the fixture's \(key) is \(canonical)",
                      file: file, line: line)
        let raw = String(decoding: try CapturingURLProtocol.sentBody(from: method, file: file, line: line), as: UTF8.self)
        XCTAssertFalse(raw.contains("60.0") || raw.contains("20.0"), "a distance went out as a fraction: \(raw)", file: file, line: line)
    }

    // MARK: - Tests

    /// `canonical`: Pro sync's batch, one show set and another reset, in one PATCH.
    func test_batch_encodesCanonical() async throws {
        let body = try expected("canonical")
        let items = try XCTUnwrap(body["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 2)
        try await client.pushPodcastSettingsBatch(profileName: try string(body, "profileName"), items: [
            (podcastUrl: try string(items[0], "podcastUrl"), payload: Self.setPayload),
            (podcastUrl: try string(items[1], "podcastUrl"), payload: Self.resetPayload),
        ])
        try assertSent(equals: "canonical", from: "pushPodcastSettingsBatch(profileName:items:)")
    }

    /// `canonicalSingle`: the single form, a show set.
    func test_single_encodesCanonicalSingle() async throws {
        let body = try expected("canonicalSingle")
        try await client.pushPodcastSetting(profileName: try string(body, "profileName"),
                                            podcastUrl: try string(body, "podcastUrl"), payload: Self.setPayload)
        try assertSent(equals: "canonicalSingle", from: "pushPodcastSetting(profileName:podcastUrl:payload:)")
    }

    /// `canonicalSingleReset`: the single form, a reset. The null must arrive as JSON `null`: dropped, it would leave the old
    /// value on the server, because the per-podcast merge is additive.
    func test_singleReset_encodesCanonicalSingleReset() async throws {
        let body = try expected("canonicalSingleReset")
        try await client.pushPodcastSetting(profileName: try string(body, "profileName"),
                                            podcastUrl: try string(body, "podcastUrl"), payload: Self.resetPayload)
        try assertSent(equals: "canonicalSingleReset", from: "pushPodcastSetting(profileName:podcastUrl:payload:)")
    }
}

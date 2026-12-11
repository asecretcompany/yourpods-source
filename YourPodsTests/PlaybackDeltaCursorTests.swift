/// Delta-cursor tests for `GET /playback/recent`, per the sync contract.
///
/// Two defects, one fix. The server parses `?since=` as **RFC3339 only** and silently
/// serves a full sync for anything else, so iOS — which sent a Unix integer — has never
/// received a real delta (≈194 KB per poll observed in the field). And on the Pro path
/// `getEpisodeActionsWithHiddenChanges` discarded the response's `timestamp`, leaving
/// `EpisodeActionSyncService` to advance its cursor from `max(action.timestamp)` —
/// values stamped by whichever *client* wrote the action. The moment the server's parser
/// accepts our cursor, a device whose clock runs ahead would starve itself of changes.
///
/// The sync contract: "Clients get a real delta today by passing back the RFC3339
/// `timestamp` from the previous response." So the cursor is the server's own token,
/// round-tripped verbatim and never derived from a client clock.
///
/// These drive the real `YourPodsProClient` through a stubbed session, because
/// `EpisodeActionSyncService` branches on the concrete Pro type — a protocol mock would
/// silently take the gPodder path and prove nothing.
import SwiftData
import XCTest
@testable import YourPods

@MainActor
final class PlaybackDeltaCursorTests: XCTestCase {

    /// The token the server hands back. Deliberately carries fractional seconds and a
    /// `Z` offset — the shape the cursor must survive intact.
    private static let serverToken = "2026-07-30T01:28:30.674Z"

    /// An action stamped by a client whose clock runs years fast. Today's cursor logic
    /// adopts this; a server-token cursor must ignore it entirely.
    private static let skewedClientStamp = "2030-01-01T00:00:00Z"

    // MARK: - Mock URLProtocol

    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var requestedURLs: [URL] = []
        nonisolated(unsafe) static var body = Data()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if let url = request.url { Self.requestedURLs.append(url) }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200,
                httpVersion: nil, headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var container: ModelContainer!
    private var context: ModelContext!
    private var client: YourPodsProClient!
    private var service: EpisodeActionSyncService!
    private let profileId = "test-profile-cursor"

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.requestedURLs = []
        MockURLProtocol.body = Self.recentResponseJSON()
        UserDefaults.standard.removeObject(forKey: "lastEpisodeActionSync_\(profileId)")
        UserDefaults.standard.removeObject(forKey: "lastEpisodeActionSyncToken_\(profileId)")

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockURLProtocol.self]
        client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: URLSession(configuration: sessionConfig)
        )

        let proClient = client!
        let pid = profileId
        service = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [] },
            syncClientProvider: { proClient },
            profileIdProvider: { pid },
            deviceIdProvider: { "test-device" },
            outboxFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("cursor-outbox-\(UUID().uuidString).json"),
            completionOutboxFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("cursor-completions-\(UUID().uuidString).json")
        )
        service.setSyncStore(nil)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "lastEpisodeActionSync_\(profileId)")
        UserDefaults.standard.removeObject(forKey: "lastEpisodeActionSyncToken_\(profileId)")
        MockURLProtocol.requestedURLs = []
        service = nil
        client = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private static func recentResponseJSON() -> Data {
        let json = """
        {
          "states": [
            {
              "podcastUrl": "https://example.com/feed.xml",
              "episodeUrl": "https://example.com/ep-1.mp3",
              "episodeGuid": "ep-1",
              "positionSec": 100,
              "durationSec": 3600,
              "updatedAt": "\(skewedClientStamp)",
              "completed": false,
              "hidden": false
            }
          ],
          "timestamp": "\(serverToken)"
        }
        """
        return Data(json.utf8)
    }

    private var recentRequests: [URL] {
        MockURLProtocol.requestedURLs.filter { $0.path.hasSuffix("/playback/recent") }
    }

    // MARK: - Parse

    /// The response's `timestamp` is the cursor. It was being decoded and thrown away.
    func test_parseRecentResponse_extractsServerTimestampToken() throws {
        let parsed = try YourPodsProClient.parseRecentResponse(Self.recentResponseJSON())

        XCTAssertEqual(parsed.serverToken, Self.serverToken,
                       "The server's RFC3339 timestamp must be surfaced — it is the only cursor that is not derived from a client clock")
    }

    // MARK: - Round trip

    /// THE REGRESSION. After one sync, the next request must carry the server's
    /// own token — not a value derived from `max(action.timestamp)`, which is stamped by
    /// whichever client wrote the action and can sit arbitrarily far in the future.
    func test_pull_sendsServerToken_notClientStampedActionTimestamp() async throws {
        _ = try await service.syncEpisodeActions(force: false)
        // A pull holds the token; the orchestrator commits it once the window's changes
        // have been applied. Without this the cursor never advances — which is the point
        // of DeltaCursorCommitTests, and would make the assertion below untestable here.
        service.commitCursorToken()
        _ = try await service.syncEpisodeActions(force: false)

        XCTAssertEqual(recentRequests.count, 2, "Both syncs must have hit /playback/recent")

        let secondQuery = recentRequests[1].query ?? ""
        XCTAssertTrue(secondQuery.contains("since="),
                      "The second sync must send a cursor, not request a full sync forever")
        let sent = URLComponents(url: recentRequests[1], resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "since" })?.value

        XCTAssertEqual(sent, Self.serverToken,
                       "The cursor must be the server's RFC3339 token round-tripped verbatim — the server parses ?since= as RFC3339 only and silently full-syncs anything else")
        XCTAssertFalse(secondQuery.contains("1893456000"),
                       "The cursor must not be derived from a client-stamped action timestamp (2030 skew)")
    }

    /// EDGE: with no stored token the first request must omit `since` entirely rather
    /// than invent one — a fabricated cursor could skip changes the server still holds.
    func test_pull_omitsSince_onFirstSyncWithNoStoredToken() async throws {
        _ = try await service.syncEpisodeActions(force: false)

        XCTAssertEqual(recentRequests.count, 1)
        let query = recentRequests[0].query ?? ""
        XCTAssertFalse(query.contains("since="),
                       "A first sync has no cursor to pass back — it must request a full sync by omitting ?since=")
    }

    /// `force` means "re-pull all history", so it must discard a stored cursor.
    func test_pull_omitsSince_whenForced_evenWithStoredToken() async throws {
        _ = try await service.syncEpisodeActions(force: false)
        // The commit is what stores it. Without it this test passes for the wrong reason:
        // there would be no stored cursor for the forced pull to ignore.
        service.commitCursorToken()
        _ = try await service.syncEpisodeActions(force: true)

        XCTAssertEqual(recentRequests.count, 2)
        let forcedQuery = recentRequests[1].query ?? ""
        XCTAssertFalse(forcedQuery.contains("since="),
                       "A forced sync must ignore the stored cursor and pull all history")
    }

    // MARK: - Cursor reset (audit 05.1)

    private func sentSince(_ url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "since" })?.value
    }

    /// Scenario: store recovery deletes the library, so the next pull must be the full one (no `?since=`), not a delta
    /// from the cursor the deleted store had reached. The server never re-serves rows before an echoed cursor.
    func test_pull_omitsSince_afterStoreRecoveryClearsSyncState() async throws {
        _ = try await service.syncEpisodeActions(force: false)
        service.commitCursorToken()
        _ = try await service.syncEpisodeActions(force: false)
        XCTAssertEqual(sentSince(recentRequests[1]), Self.serverToken, "precondition: a committed cursor is echoed")

        YourPodsApp.clearSyncStateForStoreRecovery()
        _ = try await service.syncEpisodeActions(force: false)

        XCTAssertEqual(recentRequests.count, 3)
        XCTAssertNil(sentSince(recentRequests[2]), "the rebuilt store has applied nothing: its first pull is a full sync")
    }

    /// Scenario: a profile is deleted between a pull and its commit. Neither the stored cursor nor the window still
    /// pending in memory may survive, or a profile recreated with the same id starts from a delta.
    func test_pull_omitsSince_afterTheProfileIsDeleted_evenWithAWindowPending() async throws {
        _ = try await service.syncEpisodeActions(force: false)
        service.commitCursorToken()
        _ = try await service.syncEpisodeActions(force: false)
        XCTAssertTrue(service.hasPendingCursorToken, "precondition: the second window is pulled and not yet committed")
        // What `ProSyncOrchestrator.applyPulledWindowAndCommitCursor` holds across its network awaits: the window's own cursor.
        let captured = try XCTUnwrap(service.lastPulledWindow.cursor)

        service.deleteProfileFiles(forProfileId: profileId)
        // The orchestrator resumes from a drain and commits (or escapes a withhold with) the cursor it captured.
        XCTAssertFalse(service.commitCursorToken(matching: captured), "a window pulled before the profile was deleted is not committed")
        for _ in 0..<EpisodeActionSyncService.maxConsecutiveWithheldCommits {
            XCTAssertFalse(service.withholdCursorToken(matching: captured, failedChannels: ["hidden"]), "nor escaped")
        }
        XCTAssertNil(UserDefaults.standard.string(forKey: "lastEpisodeActionSyncToken_\(profileId)"),
                     "the deleted profile's cursor key is not rewritten")
        _ = try await service.syncEpisodeActions(force: false)

        XCTAssertEqual(recentRequests.count, 3)
        XCTAssertNil(sentSince(recentRequests[2]), "a recreated profile must start with a full pull")
    }

    /// The commit refuses a window whose sync no longer owns the profile: another profile is active, or the sync was cancelled.
    /// Refusing is always safe (the window is re-delivered and the applies are idempotent); committing for a profile that is
    /// no longer bound acknowledges rows for a library that is not the one on screen.
    func test_commit_refusesAWindow_whenTheProfileWasSwitched_orTheSyncCancelled() async throws {
        final class ActiveProfile: @unchecked Sendable { var id: String; init(_ id: String) { self.id = id } }
        let active = ActiveProfile(profileId)
        let proClient = client!
        let bound = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [] },
            syncClientProvider: { proClient },
            profileIdProvider: { active.id },
            deviceIdProvider: { "test-device" },
            outboxFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("cursor-outbox-\(UUID().uuidString).json"),
            completionOutboxFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("cursor-completions-\(UUID().uuidString).json")
        )
        bound.setSyncStore(nil)
        let key = "lastEpisodeActionSyncToken_\(profileId)"
        _ = try await bound.syncEpisodeActions(force: false)
        let captured = try XCTUnwrap(bound.lastPulledWindow.cursor)

        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return bound.commitCursorToken(matching: captured)
        }
        let committedWhileCancelled = await cancelled.value
        XCTAssertFalse(committedWhileCancelled, "a cancelled sync commits nothing")
        XCTAssertNil(UserDefaults.standard.string(forKey: key))

        active.id = "another-profile"
        XCTAssertFalse(bound.commitCursorToken(matching: captured), "the window's profile is no longer the active one")
        XCTAssertNil(UserDefaults.standard.string(forKey: key))

        active.id = profileId
        XCTAssertTrue(bound.commitCursorToken(matching: captured), "still bound and live: the commit stands")
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), Self.serverToken)
    }
}

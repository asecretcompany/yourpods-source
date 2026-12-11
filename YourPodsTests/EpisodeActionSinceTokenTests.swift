import XCTest
import SwiftData
@testable import YourPods

/// Tests for the server-returned since token + echo guard.
///
/// Root cause R2: since advancement uses wall-clock time instead of the
/// server-returned timestamp, causing missed or duplicated actions on
/// clock-skewed devices.
@MainActor
final class EpisodeActionSinceTokenTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let testProfileId = "test-since-token"
    private let testDeviceId = "test-device-since"
    private var testOutboxURL: URL!

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)
        testOutboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-since-\(UUID().uuidString).json")
    }

    override func tearDown() async throws {
        clearTestDefaults()
        EpisodeActionWireStub.reset()
        try? FileManager.default.removeItem(at: testOutboxURL)
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        let keys = [
            "activeProfileId",
            "subscriptionUrls_\(testProfileId)",
            "lastSubscriptionSync_\(testProfileId)",
            "lastEpisodeActionSync_\(testProfileId)",
            "episodeActionMap",
            "syncConflictCounts",
        ]
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    }

    // MARK: - Helpers

    private func makeService(
        client: SyncClient? = nil
    ) -> EpisodeActionSyncService {
        EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [weak self] in self?.manager.subscriptions ?? [] },
            syncClientProvider: { client },
            profileIdProvider: { self.testProfileId },
            deviceIdProvider: { self.testDeviceId },
            outboxFileURL: testOutboxURL
        )
    }

    @discardableResult
    private func insertPodcast(url: String = "https://example.com/pod1") -> Podcast {
        let podcast = Podcast(url: url, title: "Test Podcast")
        context.insert(podcast)
        let ep = Episode(
            guid: "ep-1",
            title: "Episode 1",
            audioUrl: "https://example.com/ep-ep-1.mp3",
            pubDate: Date(),
            durationSeconds: 3600,
            podcast: podcast
        )
        context.insert(ep)
        try! context.save()
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()
        return podcast
    }

    // MARK: - 2.1 EpisodeActionsPage

    /// The default extension method should wrap getEpisodeActions with nil timestamp.
    func test_getEpisodeActionsPage_defaultExtension_wrapsWithNilTimestamp() async throws {
        let client = SinceTokenMockSyncClient(
            actions: [makeAction(guid: "a", position: 100)],
            serverTimestamp: nil
        )
        let page = try await client.getEpisodeActionsPage(since: 0)
        XCTAssertEqual(page.actions.count, 1)
        XCTAssertNil(page.serverTimestamp,
                     "Default extension must return nil serverTimestamp")
    }

    // MARK: - 2.2 Since advancement

    /// When the server provides a timestamp, use it verbatim (not wall-clock).
    func test_nextSince_usesServerTimestamp_whenProvided() async throws {
        insertPodcast()
        let serverTs = 999_888_777
        let client = SinceTokenMockSyncClient(
            actions: [makeAction(guid: "ep-1", position: 100)],
            serverTimestamp: serverTs
        )
        let service = makeService(client: client)
        service.loadActionMap()

        _ = try await service.syncEpisodeActions(force: true, strategy: .serverWins)

        let savedSince = UserDefaults.standard.integer(forKey: "lastEpisodeActionSync_\(testProfileId)")
        XCTAssertEqual(savedSince, serverTs,
                       "Since must use server timestamp, not wall-clock")
    }

    /// When the server doesn't provide a timestamp, advance to the newest action timestamp.
    func test_nextSince_advancesToNewestActionTimestamp_whenServerTimestampAbsent() async throws {
        insertPodcast()
        let newestTs = 1_500_000_000
        let client = SinceTokenMockSyncClient(
            actions: [
                makeAction(guid: "ep-1", position: 100, timestamp: 1_400_000_000),
                makeAction(guid: "ep-2", position: 200, timestamp: newestTs),
            ],
            serverTimestamp: nil
        )
        let service = makeService(client: client)
        service.loadActionMap()

        UserDefaults.standard.set(1_300_000_000, forKey: "lastEpisodeActionSync_\(testProfileId)")
        _ = try await service.syncEpisodeActions(force: false, strategy: .serverWins)

        let savedSince = UserDefaults.standard.integer(forKey: "lastEpisodeActionSync_\(testProfileId)")
        XCTAssertEqual(savedSince, newestTs,
                       "Without server timestamp, since must advance to newest action timestamp")
    }

    /// Empty response without server timestamp must not advance since.
    func test_nextSince_doesNotAdvance_whenEmptyResponseWithoutServerTimestamp() async throws {
        insertPodcast()
        let client = SinceTokenMockSyncClient(
            actions: [],
            serverTimestamp: nil
        )
        let service = makeService(client: client)
        service.loadActionMap()

        let originalSince = 1_000_000
        UserDefaults.standard.set(originalSince, forKey: "lastEpisodeActionSync_\(testProfileId)")
        _ = try await service.syncEpisodeActions(force: false, strategy: .serverWins)

        let savedSince = UserDefaults.standard.integer(forKey: "lastEpisodeActionSync_\(testProfileId)")
        XCTAssertEqual(savedSince, originalSince,
                       "Empty response without server timestamp must keep since unchanged")
    }

    // MARK: - 2.3 Echo guard

    /// Pull echo (same position) must not create a conflict.
    func test_pullEcho_samePosition_createsNoConflict() async throws {
        insertPodcast()
        let client = SinceTokenMockSyncClient(
            actions: [makeAction(guid: "ep-1", position: 500, timestamp: 2000)],
            serverTimestamp: 3000
        )
        let service = makeService(client: client)
        service.loadActionMap()

        // Pre-seed actionMap with same position
        let localAction = makeAction(guid: "ep-1", position: 500, timestamp: 1000)
        service.replaceActionMap(["ep-1": localAction])

        let conflicts = try await service.syncEpisodeActions(force: true, strategy: .ask)
        XCTAssertTrue(conflicts.isEmpty,
                      "Echo (same position) must never generate a conflict")
    }

    /// Pull echo must adopt the newer server timestamp.
    func test_pullEcho_adoptsNewerServerTimestamp() async throws {
        insertPodcast()
        let client = SinceTokenMockSyncClient(
            actions: [makeAction(guid: "ep-1", position: 500, timestamp: 2000)],
            serverTimestamp: 3000
        )
        let service = makeService(client: client)
        service.loadActionMap()

        // Pre-seed with same position but older timestamp
        let localAction = makeAction(guid: "ep-1", position: 500, timestamp: 1000)
        service.replaceActionMap(["ep-1": localAction])

        _ = try await service.syncEpisodeActions(force: true, strategy: .serverWins)

        XCTAssertEqual(service.actionMap["ep-1"]?.timestamp, 2000,
                       "Echo must adopt the newer server timestamp")
    }

    /// preservingDevice should copy device from existing when incoming is nil.
    func test_preservingDevice_copiesDeviceFromExisting() {
        let incoming = EpisodeAction(
            podcast: "https://ex.com/pod", episode: "https://ex.com/ep.mp3",
            guid: "ep-1", action: "play",
            timestamp: 2000, position: 500, started: 0, total: 3600, device: nil
        )
        let existing = EpisodeAction(
            podcast: "https://ex.com/pod", episode: "https://ex.com/ep.mp3",
            guid: "ep-1", action: "play",
            timestamp: 1000, position: 500, started: 0, total: 3600, device: "my-device"
        )
        let result = incoming.preservingDevice(from: existing)
        XCTAssertEqual(result.device, "my-device",
                       "preservingDevice must copy device from existing when incoming.device is nil")
        XCTAssertEqual(result.timestamp, 2000,
                       "preservingDevice must keep the incoming timestamp")
    }

    // MARK: - 2.4 Real wire format — GPodderClient

    /// `2026-06-12T10:00:01Z`. Derived independently:
    /// `date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "2026-06-12T10:00:01Z" "+%s"` → 1781258401,
    /// cross-checked against Python
    /// `datetime(2026,6,12,10,0,1,tzinfo=timezone.utc).timestamp()` → 1781258401.
    /// Same constant `GPodderSubscriptionCursorTests` uses for the sibling cursor.
    private static let isoEpoch = 1_781_258_401

    /// One wire action, resolvable against the podcast `insertPodcast()` creates.
    private static func wireAction(timestamp: String) -> String {
        #"{"podcast":"https://example.com/pod1","episode":"https://example.com/ep-ep-1.mp3","guid":"ep-1","action":"play","position":100,"total":3600,"timestamp":\#(timestamp)}"#
    }

    /// Every response shape `/index.php/apps/gpoddersync/episode_action` (Nextcloud) and
    /// `/api/2/episodes/{user}.json` (gpodder.net) return. The action count is asserted
    /// alongside the cursor so each row is pinned to the branch it is meant to exercise —
    /// a payload that silently fell through to a different branch cannot produce a
    /// coincidentally-correct timestamp.
    ///
    /// Drives the real `getEpisodeActionsPage` through `any SyncClient` (the protocol witness,
    /// so a signature drift would show up here too) over a stubbed `URLProtocol` — never a spy
    /// and never a second copy of the parsing.
    func test_getEpisodeActionsPage_cursorComesFromServer_neverClientClock() async throws {
        let cases: [(name: String, body: String, timestamp: Int?, actionCount: Int)] = [
            (
                "wrapper, integer timestamp",
                #"{"actions":[\#(Self.wireAction(timestamp: "1700000000"))],"timestamp":1753300000}"#,
                1_753_300_000,
                1
            ),
            (
                "wrapper, ISO-8601 string timestamp (Z)",
                #"{"actions":[\#(Self.wireAction(timestamp: "1700000000"))],"timestamp":"2026-06-12T10:00:01Z"}"#,
                Self.isoEpoch,
                1
            ),
            (
                "wrapper, timezone-less ISO-8601 string (Nextcloud gpoddersync PHP shape)",
                #"{"actions":[\#(Self.wireAction(timestamp: "1700000000"))],"timestamp":"2026-06-12T10:00:01"}"#,
                Self.isoEpoch,
                1
            ),
            (
                "wrapper, empty action list — cursor still advances",
                #"{"actions":[],"timestamp":1753300000}"#,
                1_753_300_000,
                0
            ),
            (
                "wrapper under the alternate `data` key",
                #"{"data":[\#(Self.wireAction(timestamp: "1700000000"))],"timestamp":1753300000}"#,
                1_753_300_000,
                1
            ),
            (
                "wrapper, no timestamp at all",
                #"{"actions":[\#(Self.wireAction(timestamp: "1700000000"))]}"#,
                0,
                1
            ),
            (
                "wrapper, garbled timestamp",
                #"{"actions":[\#(Self.wireAction(timestamp: "1700000000"))],"timestamp":"yesterday"}"#,
                0,
                1
            ),
            (
                "bare array (no wrapper)",
                #"[\#(Self.wireAction(timestamp: "1700000000"))]"#,
                0,
                1
            )
        ]

        for c in cases {
            EpisodeActionWireStub.responseBody = Data(c.body.utf8)

            let client: any SyncClient = makeWireClient()
            let page = try await client.getEpisodeActionsPage(since: 0)

            XCTAssertEqual(
                page.actions.count, c.actionCount,
                "\(c.name): payload must be read by the branch this row exercises"
            )
            XCTAssertEqual(
                page.serverTimestamp, c.timestamp,
                """
                \(c.name): the episode-action cursor must come from the server, never the \
                client clock and never the actions' own event times. Got \
                \(page.serverTimestamp.map(String.init) ?? "nil") \
                (now is ~\(Int(Date().timeIntervalSince1970)), \
                the action's own event time is 1700000000).
                """
            )
        }
    }

    /// Scenario: another device with a clock running fast uploads an action stamped in 2033.
    /// The cursor must land on the server's own timestamp, not on that event time — advancing
    /// past the server's clock makes it skip every row it has not sent yet, permanently.
    func test_syncEpisodeActions_cursorIsServerTimestamp_notASkewedActionEventTime() async throws {
        insertPodcast()
        let skewedEventTime = 2_000_000_000   // 2033-05-18T03:33:20Z — ahead of any real server
        let serverTs = 1_753_300_000
        EpisodeActionWireStub.responseBody = Data(
            #"{"actions":[\#(Self.wireAction(timestamp: String(skewedEventTime)))],"timestamp":\#(serverTs)}"#.utf8
        )

        let service = makeService(client: makeWireClient())
        service.loadActionMap()
        _ = try await service.syncEpisodeActions(force: false, strategy: .serverWins)

        let savedSince = UserDefaults.standard.integer(forKey: "lastEpisodeActionSync_\(testProfileId)")
        XCTAssertEqual(savedSince, serverTs,
                       "Cursor must be the server's returned timestamp")
        XCTAssertNotEqual(savedSince, skewedEventTime,
                          "Cursor must never be an action's own event time — a fast client clock would push it past undelivered rows")
        XCTAssertLessThan(savedSince, Int(Date().timeIntervalSince1970),
                          "Cursor must never end up in the future")
    }

    /// The upgrade transition. An install whose cursor was pushed into the future by the old
    /// client-clock advancement only recovers because the server's timestamp is adopted
    /// *verbatim*. Flooring it (`max(since, serverTs)`) would leave that install permanently
    /// blind to everything the server has, so the rewind is pinned here.
    func test_syncEpisodeActions_cursorRewindsToServerTimestamp_whenStoredCursorIsAhead() async throws {
        insertPodcast()
        let staleClientClockCursor = 2_000_000_000
        let serverTs = 1_753_300_000
        UserDefaults.standard.set(staleClientClockCursor, forKey: "lastEpisodeActionSync_\(testProfileId)")
        EpisodeActionWireStub.responseBody = Data(
            #"{"actions":[\#(Self.wireAction(timestamp: "1700000000"))],"timestamp":\#(serverTs)}"#.utf8
        )

        let service = makeService(client: makeWireClient())
        service.loadActionMap()
        _ = try await service.syncEpisodeActions(force: false, strategy: .serverWins)

        let savedSince = UserDefaults.standard.integer(forKey: "lastEpisodeActionSync_\(testProfileId)")
        XCTAssertEqual(savedSince, serverTs,
                       "Server timestamp must be adopted verbatim, so a cursor stranded in the future rewinds")
        XCTAssertLessThan(savedSince, staleClientClockCursor,
                          "Cursor must be allowed to move backwards — flooring it strands the skewed install forever")
    }

    /// The cursor is only worth deriving correctly if it reaches the wire, and nothing in the
    /// suite asserted that it ever does: a reviewer mutated `?since=\(since)` to `?since=0` in
    /// **both** flavours and 34 of 35 tests stayed green. Across the whole test target there
    /// was no assertion on a `since=` query parameter at all. This asserts the whole query
    /// string, so it pins the *value* — a bare "contains since=" would survive that mutation
    /// whenever the cursor happens to be 0, which is every first sync.
    func test_getEpisodeActionsPage_sendsTheCursorAsTheSinceQueryParameter() async throws {
        let cursor = 1_753_300_042

        for flavor in [GPodderClient.ServerFlavor.nextcloud, .gpodderNet] {
            EpisodeActionWireStub.reset()
            EpisodeActionWireStub.responseBody = Data(#"{"actions":[],"timestamp":1}"#.utf8)

            let client: any SyncClient = makeWireClient(flavor: flavor)
            _ = try await client.getEpisodeActionsPage(since: cursor)

            // gpodder.net also runs login + device registration through the same stub; pick out
            // the episode-action GET rather than assuming it is the only request.
            let actionURLs = EpisodeActionWireStub.requestedURLs.filter {
                $0.path.contains("episode_action") || $0.path.contains("/episodes/")
            }
            XCTAssertEqual(actionURLs.count, 1,
                           "\(flavor.rawValue): expected exactly one episode-action request, got \(EpisodeActionWireStub.requestedURLs.map(\.absoluteString))")

            XCTAssertEqual(
                actionURLs.first?.query, "since=\(cursor)",
                """
                \(flavor.rawValue): the cursor must be sent to the server as `since`. A cursor \
                that is computed correctly and never transmitted leaves the server returning \
                full history forever. Got \(actionURLs.first?.query ?? "no query").
                """
            )
        }
    }

    /// `.nextcloud` so `ensureAuthenticated()` is a no-op and the only request the stub has to
    /// serve is the episode-action GET.
    private func makeWireClient(flavor: GPodderClient.ServerFlavor = .nextcloud) -> GPodderClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EpisodeActionWireStub.self]
        return GPodderClient(
            baseUrl: "https://cloud.example.com",
            username: "user",
            password: "pass",
            deviceId: "test-device",
            flavor: flavor,
            session: URLSession(configuration: config)
        )
    }

    // MARK: - Helpers

    private func makeAction(guid: String, position: Int, timestamp: Int = 0) -> EpisodeAction {
        EpisodeAction(
            podcast: "https://example.com/pod1",
            episode: "https://example.com/ep-\(guid).mp3",
            guid: guid,
            action: "play",
            timestamp: timestamp == 0 ? Int(Date().timeIntervalSince1970) : timestamp,
            position: position,
            started: 0,
            total: 3600,
            device: testDeviceId
        )
    }
}

// MARK: - Transport stub for the real-wire-format tests

/// File scope rather than nested: the enclosing test case is `@MainActor`, and a `URLProtocol`
/// subclass has to be callable off the main actor.
private final class EpisodeActionWireStub: URLProtocol {
    nonisolated(unsafe) static var responseBody = Data()
    /// Every URL the client actually put on the wire, in order. Without this the suite can
    /// only prove what the client does with the cursor it gets back, never that it sends one.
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

// MARK: - Mock SyncClient with server timestamp support

actor SinceTokenMockSyncClient: SyncClient {
    let actions: [EpisodeAction]
    let serverTimestamp: Int?

    init(actions: [EpisodeAction], serverTimestamp: Int?) {
        self.actions = actions
        self.serverTimestamp = serverTimestamp
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { actions }

    func getEpisodeActionsPage(since: Int) async throws -> EpisodeActionsPage {
        EpisodeActionsPage(actions: actions, serverTimestamp: serverTimestamp)
    }

    var supportsQueueSync: Bool { false }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    var supportsSettingsSync: Bool { false }
}

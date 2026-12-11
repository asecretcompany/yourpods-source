import XCTest
import SwiftData
@testable import YourPods

/// Pro: episodes completed on the web or another device leave Up Next about one round trip
/// after launch (and after every episode change) — not only after the full sync has
/// refreshed every feed.
///
/// The launch and episode-change pulls already fetch the server's `/playback/recent`
/// window, but only STAGED its completes and un-completes for the orchestrator's Step 5e.
/// Now the pull applies them to the Up Next rows (and un-plays a played current item), then
/// prunes. It never commits the cursor — Step 5e still re-applies the window and commits —
/// and the prune never pushes the queue: on an account switch the device-global queue
/// version could otherwise overwrite the other account's queue.
///
/// A local relisten is authoritative over a window read before the server heard of it, in
/// both places a completion is applied (this pull, and Step 5e).
@MainActor
final class ProLaunchPullFreshnessTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var client: YourPodsProClient!
    private var membershipChanges = 0

    private let testProfileId = "test-pro-launch-pull"
    private let feedUrl = "https://launch-pull.example.com/feed"
    private let seededCursor = "2026-09-01T00:00:00Z"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        LaunchPullURLProtocol.reset()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        let profile = ServerProfile(id: testProfileId, name: "Pro", baseUrl: "https://api.yourpods.app",
                                    username: "test", deviceId: "test-device", profileType: .yourpodsPro,
                                    proProfileName: "launchpull")
        UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
        UserDefaults.standard.set(seededCursor, forKey: "lastEpisodeActionSyncToken_\(testProfileId)")

        manager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        settingsManager = SettingsManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.settingsManager = settingsManager
        manager.playerManager = playerManager
        manager.settingsManager = settingsManager

        let podcast = Podcast(url: feedUrl, title: "Launch Show")
        context.insert(podcast)
        for guid in ["A", "B", "X"] {
            context.insert(Episode(guid: guid, title: "Episode \(guid)", audioUrl: audioUrl(guid),
                                   pubDate: Date(), durationSeconds: 3600, podcast: podcast))
        }
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [LaunchPullURLProtocol.self]
        client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: LaunchPullStubAuth(),
                                   session: URLSession(configuration: sessionConfig))
    }

    override func tearDown() async throws {
        playerManager?.cancelInFlightPlaybackSync()
        manager?.clearProfileData(profileId: testProfileId)
        client = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        context = nil
        container = nil
        LaunchPullURLProtocol.reset()
        clearTestDefaults()
        try await super.tearDown()
    }

    // MARK: - Fixture

    private func clearTestDefaults() {
        for key in ["activeProfileId", "serverProfiles", "subscriptionUrls_\(testProfileId)",
                    "lastEpisodeActionSync_\(testProfileId)", "lastEpisodeActionSyncToken_\(testProfileId)",
                    "episodeActionMap", "syncConflictStrategy", "proQueueVersion",
                    "hasCompletedInitialQueuePull", "proQueueSyncCompleted"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    private func audioUrl(_ guid: String) -> String { "https://launch-pull.example.com/\(guid).mp3" }

    private func item(_ guid: String) -> QueueItem {
        QueueItem(id: guid, title: "Episode \(guid)", podcastTitle: "Launch Show", audioUrl: audioUrl(guid),
                  artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0, podcastUrl: feedUrl, pubDate: nil)
    }

    private func episode(_ guid: String) -> Episode {
        try! context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first!
    }

    private func isPlayed(_ guid: String) -> Bool { episode(guid).isPlayed }

    private enum RowState { case completed, uncompleted }

    private func serveWindow(_ rows: [(guid: String, state: RowState)]) {
        let states = rows.map { row -> String in
            switch row.state {
            case .completed:
                return #"{"podcastUrl":"\#(feedUrl)","episodeUrl":"\#(audioUrl(row.guid))","episodeGuid":"\#(row.guid)","positionSec":3600,"durationSec":3600,"updatedAt":"2026-09-30T10:00:00Z","clientUpdatedAt":"2026-09-30T10:00:00Z","completed":true}"#
            case .uncompleted:
                return #"{"podcastUrl":"\#(feedUrl)","episodeUrl":"\#(audioUrl(row.guid))","episodeGuid":"\#(row.guid)","positionSec":0,"durationSec":3600,"updatedAt":"2026-09-30T10:00:00Z","clientUpdatedAt":"2026-09-30T10:00:00Z","completed":false}"#
            }
        }
        LaunchPullURLProtocol.setBody(#"{"states":[\#(states.joined(separator: ","))],"timestamp":"2026-09-30T10:00:01Z"}"#,
                                      forPath: "/playback/recent")
    }

    /// Wires the client the way the app does and awaits the launch pull.
    private func wireAndAwaitLaunchPull() async {
        manager.setSyncClient(client, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
    }

    private func countMembershipChanges() {
        membershipChanges = 0
        audioManager.onQueueMembershipChanged = { [weak self] in self?.membershipChanges += 1 }
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for: \(what)"); return }
            await Task.yield()
        }
    }

    // MARK: - Launch pull

    func test_launchPull_prunesUpNextRowCompletedOnWeb_withoutCommittingTheCursor_orPushingTheQueue() async {
        audioManager.replaceQueue([item("A"), item("B")])
        serveWindow([("A", .completed), ("X", .completed)])
        countMembershipChanges()

        await wireAndAwaitLaunchPull()

        XCTAssertTrue(isPlayed("A"), "the web's completion lands on the Up Next row")
        XCTAssertEqual(audioManager.queue.map(\.id), ["B"], "and it leaves Up Next")
        XCTAssertFalse(isPlayed("X"), "bounded to Up Next — the rest of the window waits for Step 5e")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "lastEpisodeActionSyncToken_\(testProfileId)"), seededCursor,
                       "the launch pull never commits the cursor")
        XCTAssertTrue(manager.episodeActionSync.hasPendingCursorToken, "control: a real window was pulled")
        XCTAssertEqual(membershipChanges, 0, "a prune never schedules a queue push")
        XCTAssertFalse(LaunchPullURLProtocol.requestPaths.contains { $0.contains("/queue") },
                       "paths: \(LaunchPullURLProtocol.requestPaths)")
    }

    func test_launchPull_webUncompleteOfAPlayedUpNextRow_keepsItQueued() async {
        episode("A").isPlayed = true
        try! context.save()
        audioManager.replaceQueue([item("A"), item("B")])
        serveWindow([("A", .uncompleted), ("B", .completed)])

        await wireAndAwaitLaunchPull()

        XCTAssertFalse(isPlayed("A"), "the web's un-complete lands before the prune reads the flag")
        XCTAssertEqual(audioManager.queue.map(\.id), ["A"], "A stays; B, completed on the web, leaves")
    }

    // MARK: - Relisten vs stale window

    func test_relisten_beatsAWindowReadBeforeTheServerConfirmedIt_inTheLaunchPull() async {
        let rows: [(name: String, queueAddStatus: Int, expectPlayedAndPruned: Bool)] = [
            ("relisten not confirmed (the /queue/add failed)", 500, false),
            ("relisten confirmed before the pull — a genuine newer finish", 200, true),
        ]
        for row in rows {
            LaunchPullURLProtocol.reset()
            episode("A").isPlayed = true
            episode("B").isPlayed = false
            try! context.save()
            audioManager.replaceQueue([item("B")])
            await wireAndAwaitLaunchPull()

            LaunchPullURLProtocol.setStatus(row.queueAddStatus, forPath: "/queue/add")
            playerManager.addToQueue(episode("A"))
            await waitUntil("[\(row.name)] the re-add's server write to finish") {
                LaunchPullURLProtocol.requestPaths.contains { $0.hasSuffix("/queue/add") }
                    && !playerManager.hasPendingRelistenWrite(episodeUrl: audioUrl("A"))
            }
            XCTAssertFalse(isPlayed("A"), "precondition [\(row.name)]: the re-add un-played A")

            serveWindow([("A", .completed), ("B", .completed)])
            await playerManager.syncPlaybackState()

            XCTAssertTrue(isPlayed("B"), "control [\(row.name)]: B, with no relisten, is applied")
            XCTAssertFalse(audioManager.queue.contains { $0.id == "B" }, "control [\(row.name)]: B is pruned")
            XCTAssertEqual(isPlayed("A"), row.expectPlayedAndPruned, "[\(row.name)] A played")
            XCTAssertEqual(audioManager.queue.contains { $0.id == "A" }, !row.expectPlayedAndPruned, "[\(row.name)] A queued")
        }
    }

    /// Step 5e's twin: the orchestrator's authoritative apply of the same window.
    /// Play Again's add for a library episode not played here (`sendPlaylistQueueAdd`) notes a relisten when
    /// it is enqueued, and again at each attempt. A window that holds the episode finished, arriving while the paced add still
    /// waits, is superseded by the unconfirmed note (`relistenSupersedesWindow`): the row stays in Up Next, unplayed. The add then
    /// lands, confirming the note, and the episode plays again, as the listener asked.
    func test_playlistAddStillWaiting_whenAWindowSaysFinished_theNoteKeepsTheRow_andTheAddLands() async {
        actor Gate {
            private var parked: [CheckedContinuation<Void, Never>] = []
            var count: Int { parked.count }
            func park() async { await withCheckedContinuation { parked.append($0) } }
            func release() { parked.forEach { $0.resume() }; parked = [] }
        }
        episode("B").isPlayed = false
        try! context.save()
        audioManager.replaceQueue([item("B")])
        await wireAndAwaitLaunchPull()
        LaunchPullURLProtocol.setStatus(500, forPath: "/queue/add")
        let gate = Gate()
        playerManager.queueAddSleep = { _ in await gate.park() }

        await playerManager.sendPlaylistQueueAdd(item("B"), playNext: false)
        let deadline = Date().addingTimeInterval(10)
        var waiting = await gate.count
        while waiting == 0 && Date() < deadline { await Task.yield(); waiting = await gate.count }
        XCTAssertEqual(waiting, 1, "precondition: the add failed once and waits to try again")
        XCTAssertTrue(playerManager.hasPendingRelistenWrite(episodeUrl: audioUrl("B")), "precondition: the add is still pending")

        serveWindow([("B", .completed)])
        await playerManager.syncPlaybackState()

        XCTAssertFalse(isPlayed("B"), "the pending add's note supersedes the window: B stays unplayed")
        XCTAssertTrue(audioManager.queue.contains { $0.id == "B" }, "and stays in Up Next")
        LaunchPullURLProtocol.setStatus(200, forPath: "/queue/add")
        await gate.release()
        await waitUntil("the add settles") { !playerManager.hasPendingRelistenWrite(episodeUrl: audioUrl("B")) }
        XCTAssertEqual(LaunchPullURLProtocol.requestPaths.filter { $0.hasSuffix("/queue/add") }.count, 2,
                       "the failed attempt, then the one that landed")
        XCTAssertFalse(isPlayed("B"), "B plays again")
        XCTAssertTrue(audioManager.queue.contains { $0.id == "B" })
    }

    func test_relisten_beatsAStaleWindow_inTheOrchestratorApply() {
        let sync = manager.episodeActionSync!
        let pulledAt = Date()
        sync.noteLocalRelisten(guid: "A", audioUrl: audioUrl("A"))

        XCTAssertTrue(sync.applyCompletedChanges([CompletedStateChange(guid: "A"), CompletedStateChange(guid: "B")],
                                                 pulledAt: pulledAt))

        XCTAssertFalse(isPlayed("A"), "an unconfirmed relisten supersedes the window")
        XCTAssertTrue(isPlayed("B"), "control: B is applied")

        sync.confirmLocalRelisten(guid: "A", audioUrl: audioUrl("A"))
        XCTAssertTrue(sync.applyCompletedChanges([CompletedStateChange(guid: "A")], pulledAt: Date().addingTimeInterval(1)))
        XCTAssertTrue(isPlayed("A"), "a window read after the relisten was confirmed is a genuine newer finish")
    }

    // MARK: - Background expiry

    func test_backgroundRefreshExpiry_cancelsTheLaunchPull() async {
        let service = BackgroundRefreshService()
        service.playerManager = playerManager
        LaunchPullURLProtocol.setStatus(200, forPath: "/playback/recent")
        manager.setSyncClient(client, deviceId: "test-device")
        let launchPull = playerManager.playbackSyncTask
        XCTAssertNotNil(launchPull, "precondition")

        service.cancelLaunchPlaybackSyncOnExpiration()

        XCTAssertEqual(launchPull?.isCancelled, true, "the launch pull must not outlive the background window")
        await launchPull?.value
    }
}

// MARK: - Test doubles

private final class LaunchPullStubAuth: AuthProvider, @unchecked Sendable {
    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { "test@example.com" }
    func signIn(email: String, password: String) async throws -> String { "stub-token" }
    func createUser(email: String, password: String) async throws -> String { "stub-token" }
    func getValidToken() async throws -> String { "stub-token" }
    func signOut() async {}
}

/// Path-keyed bodies and status codes; everything else answers `{}` with 200. Logs paths.
private final class LaunchPullURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var bodies: [String: String] = [:]
    nonisolated(unsafe) private static var statuses: [String: Int] = [:]
    nonisolated(unsafe) private static var paths: [String] = []

    static func reset() { lock.withLock { bodies = [:]; statuses = [:]; paths = [] } }
    static func setBody(_ body: String, forPath path: String) { lock.withLock { bodies[path] = body } }
    static func setStatus(_ status: Int, forPath path: String) { lock.withLock { statuses[path] = status } }
    static var requestPaths: [String] { lock.withLock { paths } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let (body, status): (String, Int) = Self.lock.withLock {
            Self.paths.append(path)
            let body = Self.bodies.first { path.hasSuffix($0.key) }?.value ?? "{}"
            let status = Self.statuses.first { path.hasSuffix($0.key) }?.value ?? 200
            return (body, status)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

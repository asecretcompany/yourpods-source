import XCTest
import SwiftData
@testable import YourPods

/// Pro and free Sync: in the open app, what other devices finished lands BEFORE the feed
/// refresh, not after it.
///
/// The foreground full sync ran subscriptions → RSS → auto-queue → the `/playback/recent`
/// pull. Every feed had to refresh before that one cheap request, so an episode finished on
/// the web stayed in Up Next for the whole refresh, and a NEW episode already finished
/// elsewhere was auto-queued first. The gPodder twin is `GPodderSyncOrderTests`.
///
/// The window is still applied in full, and its cursor committed, AFTER the refresh: a
/// completion for an episode the refresh has not inserted yet must not be acknowledged
/// unapplied. Background sync is unchanged (it already pulls first).
@MainActor
final class ProSyncFreshnessOrderTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private var client: YourPodsProClient!
    private var fetcher: OrderLoggingFeedFetcher!
    private var log: OrderLog!
    private var bootstrapReferenceTime: Date!

    private let testProfileId = "test-pro-sync-order"
    private let feedUrl = "https://pro-order.example.com/feed"
    private let seededCursor = "2026-09-01T00:00:00Z"
    private let windowCursor = "2026-09-30T10:00:01Z"

    override func setUp() async throws {
        try await super.setUp()
        bootstrapReferenceTime = Date()
        clearTestDefaults()
        log = OrderLog()
        ProOrderURLProtocol.reset(log: log)
        fetcher = OrderLoggingFeedFetcher(log: log)
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        let profile = ServerProfile(id: testProfileId, name: "Pro", baseUrl: "https://api.yourpods.app",
                                    username: "test", deviceId: "test-device", profileType: .yourpodsPro,
                                    proProfileName: "proorder")
        UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
        UserDefaults.standard.set(seededCursor, forKey: "lastEpisodeActionSyncToken_\(testProfileId)")
        UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")

        manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        settingsManager = SettingsManager.withTestAccounts()
        downloadManager = DownloadManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.settingsManager = settingsManager
        manager.playerManager = playerManager
        manager.settingsManager = settingsManager
        manager.downloadManager = downloadManager

        let podcast = Podcast(url: feedUrl, title: "Order Show")
        context.insert(podcast)
        for guid in ["A", "B"] {
            context.insert(Episode(guid: guid, title: "Episode \(guid)", audioUrl: audioUrl(guid),
                                   pubDate: Date(timeIntervalSinceNow: -86_400), durationSeconds: 3600,
                                   podcast: podcast))
        }
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [ProOrderURLProtocol.self]
        client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: ProOrderStubAuth(),
                                   session: URLSession(configuration: sessionConfig))
    }

    override func tearDown() async throws {
        playerManager?.cancelInFlightPlaybackSync()
        manager?.clearProfileData(profileId: testProfileId)
        ProOrderURLProtocol.releaseHeld()
        client = nil
        fetcher = nil
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        context = nil
        container = nil
        log = nil
        clearTestDefaults()
        try await super.tearDown()
    }

    // MARK: - Fixture

    private func clearTestDefaults() {
        for key in ["activeProfileId", "serverProfiles", "subscriptionUrls_\(testProfileId)",
                    "lastSubscriptionSync_\(testProfileId)", "lastEpisodeActionSync_\(testProfileId)",
                    "lastEpisodeActionSyncToken_\(testProfileId)", "pendingSubscriptionAdds_\(testProfileId)",
                    "pendingSubscriptionFetches_\(testProfileId)", "pendingSubscriptionRemovals_\(testProfileId)", "episodeActionMap", "syncConflictCounts",
                    "syncConflictStrategy", "defaultAutoQueueMode", "proQueueVersion",
                    "hasCompletedInitialQueuePull", "proQueueSyncCompleted"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    private func audioUrl(_ guid: String) -> String { "https://pro-order.example.com/\(guid).mp3" }

    private func item(_ guid: String) -> QueueItem {
        QueueItem(id: guid, title: "Episode \(guid)", podcastTitle: "Order Show", audioUrl: audioUrl(guid),
                  artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0, podcastUrl: feedUrl, pubDate: nil)
    }

    private func isPlayed(_ guid: String) -> Bool {
        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })
        return (try? context.fetch(descriptor).first?.isPlayed) ?? false
    }

    /// A `/playback/recent` window in which each guid was completed elsewhere.
    private func serveCompletedWindow(_ guids: [String]) {
        let states = guids.map { guid in
            #"{"podcastUrl":"\#(feedUrl)","episodeUrl":"\#(audioUrl(guid))","episodeGuid":"\#(guid)","positionSec":3600,"durationSec":3600,"updatedAt":"2026-09-30T10:00:00Z","clientUpdatedAt":"2026-09-30T10:00:00Z","completed":true}"#
        }
        ProOrderURLProtocol.setBody(#"{"states":[\#(states.joined(separator: ","))],"timestamp":"\#(windowCursor)"}"#,
                                    forPath: "/playback/recent")
    }

    /// Wires the client the way the app does, then awaits the launch pull `setSyncClient`
    /// starts (an empty window), so it cannot land inside the cycle a test measures.
    private func wireAndDrainLaunchPull() async {
        manager.setSyncClient(client, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        log.reset()
    }

    private func runForegroundSync() async {
        _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                         settingsManager: settingsManager, strategy: .ask, isBackground: false)
    }

    private var storedCursor: String? {
        UserDefaults.standard.string(forKey: "lastEpisodeActionSyncToken_\(testProfileId)")
    }

    func test_foregroundProReconcileWaitsForSavedCurrentBeforeTreatingPlayerAsEmpty() async throws {
        let fixture = try AudioPersistenceFixture()
        defer { try? fixture.cleanUp() }
        let saved = QueueSnapshot(revision: 1, queue: [item("B")], currentItem: item("A"), position: 321,
            playbackEventTime: bootstrapReferenceTime.addingTimeInterval(120), heardSinceStart: 45, leftByNext: [])
        _ = try await QueueSnapshotStore(fileURL: fixture.fileURL).write(saved)
        let gate = SnapshotTestGate()
        try await installBootstrapAudio(defaults: fixture.defaults,
            store: QueueSnapshotStore(fileURL: fixture.fileURL, beforeLoad: { await gate.park() }))
        serveBootstrapNowPlayingB()
        try await assertBootstrapRowQualifiesForAdoption()
        log.reset()
        let entered = await waitForBootstrapGate(gate)
        XCTAssertTrue(entered)
        guard entered else { await gate.release(); return }
        let runID = UUID()
        var waited = false, finished = false
        audioManager.queueRestorationWaitObserver = { if ProBootstrapRun.id == runID { waited = true } }
        let sync = Task {
            await ProBootstrapRun.$id.withValue(runID) {
                await self.runForegroundSync()
                finished = true
            }
        }
        await waitForBootstrapBoundary { waited || finished || self.audioManager.currentItem != nil }
        XCTAssertTrue(waited, "the public foreground Pro path must join authoritative queue restoration")
        XCTAssertFalse(finished)
        XCTAssertNil(audioManager.currentItem, "temporary emptiness must not authorize server adoption")
        XCTAssertTrue(audioManager.queue.isEmpty)
        await gate.release()
        await sync.value
        XCTAssertTrue(log.entries.contains { $0.hasSuffix("/playback/current") }, "control: the real Pro client reconciled")
        XCTAssertEqual(audioManager.currentItem?.id, "A", "the newer saved local observation survives the older server row")
        XCTAssertEqual(audioManager.currentPosition, 321)
        XCTAssertEqual(audioManager.heardSinceStart, 45)
        _ = try await audioManager.flushQueuePersistence()
        let reopened = try await QueueSnapshotStore(fileURL: fixture.fileURL).load()
        XCTAssertEqual(reopened?.currentItem?.id, "A")
        XCTAssertEqual(reopened?.position, 321)
    }

    func test_panelAndReconciliationCannotAdoptAfterAuthoritativeRestoreFails() async throws {
        for route in ["panel", "fetching", "prefetched"] {
            let fixture = try AudioPersistenceFixture()
            defer { try? fixture.cleanUp() }
            let corrupt = Data("corrupt authoritative snapshot".utf8)
            try corrupt.write(to: fixture.fileURL)
            try await installBootstrapAudio(defaults: fixture.defaults, store: QueueSnapshotStore(fileURL: fixture.fileURL))
            do { try await audioManager.awaitQueueRestoration(); XCTFail("corrupt fixture must fail") } catch { }
            serveBootstrapNowPlayingB()
            try await assertBootstrapRowQualifiesForAdoption()
            switch route {
            case "panel": await playerManager.refreshFromServerForPanel()
            case "fetching": await playerManager.reconcileNowPlayingWithServer()
            default:
                let state = try await client.getCurrentPlayback()
                XCTAssertNotNil(state, "precondition: the real client decoded the server row")
                await playerManager.reconcileNowPlayingWithServer(preFetchedState: state)
            }
            XCTAssertNil(audioManager.currentItem, "\(route): failed restoration cannot authorize a server selection")
            XCTAssertTrue(audioManager.queue.isEmpty, route)
            XCTAssertEqual(try Data(contentsOf: fixture.fileURL), corrupt, route)
        }
    }

    func test_prefetchedReconcileCannotOutliveCancellationOrClientRebindingDuringRestore() async throws {
        for cancel in [false, true] {
            let fixture = try AudioPersistenceFixture()
            defer { try? fixture.cleanUp() }
            _ = try await QueueSnapshotStore(fileURL: fixture.fileURL).write(QueueSnapshot(revision: 1,
                queue: [item("B")], currentItem: item("A"), position: 321,
                playbackEventTime: bootstrapReferenceTime.addingTimeInterval(120), heardSinceStart: 45, leftByNext: []))
            let gate = SnapshotTestGate()
            try await installBootstrapAudio(defaults: fixture.defaults,
                store: QueueSnapshotStore(fileURL: fixture.fileURL, beforeLoad: { await gate.park() }))
            serveBootstrapNowPlayingB()
            let state = try await client.getCurrentPlayback()
            XCTAssertNotNil(state)
            let runID = UUID()
            var waited = false, finished = false
            audioManager.queueRestorationWaitObserver = { if ProBootstrapRun.id == runID { waited = true } }
            let reconcile = Task {
                await ProBootstrapRun.$id.withValue(runID) {
                    await self.playerManager.reconcileNowPlayingWithServer(preFetchedState: state)
                    finished = true
                }
            }
            await waitForBootstrapBoundary { waited || finished || self.audioManager.currentItem != nil }
            XCTAssertTrue(waited, "the pre-fetched route must establish the same readiness fence")
            if cancel { reconcile.cancel() }
            else { playerManager.setSyncClient(nil, deviceId: "new-binding") }
            await gate.release()
            try await audioManager.awaitQueueRestoration()
            await reconcile.value
            XCTAssertEqual(audioManager.currentItem?.id, "A", cancel ? "cancelled reconcile" : "obsolete client binding")
            XCTAssertEqual(audioManager.currentPosition, 321)
        }
    }

    private func installBootstrapAudio(defaults: UserDefaults, store: QueueSnapshotStore) async throws {
        playerManager.cancelInFlightPlaybackSync()
        audioManager = AudioManager(urlResolver: ProBootstrapInvalidResolver(), sessionActivator: ProBootstrapSession(),
            queueDefaults: defaults, queueSnapshotStore: store)
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.settingsManager = settingsManager
        manager.playerManager = playerManager
        manager.setSyncClient(client, deviceId: "test-device")
        // The launch pull is a separate operation; retain only the driven route below.
        let launch = playerManager.playbackSyncTask
        playerManager.cancelInFlightPlaybackSync()
        await launch?.value
        log.reset()
    }

    private func serveBootstrapNowPlayingB() {
        // Qualifies for empty-player adoption (<24h), but predates the saved local event.
        let stamp = ISO8601DateFormatter().string(from: bootstrapReferenceTime.addingTimeInterval(-60))
        let state = #"{"podcastUrl":"\#(feedUrl)","episodeUrl":"\#(audioUrl("B"))","episodeGuid":"B","positionSec":50,"durationSec":3600,"updatedAt":"\#(stamp)","clientUpdatedAt":"\#(stamp)","completed":false,"nowPlaying":true,"title":"Server B"}"#
        ProOrderURLProtocol.setBody(#"{"state":\#(state)}"#, forPath: "/playback/current")
    }

    private func assertBootstrapRowQualifiesForAdoption() async throws {
        let state = try await client.getCurrentPlayback()
        let row = try XCTUnwrap(state)
        XCTAssertEqual(row.nowPlaying, true)
        XCTAssertEqual(row.completed, false)
        XCTAssertEqual(row.episodeGuid, "B")
        let stamp = try XCTUnwrap(row.updatedAtDate)
        XCTAssertLessThan(bootstrapReferenceTime.timeIntervalSince(stamp), 24 * 3600,
                          "a stale row would bypass the reviewed adoption branch")
        XCTAssertLessThan(stamp, bootstrapReferenceTime.addingTimeInterval(120))
    }

    private func waitForBootstrapGate(_ gate: SnapshotTestGate) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await gate.entered { return true }
            await Task.yield()
        }
        return await gate.entered
    }

    private func waitForBootstrapBoundary(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(condition(), "the driven reconciliation must enter readiness or expose its mutation")
    }

    // MARK: - Foreground order

    func test_foreground_upNextRowCompletedElsewhere_leavesBeforeTheFeedRefresh_cursorCommitsAfter() async {
        await wireAndDrainLaunchPull()
        serveCompletedWindow(["A"])
        audioManager.replaceQueue([item("A"), item("B")])
        fetcher.onFetch = { [weak self] in
            guard let self else { return "" }
            return "A played=\(self.isPlayed("A")) queued=\(self.audioManager.queue.contains { $0.id == "A" }) "
                + "cursorPending=\(self.manager.episodeActionSync.hasPendingCursorToken)"
        }

        await runForegroundSync()

        let entries = log.entries
        let pull = entries.firstIndex { $0.hasSuffix("/playback/recent") }
        let rss = entries.firstIndex { $0.hasPrefix("rss:") }
        XCTAssertNotNil(rss, "the cycle must refresh feeds — log: \(entries)")
        XCTAssertNotNil(pull, "the cycle must pull the window — log: \(entries)")
        if let pull, let rss { XCTAssertLessThan(pull, rss, "the window must be pulled before RSS — log: \(entries)") }
        XCTAssertEqual(fetcher.snapshots.first, "A played=true queued=false cursorPending=true",
                       "by the time feeds refresh, A is played and out of Up Next, and the window is not yet acknowledged")
        XCTAssertEqual(audioManager.queue.map(\.id), ["B"])
        XCTAssertEqual(storedCursor, windowCursor, "the window is acknowledged after the refresh, once applied in full")
    }

    func test_foreground_newEpisodeCompletedElsewhere_isMarkedPlayed_andNotAutoQueued() async {
        settingsManager.defaultAutoQueueMode = .normal
        await wireAndDrainLaunchPull()
        serveCompletedWindow(["NEW-E"])
        fetcher.stubbedResults[feedUrl] = (
            podcast: ParsedPodcast(title: "Order Show"),
            episodes: [
                ParsedEpisode(guid: "NEW-E", title: "Finished elsewhere", audioUrl: audioUrl("NEW-E"),
                              pubDate: Date(), durationSeconds: 3600),
                ParsedEpisode(guid: "NEW-F", title: "Not yet heard", audioUrl: audioUrl("NEW-F"),
                              pubDate: Date(timeIntervalSinceNow: -60), durationSeconds: 3600),
            ]
        )
        var queueHistory: Set<String> = []
        let previous = audioManager.onQueueChanged
        audioManager.onQueueChanged = { [weak self] in
            previous?()
            self?.audioManager.queue.forEach { queueHistory.insert($0.id) }
        }

        await runForegroundSync()

        audioManager.queue.forEach { queueHistory.insert($0.id) }
        XCTAssertTrue(isPlayed("NEW-E"), "the completion pulled before the refresh lands on the episode it inserted")
        XCTAssertFalse(queueHistory.contains("NEW-E"), "an episode finished elsewhere must never be auto-queued")
        XCTAssertTrue(queueHistory.contains("NEW-F"), "control: auto-queue ran for the unheard new episode")
        XCTAssertEqual(storedCursor, windowCursor, "the window's completion resolved, so the window is acknowledged")
    }

    /// A new episode another device already started: the pull, now ahead of the refresh,
    /// carries its position before the episode exists here. It must still land in the
    /// same sync, as it did when the pull ran after the refresh.
    func test_foreground_newEpisodeStartedElsewhere_getsItsPositionInTheSameSync() async {
        await wireAndDrainLaunchPull()
        let state = #"{"podcastUrl":"\#(feedUrl)","episodeUrl":"\#(audioUrl("NEW-P"))","episodeGuid":"NEW-P","positionSec":1200,"durationSec":3600,"updatedAt":"2026-09-30T10:00:00Z","clientUpdatedAt":"2026-09-30T10:00:00Z","completed":false}"#
        ProOrderURLProtocol.setBody(#"{"states":[\#(state)],"timestamp":"\#(windowCursor)"}"#, forPath: "/playback/recent")
        fetcher.stubbedResults[feedUrl] = (
            podcast: ParsedPodcast(title: "Order Show"),
            episodes: [ParsedEpisode(guid: "NEW-P", title: "Started elsewhere", audioUrl: audioUrl("NEW-P"),
                                     pubDate: Date(), durationSeconds: 3600)]
        )

        await runForegroundSync()

        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == "NEW-P" })
        let episode = try? context.fetch(descriptor).first
        XCTAssertNotNil(episode, "precondition: the refresh inserted the episode")
        XCTAssertEqual(episode?.listenedSeconds, 1200, "the other device's position must land in the same sync")
    }

    /// Re-adding an episode while the feeds refresh is a relisten the window predates. The
    /// window is applied in full after the refresh; it must not re-mark the episode played
    /// and drop it from Up Next.
    func test_foreground_reAddDuringTheFeedRefresh_survivesTheWindowApply() async {
        await wireAndDrainLaunchPull()
        serveCompletedWindow(["A"])
        ProOrderURLProtocol.setStatus(500, forPath: "/queue/add")   // the re-add is not yet confirmed
        audioManager.replaceQueue([item("A"), item("B")])
        fetcher.onFetch = { [weak self] in
            guard let self else { return "" }
            guard !self.audioManager.queue.contains(where: { $0.id == "A" }) else { return "A still queued" }
            let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == "A" })
            guard let a = try? self.context.fetch(descriptor).first else { return "A missing" }
            self.playerManager.addToQueue(a)
            return "re-added"
        }

        await runForegroundSync()

        XCTAssertEqual(fetcher.snapshots.first, "re-added", "precondition: the re-add ran during the refresh")
        XCTAssertTrue(audioManager.queue.contains { $0.id == "A" }, "the re-add survives the window's later apply")
        XCTAssertFalse(isPlayed("A"), "and stays unplayed")
    }

    // MARK: - Cancellation

    func test_foreground_cancelledDuringThePull_neverStartsTheFeedRefresh_andLeavesTheCursor() async {
        await wireAndDrainLaunchPull()
        serveCompletedWindow(["A"])
        ProOrderURLProtocol.holdPath("/playback/recent")
        let orchestrator = ProSyncOrchestrator(client: client)
        let sync = Task {
            await orchestrator.sync(podcastManager: manager, playerManager: playerManager,
                                    downloadManager: downloadManager, settingsManager: settingsManager,
                                    conflictStrategy: .ask, isBackground: false)
        }
        for _ in 0..<20_000 where !ProOrderURLProtocol.isHolding && log.entries.allSatisfy({ !$0.hasPrefix("rss:") }) {
            await Task.yield()
        }
        sync.cancel()
        ProOrderURLProtocol.releaseHeld()
        _ = await sync.value

        XCTAssertFalse(log.entries.contains { $0.hasPrefix("rss:") }, "a sync cancelled at its pull must not refresh feeds — log: \(log.entries)")
        XCTAssertEqual(storedCursor, seededCursor, "nothing was applied, so nothing is acknowledged")
    }

    // MARK: - Background order (audit 05.4)

    /// The background order pulls, applies and commits the window BEFORE the refresh (the BGTask budget). A completion for
    /// an episode the refresh then inserts resolved no row when it was applied, and on Pro completion is never re-derived
    /// from position: the episode stayed unplayed for good and was auto-queued. This cycle's completions are applied
    /// again to the rows the refresh inserted, before auto-queue.
    func test_background_newEpisodeCompletedElsewhere_isMarkedPlayed_andNotAutoQueued() async {
        settingsManager.defaultAutoQueueMode = .normal
        await wireAndDrainLaunchPull()
        serveCompletedWindow(["NEW-E"])
        fetcher.stubbedResults[feedUrl] = (
            podcast: ParsedPodcast(title: "Order Show"),
            episodes: [
                ParsedEpisode(guid: "NEW-E", title: "Finished elsewhere", audioUrl: audioUrl("NEW-E"),
                              pubDate: Date(), durationSeconds: 3600),
                ParsedEpisode(guid: "NEW-F", title: "Not yet heard", audioUrl: audioUrl("NEW-F"),
                              pubDate: Date(timeIntervalSinceNow: -60), durationSeconds: 3600),
            ]
        )
        var queueHistory: Set<String> = []
        let previous = audioManager.onQueueChanged
        audioManager.onQueueChanged = { [weak self] in
            previous?()
            self?.audioManager.queue.forEach { queueHistory.insert($0.id) }
        }

        _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                         settingsManager: settingsManager, strategy: .ask, isBackground: true)

        audioManager.queue.forEach { queueHistory.insert($0.id) }
        XCTAssertTrue(isPlayed("NEW-E"), "the completion pulled before the refresh lands on the episode it inserted")
        XCTAssertFalse(queueHistory.contains("NEW-E"), "an episode finished elsewhere must never be auto-queued")
        XCTAssertTrue(queueHistory.contains("NEW-F"), "control: auto-queue ran for the unheard new episode")
        XCTAssertEqual(storedCursor, windowCursor, "the window's completion resolved, so the window is acknowledged")
    }

    /// Control: background sync already pulled first; unchanged.
    func test_background_stillPullsBeforeTheFeedRefresh() async {
        await wireAndDrainLaunchPull()
        serveCompletedWindow(["A"])

        _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                         settingsManager: settingsManager, strategy: .ask, isBackground: true)

        let entries = log.entries
        let pull = entries.firstIndex { $0.hasSuffix("/playback/recent") }
        let rss = entries.firstIndex { $0.hasPrefix("rss:") }
        XCTAssertNotNil(pull, "log: \(entries)")
        XCTAssertNotNil(rss, "log: \(entries)")
        if let pull, let rss { XCTAssertLessThan(pull, rss, "log: \(entries)") }
    }
}

// MARK: - Test doubles

private final class ProOrderStubAuth: AuthProvider, @unchecked Sendable {
    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { "test@example.com" }
    func signIn(email: String, password: String) async throws -> String { "stub-token" }
    func createUser(email: String, password: String) async throws -> String { "stub-token" }
    func getValidToken() async throws -> String { "stub-token" }
    func signOut() async {}
}

/// Path-keyed bodies and statuses (everything else answers `{}` with 200); logs each path
/// to the shared `OrderLog`; can park requests to one path until `releaseHeld()`.
private final class ProOrderURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var bodies: [String: String] = [:]
    nonisolated(unsafe) private static var statuses: [String: Int] = [:]
    nonisolated(unsafe) private static var log: OrderLog?
    nonisolated(unsafe) private static var heldPath: String?
    nonisolated(unsafe) private static var held: [(proto: ProOrderURLProtocol, thread: Thread)] = []
    private var stopped = false

    static func reset(log: OrderLog) {
        lock.withLock { bodies = [:]; statuses = [:]; self.log = log; heldPath = nil; held = [] }
    }
    static func setBody(_ body: String, forPath path: String) { lock.withLock { bodies[path] = body } }
    static func setStatus(_ status: Int, forPath path: String) { lock.withLock { statuses[path] = status } }
    static func holdPath(_ path: String) { lock.withLock { heldPath = path } }
    static var isHolding: Bool { lock.withLock { !held.isEmpty } }

    static func releaseHeld() {
        let parked: [(proto: ProOrderURLProtocol, thread: Thread)] = lock.withLock {
            defer { held = []; heldPath = nil }
            return held
        }
        for entry in parked {
            entry.proto.perform(#selector(deliverParked), on: entry.thread, with: nil, waitUntilDone: false)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let park: Bool = Self.lock.withLock {
            Self.log?.append(path)
            guard let heldPath = Self.heldPath, path.hasSuffix(heldPath) else { return false }
            Self.held.append((self, Thread.current))
            return true
        }
        if !park { deliver() }
    }

    @objc private func deliverParked() { if !stopped { deliver() } }

    private func deliver() {
        let path = request.url?.path ?? ""
        let (body, status): (String, Int) = Self.lock.withLock {
            (Self.bodies.first { path.hasSuffix($0.key) }?.value ?? "{}",
             Self.statuses.first { path.hasSuffix($0.key) }?.value ?? 200)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { stopped = true }
}

private enum ProBootstrapRun { @TaskLocal static var id: UUID? }
private struct ProBootstrapSession: AudioSessionActivating { nonisolated func activate() async {} }
private struct ProBootstrapInvalidResolver: EpisodeURLResolving {
    func resolveUrl(_ originalUrl: String, headers: [String: String]?) async -> String { "http://[" }
    func invalidate(_ url: String) async {}
}

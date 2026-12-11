import XCTest
import SwiftData
@testable import YourPods

/// Nextcloud / gpodder.net: an Up Next episode finished in ANOTHER app must leave Up Next
/// when YourPods syncs — not sit there until it is played, then play a few seconds and skip.
///
/// Before this fix, the gPodder profile marked such an episode played (the position
/// heuristic in the action apply) but nothing ever removed it from the queue:
/// `clearPlayedEpisodesFromQueue` had one caller, in `ProSyncOrchestrator`.
///
/// The prune keys on TWO facts, both required:
/// 1. the local Episode row is played, and
/// 2. the newest play-state action in this profile's action history implies completion.
/// The second is what keeps a deliberate relisten: re-adding a played episode records a
/// newer `play` at position 0 (the relisten marker), which Nextcloud ≥3.13.3 stores —
/// unlike `new`, which it discards.
@MainActor
final class GPodderUpNextPruneTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private var spy: UpNextPruneSpyClient!

    private let testProfileId = "test-gpodder-upnext-prune"
    private let feedUrl = "https://upnext-prune.example.com/feed"
    private let otherDevice = "antennapod-1"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        buildWorld()
    }

    override func tearDown() async throws {
        tearDownWorld()
        clearTestDefaults()
        try await super.tearDown()
    }

    // MARK: - Fixture

    private func buildWorld() {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")

        manager = PodcastManager(modelContext: context, feedFetcher: UnchangedFeedFetcher())
        audioManager = AudioManager()
        settingsManager = SettingsManager()
        downloadManager = DownloadManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.settingsManager = settingsManager
        manager.playerManager = playerManager
        manager.settingsManager = settingsManager
        manager.downloadManager = downloadManager
        spy = UpNextPruneSpyClient()

        let podcast = Podcast(url: feedUrl, title: "Prune Show")
        context.insert(podcast)
        for guid in ["A", "B", "C", "D"] {
            context.insert(Episode(guid: guid, title: "Episode \(guid)",
                                   audioUrl: "https://upnext-prune.example.com/\(guid).mp3",
                                   pubDate: Date(), durationSeconds: 3600, podcast: podcast))
        }
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
    }

    private func tearDownWorld() {
        playerManager?.cancelInFlightPlaybackSync()
        manager?.clearProfileData(profileId: testProfileId)
        spy = nil
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        context = nil
        container = nil
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId",
                    "subscriptionUrls_\(testProfileId)",
                    "lastSubscriptionSync_\(testProfileId)",
                    "lastEpisodeActionSync_\(testProfileId)",
                    "pendingSubscriptionAdds_\(testProfileId)",
                    "pendingSubscriptionFetches_\(testProfileId)",
                    "pendingSubscriptionRemovals_\(testProfileId)",
                    "episodeActionMap",
                    "syncConflictCounts",
                    "syncConflictStrategy",
                    // Every sync runs autoQueueExistingEpisodes; a mode another test left
                    // set would add an episode to the queue these tests assert on.
                    "defaultAutoQueueMode"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    /// Wires the spy the way the app does, then drains the launch pull `setSyncClient`
    /// starts, so it cannot land inside the window a test measures.
    private func wireClientAndDrainLaunchPull() async {
        manager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
    }

    private func episode(_ guid: String) -> Episode {
        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })
        return try! context.fetch(descriptor).first!
    }

    /// Played state read through a FRESH fetch — a pre-captured model handle can read
    /// stale after a background SyncStore write (memory: swiftdata-returned-reference-reads-stale).
    private func isPlayed(_ guid: String) -> Bool {
        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })
        return (try? context.fetch(descriptor).first?.isPlayed) ?? false
    }

    private func queue(_ guids: [String]) {
        audioManager.replaceQueue(guids.map { QueueItem.from(episode: episode($0))! })
    }

    private var queuedIds: [String] { audioManager.queue.map(\.id) }

    private func finish(_ guid: String, at timestamp: Int, device: String? = nil) -> EpisodeAction {
        EpisodeAction(podcast: feedUrl, episode: "https://upnext-prune.example.com/\(guid).mp3",
                      guid: guid, action: "play", timestamp: timestamp,
                      position: 3600, started: 0, total: 3600, device: device ?? otherDevice)
    }

    private func positionless(_ verb: String, _ guid: String, at timestamp: Int) -> EpisodeAction {
        EpisodeAction(podcast: feedUrl, episode: "https://upnext-prune.example.com/\(guid).mp3",
                      guid: guid, action: verb, timestamp: timestamp,
                      position: nil, started: nil, total: nil, device: otherDevice)
    }

    private func runGPodderSync(strategy: SyncStrategy? = nil) async {
        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: strategy ?? settingsManager.syncConflictStrategy,
            isBackground: false
        )
    }

    private var now: Int { Int(Date().timeIntervalSince1970) }

    // MARK: - The reported bug

    /// Scenario: another app finished A while it sat in YourPods' Up Next. After a
    /// gPodder sync, A is played AND gone from Up Next — under every conflict strategy,
    /// default (.ask) first, because completion is strategy-independent on gPodder.
    func test_Scenario_finishedElsewhere_leavesUpNext_afterGPodderSync() async {
        let strategies: [SyncStrategy] = [.ask, .serverWins, .deviceWins]
        for (row, strategy) in strategies.enumerated() {
            if row > 0 { tearDownWorld(); clearTestDefaults(); buildWorld() }
            settingsManager.syncConflictStrategy = strategy
            queue(["A", "B", "C"])
            await wireClientAndDrainLaunchPull()
            await spy.setServerEpisodeActions([finish("A", at: now - 600)])

            await runGPodderSync()

            XCTAssertTrue(isPlayed("A"),
                          "[\(strategy)] positive control: the pulled finish must mark A played")
            XCTAssertEqual(queuedIds, ["B", "C"], """
                [\(strategy)] A was finished in another app and is marked played here, but it \
                is still in Up Next after a gPodder sync. Nothing on the gPodder profile removes \
                played episodes from the queue, so the user meets it again by pressing play.
                """)
        }
    }

    /// The pull that `setSyncClient` starts at every cold launch lands played state before
    /// any orchestrator runs (and before the RSS refresh). It must prune Up Next too, so a
    /// cold launch shows the right queue a round trip after open.
    func test_launchPull_prunesFinishedElsewhere_beforeAnyOrchestratorRun() async {
        queue(["A", "B"])
        await spy.setServerEpisodeActions([finish("A", at: now - 600)])

        await wireClientAndDrainLaunchPull()

        XCTAssertTrue(isPlayed("A"), "positive control: the launch pull must mark A played")
        XCTAssertEqual(queuedIds, ["B"],
                       "the launch pull marked A played but left it in Up Next")
    }

    // MARK: - What must stay

    /// Only an episode whose newest play-state action is a finish may leave. A played row
    /// whose newest action is a later relisten marker stays; so does a played row with no
    /// action history at all (nothing says it was finished elsewhere).
    func test_prune_keepsPlayedRows_whoseNewestActionIsNotAFinish() async {
        await wireClientAndDrainLaunchPull()
        episode("A").markPlayedIfNeeded()
        episode("D").markPlayedIfNeeded()
        try! context.save()
        let marker = EpisodeAction(podcast: feedUrl, episode: "https://upnext-prune.example.com/A.mp3",
                                   guid: "A", action: "play", timestamp: now,
                                   position: 0, started: 0, total: 0, device: InstallIdentity.installId)
        manager.queueEpisodeAction(marker)
        queue(["A", "B", "D"])
        await spy.setServerEpisodeActions([finish("A", at: now - 3600), finish("B", at: now - 600)])

        await runGPodderSync()

        XCTAssertTrue(isPlayed("B"), "positive control: B's finish must mark it played")
        XCTAssertEqual(queuedIds, ["A", "D"], """
            B must leave (finished elsewhere). A must stay: its newest action is this install's \
            later relisten marker. D must stay: it is played but no action says it was finished.
            """)
    }

    /// A clip row of a finished episode stays: it is the clip that is queued, not the episode, and a clip is
    /// done by its own done mark. The row shares the episode's audio URL, so a lookup that reached it would
    /// find A's finish; an episode whose guid is, by a freak of a feed, the clip's id and which is played
    /// completes the match, so only skipping clip rows keeps the row.
    func test_prune_keepsAClipRowOfAFinishedEpisode() async {
        await wireClientAndDrainLaunchPull()
        let clipId = "ultra-moment:m1"
        let colliding = Episode(guid: clipId, title: "Collides", audioUrl: "https://upnext-prune.example.com/collides.mp3",
                                pubDate: Date(), durationSeconds: 3600, podcast: episode("A").podcast)
        context.insert(colliding)
        colliding.markPlayedIfNeeded()
        try! context.save()
        let clip = QueueClip(id: clipId, title: "A moment", startSec: 10, endSec: 70, parts: nil, episodeGuid: "A")!
        let clipRow = QueueItem(id: clipId, title: "Episode A", podcastTitle: "Prune Show",
                                audioUrl: "https://upnext-prune.example.com/A.mp3", artworkUrl: nil,
                                durationSeconds: 3600, positionSeconds: 0, podcastUrl: feedUrl, pubDate: nil,
                                queueClip: clip)
        audioManager.replaceQueue([QueueItem.from(episode: episode("A"))!, clipRow, QueueItem.from(episode: episode("B"))!])
        let collidingFinish = EpisodeAction(
            podcast: feedUrl, episode: "https://upnext-prune.example.com/collides.mp3", guid: clipId, action: "play",
            timestamp: now - 600, position: 3600, started: 0, total: 3600, device: otherDevice)
        await spy.setServerEpisodeActions([finish("A", at: now - 600), collidingFinish])

        await runGPodderSync()

        XCTAssertTrue(isPlayed("A"), "positive control: the pulled finish must mark A played")
        XCTAssertEqual(queuedIds, [clipId, "B"], "A's row left; its clip row and B stayed")
    }

    /// AntennaPod uploads a `delete` when it auto-deletes a finished download, and a
    /// `download` when it fetches one. On gpodder.net and Nextcloud <3.13.3 those rows reach
    /// us. A later position-less row must never displace the play-state row that carries the
    /// finish — or the finish silently disappears from the action history. The reverse
    /// order matters too: a delete already on record (from a response listed out of order,
    /// or a map an older build let a delete overwrite) must not make the finish look stale.
    func test_laterDeleteOrDownloadRow_neverHidesTheFinish() async {
        let rows: [(verb: String, deleteListedFirst: Bool, label: String)] = [
            ("delete", false, "finish then delete"),
            ("download", false, "finish then download"),
            ("DELETE", false, "finish then uppercase DELETE"),
            ("delete", true, "newer delete listed before the finish"),
        ]
        for (index, row) in rows.enumerated() {
            if index > 0 { tearDownWorld(); clearTestDefaults(); buildWorld() }
            queue(["A", "B"])
            await wireClientAndDrainLaunchPull()
            let finishRow = finish("A", at: now - 600)
            let laterRow = positionless(row.verb, "A", at: now - 300)
            await spy.setServerEpisodeActions(
                (row.deleteListedFirst ? [laterRow, finishRow] : [finishRow, laterRow])
                + [positionless("delete", "B", at: now - 300)])

            await runGPodderSync()

            XCTAssertEqual(manager.getLatestAction(for: "A")?.action, "play",
                           "[\(row.label)] the later \(row.verb) row displaced A's finish in the action history")
            XCTAssertTrue(isPlayed("A"), "[\(row.label)] A's finish must still mark it played")
            XCTAssertEqual(queuedIds, ["B"], """
                [\(row.label)] A must leave Up Next. B must stay: a delete with no play-state row \
                says nothing about listening.
                """)
            XCTAssertEqual(manager.getLatestAction(for: "B")?.action, "delete",
                           "[\(row.label)] a key with no play-state row still records its delete (Episode Activity shows it)")
        }
    }

    // MARK: - Relisten survives

    /// Scenario: A was finished elsewhere and is played here. The user re-adds it to Up
    /// Next. The re-add must record a newer `play` at position 0 (started 0, total 0) and
    /// upload it, so the next sync neither re-marks A played nor prunes it — and so the
    /// server (Nextcloud keeps one row per episode, and only `play` rows) holds the relisten.
    func test_Scenario_reAddOfPlayedEpisode_survivesTheNextSync() async {
        await wireClientAndDrainLaunchPull()
        let serverFinish = finish("A", at: now - 3600)
        await spy.setServerEpisodeActions([serverFinish])
        await runGPodderSync()
        XCTAssertTrue(isPlayed("A"), "precondition: A is played after the first sync")

        playerManager.addToQueue(episode("A"))

        let marker = manager.getLatestAction(for: "A")
        XCTAssertEqual(marker?.action, "play")
        XCTAssertEqual(marker?.position, 0)
        XCTAssertEqual(marker?.started, 0)
        XCTAssertEqual(marker?.total, 0, "total must be 0: Kasts marks played a play@0 whose total > 0 when its own duration is unknown")
        XCTAssertEqual(marker?.device, InstallIdentity.installId)

        await runGPodderSync()

        XCTAssertFalse(isPlayed("A"), """
            The re-added episode was re-marked played by the next sync: its old finish was still \
            the newest play-state action, so the whole-map apply replayed it.
            """)
        XCTAssertEqual(queuedIds, ["A"], "the re-added episode must stay in Up Next")
        let uploaded = await spy.uploadedActions
        XCTAssertTrue(uploaded.contains { $0.guid == "A" && $0.action == "play" && $0.position == 0
                                          && $0.started == 0 && $0.total == 0 },
                      "the relisten marker must be uploaded so it survives Force Pull and other devices")
    }

    /// Preview and shared-link adds queue a QueueItem built outside the library. When that item is a
    /// subscribed episode that is played here, it is a relisten too. Since audit 11.11 both sheets
    /// queue through `PlayerManager.enqueueExternalItem`, which records it.
    func test_previewAndSharedAdds_recordTheRelisten() throws {
        for file in ["YourPods/YourPods/Views/PodcastSearchView.swift",
                     "YourPods/YourPods/Views/SharedEpisodePreviewSheet.swift"] {
            let source = try String(contentsOf: repoRoot().appendingPathComponent(file), encoding: .utf8)
            XCTAssertTrue(source.contains("enqueueExternalItem(") || source.contains("recordQueueRelistenIfPlayed("), """
                \(file) inserts into Up Next directly. Without recordQueueRelistenIfPlayed a played \
                subscribed episode added there is pruned again at the next gPodder sync.
                """)
        }
        let player = try String(contentsOf: repoRoot().appendingPathComponent("YourPods/YourPods/State/PlayerManager.swift"),
                                encoding: .utf8)
        let enqueue = try XCTUnwrap(MainActorLibraryTraversalGuardTests.functionBody(named: "enqueueExternalItem", in: player))
        XCTAssertTrue(enqueue.contains("recordQueueRelistenIfPlayed("),
                      "enqueueExternalItem queues for the sheets, so it records the relisten")
    }

    /// The gPodder paths use the evidence-scoped prune, never Pro's clear (which keys on the
    /// played flag alone and would delete a relisten).
    func test_gPodderPaths_useTheEvidenceScopedPrune() throws {
        let orchestrator = try String(contentsOf: repoRoot().appendingPathComponent(
            "YourPods/YourPods/Services/Sync/GPodderSyncOrchestrator.swift"), encoding: .utf8)
        XCTAssertTrue(orchestrator.contains("pruneFinishedFromUpNext("))
        XCTAssertFalse(orchestrator.contains("clearPlayedEpisodesFromQueue("))
    }

    private func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }
}

// MARK: - Stubs

/// A gPodder-shaped client: no queue sync, canned episode actions, records uploads, and a
/// subscription delta that changes nothing (so seeded subscriptions survive).
actor UpNextPruneSpyClient: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private(set) var uploadedActions: [EpisodeAction] = []
    private var serverEpisodeActions: [EpisodeAction] = []

    func setServerEpisodeActions(_ actions: [EpisodeAction]) { serverEpisodeActions = actions }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: items, droppedItems: [])
    }

    func getQueue() async throws -> [QueueSyncItem] { [] }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        uploadedActions.append(contentsOf: actions)
        return []
    }

    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { serverEpisodeActions }
}

/// Answers "not modified" for every feed, so `refreshAllFeeds` runs its real control flow
/// with no network.
private final class UnchangedFeedFetcher: FeedFetching, @unchecked Sendable {
    func invalidateValidators(for urls: [String]) async {}

    func fetchFeed(url feedUrl: String,
                   authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        nil
    }
}

// MARK: - Mark Unplayed sticks on Nextcloud

/// Nextcloud: Mark Unplayed, and undoing "Mark all played", must stick.
///
/// Nextcloud gPodder Sync ≥3.13.3 keeps one `play` row per episode and answers a `new`
/// upload 200 while discarding it. Mark Unplayed was sent as `new`, so the server kept the
/// old finish: a Force Pull (which clears the local action map) re-marked the episode
/// played and the Up Next prune removed it. Undoing a bulk mark-played was local-only, so
/// the next sync replayed the bulk finish the same way. Both now record the relisten
/// marker (`play` at 0, started 0, total 0), which replaces the finish on the server.
/// gpodder.net stores `new`, so Mark Unplayed keeps sending it there.
@MainActor
final class NextcloudUnplayPersistenceTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!

    private let testProfileId = "test-nextcloud-unplay"
    private let feedUrl = "https://unplay.example.com/feed"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        NextcloudStoreURLProtocol.reset(feedUrl: feedUrl)
    }

    override func tearDown() async throws {
        playerManager?.cancelInFlightPlaybackSync()
        manager?.clearProfileData(profileId: testProfileId)
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        context = nil
        container = nil
        clearTestDefaults()
        NextcloudStoreURLProtocol.reset(feedUrl: nil)
        try await super.tearDown()
    }

    // MARK: - Fixture

    private func clearTestDefaults() {
        for key in ["activeProfileId",
                    "subscriptionUrls_\(testProfileId)",
                    "lastSubscriptionSync_\(testProfileId)",
                    "lastEpisodeActionSync_\(testProfileId)",
                    "pendingSubscriptionAdds_\(testProfileId)",
                    "pendingSubscriptionFetches_\(testProfileId)",
                    "pendingSubscriptionRemovals_\(testProfileId)",
                    "episodeActionMap", "syncConflictCounts", "syncConflictStrategy",
                    "defaultAutoQueueMode"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    private func audioUrl(_ guid: String) -> String { "https://unplay.example.com/\(guid).mp3" }

    /// A real GPodderClient over a Nextcloud-shaped store, wired the way the app does. The
    /// server already holds another app's finish of every guid in `finishedElsewhere`.
    private func buildAndWire(flavor: GPodderClient.ServerFlavor, finishedElsewhere: [String]) async {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")

        manager = PodcastManager(modelContext: context, feedFetcher: UnchangedFeedFetcher())
        audioManager = AudioManager()
        settingsManager = SettingsManager()
        downloadManager = DownloadManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.settingsManager = settingsManager
        manager.playerManager = playerManager
        manager.settingsManager = settingsManager
        manager.downloadManager = downloadManager

        let podcast = Podcast(url: feedUrl, title: "Unplay Show")
        context.insert(podcast)
        for guid in ["A", "B"] {
            context.insert(Episode(guid: guid, title: "Episode \(guid)", audioUrl: audioUrl(guid),
                                   pubDate: Date(), durationSeconds: 3600, podcast: podcast))
        }
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()

        for guid in finishedElsewhere {
            NextcloudStoreURLProtocol.seed(EpisodeAction(
                podcast: feedUrl, episode: audioUrl(guid), guid: guid, action: "play",
                timestamp: Int(Date().timeIntervalSince1970) - 3600,
                position: 3600, started: 0, total: 3600, device: "antennapod-1"))
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [NextcloudStoreURLProtocol.self]
        let client = GPodderClient(baseUrl: "https://nc.example.com", username: "listener",
                                   password: "secret", deviceId: "test-device", flavor: flavor,
                                   session: URLSession(configuration: sessionConfig))
        manager.setSyncClient(client, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
    }

    private func sync() async {
        _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                         settingsManager: settingsManager, strategy: .ask, isBackground: false)
    }

    private func episode(_ guid: String) -> Episode {
        try! context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first!
    }

    private func isPlayed(_ guid: String) -> Bool {
        (try? context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first?.isPlayed) ?? false
    }

    /// Polls without sleeping: the condition is re-read after every yield.
    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for: \(what)"); return }
            await Task.yield()
        }
    }

    private func assertStoredRowIsTheRelistenMarker(_ guid: String, _ message: String,
                                                    file: StaticString = #filePath, line: UInt = #line) {
        let row = NextcloudStoreURLProtocol.storedRow(for: audioUrl(guid))
        XCTAssertEqual(row?.action, "play", message, file: file, line: line)
        XCTAssertEqual(row?.position, 0, message, file: file, line: line)
        XCTAssertEqual(row?.started, 0, message, file: file, line: line)
        XCTAssertEqual(row?.total, 0, message, file: file, line: line)
    }

    // MARK: - Mark Unplayed

    /// Exactly Nextcloud: gpodder.net stores `new`, so it keeps getting `new`.
    func test_markUnplayed_uploadsTheRelistenMarkerOnNextcloud_andNewOnGpodderNet() async throws {
        let rows: [(flavor: GPodderClient.ServerFlavor, expectedVerb: String, expectedPosition: Int)] = [
            (.nextcloud, "play", 0),
            (.gpodderNet, "new", 0),
        ]
        for row in rows {
            await buildAndWire(flavor: row.flavor, finishedElsewhere: ["A"])
            XCTAssertTrue(isPlayed("A"), "precondition (\(row.flavor)): the server's finish marked A played")

            manager.markEpisodeAsUnplayed(podcastUrl: feedUrl, episodeGuid: "A")
            await waitUntil("an upload for A (\(row.flavor))") {
                NextcloudStoreURLProtocol.uploads.contains { $0.guid == "A" }
            }

            let uploaded = NextcloudStoreURLProtocol.uploads.filter { $0.guid == "A" }
            XCTAssertEqual(uploaded.map(\.action), [row.expectedVerb], "\(row.flavor)")
            XCTAssertEqual(uploaded.first?.position, row.expectedPosition, "\(row.flavor)")
            try await resetFixture()
        }
    }

    /// The class's `setUp`/`tearDown`. They are `async throws` overrides (Swift 6 mode), so the
    /// reset awaits them: a bare `setUp()` in a synchronous function would resolve to XCTestCase's
    /// synchronous no-op and silently reset nothing.
    private func resetFixture() async throws {
        try await tearDown()
        try await setUp()
    }

    func test_markUnplayed_onNextcloud_sticksThroughForcePull_andStaysInUpNext() async throws {
        await buildAndWire(flavor: .nextcloud, finishedElsewhere: ["A"])
        XCTAssertTrue(isPlayed("A"), "precondition: the server's finish marked A played")

        manager.markEpisodeAsUnplayed(podcastUrl: feedUrl, episodeGuid: "A")
        audioManager.replaceQueue([QueueItem.from(episode: episode("A"))!])
        await waitUntil("an upload for A") { NextcloudStoreURLProtocol.uploads.contains { $0.guid == "A" } }

        _ = try await manager.forcePullFromServer(strategy: .ask)
        await sync()

        XCTAssertFalse(isPlayed("A"), "Force Pull re-marked A played: the server still held the finish")
        XCTAssertEqual(audioManager.queue.map(\.id), ["A"], "A left Up Next")
        assertStoredRowIsTheRelistenMarker("A", "the server must hold the un-play, not the old finish")
    }

    // MARK: - Undo of Mark All Played

    func test_undoOfMarkAllPlayed_onNextcloud_survivesTheNextSync() async {
        await buildAndWire(flavor: .nextcloud, finishedElsewhere: ["B"])
        XCTAssertTrue(isPlayed("B"), "precondition: B was finished elsewhere")
        audioManager.replaceQueue([QueueItem.from(episode: episode("A"))!])
        let podcast = manager.subscriptions.first { $0.url == feedUrl }!

        manager.markAllEpisodesAsPlayed(for: podcast)
        await waitUntil("the bulk finish of A on the server") {
            NextcloudStoreURLProtocol.storedRow(for: self.audioUrl("A"))?.position == 3600
        }
        guard let entry = manager.mostRecentBulkAction(for: podcast) else {
            return XCTFail("precondition: the bulk action banked an undo entry")
        }
        manager.undoBulkAction(entry)
        XCTAssertFalse(isPlayed("A"), "precondition: undo restored A locally")
        await manager.flushPendingEpisodeActions()

        await sync()

        XCTAssertFalse(isPlayed("A"), "the next sync replayed the undone bulk finish")
        XCTAssertEqual(audioManager.queue.map(\.id), ["A"], "A left Up Next")
        assertStoredRowIsTheRelistenMarker("A", "the server must hold the undo, not the bulk finish")
        XCTAssertTrue(isPlayed("B"), "B was played before the bulk action, so undo leaves it played")
        XCTAssertEqual(NextcloudStoreURLProtocol.storedRow(for: audioUrl("B"))?.position, 3600,
                       "and writes nothing for it")
    }
}

/// A Nextcloud gPodder Sync store (≥3.13.3): one row per episode URL, `play` rows only — a
/// `new` upload is answered 200 and discarded. Every pull returns every row, the harshest
/// case (a Force Pull). Subscriptions always list the one test feed.
private final class NextcloudStoreURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var rows: [String: EpisodeAction] = [:]
    nonisolated(unsafe) private static var uploaded: [EpisodeAction] = []
    nonisolated(unsafe) private static var feedUrl: String?

    static func reset(feedUrl: String?) {
        lock.withLock { rows = [:]; uploaded = []; Self.feedUrl = feedUrl }
    }

    static func seed(_ action: EpisodeAction) { lock.withLock { rows[action.episode] = action } }

    static func storedRow(for episodeUrl: String) -> EpisodeAction? { lock.withLock { rows[episodeUrl] } }

    static var uploads: [EpisodeAction] { lock.withLock { uploaded } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let path = url.path
        let now = Int(Date().timeIntervalSince1970)
        let isActions = path.hasSuffix("/episode_action") || path.hasSuffix("/episode_action/create")
            || path.contains("/api/2/episodes/")
        var body = "{}"
        if request.httpMethod == "POST", isActions, let data = Self.bodyData(of: request),
           let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            let actions = list.compactMap { EpisodeAction.from(json: $0) }
            Self.lock.withLock {
                Self.uploaded.append(contentsOf: actions)
                for action in actions where action.action.lowercased() != "new" {
                    Self.rows[action.episode] = action
                }
            }
            body = #"{"timestamp":\#(now),"update_urls":[]}"#
        } else if request.httpMethod == "GET", isActions {
            let rows = Self.lock.withLock { Array(Self.rows.values) }
            let json = (try? JSONSerialization.data(withJSONObject: [
                "actions": rows.map { $0.toUploadJSON() }, "timestamp": now,
            ] as [String: Any])) ?? Data()
            body = String(decoding: json, as: UTF8.self)
        } else if request.httpMethod == "GET", path.contains("subscriptions") {
            let feeds = Self.lock.withLock { Self.feedUrl.map { [$0] } ?? [] }
            let json = (try? JSONSerialization.data(withJSONObject: [
                "add": feeds, "remove": [String](), "timestamp": now,
            ] as [String: Any])) ?? Data()
            body = String(decoding: json, as: UTF8.self)
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession hands a protocol the body as a stream, not `httpBody`.
    private static func bodyData(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

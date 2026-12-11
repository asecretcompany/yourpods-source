import XCTest
import SwiftData
@testable import YourPods

/// Tests for `GPodderSyncOrchestrator` — subscriptions + RSS + episode actions.
///
/// The gPodder orchestrator must sync subscriptions and episode actions via
/// the `SyncClient` protocol, refresh RSS feeds, and run auto-queue/download.
/// It must NEVER call queue sync, settings sync, stats flush, or groups sync
/// — those are Pro-only operations.
@MainActor
final class GPodderSyncOrchestratorTests: XCTestCase {
    func test_gPodder_factoryNeverWaitsAtProQueueFence() async throws {
        try await assertRelistenQueueFenceProfile(.gpodder, publicEntry: false)
    }


    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private let testProfileId = "test-profile-gpodder-orch"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, Annotation.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        // The spy represents this concrete saved remote binding. An active ID alone no longer
        // licenses a profileless unknown client to publish discovery work under a Vault owner.
        let profile = ServerProfile(id: testProfileId, name: "gPodder test account",
                                    baseUrl: "https://gpodder.example.test", username: "listener",
                                    deviceId: "test-device", profileType: .gpodder)
        UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        manager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        settingsManager = SettingsManager.withTestAccounts()
        downloadManager = DownloadManager()
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
    }

    override func tearDown() async throws {
        clearTestDefaults()
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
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
            "pendingSubscriptionAdds_\(testProfileId)",
            "pendingSubscriptionRemovals_\(testProfileId)",
            "pendingSubscriptionFetches_\(testProfileId)",
            "pendingFavoritePushes_\(testProfileId)",
            "pendingFavoritePushes_global",
            "episodeActionMap",
            "serverProfiles",
            "proPodcastSettingsBase_gpodder-orch-neg",
            "proPodcastSettingsBasePromotions_gpodder-orch-neg",
            "podcastSettingsCursor_\(testProfileId)_gpodder-orch-neg",
            NotesLimitParking.defaultsKey,
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Ultra done marks never go through this profile

    /// A pending done mark waits for a YourPods Pro sync. This profile's sync neither posts it nor drops it, even though the
    /// client it holds could take it.
    func test_gPodder_neverPostsAnUltraDoneMark_andLeavesItPending() async throws {
        let spy = GPodderOrchestratorSpy()
        let outbox = try UltraDoneMarkTestSupport.makeOutbox(self, pending: ["ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11"])
        playerManager.ultraPlayedOutbox = outbox
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let posted = await spy.clipPlayedIds
        XCTAssertEqual(posted, [], "the done-mark step belongs to the YourPods Pro orchestrator alone")
        XCTAssertEqual(outbox.pending.map(\.clipId), ["ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11"])
    }

    /// The after-sync pass is `refreshAndSync`'s, not this orchestrator's. In an
    /// Ultra-only world with a mark and a vote owed and the pass wired on the manager, this orchestrator's own `sync` makes no call
    /// to the Ultra server.
    func test_sync_makesNoUltraCall_fromInsideTheOrchestrator_evenInUltraOnlyMode() async throws {
        UltraPassURLProtocol.reset()
        defer { UltraPassURLProtocol.reset() }
        let profile = ServerProfile(id: testProfileId, name: "gPodder test account", baseUrl: "https://gpodder.example.test",
                                    username: "listener", deviceId: "test-device", profileType: .gpodder)
        let rig = try UltraAfterSyncRig(test: self, active: profile, mode: UltraOnlyWireWorld.yourPods.id, marks: 1, votes: 1)
        manager.afterSyncPass = { await rig.pass.run() }
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        XCTAssertEqual(UltraPassURLProtocol.calls, [], "a gPodder sync sends the Ultra server nothing: the pass is refreshAndSync's")
        // Control: the same world's pass does send, so the empty list above is the orchestrator's doing.
        await rig.pass.run()
        XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed", "submitVote"])
    }

    /// In Ultra-only mode a show the gPodder server removes leaves the library, the removal hook records
    /// one unfollow for the followed show, and the after-sync pass ends the follow once the orchestrator has returned. What the gPodder
    /// client is sent is identical to a control run with the mode absent, which records and sends nothing.
    func test_aServerRemoval_inUltraOnlyMode_queuesOneUnfollow_andTheSyncSendsItAfterTheOrchestrator() async throws {
        let follows = try JSONDecoder().decode(UltraFollowsAnswer.self, from: UltraFixtures.data("ultra-follows-response")).follows
        let show = try XCTUnwrap(follows.first?.feedUrl, "the fixture's followed show")
        let keeper = "https://gpodder-unfollow.example.com/keeper"
        struct Run { let gPodderLog: [String]; let ultraCalls: [String]; let ultraBeforeThePass: [String]; let owed: Int; let fired: [[String]] }

        /// One `refreshAndSync` of a gPodder profile whose library holds `shows`, against a pull answering `add`/`remove`, with
        /// `owed` already recorded in the unfollow outbox. A show in `unfetchable` fails its feed fetch (it arrives in the profile's
        /// set but not in the store).
        func run(mode: String?, shows: [String], add: [String] = [], remove: [String], owed: [String] = [],
                 unfetchable: [String] = []) async throws -> Run {
            try await tearDown()
            try await setUp()
            UltraPassURLProtocol.reset()
            let profile = ServerProfile(id: testProfileId, name: "gPodder test account", baseUrl: "https://gpodder.example.test",
                                        username: "listener", deviceId: "test-device", profileType: .gpodder)
            // No network for the feed refresh.
            let fetcher = ScriptedFeedFetcher()
            fetcher.fail(unfetchable, as: .returnsNil)
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.downloadManager = downloadManager
            manager.settingsManager = settingsManager
            playerManager.podcastManager = manager
            for url in shows { context.insert(Podcast(url: url, title: url)) }
            try context.save()
            for url in shows { manager.associateWithCurrentProfile(url: url) }
            UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
            let rig = try UltraAfterSyncRig(test: self, active: profile, mode: mode, marks: 0, votes: 0, unfollowsOwed: owed)
            rig.inputs.follows = follows
            rig.readsTheLibrary(of: manager)
            var fired: [[String]] = []
            rig.observeRemovals(on: manager) { fired.append($0) }
            let spy = GPodderOrchestratorSpy()
            var ultraBeforeThePass: [String] = []
            manager.afterSyncPass = {
                let orchestratorDone = await spy.getEpisodeActionsCalled
                XCTAssertTrue(orchestratorDone, "the pass runs after the orchestrator's last step")
                ultraBeforeThePass = UltraPassURLProtocol.calls
                await rig.pass.run()
            }
            await spy.setSubscriptionDelta(add: add, remove: remove)
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")
            playerManager.cancelInFlightPlaybackSync()
            await playerManager.playbackSyncTask?.value
            manager.loadSubscriptions()
            XCTAssertEqual(Set(manager.subscriptions.map(\.url)), Set(shows), "precondition: the library holds the shows")
            let before = await spy.callLog.count

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            XCTAssertEqual(manager.activeProfileSubscriptionUrls, Set(shows).subtracting(remove).union(add),
                           "precondition: the pull's removals and additions applied to the profile's set")
            let log = await spy.callLog
            playerManager.cancelInFlightPlaybackSync()
            manager.afterSyncPass = nil
            return Run(gPodderLog: Array(log.dropFirst(before)), ultraCalls: UltraPassURLProtocol.calls,
                       ultraBeforeThePass: ultraBeforeThePass, owed: rig.unfollows.pending.count, fired: fired)
        }

        let ultraOnly = try await run(mode: UltraOnlyWireWorld.yourPods.id, shows: [show, keeper], remove: [show])
        let control = try await run(mode: nil, shows: [show, keeper], remove: [show])
        UltraPassURLProtocol.reset()

        XCTAssertEqual(ultraOnly.fired, [[show]], "the removal reached the hook once")
        XCTAssertEqual(ultraOnly.ultraBeforeThePass, [], "nothing went to the Ultra server before the pass")
        XCTAssertEqual(ultraOnly.ultraCalls, ["unfollow"], "exactly one unfollow, sent by the pass")
        XCTAssertEqual(ultraOnly.owed, 0, "and it settled the entry")
        XCTAssertEqual(control.fired, [[show]], "control: the hook fires with the mode absent too")
        XCTAssertEqual(control.ultraCalls, [], "control: with the mode absent nothing is sent")
        XCTAssertEqual(control.owed, 0, "control: and nothing is recorded")
        XCTAssertFalse(control.gPodderLog.isEmpty, "precondition: the gPodder client was called")
        XCTAssertEqual(ultraOnly.gPodderLog, control.gPodderLog, "the gPodder client is sent exactly what it is sent with the mode absent")

        // EDGE rows. The store may hold no `Podcast` row at all while the sync runs (the pull removed every show), and the cached
        // library list then still names what was removed; the profile's own set does not.
        let mode = UltraOnlyWireWorld.yourPods.id
        let rows: [(name: String, run: Run, fired: [[String]], calls: [String])] = [
            ("EDGE: the pull removes the library's only show", try await run(mode: mode, shows: [show], remove: [show]),
             [[show]], ["unfollow"]),
            ("EDGE: one pull removes every show of the library", try await run(mode: mode, shows: [show, keeper], remove: [show, keeper]),
             [[show, keeper]], ["unfollow"]),
            ("EDGE: the pull re-adds a removed show in the same sync, before its feed arrives: the follow stays",
             try await run(mode: mode, shows: [keeper], add: [show], remove: [], owed: [show], unfetchable: [show]),
             [], []),
        ]
        UltraPassURLProtocol.reset()
        for row in rows {
            XCTAssertEqual(row.run.fired, row.fired, "\(row.name): what reached the hook")
            XCTAssertEqual(row.run.ultraCalls, row.calls, "\(row.name): what reached the Ultra server")
            XCTAssertEqual(row.run.owed, 0, "\(row.name): the entry is settled")
        }
    }

    /// The gPodder client and its orchestrator are not edited by Ultra work, and name nothing of it.
    func test_theGPodderSources_nameNothingOfUltra() throws {
        for path in ["YourPods/YourPods/Networking/GPodderClient.swift", "YourPods/YourPods/Services/Sync/GPodderSyncOrchestrator.swift"] {
            let text = try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
            XCTAssertTrue(text.contains("GPodder"), "precondition: the scan read \(path)")
            XCTAssertNil(text.range(of: "ultra", options: .caseInsensitive), "\(path) names Ultra")
        }
    }

    // MARK: - No played state or position is invented for a new episode

    /// The Pro background order re-applies its cycle's completions and positions to the rows the refresh inserts. Here a
    /// background sync whose refresh inserts an episode nobody played leaves it unplayed and at 0.
    func test_gPodder_background_newEpisodeNobodyPlayed_staysUnplayedAtZero() async {
        let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
        manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        let feedUrl = "https://gpodder-bg-new.example.com/feed"
        context.insert(Podcast(url: feedUrl, title: "gPodder Background Show"))
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
        fetcher.stubbedResults[feedUrl] = (
            podcast: ParsedPodcast(title: "gPodder Background Show"),
            episodes: [ParsedEpisode(guid: "gpodder-bg-new-1", title: "Ep", audioUrl: "https://gpodder-bg-new.example.com/1.mp3",
                                     pubDate: Date(), durationSeconds: 1800)]
        )
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins, isBackground: true)

        let episode = try? context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == "gpodder-bg-new-1" })).first
        XCTAssertNotNil(episode, "precondition: the refresh inserted the episode")
        XCTAssertEqual(episode?.isPlayed, false)
        XCTAssertEqual(episode?.listenedSeconds, 0)
    }

    // MARK: - The Pro delta cursor is never touched here

    /// The `/playback/recent` cursor, its commit and its withhold belong to `ProSyncOrchestrator`'s window apply and page
    /// drain. A gPodder sync pulls no window, so it neither holds nor stores a cursor token.
    func test_gPodder_neverHoldsOrStoresTheProDeltaCursor() async {
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        let tokenKey = "lastEpisodeActionSyncToken_\(testProfileId)"
        UserDefaults.standard.removeObject(forKey: tokenKey)

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        XCTAssertNil(UserDefaults.standard.string(forKey: tokenKey), "no cursor is committed or escaped on gPodder")
        XCTAssertFalse(manager.episodeActionSync.hasPendingCursorToken, "and no window waits to be acknowledged")
        XCTAssertFalse(manager.episodeActionSync.lastPulledWindow.hasMore, "so there is no page to drain")
    }

    // MARK: - The one-time hidden re-read never runs here

    /// Hidden state syncs only on a YourPods profile, and only `ProSyncOrchestrator` re-reads it. A gPodder sync, even with
    /// a delta cursor stored under its profile id, plans no re-read, sets no flag and leaves the hidden set as it was.
    func test_gPodder_neverRereadsHiddenFlags() async {
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        let tokenKey = "lastEpisodeActionSyncToken_\(testProfileId)"
        let doneKey = EpisodeActionSyncService.hiddenRereadDoneKeyPrefix + testProfileId
        let cursorKey = EpisodeActionSyncService.hiddenRereadCursorKeyPrefix + testProfileId
        UserDefaults.standard.set("2026-08-01T00:00:00.000001Z", forKey: tokenKey)
        defer { for key in [tokenKey, doneKey, cursorKey, "hiddenEpisodeGuids"] { UserDefaults.standard.removeObject(forKey: key) } }
        manager.episodeActionSync.applyHiddenChanges([HiddenStateChange(guid: "hidden-on-gpodder", hidden: true)], origin: .localUserAction)

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        XCTAssertNil(UserDefaults.standard.object(forKey: doneKey), "no re-read is planned or marked done on gPodder")
        XCTAssertNil(UserDefaults.standard.object(forKey: cursorKey), "and none is left to resume")
        XCTAssertTrue(manager.episodeActionSync.isHidden(guid: "hidden-on-gpodder"), "the hidden set is not the server's here")
    }

    // MARK: - Ultra votes never go through this profile

    /// An owed vote waits for a YourPods Pro sync. This profile's sync neither sends it nor drops it, even though the client it
    /// holds could take it.
    func test_gPodder_neverDrainsAnUltraVote_andLeavesItOwed() async throws {
        let spy = GPodderOrchestratorSpy()
        let outbox = try UltraVoteTestSupport.makeOutbox(self, pending: [.summary])
        playerManager.ultraVoteOutbox = outbox
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let sent = await spy.submittedVotes
        XCTAssertEqual(sent, [], "the vote drain belongs to the YourPods Pro orchestrator alone")
        XCTAssertEqual(outbox.book.pendingVotes(account: UltraVoteTestSupport.account).map(\.target.kind), [.summary])
    }

    // MARK: - Listening stats never go through this profile

    /// Buffered listening events are uploaded by the YourPods Pro orchestrator alone. This profile's sync neither sends
    /// nor drops them.
    func test_gPodder_neverUploadsListeningStats_andLeavesThemBuffered() async {
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let event = ProStatsEvent(podcastUrl: "https://example.com/feed", episodeUrl: "https://example.com/s.mp3", episodeGuid: "s",
                                  eventType: .listen, fromPosSec: 0, toPosSec: 60, durationSec: 60, contentSec: 60, speed: 1,
                                  deviceId: "d")
        await playerManager.statsBuffer.record(event)

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let buffered = await playerManager.statsBuffer.pending
        XCTAssertEqual(buffered.map(\.id), [event.id], "the stats upload belongs to the YourPods Pro orchestrator alone")
    }

    // MARK: - Stops owed to the server never go through this profile

    /// A stop this device owes the server waits for a YourPods Pro sync: a gPodder server has no now-playing channel. This
    /// profile's sync neither replays it nor drops it. The spy is not a `GPodderClient`, so the stop's owner resolves and a
    /// drain moved into a step this profile shares would send it through the spy (whose `nil` answer would also retire it).
    func test_gPodder_neverReplaysAPendingStop_andLeavesItPending() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gpodder-orch-stops-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: dir.appendingPathComponent("baselines.json"))
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
        let owner = try XCTUnwrap(playerManager.stopOutboxOwner, "precondition: the stop could be sent through this spy")
        playerManager.playbackBaselines.recordStop(
            .fixture(owner: owner, url: "https://example.com/gp-stopped.mp3", at: Date(timeIntervalSince1970: 1_700_000_000)))

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let rows = await spy.syncPlaybackCalls
        XCTAssertEqual(rows, [], "the stop replay belongs to the YourPods Pro orchestrator alone")
        XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: owner).count, 1, "and the stop stays owed")
    }

    // MARK: - Un-completes owed to the server never go through this profile

    /// The control for the test below: its claim is an ABSENT call, which proves nothing unless the spy would have recorded
    /// one. Driven directly, it does.
    func test_theSpyRecordsUncompletes_soAnAbsentCallMeansSomething() async throws {
        let spy = GPodderOrchestratorSpy()
        let before = await spy.uncompletedUrls
        XCTAssertEqual(before, [], "precondition: nothing recorded yet")
        try await spy.uncompletePlayback(podcastUrl: "https://example.com/feed", episodeUrl: "https://example.com/gp-owed.mp3",
                                         episodeGuid: "gp-owed", clientUpdatedAt: nil)
        let after = await spy.uncompletedUrls
        XCTAssertEqual(after, ["https://example.com/gp-owed.mp3"])
    }

    /// An un-complete waits for a YourPods Pro sync: this profile's sync neither replays it nor drops it, even though the
    /// client it holds could take it (the control above proves the spy would have recorded the call).
    func test_gPodder_neverSendsAnOwedUncomplete_andLeavesItOwed() async throws {
        defer { UserDefaults.standard.removeObject(forKey: "pendingUncompletes_\(testProfileId)") }
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
        manager.episodeActionSync.recordPendingUncomplete(guid: "gp-owed", .init(
            podcastUrl: "https://example.com/feed", episodeUrl: "https://example.com/gp-owed.mp3",
            stamp: Date().addingTimeInterval(-3600), restoredPosition: nil, restoredTotal: nil, restoredTimestamp: nil))

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let sent = await spy.uncompletedUrls
        XCTAssertEqual(sent, [], "the un-complete replay belongs to the YourPods Pro orchestrator alone")
        XCTAssertEqual(manager.episodeActionSync.pendingUncompletes().count, 1, "and it stays owed")
    }

    // MARK: - Translations never go through this profile

    /// The control for the two tests below: their claim is an ABSENT call, which proves nothing unless the spy would have
    /// recorded one. Driven directly, it does.
    func test_theSpyRecordsTranslationCalls_soAnAbsentCallMeansSomething() async throws {
        let spy = GPodderOrchestratorSpy()
        let before = await spy.translationCalls
        XCTAssertEqual(before, [], "precondition: nothing recorded yet")
        _ = try await spy.pullTranslations(since: nil)
        _ = try await spy.pushTranslations([])
        let after = await spy.translationCalls
        XCTAssertEqual(after, ["pull", "push"])
    }

    /// A pending translation waits for a YourPods Pro sync. This profile's sync neither pulls nor pushes it, even though the
    /// client it holds could take it.
    func test_gPodder_neverSyncsTranslations_andLeavesThemPending() async throws {
        let spy = GPodderOrchestratorSpy()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gpodder-translations-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = TranslationLibrary(store: TranslationRecordStore(directory: directory), activeBinding: { "pro-1" })
        await library.save(TranslationRecord(
            feedUrl: "https://feeds.example.com/show.xml", guid: "ep-1", enclosureUrl: "https://cdn.example.com/1.mp3",
            kind: .translation, lang: "nl", updatedAt: "2026-10-16T18:00:00.000Z", text: TranslationText(title: "Titel")))
        manager.translations = library
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let calls = await spy.translationCalls
        XCTAssertEqual(calls, [], "the translations step belongs to the YourPods Pro orchestrator alone")
        let pending = await library.pending(binding: "pro-1")
        XCTAssertEqual(pending.count, 1, "the record is still waiting")
    }

    // MARK: - Saved lists never go through this profile

    /// A list the listener made waits for a YourPods Pro sync. This profile's sync neither reads nor uploads it, even though the
    /// client it holds could take it. The control at the end: the same engine, list and spy, run directly, do sync it, so the
    /// absent call means something.
    func test_gPodder_neverSyncsSavedLists_andLeavesThemPending() async throws {
        let spy = GPodderOrchestratorSpy()
        let (engine, list) = try await SavedListTestSupport.makeEngine(self)
        playerManager.savedListEngine = engine
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let calls = await spy.listCalls
        XCTAssertEqual(calls, [], "the lists step belongs to the YourPods Pro orchestrator alone")
        XCTAssertEqual(SavedListTestSupport.record(list.id, in: engine)?.bases, [:], "the list is still waiting")
        XCTAssertNil(SavedListTestSupport.record(list.id, in: engine)?.createSentTo, "and no create was started")

        await engine.sync(using: spy, account: "listener", isCurrent: { true })
        let control = await spy.listCalls
        XCTAssertEqual(control, ["fetchLists", "putList"], "the control: a pass through this spy is recorded")
        XCTAssertNotNil(SavedListTestSupport.record(list.id, in: engine)?.bases["listener"], "the control: and applied")
    }

    // MARK: - The unset syncConflictStrategy is never stored through this profile

    /// The control for the test below: its claim is an ABSENT call, which proves nothing unless the spy would have recorded one.
    func test_theSpyRecordsProfileSettingsCalls_soAnAbsentCallMeansSomething() async throws {
        let spy = GPodderOrchestratorSpy()
        _ = try await spy.getProfileSettings(profileName: "yourpodssync")
        try await spy.patchProfileSettings(profileName: "yourpodssync", payload: ["syncConflictStrategy": .string("ask")])
        let calls = await spy.profileSettingsCalls
        XCTAssertEqual(calls, ["get", "patch"])
    }

    /// The one-time store of an unset `syncConflictStrategy` is a step of the YourPods Pro settings reconcile. This profile's
    /// sync, on a device whose active profile is a Pro one on the default Sync Profile Name and whose client would answer a
    /// settings read without the key, never reads or PATCHes the global settings and records no marker.
    func test_gPodder_neverStoresAnUnsetSyncConflictStrategy() async throws {
        let proProfile = ServerProfile(id: testProfileId, name: "Pro", baseUrl: "https://api.yourpods.app",
                                       username: "test", deviceId: "test-device",
                                       profileType: .yourpodsPro, proProfileName: "yourpodssync")
        UserDefaults.standard.set(try JSONEncoder().encode([proProfile]), forKey: "serverProfiles")
        let markerKey = SettingsManager.conflictStrategyStoredKey(profileId: testProfileId)
        defer { UserDefaults.standard.removeObject(forKey: markerKey) }
        settingsManager = SettingsManager.withTestAccounts()
        manager.settingsManager = settingsManager
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let reachedTheClient = await spy.pullSubscriptionsCalled
        XCTAssertTrue(reachedTheClient, "precondition: the sync reached the client")
        let calls = await spy.profileSettingsCalls
        XCTAssertEqual(calls, [], "the global settings reconcile belongs to the YourPods Pro orchestrator alone")
        XCTAssertNil(UserDefaults.standard.object(forKey: markerKey), "and no marker is recorded")
    }

    // MARK: - Pending unstars never go through this profile

    /// The positive control for the test below: its claim is an ABSENT call, which proves nothing unless the spy
    /// would have recorded one. Driven directly, it does.
    func test_theSpyRecordsUnfavoriteBatches_soAnAbsentCallMeansSomething() async throws {
        let spy = GPodderOrchestratorSpy()
        let before = await spy.unfavoriteBatches
        XCTAssertEqual(before, [], "precondition: nothing recorded yet")

        try await spy.unfavoriteEpisodes(["https://cdn.example.com/a.mp3", "https://cdn.example.com/b.mp3"])
        try await spy.unfavoriteEpisodes(["https://cdn.example.com/c.mp3"])

        let after = await spy.unfavoriteBatches
        XCTAssertEqual(after, [["https://cdn.example.com/a.mp3", "https://cdn.example.com/b.mp3"], ["https://cdn.example.com/c.mp3"]],
                       "each batch is recorded whole, in call order")
    }

    /// Pending unstars are a YourPods Pro push. A gPodder sync sends none of them, even to a client that could take the
    /// batch, and leaves them pending. The spy records `unfavoriteEpisodes`: without that, an absent call proves nothing.
    func test_gPodder_neverDrainsPendingUnstars() async {
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        manager.episodeActionSync.recordPendingFavoritePushes((1...3).map {
            (guid: "u\($0)", episodeUrl: "https://cdn.example.com/u\($0).mp3",
             podcastUrl: "https://feeds.example.com/show.xml", favorited: false)
        })
        XCTAssertEqual(manager.episodeActionSync.pendingFavoritePushes().count, 3, "precondition")

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        let batches = await spy.unfavoriteBatches
        XCTAssertEqual(batches, [], "the unstar drain belongs to the YourPods Pro orchestrator alone")
        XCTAssertEqual(manager.episodeActionSync.pendingFavoritePushes().count, 3, "left pending, not dropped")
    }

    // MARK: - Pending stars never go through this profile

    /// A star, and the metadata it carries, is a YourPods Pro push. A gPodder sync sends neither, even to
    /// a client that could take the batch, and leaves the star pending. The spy records `favoriteEpisodes`: without that, an
    /// absent call proves nothing.
    func test_gPodder_neverDrainsPendingStars() async {
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let sync: EpisodeActionSyncService = manager.episodeActionSync
        sync.setFavorite(guid: "s1", favorited: true, snapshot: FavoriteEpisodeSnapshot(
            title: "Episode 42", podcastTitle: "Example Show", artworkUrl: "https://cdn.example.com/art.jpg"))
        sync.recordPendingFavoritePush(guid: "s1", episodeUrl: "https://cdn.example.com/s1.mp3",
                                       podcastUrl: "https://feeds.example.com/show.xml", favorited: true)
        XCTAssertEqual(sync.pendingFavoritePushes().count, 1, "precondition")

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        let batches = await spy.favoriteBatches
        XCTAssertEqual(batches.count, 0, "the star drain belongs to the YourPods Pro orchestrator alone")
        XCTAssertEqual(sync.pendingFavoritePushes().count, 1, "left pending, not dropped")
    }

    // MARK: - Positive: gPodder steps run

    /// gPodder sync must pull subscription changes from the server.
    func test_gPodder_syncsSubscriptions() async {
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = GPodderSyncOrchestrator(client: spy)

        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let wasCalled = await spy.pullSubscriptionsCalled
        XCTAssertTrue(wasCalled,
                      "gPodder orchestrator must sync subscriptions")
    }

    /// gPodder sync must fetch episode actions (listening positions).
    func test_gPodder_syncsEpisodeActions() async {
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = GPodderSyncOrchestrator(client: spy)

        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let wasCalled = await spy.getEpisodeActionsCalled
        XCTAssertTrue(wasCalled,
                      "gPodder orchestrator must sync episode actions")
    }

    // MARK: - No group requests from this profile

    /// Group folders and the shows in them are YourPods Pro's. This profile's sync, handed a client
    /// that could send them, still asks for neither.
    func test_gPodder_neverRequestsGroupsOrAssignments() async {
        PathRecordingProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PathRecordingProtocol.self]
        let client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: GroupsAbsenceStubAuth(),
                                       session: URLSession(configuration: config))
        manager.setSyncClient(client, deviceId: "test-device")
        playerManager.setSyncClient(client, deviceId: "test-device")
        // Even a record of a folder deletion is not this profile's to push: only a Pro sync spends it.
        let deletedFolders = "groupAssignmentsDeletedGroups_\(testProfileId)"
        UserDefaults.standard.set(Data(#"["S1"]"#.utf8), forKey: deletedFolders)
        defer { UserDefaults.standard.removeObject(forKey: deletedFolders) }

        _ = await GPodderSyncOrchestrator(client: client).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let paths = PathRecordingProtocol.paths
        XCTAssertFalse(paths.isEmpty, "precondition: the sync reached the client")
        XCTAssertEqual(paths.filter { $0.contains("/groups") }, [], "no group request from a gPodder sync — paths: \(paths)")
        XCTAssertNotNil(UserDefaults.standard.object(forKey: deletedFolders), "and the record of a deleted folder is left as it was")
    }

    /// A genre folder filed here is never folded into a server's folder of the same name, a folder is
    /// never removed for a server's omission, neither record is touched, and no group request goes out (Pro only).
    func test_gPodder_neverFoldsOrRemovesFolders_andSendsNoGroupRequest() async throws {
        PathRecordingProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PathRecordingProtocol.self]
        let client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: GroupsAbsenceStubAuth(),
                                       session: URLSession(configuration: config))
        manager.setSyncClient(client, deviceId: "test-device")
        playerManager.setSyncClient(client, deviceId: "test-device")
        let foldersKey = "automaticGroupFolders_\(testProfileId)", seenKey = "groupsSeenFromServer_\(testProfileId)_yourpodssync"
        let folders = [PodcastGroup(id: "starter", name: "Technology", sortOrder: 0), PodcastGroup(id: "G", name: "News", sortOrder: 1)]
        let foldersRecord = Data(#"{"starter":"Technology"}"#.utf8), seenRecord = Data(#"{"ids":["G","X"]}"#.utf8)
        PodcastGroup.saveGroups(folders, forProfileId: testProfileId)
        UserDefaults.standard.set(foldersRecord, forKey: foldersKey)
        UserDefaults.standard.set(seenRecord, forKey: seenKey)
        defer {
            for key in ["podcastGroups_\(testProfileId)", foldersKey, seenKey] { UserDefaults.standard.removeObject(forKey: key) }
        }
        // A Pro account's groups state on the same wire name, and its per-podcast record owner: a
        // sync of this profile neither claims nor clears them.
        let proStateKeys = ["groupsBase_yourpodssync", "groupsVersion_yourpodssync", "groupsPullCompleted_yourpodssync",
                            "groupsStateOwner_yourpodssync"]
        let proStateBlob = Data(#"{"account":"pro@example.com","profileId":"another-pro-profile"}"#.utf8)
        for key in proStateKeys { UserDefaults.standard.set(proStateBlob, forKey: key) }
        UserDefaults.standard.removeObject(forKey: "proPodcastSettingsBaseAccount_yourpodssync")
        defer { for key in proStateKeys { UserDefaults.standard.removeObject(forKey: key) } }
        // A Pro account's settings base owner, and a strategy picked here: this profile's sync detects no
        // account switch, so the strategy is never reset.
        let savedStrategy = UserDefaults.standard.object(forKey: "syncConflictStrategy")
        let otherOwner = SettingsManager.testAccountKey("pro-elsewhere")
        settingsManager.syncConflictStrategy = .deviceWins
        UserDefaults.standard.set(otherOwner, forKey: "proSettingsBaseAccount_yourpodssync")
        defer {
            if let savedStrategy { UserDefaults.standard.set(savedStrategy, forKey: "syncConflictStrategy") }
            else { UserDefaults.standard.removeObject(forKey: "syncConflictStrategy") }
            UserDefaults.standard.removeObject(forKey: "proSettingsBaseAccount_yourpodssync")
        }

        _ = await GPodderSyncOrchestrator(client: client).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let paths = PathRecordingProtocol.paths
        XCTAssertFalse(paths.isEmpty, "precondition: the sync reached the client")
        XCTAssertEqual(paths.filter { $0.contains("/groups") }, [], "no group request from a gPodder sync — paths: \(paths)")
        XCTAssertEqual(PodcastGroup.loadGroups(forProfileId: testProfileId), folders, "the folders stay as they are")
        XCTAssertEqual(UserDefaults.standard.data(forKey: foldersKey), foldersRecord)
        XCTAssertEqual(UserDefaults.standard.data(forKey: seenKey), seenRecord)
        for key in proStateKeys { XCTAssertEqual(UserDefaults.standard.data(forKey: key), proStateBlob, "\(key) is untouched") }
        XCTAssertNil(UserDefaults.standard.object(forKey: "proPodcastSettingsBaseAccount_yourpodssync"),
                     "no per-podcast settings record is claimed")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "proSettingsBaseAccount_yourpodssync"), otherOwner,
                       "nor the settings base")
        XCTAssertEqual(settingsManager.syncConflictStrategy, .deviceWins, "and the strategy is never reset")
    }

    // MARK: - No per-podcast settings or notes from this profile

    /// Per-podcast settings and notes are YourPods Pro's, and the Pro orchestrator chunks both. This profile's sync, handed a
    /// client that could send them, on a device whose active profile is a Pro one, holding a dirty override and a dirty note,
    /// still sends neither.
    func test_gPodder_neverPushesPerPodcastSettingsOrNotes() async throws {
        let proProfile = ServerProfile(id: testProfileId, name: "Pro", baseUrl: "https://api.yourpods.app",
                                       username: "test", deviceId: "test-device",
                                       profileType: .yourpodsPro, proProfileName: "gpodder-orch-neg")
        UserDefaults.standard.set(try JSONEncoder().encode([proProfile]), forKey: "serverProfiles")
        settingsManager = SettingsManager.withTestAccounts()
        manager.settingsManager = settingsManager
        let podcast = Podcast(url: "https://feed.invalid/gpodder-neg.xml", title: "Neg")
        var overrides = PodcastSettings()
        overrides.skipIntroSeconds = 30
        podcast.settings = overrides
        context.insert(podcast)
        manager.subscriptions = [podcast]
        let note = manager.annotationService.createAnnotation(
            episodeUrl: "https://feed.invalid/gpodder-neg-ep.mp3", podcastUrl: podcast.url, timestampSec: 1, noteText: "A note")
        // A partial-set edit, the kind the Pro sync would pull for before it pushes (field merge).
        manager.annotationService.markAllClean()
        XCTAssertTrue(manager.annotationService.updateAnnotation(
            id: try XCTUnwrap(note).annotationId, noteText: "An edited note", color: nil, tags: []))
        XCTAssertEqual(manager.collectDirtyPodcastSettings(profileName: "gpodder-orch-neg").count, 1, "precondition: an override is dirty")
        XCTAssertEqual(manager.annotationService.dirtyAnnotations().count, 1, "precondition: a note is dirty")
        XCTAssertEqual(manager.annotationService.dirtyAnnotations().first?.editedFields, [.text],
                       "precondition: the note has a mergeable edit")

        PathRecordingProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PathRecordingProtocol.self]
        let client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: GroupsAbsenceStubAuth(),
                                       session: URLSession(configuration: config))
        manager.setSyncClient(client, deviceId: "test-device")
        playerManager.setSyncClient(client, deviceId: "test-device")

        _ = await GPodderSyncOrchestrator(client: client).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let paths = PathRecordingProtocol.paths
        XCTAssertFalse(paths.isEmpty, "precondition: the sync reached the client")
        XCTAssertEqual(paths.filter { $0.contains("/settings/profile") || $0.contains("/annotations") }, [],
                       "no per-podcast settings or notes request from a gPodder sync — paths: \(paths)")
        XCTAssertEqual(manager.collectDirtyPodcastSettings(profileName: "gpodder-orch-neg").count, 1, "the override is still dirty")
        XCTAssertEqual(manager.annotationService.dirtyAnnotations().count, 1, "the note is still dirty")
        XCTAssertEqual(manager.annotationService.dirtyAnnotations().first?.editedFields, [.text],
                       "and keeps its edited-field set: this profile merges nothing")
    }

    /// Which notes the server refused for the episode limit is YourPods Pro's bookkeeping. A
    /// gPodder sync pushes no note, so it neither parks nor releases anything.
    func test_gPodder_neverTouchesTheNotesLimitParking() async throws {
        let proProfile = ServerProfile(id: testProfileId, name: "Pro", baseUrl: "https://api.yourpods.app",
                                       username: "test", deviceId: "test-device",
                                       profileType: .yourpodsPro, proProfileName: "gpodder-orch-neg")
        UserDefaults.standard.set(try JSONEncoder().encode([proProfile]), forKey: "serverProfiles")
        settingsManager = SettingsManager.withTestAccounts()
        manager.settingsManager = settingsManager
        let episodeUrl = "https://feed.invalid/gpodder-parked-ep.mp3"
        manager.annotationService.limitParking.park(episodeUrls: [episodeUrl], profileId: testProfileId)
        let tombstone = try XCTUnwrap(manager.annotationService.createAnnotation(
            episodeUrl: "https://feed.invalid/gpodder-parked-other.mp3", podcastUrl: "https://feed.invalid/gpodder-neg.xml",
            timestampSec: 1, noteText: "Deleted"))
        XCTAssertTrue(manager.annotationService.deleteAnnotation(id: tombstone.annotationId), "precondition: a delete a Pro sync would push and confirm")

        PathRecordingProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PathRecordingProtocol.self]
        let client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: GroupsAbsenceStubAuth(),
                                       session: URLSession(configuration: config))
        manager.setSyncClient(client, deviceId: "test-device")
        playerManager.setSyncClient(client, deviceId: "test-device")

        _ = await GPodderSyncOrchestrator(client: client).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let paths = PathRecordingProtocol.paths
        XCTAssertFalse(paths.isEmpty, "precondition: the sync reached the client")
        XCTAssertEqual(paths.filter { $0.contains("/annotations") }, [], "no notes request from a gPodder sync — paths: \(paths)")
        XCTAssertEqual(manager.annotationService.limitParking.parkedEpisodeUrls(profileId: testProfileId), [episodeUrl],
                       "a gPodder sync releases nothing")
    }

    /// The per-podcast settings delta is YourPods Pro's. This profile's sync, handed a client that has the delta
    /// pull, on a device whose active profile is a Pro one with a cursor stored, never asks for the settings and never
    /// moves the cursor.
    func test_gPodder_neverPullsPerPodcastSettings() async throws {
        let proProfile = ServerProfile(id: testProfileId, name: "Pro", baseUrl: "https://api.yourpods.app",
                                       username: "test", deviceId: "test-device",
                                       profileType: .yourpodsPro, proProfileName: "gpodder-orch-neg")
        UserDefaults.standard.set(try JSONEncoder().encode([proProfile]), forKey: "serverProfiles")
        settingsManager = SettingsManager.withTestAccounts()
        manager.settingsManager = settingsManager
        let cursorKey = "podcastSettingsCursor_\(testProfileId)_gpodder-orch-neg"
        manager.recordPodcastSettingsCursor("2026-10-22T10:00:00.123456Z", afterFullPull: true, localProfileId: testProfileId, profileName: "gpodder-orch-neg")
        let stored = UserDefaults.standard.data(forKey: cursorKey)
        XCTAssertNotNil(stored, "precondition: a cursor is stored")
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let reachedTheClient = await spy.pullSubscriptionsCalled
        XCTAssertTrue(reachedTheClient, "precondition: the sync reached the client")
        let pulls = await spy.settingsPulls
        XCTAssertEqual(pulls, [], "no per-podcast settings pull from a gPodder sync")
        XCTAssertEqual(UserDefaults.standard.data(forKey: cursorKey), stored, "and the cursor is untouched")
    }

    // MARK: - No playback baselines from this profile

    /// A pulled `/playback/recent` row seeds a CAS baseline, and only a YourPods Pro window carries rows with a
    /// `version`. This profile's pull carries none, so its sync leaves the baseline store untouched.
    func test_sync_seedsNoPlaybackBaseline() async throws {
        let baselineFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("gpodder-orch-baselines-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: baselineFile) }
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselineFile)
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let pulled = await spy.getEpisodeActionsCalled
        XCTAssertTrue(pulled, "precondition: the sync pulled episode actions")
        XCTAssertTrue(manager.episodeActionSync.lastPulledWindow.versions.isEmpty, "a gPodder pull carries no CAS versions")
        XCTAssertEqual(playerManager.playbackBaselines.count, 0, "gPodder sync must not seed playback baselines")
    }

    // MARK: - A playback baseline never suppresses this profile's pull conflict (shared block negative)

    /// The own-echo gate reads a YourPods Pro row's CAS version, or its stamp against this device's landed write. A
    /// gPodder pull carries no version and its row was written by another device, so the gate is not this profile's, even
    /// with a baseline that would pass both checks if it leaked (version 99 is above anything; the landed second is the
    /// row's). The disagreement is still raised.
    func test_gPodder_pullConflict_isNotSuppressedByAPlaybackBaseline() async throws {
        UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
        let feedUrl = "https://gpodder-echo.example.com/feed"
        let audioUrl = "https://gpodder-echo.example.com/ep.mp3"
        let guid = "gp-echo-ep"
        let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
        manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        let podcast = Podcast(url: feedUrl, title: "gPodder Echo Show")
        context.insert(podcast)
        let episode = Episode(guid: guid, title: "Echo", audioUrl: audioUrl, pubDate: Date(), durationSeconds: 3600, podcast: podcast)
        episode.listenedSeconds = 720
        context.insert(episode)
        try context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
        fetcher.stubbedResults[feedUrl] = (
            podcast: ParsedPodcast(title: "gPodder Echo Show"),
            episodes: [ParsedEpisode(guid: guid, title: "Echo", audioUrl: audioUrl, pubDate: Date(), durationSeconds: 3600)]
        )
        let baselineFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("gpodder-echo-baselines-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: baselineFile) }
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselineFile)
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value

        let t1 = Int(Date().timeIntervalSince1970) - 120
        let t2 = t1 + 30
        playerManager.playbackBaselines.recordAgreement(episodeUrl: audioUrl, version: 99, completed: false)
        playerManager.playbackBaselines.recordLandedWrite(episodeUrl: audioUrl, stamp: Date(timeIntervalSince1970: TimeInterval(t2)))
        manager.episodeActionSync.sendActionLocally(EpisodeAction(
            podcast: feedUrl, episode: audioUrl, guid: guid, action: "play",
            timestamp: t1, position: 720, started: 0, total: 3600, device: nil
        ))
        await spy.setServerEpisodeActions([EpisodeAction(
            podcast: feedUrl, episode: audioUrl, guid: guid, action: "play",
            timestamp: t2, position: 750, started: 0, total: 3600, device: "other-device"
        )])

        let conflicts = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .deviceWins   // a strategy whose pull returns its conflicts; Server Wins returns none
        )

        let pulled = await spy.getEpisodeActionsCalled
        XCTAssertTrue(pulled, "precondition: the sync pulled episode actions")
        XCTAssertTrue(manager.episodeActionSync.lastPulledWindow.versions.isEmpty, "precondition: a gPodder pull carries no CAS versions")
        XCTAssertEqual(conflicts.filter { $0.episodeGuid == guid }.count, 1,
                       "a gPodder pull conflict is raised whatever the playback baseline says")
    }

    // MARK: - Remote removal keeps the download

    /// A server removal reaches the shared subscription step (`syncSubscriptionsBody`) through this orchestrator's
    /// `syncSubscriptionsWithRecovery()`. The removed show's download stays, with a record that names it: the show's
    /// episode rows are cascade-deleted, and without the record the file would be an unknown file.
    /// - Step 3: an incremental sync whose delta names the show in `remove`.
    /// - Step 5b: a first sync whose full list leaves the show out.
    func test_gPodder_remoteRemoval_keepsTheFileAndItsRecord() async throws {
        let cases: [(name: String, lastSync: Int, listsTheKeptShow: Bool, removeIsThisShow: Bool)] = [
            ("gPodder, Step 3 (delta.remove)", 1, false, true),
            ("gPodder, Step 5b (full list)", 0, true, false),
        ]
        for row in cases {
            let removed = try await RemovedShowDownloadFixture.make(context: context, manager: manager, tag: "gpodder")
            UserDefaults.standard.set(row.lastSync, forKey: "lastSubscriptionSync_\(testProfileId)")
            let spy = GPodderOrchestratorSpy()
            await spy.setSubscriptionDelta(add: row.listsTheKeptShow ? [removed.keptUrl] : [], remove: row.removeIsThisShow ? [removed.podcastUrl] : [])
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")

            _ = await GPodderSyncOrchestrator(client: spy).sync(
                podcastManager: manager, playerManager: playerManager, downloadManager: removed.downloads,
                settingsManager: settingsManager, conflictStrategy: .serverWins)

            let pulled = await spy.pullSubscriptionsCalled
            XCTAssertTrue(pulled, "[\(row.name)] precondition: the subscription step ran")
            XCTAssertFalse(manager.subscriptions.contains { $0.url == removed.podcastUrl },
                           "[\(row.name)] precondition: the show left the library")
            try await removed.assertKept(row.name)
            await removed.remove()
        }
    }

    // MARK: - A removal keeps a show another profile holds

    /// A server removal reaches the shared subscription step through this orchestrator. A show another saved profile still
    /// follows leaves this profile's library, but its `Podcast` row and the listening history on it stay: the store is
    /// shared by every profile. (Vault's negative: `VaultSyncOrchestratorTests`.)
    func test_gPodder_aServerRemoval_keepsAShowAnotherProfileHolds() async throws {
        useAnOfflineFeedFetcher()
        let otherProfileId = "\(testProfileId)-other"
        let savedProfiles = UserDefaults.standard.object(forKey: "serverProfiles")
        defer {
            UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(otherProfileId)")
            if let savedProfiles { UserDefaults.standard.set(savedProfiles, forKey: "serverProfiles") }
            else { UserDefaults.standard.removeObject(forKey: "serverProfiles") }
        }
        let removed = try await RemovedShowDownloadFixture.make(context: context, manager: manager, tag: "gpodder-held")
        let guid = removed.guid
        try XCTUnwrap(context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first).listenedSeconds = 321
        try context.save()
        let profiles = [
            ServerProfile(id: testProfileId, name: "This", baseUrl: "https://one.example.com", username: "u",
                          deviceId: "test-device", profileType: .gpodder),
            ServerProfile(id: otherProfileId, name: "Other", baseUrl: "https://two.example.com", username: "u",
                          deviceId: "test-device", profileType: .gpodder),
        ]
        UserDefaults.standard.set(try JSONEncoder().encode(profiles), forKey: "serverProfiles")
        UserDefaults.standard.set(try JSONEncoder().encode(Set([removed.podcastUrl])), forKey: "subscriptionUrls_\(otherProfileId)")
        UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
        let spy = GPodderOrchestratorSpy()
        await spy.setSubscriptionDelta(add: [], remove: [removed.podcastUrl])
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: removed.downloads,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        let pulled = await spy.pullSubscriptionsCalled
        XCTAssertTrue(pulled, "precondition: the subscription step ran")
        XCTAssertFalse(manager.subscriptions.contains { $0.url == removed.podcastUrl }, "the show left this profile's library")
        context.refreshAllFromStore()
        XCTAssertTrue(try context.fetch(FetchDescriptor<Podcast>()).contains { $0.url == removed.podcastUrl },
                      "the row stays for the profile that follows it")
        XCTAssertEqual(try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first?.listenedSeconds, 321,
                       "and its episode keeps the listening history")
        let otherHolds = UserDefaults.standard.data(forKey: "subscriptionUrls_\(otherProfileId)")
            .flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) }
        XCTAssertEqual(otherHolds, [removed.podcastUrl], "the other profile's library is untouched")
        try await removed.assertKept("gPodder, held elsewhere")
        await removed.remove()
    }

    // MARK: - Positive: kept Watch actions (shared step in refreshAllFeeds)

    /// Scenario: a Watch completion kept for an episode the iPhone had not seen is applied when this
    /// profile's refresh brings the episode in.
    func test_gPodder_appliesAKeptWatchAction_toTheEpisodeTheRefreshBrings() async {
        UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
        let feedUrl = "https://gpodder-watch.example.com/feed"
        let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
        manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        let pendingDefaults = UserDefaults(suiteName: "GPodderKeptWatchActions")!
        pendingDefaults.removePersistentDomain(forName: "GPodderKeptWatchActions")
        defer { pendingDefaults.removePersistentDomain(forName: "GPodderKeptWatchActions") }
        manager.pendingWatchActions = PendingWatchActionStore(defaults: pendingDefaults)
        context.insert(Podcast(url: feedUrl, title: "gPodder Watch Show"))
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
        XCTAssertTrue(manager.rememberWatchAction(PendingWatchAction(kind: .markAsPlayed, guid: "gpodder-watch-1", feedUrl: feedUrl,
                                                       position: nil, eventTime: Date().addingTimeInterval(-60))), "precondition: the action was kept")
        fetcher.stubbedResults[feedUrl] = (
            podcast: ParsedPodcast(title: "gPodder Watch Show"),
            episodes: [ParsedEpisode(guid: "gpodder-watch-1", title: "Ep", audioUrl: "https://gpodder-watch.example.com/1.mp3",
                                     pubDate: Date(), durationSeconds: 1800)]
        )
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let episode = try? context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == "gpodder-watch-1" })).first
        XCTAssertNotNil(episode, "precondition: the refresh inserted the episode")
        XCTAssertEqual(episode?.isPlayed, true, "gPodder applies a kept Watch completion after its refresh")
    }

    // MARK: - Negative: Pro-only steps must NOT run

    /// gPodder sync must NEVER call queue sync.
    func test_gPodder_neverCallsQueueSync() async {
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = GPodderSyncOrchestrator(client: spy)

        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let syncQueueCalled = await spy.syncQueueCalled
        let getQueueCalled = await spy.getQueueCalled
        XCTAssertFalse(syncQueueCalled,
                       "gPodder orchestrator must NEVER call syncQueue — it's Pro-only")
        XCTAssertFalse(getQueueCalled,
                       "gPodder orchestrator must NEVER call getQueue — it's Pro-only")
    }

    /// Playback rows, with the title, show and artwork they now carry, are a YourPods Sync write. A gPodder profile
    /// holding a current item still pushes none (its positions travel as episode actions, which have no such fields).
    func test_gPodder_neverPushesPlaybackRows() async {
        audioManager.currentItem = QueueItem(
            id: "gp-playing", title: "Playing", podcastTitle: "Pod", audioUrl: "https://example.com/gp-playing.mp3",
            artworkUrl: "https://example.com/gp-playing.jpg", durationSeconds: 3600, positionSeconds: 100,
            podcastUrl: "https://example.com/pod", pubDate: nil)
        audioManager.seek(to: 100)   // touched this launch, where it was: otherwise nothing could push and the negative is vacuous
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = GPodderSyncOrchestrator(client: spy)

        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let rows = await spy.syncPlaybackCalls
        XCTAssertTrue(rows.isEmpty, "gPodder must never push /playback/sync rows — they are YourPods Sync's: \(rows)")
    }

    /// The negative of the echo withhold: on a YourPods profile the versionless "play" row is withheld while it would
    /// only echo a server row this device adopted (`ProSyncOrchestratorTests.test_pro_progressRow_isWithheld_whileItOnlyEchoesAServerAdopt_table`).
    /// A gPodder server keeps no version, and episode actions are its only position channel, so this profile's row is
    /// unchanged: after the one server adopt it has, the Server Wins catch-up (`adoptRemotePosition` with the pulled row's
    /// stamp), the paused tick's and the flush's row still files.
    func test_gPodder_progressRow_afterAServerAdopt_stillFiles() async throws {
        defer { clearAudioPersistenceDefaults() }   // the flush persists the current item to the standard suite
        let profiles = [ServerProfile(id: testProfileId, name: "This", baseUrl: "https://one.example.com", username: "u",
                                      deviceId: "test-device", profileType: .gpodder)]
        UserDefaults.standard.set(try JSONEncoder().encode(profiles), forKey: "serverProfiles")
        playerManager.settingsManager = settingsManager
        XCTAssertEqual(settingsManager.activeProfile?.profileType, .gpodder, "precondition: a gPodder profile")
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
        let item = QueueItem(
            id: "gp-adopted", title: "Adopted", podcastTitle: "Pod", audioUrl: "https://example.com/gp-adopted.mp3",
            artworkUrl: nil, durationSeconds: 3600, positionSeconds: 100, podcastUrl: "https://example.com/pod", pubDate: nil)
        audioManager.currentItem = item

        audioManager.adoptRemotePosition(1500, eventTime: Date())   // what the Server Wins catch-up does

        XCTAssertNotNil(playerManager.progressActionTimestamp(item: item, position: 1500), "the paused tick's and the flush's stamp")
        playerManager.forceSyncProgress()
        let filed = manager.episodeActionSync.newestPlayStateAction(guid: item.id, audioUrl: item.audioUrl)
        XCTAssertEqual(filed?.device, InstallIdentity.installId, "the flush filed this device's row: \(String(describing: filed))")
        XCTAssertEqual(filed?.position, 1500, "at the adopted place")
    }

    /// "Account pending" is a YourPods Sync answer. A gPodder, Nextcloud or
    /// gpodder.net server refusing the same pull says something else entirely, and must never pause
    /// anything or report a lock to the gate: those accounts are gated by the device's Sync Unlock,
    /// not by the server.
    func test_gPodderAuthFailure_neverReportsAnAccountLock() async {
        // A stub feed fetcher keeps the refresh that follows a failed pull off the network.
        manager = PodcastManager(modelContext: context, feedFetcher: OrderLoggingFeedFetcher(log: OrderLog()))
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        let admission = LockCountingAdmission()
        manager.syncAdmission = admission
        // One subscription keeps the empty-library retry (a 2 s delay and a second pull) out of this run.
        let feedUrl = "https://gpodder-lock.example.com/feed"
        context.insert(Podcast(url: feedUrl, title: "gPodder Lock Show"))
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
        let spy = GPodderOrchestratorSpy()
        await spy.setPullSubscriptionsError(GPodderError.unauthorized)
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let pulled = await spy.pullSubscriptionsCalled
        XCTAssertTrue(pulled, "precondition: the sync reached the subscription pull and it threw")
        XCTAssertNotNil(manager.lastSyncError, "precondition: the failure surfaced as an ordinary sync error")
        XCTAssertEqual(admission.lockedReports, 0,
                       "a gPodder auth failure is not an 'account pending' answer and must never report a lock")
    }

    /// The orchestrator's own early return (a fatal subscription answer) is the same shape as the Pro one and gets
    /// the same treatment (gap5-7): the server steps stop, the feeds still refresh, and the cycle does not stamp
    /// the foreground debounce. A real gPodder client throws `GPodderError`, which never takes this branch; the
    /// branch exists for the `YourPodsProError` auth answers, and a spy throws one to exercise it.
    func test_gPodder_fatalSubscriptionAuth_stillRefreshesFeeds_andDoesNotStampTheDebounce() async {
        for isBackground in [false, true] {
            let label = isBackground ? "background" : "foreground"
            let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.downloadManager = downloadManager
            manager.settingsManager = settingsManager
            playerManager.podcastManager = manager
            let feedUrl = "https://gpodder-fatal-\(UUID().uuidString).example.com/feed"
            context.insert(Podcast(url: feedUrl, title: "gPodder Fatal Show"))
            try! context.save()
            manager.associateWithCurrentProfile(url: feedUrl)
            manager.loadSubscriptions()
            let spy = GPodderOrchestratorSpy()
            await spy.setPullSubscriptionsError(YourPodsProError.unauthorized)
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")
            await playerManager.playbackSyncTask?.value

            let outcome = await manager.refreshAndSyncReportingOutcome(
                playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, strategy: .serverWins, isBackground: isBackground)

            let pulled = await spy.pullSubscriptionsCalled
            XCTAssertTrue(pulled, "[\(label)] precondition: the cycle reached the subscription pull")
            XCTAssertTrue(fetcher.log.entries.contains("rss:\(feedUrl)"), "[\(label)] the feeds still refresh")
            XCTAssertFalse(outcome.completed, "[\(label)] a cycle whose server half failed must not stamp the debounce")
        }
    }

    /// NEGATIVE (gap5-3): the pause a 429 from the YourPods server sets is the YourPods server's bucket. A gPodder
    /// profile talks to its own server, never consults it, and a cycle runs in full and completes.
    func test_gPodder_ignoresTheYourPodsRateLimitPause() async {
        for isBackground in [false, true] {
            let label = isBackground ? "background" : "foreground"
            let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.downloadManager = downloadManager
            manager.settingsManager = settingsManager
            playerManager.podcastManager = manager
            let feedUrl = "https://gpodder-paused-\(UUID().uuidString).example.com/feed"
            context.insert(Podcast(url: feedUrl, title: "gPodder Paused Show"))
            try! context.save()
            manager.associateWithCurrentProfile(url: feedUrl)
            manager.loadSubscriptions()
            let spy = GPodderOrchestratorSpy()
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")
            await playerManager.playbackSyncTask?.value
            manager.syncBackoff.note(retryAfterSec: 60)

            let outcome = await manager.refreshAndSyncReportingOutcome(
                playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, strategy: .serverWins, isBackground: isBackground)

            let pulled = await spy.pullSubscriptionsCalled
            XCTAssertTrue(pulled, "[\(label)] the gPodder cycle still reaches its server")
            XCTAssertTrue(fetcher.log.entries.contains("rss:\(feedUrl)"), "[\(label)] and refreshes the feeds")
            XCTAssertTrue(outcome.completed, "[\(label)] and completes")
            manager.syncBackoff.clear()
        }
    }

    /// gPodder orchestrator holds `SyncClient` protocol, not `YourPodsProClient`.
    /// This is a compile-time guarantee — if the client is a `YourPodsProClient`,
    /// someone has made a mistake.
    func test_gPodder_clientIsProtocolType() {
        let spy = GPodderOrchestratorSpy()
        let orchestrator = GPodderSyncOrchestrator(client: spy)
        // The `client` property type is `any SyncClient`, not `YourPodsProClient`.
        // This test documents that guarantee. If the client were a concrete Pro type,
        // Pro-only methods would be callable, breaking isolation.
        XCTAssertFalse(orchestrator.client is YourPodsProClient,
                       "gPodder orchestrator's client must be protocol-typed, not YourPodsProClient")
    }

    // MARK: - A show added while the add push is in flight

    /// Adds a show the way the importer does: pending add first, then the background persist.
    /// Main-actor isolated, like the class, so only the store call needs `await`.
    private static func addLikeTheImporter(_ url: String, to manager: PodcastManager, store: SyncStore) async {
        manager.addPendingSubscriptionAdd(url)
        _ = await store.persistNewPodcasts([NewPodcastPayload(url: url, parsed: ParsedPodcast(title: url),
                                                             episodes: [], sortOrder: 0)])
        manager.reconcileAfterBackgroundWrites()
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()
    }

    func test_gpodder_showAddedDuringTheAddPush_staysInTheLibrary() async {
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let a = "https://a.example.com/feed", b = "https://b.example.com/feed"
        let manager = self.manager!, store = self.manager.syncStore
        await Self.addLikeTheImporter(a, to: manager, store: store)
        await spy.setOnPush { await Self.addLikeTheImporter(b, to: manager, store: store) }

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        XCTAssertTrue(manager.subscriptions.contains { $0.url == b }, "B was added mid-push; it is a local add, not a remote deletion")
        XCTAssertTrue(manager.pendingSubscriptionAdds().contains(b), "B goes up with the next sync")
    }

    func test_gpodder_pendingAdds_goUpInOnePush() async {
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let adds = ["https://a.example.com/feed", "https://b.example.com/feed", "https://c.example.com/feed"]
        for url in adds { manager.addPendingSubscriptionAdd(url) }

        _ = await GPodderSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        let pushed = await spy.pushedAdds
        XCTAssertEqual(pushed.count, 1, "one push for all pending adds")
        XCTAssertEqual(Set(pushed.first ?? []), Set(adds))
    }

    // MARK: - A new show this device failed to store

    /// gPodder is a delta client: a show it lists once is never listed again, and the cursor moves on whether or not the
    /// show arrived. The failed show is remembered, so the next cycle (with an empty delta) brings it in.
    func test_gPodder_retriesAFailedNewShowOnTheNextSync() async {
        let feeds = ScriptedFeedFetcher()
        manager = PodcastManager(modelContext: context, feedFetcher: feeds)
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let url = "https://retry-gpodder.example.com/feed"
        let orchestrator = GPodderSyncOrchestrator(client: spy)

        feeds.fail([url])
        await spy.setSubscriptionDelta(add: [url], remove: [])
        _ = await orchestrator.sync(podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                                    settingsManager: settingsManager, conflictStrategy: .serverWins)
        XCTAssertFalse(manager.subscriptions.contains { $0.url == url }, "precondition: the first fetch failed")
        XCTAssertEqual(manager.pendingSubscriptionFetches(), [url], "the show is remembered")

        feeds.succeedEverywhere()
        await spy.setSubscriptionDelta(add: [], remove: [])
        _ = await orchestrator.sync(podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                                    settingsManager: settingsManager, conflictStrategy: .serverWins)

        XCTAssertTrue(manager.subscriptions.contains { $0.url == url }, "the next sync brings it in, with an empty delta")
        XCTAssertEqual(manager.pendingSubscriptionFetches(), [])
    }

    // MARK: - A pending add the server already lists

    /// A manager whose feed fetches answer at once with nothing, so the syncs below never reach the network.
    private func useAnOfflineFeedFetcher() {
        manager = PodcastManager(modelContext: context, feedFetcher: OrderLoggingFeedFetcher(log: OrderLog()))
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
    }

    /// A pending add the server already lists is a confirmed follow. Step 5a leaves it out of the push (pending minus the
    /// server's list), so Step 5c has to clear it or nothing ever does. Left pending it blocks Step 5b's remote deletion
    /// for good, and once the server drops the show (a web unsubscribe) Step 5a pushes it straight back.
    /// - Step 5b: the later sync is a first sync, whose full list leaves the show out (`since` 0).
    /// - Step 3: the later sync is incremental, and its delta names the show in `remove`.
    func test_gPodder_pendingAddTheServerAlreadyLists_isCleared_andNotRePushedAfterAWebUnsubscribe() async {
        useAnOfflineFeedFetcher()
        let rows: [(name: String, serverDropsViaRemove: Bool)] = [
            ("Step 5b, the full list leaves it out", false),
            ("Step 3, delta.remove names it", true),
        ]
        for (index, row) in rows.enumerated() {
            let url = "https://listed-\(index).example.com/feed", kept = "https://kept-\(index).example.com/feed"
            let spy = GPodderOrchestratorSpy()
            await spy.setSubscriptionDelta(add: [kept, url], remove: [])
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")
            let manager = self.manager!, store = self.manager.syncStore
            // A second show the server keeps listing: without it the library empties, and an emptied profile re-adopts the store.
            context.insert(Podcast(url: kept, title: "Kept"))
            try! context.save()
            manager.associateWithCurrentProfile(url: kept)
            await Self.addLikeTheImporter(url, to: manager, store: store)   // the show is local and its add is pending
            UserDefaults.standard.set(0, forKey: "lastSubscriptionSync_\(testProfileId)")

            // First sync: the server already lists the show.
            _ = await GPodderSyncOrchestrator(client: spy).sync(
                podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, conflictStrategy: .serverWins)

            let firstPush = await spy.pushedAdds
            XCTAssertTrue(firstPush.isEmpty, "[\(row.name)] precondition: the server has it, so there is nothing to send")
            XCTAssertTrue(manager.subscriptions.contains { $0.url == url }, "[\(row.name)] precondition: the show stays while the server lists it")
            XCTAssertFalse(manager.pendingSubscriptionAdds().contains(url),
                           "[\(row.name)] the server lists it, which confirms the add as surely as a 201: it leaves the pending set")

            // The listener unsubscribes in another gPodder client; this device syncs next.
            await spy.setSubscriptionDelta(add: [kept], remove: row.serverDropsViaRemove ? [url] : [])
            if !row.serverDropsViaRemove { UserDefaults.standard.set(0, forKey: "lastSubscriptionSync_\(testProfileId)") }
            _ = await GPodderSyncOrchestrator(client: spy).sync(
                podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, conflictStrategy: .serverWins)

            let pushed = await spy.pushedAdds
            XCTAssertTrue(pushed.isEmpty, "[\(row.name)] the unsubscribe is not undone: the show is never pushed back")
            XCTAssertFalse(manager.subscriptions.contains { $0.url == url }, "[\(row.name)] the remote deletion applies here")
        }
    }

    // MARK: - The Pro side channels never run here

    /// The hidden / completed / un-completed side channels come only from the Pro `/playback/recent` rows, and only
    /// `ProSyncOrchestrator` applies them. A spy cannot show this (the rows reach the service only through a
    /// `YourPodsProClient`), so it is pinned on the source: this profile's orchestrator names none of the applies.
    func test_gPodder_neverAppliesTheProSideChannels() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Services/Sync/GPodderSyncOrchestrator.swift"), encoding: .utf8)
        for apply in ["applyHiddenChanges", "applyCompletedChanges", "applyUncompletedChanges", "episodesForSideChannelKeys"] {
            XCTAssertFalse(source.contains(apply), "\(apply) is a YourPods Pro step")
        }
    }
}

// MARK: - Spy SyncClient for gPodder Orchestrator Tests

actor GPodderOrchestratorSpy: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    var syncQueueCalled = false
    var getQueueCalled = false
    var getEpisodeActionsCalled = false
    var uploadEpisodeActionsCalled = false
    var pushSubscriptionsCalled = false
    var pullSubscriptionsCalled = false
    /// How many `pullSubscriptionChanges` calls reached this client: one pipeline makes one.
    private(set) var pullSubscriptionsCallCount = 0
    private var pullSubscriptionsError: Error?
    private var subscriptionDelta: (add: [String], remove: [String])?

    /// The clips whose done mark reached this client (the `UltraAPI` extension below).
    private(set) var clipPlayedIds: [String] = []

    /// The votes that reached this client (the `UltraVoteAPI` extension below).
    private(set) var submittedVotes: [UltraVote] = []

    /// The translation calls that reached this client (the `TranslationSyncCapable` extension below), by name.
    private(set) var translationCalls: [String] = []

    /// The saved-list routes that reached this client (the `SavedListRecordingSpy` extension below), by name.
    private(set) var listCalls: [String] = []

    /// Makes `pullSubscriptionChanges` answer with this delta: a server removal, or the full list a first sync gets.
    func setSubscriptionDelta(add: [String], remove: [String]) {
        subscriptionDelta = (add, remove)
    }

    /// Makes every `pullSubscriptionChanges` throw `error` — the way a server answer reaches the orchestrator.
    func setPullSubscriptionsError(_ error: Error?) {
        pullSubscriptionsError = error
    }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        syncQueueCalled = true
        return QueueSyncResult(items: items, droppedItems: [])
    }

    func getQueue() async throws -> [QueueSyncItem] {
        getQueueCalled = true
        return []
    }

    /// Every `favoriteEpisodes` batch, in call order. The protocol's default is a no-op and would swallow it.
    private(set) var favoriteBatches: [[ProFavoriteEpisodeRequest]] = []

    func favoriteEpisodes(_ episodes: [ProFavoriteEpisodeRequest]) async throws {
        favoriteBatches.append(episodes)
    }

    /// Every `unfavoriteEpisodes` batch, in call order. The protocol's default would loop the singular call and swallow it.
    private(set) var unfavoriteBatches: [[String]] = []

    func unfavoriteEpisodes(_ episodeUrls: [String]) async throws {
        unfavoriteBatches.append(episodeUrls)
    }

    /// Every non-empty `add` list pushed, in call order.
    private(set) var pushedAdds: [[String]] = []
    /// Runs inside `pushSubscriptions`, while the orchestrator awaits it: a test's way to act mid-push.
    private var onPush: (@Sendable () async -> Void)?
    func setOnPush(_ hook: (@Sendable () async -> Void)?) { onPush = hook }

    /// Every subscription and episode-action call, with what it sent, in order: what a test compares between two runs.
    private(set) var callLog: [String] = []

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] {
        callLog.append("pushSubscriptions add=\(add) remove=\(remove) device=\(deviceId)")
        pushSubscriptionsCalled = true
        if !add.isEmpty { pushedAdds.append(add) }
        await onPush?()
        return []
    }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        callLog.append("pullSubscriptionChanges since=\(since) device=\(deviceId)")
        pullSubscriptionsCalled = true
        pullSubscriptionsCallCount += 1
        if let pullSubscriptionsError { throw pullSubscriptionsError }
        return SubscriptionDelta(add: subscriptionDelta?.add ?? [], remove: subscriptionDelta?.remove ?? [],
                                 timestamp: Int(Date().timeIntervalSince1970))
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        callLog.append("uploadEpisodeActions \(actions.map { "\($0.action) \($0.episode)" })")
        uploadEpisodeActionsCalled = true
        return []
    }

    /// What `getEpisodeActions` answers: nothing unless a test sets it (the own-echo negative).
    private var serverEpisodeActions: [EpisodeAction] = []
    func setServerEpisodeActions(_ actions: [EpisodeAction]) { serverEpisodeActions = actions }

    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] {
        callLog.append("getEpisodeActions since=\(since)")
        getEpisodeActionsCalled = true
        return serverEpisodeActions
    }

    /// Every per-podcast settings pull that reached this client, by method. The protocol's default would answer both with
    /// nothing and a test could not tell that a gPodder sync had asked.
    private(set) var settingsPulls: [String] = []

    func pullPodcastSettings(profileName: String, since: Date?) async throws -> [ProPodcastSetting] {
        settingsPulls.append("pullPodcastSettings")
        return []
    }

    /// Every global settings call that reached this client. The protocol's defaults would swallow both. The
    /// read answers a document without `syncConflictStrategy`, the one-time store's trigger.
    private(set) var profileSettingsCalls: [String] = []

    func getProfileSettings(profileName: String) async throws -> ProProfileSettings? {
        profileSettingsCalls.append("get")
        return ProProfileSettings(profileName: profileName, payload: [:], updatedAt: nil)
    }

    func patchProfileSettings(profileName: String, payload: [String: AnyCodableValue]) async throws {
        profileSettingsCalls.append("patch")
    }

    func pullPodcastSettingsPage(profileName: String, since: String?) async throws -> PodcastSettingsPage {
        settingsPulls.append("pullPodcastSettingsPage")
        return PodcastSettingsPage(settings: [], timestamp: nil)
    }

    /// Every `/playback/uncomplete` that reached this client. The protocol's default is a no-op and would swallow it. The
    /// signature must match the protocol requirement exactly, or the default binds instead.
    private(set) var uncompletedUrls: [String] = []

    func uncompletePlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?, clientUpdatedAt: Date?) async throws {
        uncompletedUrls.append(episodeUrl)
    }

    /// Every `/playback/sync` row pushed. The protocol's default would swallow one, so a gPodder test could not see it.
    private(set) var syncPlaybackCalls: [String] = []

    func syncPlayback(
        podcastUrl: String,
        episodeUrl: String,
        episodeGuid: String?,
        positionSec: Double?,
        durationSec: Double?,
        nowPlaying: Bool?,
        completed: Bool?,
        deviceId: String?,
        clientUpdatedAt: Date?,
        baseVersion: Int64?,
        metadata: PlaybackRowMetadata?
    ) async throws -> ProPlaybackSyncResponse? {
        syncPlaybackCalls.append(episodeUrl)
        return nil
    }
}

// MARK: - The spy as an Ultra client

/// The spy is also an `UltraAPI`, so a test can see whether a done mark reached the client the orchestrator holds.
/// `clipPlayed` records; the other nine methods are not scripted and throw.
extension GPodderOrchestratorSpy: UltraAPI {
    func clipPlayed(clipId: String, at: Date) async throws {
        clipPlayedIds.append(clipId)
    }
    func unlock(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer { throw UltraSpyUnusedCall() }
    func feedEpisodes(feedUrl: String) async throws -> UltraFeedEpisodes { throw UltraSpyUnusedCall() }
    func episode(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer? { throw UltraSpyUnusedCall() }
    func requests(limit: Int) async throws -> UltraRequestsAnswer { throw UltraSpyUnusedCall() }
    func credits() async throws -> UltraCredits { throw UltraSpyUnusedCall() }
    func follows() async throws -> [UltraFollow] { throw UltraSpyUnusedCall() }
    func follow(feedUrl: String) async throws -> UltraFollow { throw UltraSpyUnusedCall() }
    func unfollow(feedUrl: String) async throws -> Bool { throw UltraSpyUnusedCall() }
    func showcase() async throws -> [UltraShowcaseFeed] { throw UltraSpyUnusedCall() }
}

// MARK: - The spy as an Ultra votes client

/// The spy is also an `UltraVoteAPI`, so a test can see whether a vote reached the client the orchestrator holds. `submitVote`
/// records, and answers as a server that stored the vote exactly as sent.
extension GPodderOrchestratorSpy: UltraVoteAPI {
    func submitVote(_ vote: UltraVote) async throws -> UltraFeedbackVote {
        submittedVotes.append(vote)
        return UltraFeedbackVote(kind: vote.target.kind, rating: vote.rating, comment: vote.comment, clientUpdatedAt: vote.updatedAt)
    }
}

// MARK: - The spy as a translations client

/// The spy is also a `TranslationSyncCapable` client, so a test can see whether a translation call reached the client the
/// orchestrator holds. Each method records its name and answers an empty page or a clean push.
extension GPodderOrchestratorSpy: TranslationSyncCapable {
    func pullTranslations(since: String?) async throws -> TranslationsDeltaResponse {
        translationCalls.append("pull")
        return TranslationsDeltaResponse(items: [], syncedAt: since, hasMore: false)
    }
    func episodeTranslations(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> TranslationItemList {
        translationCalls.append("episode")
        return TranslationItemList(items: [])
    }
    func pushTranslations(_ items: [TranslationRecord]) async throws -> TranslationsPushResponse {
        translationCalls.append("push")
        return TranslationsPushResponse(synced: items.count)
    }
}

// MARK: - The spy as a saved-list client

/// The spy is also a `SavedListSyncCapable` client, answering as an account with no lists, so a test can see whether a list
/// request reached the client a profile's sync holds.
extension GPodderOrchestratorSpy: SavedListRecordingSpy {
    func recordListCall(_ name: String) {
        listCalls.append(name)
    }
}

/// Records the path of every request and answers `{}`.
private final class PathRecordingProtocol: URLProtocol {
    nonisolated(unsafe) static var paths: [String] = []
    static func reset() { paths = [] }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.paths.append(request.url?.path ?? "")
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class GroupsAbsenceStubAuth: AuthProvider, @unchecked Sendable {
    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { "test@example.com" }
    func signIn(email: String, password: String) async throws -> String { "stub-token" }
    func createUser(email: String, password: String) async throws -> String { "stub-token" }
    func getValidToken() async throws -> String { "stub-token" }
    func signOut() async {}
}

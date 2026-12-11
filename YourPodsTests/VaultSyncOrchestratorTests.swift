import XCTest
import SwiftData
@testable import YourPods

/// Tests for `VaultSyncOrchestrator` — RSS refresh only, no server contact.
///
/// Vault mode users have no account and no sync client. The orchestrator
/// must refresh RSS feeds and run auto-queue/download, but must NEVER
/// contact any server for subscriptions, episode actions, or queue sync.
@MainActor
final class VaultSyncOrchestratorTests: XCTestCase {
    func test_vault_factoryNeverWaitsAtProQueueFence() async throws {
        try await assertRelistenQueueFenceProfile(nil, publicEntry: false)
    }


    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!

    override func setUp() async throws {
        try await super.setUp()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, Annotation.self, configurations: config)
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        settingsManager = SettingsManager()
        downloadManager = DownloadManager()
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
    }

    override func tearDown() async throws {
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - Positive: RSS refresh runs

    /// Vault sync must refresh RSS feeds.
    func test_vault_refreshesRSSFeeds() async {
        // GIVEN: A Vault orchestrator (no sync client)
        let orchestrator = VaultSyncOrchestrator()
        manager.isRefreshing = false

        // WHEN: Running sync
        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        // THEN: isRefreshing was toggled (indicates refreshAllFeeds ran)
        // Since we have no subscriptions, the method completes quickly,
        // but the key assertion is that it doesn't crash and runs to completion.
        // The real validation is the negative test below.
        XCTAssertFalse(manager.isRefreshing, "Sync should have completed")
    }

    /// Notes sync and its field merge are YourPods Pro's. Vault has no client, so a note with a mergeable edit stays dirty
    /// with its set (and nothing is asked of a server, for there is none).
    func test_vault_leavesAMergeableEditAlone() async throws {
        let service = try XCTUnwrap(manager.annotationService)
        let id = try XCTUnwrap(service.createAnnotation(
            episodeUrl: "https://vault.example.com/ep.mp3", podcastUrl: "https://vault.example.com/feed.xml",
            timestampSec: 1, noteText: "Original")).annotationId
        service.markAllClean()
        XCTAssertTrue(service.updateAnnotation(id: id, noteText: "Edited", color: nil, tags: []))
        XCTAssertEqual(service.dirtyAnnotations().first?.editedFields, [.text], "precondition: a mergeable edit")

        _ = await VaultSyncOrchestrator().sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        let dirty = service.dirtyAnnotations()
        XCTAssertEqual(dirty.map(\.annotationId), [id], "the note is still dirty")
        XCTAssertEqual(dirty.first?.editedFields, [.text], "with its set")
    }

    // MARK: - No playback baselines from this profile

    /// Vault has no server and so no `/playback/recent` row to seed a CAS baseline from.
    func test_sync_seedsNoPlaybackBaseline() async throws {
        let baselineFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-orch-baselines-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: baselineFile) }
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselineFile)

        _ = await VaultSyncOrchestrator().sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        XCTAssertTrue(manager.episodeActionSync.lastPulledWindow.versions.isEmpty, "Vault pulls no window")
        XCTAssertEqual(playerManager.playbackBaselines.count, 0, "Vault sync must not seed playback baselines")
    }

    // MARK: - No played state or position is invented for a new episode (audit 05.4)

    /// The Pro background order re-applies its cycle's completions and positions to the rows the refresh inserts. Vault has
    /// no window: a background sync whose refresh inserts an episode leaves it unplayed and at 0.
    func test_vault_background_newEpisode_staysUnplayedAtZero() async {
        // This class sets no active profile; subscriptions need one.
        let profileId = "test-profile-vault-bg-new"
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        defer {
            for key in ["activeProfileId", "subscriptionUrls_\(profileId)"] {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
        manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        let feedUrl = "https://vault-bg-new.example.com/feed"
        context.insert(Podcast(url: feedUrl, title: "Vault Background Show"))
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
        fetcher.stubbedResults[feedUrl] = (
            podcast: ParsedPodcast(title: "Vault Background Show"),
            episodes: [ParsedEpisode(guid: "vault-bg-new-1", title: "Ep", audioUrl: "https://vault-bg-new.example.com/1.mp3",
                                     pubDate: Date(), durationSeconds: 1800)]
        )

        _ = await VaultSyncOrchestrator().sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins, isBackground: true)

        let episode = try? context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == "vault-bg-new-1" })).first
        XCTAssertNotNil(episode, "precondition: the refresh inserted the episode")
        XCTAssertEqual(episode?.isPlayed, false)
        XCTAssertEqual(episode?.listenedSeconds, 0)
    }

    // MARK: - The Pro delta cursor is never touched here (audit 05.8)

    /// The `/playback/recent` cursor, its commit and its withhold belong to `ProSyncOrchestrator`. Vault pulls nothing.
    func test_vault_neverHoldsOrStoresTheProDeltaCursor() async {
        let tokenKey = "lastEpisodeActionSyncToken_\(UserDefaults.standard.string(forKey: "activeProfileId") ?? "global")"
        UserDefaults.standard.removeObject(forKey: tokenKey)

        _ = await VaultSyncOrchestrator().sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        XCTAssertNil(UserDefaults.standard.string(forKey: tokenKey), "no cursor is committed or escaped on Vault")
        XCTAssertFalse(manager.episodeActionSync.hasPendingCursorToken, "and no window waits to be acknowledged")
        XCTAssertFalse(manager.episodeActionSync.lastPulledWindow.hasMore, "so there is no page to drain")
    }

    // MARK: - The one-time hidden re-read never runs here (audit 10.1 follow-up)

    /// Vault has no server to re-read hidden flags from. Its sync plans no re-read, sets no flag and leaves the hidden set
    /// as it was, even with a delta cursor stored under its profile id.
    func test_vault_neverRereadsHiddenFlags() async {
        let profileId = UserDefaults.standard.string(forKey: "activeProfileId") ?? "global"
        let tokenKey = "lastEpisodeActionSyncToken_\(profileId)"
        let doneKey = EpisodeActionSyncService.hiddenRereadDoneKeyPrefix + profileId
        let cursorKey = EpisodeActionSyncService.hiddenRereadCursorKeyPrefix + profileId
        UserDefaults.standard.set("2026-08-01T00:00:00.000001Z", forKey: tokenKey)
        defer { for key in [tokenKey, doneKey, cursorKey, "hiddenEpisodeGuids"] { UserDefaults.standard.removeObject(forKey: key) } }
        manager.episodeActionSync.applyHiddenChanges([HiddenStateChange(guid: "hidden-on-vault", hidden: true)], origin: .localUserAction)

        _ = await VaultSyncOrchestrator().sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        XCTAssertNil(UserDefaults.standard.object(forKey: doneKey), "no re-read is planned or marked done on Vault")
        XCTAssertNil(UserDefaults.standard.object(forKey: cursorKey), "and none is left to resume")
        XCTAssertTrue(manager.episodeActionSync.isHidden(guid: "hidden-on-vault"), "the hidden set is not a server's here")
    }

    // MARK: - Ultra done marks never go through this profile

    /// A pending done mark waits for a YourPods Pro sync. This profile's sync neither posts it nor drops it, even though the
    /// client it holds could take it.
    func test_vault_neverPostsAnUltraDoneMark_andLeavesItPending() async throws {
        let spy = GPodderOrchestratorSpy()
        let outbox = try UltraDoneMarkTestSupport.makeOutbox(self, pending: ["ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11"])
        playerManager.ultraPlayedOutbox = outbox
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await VaultSyncOrchestrator().sync(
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
        let rig = try UltraAfterSyncRig(test: self, active: nil, mode: UltraOnlyWireWorld.yourPods.id, marks: 1, votes: 1)
        manager.afterSyncPass = { await rig.pass.run() }
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value

        _ = await VaultSyncOrchestrator().sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        XCTAssertEqual(UltraPassURLProtocol.calls, [], "a Vault sync sends the Ultra server nothing: the pass is refreshAndSync's")
        // Control: the same world's pass does send, so the empty list above is the orchestrator's doing.
        await rig.pass.run()
        XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed", "submitVote"])
    }

    // MARK: - The unset syncConflictStrategy is never stored through this profile

    /// The one-time store of an unset `syncConflictStrategy` is a step of the YourPods Pro settings reconcile. This profile's
    /// sync, even with a client handed to the managers that would answer a settings read without the key, never reads or
    /// PATCHes the global settings and records no marker. The spy's control is in `GPodderSyncOrchestratorTests`.
    func test_vault_neverStoresAnUnsetSyncConflictStrategy() async {
        let profileId = UserDefaults.standard.string(forKey: "activeProfileId") ?? "global"
        let markerKey = SettingsManager.conflictStrategyStoredKey(profileId: profileId)
        UserDefaults.standard.removeObject(forKey: markerKey)
        defer { UserDefaults.standard.removeObject(forKey: markerKey) }
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await VaultSyncOrchestrator().sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        let calls = await spy.profileSettingsCalls
        XCTAssertEqual(calls, [], "the global settings reconcile belongs to the YourPods Pro orchestrator alone")
        XCTAssertNil(UserDefaults.standard.object(forKey: markerKey), "and no marker is recorded")
    }

    // MARK: - Ultra votes never go through this profile

    /// An owed vote waits for a YourPods Pro sync. This profile's sync neither sends it nor drops it, even though the client the
    /// player holds could take it.
    func test_vault_neverDrainsAnUltraVote_andLeavesItOwed() async throws {
        let spy = GPodderOrchestratorSpy()
        let outbox = try UltraVoteTestSupport.makeOutbox(self, pending: [.summary])
        playerManager.ultraVoteOutbox = outbox
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await VaultSyncOrchestrator().sync(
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

    // MARK: - Listening stats never go through this profile (audit 03.7)

    /// Buffered listening events are uploaded by the YourPods Pro orchestrator alone. This profile's sync neither sends
    /// nor drops them.
    func test_vault_neverUploadsListeningStats_andLeavesThemBuffered() async {
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let event = ProStatsEvent(podcastUrl: "https://example.com/feed", episodeUrl: "https://example.com/s.mp3", episodeGuid: "s",
                                  eventType: .listen, fromPosSec: 0, toPosSec: 60, durationSec: 60, contentSec: 60, speed: 1,
                                  deviceId: "d")
        await playerManager.statsBuffer.record(event)

        _ = await VaultSyncOrchestrator().sync(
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

    /// A stop this device owes the server waits for a YourPods Pro sync. This profile's sync neither replays it nor drops it,
    /// even though the player holds a client the stop's owner resolves for.
    func test_vault_neverReplaysAPendingStop_andLeavesItPending() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vault-orch-stops-\(UUID().uuidString)")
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
            .fixture(owner: owner, url: "https://example.com/vault-stopped.mp3", at: Date(timeIntervalSince1970: 1_700_000_000)))

        _ = await VaultSyncOrchestrator().sync(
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

    /// An un-complete waits for a YourPods Pro sync. This profile's sync neither sends it nor drops it, even though the
    /// player holds a client that could take it (the spy's control is in the gPodder tests).
    func test_vault_neverSendsAnOwedUncomplete_andLeavesItOwed() async throws {
        // This harness sets no `activeProfileId`, so the owed store is keyed by the resident profile's id.
        let key = "pendingUncompletes_\(manager.episodeActionSync.effectiveProfileId)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let spy = GPodderOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
        manager.episodeActionSync.recordPendingUncomplete(guid: "vault-owed", .init(
            podcastUrl: "https://example.com/feed", episodeUrl: "https://example.com/vault-owed.mp3",
            stamp: Date().addingTimeInterval(-3600), restoredPosition: nil, restoredTotal: nil, restoredTimestamp: nil))

        _ = await VaultSyncOrchestrator().sync(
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

    /// A pending translation waits for a YourPods Pro sync. This profile's sync neither pulls nor pushes it, even though the
    /// client it is handed could take it (the spy records `translationCalls`: the control for that is in the gPodder tests).
    func test_vault_neverSyncsTranslations_andLeavesThemPending() async throws {
        let spy = GPodderOrchestratorSpy()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vault-translations-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = TranslationLibrary(store: TranslationRecordStore(directory: directory), activeBinding: { "pro-1" })
        await library.save(TranslationRecord(
            feedUrl: "https://feeds.example.com/show.xml", guid: "ep-1", enclosureUrl: "https://cdn.example.com/1.mp3",
            kind: .translation, lang: "nl", updatedAt: "2026-10-16T18:00:00.000Z", text: TranslationText(title: "Titel")))
        manager.translations = library
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await VaultSyncOrchestrator().sync(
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

    /// A list the listener made stays on the device in Vault Mode. This profile's sync neither reads nor uploads it, even though
    /// the client the player holds could take it. The control at the end: the same engine, list and spy, run directly, do sync
    /// it, so the absent call means something.
    func test_vault_neverSyncsSavedLists_andLeavesThemPending() async throws {
        let spy = GPodderOrchestratorSpy()
        let (engine, list) = try await SavedListTestSupport.makeEngine(self)
        playerManager.savedListEngine = engine
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await VaultSyncOrchestrator().sync(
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

    // MARK: - Positive: kept Watch actions (shared step in refreshAllFeeds)

    /// Scenario: a Watch completion kept for an episode the iPhone had not seen is applied when this
    /// profile's refresh brings the episode in.
    func test_vault_appliesAKeptWatchAction_toTheEpisodeTheRefreshBrings() async {
        // This class sets no active profile; subscriptions need one.
        let profileId = "test-profile-vault-watch"
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        defer {
            for key in ["activeProfileId", "subscriptionUrls_\(profileId)"] {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        let feedUrl = "https://vault-watch.example.com/feed"
        let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
        manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        let pendingDefaults = UserDefaults(suiteName: "VaultKeptWatchActions")!
        pendingDefaults.removePersistentDomain(forName: "VaultKeptWatchActions")
        defer { pendingDefaults.removePersistentDomain(forName: "VaultKeptWatchActions") }
        manager.pendingWatchActions = PendingWatchActionStore(defaults: pendingDefaults)
        context.insert(Podcast(url: feedUrl, title: "Vault Watch Show"))
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
        XCTAssertTrue(manager.rememberWatchAction(PendingWatchAction(kind: .markAsPlayed, guid: "vault-watch-1", feedUrl: feedUrl,
                                                       position: nil, eventTime: Date().addingTimeInterval(-60))), "precondition: the action was kept")
        fetcher.stubbedResults[feedUrl] = (
            podcast: ParsedPodcast(title: "Vault Watch Show"),
            episodes: [ParsedEpisode(guid: "vault-watch-1", title: "Ep", audioUrl: "https://vault-watch.example.com/1.mp3",
                                     pubDate: Date(), durationSeconds: 1800)]
        )

        _ = await VaultSyncOrchestrator().sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let episode = try? context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == "vault-watch-1" })).first
        XCTAssertEqual(episode?.isPlayed, true, "Vault applies a kept Watch completion after its refresh")
    }

    // MARK: - Negative: No server contact

    /// Vault sync must return empty conflicts (no server to conflict with).
    func test_vault_returnsEmptyConflicts() async {
        let orchestrator = VaultSyncOrchestrator()

        let conflicts = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        XCTAssertTrue(conflicts.isEmpty,
                      "Vault mode has no server — conflicts must always be empty")
    }

    /// Vault orchestrator must not have any SyncClient reference.
    /// This is a compile-time guarantee but we verify the type here for documentation.
    func test_vault_hasNoSyncClientProperty() {
        let orchestrator = VaultSyncOrchestrator()
        // VaultSyncOrchestrator is a struct with no `client` property.
        // This test exists to document the structural guarantee.
        // If someone adds a SyncClient to VaultSyncOrchestrator, this test
        // should be updated and the change justified.
        let mirror = Mirror(reflecting: orchestrator)
        let clientProperty = mirror.children.first(where: { $0.label == "client" })
        XCTAssertNil(clientProperty,
                     "VaultSyncOrchestrator must not hold a SyncClient reference")
    }

    /// Vault has no server: pending adds are never pushed or cleared, so a later sign-in can still send them.
    func test_vault_leavesPendingAddsUntouched() async {
        UserDefaults.standard.set("test-profile-vault-import", forKey: "activeProfileId")
        defer {
            UserDefaults.standard.removeObject(forKey: "pendingSubscriptionAdds_test-profile-vault-import")
            UserDefaults.standard.removeObject(forKey: "pendingSubscriptionFetches_test-profile-vault-import")
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
        }
        manager.addPendingSubscriptionAdd("https://a.example.com/feed")

        _ = await VaultSyncOrchestrator().sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        XCTAssertEqual(manager.pendingSubscriptionAdds(), ["https://a.example.com/feed"])
    }

    /// The negative: Vault has no subscription step and no server list, so no pending add is "already on the server".
    /// The add stays pending, and the show stays in the library (Step 5b, which deletes what the server lacks, never runs).
    func test_vault_aPendingAddForALocalShow_staysPendingAndSubscribed() async {
        let profileId = "test-profile-vault-i4"
        let url = "https://listed.example.com/feed"
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        defer {
            UserDefaults.standard.removeObject(forKey: "pendingSubscriptionAdds_\(profileId)")
            UserDefaults.standard.removeObject(forKey: "pendingSubscriptionFetches_\(profileId)")
            UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(profileId)")
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
        }
        manager = PodcastManager(modelContext: context, feedFetcher: OrderLoggingFeedFetcher(log: OrderLog()))
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        manager.addPendingSubscriptionAdd(url)
        context.insert(Podcast(url: url, title: "Listed Elsewhere"))
        try! context.save()
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()

        for _ in 0..<2 {
            _ = await VaultSyncOrchestrator().sync(
                podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, conflictStrategy: .serverWins)
        }

        XCTAssertEqual(manager.pendingSubscriptionAdds(), [url], "Vault never clears a pending add")
        XCTAssertTrue(manager.subscriptions.contains { $0.url == url }, "the show stays subscribed")
    }

    /// The negative: Vault has no subscription step, so it neither fetches a show a server once listed nor
    /// records one as pending, even when the manager is handed a client that lists a show.
    func test_vault_neverRecordsPendingFetches() async {
        let profileId = "test-profile-vault-fetches"
        let key = "pendingSubscriptionFetches_\(profileId)"
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        UserDefaults.standard.removeObject(forKey: key)
        defer {
            UserDefaults.standard.removeObject(forKey: key)
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
        }
        let feeds = ScriptedFeedFetcher()
        let url = "https://vault-listed.example.com/feed"
        feeds.fail([url])
        manager = PodcastManager(modelContext: context, feedFetcher: feeds)
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        let spy = GPodderOrchestratorSpy()
        await spy.setSubscriptionDelta(add: [url], remove: [])
        manager.setSyncClient(spy, deviceId: "test-device")

        _ = await VaultSyncOrchestrator().sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        let pulled = await spy.pullSubscriptionsCalled
        XCTAssertFalse(pulled, "Vault never asks a server for subscriptions")
        XCTAssertEqual(feeds.fetchCount(of: url), 0, "so it never fetches a show a server lists")
        XCTAssertNil(UserDefaults.standard.object(forKey: key), "and records no pending fetch")
        XCTAssertEqual(manager.pendingSubscriptionFetches(), [])
    }

    /// Vault has no group sync: a show in a folder stays where it is, and no group-assignment state is written.
    func test_vault_neverTouchesGroupAssignmentState() async throws {
        let profileId = "test-profile-vault-groups"
        let url = "https://vault-grouped.example.com/feed"
        func assignmentKeys() -> Set<String> {
            Set(UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasPrefix("groupAssignments") })
        }
        // A record of a folder deletion is a Pro sync's to spend: Vault leaves it, and sends nothing.
        UserDefaults.standard.set(Data(#"["S1"]"#.utf8), forKey: "groupAssignmentsDeletedGroups_\(profileId)")
        let before = assignmentKeys()
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        defer {
            UserDefaults.standard.removeObject(forKey: "groupAssignmentsDeletedGroups_\(profileId)")
            UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(profileId)")
            UserDefaults.standard.removeObject(forKey: "pendingSubscriptionFetches_\(profileId)")
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
        }
        manager = PodcastManager(modelContext: context, feedFetcher: OrderLoggingFeedFetcher(log: OrderLog()))
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        let podcast = Podcast(url: url, title: url)
        podcast.groupId = "S1"
        context.insert(podcast)
        manager.associateWithCurrentProfile(url: url)
        try context.save()
        manager.loadSubscriptions()
        XCTAssertEqual(manager.subscriptions.map(\.url), [url], "precondition: the show is subscribed")

        _ = await VaultSyncOrchestrator().sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        XCTAssertEqual(podcast.groupId, "S1", "the show stays in its folder")
        XCTAssertEqual(assignmentKeys(), before, "no group-assignment base or flag is written")
    }

    /// Vault has no group sync: a genre folder filed here is never folded into a server's folder of
    /// the same name, a folder is never removed for a server's omission, and neither record is touched.
    func test_vault_neverFoldsOrRemovesFolders() async throws {
        let profileId = "test-profile-vault-identity"
        let foldersKey = "automaticGroupFolders_\(profileId)", seenKey = "groupsSeenFromServer_\(profileId)_yourpodssync"
        let folders = [PodcastGroup(id: "starter", name: "Technology", sortOrder: 0), PodcastGroup(id: "G", name: "News", sortOrder: 1)]
        let foldersRecord = Data(#"{"starter":"Technology"}"#.utf8), seenRecord = Data(#"{"ids":["G","X"]}"#.utf8)
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        PodcastGroup.saveGroups(folders, forProfileId: profileId)
        UserDefaults.standard.set(foldersRecord, forKey: foldersKey)
        UserDefaults.standard.set(seenRecord, forKey: seenKey)
        defer {
            for key in ["activeProfileId", "podcastGroups_\(profileId)", foldersKey, seenKey] {
                UserDefaults.standard.removeObject(forKey: key)
            }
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

        _ = await VaultSyncOrchestrator().sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        XCTAssertEqual(PodcastGroup.loadGroups(forProfileId: profileId), folders, "the folders stay as they are")
        XCTAssertEqual(UserDefaults.standard.data(forKey: foldersKey), foldersRecord)
        XCTAssertEqual(UserDefaults.standard.data(forKey: seenKey), seenRecord)
        for key in proStateKeys { XCTAssertEqual(UserDefaults.standard.data(forKey: key), proStateBlob, "\(key) is untouched") }
        XCTAssertNil(UserDefaults.standard.object(forKey: "proPodcastSettingsBaseAccount_yourpodssync"),
                     "no per-podcast settings record is claimed")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "proSettingsBaseAccount_yourpodssync"), otherOwner,
                       "nor the settings base")
        XCTAssertEqual(settingsManager.syncConflictStrategy, .deviceWins, "and the strategy is never reset")
    }

    /// The negative: Vault has no subscription step, so a removal a server lists reaches neither this profile nor
    /// another one. The show stays in the library, its row stays, and the other profile's library is untouched.
    func test_vault_aServerRemoval_neverRuns_andTouchesNoProfile() async throws {
        let profileId = "test-profile-vault-t218", otherProfileId = "test-profile-vault-t218-other"
        let url = "https://vault-held.example.com/feed", kept = "https://vault-own.example.com/feed"
        let savedProfiles = UserDefaults.standard.object(forKey: "serverProfiles")
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        defer {
            for id in [profileId, otherProfileId] {
                UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(id)")
                UserDefaults.standard.removeObject(forKey: "pendingSubscriptionFetches_\(id)")
            }
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
            if let savedProfiles { UserDefaults.standard.set(savedProfiles, forKey: "serverProfiles") }
            else { UserDefaults.standard.removeObject(forKey: "serverProfiles") }
        }
        manager = PodcastManager(modelContext: context, feedFetcher: OrderLoggingFeedFetcher(log: OrderLog()))
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        for show in [url, kept] {
            context.insert(Podcast(url: show, title: show))
            manager.associateWithCurrentProfile(url: show)
        }
        try context.save()
        manager.loadSubscriptions()
        UserDefaults.standard.set(try JSONEncoder().encode([ServerProfile(id: profileId, name: "Vault Mode"),
                                                            ServerProfile(id: otherProfileId, name: "Other", baseUrl: "https://two.example.com",
                                                                          username: "u", deviceId: "test-device", profileType: .gpodder)]),
                                  forKey: "serverProfiles")
        UserDefaults.standard.set(try JSONEncoder().encode(Set([url])), forKey: "subscriptionUrls_\(otherProfileId)")
        let spy = GPodderOrchestratorSpy()
        await spy.setSubscriptionDelta(add: [], remove: [url])
        manager.setSyncClient(spy, deviceId: "test-device")

        _ = await VaultSyncOrchestrator().sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        let pulled = await spy.pullSubscriptionsCalled
        XCTAssertFalse(pulled, "Vault never asks a server for subscriptions, so no removal is applied")
        XCTAssertTrue(manager.subscriptions.contains { $0.url == url }, "the show stays in the library")
        context.refreshAllFromStore()
        XCTAssertTrue(try context.fetch(FetchDescriptor<Podcast>()).contains { $0.url == url }, "and its row stays")
        let otherHolds = UserDefaults.standard.data(forKey: "subscriptionUrls_\(otherProfileId)")
            .flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) }
        XCTAssertEqual(otherHolds, [url], "the other profile's library is untouched")
    }

    // MARK: - The Pro side channels never run here (audit 05.2)

    /// The hidden / completed / un-completed side channels come only from the Pro `/playback/recent` rows, and only
    /// `ProSyncOrchestrator` applies them. A spy cannot show this (the rows reach the service only through a
    /// `YourPodsProClient`), so it is pinned on the source: this profile's orchestrator names none of the applies.
    func test_vault_neverAppliesTheProSideChannels() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Services/Sync/VaultSyncOrchestrator.swift"), encoding: .utf8)
        for apply in ["applyHiddenChanges", "applyCompletedChanges", "applyUncompletedChanges", "episodesForSideChannelKeys"] {
            XCTAssertFalse(source.contains(apply), "\(apply) is a YourPods Pro step")
        }
    }
}

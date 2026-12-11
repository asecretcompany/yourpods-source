/// Unified Queue Sync Tests — Core Sync, Fixes, Flow + ProQueueItemDecoding
import SwiftData
import XCTest
@testable import YourPods

// MARK: - From QueueSyncTests.swift

/// Tests for Pro queue sync: push (device → server) and pull (server → device).
///
/// Root cause of the bug: `SyncClient.syncQueue(items:)` and `getQueue()` are
/// fully implemented in `YourPodsProClient` but never called from the sync
/// orchestration layer. These tests verify the new wiring.
@MainActor
final class QueueSyncTests: XCTestCase {

    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    override func setUp() async throws {
        try await super.setUp()
        // Clear persisted queue from previous tests/sessions
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
        UserDefaults.standard.removeObject(forKey: "proQueueSyncCompleted")
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
    }

    override func tearDown() async throws {
        playerManager = nil
        audioManager = nil
        try await super.tearDown()
    }

    /// Every late queue response is rejected after cancellation or a binding change.
    /// The fake deliberately answers canceled requests to exercise the response guards.
    func test_lateQueueResponses_recheckEachCanonicalGuard() async throws {
        for stage in LateQueueGuardClient.Stage.allCases {
            let invalidations = stage == .subscriptionRequired ? ["cancel", "profile", "account", "client"] :
                ["cancel", "profile", "account", "client", "tier"]
            for invalidation in invalidations {
                let suite = "QueueSyncLateGuard.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                let settings = SettingsManager.withTestAccounts(defaults: defaults)
                let profile = ServerProfile(id: "late-guard", name: "Pro", baseUrl: "https://example.com",
                    username: "first@example.com", deviceId: "test", profileType: .yourpodsPro)
                defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
                settings.activeProfileId = profile.id
                let audio = AudioManager()
                audio.replaceQueue([]); audio.currentItem = nil
                let player = PlayerManager(audioManager: audio)
                player.settingsManager = settings
                let client = LateQueueGuardClient()
                player.setSyncClient(client, deviceId: "test")
                await player.playbackSyncTask?.value
                _ = await player.syncQueueWithServer()
                let originalVersion = UserDefaults.standard.object(forKey: "proQueueVersion") as? NSNumber
                audio.replaceQueue([makeQueueItem(id: "local")])
                await client.hold(stage)
                let call = Task {
                    if stage == .standalone { await player.pushQueueToProServer() }
                    else { _ = await player.syncQueueWithServer() }
                }
                let deadline = Date().addingTimeInterval(10)
                while !(await client.isHeld) && Date() < deadline { await Task.yield() }
                let held = await client.isHeld
                XCTAssertTrue(held, "\(stage)/\(invalidation) response was not reached")
                let pullsBeforeRelease = await client.pullCount
                audio.replaceQueue([makeQueueItem(id: "sentinel")])
                switch invalidation {
                case "cancel": call.cancel()
                case "profile": settings.activeProfileId = "another-profile"
                case "account":
                    var changed = profile; changed.username = "second@example.com"
                    defaults.set(try JSONEncoder().encode([changed]), forKey: "serverProfiles")
                case "client": player.setSyncClient(nil, deviceId: "test")
                case "tier": settings.proSettingsReadGated = true
                default: XCTFail("unknown invalidation")
                }
                await client.release()
                await call.value
                await player.playbackSyncTask?.value
                XCTAssertEqual(audio.queue.map(\.id), ["sentinel"], "\(stage)/\(invalidation): late adopt escaped")
                XCTAssertEqual(UserDefaults.standard.object(forKey: "proQueueVersion") as? NSNumber,
                    originalVersion, "\(stage)/\(invalidation): late response advanced baseline")
                XCTAssertFalse(settings.proQueueReadGated, "\(stage)/\(invalidation): late402 gated another binding")
                let pullsAfterRelease = await client.pullCount
                XCTAssertEqual(pullsAfterRelease, pullsBeforeRelease, "\(stage)/\(invalidation): late409 retried")
                defaults.removePersistentDomain(forName: suite)
                for key in ["proQueueVersion", "hasCompletedInitialQueuePull", PlayerManager.proQueueSyncServerGuidsKey] {
                    UserDefaults.standard.removeObject(forKey: key)
                }
                clearAudioPersistenceDefaults()
            }
        }
    }

    /// A held fresh-device playback restore must not authorize old queue adoption.
    func test_freshDeviceRestore_rechecksBindingCancellationAndTierBeforeAdoption() async throws {
        for change in ["cancel", "client", "profile", "account", "tier", "unchanged", "remembered-free"] {
            let suite = "QueueSyncFreshRestore.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer {
                defaults.removePersistentDomain(forName: suite)
                for key in ["proQueueVersion", "hasCompletedInitialQueuePull", PlayerManager.proQueueSyncServerGuidsKey] {
                    UserDefaults.standard.removeObject(forKey: key)
                }
                clearAudioPersistenceDefaults()
            }
            let settings = SettingsManager.withTestAccounts(defaults: defaults)
            let profile = ServerProfile(id: "fresh-restore", name: "Pro", baseUrl: "https://example.com",
                username: "first@example.com", deviceId: "test", profileType: .yourpodsPro)
            defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
            settings.activeProfileId = profile.id
            let audio = AudioManager()
            audio.replaceQueue([]); audio.currentItem = nil
            let player = PlayerManager(audioManager: audio)
            player.settingsManager = settings
            let client = LateQueueGuardClient()
            player.setSyncClient(client, deviceId: "test")
            await player.playbackSyncTask?.value
            if change == "remembered-free" { settings.proQueueReadGated = true }
            await client.holdFreshRestore(items: [QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                episodeUrl: "https://example.com/remote.mp3", episodeGuid: "remote", sortOrder: 1, positionSec: 0)])
            let call = Task { _ = await player.syncQueueWithServer() }
            let deadline = Date().addingTimeInterval(10)
            while !(await client.isHeld) && Date() < deadline { await Task.yield() }
            let held = await client.isHeld
            XCTAssertTrue(held, "\(change): fresh-device playback restore was not reached")
            let invalidates = change != "unchanged" && change != "remembered-free"
            if invalidates { audio.replaceQueue([makeQueueItem(id: "sentinel")]) }
            switch change {
            case "cancel": call.cancel()
            case "client": player.setSyncClient(nil, deviceId: "test")
            case "profile": settings.activeProfileId = "another-profile"
            case "account":
                var changed = profile; changed.username = "second@example.com"
                defaults.set(try JSONEncoder().encode([changed]), forKey: "serverProfiles")
            case "tier": settings.proSettingsReadGated = true
            default: break
            }
            await client.release()
            await call.value
            await player.playbackSyncTask?.value
            XCTAssertEqual(audio.queue.map(\.id), invalidates ? ["sentinel"] : ["remote"],
                "\(change): fresh-device adoption escaped its restore boundary")
            XCTAssertNil(audio.currentItem)
            if change == "remembered-free" {
                XCTAssertFalse(settings.proQueueReadGated, "authoritative PULL must recover remembered-free Pro")
            }
        }
    }

    // MARK: - Helpers

    private func makeQueueItem(
        id: String = "ep-1",
        title: String = "Episode 1",
        podcastTitle: String = "Podcast",
        audioUrl: String? = nil,
        podcastUrl: String = "https://example.com/feed.xml",
        positionSeconds: Int = 42,
        durationSeconds: Int = 3600
    ) -> QueueItem {
        QueueItem(
            id: id,
            title: title,
            podcastTitle: podcastTitle,
            audioUrl: audioUrl ?? "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: durationSeconds,
            positionSeconds: positionSeconds,
            podcastUrl: podcastUrl,
            pubDate: nil
        )
    }

    // MARK: - Push Tests

    // The queue carries Up Next ONLY. The now-playing
    // episode is owned by the playback channel (playback_states.now_playing /
    // /playback/current) and MUST NOT be injected into the queue push at
    // sortOrder 0 — that conflation was what made web's Up Next show the
    // currently-playing episode. sortOrder is 1-based to match web.
    func test_pushQueueToProServer_excludesNowPlaying_pushesUpNextOneBased() async {
        // GIVEN: A Pro sync client and a current item + 2 upcoming
        let spy = SpySyncClientForQueueSync()
        await spy.setSupportsQueue(true)
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // pushQueueToProServer refuses a versionless push before this
        // device has completed a successful queue pull — seed one here so the
        // test's real assertion (push CONTENT) isn't gated on that precondition.
        _ = await playerManager.syncQueueWithServer()

        audioManager.currentItem = makeQueueItem(id: "current", title: "Now Playing", positionSeconds: 120)
        audioManager.appendToQueue([
            makeQueueItem(id: "next-1", title: "Next 1", positionSeconds: 0),
            makeQueueItem(id: "next-2", title: "Next 2", positionSeconds: 60),
        ])

        // WHEN: Push is called
        await playerManager.pushQueueToProServer()

        // THEN: only the 2 Up Next items are pushed — current is NOT in the queue
        let pushed = await spy.syncedQueueItems
        XCTAssertEqual(pushed.count, 2, "Should push ONLY Up Next items, not the now-playing item")
        XCTAssertFalse(pushed.contains { $0.episodeGuid == "current" },
                       "Now-playing item must NOT be injected into the queue push")
        XCTAssertEqual(pushed[0].episodeGuid, "next-1")
        XCTAssertEqual(pushed[0].sortOrder, 1, "Up Next is 1-based; sortOrder 0 is reserved/legacy")
        XCTAssertEqual(pushed[1].episodeGuid, "next-2")
        XCTAssertEqual(pushed[1].sortOrder, 2)
    }

    func test_pushQueueToProServer_sendsEmptyWhenNoQueue() async {
        // GIVEN: Pro client, no current item, empty queue
        let spy = SpySyncClientForQueueSync()
        await spy.setSupportsQueue(true)
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Seed a successful pull first — see the test above.
        _ = await playerManager.syncQueueWithServer()

        // WHEN
        await playerManager.pushQueueToProServer()

        // THEN: Empty array pushed (clears server queue)
        let pushed = await spy.syncedQueueItems
        XCTAssertEqual(pushed.count, 0)
        let wasCalled = await spy.syncQueueCalled
        XCTAssertTrue(wasCalled, "Should still call syncQueue to clear server state")
    }

    func test_pushQueueToProServer_isNoOpForGPodder() async {
        // GIVEN: A gPodder client (supportsQueueSync = false)
        let spy = SpySyncClientForQueueSync()
        await spy.setSupportsQueue(false)
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem()

        // WHEN
        await playerManager.pushQueueToProServer()

        // THEN: syncQueue is never called
        let wasCalled = await spy.syncQueueCalled
        XCTAssertFalse(wasCalled,
                       "gPodder clients must NOT call syncQueue — it's Pro-only")
    }

    func test_pushQueueToProServer_isNoOpWithNoClient() async {
        // GIVEN: No sync client set (Vault mode)
        audioManager.currentItem = makeQueueItem()

        // WHEN / THEN: Should not crash
        await playerManager.pushQueueToProServer()
    }

    // MARK: - Pull Tests

    func test_pullQueueFromProServer_appliesServerQueue() async {
        // GIVEN: Pro client with 2 items on server (including metadata)
        let spy = SpySyncClientForQueueSync()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml", episodeUrl: "https://example.com/ep1.mp3", episodeGuid: "ep-1", sortOrder: 0, positionSec: 100,
                          title: "First Episode", podcastTitle: "Test Podcast", artworkUrl: "https://example.com/art1.jpg", durationSec: 3600),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml", episodeUrl: "https://example.com/ep2.mp3", episodeGuid: "ep-2", sortOrder: 1, positionSec: 200,
                          title: "Second Episode", podcastTitle: "Test Podcast", artworkUrl: "https://example.com/art2.jpg", durationSec: 1800),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // No current item — both should go into queue
        XCTAssertTrue(audioManager.queue.isEmpty)

        // WHEN
        await playerManager.pullQueueFromProServer()

        // THEN: Queue has 2 items with full metadata (not shadows)
        XCTAssertEqual(audioManager.queue.count, 2)
        XCTAssertEqual(audioManager.queue[0].id, "ep-1")
        XCTAssertEqual(audioManager.queue[0].title, "First Episode")
        XCTAssertEqual(audioManager.queue[0].podcastTitle, "Test Podcast")
        XCTAssertEqual(audioManager.queue[0].artworkUrl, "https://example.com/art1.jpg")
        XCTAssertEqual(audioManager.queue[0].durationSeconds, 3600)
        XCTAssertEqual(audioManager.queue[0].positionSeconds, 100)
        XCTAssertEqual(audioManager.queue[1].id, "ep-2")
        XCTAssertEqual(audioManager.queue[1].title, "Second Episode")
        XCTAssertEqual(audioManager.queue[1].positionSeconds, 200)
    }

    func test_pullQueueFromProServer_skipsCurrentlyPlayingEpisode() async {
        // GIVEN: Current item is ep-1, server queue has ep-1 and ep-2
        audioManager.currentItem = makeQueueItem(id: "ep-1")

        let spy = SpySyncClientForQueueSync()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml", episodeUrl: "https://example.com/ep1.mp3", episodeGuid: "ep-1", sortOrder: 0, positionSec: 0),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml", episodeUrl: "https://example.com/ep2.mp3", episodeGuid: "ep-2", sortOrder: 1, positionSec: 0),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // WHEN
        await playerManager.pullQueueFromProServer()

        // THEN: Only ep-2 goes into the queue — ep-1 is already playing
        XCTAssertEqual(audioManager.queue.count, 1)
        XCTAssertEqual(audioManager.queue[0].id, "ep-2")
    }

    func test_pullQueueFromProServer_isNoOpForGPodder() async {
        // GIVEN: gPodder client
        let spy = SpySyncClientForQueueSync()
        await spy.setSupportsQueue(false)
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // WHEN
        await playerManager.pullQueueFromProServer()

        // THEN: getQueue never called
        let wasCalled = await spy.getQueueCalled
        XCTAssertFalse(wasCalled,
                       "gPodder clients must NOT call getQueue — it's Pro-only")
    }

    func test_pushQueueToProServer_includesCorrectPodcastAndEpisodeUrls() async {
        // GIVEN: Items with distinct podcast/episode URLs
        let spy = SpySyncClientForQueueSync()
        await spy.setSupportsQueue(true)
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Seed a successful pull first — see the first push test above.
        _ = await playerManager.syncQueueWithServer()

        let item = makeQueueItem(
            id: "guid-123",
            audioUrl: "https://cdn.example.com/episode.mp3",
            podcastUrl: "https://example.com/feed.xml",
            positionSeconds: 999
        )
        // Up Next item (the now-playing item is no longer part of the queue push).
        audioManager.appendToQueue([item])

        // WHEN
        await playerManager.pushQueueToProServer()

        // THEN
        let pushed = await spy.syncedQueueItems
        XCTAssertEqual(pushed.count, 1)
        XCTAssertEqual(pushed[0].podcastUrl, "https://example.com/feed.xml")
        XCTAssertEqual(pushed[0].episodeUrl, "https://cdn.example.com/episode.mp3")
        XCTAssertEqual(pushed[0].episodeGuid, "guid-123")
        XCTAssertEqual(pushed[0].positionSec, 999)
        XCTAssertEqual(pushed[0].sortOrder, 1, "Up Next is 1-based")
    }

    // MARK: - Merge Tests

    func test_pullQueueFromProServer_mergesLocalAndServer() async {
        // GIVEN: Local queue has ep-local, server has ep-server
        let spy = SpySyncClientForQueueSync()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml", episodeUrl: "https://example.com/server-ep.mp3", episodeGuid: "ep-server", sortOrder: 0, positionSec: 0,
                          title: "Server Episode", podcastTitle: "Server Podcast"),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Add a local-only episode
        audioManager.appendToQueue([
            makeQueueItem(id: "ep-local", title: "Local Episode", podcastTitle: "Local Podcast")
        ])
        XCTAssertEqual(audioManager.queue.count, 1, "Precondition: 1 local item")

        // WHEN
        await playerManager.pullQueueFromProServer()

        // THEN: Server queue replaces local — local-only items are removed
        // After push-then-pull, the server is the source of truth
        XCTAssertEqual(audioManager.queue.count, 1)
        let ids = audioManager.queue.map(\.id)
        XCTAssertFalse(ids.contains("ep-local"), "Local-only episode must be removed after server adoption")
        XCTAssertTrue(ids.contains("ep-server"), "Server episode must be present")
    }

    func test_pullQueueFromProServer_updatesPositionForSharedItems() async throws {
        // GIVEN: Local queue has ep-1 at position 100, server has ep-1 at position 500
        let spy = SpySyncClientForQueueSync()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml", episodeUrl: "https://example.com/ep1.mp3", episodeGuid: "ep-1", sortOrder: 0, positionSec: 500,
                          title: "Episode One", podcastTitle: "Test Podcast"),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")
        // This is the .serverWins case, so it says so: with no SettingsManager wired the strategy is the .ask
        // default, which keeps a position this device has played.
        let suite = "QueueSyncTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        settings.syncConflictStrategy = .serverWins
        playerManager.settingsManager = settings

        // Local has ep-1 at position 100
        audioManager.appendToQueue([
            makeQueueItem(id: "ep-1", title: "Episode One", positionSeconds: 100)
        ])

        // WHEN
        await playerManager.pullQueueFromProServer()

        // THEN: Position updated to server's value
        XCTAssertEqual(audioManager.queue.count, 1)
        XCTAssertEqual(audioManager.queue[0].id, "ep-1")
        XCTAssertEqual(audioManager.queue[0].positionSeconds, 500, "Server position should win for shared items")
    }
}

// MARK: - Spy SyncClient (Actor)

actor SpySyncClientForQueueSync: SyncClient {
    private var _supportsQueueSync: Bool = true
    var supportsQueueSync: Bool { _supportsQueueSync }
    var supportsSettingsSync: Bool { false }

    var syncQueueCalled = false
    var syncQueueCallCount = 0
    var getQueueCalled = false
    var syncedQueueItems: [QueueSyncItem] = []
    private var serverQueue: [QueueSyncItem] = []

    func setSupportsQueue(_ value: Bool) { _supportsQueueSync = value }
    func setServerQueue(_ items: [QueueSyncItem]) { serverQueue = items }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        syncQueueCallCount += 1
        syncQueueCalled = true
        syncedQueueItems = items
        return QueueSyncResult(items: items, droppedItems: [])
    }

    func getQueue() async throws -> [QueueSyncItem] {
        getQueueCalled = true
        return serverQueue
    }

    // MARK: - Unused protocol stubs
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

// MARK: - From QueueSyncFixTests.swift

/// Tests for the iOS queue sync fix — ensures:
/// 1. `ProPlaybackSyncRequest` includes `deviceId` field
/// 2. `ProSyncOrchestrator` pushes playback state with `nowPlaying: true` during sync
/// 3. Queue item deletion calls `DELETE /api/yourpods/queue` on Pro server
/// 4. Playback sync happens BEFORE queue sync in the orchestrator
///
/// All changes are scoped to YourPods Sync (Pro) only.
@MainActor
final class QueueSyncFixTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private let testProfileId = "test-profile-queue-fix"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager

        // Set up a Pro profile for sync
        let proProfile = ServerProfile(
            id: testProfileId,
            name: "Pro Test",
            baseUrl: "https://api.yourpods.app",
            username: "test",
            deviceId: "test-device",
            profileType: .yourpodsPro,
            proProfileName: "testpro"
        )
        let profiles = try! JSONEncoder().encode([proProfile])
        UserDefaults.standard.set(profiles, forKey: "serverProfiles")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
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
            "pendingSubscriptionFetches_\(testProfileId)",
            "pendingSubscriptionRemovals_\(testProfileId)",
            "episodeActionMap",
            "savedQueue",
            "savedCurrentItem",
            "savedCurrentPosition",
            "serverProfiles",
            "proFirstSyncCompleted_testpro",
            "proSettingsBaseAccount_testpro",
            "proFirstReconcileOwedAfterSwitch_testpro",
            "proPodcastSettingsAccountChanged_testpro",
            "proSettingsCarriedFromAnotherAccount_testpro",
            "proFirstSyncGuardBeforeThisBuild_testpro",
            "proPodcastSettingsBaseAccount_testpro",
            "proPodcastSettingsFirstPullOwed_testpro",
            "proPodcastSettingsFirstPullAfterSwitch_testpro",
            "proPodcastSettingsCarriedFromAnotherAccount_testpro",
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func makeQueueItem(
        id: String = "ep-1",
        title: String = "Episode 1",
        podcastTitle: String = "Podcast",
        audioUrl: String? = nil,
        podcastUrl: String = "https://example.com/feed.xml",
        positionSeconds: Int = 42,
        durationSeconds: Int = 3600
    ) -> QueueItem {
        QueueItem(
            id: id,
            title: title,
            podcastTitle: podcastTitle,
            audioUrl: audioUrl ?? "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: durationSeconds,
            positionSeconds: positionSeconds,
            podcastUrl: podcastUrl,
            pubDate: nil
        )
    }

    // MARK: - Fix 1: ProPlaybackSyncRequest must include deviceId

    /// The `ProPlaybackSyncRequest` payload MUST include `deviceId` so the server
    /// can distinguish which device is currently playing. Without it, cross-device
    /// "now playing" handoff doesn't work.
    func test_proPlaybackSyncRequest_includesDeviceId() throws {
        let request = ProPlaybackSyncRequest(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep1.mp3",
            episodeGuid: "guid-123",
            positionSec: 342.5,
            durationSec: 1800.0,
            nowPlaying: true,
            completed: nil,
            deviceId: "yourpods-ios"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(request)
        let dict = try JSONSerialization.jsonObject(with: data) as! [String: Any]

        XCTAssertEqual(dict["device_id"] as? String, "yourpods-ios",
                       "ProPlaybackSyncRequest must include deviceId in the encoded payload")
    }

    /// deviceId nil should be omitted from payload (backward compat).
    func test_proPlaybackSyncRequest_omitsDeviceIdWhenNil() throws {
        let request = ProPlaybackSyncRequest(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep1.mp3",
            episodeGuid: nil,
            positionSec: 0,
            durationSec: nil,
            nowPlaying: nil,
            completed: nil,
            deviceId: nil
        )

        let data = try JSONEncoder().encode(request)
        let dict = try JSONSerialization.jsonObject(with: data) as! [String: Any]

        // When nil, deviceId should either be absent or null
        XCTAssertNil(dict["deviceId"] as? String,
                     "deviceId: nil should not encode as a string value")
    }

    // MARK: - Fix 2: ProSyncOrchestrator must push playback state during sync

    /// During orchestrated sync (e.g., force sync), the Pro orchestrator MUST push
    /// the current playback state with `nowPlaying: true` before the queue sync step.
    /// Without this, "force sync" never tells the server what's playing.
    func test_proSync_pushesPlaybackStateDuringSync() async {
        let spy = QueueFixSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Set up a currently playing episode
        audioManager.currentItem = makeQueueItem(
            id: "ep-playing",
            title: "Diary of a CEO",
            positionSeconds: 500
        )
        audioManager.seek(to: 500)   // touched this launch, where it was: an untouched item is not pushed

        let orchestrator = ProSyncOrchestrator(client: spy)
        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let lastSync = await spy.lastPlaybackSync
        XCTAssertNotNil(lastSync,
                        "Pro orchestrator must call syncPlayback during sync")
        XCTAssertEqual(lastSync?.nowPlaying, true,
                       "Playback push during sync must set nowPlaying: true")
        // The stamp is `InstallIdentity.installId`, NOT the profile deviceId handed to
        // `setSyncClient`. This test asserted the profile literal, which was the defect —
        // the conflict sheet compares this field against the per-install id, so a profile
        // literal made `.thisDevice` unreachable and every row this device authored
        // rendered as "Other Device". Asserting inequality with the profile value is the
        // load-bearing half: equality with `installId` alone would still pass if both
        // namespaces were re-merged.
        XCTAssertEqual(lastSync?.deviceId, InstallIdentity.installId,
                       "Playback push during sync must stamp the per-install id")
        XCTAssertNotEqual(lastSync?.deviceId, "test-device",
                          "the push must not carry the profile's deviceId — that is the namespace bug")
    }

    /// Playback state must be pushed BEFORE queue sync so the server knows
    /// what's playing when it processes the queue.
    func test_proSync_pushesPlaybackBeforeQueue() async {
        let spy = QueueFixSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-playing")
        audioManager.seek(to: 42)   // touched this launch, where it was: an untouched item is not pushed

        let orchestrator = ProSyncOrchestrator(client: spy)
        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let callOrder = await spy.callOrder
        let playbackIndex = callOrder.firstIndex(of: "syncPlayback")
        let queuePushIndex = callOrder.firstIndex(of: "syncQueue")

        XCTAssertNotNil(playbackIndex, "syncPlayback must be called during Pro sync")
        XCTAssertNotNil(queuePushIndex, "syncQueue must be called during Pro sync")
        if let pi = playbackIndex, let qi = queuePushIndex {
            XCTAssertTrue(pi < qi,
                          "Playback sync must happen BEFORE queue push (playback at \(pi), queue at \(qi))")
        }
    }

    // MARK: - Fix 3: Queue deletion must call DELETE on Pro server

    /// When the user removes an episode from the queue on a Pro account,
    /// the app must call `DELETE /api/yourpods/queue?episodeUrl=...` so the
    /// server creates a tombstone preventing re-addition.
    func test_removeFromQueue_callsDeleteOnProServer() async {
        let spy = QueueFixSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let item = makeQueueItem(id: "ep-to-remove", positionSeconds: 0)
        audioManager.appendToQueue([item])
        XCTAssertEqual(audioManager.queue.count, 1)

        // Remove the item
        playerManager.removeFromQueue(item)

        // Give async Task time to execute
        try? await Task.sleep(for: .milliseconds(300))

        let deletedUrl = await spy.lastDeletedQueueEpisodeUrl
        XCTAssertEqual(deletedUrl, "https://example.com/ep-to-remove.mp3",
                       "Removing from queue must call deleteQueueItem on Pro server")
    }

    /// Queue deletion must be a no-op for non-Pro clients (gPodder / Vault).
    func test_removeFromQueue_isNoOpForNonProClient() async {
        let spy = QueueFixSpy()
        await spy.setSupportsQueue(false)
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let item = makeQueueItem(id: "ep-to-remove")
        audioManager.appendToQueue([item])

        playerManager.removeFromQueue(item)

        try? await Task.sleep(for: .milliseconds(300))

        let deletedUrl = await spy.lastDeletedQueueEpisodeUrl
        XCTAssertNil(deletedUrl,
                     "Non-Pro clients must NOT call deleteQueueItem")
    }

    // MARK: - Negative: gPodder must NOT get these Pro-only behaviors

    /// gPodder sync must NOT push playback state with nowPlaying during sync.
    /// The gPodder protocol uses the default no-op syncPlayback extension,
    /// so the spy's syncPlayback won't be called.
    func test_gpodderSync_doesNotPushPlaybackState() async {
        let spy = QueueFixSpy()
        await spy.setSupportsQueue(false)
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-playing")

        let orchestrator = GPodderSyncOrchestrator(client: spy)
        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let lastSync = await spy.lastPlaybackSync
        XCTAssertNil(lastSync,
                     "gPodder orchestrator must NOT push playback state — it's Pro-only")
    }
}

// MARK: - Spy SyncClient for Queue Fix Tests

/// Spy that tracks calls for queue sync fix verification.
/// Records call order so we can verify playback-before-queue ordering.
actor QueueFixSpy: SyncClient {
    private var _supportsQueueSync: Bool = true
    var supportsQueueSync: Bool { _supportsQueueSync }
    var supportsSettingsSync: Bool { false }

    // Call tracking
    var callOrder: [String] = []

    // Playback sync tracking
    struct PlaybackSyncCall {
        let podcastUrl: String
        let episodeUrl: String
        let episodeGuid: String?
        let positionSec: Double?
        let durationSec: Double?
        let nowPlaying: Bool?
        let completed: Bool?
        let deviceId: String?
    }
    var lastPlaybackSync: PlaybackSyncCall?

    // Queue tracking
    var syncQueueCalled = false
    var getQueueCalled = false
    var syncedQueueItems: [QueueSyncItem] = []

    // Queue deletion tracking
    var lastDeletedQueueEpisodeUrl: String?

    func setSupportsQueue(_ value: Bool) { _supportsQueueSync = value }
    func resetGetQueueCalled() { getQueueCalled = false }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        callOrder.append("syncQueue")
        syncQueueCalled = true
        syncedQueueItems = items
        return QueueSyncResult(items: items, droppedItems: [])
    }

    func getQueue() async throws -> [QueueSyncItem] {
        callOrder.append("getQueue")
        getQueueCalled = true
        return []
    }

    func deleteQueueItem(episodeUrl: String) async throws {
        callOrder.append("deleteQueueItem")
        lastDeletedQueueEpisodeUrl = episodeUrl
    }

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
        callOrder.append("syncPlayback")
        lastPlaybackSync = PlaybackSyncCall(
            podcastUrl: podcastUrl,
            episodeUrl: episodeUrl,
            episodeGuid: episodeGuid,
            positionSec: positionSec,
            durationSec: durationSec,
            nowPlaying: nowPlaying,
            completed: completed,
            deviceId: deviceId
        )
        return nil
    }

    // MARK: - Unused protocol stubs
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

// MARK: - From QueueSyncFlowTests.swift

/// Tests for the cross-device queue sync flow: pull → merge → push → adopt.
///
/// These tests validate that the queue sync correctly merges items from
/// the server (other devices) with the local queue before pushing the
/// merged result back, preventing the destructive-push-first bug where
/// one device's stale queue overwrites another device's items.
@MainActor
final class QueueSyncFlowTests: XCTestCase {

    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
        UserDefaults.standard.removeObject(forKey: "proQueueSyncCompleted")
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
    }

    override func tearDown() async throws {
        playerManager = nil
        audioManager = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeQueueItem(
        id: String = "ep-1",
        title: String = "Episode 1",
        podcastTitle: String = "Podcast",
        audioUrl: String? = nil,
        podcastUrl: String = "https://example.com/feed.xml",
        positionSeconds: Int = 0,
        durationSeconds: Int = 3600
    ) -> QueueItem {
        QueueItem(
            id: id,
            title: title,
            podcastTitle: podcastTitle,
            audioUrl: audioUrl ?? "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: durationSeconds,
            positionSeconds: positionSeconds,
            podcastUrl: podcastUrl,
            pubDate: nil
        )
    }

    // MARK: - Queue version / optimistic concurrency

    func test_proQueueSyncRequest_encodesBaseVersion() throws {
        let req = ProQueueSyncRequest(items: [], baseVersion: 42)
        let dict = try JSONSerialization.jsonObject(with: JSONEncoder().encode(req)) as! [String: Any]
        XCTAssertEqual((dict["baseVersion"] as? NSNumber)?.int64Value, 42,
                       "baseVersion must be encoded for CAS")
    }

    func test_proQueueSyncRequest_omitsBaseVersionWhenNil() throws {
        let req = ProQueueSyncRequest(items: [])   // baseVersion defaults nil
        let dict = try JSONSerialization.jsonObject(with: JSONEncoder().encode(req)) as! [String: Any]
        XCTAssertNil(dict["baseVersion"],
                     "nil baseVersion must be omitted — a legacy/no-token push is byte-identical to today")
    }

    /// On a 409 version conflict the client must re-pull (fresh version), re-merge
    /// its local intent, and retry the push with the bumped base version — composing
    /// with the concurrent remote add instead of clobbering it.
    func test_syncQueueWithServer_repullsAndRetries_on409() async {
        let serverA = QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                                    episodeUrl: "https://example.com/a.mp3",
                                    episodeGuid: "ep-a", sortOrder: 1, positionSec: 0,
                                    title: "A", podcastTitle: "P", artworkUrl: nil, durationSec: 1800)
        let concurrentB = QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                                        episodeUrl: "https://example.com/b.mp3",
                                        episodeGuid: "ep-b", sortOrder: 2, positionSec: 0,
                                        title: "B", podcastTitle: "P", artworkUrl: nil, durationSec: 1800)
        let spy = QueueCASSpy(serverItems: [serverA], serverVersion: 5,
                              pendingConflict: true, concurrentAddOnConflict: concurrentB)
        playerManager.setSyncClient(spy, deviceId: "test-device")
        audioManager.replaceQueue([makeQueueItem(id: "ep-c", title: "C")])

        await playerManager.syncQueueWithServer()

        let getCount = await spy.getWithVersionCallCount
        let syncCount = await spy.syncCallCount
        let baseVersions = await spy.receivedBaseVersions
        XCTAssertGreaterThanOrEqual(getCount, 2, "must re-pull after a 409")
        XCTAssertEqual(syncCount, 2, "first push 409s, retry push succeeds")
        XCTAssertEqual(baseVersions.first ?? -1, 5, "first push carries the pulled base version")
        XCTAssertEqual(baseVersions.last ?? -1, 6, "retry carries the re-pulled (bumped) base version")
    }

    // MARK: - Pull-Merge-Push Flow

    /// a fresh device adopts the server queue as Up Next.
    /// With no now-playing on the playback channel, a single server item — even at
    /// sortOrder 0 (a valid Up Next position via web "add to top") — becomes Up
    /// Next and is NOT lifted as currentItem. No push-back to server.
    func test_syncQueueWithServer_addsServerItemsToEmptyLocalQueue() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/server-ep.mp3",
                          episodeGuid: "ep-server", sortOrder: 0, positionSec: 300,
                          title: "Server Episode", podcastTitle: "Server Podcast",
                          artworkUrl: "https://example.com/art.jpg", durationSec: 1800),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: no now-playing on the playback channel → nothing lifted as current
        XCTAssertNil(audioManager.currentItem,
                     "A sortOrder-0 item must not be lifted as now-playing")

        // The server item becomes Up Next, carrying its position
        XCTAssertEqual(audioManager.queue.map(\.id), ["ep-server"])
        XCTAssertEqual(audioManager.queue.first?.positionSeconds, 300)

        // Fresh device should NOT push back to server
        let syncCalled = await spy.syncQueueCalled
        XCTAssertFalse(syncCalled, "Fresh device should adopt server queue without pushing back")
    }

    /// when a fresh device pulls a compliant
    /// queue (Up Next only, 1-based sortOrder, now-playing NOT in the queue), it
    /// must adopt EVERY item as Up Next and leave currentItem nil. Now-playing is
    /// restored separately via the playback channel (restoreNowPlayingFromProServer).
    /// Regression guard: the old "sorted.first becomes currentItem" steal would
    /// mistake Up Next item #1 for the now-playing episode.
    func test_syncQueueWithServer_freshDevice_oneBasedQueue_adoptsAllAsUpNext() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/a.mp3",
                          episodeGuid: "ep-a", sortOrder: 1, positionSec: 0,
                          title: "Up Next A", podcastTitle: "Podcast"),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/b.mp3",
                          episodeGuid: "ep-b", sortOrder: 2, positionSec: 0,
                          title: "Up Next B", podcastTitle: "Podcast"),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: no item is stolen as now-playing; all become Up Next
        XCTAssertNil(audioManager.currentItem,
                     "1-based queue has no now-playing item — currentItem must stay nil")
        XCTAssertEqual(audioManager.queue.map(\.id), ["ep-a", "ep-b"],
                       "Every server item becomes Up Next")
    }

    /// the now-playing item is owned by the playback
    /// channel and must NOT appear in the queue push, even when present locally.
    func test_syncQueueWithServer_excludesNowPlayingFromPush() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([])  // server empty → not a fresh device (we have a current)
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "current", title: "Now Playing")
        audioManager.appendToQueue([
            makeQueueItem(id: "ep-local", title: "Local Up Next")
        ])

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN
        let pushed = await spy.syncedQueueItems
        let pushedGuids = pushed.compactMap(\.episodeGuid)
        XCTAssertFalse(pushedGuids.contains("current"),
                       "Now-playing item must NOT be injected into the queue push")
        XCTAssertTrue(pushedGuids.contains("ep-local"), "Up Next item must be pushed")
    }

    /// When local has items and server has different items (from another device),
    /// the merge should include BOTH.
    func test_syncQueueWithServer_mergesLocalAndServerItems() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/server-ep.mp3",
                          episodeGuid: "ep-server", sortOrder: 0, positionSec: 0,
                          title: "Server Episode", podcastTitle: "Server Podcast"),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Local queue has a different item
        audioManager.appendToQueue([
            makeQueueItem(id: "ep-local", title: "Local Episode", podcastTitle: "Local Podcast")
        ])

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: Push includes BOTH local and server items
        let pushed = await spy.syncedQueueItems
        let pushedGuids = pushed.compactMap(\.episodeGuid)
        XCTAssertTrue(pushedGuids.contains("ep-local"), "Local item must be in push")
        XCTAssertTrue(pushedGuids.contains("ep-server"), "Server item must be in push")
    }

    /// With no episode in common, both sides' episodes sit at the top, and this device's come
    /// first. Where a one-sided episode lands relative to shared ones is pinned by
    /// `QueueSyncMergeOrderTests` — it is not simply appended.
    func test_syncQueueWithServer_preservesLocalOrdering() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/server-ep.mp3",
                          episodeGuid: "ep-server", sortOrder: 0, positionSec: 0,
                          title: "Server Episode", podcastTitle: "Server Podcast"),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.appendToQueue([
            makeQueueItem(id: "ep-local-1", title: "Local 1"),
            makeQueueItem(id: "ep-local-2", title: "Local 2"),
        ])

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: Push has local items first, server item appended
        let pushed = await spy.syncedQueueItems
        let guids = pushed.compactMap(\.episodeGuid)
        // Local items should come before server-new items
        if let localIdx = guids.firstIndex(of: "ep-local-1"),
           let serverIdx = guids.firstIndex(of: "ep-server") {
            XCTAssertLessThan(localIdx, serverIdx,
                              "Local items should come before server-new items")
        } else {
            XCTFail("Both local and server items must be present")
        }
    }

    /// Duplicates (same episode on both local and server) should not appear twice.
    func test_syncQueueWithServer_deduplicatesSharedItems() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-shared.mp3",
                          episodeGuid: "ep-shared", sortOrder: 0, positionSec: 500,
                          title: "Shared Episode", podcastTitle: "Podcast"),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Same episode locally
        audioManager.appendToQueue([
            makeQueueItem(id: "ep-shared", title: "Shared Episode", positionSeconds: 100)
        ])

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: Only 1 copy, not 2
        let pushed = await spy.syncedQueueItems
        let sharedCount = pushed.filter { $0.episodeGuid == "ep-shared" }.count
        XCTAssertEqual(sharedCount, 1, "Duplicate items must be deduplicated")
    }

    /// The final local queue should match the server's response from POST /queue/sync.
    func test_syncQueueWithServer_adoptsServerResponse() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/server-ep.mp3",
                          episodeGuid: "ep-server", sortOrder: 0, positionSec: 0),
        ])
        // Server response after POST reorders/merges — this is the authoritative result
        await spy.setSyncResponse([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/server-ep.mp3",
                          episodeGuid: "ep-server", sortOrder: 0, positionSec: 0,
                          title: "Server Episode", podcastTitle: "Server Podcast"),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/local-ep.mp3",
                          episodeGuid: "ep-local", sortOrder: 1, positionSec: 42,
                          title: "Local Episode", podcastTitle: "Local Podcast"),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.appendToQueue([
            makeQueueItem(id: "ep-local", title: "Local Episode", positionSeconds: 42)
        ])

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: Final queue matches server response (2 items in server order)
        XCTAssertEqual(audioManager.queue.count, 2)
        XCTAssertEqual(audioManager.queue[0].id, "ep-server")
        XCTAssertEqual(audioManager.queue[1].id, "ep-local")
    }

    // MARK: - Position Reconciliation for Shared Items

    /// When serverWins, shared items should use the server's position in the push.
    func test_syncQueueWithServer_serverWins_usesServerPositionForSharedItems() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        // Server has the episode at 500s (from iPhone)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-shared.mp3",
                          episodeGuid: "ep-shared", sortOrder: 0, positionSec: 500,
                          title: "Shared Episode", podcastTitle: "Podcast",
                          durationSec: 3600),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.settingsManager = makeSettingsManager(strategy: .serverWins)

        // iPad has the episode at 100s (stale)
        audioManager.appendToQueue([
            makeQueueItem(id: "ep-shared", title: "Shared Episode", positionSeconds: 100)
        ])

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: Pushed position should be 500 (server), not 100 (local)
        let pushed = await spy.syncedQueueItems
        let sharedItem = pushed.first { $0.episodeGuid == "ep-shared" }
        XCTAssertEqual(sharedItem?.positionSec, 500,
                       "serverWins should use server position (500), not local (100)")
    }

    /// When deviceWins, shared items should keep the local position in the push.
    func test_syncQueueWithServer_deviceWins_keepsLocalPositionForSharedItems() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-shared.mp3",
                          episodeGuid: "ep-shared", sortOrder: 0, positionSec: 500,
                          title: "Shared Episode", podcastTitle: "Podcast",
                          durationSec: 3600),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.settingsManager = makeSettingsManager(strategy: .deviceWins)

        audioManager.appendToQueue([
            makeQueueItem(id: "ep-shared", title: "Shared Episode", positionSeconds: 100)
        ])

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: Pushed position should be 100 (local), not 500 (server)
        let pushed = await spy.syncedQueueItems
        let sharedItem = pushed.first { $0.episodeGuid == "ep-shared" }
        XCTAssertEqual(sharedItem?.positionSec, 100,
                       "deviceWins should keep local position (100), not server (500)")
    }

    /// When strategy is .ask and positions differ, syncQueueWithServer
    /// should return SyncConflict objects for the user to resolve.
    func test_syncQueueWithServer_ask_returnsConflictsForSharedItems() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-shared.mp3",
                          episodeGuid: "ep-shared", sortOrder: 0, positionSec: 500,
                          title: "Shared Episode", podcastTitle: "Podcast",
                          durationSec: 3600),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.settingsManager = makeSettingsManager(strategy: .ask)

        audioManager.appendToQueue([
            makeQueueItem(id: "ep-shared", title: "Shared Episode", positionSeconds: 100)
        ])

        // WHEN
        let conflicts = await playerManager.syncQueueWithServer()

        // THEN: A conflict should be generated
        XCTAssertEqual(conflicts.count, 1, "Should generate 1 conflict for the shared item")
        XCTAssertEqual(conflicts.first?.episodeGuid, "ep-shared")
        XCTAssertEqual(conflicts.first?.localPosition, 100)
        XCTAssertEqual(conflicts.first?.serverPosition, 500)
    }

    /// When strategy is .ask but local position is 0 (never played),
    /// silently adopt server position — no conflict needed.
    func test_syncQueueWithServer_ask_noConflictWhenLocalIsZero() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-shared.mp3",
                          episodeGuid: "ep-shared", sortOrder: 0, positionSec: 500,
                          title: "Shared Episode", podcastTitle: "Podcast",
                          durationSec: 3600),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.settingsManager = makeSettingsManager(strategy: .ask)

        // Local has zero position (never played on this device)
        audioManager.appendToQueue([
            makeQueueItem(id: "ep-shared", title: "Shared Episode", positionSeconds: 0)
        ])

        // WHEN
        let conflicts = await playerManager.syncQueueWithServer()

        // THEN: No conflict — silently adopt server position
        XCTAssertTrue(conflicts.isEmpty, "No conflict when local position is 0")

        // AND: Position should be updated to server's 500
        let pushed = await spy.syncedQueueItems
        let sharedItem = pushed.first { $0.episodeGuid == "ep-shared" }
        XCTAssertEqual(sharedItem?.positionSec, 500,
                       "Should adopt server position when local is 0")
    }

    // MARK: - The device's position is its episode's, not the Up Next row's saved copy

    /// A followed show holding `episodes` (guid, `listenedSeconds`, played), wired to the player as its library. The
    /// container is returned so it outlives the sync.
    private func attachLibrary(_ episodes: [(guid: String, listened: Int, played: Bool)]) throws -> ModelContainer {
        let profile = "test-queue-device-position"
        UserDefaults.standard.set(profile, forKey: "activeProfileId")
        addTeardownBlock {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
            UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(profile)")
        }
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        context.insert(podcast)
        for spec in episodes {
            let episode = Episode(guid: spec.guid, title: "Episode \(spec.guid)", podcast: podcast)
            episode.audioUrl = "https://example.com/\(spec.guid).mp3"
            episode.durationSeconds = 3600
            episode.listenedSeconds = spec.listened
            episode.isPlayed = spec.played
            context.insert(episode)
            podcast.episodes.append(episode)
        }
        try context.save()
        let manager = PodcastManager(modelContext: context)
        manager.loadSubscriptions()
        playerManager.podcastManager = manager
        return container
    }

    /// The live run (2026-11-28): the episode was at 777 on this device and on the server, while its Up Next row still held
    /// 116 from a session under a gPodder profile. Under Ask the sheet asked "local 116 vs server 777", and "All Local" would
    /// have written the stale 116 to the account. The device's position for a row is its episode's when the episode is
    /// unplayed, above 0 and more than the reconcile gap from the row; the row's own otherwise. The reconcile writes it into
    /// the row, and the strategy handling is unchanged.
    func test_syncQueueWithServer_comparesTheEpisodesPosition_notAStaleUpNextCopy() async throws {
        typealias Library = (listened: Int, played: Bool)
        let cases: [(name: String, strategy: SyncStrategy, row: Int, episode: Library?, server: Double?,
                     conflict: (local: Int, server: Int)?, finalRow: Int)] = [
            // The defect, and its companion.
            ("ask: episode agrees with the server, the row is stale", .ask, 116, (777, false), 777, nil, 777),
            ("ask: episode and server disagree, the episode is the local side", .ask, 116, (777, false), 300, (777, 300), 777),
            ("ask: the live run's second row, a stale row ahead of the episode", .ask, 885, (300, false), 300, nil, 300),
            // A row at 0 used to read "never played here" and silently take the server's 300; the episode says 777.
            ("ask: row at 0 but the episode at 777 asks instead of adopting the server", .ask, 0, (777, false), 300, (777, 300), 777),
            // The row stands where it is the only or the fresher copy (pre-fix behaviour, unchanged).
            ("ask: no Episode in the store, the row is used", .ask, 116, nil, 777, (116, 777), 116),
            ("ask: episode at 0 (reset, or the row holds the server's copy), the row stands", .ask, 500, (0, false), 900, (500, 900), 500),
            ("ask: episode at 0 and no server position, the row stands", .ask, 500, (0, false), nil, nil, 500),
            ("ask: played episode, the row stands", .ask, 500, (3600, true), 3600, (500, 3600), 500),
            ("ask: row within the gap of the episode (a parked return), the row stands", .ask, 1004, (1000, false), 1004, nil, 1004),
            // A row that agrees with the server stands, and the episode is not consulted. A clip
            // run's parked return at 3x writes the exact playhead P to the row and the server, while the episode is frozen
            // at the last 5 s tick, here 15 s of content behind. The episode-vs-server question is the action pull's.
            ("ask: parked return at 3x, row and server at P, episode 15 s behind", .ask, 1015, (1000, false), 1015, nil, 1015),
            ("deviceWins: parked return at 3x, row and server at P, episode 15 s behind", .deviceWins, 1015, (1000, false), 1015, nil, 1015),
            ("ask: row agrees with the server, the episode differs: no queue sheet", .ask, 300, (777, false), 300, nil, 300),
            ("serverWins: no server position, the row takes the episode's", .serverWins, 116, (777, false), nil, nil, 777),
            // Strategy handling is unchanged; only the device's side moved to the episode.
            ("ask: server at 0 keeps the device's position", .ask, 116, (777, false), 0, nil, 777),
            ("ask: no server position, the row takes the episode's", .ask, 116, (777, false), nil, nil, 777),
            ("serverWins: the server's position, as before", .serverWins, 116, (777, false), 300, nil, 300),
            ("deviceWins: the device's position, which is the episode's", .deviceWins, 116, (777, false), 300, nil, 777),
            ("deviceWins: no Episode, the row's, as before", .deviceWins, 116, nil, 300, nil, 116),
        ]
        for c in cases {
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([
                QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                              episodeUrl: "https://example.com/ep-shared.mp3",
                              episodeGuid: "ep-shared", sortOrder: 0, positionSec: c.server,
                              title: "Shared Episode", podcastTitle: "Podcast", durationSec: 3600),
            ])
            let audio = AudioManager()
            try await audio.awaitQueueRestoration()
            playerManager = PlayerManager(audioManager: audio)
            playerManager.setSyncClient(spy, deviceId: "test-device")
            playerManager.settingsManager = makeSettingsManager(strategy: c.strategy)
            let container = try c.episode.map { try attachLibrary([("ep-shared", $0.listened, $0.played)]) }
            audio.replaceQueue([makeQueueItem(id: "ep-shared", title: "Shared Episode", positionSeconds: c.row)])

            let conflicts = await playerManager.syncQueueWithServer()

            XCTAssertEqual(conflicts.count, c.conflict == nil ? 0 : 1, "[\(c.name)] conflicts")
            if let expected = c.conflict {
                XCTAssertEqual(conflicts.first?.localPosition, expected.local, "[\(c.name)] local side")
                XCTAssertEqual(conflicts.first?.serverPosition, expected.server, "[\(c.name)] server side")
            }
            XCTAssertEqual(audio.queue.first { $0.id == "ep-shared" }?.positionSeconds, c.finalRow, "[\(c.name)] Up Next row")
            withExtendedLifetime(container) {}
            playerManager.cancelInFlightPlaybackSync()
            UserDefaults.standard.removeObject(forKey: "proQueueSyncCompleted")
            UserDefaults.standard.removeObject(forKey: PlayerManager.proQueueSyncServerGuidsKey)
        }
    }

    /// Queue sync is Pro-only: a gPodder or Vault client never pulls the queue, so a stale row is left as it is and no
    /// episode position is read for it.
    func test_syncQueueWithServer_gPodderClient_leavesAStaleRowAlone() async throws {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(false)
        playerManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.settingsManager = makeSettingsManager(strategy: .ask)
        let container = try attachLibrary([("ep-shared", 777, false)])
        audioManager.replaceQueue([makeQueueItem(id: "ep-shared", positionSeconds: 116)])

        let conflicts = await playerManager.syncQueueWithServer()

        XCTAssertTrue(conflicts.isEmpty)
        let pulled = await spy.getQueueCalled
        XCTAssertFalse(pulled, "no queue pull without queue sync")
        XCTAssertEqual(audioManager.queue.first?.positionSeconds, 116, "the reconcile does not run for a non-Pro client")
        withExtendedLifetime(container) {}
    }

    /// The shapes of row the episode lookup meets. A followed library that lacks the episode leaves
    /// the row as the device's position; a guid-less (URL-keyed) server row finds its episode by audio URL; a local-only row
    /// (no server row, so nothing to reconcile against) is left as it is.
    func test_syncQueueWithServer_devicePosition_rowShapes() async throws {
        let audioUrl = "https://example.com/ep-shared.mp3"
        let cases: [(name: String, library: String, serverGuid: String?, serverUrl: String, localId: String,
                     conflict: (local: Int, server: Int)?, finalRow: Int)] = [
            ("the library lacks the episode: the row is used", "ep-other", "ep-shared", audioUrl, "ep-shared", (116, 777), 116),
            ("a URL-keyed server row finds its episode by audio URL", "ep-shared", nil, audioUrl, audioUrl, nil, 777),
            ("a local-only row is left as it is", "ep-shared", "ep-remote", "https://example.com/ep-remote.mp3", "ep-shared", nil, 116),
        ]
        for c in cases {
            let spy = QueueFlowSpy()
            await spy.setSupportsQueue(true)
            await spy.setServerQueue([
                QueueSyncItem(podcastUrl: "https://example.com/feed.xml", episodeUrl: c.serverUrl, episodeGuid: c.serverGuid,
                              sortOrder: 0, positionSec: 777, title: "Server Episode", podcastTitle: "Podcast", durationSec: 3600),
            ])
            let audio = AudioManager()
            try await audio.awaitQueueRestoration()
            playerManager = PlayerManager(audioManager: audio)
            playerManager.setSyncClient(spy, deviceId: "test-device")
            playerManager.settingsManager = makeSettingsManager(strategy: .ask)
            let container = try attachLibrary([(c.library, 777, false)])
            audio.replaceQueue([makeQueueItem(id: c.localId, title: "Shared Episode", audioUrl: audioUrl, positionSeconds: 116)])

            let conflicts = await playerManager.syncQueueWithServer()

            XCTAssertEqual(conflicts.count, c.conflict == nil ? 0 : 1, "[\(c.name)] conflicts")
            if let expected = c.conflict {
                XCTAssertEqual(conflicts.first?.localPosition, expected.local, "[\(c.name)] local side")
                XCTAssertEqual(conflicts.first?.serverPosition, expected.server, "[\(c.name)] server side")
            }
            XCTAssertEqual(audio.queue.first { $0.id == c.localId }?.positionSeconds, c.finalRow, "[\(c.name)] Up Next row")
            withExtendedLifetime(container) {}
            playerManager.cancelInFlightPlaybackSync()
            UserDefaults.standard.removeObject(forKey: "proQueueSyncCompleted")
            UserDefaults.standard.removeObject(forKey: PlayerManager.proQueueSyncServerGuidsKey)
        }
    }

    // MARK: - No-op and Ordering

    /// Sync should be no-op for non-Pro clients.
    func test_syncQueueWithServer_isNoOpForGPodder() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(false)
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let _ = await playerManager.syncQueueWithServer()

        let getCalled = await spy.getQueueCalled
        let syncCalled = await spy.syncQueueCalled
        XCTAssertFalse(getCalled)
        XCTAssertFalse(syncCalled)
    }

    /// GET should be called BEFORE POST (pull before push).
    func test_syncQueueWithServer_pullsBeforePushing() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let _ = await playerManager.syncQueueWithServer()

        let order = await spy.callOrder
        XCTAssertEqual(order, ["getQueue", "syncQueue"],
                       "Must pull (GET) before push (POST)")
    }
    // MARK: - Conflict Resolution

    /// When .ask generates a conflict, the PUSH should use the SERVER position
    /// for conflicted items (to preserve server state until user decides).
    func test_syncQueueWithServer_ask_pushesServerPositionForConflictedItems() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-shared.mp3",
                          episodeGuid: "ep-shared", sortOrder: 0, positionSec: 500,
                          title: "Shared Episode", podcastTitle: "Podcast",
                          durationSec: 3600),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.settingsManager = makeSettingsManager(strategy: .ask)

        audioManager.appendToQueue([
            makeQueueItem(id: "ep-shared", title: "Shared Episode", positionSeconds: 100)
        ])

        // WHEN
        let conflicts = await playerManager.syncQueueWithServer()

        // THEN: Conflict generated
        XCTAssertEqual(conflicts.count, 1)

        // AND: Pushed position should be SERVER's 500 (NOT local 100)
        // to preserve the server state until the user resolves the conflict
        let pushed = await spy.syncedQueueItems
        let sharedItem = pushed.first { $0.episodeGuid == "ep-shared" }
        XCTAssertEqual(sharedItem?.positionSec, 500,
                       "Must push server position for conflicted items to preserve server state")
    }

    /// After resolving a queue conflict with "Use Server", the queue item's
    /// position must be updated.
    func test_resolveConflict_updatesQueueItemPosition() async {
        // Set up a queue item at local position 100
        audioManager.appendToQueue([
            makeQueueItem(id: "ep-shared", title: "Shared Episode",
                          positionSeconds: 100, durationSeconds: 3600)
        ])

        let conflict = SyncConflict(
            episodeGuid: "ep-shared",
            episodeTitle: "Shared Episode",
            podcastTitle: "Podcast",
            podcastUrl: "https://example.com/feed.xml",
            artworkUrl: nil,
            audioUrl: "https://example.com/ep-shared.mp3",
            localPosition: 100,
            serverPosition: 500,
            serverTimestamp: 0,
            totalDuration: 3600,
            occurrenceCount: 1
        )

        // WHEN: User resolves with "Use Server"
        playerManager.resolveQueueConflict(conflict, chosenPosition: 500)

        // THEN: Queue item should now be at 500
        let queueItem = audioManager.queue.first { $0.id == "ep-shared" }
        XCTAssertEqual(queueItem?.positionSeconds, 500,
                       "Queue item position must update after conflict resolution")
    }

    // MARK: - Mark as Played + Server Tombstone

    /// When the user marks a queued episode as played, the server tombstone
    /// must be sent (via deleteQueueItem) to prevent re-addition on next sync.
    func test_markQueuedEpisodeAsPlayed_sendsServerTombstone() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let item = makeQueueItem(id: "ep-to-mark-played", title: "Played Episode")
        audioManager.appendToQueue([item])
        XCTAssertEqual(audioManager.queue.count, 1)

        // WHEN: User marks the queued episode as played
        playerManager.markQueuedEpisodeAsPlayed(item)

        // Give async Task time to execute the tombstone deletion
        try? await Task.sleep(for: .milliseconds(500))

        // THEN: Item should be removed from the local queue
        XCTAssertTrue(audioManager.queue.isEmpty,
                      "Played episode must be removed from local queue")

        // AND: Server tombstone must be sent
        let deletedUrl = await spy.lastDeletedQueueEpisodeUrl
        XCTAssertEqual(deletedUrl, "https://example.com/ep-to-mark-played.mp3",
                       "markQueuedEpisodeAsPlayed must send deleteQueueItem tombstone to server")
    }

    // MARK: - Played Episode Filtering During Queue Sync

    /// When the server sends a queue item that is already marked as played locally,
    /// it should NOT be added to the local queue (Step 2b filter).
    func test_syncQueueWithServer_filtersPlayedEpisodesFromServerItems() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)

        // Server has two items: one played locally, one not
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-played.mp3",
                          episodeGuid: "ep-played", sortOrder: 0, positionSec: 3500,
                          title: "Played Episode", podcastTitle: "Test Pod",
                          durationSec: 3600),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-unplayed.mp3",
                          episodeGuid: "ep-unplayed", sortOrder: 1, positionSec: 100,
                          title: "Unplayed Episode", podcastTitle: "Test Pod",
                          durationSec: 3600),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Set up a local podcast with a played episode in SwiftData
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        let context = container.mainContext
        
        // Set up a test profile so loadSubscriptions works
        UserDefaults.standard.set("test-queue-filter", forKey: "activeProfileId")

        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Test Pod")
        context.insert(podcast)

        let playedEpisode = Episode(guid: "ep-played", title: "Played Episode", podcast: podcast)
        playedEpisode.isPlayed = true
        playedEpisode.audioUrl = "https://example.com/ep-played.mp3"
        context.insert(playedEpisode)
        podcast.episodes.append(playedEpisode)

        let unplayedEpisode = Episode(guid: "ep-unplayed", title: "Unplayed Episode", podcast: podcast)
        unplayedEpisode.isPlayed = false
        unplayedEpisode.audioUrl = "https://example.com/ep-unplayed.mp3"
        context.insert(unplayedEpisode)
        podcast.episodes.append(unplayedEpisode)

        try! context.save()

        // Wire up PodcastManager with the test context
        let pm = PodcastManager(modelContext: context)
        pm.loadSubscriptions()
        playerManager.podcastManager = pm

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: Only the unplayed episode should be in the queue
        let queueIds = audioManager.queue.map(\.id)
        XCTAssertFalse(queueIds.contains("ep-played"),
                       "Played episodes must NOT be added to queue from server")
        XCTAssertTrue(queueIds.contains("ep-unplayed"),
                      "Unplayed episodes should be added to queue from server")
        
        // Cleanup
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        UserDefaults.standard.removeObject(forKey: "subscriptionUrls_test-queue-filter")
    }

    /// When the server response (Step 4 adopt) includes a played episode,
    /// it should be filtered out of the final adopted queue.
    func test_syncQueueWithServer_filtersPlayedEpisodesFromAdoptedResponse() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([])

        // Server response after POST includes a played episode
        await spy.setSyncResponse([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-played.mp3",
                          episodeGuid: "ep-played", sortOrder: 0, positionSec: 3500,
                          title: "Played Episode", podcastTitle: "Test Pod",
                          durationSec: 3600),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-fresh.mp3",
                          episodeGuid: "ep-fresh", sortOrder: 1, positionSec: 0,
                          title: "Fresh Episode", podcastTitle: "Test Pod",
                          durationSec: 1800),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Set up local SwiftData with the played episode
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        let context = container.mainContext
        
        // Set up a test profile so loadSubscriptions works
        UserDefaults.standard.set("test-queue-filter", forKey: "activeProfileId")

        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Test Pod")
        context.insert(podcast)

        let playedEpisode = Episode(guid: "ep-played", title: "Played Episode", podcast: podcast)
        playedEpisode.isPlayed = true
        playedEpisode.audioUrl = "https://example.com/ep-played.mp3"
        context.insert(playedEpisode)
        podcast.episodes.append(playedEpisode)

        try! context.save()

        let pm = PodcastManager(modelContext: context)
        pm.loadSubscriptions()
        playerManager.podcastManager = pm

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: Adopted queue should NOT contain the played episode
        let queueIds = audioManager.queue.map(\.id)
        XCTAssertFalse(queueIds.contains("ep-played"),
                       "Played episodes must be filtered from adopted server response")
        XCTAssertTrue(queueIds.contains("ep-fresh"),
                      "Non-played episodes should be adopted normally")
        
        // Cleanup
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        UserDefaults.standard.removeObject(forKey: "subscriptionUrls_test-queue-filter")
    }

    // MARK: - Queue Truncation (API Spec: Max 200 Items)

    /// When the local queue has >200 items, the push to server should be
    /// truncated to 200 to comply with the API spec.
    /// Excess items are silently dropped from the sync payload.
    func test_syncQueueWithServer_truncatesPushTo200Items() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Load 250 items into the local queue
        let items = (0..<250).map { i in
            makeQueueItem(id: "ep-\(i)", title: "Episode \(i)")
        }
        audioManager.appendToQueue(items)
        XCTAssertEqual(audioManager.queue.count, 250)

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: Push should have at most 200 items
        let pushed = await spy.syncedQueueItems
        XCTAssertLessThanOrEqual(pushed.count, 200,
                                  "Queue push must be capped at 200 items per API spec")
    }

    /// pushQueueToProServer should also enforce the 200-item limit.
    func test_pushQueueToProServer_truncatesTo200Items() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // pushQueueToProServer refuses a versionless push before this
        // device has completed a successful queue pull — seed one first.
        _ = await playerManager.syncQueueWithServer()

        // Load 250 items into the local queue
        let items = (0..<250).map { i in
            makeQueueItem(id: "ep-\(i)", title: "Episode \(i)")
        }
        audioManager.appendToQueue(items)

        // WHEN
        await playerManager.pushQueueToProServer()

        // THEN: Push should have at most 200 items
        let pushed = await spy.syncedQueueItems
        XCTAssertLessThanOrEqual(pushed.count, 200,
                                  "pushQueueToProServer must cap at 200 items per API spec")
    }

    // MARK: - Stale Item Pruning (iPad Sync Fix)

    /// After the first queue sync has completed (flag set), local items
    /// NOT on the server should be pruned before push to prevent contamination.
    func test_queueSync_prunesStaleLocalItems_afterFirstSync() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        // Server has 3 items (iPhone's correct queue)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-1.mp3",
                          episodeGuid: "ep-1", sortOrder: 0, positionSec: 0,
                          title: "Episode 1", podcastTitle: "Podcast"),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-2.mp3",
                          episodeGuid: "ep-2", sortOrder: 1, positionSec: 0,
                          title: "Episode 2", podcastTitle: "Podcast"),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-3.mp3",
                          episodeGuid: "ep-3", sortOrder: 2, positionSec: 0,
                          title: "Episode 3", podcastTitle: "Podcast"),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Local has 5 items (iPad's stale queue) — includes 2 stale items
        audioManager.appendToQueue([
            makeQueueItem(id: "ep-1", title: "Episode 1"),
            makeQueueItem(id: "ep-2", title: "Episode 2"),
            makeQueueItem(id: "ep-3", title: "Episode 3"),
            makeQueueItem(id: "ep-stale-1", title: "Stale Episode 1"),
            makeQueueItem(id: "ep-stale-2", title: "Stale Episode 2"),
        ])

        // Mark that a queue sync has previously completed (not first sync)
        UserDefaults.standard.set(true, forKey: "proQueueSyncCompleted")
        // GUID-aware pruning: stale items were on the server before, now removed
        UserDefaults.standard.set(["ep-1", "ep-2", "ep-3", "ep-stale-1", "ep-stale-2"],
                                   forKey: PlayerManager.proQueueSyncServerGuidsKey)

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: The push should NOT contain the stale items
        let pushed = await spy.syncedQueueItems
        let pushedGuids = pushed.compactMap(\.episodeGuid)
        XCTAssertFalse(pushedGuids.contains("ep-stale-1"),
                       "Stale local item ep-stale-1 must be pruned before push")
        XCTAssertFalse(pushedGuids.contains("ep-stale-2"),
                       "Stale local item ep-stale-2 must be pruned before push")
        // Server items should still be present
        XCTAssertTrue(pushedGuids.contains("ep-1"))
        XCTAssertTrue(pushedGuids.contains("ep-2"))
        XCTAssertTrue(pushedGuids.contains("ep-3"))

        // Cleanup
        UserDefaults.standard.removeObject(forKey: "proQueueSyncCompleted")
        UserDefaults.standard.removeObject(forKey: PlayerManager.proQueueSyncServerGuidsKey)
    }

    /// On first sync (no flag), all local items should be preserved
    /// to avoid deleting legitimately queued episodes on a new device.
    func test_queueSync_preservesAllItems_onFirstSync() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        // Server has 3 items
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-1.mp3",
                          episodeGuid: "ep-1", sortOrder: 0, positionSec: 0,
                          title: "Episode 1", podcastTitle: "Podcast"),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Local has items not on server
        audioManager.appendToQueue([
            makeQueueItem(id: "ep-local-1", title: "Local 1"),
            makeQueueItem(id: "ep-local-2", title: "Local 2"),
        ])

        // Ensure the flag is NOT set (first sync)
        UserDefaults.standard.removeObject(forKey: "proQueueSyncCompleted")

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: All local items should be in the push (not pruned)
        let pushed = await spy.syncedQueueItems
        let pushedGuids = pushed.compactMap(\.episodeGuid)
        XCTAssertTrue(pushedGuids.contains("ep-local-1"),
                      "First sync must preserve local items")
        XCTAssertTrue(pushedGuids.contains("ep-local-2"),
                      "First sync must preserve local items")
    }

    /// After pruning stale items, the push should only contain
    /// items that exist on the server (no contamination).
    func test_queueSync_pushDoesNotContaminateServer() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        // Server has 2 items
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-a.mp3",
                          episodeGuid: "ep-a", sortOrder: 0, positionSec: 100,
                          title: "Episode A", podcastTitle: "Podcast"),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-b.mp3",
                          episodeGuid: "ep-b", sortOrder: 1, positionSec: 200,
                          title: "Episode B", podcastTitle: "Podcast"),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Local has 4 items — 2 matching server, 2 stale
        audioManager.appendToQueue([
            makeQueueItem(id: "ep-a", title: "Episode A"),
            makeQueueItem(id: "ep-b", title: "Episode B"),
            makeQueueItem(id: "ep-zombie-1", title: "Zombie 1"),
            makeQueueItem(id: "ep-zombie-2", title: "Zombie 2"),
        ])

        UserDefaults.standard.set(true, forKey: "proQueueSyncCompleted")
        // GUID-aware pruning: zombie items were on the server before, now removed
        UserDefaults.standard.set(["ep-a", "ep-b", "ep-zombie-1", "ep-zombie-2"],
                                   forKey: PlayerManager.proQueueSyncServerGuidsKey)

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: Push should have exactly the server's items, no zombies
        let pushed = await spy.syncedQueueItems
        let pushedGuids = Set(pushed.compactMap(\.episodeGuid))
        let expectedGuids: Set<String> = ["ep-a", "ep-b"]
        XCTAssertEqual(pushedGuids, expectedGuids,
                       "Push must only contain items on server — got \(pushedGuids)")

        UserDefaults.standard.removeObject(forKey: "proQueueSyncCompleted")
        UserDefaults.standard.removeObject(forKey: PlayerManager.proQueueSyncServerGuidsKey)
    }

    /// Completed episodes should be stripped from the queue during sync.
    func test_queueSync_stripsCompletedEpisodesFromQueue() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        // Server has 3 items, one of which is completed (position == duration)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-active.mp3",
                          episodeGuid: "ep-active", sortOrder: 0, positionSec: 100,
                          title: "Active Episode", podcastTitle: "Podcast",
                          durationSec: 3600),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-completed.mp3",
                          episodeGuid: "ep-completed", sortOrder: 1, positionSec: 3903,
                          title: "Completed Episode", podcastTitle: "Podcast",
                          durationSec: 3903),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Set up local state to prevent fresh-device detection
        audioManager.currentItem = makeQueueItem(id: "ep-active", title: "Active Episode",
                                                  positionSeconds: 50)
        UserDefaults.standard.set(true, forKey: "proQueueSyncCompleted")

        // Set up a podcast with the completed episode marked as played
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        let testContext = container.mainContext
        UserDefaults.standard.set("test-completed-strip", forKey: "activeProfileId")

        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        testContext.insert(podcast)

        let completedEp = Episode(guid: "ep-completed", title: "Completed Episode", podcast: podcast)
        completedEp.isPlayed = true
        completedEp.audioUrl = "https://example.com/ep-completed.mp3"
        testContext.insert(completedEp)
        podcast.episodes.append(completedEp)

        try! testContext.save()

        let pm = PodcastManager(modelContext: testContext)
        pm.loadSubscriptions()
        playerManager.podcastManager = pm

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: Completed episode should NOT be in the final queue
        let queueIds = audioManager.queue.map(\.id)
        XCTAssertFalse(queueIds.contains("ep-completed"),
                       "Completed episodes must be stripped from the queue")
        // ep-active may be in queue or currentItem (sortOrder 0 = currentItem)
        let hasActive = queueIds.contains("ep-active") ||
                        audioManager.currentItem?.id == "ep-active"
        XCTAssertTrue(hasActive,
                      "Active episodes should remain accessible (queue or currentItem)")

        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        UserDefaults.standard.removeObject(forKey: "subscriptionUrls_test-completed-strip")
        UserDefaults.standard.removeObject(forKey: "proQueueSyncCompleted")
    }

    // MARK: - Reorder Adoption (Web UI Regression)

    /// When the server returns items in a different order than the local queue
    /// (e.g., the user reordered on the Web UI), the iOS app MUST adopt the
    /// server's array order — not re-sort by local order or stale sortOrder fields.
    ///
    /// Regression: Prior code used `item.sortOrder` (an unreliable integer field)
    /// instead of the server response's array index, causing iOS to scramble
    /// the order and push the stale order back to the server.
    func test_syncQueueWithServer_adoptsServerReorder() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)

        // Server returns items reordered: A → C → B (user dragged C above B on Web UI)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-a.mp3",
                          episodeGuid: "ep-a", sortOrder: 0, positionSec: 0,
                          title: "Episode A", podcastTitle: "Podcast"),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-c.mp3",
                          episodeGuid: "ep-c", sortOrder: 1, positionSec: 0,
                          title: "Episode C", podcastTitle: "Podcast"),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-b.mp3",
                          episodeGuid: "ep-b", sortOrder: 2, positionSec: 0,
                          title: "Episode B", podcastTitle: "Podcast"),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Local queue has the OLD order: A → B → C
        audioManager.appendToQueue([
            makeQueueItem(id: "ep-a", title: "Episode A"),
            makeQueueItem(id: "ep-b", title: "Episode B"),
            makeQueueItem(id: "ep-c", title: "Episode C"),
        ])
        XCTAssertEqual(audioManager.queue.map(\.id), ["ep-a", "ep-b", "ep-c"],
                       "Precondition: local queue is A → B → C")

        // WHEN: Sync with server
        await playerManager.syncQueueWithServer()

        // THEN: Final queue must reflect server's order: A → C → B
        let finalOrder = audioManager.queue.map(\.id)
        XCTAssertEqual(finalOrder, ["ep-a", "ep-c", "ep-b"],
                       "Queue must adopt server's reordered sequence (A → C → B), got \(finalOrder)")
    }

    /// The push payload after adopting a server reorder must preserve the
    /// server's order — not re-impose the old local order.
    func test_syncQueueWithServer_pushPreservesServerReorder() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)

        // Server returns reordered: A → C → B
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-a.mp3",
                          episodeGuid: "ep-a", sortOrder: 0, positionSec: 0,
                          title: "Episode A", podcastTitle: "Podcast"),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-c.mp3",
                          episodeGuid: "ep-c", sortOrder: 1, positionSec: 0,
                          title: "Episode C", podcastTitle: "Podcast"),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-b.mp3",
                          episodeGuid: "ep-b", sortOrder: 2, positionSec: 0,
                          title: "Episode B", podcastTitle: "Podcast"),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Local queue has old order: A → B → C
        audioManager.appendToQueue([
            makeQueueItem(id: "ep-a", title: "Episode A"),
            makeQueueItem(id: "ep-b", title: "Episode B"),
            makeQueueItem(id: "ep-c", title: "Episode C"),
        ])

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: The pushed items must be in server order (A → C → B)
        let pushed = await spy.syncedQueueItems
        let pushedGuids = pushed.compactMap(\.episodeGuid)
        XCTAssertEqual(pushedGuids, ["ep-a", "ep-c", "ep-b"],
                       "Push must preserve server's reorder, not revert to local. Got \(pushedGuids)")
    }

    /// When the server response after POST echoes the items in a specific order,
    /// the ADOPT phase must use that response's array order — not re-sort by
    /// the sortOrder integers (which may be stale or broken on the server).
    func test_syncQueueWithServer_adoptUsesResponseArrayOrder() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)

        // Server GET returns all items (doesn't matter, local has them all)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-a.mp3",
                          episodeGuid: "ep-a", sortOrder: 0, positionSec: 0,
                          title: "Episode A", podcastTitle: "Podcast"),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-b.mp3",
                          episodeGuid: "ep-b", sortOrder: 1, positionSec: 0,
                          title: "Episode B", podcastTitle: "Podcast"),
        ])

        // Server POST response returns items in a DIFFERENT order than pushed,
        // with STALE sortOrder values that contradict the array order.
        // This simulates the server bug where sortOrder fields don't get updated.
        await spy.setSyncResponse([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-b.mp3",
                          episodeGuid: "ep-b", sortOrder: 5, positionSec: 0,
                          title: "Episode B", podcastTitle: "Podcast"),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-a.mp3",
                          episodeGuid: "ep-a", sortOrder: 0, positionSec: 0,
                          title: "Episode A", podcastTitle: "Podcast"),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.appendToQueue([
            makeQueueItem(id: "ep-a", title: "Episode A"),
            makeQueueItem(id: "ep-b", title: "Episode B"),
        ])

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: Final queue must follow the POST response array order (B → A),
        // NOT the stale sortOrder integers (which would give A=0, B=5 → A first).
        let finalOrder = audioManager.queue.map(\.id)
        XCTAssertEqual(finalOrder, ["ep-b", "ep-a"],
                       "ADOPT must use response array order, not stale sortOrder. Got \(finalOrder)")
    }

    /// Idempotency: syncing twice with no local changes must produce the same queue.
    func test_syncQueueWithServer_isIdempotent() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)

        let serverQueue = [
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-x.mp3",
                          episodeGuid: "ep-x", sortOrder: 0, positionSec: 0,
                          title: "Episode X", podcastTitle: "Podcast"),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-y.mp3",
                          episodeGuid: "ep-y", sortOrder: 1, positionSec: 0,
                          title: "Episode Y", podcastTitle: "Podcast"),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep-z.mp3",
                          episodeGuid: "ep-z", sortOrder: 2, positionSec: 0,
                          title: "Episode Z", podcastTitle: "Podcast"),
        ]
        await spy.setServerQueue(serverQueue)
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.appendToQueue([
            makeQueueItem(id: "ep-x", title: "Episode X"),
            makeQueueItem(id: "ep-y", title: "Episode Y"),
            makeQueueItem(id: "ep-z", title: "Episode Z"),
        ])

        // First sync
        await playerManager.syncQueueWithServer()
        let orderAfterFirst = audioManager.queue.map(\.id)

        // Second sync (no changes)
        await playerManager.syncQueueWithServer()
        let orderAfterSecond = audioManager.queue.map(\.id)

        XCTAssertEqual(orderAfterFirst, orderAfterSecond,
                       "Syncing twice with no changes must produce identical order")
        XCTAssertEqual(orderAfterSecond, ["ep-x", "ep-y", "ep-z"])
    }

    // MARK: - Declaring clip rows

    private let momentC1 = "ultra-moment:3f1c0a52-0000-4000-8000-0000000000c1"
    private let momentC2 = "ultra-moment:3f1c0a52-0000-4000-8000-0000000000c2"
    private let declarationFeed = "https://example.com/feed.xml"

    /// A clip row of `episode`, which shares that episode's audio url.
    private func declarationClipRow(_ id: String, of episode: String = "e1", position: Int = 0,
                                    episodeTitle: String? = nil) -> QueueItem {
        let clip = QueueClip(id: id, title: "Clip \(id.suffix(1))", startSec: 110, endSec: 420, parts: nil, episodeGuid: episode)!
        var row = QueueItem.clipRow(clip, source: UltraRunSource(
            episodeGuid: episode, podcastUrl: declarationFeed, audioUrl: "https://example.com/\(episode).mp3",
            episodeTitle: episodeTitle ?? "Episode \(episode)", podcastTitle: "Podcast", artworkUrl: nil, durationSeconds: 3600))
        row.positionSeconds = position
        return row
    }

    private func declarationServerEpisode(_ guid: String, sortOrder: Int, position: Double = 0) -> QueueSyncItem {
        QueueSyncItem(podcastUrl: declarationFeed, episodeUrl: "https://example.com/\(guid).mp3", episodeGuid: guid,
                      sortOrder: sortOrder, positionSec: position, title: "Episode \(guid)", podcastTitle: "Podcast")
    }

    private func declarationServerClip(_ id: String, of episode: String = "e1", sortOrder: Int,
                                       position: Double? = nil) -> QueueSyncItem {
        QueueSyncItem(podcastUrl: declarationFeed, episodeUrl: "https://example.com/\(episode).mp3", episodeGuid: episode,
                      sortOrder: sortOrder, positionSec: position, title: "Episode \(episode)", podcastTitle: "Podcast",
                      clip: QueueSyncClip(id: id))
    }

    /// Wires the switch and the store, and clears the sync state a pull writes to `.standard` (before and after the test).
    private func prepareDeclarationTest(switchOn: Bool = true, storeOn: Bool = true) {
        // The queue itself persists to `.standard` here, so a clip row would otherwise outlive the test in `savedQueue`.
        let keys = ["proQueueVersion", "hasCompletedInitialQueuePull", "proQueueReadGated", "proQueueSyncCompleted",
                    "savedQueue", "savedCurrentItem", "savedCurrentPosition", PlayerManager.proQueueSyncServerGuidsKey,
                    PlayerManager.proQueueStateAccountKey]
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        addTeardownBlock { keys.forEach { UserDefaults.standard.removeObject(forKey: $0) } }
        playerManager.clipDeclarationSwitch = { switchOn }
        playerManager.ultraIsEnabled = { storeOn }
        playerManager.queuePushDebounce = .zero
    }

    private func connect(_ spy: QueueDeclarationSpy) async {
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
    }

    /// A local reorder carried by the next full sync takes only the order of
    /// the rows both sides hold from this device. Another device's add (X) and clip removal (C1), made between this
    /// device's last sync and its push, survive: X keeps its place after its server-side predecessor, and C1 stays gone.
    func test_aLocalReorder_keepsAnotherDevicesAddAndClipRemoval_takingOnlyTheSharedOrder() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(rows: [declarationServerEpisode("e1", sortOrder: 1), declarationServerEpisode("e2", sortOrder: 2),
                                             declarationServerClip(momentC1, of: "e3", sortOrder: 3),
                                             declarationServerEpisode("e3", sortOrder: 4)], version: 5)
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1"), makeQueueItem(id: "e2"),
                                   declarationClipRow(momentC1, of: "e3"), makeQueueItem(id: "e3")])
        await playerManager.syncQueueWithServer()                                     // the baseline: [e1, e2, C1, e3]
        XCTAssertEqual(audioManager.queue.map { QueueRowKey.of($0) }, ["e1", "e2", momentC1, "e3"], "precondition")

        audioManager.moveQueueItems(from: IndexSet(integer: 3), to: 0)                 // here: [e3, e1, e2, C1]
        await spy.removeServerRow(momentC1)                                             // another device removes the clip
        await spy.appendServerRow(declarationServerEpisode("X", sortOrder: 4))          // and adds X after e3

        await playerManager.syncQueueWithServer()

        let expected = ["e3", "X", "e1", "e2"]
        XCTAssertEqual(audioManager.queue.map { QueueRowKey.of($0) }, expected,
                       "shared rows in this device's order, X after its server predecessor e3, C1 still gone")
        let onServer = await spy.serverRows.map { QueueRowKey.of($0) }
        XCTAssertEqual(onServer, expected, "the push carries the same")
    }

    func test_declared_pullAndVersionedPush_carryTheDeclaration_andClipRows() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(rows: [declarationServerEpisode("e1", sortOrder: 1)], version: 5)
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1)])

        await playerManager.syncQueueWithServer()

        let pulls = await spy.pulls
        XCTAssertEqual(pulls, [.declared], "the pull declared")
        let pushes = await spy.pushes
        XCTAssertEqual(pushes.count, 1)
        let push = try XCTUnwrap(pushes.first)
        XCTAssertEqual(push.baseVersion, 5, "a declared push is a versioned one (the version the pull returned)")
        XCTAssertEqual(push.declaration, .declared)
        XCTAssertEqual(push.items.map { QueueRowKey.of($0) }, ["e1", momentC1])
        XCTAssertEqual(push.items.last?.clip, QueueSyncClip(id: momentC1), "a clip row travels as its clip id alone")
        XCTAssertEqual(audioManager.queue.map(\.id), ["e1", momentC1])
        XCTAssertEqual(audioManager.queue.last?.queueClip?.id, momentC1)
    }

    func test_attempts1to3_lastIsUndeclared_withNoClipRows_thenOneDeclaredRepull() async throws {
        prepareDeclarationTest()
        // The server holds the clip row, and answers 409 to the first three pushes (each one bumps its version).
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1), declarationServerClip(momentC1, sortOrder: 2)],
            version: 5, conflicts: 3)
        await connect(spy)
        // C2 is on this device only: the undeclared push must not lose it either.
        audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1), declarationClipRow(momentC2)])
        playerManager.installQueueMembershipPush()

        await playerManager.syncQueueWithServer()
        XCTAssertNil(playerManager.queuePushTask, "the re-pull is not a queue change: it schedules no push")
        await playerManager.queuePushTask?.value

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.map(\.baseVersion), [5, 6, 7, nil] as [Int64?], "three versioned attempts, then the unconditional one")
        XCTAssertEqual(pushes.map(\.declaration), [.declared, .declared, .declared, nil] as [QueueClipDeclaration?])
        XCTAssertEqual(pushes.map { $0.items.compactMap(\.clip?.id) }, [[momentC1, momentC2], [momentC1, momentC2], [momentC1, momentC2], []],
                       "clip rows ride the declared pushes only")
        XCTAssertEqual(pushes.last?.items.map { QueueRowKey.of($0) }, ["e1"])
        let pulls = await spy.pulls
        XCTAssertEqual(pulls, Array(repeating: QueueClipDeclaration.declared, count: 5) as [QueueClipDeclaration?],
                       "one declared pull per attempt, and one more after the undeclared push; no push after it")
        XCTAssertEqual(audioManager.queue.map(\.id), ["e1", momentC1, momentC2], "both clip rows are where they were")
        let serverRows = await spy.serverRows
        XCTAssertEqual(serverRows.compactMap(\.clip?.id), [momentC1], "an undeclared push leaves the server's clip row alone")
        let version = await spy.serverVersion
        XCTAssertEqual((UserDefaults.standard.object(forKey: "proQueueVersion") as? NSNumber)?.int64Value, version)
    }

    func test_aNilVersionPush_isUndeclared() async throws {
        prepareDeclarationTest()
        // Another device put a clip on the server; this one pulled once (an empty account's pull carries no version).
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1), declarationServerClip(momentC2, sortOrder: 2)], version: 9)
        await connect(spy)
        UserDefaults.standard.set(true, forKey: "hasCompletedInitialQueuePull")
        UserDefaults.standard.removeObject(forKey: "proQueueVersion")
        audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1)])
        playerManager.installQueueMembershipPush()

        await playerManager.pushQueueToProServer()
        XCTAssertNil(playerManager.queuePushTask, "merging the server's clip rows back is not a queue change")
        await playerManager.queuePushTask?.value

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.count, 1, "the re-pull does not push")
        let push = try XCTUnwrap(pushes.first)
        XCTAssertNil(push.baseVersion)
        XCTAssertNil(push.declaration, "no base version, no declaration")
        XCTAssertTrue(push.items.allSatisfy { $0.clip == nil }, "and no clip row")
        let pulls = await spy.pulls
        XCTAssertEqual(pulls, [.declared], "one declared pull afterwards")
        XCTAssertEqual(audioManager.queue.map(\.id), ["e1", momentC1, momentC2],
                       "the server's clip row joined the queue, the local one kept its place")
        let version = await spy.serverVersion
        XCTAssertEqual((UserDefaults.standard.object(forKey: "proQueueVersion") as? NSNumber)?.int64Value, version,
                       "and the pulled version was adopted")
    }

    func test_storeOff_isUndeclared_andKeepsLocalClipRows() async throws {
        let rows: [(switchOn: Bool, storeOn: Bool)] = [(true, false), (false, true), (false, false)]
        for row in rows {
            prepareDeclarationTest(switchOn: row.switchOn, storeOn: row.storeOn)
            let spy = QueueDeclarationSpy(rows: [declarationServerEpisode("e1", sortOrder: 1)], version: 5)
            await connect(spy)
            audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1)])

            await playerManager.syncQueueWithServer()
            await playerManager.pushQueueToProServer()

            let name = "switch \(row.switchOn), store \(row.storeOn)"
            let pulls = await spy.pulls
            XCTAssertEqual(pulls, [nil] as [QueueClipDeclaration?], "an undeclared pull, and no re-pull: \(name)")
            let pushes = await spy.pushes
            XCTAssertFalse(pushes.isEmpty, "a push happened: \(name)")
            XCTAssertTrue(pushes.allSatisfy { $0.declaration == nil }, "every push is undeclared: \(name)")
            XCTAssertTrue(pushes.allSatisfy { $0.items.allSatisfy { $0.clip == nil } }, "and holds no clip row: \(name)")
            XCTAssertEqual(audioManager.queue.map(\.id), ["e1", momentC1], "the local clip row is kept: \(name)")
        }
    }

    /// Rows are named by clip id: a pushed clip row the server leaves out without a word is preserved, although the episode row
    /// that shares its url came back.
    func test_silentDropDetection_keysClipRowsByClipId() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1)], version: 5,
            shapeResponse: { stored in (stored.filter { $0.clip == nil }, []) })
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1)])

        await playerManager.syncQueueWithServer()

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.first?.items.compactMap(\.clip?.id), [momentC1], "precondition: the clip row was pushed")
        let serverRows = await spy.serverRows
        XCTAssertTrue(serverRows.allSatisfy { $0.clip == nil }, "precondition: the server dropped it silently")
        XCTAssertEqual(audioManager.queue.map(\.id), ["e1", momentC1],
                       "the clip row is preserved (the next push retries it); the episode row is not duplicated")
    }

    func test_clipNotFound_dropsOnlyTheUnreturnedClipRowsOfThatUrl() async throws {
        prepareDeclarationTest()
        let url = "https://example.com/e1.mp3"
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1)], version: 5,
            shapeResponse: { stored in
                (stored.filter { $0.clip?.id != "ultra-moment:3f1c0a52-0000-4000-8000-0000000000c1" },
                 [QueueDroppedItem(episodeUrl: url, title: "Episode e1", guid: "", reason: "clip_not_found")])
            })
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1), declarationClipRow(momentC2)])

        await playerManager.syncQueueWithServer()

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.first?.items.compactMap(\.clip?.id), [momentC1, momentC2], "precondition: both clip rows were pushed")
        XCTAssertEqual(audioManager.queue.map(\.id), ["e1", momentC2],
                       "the clip the server could not find is gone; the one it returned, the episode row and its place stay")
    }

    /// Two clips of one episode share its url. The server names the one it could not find by `clipId`, taken here from the vendored
    /// `queue-sync-clips-response.json` through the real decoder; the other clip, which the server also left out without a word, is
    /// not that entry's subject and is kept (the url alone cannot tell them apart).
    func test_clipNotFound_withAClipId_dropsOnlyThatClip_notItsSiblingOfTheSameEpisode() async throws {
        prepareDeclarationTest()
        let fixture = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "queue-sync-clips-response", withExtension: "json")))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let entry = try XCTUnwrap(decoder.decode(ProQueueResponse.self, from: fixture).droppedItems?.first.map(QueueDroppedItem.init))
        XCTAssertEqual(entry.reason, "clip_not_found", "precondition: the fixture's entry")
        let droppedId = try XCTUnwrap(entry.clipId, "precondition: the entry names its clip")

        func clipRow(_ id: String) -> QueueItem {
            let clip = QueueClip(id: id, title: "Clip", startSec: 30, endSec: 90, parts: nil, episodeGuid: "ep-411")!
            return QueueItem.clipRow(clip, source: UltraRunSource(
                episodeGuid: "ep-411", podcastUrl: declarationFeed, audioUrl: entry.episodeUrl,
                episodeTitle: entry.title ?? "", podcastTitle: "Podcast", artworkUrl: nil, durationSeconds: 3600))
        }
        let sibling = "ultra-moment:3f1c0a52-0000-4000-8000-0000000000c2"
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1)], version: 5,
            shapeResponse: { stored in (stored.filter { $0.clip == nil }, [entry]) })
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1"), clipRow(droppedId), clipRow(sibling)])

        await playerManager.syncQueueWithServer()

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.first?.items.compactMap(\.clip?.id), [droppedId, sibling], "precondition: both clip rows were pushed")
        XCTAssertEqual(audioManager.queue.map(\.id), ["e1", sibling],
                       "the clip the entry names is gone; its sibling, silently left out by the server, is preserved for the next push")
    }

    /// A `clip_not_found` entry names the url of the clip rows it dropped. It must not read as the episode row dropped.
    func test_clipNotFound_neverMarksTheEpisodeRowAsExplicitlyDropped() async throws {
        prepareDeclarationTest()
        let url = "https://example.com/e1.mp3"
        // The server holds nothing yet, returns only the second clip, and says nothing of the episode row.
        let spy = QueueDeclarationSpy(
            rows: [], version: 5,
            shapeResponse: { stored in
                (stored.filter { $0.clip?.id == "ultra-moment:3f1c0a52-0000-4000-8000-0000000000c2" },
                 [QueueDroppedItem(episodeUrl: url, title: "Episode e1", guid: "", reason: "clip_not_found")])
            })
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1), declarationClipRow(momentC2)])

        await playerManager.syncQueueWithServer()

        XCTAssertEqual(audioManager.queue.map(\.id), ["e1", momentC2],
                       "the episode row the server silently dropped is preserved; the clip it could not find is not")
    }

    /// A dropped entry that carries a clip id (`clip_not_found` or `capped`) names only that clip row of that url. Its
    /// episode guid and url never name the episode row, so the episode row the server silently dropped is still restored.
    func test_aDroppedEntryWithAClipId_neverMarksTheEpisodeRowAsExplicitlyDropped() async throws {
        let cases: [(reason: String, name: String)] = [("capped", "capped"), ("clip_not_found", "clip_not_found")]
        for c in cases {
            prepareDeclarationTest()
            let spy = QueueDeclarationSpy(
                rows: [], version: 5,
                shapeResponse: { stored in
                    (stored.filter { $0.clip?.id == "ultra-moment:3f1c0a52-0000-4000-8000-0000000000c2" },
                     [QueueDroppedItem(episodeUrl: "https://example.com/e1.mp3", title: "Episode e1", guid: "e1",
                                       reason: c.reason, clipId: "ultra-moment:3f1c0a52-0000-4000-8000-0000000000c1")])
                })
            await connect(spy)
            audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1), declarationClipRow(momentC2)])

            await playerManager.syncQueueWithServer()

            XCTAssertEqual(audioManager.queue.map(\.id), ["e1", momentC2],
                           "\(c.name): the episode row the server silently dropped is preserved; the clip the entry names stays gone")
        }
    }

    // MARK: Provenance of the version, the prune baseline, and the refresh

    /// A pull made with the store off showed this device no clip row, so the version it left is not one a declaring push may
    /// carry: that push would REPLACE (delete) the clip rows the server holds. The first push after the store turns on is
    /// versioned and undeclared; the refresh that follows shows the clip rows and makes the next push declared.
    func test_theVersionOfAnUndeclaredPull_neverBacksADeclaredPush() async throws {
        prepareDeclarationTest(switchOn: true, storeOn: false)
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1), declarationServerClip(momentC2, sortOrder: 2)], version: 5)
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1)])
        await playerManager.syncQueueWithServer()   // store off: an undeclared pull and push

        playerManager.ultraIsEnabled = { true }     // the store turns on, with no full sync in between
        audioManager.appendToQueue([makeQueueItem(id: "e2")])
        await playerManager.pushQueueToProServer()

        var pushes = await spy.pushes
        let first = try XCTUnwrap(pushes.last)
        XCTAssertNotNil(first.baseVersion, "versioned")
        XCTAssertNil(first.declaration, "but undeclared: the version came from a pull that saw no clip row")
        XCTAssertTrue(first.items.allSatisfy { $0.clip == nil }, "and it holds no clip row")
        let serverRows = await spy.serverRows
        XCTAssertEqual(serverRows.compactMap(\.clip?.id), [momentC2], "the server's clip row survived")
        var pulls = await spy.pulls
        XCTAssertEqual(pulls, [nil, .declared], "one declared pull afterwards (the refresh)")
        XCTAssertEqual(Set(audioManager.queue.map(\.id)), ["e1", momentC1, "e2", momentC2],
                       "the refresh brought the server's clip row back; the local one is still here")

        audioManager.appendToQueue([makeQueueItem(id: "e3")])
        await playerManager.pushQueueToProServer()   // the refresh showed the clip rows: now it declares
        pushes = await spy.pushes
        XCTAssertEqual(pushes.last?.declaration, .declared)
        XCTAssertEqual(Set(pushes.last?.items.compactMap(\.clip?.id) ?? []), [momentC1, momentC2])
        pulls = await spy.pulls
        XCTAssertEqual(pulls, [nil, .declared], "a declared push needs no refresh")
    }

    /// The version a relaunch finds in `UserDefaults` has an origin nobody remembers, so the first push after a launch is
    /// undeclared whatever build wrote the version.
    func test_aRelaunch_firstStandalonePush_isUndeclared() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1), declarationServerClip(momentC2, sortOrder: 2)], version: 5)
        await connect(spy)
        UserDefaults.standard.set(NSNumber(value: Int64(5)), forKey: "proQueueVersion")   // what the last launch left
        UserDefaults.standard.set(true, forKey: "hasCompletedInitialQueuePull")
        audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1)])

        await playerManager.pushQueueToProServer()

        let pushes = await spy.pushes
        let push = try XCTUnwrap(pushes.first)
        XCTAssertEqual(push.baseVersion, 5, "versioned")
        XCTAssertNil(push.declaration, "undeclared: the persisted version's origin is unknown")
        XCTAssertTrue(push.items.allSatisfy { $0.clip == nil })
        let serverRows = await spy.serverRows
        XCTAssertEqual(serverRows.compactMap(\.clip?.id), [momentC2], "the server's clip row survived")
    }

    /// A refresh that fails shows nothing, so nothing changes about what the version proves.
    func test_aFailedRefresh_leavesTheNextPushUndeclared() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1), declarationServerClip(momentC1, sortOrder: 2)],
            version: 5, conflicts: 3, failRefreshPull: true)
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1)])
        await playerManager.syncQueueWithServer()   // three 409s, then the undeclared push; the refresh pull throws

        audioManager.appendToQueue([makeQueueItem(id: "e2")])
        await playerManager.pushQueueToProServer()

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.count, 5)
        let last = try XCTUnwrap(pushes.last)
        XCTAssertNotNil(last.baseVersion)
        XCTAssertNil(last.declaration, "the version came from an undeclared push whose refresh failed")
        XCTAssertTrue(last.items.allSatisfy { $0.clip == nil })
        XCTAssertEqual(audioManager.queue.map(\.id), ["e1", momentC1, "e2"], "nothing was merged")
        let serverRows = await spy.serverRows
        XCTAssertEqual(serverRows.compactMap(\.clip?.id), [momentC1], "and the server's clip row is intact")
    }

    /// A push response writes the version, so it also writes what that version proves: a declared one shows everything, an
    /// undeclared one shows no clip row.
    func test_aPushResponse_decidesWhatTheVersionProves() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(rows: [declarationServerEpisode("e1", sortOrder: 1)], version: 5)
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1)])
        await playerManager.syncQueueWithServer()                       // declared pull, declared push
        audioManager.appendToQueue([makeQueueItem(id: "e2")])
        await playerManager.pushQueueToProServer()                      // declared: the sync's pull showed the clip rows

        playerManager.ultraIsEnabled = { false }
        audioManager.appendToQueue([makeQueueItem(id: "e3")])
        await playerManager.pushQueueToProServer()                      // store off: undeclared, and its response proves nothing

        playerManager.ultraIsEnabled = { true }
        audioManager.appendToQueue([makeQueueItem(id: "e4")])
        await playerManager.pushQueueToProServer()                      // store on again: undeclared, then the refresh
        audioManager.appendToQueue([makeQueueItem(id: "e5")])
        await playerManager.pushQueueToProServer()                      // the refresh proved it: declared

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.map(\.declaration), [.declared, .declared, nil, nil, .declared] as [QueueClipDeclaration?])
    }

    /// What one account's server held says nothing about the next one's, the version's provenance included.
    func test_switchingTheClient_forgetsWhatTheVersionProved() async throws {
        prepareDeclarationTest()
        let first = QueueDeclarationSpy(rows: [declarationServerEpisode("e1", sortOrder: 1)], version: 5)
        await connect(first)
        audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1)])
        await playerManager.syncQueueWithServer()                       // declared: the version proves clip rows

        let second = QueueDeclarationSpy(rows: [declarationServerEpisode("e1", sortOrder: 1)], version: 5)
        await connect(second)
        audioManager.appendToQueue([makeQueueItem(id: "e2")])
        await playerManager.pushQueueToProServer()

        let pushes = await second.pushes
        XCTAssertEqual(pushes.map(\.declaration), [nil] as [QueueClipDeclaration?], "the new account has shown this device nothing yet")
    }

    /// The refresh never adopts a version. If another device wrote between the push and the refresh pull, the pull's
    /// version is newer than the push response's and its episode rows never reach this queue; adopting it would let the next
    /// declared push pass the CAS and overwrite that write.
    func test_theRefresh_neverAdoptsAVersion_andMergesNothingUnderContention() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1), declarationServerClip(momentC2, sortOrder: 2)], version: 9,
            rowOnRefreshPull: declarationServerEpisode("e9", sortOrder: 3))
        await connect(spy)
        UserDefaults.standard.set(true, forKey: "hasCompletedInitialQueuePull")
        audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1)])

        await playerManager.pushQueueToProServer()   // versionless: undeclared; the response's version is 10, then e9 makes it 11

        let serverVersion = await spy.serverVersion
        XCTAssertEqual(serverVersion, 11, "precondition: the other device wrote before the refresh pull")
        XCTAssertEqual((UserDefaults.standard.object(forKey: "proQueueVersion") as? NSNumber)?.int64Value, 10,
                       "the version stays the push response's")
        XCTAssertEqual(audioManager.queue.map(\.id), ["e1", momentC1], "nothing from the contended pull was merged")

        audioManager.appendToQueue([makeQueueItem(id: "e2")])
        await playerManager.pushQueueToProServer()
        let pushes = await spy.pushes
        let next = try XCTUnwrap(pushes.last)
        XCTAssertEqual(next.baseVersion, 10, "so the next push is stale, and 409s into a full sync that merges the write")
        XCTAssertNil(next.declaration, "and undeclared")
    }

    private var serverGuidsKey: String { PlayerManager.proQueueSyncServerGuidsKey }

    private func baseline() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: serverGuidsKey) ?? [])
    }

    /// An attempt-3 sync overwrote the prune baseline with the undeclared response's keys (no clip ids), so a clip another
    /// device removed afterwards was never pruned here and the next declared push re-inserted it (a clip row has no tombstone).
    /// The refresh finds the clip on both sides, so it adds no row: the baseline must still learn the clip's key. An episode
    /// removed at the same time is pruned as before.
    func test_aClipRemovedElsewhere_afterTheAttempt3Refresh_isPrunedAtTheNextSync() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1), declarationServerEpisode("e2", sortOrder: 2),
                   declarationServerClip(momentC1, sortOrder: 3)],
            version: 5, conflicts: 3)
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1"), makeQueueItem(id: "e2"), declarationClipRow(momentC1)])
        await playerManager.syncQueueWithServer()
        XCTAssertEqual(baseline(), ["e1", "e2", momentC1], "the baseline knows the clip row the refresh saw on both sides")

        await spy.removeServerRow(momentC1)          // another device removes the clip and an episode
        await spy.removeServerRow("e2")
        await playerManager.syncQueueWithServer()    // declared pull and push

        let pushes = await spy.pushes
        let last = try XCTUnwrap(pushes.last)
        XCTAssertEqual(last.declaration, .declared)
        XCTAssertEqual(last.items.map { QueueRowKey.of($0) }, ["e1"], "neither removed row is pushed back")
        XCTAssertEqual(audioManager.queue.map(\.id), ["e1"], "both were pruned here")
    }

    /// The baseline only decides what to PRUNE: a carried clip key puts no row in any push or queue. A clip the user removed here
    /// and that the server no longer holds (so it is in the carried baseline, in neither queue) is never pushed back.
    func test_aCarriedClipKey_neverPutsARowInAPushOrTheQueue() async throws {
        prepareDeclarationTest()
        UserDefaults.standard.set(true, forKey: "proQueueSyncCompleted")
        UserDefaults.standard.set(["e1", momentC2], forKey: serverGuidsKey)
        let spy = QueueDeclarationSpy(rows: [declarationServerEpisode("e1", sortOrder: 1)], version: 5, conflicts: 3)
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1")])
        await playerManager.syncQueueWithServer()              // attempt 3: undeclared, the baseline carries momentC2
        XCTAssertTrue(baseline().contains(momentC2), "the carried key")
        audioManager.appendToQueue([makeQueueItem(id: "e2")])
        await playerManager.syncQueueWithServer()              // declared pull and push

        let pushes = await spy.pushes
        XCTAssertTrue(pushes.allSatisfy { !$0.items.contains { QueueRowKey.of($0) == momentC2 } }, "no push carries the key")
        XCTAssertFalse(audioManager.queue.contains { $0.id == momentC2 })
    }

    /// The baseline is the union of what the undeclared response acknowledged, the clip keys the previous baseline held, and the
    /// clip keys a successful refresh saw. It never shrinks to the refresh pull alone, and a failed refresh does not shrink it.
    func test_theBaseline_neverLosesAClipKey_whateverTheRefreshDoes() async throws {
        for refreshFails in [false, true] {
            prepareDeclarationTest()
            UserDefaults.standard.set(true, forKey: "proQueueSyncCompleted")
            UserDefaults.standard.set(["e1", momentC1, "ultra-moment:3f1c0a52-0000-4000-8000-0000000000c9"],
                                      forKey: serverGuidsKey)
            let spy = QueueDeclarationSpy(
                rows: [declarationServerEpisode("e1", sortOrder: 1), declarationServerClip(momentC1, sortOrder: 2)],
                version: 5, conflicts: 3, failRefreshPull: refreshFails)
            await connect(spy)
            audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1)])

            await playerManager.syncQueueWithServer()

            XCTAssertEqual(baseline(), ["e1", momentC1, "ultra-moment:3f1c0a52-0000-4000-8000-0000000000c9"],
                           "refresh fails: \(refreshFails)")
        }
    }

    /// The entry carries the url of the clip rows it dropped. A clip row of another episode is not its subject, whatever guid or
    /// title the entry also carries.
    func test_clipNotFound_namesClipRowsByUrlOnly_neverByGuidOrTitle() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1)], version: 5,
            shapeResponse: { stored in
                (stored.filter { $0.clip == nil },
                 [QueueDroppedItem(episodeUrl: "https://example.com/e1.mp3", title: "Episode e1", guid: "e2", reason: "clip_not_found")])
            })
        await connect(spy)
        // C3 is a clip of another episode (guid e2, another url) that happens to carry the entry's title.
        audioManager.replaceQueue([makeQueueItem(id: "e1"), declarationClipRow(momentC1),
                                   declarationClipRow(momentC2, of: "e2", episodeTitle: "Episode e1")])

        await playerManager.syncQueueWithServer()

        XCTAssertEqual(audioManager.queue.map(\.id), ["e1", momentC2],
                       "only the clip row of the entry's url is dropped; the other episode's clip row, silently dropped by the server, is preserved")
    }

    /// A clip row has no episode position to reconcile: a declared pull holding one with another position raises no conflict and
    /// resets nothing, under every strategy. An episode row keeps the behaviour it has always had.
    func test_aClipRowsPosition_isNeverReconciled_andAnEpisodeRowsStill() async throws {
        let cases: [(strategy: SyncStrategy, episodePosition: Int, conflictedEpisodes: [String])] = [
            (.serverWins, 500, []),
            (.deviceWins, 100, []),
            (.ask, 100, ["e1"]),
        ]
        for c in cases {
            prepareDeclarationTest()
            let defaults = try XCTUnwrap(UserDefaults(suiteName: "QueueDeclaration.\(UUID().uuidString)"))
            let settings = SettingsManager.withTestAccounts(defaults: defaults)
            settings.syncConflictStrategy = c.strategy
            playerManager.settingsManager = settings
            let spy = QueueDeclarationSpy(
                rows: [declarationServerEpisode("e1", sortOrder: 1, position: 500),
                       declarationServerClip(momentC1, sortOrder: 2, position: 500)],
                version: 5)
            await connect(spy)
            audioManager.replaceQueue([makeQueueItem(id: "e1", positionSeconds: 100),
                                       declarationClipRow(momentC1, position: 77)])

            let conflicts = await playerManager.syncQueueWithServer()

            let name = "\(c.strategy)"
            XCTAssertEqual(conflicts.map(\.episodeGuid), c.conflictedEpisodes, "only the episode row conflicts: \(name)")
            XCTAssertEqual(audioManager.queue.first { $0.id == momentC1 }?.positionSeconds, 77,
                           "the clip row's position is untouched: \(name)")
            XCTAssertEqual(audioManager.queue.first { $0.id == "e1" }?.positionSeconds, c.episodePosition,
                           "the episode row reconciles as it always has: \(name)")
        }
    }

    /// Reading the device's position from the library episode reaches episode rows only. A clip row of an
    /// episode the library holds at 777 keeps its own position, while that episode's own stale row takes 777.
    func test_aClipRowsPosition_isNotReadFromItsEpisode() async throws {
        prepareDeclarationTest()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "QueueDeclaration.\(UUID().uuidString)"))
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        settings.syncConflictStrategy = .ask
        playerManager.settingsManager = settings
        let container = try attachLibrary([("e1", 777, false)])
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1, position: 777),
                   declarationServerClip(momentC1, sortOrder: 2, position: 500)],
            version: 5)
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1", positionSeconds: 116), declarationClipRow(momentC1, position: 77)])

        let conflicts = await playerManager.syncQueueWithServer()

        XCTAssertTrue(conflicts.isEmpty, "the episode agrees with the server, and a clip row never conflicts")
        XCTAssertEqual(audioManager.queue.first { $0.id == momentC1 }?.positionSeconds, 77, "the clip row's position is untouched")
        XCTAssertEqual(audioManager.queue.first { $0.id == "e1" }?.positionSeconds, 777, "the episode row takes its episode's")
        withExtendedLifetime(container) {}
    }

    // MARK: - Carried rows: a server clip row this build cannot represent rides every declared push

    /// A clip id with no Ultra prefix this build knows: the row cannot become a local clip row.
    private let futureClipX = "ultra-future:9d1e0000-0000-4000-8000-0000000000a1"
    private let futureClipY = "ultra-future:9d1e0000-0000-4000-8000-0000000000a2"

    /// The server holds e1, the unrepresentable row X (a clip of e1) and e2, in that order; the device holds e1 and e2.
    private func connectToAServerHoldingX() async -> QueueDeclarationSpy {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1), declarationServerClip(futureClipX, sortOrder: 2),
                   declarationServerEpisode("e2", sortOrder: 3)], version: 5)
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1"), makeQueueItem(id: "e2")])
        return spy
    }

    func test_anUnrepresentableServerClipRow_isCarriedInTheNextDeclaredPush_atItsIndex() async throws {
        let spy = await connectToAServerHoldingX()

        await playerManager.syncQueueWithServer()

        let pushes = await spy.pushes
        let push = try XCTUnwrap(pushes.first)
        XCTAssertEqual(push.declaration, .declared)
        XCTAssertEqual(push.items.map { QueueRowKey.of($0) }, ["e1", futureClipX, "e2"], "X rides the push at its server index")
        XCTAssertEqual(push.items.map(\.sortOrder), [1, 2, 3], "and the order numbers run on across it")
        let carried = try XCTUnwrap(push.items.first { $0.clip != nil })
        XCTAssertEqual(carried.clip, QueueSyncClip(id: futureClipX), "as its clip id alone: the server re-resolves the rest")
        XCTAssertEqual(carried.episodeUrl, "https://example.com/e1.mp3")
        XCTAssertEqual(carried.podcastUrl, declarationFeed)
        XCTAssertEqual(carried.title, "Episode e1")
        let serverRows = await spy.serverRows
        XCTAssertTrue(serverRows.contains { $0.clip?.id == futureClipX }, "so the server still holds it")
        XCTAssertEqual(audioManager.queue.map(\.id), ["e1", "e2"], "and this device shows nothing of it")
    }

    func test_aCarriedRow_clampsToTheEnd_whenTheQueueShrinksBeforeTheNextPush() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1), declarationServerEpisode("e2", sortOrder: 2),
                   declarationServerEpisode("e3", sortOrder: 3), declarationServerClip(futureClipX, sortOrder: 4)], version: 5)
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1"), makeQueueItem(id: "e2"), makeQueueItem(id: "e3")])
        await playerManager.syncQueueWithServer()

        audioManager.replaceQueue([makeQueueItem(id: "e1")])   // the user clears the rest
        await playerManager.pushQueueToProServer()

        let pushes = await spy.pushes
        let last = try XCTUnwrap(pushes.last)
        XCTAssertEqual(last.declaration, .declared)
        XCTAssertEqual(last.items.map { QueueRowKey.of($0) }, ["e1", futureClipX], "index 3 of a one-row queue is the end")
        XCTAssertEqual(last.items.map(\.sortOrder), [1, 2])
    }

    func test_aCarriedRow_neverAppearsInTheQueue_orAnySerializedSurface() async throws {
        let persistence = try AudioPersistenceFixture()
        defer { try? persistence.cleanUp() }
        audioManager = try await persistence.makeManager()
        playerManager = PlayerManager(audioManager: audioManager)
        let spy = await connectToAServerHoldingX()

        await playerManager.syncQueueWithServer()
        let pushes = await spy.pushes
        XCTAssertTrue(pushes.first?.items.contains { $0.clip?.id == futureClipX } == true, "the control: X is carried")

        // The queue, its persistence, the badges and the storage limit.
        XCTAssertEqual(audioManager.queue.map(\.id), ["e1", "e2"])
        XCTAssertEqual(playerManager.queue.count, 2)
        let receipt = try await audioManager.flushQueuePersistence()
        let saved = try Data(contentsOf: persistence.fileURL)
        let snapshot = try JSONDecoder().decode(QueueSnapshot.self, from: saved)
        XCTAssertEqual(snapshot.revision, receipt.revision)
        XCTAssertEqual(snapshot.queue.map(\.id), ["e1", "e2"])
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains(futureClipX), "durable queue snapshot")
        let mirror = try XCTUnwrap(persistence.defaults.data(forKey: "savedQueue"))
        XCTAssertFalse(String(decoding: mirror, as: UTF8.self).contains(futureClipX), "compatibility mirror")
        XCTAssertEqual(playerManager.queuedEpisodeGuids, ["e1", "e2"])
        XCTAssertEqual(playerManager.downloadProtectedEpisodeGuids, ["e1", "e2"])
        // The watch, the widgets, CarPlay (it reads `audioManager.queue` row by row) and Siri (the same).
        let service = WatchService.shared
        let previous = service.audioManager
        service.audioManager = audioManager
        defer { service.audioManager = previous }
        XCTAssertEqual(service.buildQueuePayload().compactMap { $0["id"] as? String }, ["e1", "e2"], "the watch payload")
        XCTAssertEqual(PlayerManager.widgetUpNextItems(audioManager.queue).compactMap(\.episodeId), ["e1", "e2"], "the widget lines")
        XCTAssertFalse(audioManager.queue.contains { $0.isClipRow })
    }

    func test_anUndeclaredPush_neverSendsCarriedRows() async throws {
        let spy = await connectToAServerHoldingX()
        await playerManager.syncQueueWithServer()                      // declared: X is carried

        playerManager.ultraIsEnabled = { false }                       // the store turns off
        audioManager.appendToQueue([makeQueueItem(id: "e3")])
        await playerManager.pushQueueToProServer()

        var pushes = await spy.pushes
        let undeclared = try XCTUnwrap(pushes.last)
        XCTAssertNil(undeclared.declaration)
        XCTAssertFalse(undeclared.items.contains { $0.clip != nil }, "an undeclared push sends no clip row, carried or not")
        var serverRows = await spy.serverRows
        XCTAssertTrue(serverRows.contains { $0.clip?.id == futureClipX }, "the server keeps the rows a non-declaring push cannot see")

        // The last attempt of a contended sync is undeclared too.
        prepareDeclarationTest()
        let contended = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1), declarationServerClip(futureClipX, sortOrder: 2)],
            version: 5, conflicts: 3)
        await connect(contended)
        audioManager.replaceQueue([makeQueueItem(id: "e1")])
        await playerManager.syncQueueWithServer()
        pushes = await contended.pushes
        XCTAssertEqual(pushes.map(\.declaration), [.declared, .declared, .declared, nil] as [QueueClipDeclaration?])
        XCTAssertEqual(pushes.map { $0.items.contains { $0.clip?.id == futureClipX } }, [true, true, true, false])
        serverRows = await contended.serverRows
        XCTAssertTrue(serverRows.contains { $0.clip?.id == futureClipX })
    }

    func test_resettingTheVersionProof_clearsCarriedRows() async throws {
        // setSyncClient
        let first = await connectToAServerHoldingX()
        await playerManager.syncQueueWithServer()
        XCTAssertEqual(playerManager.testableCarriedClipRows.map(\.clipId), [futureClipX], "the control: carried")
        let second = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1), declarationServerClip(futureClipX, sortOrder: 2)], version: 5)
        await connect(second)
        XCTAssertEqual(playerManager.testableCarriedClipRows, [], "a new client has shown this device nothing")
        audioManager.appendToQueue([makeQueueItem(id: "e9")])
        await playerManager.pushQueueToProServer()
        let afterSwitch = await second.pushes
        XCTAssertTrue(afterSwitch.allSatisfy { $0.declaration == nil && !$0.items.contains { $0.clip != nil } },
                      "and nothing carried is pushed to it")
        _ = first

        // forgetProQueuePeriod (an expired Pro period)
        _ = await connectToAServerHoldingX()
        await playerManager.syncQueueWithServer()
        XCTAssertEqual(playerManager.testableCarriedClipRows.count, 1, "the control: carried again")
        playerManager.settingsManager = makeSettingsManager(strategy: .serverWins)
        playerManager.recordQueueEntitlement(isPro: false)
        XCTAssertEqual(playerManager.testableCarriedClipRows, [])
    }

    /// Ultra ending drops the local clip rows (`dropClipRowsLocally`), and the version they were proven under must go with
    /// them. Ultra can come back in the same process with no `setSyncClient` (a spurious 402, then `/auth/session` says Ultra):
    /// the next push must then go out undeclared, so the server keeps the clip rows this queue no longer holds, until a new
    /// proving pull. A declared push at the old version would pass the CAS and delete them.
    func test_droppingClipRowsLocally_unprovesTheVersion_soTheNextDebouncedPushIsUndeclared() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1), declarationServerClip(momentC1, sortOrder: 2),
                   declarationServerClip(futureClipX, sortOrder: 3)], version: 5)
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1")])
        playerManager.queuePushDebounce = .zero
        await playerManager.syncQueueWithServer()
        XCTAssertEqual(audioManager.queue.map(\.id), ["e1", momentC1], "the control: the declared pull brought the clip row")
        XCTAssertEqual(playerManager.testableCarriedClipRows.map(\.clipId), [futureClipX], "the control: proven, X carried")

        playerManager.dropClipRowsLocally()                            // Ultra ended
        XCTAssertEqual(playerManager.testableCarriedClipRows, [], "the carried set goes with the proof")
        // Ultra is back (the store reads enabled again), with no new client and no pull.
        audioManager.appendToQueue([makeQueueItem(id: "e3")])
        playerManager.pushQueueToProServerDebounced()
        await playerManager.queuePushTask?.value

        let pushes = await spy.pushes
        let last = try XCTUnwrap(pushes.last)
        XCTAssertNil(last.declaration, "a push after the drop declared clip rows it no longer holds")
        XCTAssertFalse(last.items.contains { $0.clip != nil })
        let serverRows = await spy.serverRows
        XCTAssertEqual(serverRows.compactMap(\.clip?.id).sorted(), [momentC1, futureClipX].sorted(),
                       "the server keeps its clip rows")
    }

    /// The 200 of a declared `POST /queue/sync` shows the server's clip rows at the version it carries, so it proves
    /// that version and replaces the carried set from its own rows, exactly as a proving pull does, in the sync's push (Step 3)
    /// and in the standalone push. The row Y below reaches this device only in a response, never in a pull. An undeclared push's
    /// response shows no clip row and never proves anything.
    func test_aDeclaredPushResponse_provesItsVersion_andReplacesTheCarriedSet_anUndeclaredOneNever() async throws {
        // The sync's own push.
        let spy = await connectToAServerHoldingX()
        await spy.addToNextDeclaredResponse(declarationServerClip(futureClipY, sortOrder: 4))
        await playerManager.syncQueueWithServer()
        XCTAssertEqual(playerManager.testableCarriedClipRows.map(\.clipId), [futureClipX, futureClipY],
                       "the sync's declared push response is what the version now proves")

        // The standalone push.
        await spy.removeServerRow(futureClipX)                         // the next push is stale for X ...
        await playerManager.syncQueueWithServer()                      // ... so pull again: X gone, Y carried
        XCTAssertEqual(playerManager.testableCarriedClipRows.map(\.clipId), [futureClipY], "the control")
        let z = "ultra-future:9d1e0000-0000-4000-8000-0000000000a3"
        await spy.addToNextDeclaredResponse(declarationServerClip(z, sortOrder: 9))
        audioManager.appendToQueue([makeQueueItem(id: "e3")])
        await playerManager.pushQueueToProServer()
        var pushes = await spy.pushes
        XCTAssertEqual(pushes.last?.declaration, .declared, "the control: a declared standalone push")
        XCTAssertEqual(playerManager.testableCarriedClipRows.map(\.clipId), [futureClipY, z],
                       "the standalone push's declared response is what the version now proves")
        audioManager.appendToQueue([makeQueueItem(id: "e4")])
        await playerManager.pushQueueToProServer()
        pushes = await spy.pushes
        XCTAssertEqual(pushes.last?.declaration, .declared, "the version the response proved backs the next declared push")
        XCTAssertEqual(pushes.last?.items.compactMap(\.clip?.id), [futureClipY, z], "and Z, seen only in a response, rides it")

        // An undeclared push's response proves nothing.
        playerManager.ultraIsEnabled = { false }
        audioManager.appendToQueue([makeQueueItem(id: "e5")])
        await playerManager.pushQueueToProServer()
        pushes = await spy.pushes
        XCTAssertNil(pushes.last?.declaration, "the control: undeclared")
        XCTAssertEqual(playerManager.testableCarriedClipRows, [], "an undeclared push's response proved the version")
        playerManager.ultraIsEnabled = { true }
        audioManager.appendToQueue([makeQueueItem(id: "e6")])
        await playerManager.pushQueueToProServer()
        pushes = await spy.pushes
        XCTAssertNil(pushes.last?.declaration, "a push after an undeclared response declared without a proving pull")
    }

    func test_aNewProvingPull_replacesTheCarriedSet() async throws {
        let spy = await connectToAServerHoldingX()
        await playerManager.syncQueueWithServer()
        XCTAssertEqual(playerManager.testableCarriedClipRows.map(\.clipId), [futureClipX])
        XCTAssertEqual(playerManager.testableCarriedClipRows.map(\.index), [1])

        // Another device removes X and adds Y at the end.
        await spy.removeServerRow(futureClipX)
        await spy.appendServerRow(declarationServerClip(futureClipY, sortOrder: 3))
        await playerManager.syncQueueWithServer()

        XCTAssertEqual(playerManager.testableCarriedClipRows.map(\.clipId), [futureClipY], "only this pull's rows")
        XCTAssertEqual(playerManager.testableCarriedClipRows.map(\.index), [2])
        let pushes = await spy.pushes
        let last = try XCTUnwrap(pushes.last)
        XCTAssertEqual(last.items.compactMap(\.clip?.id), [futureClipY], "X is not pushed back; Y rides")

        // A pull that proves nothing (store off) leaves nothing carried.
        playerManager.ultraIsEnabled = { false }
        await playerManager.syncQueueWithServer()
        XCTAssertEqual(playerManager.testableCarriedClipRows, [])
    }

    // MARK: - A declared push's answer

    /// The server stores each sort_order exactly as sent. A carried row's pulled value must never survive into the body.
    func test_aCarriedRow_getsADenseSortOrder_afterALocalRemoval() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("e1", sortOrder: 1), declarationServerEpisode("e2", sortOrder: 2),
                   declarationServerClip(futureClipX, sortOrder: 3)], version: 5)
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1"), makeQueueItem(id: "e2")])
        await playerManager.syncQueueWithServer()
        XCTAssertEqual(playerManager.testableCarriedClipRows.map(\.clipId), [futureClipX], "the control: X carried")

        audioManager.replaceQueue([makeQueueItem(id: "e2")])           // the user removes the first episode
        await playerManager.pushQueueToProServer()

        let pushes = await spy.pushes
        let last = try XCTUnwrap(pushes.last)
        XCTAssertEqual(last.declaration, .declared)
        XCTAssertEqual(last.items.map { QueueRowKey.of($0) }, ["e2", futureClipX], "X sits right after the remaining episode")
        XCTAssertEqual(last.items.map(\.sortOrder), [1, 2], "dense 1...n, no pulled value, no duplicate")
    }

    /// A 200 with no `queue` (the write committed, the read-back failed) showed this device no clip row, so it proves nothing:
    /// the next push must not declare, or the server deletes every clip row it omits, with no tombstone.
    func test_aDeclaredPushAnswer_withNoQueue_resetsTheProof_inTheSyncPath() async throws {
        let spy = await connectToAServerHoldingX()
        await spy.omitQueueInNextDeclaredResponseOnce()

        await playerManager.syncQueueWithServer()

        var pushes = await spy.pushes
        XCTAssertEqual(pushes.first?.declaration, .declared, "the control: the answered push was declared")
        XCTAssertEqual(playerManager.testableCarriedClipRows, [], "the proof reset clears the carried set")
        audioManager.appendToQueue([makeQueueItem(id: "e3")])
        await playerManager.pushQueueToProServer()
        pushes = await spy.pushes
        let next = try XCTUnwrap(pushes.last)
        XCTAssertNil(next.declaration, "a push after an unproving answer declared clip rows")
        XCTAssertFalse(next.items.contains { $0.clip != nil })
        let serverRows = await spy.serverRows
        XCTAssertTrue(serverRows.contains { $0.clip?.id == futureClipX }, "the server keeps the clip row")
    }

    func test_aDeclaredPushAnswer_withNoQueue_resetsTheProof_inTheStandalonePush() async throws {
        let spy = await connectToAServerHoldingX()
        await playerManager.syncQueueWithServer()
        XCTAssertEqual(playerManager.testableCarriedClipRows.map(\.clipId), [futureClipX], "the control: proven")
        await spy.omitQueueInNextDeclaredResponseOnce()
        audioManager.appendToQueue([makeQueueItem(id: "e3")])

        await playerManager.pushQueueToProServer()

        var pushes = await spy.pushes
        XCTAssertEqual(pushes.last?.declaration, .declared, "the control: the answered push was declared")
        XCTAssertEqual(playerManager.testableCarriedClipRows, [])
        audioManager.appendToQueue([makeQueueItem(id: "e4")])
        await playerManager.pushQueueToProServer()
        pushes = await spy.pushes
        XCTAssertNil(pushes.last?.declaration, "a push after an unproving answer declared clip rows")
        XCTAssertFalse(pushes.last?.items.contains { $0.clip != nil } ?? true)
    }

    /// A queue-less 200 (the write committed, the read-back failed) adopts the pushed rows as the best local answer, never `[]`.
    func test_aDeclaredPushAnswer_withNoQueue_keepsTheLocalUpNext() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("A", sortOrder: 1), declarationServerEpisode("B", sortOrder: 2),
                   declarationServerEpisode("C", sortOrder: 3)], version: 5)
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "A"), makeQueueItem(id: "B"), makeQueueItem(id: "C")])
        await spy.omitQueueInNextDeclaredResponseOnce()

        await playerManager.syncQueueWithServer()

        let pushes = await spy.pushes
        XCTAssertFalse(pushes.isEmpty, "the control: a push was answered")
        XCTAssertEqual(audioManager.queue.map(\.id), ["A", "B", "C"], "a queue-less answer emptied Up Next")
    }

    /// A 200 with no `queue` key is unknown, never "everything was dropped" (server read-back failed;
    /// body `{message, count, version}`). The silent-drop check reads the pushed rows as the answer, so a row pushed for the
    /// first time is not judged dropped and Up Next is unchanged.
    func test_aDeclaredPushAnswer_withNoQueue_judgesNothingSilentlyDropped() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(rows: [declarationServerEpisode("A", sortOrder: 1)], version: 5)
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "A"), makeQueueItem(id: "N")])
        await spy.omitQueueInNextDeclaredResponseOnce()

        await playerManager.syncQueueWithServer()

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.last?.items.compactMap(\.episodeGuid), ["A", "N"], "precondition: N was pushed for the first time")
        XCTAssertEqual(playerManager.lastSilentlyDroppedRowCount, 0, "a queue-less answer is not an empty one")
        XCTAssertEqual(audioManager.queue.map(\.id), ["A", "N"], "Up Next is unchanged")
    }

    /// The pushed clip row carries `clip: {id}` only, so a queue-less ADOPT must keep the local row's clip, not the id-only stand-in.
    func test_aDeclaredPushAnswer_withNoQueue_keepsTheLocalClipOfAClipRow() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(
            rows: [declarationServerEpisode("A", sortOrder: 1), declarationServerEpisode("B", sortOrder: 3)], version: 5)
        await connect(spy)
        let clipRow = declarationClipRow(momentC1, of: "e1")
        let before = try XCTUnwrap(clipRow.queueClip)
        audioManager.replaceQueue([makeQueueItem(id: "A"), clipRow, makeQueueItem(id: "B")])
        await spy.omitQueueInNextDeclaredResponseOnce()

        await playerManager.syncQueueWithServer()

        XCTAssertEqual(audioManager.queue.map { QueueRowKey.of($0) }, ["A", momentC1, "B"], "Up Next changed")
        XCTAssertEqual(audioManager.queue.first { $0.id == momentC1 }?.queueClip, before, "the clip became the id-only stand-in")
    }

    /// `queue: []` still empties Up Next: it is a real answer.
    func test_aDeclaredPushAnswer_withAnEmptyQueue_stillAdoptsTheEmptyQueue() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(rows: [declarationServerEpisode("A", sortOrder: 1), declarationServerEpisode("B", sortOrder: 2)],
                                      version: 5, shapeResponse: { _ in (items: [], dropped: []) })
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "A"), makeQueueItem(id: "B")])
        await playerManager.syncQueueWithServer()
        XCTAssertFalse(audioManager.queue.contains { $0.id == "B" }, "an empty queue array is adopted as today")
    }

    /// `queue: []` is a real answer: it proves the version with nothing carried.
    func test_aDeclaredPushAnswer_withAnEmptyQueue_stillProves() async throws {
        prepareDeclarationTest()
        let spy = QueueDeclarationSpy(rows: [declarationServerEpisode("e1", sortOrder: 1)], version: 5,
                                      shapeResponse: { _ in (items: [], dropped: []) })
        await connect(spy)
        audioManager.replaceQueue([makeQueueItem(id: "e1")])
        await playerManager.syncQueueWithServer()
        audioManager.appendToQueue([makeQueueItem(id: "e3")])
        await playerManager.pushQueueToProServer()
        let pushes = await spy.pushes
        XCTAssertEqual(pushes.last?.declaration, .declared, "an empty queue array proved the version")
    }

    /// The wire distinction behind the tests above.
    func test_proQueueResponse_tellsAnAbsentQueueFromAnEmptyOne() throws {
        let decode = { (json: String) throws -> ProQueueResponse in
            try JSONDecoder().decode(ProQueueResponse.self, from: Data(json.utf8))
        }
        XCTAssertFalse(try decode(#"{"message":"synced","count":2,"version":7}"#).queueShown)
        XCTAssertTrue(try decode(#"{"queue":[],"version":7}"#).queueShown)
    }

    // MARK: - Helper

    private func makeSettingsManager(strategy: SyncStrategy) -> SettingsManager {
        let sm = SettingsManager.withTestAccounts()
        sm.syncConflictStrategy = strategy
        return sm
    }
}

// MARK: - Model Decoding Tests

final class ProQueueItemDecodingTests: XCTestCase {

    /// Server sends `artUrl` — model should decode it as `artworkUrl`.
    func test_proQueueItem_decodesArtUrl() throws {
        let json = """
        {
            "podcast_url": "https://example.com/feed.xml",
            "episode_url": "https://example.com/ep.mp3",
            "episode_guid": "guid-1",
            "sort_order": 0,
            "art_url": "https://example.com/art.jpg",
            "title": "Episode"
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let item = try decoder.decode(ProQueueItem.self, from: json)
        XCTAssertEqual(item.artworkUrl, "https://example.com/art.jpg",
                       "artUrl from server should decode to artworkUrl")
    }

    /// Server sends `duration` (integer) — model should decode it as `durationSec`.
    func test_proQueueItem_decodesDuration() throws {
        let json = """
        {
            "podcast_url": "https://example.com/feed.xml",
            "episode_url": "https://example.com/ep.mp3",
            "sort_order": 0,
            "duration": 3600
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let item = try decoder.decode(ProQueueItem.self, from: json)
        XCTAssertEqual(item.durationSec, 3600,
                       "duration from server should decode to durationSec")
    }

    /// The existing snake_case keys should still work.
    func test_proQueueItem_decodesStandardSnakeCase() throws {
        let json = """
        {
            "podcast_url": "https://example.com/feed.xml",
            "episode_url": "https://example.com/ep.mp3",
            "episode_guid": "guid-1",
            "sort_order": 0,
            "artwork_url": "https://example.com/art.jpg",
            "duration_sec": 1800,
            "position_sec": 42.5
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let item = try decoder.decode(ProQueueItem.self, from: json)
        XCTAssertEqual(item.artworkUrl, "https://example.com/art.jpg")
        XCTAssertEqual(item.durationSec, 1800)
        XCTAssertEqual(item.positionSec, 42.5)
    }

    // MARK: - ProPlaybackAction Completed Field (iPad Sync Fix)

    /// The server's `/playback/recent` response includes a `completed` field
    /// that the client must decode. Without it, completed episodes are not
    /// stripped from the queue.
    func test_recentPlayback_decodesCompletedField() throws {
        // Simulate the server response from GET /api/yourpods/playback/recent
        let json = """
        {
            "podcast_url": "https://example.com/feed.xml",
            "episode_url": "https://example.com/ep-done.mp3",
            "episode_guid": "ep-done",
            "position_sec": 3903,
            "duration_sec": 3903,
            "updated_at": "2026-05-11T10:00:00Z",
            "completed": true
        }
        """.data(using: .utf8)!

        struct ProPlaybackAction: Codable {
            let podcastUrl: String
            let episodeUrl: String
            let episodeGuid: String?
            let positionSec: Double
            let durationSec: Double?
            let updatedAt: String?
            let completed: Bool?
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let action = try decoder.decode(ProPlaybackAction.self, from: json)

        XCTAssertEqual(action.completed, true,
                       "ProPlaybackAction must decode the 'completed' field from server response")
        XCTAssertEqual(action.episodeGuid, "ep-done")
        XCTAssertEqual(action.positionSec, 3903)
    }
}

// MARK: - Spy SyncClient

/// A spy sync client that tracks call order and supports configurable
/// server queue (GET response) and sync response (POST response).
actor QueueFlowSpy: SyncClient {
    private var _supportsQueueSync: Bool = true
    var supportsQueueSync: Bool { _supportsQueueSync }
    var supportsSettingsSync: Bool { false }

    var syncQueueCalled = false
    var getQueueCalled = false
    var syncedQueueItems: [QueueSyncItem] = []
    var callOrder: [String] = []

    private var serverQueue: [QueueSyncItem] = []
    private var syncResponse: [QueueSyncItem]?

    func setSupportsQueue(_ value: Bool) { _supportsQueueSync = value }
    func setServerQueue(_ items: [QueueSyncItem]) { serverQueue = items }
    func setSyncResponse(_ items: [QueueSyncItem]) { syncResponse = items }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        syncQueueCalled = true
        syncedQueueItems = items
        callOrder.append("syncQueue")
        // Return configured response, or echo back what was sent
        return QueueSyncResult(items: syncResponse ?? items, droppedItems: [])
    }

    func getQueue() async throws -> [QueueSyncItem] {
        getQueueCalled = true
        callOrder.append("getQueue")
        return serverQueue
    }

    // Queue deletion tracking
    var lastDeletedQueueEpisodeUrl: String?

    func deleteQueueItem(episodeUrl: String) async throws {
        callOrder.append("deleteQueueItem")
        lastDeletedQueueEpisodeUrl = episodeUrl
    }

    // MARK: - Unused protocol stubs
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

// MARK: - Queue version / CAS spy

/// A SyncClient spy that models the server's optimistic-concurrency contract:
/// `getQueueWithVersion()` returns a version token; `syncQueue(items:baseVersion:)`
/// can throw `.conflict` once (simulating a concurrent write that bumped the
/// version + added an item), then accept the retry. Records base versions + call
/// counts so the retry behavior can be asserted.
actor QueueCASSpy: SyncClient {
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }

    private var serverItems: [QueueSyncItem]
    private var serverVersion: Int64
    private var pendingConflict: Bool
    private let concurrentAddOnConflict: QueueSyncItem?

    private(set) var getWithVersionCallCount = 0
    private(set) var syncCallCount = 0
    private(set) var receivedBaseVersions: [Int64?] = []

    init(serverItems: [QueueSyncItem] = [], serverVersion: Int64 = 1,
         pendingConflict: Bool = false, concurrentAddOnConflict: QueueSyncItem? = nil) {
        self.serverItems = serverItems
        self.serverVersion = serverVersion
        self.pendingConflict = pendingConflict
        self.concurrentAddOnConflict = concurrentAddOnConflict
    }

    func getQueueWithVersion() async throws -> QueueSyncPullResult {
        getWithVersionCallCount += 1
        return QueueSyncPullResult(items: serverItems, version: serverVersion)
    }

    func getQueue() async throws -> [QueueSyncItem] { serverItems }

    func syncQueue(items: [QueueSyncItem], baseVersion: Int64?) async throws -> QueueSyncResult {
        syncCallCount += 1
        receivedBaseVersions.append(baseVersion)
        if pendingConflict {
            pendingConflict = false
            // Simulate a concurrent server-side write: bump the version and add an
            // item, so the client's re-pull sees fresh state to merge.
            serverVersion += 1
            if let add = concurrentAddOnConflict,
               !serverItems.contains(where: { $0.episodeUrl == add.episodeUrl }) {
                serverItems.append(add)
            }
            throw YourPodsProError.conflict
        }
        serverVersion += 1
        serverItems = items
        return QueueSyncResult(items: items, droppedItems: [], version: serverVersion)
    }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        try await syncQueue(items: items, baseVersion: nil)
    }

    // MARK: - Unused protocol stubs
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

// MARK: - Clip declaration: a server that models the declared and the undeclared push

/// A Pro-shaped queue server for the declaration tests.
///
/// It overrides the two NEW `SyncClient` requirements, so a call that reaches it through the default (the declaration dropped)
/// shows as a missing declaration. It models `ReplaceQueueCAS`: a declared push replaces every row, an undeclared one keeps the
/// clip rows the server holds and shows them to no one, and a pull shows clip rows only to a declared one. The first
/// `conflicts` pushes answer 409 and bump the version, as a concurrent write would.
actor QueueDeclarationSpy: SyncClient {
    struct Push {
        let items: [QueueSyncItem]
        let baseVersion: Int64?
        let declaration: QueueClipDeclaration?
    }

    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }

    private(set) var serverRows: [QueueSyncItem]
    private(set) var serverVersion: Int64
    private(set) var pushes: [Push] = []
    private(set) var pulls: [QueueClipDeclaration?] = []
    private var conflictsRemaining: Int
    private let shapeResponse: (@Sendable ([QueueSyncItem]) -> (items: [QueueSyncItem], dropped: [QueueDroppedItem]))?
    private let failRefreshPull: Bool
    private var rowOnRefreshPull: QueueSyncItem?
    private var lastAcceptedPushWasUndeclared = false
    private var rowInNextDeclaredResponse: QueueSyncItem?
    private var omitQueueInNextDeclaredResponse = false
    private var onPush: (@MainActor () -> Void)?
    private var failNextPush = false

    /// - Parameters:
    ///   - shapeResponse: what the server answers to a declared push, given the rows it was sent: the rows it stores and
    ///     keeps, and the entries it reports dropped. Nil echoes the push.
    ///   - failRefreshPull: a declared pull that follows an undeclared push throws (the network drops the refresh).
    ///   - rowOnRefreshPull: another device writes this row, bumping the version, just before the first declared pull that
    ///     follows an undeclared push.
    init(rows: [QueueSyncItem] = [], version: Int64 = 1, conflicts: Int = 0, failRefreshPull: Bool = false,
         rowOnRefreshPull: QueueSyncItem? = nil,
         shapeResponse: (@Sendable ([QueueSyncItem]) -> (items: [QueueSyncItem], dropped: [QueueDroppedItem]))? = nil) {
        serverRows = rows
        serverVersion = version
        conflictsRemaining = conflicts
        self.failRefreshPull = failRefreshPull
        self.rowOnRefreshPull = rowOnRefreshPull
        self.shapeResponse = shapeResponse
    }

    /// Runs on the main actor on every push, while it is in flight: after the push is recorded, before it is answered or 409'd.
    /// Not one-shot: replace it with an empty hook to disarm it.
    func setOnPush(_ hook: @escaping @MainActor () -> Void) { onPush = hook }

    /// The next push (declared or not) throws a network error, after it is recorded and the hook has run. The server stores nothing.
    func failNextPushOnce() { failNextPush = true }

    /// Another device removes a row (by `QueueRowKey`): the version moves, as any write moves it.
    func removeServerRow(_ key: String) {
        serverRows.removeAll { QueueRowKey.of($0) == key }
        serverVersion += 1
    }

    /// Another device's row, stored by the server between this device's next declared push and its answer: the response shows
    /// it, the pull before did not.
    func addToNextDeclaredResponse(_ row: QueueSyncItem) {
        rowInNextDeclaredResponse = row
    }

    /// The next declared push commits, then its read-back fails: a 200 with a version and no `queue` key.
    func omitQueueInNextDeclaredResponseOnce() {
        omitQueueInNextDeclaredResponse = true
    }

    /// Another device adds a row at the end: the version moves.
    func appendServerRow(_ row: QueueSyncItem) {
        serverRows.append(row)
        serverVersion += 1
    }

    func getQueueWithVersion(declaration: QueueClipDeclaration?) async throws -> QueueSyncPullResult {
        pulls.append(declaration)
        if declaration != nil, lastAcceptedPushWasUndeclared {
            if failRefreshPull { throw URLError(.notConnectedToInternet) }
            if let row = rowOnRefreshPull {
                serverRows.append(row)
                serverVersion += 1
                rowOnRefreshPull = nil
            }
        }
        return QueueSyncPullResult(items: declaration == nil ? serverRows.filter { $0.clip == nil } : serverRows,
                                   version: serverVersion)
    }

    func syncQueue(items: [QueueSyncItem], baseVersion: Int64?, declaration: QueueClipDeclaration?) async throws -> QueueSyncResult {
        pushes.append(Push(items: items, baseVersion: baseVersion, declaration: declaration))
        await onPush?()
        if failNextPush {
            failNextPush = false
            throw URLError(.notConnectedToInternet)
        }
        if conflictsRemaining > 0 {
            conflictsRemaining -= 1
            serverVersion += 1
            throw YourPodsProError.conflict
        }
        serverVersion += 1
        lastAcceptedPushWasUndeclared = declaration == nil
        let answer = shapeResponse?(items) ?? (items: items, dropped: [])
        if declaration == nil {
            serverRows = answer.items + serverRows.filter { $0.clip != nil }
            return QueueSyncResult(items: answer.items.filter { $0.clip == nil }, droppedItems: answer.dropped, version: serverVersion)
        }
        var stored = answer.items
        if let extra = rowInNextDeclaredResponse {
            stored.append(extra)
            rowInNextDeclaredResponse = nil
        }
        serverRows = stored
        if omitQueueInNextDeclaredResponse {
            omitQueueInNextDeclaredResponse = false
            return QueueSyncResult(items: [], droppedItems: [], version: serverVersion, queueShown: false)
        }
        return QueueSyncResult(items: stored, droppedItems: answer.dropped, version: serverVersion)
    }

    // The older shapes of the same two calls reach the declared ones with no declaration.
    func getQueueWithVersion() async throws -> QueueSyncPullResult { try await getQueueWithVersion(declaration: nil) }
    func getQueue() async throws -> [QueueSyncItem] { try await getQueueWithVersion(declaration: nil).items }
    func syncQueue(items: [QueueSyncItem], baseVersion: Int64?) async throws -> QueueSyncResult {
        try await syncQueue(items: items, baseVersion: baseVersion, declaration: nil)
    }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        try await syncQueue(items: items, baseVersion: nil, declaration: nil)
    }

    // MARK: - Unused protocol stubs
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

// MARK: - A versionless queue push is an unconditional DELETE-then-INSERT

/// `ReplaceQueueCAS` treats `baseVersion: nil` as an unconditional destructive
/// replace. That is only safe once this device has actually pulled the
/// server's current queue — before then (clean install, new device, a
/// lapsed-Pro reinstall racing the initial full sync) `pushQueueToProServer()`
/// must refuse to push, not fall back to "push anyway, versionless".
///
/// `QueueCASSpy` (defined above) always answers a successful pull, so it
/// cannot expose the never-pulled push on its own — a spy whose pull always succeeds would make
/// "never pulled" unreachable. The tests here drive `pushQueueToProServer`
/// BEFORE any pull at all (the actual defect), and the tier-gated case adds a
/// second spy whose pull always 402s.
@MainActor
final class QueueVersionlessPushGuardTests: XCTestCase {

    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    override func setUp() async throws {
        try await super.setUp()
        for key in [
            "savedQueue", "savedCurrentItem", "savedCurrentPosition",
            "proQueueVersion", "hasCompletedInitialQueuePull", "proQueueReadGated",
            PlayerManager.proQueueStateAccountKey,
        ] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.settingsManager = SettingsManager.withTestAccounts()
    }

    override func tearDown() async throws {
        for key in ["proQueueVersion", "hasCompletedInitialQueuePull", "proQueueReadGated"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        playerManager = nil
        audioManager = nil
        try await super.tearDown()
    }

    private func makeQueueItem(id: String = "ep-1") -> QueueItem {
        QueueItem(
            id: id, title: "Episode", podcastTitle: "Podcast",
            audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 0,
            podcastUrl: "https://example.com/feed.xml", pubDate: nil
        )
    }

    /// The core defect, stated as an absence: a device that has never completed
    /// a successful queue PULL must not push AT ALL — not versionless, not any
    /// other shape. The old code sent `baseVersion: lastKnownQueueVersion`
    /// (`nil` here) unconditionally, which `ReplaceQueueCAS` executes as
    /// DELETE-then-INSERT against whatever the server holds.
    func test_pushQueueToProServer_sendsNothing_beforeAnySuccessfulPull() async {
        let spy = QueueCASSpy(serverItems: [], serverVersion: 5)
        playerManager.setSyncClient(spy, deviceId: "test-device")
        audioManager.replaceQueue([makeQueueItem()])

        await playerManager.pushQueueToProServer()

        let syncCount = await spy.syncCallCount
        XCTAssertEqual(syncCount, 0,
                       "a device that has never pulled must not push at all — a versionless push is destructive")
    }

    /// Once a pull has succeeded, the push is allowed and must carry a real,
    /// CAS-protected baseVersion — proving the guard isn't just "never push".
    func test_pushQueueToProServer_pushesWithARealBaseVersion_afterASuccessfulPull() async {
        let spy = QueueCASSpy(serverItems: [], serverVersion: 5)
        playerManager.setSyncClient(spy, deviceId: "test-device")
        _ = await playerManager.syncQueueWithServer()   // completes a successful pull

        audioManager.replaceQueue([makeQueueItem()])
        await playerManager.pushQueueToProServer()

        let baseVersions = await spy.receivedBaseVersions
        XCTAssertFalse(baseVersions.isEmpty, "the push must have gone out once a pull has succeeded")
        XCTAssertNotNil(baseVersions.last ?? nil,
                        "a push after a successful pull must carry a real baseVersion, never nil")
    }

    /// A successful pull must unlock the push even when the pulled version
    /// itself is not nil-worthy to begin with — pins that `pushQueueToProServer`
    /// trusts "has completed a pull", not merely "lastKnownQueueVersion != nil".
    func test_pushQueueToProServer_isAllowed_afterASuccessfulPull() async {
        let spy = QueueCASSpy(serverItems: [], serverVersion: 0)
        playerManager.setSyncClient(spy, deviceId: "test-device")
        _ = await playerManager.syncQueueWithServer()

        // `syncQueueWithServer` is pull-merge-PUSH, so it has already pushed once by here.
        // The claim under test is that the explicit push is *unlocked*, which is a delta,
        // not a total — asserting the total made this test depend on how many times an
        // unrelated code path happened to push.
        let afterPull = await spy.syncCallCount

        audioManager.replaceQueue([makeQueueItem()])
        await playerManager.pushQueueToProServer()

        let syncCount = await spy.syncCallCount
        XCTAssertEqual(syncCount, afterPull + 1, "a successful pull must unlock the push")
    }

    /// The secondary guard: a 402 on the queue PULL must be recorded
    /// (`proQueueReadGated`, mirroring `SettingsManager.proSettingsReadGated`),
    /// and `pushQueueToProServer` must refuse to push while it is set.
    func test_pushQueueToProServer_sendsNothing_whileQueueReadIsGated() async {
        let spy = SubscriptionRequiredQueueSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        _ = await playerManager.syncQueueWithServer()   // 402s on the pull

        XCTAssertTrue(playerManager.settingsManager?.proQueueReadGated ?? false,
                     "a 402 on the queue pull must be recorded")

        audioManager.replaceQueue([makeQueueItem()])
        await playerManager.pushQueueToProServer()

        let syncCount = await spy.syncCallCount
        XCTAssertEqual(syncCount, 0, "a gated (non-Pro/lapsed) account must not push the queue at all")
    }
}

/// A queue client whose PULL always 402s — the tier-gated path the queue push's secondary
/// guard exists for. Unlike `QueueCASSpy`, this can never report a successful
/// pull, so it is the double that can actually expose the gated-push defect.
private actor SubscriptionRequiredQueueSpy: SyncClient {
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }

    private(set) var syncCallCount = 0

    func getQueueWithVersion() async throws -> QueueSyncPullResult {
        throw YourPodsProError.subscriptionRequired(nil)
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func syncQueue(items: [QueueSyncItem], baseVersion: Int64?) async throws -> QueueSyncResult {
        syncCallCount += 1
        return QueueSyncResult(items: items, droppedItems: [], version: 1)
    }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        try await syncQueue(items: items, baseVersion: nil)
    }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

// MARK: - Queue sync is Pro-only — a free account never writes the server queue

/// A free account must never call POST /queue/sync,
/// POST /queue/add or DELETE /queue. The server's RequireProWrite still accepts all
/// three, so the rule lives entirely on the client. Two signals mean "not Pro":
/// the server's verdict from /auth/session (`recordQueueEntitlement(isPro: false)`)
/// and a 402 on the last queue PULL (`proQueueReadGated`). Before this, only
/// the full-sync push checked either — the per-item DELETE sites checked neither.
@MainActor
final class FreeTierQueueWriteGateTests: XCTestCase {

    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    private static let stateKeys = [
        "savedQueue", "savedCurrentItem", "savedCurrentPosition",
        "proQueueVersion", "hasCompletedInitialQueuePull", "proQueueReadGated",
        "proQueueServerVerdict", "proSettingsReadGated", SettingsManager.proTierAccountKey,
        PlayerManager.proQueueSyncServerGuidsKey, PlayerManager.proQueueStateAccountKey,
    ]

    override func setUp() async throws {
        try await super.setUp()
        try await resetDevice()
    }

    /// A fresh device with no queue-sync history — also run between table rows.
    private func resetDevice() async throws {
        Self.stateKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.settingsManager = SettingsManager.withTestAccounts()
    }

    override func tearDown() async throws {
        Self.stateKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        playerManager = nil
        audioManager = nil
        try await super.tearDown()
    }

    private func makeQueueItem(id: String) -> QueueItem {
        QueueItem(
            id: id, title: "Episode \(id)", podcastTitle: "Podcast",
            audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 0,
            podcastUrl: "https://example.com/feed.xml", pubDate: nil
        )
    }

    /// The tier states a device can be in. `verdict` is the server's /auth/session
    /// answer (nil = not heard yet this account); `gated` is the queue-read 402 flag.
    private struct TierState {
        let name: String
        let verdict: Bool?
        let gated: Bool
        let mayWrite: Bool
    }

    private let tierStates: [TierState] = [
        TierState(name: "server says free", verdict: false, gated: false, mayWrite: false),
        TierState(name: "queue read 402'd, verdict unknown", verdict: nil, gated: true, mayWrite: false),
        TierState(name: "server says Pro", verdict: true, gated: false, mayWrite: true),
        TierState(name: "verdict unknown, never gated", verdict: nil, gated: false, mayWrite: true),
    ]

    private func apply(_ state: TierState) {
        if let verdict = state.verdict { playerManager.recordQueueEntitlement(isPro: verdict) }
        playerManager.settingsManager?.proQueueReadGated = state.gated
    }

    // MARK: - DELETE /queue

    /// Swipe-to-remove sends DELETE /queue only when the account may write the queue.
    func test_removeFromQueue_sendsDelete_onlyWhenTheAccountMayWriteTheQueue() async throws {
        for state in tierStates {
            try await resetDevice()
            let spy = QueueWriteRecorderSpy()
            playerManager.setSyncClient(spy, deviceId: "test-device")
            apply(state)
            let item = makeQueueItem(id: "ep-remove")
            audioManager.replaceQueue([item])

            let deleted = XCTestExpectation(description: "DELETE /queue (\(state.name))")
            deleted.isInverted = !state.mayWrite
            await spy.setDeleteFulfillment(deleted)

            playerManager.removeFromQueue(item)
            await fulfillment(of: [deleted], timeout: state.mayWrite ? 2 : 0.5)

            let deletes = await spy.deletedEpisodeUrls
            XCTAssertEqual(deletes.isEmpty, !state.mayWrite,
                           "\(state.name): DELETE /queue sent = \(deletes)")
        }
    }

    /// Clear All sends one DELETE per item — none of them for a free account.
    func test_clearAllQueue_sendsDeletes_onlyWhenTheAccountMayWriteTheQueue() async throws {
        for state in tierStates {
            try await resetDevice()
            let spy = QueueWriteRecorderSpy()
            playerManager.setSyncClient(spy, deviceId: "test-device")
            apply(state)
            audioManager.replaceQueue([makeQueueItem(id: "ep-a"), makeQueueItem(id: "ep-b")])

            let deleted = XCTestExpectation(description: "DELETE /queue (\(state.name))")
            deleted.isInverted = !state.mayWrite
            await spy.setDeleteFulfillment(deleted)

            playerManager.clearAllQueue()
            await fulfillment(of: [deleted], timeout: state.mayWrite ? 2 : 0.5)

            let deletes = await spy.deletedEpisodeUrls
            XCTAssertEqual(deletes.isEmpty, !state.mayWrite,
                           "\(state.name): DELETE /queue sent = \(deletes)")
        }
    }

    // MARK: - POST /queue/sync

    /// A device that pulled successfully while Pro, then learned the account is free,
    /// must stop uploading — the pull-based guard alone would still let it push.
    func test_pushQueueToProServer_sendsNothing_afterTheServerSaysFree() async {
        let spy = QueueWriteRecorderSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        _ = await playerManager.syncQueueWithServer()   // a successful pull, while Pro
        let afterPull = await spy.syncCallCount

        playerManager.recordQueueEntitlement(isPro: false)
        audioManager.replaceQueue([makeQueueItem(id: "ep-free")])
        await playerManager.pushQueueToProServer()

        let syncCount = await spy.syncCallCount
        XCTAssertEqual(syncCount, afterPull, "a free account must never POST /queue/sync")
    }

    /// A 402 on the pull is the other "not Pro" signal, and it must also forget the
    /// last Pro period, so a later regain starts from a pull — never a stale push.
    func test_a402Pull_forgetsThePreviousProPeriod() async {
        let spy = QueueWriteRecorderSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        _ = await playerManager.syncQueueWithServer()   // successful pull while Pro

        await spy.setPullGated(true)
        _ = await playerManager.syncQueueWithServer()   // lapsed: 402
        await spy.setPullGated(false)
        playerManager.settingsManager?.proQueueReadGated = false   // e.g. a Pro verdict arrives
        let beforePush = await spy.syncCallCount

        audioManager.replaceQueue([makeQueueItem(id: "ep-stale")])
        await playerManager.pushQueueToProServer()

        let syncCount = await spy.syncCallCount
        XCTAssertEqual(syncCount, beforePush,
                       "after a lapse, the first write must follow a fresh pull, not reuse the old Pro period's version")
    }

    // MARK: - Becoming Pro

    /// Free → Pro starts like a first-time Pro sign-in: the gate lifts, but nothing is
    /// uploaded until a fresh pull has shown this device the server's queue.
    func test_becomingPro_startsLikeAFirstTimeProSignIn() async {
        let spy = QueueWriteRecorderSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        _ = await playerManager.syncQueueWithServer()   // an earlier Pro period
        playerManager.recordQueueEntitlement(isPro: false)
        playerManager.settingsManager?.proQueueReadGated = true

        playerManager.recordQueueEntitlement(isPro: true)

        XCTAssertFalse(playerManager.settingsManager?.proQueueReadGated ?? true,
                       "a Pro verdict must lift the queue-read 402 gate")
        let beforePush = await spy.syncCallCount
        audioManager.replaceQueue([makeQueueItem(id: "ep-new-pro")])
        await playerManager.pushQueueToProServer()
        let afterPush = await spy.syncCallCount
        XCTAssertEqual(afterPush, beforePush, "no upload before the first pull of the new Pro period")

        let pullsBefore = await spy.getWithVersionCallCount
        _ = await playerManager.syncQueueWithServer()
        let pullsAfter = await spy.getWithVersionCallCount
        let afterSync = await spy.syncCallCount
        XCTAssertEqual(pullsAfter, pullsBefore + 1, "the full sync must pull first")
        XCTAssertEqual(afterSync, afterPush + 1, "then upload the merged queue")
    }

    // MARK: - One account, one gate

    /// The queue shares the gate that settings, groups and notes use: a 402 on the
    /// settings read is the same "not Pro" as a 402 on the queue read, so it stops queue
    /// uploads too, even on a device whose last queue pull succeeded.
    func test_aSettingsRead402_alsoStopsQueueUploads() async {
        let spy = QueueWriteRecorderSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        _ = await playerManager.syncQueueWithServer()   // a successful pull, while Pro
        let afterPull = await spy.syncCallCount

        playerManager.settingsManager?.proSettingsReadGated = true   // then the settings read answered 402
        audioManager.replaceQueue([makeQueueItem(id: "ep-free")])
        await playerManager.pushQueueToProServer()

        let syncCount = await spy.syncCallCount
        XCTAssertEqual(syncCount, afterPull, "one account, one gate: a settings-read 402 stops POST /queue/sync too")
    }

    /// /auth/session's Pro verdict reaches every surface through `recordQueueEntitlement`,
    /// so it lifts the settings read's 402 as well as the queue read's.
    func test_aProVerdictFromAuthSession_liftsEvery402Memory() {
        playerManager.settingsManager?.proSettingsReadGated = true
        playerManager.settingsManager?.proQueueReadGated = true

        playerManager.recordQueueEntitlement(isPro: true)

        XCTAssertFalse(playerManager.settingsManager?.proSettingsReadGated ?? true,
                       "a Pro verdict must lift the settings read's 402")
        XCTAssertFalse(playerManager.settingsManager?.proSyncWritesBlocked ?? true)
    }

    /// Signing out forgets the account's tier: the next account starts with no verdict and
    /// no 402 memory, so it is never blocked by what the previous one was told.
    func test_signingOut_forgetsTheVerdict_andEvery402Memory() {
        playerManager.setSyncClient(QueueWriteRecorderSpy(), deviceId: "test-device")
        playerManager.recordQueueEntitlement(isPro: false)
        playerManager.settingsManager?.proSettingsReadGated = true
        playerManager.settingsManager?.proQueueReadGated = true

        playerManager.setSyncClient(nil, deviceId: "test-device")

        XCTAssertNil(playerManager.settingsManager?.proServerVerdict)
        XCTAssertFalse(playerManager.settingsManager?.proSyncWritesBlocked ?? true,
                       "the next account must not inherit this one's 402s")
    }
}

// MARK: - The tier verdict belongs to one account

/// The verdict and both 402 memories describe ONE account. `ProfileSelectionView.activateProfile`
/// switches straight from one signed-in profile to another — `settings.activeProfileId = …`
/// then `podcastManager.setSyncClient(…)`, never through `nil` — so a free account's `false`
/// must not stay live under the next account, where it would skip that account's queue writes
/// until a sync corrected it. The same account keeps its verdict across a relaunch and across
/// its own profiles: it is persisted precisely so a free account does not write the
/// queue between launch and its first sync.
///
/// Driven through the two seams `activateProfile` calls, on an isolated `UserDefaults` suite.
@MainActor
final class ProTierVerdictAccountScopeTests: XCTestCase {

    private var suiteName: String!
    private var settings: SettingsManager!
    private var container: ModelContainer!
    private var podcastManager: PodcastManager!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    private let free = ServerProfile(id: "scope-free", name: "Free", baseUrl: "https://sync.yourpods.app",
                                     username: "free@example.com", deviceId: "d", profileType: .yourpodsPro,
                                     proProfileName: "yourpodssync")
    private let freeSecondProfile = ServerProfile(id: "scope-free-2", name: "Free, forked", baseUrl: "https://sync.yourpods.app",
                                                  username: "Free@Example.com", deviceId: "d", profileType: .yourpodsPro,
                                                  proProfileName: "forked")
    private let pro = ServerProfile(id: "scope-pro", name: "Pro", baseUrl: "https://sync.yourpods.app",
                                    username: "pro@example.com", deviceId: "d", profileType: .yourpodsPro,
                                    proProfileName: "yourpodssync")

    override func setUp() async throws {
        try await super.setUp()
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        suiteName = "ProTierVerdictAccountScopeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(try! JSONEncoder().encode([free, freeSecondProfile, pro]), forKey: "serverProfiles")
        settings = SettingsManager.withTestAccounts(defaults: defaults)
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        podcastManager = PodcastManager(modelContext: container.mainContext)
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.settingsManager = settings
        podcastManager.settingsManager = settings
        podcastManager.playerManager = playerManager
    }

    override func tearDown() async throws {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        playerManager = nil
        audioManager = nil
        podcastManager = nil
        container = nil
        settings = nil
        try await super.tearDown()
    }

    /// `activateProfile`'s two steps for a signed-in profile.
    private func activate(_ profile: ServerProfile, client: QueueWriteRecorderSpy = QueueWriteRecorderSpy()) {
        settings.activeProfileId = profile.id
        podcastManager.setSyncClient(client, deviceId: profile.deviceId)
    }

    /// The free account, told it is free, with both 402 memories set.
    private func activateTheFreeAccountAndLearnItIsFree() {
        activate(free)
        playerManager.recordQueueEntitlement(isPro: false)
        settings.proSettingsReadGated = true
        settings.proQueueReadGated = true
        XCTAssertTrue(playerManager.queueWritesBlocked, "precondition: the free account is blocked")
    }

    private func queueItem(_ id: String) -> QueueItem {
        QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Podcast",
                  audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
                  durationSeconds: 3600, positionSeconds: 0,
                  podcastUrl: "https://example.com/feed.xml", pubDate: nil)
    }

    // MARK: - Another account

    /// Switching to another account's profile: the free account's verdict and 402s do not
    /// apply, and that account's queue removal goes out at once.
    func test_switchingToAnotherAccount_leavesTheFreeVerdictBehind_andItsQueueWritesGoOut() async {
        activateTheFreeAccountAndLearnItIsFree()

        let proClient = QueueWriteRecorderSpy()
        activate(pro, client: proClient)

        XCTAssertNil(settings.proServerVerdict, "the Pro account has not been told anything yet")
        XCTAssertFalse(settings.proSettingsReadGated, "the free account's settings 402 is not the Pro account's")
        XCTAssertFalse(settings.proQueueReadGated, "the free account's queue 402 is not the Pro account's")
        XCTAssertFalse(playerManager.queueWritesBlocked)

        let item = queueItem("ep-pro")
        audioManager.replaceQueue([item])
        let deleted = XCTestExpectation(description: "DELETE /queue from the Pro account")
        await proClient.setDeleteFulfillment(deleted)
        playerManager.removeFromQueue(item)
        await fulfillment(of: [deleted], timeout: 2)
    }

    /// Switching back finds nothing of the Pro account's either — and a verdict the Pro
    /// account records does not leak into the free one.
    func test_aVerdictRecordedForOneAccount_neverBlocksAnother() {
        activate(pro)
        playerManager.recordQueueEntitlement(isPro: false)   // say the Pro account lapsed
        XCTAssertTrue(playerManager.queueWritesBlocked, "precondition")

        activate(free)

        XCTAssertFalse(playerManager.queueWritesBlocked)
        XCTAssertNil(settings.proServerVerdict)
    }

    // MARK: - The same account

    /// A re-set of the same profile (a relaunch, a re-auth) keeps the verdict, and so does a
    /// fresh `SettingsManager` reading the persisted state — the reason for persisting it.
    func test_reSettingTheSameProfile_keepsItsVerdict_acrossARelaunch() {
        activateTheFreeAccountAndLearnItIsFree()

        activate(free)
        XCTAssertTrue(playerManager.queueWritesBlocked, "re-setting the same profile must keep the verdict")

        let relaunched = SettingsManager.withTestAccounts(defaults: UserDefaults(suiteName: suiteName)!)
        XCTAssertEqual(relaunched.proServerVerdict, false, "a relaunch reads the persisted verdict")
        XCTAssertTrue(relaunched.proSyncWritesBlocked, "and is blocked before its first sync")
    }

    /// The tier is the ACCOUNT's: another profile of the same account (a forked settings
    /// profile, the email in different case) shares it.
    func test_anotherProfileOfTheSameAccount_sharesItsVerdict() {
        activateTheFreeAccountAndLearnItIsFree()

        activate(freeSecondProfile)

        XCTAssertTrue(playerManager.queueWritesBlocked)
        XCTAssertEqual(settings.proServerVerdict, false)
    }

    // MARK: - Sign-in

    /// Sign-in applies /auth/session BEFORE the new profile is active (`SyncSetupConnector.signIn`).
    /// The verdict is filed under the account signed into: it does not block the
    /// profile still active, and it is live the moment the new profile is activated.
    func test_aSignInVerdict_belongsToTheAccountSignedInto() {
        activate(pro)
        XCTAssertFalse(playerManager.queueWritesBlocked, "precondition")

        playerManager.recordQueueEntitlement(isPro: false, account: "free@example.com")
        XCTAssertFalse(playerManager.queueWritesBlocked, "the Pro account is not the one just signed into")

        activate(free)
        XCTAssertTrue(playerManager.queueWritesBlocked, "the signed-in free account is blocked from the start")
    }
}

/// Records every queue write the client makes. The pull succeeds unless `pullGated`.
private actor QueueWriteRecorderSpy: SyncClient {
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }

    private var pullGated = false
    private var version: Int64 = 1
    private(set) var getWithVersionCallCount = 0
    private(set) var syncCallCount = 0
    private(set) var deletedEpisodeUrls: [String] = []
    private var deleteExpectation: XCTestExpectation?

    func setPullGated(_ gated: Bool) { pullGated = gated }
    func setDeleteFulfillment(_ exp: XCTestExpectation) { deleteExpectation = exp }

    func getQueueWithVersion() async throws -> QueueSyncPullResult {
        getWithVersionCallCount += 1
        if pullGated { throw YourPodsProError.subscriptionRequired(nil) }
        return QueueSyncPullResult(items: [], version: version)
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func syncQueue(items: [QueueSyncItem], baseVersion: Int64?) async throws -> QueueSyncResult {
        syncCallCount += 1
        version += 1
        return QueueSyncResult(items: items, droppedItems: [], version: version)
    }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        try await syncQueue(items: items, baseVersion: nil)
    }
    func deleteQueueItem(episodeUrl: String) async throws {
        deletedEpisodeUrls.append(episodeUrl)
        deleteExpectation?.fulfill()
        deleteExpectation = nil
    }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

/// Gates either PULL, PUSH or an HTTP failure and ignores request cancellation.
private actor LateQueueGuardClient: SyncClient {
    enum Stage: CaseIterable { case pull, push, subscriptionRequired, conflict, standalone }
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }
    private var stage: Stage?
    private var gate: CheckedContinuation<Void, Never>?
    private var version: Int64 = 30
    private var freshItems: [QueueSyncItem] = []
    private var holdsPlayback = false
    func holdFreshRestore(items: [QueueSyncItem]) { freshItems = items; holdsPlayback = true }
    func getCurrentPlayback() async throws -> ProPlaybackState? {
        if holdsPlayback { await park() }
        return nil
    }
    private(set) var pullCount = 0
    var isHeld: Bool { gate != nil }
    func hold(_ value: Stage) { stage = value }
    func release() { gate?.resume(); gate = nil }
    private func park() async { await withCheckedContinuation { gate = $0 } }
    func getQueue() async throws -> [QueueSyncItem] { try await getQueueWithVersion().items }
    func getQueueWithVersion() async throws -> QueueSyncPullResult {
        pullCount += 1
        if !freshItems.isEmpty { return QueueSyncPullResult(items: freshItems, version: version) }
        if stage == .pull || stage == .subscriptionRequired {
            await park()
            if stage == .subscriptionRequired { throw YourPodsProError.subscriptionRequired(nil) }
            return QueueSyncPullResult(items: [], version: 77)
        }
        return QueueSyncPullResult(items: [], version: version)
    }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        try await syncQueue(items: items, baseVersion: nil)
    }
    func syncQueue(items: [QueueSyncItem], baseVersion: Int64?) async throws -> QueueSyncResult {
        if stage == .push || stage == .conflict || stage == .standalone {
            await park()
            if stage == .conflict { throw YourPodsProError.conflict }
            return QueueSyncResult(items: items, droppedItems: [], version: 77)
        }
        version += 1
        return QueueSyncResult(items: items, droppedItems: [], version: version)
    }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

// MARK: - Learned Pro queue state is scoped to the account

/// The queue version and the first-pull flag a device learns from one account's queue are that account's. A direct
/// switch to another account (Manage Profiles calls `setSyncClient` straight away) never pushes before the new account's
/// first pull or with the old account's version. What the switch does to the local Up Next (the prune) is not yet
/// decided, and keeps its earlier behaviour.
@MainActor
final class QueueSyncStateAccountScopeTests: XCTestCase {

    private var suiteName: String!
    private var settings: SettingsManager!
    private var container: ModelContainer!
    private var podcastManager: PodcastManager!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    private static let queueStateKeys = ["proQueueVersion", "hasCompletedInitialQueuePull", "proQueueSyncCompleted",
                                         PlayerManager.proQueueSyncServerGuidsKey, PlayerManager.proQueueStateAccountKey]

    private let accountA = ServerProfile(id: "queue-scope-a", name: "A", baseUrl: "https://sync.yourpods.app",
                                         username: "a@example.com", deviceId: "d", profileType: .yourpodsPro,
                                         proProfileName: "yourpodssync")
    private let accountB = ServerProfile(id: "queue-scope-b", name: "B", baseUrl: "https://sync.yourpods.app",
                                         username: "b@example.com", deviceId: "d", profileType: .yourpodsPro,
                                         proProfileName: "yourpodssync")
    private let gpodderProfile = ServerProfile(id: "queue-scope-g", name: "G", baseUrl: "https://nc.example.test",
                                               username: "g", deviceId: "d", profileType: .gpodder)

    override func setUp() async throws {
        try await super.setUp()
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] + Self.queueStateKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
        suiteName = "QueueSyncStateAccountScopeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(try! JSONEncoder().encode([accountA, accountB, gpodderProfile]), forKey: "serverProfiles")
        settings = SettingsManager.withTestAccounts(defaults: defaults)
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        podcastManager = PodcastManager(modelContext: container.mainContext)
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.settingsManager = settings
        podcastManager.settingsManager = settings
        podcastManager.playerManager = playerManager
    }

    override func tearDown() async throws {
        playerManager.cancelInFlightPlaybackSync()
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] + Self.queueStateKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
        playerManager = nil
        audioManager = nil
        podcastManager = nil
        container = nil
        settings = nil
        try await super.tearDown()
    }

    /// `activateProfile`'s two steps for a signed-in profile.
    private func activate(_ profile: ServerProfile, client: any SyncClient) {
        settings.activeProfileId = profile.id
        podcastManager.setSyncClient(client, deviceId: profile.deviceId)
    }

    private func row(_ id: String) -> QueueSyncItem {
        QueueSyncItem(podcastUrl: "https://example.com/feed.xml", episodeUrl: "https://example.com/\(id).mp3",
                      episodeGuid: id, sortOrder: 1, positionSec: 0, title: "Episode \(id)", podcastTitle: "Podcast")
    }

    private func queueItem(_ id: String) -> QueueItem {
        QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Podcast",
                  audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
                  durationSeconds: 3600, positionSeconds: 0,
                  podcastUrl: "https://example.com/feed.xml", pubDate: nil)
    }

    func test_directSwitchToAnotherAccount_sendsNoQueuePushBeforeThatAccountsFirstPull() async {
        let spyA = QueueCASSpy(serverItems: [row("a1")], serverVersion: 5)
        activate(accountA, client: spyA)
        audioManager.replaceQueue([queueItem("a1")])
        _ = await playerManager.syncQueueWithServer()
        let spyB = QueueCASSpy(serverItems: [], serverVersion: 6)
        activate(accountB, client: spyB)
        audioManager.appendToQueue([queueItem("b-local")])

        await playerManager.pushQueueToProServer()

        let pushes = await spyB.syncCallCount
        XCTAssertEqual(pushes, 0, "B was never pulled, and A's version is not B's baseVersion")
    }

    /// What a direct switch does to the local Up Next is not yet decided. Until it is, B's first full
    /// sync prunes against the snapshot A left, exactly as before account scoping: a row A's server held and B's lacks is
    /// dropped. Only the version half is fixed: no push carries A's version as B's `baseVersion`.
    func test_directSwitch_keepsThePreviousAccountsPruneSnapshot_untilM59_butNeverItsVersion() async {
        activate(accountA, client: QueueCASSpy(serverItems: [row("a1")], serverVersion: 5))
        audioManager.replaceQueue([queueItem("a1")])
        _ = await playerManager.syncQueueWithServer()
        let spyB = QueueCASSpy(serverItems: [], serverVersion: 1)
        activate(accountB, client: spyB)

        _ = await playerManager.syncQueueWithServer()

        XCTAssertEqual(audioManager.queue.map(\.id), [],
                       "26.10 keeps the earlier prune on a direct switch (still undecided): A's row is dropped against A's snapshot")
        let bases = await spyB.receivedBaseVersions
        XCTAssertFalse(bases.contains(5), "A's queue version is never B's baseVersion")
    }

    func test_control_aProfileOnAnotherService_inBetween_keepsTheAccountsQueueState() async {
        let spyA = QueueCASSpy(serverItems: [row("a1")], serverVersion: 5)
        activate(accountA, client: spyA)
        audioManager.replaceQueue([queueItem("a1")])
        _ = await playerManager.syncQueueWithServer()
        let other = SpySyncClientForQueueSync()          // stands in for a gPodder profile: no queue sync runs under it
        await other.setSupportsQueue(false)
        activate(gpodderProfile, client: other)
        activate(accountA, client: spyA)
        let before = await spyA.syncCallCount
        audioManager.appendToQueue([queueItem("a2")])

        await playerManager.pushQueueToProServer()

        let after = await spyA.syncCallCount
        XCTAssertEqual(after, before + 1, "Pro A → another service → Pro A keeps A's learned queue state")
    }
}

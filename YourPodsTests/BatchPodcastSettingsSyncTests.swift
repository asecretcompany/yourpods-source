import XCTest
import SwiftData
@testable import YourPods

/// TDD tests for the batch per-podcast settings push fix.
///
/// The regression: ProSyncOrchestrator pushed one HTTP request per podcast
/// with overrides (up to 57 requests in rapid succession), triggering 429
/// rate-limit errors from the backend. The fix batches all per-podcast
/// settings into a single PATCH request.
///
/// Tests verify:
/// 1. Pro sync uses batch push (not per-item loop)
/// 2. Batch includes all dirty items
/// 3. Empty dirty list skips batch call
/// 4. Batch push ordering relative to pull
/// 5. gPodder/Vault isolation (negative assertions)
/// 6. Rate-limit error type (429 handling)
@MainActor
final class BatchPodcastSettingsSyncTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private let testProfileId = "test-profile-batch"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager

        // Set up a Pro profile for sync
        let proProfile = ServerProfile(
            id: testProfileId,
            name: "Pro Batch Test",
            baseUrl: "https://api.yourpods.app",
            username: "test",
            deviceId: "test-device",
            profileType: .yourpodsPro,
            proProfileName: "testpro"
        )
        let profiles = try! JSONEncoder().encode([proProfile])
        UserDefaults.standard.set(profiles, forKey: "serverProfiles")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        // A device that has synced this account's per-podcast settings before, so each test's sync is push-then-pull. A first
        // sync for the account pulls first (the server's rule); `PodcastSettingsDeltaCursorTests` covers that.
        UserDefaults.standard.set(SettingsManager.testAccountKey("test"), forKey: "proPodcastSettingsBaseAccount_testpro")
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
            "lastPodcastSettingsSyncTimestamp_testpro",
            "proPodcastSettingsBase_testpro",
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Batch Push: Pro sync uses batch

    /// Pro sync MUST call pushPodcastSettingsBatch (not individual pushPodcastSetting)
    /// when there are dirty per-podcast settings to push.
    func test_proSync_usesBatchPushForPerPodcastSettings() async {
        let spy = PerPodcastSyncSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Add 3 podcasts with local overrides (dirty settings)
        for i in 1...3 {
            let podcast = Podcast(url: "https://example.com/feed\(i).xml", title: "Podcast \(i)")
            var settings = PodcastSettings()
            settings.skipIntroSeconds = i * 30
            podcast.settings = settings
            context.insert(podcast)
        }
        try? context.save()
        manager.loadSubscriptions()

        let orchestrator = ProSyncOrchestrator(client: spy)
        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        // The batch method must be called, NOT individual pushPodcastSetting
        let batchCalled = await spy.pushBatchCalled
        XCTAssertTrue(batchCalled, "Pro orchestrator must use batch push for per-podcast settings")
    }

    /// Batch push must include ALL dirty podcast settings in a single call.
    func test_batchPush_includesAllDirtyItems() async {
        let spy = PerPodcastSyncSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Add 5 podcasts with overrides
        let urls = (1...5).map { "https://example.com/feed\($0).xml" }
        for (i, url) in urls.enumerated() {
            let podcast = Podcast(url: url, title: "Podcast \(i + 1)")
            var settings = PodcastSettings()
            settings.skipIntroSeconds = (i + 1) * 10
            podcast.settings = settings
            context.insert(podcast)
        }
        try? context.save()
        manager.loadSubscriptions()

        let orchestrator = ProSyncOrchestrator(client: spy)
        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let batchItems = await spy.pushBatchItems
        XCTAssertEqual(batchItems.count, 5,
                       "Batch push must include all 5 dirty podcast settings in a single call")

        // Verify each podcast's URL is in the batch
        let batchUrls = Set(batchItems.map(\.podcastUrl))
        for url in urls {
            XCTAssertTrue(batchUrls.contains(url),
                          "Batch must include settings for \(url)")
        }
    }

    /// When no podcasts have overrides, the batch push should not be called.
    func test_batchPush_skippedWhenNoDirtySettings() async {
        let spy = PerPodcastSyncSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Add podcasts with NO overrides (default settings)
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Clean Podcast")
        context.insert(podcast)
        try? context.save()
        manager.loadSubscriptions()

        let orchestrator = ProSyncOrchestrator(client: spy)
        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let batchCalled = await spy.pushBatchCalled
        XCTAssertFalse(batchCalled,
                       "Batch push must NOT be called when there are no dirty settings")
    }

    /// Batch push must happen BEFORE pull (push-then-pull ordering preserved).
    func test_batchPush_orderedBeforePull() async {
        let spy = PerPodcastSyncSpy()
        await spy.setServerPodcastSettings([
            ProPodcastSetting(
                podcastUrl: "https://example.com/feed1.xml",
                payload: ["autopilot": .string("off")],
                settings: nil,
                updatedAt: "2026-05-05T20:00:00Z"
            )
        ])
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let podcast = Podcast(url: "https://example.com/feed1.xml", title: "Podcast 1")
        var settings = PodcastSettings()
        settings.skipIntroSeconds = 30
        podcast.settings = settings
        context.insert(podcast)
        try? context.save()
        manager.loadSubscriptions()

        let orchestrator = ProSyncOrchestrator(client: spy)
        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let callOrder = await spy.callOrder
        guard let batchIdx = callOrder.firstIndex(of: .pushPodcastSettingsBatch),
              let pullIdx = callOrder.firstIndex(of: .pullPodcastSettings) else {
            XCTFail("Both pushPodcastSettingsBatch and pullPodcastSettings must be called")
            return
        }
        XCTAssertLessThan(batchIdx, pullIdx,
                          "Batch push must happen BEFORE pull (push-then-pull pattern)")
    }

    /// Individual pushPodcastSetting must NOT be called when batch is used.
    func test_proSync_doesNotUseIndividualPushWhenBatchAvailable() async {
        let spy = PerPodcastSyncSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        var settings = PodcastSettings()
        settings.skipIntroSeconds = 30
        podcast.settings = settings
        context.insert(podcast)
        try? context.save()
        manager.loadSubscriptions()

        let orchestrator = ProSyncOrchestrator(client: spy)
        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let individualPushCalls = await spy.pushedPodcastSettings
        XCTAssertTrue(individualPushCalls.isEmpty,
                      "Individual pushPodcastSetting must NOT be called — batch should be used instead")
    }

    // MARK: - Chunking: no PATCH body passes the server's 1 MiB limit

    /// `count` subscribed podcasts, each with one local override that has never been pushed. Returns their URLs.
    @discardableResult
    private func addPodcastsWithOverrides(count: Int) -> [String] {
        var urls: [String] = []
        for i in 0..<count {
            let url = "https://example.com/chunked-\(i).xml"
            let podcast = Podcast(url: url, title: "Podcast \(i)")
            var settings = PodcastSettings()
            settings.skipIntroSeconds = 30
            podcast.settings = settings
            context.insert(podcast)
            urls.append(url)
        }
        try? context.save()
        manager.loadSubscriptions()
        return urls
    }

    /// The per-podcast half of a Pro sync (`syncSettings`), without the feed refresh a full `sync` would run over every show.
    private func syncSettings(_ spy: PerPodcastSyncSpy, settings: SettingsManager? = nil) async {
        await ProSyncOrchestrator(client: spy).syncSettings(settingsManager: settings ?? settingsManager, podcastManager: manager)
    }

    private func dirtyUrls() -> Set<String> {
        Set(manager.collectDirtyPodcastSettings(profileName: "testpro").map(\.podcastUrl))
    }

    /// A big library's dirty overrides went up in ONE PATCH, which the server's 1 MiB body limit answers 400 on every
    /// sync. 200 to a request, and each chunk is committed (the confirmed-push record) the moment it lands.
    func test_dirtyOverridesGoUpInChunksOf200_eachCommittedWhenItLands() async {
        let urls = addPodcastsWithOverrides(count: 450)
        let spy = PerPodcastSyncSpy()

        await syncSettings(spy)

        let calls = await spy.pushBatchCallItems
        XCTAssertEqual(calls.map(\.count), [200, 200, 50])
        XCTAssertEqual(calls.flatMap { $0.map(\.podcastUrl) }.sorted(), urls.sorted(), "every override goes up exactly once")
        XCTAssertEqual(dirtyUrls(), [], "all three chunks landed, so none is dirty")
        let order = await spy.callOrder
        XCTAssertEqual(order.last, .pullPodcastSettings, "the pull follows the last chunk")
    }

    /// A chunk that fails is not committed, and nothing after it is sent — but what landed before it stays landed, and
    /// the pull still runs (it is how a web edit reaches this device).
    func test_aFailedChunk_leavesItAndLaterChunksDirty() async {
        let urls = addPodcastsWithOverrides(count: 450)
        let spy = PerPodcastSyncSpy()
        await spy.setFailPushBatch(atCall: 1)

        await syncSettings(spy)

        let calls = await spy.pushBatchCallItems
        XCTAssertEqual(calls.map(\.count), [200, 200], "the second chunk failed; the third is not attempted")
        let landed = Set(calls.first?.map(\.podcastUrl) ?? [])
        XCTAssertEqual(landed.count, 200)
        XCTAssertEqual(dirtyUrls().count, 250)
        XCTAssertEqual(dirtyUrls(), Set(urls).subtracting(landed), "exactly the first chunk is committed")
        let order = await spy.callOrder
        XCTAssertTrue(order.contains(.pullPodcastSettings), "a failed chunk does not skip the pull")
    }

    /// The 402 keeps today's handling on a later chunk: the verdict is recorded and the sync stops, pull included.
    /// The chunk before it stays committed.
    func test_a402OnALaterChunk_recordsTheVerdict_stopsBeforeThePull_andKeepsTheLandedChunk() async throws {
        let suiteName = "BatchPodcastSettingsSyncTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profile = ServerProfile(id: testProfileId, name: "Pro Batch Test", baseUrl: "https://api.yourpods.app",
                                    username: "test", deviceId: "test-device",
                                    profileType: .yourpodsPro, proProfileName: "testpro")
        defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        defaults.set(testProfileId, forKey: "activeProfileId")
        let isolated = SettingsManager.withTestAccounts(defaults: defaults)
        let urls = addPodcastsWithOverrides(count: 450)
        let spy = PerPodcastSyncSpy()
        await spy.setFailPushBatch(atCall: 1, error: YourPodsProError.subscriptionRequired(nil))

        await syncSettings(spy, settings: isolated)

        let calls = await spy.pushBatchCallItems
        XCTAssertEqual(calls.map(\.count), [200, 200], "no chunk after the 402")
        XCTAssertTrue(isolated.proSyncWritesBlocked, "the 402 is recorded as the account's verdict")
        let order = await spy.callOrder
        XCTAssertFalse(order.contains(.pullPodcastSettings), "a 402 stops the sync before the pull")
        let landed = Set(calls.first?.map(\.podcastUrl) ?? [])
        XCTAssertEqual(dirtyUrls(), Set(urls).subtracting(landed))
    }

    /// `pushedThisCycle` keeps the pull from taking back a key just written. After a chunked push it must hold every
    /// chunk that landed, not the last one alone: the server's answer may predate any of the three writes.
    func test_aStalePull_neverTakesBackAnyChunkThatLanded() async {
        let urls = addPodcastsWithOverrides(count: 450)
        let spy = PerPodcastSyncSpy()
        await spy.setServerPodcastSettings(urls.map {
            ProPodcastSetting(podcastUrl: $0, payload: ["skipIntroSec": .int(5)], settings: nil, updatedAt: nil)
        })

        await syncSettings(spy)

        let calls = await spy.pushBatchCallItems
        XCTAssertEqual(calls.map(\.count), [200, 200, 50], "precondition: it went up in three chunks")
        XCTAssertEqual(Set(manager.subscriptions.map { $0.effectiveSettings.skipIntroSeconds }), [30],
                       "the server's older value must not replace the one this cycle just wrote, in any chunk")
    }

    /// Between chunks the push checks for cancellation: a sync that is expiring sends nothing more, and does not go on
    /// to the pull. The chunk that already landed stays committed.
    func test_aCancelBetweenChunks_stopsThePushAndThePull_keepingTheChunkThatLanded() async {
        let urls = addPodcastsWithOverrides(count: 450)
        let spy = PerPodcastSyncSpy()
        let cancelBox = CancelBox()
        await spy.setOnPushBatch { index in if index == 0 { cancelBox.task?.cancel() } }
        let orchestrator = ProSyncOrchestrator(client: spy)
        let settings = settingsManager!
        let podcastManager = manager!

        cancelBox.task = Task {
            await orchestrator.syncSettings(settingsManager: settings, podcastManager: podcastManager)
        }
        _ = await cancelBox.task?.value

        let calls = await spy.pushBatchCallItems
        XCTAssertEqual(calls.map(\.count), [200], "the cancel landed during the first chunk; the second is not sent")
        let order = await spy.callOrder
        XCTAssertFalse(order.contains(.pullPodcastSettings))
        let landed = Set(calls.first?.map(\.podcastUrl) ?? [])
        XCTAssertEqual(dirtyUrls(), Set(urls).subtracting(landed), "the chunk that landed is committed, the rest stays dirty")
    }

    /// Carry 21. The other cancellation arm: a chunk whose own request is cancelled (the error comes back from the push, with
    /// the task itself not necessarily cancelled yet). That is not a failed chunk to carry on past: no later chunk goes out and
    /// the pull does not run either. A plain failure still reaches the pull (`test_aFailedChunk_leavesItAndLaterChunksDirty`).
    func test_aChunkWhoseRequestIsCancelled_stopsThePushAndThePull_keepingTheChunkThatLanded() async {
        let errors: [(name: String, error: Error)] = [
            ("a thrown CancellationError", CancellationError()),
            ("a URLSession -999", URLError(.cancelled)),
            ("the client's translated cancellation", YourPodsProError.requestCancelled),
        ]
        for row in errors {
            let urls = addPodcastsWithOverrides(count: 450)
            let spy = PerPodcastSyncSpy()
            await spy.setFailPushBatch(atCall: 1, error: row.error)

            await syncSettings(spy)

            let calls = await spy.pushBatchCallItems
            XCTAssertEqual(calls.map(\.count), [200, 200], "\(row.name): the second chunk's request was cancelled; the third is not attempted")
            let order = await spy.callOrder
            XCTAssertFalse(order.contains(.pullPodcastSettings), "\(row.name): a cancelled push does not go on to the pull")
            let landed = Set(calls.first?.map(\.podcastUrl) ?? [])
            XCTAssertEqual(dirtyUrls(), Set(urls).subtracting(landed), "\(row.name): the chunk that landed is committed, the rest stays dirty")

            for podcast in manager.subscriptions { context.delete(podcast) }
            try? context.save()
            manager.loadSubscriptions()
            UserDefaults.standard.removeObject(forKey: "proPodcastSettingsBase_testpro")
        }
    }

    // MARK: - Cross-Profile Isolation (Negative Assertions)

    /// gPodder sync must NOT call batch push.
    func test_gpodderSync_noBatchPushCalled() async {
        let spy = PerPodcastSyncSpy()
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

        let batchCalled = await spy.pushBatchCalled
        XCTAssertFalse(batchCalled, "gPodder must NOT call batch push for per-podcast settings")
    }

    // MARK: - Rate Limit Error Type (429 Handling)

    /// YourPodsProError.rateLimited must be a distinct error type.
    func test_rateLimitedError_hasCorrectDescription() {
        let error = YourPodsProError.rateLimited(retryAfterSec: 10)
        XCTAssertNotNil(error.errorDescription)
        XCTAssertTrue(error.errorDescription!.contains("10"),
                      "Rate limit error should mention the retry-after duration")
    }

    /// Two rateLimited errors with different retryAfter values must not be equal.
    func test_rateLimitedError_equatability() {
        let a = YourPodsProError.rateLimited(retryAfterSec: 10)
        let b = YourPodsProError.rateLimited(retryAfterSec: 30)
        XCTAssertNotEqual(a, b, "Different retryAfter values should not be equal")
        
        let c = YourPodsProError.rateLimited(retryAfterSec: 10)
        XCTAssertEqual(a, c, "Same retryAfter values should be equal")
    }
}

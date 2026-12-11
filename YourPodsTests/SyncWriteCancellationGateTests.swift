import XCTest
import SwiftData
import os
@testable import YourPods

/// Tests for cancellation gates on the sync write pipeline.
///
/// Root cause (0xDEAD10CC crash class): lifecycle handlers (BGTask expiration,
/// scenePhase .background, foreground-sync assertion expiration) cancel their
/// Tasks, but cancellation never reached the sync pipeline — and even where it
/// did, write transactions (rawWriteProbe, safeSave) ran BEFORE the first
/// Task.isCancelled check. The app kept opening SQLite write transactions
/// after its background-execution assertion ended, and iOS killed it mid-write.
///
/// Contracts:
/// 1. applyEpisodeActionsCore checks cancellation BEFORE the write probe.
/// 2. applyHiddenChanges skips probe + save when cancelled.
/// 3. refreshAndSync propagates caller cancellation into its inner sync task.
/// 4. Orchestrators stop at step boundaries once cancelled (no further
///    client calls / write-bearing steps).
@MainActor
final class SyncWriteCancellationGateTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var savedGuard: SuspensionGuard!

    override func setUp() async throws {
        try await super.setUp()
        savedGuard = SuspensionGuard.shared
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        SuspensionGuard.shared = savedGuard
        savedGuard = nil
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    /// Install a recorder as the shared SuspensionGuard and return its event log.
    /// Any probe or save that runs afterwards appends begin:/end: events.
    private func installWriteRecorder() -> () -> [String] {
        let box = EventBox()
        SuspensionGuard.shared = SuspensionGuard(acquire: { name in
            box.events.append("begin:\(name)")
            return { box.events.append("end:\(name)") }
        })
        return { box.events }
    }

    private func makePlayerManager() -> PlayerManager {
        let playerManager = PlayerManager(audioManager: AudioManager())
        playerManager.podcastManager = manager
        return playerManager
    }

    // MARK: - Contract 1: probe runs only after the cancellation check

    /// A cancelled task must NOT open the raw write probe (4 SQLite write
    /// transactions) on its way out. This was the exact shape of the production
    /// crash: post-expiration sync reached the probe before any isCancelled check.
    func test_applyEpisodeActionsCore_skipsProbe_whenCancelled() async {
        let probeCount = OSAllocatedUnfairLock(initialState: 0)
        let svc = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [] },
            syncClientProvider: { nil },
            profileIdProvider: { nil },
            deviceIdProvider: { "test-device" },
            storeHealthCheck: {
                probeCount.withLock { $0 += 1 }
                return true
            }
        )

        let task = Task {
            await svc.applyEpisodeActionsWithStatsAsync()
        }
        task.cancel()
        _ = await task.value

        XCTAssertEqual(probeCount.withLock { $0 }, 0,
                       "A cancelled apply must not run the write probe — cancellation check must precede storeHealthCheck")
    }

    // MARK: - Contract 2: applyHiddenChanges gates on cancellation

    /// When cancelled, applyHiddenChanges must still record the in-memory
    /// hidden state (cheap, no SQLite locks) but skip the probe and the save.
    func test_applyHiddenChanges_skipsProbeAndSave_whenCancelled() async {
        let probeCount = OSAllocatedUnfairLock(initialState: 0)
        let svc = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [] },
            syncClientProvider: { nil },
            profileIdProvider: { nil },
            deviceIdProvider: { "test-device" },
            storeHealthCheck: {
                probeCount.withLock { $0 += 1 }
                return true
            }
        )

        let task = Task {
            svc.applyHiddenChanges([HiddenStateChange(guid: "ep-1", hidden: true)], origin: .serverDelta)
        }
        task.cancel()
        let persisted = await task.value

        XCTAssertEqual(probeCount.withLock { $0 }, 0,
                       "A cancelled applyHiddenChanges must not run the write probe or save")
        XCTAssertTrue(svc.isHidden(guid: "ep-1"),
                      "In-memory hidden state must still be recorded — it is re-saved on the next sync")
        XCTAssertFalse(persisted,
                       "a cancelled apply must report false — ProSyncOrchestrator's cursor "
                       + "commit gate trusts this return value, not a separate isCancelled re-check")
    }

    // MARK: - Contract 9: every apply*Changes method reports whether it persisted

    /// The delta-cursor commit gate (`ProSyncOrchestrator.applyPulledWindowAndCommitCursor`)
    /// only knows whether a window's mutation actually reached SwiftData through this
    /// return value. A double that always answers `true` here is structurally incapable
    /// of catching the cursor-commit bug — that is the whole bug: the OLD code ran exactly
    /// that shape (ignore whether the save happened, commit the cursor anyway).
    func test_applyChanges_reportsFalse_whenCancelled() async {
        let svc = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [] },
            syncClientProvider: { nil },
            profileIdProvider: { nil },
            deviceIdProvider: { "test-device" }
        )

        let cases: [(name: String, apply: @MainActor () -> Bool)] = [
            ("applyHiddenChanges", { svc.applyHiddenChanges([HiddenStateChange(guid: "ep-1", hidden: true)], origin: .serverDelta) }),
            ("applyFavoriteChanges", { svc.applyFavoriteChanges([FavoriteStateChange(guid: "ep-1", favorited: true)], origin: .serverDelta) }),
            ("applyCompletedChanges", { svc.applyCompletedChanges([CompletedStateChange(guid: "ep-1")]) }),
            ("applyUncompletedChanges", { svc.applyUncompletedChanges([UncompletedStateChange(guid: "ep-1")]) }),
        ]

        for testCase in cases {
            let task = Task { testCase.apply() }
            task.cancel()
            let persisted = await task.value
            XCTAssertFalse(persisted, "\(testCase.name): a cancelled apply with non-empty changes must return false")
        }
    }

    /// The positive case, so the contract above can't be satisfied by a method that
    /// simply always returns `false`.
    func test_applyChanges_reportsTrue_whenNotCancelledAndStoreIsHealthy() {
        let svc = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [] },
            syncClientProvider: { nil },
            profileIdProvider: { nil },
            deviceIdProvider: { "test-device" }
        )

        XCTAssertTrue(svc.applyHiddenChanges([HiddenStateChange(guid: "ep-1", hidden: true)], origin: .serverDelta))
        XCTAssertTrue(svc.applyFavoriteChanges([FavoriteStateChange(guid: "ep-2", favorited: true)], origin: .serverDelta))
        XCTAssertTrue(svc.applyCompletedChanges([CompletedStateChange(guid: "ep-3")]))
        XCTAssertTrue(svc.applyUncompletedChanges([UncompletedStateChange(guid: "ep-4")]))
    }

    /// An empty batch has nothing to lose, so it must report success trivially —
    /// otherwise a window with (say) only hidden changes would spuriously withhold
    /// the cursor because the untouched completed/uncompleted channels read as failed.
    func test_applyChanges_reportsTrue_forAnEmptyBatch() {
        let svc = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [] },
            syncClientProvider: { nil },
            profileIdProvider: { nil },
            deviceIdProvider: { "test-device" }
        )

        XCTAssertTrue(svc.applyHiddenChanges([], origin: .serverDelta))
        XCTAssertTrue(svc.applyFavoriteChanges([], origin: .serverDelta))
        XCTAssertTrue(svc.applyCompletedChanges([]))
        XCTAssertTrue(svc.applyUncompletedChanges([]))
    }

    /// The store-unhealthy branch (`storeHealthCheck() == false`) is a second,
    /// non-cancellation way an apply can fail to persist — the pre-save probe
    /// refused, and `safeSave()` never ran. This must report false too, or a
    /// window applied while the store is unhealthy would commit a cursor for a
    /// mutation that was never written.
    func test_applyChanges_reportsFalse_whenStoreIsUnhealthy() {
        let svc = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [] },
            syncClientProvider: { nil },
            profileIdProvider: { nil },
            deviceIdProvider: { "test-device" },
            storeHealthCheck: { false }
        )

        XCTAssertFalse(svc.applyHiddenChanges([HiddenStateChange(guid: "ep-1", hidden: true)], origin: .serverDelta))
        XCTAssertFalse(svc.applyFavoriteChanges([FavoriteStateChange(guid: "ep-2", favorited: true)], origin: .serverDelta))
        XCTAssertFalse(svc.applyCompletedChanges([CompletedStateChange(guid: "ep-3")]))
        XCTAssertFalse(svc.applyUncompletedChanges([UncompletedStateChange(guid: "ep-4")]))
    }

    // MARK: - Contract 3: refreshAndSync propagates cancellation

    /// Cancelling the task that awaits refreshAndSync must cancel the inner
    /// single-flight sync task. Without propagation, BGTask expiration and
    /// scenePhase cancellation are no-ops: the pipeline keeps writing after
    /// the background-execution assertion has ended.
    func test_refreshAndSync_propagatesCancellationToInnerSyncTask() async {
        let client = RecordingBlockingSyncClient(blockSeconds: 8)
        manager.setSyncClient(client, deviceId: "test-device")

        let playerManager = makePlayerManager()
        let settingsManager = SettingsManager.withTestAccounts()
        let downloadManager = DownloadManager()

        let start = Date()
        let outer = Task {
            _ = await manager.refreshAndSync(
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager
            )
        }
        // Let the sync start and block inside the client, then cancel the caller.
        try? await Task.sleep(nanoseconds: 200_000_000)
        outer.cancel()
        _ = await outer.value

        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 4.0,
                          "refreshAndSync must return promptly after caller cancellation — cancellation must propagate into the inner sync task (took \(elapsed)s)")
    }

    // MARK: - Contract 4: orchestrators stop at step boundaries

    /// Once cancelled, the Pro orchestrator must not proceed to episode action
    /// sync (a write-bearing step) — no further client calls after cancellation.
    func test_proSync_stopsBeforeEpisodeActions_afterCancellation() async {
        let client = RecordingBlockingSyncClient(blockSeconds: 8)
        manager.setSyncClient(client, deviceId: "test-device")

        let orchestrator = ProSyncOrchestrator(client: client)
        let playerManager = makePlayerManager()
        let settingsManager = SettingsManager.withTestAccounts()
        let downloadManager = DownloadManager()

        let task = Task {
            _ = await orchestrator.sync(
                podcastManager: manager,
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                conflictStrategy: .serverWins
            )
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        _ = await task.value

        let calls = await client.recordedCalls
        XCTAssertFalse(calls.contains("getEpisodeActions"),
                       "Pro sync must stop at the next step boundary after cancellation — episode action sync still ran (calls: \(calls))")
        XCTAssertFalse(calls.contains("uploadEpisodeActions"),
                       "Pro sync must not upload episode actions after cancellation")
    }

    // MARK: - Contract 5: lifecycle can cancel the shared pipeline

    /// View-initiated refreshAndSync (pull-to-refresh, Home buttons) is not
    /// reachable by any existing lifecycle cancel — the .background handler
    /// must be able to stop the shared pipeline via cancelActiveSync().
    func test_cancelActiveSync_stopsInFlightPipeline() async {
        let client = RecordingBlockingSyncClient(blockSeconds: 8)
        manager.setSyncClient(client, deviceId: "test-device")

        let playerManager = makePlayerManager()
        let settingsManager = SettingsManager.withTestAccounts()
        let downloadManager = DownloadManager()

        let start = Date()
        let outer = Task {
            _ = await manager.refreshAndSync(
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager
            )
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        manager.cancelActiveSync()
        _ = await outer.value

        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 4.0,
                          "cancelActiveSync must stop the in-flight shared sync pipeline (took \(elapsed)s)")
    }

    // MARK: - Contract 6: step bodies gate writes on cancellation at entry

    /// A cancelled refreshAllFeeds must not fetch, apply, or save — the
    /// orchestrator gates run BETWEEN steps; the step body must protect itself
    /// when cancellation lands during the preceding await.
    func test_refreshAllFeeds_performsNoWrites_whenCancelled() async {
        UserDefaults.standard.set("test-profile-gate", forKey: "activeProfileId")
        defer {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
            UserDefaults.standard.removeObject(forKey: "subscriptionUrls_test-profile-gate")
        }

        let podcast = Podcast(url: "https://invalid.invalid/feed", title: "Test Pod")
        context.insert(podcast)
        try! context.save()
        manager.associateWithCurrentProfile(url: podcast.url)
        manager.loadSubscriptions()
        XCTAssertFalse(manager.subscriptions.isEmpty, "Precondition: refreshAllFeeds must have a feed to refresh")

        let events = installWriteRecorder()

        // `Episode` is a non-Sendable SwiftData model, so the task hands back only the fact the
        // test asserts on (whether the cancelled refresh returned any episodes).
        let task = Task {
            await manager.refreshAllFeeds().isEmpty
        }
        task.cancel()
        let returnedNoEpisodes = await task.value

        XCTAssertTrue(returnedNoEpisodes, "Cancelled refresh must return no episodes")
        XCTAssertTrue(events().isEmpty,
                      "Cancelled refreshAllFeeds must not run the probe or save (events: \(events()))")
    }

    /// A syncSubscriptions whose task is cancelled right after the server pull
    /// must not delete podcasts or save on its way out.
    func test_syncSubscriptions_performsNoWrites_whenCancelledAfterPull() async {
        let cancelBox = CancelBox()
        let client = CancelOnPullSyncClient {
            cancelBox.task?.cancel()
        }
        manager.setSyncClient(client, deviceId: "test-device")

        let events = installWriteRecorder()

        cancelBox.task = Task {
            _ = try? await manager.syncSubscriptions()
        }
        _ = await cancelBox.task?.value

        XCTAssertTrue(events().isEmpty,
                      "syncSubscriptions must not probe/save after cancellation lands mid-step (events: \(events()))")
    }

    // MARK: - Contract 7: login sync is cancellable

    /// setSyncClient fires an initial playback-state sync on every wire-up —
    /// including cold launches from BGAppRefreshTask. It must be tracked and
    /// cancellable so lifecycle handlers can stop it.
    func test_setSyncClient_loginSync_isCancellable() async {
        let client = RecordingBlockingSyncClient(blockSeconds: 8)
        let playerManager = makePlayerManager()
        manager.playerManager = playerManager

        let start = Date()
        manager.setSyncClient(client, deviceId: "test-device")
        try? await Task.sleep(nanoseconds: 200_000_000)

        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value

        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 4.0,
                          "The login-sync task must be cancellable — it fires on every cold launch including BGTask background launches (took \(elapsed)s)")
    }

    // MARK: - Contract 8: direct sync calls are lifecycle-cancellable

    /// Views call syncEpisodeActions directly from fire-and-forget Tasks
    /// (force pull, onboarding, profile activation, activity refresh) that no
    /// lifecycle hook holds a handle to. The manager must track these so
    /// cancelActiveSync() (scenePhase .background) reaches them.
    func test_cancelActiveSync_stopsDirectSyncEpisodeActions() async {
        let client = RecordingBlockingSyncClient(blockSeconds: 8)
        manager.setSyncClient(client, deviceId: "test-device")

        let start = Date()
        let viewTask = Task {
            _ = try? await manager.syncEpisodeActions()
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        manager.cancelActiveSync()
        _ = await viewTask.value

        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 4.0,
                          "cancelActiveSync must stop a direct syncEpisodeActions call (took \(elapsed)s)")
    }

    /// Same contract for direct syncSubscriptions calls.
    func test_cancelActiveSync_stopsDirectSyncSubscriptions() async {
        let client = RecordingBlockingSyncClient(blockSeconds: 8)
        manager.setSyncClient(client, deviceId: "test-device")

        let start = Date()
        let viewTask = Task {
            _ = try? await manager.syncSubscriptions()
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        manager.cancelActiveSync()
        _ = await viewTask.value

        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 4.0,
                          "cancelActiveSync must stop a direct syncSubscriptions call (took \(elapsed)s)")
    }

    /// Parity: the gPodder orchestrator must honor the same step-boundary gates.
    func test_gpodderSync_stopsBeforeEpisodeActions_afterCancellation() async {
        let client = RecordingBlockingSyncClient(blockSeconds: 8)
        manager.setSyncClient(client, deviceId: "test-device")

        let orchestrator = GPodderSyncOrchestrator(client: client)
        let playerManager = makePlayerManager()
        let settingsManager = SettingsManager.withTestAccounts()
        let downloadManager = DownloadManager()

        let task = Task {
            _ = await orchestrator.sync(
                podcastManager: manager,
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                conflictStrategy: .serverWins
            )
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        _ = await task.value

        let calls = await client.recordedCalls
        XCTAssertFalse(calls.contains("getEpisodeActions"),
                       "gPodder sync must stop at the next step boundary after cancellation (calls: \(calls))")
        XCTAssertFalse(calls.contains("uploadEpisodeActions"),
                       "gPodder sync must not upload episode actions after cancellation")
    }

    // MARK: - Contract 10: the Pro playback step and the per-podcast settings apply write nothing after cancellation

    /// A player whose current item (and one Up Next item) is a library episode, with baselines kept out of the container.
    ///
    /// The Up Next item is always played: `clearPlayedEpisodesFromQueue` filters the queue with no cancellation check of
    /// its own, so a shrunk queue is evidence the clear ran that the current item cannot mask.
    private func makePlayerWithCurrentItem(tag: String, currentIsPlayed: Bool) async throws
        -> (playerManager: PlayerManager, current: QueueItem, upNext: QueueItem) {
        let podcast = Podcast(url: "https://example.com/t2-17-\(tag)", title: "Pod \(tag)")
        context.insert(podcast)
        func item(_ guid: String, played: Bool) -> QueueItem {
            let episode = Episode(guid: guid, title: "Ep \(guid)", audioUrl: "https://example.com/\(guid).mp3",
                                  pubDate: Date(), durationSeconds: 3600)
            episode.podcast = podcast
            episode.isPlayed = played
            context.insert(episode)
            podcast.episodes = (podcast.episodes ?? []) + [episode]
            return QueueItem(id: guid, title: "Ep \(guid)", podcastTitle: "Pod \(tag)",
                             audioUrl: "https://example.com/\(guid).mp3", artworkUrl: nil, durationSeconds: 3600,
                             positionSeconds: 100, podcastUrl: podcast.url, pubDate: nil)
        }
        let current = item("current-\(tag)", played: currentIsPlayed)
        let upNext = item("next-\(tag)", played: true)

        let baselineDir = FileManager.default.temporaryDirectory.appendingPathComponent("t2-17-baselines-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: baselineDir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: baselineDir)
            // The audio manager persists its queue and current item to the standard defaults.
            for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        let playerManager = makePlayerManager()
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselineDir.appendingPathComponent("baselines.json"))
        try await playerManager.audioManager.awaitQueueRestoration()
        return (playerManager, current, upNext)
    }

    private func wirePlaybackChain(_ player: PlayerManager, current: QueueItem, upNext: QueueItem,
                                   client: CancelInsideProCallSyncClient) async throws {
        let suite = "PlaybackChainBinding.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let profile = ServerProfile(id: suite, name: "Pro cancellation", baseUrl: "https://api.yourpods.app",
            username: "test", deviceId: "test-device", profileType: .yourpodsPro, proProfileName: "test")
        defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        defaults.set(profile.id, forKey: "activeProfileId")
        player.settingsManager = SettingsManager.withTestAccounts(defaults: defaults)
        player.setSyncClient(client, deviceId: "test-device")
        await player.playbackSyncTask?.value
        await client.resetRecordedCalls()
        player.audioManager.currentItem = current
        player.audioManager.replaceQueue([upNext])
        // Seed the listener observation only after the independent launch pull finished.
        player.audioManager.seek(to: 100)
    }

    /// The pre-fetch is the first await of the playback step. A cancel that lands in it must leave the player as it was:
    /// no finished item cleared from the current slot or Up Next, no push, no reconcile. Both ways a cancelled request
    /// reaches the step are covered: it returns (a response that beat the cancel) and it throws `CancellationError`.
    func test_syncPlaybackChain_doesNotMutateQueue_whenCancelledDuringPrefetch() async throws {
        let rows: [(name: String, throwsCancellation: Bool)] = [
            ("the read returns after the cancel", false),
            ("the read throws CancellationError", true),
        ]
        for (index, row) in rows.enumerated() {
            let fixture = try await makePlayerWithCurrentItem(tag: "prefetch-\(index)", currentIsPlayed: true)
            let cancelBox = CancelBox()
            let client = CancelInsideProCallSyncClient(cancelsIn: .getCurrentPlayback,
                                                       throwsCancellation: row.throwsCancellation, cancelBox: cancelBox)
            try await wirePlaybackChain(fixture.playerManager, current: fixture.current, upNext: fixture.upNext, client: client)
            let orchestrator = ProSyncOrchestrator(client: client)

            cancelBox.task = Task {
                await orchestrator.syncPlaybackChain(playerManager: fixture.playerManager, podcastManager: manager)
            }
            _ = await cancelBox.task?.value

            XCTAssertEqual(fixture.playerManager.audioManager.currentItem?.id, fixture.current.id,
                           "\(row.name): a played current item must stay current — the clear is a write the cancelled step must not make")
            XCTAssertEqual(fixture.playerManager.audioManager.queue.map(\.id), [fixture.upNext.id],
                           "\(row.name): the played Up Next item must stay queued")
            let calls = await client.recordedCalls
            XCTAssertEqual(calls, ["getCurrentPlayback"],
                           "\(row.name): nothing may follow the cancelled read — no playback push (the clear-first rule already hides it for a "
                           + "played item, so the state assertions above are what discriminate) and no second read")
        }
    }

    /// The push is the second await. A cancel that lands there must not reach the reconcile, which adopts or marks
    /// the pre-fetched server state locally. The server row says the loaded (unplayed) episode is finished: reconciling it
    /// would clear the current item.
    func test_syncPlaybackChain_doesNotReconcile_whenCancelledDuringPush() async throws {
        let fixture = try await makePlayerWithCurrentItem(tag: "push", currentIsPlayed: false)
        let serverRow = ProPlaybackState(
            podcastUrl: fixture.current.podcastUrl, episodeUrl: fixture.current.audioUrl, episodeGuid: fixture.current.id,
            positionSec: 100, durationSec: 3600, title: fixture.current.title, podcastTitle: fixture.current.podcastTitle,
            artUrl: nil, updatedAt: nil, nowPlaying: false, completed: true, hidden: nil)
        let cancelBox = CancelBox()
        let client = CancelInsideProCallSyncClient(cancelsIn: .syncPlayback, cancelBox: cancelBox, playbackState: serverRow)
        try await wirePlaybackChain(fixture.playerManager, current: fixture.current, upNext: fixture.upNext, client: client)
        let orchestrator = ProSyncOrchestrator(client: client)

        cancelBox.task = Task {
            await orchestrator.syncPlaybackChain(playerManager: fixture.playerManager, podcastManager: manager)
        }
        _ = await cancelBox.task?.value

        let calls = await client.recordedCalls
        XCTAssertEqual(calls, ["getCurrentPlayback", "syncPlayback"],
                       "Precondition: the push is the call that was cancelled, so the pre-fetch gate did not stop it")
        XCTAssertEqual(fixture.playerManager.audioManager.currentItem?.id, fixture.current.id,
                       "A reconcile after a cancelled push would mark the loaded episode played from the pre-fetched row and clear it")
    }

    /// Everything `syncSettings` needs for the per-podcast half: a Pro profile in a private defaults suite, and one
    /// subscribed podcast carrying a local override (`skipIntroSec` 30) that has never been pushed. The server's answer to
    /// the pull echoes it and adds `skipOutroSec` 20, which the apply would adopt.
    private func runPerPodcastSettingsSync(cancelDuringPull: Bool) async throws
        -> (skipIntro: Int?, skipOutro: Int?, recordedKeys: Set<String>, calls: [String]) {
        let suiteName = "SyncWriteCancellationGateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let profileName = "t2-17-\(UUID().uuidString)"
        let baseKey = "proPodcastSettingsBase_\(profileName)"
        let ownerKey = "proPodcastSettingsBaseAccount_\(profileName)"
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            // The confirmed-push record lives in the standard domain.
            for key in [baseKey, ownerKey, "proPodcastSettingsFirstPullOwed_\(profileName)",
                        "proPodcastSettingsFirstPullAfterSwitch_\(profileName)",
                        "proPodcastSettingsCarriedFromAnotherAccount_\(profileName)"] {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        // A device that has synced this account before, so the push comes before the pull this test cancels in. A first sync
        // for the account pulls first (by the server's design).
        UserDefaults.standard.set(SettingsManager.testAccountKey("test"), forKey: ownerKey)
        let profile = ServerProfile(id: "t2-17-profile", name: "T2-17", baseUrl: "https://api.yourpods.app",
                                    username: "test", deviceId: "test-device",
                                    profileType: .yourpodsPro, proProfileName: profileName)
        defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        defaults.set(profile.id, forKey: "activeProfileId")
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        manager.settingsManager = settings

        let podcast = Podcast(url: "https://example.com/t2-17-settings.xml", title: "Settings")
        var overrides = PodcastSettings()
        overrides.skipIntroSeconds = 30
        podcast.settings = overrides
        context.insert(podcast)
        manager.subscriptions = [podcast]

        let cancelBox = CancelBox()
        let client = CancelInsideProCallSyncClient(
            cancelsIn: cancelDuringPull ? .pullPodcastSettings : nil, cancelBox: cancelBox,
            podcastSettings: [ProPodcastSetting(podcastUrl: podcast.url,
                                                payload: ["skipIntroSec": .int(30), "skipOutroSec": .int(20)],
                                                settings: nil, updatedAt: nil)])
        let orchestrator = ProSyncOrchestrator(client: client)

        cancelBox.task = Task {
            await orchestrator.syncSettings(settingsManager: settings, podcastManager: manager)
        }
        _ = await cancelBox.task?.value

        let recorded = UserDefaults.standard.data(forKey: baseKey)
            .flatMap { try? JSONDecoder().decode([String: [String: AnyCodableValue]].self, from: $0) }
        let recordedKeys = recorded?[podcast.url].map { Set($0.keys) } ?? []
        return (podcast.effectiveSettings.skipIntroSeconds, podcast.effectiveSettings.skipOutroSeconds,
                recordedKeys, await client.recordedCalls)
    }

    /// The pull is the await between the push and the apply. A cancel that lands in it must stop before
    /// `applyPerPodcastOverridesFromServer`, which writes the podcast's settings and the confirmed-push record.
    func test_syncSettings_doesNotApplyServerOverrides_whenCancelledDuringPull() async throws {
        let result = try await runPerPodcastSettingsSync(cancelDuringPull: true)

        XCTAssertEqual(result.calls, ["pullPodcastSettings"], "Precondition: the pull ran, and was the call that was cancelled")
        XCTAssertEqual(result.skipIntro, 30, "The local override must be unchanged")
        XCTAssertNil(result.skipOutro, "The server's skipOutroSec must not be applied after the cancel")
        XCTAssertEqual(result.recordedKeys, ["skipIntroSec"],
                       "The confirmed-push record holds what the push committed and nothing the apply would have agreed on")
    }

    /// The control for the test above: the same sync, not cancelled, applies the pull. Without it the cancelled test
    /// would also pass if nothing could ever be applied.
    func test_syncSettings_appliesServerOverrides_whenNotCancelled() async throws {
        let result = try await runPerPodcastSettingsSync(cancelDuringPull: false)

        XCTAssertEqual(result.calls, ["pullPodcastSettings"])
        XCTAssertEqual(result.skipIntro, 30)
        XCTAssertEqual(result.skipOutro, 20, "An uncancelled pull is applied")
        XCTAssertTrue(result.recordedKeys.contains("skipOutroSec"), "and the agreed value is recorded: \(result.recordedKeys)")
    }
}

// MARK: - Test Support

/// Reference box for event recording across @Sendable closure boundaries.
private final class EventBox: @unchecked Sendable {
    var events: [String] = []
}

/// Reference box so a mock client can cancel the task that is calling it.
final class CancelBox: @unchecked Sendable {
    var task: Task<Void, Never>?
}

/// Mock client whose pullSubscriptionChanges invokes a callback (used to
/// cancel the calling task mid-step) and then returns an empty delta.
actor CancelOnPullSyncClient: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private let onPull: @Sendable () -> Void

    init(onPull: @escaping @Sendable () -> Void) {
        self.onPull = onPull
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        onPull()
        return SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

/// A Pro-shaped client for contract 10. The call named by `cancelsIn` cancels the task that is calling it, then returns as
/// a request that beat the lifecycle handler would, or throws `CancellationError` as a cancelled `URLSession` request does.
/// Every other call just answers. `recordedCalls` lists the playback and per-podcast settings calls in order.
actor CancelInsideProCallSyncClient: SyncClient {
    enum Call: String, Sendable {
        case getCurrentPlayback, syncPlayback, pullPodcastSettings
    }

    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private(set) var recordedCalls: [String] = []
    private let cancelsIn: Call?
    private let throwsCancellation: Bool
    private let cancelBox: CancelBox
    private let playbackState: ProPlaybackState?
    private let podcastSettings: [ProPodcastSetting]

    init(cancelsIn: Call?, throwsCancellation: Bool = false, cancelBox: CancelBox,
         playbackState: ProPlaybackState? = nil, podcastSettings: [ProPodcastSetting] = []) {
        self.cancelsIn = cancelsIn
        self.throwsCancellation = throwsCancellation
        self.cancelBox = cancelBox
        self.playbackState = playbackState
        self.podcastSettings = podcastSettings
    }

    func resetRecordedCalls() { recordedCalls.removeAll() }

    private func record(_ call: Call) throws {
        recordedCalls.append(call.rawValue)
        guard cancelsIn == call else { return }
        cancelBox.task?.cancel()
        if throwsCancellation { throw CancellationError() }
    }

    func getCurrentPlayback() async throws -> ProPlaybackState? {
        try record(.getCurrentPlayback)
        return playbackState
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
        try record(.syncPlayback)
        return nil
    }

    func pullPodcastSettings(profileName: String, since: Date?) async throws -> [ProPodcastSetting] {
        try record(.pullPodcastSettings)
        return podcastSettings
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

// MARK: - Recording + Blocking SyncClient

/// Spy client that records every call and blocks inside subscription sync
/// until cancelled (Task.sleep throws CancellationError on cancellation).
actor RecordingBlockingSyncClient: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    private(set) var recordedCalls: [String] = []
    private let blockNanoseconds: UInt64

    init(blockSeconds: UInt64) {
        self.blockNanoseconds = blockSeconds * 1_000_000_000
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] {
        recordedCalls.append("pushSubscriptions")
        try await Task.sleep(nanoseconds: blockNanoseconds)
        return []
    }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        recordedCalls.append("pullSubscriptionChanges")
        try await Task.sleep(nanoseconds: blockNanoseconds)
        return SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        recordedCalls.append("uploadEpisodeActions")
        return []
    }

    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] {
        recordedCalls.append("getEpisodeActions")
        try await Task.sleep(nanoseconds: blockNanoseconds)
        return []
    }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        recordedCalls.append("syncQueue")
        return QueueSyncResult(items: [], droppedItems: [])
    }

    func getQueue() async throws -> [QueueSyncItem] {
        recordedCalls.append("getQueue")
        return []
    }
}

import XCTest
@testable import YourPods

/// Hard rule: "Respect `syncConflictStrategy` in all code paths."
///
/// A `PlayerManager` whose `settingsManager` is not wired (`YourPodsApp.init` wires it; a test
/// or any other constructor may not) has no strategy to read. Four of its five call sites answered `.serverWins` and one answered `.ask`, so the
/// same missing setting adopted the server's position silently in one path and raised a
/// conflict in the next. `SettingsManager.defaultSyncConflictStrategy` is the one
/// answer, `.ask`, and these tests pin that the call sites use it: a missing setting never
/// silently overwrites a position this device has played.
@MainActor
final class SyncStrategyFallbackTests: XCTestCase {

    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    override func setUp() async throws {
        try await super.setUp()
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "proQueueSyncCompleted",
                    PlayerManager.proQueueSyncServerGuidsKey] {
            UserDefaults.standard.removeObject(forKey: key)
        }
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

    private func makeQueueItem(id: String, positionSeconds: Int) -> QueueItem {
        QueueItem(
            id: id,
            title: "Episode \(id)",
            podcastTitle: "Podcast",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: positionSeconds,
            podcastUrl: "https://example.com/feed.xml",
            pubDate: nil
        )
    }

    private func makeSharedServerRow(positionSec: Double) -> QueueSyncItem {
        QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                      episodeUrl: "https://example.com/ep-shared.mp3",
                      episodeGuid: "ep-shared", sortOrder: 0, positionSec: positionSec,
                      title: "Shared Episode", podcastTitle: "Podcast", durationSec: 3600)
    }

    /// A `SettingsManager` on its own defaults suite, so a strategy set here never reaches
    /// `UserDefaults.standard` or another test.
    private func makeSettings(strategy: SyncStrategy) -> SettingsManager {
        let suite = "SyncStrategyFallbackTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.syncConflictStrategy = strategy
        return settings
    }

    // MARK: - The constant

    func test_defaultSyncConflictStrategy_isAsk_andIsWhatAnUnsetSettingReads() {
        let suite = "SyncStrategyFallbackTests-unset-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(SettingsManager.defaultSyncConflictStrategy, .ask)
        XCTAssertEqual(SettingsManager(defaults: defaults).syncConflictStrategy,
                       SettingsManager.defaultSyncConflictStrategy,
                       "an unset key reads as the default")

        defaults.set("not-a-strategy", forKey: "syncConflictStrategy")
        XCTAssertEqual(SettingsManager(defaults: defaults).syncConflictStrategy,
                       SettingsManager.defaultSyncConflictStrategy,
                       "an unknown value reads as the default")
    }

    // MARK: - Queue sync (syncQueueWithServer)

    func test_syncQueue_usesAskDefault_whenSettingsManagerIsNil() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([makeSharedServerRow(positionSec: 500)])
        playerManager.setSyncClient(spy, deviceId: "test-device")
        XCTAssertNil(playerManager.settingsManager, "this test is about the unwired case")
        // The server holds this episode at 500s; this device holds it at 100s.
        audioManager.appendToQueue([makeQueueItem(id: "ep-shared", positionSeconds: 100)])

        let conflicts = await playerManager.syncQueueWithServer()

        XCTAssertEqual(conflicts.count, 1,
                       "with no strategy configured the divergent position is the listener's to resolve")
        XCTAssertEqual(conflicts.first?.localPosition, 100)
        XCTAssertEqual(conflicts.first?.serverPosition, 500)
        XCTAssertEqual(audioManager.queue.first { $0.id == "ep-shared" }?.positionSeconds, 100,
                       "the local position is kept until the conflict is resolved")
    }

    // MARK: - Queue pull (pullQueueFromProServer)

    func test_pullQueue_usesAskDefault_whenSettingsManagerIsNil() async {
        let spy = QueueFlowSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([makeSharedServerRow(positionSec: 500)])
        playerManager.setSyncClient(spy, deviceId: "test-device")
        XCTAssertNil(playerManager.settingsManager, "this test is about the unwired case")
        audioManager.appendToQueue([makeQueueItem(id: "ep-shared", positionSeconds: 100)])

        await playerManager.pullQueueFromProServer()

        XCTAssertEqual(audioManager.queue.first { $0.id == "ep-shared" }?.positionSeconds, 100,
                       "under .ask a position this device has played is kept, as under .deviceWins")
    }

    // MARK: - Now-playing reconcile (performReconciliation)

    /// Same episode loaded and paused, both positions non-zero and further apart than
    /// `SyncThresholds.reconcilePositionGapSeconds`, and the server row's event time newer than
    /// this device's last local change, so the freshness gate passes and only the strategy
    /// decides.
    private func reconcileSameEpisode(settings: SettingsManager?) async -> Int? {
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        player.settingsManager = settings
        let spy = ReconcileSpy()
        let newer = ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-1.mp3",
            episodeGuid: "ep-1",
            positionSec: 300,
            durationSec: 3600,
            title: "Episode 1",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: newer,
            nowPlaying: true,
            completed: nil,
            hidden: nil,
            clientUpdatedAt: newer
        ))
        player.setSyncClient(spy, deviceId: "test-device")
        audio.currentItem = makeQueueItem(id: "ep-1", positionSeconds: 100)
        audio.isPlaying = false
        // "Both sides have played": this launch has to touch the item. A restored item it never
        // touched takes a newer row under every strategy, so the strategy
        // would not decide anything.
        audio.seek(to: 100)

        await player.reconcileNowPlayingWithServer()

        return audio.currentItem?.positionSeconds
    }

    func test_reconcile_usesAskDefault_whenSettingsManagerIsNil() async {
        let control = await reconcileSameEpisode(settings: makeSettings(strategy: .serverWins))
        XCTAssertEqual(control, 300,
                       "control: the freshness gate passes, so an explicit .serverWins adopts the server's 300s")

        let unwired = await reconcileSameEpisode(settings: nil)
        XCTAssertEqual(unwired, 100,
                       "with no strategy configured both sides have played, so nothing is adopted silently")
    }
}

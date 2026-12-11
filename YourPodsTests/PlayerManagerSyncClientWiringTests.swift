import XCTest
import SwiftData
@testable import YourPods

/// Verifies that `PodcastManager.setSyncClient` forwards the client
/// to `PlayerManager`, ensuring queue sync is wired at all call sites
/// (onboarding, profile switch, reconnect) — not just app cold start.
///
/// Root cause: Every View that called `podcastManager.setSyncClient(...)`
/// forgot to also call `playerManager.setSyncClient(...)`. The only place
/// PlayerManager got wired was `YourPodsApp.init()`. After onboarding or
/// profile switches, `PlayerManager.syncClient` was nil and queue sync
/// silently skipped (zero log output, zero errors).
@MainActor
final class PlayerManagerSyncClientWiringTests: XCTestCase {
    
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var podcastManager: PodcastManager!
    
    override func setUp() async throws {
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        
        let container = try ModelContainer(
            for: Podcast.self, Episode.self,
            configurations: .init(isStoredInMemoryOnly: true)
        )
        podcastManager = PodcastManager(modelContext: container.mainContext)
        
        // Wire the relationship (as YourPodsApp.init does)
        podcastManager.playerManager = playerManager
        playerManager.podcastManager = podcastManager
    }
    
    /// When PodcastManager.setSyncClient is called with a queue-capable client,
    /// PlayerManager should also receive it and queue sync should execute.
    func test_setSyncClient_forwardsToPlayerManager() async throws {
        let spy = QueueFixSpy()
        
        // Call setSyncClient on PodcastManager only (simulates what Views do)
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        
        // PlayerManager should now have a sync client wired.
        // syncQueueWithServer calls getQueue as Step 1 — if the guard passes,
        // the spy records the call.
        _ = await playerManager.syncQueueWithServer()
        
        let called = await spy.getQueueCalled
        XCTAssertTrue(called, "PlayerManager.syncQueueWithServer should have called getQueue — syncClient was not forwarded from PodcastManager")
    }
    
    /// When PodcastManager.setSyncClient(nil) is called (logout/vault switch),
    /// PlayerManager should also have its client cleared and queue sync should no-op.
    func test_setSyncClient_nil_clearsPlayerManager() async throws {
        let spy = QueueFixSpy()
        
        // Wire a client first
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        
        // Clear it (simulates switching to Vault Mode)
        podcastManager.setSyncClient(nil, deviceId: "local")
        
        // Reset the spy's tracking
        await spy.resetGetQueueCalled()
        
        // syncQueueWithServer should be a no-op (guard fails silently)
        let conflicts = await playerManager.syncQueueWithServer()
        XCTAssertTrue(conflicts.isEmpty, "After clearing syncClient, queue sync should return empty")
        
        let called = await spy.getQueueCalled
        XCTAssertFalse(called, "After clearing syncClient, PlayerManager should not attempt queue sync")
    }
    
    /// Negative test: without the playerManager wiring, queue sync should NOT work.
    /// This documents the exact bug that was fixed.
    func test_withoutWiring_queueSyncDoesNotRun() async throws {
        // Create a separate PodcastManager WITHOUT the playerManager wired
        let container = try ModelContainer(
            for: Podcast.self, Episode.self,
            configurations: .init(isStoredInMemoryOnly: true)
        )
        let unwiredPodcastManager = PodcastManager(modelContext: container.mainContext)
        // Deliberately NOT setting: unwiredPodcastManager.playerManager = playerManager
        
        let spy = QueueFixSpy()
        unwiredPodcastManager.setSyncClient(spy, deviceId: "test-device")
        
        // PlayerManager should NOT have a sync client — queue sync should skip
        _ = await playerManager.syncQueueWithServer()
        
        let called = await spy.getQueueCalled
        XCTAssertFalse(called, "Without wiring, PlayerManager should not have received the sync client")
    }

    // MARK: - A paused account is not a signed-out one (gap6-1)

    /// Refuses every client, the way the Sync Unlock gate does for a locked YourPods account.
    private final class RefusingAdmission: SyncAdmission {
        func admits(_ client: any SyncClient) -> Bool { false }
        func serverReportedAccountLocked() {}
    }

    private var gate: RefusingAdmission?
    private let queueBaselineKeys = ["proQueueSyncCompleted", PlayerManager.proQueueSyncServerGuidsKey]

    override func tearDown() async throws {
        for key in queueBaselineKeys { UserDefaults.standard.removeObject(forKey: key) }
        try await super.tearDown()
    }

    private func seedQueueBaselineAndVerdict() -> SettingsManager {
        UserDefaults.standard.set(true, forKey: "proQueueSyncCompleted")
        UserDefaults.standard.set(["server-guid-1"], forKey: PlayerManager.proQueueSyncServerGuidsKey)
        let settings = SettingsManager()
        playerManager.settingsManager = settings
        settings.recordProVerdict(isPro: true, account: "pause-test@example.com")
        return settings
    }

    /// A lapsed account is paused by the gate (the profile, queue and library are kept). The Pro queue-sync
    /// baseline is what lets the first sync after the resume prune episodes other devices finished meanwhile; wiping it
    /// made the resume merge the stale local Up Next back in and push it, resurrecting those episodes everywhere.
    /// Only a real sign-out forgets it.
    func test_pause_keepsTheQueueSyncBaselineAndTheTierVerdict_butStopsTheClientAndItsPulls() async throws {
        let settings = seedQueueBaselineAndVerdict()
        let spy = QueueFixSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        let launchPull = playerManager.playbackSyncTask
        XCTAssertNotNil(launchPull, "precondition: wiring a client starts the launch pull")

        gate = RefusingAdmission()
        podcastManager.syncAdmission = gate
        let result = podcastManager.reconcileSyncAccess(activeProfile: nil) { _ in nil }

        XCTAssertEqual(result, .paused)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: "proQueueSyncCompleted"), "the baseline survives a pause")
        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: PlayerManager.proQueueSyncServerGuidsKey), ["server-guid-1"])
        XCTAssertEqual(settings.proServerVerdict, true, "the tier verdict survives a pause")
        XCTAssertEqual(launchPull?.isCancelled, true, "the pull in flight for the paused client is cancelled")
        await spy.resetGetQueueCalled()
        _ = await playerManager.syncQueueWithServer()
        let called = await spy.getQueueCalled
        XCTAssertFalse(called, "a paused account syncs no queue")
    }

    /// The same through the launch path: the gate refuses the client at wiring time, on every launch while locked.
    func test_aRefusedWiring_keepsTheBaseline() async throws {
        _ = seedQueueBaselineAndVerdict()
        gate = RefusingAdmission()
        podcastManager.syncAdmission = gate

        podcastManager.setSyncClient(QueueFixSpy(), deviceId: "test-device")

        XCTAssertTrue(podcastManager.isSyncPaused, "precondition: the gate paused the profile")
        XCTAssertTrue(UserDefaults.standard.bool(forKey: "proQueueSyncCompleted"))
    }

    /// The other side: signing out, or switching to Vault, still forgets the baseline and the verdict, so the next
    /// account is detected as a first sync.
    func test_signOut_stillForgetsTheBaselineAndTheVerdict() async throws {
        let settings = seedQueueBaselineAndVerdict()
        podcastManager.setSyncClient(QueueFixSpy(), deviceId: "test-device")

        podcastManager.setSyncClient(nil, deviceId: "local")

        XCTAssertFalse(UserDefaults.standard.bool(forKey: "proQueueSyncCompleted"))
        XCTAssertNil(UserDefaults.standard.stringArray(forKey: PlayerManager.proQueueSyncServerGuidsKey))
        XCTAssertNil(settings.proServerVerdict)
    }
}

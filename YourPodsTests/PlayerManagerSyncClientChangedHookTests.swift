import XCTest
import SwiftData
@testable import YourPods

/// `PlayerManager.onSyncClientChanged` (last bullets): the account-change signal for Ultra. It sits at the end of
/// `setSyncClient(_:deviceId:)`, which `PodcastManager.setSyncClient` forwards every call to (sign-in, profile switch,
/// sign-out), so one hook sees them all.
@MainActor
final class PlayerManagerSyncClientChangedHookTests: XCTestCase {

    private var container: ModelContainer!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var podcastManager: PodcastManager!
    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        clearAudioPersistenceDefaults()
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: .init(isStoredInMemoryOnly: true))
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        podcastManager = PodcastManager(modelContext: container.mainContext)
        podcastManager.playerManager = playerManager
        playerManager.podcastManager = podcastManager

        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sync-client-changed-hook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: tempDir.appendingPathComponent("baselines.json"))
    }

    override func tearDown() async throws {
        playerManager?.cancelInFlightPlaybackSync()
        await playerManager?.playbackSyncTask?.value
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        podcastManager = nil
        playerManager = nil
        audioManager = nil
        container = nil
        clearAudioPersistenceDefaults()
        try await super.tearDown()
    }

    func test_setSyncClient_firesTheHookOnce_forEveryKindOfCall() async {
        let calls: [(label: String, client: (any SyncClient)?)] = [
            ("Vault or sign-out: no client", nil),
            ("a sync client", CASMockSyncClient()),
        ]
        for call in calls {
            var fired = 0
            playerManager.onSyncClientChanged = { fired += 1 }

            playerManager.setSyncClient(call.client, deviceId: "device")
            await playerManager.playbackSyncTask?.value

            XCTAssertEqual(fired, 1, call.label)
        }
    }

    /// The hook runs last: when it fires, the launch pull has been scheduled (`isLaunchPullInFlight` is true from the moment
    /// `setSyncClient` creates the task until the task finishes, and nothing in `setSyncClient` suspends).
    func test_theHook_runsAtTheEndOfSetSyncClient_afterTheLaunchPullIsScheduled() async {
        var launchPullInFlight: Bool?
        playerManager.onSyncClientChanged = { [unowned self] in
            launchPullInFlight = self.playerManager.isLaunchPullInFlight
        }

        playerManager.setSyncClient(nil, deviceId: "local")
        await playerManager.playbackSyncTask?.value

        XCTAssertEqual(launchPullInFlight, true, "the hook ran before the end of setSyncClient")
    }

    /// Every view and the app's launch call `PodcastManager.setSyncClient`, which forwards to the player.
    func test_podcastManagerSetSyncClient_reachesTheHook() async {
        var fired = 0
        playerManager.onSyncClientChanged = { fired += 1 }

        podcastManager.setSyncClient(nil, deviceId: "local")
        await playerManager.playbackSyncTask?.value

        XCTAssertEqual(fired, 1, "PodcastManager.setSyncClient did not reach PlayerManager.onSyncClientChanged")
    }

    /// A Sync Unlock pause retains the profile but removes its API. Ultra must hear that transition
    /// after unwiring, so its existing account-change hook stops polling and clears account caches.
    func test_pausingSync_notifiesTheHookAfterTheClientIsUnwired() async {
        podcastManager.setSyncClient(CASMockSyncClient(), deviceId: "device")
        await playerManager.playbackSyncTask?.value
        var fired = 0
        playerManager.onSyncClientChanged = { [unowned self] in
            fired += 1
            XCTAssertNil(self.podcastManager.currentSyncClient)
            XCTAssertTrue(self.podcastManager.isSyncPaused)
        }

        let admission = RefusedAdmission()
        podcastManager.syncAdmission = admission
        withExtendedLifetime(admission) {
            podcastManager.setSyncClient(CASMockSyncClient(), deviceId: "device")
        }

        XCTAssertTrue(podcastManager.isSyncPaused, "precondition: admission paused the account")
        XCTAssertNil(podcastManager.currentSyncClient)
        XCTAssertEqual(fired, 1, "Ultra must hear a pause even though the account was not signed out")
    }

    private final class RefusedAdmission: SyncAdmission {
        func admits(_ client: any SyncClient) -> Bool { false }
        func serverReportedAccountLocked() { }
    }
}

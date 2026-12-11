import XCTest
import SwiftData
@testable import YourPods

/// While the Sync Unlock gate has paused a YourPods profile, the app "runs as Vault": the client is unwired, but the profile
/// stays active, with its profile-scoped action map and outboxes (the sync contract section 11.1; spec 4.7: "Unlocking resumes
/// the same profile"). The three durable upload queues for play state were all gated on a live client, so a paused-era
/// completion, played flag or position was never recorded for later and nothing replayed it on resume (gap5-2). Subscription
/// removals, hides and stars were already persisted regardless of the client.
///
/// Plays made while paused now queue under the paused profile with the OBSERVATION stamp they were made with (the sync contract
/// section 1.7: never the time the queue is eventually drained), and the resume sends them. Vault, with no profile at all,
/// still queues nothing.
@MainActor
final class SyncPausedProfileQueueTests: XCTestCase {

    private actor RecordingClient: SyncClient {
        var supportsQueueSync: Bool { false }
        var supportsSettingsSync: Bool { false }
        private(set) var uploadedActions: [EpisodeAction] = []
        struct Playback { let episodeUrl: String; let completed: Bool?; let clientUpdatedAt: Date?; let positionSec: Double? }
        private(set) var playbacks: [Playback] = []

        func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
            uploadedActions.append(contentsOf: actions)
            return []
        }

        func syncPlayback(
            podcastUrl: String, episodeUrl: String, episodeGuid: String?, positionSec: Double?, durationSec: Double?,
            nowPlaying: Bool?, completed: Bool?, deviceId: String?, clientUpdatedAt: Date?, baseVersion: Int64?,
            metadata: PlaybackRowMetadata?
        ) async throws -> ProPlaybackSyncResponse? {
            playbacks.append(Playback(episodeUrl: episodeUrl, completed: completed, clientUpdatedAt: clientUpdatedAt, positionSec: positionSec))
            return nil
        }

        func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
        func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
            SubscriptionDelta(add: [], remove: [], timestamp: 0)
        }
        func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
        func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
        func getQueue() async throws -> [QueueSyncItem] { [] }
    }

    private final class ScriptedAdmission: SyncAdmission {
        var admit = false
        func admits(_ client: any SyncClient) -> Bool { admit }
        func serverReportedAccountLocked() {}
    }

    private final class StubAuthProvider: AuthProvider, @unchecked Sendable {
        var isAuthenticated: Bool { true }
        var currentUserEmail: String? { "me@example.com" }
        func signIn(email: String, password: String) async throws -> String { "stub-token" }
        func createUser(email: String, password: String) async throws -> String { "stub-token" }
        func getValidToken() async throws -> String { "stub-token" }
        func signOut() async {}
    }

    private var container: ModelContainer!
    private var manager: PodcastManager!
    private var admission: ScriptedAdmission!
    private let profileId = "paused-queue-profile"
    private let feedUrl = "https://example.com/paused-feed.xml"
    private let epUrl = "https://example.com/paused-ep-1.mp3"
    /// An observation time well in the past: whatever stamps the queue carries, "now" is not it.
    private let observedAt = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        manager = PodcastManager(modelContext: container.mainContext)
        activateYourPodsTestProfile(id: profileId, on: manager)   // the paused profile is a YourPods one (audit 05.15)
        admission = ScriptedAdmission()
        manager.syncAdmission = admission
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        UserDefaults.standard.removeObject(forKey: "serverProfiles")
        try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: profileId))
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: appSupport.appendingPathComponent("pendingActionOutbox.json"))
        }
        manager = nil; admission = nil; container = nil
        try await super.tearDown()
    }

    /// The profile's client is refused by the gate, so the app runs as Vault with this profile still active.
    private func pauseTheProfile() {
        manager.setSyncClient(YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider()),
                              deviceId: "yourpods-device")
        XCTAssertTrue(manager.isSyncPaused, "precondition: the gate paused the profile")
        XCTAssertNil(manager.currentSyncClient, "precondition: no client is wired")
    }

    private func playAction(timestamp: Int, position: Int = 600) -> EpisodeAction {
        EpisodeAction(podcast: feedUrl, episode: epUrl, guid: "paused-guid-1", action: "play", timestamp: timestamp,
                      position: position, started: 0, total: 3600, device: InstallIdentity.installId)
    }

    // MARK: - Recorded while paused

    func test_aPositionMadeWhilePaused_isQueuedUnderThePausedProfile_withItsObservationStamp() async {
        pauseTheProfile()
        let stamp = Int(observedAt.timeIntervalSince1970)

        await manager.sendEpisodeAction(playAction(timestamp: stamp))

        let queued = manager.episodeActionSync.outbox.values.map { $0 }
        XCTAssertEqual(queued.count, 1, "nothing is lost while the profile is paused")
        XCTAssertEqual(queued.first?.profileId, profileId, "queued under the paused profile, so a resume of that profile sends it")
        XCTAssertEqual(queued.first?.action.timestamp, stamp, "queued with the stamp it was observed at, not the time it is queued")
    }

    func test_aCompletionMadeWhilePaused_isQueuedWithItsObservationStamp() {
        pauseTheProfile()

        manager.markEpisodeAsPlayed(podcastUrl: feedUrl, episodeGuid: "paused-guid-1", eventTime: observedAt, fallbackAudioUrl: epUrl)

        let pending = manager.episodeActionSync.completionOutbox["paused-guid-1"]
        XCTAssertNotNil(pending, "the completion is recorded for the resume")
        XCTAssertEqual(pending?.eventTime, observedAt, "with the time it was made, so event-time-wins keeps it harmless")
        XCTAssertEqual(pending?.episodeUrl, epUrl)
    }

    func test_aFinishedEpisodeWhilePaused_isQueuedByThePlayer() {
        pauseTheProfile()
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        player.podcastManager = manager
        let item = QueueItem(id: "paused-guid-1", title: "Paused", podcastTitle: "Show", audioUrl: epUrl, artworkUrl: nil,
                             durationSeconds: 3600, positionSeconds: 3590, podcastUrl: feedUrl, pubDate: nil)

        player.syncCompletedEpisodeToProServer(item, authoritativeDurationSec: 3600, reportedPositionSec: 3600)

        XCTAssertNotNil(manager.episodeActionSync.completionOutbox["paused-guid-1"],
                        "an episode that finishes while paused is not forgotten (the player has no client of its own now)")
    }

    // MARK: - Vault queues nothing

    /// NEGATIVE: Vault is no profile at all. Nothing is queued: there is no account for the plays to be replayed to.
    func test_vault_queuesNothing() async {
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        manager.setSyncClient(nil, deviceId: "local")
        XCTAssertFalse(manager.isSyncPaused)

        await manager.sendEpisodeAction(playAction(timestamp: Int(observedAt.timeIntervalSince1970)))
        manager.markEpisodeAsPlayed(podcastUrl: feedUrl, episodeGuid: "paused-guid-1", eventTime: observedAt, fallbackAudioUrl: epUrl)

        XCTAssertTrue(manager.episodeActionSync.outbox.isEmpty)
        XCTAssertTrue(manager.episodeActionSync.completionOutbox.isEmpty)
    }

    /// The control for the cases above: with a live client the same write queues exactly as before.
    func test_aLiveClient_queuesAsBefore() {
        admission.admit = true
        manager.setSyncClient(RecordingClient(), deviceId: "yourpods-device")
        XCTAssertNotNil(manager.currentSyncClient)
        XCTAssertFalse(manager.isSyncPaused)

        manager.episodeActionSync.enqueueOutboxAction(playAction(timestamp: Int(observedAt.timeIntervalSince1970)))

        XCTAssertEqual(manager.episodeActionSync.outbox.count, 1)
    }

    // MARK: - Resume replays them

    func test_theResume_sendsWhatWasQueued_withTheOriginalStamps() async {
        pauseTheProfile()
        let stamp = Int(observedAt.timeIntervalSince1970)
        await manager.sendEpisodeAction(playAction(timestamp: stamp))
        manager.markEpisodeAsPlayed(podcastUrl: feedUrl, episodeGuid: "paused-guid-1", eventTime: observedAt, fallbackAudioUrl: epUrl)
        let recording = RecordingClient()
        admission.admit = true
        let profile = ServerProfile(id: profileId, name: "Paused", baseUrl: "https://api.yourpods.app", username: "me@example.com",
                                    deviceId: "yourpods-device", profileType: .yourpodsPro)

        let result = manager.reconcileSyncAccess(activeProfile: profile) { _ in recording }
        XCTAssertEqual(result, .resumed)
        await manager.flushPendingEpisodeActions()
        await manager.drainCompletionOutbox(using: recording, baselines: nil)

        let uploaded = await recording.uploadedActions
        XCTAssertFalse(uploaded.isEmpty)
        XCTAssertEqual(Set(uploaded.map(\.timestamp)), [stamp], "the position goes out with the stamp it was observed at")
        let playbacks = await recording.playbacks
        XCTAssertEqual(playbacks.count, 1)
        XCTAssertEqual(playbacks.first?.completed, true)
        XCTAssertEqual(playbacks.first?.clientUpdatedAt, observedAt, "and the completion with the time it was made")
        XCTAssertTrue(manager.episodeActionSync.outbox.isEmpty)
        XCTAssertTrue(manager.episodeActionSync.completionOutbox.isEmpty)
    }
}

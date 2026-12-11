import XCTest
import SwiftData
@testable import YourPods

/// TDD tests for suppressing the "Sync Error" banner when sync is cancelled
/// due to an expected app lifecycle transition (foreground → background).
///
/// Root cause: `foregroundSyncTask?.cancel()` in `scenePhase == .background`
/// propagates to in-flight URLSession calls, which throw `URLError(.cancelled)`.
/// The error flows through `translateNetworkError` → `connectionFailed` →
/// `lastSyncError` → red banner visible to the user. The cancellation is an
/// expected lifecycle event, not a real connectivity failure.
///
/// Fix: Detect task cancellation and suppress the error banner.
@MainActor
final class SyncCancellationBannerTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private let testProfileId = "test-profile-cancel-banner"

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
        settingsManager = SettingsManager()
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
        ]
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    }

    // MARK: - translateNetworkError must classify URLError.cancelled

    /// When a URLSession task is cancelled (code -999), translateNetworkError must
    /// produce a `.requestCancelled` error, NOT a `.connectionFailed` error.
    /// The cancelled error code means the Task was cancelled by the app — not that
    /// the network is unreachable.
    func test_translateNetworkError_classifiesCancelledAsRequestCancelled() async {
        let client = YourPodsProClient(
            baseUrl: "https://sync.yourpods.app",
            authProvider: TokenOnlyAuthProvider()
        )
        let cancelledError = URLError(.cancelled)

        let translated = await client.testTranslateNetworkError(cancelledError, path: "/test")

        // The error should be .requestCancelled, not .connectionFailed
        switch translated {
        case .requestCancelled:
            break  // ✅ Expected
        default:
            XCTFail("Expected .requestCancelled, got: \(translated)")
        }
    }

    /// URLError.cancelled's errorDescription should NOT contain "Could not connect"
    /// since it's not a connectivity issue.
    func test_requestCancelled_errorDescription_doesNotMentionConnectivity() {
        let error = YourPodsProError.requestCancelled
        let description = error.errorDescription ?? ""
        XCTAssertFalse(description.contains("Could not connect"),
                       "Cancelled errors must not claim connectivity failure — got: \(description)")
    }

    // MARK: - syncSubscriptionsWithRecovery suppresses cancellation

    /// When subscription sync throws URLError.cancelled (because the foreground task
    /// was cancelled on backgrounding), lastSyncError must NOT be set.
    /// The user should not see a red "Sync Error" banner for an expected lifecycle event.
    func test_syncSubscriptionsWithRecovery_doesNotSetLastSyncError_onCancellation() async {
        let spy = CancellingSubscriptionSpy()
        manager.setSyncClient(spy, deviceId: "test-device")

        _ = await manager.syncSubscriptionsWithRecovery()

        XCTAssertNil(manager.lastSyncError,
                     "lastSyncError must be nil when sync was cancelled — the banner should not appear")
    }

    /// When subscription sync throws a REAL error (e.g. .connectionFailed),
    /// lastSyncError MUST still be set — we don't want to suppress real errors.
    func test_syncSubscriptionsWithRecovery_setsLastSyncError_onRealError() async {
        let spy = FailingSubscriptionSpy()
        manager.setSyncClient(spy, deviceId: "test-device")

        _ = await manager.syncSubscriptionsWithRecovery()

        XCTAssertNotNil(manager.lastSyncError,
                        "lastSyncError must be set for real errors — only cancellations are suppressed")
    }

    // MARK: - The empty-library retry respects cancellation

    /// `syncSubscriptionsWithRecovery` retries once, after a 2s delay, when the library
    /// is empty. The app cancels the foreground sync on backgrounding — which lands
    /// during that delay far more often than anywhere else, because the delay is by far
    /// the longest thing in the function. Nothing checked for it: the retry went out
    /// under cancellation, came back `URLError(.cancelled)`, and that replaced the
    /// genuine error already recorded from the first attempt. The banner then told the
    /// user their sync had been "cancelled" instead of naming the failure that had
    /// actually happened.
    func test_emptyLibraryRetry_doesNotRunOrRelabelTheError_whenCancelledDuringTheDelay() async {
        let spy = RetryCountingSubscriptionSpy(errors: [
            URLError(.notConnectedToInternet),
            URLError(.cancelled),
        ])
        manager.setSyncClient(spy, deviceId: "test-device")

        let task = Task { await self.manager.syncSubscriptionsWithRecovery() }

        // Wait for attempt 1 to fail and record its error — that puts the sync inside
        // the retry delay, which is the window this test is about. Polling, never
        // sleeping: cancelling before the catch has run would exercise the outer
        // cancellation guard instead of the retry.
        let recorded = await poll { self.manager.lastSyncError != nil }
        XCTAssertTrue(recorded, "Attempt 1 must record its error before the retry delay")

        task.cancel()
        _ = await task.value

        let attempts = await spy.pullCount
        XCTAssertEqual(attempts, 1,
                       "A cancelled sync must not send the retry — cancellation means stop, not try again")
        XCTAssertEqual(manager.lastSyncError, URLError(.notConnectedToInternet).localizedDescription,
                       "The genuine failure must stand; a cancellation must not overwrite it")
    }

    /// The retry can also come back cancelled without this task being cancelled:
    /// `cancelActiveSync()` cancels the tracked inner sync task through its registry,
    /// leaving `Task.isCancelled` false out here. The retry's catch must recognise a
    /// cancellation error the same way the outer catch already does.
    ///
    /// `pullCount == 2` is also the control for the test above: it proves this
    /// observation window does see a second attempt when one is made.
    func test_emptyLibraryRetry_doesNotRelabelTheError_whenTheRetryItselfIsCancelled() async {
        let spy = RetryCountingSubscriptionSpy(errors: [
            URLError(.notConnectedToInternet),
            URLError(.cancelled),
        ])
        manager.setSyncClient(spy, deviceId: "test-device")

        _ = await manager.syncSubscriptionsWithRecovery()

        let attempts = await spy.pullCount
        XCTAssertEqual(attempts, 2, "Without cancellation the retry must still be sent")
        XCTAssertEqual(manager.lastSyncError, URLError(.notConnectedToInternet).localizedDescription,
                       "A cancelled retry must not replace the genuine error with 'cancelled'")
    }

    /// The other half of the rule that replaced the original requirement.
    ///
    /// The original requirement was `lastSyncError == nil` after a cancelled retry, which is
    /// unreachable without erasing the genuine error; the substituted rule is *a
    /// cancellation must not relabel the error*. That rule has two directions, and
    /// replacing a requirement raises the bar rather than lowering it — so the second direction
    /// is pinned here: a retry that fails for a **genuine** reason must report **its own**
    /// reason, not the first attempt's. Without this the suite cannot tell the shipped
    /// fix from a retry catch that reports nothing at all: both existing cases script a
    /// cancellation second, and the pre-existing real-error test scripts the same error
    /// twice, so neither can see the difference.
    func test_emptyLibraryRetry_reportsTheRetrysOwnError_whenItFailsGenuinely() async {
        let spy = RetryCountingSubscriptionSpy(errors: [
            URLError(.notConnectedToInternet),
            URLError(.badServerResponse),
        ])
        manager.setSyncClient(spy, deviceId: "test-device")

        _ = await manager.syncSubscriptionsWithRecovery()

        let attempts = await spy.pullCount
        XCTAssertEqual(attempts, 2, "The retry must be sent when nothing was cancelled")
        XCTAssertEqual(manager.lastSyncError, URLError(.badServerResponse).localizedDescription,
                       "A genuine retry failure must be reported, and must replace the first attempt's error")
    }

    /// Yield-based wait — never a real-time sleep (the project bans those in tests).
    private func poll(iterations: Int = 2_000, until condition: () -> Bool) async -> Bool {
        for _ in 0..<iterations {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    // MARK: - GPodderSyncOrchestrator suppresses cancellation in episode action catch

    /// When episode action sync throws due to cancellation in the gPodder orchestrator,
    /// lastSyncError must NOT be set.
    func test_gPodderOrchestrator_doesNotSetLastSyncError_onCancelledEpisodeActions() async {
        let spy = CancellingEpisodeActionSpy()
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

        XCTAssertNil(manager.lastSyncError,
                     "gPodder orchestrator must not surface cancelled errors in the banner")
    }

    // MARK: - ProSyncOrchestrator suppresses cancellation in episode action catch

    /// When episode action sync throws due to cancellation in the Pro orchestrator,
    /// lastSyncError must NOT be set.
    func test_proOrchestrator_doesNotSetLastSyncError_onCancelledEpisodeActions() async {
        let spy = CancellingEpisodeActionSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: spy)

        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        XCTAssertNil(manager.lastSyncError,
                     "Pro orchestrator must not surface cancelled errors in the banner")
    }

    // MARK: - End-to-end: foreground task cancellation does not produce banner

    /// Simulates the real scenario: a foreground sync task is cancelled mid-flight.
    /// The subscription sync throws URLError.cancelled. The banner must not appear.
    func test_refreshAndSync_inCancelledTask_doesNotSetLastSyncError() async {
        let spy = CancellingSubscriptionSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Simulate: start sync in a task and cancel it (like foregroundSyncTask?.cancel())
        let task = Task {
            _ = await manager.refreshAndSync(
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager
            )
        }
        // Give the task a moment to start, then cancel
        try? await Task.sleep(for: .milliseconds(10))
        task.cancel()
        _ = await task.value

        XCTAssertNil(manager.lastSyncError,
                     "Cancelling the foreground sync task must not produce a user-visible error banner")
    }
}

// MARK: - Stub AuthProvider for tests

private actor TokenOnlyAuthProvider: AuthProvider {
    func signIn(email: String, password: String) async throws -> String { "test-token" }
    func createUser(email: String, password: String) async throws -> String { "test-token" }
    func getValidToken() async throws -> String { "test-token" }
    func signOut() async {}
    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { "test@test.com" }
}

// MARK: - Spy: Subscription sync throws URLError.cancelled

/// Simulates a sync client whose subscription pull throws URLError.cancelled,
/// as happens when the foreground task is cancelled on backgrounding.
private actor CancellingSubscriptionSpy: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        throw URLError(.cancelled)
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

// MARK: - Spy: Subscription sync throws a real connection error

/// Simulates a sync client whose subscription pull throws a real connection error.
/// Used to verify that genuine errors ARE still surfaced in the banner.
private actor FailingSubscriptionSpy: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        throw URLError(.notConnectedToInternet)
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

// MARK: - Spy: counts subscription pulls, failing each with a scripted error

/// Fails every subscription pull with the next scripted error, and counts the
/// attempts — so a test can tell "the retry never went out" from "it went out and
/// came back cancelled" without sleeping.
private actor RetryCountingSubscriptionSpy: SyncClient {
    private(set) var pullCount = 0
    private let errors: [any Error]

    init(errors: [any Error]) {
        self.errors = errors
    }

    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        pullCount += 1
        throw errors[min(pullCount, errors.count) - 1]
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

// MARK: - Spy: Episode action sync throws URLError.cancelled

/// Simulates a sync client where episode action upload/get throws cancelled.
/// Subscription sync succeeds, but episode action sync fails with cancellation.
private actor CancellingEpisodeActionSpy: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        throw URLError(.cancelled)
    }

    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] {
        throw URLError(.cancelled)
    }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

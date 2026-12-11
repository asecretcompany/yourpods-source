import XCTest
import SwiftData
@testable import YourPods

/// Regression tests for PlayerManager.markQueuedEpisodeAsPlayed(_:) → durable completion outbox.
///
/// Root cause guarded: `markQueuedEpisodeAsPlayed` delegates to
/// `PodcastManager.markEpisodeAsPlayed(podcastUrl:episodeGuid:)`, which (since the outbox landed)
/// enqueues a `PendingCompletion` in the durable outbox when a sync client is present.
/// This file locks down that delegation so a future refactor cannot silently break it.
@MainActor
final class MarkQueuedEpisodeAsPlayedTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeQueueItem(
        guid: String,
        podcastUrl: String = "https://example.com/feed.xml"
    ) -> QueueItem {
        QueueItem(
            id: guid,
            title: "Episode \(guid)",
            podcastTitle: "Test Podcast",
            audioUrl: "https://example.com/\(guid).mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 0,
            podcastUrl: podcastUrl,
            pubDate: nil
        )
    }

    // MARK: - Regression: mark-played propagates to the durable outbox

    /// GIVEN a PlayerManager wired to a PodcastManager that has a sync client,
    /// WHEN markQueuedEpisodeAsPlayed is called for a queued episode,
    /// THEN the episode guid appears in pendingCompletionGuids() — proving the durable
    /// outbox path fired and will survive App Check 403 / network failure.
    func test_markQueuedEpisodeAsPlayed_enqueuesCompletionInOutbox() async throws {
        // GIVEN
        let podcastManager = PodcastManager(modelContext: context)
        let previousID = UserDefaults.standard.object(forKey: "activeProfileId")
        let previousProfiles = UserDefaults.standard.object(forKey: "serverProfiles")
        let profile = ServerProfile(id: "test-queued-completion-\(UUID())", name: "Completion test",
            baseUrl: "https://sync.example.test", username: "test", deviceId: "test-device-b5", profileType: .yourpodsPro)
        UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        UserDefaults.standard.set(profile.id, forKey: "activeProfileId")
        defer {
            UserDefaults.standard.set(previousID, forKey: "activeProfileId")
            UserDefaults.standard.set(previousProfiles, forKey: "serverProfiles")
        }
        podcastManager.settingsManager = SettingsManager()   // the YourPods profile above decides the completion (audit 05.15)
        let stubClient = MarkQueuedEpisodeStubSyncClient()
        podcastManager.setSyncClient(stubClient, deviceId: "test-device-b5")

        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        let playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager

        let guid = "ep-b5-regression"
        let item = makeQueueItem(guid: guid)
        audioManager.appendToQueue([item])

        XCTAssertFalse(podcastManager.pendingCompletionGuids().contains(guid),
                       "Precondition: guid must NOT be in outbox before marking played")

        // WHEN
        let marked = await playerManager.markQueuedEpisodeAsPlayed(item).value
        XCTAssertTrue(marked)

        // THEN
        let guids = podcastManager.pendingCompletionGuids()
        XCTAssertTrue(guids.contains(guid),
                      "markQueuedEpisodeAsPlayed must enqueue a durable completion for the episode guid")
    }

    /// GIVEN a PlayerManager with NO sync client (Vault mode),
    /// WHEN markQueuedEpisodeAsPlayed is called,
    /// THEN the episode guid does NOT appear in pendingCompletionGuids() — no outbox entry for Vault.
    func test_markQueuedEpisodeAsPlayed_vaultMode_doesNotEnqueueCompletion() async throws {
        // GIVEN: no sync client set
        let podcastManager = PodcastManager(modelContext: context)
        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        let playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager

        let guid = "ep-vault-no-outbox"
        let item = makeQueueItem(guid: guid)
        audioManager.appendToQueue([item])

        // WHEN
        let marked = await playerManager.markQueuedEpisodeAsPlayed(item).value
        XCTAssertTrue(marked)

        // THEN: outbox must be empty — Vault users have no Pro server to push to
        let guids = podcastManager.pendingCompletionGuids()
        XCTAssertFalse(guids.contains(guid),
                       "Vault mode must not enqueue a completion (no Pro server)")
    }

    /// GIVEN a PlayerManager with nil podcastManager,
    /// WHEN markQueuedEpisodeAsPlayed is called,
    /// THEN it is a safe no-op (no crash).
    func test_markQueuedEpisodeAsPlayed_nilPodcastManager_isNoOp() async throws {
        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        let playerManager = PlayerManager(audioManager: audioManager)
        // podcastManager left nil

        let item = makeQueueItem(guid: "ep-nil-manager")
        audioManager.appendToQueue([item])

        // Must not crash
        playerManager.markQueuedEpisodeAsPlayed(item)
        XCTAssertTrue(audioManager.queue.isEmpty,
                      "Item must be removed from queue even when podcastManager is nil")
    }

    /// Scenario: user marks the PLAYING episode as played with a next episode queued.
    /// The advance path must still enqueue a durable completion (via
    /// handleEpisodeCompleted → syncCompletedEpisodeToProServer), even though
    /// markEpisodeAsPlayed is no longer called on this branch.
    func test_markCurrentEpisodeAsPlayed_withQueue_enqueuesCompletionViaPipeline() async throws {
        // GIVEN: Pro-style sync clients on BOTH managers (the pipeline's outbox
        // enqueue is gated on PlayerManager.syncClient, the enqueue itself goes
        // through PodcastManager.enqueueCompletion)
        let podcastManager = PodcastManager(modelContext: context)
        // Completions queue only for a YourPods profile (audit 05.15).
        let profileId = "test-queued-completion-advance"
        activateYourPodsTestProfile(id: profileId, on: podcastManager)
        defer {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
            UserDefaults.standard.removeObject(forKey: "serverProfiles")
            try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: profileId))
        }
        let stubClient = MarkQueuedEpisodeStubSyncClient()
        podcastManager.setSyncClient(stubClient, deviceId: "test-device-advance")

        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        let playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager
        playerManager.setSyncClient(stubClient, deviceId: "test-device-advance")

        let playing = makeQueueItem(guid: "ep-advance-playing")
        let next = makeQueueItem(guid: "ep-advance-next")
        audioManager.currentItem = playing
        audioManager.appendToQueue([next])
        audioManager.isPlaying = true

        // WHEN
        playerManager.markCurrentEpisodeAsPlayed()

        // THEN: queue advanced AND the played episode's completion is durably enqueued
        let advanced = await pollUntil { audioManager.currentItem?.id == "ep-advance-next" }
        XCTAssertTrue(advanced, "Precondition: the advance must occur")
        XCTAssertTrue(podcastManager.pendingCompletionGuids().contains("ep-advance-playing"),
                      "Advance path must enqueue a durable completion for the played episode")
        XCTAssertFalse(podcastManager.pendingCompletionGuids().contains("ep-advance-next"),
                       "The NEXT episode must not be marked completed")
    }
}

// MARK: - views-player-2: the other Remove & Mark Played routes keep the row's audio URL

/// An Up Next row with no stored Episode (server-adopted, a remote preview, a drag from search) has only its
/// own `audioUrl`. A mark-played that does not pass it sends the completion with an empty episode URL, which
/// is dropped, so the row leaves Up Next and the episode is never marked played anywhere.
@MainActor
final class RemoveAndMarkPlayedAudioUrlTests: XCTestCase {
    private var container: ModelContainer!

    override func setUp() async throws {
        try await super.setUp()
        container = try! ModelContainer(for: Podcast.self, Episode.self,
                                        configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    override func tearDown() async throws {
        container = nil
        try await super.tearDown()
    }

    /// The detail sheet's Played button on a transient episode (opened from a queue row's Details or a note)
    /// goes through `EpisodeDetailSheetHelper.markPlayed`, with no stored row to read the audio URL from.
    func test_detailSheetPlayed_onAnEpisodeWithNoStoredRow_enqueuesTheCompletion() {
        let podcastManager = PodcastManager(modelContext: container.mainContext)
        // Completions queue only for a YourPods profile (audit 05.15).
        let profileId = "test-queued-completion-transient"
        activateYourPodsTestProfile(id: profileId, on: podcastManager)
        defer {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
            UserDefaults.standard.removeObject(forKey: "serverProfiles")
            try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: profileId))
        }
        podcastManager.setSyncClient(MarkQueuedEpisodeStubSyncClient(), deviceId: "test-device")
        let playerManager = PlayerManager(audioManager: AudioManager())
        playerManager.podcastManager = podcastManager
        let item = QueueItem(id: "ep-transient", title: "Transient", podcastTitle: "Pod",
                             audioUrl: "https://example.com/transient.mp3", artworkUrl: nil,
                             durationSeconds: 600, positionSeconds: 0,
                             podcastUrl: "https://example.com/feed.xml", pubDate: nil)
        let episode = try! XCTUnwrap(EpisodeDetailSheetHelper.transientEpisode(fromQueueItem: item, guid: item.id))

        EpisodeDetailSheetHelper.markPlayed(episode, player: playerManager, podcast: podcastManager)

        XCTAssertTrue(podcastManager.pendingCompletionGuids().contains("ep-transient"),
                      "a completion with an empty episode URL is dropped by the outbox; the sheet must pass the episode's own")
    }

    /// Both Up Next removal routes for the Remove & Mark as Played preference (the row's swipe / menu path and
    /// the Always Ask dialog) must reach `markQueuedEpisodeAsPlayed`, the one route that sends the tombstone and
    /// the audio-URL fallback. A direct `podcastManager.markEpisodeAsPlayed(` drops both. The view cannot be
    /// driven from XCTest, so this scans the source, as `CarPlayQueueTapWiringTests` does.
    func test_queueView_neverMarksAQueuedRowPlayedThroughThePodcastManagerDirectly() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent(); root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/QueueView.swift"),
                                encoding: .utf8)
        let code = source.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        XCTAssertFalse(code.contains("podcastManager.markEpisodeAsPlayed("),
                       "an Up Next row marked played this way loses the audio URL and the server tombstone")
        XCTAssertGreaterThanOrEqual(code.components(separatedBy: "playerManager.markQueuedEpisodeAsPlayed(item)").count - 1, 4,
                                    "context menu, VoiceOver action, the removal preference and the Always Ask dialog")
    }
}

// MARK: - Stub sync client (minimal conformance — all defaults used where possible)

private actor MarkQueuedEpisodeStubSyncClient: SyncClient {
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: [], droppedItems: [])
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

/// Poll until `condition` is true or `timeout` elapses, yielding to the main actor
/// between checks. No real-time sleeps — the advance Task runs on the main actor,
/// and playEpisode sets currentItem in its synchronous prefix, so a few yields
/// are enough on the happy path.
@MainActor
fileprivate func pollUntil(
    timeout: TimeInterval = 2.0,
    _ condition: () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        await Task.yield()
    }
    return condition()
}

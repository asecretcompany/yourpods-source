import XCTest
import SwiftData
@testable import YourPods

/// Tests that marking episodes as played pushes `completed: true` to the Pro
/// playback endpoint, enabling cross-device sync.
///
/// Root cause: `PodcastManager.markEpisodeAsPlayed()` sent a gPodder-style
/// `EpisodeAction` but never called `syncClient.syncPlayback(completed: true)`.
/// Other devices never saw the completion.
@MainActor
final class EpisodeCompletionSyncTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let testProfileId = "test-profile-completion-sync"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)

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
        // Completions are queued only for a YourPods profile (audit 05.15); the spy is not a `YourPodsProClient`.
        manager.settingsManager = SettingsManager()
    }

    override func tearDown() async throws {
        clearTestDefaults()
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    /// Polls a condition that has to read an actor (the sync-client spy), instead of
    /// a fixed `Task.sleep` — see repo convention against real-time sleeps in tests.
    private func pollUntilAsync(
        timeout: TimeInterval = 4.0,
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while await !condition() && Date() < deadline { await Task.yield() }
        return await condition()
    }

    private func clearTestDefaults() {
        let keys = [
            "activeProfileId",
            "serverProfiles",
            "episodeActionMap",
            "savedQueue",
            "savedCurrentItem",
            "savedCurrentPosition",
            "subscriptionUrls_\(testProfileId)",
            "lastEpisodeActionSync_\(testProfileId)",
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Test 1: markEpisodeAsPlayed sends syncPlayback(completed: true)

    /// When the user manually marks an episode as played, the Pro server must
    /// receive `syncPlayback(completed: true)` so other devices see the completion.
    func test_markAsPlayed_sendsSyncPlaybackCompleted() async throws {
        // GIVEN: A podcast with an episode, and a Pro sync client
        let podcast = Podcast(url: "https://example.com/feed", title: "Test Podcast")
        context.insert(podcast)
        let episode = Episode(
            guid: "ep-1",
            title: "Episode 1",
            audioUrl: "https://example.com/ep1.mp3",
            durationSeconds: 3600,
            podcast: podcast
        )
        context.insert(episode)
        try context.save()
        manager.loadSubscriptions()

        let spy = CompletionSyncSpy()
        manager.setSyncClient(spy, deviceId: "test-device")

        // WHEN: The episode is marked as played
        manager.markEpisodeAsPlayed(
            podcastUrl: "https://example.com/feed",
            episodeGuid: "ep-1"
        )

        // Completion now flows through the durable outbox; drain it to assert the eventual push.
        await manager.drainCompletionOutbox(using: spy, baselines: nil)

        // THEN: syncPlayback must have been called with completed: true
        let calls = await spy.syncPlaybackCalls
        let completedCall = calls.first { $0.completed == true }
        XCTAssertNotNil(completedCall,
                        "markEpisodeAsPlayed must send syncPlayback(completed: true) to the Pro server")
        XCTAssertEqual(completedCall?.episodeUrl, "https://example.com/ep1.mp3",
                       "completed: true must be sent for the correct episode URL")
        XCTAssertEqual(completedCall?.nowPlaying, false,
                       "nowPlaying must be false when marking as completed")
    }

    // MARK: - Test 2: markAllEpisodesAsPlayed sends syncPlayback(completed: true)

    /// When the user marks all episodes as played for a podcast, each unplayed
    /// episode must push `completed: true` to the Pro server.
    func test_markAllAsPlayed_sendsSyncPlaybackCompleted() async throws {
        // GIVEN: A podcast with 3 unplayed episodes
        let podcast = Podcast(url: "https://example.com/feed", title: "Test Podcast")
        context.insert(podcast)
        for i in 1...3 {
            let ep = Episode(
                guid: "ep-\(i)",
                title: "Episode \(i)",
                audioUrl: "https://example.com/ep\(i).mp3",
                durationSeconds: 3600,
                podcast: podcast
            )
            context.insert(ep)
        }
        try context.save()
        manager.loadSubscriptions()

        let spy = CompletionSyncSpy()
        manager.setSyncClient(spy, deviceId: "test-device")

        // WHEN: All episodes are marked as played
        guard let loadedPodcast = manager.subscriptions.first(where: { $0.url == "https://example.com/feed" }) else {
            XCTFail("Podcast not found in subscriptions")
            return
        }
        manager.markAllEpisodesAsPlayed(for: loadedPodcast)

        // Allow async Tasks to run
        try await Task.sleep(for: .milliseconds(500))

        // THEN: syncPlayback(completed: true) must be called for each episode
        let calls = await spy.syncPlaybackCalls
        let completedCalls = calls.filter { $0.completed == true }
        XCTAssertEqual(completedCalls.count, 3,
                       "markAllEpisodesAsPlayed must send completed: true for each of the 3 unplayed episodes, got \(completedCalls.count)")
    }

    // MARK: - Test 2a: the bulk push must record the baseline its ack earned

    /// The bulk path discarded the `syncPlayback` response, so no `accepted[].version`
    /// ever reached `PlaybackBaselineStore`. The single-episode twin
    /// (`EpisodeActionSyncService.drainCompletionOutbox`) already records it, and the
    /// comment there names the bug it fixed: "I marked an episode as played from ios
    /// and immediately got a sync conflict". The server's version advances on this
    /// write either way; if the device never learns it, its next versioned push
    /// carries a stale baseline, is refused, and persists as a `sync_conflicts` row.
    ///
    /// The protocol says the same thing outright: "Discarding the answer is what left
    /// every baseline stale from the first progress ping onward."
    func test_markAllAsPlayed_recordsTheAckVersionAsTheBaseline() async throws {
        let feed = "https://example.com/feed"
        let epUrl = "https://example.com/ep1.mp3"

        let podcast = Podcast(url: feed, title: "Test Podcast")
        context.insert(podcast)
        let ep = Episode(
            guid: "ep-1",
            title: "Episode 1",
            audioUrl: epUrl,
            durationSeconds: 3600,
            podcast: podcast
        )
        context.insert(ep)
        try context.save()
        manager.loadSubscriptions()

        // `playerManager` is weak — the local strong ref is what keeps it alive.
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        manager.playerManager = player

        let spy = CompletionSyncSpy()
        await spy.setStubResponse(ProPlaybackSyncResponse(
            count: 1,
            accepted: [.init(episodeUrl: epUrl, version: 7, completed: true)],
            conflicts: []
        ))
        manager.setSyncClient(spy, deviceId: "test-device")

        guard let loadedPodcast = manager.subscriptions.first(where: { $0.url == feed }) else {
            return XCTFail("Podcast not found in subscriptions")
        }
        manager.markAllEpisodesAsPlayed(for: loadedPodcast)

        let pushed = await pollUntilAsync { await !spy.syncPlaybackCalls.isEmpty }
        XCTAssertTrue(pushed, "the bulk path must push a syncPlayback call")

        let recorded = await pollUntilAsync {
            player.playbackBaselines.baseline(for: epUrl)?.syncedVersion == 7
        }
        XCTAssertTrue(recorded,
                      "the accepted ack's version must become this device's baseline; "
                      + "got \(String(describing: player.playbackBaselines.baseline(for: epUrl)))")
    }

    // MARK: - Test 2b: markAllEpisodesAsPlayed with an unknown duration must not zero the playhead

    /// Regression: `Episode.durationSeconds` is populated ONLY from
    /// `<itunes:duration>` in the RSS feed and is never backfilled from the loaded
    /// audio asset, so "feed declares no duration, user has listened 40 minutes" is
    /// a normal steady state. The bulk `EpisodeAction` built in
    /// `markEpisodesAsPlayed` used `episode.durationSeconds ?? 0` for both
    /// `position` and `total`, which pushed `positionSec: 0` to the Pro server via
    /// the batch `syncPlayback` call — erasing the user's real playhead. It must
    /// fall back to the last observed `listenedSeconds` instead, mirroring the
    /// single-episode completion path's `observedPosition` fallback.
    func test_markAllAsPlayed_withUnknownDuration_pushesObservedPositionNotZero() async throws {
        // GIVEN: A podcast with one unplayed episode whose feed never declared a
        // duration, but which the user has already listened to for 2400s (40 min).
        let podcast = Podcast(url: "https://example.com/feed", title: "Test Podcast")
        context.insert(podcast)
        let episode = Episode(
            guid: "ep-no-duration",
            title: "Episode No Duration",
            audioUrl: "https://example.com/ep-no-duration.mp3",
            durationSeconds: nil,
            podcast: podcast
        )
        episode.listenedSeconds = 2400
        context.insert(episode)
        try context.save()
        manager.loadSubscriptions()

        let spy = CompletionSyncSpy()
        manager.setSyncClient(spy, deviceId: "test-device")

        // WHEN: The podcast is bulk-marked as played
        guard let loadedPodcast = manager.subscriptions.first(where: { $0.url == "https://example.com/feed" }) else {
            XCTFail("Podcast not found in subscriptions")
            return
        }
        manager.markAllEpisodesAsPlayed(for: loadedPodcast)

        // THEN: syncPlayback must carry the observed playhead, never the 0 sentinel
        let landed = await pollUntilAsync { await !spy.syncPlaybackCalls.isEmpty }
        XCTAssertTrue(landed, "markAllEpisodesAsPlayed must push a syncPlayback call")

        let calls = await spy.syncPlaybackCalls
        let call = calls.first { $0.episodeUrl == "https://example.com/ep-no-duration.mp3" }
        XCTAssertNotEqual(call?.positionSec, 0,
                          "An unknown duration must not zero out the user's real playhead")
        XCTAssertEqual(call?.positionSec, 2400,
                       "Must push the last observed listenedSeconds when durationSeconds is nil")
    }

    // MARK: - Test 2c: eventTime must drive the completion timestamps, not receipt time

    /// Regression: when the Apple Watch reports a completion, it arrives over
    /// `transferUserInfo` — queued and NOT superseded, so an offline completion
    /// observed at (say) 10:00 can land on the phone hours later. Before this fix,
    /// `markEpisodeAsPlayed` hardcoded `Date()` for both the `EpisodeAction.timestamp`
    /// and the `PendingCompletion.eventTime`, stamping the completion with the
    /// phone's receipt time instead of the watch's observed time — a later push (e.g.
    /// a relisten genuinely started on web) could be wrongly outranked. Per
    /// The sync contract, `clientUpdatedAt` must be the OBSERVED instant. The two
    /// timestamps must also agree with each other -- they were separately derived
    /// before this fix, which is how they could drift apart.
    func test_markAsPlayed_withEventTime_stampsTheObservedInstantNotReceiptTime() async throws {
        // GIVEN: A podcast with an episode, and a Pro sync client
        let podcast = Podcast(url: "https://example.com/feed", title: "Test Podcast")
        context.insert(podcast)
        let episode = Episode(
            guid: "ep-eventtime",
            title: "Episode EventTime",
            audioUrl: "https://example.com/ep-eventtime.mp3",
            durationSeconds: 3600,
            podcast: podcast
        )
        context.insert(episode)
        try context.save()
        manager.loadSubscriptions()

        let spy = CompletionSyncSpy()
        manager.setSyncClient(spy, deviceId: "test-device")

        // A fixed instant well in the past, simulating a completion the watch
        // observed during an offline run and only delivered to the phone later.
        let observedAt = Date(timeIntervalSince1970: 1_600_000_000)

        // WHEN: The completion is reported with an explicit eventTime (the watch bridge path)
        manager.markEpisodeAsPlayed(
            podcastUrl: "https://example.com/feed",
            episodeGuid: "ep-eventtime",
            eventTime: observedAt
        )

        // THEN: PendingCompletion.eventTime must be the observed instant, not "now".
        // enqueueCompletion runs synchronously inside markEpisodeAsPlayed (not inside
        // a Task), so this is safe to assert immediately.
        let pending = manager.episodeActionSync.completionOutbox["ep-eventtime"]
        XCTAssertEqual(pending?.eventTime, observedAt,
                       "PendingCompletion.eventTime must be the watch's observed time, not the phone's receipt time")

        // THEN: EpisodeAction.timestamp must agree with PendingCompletion.eventTime --
        // today they are separately derived, which is how they drift.
        let landed = await pollUntilAsync { self.manager.actionMap["ep-eventtime"] != nil }
        XCTAssertTrue(landed, "markEpisodeAsPlayed must record an EpisodeAction for the episode")
        let action = manager.actionMap["ep-eventtime"]
        XCTAssertEqual(action?.timestamp, Int(observedAt.timeIntervalSince1970),
                       "EpisodeAction.timestamp must be the observed instant, not Date() at push-build time")
    }

    // MARK: - Test 3: markEpisodePlayedLocally does NOT send completed

    /// When an episode is marked as played via sync reconciliation (fromSync: true),
    /// it must NOT send syncPlayback back — that would create an echo loop.
    func test_markAsPlayedLocally_doesNotSendCompleted() async throws {
        // GIVEN: A podcast with an episode, and a Pro sync client
        let podcast = Podcast(url: "https://example.com/feed", title: "Test Podcast")
        context.insert(podcast)
        let episode = Episode(
            guid: "ep-local",
            title: "Episode Local",
            audioUrl: "https://example.com/ep-local.mp3",
            durationSeconds: 3600,
            podcast: podcast
        )
        context.insert(episode)
        try context.save()
        manager.loadSubscriptions()

        let spy = CompletionSyncSpy()
        manager.setSyncClient(spy, deviceId: "test-device")

        // WHEN: The episode is marked as played locally (from sync)
        manager.markEpisodePlayedLocally(
            podcastUrl: "https://example.com/feed",
            episodeGuid: "ep-local"
        )

        // Allow async Tasks to settle
        try await Task.sleep(for: .milliseconds(300))

        // THEN: syncPlayback must NOT have been called
        let calls = await spy.syncPlaybackCalls
        XCTAssertTrue(calls.isEmpty,
                      "markEpisodePlayedLocally must NOT send syncPlayback — would cause echo loop, got \(calls.count) call(s)")
    }

    // MARK: - Audit 05.15: only YourPods profiles queue completions

    /// Only the Pro orchestrator and the bulk mark/undo drain the completion outbox. A gPodder profile's finish is the
    /// `play` at `position == total` it already sends; a queued completion there is never sent and never removed.
    func test_gPodderProfile_markAsPlayed_queuesNoCompletion() async throws {
        let gpodderId = "test-profile-completion-sync-gpodder-0515"
        let outboxFile = EpisodeActionSyncService.completionOutboxFileURL(forProfile: gpodderId)
        try? FileManager.default.removeItem(at: outboxFile)
        defer { try? FileManager.default.removeItem(at: outboxFile) }
        let profile = ServerProfile(id: gpodderId, name: "gPodder test account",
                                    baseUrl: "https://gpodder.example.test", username: "listener",
                                    deviceId: "test-device", profileType: .gpodder)
        UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        UserDefaults.standard.set(gpodderId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)
        let settings = SettingsManager()
        manager.settingsManager = settings
        XCTAssertEqual(settings.activeProfile?.profileType, .gpodder, "precondition: a gPodder profile")

        let podcast = Podcast(url: "https://example.com/feed", title: "Test Podcast")
        context.insert(podcast)
        context.insert(Episode(guid: "ep-1", title: "Episode 1", audioUrl: "https://example.com/ep1.mp3",
                               durationSeconds: 3600, podcast: podcast))
        try context.save()
        manager.loadSubscriptions()
        manager.setSyncClient(CompletionSyncSpy(), deviceId: "test-device")
        XCTAssertTrue(manager.recordsPlayStateForUpload, "precondition: a wired client")

        manager.markEpisodeAsPlayed(podcastUrl: "https://example.com/feed", episodeGuid: "ep-1")

        XCTAssertTrue(manager.episodeActionSync.completionOutbox.isEmpty, "no gPodder sync ever drains this queue")
    }
}

// MARK: - Spy SyncClient for Completion Sync Tests

/// Tracks all `syncPlayback` calls with their `completed` flag,
/// enabling assertions on whether `completed: true` was pushed.
actor CompletionSyncSpy: SyncClient {
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }
    var supportsPlaybackReconciliation: Bool { true }

    struct PlaybackCall {
        let podcastUrl: String
        let episodeUrl: String
        let episodeGuid: String?
        let positionSec: Double?
        let nowPlaying: Bool?
        let completed: Bool?
    }

    private(set) var syncPlaybackCalls: [PlaybackCall] = []

    /// What `syncPlayback` answers with. Defaults to `nil` — the "server does not
    /// answer with a per-episode outcome" case every other test in this file
    /// relies on — so setting it is opt-in and changes no existing expectation.
    private var stubResponse: ProPlaybackSyncResponse?

    func setStubResponse(_ response: ProPlaybackSyncResponse?) {
        stubResponse = response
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
        syncPlaybackCalls.append(PlaybackCall(
            podcastUrl: podcastUrl,
            episodeUrl: episodeUrl,
            episodeGuid: episodeGuid,
            positionSec: positionSec,
            nowPlaying: nowPlaying,
            completed: completed
        ))
        return stubResponse
    }

    // MARK: - Unused protocol stubs
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: items, droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func deleteQueueItem(episodeUrl: String) async throws {}
    func getCurrentPlayback() async throws -> ProPlaybackState? { nil }
}

// MARK: - Fixture: an active YourPods profile (audit 05.15)

/// Completions are queued only for a YourPods profile (`EpisodeActionSyncService.queuesCompletionsForUpload`), and a test
/// spy is not a `YourPodsProClient`, so a producer-level test of the Pro completion path needs the profile to say so.
/// Saves a YourPods profile under `id`, makes it the active one, and gives `manager` a `SettingsManager` that reads it.
/// The caller's tearDown removes `serverProfiles` and `activeProfileId`.
@MainActor
func activateYourPodsTestProfile(id: String, on manager: PodcastManager) {
    let profile = ServerProfile(id: id, name: "YourPods test account", baseUrl: "https://api.yourpods.app",
                                username: "test", deviceId: "test-device", profileType: .yourpodsPro)
    UserDefaults.standard.set(try? JSONEncoder().encode([profile]), forKey: "serverProfiles")
    UserDefaults.standard.set(id, forKey: "activeProfileId")
    manager.settingsManager = SettingsManager()
}

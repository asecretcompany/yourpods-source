/// Unified Playback Sync Tests — NowPlaying, Reconciliation, Cross-Device, Improvements
import SwiftData
import XCTest
@testable import YourPods

// MARK: - From NowPlayingSyncTests.swift

// MARK: - Model Encoding/Decoding Tests

/// Tests for the `nowPlaying` field added to ProPlaybackSyncRequest and ProPlaybackState.
final class NowPlayingSyncTests: XCTestCase {

    /// This class builds `PlayerManager`s, and `PlayerManager.init` calls
    /// `restoreQueue()` — so a queue any *other* test class left in
    /// `UserDefaults.standard` is adopted here as `currentItem`, and the
    /// no-op assertions below fail on a fixture this file never created.
    ///
    /// Every other class in this file already guards these keys; this one did
    /// not, which is why it fails intermittently depending on which sibling
    /// happens to share its process. Cleared on both sides so this class neither
    /// inherits pollution nor exports it. The four keys live in
    /// `clearAudioPersistenceDefaults()` (`AudioPersistenceTestSupport.swift`)
    /// so every class that touches the queue clears the same set.
    override func setUp() {
        super.setUp()
        clearAudioPersistenceDefaults()
    }

    override func tearDown() {
        clearAudioPersistenceDefaults()
        super.tearDown()
    }

    // MARK: - ProPlaybackSyncRequest Encoding

    func test_ProPlaybackSyncRequest_encodesNowPlayingTrue() throws {
        let request = ProPlaybackSyncRequest(
            podcastUrl: "https://example.com/feed",
            episodeUrl: "https://example.com/ep1.mp3",
            episodeGuid: "guid-1",
            positionSec: 300,
            durationSec: 3600,
            nowPlaying: true,
            completed: nil,
            deviceId: nil
        )
        
        let data = try JSONEncoder().encode(request)
        let dict = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        
        XCTAssertEqual(dict["nowPlaying"] as? Bool, true,
                       "nowPlaying: true must be encoded in the JSON payload")
    }
    
    func test_ProPlaybackSyncRequest_encodesNowPlayingFalse() throws {
        let request = ProPlaybackSyncRequest(
            podcastUrl: "https://example.com/feed",
            episodeUrl: "https://example.com/ep1.mp3",
            episodeGuid: nil,
            positionSec: 0,
            durationSec: nil,
            nowPlaying: false,
            completed: nil,
            deviceId: nil
        )
        
        let data = try JSONEncoder().encode(request)
        let dict = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        
        XCTAssertEqual(dict["nowPlaying"] as? Bool, false,
                       "nowPlaying: false must be encoded in the JSON payload")
    }
    
    func test_ProPlaybackSyncRequest_omitsNowPlayingWhenNil() throws {
        let request = ProPlaybackSyncRequest(
            podcastUrl: "https://example.com/feed",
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
        
        // When nil, the key should either be absent or null — not `false`
        // Codable encodes Optional as null by default; verify it's not `false`
        XCTAssertNil(dict["nowPlaying"] as? Bool,
                     "nowPlaying: nil should not encode as a boolean value")
    }
    
    // MARK: - ProPlaybackState Decoding
    
    func test_ProPlaybackState_decodesNowPlayingTrue() throws {
        let json = """
        {
            "podcastUrl": "https://example.com/feed",
            "episodeUrl": "https://example.com/ep1.mp3",
            "positionSec": 300,
            "nowPlaying": true
        }
        """.data(using: .utf8)!
        
        let state = try JSONDecoder().decode(ProPlaybackState.self, from: json)
        XCTAssertEqual(state.nowPlaying, true,
                       "nowPlaying: true must be decoded from server response")
    }
    
    func test_ProPlaybackState_decodesNowPlayingFalse() throws {
        let json = """
        {
            "podcastUrl": "https://example.com/feed",
            "episodeUrl": "https://example.com/ep1.mp3",
            "positionSec": 300,
            "nowPlaying": false
        }
        """.data(using: .utf8)!
        
        let state = try JSONDecoder().decode(ProPlaybackState.self, from: json)
        XCTAssertEqual(state.nowPlaying, false)
    }
    
    func test_ProPlaybackState_decodesNilWhenFieldMissing() throws {
        // Backward compat: server may not return nowPlaying field
        let json = """
        {
            "podcastUrl": "https://example.com/feed",
            "episodeUrl": "https://example.com/ep1.mp3",
            "positionSec": 300
        }
        """.data(using: .utf8)!
        
        let state = try JSONDecoder().decode(ProPlaybackState.self, from: json)
        XCTAssertNil(state.nowPlaying,
                     "Missing nowPlaying field must decode as nil for backward compat")
    }
    
    // MARK: - PlayerManager: syncNowPlayingToProServer
    
    @MainActor
    func test_syncNowPlayingToProServer_noOp_whenNoCurrentItem() {
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        
        // No current item — should not crash
        XCTAssertNil(audioManager.currentItem)
        playerManager.syncNowPlayingToProServer(nowPlaying: true)
        // No assertion needed — just verifying no crash
    }
    
    @MainActor
    func test_syncNowPlayingToProServer_noOp_whenNoProClient() {
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        let item = QueueItem(
            id: "ep-1", title: "Episode 1", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep1.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 300,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.currentItem = item
        
        // No sync client set — should not crash (gPodder/Vault mode)
        playerManager.syncNowPlayingToProServer(nowPlaying: true)
        // No assertion needed — verifying no crash for non-Pro users
    }
    
    @MainActor
    func test_syncNowPlayingToProServer_noOp_whenGPodderClient() {
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        let item = QueueItem(
            id: "ep-1", title: "Episode 1", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep1.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 300,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.currentItem = item
        
        // Set a gPodder client — nowPlaying sync should be no-op
        let gPodderClient = GPodderClient(baseUrl: "https://gpodder.example.com", username: "test", password: "pass", deviceId: "test-device")
        playerManager.setSyncClient(gPodderClient, deviceId: "test-device")
        
        playerManager.syncNowPlayingToProServer(nowPlaying: true)
        // No crash = pass. The method should silently skip for gPodder clients.
    }
    
    // MARK: - PlayerManager: restoreNowPlayingFromProServer
    
    @MainActor
    func test_restoreNowPlayingFromProServer_noOp_whenEpisodeAlreadyLoaded() async {
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        let item = QueueItem(
            id: "ep-existing", title: "Already Playing", podcastTitle: "Pod",
            audioUrl: "https://example.com/existing.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 500,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.currentItem = item
        
        // When an episode is already loaded, restore should be a no-op
        await playerManager.restoreNowPlayingFromProServer()
        
        XCTAssertEqual(audioManager.currentItem?.id, "ep-existing",
                       "Restore must not replace an already-loaded episode")
    }
    
    @MainActor
    func test_restoreNowPlayingFromProServer_noOp_whenNoProClient() async {
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        
        // No sync client — should complete without crash
        await playerManager.restoreNowPlayingFromProServer()
        
        XCTAssertNil(audioManager.currentItem,
                     "No episode should be loaded when there's no Pro client")
    }
    
    // MARK: - Staleness Guard
    
    func test_ProPlaybackState_updatedAt_recentIsNotStale() {
        // An updatedAt within 24h should be considered "recent"
        let recentDate = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600)) // 1 hour ago
        let state = ProPlaybackState(
            podcastUrl: "https://example.com/feed",
            episodeUrl: "https://example.com/ep1.mp3",
            episodeGuid: "guid-1",
            positionSec: 300,
            durationSec: 3600,
            title: "Episode 1",
            podcastTitle: "Pod",
            artUrl: nil,
            updatedAt: recentDate,
            nowPlaying: true,
            completed: nil,
            hidden: nil
        )
        
        XCTAssertEqual(state.nowPlaying, true)
        // The staleness check will be in PlayerManager logic, not the model itself
    }
}

// MARK: - From NowPlayingReconciliationTests.swift

/// Tests for `PlayerManager.reconcileNowPlayingWithServer()` — the cross-device
/// episode completion reconciliation added as ProSyncOrchestrator Step 5b.
///
/// Uses the server's `completed` flag as the single source of truth.
/// No client-side heuristics (95% threshold, action map, conflict strategy).
@MainActor
final class NowPlayingReconciliationTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private let testProfileId = "test-profile-reconcile"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        podcastManager = PodcastManager(modelContext: context)
        settingsManager = SettingsManager.withTestAccounts()
        downloadManager = DownloadManager()

        playerManager.podcastManager = podcastManager
        playerManager.settingsManager = settingsManager
        podcastManager.downloadManager = downloadManager
        podcastManager.settingsManager = settingsManager

        // Set up Pro profile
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
    }

    override func tearDown() async throws {
        clearTestDefaults()
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        podcastManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        let keys = [
            "activeProfileId",
            "serverProfiles",
            "episodeActionMap",
            "savedQueue",
            "savedCurrentItem",
            "savedCurrentPosition",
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

    // MARK: - Test 1: Server reports completed → mark played, advance

    /// When the server's current playback state has `completed: true`,
    /// the local episode should be marked as played and cleared from the player.
    func test_reconcile_serverCompleted_marksPlayedAndAdvances() async {
        let spy = ReconcileSpy()
        // Server returns a completed episode matching what's locally loaded
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-1.mp3",
            episodeGuid: "ep-1",
            positionSec: 3600,
            durationSec: 3600,
            title: "Episode 1",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: false,
            completed: true,
            hidden: nil
        ))

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Load a current episode
        audioManager.currentItem = makeQueueItem(id: "ep-1")

        await playerManager.reconcileNowPlayingWithServer()

        // The completed episode should be cleared
        XCTAssertNil(audioManager.currentItem,
                     "Completed episode must be cleared from the player")
    }

    // MARK: - Test 2: Server playing different episode → load server's, preserve local

    /// When the server's now-playing episode is different from the local one,
    /// load the server's episode but do NOT mark the local one as played.
    /// The local episode should remain in the queue for the user to resume later.
    func test_reconcile_serverDifferentEpisode_loadsServerEpisode() async {
        let spy = ReconcileSpy()
        // Server is playing a DIFFERENT episode
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-2.mp3",
            episodeGuid: "ep-2",
            positionSec: 120,
            durationSec: 1800,
            title: "Episode 2",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        ))

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Load a different current episode locally
        audioManager.currentItem = makeQueueItem(id: "ep-1")

        await playerManager.reconcileNowPlayingWithServer()

        // The server's episode should now be loaded
        XCTAssertEqual(audioManager.currentItem?.audioUrl, "https://example.com/ep-2.mp3",
                       "Server's now-playing episode must be loaded when different from local")
    }

    // MARK: - Test 2b: Server playing different episode → local NOT marked as played

    /// When the server has a different active episode, the local in-progress
    /// episode must NOT be marked as played. It should remain available in the
    /// queue for the user to resume later.
    func test_reconcile_serverDifferentEpisode_doesNotMarkLocalAsPlayed() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-2.mp3",
            episodeGuid: "ep-2",
            positionSec: 120,
            durationSec: 1800,
            title: "Episode 2",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        ))

        // Create and persist the local episode in SwiftData so we can check isPlayed
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        context.insert(podcast)
        let episode = Episode(
            guid: "ep-1",
            title: "Episode 1",
            audioUrl: "https://example.com/ep-1.mp3",
            podcast: podcast
        )
        episode.isPlayed = false
        episode.listenedSeconds = 120  // 2 minutes in
        context.insert(episode)
        try! context.save()

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-1", positionSeconds: 120)

        await playerManager.reconcileNowPlayingWithServer()

        // The local episode must NOT be marked as played
        let fetched = try! context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == "ep-1" }))
        XCTAssertFalse(fetched.first?.isPlayed ?? true,
                       "Local in-progress episode must NOT be marked as played when server has a different episode")
    }

    /// Applying server state is not the listener leaving an episode.
    ///
    /// The test above stages a local episode 2 minutes in, which is nowhere near any
    /// completion bar — so it cannot see the hazard this one exists for. `playEpisode` fires
    /// a completion for the outgoing episode when the listener leaves it near its end, and
    /// `reconcileNowPlayingWithServer` Case 2 reaches `playEpisode` **while applying pulled
    /// server state**. Without a suppression, a background refresh that adopts another
    /// device's now-playing episode would complete whatever this device was paused on and
    /// push `completed: true` — with nobody near the phone.
    ///
    /// The concrete harm is an un-complete undoing itself: another device deliberately
    /// un-completes an episode this one is paused near the end of, this device still holds
    /// the stale position, and its next background sync re-asserts the completion under a
    /// fresh stamp. The sync rules forbid exactly that, and Case 2's own doc comment
    /// has said "do NOT mark local as played" since long before the leave hook existed.
    ///
    /// **This test deliberately does NOT assert on `Episode.isPlayed`.** Staged at 95%, that
    /// flag comes back `true` on the unpatched code as well — measured with this exact
    /// fixture. Some pre-existing route marks it during a reconcile
    /// and it is not this change's; asserting on it here would dress a pre-existing behaviour
    /// up as a regression in the completion work. It is worth chasing separately.
    func test_reconcile_serverDifferentEpisode_doesNotFireTheLeaveHook() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-2.mp3",
            episodeGuid: "ep-2",
            positionSec: 120,
            durationSec: 1800,
            title: "Episode 2",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        ))

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Paused at 3420s of 3600 — 95%, past every completion bar the app has.
        audioManager.currentItem = makeQueueItem(id: "ep-1", positionSeconds: 3420, durationSeconds: 3600)
        audioManager.testableSetPlaybackState(position: 3420, duration: 3600)
        audioManager.isPlaying = false

        XCTAssertTrue(
            EpisodeCompletionRule.leavingImpliesCompletion(
                positionSeconds: 3420, durationSeconds: 3600,
                skipOutroSeconds: 0,
                completionRemainingSeconds: EpisodeCompletionRule.defaultCompletionRemainingSeconds
            ),
            "precondition: this position IS past the completion bar. Without it the assertion "
            + "below would hold for a reason unrelated to the guarantee"
        )

        var completedIds: [String] = []
        let original = audioManager.onEpisodeCompleted
        audioManager.onEpisodeCompleted = { completedIds.append($0.id); original?($0) }

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentItem?.id, "ep-2",
                       "precondition: the reconcile must actually have adopted the server's "
                       + "episode, or nothing here is exercising the path it claims to")
        XCTAssertEqual(completedIds, [],
                       "a reconcile adopting another device's episode must not fire the leave "
                       + "hook — nobody left anything, and the push would resurrect an "
                       + "un-complete from a stale position under a fresh stamp")
    }

    // MARK: - Test 2c: Server's row for a different episode is NOT now-playing → keep local

    /// `GET /playback/current` falls back to the newest *unfinished* row, marked
    /// `nowPlaying: false`, when no device is playing anything. That row is not a handoff —
    /// it is history. Switching to it walks a paused mini player back to an older episode:
    /// the other device finishes A, this device is paused on A (or on anything else), and
    /// the next sync replaces it with whatever B was last left half-heard.
    ///
    /// Case 0 (empty player) has always required `nowPlaying == true`; Case 2 must apply the
    /// same bar. A row that omits the field (`nil`) is not evidence of a live handoff either.
    ///
    /// One reconcile per test instance: a second reconcile on the same player, after the
    /// pre-fix code has already switched it, stalls inside the in-flight load and wedges the
    /// runner instead of going red. The `nowPlaying: true` switch is covered by
    /// `test_reconcile_serverDifferentEpisode_loadsServerEpisode`.
    func test_reconcile_serverDifferentEpisode_keepsLocal_whenTheRowIsAFallback() async {
        await assertReconcileKeepsLocal(serverNowPlaying: false,
            "fallback row (nowPlaying:false) must not replace the paused local episode")
    }

    func test_EDGE_reconcile_serverDifferentEpisode_keepsLocal_whenNowPlayingIsMissing() async {
        await assertReconcileKeepsLocal(serverNowPlaying: nil,
            "a row without nowPlaying is not evidence of a live handoff")
    }

    private func assertReconcileKeepsLocal(serverNowPlaying: Bool?, _ message: String,
                                           file: StaticString = #filePath, line: UInt = #line) async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-2.mp3",
            episodeGuid: "ep-2",
            positionSec: 120,
            durationSec: 1800,
            title: "Episode 2",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: serverNowPlaying,
            completed: false,
            hidden: nil
        ))
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-1")
        audioManager.isPlaying = false

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentItem?.audioUrl, "https://example.com/ep-1.mp3",
                       message, file: file, line: line)
    }

    // MARK: - A not-now-playing row this device's episode lost to

    /// `/playback/current` answers a `nowPlaying: false` fallback row when no device is playing.
    /// Normally that is history, and the paused mini player stays put. It is not history when the
    /// listener heard that episode MORE RECENTLY than the one loaded here: the web paused ep-2 and
    /// the flag cleared before this device was picked up, so the mini player kept ep-1, the last
    /// episode played here. The loaded episode's own row decides, read
    /// with `GET /playback/current?episodeUrl=`.
    ///
    /// One reconcile per test instance (see `assertReconcileKeepsLocal`).
    private static let epOneUrl = "https://example.com/ep-1.mp3"
    private static let epTwoUrl = "https://example.com/ep-2.mp3"
    private var hourAgo: Date { Date().addingTimeInterval(-3600) }
    private var tenMinutesAgo: Date { Date().addingTimeInterval(-600) }

    private static func wireTime(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// F: the fallback row the bare `/playback/current` answers, for `ep-2`.
    private func fallbackRow(stampedAt stamp: Date?, nowPlaying: Bool = false) -> ProPlaybackState {
        ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: Self.epTwoUrl,
            episodeGuid: "ep-2",
            positionSec: 900,
            durationSec: 1800,
            title: "Episode 2",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: Self.wireTime(stamp ?? tenMinutesAgo),
            nowPlaying: nowPlaying,
            completed: false,
            hidden: nil,
            clientUpdatedAt: stamp.map(Self.wireTime),
            version: 11
        )
    }

    /// L: the server's own row for the loaded `ep-1`, from the per-episode read.
    private func loadedEpisodeRow(stampedAt stamp: Date?) -> ProPlaybackState {
        ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: Self.epOneUrl,
            episodeGuid: "ep-1",
            positionSec: 42,
            durationSec: 3600,
            title: "Episode 1",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: Self.wireTime(stamp ?? hourAgo),
            nowPlaying: false,
            completed: false,
            hidden: nil,
            clientUpdatedAt: stamp.map(Self.wireTime),
            version: 5
        )
    }

    /// Connects `spy`, drains the login sync `setSyncClient` starts (so the reconcile under test is the
    /// only reader), then stages the situation: `/playback/current` answers `fallback`, the per-episode
    /// read answers `loadedRow`, and `ep-1` is loaded and paused on a fresh `AudioManager`, which has
    /// observed nothing. The baseline store is a temp file: the class's default is a real per-profile one.
    private func stageFallbackSituation(
        _ spy: ReconcileSpy, fallback: ProPlaybackState, loadedRow: ProPlaybackState?, loadsLocalEpisode: Bool = true
    ) async {
        let baselinesFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("baselines-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: baselinesFile) }
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselinesFile)

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value

        await spy.setCurrentPlaybackResponse(fallback)
        await spy.setPlaybackStateResponse(loadedRow)
        if loadsLocalEpisode {
            audioManager.currentItem = makeQueueItem(id: "ep-1", positionSeconds: 42)
        }
    }

    /// Polls (no sleeping) until the spy has recorded a per-episode read.
    private func awaitPlaybackStateRequest(_ spy: ReconcileSpy) async -> Bool {
        for _ in 0..<20_000 {
            if await !spy.playbackStateRequests.isEmpty { return true }
            await Task.yield()
        }
        return false
    }

    func test_fallbackRowIsNewer_table() {
        let t = ISO8601DateFormatter().date(from: "2026-10-22T10:00:00Z")!
        let rows: [(name: String, fallback: Date?, loadedRow: Date?, localObservation: Date?, expected: Bool)] = [
            ("noFallbackTime",        nil,                      t,   nil,                      false),
            ("noLoadedTime",          t,                        nil, nil,                      false),
            ("equal",                 t,                        t,   nil,                      false),
            ("older",                 t.addingTimeInterval(-60), t,  nil,                      false),
            ("newer",                 t.addingTimeInterval(60),  t,  nil,                      true),
            ("newerButObservedLater", t.addingTimeInterval(60),  t,  t.addingTimeInterval(120), false),
            ("newerObservedSame",     t.addingTimeInterval(60),  t,  t.addingTimeInterval(60),  false),
            ("newerObservedEarlier",  t.addingTimeInterval(60),  t,  t.addingTimeInterval(30),  true),
        ]
        for row in rows {
            XCTAssertEqual(
                PlayerManager.fallbackRowIsNewer(fallback: row.fallback, loadedRow: row.loadedRow,
                                                 localObservation: row.localObservation),
                row.expected, row.name)
        }
    }

    /// A row the server marks now-playing for ANOTHER episode takes the paused player (Case 2) only when
    /// its event time is no more than `SyncThresholds.remoteEventTimeSkewSeconds` older than this device's last local
    /// change. The event time is `clientUpdatedAt`, or `updatedAt` for a legacy row without one. A row with neither
    /// is not fresh. Case 2's adopts are pinned at the end of this class (`reconcileCase2`).
    func test_flaggedRowIsFresh_table() throws {
        let t = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-22T10:00:00Z"))
        let rows: [(name: String, client: Date?, updated: Date?, expected: Bool)] = [
            ("clientNewer",             t.addingTimeInterval(60),   nil,                        true),
            ("clientEqual",             t,                          nil,                        true),
            ("EDGE: clientAtSkew",      t.addingTimeInterval(-5),   nil,                        true),
            ("EDGE: clientPastSkew",    t.addingTimeInterval(-6),   nil,                        false),
            ("clientStale",             t.addingTimeInterval(-600), nil,                        false),
            ("clientStaleArrivalFresh", t.addingTimeInterval(-600), t,                          false),
            ("clientFreshArrivalStale", t,                          t.addingTimeInterval(-600), true),
            ("legacyFresh",             nil,                        t.addingTimeInterval(60),   true),
            ("EDGE: legacyAtSkew",      nil,                        t.addingTimeInterval(-5),   true),
            ("legacyStale",             nil,                        t.addingTimeInterval(-600), false),
            ("noStamp",                 nil,                        nil,                        false),
        ]
        for row in rows {
            XCTAssertEqual(
                PlayerManager.flaggedRowIsFresh(clientUpdatedAt: row.client, updatedAt: row.updated, localChange: t),
                row.expected, row.name)
        }
    }

    func test_Scenario_webListenedLater_flagCleared_phoneLoadsTheWebEpisodePaused() async {
        let spy = ReconcileSpy()
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: tenMinutesAgo),
                                     loadedRow: loadedEpisodeRow(stampedAt: hourAgo))

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.epTwoUrl,
                       "the episode listened to more recently must be loaded")
        XCTAssertFalse(audioManager.isPlaying, "the adopt loads paused: it never starts audio")
        XCTAssertEqual(audioManager.currentItem?.positionSeconds, 900, "at the place the web left it")
        XCTAssertTrue(audioManager.queue.contains { $0.id == "ep-1" },
                      "the episode this device was on goes back to the top of Up Next")
        let requests = await spy.playbackStateRequests
        XCTAssertEqual(requests, [Self.epOneUrl], "exactly one read, of the LOADED episode's row")
        XCTAssertEqual(playerManager.playbackBaselines.baseline(for: Self.epTwoUrl)?.syncedVersion, 11,
                       "adopting a row wholesale is an agreement: the CAS baseline must be recorded")
    }

    /// The adopt loads a `nowPlaying: false` row. Every path that would then claim the episode must stay quiet until
    /// the listener acts: the `onItemChanged` push (fire-and-forget), the next cycle's step-5d periodic push, and the
    /// `.background`/Quit flush. A claim turns a fallback row into a fresh now-playing row that every empty player adopts
    /// and revives a flag a later completion or web switch cleared.
    ///
    /// The awaited funnel calls are the deterministic check; the `onItemChanged` push is a fire-and-forget Task.
    private func epTwoClaims(_ spy: ReconcileSpy) async -> [ReconcileSpy.PlaybackSyncCall] {
        await spy.playbackSyncCalls.filter { $0.episodeUrl == Self.epTwoUrl && $0.nowPlaying == true }
    }

    func test_Scenario_aFallbackAdopt_claimsNothingUntilTheListenerActs() async throws {
        let spy = ReconcileSpy()
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: tenMinutesAgo),
                                     loadedRow: loadedEpisodeRow(stampedAt: hourAgo))
        await playerManager.reconcileNowPlayingWithServer()
        let adopted = try XCTUnwrap(audioManager.currentItem)
        XCTAssertEqual(adopted.audioUrl, Self.epTwoUrl, "precondition: the fallback row was adopted")

        // The Quit/.background flush: the adopt marks the item observed, so this path would claim it.
        await playerManager.syncObservedNowPlayingToProServer()?.value
        // Step 5d's periodic push, driven the way the orchestrator drives it.
        await playerManager.pushPlaybackWithCAS(
            item: adopted, positionSec: Double(adopted.positionSeconds), nowPlaying: true, completed: false,
            client: spy, eventTime: audioManager.playbackEventTimeForSync, attempt: 1)

        let claims = await epTwoClaims(spy)
        XCTAssertTrue(claims.isEmpty, "an adopted fallback row must not be re-claimed as now-playing: \(claims)")
    }

    func test_Scenario_aFallbackAdopt_thenTheListenerActs_claimsTheEpisode() async throws {
        let spy = ReconcileSpy()
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: tenMinutesAgo),
                                     loadedRow: loadedEpisodeRow(stampedAt: hourAgo))
        await playerManager.reconcileNowPlayingWithServer()
        let adopted = try XCTUnwrap(audioManager.currentItem)
        XCTAssertEqual(adopted.audioUrl, Self.epTwoUrl, "precondition: the fallback row was adopted")

        audioManager.seek(to: 900)   // a local playback event: the listener touched the adopted episode, where it already was

        await playerManager.pushPlaybackWithCAS(
            item: adopted, positionSec: 900, nowPlaying: true, completed: false,
            client: spy, eventTime: audioManager.playbackEventTimeForSync, attempt: 1)
        // At least one: the adopt's own fire-and-forget push may also run after the listener's event, and then goes out too.
        let claims = await epTwoClaims(spy)
        XCTAssertFalse(claims.isEmpty, "once the listener acts the claim goes out: \(claims)")
    }

    /// A characterization pin, the counterpart of the test above. A pause on the adopted, paused episode (Siri or the
    /// lock-screen command through `PlayerManager.pause()`, or the Watch's and a sleep timer's engine pause) changes no
    /// playback, so it stamps nothing and does not move `localPlaybackEvents`, the count the fallback adopt's withhold compares. It is not
    /// the listener acting on the episode: every claim path (`recordPause`'s heartbeat, the `.background`/Quit flush, step 5d)
    /// stays withheld. A seek or a play still releases it (above). Green by design; the idle-pause gate in `AudioManager.pause()` is
    /// what keeps it so.
    func test_Scenario_aFallbackAdopt_thenAnIdlePause_keepsTheClaimWithheld() async throws {
        let spy = ReconcileSpy()
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: tenMinutesAgo),
                                     loadedRow: loadedEpisodeRow(stampedAt: hourAgo))
        await playerManager.reconcileNowPlayingWithServer()
        let adopted = try XCTUnwrap(audioManager.currentItem)
        XCTAssertEqual(adopted.audioUrl, Self.epTwoUrl, "precondition: the fallback row was adopted")
        // The adopt loads paused and idle: with any of these true the pause below would be a real change, and would stamp.
        XCTAssertFalse(audioManager.isPlaying, "precondition: the adopt never starts audio")
        XCTAssertFalse(audioManager.wantsPlaybackForTest, "precondition: nothing means to play")
        XCTAssertFalse(audioManager.isInEpisodeTransition, "precondition: the load has finished")
        let eventsAtAdopt = audioManager.localPlaybackEvents

        let pauses: [(name: String, act: @MainActor (NowPlayingReconciliationTests) -> Void)] = [
            ("Siri / lock-screen pause through PlayerManager", { $0.playerManager.pause() }),
            ("Watch pause or sleep-timer expiry on the engine", { $0.audioManager.pause() }),
        ]
        for pause in pauses {
            pause.act(self)

            XCTAssertEqual(audioManager.localPlaybackEvents, eventsAtAdopt,
                           "[\(pause.name)] a pause that pauses nothing is not a local playback event")
            // The Quit/.background flush and step 5d's periodic push, driven the way the orchestrator drives them.
            await playerManager.syncObservedNowPlayingToProServer()?.value
            await playerManager.pushPlaybackWithCAS(
                item: adopted, positionSec: Double(adopted.positionSeconds), nowPlaying: true, completed: false,
                client: spy, eventTime: audioManager.playbackEventTimeForSync, attempt: 1)

            let claims = await epTwoClaims(spy)
            XCTAssertTrue(claims.isEmpty,
                          "[\(pause.name)] an idle pause is not the listener acting: the adopted fallback row stays unclaimed: \(claims)")
        }
    }

    func test_Scenario_aFallbackAdopt_isForgotten_whenAnotherEpisodeLoads() async throws {
        // The marker describes ONE load. Once another episode takes over, a later load of the same URL is not the adopt.
        let spy = ReconcileSpy()
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: tenMinutesAgo),
                                     loadedRow: loadedEpisodeRow(stampedAt: hourAgo))
        await playerManager.reconcileNowPlayingWithServer()
        let adopted = try XCTUnwrap(audioManager.currentItem)
        XCTAssertEqual(adopted.audioUrl, Self.epTwoUrl, "precondition: the fallback row was adopted")

        // A real local load of another episode: its stamp is the listener's act. Offline and at 0, so it neither reaches a host
        // nor waits on a seek.
        audioManager.networkMonitor = MockNetworkMonitor(isConnected: false)
        await audioManager.playEpisode(makeQueueItem(id: "ep-3", positionSeconds: 0), autoPlay: false)

        await playerManager.pushPlaybackWithCAS(
            item: adopted, positionSec: 900, nowPlaying: true, completed: false,
            client: spy, eventTime: audioManager.playbackEventTimeForSync, attempt: 1)
        let claims = await epTwoClaims(spy)
        XCTAssertFalse(claims.isEmpty, "a different episode loading ends the withholding: \(claims)")
    }

    /// Case 2's handoff is an adopt-only load. It loads another device's now-playing episode
    /// paused, and its claims re-sent a flag that device already holds, each one bumping the row's version under it, so the
    /// playing device's next versioned push was refused. It claims nothing until the listener acts here; then it claims as
    /// any episode does. The episode it replaced is still cleared (a pin: the clear goes out today too). A live handoff is
    /// fresh; the freshness rule declines a flag older than this device's last change.
    func test_Scenario_aNowPlayingHandoff_claimsNothingUntilTheListenerActs() async throws {
        let spy = ReconcileSpy()
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: Date(), nowPlaying: true), loadedRow: nil)
        await playerManager.reconcileNowPlayingWithServer()
        let adopted = try XCTUnwrap(audioManager.currentItem)
        XCTAssertEqual(adopted.audioUrl, Self.epTwoUrl, "precondition: the handoff was adopted")

        // The Quit/.background flush, then step 5d's periodic push driven the way the orchestrator drives it.
        await playerManager.syncObservedNowPlayingToProServer()?.value
        await playerManager.pushPlaybackWithCAS(
            item: adopted, positionSec: Double(adopted.positionSeconds), nowPlaying: true, completed: false,
            client: spy, eventTime: audioManager.playbackEventTimeForSync, attempt: 1)
        let withheld = await epTwoClaims(spy)
        XCTAssertTrue(withheld.isEmpty, "a handoff is another device's claim, not this one's to re-send: \(withheld)")

        audioManager.seek(to: 900)   // the listener acts on the adopted episode, where it already was
        await playerManager.pushPlaybackWithCAS(
            item: adopted, positionSec: 900, nowPlaying: true, completed: false,
            client: spy, eventTime: audioManager.playbackEventTimeForSync, attempt: 1)
        let claims = await epTwoClaims(spy)
        XCTAssertFalse(claims.isEmpty, "once the listener acts the claim goes out: \(claims)")

        var cleared = false
        for _ in 0..<20_000 {
            cleared = await spy.playbackSyncCalls.contains { $0.episodeUrl == Self.epOneUrl && $0.nowPlaying == false }
            if cleared { break }
            await Task.yield()
        }
        XCTAssertTrue(cleared, "the handoff still clears the episode this device had loaded, which it had not merely adopted")
    }

    func test_reconcile_fallbackRow_keepsLocal_whenTheLoadedRowIsAsNew() async {
        let spy = ReconcileSpy()
        let sameInstant = tenMinutesAgo   // one Date for both rows: the computed property reads the clock each time
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: sameInstant),
                                     loadedRow: loadedEpisodeRow(stampedAt: sameInstant))

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.epOneUrl,
                       "a loaded row stamped as late as the fallback is not older: keep local")
        let requests = await spy.playbackStateRequests
        XCTAssertEqual(requests, [Self.epOneUrl], "kept local AFTER reading the loaded row, not by an early return")
    }

    func test_reconcile_fallbackRow_keepsLocal_whenTheLoadedEpisodeHasNoServerRow() async {
        let spy = ReconcileSpy()
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: tenMinutesAgo), loadedRow: nil)

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.epOneUrl,
                       "no server row for the loaded episode means nothing to compare: keep local")
        let requests = await spy.playbackStateRequests
        XCTAssertEqual(requests, [Self.epOneUrl], "kept local AFTER reading the loaded row, not by an early return")
    }

    func test_reconcile_fallbackRow_keepsLocal_whenTheReadFails() async {
        let spy = ReconcileSpy()
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: tenMinutesAgo),
                                     loadedRow: loadedEpisodeRow(stampedAt: hourAgo))
        await spy.setPlaybackStateError(URLError(.timedOut))

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.epOneUrl,
                       "a failed per-episode read must leave the mini player alone")
        let requests = await spy.playbackStateRequests
        XCTAssertEqual(requests, [Self.epOneUrl], "kept local AFTER reading the loaded row, not by an early return")
    }

    func test_reconcile_fallbackRow_keepsLocal_whenThisDeviceObservedTheLoadedEpisodeLater() async {
        let spy = ReconcileSpy()
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: tenMinutesAgo),
                                     loadedRow: loadedEpisodeRow(stampedAt: hourAgo))
        // The server's stored row for ep-1 is an hour old, but this device saw ep-1 just now
        // (a seek, an adopt): its own observation outranks a row ten minutes old.
        audioManager.adoptRemotePosition(42, eventTime: Date())

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.epOneUrl,
                       "this device heard the loaded episode after the fallback row was written: keep local")
        let requests = await spy.playbackStateRequests
        XCTAssertEqual(requests, [Self.epOneUrl], "kept local AFTER reading the loaded row, not by an early return")
    }

    func test_reconcile_fallbackRow_changesNothing_whenPlaybackStartsDuringTheRead() async {
        let spy = ReconcileSpy()
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: tenMinutesAgo),
                                     loadedRow: loadedEpisodeRow(stampedAt: hourAgo))
        await spy.holdPlaybackState()
        let player = playerManager!
        let reconcile = Task { await player.reconcileNowPlayingWithServer() }
        let inFlight = await awaitPlaybackStateRequest(spy)
        XCTAssertTrue(inFlight, "precondition: the per-episode read is in flight")

        audioManager.isPlaying = true
        await spy.releasePlaybackState()
        await reconcile.value

        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.epOneUrl,
                       "an episode that started playing during the read must not be replaced")
    }

    /// A stream-recovery backoff or a stall holds `isPlaying` false while the player still MEANS to play
    /// (`intendsPlayback`). That intent rising inside the read is "the player changed during the read" too: the
    /// post-read check asks `loadedItemBusyReason`, not just `isPlaying` / `isInEpisodeTransition`. The Case 2
    /// entry guard only sees intent set before the read, so this is the one test that reaches the post-read check.
    func test_reconcile_fallbackRow_changesNothing_whenStreamRecoveryMeansToPlayDuringTheRead() async {
        let spy = ReconcileSpy()
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: tenMinutesAgo),
                                     loadedRow: loadedEpisodeRow(stampedAt: hourAgo))
        await spy.holdPlaybackState()
        let player = playerManager!
        let reconcile = Task { await player.reconcileNowPlayingWithServer() }
        let inFlight = await awaitPlaybackStateRequest(spy)
        XCTAssertTrue(inFlight, "precondition: the per-episode read is in flight")

        audioManager.setWantsPlaybackForTest(true)
        XCTAssertFalse(audioManager.isPlaying, "precondition: intent alone, the way a recovery backoff leaves the player")
        XCTAssertTrue(audioManager.intendsPlayback, "precondition: the player means to play")
        await spy.releasePlaybackState()
        await reconcile.value

        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.epOneUrl,
                       "an episode that means to play (stall or recovery) must not be replaced by the fallback row")
        XCTAssertNil(playerManager.playbackBaselines.baseline(for: Self.epTwoUrl),
                     "nothing was adopted, so no agreement was recorded")
    }

    func test_reconcile_fallbackRow_changesNothing_whenTheEpisodeChangesDuringTheRead() async {
        let spy = ReconcileSpy()
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: tenMinutesAgo),
                                     loadedRow: loadedEpisodeRow(stampedAt: hourAgo))
        await spy.holdPlaybackState()
        let player = playerManager!
        let reconcile = Task { await player.reconcileNowPlayingWithServer() }
        let inFlight = await awaitPlaybackStateRequest(spy)
        XCTAssertTrue(inFlight, "precondition: the per-episode read is in flight")

        audioManager.currentItem = makeQueueItem(id: "ep-3")
        await spy.releasePlaybackState()
        await reconcile.value

        XCTAssertEqual(audioManager.currentItem?.audioUrl, "https://example.com/ep-3.mp3",
                       "the read was about ep-1: its answer says nothing about the episode now loaded")
    }

    /// A moment of the SAME episode carries that episode's enclosure URL verbatim, so a paused moment
    /// started inside the read passes the "same audioUrl" check. Segment playback owns the player then
    /// (`isPlaylistPlaybackActive`), and an episode reconcile must not replace it.
    func test_reconcile_fallbackRow_changesNothing_whenPlaylistPlaybackStartsDuringTheRead() async {
        let spy = ReconcileSpy()
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: tenMinutesAgo),
                                     loadedRow: loadedEpisodeRow(stampedAt: hourAgo))
        await spy.holdPlaybackState()
        let player = playerManager!
        let reconcile = Task { await player.reconcileNowPlayingWithServer() }
        let inFlight = await awaitPlaybackStateRequest(spy)
        XCTAssertTrue(inFlight, "precondition: the per-episode read is in flight")

        let segmentId = QueueItem.playlistSegmentIdPrefix + "moment"
        audioManager.beginSegmentSession()
        audioManager.currentItem = QueueItem(
            id: segmentId, title: "Moment", podcastTitle: "Podcast", audioUrl: Self.epOneUrl, artworkUrl: nil,
            durationSeconds: 3600, podcastUrl: "https://example.com/feed.xml", pubDate: nil,
            privacyMode: false, startSec: 0, endSec: 90)
        XCTAssertTrue(playerManager.isPlaylistPlaybackActive, "precondition: segment playback owns the player")
        await spy.releasePlaybackState()
        await reconcile.value

        XCTAssertEqual(audioManager.currentItem?.id, segmentId,
                       "a moment started during the read must not be replaced by the fallback episode")
        XCTAssertNil(playerManager.playbackBaselines.baseline(for: Self.epTwoUrl),
                     "nothing was adopted, so no agreement was recorded")
    }

    func test_EDGE_reconcile_fallbackRowWithoutClientUpdatedAt_keepsLocal_andReadsNothing() async {
        let spy = ReconcileSpy()
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: nil),
                                     loadedRow: loadedEpisodeRow(stampedAt: hourAgo))

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.epOneUrl,
                       "a fallback row with no event time cannot be ordered: keep local")
        let requests = await spy.playbackStateRequests
        XCTAssertEqual(requests, [], "with no time on the fallback row there is nothing to compare, so no read")
    }

    func test_reconcile_emptyPlayer_fallbackRow_staysEmpty_andReadsNothing() async {
        let spy = ReconcileSpy()
        await stageFallbackSituation(spy, fallback: fallbackRow(stampedAt: tenMinutesAgo),
                                     loadedRow: loadedEpisodeRow(stampedAt: hourAgo), loadsLocalEpisode: false)

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertNil(audioManager.currentItem,
                     "an empty player takes only a now-playing row: the Case 0 rule is unchanged")
        let requests = await spy.playbackStateRequests
        XCTAssertEqual(requests, [], "an empty player has no loaded episode to read")
    }

    // MARK: - Test 2d: A completed row for ANOTHER episode never touches the loaded one

    /// A `completed: true` row is evidence about the episode it NAMES. The loaded episode is only
    /// finished when the row is its own: a finished row for another episode must not mark it played
    /// (defensive, since the server filters completed rows out of the bare
    /// `/playback/current`).
    ///
    /// It must not take either of the other roads out of the reconcile either. Falling through to
    /// Case 2 would LOAD a finished episode, and the per-episode read is the fallback adopt's,
    /// for a `nowPlaying: false` row that is not completed. Hence the empty request log and the
    /// unchanged queue, beside the loaded item itself.
    func test_reconcile_doesNotMarkLocalItemPlayed_whenServerCompletedRowIsDifferentEpisode() async {
        let spy = ReconcileSpy()
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        context.insert(podcast)
        let episode = Episode(
            guid: "ep-1",
            title: "Episode 1",
            audioUrl: "https://example.com/ep-1.mp3",
            podcast: podcast
        )
        episode.isPlayed = false
        context.insert(episode)
        try! context.save()

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value   // the login sync must not be the reader under test

        let rows: [(name: String, nowPlaying: Bool?)] = [
            ("nowPlaying false", false),
            ("nowPlaying true", true),
            ("nowPlaying absent", nil),
        ]
        for row in rows {
            episode.isPlayed = false
            audioManager.currentItem = makeQueueItem(id: "ep-1", positionSeconds: 120)
            audioManager.isPlaying = false
            let queueBefore = audioManager.queue.map(\.id)
            let requestsBefore = await spy.playbackStateRequests

            await playerManager.reconcileNowPlayingWithServer(preFetchedState: ProPlaybackState(
                podcastUrl: "https://example.com/feed.xml",
                episodeUrl: "https://example.com/ep-2.mp3",
                episodeGuid: "ep-2",
                positionSec: 1800,
                durationSec: 1800,
                title: "Episode 2",
                podcastTitle: "Podcast",
                artUrl: nil,
                updatedAt: ISO8601DateFormatter().string(from: Date()),
                nowPlaying: row.nowPlaying,
                completed: true,
                hidden: nil,
                clientUpdatedAt: Self.wireTime(Date())   // without a stamp the fallback road returns before its read
            ))

            XCTAssertEqual(audioManager.currentItem?.audioUrl, "https://example.com/ep-1.mp3",
                           "\(row.name): the loaded episode must stay loaded")
            XCTAssertEqual(audioManager.currentItem?.isPlayed, false,
                           "\(row.name): the loaded item must not be marked played")
            XCTAssertFalse(episode.isPlayed,
                           "\(row.name): the loaded episode's library row must not be marked played")
            XCTAssertEqual(audioManager.queue.map(\.id), queueBefore,
                           "\(row.name): nothing may be loaded or re-queued")
            let requests = await spy.playbackStateRequests
            XCTAssertEqual(requests, requestsBefore,
                           "\(row.name): a completed row must not reach the fallback's per-episode read")
        }
    }

    // MARK: - Test 3: Server returns nil → preserve current item (no-op)

    /// When the server has no active playback (nil response), the local
    /// episode must be preserved. Nil means "server has no state" — NOT
    /// "the current episode is completed."
    func test_reconcile_serverNil_preservesCurrentItem() async {
        let spy = ReconcileSpy()
        // Server returns nil — no active playback state
        await spy.setCurrentPlaybackResponse(nil)

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Load a current episode (2 minutes into a 60-minute episode)
        audioManager.currentItem = makeQueueItem(id: "ep-1", positionSeconds: 120, durationSeconds: 3600)

        await playerManager.reconcileNowPlayingWithServer()

        // The episode must be preserved — nil is not evidence of completion
        XCTAssertNotNil(audioManager.currentItem,
                        "Episode must NOT be cleared when server returns nil — nil ≠ completed")
        XCTAssertEqual(audioManager.currentItem?.id, "ep-1",
                       "The original episode must remain loaded")
    }

    // MARK: - Fix B: nil server state + already-played current → clear

    /// When the server returns nil BUT the current item's episode is already
    /// marked played locally (e.g. Fix A applied a server `completed` flag),
    /// the finished item must be cleared from the player — not preserved.
    /// (The existing unplayed-episode nil tests above must still preserve.)
    func test_reconcile_serverNil_clearsAlreadyPlayedCurrentItem() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(nil)

        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        context.insert(podcast)
        let episode = Episode(
            guid: "ep-done",
            title: "Done",
            audioUrl: "https://example.com/ep-done.mp3",
            podcast: podcast
        )
        episode.isPlayed = true
        context.insert(episode)
        try! context.save()
        podcastManager.subscriptions = [podcast]

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-done", positionSeconds: 3600, durationSeconds: 3600)

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertNil(audioManager.currentItem,
                     "A finished current item (already isPlayed) must be cleared when the server returns nil")
    }

    // MARK: - Fix D: local-stop paths clear the server now-playing (iOS→web)

    /// Waits for a fire-and-forget playback push to land on the spy.
    private func waitForPlaybackSync(_ spy: ReconcileSpy, timeout: TimeInterval = 2.0) async -> ReconcileSpy.PlaybackSyncCall? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let call = await spy.lastPlaybackSync { return call }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return await spy.lastPlaybackSync
    }

    /// Manual "Mark Played" must push completed:true / nowPlaying:false so the
    /// web mini player drops the episode (it previously only wrote a gPodder action).
    func test_markCurrentEpisodeAsPlayed_pushesCompletedToServer() async {
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        context.insert(podcast)
        let episode = Episode(guid: "ep-1", title: "Ep", audioUrl: "https://example.com/ep-1.mp3", podcast: podcast)
        context.insert(episode)
        try! context.save()
        podcastManager.subscriptions = [podcast]

        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        audioManager.currentItem = makeQueueItem(id: "ep-1")

        playerManager.markCurrentEpisodeAsPlayed()  // user-initiated (fromSync = false)

        // Completion now flows through the durable outbox; drain it to assert the eventual push.
        await podcastManager.drainCompletionOutbox(using: spy, baselines: nil)

        let call = await waitForPlaybackSync(spy)
        XCTAssertEqual(call?.episodeUrl, "https://example.com/ep-1.mp3")
        XCTAssertEqual(call?.nowPlaying, false, "manual mark-played must clear server nowPlaying")
        XCTAssertEqual(call?.completed, true, "manual mark-played must mark server completed")
    }

    /// Removing the current episode (without marking played) must push
    /// nowPlaying:false so other devices stop showing it as now-playing.
    func test_removeCurrentEpisodeFromQueue_pushesNowPlayingFalse() async {
        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        audioManager.currentItem = makeQueueItem(id: "ep-2")

        playerManager.removeCurrentEpisodeFromQueue()

        let call = await waitForPlaybackSync(spy)
        XCTAssertEqual(call?.episodeUrl, "https://example.com/ep-2.mp3")
        XCTAssertEqual(call?.nowPlaying, false, "removing the current item must clear server nowPlaying")
        XCTAssertNotEqual(call?.completed, true, "remove-without-playing must NOT mark the episode completed")
    }

    // MARK: - Local-stop pushes carry the client event time

    /// A user-initiated local stop must push a `clientUpdatedAt` (the action's event
    /// time) so the server can order this write against other devices and reject it
    /// only if a newer change exists. Without it, a stale push silently wins by
    /// arrival time (the "plane / 3rd device" clobber, Bug 5).
    func test_removeCurrentEpisodeFromQueue_pushesClientEventTime() async {
        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        audioManager.currentItem = makeQueueItem(id: "ep-2")
        audioManager.seek(to: 42)   // touched this launch, where it already was: the stop carries the observation's stamp

        playerManager.removeCurrentEpisodeFromQueue()

        let call = await waitForPlaybackSync(spy)
        XCTAssertNotNil(call?.clientUpdatedAt,
                        "local-stop push must carry the client event time")
    }

    // MARK: - Test 3b: Regression — 2 min in, sync, server nil → episode preserved

    /// Reproduces the exact user-reported bug: user is 2 minutes into an episode,
    /// taps Refresh & Sync, server returns nil (hasn't received the nowPlaying push
    /// yet because it happens later in the sync sequence), and the episode is
    /// incorrectly killed.
    func test_reconcile_serverNil_doesNotMarkInProgressEpisodeAsPlayed() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(nil)

        // Create and persist the episode in SwiftData
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        context.insert(podcast)
        let episode = Episode(
            guid: "ep-regression",
            title: "In Progress Episode",
            audioUrl: "https://example.com/ep-regression.mp3",
            durationSeconds: 3600,  // 60 minutes
            podcast: podcast
        )
        episode.isPlayed = false
        episode.listenedSeconds = 120  // 2 minutes in
        context.insert(episode)
        try! context.save()

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(
            id: "ep-regression",
            title: "In Progress Episode",
            audioUrl: "https://example.com/ep-regression.mp3",
            positionSeconds: 120,
            durationSeconds: 3600
        )

        await playerManager.reconcileNowPlayingWithServer()

        // Episode MUST be preserved
        XCTAssertNotNil(audioManager.currentItem,
                        "In-progress episode must survive sync when server returns nil")
        XCTAssertEqual(audioManager.currentItem?.id, "ep-regression")

        // Episode must NOT be marked as played in SwiftData
        let fetched = try! context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == "ep-regression" }))
        XCTAssertFalse(fetched.first?.isPlayed ?? true,
                       "2-minute-in episode must NOT be marked as played during sync")
    }

    // MARK: - Test 4: User actively playing → no-op

    /// When the user is actively playing (isPlaying = true), reconciliation
    /// must NOT interrupt playback — even if the server says it's completed.
    func test_reconcile_activePlayback_isNoOp() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-1.mp3",
            episodeGuid: "ep-1",
            positionSec: 3600,
            durationSec: 3600,
            title: "Episode 1",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: false,
            completed: true,
            hidden: nil
        ))

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-1")
        audioManager.isPlaying = true  // User is actively playing

        await playerManager.reconcileNowPlayingWithServer()

        // Must NOT clear — active playback takes priority
        XCTAssertNotNil(audioManager.currentItem,
                        "Active playback must never be interrupted by reconciliation")
        XCTAssertEqual(audioManager.currentItem?.id, "ep-1",
                       "The original episode must remain loaded during active playback")
    }

    // MARK: - Test 5: Non-Pro client → no-op

    /// For gPodder/Vault clients, reconciliation is a no-op since
    /// the feature requires the Pro `/playback/current` endpoint.
    func test_reconcile_nonProClient_isNoOp() async {
        let gPodderClient = GPodderClient(
            baseUrl: "https://gpodder.example.com",
            username: "test",
            password: "pass",
            deviceId: "test-device"
        )
        podcastManager.setSyncClient(gPodderClient, deviceId: "test-device")
        playerManager.setSyncClient(gPodderClient, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-1")

        await playerManager.reconcileNowPlayingWithServer()

        // Must remain unchanged — gPodder doesn't support this
        XCTAssertNotNil(audioManager.currentItem,
                        "Non-Pro client must not trigger reconciliation")
        XCTAssertEqual(audioManager.currentItem?.id, "ep-1")
    }

    // MARK: - Test 6: Empty player — adopt the server's now-playing (web→iOS handoff)

    /// When the player is empty AND the server has no now-playing episode, the
    /// reconcile queries the server (that IS the mechanism for discovering a
    /// cross-device episode) and correctly leaves the player empty.
    ///
    /// NOTE: this replaces an older `test_reconcile_noCurrentItem_isNoOp` that
    /// asserted the empty-player path must NOT call getCurrentPlayback. That
    /// optimization was the bug: it meant a now-playing episode set on the web
    /// could never be adopted into an empty iOS mini player. Querying the server
    /// on an empty player is now intended.
    func test_reconcile_emptyPlayer_serverEmpty_staysEmpty() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(nil)
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // No current item loaded
        XCTAssertNil(audioManager.currentItem)

        await playerManager.reconcileNowPlayingWithServer()

        let wasCalled = await spy.getCurrentPlaybackCalled
        XCTAssertTrue(wasCalled,
                      "Empty-player reconcile must query the server to discover a web-set now-playing")
        XCTAssertNil(audioManager.currentItem,
                     "Empty player must stay empty when the server has no now-playing episode")
    }

    /// Empty player + server now-playing (set on the web) → the parameterless
    /// reconcile path also adopts it (mirrors the preFetched-overload coverage in
    /// ForegroundSyncCompletionTests, exercising the relaxed empty-player guard).
    func test_reconcile_emptyPlayer_adoptsServerNowPlaying() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/web-ep.mp3",
            episodeGuid: "web-ep",
            positionSec: 300,
            durationSec: 1800,
            title: "Played on Web",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        ))
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        XCTAssertNil(audioManager.currentItem)

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentItem?.audioUrl, "https://example.com/web-ep.mp3",
                       "Empty player must adopt the server's now-playing via the parameterless reconcile path too")
        XCTAssertFalse(audioManager.isPlaying,
                       "Adopted episode must load paused")
    }

    // MARK: - Model Tests: completed field encoding/decoding

    func test_ProPlaybackSyncRequest_encodesCompletedTrue() throws {
        let request = ProPlaybackSyncRequest(
            podcastUrl: "https://example.com/feed",
            episodeUrl: "https://example.com/ep1.mp3",
            episodeGuid: "guid-1",
            positionSec: 3600,
            durationSec: 3600,
            nowPlaying: false,
            completed: true,
            deviceId: nil
        )

        let data = try JSONEncoder().encode(request)
        let dict = try JSONSerialization.jsonObject(with: data) as! [String: Any]

        XCTAssertEqual(dict["completed"] as? Bool, true,
                       "completed: true must be encoded in the JSON payload")
        XCTAssertEqual(dict["nowPlaying"] as? Bool, false,
                       "nowPlaying: false must accompany completed: true")
    }

    func test_ProPlaybackSyncRequest_omitsCompletedWhenNil() throws {
        let request = ProPlaybackSyncRequest(
            podcastUrl: "https://example.com/feed",
            episodeUrl: "https://example.com/ep1.mp3",
            episodeGuid: nil,
            positionSec: 300,
            durationSec: 3600,
            nowPlaying: true,
            completed: nil,
            deviceId: nil
        )

        let data = try JSONEncoder().encode(request)
        let dict = try JSONSerialization.jsonObject(with: data) as! [String: Any]

        // When nil, the key should be absent or null — not false
        XCTAssertNil(dict["completed"] as? Bool,
                     "completed: nil should not encode as a boolean value")
    }

    func test_ProPlaybackState_decodesCompletedTrue() throws {
        let json = """
        {
            "podcastUrl": "https://example.com/feed",
            "episodeUrl": "https://example.com/ep1.mp3",
            "positionSec": 3600,
            "completed": true,
            "nowPlaying": false
        }
        """.data(using: .utf8)!

        let state = try JSONDecoder().decode(ProPlaybackState.self, from: json)
        XCTAssertEqual(state.completed, true,
                       "completed: true must be decoded from server response")
    }

    func test_ProPlaybackState_decodesCompletedMissing() throws {
        // Backward compat: server may not return completed field
        let json = """
        {
            "podcastUrl": "https://example.com/feed",
            "episodeUrl": "https://example.com/ep1.mp3",
            "positionSec": 300,
            "nowPlaying": true
        }
        """.data(using: .utf8)!

        let state = try JSONDecoder().decode(ProPlaybackState.self, from: json)
        XCTAssertNil(state.completed,
                     "Missing completed field must decode as nil for backward compat")
    }

    // MARK: - restoreNowPlaying skips completed

    func test_restoreNowPlaying_skipsCompletedEpisodes() async {
        let spy = ReconcileSpy()
        // Server returns a completed episode with nowPlaying: true
        // (edge case — should still be skipped because completed takes priority)
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-completed.mp3",
            episodeGuid: "ep-completed",
            positionSec: 3600,
            durationSec: 3600,
            title: "Completed Episode",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: true,
            hidden: nil
        ))

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // No current item — restore would normally load it
        XCTAssertNil(audioManager.currentItem)

        await playerManager.restoreNowPlayingFromProServer()

        XCTAssertNil(audioManager.currentItem,
                     "restoreNowPlaying must NOT load a completed episode")
    }

    // MARK: - fromSync: Prevents outbound action echo

    /// When reconcileNowPlayingWithServer detects completed=true from the server,
    /// markCurrentEpisodeAsPlayed(fromSync: true) must NOT send an EpisodeAction
    /// back to the server — that would be a redundant echo of what the server just told us.
    func test_reconcile_serverCompleted_doesNotSendEpisodeActionBack() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-1.mp3",
            episodeGuid: "ep-1",
            positionSec: 3600,
            durationSec: 3600,
            title: "Episode 1",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: false,
            completed: true,
            hidden: nil
        ))

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-1")

        await playerManager.reconcileNowPlayingWithServer()

        // Wait for any async tasks to settle
        try? await Task.sleep(for: .milliseconds(200))

        // The episode should be cleared (marked as played)
        XCTAssertNil(audioManager.currentItem,
                     "Completed episode must be cleared")

        // No outbound EpisodeAction should have been sent via uploadEpisodeActions.
        // fromSync: true must call markEpisodePlayedLocally (no action) instead of
        // markEpisodeAsPlayed (which sends an action back to the server).
        let uploadCount = await spy.uploadedActionCount
        XCTAssertEqual(uploadCount, 0,
                       "fromSync: true must NOT send an EpisodeAction back to the server — " +
                       "it would be a redundant echo of what the server just told us")
    }

    // NOTE: handleEpisodeCompleted sends completed: true via syncNowPlayingToProServer,
    // which casts to the concrete YourPodsProClient (actor, not subclassable).
    // The completed field encoding is verified by test_ProPlaybackSyncRequest_encodesCompletedTrue.
    // The integration is verified via code inspection:
    //   handleEpisodeCompleted → syncNowPlayingToProServer(nowPlaying: false, completed: true)

    // MARK: - Same-Episode Position Reconciliation (iPad Sync Fix)

    /// When the server has the same episode at a different position and the user
    /// is NOT playing, reconciliation should adopt the server position (serverWins).
    func test_reconcile_sameEpisode_serverWins_updatesPosition() async {
        let spy = ReconcileSpy()
        // Server has the SAME episode at position 300s
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-1.mp3",
            episodeGuid: "ep-1",
            positionSec: 300,
            durationSec: 3600,
            title: "Episode 1",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        ))

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Local has the same episode at position 0 (stale)
        audioManager.currentItem = makeQueueItem(id: "ep-1", positionSeconds: 0)
        audioManager.isPlaying = false

        // Set strategy to serverWins
        settingsManager.syncConflictStrategy = .serverWins
        playerManager.settingsManager = settingsManager

        await playerManager.reconcileNowPlayingWithServer()

        // Position must be updated to server's 300s
        XCTAssertEqual(audioManager.currentItem?.positionSeconds, 300,
                       "serverWins must adopt server position (300s) for same episode")
    }

    /// When deviceWins, reconciliation should keep the local position.
    func test_reconcile_sameEpisode_deviceWins_keepsPosition() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-1.mp3",
            episodeGuid: "ep-1",
            positionSec: 300,
            durationSec: 3600,
            title: "Episode 1",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        ))

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-1", positionSeconds: 100)
        audioManager.isPlaying = false

        settingsManager.syncConflictStrategy = .deviceWins
        playerManager.settingsManager = settingsManager

        await playerManager.reconcileNowPlayingWithServer()

        // Position must stay at 100 (local wins)
        XCTAssertEqual(audioManager.currentItem?.positionSeconds, 100,
                       "deviceWins must keep local position (100s)")
    }

    /// When positions differ by ≤10 seconds, no reconciliation needed (noise filter).
    func test_reconcile_sameEpisode_smallDiff_noOp() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-1.mp3",
            episodeGuid: "ep-1",
            positionSec: 45,
            durationSec: 3600,
            title: "Episode 1",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        ))

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-1", positionSeconds: 42)
        audioManager.isPlaying = false

        settingsManager.syncConflictStrategy = .serverWins
        playerManager.settingsManager = settingsManager

        await playerManager.reconcileNowPlayingWithServer()

        // Position should NOT change — diff is only 3s (≤10s threshold)
        XCTAssertEqual(audioManager.currentItem?.positionSeconds, 42,
                       "Differences ≤10s should be ignored as noise")
    }

    /// When the user IS playing and the server has a different episode,
    /// reconciliation should NOT interrupt — log and defer to queue sync.
    func test_reconcile_differentEpisode_isPlaying_preservesLocal() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-2.mp3",
            episodeGuid: "ep-2",
            positionSec: 120,
            durationSec: 1800,
            title: "Different Episode",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        ))

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-1")
        audioManager.isPlaying = true  // Actively playing

        await playerManager.reconcileNowPlayingWithServer()

        // Must NOT switch — user is playing
        XCTAssertEqual(audioManager.currentItem?.id, "ep-1",
                       "Must NOT interrupt active playback to switch episodes")
    }

    /// When the user is PAUSED and the server has a different episode,
    /// reconciliation should switch to the server's episode.
    func test_reconcile_differentEpisode_paused_switchesToServer() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-2.mp3",
            episodeGuid: "ep-2",
            positionSec: 120,
            durationSec: 1800,
            title: "Different Episode",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        ))

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-1")
        audioManager.isPlaying = false  // Paused

        await playerManager.reconcileNowPlayingWithServer()

        // Should switch to server's episode
        XCTAssertEqual(audioManager.currentItem?.audioUrl, "https://example.com/ep-2.mp3",
                       "When paused, should switch to server's now-playing episode")
    }

    // MARK: - Switch drift: the paused handoff must not lose the local episode

    /// The episode the user was paused on must come back to Up Next, not vanish.
    ///
    /// Case 2 logs `"switching (local preserved)"` and then called
    /// `playEpisode(…, preserveCurrent: false)`. The log and the code said
    /// opposite things and the code won, so adopting another device's
    /// now-playing episode silently deleted the one this device was sitting on
    /// — the queue-drop facet of the switch-drift report ("~50% of the time A
    /// falls out of the queue entirely").
    ///
    /// `preserveCurrent` is orthogonal to `autoPlay`: it only decides queue
    /// membership, so keeping the episode costs nothing on the paused-handoff
    /// path that `autoPlay: false` exists to protect.
    func test_reconcile_differentEpisode_paused_returnsLocalEpisodeToUpNext() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-2.mp3",
            episodeGuid: "ep-2",
            positionSec: 120,
            durationSec: 1800,
            title: "Different Episode",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        ))

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-1", positionSeconds: 900)
        audioManager.isPlaying = false  // Paused — the handoff branch

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.currentItem?.audioUrl, "https://example.com/ep-2.mp3",
                       "Precondition: the handoff should still adopt the server's episode")
        XCTAssertTrue(audioManager.queue.contains { $0.id == "ep-1" },
                      "The episode the user was paused on must return to Up Next, not be dropped")
    }

    /// The returned episode keeps the position it was left at.
    ///
    /// Pinned separately because handing the episode back at position 0 would
    /// satisfy the membership assertion above while still losing the listen —
    /// which is the *other* facet of the same report.
    func test_reconcile_differentEpisode_paused_returnedEpisodeKeepsItsPosition() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-2.mp3",
            episodeGuid: "ep-2",
            positionSec: 120,
            durationSec: 1800,
            title: "Different Episode",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        ))

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-1", positionSeconds: 900)
        audioManager.isPlaying = false

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertEqual(audioManager.queue.first { $0.id == "ep-1" }?.positionSeconds, 900,
                       "The returned episode must carry the position it was left at")
    }

    /// EDGE: an episode already marked played is NOT returned to Up Next.
    ///
    /// `preserveCurrent`'s own `!previous.isPlayed` guard owns this. Pinned so
    /// that turning the flag on above cannot quietly resurrect finished
    /// episodes into the user's queue.
    func test_reconcile_differentEpisode_paused_doesNotReturnAPlayedEpisodeToUpNext() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-2.mp3",
            episodeGuid: "ep-2",
            positionSec: 120,
            durationSec: 1800,
            title: "Different Episode",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        ))

        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        var played = makeQueueItem(id: "ep-1", positionSeconds: 900)
        played.isPlayed = true
        audioManager.currentItem = played
        audioManager.isPlaying = false

        await playerManager.reconcileNowPlayingWithServer()

        XCTAssertFalse(audioManager.queue.contains { $0.id == "ep-1" },
                       "A played episode must not be resurrected into Up Next by the handoff")
    }

    // MARK: - A now-playing flag older than this device's last change does not take the paused player

    /// This device's last local playback change in the tests below: the injected clock's instant.
    private static let gateLocalChange = Date(timeIntervalSince1970: 1_785_373_200)

    /// A row the server marks now-playing for `ep-2`, stamped as given. Position 0: an adopt at another position awaits a
    /// seek on an asset that never loads. No version, so an adopt records no baseline.
    private func flaggedRow(clientUpdatedAt: Date?, updatedAt: Date?) -> ProPlaybackState {
        ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: Self.epTwoUrl,
            episodeGuid: "ep-2",
            positionSec: 0,
            durationSec: 1800,
            title: "Episode 2",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: updatedAt.map(Self.wireTime),
            nowPlaying: true,
            completed: false,
            hidden: nil,
            clientUpdatedAt: clientUpdatedAt.map(Self.wireTime),
            version: nil
        )
    }

    /// Runs one parameterless reconcile (the Mac refocus and the `.nowPlayingPull` arm call exactly this) of `row` against
    /// `ep-1`, loaded and paused, and returns the episode the player is left on. Every call builds its own player: one
    /// reconcile per player instance. The login sync `setSyncClient` starts is drained while the spy still answers nil, so
    /// it does not adopt the row into an empty player first.
    ///
    /// - `restoring: false`: `ep-1` is loaded and the listener seeks it at `gateLocalChange`. A seek, not a pause: a pause
    ///   on an idle player changes no playback and stamps nothing.
    /// - `restoring: true`: `ep-1` is restored from the previous launch, whose last change was `gateLocalChange`, and nothing
    ///   this launch touches it. The clock reads a day earlier, so init's own stamp differs from the restored one.
    private func reconcileCase2(row: ProPlaybackState, strategy: SyncStrategy, restoring: Bool = false) async throws -> String? {
        let queueSuiteName = "Case2Gate-\(UUID().uuidString)"
        let queueSuite = try XCTUnwrap(UserDefaults(suiteName: queueSuiteName))
        addTeardownBlock { queueSuite.removePersistentDomain(forName: queueSuiteName) }
        if restoring {
            queueSuite.set(try JSONEncoder().encode(makeQueueItem(id: "ep-1")), forKey: "savedCurrentItem")
            queueSuite.set(42.0, forKey: "savedCurrentPosition")
            queueSuite.set(Self.gateLocalChange, forKey: "savedPlaybackEventTime")
        }
        let clock = restoring ? Self.gateLocalChange.addingTimeInterval(-86_400) : Self.gateLocalChange
        let audio = AudioManager(now: { clock }, queueDefaults: queueSuite)
        audio.networkMonitor = MockNetworkMonitor(isConnected: false)   // an adopt's load resolves no URL
        let player = PlayerManager(audioManager: audio)
        let baselinesFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("case2-gate-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: baselinesFile) }
        player.playbackBaselines = PlaybackBaselineStore(fileURL: baselinesFile)
        let settingsSuiteName = "Case2GateSettings-\(UUID().uuidString)"
        let settingsDefaults = try XCTUnwrap(UserDefaults(suiteName: settingsSuiteName))
        addTeardownBlock { settingsDefaults.removePersistentDomain(forName: settingsSuiteName) }
        let settings = SettingsManager.withTestAccounts(defaults: settingsDefaults)
        settings.syncConflictStrategy = strategy
        player.settingsManager = settings
        if restoring { try await audio.restoreQueue() }

        let spy = ReconcileSpy()
        player.setSyncClient(spy, deviceId: "test-device")
        await player.playbackSyncTask?.value
        await spy.setCurrentPlaybackResponse(row)
        if restoring {
            XCTAssertEqual(audio.currentItem?.id, "ep-1", "precondition: ep-1 was restored")
            XCTAssertFalse(audio.playbackObservedThisLaunch, "precondition: nothing this launch touched it")
            XCTAssertEqual(audio.playbackEventTime, Self.gateLocalChange, "precondition: its stamp is the previous launch's")
        } else {
            audio.currentItem = makeQueueItem(id: "ep-1")
            audio.seek(to: 42)
        }

        await player.reconcileNowPlayingWithServer()
        return audio.currentItem?.audioUrl
    }

    /// The flag is ten minutes older than the listener's last act on ep-1, so the listener has moved past it. Its arrival
    /// time is fresh, which an implementation gating on `updatedAt` alone would let through.
    func test_reconcile_staleFlagForAnotherEpisode_keepsLocal_underEveryStrategy() async throws {
        let row = flaggedRow(clientUpdatedAt: Self.gateLocalChange.addingTimeInterval(-600), updatedAt: Self.gateLocalChange)
        for strategy in SyncStrategy.allCases {
            let url = try await reconcileCase2(row: row, strategy: strategy)
            XCTAssertEqual(url, Self.epOneUrl, "\(strategy): a flag older than this device's last change must not take the player")
        }
    }

    /// Control: a flag inside the skew allowance is a live handoff, and Case 2 consults no strategy.
    func test_reconcile_freshFlagForAnotherEpisode_switches_underEveryStrategy() async throws {
        let row = flaggedRow(clientUpdatedAt: Self.gateLocalChange.addingTimeInterval(-4), updatedAt: Self.gateLocalChange)
        for strategy in SyncStrategy.allCases {
            let url = try await reconcileCase2(row: row, strategy: strategy)
            XCTAssertEqual(url, Self.epTwoUrl, "\(strategy): a flag inside the skew allowance is a handoff")
        }
    }

    /// A legacy or gPodder-bridge row carries no `clientUpdatedAt`, so its arrival time stands in (item 12). The fresh
    /// `updatedAt`-only rows elsewhere in this class are the controls: they still switch.
    func test_EDGE_reconcile_legacyFlagWithoutClientUpdatedAt_gatesOnUpdatedAt() async throws {
        let row = flaggedRow(clientUpdatedAt: nil, updatedAt: Self.gateLocalChange.addingTimeInterval(-600))
        let url = try await reconcileCase2(row: row, strategy: .ask)
        XCTAssertEqual(url, Self.epOneUrl, "a legacy flag older than this device's last change must not take the player")
    }

    /// A restored episode nothing this launch touched is not exempt: its restored stamp is this device's real last change.
    /// The flag is older than that stamp and newer than init's, so this pins which one the gate reads.
    func test_Scenario_relaunch_restoredEpisode_staleFlagFromBefore_keepsLocal() async throws {
        let row = flaggedRow(clientUpdatedAt: Self.gateLocalChange.addingTimeInterval(-600), updatedAt: Self.gateLocalChange)
        let url = try await reconcileCase2(row: row, strategy: .ask, restoring: true)
        XCTAssertEqual(url, Self.epOneUrl, "a flag older than the restored episode's last change must not take the player")
    }

    // MARK: - iPhone warm open: the now-playing reconcile, which never stalls the app

    /// A player nothing has touched, on its own queue defaults, for one test or one row of a table. The Pro profile and the
    /// settings stay the class's: the progress-row withhold reads the active profile.
    private func freshWarmOpenPlayer() throws {
        audioManager.stop()
        let suiteName = "WarmOpenReconcile-\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { suite.removePersistentDomain(forName: suiteName) }
        audioManager = AudioManager(queueDefaults: suite)
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager
        playerManager.settingsManager = settingsManager
    }

    /// A `BackgroundRefreshService` wired to this class's managers, the way `YourPodsApp` wires the shared one.
    private func warmOpenService() -> BackgroundRefreshService {
        let bg = BackgroundRefreshService()
        bg.podcastManager = podcastManager
        bg.audioManager = audioManager
        bg.settingsManager = settingsManager
        bg.downloadManager = downloadManager
        bg.playerManager = playerManager
        return bg
    }

    /// The reads that are bounded, coalesced and drop a late answer: the iPhone/iPad warm open, and the Mac refocus and
    /// menu-bar pull (`reconcileNowPlayingWithServer()`; web `PlaybackRestorer` parity). Called after `freshWarmOpenPlayer()`.
    private var boundedReadEntries: [(name: String, start: @MainActor (NowPlayingReconciliationTests) -> Task<Void, Never>)] {
        [("warm open", { t in t.warmOpenService().startWarmOpenPull(playedState: false, nowPlaying: true) }),
         ("Mac refocus and menu-bar pull", { t in
            let player: PlayerManager = t.playerManager
            return Task { await player.reconcileNowPlayingWithServer() } })]
    }

    /// `id`, saved at 60 s of an hour, with a local file (so Play needs no network). Leaving it at 60 s is not a finish.
    private func warmOpenEpisode(_ id: String, media: PlayableAudioFixture) -> QueueItem {
        var item = makeQueueItem(id: id, positionSeconds: 60, durationSeconds: 3600)
        item.localFileUrl = media.url
        return item
    }

    /// Another device's row for `ep-1` at 90 s, stamped `stamp`: strictly newer than anything this phone did before the read.
    private func warmOpenRow(nowPlaying: Bool = true, at stamp: Date) -> ProPlaybackState {
        ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml", episodeUrl: Self.epOneUrl, episodeGuid: "ep-1",
            positionSec: 90, durationSec: 3600, title: "Episode 1", podcastTitle: "Podcast", artUrl: nil,
            updatedAt: Self.wireTime(stamp), nowPlaying: nowPlaying, completed: false, hidden: nil,
            clientUpdatedAt: Self.wireTime(stamp), version: 7)
    }

    /// Connects `spy` and drains the login sync `setSyncClient` starts while the spy still answers nil, so the warm open is the
    /// only reader; then `/playback/current` answers `row`, and `loads` (if any) is loaded and paused at 60 s. The warm open's
    /// deadline is the test's own: it passes only when the test yields into the returned continuation, so no test waits out
    /// `SyncLifecyclePolicy.warmOpenNowPlayingReadTimeout`.
    private func stageWarmOpen(_ spy: ReconcileSpy, row: ProPlaybackState?, loads: QueueItem?) async -> AsyncStream<Void>.Continuation {
        let baselinesFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("warm-open-baselines-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: baselinesFile) }
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselinesFile)
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        await spy.setCurrentPlaybackResponse(row)
        if let loads {
            audioManager.currentItem = loads
            audioManager.testableSetPlaybackState(position: 60, duration: 3600)
        }
        let (deadline, passes) = AsyncStream.makeStream(of: Void.self)
        playerManager.warmOpenReadDeadline = { for await _ in deadline { return } }
        return passes
    }

    /// How many `GET /playback/current` the spy has answered or holds.
    private func nowPlayingReads(_ spy: ReconcileSpy) async -> Int {
        await spy.callOrder.filter { $0 == "getCurrentPlayback" }.count
    }

    /// Polls (no sleeping) until the spy holds a now-playing read.
    private func awaitHeldNowPlayingRead(_ spy: ReconcileSpy) async -> Bool {
        for _ in 0..<20_000 {
            if await spy.isHoldingCurrentPlayback { return true }
            await Task.yield()
        }
        return false
    }

    /// Whether `task` ends within a bounded number of yields. Never waits on the task itself, so a warm open that stalls fails
    /// an assertion here instead of wedging the run.
    private func ends(_ task: Task<Void, Never>) async -> Bool {
        let ended = WarmOpenEnded()
        Task { await task.value; ended.value = true }
        for _ in 0..<20_000 {
            if ended.value { return true }
            await Task.yield()
        }
        return false
    }

    /// Phone, then the web for three minutes, then the phone again, inside the full-sync debounce. The phone had A paused at
    /// 60 s, and the web moved it to 90 s. The warm open reads that row and moves A to 90 s. What it adopts is adopt-only:
    /// the warm open pushes nothing, and afterwards neither the `.background` flush nor step 5d claims
    /// A as now playing, and no versionless progress row echoes the web's place. The phone can hold A two ways: restored
    /// and untouched this launch, where a strictly newer row wins under every strategy (here the default, Ask), or played here
    /// earlier, under Server Wins.
    func test_Scenario_aWarmOpen_movesTheLoadedEpisodeToANewerPlace_andClaimsNothing_table() async throws {
        let media = try PlayableAudioFixture(seconds: 120, sampleRate: 8000)
        addTeardownBlock { media.cleanUp() }
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: "syncConflictStrategy") }
        let rows: [(name: String, strategy: SyncStrategy, playedHere: Bool)] = [
            ("restored and untouched this launch, under Ask", .ask, false),
            ("played here earlier, under Server Wins", .serverWins, true),
        ]
        for row in rows {
            try freshWarmOpenPlayer()
            settingsManager.syncConflictStrategy = row.strategy
            let spy = ReconcileSpy()
            let a = warmOpenEpisode("ep-1", media: media)
            let deadline = await stageWarmOpen(spy, row: nil, loads: a)
            if row.playedHere { audioManager.seek(to: 60) }
            await spy.setCurrentPlaybackResponse(warmOpenRow(at: Date()))

            let warmOpen = warmOpenService().startWarmOpenPull(playedState: false, nowPlaying: true)
            let ended = await ends(warmOpen)

            XCTAssertTrue(ended, "[\(row.name)] the warm open finished")
            XCTAssertEqual(audioManager.currentItem?.id, "ep-1", "[\(row.name)] still A")
            XCTAssertEqual(audioManager.currentPosition, 90, accuracy: 0.5, "[\(row.name)] A moved to the web's place")
            XCTAssertTrue(audioManager.claimAwaitsListener(for: a), "[\(row.name)] what the warm open adopted is adopt-only")
            let pushed = await spy.playbackSyncCalls
            XCTAssertTrue(pushed.isEmpty, "[\(row.name)] a warm open pulls, and pushes nothing: \(pushed)")

            // The .background / Quit flush, and step 5d's periodic push, driven the way the orchestrator drives it.
            await playerManager.syncObservedNowPlayingToProServer()?.value
            let adopted = try XCTUnwrap(audioManager.currentItem, "[\(row.name)]")
            await playerManager.pushPlaybackWithCAS(
                item: adopted, positionSec: 90, nowPlaying: true, completed: false,
                client: spy, eventTime: audioManager.playbackEventTimeForSync, attempt: 1)
            let claims = await spy.playbackSyncCalls.filter { $0.nowPlaying == true }
            XCTAssertTrue(claims.isEmpty, "[\(row.name)] no now-playing claim for an episode only adopted here: \(claims)")
            XCTAssertNil(playerManager.progressActionTimestamp(item: adopted, position: 90),
                         "[\(row.name)] no versionless progress row echoing the web's place")
            deadline.finish()
        }
    }

    /// EDGE: with no `episodeUrl`, `GET /playback/current` falls back to the newest unfinished row with
    /// `nowPlaying: false` when no device is playing. That row is history: a warm open reads it and adopts nothing into an empty
    /// player, and makes no per-episode read. The adopt rule is the reconcile's Case 0, reached through the warm open.
    func test_EDGE_aWarmOpen_intoAnEmptyPlayer_adoptsNoFallbackRow() async throws {
        try freshWarmOpenPlayer()
        let spy = ReconcileSpy()
        let deadline = await stageWarmOpen(spy, row: warmOpenRow(nowPlaying: false, at: Date()), loads: nil)
        let readsBefore = await nowPlayingReads(spy)

        let warmOpen = warmOpenService().startWarmOpenPull(playedState: false, nowPlaying: true)
        let ended = await ends(warmOpen)

        XCTAssertTrue(ended, "the warm open finished")
        let reads = await nowPlayingReads(spy) - readsBefore
        XCTAssertEqual(reads, 1, "the warm open read now-playing")
        XCTAssertNil(audioManager.currentItem, "an empty player takes only a now-playing row, never the fallback")
        let perEpisode = await spy.playbackStateRequests
        XCTAssertEqual(perEpisode, [], "nothing is loaded, so there is no per-episode read")
        deadline.finish()
    }

    /// A slow or unreachable network never stalls the app. The warm
    /// open's read is held open and never answers (the spy ignores cancellation, like a dead transport). The warm-open entry
    /// point returns with the read still out. Play on the loaded episode goes to the engine while the read hangs. The deadline
    /// (the test's seam for `SyncLifecyclePolicy.warmOpenNowPlayingReadTimeout`) abandons the read, and so does going to the
    /// background: `.background` cancels `foregroundSyncTask`, which holds this task. Either way nothing moves: no seek, no
    /// adopt, and the answer that turns up afterwards is dropped. The same holds for the Mac refocus and menu-bar pull.
    /// Nothing cancels the Mac refocus's own task in production; the panel's pull is cancelled by `MacPanelRefocus.stop()`.
    func test_Scenario_aWarmOpenReadThatNeverAnswers_neverHoldsTheApp_table() async throws {
        let media = try PlayableAudioFixture(seconds: 120, sampleRate: 8000)
        addTeardownBlock { media.cleanUp() }
        enum Ending { case deadline, playThenDeadline, cancelled }
        let rows: [(name: String, ending: Ending)] = [
            ("the deadline passes", .deadline),
            ("Play while the read hangs, then the deadline passes", .playThenDeadline),
            ("the task is cancelled (.background cancels the warm open; MacPanelRefocus.stop() the panel's pull)", .cancelled),
        ]
        for entry in boundedReadEntries {
            for row in rows {
                try freshWarmOpenPlayer()
                let spy = ReconcileSpy()
                let a = warmOpenEpisode("ep-1", media: media)
                let deadline = await stageWarmOpen(spy, row: warmOpenRow(at: Date()), loads: a)
                await spy.holdCurrentPlayback()

                // The entry point is synchronous: it returns here, whatever the read does.
                let warmOpen = entry.start(self)
                guard await awaitHeldNowPlayingRead(spy) else {
                    XCTFail("[\(entry.name), \(row.name)] precondition: the warm open's read is out")
                    await spy.releaseCurrentPlayback()
                    continue
                }
                switch row.ending {
                case .deadline:
                    deadline.yield()
                case .playThenDeadline:
                    audioManager.play()
                    XCTAssertTrue(audioManager.intendsPlayback, "[\(entry.name), \(row.name)] Play reached the engine while the read hung")
                    deadline.yield()
                case .cancelled:
                    warmOpen.cancel()
                }
                let abandoned = await ends(warmOpen)
                let neverAnswered = await spy.isHoldingCurrentPlayback

                XCTAssertTrue(abandoned, "[\(entry.name), \(row.name)] the warm open ended without an answer")
                XCTAssertTrue(neverAnswered, "[\(entry.name), \(row.name)] precondition: the read is still out")
                XCTAssertEqual(audioManager.currentItem?.id, "ep-1", "[\(entry.name), \(row.name)] still A")
                XCTAssertEqual(audioManager.currentPosition, 60, accuracy: 5, "[\(entry.name), \(row.name)] no seek to the server's 90 s")
                XCTAssertFalse(audioManager.claimAwaitsListener(for: a), "[\(entry.name), \(row.name)] nothing adopted")

                // The read answers after all, long after the warm open gave up on it.
                await spy.releaseCurrentPlayback()
                for _ in 0..<2_000 { await Task.yield() }
                XCTAssertEqual(audioManager.currentPosition, 60, accuracy: 5, "[\(entry.name), \(row.name)] the late answer moved nothing")
                XCTAssertFalse(audioManager.claimAwaitsListener(for: a), "[\(entry.name), \(row.name)] the late answer adopted nothing")
                deadline.finish()
                audioManager.stop()
            }
        }
    }

    /// A late answer is dropped if the listener acted after the read started (play, pause, seek, skip, a
    /// new episode); the web's restore does the same. A warm open's read is held while the listener acts on the phone, then
    /// the server's row, newer than anything before the read, comes back: nothing changes. No seek, no adopt, no conflict
    /// sheet, and the episode the listener picked stays. Without the drop, the seek under Ask raises a sheet, the skip and the
    /// pause under Server Wins jump to 90 s, the stop takes the row back into the empty player, and the switch is switched
    /// back (Case 2). Play is a pin: a playing episode was never moved. The control does nothing during the read, and the same
    /// answer is adopted. The same holds for the Mac refocus and menu-bar pull, which a clip start also joins: a clip of
    /// the loaded episode is a load, so it moves `localPlaybackEvents`.
    func test_Scenario_aWarmOpenAnswerThatArrivesAfterTheListenerActs_isDropped_table() async throws {
        let media = try PlayableAudioFixture(seconds: 120, sampleRate: 8000)
        addTeardownBlock { media.cleanUp() }
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: "syncConflictStrategy") }
        typealias Act = @MainActor (NowPlayingReconciliationTests, QueueItem) async -> Void
        let rows: [(name: String, strategy: SyncStrategy, playing: Bool, act: Act?, current: String?, position: Double?,
                    adopted: Bool)] = [
            ("seeks, under Ask", .ask, false, { t, _ in t.audioManager.seek(to: 30) }, "ep-1", 30, false),
            ("skips forward, under Server Wins", .serverWins, false, { t, _ in t.audioManager.seek(to: 75) }, "ep-1", 75, false),
            ("pauses, under Server Wins", .serverWins, true, { t, _ in t.audioManager.pause() }, "ep-1", 60, false),
            ("presses Play", .serverWins, false, { t, _ in t.audioManager.play() }, "ep-1", 60, false),
            ("stops", .serverWins, false, { t, _ in t.audioManager.stop() }, nil, nil, false),
            ("starts another episode", .serverWins, false, { t, b in await t.audioManager.playEpisode(b, autoPlay: false) },
             "ep-2", nil, false),
            ("starts a clip of the loaded episode", .serverWins, false, { t, _ in
                guard let loaded = t.audioManager.currentItem else { return }
                await t.audioManager.playEpisode(loaded, initialPosition: 0, autoPlay: false,
                                                 clip: PlaybackClipRange(startSec: 0, endSec: 30))
            }, "ep-1", 0, false),
            ("control: does nothing", .ask, false, nil, "ep-1", 90, true),
        ]
        for entry in boundedReadEntries {
            for row in rows {
                try freshWarmOpenPlayer()
                settingsManager.syncConflictStrategy = row.strategy
                let spy = ReconcileSpy()
                let a = warmOpenEpisode("ep-1", media: media)
                var b = warmOpenEpisode("ep-2", media: media)
                b.positionSeconds = 0   // its load awaits no seek
                // The wire stamp only has millisecond precision. Make the server event strictly newer.
                let serverEvent = audioManager.playbackEventTime.addingTimeInterval(1)
                let deadline = await stageWarmOpen(spy, row: warmOpenRow(at: serverEvent), loads: a)
                if row.playing { audioManager.isPlaying = true }
                await spy.holdCurrentPlayback()

                let warmOpen = entry.start(self)
                guard await awaitHeldNowPlayingRead(spy) else {
                    XCTFail("[\(entry.name), \(row.name)] precondition: the warm open's read is out")
                    await spy.releaseCurrentPlayback()
                    continue
                }
                await row.act?(self, b)
                await spy.releaseCurrentPlayback()
                let ended = await ends(warmOpen)

                XCTAssertTrue(ended, "[\(entry.name), \(row.name)] the warm open finished")
                XCTAssertEqual(audioManager.currentItem?.id, row.current, "[\(entry.name), \(row.name)] the episode the listener left loaded")
                if let position = row.position {
                    XCTAssertEqual(audioManager.currentPosition, position, accuracy: 5, "[\(entry.name), \(row.name)] the playhead")
                }
                XCTAssertEqual(audioManager.claimAwaitsListener(for: a), row.adopted, "[\(entry.name), \(row.name)] whether the row was adopted")
                XCTAssertTrue(playerManager.pendingConflicts.isEmpty, "[\(entry.name), \(row.name)] no conflict sheet: \(playerManager.pendingConflicts)")
                deadline.finish()
                audioManager.stop()
            }
        }
    }

    /// A warm open while a warm-open read is already out starts no second `GET /playback/current`: the shared decision makes no
    /// now-playing pull until the read ends, and a warm open started anyway makes none either.
    func test_aWarmOpen_whileAReadIsOut_startsNoSecondRead() async throws {
        try freshWarmOpenPlayer()
        let spy = ReconcileSpy()
        let deadline = await stageWarmOpen(spy, row: warmOpenRow(at: Date()),
                                           loads: makeQueueItem(id: "ep-1", positionSeconds: 60, durationSeconds: 3600))
        await spy.holdCurrentPlayback()
        let bg = warmOpenService()
        let readsBefore = await nowPlayingReads(spy)
        let now = Date()
        bg.lastForegroundSyncDate = now.addingTimeInterval(-60)

        let first = bg.startWarmOpenPull(playedState: false, nowPlaying: true, now: now)
        guard await awaitHeldNowPlayingRead(spy) else {
            XCTFail("precondition: the first warm open's read is out")
            await spy.releaseCurrentPlayback()
            return
        }
        let later = now.addingTimeInterval(SyncLifecyclePolicy.warmOpenNowPlayingPullCoalesce + 1)
        XCTAssertFalse(bg.shouldPerformWarmOpenNowPlayingPull(platform: .iOS, now: later),
                       "past the coalesce window, the decision still makes no now-playing pull while a read is out")
        let second = bg.startWarmOpenPull(playedState: false, nowPlaying: true, now: later)
        let secondEnded = await ends(second)

        XCTAssertTrue(secondEnded, "a second warm open started anyway ends at once")
        let reads = await nowPlayingReads(spy) - readsBefore
        XCTAssertEqual(reads, 1, "one read for both warm opens")

        deadline.yield()
        let firstEnded = await ends(first)
        XCTAssertTrue(firstEnded, "the first warm open ends at its deadline")
        await spy.releaseCurrentPlayback()
        XCTAssertTrue(bg.shouldPerformWarmOpenNowPlayingPull(platform: .iOS, now: later.addingTimeInterval(3)),
                      "control: with no read out, the decision reconciles again")
    }

    /// A refocus more than 2 s after the last (past `macNowPlayingRefocusCoalesce`), or the menu-bar panel's pull, while a
    /// refocus read is out makes no second `GET /playback/current`.
    func test_aMacRefocus_whileAReadIsOut_startsNoSecondRead() async throws {
        try freshWarmOpenPlayer()
        let spy = ReconcileSpy()
        let deadline = await stageWarmOpen(spy, row: warmOpenRow(at: Date()),
                                           loads: makeQueueItem(id: "ep-1", positionSeconds: 60, durationSeconds: 3600))
        await spy.holdCurrentPlayback()
        let readsBefore = await nowPlayingReads(spy)
        let player: PlayerManager = playerManager
        let first = Task { await player.reconcileNowPlayingWithServer() }
        guard await awaitHeldNowPlayingRead(spy) else {
            XCTFail("precondition: the first refocus read is out")
            await spy.releaseCurrentPlayback()
            return
        }
        XCTAssertTrue(player.isWarmOpenReconcileInFlight, "the refocus read is the one read in flight")

        let second = Task { await player.reconcileNowPlayingWithServer() }
        let secondEnded = await ends(second)
        XCTAssertTrue(secondEnded, "a second refocus pull ends at once")
        let reads = await nowPlayingReads(spy) - readsBefore
        XCTAssertEqual(reads, 1, "one read for both")

        deadline.yield()
        let firstEnded = await ends(first)
        XCTAssertTrue(firstEnded, "the first ends at its deadline")
        await spy.releaseCurrentPlayback()
        deadline.finish()
    }

    // MARK: - iPhone warm open: the fallback's read of another device's episode ends within the same deadline

    /// The fallback road on a warm open. The web played B (`ep-2`), paused, and its flag cleared ten minutes ago; the phone has A
    /// (`ep-1`) loaded, paused at 60 s, restored and untouched this launch. The warm open's now-playing read answers at once
    /// with B's `nowPlaying: false` row, and the reconcile then reads A's own row (`getPlaybackState(episodeUrl:)`), which
    /// answers with a row an hour old, so B qualifies (`fallbackRowIsNewer`). `holdsEpisodeRead` holds that second read open;
    /// the hold ignores cancellation, like a dead transport. Returns A and the warm open's deadline (`stageWarmOpen`).
    private func stageWarmOpenEpisodeRead(
        _ spy: ReconcileSpy, media: PlayableAudioFixture, holdsEpisodeRead: Bool
    ) async -> (a: QueueItem, deadline: AsyncStream<Void>.Continuation) {
        let a = warmOpenEpisode("ep-1", media: media)
        let deadline = await stageWarmOpen(spy, row: fallbackRow(stampedAt: tenMinutesAgo), loads: a)
        await spy.setPlaybackStateResponse(loadedEpisodeRow(stampedAt: hourAgo))
        if holdsEpisodeRead { await spy.holdPlaybackState() }
        return (a, deadline)
    }

    /// Polls (no sleeping) until the spy holds a per-episode read.
    private func awaitHeldEpisodeRead(_ spy: ReconcileSpy) async -> Bool {
        for _ in 0..<20_000 {
            if await spy.isHoldingPlaybackState { return true }
            await Task.yield()
        }
        return false
    }

    /// A short timeout of a few seconds, not URLSession's 60 s default, for every read a warm open
    /// makes, not only the first. The fallback's episode read is held open and never answers. It ends within the SAME deadline as the
    /// now-playing read: the test passes the one deadline `stageWarmOpen` returned, and no second timer starts. Going to the
    /// background ends it too (`.background` cancels `foregroundSyncTask`, which holds this task). Either way the warm open
    /// ends with the read still out and is no longer in flight, so the background-task holder ends its assertion and a later
    /// warm open may reconcile again. Nothing moves: A stays at its place, B is not loaded, even when the answer turns up later.
    func test_Scenario_aWarmOpenEpisodeReadThatNeverAnswers_endsWithinTheSameDeadline_table() async throws {
        let media = try PlayableAudioFixture(seconds: 120, sampleRate: 8000)
        addTeardownBlock { media.cleanUp() }
        enum Ending { case deadline, background }
        let rows: [(name: String, ending: Ending)] = [
            ("the deadline passes during the episode read", .deadline),
            ("the app goes to the background during the episode read", .background),
        ]
        for row in rows {
            try freshWarmOpenPlayer()
            let spy = ReconcileSpy()
            let (a, deadline) = await stageWarmOpenEpisodeRead(spy, media: media, holdsEpisodeRead: true)
            let bg = warmOpenService()
            let now = Date()
            bg.lastForegroundSyncDate = now.addingTimeInterval(-60)

            let warmOpen = bg.startWarmOpenPull(playedState: false, nowPlaying: true, now: now)
            guard await awaitHeldEpisodeRead(spy) else {
                XCTFail("[\(row.name)] precondition: the warm open reached the fallback's episode read")
                await spy.releasePlaybackState()
                deadline.finish()
                continue
            }
            switch row.ending {
            case .deadline:
                deadline.yield()
            case .background:
                warmOpen.cancel()
            }
            let abandoned = await ends(warmOpen)
            let neverAnswered = await spy.isHoldingPlaybackState

            XCTAssertTrue(abandoned, "[\(row.name)] the warm open ended without the episode read answering")
            XCTAssertTrue(neverAnswered, "[\(row.name)] precondition: the episode read is still out")
            XCTAssertFalse(playerManager.isWarmOpenReconcileInFlight, "[\(row.name)] the warm open is no longer in flight")
            let later = now.addingTimeInterval(SyncLifecyclePolicy.warmOpenNowPlayingPullCoalesce + 1)
            XCTAssertTrue(bg.shouldPerformWarmOpenNowPlayingPull(platform: .iOS, now: later),
                          "[\(row.name)] a later warm open may reconcile again")
            let requests = await spy.playbackStateRequests
            XCTAssertEqual(requests, [Self.epOneUrl], "[\(row.name)] precondition: one episode read, of A's own row")
            XCTAssertEqual(audioManager.currentItem?.id, "ep-1", "[\(row.name)] still A")
            XCTAssertEqual(audioManager.currentPosition, 60, accuracy: 5, "[\(row.name)] A at its place")
            XCTAssertFalse(audioManager.claimAwaitsListener(for: a), "[\(row.name)] nothing adopted")
            XCTAssertNil(playerManager.playbackBaselines.baseline(for: Self.epTwoUrl), "[\(row.name)] B not adopted")

            // The episode read answers after all, long after the warm open gave up on it.
            await spy.releasePlaybackState()
            _ = await ends(warmOpen)
            XCTAssertEqual(audioManager.currentItem?.id, "ep-1", "[\(row.name)] the late answer loaded nothing")
            XCTAssertEqual(audioManager.currentPosition, 60, accuracy: 5, "[\(row.name)] the late answer moved nothing")
            XCTAssertNil(playerManager.playbackBaselines.baseline(for: Self.epTwoUrl),
                         "[\(row.name)] the late answer adopted nothing")
            deadline.finish()
            audioManager.stop()
        }
    }

    /// A listener act while the fallback's episode read is out wins over its late answer. The answer, A's row an hour old, would make
    /// B the newer episode and load it, but the player changed during the read: Play makes it busy; a seek, or Play then a
    /// pause, is this device's own newer observation of A; a stop or another episode leaves A no longer loaded. Pins, green
    /// before the bound too: the reconcile's existing post-read checks refuse each one, and the bound keeps them. The control
    /// does nothing during the read, and the same late answer loads B. A pause alone is not a row: A is paused, so that pause
    /// is idle and no act, and a playing A never reaches the read (Case 2 defers to a busy player).
    func test_Scenario_aWarmOpenEpisodeReadAnswerThatArrivesAfterTheListenerActs_isDropped_table() async throws {
        let media = try PlayableAudioFixture(seconds: 120, sampleRate: 8000)
        addTeardownBlock { media.cleanUp() }
        typealias Act = @MainActor (NowPlayingReconciliationTests, QueueItem) async -> Void
        let rows: [(name: String, act: Act?, current: String?, playhead: Double?, adoptsB: Bool)] = [
            ("presses Play", { t, _ in t.audioManager.play() }, "ep-1", 60, false),
            ("seeks", { t, _ in t.audioManager.seek(to: 30) }, "ep-1", 30, false),
            ("presses Play, then pauses", { t, _ in t.audioManager.play(); t.audioManager.pause() }, "ep-1", 60, false),
            ("stops", { t, _ in t.audioManager.stop() }, nil, nil, false),
            ("starts another episode", { t, c in await t.audioManager.playEpisode(c, autoPlay: false) }, "ep-3", nil, false),
            ("control: does nothing", nil, "ep-2", nil, true),
        ]
        for row in rows {
            try freshWarmOpenPlayer()
            let spy = ReconcileSpy()
            let (_, deadline) = await stageWarmOpenEpisodeRead(spy, media: media, holdsEpisodeRead: true)
            var c = warmOpenEpisode("ep-3", media: media)
            c.positionSeconds = 0   // its load awaits no seek

            let warmOpen = warmOpenService().startWarmOpenPull(playedState: false, nowPlaying: true)
            guard await awaitHeldEpisodeRead(spy) else {
                XCTFail("[\(row.name)] precondition: the warm open reached the fallback's episode read")
                await spy.releasePlaybackState()
                deadline.finish()
                continue
            }
            await row.act?(self, c)
            await spy.releasePlaybackState()
            // The read has answered, so the warm open runs to its end, the control's load included.
            await warmOpen.value

            XCTAssertEqual(audioManager.currentItem?.id, row.current, "[\(row.name)] the episode the listener left loaded")
            if let playhead = row.playhead {
                XCTAssertEqual(audioManager.currentPosition, playhead, accuracy: 5, "[\(row.name)] A's playhead")
            }
            if row.adoptsB {
                XCTAssertEqual(audioManager.currentItem?.positionSeconds, 900, "[\(row.name)] B at the web's place")
                XCTAssertEqual(playerManager.playbackBaselines.baseline(for: Self.epTwoUrl)?.syncedVersion, 11,
                               "[\(row.name)] B adopted")
            } else {
                XCTAssertNil(playerManager.playbackBaselines.baseline(for: Self.epTwoUrl), "[\(row.name)] B not adopted")
            }
            XCTAssertTrue(playerManager.pendingConflicts.isEmpty, "[\(row.name)] no conflict sheet: \(playerManager.pendingConflicts)")
            deadline.finish()
            audioManager.stop()
        }
    }

    /// Control for the bound: when the fallback's episode read answers in time, the warm open picks up the episode another device left
    /// exactly as before. B loads paused at the web's place, A goes back to the top of Up Next, and the row is recorded as an
    /// agreement. What was adopted claims nothing until the listener acts: no now-playing claim from the
    /// `.background` flush or step 5d, and no versionless progress row. Both reads share one deadline, started once.
    func test_Scenario_aWarmOpen_picksUpTheEpisodeAnotherDeviceLeft_whenItsEpisodeReadAnswersInTime() async throws {
        let media = try PlayableAudioFixture(seconds: 120, sampleRate: 8000)
        addTeardownBlock { media.cleanUp() }
        try freshWarmOpenPlayer()
        let spy = ReconcileSpy()
        let (_, deadline) = await stageWarmOpenEpisodeRead(spy, media: media, holdsEpisodeRead: false)
        let starts = WarmOpenDeadlineStarts()
        let staged = playerManager.warmOpenReadDeadline
        playerManager.warmOpenReadDeadline = { await starts.record(); await staged() }

        // Both reads answer at once; the adopt's load is awaited, as the refocus pull's is.
        await warmOpenService().startWarmOpenPull(playedState: false, nowPlaying: true).value

        let adopted = try XCTUnwrap(audioManager.currentItem)
        XCTAssertEqual(adopted.audioUrl, Self.epTwoUrl, "B, heard more recently than A, is loaded")
        XCTAssertFalse(audioManager.isPlaying, "the adopt loads paused: it never starts audio")
        XCTAssertEqual(adopted.positionSeconds, 900, "at the place the web left it")
        XCTAssertTrue(audioManager.queue.contains { $0.id == "ep-1" }, "A goes back to the top of Up Next")
        let requests = await spy.playbackStateRequests
        XCTAssertEqual(requests, [Self.epOneUrl], "one episode read, of A's own row")
        XCTAssertEqual(playerManager.playbackBaselines.baseline(for: Self.epTwoUrl)?.syncedVersion, 11,
                       "adopting a row wholesale is an agreement")
        XCTAssertTrue(audioManager.claimAwaitsListener(for: adopted), "what the warm open adopted is adopt-only")
        XCTAssertFalse(playerManager.isWarmOpenReconcileInFlight, "the warm open ended")
        for _ in 0..<2_000 { await Task.yield() }
        let deadlineStarts = await starts.count
        XCTAssertEqual(deadlineStarts, 1, "one deadline for both reads: no second timer")

        // The .background / Quit flush, and step 5d's periodic push, driven the way the orchestrator drives it.
        await playerManager.syncObservedNowPlayingToProServer()?.value
        await playerManager.pushPlaybackWithCAS(
            item: adopted, positionSec: 900, nowPlaying: true, completed: false,
            client: spy, eventTime: audioManager.playbackEventTimeForSync, attempt: 1)
        let claims = await epTwoClaims(spy)
        XCTAssertTrue(claims.isEmpty, "no now-playing claim for an episode only adopted here: \(claims)")
        XCTAssertNil(playerManager.progressActionTimestamp(item: adopted, position: 900),
                     "no versionless progress row echoing the web's place")
        deadline.finish()
    }

    /// The refocus and menu-bar pull's fallback read is bounded by the same deadline as its now-playing
    /// read. The full sync's 5e keeps the client's own read: the web's manual Sync has neither the budget nor the coalescing.
    func test_theEpisodeRead_isBoundedOnRefocus_butNotInTheFullSync_table() async throws {
        let media = try PlayableAudioFixture(seconds: 120, sampleRate: 8000)
        addTeardownBlock { media.cleanUp() }
        typealias Entry = @MainActor (PlayerManager, ProPlaybackState) async -> Void
        let rows: [(name: String, entry: Entry, bounded: Bool)] = [
            ("the Mac refocus and menu-bar pull", { player, _ in await player.reconcileNowPlayingWithServer() }, true),
            ("the full sync's 5e, pre-fetched", { player, row in await player.reconcileNowPlayingWithServer(preFetchedState: row) }, false),
        ]
        for row in rows {
            try freshWarmOpenPlayer()
            let spy = ReconcileSpy()
            let (_, deadline) = await stageWarmOpenEpisodeRead(spy, media: media, holdsEpisodeRead: true)
            let player = playerManager!
            let entry = row.entry
            let fallback = fallbackRow(stampedAt: tenMinutesAgo)

            let reconcile = Task { await entry(player, fallback) }
            guard await awaitHeldEpisodeRead(spy) else {
                XCTFail("[\(row.name)] precondition: the reconcile reached the fallback's episode read")
                await spy.releasePlaybackState()
                await reconcile.value
                deadline.finish()
                continue
            }
            deadline.yield()
            let ended = await ends(reconcile)
            if row.bounded {
                XCTAssertTrue(ended, "[\(row.name)] abandoned at the deadline")
                await spy.releasePlaybackState()
                for _ in 0..<2_000 { await Task.yield() }
                XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.epOneUrl, "[\(row.name)] the late answer loaded nothing")
                XCTAssertNil(playerManager.playbackBaselines.baseline(for: Self.epTwoUrl), "[\(row.name)] B not adopted")
            } else {
                XCTAssertFalse(ended, "[\(row.name)] still waiting on the client's own read, as the web's manual Sync does")
                await spy.releasePlaybackState()
                await reconcile.value
                XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.epTwoUrl, "[\(row.name)] B picked up once the read answered")
            }
            deadline.finish()
            audioManager.stop()
        }
    }
}

/// Set when a watched warm-open task ends (`NowPlayingReconciliationTests.ends`).
@MainActor
private final class WarmOpenEnded {
    var value = false
}

/// How many times a warm open started its deadline (`NowPlayingReconciliationTests`): one budget for all of its reads.
private actor WarmOpenDeadlineStarts {
    private(set) var count = 0
    func record() { count += 1 }
}

// MARK: - Spy for Reconciliation Tests

/// A spy that conforms to `SyncClient` for testing reconciliation.
/// Since `YourPodsProClient` is an actor and can't be subclassed,
/// reconciliation uses the `SyncClient.getCurrentPlayback()` protocol method.
actor ReconcileSpy: SyncClient {
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }
    var supportsPlaybackReconciliation: Bool { true }

    private var _currentPlaybackResponse: ProPlaybackState?
    private(set) var getCurrentPlaybackCalled = false

    /// Tracks the order of calls: "getCurrentPlayback" or "syncPlayback"
    private(set) var callOrder: [String] = []

    struct PlaybackSyncCall {
        let podcastUrl: String
        let episodeUrl: String
        let nowPlaying: Bool?
        let completed: Bool?
        var clientUpdatedAt: Date? = nil
        /// Captured so apply-side tests can prove a push carries the *adopted*
        /// position rather than a superseded local one (per the sync rules).
        var positionSec: Double? = nil
    }
    private(set) var lastPlaybackSync: PlaybackSyncCall?
    /// Every `syncPlayback` call, in order. `lastPlaybackSync` keeps only the newest, so a later clear can mask a claim.
    private(set) var playbackSyncCalls: [PlaybackSyncCall] = []

    func setCurrentPlaybackResponse(_ state: ProPlaybackState?) {
        _currentPlaybackResponse = state
    }

    /// Holds `getCurrentPlayback()` open until `releaseCurrentPlayback()`, so a test can act
    /// while a fetch is in flight. The held call ignores cancellation on purpose: it stands
    /// for a reply that had already arrived when the caller was cancelled.
    private var holdsCurrentPlayback = false
    private var heldCurrentPlayback: [CheckedContinuation<Void, Never>] = []
    var isHoldingCurrentPlayback: Bool { !heldCurrentPlayback.isEmpty }
    func holdCurrentPlayback() { holdsCurrentPlayback = true }
    func releaseCurrentPlayback() {
        holdsCurrentPlayback = false
        heldCurrentPlayback.forEach { $0.resume() }
        heldCurrentPlayback = []
    }

    func getCurrentPlayback() async throws -> ProPlaybackState? {
        getCurrentPlaybackCalled = true
        callOrder.append("getCurrentPlayback")
        if holdsCurrentPlayback {
            await withCheckedContinuation { heldCurrentPlayback.append($0) }
        }
        return _currentPlaybackResponse
    }

    // MARK: - Per-episode read (`GET /playback/current?episodeUrl=`)

    private var _playbackStateResponse: ProPlaybackState?
    private var _playbackStateError: (any Error)?
    /// Every URL `getPlaybackState(episodeUrl:)` was asked for, in order.
    private(set) var playbackStateRequests: [String] = []

    func setPlaybackStateResponse(_ state: ProPlaybackState?) { _playbackStateResponse = state }
    func setPlaybackStateError(_ error: (any Error)?) { _playbackStateError = error }

    /// Holds `getPlaybackState(episodeUrl:)` open until `releasePlaybackState()`, the same shape as
    /// `holdCurrentPlayback`. The request is recorded before it parks, so a test polls
    /// `playbackStateRequests` to know the read is in flight.
    private var holdsPlaybackState = false
    private var heldPlaybackState: [CheckedContinuation<Void, Never>] = []
    var isHoldingPlaybackState: Bool { !heldPlaybackState.isEmpty }
    func holdPlaybackState() { holdsPlaybackState = true }
    func releasePlaybackState() {
        holdsPlaybackState = false
        heldPlaybackState.forEach { $0.resume() }
        heldPlaybackState = []
    }

    /// Must stay byte-identical to the `SyncClient` requirement: any difference silently binds the
    /// protocol extension's `nil` default instead, and every test using this read goes vacuous.
    func getPlaybackState(episodeUrl: String) async throws -> ProPlaybackState? {
        playbackStateRequests.append(episodeUrl)
        if holdsPlaybackState {
            await withCheckedContinuation { heldPlaybackState.append($0) }
        }
        if let error = _playbackStateError { throw error }
        return _playbackStateResponse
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
        let call = PlaybackSyncCall(
            podcastUrl: podcastUrl,
            episodeUrl: episodeUrl,
            nowPlaying: nowPlaying,
            completed: completed,
            clientUpdatedAt: clientUpdatedAt,
            positionSec: positionSec
        )
        lastPlaybackSync = call
        playbackSyncCalls.append(call)
        return nil
    }

    /// Tracks syncPlayback calls WITH the completed field.
    /// Called directly by tests that verify syncNowPlayingToProServer behavior.
    func recordPlaybackSync(podcastUrl: String, episodeUrl: String, nowPlaying: Bool?, completed: Bool?) {
        lastPlaybackSync = PlaybackSyncCall(
            podcastUrl: podcastUrl,
            episodeUrl: episodeUrl,
            nowPlaying: nowPlaying,
            completed: completed
        )
    }

    // MARK: - Unused protocol stubs
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }
    private(set) var uploadedActionCount = 0
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        uploadedActionCount += actions.count
        return []
    }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: items, droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func deleteQueueItem(episodeUrl: String) async throws {}
}

// MARK: - From CrossDeviceSyncBugTests.swift

/// Regression tests for three cross-device sync bugs:
///
/// Bug 1: `completed: true` sent for the wrong episode (reads currentItem after auto-advance)
/// Bug 2: Previous episode's `nowPlaying` not cleared when switching tracks
/// Bug 3: Queue sync pushes the whole queue on a fresh device / doesn't restore currentItem
@MainActor
final class CrossDeviceSyncBugTests: XCTestCase {

    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var podcastManager: PodcastManager!
    private var container: ModelContainer!

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
        UserDefaults.standard.removeObject(forKey: "proQueueSyncCompleted")
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        podcastManager = PodcastManager(modelContext: container.mainContext)
        playerManager.podcastManager = podcastManager
    }

    override func tearDown() async throws {
        playerManager = nil
        audioManager = nil
        podcastManager = nil
        container = nil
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

    // MARK: - Bug 1: completed:true sent for wrong episode

    /// When an episode completes, the `completed: true` flag must be sent
    /// with the FINISHED episode's metadata — not the auto-advanced next episode.
    func test_syncCompletedEpisode_sendsCompletedForFinishedItem() async {
        // Completions queue only for a YourPods profile (audit 05.15).
        activateYourPodsTestProfile(id: "test-cross-device-completion", on: podcastManager)
        defer {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
            UserDefaults.standard.removeObject(forKey: "serverProfiles")
            try? FileManager.default.removeItem(
                at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: "test-cross-device-completion"))
        }
        let spy = PlaybackSyncSpy()
        await spy.setSupportsQueue(true)
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let finishedItem = makeQueueItem(
            id: "ep-finished",
            title: "Finished Episode",
            audioUrl: "https://example.com/finished.mp3",
            durationSeconds: 3600
        )

        // Simulate: episode just completed, auto-advance already loaded next episode
        let nextItem = makeQueueItem(
            id: "ep-next",
            title: "Next Episode",
            audioUrl: "https://example.com/next.mp3"
        )
        audioManager.currentItem = nextItem

        // Call the new method that takes the completed item explicitly
        playerManager.syncCompletedEpisodeToProServer(
            finishedItem, authoritativeDurationSec: 3600, reportedPositionSec: 3600)

        // Completion now flows through the durable outbox; drain it to assert the eventual push.
        await podcastManager.drainCompletionOutbox(using: spy, baselines: nil)

        // THEN: The completed sync should reference the FINISHED episode, not the current one
        let calls = await spy.playbackSyncCalls
        let completedCall = calls.first { $0.completed == true }
        XCTAssertNotNil(completedCall, "A completed: true call must be sent")
        XCTAssertEqual(completedCall?.episodeGuid, "ep-finished",
                       "completed: true must reference the finished episode, not the auto-advanced one")
        XCTAssertEqual(completedCall?.nowPlaying, false,
                       "completed episode must have nowPlaying: false")
    }

    /// The completed sync must include the correct position (= duration) for the finished episode.
    func test_syncCompletedEpisode_sendsCorrectPosition() async {
        // Completions queue only for a YourPods profile (audit 05.15).
        activateYourPodsTestProfile(id: "test-cross-device-completion", on: podcastManager)
        defer {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
            UserDefaults.standard.removeObject(forKey: "serverProfiles")
            try? FileManager.default.removeItem(
                at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: "test-cross-device-completion"))
        }
        let spy = PlaybackSyncSpy()
        await spy.setSupportsQueue(true)
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let finishedItem = makeQueueItem(
            id: "ep-finished",
            title: "Finished Episode",
            durationSeconds: 1800
        )

        playerManager.syncCompletedEpisodeToProServer(
            finishedItem, authoritativeDurationSec: 1800, reportedPositionSec: 1800)

        // Completion now flows through the durable outbox; drain it to assert the eventual push.
        await podcastManager.drainCompletionOutbox(using: spy, baselines: nil)

        let calls = await spy.playbackSyncCalls
        let completedCall = calls.first { $0.completed == true }
        XCTAssertNotNil(completedCall)
        // Position should equal duration (episode is fully played)
        XCTAssertEqual(completedCall?.positionSec, 1800,
                       "Completed episode position should equal its duration")
        XCTAssertEqual(completedCall?.durationSec, 1800)
    }

    // MARK: - Bug 2: Previous nowPlaying not cleared

    /// When switching to a new episode, the previous episode should get
    /// `nowPlaying: false` sent to the server.
    func test_handleItemChanged_clearsPreviousEpisodeNowPlaying() async {
        let spy = PlaybackSyncSpy()
        await spy.setSupportsQueue(true)
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let previousItem = makeQueueItem(
            id: "ep-previous",
            title: "Previous Episode",
            audioUrl: "https://example.com/previous.mp3"
        )

        let newItem = makeQueueItem(
            id: "ep-new",
            title: "New Episode",
            audioUrl: "https://example.com/new.mp3"
        )

        // Simulate: user was playing previousItem, then switches to newItem
        audioManager.currentItem = previousItem
        // Set the previous item tracking
        playerManager.trackPreviousItem(previousItem)

        // Now switch to new item (this triggers handleItemChanged internally)
        audioManager.currentItem = newItem
        playerManager.syncNowPlayingToProServer(nowPlaying: true, clearingPrevious: previousItem)

        try? await Task.sleep(for: .milliseconds(200))

        let calls = await spy.playbackSyncCalls

        // Should have a nowPlaying: false call for the previous episode
        let clearCall = calls.first { $0.episodeGuid == "ep-previous" && $0.nowPlaying == false }
        XCTAssertNotNil(clearCall,
                        "Previous episode must have nowPlaying: false sent to server")

        // And a nowPlaying: true call for the new episode
        let newCall = calls.first { $0.episodeGuid == "ep-new" && $0.nowPlaying == true }
        XCTAssertNotNil(newCall,
                        "New episode must have nowPlaying: true sent to server")
    }

    // MARK: - Bug 3: Queue sync on fresh device

    /// Per the sync rules: on a fresh device, syncQueueWithServer adopts the
    /// server queue as Up Next and must NOT treat a sortOrder-0 item as the
    /// now-playing episode. sortOrder 0 is a valid Up Next position — the web
    /// "add to top of queue" feature inserts there (server `AddToQueue addToTop`).
    /// Now-playing is restored separately from the playback channel.
    func test_syncQueueWithServer_freshDevice_adoptsAllAsUpNext_doesNotLiftSortOrderZero() async {
        let spy = PlaybackSyncSpy()
        await spy.setSupportsQueue(true)
        await spy.setCurrentPlayback(nil)  // no now-playing on the playback channel
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/top.mp3",
                          episodeGuid: "ep-top", sortOrder: 0, positionSec: 0,
                          title: "Added To Top", podcastTitle: "Great Podcast",
                          durationSec: 3600),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/up-next-1.mp3",
                          episodeGuid: "ep-up-next-1", sortOrder: 1, positionSec: 0,
                          title: "Up Next 1", podcastTitle: "Great Podcast",
                          durationSec: 1800),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/up-next-2.mp3",
                          episodeGuid: "ep-up-next-2", sortOrder: 2, positionSec: 120,
                          title: "Up Next 2", podcastTitle: "Great Podcast",
                          durationSec: 2400),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Verify precondition: fresh device state
        XCTAssertNil(audioManager.currentItem, "Precondition: no current item on fresh device")
        XCTAssertTrue(audioManager.queue.isEmpty, "Precondition: empty queue on fresh device")

        // WHEN
        await playerManager.syncQueueWithServer()

        // THEN: nothing is lifted as now-playing (playback channel had none)
        XCTAssertNil(audioManager.currentItem,
                     "A sortOrder-0 queue item must NOT be mistaken for now-playing")

        // AND: every server item becomes Up Next, in order
        XCTAssertEqual(audioManager.queue.map(\.id), ["ep-top", "ep-up-next-1", "ep-up-next-2"],
                       "All server items (including sortOrder 0) become Up Next")
    }

    /// Per the sync rules: on a fresh device, the now-playing episode is
    /// restored from the playback channel (/playback/current), and if that episode
    /// also appears in the queue (legacy leak), it is excluded from Up Next.
    func test_syncQueueWithServer_freshDevice_restoresNowPlayingFromPlaybackChannel() async {
        let spy = PlaybackSyncSpy()
        await spy.setSupportsQueue(true)
        await spy.setCurrentPlayback(ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/now.mp3",
            episodeGuid: "ep-now",
            positionSec: 1234,
            durationSec: 3600,
            title: "Now Playing",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: false,
            hidden: nil
        ))
        await spy.setServerQueue([
            // Legacy leak: the now-playing episode also left in the queue.
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/now.mp3",
                          episodeGuid: "ep-now", sortOrder: 0, positionSec: 1234,
                          title: "Now Playing", podcastTitle: "Podcast", durationSec: 3600),
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/up-next.mp3",
                          episodeGuid: "ep-up-next", sortOrder: 1, positionSec: 0,
                          title: "Up Next", podcastTitle: "Podcast", durationSec: 1800),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        await playerManager.syncQueueWithServer()

        // Now-playing restored from the playback channel, with its position
        XCTAssertEqual(audioManager.currentItem?.id, "ep-now",
                       "Now-playing must be restored from the playback channel")
        XCTAssertEqual(audioManager.currentItem?.positionSeconds, 1234,
                       "Restored now-playing must carry its server position")

        // The now-playing episode must NOT also appear in Up Next
        XCTAssertEqual(audioManager.queue.map(\.id), ["ep-up-next"],
                       "Now-playing must be excluded from the adopted Up Next queue")
    }

    /// On a fresh device, syncQueueWithServer should NOT push local auto-queued
    /// items back to the server. The server queue is authoritative.
    func test_syncQueueWithServer_freshDevice_doesNotPushBackToServer() async {
        let spy = PlaybackSyncSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/ep1.mp3",
                          episodeGuid: "ep-1", sortOrder: 0, positionSec: 500,
                          title: "Episode 1", podcastTitle: "Podcast",
                          durationSec: 3600),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Precondition: fresh device
        XCTAssertNil(audioManager.currentItem)
        XCTAssertTrue(audioManager.queue.isEmpty)

        await playerManager.syncQueueWithServer()

        // THEN: syncQueue (POST) should NOT have been called
        // On a fresh device, we adopt wholesale — no push needed
        let syncCalled = await spy.syncQueueCalled
        XCTAssertFalse(syncCalled,
                       "Fresh device should adopt server queue without pushing back")
    }

    /// Regression guard: existing device (has items) should still merge normally.
    func test_syncQueueWithServer_existingDevice_mergesNormally() async {
        let spy = PlaybackSyncSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([
            QueueSyncItem(podcastUrl: "https://example.com/feed.xml",
                          episodeUrl: "https://example.com/server-ep.mp3",
                          episodeGuid: "ep-server", sortOrder: 1, positionSec: 0,
                          title: "Server Episode", podcastTitle: "Server Podcast"),
        ])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Existing device has a current item and queue
        let currentItem = makeQueueItem(id: "ep-current", title: "Currently Playing")
        audioManager.currentItem = currentItem
        audioManager.appendToQueue([
            makeQueueItem(id: "ep-local", title: "Local Episode")
        ])

        await playerManager.syncQueueWithServer()

        // THEN: Normal merge behavior — local items preserved, server items added
        XCTAssertEqual(audioManager.currentItem?.id, "ep-current",
                       "Existing currentItem must be preserved during normal merge")

        // Push should have been called (normal merge path)
        let syncCalled = await spy.syncQueueCalled
        XCTAssertTrue(syncCalled,
                      "Existing device should push merged queue to server")

        // Both local and server items should be present
        let queueIds = audioManager.queue.map(\.id)
        XCTAssertTrue(queueIds.contains("ep-local"), "Local item must remain")
        XCTAssertTrue(queueIds.contains("ep-server"), "Server item must be merged in")
    }

    /// On a fresh device with an empty server queue, nothing should crash
    /// and the state should remain empty.
    func test_syncQueueWithServer_freshDevice_emptyServerQueue_noOp() async {
        let spy = PlaybackSyncSpy()
        await spy.setSupportsQueue(true)
        await spy.setServerQueue([])
        playerManager.setSyncClient(spy, deviceId: "test-device")

        XCTAssertNil(audioManager.currentItem)
        XCTAssertTrue(audioManager.queue.isEmpty)

        await playerManager.syncQueueWithServer()

        XCTAssertNil(audioManager.currentItem, "Empty server queue should leave currentItem nil")
        XCTAssertTrue(audioManager.queue.isEmpty, "Empty server queue should leave queue empty")
    }
}

// MARK: - Spy: Tracks playback sync calls with full parameter capture

/// A spy sync client that captures all playback sync calls with their parameters,
/// including `completed` and `nowPlaying` flags.
actor PlaybackSyncSpy: SyncClient {
    private var _supportsQueueSync: Bool = true
    var supportsQueueSync: Bool { _supportsQueueSync }
    var supportsSettingsSync: Bool { false }

    // Queue tracking
    var syncQueueCalled = false
    var getQueueCalled = false
    var syncedQueueItems: [QueueSyncItem] = []
    private var serverQueue: [QueueSyncItem] = []
    private var syncResponse: [QueueSyncItem]?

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
        let clientUpdatedAt: Date?
    }
    var playbackSyncCalls: [PlaybackSyncCall] = []

    // Configurable now-playing response from the playback channel (/playback/current).
    private var _currentPlayback: ProPlaybackState?

    func setSupportsQueue(_ value: Bool) { _supportsQueueSync = value }
    func setServerQueue(_ items: [QueueSyncItem]) { serverQueue = items }
    func setSyncResponse(_ items: [QueueSyncItem]) { syncResponse = items }
    func setCurrentPlayback(_ state: ProPlaybackState?) { _currentPlayback = state }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        syncQueueCalled = true
        return QueueSyncResult(items: syncResponse ?? items, droppedItems: [])
    }

    func getQueue() async throws -> [QueueSyncItem] {
        getQueueCalled = true
        return serverQueue
    }

    func deleteQueueItem(episodeUrl: String) async throws {}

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
        playbackSyncCalls.append(PlaybackSyncCall(
            podcastUrl: podcastUrl,
            episodeUrl: episodeUrl,
            episodeGuid: episodeGuid,
            positionSec: positionSec,
            durationSec: durationSec,
            nowPlaying: nowPlaying,
            completed: completed,
            deviceId: deviceId,
            clientUpdatedAt: clientUpdatedAt
        ))
        return nil
    }

    func getCurrentPlayback() async throws -> ProPlaybackState? { _currentPlayback }
    var supportsPlaybackReconciliation: Bool { _currentPlayback != nil }

    // MARK: - Unused protocol stubs
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

// MARK: - From PlaybackSyncImprovementTests.swift

/// Tests for playback & sync pipeline improvements:
/// - syncPlaybackState uses incremental sync (force: false)
/// - Manual seek triggers debounced server sync
/// - Queue push only fires on membership/order changes, not position-only
/// - Action map pruning (old entries + unsubscribed podcasts)
/// - Crash-safe batch episode action uploads
/// - Queue dedup assertions
@MainActor
final class PlaybackSyncImprovementTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private let testProfileId = "test-profile-sync-improvements"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext

        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        podcastManager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        settingsManager = SettingsManager.withTestAccounts()
        downloadManager = DownloadManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager
        playerManager.settingsManager = settingsManager
        podcastManager.downloadManager = downloadManager
        podcastManager.settingsManager = settingsManager
    }

    override func tearDown() async throws {
        clearTestDefaults()
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        podcastManager = nil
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
            "episodeActionMap",
            "syncConflictStrategy",
            "savedQueue",
            "savedCurrentItem",
            "savedCurrentPosition",
            "syncConflictCounts",
            "pendingUploadGuids",
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    @discardableResult
    private func insertPodcast(
        url: String = "https://example.com/feed",
        title: String = "Test Podcast",
        episodeCount: Int = 3
    ) -> Podcast {
        let podcast = Podcast(url: url, title: title)
        context.insert(podcast)
        for i in 1...episodeCount {
            let ep = Episode(
                guid: "ep-\(i)-\(url.hashValue)",
                title: "Episode \(i)",
                audioUrl: "https://example.com/ep\(i).mp3",
                pubDate: Date().addingTimeInterval(Double(-i * 86400)),
                durationSeconds: 3600,
                podcast: podcast
            )
            context.insert(ep)
        }
        try! context.save()
        podcastManager.associateWithCurrentProfile(url: url)
        podcastManager.loadSubscriptions()
        return podcast
    }

    // MARK: - syncPlaybackState uses incremental sync

    /// syncPlaybackState should call syncEpisodeActions with force: false
    /// so it only pulls actions since the last sync, not the entire history.
    func test_syncPlaybackState_usesIncrementalSync() async throws {
        let podcast = insertPodcast()
        let spy = SpySyncClientTrackingForce()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Set a currentItem so syncPlaybackState doesn't bail out
        let item = QueueItem(
            id: podcast.episodes.first!.guid,
            title: "Test",
            podcastTitle: "Test Pod",
            audioUrl: "https://example.com/ep1.mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 100,
            podcastUrl: podcast.url,
            pubDate: nil
        )
        audioManager.currentItem = item

        // WHEN
        await playerManager.syncPlaybackState()

        // THEN: the spy should have been called with since > 0 (incremental)
        // or at minimum, force should have been false
        let sinceCalls = await spy.getEpisodeActionsSinceCalls
        XCTAssertFalse(sinceCalls.isEmpty, "syncPlaybackState should call getEpisodeActions")
        // When force=false and there's a previous sync timestamp, since > 0.
        // When force=true, since=0 (full pull). We set a previous timestamp to verify.
        // First, seed a previous sync timestamp
        UserDefaults.standard.set(1000, forKey: "lastEpisodeActionSync_\(testProfileId)")
        podcastManager.loadActionMap()

        await playerManager.syncPlaybackState()
        let calls2 = await spy.getEpisodeActionsSinceCalls
        // The last call should have since = 1000 (incremental), not 0 (full).
        //
        // Hard-unwrapped. The `sinceCalls` assertion above pins the FIRST sync's
        // calls; `calls2` is a second, separately-dispatched sync, and nothing
        // pinned it. A regression that stopped the second sync from pulling at
        // all leaves `calls2` holding only the first sync's entries — or, if the
        // spy were reset, empty — and the incremental assertion is simply never
        // reached.
        let lastSince = try XCTUnwrap(
            calls2.last,
            "the second syncPlaybackState must itself pull episode actions — there is no 'since' to check otherwise"
        )
        XCTAssertGreaterThan(lastSince, 0,
            "syncPlaybackState must use incremental sync (since > 0), got since=\(lastSince)")
    }

    // MARK: - Seek triggers debounced server sync

    /// When the user seeks, an episode action should be queued for server sync.
    func test_seek_triggersServerSync() async {
        let podcast = insertPodcast()
        let spy = SpySyncClientTrackingForce()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let item = QueueItem(
            id: podcast.episodes.first!.guid,
            title: "Test",
            podcastTitle: "Test Pod",
            audioUrl: "https://example.com/ep1.mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 100,
            podcastUrl: podcast.url,
            pubDate: nil
        )
        audioManager.currentItem = item
        audioManager.currentPosition = 100

        // WHEN: user seeks
        playerManager.seekAndSync(to: 2000)

        // Wait for debounce (1.5s + small margin)
        try? await Task.sleep(for: .seconds(2.0))

        // THEN: an episode action should have been uploaded
        let uploadCalls = await spy.uploadedActions
        XCTAssertFalse(uploadCalls.isEmpty,
            "Seek should trigger a debounced server sync with episode action upload")
        if let lastAction = uploadCalls.last {
            XCTAssertEqual(lastAction.position, 2000,
                "Uploaded action should contain the seek target position")
        }
    }

    /// Rapid seeks should be debounced — only the last seek position should sync.
    func test_rapidSeeks_areDebouncedToLastPosition() async {
        let podcast = insertPodcast()
        let spy = SpySyncClientTrackingForce()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let item = QueueItem(
            id: podcast.episodes.first!.guid,
            title: "Test",
            podcastTitle: "Test Pod",
            audioUrl: "https://example.com/ep1.mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 100,
            podcastUrl: podcast.url,
            pubDate: nil
        )
        audioManager.currentItem = item

        // WHEN: user scrubs rapidly through multiple positions
        playerManager.seekAndSync(to: 500)
        playerManager.seekAndSync(to: 1000)
        playerManager.seekAndSync(to: 1500)
        playerManager.seekAndSync(to: 2000)

        // Wait for debounce
        try? await Task.sleep(for: .seconds(2.0))

        // THEN: only one upload, at the LAST position
        let uploadCalls = await spy.uploadedActions
        // Should have at most 1 upload (debounced)
        XCTAssertEqual(uploadCalls.count, 1,
            "Rapid seeks should be debounced to a single upload, got \(uploadCalls.count)")
        XCTAssertEqual(uploadCalls.first?.position, 2000,
            "Debounced upload should contain the final seek position (2000)")
    }

    // MARK: - Action map pruning

    /// Prune should remove entries older than 90 days.
    func test_pruneActionMap_removesOldEntries() {
        let now = Int(Date().timeIntervalSince1970)
        let oldTimestamp = now - (91 * 86400) // 91 days ago
        let recentTimestamp = now - (30 * 86400) // 30 days ago

        let podcast = insertPodcast()
        let episodeGuid = podcast.episodes.first!.guid

        // Seed action map with old and recent entries
        let oldAction = EpisodeAction(
            podcast: "https://old.com/feed", episode: "https://old.com/ep.mp3",
            guid: "old-episode-guid", action: "play",
            timestamp: oldTimestamp, position: 100, started: 0, total: 3600, device: "test"
        )
        let recentAction = EpisodeAction(
            podcast: podcast.url, episode: podcast.episodes.first!.audioUrl ?? "",
            guid: episodeGuid, action: "play",
            timestamp: recentTimestamp, position: 200, started: 0, total: 3600, device: "test"
        )
        let map: [String: EpisodeAction] = [
            "old-episode-guid": oldAction,
            episodeGuid: recentAction,
        ]
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: "episodeActionMap")
        }
        podcastManager.loadActionMap()

        XCTAssertEqual(podcastManager.actionMap.count, 2, "Should start with 2 entries")

        // WHEN
        podcastManager.pruneActionMap()

        // THEN: old entry removed, recent entry kept
        XCTAssertEqual(podcastManager.actionMap.count, 1,
            "Old entry (91 days) should be pruned")
        XCTAssertNotNil(podcastManager.actionMap[episodeGuid],
            "Recent entry should be kept")
        XCTAssertNil(podcastManager.actionMap["old-episode-guid"],
            "Old entry should be removed")
    }

    /// Prune should keep entries for subscribed podcasts even if old.
    func test_pruneActionMap_keepsSubscribedEvenIfOld() {
        let now = Int(Date().timeIntervalSince1970)
        let oldTimestamp = now - (120 * 86400) // 120 days ago

        let podcast = insertPodcast()
        let episodeGuid = podcast.episodes.first!.guid

        let oldButSubscribed = EpisodeAction(
            podcast: podcast.url, episode: podcast.episodes.first!.audioUrl ?? "",
            guid: episodeGuid, action: "play",
            timestamp: oldTimestamp, position: 200, started: 0, total: 3600, device: "test"
        )
        let map: [String: EpisodeAction] = [episodeGuid: oldButSubscribed]
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: "episodeActionMap")
        }
        podcastManager.loadActionMap()

        // WHEN
        podcastManager.pruneActionMap()

        // THEN: entry is kept because the podcast is still subscribed
        XCTAssertEqual(podcastManager.actionMap.count, 1,
            "Old entry for subscribed podcast should be kept")
    }

    // MARK: - Crash-safe batch uploads

    /// Pending upload GUIDs should be tracked and persisted.
    func test_pendingUploadGuids_arePersisted() async {
        let podcast = insertPodcast()
        let spy = SpySyncClientTrackingForce()
        podcastManager.setSyncClient(spy, deviceId: "test-device")

        let action = EpisodeAction(
            podcast: podcast.url, episode: "https://example.com/ep1.mp3",
            guid: podcast.episodes.first!.guid, action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 500, started: 0, total: 3600, device: "test-device"
        )

        // WHEN: action is sent
        podcastManager.bufferEpisodeAction(action)

        // THEN: action should be in the outbox
        XCTAssertFalse(podcastManager.episodeActionSync.outbox.isEmpty,
            "Action should be tracked in the outbox after bufferEpisodeAction")
        XCTAssertNotNil(podcastManager.episodeActionSync.outbox[podcast.episodes.first!.guid],
            "Action GUID should be in the outbox")
    }

    /// Flush should upload all pending actions and clear the pending set on success.
    func test_flushPendingActions_uploadsAndClears() async {
        let podcast = insertPodcast()
        let spy = SpySyncClientTrackingForce()
        podcastManager.setSyncClient(spy, deviceId: "test-device")

        let guid = podcast.episodes.first!.guid
        let action = EpisodeAction(
            podcast: podcast.url, episode: "https://example.com/ep1.mp3",
            guid: guid, action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: 500, started: 0, total: 3600, device: "test-device"
        )
        podcastManager.bufferEpisodeAction(action)

        // WHEN: flush
        await podcastManager.flushPendingActions()

        // THEN: outbox should be empty, upload should have occurred
        XCTAssertTrue(podcastManager.episodeActionSync.outbox.isEmpty,
            "Outbox should be cleared after successful flush")
        let uploads = await spy.uploadedActions
        XCTAssertFalse(uploads.isEmpty, "Actions should have been uploaded")
    }

    // MARK: - Dirty-tracking for queue push

    /// onQueueMembershipChanged should NOT fire for position-only updates.
    func test_queuePositionUpdate_doesNotFireMembershipChanged() {
        var membershipChangedCount = 0
        audioManager.onQueueMembershipChanged = { membershipChangedCount += 1 }

        // Add items to queue (triggers membership change)
        let item = QueueItem(
            id: "ep-1", title: "Test", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep1.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 100,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.appendToQueue([item])
        let addCount = membershipChangedCount

        // WHEN: position-only update
        audioManager.updateQueueItemPosition(id: "ep-1", positionSeconds: 200)

        // THEN: membership count should NOT have increased
        XCTAssertEqual(membershipChangedCount, addCount,
            "Position-only update should NOT fire onQueueMembershipChanged")
    }

    /// Adding an item SHOULD fire onQueueMembershipChanged.
    func test_queueAdd_firesMembershipChanged() {
        var fired = false
        audioManager.onQueueMembershipChanged = { fired = true }

        let item = QueueItem(
            id: "ep-1", title: "Test", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep1.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 100,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )

        // WHEN
        audioManager.appendToQueue([item])

        // THEN
        XCTAssertTrue(fired, "Adding item should fire onQueueMembershipChanged")
    }

    /// Removing an item SHOULD fire onQueueMembershipChanged.
    func test_queueRemove_firesMembershipChanged() {
        let item = QueueItem(
            id: "ep-1", title: "Test", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep1.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 100,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.appendToQueue([item])

        var fired = false
        audioManager.onQueueMembershipChanged = { fired = true }

        // WHEN
        audioManager.removeFromQueue(item)

        // THEN
        XCTAssertTrue(fired, "Removing item should fire onQueueMembershipChanged")
    }
    // MARK: - forceSyncProgress cancels pending seek debounce

    /// When the app backgrounds during a scrub, forceSyncProgress should
    /// cancel the pending seekSyncTask to prevent a stale/duplicate sync
    /// from firing later and overwriting the position already flushed.
    func test_forceSyncProgress_cancelsPendingSeekDebounce() async {
        let podcast = insertPodcast()
        let spy = SpySyncClientTrackingForce()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let item = QueueItem(
            id: podcast.episodes.first!.guid,
            title: "Test",
            podcastTitle: "Test Pod",
            audioUrl: "https://example.com/ep1.mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 100,
            podcastUrl: podcast.url,
            pubDate: nil
        )
        audioManager.currentItem = item
        audioManager.currentPosition = 100

        // WHEN: user seeks (starts a debounce timer)
        playerManager.seekAndSync(to: 2000)

        // THEN: immediately background — forceSyncProgress fires
        playerManager.forceSyncProgress()

        // Wait for the seek debounce period to expire
        try? await Task.sleep(for: .seconds(2.0))

        // The seek's debounced action should NOT have fired —
        // forceSyncProgress already flushed and cancelled it.
        let uploadCalls = await spy.uploadedActions
        // forceSyncProgress sends 1 action; the debounce should NOT send another
        XCTAssertLessThanOrEqual(uploadCalls.count, 1,
            "forceSyncProgress must cancel pending seekSyncTask — got \(uploadCalls.count) uploads " +
            "instead of at most 1 (the forceSyncProgress action itself)")
    }
}

// MARK: - Spy SyncClient that tracks force/since parameters

actor SpySyncClientTrackingForce: SyncClient {
    var getEpisodeActionsSinceCalls: [Int] = []
    var uploadedActions: [EpisodeAction] = []

    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { false }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        uploadedActions.append(contentsOf: actions)
        return []
    }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] {
        getEpisodeActionsSinceCalls.append(since)
        return []
    }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

// MARK: - Pre-Fetch Reconciliation & Post-Sync Cleanup Tests

/// Tests for the fix where Step 5b's nowPlaying push overwrites the server's
/// completed state before Step 5c can read it, and for post-sync queue cleanup
/// that removes completed episodes from the AudioManager queue.
@MainActor
final class ForegroundSyncCompletionTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private let testProfileId = "test-profile-fgsync"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        podcastManager = PodcastManager(modelContext: context)
        settingsManager = SettingsManager.withTestAccounts()
        downloadManager = DownloadManager()

        playerManager.podcastManager = podcastManager
        playerManager.settingsManager = settingsManager
        podcastManager.downloadManager = downloadManager
        podcastManager.settingsManager = settingsManager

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
    }

    override func tearDown() async throws {
        clearTestDefaults()
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        podcastManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        let keys = [
            "activeProfileId",
            "serverProfiles",
            "episodeActionMap",
            "savedQueue",
            "savedCurrentItem",
            "savedCurrentPosition",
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

    // MARK: - Bug 1: Pre-fetch server state before push

    /// When `reconcileNowPlayingWithServer(preFetchedState:)` receives a pre-fetched
    /// completed state, it must mark the episode as played — even though a fresh
    /// `getCurrentPlayback()` would now return the overwritten state from Step 5b.
    func test_reconcile_preFetchedCompleted_marksPlayedAndAdvances() async {
        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-1")

        // Pre-fetched state: server says this episode is completed (from web player)
        let preFetchedState = ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-1.mp3",
            episodeGuid: "ep-1",
            positionSec: 3600,
            durationSec: 3600,
            title: "Episode 1",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: false,
            completed: true,
            hidden: nil
        )

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: preFetchedState)

        // The completed episode must be cleared from the player
        XCTAssertNil(audioManager.currentItem,
                     "Pre-fetched completed state must clear the current episode")
    }

    /// The pre-fetched flow must NOT call getCurrentPlayback() again —
    /// it should use the provided state directly.
    func test_reconcile_preFetched_doesNotCallGetCurrentPlaybackAgain() async {
        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        audioManager.currentItem = makeQueueItem(id: "ep-1")

        let preFetchedState = ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/ep-1.mp3",
            episodeGuid: "ep-1",
            positionSec: 3600,
            durationSec: 3600,
            title: "Episode 1",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: false,
            completed: true,
            hidden: nil
        )

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: preFetchedState)

        let wasCalled = await spy.getCurrentPlaybackCalled
        XCTAssertFalse(wasCalled,
                       "Pre-fetched path must NOT call getCurrentPlayback() — it uses the provided state")
    }

    // MARK: - Bug 1a: Empty player adopts the server's now-playing (web→iOS handoff)

    /// THE FIX. When iOS has NO current item (queue consumed, or nothing started
    /// this session) and the server reports a fresh now-playing episode that was
    /// set on the web, the routine per-sync reconcile must ADOPT it into the mini
    /// player. Previously `reconcileNowPlayingWithServer(preFetchedState:)` bailed
    /// at the `currentItem != nil` guard, so the web episode was fetched and then
    /// discarded — the user picked up iOS to an empty mini player.
    func test_reconcile_emptyPlayer_adoptsServerNowPlaying() async {
        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Precondition: the player is empty (the reported symptom's state)
        XCTAssertNil(audioManager.currentItem)

        let preFetchedState = ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/web-ep.mp3",
            episodeGuid: "web-ep",
            positionSec: 300,
            durationSec: 1800,
            title: "Played on Web",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        )

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: preFetchedState)

        XCTAssertEqual(audioManager.currentItem?.audioUrl, "https://example.com/web-ep.mp3",
                       "Empty player must adopt the server's now-playing episode set on the web")
        XCTAssertFalse(audioManager.isPlaying,
                       "Adopted episode must load PAUSED — the user presses play when ready")
    }

    /// The adopted episode must load at the server's last position so the user
    /// resumes exactly where they left off on the web.
    func test_reconcile_emptyPlayer_adoptsAtServerPosition() async {
        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let preFetchedState = ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/web-ep.mp3",
            episodeGuid: "web-ep",
            positionSec: 754,
            durationSec: 1800,
            title: "Played on Web",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        )

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: preFetchedState)

        XCTAssertEqual(audioManager.currentItem?.positionSeconds, 754,
                       "Adopted episode must resume at the server's last position")
    }

    /// CONSTRAINT (c): a completed server episode must NEVER be resurrected into an
    /// empty player. (The server already filters completed rows out of
    /// /playback/current, but the client guards defensively too.)
    func test_reconcile_emptyPlayer_serverCompleted_doesNotAdopt() async {
        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let preFetchedState = ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/web-ep.mp3",
            episodeGuid: "web-ep",
            positionSec: 1800,
            durationSec: 1800,
            title: "Finished on Web",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: false,
            completed: true,
            hidden: nil
        )

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: preFetchedState)

        XCTAssertNil(audioManager.currentItem,
                     "A completed server episode must NOT be resurrected into an empty player")
    }

    /// CONSTRAINT: only a row the server actually marks now-playing is adopted.
    /// A stray position-only row (nowPlaying != true) must not surface as the player.
    func test_reconcile_emptyPlayer_serverNotNowPlaying_doesNotAdopt() async {
        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let preFetchedState = ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/web-ep.mp3",
            episodeGuid: "web-ep",
            positionSec: 300,
            durationSec: 1800,
            title: "Not now-playing",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: false,
            completed: nil,
            hidden: nil
        )

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: preFetchedState)

        XCTAssertNil(audioManager.currentItem,
                     "A non-now-playing server row must NOT be adopted into an empty player")
    }

    /// CONSTRAINT: a stale (>24h) now-playing state must not be adopted — mirrors the
    /// login-restore staleness guard so a day-old web session doesn't surprise-load.
    func test_reconcile_emptyPlayer_staleState_doesNotAdopt() async {
        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let preFetchedState = ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: "https://example.com/web-ep.mp3",
            episodeGuid: "web-ep",
            positionSec: 300,
            durationSec: 1800,
            title: "Stale web session",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(-25 * 3600)),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        )

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: preFetchedState)

        XCTAssertNil(audioManager.currentItem,
                     "A >24h-old now-playing state must NOT be adopted into an empty player")
    }

    /// CONSTRAINT: nil server state on an empty player stays a no-op (nothing to adopt).
    func test_reconcile_emptyPlayer_serverNil_isNoOp() async {
        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: nil)

        XCTAssertNil(audioManager.currentItem,
                     "Nil server state on an empty player must remain a no-op")
    }

    // MARK: - Bug 2: Post-sync queue cleanup

    /// After episode actions mark an episode as isPlayed in SwiftData,
    /// `clearPlayedEpisodesFromQueue` must remove it from the mini player.
    func test_postSync_clearsPlayedCurrentItem() async {
        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Create the episode in SwiftData and mark it as played
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        context.insert(podcast)
        let episode = Episode(
            guid: "ep-played",
            title: "Played Episode",
            audioUrl: "https://example.com/ep-played.mp3",
            podcast: podcast
        )
        episode.isPlayed = true
        episode.listenedSeconds = 3600
        context.insert(episode)
        try! context.save()

        // Load the played episode as the current item in the mini player
        audioManager.currentItem = makeQueueItem(
            id: "ep-played",
            title: "Played Episode",
            audioUrl: "https://example.com/ep-played.mp3",
            positionSeconds: 3600,
            durationSeconds: 3600
        )

        // Run post-sync cleanup
        playerManager.clearPlayedEpisodesFromQueue(podcastManager: podcastManager)

        // The played episode must be cleared from the mini player
        XCTAssertNil(audioManager.currentItem,
                     "Post-sync cleanup must clear played episodes from the mini player")
    }

    /// Unplayed episodes must NOT be cleared by post-sync cleanup.
    func test_postSync_preservesUnplayedCurrentItem() async {
        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Create the episode in SwiftData — NOT played
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        context.insert(podcast)
        let episode = Episode(
            guid: "ep-inprog",
            title: "In Progress",
            audioUrl: "https://example.com/ep-inprog.mp3",
            podcast: podcast
        )
        episode.isPlayed = false
        episode.listenedSeconds = 120
        context.insert(episode)
        try! context.save()

        audioManager.currentItem = makeQueueItem(
            id: "ep-inprog",
            title: "In Progress",
            audioUrl: "https://example.com/ep-inprog.mp3",
            positionSeconds: 120,
            durationSeconds: 3600
        )

        playerManager.clearPlayedEpisodesFromQueue(podcastManager: podcastManager)

        XCTAssertNotNil(audioManager.currentItem,
                        "Unplayed episodes must NOT be cleared by post-sync cleanup")
        XCTAssertEqual(audioManager.currentItem?.id, "ep-inprog")
    }

    /// Post-sync cleanup must also remove played episodes from the Up Next queue.
    func test_postSync_removesPlayedQueueItems() async {
        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        context.insert(podcast)

        // Episode A: played
        let epA = Episode(
            guid: "ep-a",
            title: "Episode A",
            audioUrl: "https://example.com/ep-a.mp3",
            podcast: podcast
        )
        epA.isPlayed = true
        epA.listenedSeconds = 3600
        context.insert(epA)

        // Episode B: not played
        let epB = Episode(
            guid: "ep-b",
            title: "Episode B",
            audioUrl: "https://example.com/ep-b.mp3",
            podcast: podcast
        )
        epB.isPlayed = false
        epB.listenedSeconds = 300
        context.insert(epB)
        try! context.save()

        // Queue has both episodes
        audioManager.replaceQueue([
            makeQueueItem(id: "ep-a", title: "Episode A", audioUrl: "https://example.com/ep-a.mp3"),
            makeQueueItem(id: "ep-b", title: "Episode B", audioUrl: "https://example.com/ep-b.mp3")
        ])

        playerManager.clearPlayedEpisodesFromQueue(podcastManager: podcastManager)

        // Only ep-b should remain
        XCTAssertEqual(audioManager.queue.count, 1,
                       "Played episode must be removed from queue")
        XCTAssertEqual(audioManager.queue.first?.id, "ep-b",
                       "Unplayed episode must remain in queue")
    }

    /// When no episode exists in SwiftData (e.g., server-only queue item),
    /// cleanup must preserve the item — it can't determine played status.
    func test_postSync_preservesItemsWithNoSwiftDataMatch() async {
        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // No episodes in SwiftData
        audioManager.currentItem = makeQueueItem(id: "server-only-ep")

        playerManager.clearPlayedEpisodesFromQueue(podcastManager: podcastManager)

        XCTAssertNotNil(audioManager.currentItem,
                        "Items without SwiftData match must be preserved")
    }

    // MARK: - Post-sync cleanup must never stop active playback

    /// A played episode the user is relistening to *right now* must survive post-sync
    /// cleanup. The clear routes into `markCurrentEpisodeAsPlayed(fromSync: true)`,
    /// whose `fromSync` branch deliberately skips the queue advance and therefore
    /// always falls through to `audioManager.stop()` — so an unguarded clear kills the
    /// audio minutes after the user pressed Play, with no user action in between.
    ///
    /// Table-driven so both directions run against the same fixture and the same call:
    /// the paused row is the positive control — the clear still happens there, so a
    /// green "playing" row cannot mean the harness never clears anything.
    func test_postSync_playedCurrentItem_isClearedOnlyWhenNotPlaying() {
        let cases: [(isPlaying: Bool, expectCleared: Bool)] = [
            (true, false),   // relisten in progress — must survive untouched
            (false, true),   // paused / idle — positive control, still cleared
        ]

        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        context.insert(podcast)

        for testCase in cases {
            let guid = "ep-relisten-playing-\(testCase.isPlaying)"
            let episode = Episode(
                guid: guid,
                title: "Relisten",
                audioUrl: "https://example.com/\(guid).mp3",
                podcast: podcast
            )
            episode.isPlayed = true
            episode.listenedSeconds = 3600
            context.insert(episode)
            try! context.save()

            audioManager.currentItem = makeQueueItem(
                id: guid,
                title: "Relisten",
                audioUrl: "https://example.com/\(guid).mp3",
                positionSeconds: 120,
                durationSeconds: 3600
            )
            audioManager.isPlaying = testCase.isPlaying

            playerManager.clearPlayedEpisodesFromQueue(podcastManager: podcastManager)

            if testCase.expectCleared {
                XCTAssertNil(audioManager.currentItem,
                             "isPlaying=false: a played current item that is NOT playing must still be cleared")
            } else {
                XCTAssertEqual(audioManager.currentItem?.id, guid,
                               "isPlaying=true: post-sync cleanup must not clear the episode being relistened to")
                XCTAssertTrue(audioManager.isPlaying,
                              "isPlaying=true: post-sync cleanup must not stop active playback — markCurrentEpisodeAsPlayed(fromSync:) ends in stop()")
            }
        }
    }

    /// The guard is scoped to the current item ONLY. Items sitting in Up Next carry no
    /// audio, so removing played ones during playback is both safe and still required —
    /// a function-level early return would have left every played Up Next item queued
    /// for as long as anything was playing. Pins the complement of the rule above.
    func test_postSync_duringActivePlayback_stillRemovesPlayedUpNextItems() {
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        context.insert(podcast)

        // Current item: played AND actively playing → protected by the active-playback guard.
        let current = Episode(
            guid: "ep-f14-current",
            title: "Current",
            audioUrl: "https://example.com/ep-f14-current.mp3",
            podcast: podcast
        )
        current.isPlayed = true
        current.listenedSeconds = 3600
        context.insert(current)

        // Up Next: one played (must go), one not (must stay).
        let queuedPlayed = Episode(
            guid: "ep-f14-upnext-played",
            title: "Up Next Played",
            audioUrl: "https://example.com/ep-f14-upnext-played.mp3",
            podcast: podcast
        )
        queuedPlayed.isPlayed = true
        queuedPlayed.listenedSeconds = 3600
        context.insert(queuedPlayed)

        let queuedUnplayed = Episode(
            guid: "ep-f14-upnext-unplayed",
            title: "Up Next Unplayed",
            audioUrl: "https://example.com/ep-f14-upnext-unplayed.mp3",
            podcast: podcast
        )
        queuedUnplayed.isPlayed = false
        context.insert(queuedUnplayed)
        try! context.save()

        audioManager.currentItem = makeQueueItem(
            id: "ep-f14-current",
            title: "Current",
            audioUrl: "https://example.com/ep-f14-current.mp3"
        )
        audioManager.replaceQueue([
            makeQueueItem(id: "ep-f14-upnext-played", title: "Up Next Played",
                          audioUrl: "https://example.com/ep-f14-upnext-played.mp3"),
            makeQueueItem(id: "ep-f14-upnext-unplayed", title: "Up Next Unplayed",
                          audioUrl: "https://example.com/ep-f14-upnext-unplayed.mp3")
        ])
        audioManager.isPlaying = true

        playerManager.clearPlayedEpisodesFromQueue(podcastManager: podcastManager)

        XCTAssertEqual(audioManager.currentItem?.id, "ep-f14-current",
                       "the actively-playing current item stays put")
        XCTAssertEqual(audioManager.queue.map(\.id), ["ep-f14-upnext-unplayed"],
                       "played Up Next items must STILL be removed during playback — the guard covers the current item only")
    }

    /// Scenario: the batched Up Next filter must clear exactly what the per-item
    /// `isEpisodePlayed` loop cleared. The middle row is the one that matters — a queue
    /// item with NO row in SwiftData (a server-only item another device pushed) must
    /// survive, because "no row" means "can't determine status", not "not played". The
    /// batched map omits missing guids entirely, so a caller reading it with `== false`
    /// instead of `!= true` would delete every one of them, once per sync, silently.
    /// Order is asserted too: the filter must not reorder Up Next.
    func test_postSync_upNextFilter_removesOnlyPlayedRows_preservingUnknownsAndOrder() {
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Podcast")
        context.insert(podcast)

        // guid → isPlayed in SwiftData; nil means NO row exists at all.
        let rows: [(guid: String, isPlayed: Bool?)] = [
            ("ep-batch-unplayed-1", false),
            ("ep-batch-played-1", true),
            ("ep-batch-server-only", nil),
            ("ep-batch-played-2", true),
            ("ep-batch-unplayed-2", false),
        ]

        for row in rows {
            guard let isPlayed = row.isPlayed else { continue }
            let episode = Episode(
                guid: row.guid,
                title: row.guid,
                audioUrl: "https://example.com/\(row.guid).mp3",
                podcast: podcast
            )
            episode.isPlayed = isPlayed
            context.insert(episode)
        }
        try! context.save()

        audioManager.replaceQueue(rows.map { makeQueueItem(id: $0.guid, title: $0.guid) })

        playerManager.clearPlayedEpisodesFromQueue(podcastManager: podcastManager)

        XCTAssertEqual(audioManager.queue.map(\.id),
                       ["ep-batch-unplayed-1", "ep-batch-server-only", "ep-batch-unplayed-2"],
                       "only rows explicitly marked isPlayed may be removed; a queue item with no SwiftData row must stay (status unknown ≠ played), and the survivors must keep their relative order")
    }
}

// MARK: - Client Event-Time Stamping (AudioManager + model)

/// The device that made the most-recent *change* should win, regardless of who
/// syncs last. iOS stamps each playback push with a client event time:
///   - actively playing → `now` (this device is the live source → wins)
///   - paused / idle / offline → the frozen last-change time (stale → loses)
/// These tests pin the AudioManager stamping + the wire encoding. The server-side
/// "newest event time wins" enforcement is specified separately (clients-first).
@MainActor
final class PlaybackEventTimeTests: XCTestCase {

    private func clearKeys() {
        for k in ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime"] {
            UserDefaults.standard.removeObject(forKey: k)
        }
    }
    override func setUp() async throws { try await super.setUp(); clearKeys() }
    override func tearDown() async throws { clearKeys(); try await super.tearDown() }

    private func makeItem(id: String = "ep-1") -> QueueItem {
        QueueItem(
            id: id, title: "Ep", podcastTitle: "Pod",
            audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 0,
            podcastUrl: "https://example.com/feed.xml", pubDate: nil
        )
    }

    // MARK: AudioManager stamps the event time on every state change

    func test_playEpisode_stampsEventTime() async {
        let t = Date(timeIntervalSince1970: 1_000)
        let mgr = AudioManager(now: { t })
        await mgr.playEpisode(makeItem())
        XCTAssertEqual(mgr.playbackEventTime, t,
                       "playEpisode must stamp the event time to the action clock")
    }

    func test_pause_stampsEventTime() async {
        var clock = Date(timeIntervalSince1970: 1_000)
        let mgr = AudioManager(now: { clock })
        await mgr.playEpisode(makeItem())
        clock = Date(timeIntervalSince1970: 2_000)
        mgr.pause()
        XCTAssertEqual(mgr.playbackEventTime, Date(timeIntervalSince1970: 2_000),
                       "pause must re-stamp the event time")
    }

    /// A pause is a playback change only when audio was playing, meant to play (a stall, a parked recovery retry, a segment
    /// driver's jump) or loading. Pause pressed on an idle item (Siri, the Watch, a sleep timer that outlives a manual pause)
    /// changes nothing, so it keeps the frozen stamp and observes nothing. A fresh stamp there let a
    /// later push of the restored position beat a newer row from another device. Every pause still drops the intent.
    func test_pause_restampsOnlyWhenItChangesPlayback() {
        // `arrange` gets the manager and a setter for its clock: the clock is read inside `pause()`, so it is never passed inout.
        let rows: [(name: String, arrange: (AudioManager, (Date) -> Void) -> Void, expectedStamp: Date, expectedObserved: Bool)] = [
            ("idle: nothing playing, meant or loading", { _, _ in }, Date(timeIntervalSince1970: 1_000), false),
            ("already paused after a stamped pause (sleep timer outliving a manual pause)", { mgr, setClock in
                mgr.setWantsPlaybackForTest(true)
                mgr.isPlaying = true
                setClock(Date(timeIntervalSince1970: 2_000))
                mgr.pause()
                XCTAssertEqual(mgr.playbackEventTime, Date(timeIntervalSince1970: 2_000), "precondition: the manual pause stamped")
            }, Date(timeIntervalSince1970: 2_000), true),
            ("playing", { mgr, _ in
                mgr.setWantsPlaybackForTest(true)
                mgr.isPlaying = true
            }, Date(timeIntervalSince1970: 3_000), true),
            ("meant to play, engine stalled or retry parked", { mgr, _ in
                mgr.setWantsPlaybackForTest(true)
            }, Date(timeIntervalSince1970: 3_000), true),
            ("segment driver mid-jump", { mgr, _ in
                mgr.segmentDriverIntendsPlayback = { true }
            }, Date(timeIntervalSince1970: 3_000), true),
        ]
        for row in rows {
            var clock = Date(timeIntervalSince1970: 1_000)
            let mgr = AudioManager(now: { clock })
            mgr.currentItem = makeItem()
            row.arrange(mgr) { clock = $0 }
            clock = Date(timeIntervalSince1970: 3_000)

            mgr.pause()

            XCTAssertEqual(mgr.playbackEventTime, row.expectedStamp, row.name)
            XCTAssertEqual(mgr.playbackObservedThisLaunch, row.expectedObserved, row.name)
            XCTAssertFalse(mgr.wantsPlaybackForTest, "\(row.name): a pause still drops the intent")
        }
    }

    func test_seek_stampsEventTime() async {
        var clock = Date(timeIntervalSince1970: 1_000)
        let mgr = AudioManager(now: { clock })
        await mgr.playEpisode(makeItem())
        clock = Date(timeIntervalSince1970: 3_000)
        mgr.seek(to: 120)
        XCTAssertEqual(mgr.playbackEventTime, Date(timeIntervalSince1970: 3_000),
                       "seek must re-stamp the event time")
    }

    func test_stop_stampsEventTime() async {
        var clock = Date(timeIntervalSince1970: 1_000)
        let mgr = AudioManager(now: { clock })
        await mgr.playEpisode(makeItem())
        clock = Date(timeIntervalSince1970: 5_000)
        mgr.stop()
        XCTAssertEqual(mgr.playbackEventTime, Date(timeIntervalSince1970: 5_000),
                       "stop must re-stamp the event time")
    }

    // MARK: playbackEventTimeForSync — isPlaying-aware

    func test_eventTimeForSync_whilePaused_returnsFrozenLastChange() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let mgr = AudioManager(now: { clock })
        mgr.pause()                                    // idle: stamps nothing; the frozen 1000 is init's own stamp
        clock = Date(timeIntervalSince1970: 9_000)
        XCTAssertEqual(mgr.playbackEventTimeForSync, Date(timeIntervalSince1970: 1_000),
                       "Paused/idle → report the frozen last-change time (stale loses)")
    }

    func test_eventTimeForSync_whilePlaying_returnsNow() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let mgr = AudioManager(now: { clock })
        mgr.pause()                                    // idle: stamps nothing; the frozen 1000 is init's own stamp
        mgr.isPlaying = true                           // simulate active playback
        clock = Date(timeIntervalSince1970: 4_000)
        XCTAssertEqual(mgr.playbackEventTimeForSync, Date(timeIntervalSince1970: 4_000),
                       "Actively playing → this device is the live source → report now")
    }

    // MARK: persistence (force-quit offline device must report its stale time)

    func test_eventTime_persistsAcrossRestore() async throws {
        var clock = Date(timeIntervalSince1970: 1_000)
        let fixture = try AudioPersistenceFixture()
        defer { try? fixture.cleanUp() }
        let mgr = AudioManager(now: { clock }, queueDefaults: fixture.defaults,
                               queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL))
        try await mgr.awaitQueueRestoration()
        await mgr.playEpisode(makeItem())              // sets currentItem
        clock = Date(timeIntervalSince1970: 1_234)
        mgr.pause()                                    // stamps 1234
        _ = try await mgr.flushQueuePersistence()

        let restored = AudioManager(now: { Date(timeIntervalSince1970: 9_999) }, queueDefaults: fixture.defaults,
                                    queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL))
        try await restored.restoreQueue()
        XCTAssertEqual(restored.playbackEventTime, Date(timeIntervalSince1970: 1_234),
                       "Event time must survive relaunch (force-quit offline device reports stale time)")
    }

    // MARK: wire encoding

    func test_ProPlaybackSyncRequest_encodesClientUpdatedAtAsISO8601() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)   // 2023-11-14T22:13:20Z
        let req = ProPlaybackSyncRequest(
            podcastUrl: "https://example.com/feed",
            episodeUrl: "https://example.com/ep1.mp3",
            episodeGuid: "g", positionSec: 10, durationSec: 100,
            nowPlaying: true, completed: nil, deviceId: "d", clientUpdatedAt: date)
        let data = try JSONEncoder().encode(req)
        let dict = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        guard let str = dict["clientUpdatedAt"] as? String else {
            return XCTFail("clientUpdatedAt must encode as an ISO8601 string")
        }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let parsed = fmt.date(from: str) ?? ISO8601DateFormatter().date(from: str)
        XCTAssertNotNil(parsed, "clientUpdatedAt must be valid ISO8601: \(str)")
        XCTAssertEqual(parsed!.timeIntervalSince1970, 1_700_000_000, accuracy: 1)
    }

    func test_ProPlaybackSyncRequest_omitsClientUpdatedAtWhenNil() throws {
        let req = ProPlaybackSyncRequest(
            podcastUrl: "https://example.com/feed",
            episodeUrl: "https://example.com/ep1.mp3",
            episodeGuid: nil, positionSec: 0, durationSec: nil,
            nowPlaying: nil, completed: nil, deviceId: nil, clientUpdatedAt: nil)
        let data = try JSONEncoder().encode(req)
        let dict = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertNil(dict["clientUpdatedAt"], "nil clientUpdatedAt must be omitted from the payload")
    }
}

// MARK: - Now-Playing Re-assertion Event Time (clobber prevention)

/// A device that re-asserts now-playing WITHOUT a fresh user action — the
/// scenePhase `.background` lifecycle flush, which fires on the iOS-app-on-Mac
/// every time its window loses focus — must stamp the push with the FROZEN
/// playback event time, not `Date()`. Otherwise a paused, stale device looks
/// "newer" than an actively-listening device and clobbers its now-playing on
/// the server (the event-time guard can't help: the stale device's timestamp
/// genuinely IS `now`). This is the second half of the iOS-app-on-Mac handoff
/// bug — the push side, complementing the pull-side cancellation fix.
@MainActor
final class NowPlayingReassertEventTimeTests: XCTestCase {

    private func clearKeys() {
        for k in ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime"] {
            UserDefaults.standard.removeObject(forKey: k)
        }
    }
    override func setUp() async throws { try await super.setUp(); clearKeys() }
    override func tearDown() async throws { clearKeys(); try await super.tearDown() }

    private func makeItem(id: String = "ep-stale") -> QueueItem {
        QueueItem(
            id: id, title: "Ep", podcastTitle: "Pod",
            audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 0,
            podcastUrl: "https://example.com/feed.xml", pubDate: nil
        )
    }

    /// Paused/idle device → the re-assertion carries the FROZEN last-change time,
    /// so a newer device wins on the server (no clobber). FAILS against the old
    /// code, which stamped `Date()` (≈ real now) regardless of play state.
    ///
    /// State is set directly (no `playEpisode`) to avoid a real `AVPlayer` URL
    /// load whose async 404 would clear `currentItem` mid-test.
    func test_reassertNowPlaying_whilePaused_stampsFrozenEventTime() async {
        var clock = Date(timeIntervalSince1970: 2_000)
        let audio = AudioManager(now: { clock })
        audio.seek(to: 0)                               // a local change: frozen = 2000, isPlaying=false
        audio.currentItem = makeItem()                  // load now-playing without network
        clock = Date(timeIntervalSince1970: 9_000)      // device sits idle; time marches on

        let spy = PlaybackSyncSpy()
        await spy.setSupportsQueue(true)
        let player = PlayerManager(audioManager: audio)
        player.setSyncClient(spy, deviceId: "mac-device")
        try? await Task.sleep(for: .milliseconds(200))  // let the login task settle

        let baseline = await spy.playbackSyncCalls.count
        player.syncNowPlayingToProServer()              // .background lifecycle flush
        try? await Task.sleep(for: .milliseconds(200))

        let calls = await spy.playbackSyncCalls
        XCTAssertGreaterThan(calls.count, baseline, "the explicit re-assertion must push to the server")
        let mine = calls.last { $0.episodeGuid == "ep-stale" && $0.nowPlaying == true }
        XCTAssertNotNil(mine, "now-playing re-assertion must reach the server")
        XCTAssertEqual(mine?.clientUpdatedAt, Date(timeIntervalSince1970: 2_000),
                       "Paused re-assertion must stamp the FROZEN event time (stale loses), not Date().")
    }

    /// Actively-playing device → the re-assertion carries `now`, so the live
    /// source still wins (no regression to active-device handoff).
    func test_reassertNowPlaying_whilePlaying_stampsNow() async {
        var clock = Date(timeIntervalSince1970: 2_000)
        let audio = AudioManager(now: { clock })
        audio.seek(to: 0)                               // a local change: the frozen baseline
        audio.currentItem = makeItem()                  // load now-playing without network

        let spy = PlaybackSyncSpy()
        await spy.setSupportsQueue(true)
        let player = PlayerManager(audioManager: audio)
        player.setSyncClient(spy, deviceId: "phone-device")
        try? await Task.sleep(for: .milliseconds(200))  // login task settles (it resets isPlaying)

        // Assert active playback AFTER settle, immediately before the push — the
        // event time is read synchronously at the top of syncNowPlayingToProServer.
        clock = Date(timeIntervalSince1970: 7_000)
        audio.isPlaying = true
        let baseline = await spy.playbackSyncCalls.count
        player.syncNowPlayingToProServer()
        try? await Task.sleep(for: .milliseconds(200))

        let calls = await spy.playbackSyncCalls
        XCTAssertGreaterThan(calls.count, baseline, "the explicit re-assertion must push to the server")
        let mine = calls.last { $0.episodeGuid == "ep-stale" && $0.nowPlaying == true }
        XCTAssertNotNil(mine)
        XCTAssertEqual(mine?.clientUpdatedAt, Date(timeIntervalSince1970: 7_000),
                       "Actively-playing re-assertion must stamp now (live source wins).")
    }
}

// MARK: - Adopting the server's now-playing must not claim the audio session

/// A clock that hands out a distinct, strictly increasing instant on every read.
///
/// Why this is the observable: `AudioManager.playbackEventTime` is re-stamped by
/// EVERY local playback-state transition — `playEpisode` (load), `play`, `seek`,
/// `stop`, and a `pause` that changes playback (audio playing, meant to play or
/// loading) — and by nothing else. A `pause` on an idle player changes nothing,
/// so it reads no instant. With a real `Date()` clock those stamps
/// are microseconds apart and indistinguishable; with this clock the instant the
/// property ends on says exactly *which* transition ran last. "The first instant
/// handed out after the marker" therefore means: the episode was loaded and
/// nothing further happened to the transport.
///
/// That matters because the defect it pins is *transient* — the buggy shape was
/// `playEpisode(autoPlay: true)` (which activates `AVAudioSession` and calls
/// `play()`) immediately followed by `pause()`, so `isPlaying` is `false` at the
/// end either way. A test that only asserts `isPlaying == false` after adoption
/// passes against both the bug and the fix. The buggy shape still reads the clock
/// after the idle-pause fix: its `play()` stamps, and the `pause()` that follows is of an engine
/// meant to play.
fileprivate final class TickingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    /// Pass as `AudioManager(now:)`.
    func read() -> Date {
        lock.lock(); defer { lock.unlock() }
        reads += 1
        return epoch.addingTimeInterval(Double(reads))
    }

    var readCount: Int {
        lock.lock(); defer { lock.unlock() }
        return reads
    }

    /// The instant handed out on the `n`-th read (1-based).
    func instant(_ n: Int) -> Date { epoch.addingTimeInterval(Double(n)) }
}

/// `adoptServerNowPlayingIntoEmptyPlayer` loads the server's now-playing
/// episode into an EMPTY player so the web→iOS handoff shows up in the mini
/// player. It must load it PAUSED, without ever starting the transport: starting
/// it activates the shared `AVAudioSession`, which ducks/stops whatever else the
/// device is playing. The function runs on cold launch, on sign-in, on fresh-device
/// queue sync, and on every routine reconcile with an empty player — including
/// `BGAppRefreshTask` syncs, with the user nowhere near the phone.
///
/// What these guards catch: any post-load transport transition on the adoption
/// path — `playEpisode(autoPlay: true)`'s internal `play()`, a trailing
/// `audioManager.pause()` that follows it, or both together. A bare `pause()` on
/// the idle adopted player is no longer a transition: it reads no clock and
/// grabs no session, so these guards do not see it, and there is nothing to catch.
///
/// What they do NOT catch: `AudioManager`'s own `if autoPlay` gate around the
/// session claim (`sessionActivator.activate()`, AudioManager.swift). Flipping that
/// gate alone claims the session without producing a transport transition, so no
/// stamp moves.
///
/// That gap is now *pinnable* though still unpinned here: moving activation off the
/// main thread introduced the injectable seam this comment used to say did not
/// exist — `AudioSessionActivating`, faked in `AudioSessionMainThreadTests`. A test
/// that injects it and asserts no activation on the `autoPlay: false` path would
/// close this, and belongs with these guards rather than with the threading ones.
@MainActor
final class AdoptEmptyPlayerAudioSessionTests: XCTestCase {

    private var clock: TickingClock!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    private func clearKeys() {
        for k in ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime"] {
            UserDefaults.standard.removeObject(forKey: k)
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        clearKeys()
        clock = TickingClock()
        audioManager = AudioManager(now: clock.read)
        try await audioManager.awaitQueueRestoration()
        // Offline: `playEpisode` skips URL resolution (no real HEAD request) and
        // stream recovery takes the offline branch, which re-stamps nothing. Keeps
        // the clock log deterministic.
        audioManager.networkMonitor = MockNetworkMonitor(isConnected: false)
        playerManager = PlayerManager(audioManager: audioManager)
        // `podcastManager` is deliberately left nil: the background
        // `syncPlaybackState()` spawned from `onItemChanged` returns at its first
        // guard, so it can never `seek` (and re-stamp) mid-test.
    }

    override func tearDown() async throws {
        playerManager = nil
        audioManager = nil
        clock = nil
        clearKeys()
        try await super.tearDown()
    }

    private static let webEpisodeUrl = "https://example.com/web-ep.mp3"

    /// A whole-second instant ~10 minutes ago: recent enough to clear
    /// `adoptServerNowPlayingIntoEmptyPlayer`'s 24h staleness guard (which compares
    /// against the REAL clock, not `TickingClock`, whose epoch is in 2023), and
    /// whole-second so the `ISO8601DateFormatter` round-trip through `updatedAt` is
    /// exact rather than truncating fractional seconds out from under an equality
    /// assertion.
    private static let serverEventTime = Date(
        timeIntervalSince1970: (Date().timeIntervalSince1970 - 600).rounded(.down))

    /// A DIFFERENT instant than `serverEventTime` — stands in for an unrelated write
    /// (e.g. web's `visibilitychange` re-push of the same position) that bumped the row's
    /// arrival time without being the row's real event. `updatedAt` is mere arrival time;
    /// only `clientUpdatedAt` is the event time an adopting client may stamp — see the
    /// event-time tests below.
    private static let decoyArrivalTime = Date(
        timeIntervalSince1970: (Date().timeIntervalSince1970 - 60).rounded(.down))

    private func webNowPlaying(
        positionSec: Double = 754,
        updatedAt: Date = AdoptEmptyPlayerAudioSessionTests.serverEventTime,
        clientUpdatedAt: Date? = nil,
        version: Int64? = nil
    ) -> ProPlaybackState {
        ProPlaybackState(
            podcastUrl: "https://example.com/feed.xml",
            episodeUrl: Self.webEpisodeUrl,
            episodeGuid: "web-ep",
            positionSec: positionSec,
            durationSec: 1800,
            title: "Played on Web",
            podcastTitle: "Podcast",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: updatedAt),
            nowPlaying: true,
            completed: nil,
            hidden: nil,
            clientUpdatedAt: clientUpdatedAt.map { ISO8601DateFormatter().string(from: $0) },
            version: version
        )
    }

    private func stampDiagnostic(marker: Int, handoverReads: Int = 0) -> String {
        let ticks = clock.readCount - marker
        return "the local clock ticked \(ticks) time(s) since the marker (expected \(handoverReads) — an adopt "
            + "takes the server's instant and mints none of its own), and playbackEventTime is "
            + "\(audioManager.playbackEventTime)"
    }

    /// Shared by the three adopt guards. Two assertions, two different defects:
    ///
    /// 1. **The adopt must take the SERVER's event time.** The position was observed on
    ///    another device, at that instant. Minting a local `now` re-brands their
    ///    observation as this device's own, and this device's next push then outranks
    ///    the device that actually produced the position — the sync rules are explicit
    ///    that a client re-pushing under a fresh event time "silently destroys the newer
    ///    one".
    ///
    /// 2. **The local clock must not tick at all.** This is the original guard of these
    ///    three tests, restated. Every transport transition (`playEpisode(autoPlay:
    ///    true)`'s internal `play()`, a trailing `pause()` of the engine that `play()` just
    ///    started) calls `stampPlaybackEvent()`, which READS the clock. A bare `pause()` on
    ///    an idle player no longer does, so on its own it would pass this guard; the
    ///    `play()` before it is what the zero-read count catches. Asserting zero reads says
    ///    "no transport transition ran" directly, where the old `clock.instant(marker + 1)`
    ///    said it only by implication — and that implication stopped holding once the load
    ///    itself stopped minting an instant. Without this second assertion the first one
    ///    passes on code that grabs the audio session, which is the whole thing these tests
    ///    exist to prevent.
    ///
    /// `handoverReads`: a switch away from a loaded episode hands it over (`trackPreviousItem`), which reads the clock
    /// exactly once for the instant of the switch, the stamp of the outgoing episode's clear. That read writes no
    /// `playbackEventTime`. The count stays exact, so any transport transition still adds a read and fails.
    private func assertAdoptedTheServersInstant(marker: Int, _ context: String, handoverReads: Int = 0,
                                                file: StaticString = #filePath,
                                                line: UInt = #line) {
        XCTAssertEqual(audioManager.playbackEventTime, Self.serverEventTime,
                       "\(context) must adopt the SERVER's event time — the instant the other "
                       + "device observed this position — not mint a local one. "
                       + stampDiagnostic(marker: marker, handoverReads: handoverReads), file: file, line: line)
        XCTAssertEqual(clock.readCount, marker + handoverReads,
                       "\(context) must not touch the transport: any play()/pause() after the "
                       + "load stamps, and stamping reads the clock. "
                       + stampDiagnostic(marker: marker, handoverReads: handoverReads), file: file, line: line)
    }

    // MARK: - Direction A: adopting into an empty player must not touch the transport

    /// Reconcile Case 0 — the per-sync adopt, which runs on every sync (foreground
    /// AND `BGAppRefreshTask`) whose player is empty.
    func test_reconcileEmptyPlayer_adoptsWithoutAnyTransportTransition() async {
        XCTAssertNil(audioManager.currentItem, "precondition: the player is empty")
        let marker = clock.readCount

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: webNowPlaying())

        // The adopt must actually happen — otherwise the stamp assertion below
        // would pass vacuously on code that adopts nothing at all.
        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.webEpisodeUrl,
                       "Empty player must adopt the server's now-playing episode")
        // `currentPosition` is what `playEpisode` actually loaded at (its
        // `initialPosition:` argument). Do NOT assert `currentItem.positionSeconds`
        // here: the adopt copies that field straight from `state.positionSec` into
        // its own `QueueItem` init, so it stays green even when the call passes
        // `initialPosition: 0` — i.e. it cannot see the "web starts at 0"
        // carry-over defect its message would claim to guard.
        XCTAssertEqual(audioManager.currentPosition, 754, accuracy: 0.001,
                       "Adopted episode must LOAD at the server's last position, not at 0")

        assertAdoptedTheServersInstant(marker: marker, "The per-sync empty-player adopt")
    }

    /// `restoreNowPlayingFromProServer` — the sign-in / cold-launch path
    /// (`setSyncClient`) and the fresh-device queue-sync path. Same adopt helper,
    /// different caller, so it needs its own pin.
    func test_restoreFromProServer_adoptsWithoutAnyTransportTransition() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(webNowPlaying())

        playerManager.setSyncClient(spy, deviceId: "test-device")
        // `setSyncClient` spawns its own restore task. Cancel it and drain it so the
        // adopt under test is the one this test drives, not a racing duplicate.
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value

        XCTAssertNil(audioManager.currentItem, "precondition: the login task must not have adopted")
        let marker = clock.readCount

        await playerManager.restoreNowPlayingFromProServer()

        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.webEpisodeUrl,
                       "Cold-launch restore must adopt the server's now-playing episode")

        assertAdoptedTheServersInstant(marker: marker, "The cold-launch restore")
    }

    /// Reconcile Case 2 — the paused cross-device handoff into a player that is
    /// NOT empty. It is the precedent the empty-player fix above was copied from,
    /// and it was unpinned: flipping its `autoPlay: false` to `true` survived the
    /// whole playback-sync suite. Same rule, same defect class, one branch above
    /// the line the empty-player fix changed.
    ///
    /// The complement (server has a different episode but this device is actively
    /// playing → defer, switch nothing at all) is already pinned by
    /// `NowPlayingReconciliationTests.test_reconcile_differentEpisode_isPlaying_preservesLocal`.
    func test_reconcileDifferentEpisode_whilePaused_switchesWithoutAnyTransportTransition() async {
        // Set the local item directly rather than via `playEpisode` — assigning the
        // property is not a transport transition, so it re-stamps nothing and the
        // marker below stays clean.
        audioManager.currentItem = QueueItem(
            id: "local-ep", title: "Local Episode", podcastTitle: "Podcast",
            audioUrl: "https://example.com/local-ep.mp3", artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 120,
            podcastUrl: "https://example.com/feed.xml", pubDate: nil
        )
        XCTAssertFalse(audioManager.isPlaying, "precondition: paused, so Case 2 may switch")
        let marker = clock.readCount

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: webNowPlaying())

        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.webEpisodeUrl,
                       "Paused handoff must switch to the server's episode")
        XCTAssertEqual(audioManager.currentPosition, 754, accuracy: 0.001,
                       "The switched-to episode must LOAD at the server's position, not at 0")

        // The local episode is handed over: one read, for its clear's switch instant.
        assertAdoptedTheServersInstant(marker: marker, "The paused cross-device handoff", handoverReads: 1)
    }

    // MARK: - The adopted stamp must be the row's event time, never its arrival time

    /// `updatedAt` (arrival) carries a decoy instant; only `clientUpdatedAt` carries
    /// `serverEventTime`. Before the fix, `adoptServerNowPlayingIntoEmptyPlayer` read
    /// `state.updatedAtDate` and would stamp the decoy — `assertAdoptedTheServersInstant`
    /// only accepts `serverEventTime`.
    func test_reconcileEmptyPlayer_adoptsClientUpdatedAt_notArrivalUpdatedAt() async {
        XCTAssertNil(audioManager.currentItem, "precondition: the player is empty")
        let marker = clock.readCount

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: webNowPlaying(
            updatedAt: Self.decoyArrivalTime,
            clientUpdatedAt: Self.serverEventTime
        ))

        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.webEpisodeUrl,
                       "Empty player must still adopt the server's now-playing episode")
        assertAdoptedTheServersInstant(marker: marker, "The per-sync empty-player adopt")
    }

    /// Same defect, the cold-launch/sign-in restore path.
    func test_restoreFromProServer_adoptsClientUpdatedAt_notArrivalUpdatedAt() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(webNowPlaying(
            updatedAt: Self.decoyArrivalTime,
            clientUpdatedAt: Self.serverEventTime
        ))

        playerManager.setSyncClient(spy, deviceId: "test-device")
        // `setSyncClient` spawns its own restore task. Cancel it and drain it so the
        // adopt under test is the one this test drives, not a racing duplicate.
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value

        XCTAssertNil(audioManager.currentItem, "precondition: the login task must not have adopted")
        let marker = clock.readCount

        await playerManager.restoreNowPlayingFromProServer()

        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.webEpisodeUrl,
                       "Cold-launch restore must still adopt the server's now-playing episode")
        assertAdoptedTheServersInstant(marker: marker, "The cold-launch restore")
    }

    /// Same defect, reconcile Case 2 (paused cross-device handoff into a non-empty player).
    func test_reconcileDifferentEpisode_adoptsClientUpdatedAt_notArrivalUpdatedAt() async {
        audioManager.currentItem = QueueItem(
            id: "local-ep", title: "Local Episode", podcastTitle: "Podcast",
            audioUrl: "https://example.com/local-ep.mp3", artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 120,
            podcastUrl: "https://example.com/feed.xml", pubDate: nil
        )
        XCTAssertFalse(audioManager.isPlaying, "precondition: paused, so Case 2 may switch")
        let marker = clock.readCount

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: webNowPlaying(
            updatedAt: Self.decoyArrivalTime,
            clientUpdatedAt: Self.serverEventTime
        ))

        XCTAssertEqual(audioManager.currentItem?.audioUrl, Self.webEpisodeUrl,
                       "Paused handoff must still switch to the server's episode")
        // The local episode is handed over: one read, for its clear's switch instant.
        assertAdoptedTheServersInstant(marker: marker, "The paused cross-device handoff", handoverReads: 1)
    }

    // MARK: - Direction B: a real play request must still start playback

    /// POSITIVE CONTROL for both guards above. Same harness, same window, same
    /// observable — but a genuine play request. If this fails, the assertions above
    /// are blind and their green means nothing.
    func test_positiveControl_playEpisodeWithAutoPlay_stampsAgainAfterTheLoad() async {
        let item = QueueItem(
            id: "web-ep", title: "Played on Web", podcastTitle: "Podcast",
            audioUrl: Self.webEpisodeUrl, artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 754,
            podcastUrl: "https://example.com/feed.xml", pubDate: nil
        )
        let marker = clock.readCount

        await audioManager.playEpisode(item, initialPosition: 754)

        XCTAssertTrue(audioManager.isPlaying,
                      "control: autoPlay defaults to true, so this must start the transport")
        XCTAssertEqual(audioManager.playbackEventTime, clock.instant(marker + 2),
                       "control: load stamps, then play() stamps — the harness DOES observe a post-load "
                       + "transport transition when one happens. \(stampDiagnostic(marker: marker))")
    }
}

// MARK: - Adopted now-playing must keep this device's per-item fields

/// The two cross-device **adopt** paths — reconcile Case 2 (server is playing a
/// different episode while this one is paused) and
/// `adoptServerNowPlayingIntoEmptyPlayer` (login restore + reconcile Case 0) —
/// built their `QueueItem` straight from the bare `ProPlaybackState` wire fields
/// and handed it to `playEpisode`.
///
/// `ProPlaybackState` carries identity, position and a little display metadata and
/// nothing else, so those items arrived with `privacyMode == false` and nil
/// chapter/transcript/description fields. Two consequences, both silent:
///
/// - **P3 defeated.** `AudioManager.playEpisode` reads `item.privacyMode` directly
///   before stripping tracking/DAI prefixes. Nothing re-resolves it — the
///   `settingsResolver` re-resolves skip/speed only — so an adopted episode
///   streamed through the tracker the user had explicitly turned off.
/// - **Chapters vanish.** `ChapterCoordinator` reads `chaptersUrl`/`chaptersJSON`/
///   `episodeDescription` straight off the queue item, so an episode with chapters
///   in the local library showed none once adopted.
///
/// The five queue-rebuild sites already run their items through
/// `mergePreservingLocalFields`; these two must too.
@MainActor
final class AdoptedNowPlayingFieldPreservationTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private let testProfileId = "test-profile-adopt-fields"

    private static let feedUrl = "https://example.com/adopt-feed.xml"
    private static let serverEpisodeUrl = "https://tracker.example/track/https://example.com/adopt-ep-2.mp3"
    private static let serverEpisodeGuid = "adopt-ep-2"
    private static let chaptersUrl = "https://example.com/adopt-ep-2-chapters.json"
    private static let chaptersJSON = #"{"version":"1.2.0","chapters":[{"startTime":0,"title":"Cold open"}]}"#

    private static let defaultsKeys = [
        "activeProfileId", "serverProfiles", "episodeActionMap", "p3Enabled",
        "savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime",
        "syncConflictStrategy",
    ]

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")

        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        // Offline: `playEpisode` then skips URL resolution (a real 5s HEAD) and uses
        // the raw/stripped URL. Nothing in these assertions depends on the network.
        audioManager.networkMonitor = MockNetworkMonitor(isConnected: false)
        playerManager = PlayerManager(audioManager: audioManager)
        podcastManager = PodcastManager(modelContext: context)
        settingsManager = SettingsManager.withTestAccounts()
        downloadManager = DownloadManager()
        playerManager.podcastManager = podcastManager
        playerManager.settingsManager = settingsManager
        podcastManager.downloadManager = downloadManager
        podcastManager.settingsManager = settingsManager

        // The user's explicit privacy choice, globally on.
        settingsManager.p3Enabled = true
        seedLocalLibrary()
    }

    override func tearDown() async throws {
        // `setSyncClient` starts a login sync that ends in a now-playing restore. Left
        // running, it adopted `adopt-ep-2` after the clear below and persisted it, and the
        // next test class's `PlayerManager.init` restored it as its current item.
        playerManager?.cancelInFlightPlaybackSync()
        await playerManager?.playbackSyncTask?.value
        audioManager?.stop()
        clearTestDefaults()
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        podcastManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in Self.defaultsKeys { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// A subscribed podcast whose local `Episode` row already carries the chapter
    /// and description fields the wire cannot supply.
    private func seedLocalLibrary() {
        let podcast = Podcast(url: Self.feedUrl, title: "Adopt Pod")
        podcast.author = "Adopt Author"
        context.insert(podcast)
        let episode = Episode(
            guid: Self.serverEpisodeGuid,
            title: "Adopted Episode",
            episodeDescription: "The local library knows the show notes.",
            audioUrl: Self.serverEpisodeUrl,
            pubDate: Date(),
            durationSeconds: 1800,
            chaptersUrl: Self.chaptersUrl,
            transcriptUrl: "https://example.com/adopt-ep-2.vtt",
            transcriptType: "text/vtt",
            podcast: podcast
        )
        episode.chaptersJSON = Self.chaptersJSON
        context.insert(episode)
        try! context.save()
        podcastManager.associateWithCurrentProfile(url: Self.feedUrl)
        podcastManager.loadSubscriptions()
    }

    private func serverState(nowPlaying: Bool = true) -> ProPlaybackState {
        ProPlaybackState(
            podcastUrl: Self.feedUrl,
            episodeUrl: Self.serverEpisodeUrl,
            episodeGuid: Self.serverEpisodeGuid,
            positionSec: 300,
            durationSec: 1800,
            title: "Adopted Episode",
            podcastTitle: "Adopt Pod",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: nowPlaying,
            completed: nil,
            hidden: nil
        )
    }

    private func assertAdoptedItemKeptLocalFields(
        _ item: QueueItem?, _ path: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let item else {
            return XCTFail("\(path): the server's episode should have been adopted",
                           file: file, line: line)
        }
        XCTAssertEqual(item.id, Self.serverEpisodeGuid, file: file, line: line)
        XCTAssertTrue(item.privacyMode,
                      "\(path): P3 is on for this user, so the adopted item must carry it — "
                      + "playEpisode reads `item.privacyMode` directly and nothing re-resolves it",
                      file: file, line: line)
        XCTAssertEqual(item.chaptersUrl, Self.chaptersUrl,
                       "\(path): the local Episode row's chapters must survive the adopt",
                       file: file, line: line)
        XCTAssertEqual(item.chaptersJSON, Self.chaptersJSON,
                       "\(path): …including the cached chapter payload", file: file, line: line)
        XCTAssertEqual(item.episodeDescription,
                       "The local library knows the show notes.",
                       "\(path): show notes come from the local row, never the wire",
                       file: file, line: line)
        XCTAssertEqual(item.podcastAuthor, "Adopt Author",
                       "\(path): the subscription's author is known locally", file: file, line: line)
    }

    // MARK: - Adopt path 1: reconcile Case 2 (paused, server on another episode)

    func test_reconcileCase2Adopt_keepsPrivacyModeAndChapterFields() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(serverState())
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // A different episode loaded and PAUSED — the Case 2 trigger.
        audioManager.currentItem = QueueItem(
            id: "adopt-ep-1", title: "Local Episode", podcastTitle: "Adopt Pod",
            audioUrl: "https://example.com/adopt-ep-1.mp3", artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 60,
            podcastUrl: Self.feedUrl, pubDate: nil
        )

        await playerManager.reconcileNowPlayingWithServer()

        assertAdoptedItemKeptLocalFields(audioManager.currentItem, "reconcile Case 2")
    }

    // MARK: - Adopt path 2: empty player (login restore / reconcile Case 0)

    func test_emptyPlayerAdopt_keepsPrivacyModeAndChapterFields() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(serverState())
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        XCTAssertNil(audioManager.currentItem, "precondition: the player is empty")

        await playerManager.restoreNowPlayingFromProServer()

        assertAdoptedItemKeptLocalFields(audioManager.currentItem, "empty-player adopt")
    }

    // MARK: - No local Episode row: P3 must still be honored

    /// The wire episode belongs to a podcast this device has never fetched episodes
    /// for. There is no local row to merge from — but `privacyMode` must still come
    /// from effective settings rather than silently defaulting to `false`, which is
    /// the user's explicit privacy choice being dropped on the floor.
    func test_emptyPlayerAdopt_resolvesPrivacyFromSettings_whenNoLocalEpisodeExists() async {
        let spy = ReconcileSpy()
        await spy.setCurrentPlaybackResponse(ProPlaybackState(
            podcastUrl: "https://example.com/never-fetched.xml",
            episodeUrl: "https://tracker.example/track/https://example.com/unknown.mp3",
            episodeGuid: "unknown-episode",
            positionSec: 120,
            durationSec: 900,
            title: "Unknown Episode",
            podcastTitle: "Unknown Pod",
            artUrl: nil,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            nowPlaying: true,
            completed: nil,
            hidden: nil
        ))
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        await playerManager.restoreNowPlayingFromProServer()

        XCTAssertEqual(audioManager.currentItem?.id, "unknown-episode")
        XCTAssertTrue(audioManager.currentItem?.privacyMode == true,
                      "P3 must not switch itself off just because the episode is unknown here")
    }

    // MARK: - A cancelled restore adopts nothing

    /// `setSyncClient` cancel-and-replaces `playbackSyncTask` on every account switch and
    /// sign-out, but `restoreNowPlayingFromProServer` never asked whether it had been
    /// cancelled once its fetch returned. A reply landing as the switch happened loaded the
    /// previous account's episode into the player — and persisted it, so the next launch
    /// restored it again. It is also how this class leaked `adopt-ep-2` into the next test
    /// class's `PlayerManager.init`.
    func test_EDGE_restoreNowPlaying_cancelledWhileFetching_adoptsNothing() async {
        let spy = ReconcileSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        // The login sync `setSyncClient` starts runs first, against a server with nothing playing.
        await playerManager.playbackSyncTask?.value

        await spy.setCurrentPlaybackResponse(serverState())
        await spy.holdCurrentPlayback()
        let player = playerManager!
        let restore = Task { await player.restoreNowPlayingFromProServer() }
        var inFlight = false
        for _ in 0..<20_000 {
            if await spy.isHoldingCurrentPlayback { inFlight = true; break }
            await Task.yield()
        }
        XCTAssertTrue(inFlight, "precondition: the restore is waiting on the server")

        restore.cancel()
        await spy.releaseCurrentPlayback()
        await restore.value

        XCTAssertNil(audioManager.currentItem,
                     "a cancelled restore must not load the server's episode into the player")
    }
}

// MARK: - The CAS push must stamp the per-install id, not the profile's

/// The conflict sheet decides "This Device" vs "Other Device" by comparing a row's
/// `deviceId` against `InstallIdentity.installId`. The CAS push was stamping
/// `PlayerManager.deviceId` — the *profile's* id, which `ProfileSelectionView` sets to the
/// same literal as `proProfileName` for every Pro profile. Two namespaces that can never be
/// equal, so `.thisDevice` was unreachable: every row this device authored rendered as
/// "Other Device", offering a button to discard the user's own position — which conflict
/// resolution then writes fleet-wide.
///
/// `ConflictSideLabelTests` could not catch this. It injects both ids as free parameters and
/// passes the same string for the match case, with an `InstallIdentity`-shaped literal on
/// *both* sides — so it tested the comparison while remaining blind to what production
/// actually feeds it. That is the same aliasing that hid the group-sync wipe: a test that
/// supplies one value for two roles is indistinguishable from a passing one.
///
/// So these drive the **real push** and feed its **actual** stamp into the **real** label
/// function. No literal chosen by the test appears on both sides.
@MainActor
final class ConflictAuthorshipWiringTests: XCTestCase {

    private static let profileDeviceId = "yourpodssync"   // what ProfileSelectionView writes

    private func makeItem() -> QueueItem {
        QueueItem(
            id: "ep-f38", title: "Ep", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep-f38.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 0,
            podcastUrl: "https://example.com/feed.xml", pubDate: nil
        )
    }

    /// Polls rather than sleeping — a real-time sleep would exclude this class from Smoke.
    private func awaitCall(_ spy: PlaybackSyncSpy, above baseline: Int) async -> [PlaybackSyncSpy.PlaybackSyncCall] {
        for _ in 0..<20_000 {
            let calls = await spy.playbackSyncCalls
            if calls.count > baseline { return calls }
            await Task.yield()
        }
        return await spy.playbackSyncCalls
    }

    private func pushAndCapture() async -> PlaybackSyncSpy.PlaybackSyncCall? {
        let audio = AudioManager()
        audio.pause()

        let spy = PlaybackSyncSpy()
        await spy.setSupportsQueue(true)
        let player = PlayerManager(audioManager: audio)
        player.setSyncClient(spy, deviceId: Self.profileDeviceId)

        // `setSyncClient` spawns a restore task that can clear `currentItem`. Drain it
        // deterministically before loading ours — `syncNowPlayingToProServer` returns at its
        // first guard when `currentItem` is nil, so a live restore task makes this test push
        // nothing at all and fail on a null capture rather than on the thing under test.
        // The neighbouring tests spend a 200ms sleep here; awaiting the task is exact, and a
        // real-time sleep would exclude this class from the fast Smoke plan.
        player.cancelInFlightPlaybackSync()
        await player.playbackSyncTask?.value
        audio.currentItem = makeItem()

        let baseline = await spy.playbackSyncCalls.count
        player.syncNowPlayingToProServer()
        let calls = await awaitCall(spy, above: baseline)
        return calls.last { $0.episodeGuid == "ep-f38" }
    }

    /// The defect itself: the stamp must not be the profile id.
    func test_casPush_doesNotStampTheProfileDeviceId() async {
        let call = await pushAndCapture()
        XCTAssertNotNil(call, "the now-playing re-assertion must reach the server")
        XCTAssertNotEqual(
            call?.deviceId, Self.profileDeviceId,
            "the CAS push stamped the profile's deviceId. That literal is shared by every install "
            + "on the account (ProfileSelectionView writes it as both deviceId and proProfileName), "
            + "so the conflict sheet can never match it against InstallIdentity.installId"
        )
    }

    /// The wiring assertion the unit test could not make: the value production actually
    /// sends, fed to the real label function, must resolve to `.thisDevice`.
    func test_rowAuthoredHere_labelsAsThisDevice() async {
        let call = await pushAndCapture()
        let authored = try? XCTUnwrap(call?.deviceId)
        XCTAssertEqual(
            ConflictSideLabel.local(deviceId: authored, installId: InstallIdentity.installId),
            .thisDevice,
            "a conflict row this device authored must label as This Device. Anything else offers "
            + "the user a button to discard their own position, and conflict resolution is authoritative"
        )
    }

    /// The `.service` case must survive: a bridge-written row carries no device.
    func test_bridgeAuthoredRow_stillLabelsAsService() {
        XCTAssertEqual(ConflictSideLabel.local(deviceId: nil, installId: InstallIdentity.installId), .service)
        XCTAssertEqual(ConflictSideLabel.local(deviceId: "", installId: InstallIdentity.installId), .service)
    }
}

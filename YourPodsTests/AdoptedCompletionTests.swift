import XCTest
import SwiftData
@testable import YourPods

/// Adopting the server's playback state means adopting **all** of it, per the sync contract.
///
/// `PlaybackSyncCoordinator` deliberately emits decisions as data rather than effects, so
/// the hard part — deciding — is assertable without a network, a store or an `AVPlayer`.
/// `Adopt` carries `position` **and** `completed`. `applyPlaybackAdopt` took the position
/// and dropped the flag on the floor.
///
/// The reconciler had already done the work: it decided this device should take the
/// server's state, recorded the agreement at that version, and said whether that state is
/// finished. Discarding half of it leaves the device holding a position it agreed to and a
/// completion it did not — and the baseline says the two sides agree, so nothing later
/// re-raises it. Silent, and self-consistent enough to stay silent.
///
/// Until the sync contract's completion authority was enforced this was partly masked: the
/// position heuristic re-marked anything past 95% played, so an adopted `completed: true`
/// near the end appeared to work. That crutch is gone on Pro, which is exactly why the flag
/// has to travel now.
@MainActor
final class AdoptedCompletionTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var tempDir: URL!

    private let testProfileId = "test-adopted-completion"
    private let feedUrl = "https://example.com/feed-adopt"
    private let epUrl = "https://cdn.example.com/adopt-ep.mp3"
    private let epGuid = "adopt-guid-1"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        podcastManager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager

        // The baseline tests read/write `playbackBaselines`. The default is scoped to a real
        // Application Support file keyed by `activeProfileId`, which would persist across
        // runs of this class and pollute the "precondition: no baseline yet" assertions
        // below. A fresh UUID temp file per test avoids that — same pattern as
        // `PlaybackCASWiringTests`.
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adopted-completion-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: tempDir.appendingPathComponent("baselines.json"))
    }

    override func tearDown() async throws {
        clearTestDefaults()
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        playerManager = nil
        audioManager = nil
        podcastManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId", "subscriptionUrls_\(testProfileId)",
                    "episodeActionMap", "savedQueue", "savedCurrentItem", "savedCurrentPosition"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Fixtures

    @discardableResult
    private func seedEpisode(isPlayed: Bool) -> Episode {
        let podcast = Podcast(url: feedUrl, title: "Adopt Show")
        context.insert(podcast)
        let episode = Episode(
            guid: epGuid,
            title: "Adopt Episode",
            audioUrl: epUrl,
            pubDate: Date(),
            durationSeconds: 2280,
            podcast: podcast
        )
        episode.isPlayed = isPlayed
        context.insert(episode)
        try! context.save()
        // The local-only mark helpers walk `subscriptions`; without the association and the
        // load they find nothing and every assertion here passes for the wrong reason.
        podcastManager.associateWithCurrentProfile(url: feedUrl)
        podcastManager.loadSubscriptions()
        return episode
    }

    private func loadPlayingItem() {
        audioManager.currentItem = QueueItem(
            id: epGuid, title: "Adopt Episode", podcastTitle: "Adopt Show",
            audioUrl: epUrl, artworkUrl: nil,
            durationSeconds: 2280, positionSeconds: 100,
            podcastUrl: feedUrl, pubDate: nil
        )
        // `currentItem`'s `positionSeconds` is the *stored* position; the playhead the adopt
        // would move is `audioManager.currentPosition`, which is a separate property and
        // defaults to 0. Without this line the deferral tests assert against 0 and read as
        // failures even when the guard is working — the scenario ("we are 100s into this
        // episode") was never actually set up.
        audioManager.currentPosition = 100
    }

    // MARK: - The defect

    func test_adopt_completedTrue_marksTheEpisodePlayed() {
        let episode = seedEpisode(isPlayed: false)
        loadPlayingItem()

        playerManager.applyPlaybackAdopt(.init(episodeUrl: epUrl, position: 2280, completed: true, version: 42))

        XCTAssertTrue(
            episode.isPlayed,
            "the reconciler decided to take the server's state and said that state is finished; "
            + "taking half of it leaves a position this device agreed to and a completion it did not"
        )
    }

    /// The direction that has no crutch left. Since the sync contract stopped the position
    /// heuristic on Pro, nothing else will clear a stale `isPlayed` for an episode the
    /// server reports as unfinished.
    func test_adopt_completedFalse_unmarksAPlayedEpisode() {
        let episode = seedEpisode(isPlayed: true)
        loadPlayingItem()

        playerManager.applyPlaybackAdopt(.init(episodeUrl: epUrl, position: 1200, completed: false, version: 42))

        XCTAssertFalse(episode.isPlayed,
                       "adopting an unfinished server state left the episode marked played")
    }

    /// The position half must keep working exactly as it did.
    func test_adopt_stillAdoptsThePosition() {
        seedEpisode(isPlayed: false)
        loadPlayingItem()

        playerManager.applyPlaybackAdopt(.init(episodeUrl: epUrl, position: 1234, completed: false, version: 42))

        XCTAssertEqual(audioManager.currentPosition, 1234, accuracy: 0.5)
    }

    /// Existing guard: the loaded episode can change while a push is in flight, and an
    /// adopt aimed at the previous one must not land on whatever is playing now.
    func test_adopt_forADifferentEpisode_changesNothing() {
        let episode = seedEpisode(isPlayed: false)
        loadPlayingItem()

        playerManager.applyPlaybackAdopt(.init(
            episodeUrl: "https://cdn.example.com/some-other.mp3", position: 2280, completed: true, version: 42
        ))

        XCTAssertFalse(episode.isPlayed)
        XCTAssertEqual(audioManager.currentPosition, 100, accuracy: 0.5,
                       "an adopt for an episode that is not loaded must not move the playhead")
    }

    /// No local episode row (queue-only, or unsubscribed mid-flight): the position still
    /// lands and nothing throws. The completion simply has nowhere to go.
    func test_adopt_withNoLocalEpisode_stillAdoptsPositionAndDoesNotCrash() {
        loadPlayingItem()   // deliberately no seedEpisode

        playerManager.applyPlaybackAdopt(.init(episodeUrl: epUrl, position: 900, completed: true, version: 42))

        XCTAssertEqual(audioManager.currentPosition, 900, accuracy: 0.5)
    }

    // MARK: - A CAS conflict resolving to the server's value must defer to an active listen

    /// The legacy position reconcile always deferred to active local playback; `applyPlaybackAdopt`
    /// did not. A losing CAS conflict resolving to `.adoptServer` could yank the playhead out
    /// from under a live listen. Deferring here is not agreeing — the baseline stays put and
    /// the next cycle's push re-conflicts, getting another chance once the device is free.
    func test_adopt_whileLocallyPlaying_isDeferred() {
        let episode = seedEpisode(isPlayed: false)
        loadPlayingItem()
        audioManager.isPlaying = true

        playerManager.applyPlaybackAdopt(.init(episodeUrl: epUrl, position: 2280, completed: true, version: 42))

        XCTAssertFalse(episode.isPlayed,
                       "an adopt must not mark an episode played while it is actively playing on this device")
        XCTAssertEqual(audioManager.currentPosition, 100, accuracy: 0.5,
                       "the playhead must not move while this device is actively playing")
    }

    /// Same rationale, the other half of `performReconciliation`'s `isBusyLocally`: a load
    /// in flight (auto-advance, a tapped episode still resolving) is on its way to a seek of
    /// its own, and an adopt landing mid-transition would race or be overwritten by it.
    func test_adopt_whileInEpisodeTransition_isDeferred() {
        let episode = seedEpisode(isPlayed: false)
        loadPlayingItem()
        audioManager.isAdvancingQueue = true

        playerManager.applyPlaybackAdopt(.init(episodeUrl: epUrl, position: 2280, completed: true, version: 42))

        XCTAssertFalse(episode.isPlayed)
        XCTAssertEqual(audioManager.currentPosition, 100, accuracy: 0.5)
    }

    /// A player that means to play is busy: a stream-recovery backoff or a stall holds
    /// `isPlaying` false while the player still MEANS to play, so reading only `isPlaying` and the transition
    /// flag treated it as idle. The adopt then moved the playhead and flipped played/unplayed under a listener
    /// who is waiting for the audio to come back. `loadedItemBusyReason` is the one predicate for "may a sync move
    /// the loaded episode", and it already counts the intent. Deferring is not agreeing: no baseline is recorded.
    /// The idle control right below (`test_adopt_whilePausedAndIdle_stillLands`) keeps this guard honest.
    func test_adopt_whileStreamRecoveryMeansToPlay_isDeferred() {
        let episode = seedEpisode(isPlayed: false)
        loadPlayingItem()
        audioManager.isPlaying = false
        audioManager.setWantsPlaybackForTest(true)

        playerManager.applyPlaybackAdopt(.init(episodeUrl: epUrl, position: 2280, completed: true, version: 42))

        XCTAssertFalse(episode.isPlayed,
                       "an adopt must not mark an episode played while the player means to play (stream recovery, a stall)")
        XCTAssertEqual(audioManager.currentPosition, 100, accuracy: 0.5,
                       "the playhead must not move while the player means to play")
        XCTAssertNil(playerManager.playbackBaselines.baseline(for: epUrl),
                     "a deferred adopt is not an agreement: the baseline stays where it was")
    }

    /// Positive control: the SAME adopt, paused and not transitioning, still lands. If this
    /// fails, the two guards above are blind and their green means nothing.
    func test_adopt_whilePausedAndIdle_stillLands() {
        let episode = seedEpisode(isPlayed: false)
        loadPlayingItem()
        audioManager.isPlaying = false
        audioManager.isAdvancingQueue = false

        playerManager.applyPlaybackAdopt(.init(episodeUrl: epUrl, position: 2280, completed: true, version: 42))

        XCTAssertTrue(episode.isPlayed)
        XCTAssertEqual(audioManager.currentPosition, 2280, accuracy: 0.5)
    }

    // MARK: - recordAgreement must happen HERE, after both guards pass — not earlier

    /// The adopt actually lands (episode matches, device idle) → the baseline must advance
    /// to the version this `Adopt` carries. `PlaybackSyncCoordinator.apply()` no longer
    /// records this itself (see `PlaybackSyncCoordinatorTests`) — recording it here, after
    /// BOTH guards pass, is what keeps a discarded adopt from ever being recorded as an
    /// agreement it never actually reached.
    func test_adopt_whenItLands_recordsCASBaseline() {
        seedEpisode(isPlayed: false)
        loadPlayingItem()
        XCTAssertNil(playerManager.playbackBaselines.baseline(for: epUrl), "precondition: no baseline yet")

        playerManager.applyPlaybackAdopt(.init(episodeUrl: epUrl, position: 2280, completed: true, version: 77))

        XCTAssertEqual(playerManager.playbackBaselines.baseline(for: epUrl)?.syncedVersion, 77,
                       "a LANDED adopt IS an agreement, at the version it carries")
        XCTAssertEqual(playerManager.playbackBaselines.baseline(for: epUrl)?.syncedCompleted, true)
    }

    /// The exact defect scenario: the episode changed mid-flight, so the `currentItem`
    /// guard discards the adopt. Discarding it must NOT record an agreement for a value
    /// this device never actually took — `PlaybackBaselineStore`'s own stated invariant.
    func test_adopt_forADifferentEpisode_recordsNoCASBaseline() {
        let episode = seedEpisode(isPlayed: false)
        loadPlayingItem()

        playerManager.applyPlaybackAdopt(.init(
            episodeUrl: "https://cdn.example.com/some-other.mp3", position: 2280, completed: true, version: 77
        ))

        XCTAssertFalse(episode.isPlayed)
        XCTAssertNil(
            playerManager.playbackBaselines.baseline(for: "https://cdn.example.com/some-other.mp3"),
            "an adopt discarded by the currentItem guard must not be recorded as an agreement"
        )
    }

    /// Same invariant, the busy guard: deferring must not record an agreement either —
    /// the whole point of deferring is that the device has NOT taken this value yet.
    func test_adopt_whileLocallyPlaying_recordsNoCASBaseline() {
        seedEpisode(isPlayed: false)
        loadPlayingItem()
        audioManager.isPlaying = true

        playerManager.applyPlaybackAdopt(.init(episodeUrl: epUrl, position: 2280, completed: true, version: 77))

        XCTAssertNil(playerManager.playbackBaselines.baseline(for: epUrl))
    }

    // MARK: - Reconcile Case 4 shares the busy predicate with the 5c clear

    /// Step 5c (`clearPlayedEpisodesFromQueue`) already defers its clear while the loaded episode is "meant to be
    /// playing (stall or recovery)", and step 5e Case 4 ("server has nothing, the loaded item is already played")
    /// then ran `markCurrentEpisodeAsPlayed(fromSync: true)` -> `stop()` in the same cycle, because it asked only
    /// `isPlaying` and the transition flag. The same row, with the one input flipped, is the control: an idle
    /// player still clears.
    func test_reconcileCase4_keepsAPlayedItem_whileStreamRecoveryMeansToPlay() async {
        seedEpisode(isPlayed: true)
        loadPlayingItem()
        audioManager.setWantsPlaybackForTest(true)

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: nil)

        XCTAssertEqual(audioManager.currentItem?.audioUrl, epUrl,
                       "5c defers this clear while the player means to play; 5e must not stop it in the same cycle")

        // Control: the same state with no intent to play is what Case 4 clears.
        audioManager.setWantsPlaybackForTest(false)

        await playerManager.reconcileNowPlayingWithServer(preFetchedState: nil)

        XCTAssertNil(audioManager.currentItem,
                     "control: with no intent to play, a played loaded item is cleared when the server holds nothing")
    }
}

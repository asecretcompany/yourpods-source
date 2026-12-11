import XCTest
@testable import YourPods

/// Stream-recovery budget and terminal-failure honesty.
///
/// The hard rule is "cap audio retries, then stop the engine" — uncapped retry
/// loops spin the CPU and never surface the failure. The cap was defeated: every
/// retry reloads through `playEpisode`, which zeroed `recoveryAttempts`, so the
/// `recoveryAttempts < maxRecoveryAttempts` guard could never trip. The counter
/// went 0 → 1 → 0 → 1 forever, the backoff never escalated past the first entry
/// (5s), and `enterPlaybackFailedState()` was unreachable — no error surfaced,
/// no Retry button, just a five-second heartbeat of failed loads.
///
/// The second half is state honesty: the terminal state stopped the player but
/// left `isPlaying == true`. `togglePlayPause()` branches on that flag, so the
/// user's next play tap ran `pause()` on an already-stopped player and appeared
/// to do nothing.
@MainActor
final class AudioManagerRecoveryBudgetTests: XCTestCase {

    private func makeItem(id: String, title: String = "Episode") -> QueueItem {
        QueueItem(
            id: id,
            title: title,
            podcastTitle: "Podcast",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: 0,
            podcastUrl: "https://example.com/feed",
            pubDate: nil
        )
    }

    private func makeError() -> Error {
        NSError(domain: "AudioManagerRecoveryBudgetTests", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "stream died"])
    }

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
        try await super.tearDown()
    }

    // MARK: - The budget must survive a recovery reload
    //
    // Covered behaviourally in `NetworkAwareRecoveryTests`, by
    // `test_recoveryAttemptsSurviveTheRetrysOwnPlayEpisode_andTheCapStops`.
    //
    // This class originally drove a `resetRecoveryBudgetIfNotRecovering()` helper that
    // gated the reset on `isRecovering`. That helper was dropped in favour of
    // a fix for the same bug that works the other way round:
    // `playEpisode` clears the budget unconditionally and the recovery retry captures
    // and restores it, but ONLY if it still owns playback. The two are not equivalent.
    // Gating on `isRecovering` leaves an episode the user starts mid-recovery inheriting
    // the dead stream's spent budget, so it goes terminal on its first hiccup — which is
    // why the surviving mechanism is that one, and the tests that drove the helper
    // directly went with it rather than being rewritten against a copy of the logic.

    // MARK: - The cap trips

    /// EDGE: at the cap, the next error is terminal — stop the engine and
    /// surface the failure rather than scheduling retry N+1.
    func test_entersFailedState_whenRecoveryBudgetIsExhausted() {
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1")
        manager.testableRecoveryAttempts = AudioManager.testableMaxRecoveryAttempts

        manager.testableHandlePlaybackError(makeError())

        XCTAssertNotNil(manager.errorMessage,
                        "Exhausting the retry budget must surface the failure — silence with no error is the state the user cannot escape")
        XCTAssertEqual(manager.testableRecoveryAttempts, AudioManager.testableMaxRecoveryAttempts,
                       "A terminal error must not schedule another attempt")
    }

    /// Below the cap, an error still schedules a retry — proving the guard above
    /// gates on the budget and did not simply disable recovery.
    func test_schedulesRetry_whenRecoveryBudgetRemains() {
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1")
        manager.testableRecoveryAttempts = 0

        manager.testableHandlePlaybackError(makeError())

        XCTAssertEqual(manager.testableRecoveryAttempts, 1,
                       "An error with budget remaining must consume one attempt and retry")
    }

    /// Giving up on the stream stops the engine without passing through `PlayerManager`, so the engine tells its owner,
    /// which pushes the final position. Once: one stream failure is delivered twice (the failed-to-play-to-end notification
    /// and the item-status KVO), and both reach the exhausted branch. Painting the failure (`enterPlaybackFailedState()`,
    /// which CarPlay's offline tests drive directly) is not giving up, and books nothing.
    func test_exhaustedRecovery_raisesRecoveryExhaustedOnce_andPaintingAloneRaisesNothing() {
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1")
        manager.testableRecoveryAttempts = AudioManager.testableMaxRecoveryAttempts
        var events: [AudioManager.EngineTransportEvent] = []
        manager.onEngineTransportEvent = { events.append($0) }

        manager.testableHandlePlaybackError(makeError())
        manager.testableHandlePlaybackError(makeError())   // the same failure, delivered a second time

        XCTAssertEqual(events, [.recoveryExhausted], "giving up is booked once")

        let painted = AudioManager()
        painted.currentItem = makeItem(id: "ep-2")
        var paintedEvents: [AudioManager.EngineTransportEvent] = []
        painted.onEngineTransportEvent = { paintedEvents.append($0) }
        painted.enterPlaybackFailedState()
        XCTAssertEqual(paintedEvents, [], "painting the failure alone is not giving up")
    }

    // MARK: - Terminal state must not lie about playing

    /// `enterPlaybackFailedState()` pauses the player. Leaving `isPlaying == true`
    /// makes the transport control read as "playing", so `togglePlayPause()`
    /// sends the user's next tap to `pause()` — the play button does nothing.
    func test_reportsNotPlaying_whenPlaybackFails() {
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1")
        manager.isPlaying = true

        manager.enterPlaybackFailedState()

        XCTAssertFalse(manager.isPlaying,
                       "A failed playback state must report not-playing — a stale true traps togglePlayPause() into pausing an already-stopped player")
    }
}

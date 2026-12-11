import XCTest
@testable import YourPods

/// The receiving side of a clip share: `t` … `tEnd` on an episode link.
///
/// A clip is a *bound on playback*, not a statement about the episode. So the contract
/// these tests pin is mostly about what reaching `tEnd` must NOT do:
///
/// - it pauses, and that is all — no completion, no auto-advance, no mark-played;
/// - Skip Outro cannot cut a clip short, and cannot turn it into a completing advance;
/// - the position-based leave rules (`completionRemainingSec`, next-by-position) do not
///   read a clip's stopping point as "the listener finished the episode";
/// - the bound clears the moment the listener does something that is not the clip:
///   seeks outside it, plays another episode, presses play after it ended (lock screen,
///   CarPlay, watch), or taps Play Full Episode.
///
/// Every test arms the clip through the production entry point, `playEpisode(_:clip:)`.
/// The item's saved position is 0 and no `initialPosition` is passed, so the load never
/// reaches `await player.seek` — which hangs xcodebuild on an asset that never loads — and
/// the playhead is then placed with the position seam. Ticks go through
/// `testablePlayerTick`, the observer's own body, not a copy of it.
@MainActor
final class ClipPlaybackBoundaryTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        clearPersistedQueue()
    }

    override func tearDown() async throws {
        clearPersistedQueue()
        try await super.tearDown()
    }

    private func clearPersistedQueue() {
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private static let duration = 3600

    private func makeItem(id: String, skipOutroSeconds: Int = 0) -> QueueItem {
        QueueItem(
            id: id, title: "Episode \(id)", podcastTitle: "Pod",
            audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
            durationSeconds: Self.duration, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil,
            skipOutroSeconds: skipOutroSeconds
        )
    }

    /// `ep-1` loaded through the production path with `range` armed, playing, and the
    /// playhead at `position`.
    private func playingClip(_ range: PlaybackClipRange, at position: TimeInterval,
                             skipOutroSeconds: Int = 0) async -> AudioManager {
        let manager = AudioManager(urlResolver: GatedURLResolver())
        // Restoration lands first, as it does at launch. Until it lands, Play is deferred (`deferPlaybackOperation`), and on a
        // loaded machine that can be after the test's assertions.
        do { try await manager.awaitQueueRestoration() } catch { XCTFail("queue restoration failed: \(error)") }
        await manager.playEpisode(makeItem(id: "ep-1", skipOutroSeconds: skipOutroSeconds), clip: range)
        manager.testableSetPlaybackState(position: position, duration: TimeInterval(Self.duration))
        return manager
    }

    private let clip = PlaybackClipRange(startSec: 30, endSec: 90)

    // MARK: - Arming

    func test_playingAClip_armsTheBoundForThatEpisode() async {
        let manager = await playingClip(clip, at: 30)

        XCTAssertEqual(manager.clipState, .armed(itemId: "ep-1", range: clip))
        XCTAssertTrue(manager.isPlaying, "precondition: a clip plays like any other load")
    }

    /// Control: an ordinary load arms nothing.
    func test_anOrdinaryLoad_armsNothing() async {
        let manager = AudioManager(urlResolver: GatedURLResolver())
        await manager.playEpisode(makeItem(id: "ep-1"))

        XCTAssertEqual(manager.clipState, .none)
    }

    /// A clip starts where the sharer said, even inside the show's configured intro.
    /// Skip Intro exists to skip content nobody chose; a clip is content somebody chose.
    func test_EDGE_aClipStart_isNotMovedBySkipIntro() {
        let cases: [(initial: TimeInterval?, saved: Int, skipIntro: Int, clip: Bool, expected: TimeInterval, why: String)] = [
            (10, 0, 30, true, 10, "a clip starting inside the intro starts where it says"),
            (10, 0, 30, false, 30, "control: an ordinary timestamp inside the intro is still skipped past"),
            (nil, 0, 30, false, 30, "control: a fresh episode skips its intro"),
            (nil, 500, 30, false, 500, "control: a saved position past the intro is kept"),
            (45, 0, 30, true, 45, "a clip starting after the intro is untouched either way"),
        ]
        for c in cases {
            XCTAssertEqual(
                AudioManager.loadTargetPosition(initialPosition: c.initial, savedPositionSeconds: c.saved,
                                                skipIntroSeconds: c.skipIntro, startsAClip: c.clip),
                c.expected, c.why)
        }
    }

    // MARK: - Reaching the end

    func test_reachingTheClipEnd_pausesAndOffersTheAffordance() async {
        let manager = await playingClip(clip, at: 89.5)

        manager.testablePlayerTick(90)

        XCTAssertFalse(manager.isPlaying, "the clip ended but playback carried on past tEnd")
        XCTAssertFalse(manager.wantsPlaybackForTest, "the pause must drop intent, or a ready-to-play re-kick resumes it")
        XCTAssertEqual(manager.clipState, .ended(itemId: "ep-1", range: clip),
                       "the Replay Clip / Play Full Episode affordance has nothing to show")
    }

    /// The contract's centre: tEnd is a pause, not an ending.
    func test_reachingTheClipEnd_isNotACompletion_andDoesNotAdvance() async {
        let manager = await playingClip(clip, at: 89.5)
        manager.appendToQueue([makeItem(id: "ep-2")])
        var completed: [String] = []
        manager.onEpisodeCompleted = { completed.append($0.id) }

        manager.testablePlayerTick(90)

        XCTAssertEqual(completed, [], "reaching tEnd marked the episode played")
        XCTAssertEqual(manager.currentItem?.id, "ep-1", "reaching tEnd advanced the queue")
        XCTAssertEqual(manager.queue.map(\.id), ["ep-2"], "reaching tEnd consumed Up Next")
    }

    func test_aTickInsideTheClip_leavesItArmed() async {
        let manager = await playingClip(clip, at: 60)

        manager.testablePlayerTick(60)

        XCTAssertTrue(manager.isPlaying)
        XCTAssertEqual(manager.clipState, .armed(itemId: "ep-1", range: clip))
    }

    /// PlayerManager runs its pause bookkeeping off this callback; twice would push twice.
    func test_EDGE_theClipEndIsReportedOnce() async {
        let manager = await playingClip(clip, at: 89.5)
        var ended: [String] = []
        manager.onClipEnded = { ended.append($0.id) }

        manager.testablePlayerTick(90)
        manager.testablePlayerTick(90.5)

        XCTAssertEqual(ended, ["ep-1"])
    }

    /// Playback position sync keeps working for the underlying episode while a clip plays.
    func test_positionReportingContinuesDuringAClip() async {
        let manager = await playingClip(clip, at: 60)
        var reported: [TimeInterval] = []
        manager.onPositionChanged = { reported.append($0) }

        manager.testablePlayerTick(60)

        XCTAssertEqual(reported, [60])
    }

    /// Skip Outro would otherwise skip — a completing advance — out of a clip that runs
    /// into the outro, before the clip's own end.
    func test_skipOutro_doesNotFireWhileAClipIsArmed() async {
        // Outro mark at 3570; the clip runs to 3590.
        let manager = await playingClip(PlaybackClipRange(startSec: 3500, endSec: 3590),
                                        at: 3575, skipOutroSeconds: 30)
        manager.appendToQueue([makeItem(id: "ep-2")])
        var completed: [String] = []
        manager.onEpisodeCompleted = { completed.append($0.id) }

        XCTAssertFalse(manager.testableShouldSkipOutro(), "Skip Outro would cut the clip short")
        manager.testablePlayerTick(3575)

        XCTAssertEqual(completed, [])
        XCTAssertEqual(manager.currentItem?.id, "ep-1")
        XCTAssertTrue(manager.isPlaying, "the clip had not reached its end yet")
    }

    /// Control for the one above: with no clip the same position does skip.
    func test_skipOutro_stillFiresWithoutAClip() async {
        let manager = AudioManager(urlResolver: GatedURLResolver())
        await manager.playEpisode(makeItem(id: "ep-1", skipOutroSeconds: 30))
        manager.testableSetPlaybackState(position: 3575, duration: TimeInterval(Self.duration))

        XCTAssertTrue(manager.testableShouldSkipOutro())
    }

    /// A clip whose end is the episode's end reaches it as an end-of-item notification,
    /// which would otherwise complete and auto-advance.
    func test_naturalEndOfItem_withAClipArmed_endsTheClip_notTheEpisode() async {
        let manager = await playingClip(PlaybackClipRange(startSec: 3500, endSec: 3600), at: 3600)
        manager.appendToQueue([makeItem(id: "ep-2")])
        var completed: [String] = []
        manager.onEpisodeCompleted = { completed.append($0.id) }

        manager.testableDeliverEndOfItem()

        XCTAssertEqual(completed, [], "the item ran out inside a clip and was marked played")
        XCTAssertEqual(manager.currentItem?.id, "ep-1", "the item ran out inside a clip and advanced")
        XCTAssertEqual(manager.clipState, .ended(itemId: "ep-1", range: PlaybackClipRange(startSec: 3500, endSec: 3600)))
    }

    /// Control: the seam drives the real handler — without a clip it completes.
    func test_naturalEndOfItem_withoutAClip_completes() async {
        let manager = AudioManager(urlResolver: GatedURLResolver())
        await manager.playEpisode(makeItem(id: "ep-1"))
        manager.testableSetPlaybackState(position: 3600, duration: TimeInterval(Self.duration))
        var completed: [String] = []
        manager.onEpisodeCompleted = { completed.append($0.id) }

        manager.testableDeliverEndOfItem()

        XCTAssertEqual(completed, ["ep-1"])
    }

    // MARK: - Leaving

    /// A clip that stops inside the completion window (default: the last 60s) is where the
    /// clip ended, not where the listener stopped listening to the episode.
    func test_leavingAfterAClipEndedNearTheEnd_isNotAFinish() async {
        let manager = await playingClip(PlaybackClipRange(startSec: 3500, endSec: 3570), at: 3569.5)
        manager.testablePlayerTick(3570)
        var completed: [String] = []
        manager.onEpisodeCompleted = { completed.append($0.id) }

        await manager.playEpisode(makeItem(id: "ep-2"))

        XCTAssertEqual(completed, [], "leaving a finished clip counted the episode as finished")
    }

    /// Next-by-position (headphones, car, lock screen) asks where the listener was. Inside
    /// a clip, that answer is about the clip.
    func test_nextByPositionDuringAClip_isNotAFinish() async {
        let manager = await playingClip(PlaybackClipRange(startSec: 3500, endSec: 3590), at: 3565)
        var completed: [String] = []
        manager.onEpisodeCompleted = { completed.append($0.id) }

        manager.skipToNext(intent: .byPosition)

        XCTAssertEqual(completed, [])
    }

    /// The boundary, pinned from the other side: an explicit "finished" (mark as played)
    /// is the listener's own statement and still completes.
    func test_anExplicitFinishDuringAClip_stillCompletes() async {
        let manager = await playingClip(clip, at: 60)
        var completed: [String] = []
        manager.onEpisodeCompleted = { completed.append($0.id) }

        manager.skipToNext(intent: .finished)

        XCTAssertEqual(completed, ["ep-1"])
    }

    // MARK: - Clearing the bound

    func test_seekingOutsideTheClip_clearsTheBound_andInsideKeepsIt() async {
        let cases: [(target: TimeInterval, staysArmed: Bool, why: String)] = [
            (10, false, "before the clip"),
            (29, false, "EDGE: one second before the start"),
            (30, true, "EDGE: the start itself"),
            (60, true, "inside"),
            (89, true, "EDGE: just before the end"),
            (90, false, "EDGE: at the end — seeking there would otherwise pause on the next tick"),
            (1200, false, "past the clip"),
        ]
        for c in cases {
            let manager = await playingClip(clip, at: 60)

            manager.seek(to: c.target)

            XCTAssertEqual(manager.clipState.isArmed(for: "ep-1"), c.staysArmed, "seek to \(c.target): \(c.why)")
        }
    }

    /// A seek past the end that clears the bound must not then pause on the next tick.
    func test_afterSeekingPastTheClip_playbackIsNotPausedAtTheOldEnd() async {
        let manager = await playingClip(clip, at: 60)

        manager.seek(to: 600)
        manager.testablePlayerTick(600)

        XCTAssertTrue(manager.isPlaying)
        XCTAssertEqual(manager.clipState, .none)
    }

    func test_playingADifferentEpisode_clearsTheClip() async {
        let manager = await playingClip(clip, at: 60)

        await manager.playEpisode(makeItem(id: "ep-2"))
        manager.testableSetPlaybackState(position: 95, duration: TimeInterval(Self.duration))
        manager.testablePlayerTick(95)

        XCTAssertEqual(manager.clipState, .none)
        XCTAssertTrue(manager.isPlaying, "ep-2 was paused at ep-1's clip end")
    }

    /// Stream recovery and the Retry button reload the SAME item; the clip survives that.
    func test_EDGE_reloadingTheSameEpisode_keepsTheClip() async {
        let manager = await playingClip(clip, at: 60)

        await manager.playEpisode(makeItem(id: "ep-1"))

        XCTAssertEqual(manager.clipState, .armed(itemId: "ep-1", range: clip))
    }

    /// Lock screen, CarPlay, headphones and the watch all arrive at `play()`. After the
    /// clip auto-paused, play means "keep listening" — to the full episode.
    func test_pressingPlayAfterTheClipEnded_continuesTheFullEpisode() async {
        let manager = await playingClip(clip, at: 89.5)
        manager.testablePlayerTick(90)

        manager.play()
        manager.testableSetPlaybackState(position: 95, duration: TimeInterval(Self.duration))
        manager.testablePlayerTick(95)

        XCTAssertEqual(manager.clipState, .none, "the Clip Ended affordance outlived the resume")
        XCTAssertTrue(manager.isPlaying, "play after the clip ended was paused again")
    }

    /// Pausing mid-clip and resuming keeps the bound — that is still the clip.
    func test_pauseAndResumeMidClip_keepsTheBound() async {
        let manager = await playingClip(clip, at: 60)

        manager.pause()
        manager.play()

        XCTAssertEqual(manager.clipState, .armed(itemId: "ep-1", range: clip))
    }

    func test_stop_clearsTheClip() async {
        let manager = await playingClip(clip, at: 60)

        manager.stop()

        XCTAssertEqual(manager.clipState, .none)
    }

    // MARK: - The affordance's two actions

    func test_replayClip_rearmsTheBound_andReturnsToTheStart() async {
        let manager = await playingClip(clip, at: 89.5)
        manager.testablePlayerTick(90)

        manager.replayClip()

        XCTAssertEqual(manager.clipState, .armed(itemId: "ep-1", range: clip))
        XCTAssertEqual(manager.currentPosition, 30, "Replay Clip did not return to t")
        XCTAssertTrue(manager.isPlaying)
    }

    /// Replay then plays to the end again — the bound really is re-armed, not just drawn.
    func test_replayClip_pausesAgainAtTheEnd() async {
        let manager = await playingClip(clip, at: 89.5)
        manager.testablePlayerTick(90)
        manager.replayClip()

        manager.testableSetPlaybackState(position: 90, duration: TimeInterval(Self.duration))
        manager.testablePlayerTick(90)

        XCTAssertFalse(manager.isPlaying)
        XCTAssertEqual(manager.clipState, .ended(itemId: "ep-1", range: clip))
    }

    func test_playFullEpisode_afterTheClipEnded_continuesFromWhereItPaused() async {
        let manager = await playingClip(clip, at: 89.5)
        manager.testablePlayerTick(90)

        manager.playFullEpisode()

        XCTAssertEqual(manager.clipState, .none)
        XCTAssertTrue(manager.isPlaying)
        XCTAssertEqual(manager.currentPosition, 90, "Play Full Episode must continue, not restart")
    }

    func test_playFullEpisode_whileTheClipPlays_removesTheBound() async {
        let manager = await playingClip(clip, at: 60)

        manager.playFullEpisode()
        manager.testableSetPlaybackState(position: 95, duration: TimeInterval(Self.duration))
        manager.testablePlayerTick(95)

        XCTAssertEqual(manager.clipState, .none)
        XCTAssertTrue(manager.isPlaying)
    }

    /// Nothing to replay once the listener has moved to a different episode.
    func test_EDGE_replayClip_withNoFinishedClip_doesNothing() async {
        let manager = AudioManager(urlResolver: GatedURLResolver())
        await manager.playEpisode(makeItem(id: "ep-1"))
        manager.pause()

        manager.replayClip()

        XCTAssertEqual(manager.clipState, .none)
        XCTAssertFalse(manager.isPlaying)
    }
}

import XCTest
@testable import YourPods

/// The listen that ends without a button: paused near the end, then something else starts.
///
/// `AdvanceIntent` covers every path through `skipToNext`, which is every path where the
/// user pressed *next*. It does not cover the one where they never pressed anything — they
/// skipped forward past the last of the content, paused, and later opened a different
/// episode. No end-of-item notification fires (the player is paused and was seeked, not
/// played, to the end), so nothing in the app has ever noticed that episode finished.
///
/// ## Why `onItemWillChange`, and why not `stop()`
///
/// `onItemWillChange` is the one place that sees **both sides of a switch while the outgoing
/// episode's live position still exists** — `playEpisode` overwrites `currentPosition` a few
/// lines later, and after that nothing can answer the question. `stop()` looks like the
/// tempting hook and is the wrong one: it has seven callers with conflicting intent, and one
/// of them, `removeCurrentEpisodeFromQueue`, deliberately preserves unplayed status. Hanging
/// completion off `stop()` would mean removing an episode at 59:00 marked it played, which
/// is the opposite of what removing it says. `SkipCompletesByPositionTests` pins that.
///
/// ## The de-dupe, and the ordering it depends on
///
/// A `.finished` skip fires the completion *and then* calls `playEpisode`, which reaches
/// this same hook with the same outgoing episode. Without a guard that is two completions
/// for one transition — two `EpisodeAction`s, two marks, two pushes. `completionFiredItemId`
/// makes the hook a no-op for an episode already reported, and is cleared when a new item
/// becomes current so returning to an episode later can still complete it.
@MainActor
final class LeavingAnEpisodeCompletesItTests: XCTestCase {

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

    private func makeItem(id: String) -> QueueItem {
        QueueItem(
            id: id, title: "Episode \(id)", podcastTitle: "Pod",
            audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
    }

    /// An episode staged at a live position, **paused**. Nothing pressed next; the listener
    /// simply moved on.
    private func manager(pausedAt position: TimeInterval) -> AudioManager {
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1")
        manager.testableSetPlaybackState(position: position, duration: 3600)
        manager.isPlaying = false
        return manager
    }

    // MARK: - The listen that had no button

    /// The case this phase exists for: skip forward past the content, pause, walk away, and
    /// later start something else. Nothing has ever recorded that as a finish.
    func test_leavingAPausedEpisodePastTheBar_completesIt() async {
        let manager = manager(pausedAt: 3540)
        var completedIds: [String] = []
        manager.onEpisodeCompleted = { completedIds.append($0.id) }

        await manager.playEpisode(makeItem(id: "ep-2"))

        XCTAssertEqual(completedIds, ["ep-1"],
                       "59:00 of 60:00, left behind — no end-of-item notification fires for a "
                       + "paused player, so this hook is the only thing that can notice")
    }

    /// The control. Leaving an episode you are genuinely in the middle of is just leaving.
    func test_leavingAPausedEpisodeShortOfTheBar_doesNotCompleteIt() async {
        let manager = manager(pausedAt: 1200)
        var completedIds: [String] = []
        manager.onEpisodeCompleted = { completedIds.append($0.id) }

        await manager.playEpisode(makeItem(id: "ep-2"))

        XCTAssertEqual(completedIds, [],
                       "20:00 of 60:00 — switching away from something you are part-way "
                       + "through must not mark it played")
    }

    /// Playing while past the bar counts too. The hook asks where the listener is, not
    /// whether the engine happened to be running.
    func test_leavingAPlayingEpisodePastTheBar_completesIt() async {
        let manager = manager(pausedAt: 3540)
        manager.isPlaying = true
        var completedIds: [String] = []
        manager.onEpisodeCompleted = { completedIds.append($0.id) }

        await manager.playEpisode(makeItem(id: "ep-2"))

        XCTAssertEqual(completedIds, ["ep-1"])
    }

    // MARK: - Exactly one completion per transition

    /// The likeliest defect in this change, and the one a callback-counting test is for.
    ///
    /// A `.finished` skip fires the completion, then calls `playEpisode`, which reaches the
    /// leave hook with the same outgoing episode still current. Two completions for one
    /// transition means two `EpisodeAction`s and two marks — and because both are built from
    /// the same `QueueItem` they collide on one outbox key, so the *duplicate* is invisible
    /// on the wire. It would only ever show up as doubled listening stats.
    func test_aFinishedSkip_firesExactlyOneCompletion_notTwo() async {
        let manager = manager(pausedAt: 3540)
        manager.appendToQueue([makeItem(id: "ep-2")])
        manager.isPlaying = true
        var completedIds: [String] = []
        manager.onEpisodeCompleted = { completedIds.append($0.id) }

        manager.skipToNext()

        let advanced = await pollUntil { manager.currentItem?.id == "ep-2" }
        XCTAssertTrue(advanced)
        XCTAssertEqual(completedIds, ["ep-1"],
                       "the skip fired it and the leave hook saw the same transition — one "
                       + "episode ending is one completion")
    }

    /// The same requirement on the asking path, where both halves independently say yes.
    func test_aByPositionSkipPastTheBar_firesExactlyOneCompletion() async {
        let manager = manager(pausedAt: 3540)
        manager.appendToQueue([makeItem(id: "ep-2")])
        manager.isPlaying = true
        var completedIds: [String] = []
        manager.onEpisodeCompleted = { completedIds.append($0.id) }

        manager.skipToNext(intent: .byPosition)

        _ = await pollUntil { manager.currentItem?.id == "ep-2" }
        XCTAssertEqual(completedIds, ["ep-1"])
    }

    /// EDGE: the de-dupe must not outlive the transition it was for.
    ///
    /// Finish an episode, play something else, then come back and listen to it again. If the
    /// "already reported" marker is keyed on the id and never cleared, the second finish is
    /// silently swallowed — and re-listening is exactly what a user does with a show they
    /// like. The marker is cleared when a new item becomes current, which is why this works.
    func test_returningToAnEpisodeLater_canCompleteItAgain() async {
        let manager = manager(pausedAt: 3540)
        var completedIds: [String] = []
        manager.onEpisodeCompleted = { completedIds.append($0.id) }

        await manager.playEpisode(makeItem(id: "ep-2"))
        XCTAssertEqual(completedIds, ["ep-1"], "precondition: the first finish was recorded")

        // Back to it, listened again, left again.
        await manager.playEpisode(makeItem(id: "ep-1"))
        manager.testableSetPlaybackState(position: 3540, duration: 3600)
        await manager.playEpisode(makeItem(id: "ep-2"))

        XCTAssertEqual(completedIds, ["ep-1", "ep-1"],
                       "a relisten that reaches the end is a second finish, not a duplicate "
                       + "of the first")
    }

    // MARK: - Ordering (plan 4.3a)

    /// `onItemWillChange` MUST fire before `onEpisodeCompleted`, and the reason is silent.
    ///
    /// Both writes for one transition land on the **same outbox key** — the key is derived
    /// from the `QueueItem`, and both actions are built from the same one — so the later
    /// write replaces the earlier. `onItemWillChange` enqueues a progress action at the live
    /// position; the completion enqueues one at `position = total`. In this order the
    /// completion supersedes the progress entry, which is how iOS gets the web client's
    /// *supersedes* semantics for free.
    ///
    /// Reverse them and the progress action overwrites the completion — silently, with no
    /// error and nothing in the log. A completion correctly decided and then thrown away by
    /// the write that was supposed to precede it.
    func test_theOutgoingItemIsHandedOver_beforeItsCompletionIsReported() async {
        let manager = manager(pausedAt: 3540)
        var events: [String] = []
        manager.onItemWillChange = { events.append("willChange:\($0.id)") }
        manager.onEpisodeCompleted = { events.append("completed:\($0.id)") }

        await manager.playEpisode(makeItem(id: "ep-2"))

        XCTAssertEqual(events, ["willChange:ep-1", "completed:ep-1"],
                       "the completion must land on the outbox key AFTER the progress write, "
                       + "or the progress position overwrites it and the finish is lost")
    }

    // MARK: - Nothing to leave

    func test_aFirstPlay_completesNothing() async {
        let manager = AudioManager()
        var completedIds: [String] = []
        manager.onEpisodeCompleted = { completedIds.append($0.id) }

        await manager.playEpisode(makeItem(id: "ep-1"))

        XCTAssertEqual(completedIds, [], "there is no outgoing episode to have finished")
    }

    /// EDGE: an unloaded asset reports `NaN` for both position and duration, and `Int(NaN)`
    /// is a trap rather than a wrong answer. Restoring a queue and immediately switching is
    /// a real path into this state.
    func test_leavingAnEpisodeWithNoLoadedDuration_completesNothing() async {
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1")
        manager.testableSetPlaybackState(position: .nan, duration: .nan)
        var completedIds: [String] = []
        manager.onEpisodeCompleted = { completedIds.append($0.id) }

        await manager.playEpisode(makeItem(id: "ep-2"))

        XCTAssertEqual(completedIds, [], "an episode whose length is unknown is unanswerable")
    }

    /// EDGE: restarting the SAME episode is not leaving it.
    func test_replayingTheSameEpisode_completesNothing() async {
        let manager = manager(pausedAt: 3540)
        var completedIds: [String] = []
        manager.onEpisodeCompleted = { completedIds.append($0.id) }

        await manager.playEpisode(makeItem(id: "ep-1"))

        XCTAssertEqual(completedIds, [],
                       "starting the episode you are already on over again is not a finish")
    }

    // MARK: - Helper

    private func pollUntil(_ condition: @escaping () -> Bool, timeout: TimeInterval = 2) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }
}

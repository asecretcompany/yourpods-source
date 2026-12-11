import XCTest
@testable import YourPods

/// Leaving an episode near its end IS finishing it — and it must not lose your place either.
///
/// ## What this file used to assert, and why the answer moved
///
/// An earlier fix closed a real bug: `skipToNext` fired `onEpisodeCompleted` unconditionally, so
/// pressing next on the headphones at twelve minutes marked the episode played and pushed a
/// full-duration position to every other device. The fix was right in direction and
/// **position-blind**: it replaced *"every skip is a finish"* with *"no skip is ever a
/// finish."* A listener who ends every episode by hitting next ninety seconds from the end
/// went from always marked played to never marked played, which is what users reported.
///
/// So `completingCurrent: Bool` becomes `AdvanceIntent`:
///
/// | Site | Intent | Completes? |
/// |---|---|---|
/// | skip-outro observer, auto-advance | `.finished` | **always** |
/// | `.nextEpisode` remote command (headphones / car / lock screen) | `.byPosition` | **ask the rule** |
/// | `PlayerManager.skipToNext()` (player button, Siri) | `.byPosition` | **ask the rule** |
/// | mark-played flow | `.finished` | **always** |
///
/// The default stays `.finished` for the reason the old default was `true`: a new call site
/// that forgets keeps today's behaviour rather than silently dropping a real completion.
///
/// Every fixture is **60:00**, so the bar is 57:00 — `max(80%, min(95%, …))` with nothing
/// configured. `58:30` and `30:00` sit either side of it, and the file asserts both, because
/// a suite that only ever checks the completing case would pass against a rule that
/// completes everything — which is exactly the bug that earlier fix was closing.
///
/// ## The half that is easy to miss, and that has not changed
///
/// `QueueItem` is a **struct**, and `PlayerManager`'s "previous item" was a snapshot taken
/// when an episode *became* current — its resume position, not where you skipped from.
/// Nothing refreshed it. So the push that clears the outgoing episode's `nowPlaying`
/// asserted a **stale position with a fresh event time**, which the merging server reads as
/// a rewind. Those tests are unchanged and still live in the second half of this file.
@MainActor
final class SkipCompletesByPositionTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        clearPersistedQueue()
    }

    override func tearDown() async throws {
        nextRigCleanups.forEach { $0() }
        nextRigCleanups = []
        clearPersistedQueue()
        try await super.tearDown()
    }

    /// What each `makeNextRig` leaves behind: its manager stopped, its audio file and its defaults suite removed.
    private var nextRigCleanups: [() -> Void] = []

    /// `AudioManager.queue`'s didSet persists to the real `UserDefaults.standard`, so a
    /// queue mutation here restores itself into the next test's fresh `AudioManager()`.
    private func clearPersistedQueue() {
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedHeardSinceStart", "savedLeftByNext"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Fixtures

    private func makeItem(id: String, positionSeconds: Int = 0) -> QueueItem {
        QueueItem(
            id: id, title: "Episode \(id)", podcastTitle: "Pod",
            audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: positionSeconds,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
    }

    /// An `AudioManager` mid-episode at a known live position, which is what the
    /// `.byPosition` rule reads. Without `testableSetPlaybackState` the manager sits at
    /// position 0 / duration 0 and every `.byPosition` row would answer "not complete" for
    /// a reason that has nothing to do with what it is testing.
    private func manager(at position: TimeInterval, of duration: TimeInterval = 3600) async throws -> AudioManager {
        let manager = AudioManager()
        try await manager.awaitQueueRestoration()
        manager.currentItem = makeItem(id: "ep-1")
        manager.appendToQueue([makeItem(id: "ep-2")])
        manager.testableSetPlaybackState(position: position, duration: duration)
        manager.isPlaying = true
        return manager
    }

    /// A `PlayerManager` over an `AudioManager` mid-episode — **and the construction order
    /// is load-bearing.**
    ///
    /// `PlayerManager.init` resets the audio manager's live position, so staging the
    /// position first and constructing the player second silently zeroes it. That is not a
    /// hypothetical: `test_removeCurrentEpisodeFromQueue_neverCompletes_evenAtTheVeryEnd`
    /// asserts that a removal at 59:00 does NOT complete, and against a zeroed position it
    /// passed while proving nothing — the position it was written to test was gone before
    /// the code under test ran. Both halves go through this helper so neither can drift back.
    private func playerManager(at position: TimeInterval, of duration: TimeInterval = 3600)
        async throws -> (AudioManager, PlayerManager) {
        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        let playerManager = PlayerManager(audioManager: audioManager)
        audioManager.currentItem = makeItem(id: "ep-1")
        audioManager.appendToQueue([makeItem(id: "ep-2")])
        audioManager.testableSetPlaybackState(position: position, duration: duration)
        audioManager.isPlaying = true
        return (audioManager, playerManager)
    }

    private func pollUntil(_ condition: @escaping () -> Bool, timeout: TimeInterval = 2) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    // MARK: - `.byPosition` — the user moved on, so ask where they were

    /// The reported bug. Ninety seconds from the end is finishing, whatever button did it.
    func test_byPosition_pastTheThreshold_fires() async throws {
        let manager = try await manager(at: 3510)
        var completedIds: [String] = []
        manager.onEpisodeCompleted = { completedIds.append($0.id) }

        manager.skipToNext(intent: .byPosition)

        let advanced = await pollUntil { manager.currentItem?.id == "ep-2" }
        XCTAssertTrue(advanced, "deciding it was a completion must not change the skip itself")
        XCTAssertEqual(completedIds, ["ep-1"],
                       "58:30 of 60:00 is past the 57:00 bar — this is the listen users "
                       + "reported as never being marked played")
    }

    /// The positive control's negative. That earlier fix existed because skipping at twelve
    /// minutes was pushing a full duration to every device, and that must stay fixed.
    func test_byPosition_shortOfTheThreshold_doesNotFire() async throws {
        struct NoSession: AudioSessionActivating { func activate() async {} }
        let suite = "SkipByPositionAdoption-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let media = try PlayableAudioFixture()
        let manager = AudioManager(sessionActivator: NoSession(), queueDefaults: defaults)
        try await manager.awaitQueueRestoration()
        defer { manager.stop(); media.cleanUp(); defaults.removePersistentDomain(forName: suite) }
        manager.currentItem = makeItem(id: "ep-1")
        var next = makeItem(id: "ep-2")
        next.localFileUrl = media.url
        manager.appendToQueue([next])
        manager.testableSetPlaybackState(position: 1800, duration: 3600)
        manager.isPlaying = true
        var completedIds: [String] = []
        manager.onEpisodeCompleted = { completedIds.append($0.id) }
        let adopted = expectation(description: "next episode adopted after load")
        manager.onItemChanged = { if $0?.id == "ep-2" { adopted.fulfill() } }

        manager.skipToNext(intent: .byPosition)

        // currentItem metadata precedes media adoption; adoption consumes Up Next.
        await fulfillment(of: [adopted], timeout: 5)
        XCTAssertEqual(manager.currentItem?.id, "ep-2",
                       "suppressing the completion must not suppress the skip")
        XCTAssertTrue(manager.queue.isEmpty, "the next item is still popped from Up Next")
        XCTAssertEqual(completedIds, [],
                       "half way through is not finishing — recording it as one marks the "
                       + "episode played and pushes a full-duration position everywhere")
    }

    /// The default is the completion-intending majority — skip-outro and auto-advance both
    /// reach `skipToNext` having genuinely finished the episode, and a new call site that
    /// forgets to say so should keep today's behaviour rather than silently drop a finish.
    func test_finished_completesRegardlessOfPosition() async throws {
        for position in [0.0, 1800, 3510] {
            let manager = try await manager(at: position)
            var completedIds: [String] = []
            manager.onEpisodeCompleted = { completedIds.append($0.id) }

            manager.skipToNext()

            _ = await pollUntil { manager.currentItem?.id == "ep-2" }
            XCTAssertEqual(completedIds, ["ep-1"],
                           "position \(position): `.finished` states the answer, it does not ask")
        }
    }

    /// Headphones, a car button, the lock screen. `.nextEpisode` carries no statement of
    /// intent, so the position is the only evidence there is.
    func test_remoteNextEpisode_asksTheRule() async throws {
        for (position, expected) in [(3510.0, ["ep-1"]), (1800.0, [])] {
            let manager = try await manager(at: position)
            var completedIds: [String] = []
            manager.onEpisodeCompleted = { completedIds.append($0.id) }

            manager.executeRemoteAction(.nextEpisode)

            let advanced = await pollUntil { manager.currentItem?.id == "ep-2" }
            XCTAssertTrue(advanced, "position \(position)")
            XCTAssertEqual(completedIds, expected, "remote next at \(position)s of 3600")
        }
    }

    /// The player's next button and Siri's "next episode" both land here.
    func test_playerManagerSkipToNext_asksTheRule() async throws {
        for (position, expected) in [(3510.0, ["ep-1"]), (1800.0, [])] {
            let (audioManager, playerManager) = try await playerManager(at: position)
            XCTAssertEqual(audioManager.currentPosition, position,
                           "precondition: PlayerManager.init must not have zeroed the position")
            var completedIds: [String] = []
            let original = audioManager.onEpisodeCompleted
            audioManager.onEpisodeCompleted = { completedIds.append($0.id); original?($0) }

            playerManager.skipToNext()

            let advanced = await pollUntil { audioManager.currentItem?.id == "ep-2" }
            XCTAssertTrue(advanced, "position \(position)")
            XCTAssertEqual(completedIds, expected, "player next button at \(position)s of 3600")
        }
    }

    /// Explicitly marking played must still complete from anywhere in the episode, or the
    /// change trades one silent wrong answer for another.
    func test_markCurrentEpisodeAsPlayed_stillFiresCompletion() async throws {
        let (audioManager, playerManager) = try await playerManager(at: 60)
        var completedIds: [String] = []
        let original = audioManager.onEpisodeCompleted
        audioManager.onEpisodeCompleted = { completedIds.append($0.id); original?($0) }

        playerManager.markCurrentEpisodeAsPlayed()

        _ = await pollUntil { audioManager.currentItem?.id == "ep-2" }
        XCTAssertEqual(completedIds, ["ep-1"],
                       "marking played is the one manual action that IS a completion, and it "
                       + "must not start asking about position")
    }

    /// Removing from the queue is the explicit opt-out, and it survives.
    ///
    /// `removeCurrentEpisodeFromQueue` routes through `stop()`, never `skipToNext`, and it
    /// deliberately preserves unplayed status — someone at 59:00 who removes the episode is
    /// saying they do not want it recorded. A leave-hook hung on `stop()` instead of on the
    /// item switch would break exactly this, which is why the hook is where it is.
    func test_removeCurrentEpisodeFromQueue_neverCompletes_evenAtTheVeryEnd() async throws {
        let (audioManager, playerManager) = try await playerManager(at: 3540)
        XCTAssertEqual(audioManager.currentPosition, 3540,
                       "precondition: without this the test asserts 'no completion' against a "
                       + "zeroed position, which no rule would ever complete — it would pass empty")
        var completedIds: [String] = []
        let original = audioManager.onEpisodeCompleted
        audioManager.onEpisodeCompleted = { completedIds.append($0.id); original?($0) }

        playerManager.removeCurrentEpisodeFromQueue()

        _ = await pollUntil { audioManager.currentItem?.id != "ep-1" }
        XCTAssertEqual(completedIds, [],
                       "59:00 of 60:00 is past the bar, and it still must not complete — the "
                       + "user removed it, which is an explicit statement that it does not count")
    }

    // MARK: - Skip Outro on the last episode in the queue

    /// The guard-ordering bug: Skip Outro on the final queued episode marked nothing played.
    ///
    /// `guard !queue.isEmpty` returned *before* `onEpisodeCompleted` fired, so the one case
    /// where the listener most obviously finished — the outro of the last thing in Up Next —
    /// stopped playback and recorded nothing. `handlePlaybackCompleted` already gets this
    /// ordering right; the two paths have to agree.
    func test_finishedAdvance_onAnEmptyQueue_stillCompletesTheOutgoingEpisode() async throws {
        let manager = AudioManager()
        try await manager.awaitQueueRestoration()
        manager.currentItem = makeItem(id: "ep-1")
        manager.testableSetPlaybackState(position: 3540, duration: 3600)
        manager.isPlaying = true
        var completedIds: [String] = []
        manager.onEpisodeCompleted = { completedIds.append($0.id) }
        XCTAssertTrue(manager.queue.isEmpty, "precondition: nothing left to advance to")

        manager.skipToNext()

        XCTAssertEqual(completedIds, ["ep-1"],
                       "reaching the outro of the last episode in Up Next is finishing it — "
                       + "the empty queue decides what plays next, not whether this one counted")
        _ = await pollUntil { manager.currentItem == nil }
        XCTAssertNil(manager.currentItem, "and playback still stops, as it did before")
    }

    /// The same ordering, on the asking path: an empty queue must not turn a real
    /// position-based finish into silence either.
    func test_byPositionAdvance_onAnEmptyQueue_completesWhenPastTheBar() async throws {
        for (position, expected) in [(3510.0, ["ep-1"]), (1800.0, [])] {
            let manager = AudioManager()
            try await manager.awaitQueueRestoration()
            manager.currentItem = makeItem(id: "ep-1")
            manager.testableSetPlaybackState(position: position, duration: 3600)
            manager.isPlaying = true
            var completedIds: [String] = []
            manager.onEpisodeCompleted = { completedIds.append($0.id) }

            manager.skipToNext(intent: .byPosition)

            XCTAssertEqual(completedIds, expected, "empty queue, position \(position)s of 3600")
        }
    }

    /// EDGE: an empty queue must not leave the advance latch stuck.
    ///
    /// Moving the completion above `guard !queue.isEmpty` means the guard now returns from
    /// further inside the function. If the latch were raised before it and not lowered on
    /// the way out, `isAdvancingQueue` would stay `true` for the process lifetime — and
    /// `hasReachedSkipOutroMark` reads it, so Skip Outro would silently stop working for
    /// every subsequent episode. Nothing else in the suite would notice.
    func test_advancingOnAnEmptyQueue_leavesTheLatchDown() async throws {
        let manager = AudioManager()
        try await manager.awaitQueueRestoration()
        manager.currentItem = makeItem(id: "ep-1")
        manager.testableSetPlaybackState(position: 3540, duration: 3600)
        manager.isPlaying = true

        manager.skipToNext()

        XCTAssertFalse(manager.testableIsAdvancingQueue,
                       "a bail-out on an empty queue must lower the latch it raised")
    }

    // MARK: - Next with nothing below pauses in place

    /// Next with nothing left below in Up Next keeps an unfinished episode loaded, paused where it is (the web's
    /// stopHere). It used to `stop()`, which unloaded the player and owed the server a now-playing clear.
    /// A pause is not a stop, so the owner is told through `onEngineTransportEvent` and keeps the pause
    /// hold, but only when the pause changed playback: an episode that was already paused raises nothing. The lock screen,
    /// headphones and CarPlay reach `skipToNext` without passing through `PlayerManager`, so the engine itself raises it. A
    /// finished episode still stops: its completion is the clear (the completion outbox sends `nowPlaying: false`).
    func test_nextWithNothingBelow_pausesInPlace_unlessItIsACompletion() async throws {
        let rows: [(name: String, position: TimeInterval, intent: AudioManager.AdvanceIntent, playing: Bool,
                    events: [AudioManager.EngineTransportEvent], completions: [String], current: String?)] = [
            ("below the bar, playing", 1800, .byPosition, true, [.nextFoundNothingBelow], [], "ep-1"),
            ("below the bar, already paused: nothing is raised", 1800, .byPosition, false, [], [], "ep-1"),
            ("past the bar", 3510, .byPosition, true, [], ["ep-1"], nil),
            ("mark-played", 1800, .finished, true, [], ["ep-1"], nil),
            ("Skip Outro", 1800, .skippedOutro, true, [], ["ep-1"], nil),
        ]
        for row in rows {
            clearPersistedQueue()
            let m = AudioManager()
            try await m.awaitQueueRestoration()
            m.currentItem = makeItem(id: "ep-1")
            m.testableSetPlaybackState(position: row.position, duration: 3600)
            m.isPlaying = row.playing
            var events: [AudioManager.EngineTransportEvent] = []
            var done: [String] = []
            m.onEngineTransportEvent = { events.append($0) }
            m.onEpisodeCompleted = { done.append($0.id) }
            XCTAssertTrue(m.queue.isEmpty, "\(row.name): precondition, nothing left in Up Next")

            m.skipToNext(intent: row.intent)

            XCTAssertEqual(events, row.events, row.name)
            XCTAssertEqual(done, row.completions, row.name)
            XCTAssertEqual(m.currentItem?.id, row.current, row.name)
            if row.current != nil {
                XCTAssertFalse(m.isPlaying, "\(row.name): paused")
                XCTAssertFalse(m.wantsPlaybackForTest, "\(row.name): and not meant to play")
                XCTAssertEqual(m.currentPosition, 1800, "\(row.name): paused where it was")
            }
        }
    }

    /// EDGE: the advance found a next episode, but Up Next was cleared before the transition's task ran. That is still a Next
    /// that found nothing below, so the episode stays loaded, paused where it is, and the owner is told the pause. iOS never
    /// unloads on Next for an unfinished episode. An advance whose completion fired (the end of
    /// the episode) still stops: `AudioManagerEpisodeSwitchTests.test_anAdvanceWhoseUpNextWasEmptiedWhileItWaited_stopsCleanly`.
    func test_EDGE_advanceWhoseUpNextEmptiedBeforeItStarted_keepsTheEpisodeLoaded_paused() async throws {
        let m = AudioManager()
        try await m.awaitQueueRestoration()
        m.currentItem = makeItem(id: "ep-1")
        m.appendToQueue([makeItem(id: "ep-2")])
        m.testableSetPlaybackState(position: 1800, duration: 3600)
        m.isPlaying = true
        var events: [AudioManager.EngineTransportEvent] = []
        m.onEngineTransportEvent = { events.append($0) }

        let transition = m.skipToNext(intent: .byPosition)
        m.clearQueue()
        XCTAssertNotNil(transition, "precondition: the skip started a transition toward ep-2")
        await transition?.value

        XCTAssertEqual(m.currentItem?.id, "ep-1", "the transition found Up Next emptied: the episode stays loaded")
        XCTAssertFalse(m.wantsPlaybackForTest, "paused, not meant to play")
        XCTAssertFalse(m.testableIsAdvancingQueue, "the advance latch is down")
        XCTAssertEqual(events, [.nextFoundNothingBelow], "the owner is told the pause, so it keeps the pause hold")
    }

    // MARK: - The other half: the outgoing episode keeps its place

    /// The episode being left is handed over **while its live position is still current**,
    /// which is the only moment it exists — `playEpisode` replaces `currentItem` next.
    func test_itemWillChange_firesWithTheOutgoingEpisode() async throws {
        let manager = AudioManager()
        try await manager.awaitQueueRestoration()
        manager.currentItem = makeItem(id: "ep-1")
        manager.appendToQueue([makeItem(id: "ep-2")])
        manager.isPlaying = true
        var outgoing: [String] = []
        manager.onItemWillChange = { outgoing.append($0.id) }

        manager.skipToNext(intent: .byPosition)

        _ = await pollUntil { manager.currentItem?.id == "ep-2" }
        XCTAssertEqual(outgoing, ["ep-1"],
                       "nothing else can name the episode being left once currentItem has moved")
    }

    func test_itemWillChange_doesNotFire_whenThereIsNothingToLeave() async throws {
        let manager = AudioManager()
        try await manager.awaitQueueRestoration()
        var outgoing: [String] = []
        manager.onItemWillChange = { outgoing.append($0.id) }

        await manager.playEpisode(makeItem(id: "ep-1"))

        XCTAssertEqual(outgoing, [], "a first play leaves nothing behind")
    }

    /// The regression this whole second half exists to prevent.
    ///
    /// `positionSeconds: 60` is where the episode was resumed; `currentPosition` 1200 is
    /// where the user actually skipped from. The value handed to the "clear nowPlaying"
    /// push has to be the second one — a fresh-timestamped 60 is a rewind, and the server
    /// merges it as one.
    func test_manualSkip_previousItemCarriesTheLivePosition_notTheResumeOne() async throws {
        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        let playerManager = PlayerManager(audioManager: audioManager)
        audioManager.currentItem = makeItem(id: "ep-1", positionSeconds: 60)
        audioManager.appendToQueue([makeItem(id: "ep-2")])
        audioManager.testableSetPlaybackState(position: 1200, duration: 3600)
        audioManager.isPlaying = true

        playerManager.skipToNext()

        _ = await pollUntil { audioManager.currentItem?.id == "ep-2" }
        XCTAssertEqual(playerManager.previousItemForSync?.id, "ep-1")
        XCTAssertEqual(
            playerManager.previousItemForSync?.positionSeconds, 1200,
            "the episode you skipped away from was reported at the position it was resumed "
            + "at, with a fresh event time — the server merges that as a rewind"
        )
    }

    /// Same requirement on the completing path: auto-advance and skip-outro also clear the
    /// outgoing episode's nowPlaying, and a stale position there is the same bug.
    func test_completingSkip_previousItemAlsoCarriesTheLivePosition() async throws {
        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        let playerManager = PlayerManager(audioManager: audioManager)
        audioManager.currentItem = makeItem(id: "ep-1", positionSeconds: 60)
        audioManager.appendToQueue([makeItem(id: "ep-2")])
        audioManager.testableSetPlaybackState(position: 3595, duration: 3600)
        audioManager.isPlaying = true

        audioManager.skipToNext()

        _ = await pollUntil { audioManager.currentItem?.id == "ep-2" }
        XCTAssertEqual(playerManager.previousItemForSync?.positionSeconds, 3595)
    }

    // MARK: - What Next counts as heard

    /// "30 s heard" is media seconds of normal forward playback, not the saved
    /// position. An engine tick counts its step only when it moves forward by no more than the clock could have played since
    /// the last tick, plus a second (`elapsed × speed + 1 s`, the web's rule). So 2x counts double, and a seek, a skip back and
    /// a tick with the engine stopped add nothing.
    func test_heardSinceStart_countsOnlyNormalForwardPlayback_speedScaled_table() throws {
        typealias Step = (advance: TimeInterval, tick: TimeInterval, running: Bool)
        let rows: [(name: String, rate: Float, steps: [Step], expected: TimeInterval)] = [
            ("1x", 1.0, [(0, 100, true), (10, 110, true), (10, 120, true), (10.5, 130.5, true)], 30.5),
            ("2x: 15 s of wall time is 30 s heard", 2.0, [(0, 0, true), (5, 10, true), (5, 20, true), (5, 30, true)], 30),
            ("a forward seek adds nothing", 1.0, [(0, 100, true), (0.5, 700, true), (0.5, 700.5, true)], 0.5),
            ("a skip back adds nothing", 1.0, [(0, 100, true), (0.5, 85, true), (0.5, 85.5, true)], 0.5),
            ("an engine-stopped tick breaks the step", 1.0,
             [(0, 100, true), (60, 160, false), (0.5, 160.5, true), (0.5, 161, true)], 0.5),
            ("EDGE: a step over elapsed × speed + 1 s adds nothing", 1.0, [(0, 100, true), (1, 102.01, true)], 0),
        ]
        for row in rows {
            let suiteName = "SkipCompletesByPosition-heard-\(UUID().uuidString)"
            let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { suite.removePersistentDomain(forName: suiteName) }
            let clock = HeardClock()
            let m = AudioManager(now: { clock.now }, queueDefaults: suite)
            m.currentItem = makeItem(id: "ep-1")
            m.setPlaybackRate(row.rate)

            for step in row.steps {
                clock.advance(by: step.advance)
                m.testableObservePlayerClock(step.tick, engineIsRunning: step.running)
            }

            XCTAssertEqual(m.heardSinceStart, row.expected, accuracy: 0.001, row.name)
        }
    }

    // MARK: - Next keeps an unfinished episode in Up Next

    /// No real audio session for the loads below: activating the shared one would outlive the test.
    private struct NoAudioSession: AudioSessionActivating { func activate() async {} }

    /// A manager over a suite of its own: A current (not loaded), and Up Next as local files, so every Next loads for real.
    /// `ep(_:)` builds any further row the same way.
    private struct NextRig {
        let manager: AudioManager
        let defaults: UserDefaults
        let queueFile: URL
        let ep: (String) -> QueueItem
    }

    private func makeNextRig(upNext: [String] = ["B1", "B2", "B3"]) async throws -> NextRig {
        let suiteName = "SkipCompletesByPosition-next-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let media = try PlayableAudioFixture(seconds: 120, sampleRate: 8_000)
        let queueFile = FileManager.default.temporaryDirectory.appendingPathComponent("NextRig-\(UUID()).json")
        let m = AudioManager(sessionActivator: NoAudioSession(), queueDefaults: defaults,
                             queueSnapshotStore: QueueSnapshotStore(fileURL: queueFile))
        try await m.awaitQueueRestoration()
        nextRigCleanups.append {
            m.stop()
            media.cleanUp()
            defaults.removePersistentDomain(forName: suiteName)
        }
        let ep: (String) -> QueueItem = { [unowned self] id in
            var item = self.makeItem(id: id)
            item.localFileUrl = media.url
            return item
        }
        m.currentItem = ep("A")
        m.appendToQueue(upNext.map(ep))
        return NextRig(manager: m, defaults: defaults, queueFile: queueFile, ep: ep)
    }

    /// One Next, awaited through the real load, from the current episode at 30 s of 60:00 (below every bar, the fixture's own
    /// 120 s included: re-pinned each time, as the load's duration KVO moves it) after `heard` seconds were heard of it.
    private func next(_ m: AudioManager, heard: TimeInterval = 45, intent: AudioManager.AdvanceIntent = .byPosition) async {
        m.testableSetPlaybackState(position: 30, duration: 3600)
        m.setHeardSinceStartForTest(heard)
        await m.skipToNext(autoPlay: false, intent: intent)?.value
    }

    /// The vector rig after two Nexts: B2 plays, Up Next [B1, A, B3], and A and B1 are marked as left.
    private func rigAfterTwoNexts() async throws -> NextRig {
        let rig = try await makeNextRig()
        await next(rig.manager)
        await next(rig.manager)
        XCTAssertEqual(rig.manager.currentItem?.id, "B2", "precondition: two Nexts")
        XCTAssertEqual(rig.manager.queue.map(\.id), ["B1", "A", "B3"], "precondition: two Nexts")
        return rig
    }

    /// Next keeps moving down. An unfinished episode heard for 30 s or
    /// more goes back to the top of Up Next, marked as left by Next, and waits there; Next plays the first row that is not
    /// marked. With only left rows below, Next pauses the episode in place and never plays the left block.
    func test_Scenario_nextKeepsMovingDown_leftEpisodesWaitAtTheTop() async throws {
        let rig = try await makeNextRig()
        let m = rig.manager
        let steps: [(plays: String, upNext: [String], marks: Set<String>)] = [
            ("B1", ["A", "B2", "B3"], ["A"]),
            ("B2", ["B1", "A", "B3"], ["A", "B1"]),
            ("B3", ["B2", "B1", "A"], ["A", "B1", "B2"]),
        ]
        for (index, step) in steps.enumerated() {
            await next(m)
            XCTAssertEqual(m.currentItem?.id, step.plays, "Next \(index + 1)")
            XCTAssertEqual(m.queue.map(\.id), step.upNext, "Next \(index + 1): the episode left waits at the top")
            XCTAssertEqual(m.leftByNext, step.marks, "Next \(index + 1): the episodes Next left")
        }

        m.testableSetPlaybackState(position: 30, duration: 3600)
        m.setWantsPlaybackForTest(true)
        XCTAssertNil(m.skipToNext(intent: .byPosition), "nothing below the left block: no advance starts")
        XCTAssertEqual(m.currentItem?.id, "B3", "B3 stays loaded")
        XCTAssertFalse(m.wantsPlaybackForTest, "paused in place")
        XCTAssertEqual(m.queue.map(\.id), ["B2", "B1", "A"], "Next never plays the left block")
    }

    /// The end of an episode passes the left block too: natural auto-advance plays the first row that is not marked, and the
    /// episode that finished is completed, never left.
    func test_Scenario_aNaturalEnd_passesTheLeftBlock() async throws {
        let rig = try await makeNextRig()
        let m = rig.manager
        await next(m)
        await next(m)
        XCTAssertEqual(m.queue.map(\.id), ["B1", "A", "B3"], "precondition: B2 plays below the left block")

        // B2 is playing when it ends: the end-of-item advance belongs to that intent.
        m.setWantsPlaybackForTest(true)
        m.testableSetPlaybackState(position: 3599, duration: 3600)
        await m.testableDeliverEndOfItem()?.value

        XCTAssertEqual(m.currentItem?.id, "B3", "the end of B2 plays the first row below the left block")
        XCTAssertEqual(m.queue.map(\.id), ["B1", "A"], "B2 finished: it is completed, not left")
    }

    /// Only an episode heard for 30 s or more since it started is left, and
    /// only one that is not finished: past the bar, mark-played, Skip Outro and an episode already played are completions, and
    /// are dropped as before. Under 30 s it is dropped as before too.
    func test_next_returnsTheEpisodeOnlyWhenHeardThirtySecondsAndUnfinished_table() async throws {
        let rows: [(name: String, heard: TimeInterval, position: TimeInterval, intent: AudioManager.AdvanceIntent, played: Bool,
                    upNext: [String], marks: Set<String>)] = [
            ("29.5 s heard: dropped as before", 29.5, 30, .byPosition, false, ["B2"], []),
            ("exactly 30 s heard: left at the top", 30, 30, .byPosition, false, ["A", "B2"], ["A"]),
            ("past the bar: a finish, never left", 45, 3510, .byPosition, false, ["B2"], []),
            ("mark-played: a finish, never left", 45, 30, .finished, false, ["B2"], []),
            ("Skip Outro: a finish, never left", 45, 30, .skippedOutro, false, ["B2"], []),
            ("already played: never left", 45, 30, .byPosition, true, ["B2"], []),
        ]
        for row in rows {
            let rig = try await makeNextRig(upNext: ["B1", "B2"])
            let m = rig.manager
            var a = rig.ep("A")
            a.isPlayed = row.played
            m.currentItem = a
            m.testableSetPlaybackState(position: row.position, duration: 3600)
            m.setHeardSinceStartForTest(row.heard)

            await m.skipToNext(autoPlay: false, intent: row.intent)?.value

            XCTAssertEqual(m.currentItem?.id, "B1", row.name)
            XCTAssertEqual(m.queue.map(\.id), row.upNext, row.name)
            XCTAssertEqual(m.leftByNext, row.marks, row.name)
        }
    }

    /// A mark goes with its row, and two acts clear them all: a stop, and a play of an episode
    /// that is not in Up Next. A tap of a left row plays it and clears only its mark; Move to Top or Play Next on a left row
    /// means play it next, so its mark goes; a pull that drops a row drops its mark, and one that reorders keeps them. A
    /// relaunch keeps them. `episodeNextWillPlay` is what Next plays from there.
    func test_leftMarks_followTheirEpisode_andClearOnAStopOrAPlayFromOutsideUpNext_table() async throws {
        let rows: [(name: String, act: @MainActor (NextRig) async throws -> AudioManager, marks: Set<String>, nextWillPlay: String?)] = [
            ("a stop clears every mark: with nothing current, Next starts from the top",
             { rig in rig.manager.stop(); return rig.manager }, [], "B1"),
            ("a play from outside Up Next clears every mark",
             { rig in await rig.manager.playEpisode(rig.ep("L"), autoPlay: false); return rig.manager }, [], "B1"),
            ("tapping a left episode plays it and clears only its mark",
             { rig in
                 let a = rig.manager.queue.first { $0.id == "A" } ?? rig.ep("A")
                 await rig.manager.playEpisode(a, preserveCurrent: true, autoPlay: false)
                 return rig.manager
             }, ["B1"], "B2"),
            ("Move to Top / Play Next on a left episode clears its mark",
             { rig in rig.manager.moveToTop(rig.ep("A")); return rig.manager }, ["B1"], "A"),
            ("a pull that drops a left episode drops its mark",
             { rig in rig.manager.replaceQueue([rig.ep("B1"), rig.ep("B3")]); return rig.manager }, ["B1"], "B3"),
            ("a pull that reorders keeps the marks",
             { rig in rig.manager.replaceQueue([rig.ep("B3"), rig.ep("A"), rig.ep("B1")]); return rig.manager }, ["A", "B1"], "B3"),
            ("a relaunch keeps the marks",
             { rig in
                 _ = try await rig.manager.flushQueuePersistence()
                 let relaunched = AudioManager(sessionActivator: NoAudioSession(), queueDefaults: rig.defaults,
                                               queueSnapshotStore: QueueSnapshotStore(fileURL: rig.queueFile))
                 try await relaunched.restoreQueue()
                 return relaunched
             }, ["A", "B1"], "B3"),
        ]
        for row in rows {
            let rig = try await rigAfterTwoNexts()

            let m = try await row.act(rig)

            XCTAssertEqual(m.leftByNext, row.marks, row.name)
            XCTAssertEqual(m.episodeNextWillPlay?.id, row.nextWillPlay, row.name)
        }
    }
}

/// The playback clock an `AudioManager` reads (`now`), moved by hand.
private final class HeardClock {
    private(set) var now = Date(timeIntervalSince1970: 1_785_000_000)
    func advance(by seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

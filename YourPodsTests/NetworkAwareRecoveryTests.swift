import XCTest
@testable import YourPods

/// Tests for network-aware stream recovery improvements in AudioManager.
/// Verifies escalating backoff schedule, network-gated retries,
/// and auto-retry on connectivity restoration.
@MainActor
final class NetworkAwareRecoveryTests: XCTestCase {
    
    // MARK: - Escalating Backoff Schedule
    
    func test_backoffSchedule_isEscalating_5_10_15_20_30() {
        let schedule = AudioManager.recoveryBackoffSchedule
        XCTAssertEqual(schedule, [5, 10, 15, 20, 30],
                       "Backoff should escalate: 5, 10, 15, 20, 30 seconds")
    }
    
    func test_backoffSchedule_hasCorrectCount() {
        XCTAssertEqual(AudioManager.recoveryBackoffSchedule.count, 5,
                       "Schedule should have exactly 5 entries matching maxRecoveryAttempts")
    }
    
    // MARK: - Network Monitor Wiring
    
    func test_networkMonitor_canBeSet() {
        let manager = AudioManager()
        let mock = MockNetworkMonitor(isConnected: true)
        manager.networkMonitor = mock
        XCTAssertNotNil(manager.networkMonitor, "networkMonitor should be settable")
    }
    
    // MARK: - Auto-Retry on Connectivity Restoration
    
    /// subscribeToConnectivityRestoration() should wire the callback.
    func test_subscribeToConnectivityRestoration_wiresCallback() {
        let manager = AudioManager()
        let mock = MockNetworkMonitor(isConnected: false)
        manager.networkMonitor = mock
        manager.subscribeToConnectivityRestoration()
        
        XCTAssertNotNil(mock.onConnectivityRestored,
                        "subscribeToConnectivityRestoration() should set onConnectivityRestored")
    }
    
    /// When connectivity is restored and there's a pending error,
    /// the callback should clear the error and trigger recovery.
    func test_autoRetryOnConnectivityRestore_clearsError() {
        let manager = AudioManager()
        let mock = MockNetworkMonitor(isConnected: false)
        manager.networkMonitor = mock
        manager.subscribeToConnectivityRestoration()
        
        // Set up pending error state with a current item
        let item = QueueItem(
            id: "test-ep", title: "Test Episode", podcastTitle: "Test Pod",
            audioUrl: "https://example.com/episode.mp3", artworkUrl: nil,
            durationSeconds: 300, positionSeconds: 60,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        manager.currentItem = item
        // Any non-nil message would do — the assertion below is that it becomes
        // nil — but the real terminal-failure copy says which state is seeded.
        manager.errorMessage = PlaybackErrorCopy.playbackFailed
        
        // Simulate connectivity restoration
        mock.isConnected = true
        mock.onConnectivityRestored?()
        
        // The callback should have cleared the error immediately
        // (attemptStreamRecovery will run asynchronously for actual playback)
        XCTAssertNil(manager.errorMessage,
                     "Error should be cleared when connectivity returns and auto-retry triggers")
    }
    
    /// When connectivity is restored but there's NO pending error,
    /// nothing should happen (no unnecessary retries).
    func test_noAutoRetry_whenNoErrorPending() {
        let manager = AudioManager()
        let mock = MockNetworkMonitor(isConnected: true)
        manager.networkMonitor = mock
        manager.subscribeToConnectivityRestoration()
        
        // No error — player is fine
        manager.errorMessage = nil
        
        // Simulate connectivity restoration
        mock.onConnectivityRestored?()
        
        // Should remain nil — no unnecessary action
        XCTAssertNil(manager.errorMessage,
                     "Should not create an error when there's no pending issue")
    }
    
    /// When connectivity is restored but there's no currentItem,
    /// nothing should happen even if errorMessage is set.
    func test_noAutoRetry_whenNoCurrentItem() {
        let manager = AudioManager()
        let mock = MockNetworkMonitor(isConnected: false)
        manager.networkMonitor = mock
        manager.subscribeToConnectivityRestoration()
        
        manager.errorMessage = "Some error"
        manager.currentItem = nil
        
        mock.onConnectivityRestored?()
        
        // Error should persist since no item to retry
        XCTAssertEqual(manager.errorMessage, "Some error",
                       "Error should persist when there's no current item to retry")
    }
    
    // MARK: - Preferred Forward Buffer Duration
    
    func test_preferredForwardBufferDuration_constant() {
        let schedule = AudioManager.recoveryBackoffSchedule
        XCTAssertEqual(schedule.first, 5,
                       "First retry should be 5s for fast initial recovery")
    }

    // MARK: - The retry must be cancellable and staleness-checked

    /// The scheduled retry carries failure-time state (`item`, `position`) and
    /// waits out a backoff. The user owns that window: they can start another
    /// episode, pause, or stop. Each of those supersedes the retry, and none of
    /// them may be overridden by it.
    ///
    /// `act` runs *during* the backoff — the gate holds the retry parked until
    /// the test opens it, so there is no real sleep and no timing guess.
    ///
    /// The load-bearing assertion is `expectedLoads`, counted through
    /// `onItemChanged` (which `playEpisode` fires once, at its end). `isPlaying`
    /// alone cannot carry this test: for the pause and stop rows it is already
    /// `false` for other reasons, so it would pass whether or not the retry was
    /// stopped. Counting the loads asks the question directly — did the stale
    /// retry reload anything at all?
    func test_pendingRetryIsSuperseded_byUserActionDuringBackoff() async throws {
        let cases: [(name: String,
                     act: @MainActor (AudioManager, QueueItem) async -> Void,
                     expectedItemId: String?,
                     expectedLoads: Int)] = [
            // One load — episode B's own, and not a second from the stale retry.
            ("user starts another episode",
             { manager, other in await manager.playEpisode(other) },
             "episode-B", 1),
            ("user pauses",
             { manager, _ in manager.pause() },
             "episode-A", 0),
            ("user stops",
             { manager, _ in manager.stop() },
             nil, 0),
        ]

        for c in cases {
            let harness = try RecoveryHarness()
            defer { harness.cleanUp() }
            let manager = harness.manager

            var loads = 0
            manager.onItemChanged = { _ in loads += 1 }

            manager.currentItem = harness.episodeA
            manager.currentPosition = 120
            manager.setWantsPlaybackForTest(true)

            manager.testableAttemptStreamRecovery()
            let parked = await pollUntil { harness.gate.entries == 1 }
            XCTAssertTrue(parked, "[\(c.name)] recovery should be parked in its backoff")
            let retry = manager.pendingRecoveryTaskForTest
            XCTAssertNotNil(retry, "[\(c.name)] the retry must be held so it can be cancelled")

            await c.act(manager, harness.episodeB)
            harness.gate.open()
            await retry?.value

            XCTAssertEqual(manager.currentItem?.id, c.expectedItemId,
                           "[\(c.name)] a stale retry must not take over currentItem")
            XCTAssertEqual(loads, c.expectedLoads,
                           "[\(c.name)] a stale retry must not reload the failed episode")
        }
    }

    /// The counterpart that keeps the guard honest: a retry nothing supersedes
    /// must actually retry.
    ///
    /// The retry's own body calls `playEpisode`, which cancels pending
    /// recoveries — so it can cancel the task it is running inside. Outcome
    /// assertions cannot see that today (nothing `playEpisode` awaits after the
    /// cancel is cancellation-aware, so playback still starts), which is exactly
    /// why this reads `Task.isCancelled` from inside the retry instead: it fails
    /// on the self-cancellation itself rather than on a downstream symptom that
    /// does not yet exist.
    func test_retryResumesPlayback_whenNothingSupersedesIt() async throws {
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager

        // `onItemChanged` fires synchronously at the end of `playEpisode`, i.e.
        // still inside the retry Task — so `Task.isCancelled` here is the retry's
        // own cancellation state.
        var cancelledInsideRetry: Bool?
        manager.onItemChanged = { _ in cancelledInsideRetry = Task.isCancelled }

        manager.currentItem = harness.episodeA
        manager.currentPosition = 120
        manager.setWantsPlaybackForTest(true)

        manager.testableAttemptStreamRecovery()
        let parked = await pollUntil { harness.gate.entries == 1 }
        XCTAssertTrue(parked, "recovery should be parked in its backoff")
        let retry = manager.pendingRecoveryTaskForTest

        harness.gate.open()
        await retry?.value

        XCTAssertEqual(manager.currentItem?.id, "episode-A",
                       "an unimpeded retry must reload the failed episode")
        XCTAssertTrue(manager.isPlaying,
                      "an unimpeded retry must actually resume playback")
        XCTAssertEqual(manager.currentPosition, 120, accuracy: 1.0,
                       "the retry must resume at the failure position")
        XCTAssertFalse(manager.isRecoveringForTest,
                       "a completed retry must clear the recovery flag, or the "
                       + "!isRecovering gate blocks every later recovery")
        XCTAssertEqual(cancelledInsideRetry, false,
                       "the retry must release its handle before calling playEpisode — "
                       + "otherwise playEpisode cancels the task it is running inside")
    }

    /// Whether the retry resumes audio must follow playback *intent*, read when
    /// the retry fires — not `isPlaying`, and not a value captured at failure
    /// time.
    ///
    /// The second row is the one that discriminates: the stream failed on an
    /// episode that was loaded paused (the cross-device handoff), and the user
    /// pressed Play while the retry was still waiting. A value captured at
    /// schedule time would reload the episode paused and silently undo that.
    ///
    /// `setWantsPlaybackForTest` stands in for `play()`'s effect on the intent
    /// flag; calling `play()` directly here would take its cold-start bootstrap
    /// branch and start a competing `playEpisode`, cancelling the very retry
    /// under test.
    func test_retryFollowsPlaybackIntent_asOfWhenItFires() async throws {
        let cases: [(name: String,
                     intentDuringBackoff: Bool?,
                     expectedResumes: Bool)] = [
            ("still paused when the retry fires", nil, false),
            ("user pressed Play during the wait", true, true),
        ]

        for c in cases {
            let harness = try RecoveryHarness()
            defer { harness.cleanUp() }
            let manager = harness.manager

            manager.currentItem = harness.episodeA
            manager.currentPosition = 120
            manager.setWantsPlaybackForTest(false)   // loaded paused; the stream failed anyway

            manager.testableAttemptStreamRecovery()
            let parked = await pollUntil { harness.gate.entries == 1 }
            XCTAssertTrue(parked, "[\(c.name)] recovery should be parked in its backoff")
            let retry = manager.pendingRecoveryTaskForTest

            if let intent = c.intentDuringBackoff { manager.setWantsPlaybackForTest(intent) }
            harness.gate.open()
            await retry?.value

            XCTAssertEqual(manager.currentItem?.id, "episode-A",
                           "[\(c.name)] the retry should still reload the episode either way")
            // `wantsPlayback` can only be true here if the retry asked for
            // playback: `playEpisode` assigns it from its own `autoPlay`.
            XCTAssertEqual(manager.wantsPlaybackForTest, c.expectedResumes,
                           "[\(c.name)] the retry must resume audio only when the user wants it")
            XCTAssertEqual(manager.isPlaying, c.expectedResumes,
                           "[\(c.name)] and that must reach the engine")
        }
    }

    /// EDGE: a retry cancelled and immediately replaced by a fresh one for the
    /// SAME episode is the one shape where `!Task.isCancelled` is the only thing
    /// standing between the old retry and playback — `isRecovering` has been set
    /// back to `true` by the replacement, and `currentItem` never changed, so
    /// both other conjuncts are satisfied. This is the connectivity-restoration
    /// double-park: `subscribeToConnectivityRestoration` clears `isRecovering`
    /// and calls `attemptStreamRecovery` straight back while a retry is parked.
    ///
    /// Driven through the **local-download** path on purpose: the network path
    /// has a second `Task.isCancelled` check after URL invalidation, which would
    /// mask the loss of the first one.
    ///
    /// The discriminator is the *position*, not a count of loads. Counting does
    /// not work here: each retry captures the position at its own schedule time,
    /// and whichever one reaches `playEpisode` first clears `isRecovering` and so
    /// suppresses the other — the count is 1 either way, and only the restored
    /// position says which of the two it was.
    func test_supersededRetryDoesNotAlsoFire_whenReplacedForTheSameEpisode() async throws {
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager

        let localA = harness.localFileA
        manager.rehydrateLocalFileUrls { item in item.id == "episode-A" ? localA : nil }

        var undownloadedA = harness.episodeA
        undownloadedA.localFileUrl = nil
        manager.currentItem = undownloadedA
        manager.setWantsPlaybackForTest(true)

        // Retry 1 — takes the local fast path (no second cancellation check),
        // and captures position 120.
        manager.currentPosition = 120
        manager.testableAttemptStreamRecovery()
        let firstParked = await pollUntil { harness.gate.entries == 1 }
        XCTAssertTrue(firstParked, "the first retry should be parked")
        let firstRetry = manager.pendingRecoveryTaskForTest

        // Retry 2 — supersedes it for the very same episode, leaving
        // `isRecovering == true` and `currentItem` untouched, and captures 300.
        manager.currentPosition = 300
        manager.testableAttemptStreamRecovery()
        let secondParked = await pollUntil { harness.gate.entries == 2 }
        XCTAssertTrue(secondParked, "the replacement retry should be parked too")
        let secondRetry = manager.pendingRecoveryTaskForTest
        XCTAssertNotEqual(firstRetry, secondRetry, "the replacement must be a different Task")

        harness.gate.open()
        await firstRetry?.value
        await secondRetry?.value

        XCTAssertEqual(manager.currentItem?.id, "episode-A")
        XCTAssertEqual(manager.currentPosition, 300, accuracy: 1.0,
                       "the live retry's position must win — a cancelled retry that still "
                       + "sees isRecovering and a matching currentItem must stop at "
                       + "Task.isCancelled, not resume from its own stale position")
    }

    /// The local-download fast path spawns its own retry. It has no backoff, so
    /// its staleness window is small — but it is the same unconditional
    /// `playEpisode` call, so it gets the same guard.
    func test_localDownloadRetryIsAlsoSuperseded_byUserAction() async throws {
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager

        // Register the resolver BEFORE currentItem exists: rehydrateLocalFileUrls
        // back-fills currentItem.localFileUrl, which would push recovery off the
        // local fast path and onto the network one.
        let localA = harness.localFileA
        manager.rehydrateLocalFileUrls { item in item.id == "episode-A" ? localA : nil }

        var undownloadedA = harness.episodeA
        undownloadedA.localFileUrl = nil
        manager.currentItem = undownloadedA
        manager.currentPosition = 120
        manager.setWantsPlaybackForTest(true)

        manager.testableAttemptStreamRecovery()
        let parked = await pollUntil { harness.gate.entries == 1 }
        XCTAssertTrue(parked, "the local fast path must route through the same retry body")
        let retry = manager.pendingRecoveryTaskForTest

        manager.stop()
        harness.gate.open()
        await retry?.value

        XCTAssertNil(manager.currentItem,
                     "a stopped engine must not be resurrected by the local-download retry")
        XCTAssertFalse(manager.isPlaying)
    }

    // MARK: - Intent-sensitive gates, and terminal failure

    /// A stalling stream drives `isPlaying` false through the rate observer
    /// before any of these handlers can run, so a gate that reads `isPlaying`
    /// silently stops firing exactly when a retry is parked. Both implicit-pause
    /// handlers must therefore read playback *intent*.
    ///
    /// The consequence if they don't: the route/interruption handler never calls
    /// `pause()`, nothing cancels the retry, and it resumes the episode — on the
    /// built-in speaker after headphones are pulled, or over a phone call.
    func test_implicitPauseDuringBackoff_cancelsTheRetry_evenWhenTheRateMirrorReadsStopped() async throws {
        let cases: [(name: String, trigger: @MainActor (AudioManager) -> Void)] = [
            ("headphones pulled", { $0.testableHandleRouteChange(reason: .oldDeviceUnavailable) }),
            ("phone call begins", { $0.testableHandleInterruption(began: true) }),
        ]

        for c in cases {
            let harness = try RecoveryHarness()
            defer { harness.cleanUp() }
            let manager = harness.manager

            var loads = 0
            manager.onItemChanged = { _ in loads += 1 }

            manager.currentItem = harness.episodeA
            manager.currentPosition = 120
            manager.setWantsPlaybackForTest(true)   // the user is listening
            manager.isPlaying = false               // …but the stream has stalled

            manager.testableAttemptStreamRecovery()
            let parked = await pollUntil { harness.gate.entries == 1 }
            XCTAssertTrue(parked, "[\(c.name)] recovery should be parked in its backoff")
            let retry = manager.pendingRecoveryTaskForTest

            c.trigger(manager)
            harness.gate.open()
            await retry?.value

            XCTAssertEqual(loads, 0,
                           "[\(c.name)] the retry must not resume an episode the user can no "
                           + "longer hear — the output route or the call took precedence")
            XCTAssertFalse(manager.wantsPlaybackForTest,
                           "[\(c.name)] an implicit pause must clear playback intent")
        }
    }

    /// The other half of the same wiring: an interruption arriving while the
    /// stream is stalled must **record that the user was listening**. Reading the
    /// rate mirror instead recorded "wasn't listening", so the call permanently
    /// ended playback.
    ///
    /// **What this does not prove:** that audio actually resumes. `willResume`
    /// only reports the recorded state, and the resulting `play()` runs against a
    /// dead `AVPlayerItem` in production — the same limit for which the matching
    /// release-note claim was withdrawn. The reachable, meaningful assertions are
    /// the recorded flag and the restored intent, so those are what it asserts.
    ///
    /// The parked retry is deliberately **not** expected to survive: the
    /// interruption's `pause()` cancels it, which is the point — a retry must not
    /// resume audio over a call. That is asserted rather than left implied.
    func test_interruptionDuringBackoff_recordsThatTheUserWasListening() async throws {
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager

        var loads = 0
        manager.onItemChanged = { _ in loads += 1 }

        manager.currentItem = harness.episodeA
        manager.setWantsPlaybackForTest(true)
        manager.isPlaying = false   // stalled stream, rate observer has zeroed it

        manager.testableAttemptStreamRecovery()
        let parked = await pollUntil { harness.gate.entries == 1 }
        XCTAssertTrue(parked, "recovery should be parked in its backoff")
        let retry = manager.pendingRecoveryTaskForTest

        manager.testableHandleInterruption(began: true)
        XCTAssertNil(manager.pendingRecoveryTaskForTest,
                     "the interruption's pause must cancel the parked retry, or it "
                     + "resumes audio over the call")

        // Release the parked retry and let it settle: leaving its continuation
        // suspended strands the Task for the life of the process.
        harness.gate.open()
        await retry?.value
        XCTAssertEqual(loads, 0, "the cancelled retry must not have loaded anything")

        let willResume = manager.testableHandleInterruption(began: false, shouldResume: true)

        XCTAssertTrue(willResume,
                      "an interruption during a stalled stream must record that the user "
                      + "was listening, or the call permanently ends playback")
        XCTAssertTrue(manager.wantsPlaybackForTest,
                      "and intent must be restored, so a later retry resumes rather than "
                      + "reloading paused")

        // `play()` above takes its cold-start bootstrap branch and spawns a Task
        // that ends in persistQueue(). Let it finish inside the test, or it writes
        // to UserDefaults after cleanUp() has restored them.
        let settled = await pollUntil { loads == 1 }
        XCTAssertTrue(settled, "the bootstrap load should complete before teardown")
    }

    /// Terminal failure: once recovery is exhausted the user has been told
    /// playback failed, so nothing may start audio again on its own. Intent must
    /// be cleared, or `subscribeToConnectivityRestoration` re-enters recovery and
    /// the retry resumes from a still-true intent.
    func test_exhaustedRecovery_clearsIntent_soConnectivityReturnDoesNotSelfStart() async throws {
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager

        let monitor = MockNetworkMonitor(isConnected: true)
        manager.networkMonitor = monitor
        manager.subscribeToConnectivityRestoration()

        manager.currentItem = harness.episodeA
        manager.currentPosition = 120
        manager.setWantsPlaybackForTest(true)

        // Drive the real counter through the real path rather than seeding it:
        // each accepted failure schedules a retry and increments the count.
        let error = NSError(domain: "test", code: -1)
        for _ in 0..<5 {
            manager.setRecoveringForTest(false)   // stand in for the retry concluding
            manager.testableHandlePlaybackError(error)
        }
        // The next failure finds the attempts exhausted — the terminal route.
        manager.setRecoveringForTest(false)
        manager.testableHandlePlaybackError(error)

        XCTAssertEqual(manager.errorMessage, PlaybackErrorCopy.playbackFailed,
                       "the user should have been told playback failed")
        XCTAssertFalse(manager.wantsPlaybackForTest,
                       "a terminal failure must clear playback intent, or connectivity "
                       + "restoration silently self-starts audio")
        XCTAssertNil(manager.pendingRecoveryTaskForTest,
                     "a terminal failure must not leave a retry parked")

        // …and drive the consequence the name promises, rather than inferring it
        // from the cleared flag: connectivity returns, recovery re-enters, and the
        // episode must come back PAUSED and ready — not playing.
        //
        // Open the gate first to drain the retries the loop above parked. They
        // were all cancelled by their successors, so none of them can load — and
        // with the gate open the connectivity retry runs without parking, which
        // makes the sequencing deterministic instead of a race to observe one
        // particular gate count.
        harness.gate.open()
        let drained = await pollUntil { harness.gate.entries == 5 }
        XCTAssertTrue(drained, "the five superseded retries should have run and bailed")

        var loads = 0
        manager.onItemChanged = { _ in loads += 1 }
        monitor.isConnected = true
        monitor.onConnectivityRestored?()

        let retry = manager.pendingRecoveryTaskForTest
        XCTAssertNotNil(retry, "connectivity restoration should re-enter recovery")
        await retry?.value

        XCTAssertEqual(loads, 1, "the episode should be reloaded")
        XCTAssertFalse(manager.isPlaying,
                       "…but paused: audio must not self-start after a failure the user "
                       + "was explicitly told about")
        XCTAssertFalse(manager.wantsPlaybackForTest)
    }

    /// The regression guard for the above. A duplicate failure event for a
    /// failure whose retry is still parked (`isRecovering == true`) must
    /// leave that retry, and the user's playback intent, alone.
    /// `handlePlaybackError`'s duplicate branch is a log-and-return — it
    /// never touches `wantsPlayback`, never cancels the pending retry, and
    /// never calls `enterPlaybackFailedState()`, which this branch does not
    /// reach at all (that method's one production caller is
    /// `abandonPlaybackAfterExhaustedRecovery()`, the exhausted-attempts
    /// route, not this one).
    func test_duplicateFailureEventDuringBackoff_leavesTheLiveRetryAlone() async throws {
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager

        var loads = 0
        manager.onItemChanged = { _ in loads += 1 }

        manager.currentItem = harness.episodeA
        manager.currentPosition = 120
        manager.setWantsPlaybackForTest(true)

        manager.testableAttemptStreamRecovery()
        let parked = await pollUntil { harness.gate.entries == 1 }
        XCTAssertTrue(parked, "recovery should be parked in its backoff")
        let retry = manager.pendingRecoveryTaskForTest

        // A second event for the SAME failure, while the first retry waits.
        manager.testableHandlePlaybackError(NSError(domain: "test", code: -1))

        XCTAssertTrue(manager.wantsPlaybackForTest,
                      "a duplicate failure event must not clear intent — the retry it "
                      + "belongs to is still going to run")

        harness.gate.open()
        await retry?.value

        XCTAssertEqual(loads, 1, "the parked retry must still fire")
        XCTAssertEqual(manager.currentItem?.id, "episode-A")
    }

    // MARK: - One failure's two events must not flash terminal failure

    /// A single stream failure raises **both** the `FailedToPlayToEnd`
    /// notification and the item-status KVO, so `handlePlaybackError` runs twice
    /// for one failure. The second run arrives while attempt 1 is still parked in
    /// its backoff and trips the guard's else-branch — the branch that paints
    /// terminal failure. The user was told "Playback failed. Check your
    /// connection." and offered Retry after **zero** completed retries, for a
    /// stream the app was still about to retry on its own.
    ///
    /// Both events go through the real `handlePlaybackError`: the
    /// duplicate-vs-exhausted decision exists nowhere else.
    ///
    /// The sibling above covers what must *survive* this event (the retry, the
    /// intent); this one covers what must not *appear* because of it.
    func test_duplicateFailureEventDuringBackoff_doesNotPaintTerminalFailure() async throws {
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager

        // The attempt counter is private, but production reports it on every
        // failure through the telemetry hook — read it there rather than adding
        // a test-only accessor that only this test would use.
        var reportedAttempts: [Int] = []
        manager.onPlaybackError = { _, _, _, _, attempts in reportedAttempts.append(attempts) }

        manager.currentItem = harness.episodeA
        manager.currentPosition = 120
        manager.setWantsPlaybackForTest(true)

        let error = NSError(domain: "test", code: -1)

        // Event 1 — accepted: schedules attempt 1 and parks it in the backoff.
        manager.testableHandlePlaybackError(error)
        let parked = await pollUntil { harness.gate.entries == 1 }
        XCTAssertTrue(parked, "the first failure should park attempt 1 in its backoff")
        let retry = manager.pendingRecoveryTaskForTest

        // Event 2 — the same failure, arriving through the other channel.
        manager.testableHandlePlaybackError(error)

        XCTAssertNil(manager.errorMessage,
                     "a duplicate event for a retry that has not run yet must not tell the "
                     + "user playback failed")
        XCTAssertEqual(manager.nowPlayingStatusSubtitle, "Reconnecting… — Test Pod",
                       "CarPlay/lock screen should still read as a recovery in progress, "
                       + "not flash the terminal failure")
        XCTAssertEqual(reportedAttempts, [0, 1],
                       "the duplicate must not consume a retry — attempt 1 is the one still "
                       + "parked")

        // Drain the parked retry before teardown: it ends in persistQueue(), which
        // would otherwise write UserDefaults after cleanUp() has restored them.
        harness.gate.open()
        await retry?.value
        XCTAssertEqual(manager.currentItem?.id, "episode-A", "the parked retry still ran")
    }

    // MARK: - The retry cap, driven through the real loop

    /// The hard rule is "cap audio retries at 3, then stop the engine" (this app
    /// caps at 5). It was not being enforced: `playEpisode` unconditionally reset
    /// `recoveryAttempts = 0`, and **every scheduled retry re-enters
    /// `playEpisode`** — so the counter could never exceed 1, the
    /// `maxRecoveryAttempts` guard never tripped,
    /// `abandonPlaybackAfterExhaustedRecovery()` was unreachable, the escalating
    /// backoff stayed stuck on rung 0, and a permanently-dead CDN URL retried
    /// forever at 5s while holding the audio session.
    ///
    /// The one existing exhaustion test
    /// (`test_exhaustedRecovery_clearsIntent_soConnectivityReturnDoesNotSelfStart`)
    /// stands in for the retry with `setRecoveringForTest(false)` and never lets
    /// `playEpisode` run — which is exactly why a dead cap stayed green for so
    /// long. This one drives the real loop:
    /// `handlePlaybackError` → `attemptStreamRecovery` → `scheduleRecoveryRetry`
    /// → the real `playEpisode` → the next failure.
    ///
    /// The counter is read where production publishes it — the `onPlaybackError`
    /// telemetry hook, which reports it *before* the increment, so a healthy run
    /// reads 0,1,2,3,4 for the five accepted failures and 5 for the one that finds
    /// the cap reached.
    ///
    /// The fixture is a genuinely playable file so `playEpisode`'s local branch
    /// completes without the network and without raising failure events of its own
    /// — every reported attempt in the list is one this test injected.
    func test_recoveryAttemptsSurviveTheRetrysOwnPlayEpisode_andTheCapStops() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager

        // The delay is not what is under test; open the gate so each retry runs to
        // completion the moment it is scheduled.
        harness.gate.open()

        var item = QueueItem(
            id: "dead-cdn", title: "Dead CDN Episode", podcastTitle: "Test Pod",
            audioUrl: "https://unreachable.invalid/dead.mp3", artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        item.localFileUrl = fixture.url
        manager.currentItem = item

        var reportedAttempts: [Int] = []
        manager.onPlaybackError = { _, _, _, _, attempts in reportedAttempts.append(attempts) }

        let error = NSError(domain: "test", code: -1)

        for round in 1...AudioManager.maxRecoveryAttempts {
            manager.testableHandlePlaybackError(error)
            let retry = manager.pendingRecoveryTaskForTest
            XCTAssertNotNil(retry, "failure \(round) is under the cap, so it must schedule a retry")
            await retry?.value
            XCTAssertNil(manager.errorMessage,
                         "failure \(round) is under the cap — the user must not be told "
                         + "playback failed while retries remain")
        }

        // The next failure finds the attempts exhausted: terminal.
        manager.testableHandlePlaybackError(error)

        XCTAssertEqual(reportedAttempts, [0, 1, 2, 3, 4, 5],
                       "the attempt counter must climb through the retry loop — a counter "
                       + "the retry's own playEpisode resets reads [0, 1, 1, 1, 1, 1] and "
                       + "never reaches the cap")
        XCTAssertEqual(manager.errorMessage, PlaybackErrorCopy.playbackFailed,
                       "at the cap the engine stops and the user is told")
        XCTAssertNil(manager.pendingRecoveryTaskForTest,
                     "a terminal failure must not leave a retry parked — a dead URL "
                     + "retrying forever holds the audio session")
        XCTAssertFalse(manager.wantsPlaybackForTest,
                       "…and must clear intent, so connectivity restoration does not "
                       + "silently self-start audio")
    }

    /// Companion to the above, latent until the cap became reachable: on the
    /// failure that reaches the cap, the *duplicate* delivery of that same failure
    /// (one stream failure raises both `FailedToPlayToEnd` and the item-status KVO)
    /// used to take the exhausted branch, because the guard tested
    /// `recoveryAttempts >= max` before it tested `isRecovering`. That cancelled
    /// the final parked retry and painted terminal failure one backoff early.
    func test_duplicateFailureAtTheCap_isTreatedAsADuplicate_notAsExhaustion() async throws {
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager

        manager.currentItem = harness.episodeA
        manager.setWantsPlaybackForTest(true)

        let error = NSError(domain: "test", code: -1)

        // Walk the counter to the cap with the retry concluding each time, so the
        // LAST failure is the one that parks attempt 5 in its backoff.
        for _ in 0..<(AudioManager.maxRecoveryAttempts - 1) {
            manager.setRecoveringForTest(false)
            manager.testableHandlePlaybackError(error)
        }
        manager.setRecoveringForTest(false)
        manager.testableHandlePlaybackError(error)   // attempt 5, now parked
        let parked = manager.pendingRecoveryTaskForTest
        XCTAssertNotNil(parked, "attempt 5 should be waiting out its backoff")
        XCTAssertTrue(manager.isRecoveringForTest)

        // The same failure arriving through the other channel.
        manager.testableHandlePlaybackError(error)

        XCTAssertNil(manager.errorMessage,
                     "a duplicate event must not paint terminal failure — attempt 5 has "
                     + "not run yet")
        XCTAssertTrue(manager.wantsPlaybackForTest,
                      "…nor clear the intent the parked retry will read")
        XCTAssertNotNil(manager.pendingRecoveryTaskForTest,
                        "…nor cancel the retry it belongs to")

        // Drain before teardown: the retry ends in persistQueue().
        harness.gate.open()
        await parked?.value
    }

    // MARK: - Who owns the retry budget

    /// The retry restores the pre-retry attempt count after its own `playEpisode`
    /// (which would otherwise zero it). That restore runs **after an await** that
    /// can suspend for seconds — `playEpisode` waits on URL resolution and on a
    /// seek — and in that window the user, staring at a stalled player, can start a
    /// different episode. `cancelPendingRecovery` cannot help: the retry has
    /// already released its handle and `playEpisode` cleared `isRecovering`, so the
    /// guard returns immediately.
    ///
    /// So an unconditional restore writes episode A's exhausted budget onto episode
    /// B, and B goes terminal on its first hiccup — the exact outcome the
    /// restore-instead-of-readyToPlay design was chosen to avoid.
    ///
    /// Hold A at the injected resolver until B finishes. Both use genuinely
    /// playable audio: an invalid B fixture would raise a real player failure,
    /// correctly spend B's first retry, and obscure the budget-ownership check.
    func test_aRetrysBudgetIsNotRestoredOntoAnEpisodeTheUserStartedInstead() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let fixtureB = try PlayableAudioFixture()
        defer { fixtureB.cleanUp() }
        let resolver = GatedURLResolver()
        let harness = try RecoveryHarness(urlResolver: resolver)
        defer { harness.cleanUp() }
        let manager = harness.manager

        var episodeA = QueueItem(
            id: "episode-A", title: "Episode A", podcastTitle: "Test Pod",
            audioUrl: fixture.url.absoluteString, artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        episodeA.localFileUrl = nil
        manager.currentItem = episodeA
        manager.setWantsPlaybackForTest(false)   // keep the engine quiet; not what is under test

        let error = NSError(domain: "test", code: -1)

        // Burn most of A's budget with each retry parked in its backoff.
        for _ in 0..<4 {
            manager.setRecoveringForTest(false)
            manager.testableHandlePlaybackError(error)
        }
        XCTAssertEqual(manager.recoveryAttemptsForTest, 4,
                       "precondition: four attempts spent on episode A")

        await resolver.hold(episodeA.audioUrl)
        let retry = manager.pendingRecoveryTaskForTest
        XCTAssertNotNil(retry, "attempt 4 should be parked")
        harness.gate.open()

        let watcher = RetryWatcher()
        let watching = Task { @MainActor in
            await retry?.value
            watcher.hasReturned = true
        }

        await resolver.waitUntilHolding(episodeA.audioUrl)
        XCTAssertFalse(watcher.hasReturned, "A must remain held until B has finished")

        // The user gives up waiting and taps a different, playable episode.
        var episodeB = harness.episodeB
        episodeB.localFileUrl = fixtureB.url
        await manager.playEpisode(episodeB)
        XCTAssertFalse(watcher.hasReturned, "B must finish before A is released")
        await resolver.release(episodeA.audioUrl)

        await watching.value

        XCTAssertEqual(manager.currentItem?.id, harness.episodeB.id,
                       "the episode the user started must still be the loaded one")
        XCTAssertEqual(manager.recoveryAttemptsForTest, 0,
                       "episode B must start with a full retry budget — a finished retry "
                       + "for a DIFFERENT episode must not hand B its exhausted count, or "
                       + "B goes terminal on its first hiccup")
    }

    /// With the restore in place, nothing clears the budget on a recovery that
    /// SUCCEEDS: `playEpisode`'s reset is undone by the restore, and
    /// `subscribeToConnectivityRestoration`'s reset only fires when `errorMessage
    /// != nil`, which a successful recovery has already cleared. The budget becomes
    /// per-episode-lifetime rather than per-outage.
    ///
    /// The population that costs is the one the recovery path exists for: flaky-but-
    /// "connected" wifi/LTE, where the offline branch never fires so the failures
    /// are not free. Five hiccups spread over a two-hour episode each recover
    /// cleanly and the user notices nothing; the sixth, an hour after the fifth,
    /// takes the exhausted branch — engine stopped, terminal banner, manual retry.
    /// That episode used to play through.
    func test_recoveryBudgetIsPerOutage_notPerEpisodeLifetime() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager

        var episode = harness.episodeA
        episode.localFileUrl = fixture.url
        manager.currentItem = episode
        manager.setWantsPlaybackForTest(false)
        harness.gate.open()   // the backoff delay is not what is under test

        let error = NSError(domain: "test", code: -1)

        // Five hiccups over two hours of a long episode, each recovering cleanly and
        // each far past the last — a fresh outage every time. The audio between
        // them is played, not warped to: the clock is ticked the whole way, as the
        // periodic observer does every 0.5s, because a clock that MOVES is a seek
        // and no longer counts as progress.
        var playedTo = 300.0
        manager.testableObservePlayerClock(playedTo)
        for position in [900.0, 1500.0, 2100.0, 2700.0] {
            manager.testableHandlePlaybackError(error)
            XCTAssertNil(manager.errorMessage,
                         "hiccup at \(playedTo)s: a recovered outage must not be told to "
                         + "the user")
            await manager.pendingRecoveryTaskForTest?.value
            playedTo = playThrough(manager, from: playedTo, to: position)
        }
        manager.testableHandlePlaybackError(error)
        XCTAssertNil(manager.errorMessage, "hiccup at \(playedTo)s must still recover")
        await manager.pendingRecoveryTaskForTest?.value

        // The sixth, an hour of played audio after the fifth.
        _ = playThrough(manager, from: playedTo, to: 4500)
        manager.testableHandlePlaybackError(error)

        XCTAssertNil(manager.errorMessage,
                     "a sixth hiccup 30 minutes of audio after the fifth is a new outage, "
                     + "not the sixth retry of one — this episode used to play through")
        XCTAssertNotNil(manager.pendingRecoveryTaskForTest,
                        "…so it must still get a retry")
        await manager.pendingRecoveryTaskForTest?.value
    }

    /// Tick the player's clock from `from` to `to` the way the periodic observer
    /// does — small steps, engine running — rather than warping the field there.
    /// Returns where it ended.
    @discardableResult
    private func playThrough(_ manager: AudioManager, from: Double, to: Double) -> Double {
        var position = from
        while position < to {
            position = min(position + 2, to)
            manager.testableObservePlayerClock(position)
        }
        return position
    }

    /// The other half of the re-earn rule, and the reason it is not keyed on
    /// `.readyToPlay` or a first non-zero rate: a URL that loads, plays half a
    /// second and dies satisfies both of those every single time, which would make
    /// the cap unenforceable again. Playing PAST the failure position by a real
    /// margin is what it cannot fake.
    func test_aStreamThatPlaysHalfASecondAndDies_doesNotReEarnItsBudget() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager

        var episode = harness.episodeA
        episode.localFileUrl = fixture.url
        manager.currentItem = episode
        manager.setWantsPlaybackForTest(false)
        harness.gate.open()

        let error = NSError(domain: "test", code: -1)

        // Each round: recover, play half a second, die again.
        var position = 100.0
        for round in 1...AudioManager.maxRecoveryAttempts {
            manager.testableObservePlayerClock(position)
            manager.testableHandlePlaybackError(error)
            XCTAssertNil(manager.errorMessage,
                         "round \(round) is under the cap, so retries remain")
            await manager.pendingRecoveryTaskForTest?.value
            position += 0.5
        }

        manager.testableObservePlayerClock(position)
        manager.testableHandlePlaybackError(error)

        XCTAssertEqual(manager.errorMessage, PlaybackErrorCopy.playbackFailed,
                       "half a second of audio per attempt is not progress — the cap must "
                       + "still stop the engine, or a nearly-dead URL retries forever")
        XCTAssertNil(manager.pendingRecoveryTaskForTest,
                     "…and must not leave a retry parked")
    }

    /// The last hole in "real progress is the one signal a broken stream cannot
    /// fake": the credit predicate measured a jump in `currentPosition`, and
    /// `adoptRemotePosition` writes that field on every Pro sync pull that carries
    /// a newer position from another device (an adopt that only seeks is a
    /// no-op with no item loaded, so it has to write the field).
    ///
    /// So: this device's stream is dead and has burned its whole budget failing at
    /// 300s; a sync pull adopts the user's phone position of 900s; the next failure
    /// sees a 600s "jump", credits a fresh five attempts and drops the backoff back
    /// to rung 0 — without one sample of audio ever having played.
    func test_aPositionAdoptedFromAnotherDeviceDoesNotReEarnTheRetryBudget() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager

        var episode = harness.episodeA
        episode.localFileUrl = fixture.url
        manager.currentItem = episode
        manager.setWantsPlaybackForTest(false)
        harness.gate.open()

        let error = NSError(domain: "test", code: -1)

        // A permanently dead stream: every attempt dies at the same place, so the
        // budget is spent with nothing to credit.
        for round in 1...AudioManager.maxRecoveryAttempts {
            manager.testableObservePlayerClock(300)
            manager.testableHandlePlaybackError(error)
            XCTAssertNil(manager.errorMessage,
                         "round \(round) is under the cap, so retries remain")
            await manager.pendingRecoveryTaskForTest?.value
        }

        // A Pro sync pull adopts the position from the device the user is actually
        // listening on. Nothing played here; only the field moved.
        manager.adoptRemotePosition(900, eventTime: Date())
        XCTAssertEqual(manager.currentPosition, 900,
                       "precondition: the adopt must really write the displayed "
                       + "position — that write is the adopt-position fix and must not "
                       + "be what this fix removes")

        // The next failure arrives with no audio having played since the adopt.
        // Nothing re-observes the clock here on purpose: that is the whole point —
        // the only thing that moved is a field a sync pull wrote.
        manager.testableHandlePlaybackError(error)

        XCTAssertEqual(manager.errorMessage, PlaybackErrorCopy.playbackFailed,
                       "a position adopted from another device is not progress on "
                       + "this one — the cap must still stop the engine, or a sync "
                       + "pull hands a dead stream a fresh budget and restarts its "
                       + "backoff at rung 0")
        XCTAssertNil(manager.pendingRecoveryTaskForTest,
                     "…and must not leave a retry parked")
    }

    /// The residual hole in the test above, and the reason `.readyToPlay` was never
    /// enough of a gate: the observer keeps ticking on an item that HAS reached
    /// `.readyToPlay`, and `adoptRemotePosition` issues a real `player.seek`
    /// alongside its `currentPosition` write. So the very next tick reports the
    /// adopted position — and the field that exists to hold "audio this engine
    /// produced" got it from a sync pull after all, one tick later than before.
    ///
    /// A half-working stream is exactly the shape that reaches `.readyToPlay` and
    /// then dies, so this is the ordinary case, not an exotic one.
    func test_aTickThatMerelyEchoesAnAdoptedPositionDoesNotReEarnTheRetryBudget() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager

        var episode = harness.episodeA
        episode.localFileUrl = fixture.url
        manager.currentItem = episode
        manager.setWantsPlaybackForTest(false)
        harness.gate.open()

        let error = NSError(domain: "test", code: -1)

        // The stream reached .readyToPlay at 300s and died there; every attempt
        // dies in the same place, so the budget is spent with nothing to credit.
        for round in 1...AudioManager.maxRecoveryAttempts {
            manager.testableObservePlayerClock(300)
            manager.testableHandlePlaybackError(error)
            XCTAssertNil(manager.errorMessage,
                         "round \(round) is under the cap, so retries remain")
            await manager.pendingRecoveryTaskForTest?.value
        }

        // A Pro sync pull adopts the position from the device the user is actually
        // listening on, and its seek moves this player's clock.
        manager.adoptRemotePosition(900, eventTime: Date())
        // The next periodic tick, on the still-`.readyToPlay` item. The engine is
        // not running — the stream is dead, so `player.rate` is 0, which is the
        // same signal `isPlaying` is mirrored from.
        manager.testableObservePlayerClock(900, engineIsRunning: false)

        manager.testableHandlePlaybackError(error)

        XCTAssertEqual(manager.errorMessage, PlaybackErrorCopy.playbackFailed,
                       "a tick that only echoes a position a sync pull seeked to is not "
                       + "audio this engine produced — the cap must still stop it, or "
                       + "the adopt re-earns the budget one tick later than it used to")
        XCTAssertNil(manager.pendingRecoveryTaskForTest,
                     "…and must not leave a retry parked")
    }

    /// The same laundering, with the engine genuinely running: the user is
    /// listening on this device when a pull adopts another device's position, so
    /// the tick after the adopt's seek arrives at a non-zero rate. The rate gate
    /// cannot catch that one — the distance can. A clock that moves 600 seconds
    /// between two 0.5-second ticks did not play them.
    func test_aClockThatJumpsBetweenTicksIsNotPlayedAudio() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager

        var episode = harness.episodeA
        episode.localFileUrl = fixture.url
        manager.currentItem = episode
        manager.setWantsPlaybackForTest(false)
        harness.gate.open()

        let error = NSError(domain: "test", code: -1)

        for round in 1...AudioManager.maxRecoveryAttempts {
            manager.testableObservePlayerClock(300)
            manager.testableHandlePlaybackError(error)
            XCTAssertNil(manager.errorMessage,
                         "round \(round) is under the cap, so retries remain")
            await manager.pendingRecoveryTaskForTest?.value
        }

        manager.adoptRemotePosition(900, eventTime: Date())
        manager.testableObservePlayerClock(900)   // engine running

        manager.testableHandlePlaybackError(error)

        XCTAssertEqual(manager.errorMessage, PlaybackErrorCopy.playbackFailed,
                       "600 seconds between two ticks is a seek, not playback — "
                       + "crediting it hands a dead stream a fresh five attempts and "
                       + "restarts its backoff at rung 0")
        XCTAssertNil(manager.pendingRecoveryTaskForTest,
                     "…and must not leave a retry parked")
    }

    /// The over-correction guard for the two rows above: a jump must earn nothing,
    /// but it must not poison the comparison either. Discarding jumped ticks
    /// outright would leave the outage mark on the pre-jump timeline forever, so
    /// every later tick looks like another 600-second jump and REAL audio after a
    /// scrub or an adopt could never credit anything again — a long episode on a
    /// flaky connection would go terminal for the rest of its runtime.
    func test_realAudioPlayedAfterAJumpStillCreditsTheBudget() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager

        var episode = harness.episodeA
        episode.localFileUrl = fixture.url
        manager.currentItem = episode
        manager.setWantsPlaybackForTest(false)
        harness.gate.open()

        let error = NSError(domain: "test", code: -1)

        for round in 1...AudioManager.maxRecoveryAttempts {
            manager.testableObservePlayerClock(300)
            manager.testableHandlePlaybackError(error)
            XCTAssertNil(manager.errorMessage,
                         "round \(round) is under the cap, so retries remain")
            await manager.pendingRecoveryTaskForTest?.value
        }

        // The user scrubs forward (or a pull adopts) — a jump, worth nothing — and
        // then the stream plays a real 40 seconds from there.
        manager.testableObservePlayerClock(900)
        playThrough(manager, from: 900, to: 940)

        manager.testableHandlePlaybackError(error)

        XCTAssertNil(manager.errorMessage,
                     "40 seconds of audio really played after the jump is a new outage "
                     + "— refusing to credit it means one scrub condemns the rest of "
                     + "the episode to terminal failure on its next hiccup")
        XCTAssertNotNil(manager.pendingRecoveryTaskForTest,
                        "…so it must still get a retry")
        await manager.pendingRecoveryTaskForTest?.value
    }

    // MARK: - Who owns the player

    /// `playEpisode` claims `currentItem` synchronously but does not touch the
    /// engine until after `await urlResolver.resolveUrl` — up to a 5s HEAD. A
    /// stream-recovery retry sits in a backoff of tens of seconds and then enters
    /// exactly that window, which is precisely when a user staring at a stalled
    /// player gives up and taps something else.
    ///
    /// The parked call then resumed and took the engine: `removeAllItems()`, insert
    /// its own item, seek, `play()`. The user taps one episode and hears another,
    /// and `currentItem` — assigned before the suspension, so the newer call's
    /// assignment wins — keeps showing the one they tapped. The UI and the audio
    /// disagree, which is why `currentItem` cannot be the assertion here.
    ///
    /// Hold the injected resolver explicitly. Both loads first await session
    /// activation, so currentItem plus an empty player cannot identify the URL
    /// suspension point. B must finish while A is held at the actual resolver;
    /// releasing A then proves its late result cannot replace B's engine item.
    func test_aLoadParkedInUrlResolutionCannotHijackTheEpisodeTheUserStartedInstead() async throws {
        let fixtureA = try PlayableAudioFixture()
        defer { fixtureA.cleanUp() }
        let fixtureB = try PlayableAudioFixture()
        defer { fixtureB.cleanUp() }
        let resolver = GatedURLResolver()
        let harness = try RecoveryHarness(urlResolver: resolver)
        defer { harness.cleanUp() }
        let manager = harness.manager

        var episodeA = QueueItem(
            id: "episode-A", title: "Episode A", podcastTitle: "Test Pod",
            audioUrl: fixtureA.url.absoluteString, artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        episodeA.localFileUrl = nil   // stream, so the URL resolve is on the path

        var episodeB = harness.episodeB
        episodeB.localFileUrl = fixtureB.url

        await resolver.hold(episodeA.audioUrl)
        let watcher = RetryWatcher()
        let loadingA = Task { @MainActor in
            await manager.playEpisode(episodeA)
            watcher.hasReturned = true
        }

        await resolver.waitUntilHolding(episodeA.audioUrl)
        XCTAssertFalse(watcher.hasReturned)

        // The user gives up waiting and taps a different episode.
        await manager.playEpisode(episodeB)

        XCTAssertFalse(watcher.hasReturned,
                       "episode A's load finished before B even started — the "
                       + "interleave this test is about did not happen")
        XCTAssertEqual(manager.testablePlayerItemUrl, fixtureB.url,
                       "precondition: B must be the loaded item the moment its own "
                       + "playEpisode returns")

        await resolver.release(episodeA.audioUrl)
        await loadingA.value

        XCTAssertEqual(manager.currentItem?.id, "episode-B",
                       "the episode the user tapped must still be the one the UI shows")
        XCTAssertEqual(manager.testablePlayerItemUrl, fixtureB.url,
                       "…and the one the ENGINE is holding. A load parked in URL "
                       + "resolution must not tear the user's episode out of the "
                       + "player and start itself — the user taps one episode and "
                       + "hears another, with the now-playing UI disagreeing with "
                       + "the audio")
    }

    /// The *other* superseded-load window, and the one the test above never
    /// entered: `await player.seek`. That test stages episode A at
    /// `positionSeconds = 0` with no `initialPosition`, so `targetPosition == 0`
    /// and the whole `if targetPosition > 0 { … }` block — seek, guard and all —
    /// is skipped. Only the URL-resolution guard was pinned.
    ///
    /// The seek guard's job is not just to stop the wrong audio: it must leave the
    /// state of the load that WON intact. `isLoadingNewEpisode` is what the
    /// end-of-item notification checks before treating a
    /// `AVPlayerItemDidPlayToEndTime` as a finished episode (mark played, sync the
    /// completion, auto-advance), and what `isInEpisodeTransition` reports to
    /// progress sync. A superseded load that clears it unconditionally therefore
    /// hands the *newer, still-loading* episode an open false-completion path.
    ///
    /// The interleave is exact rather than hopeful: a real `await player.seek`
    /// resumes when AVFoundation resumes it, so `testableSeekWindowHook` holds each
    /// load at that exact point. A is held while the user taps B; B is held inside
    /// its own seek window — after it has claimed the loading flag — so that the
    /// state at the moment of A's bail can be read at all.
    func test_aLoadSupersededInsideItsSeekLeavesTheWinningLoadsStateIntact() async throws {
        let fixtureA = try PlayableAudioFixture()
        defer { fixtureA.cleanUp() }
        let fixtureB = try PlayableAudioFixture()
        defer { fixtureB.cleanUp() }
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager
        defer { manager.testableSeekWindowHook = nil }

        // Both resume mid-episode, so both take the `targetPosition > 0` branch —
        // which is the branch under test. Local files, so the only suspension
        // either load has is the seek itself.
        var episodeA = harness.episodeA
        episodeA.localFileUrl = fixtureA.url
        episodeA.positionSeconds = 300
        var episodeB = harness.episodeB
        episodeB.localFileUrl = fixtureB.url
        episodeB.positionSeconds = 120

        let choreography = SeekWindowChoreography()
        let watcherB = RetryWatcher()

        manager.testableSeekWindowHook = { [weak manager] in
            guard let manager else { return }
            choreography.calls += 1
            guard choreography.calls == 1 else {
                // Second call: episode B, parked inside its own seek window with
                // the loading flag already raised. Held until the test releases it.
                choreography.bIsParked = true
                await withCheckedContinuation { continuation in
                    choreography.releaseB = { continuation.resume() }
                }
                return
            }
            // First call: episode A is mid-seek. The user gives up and taps B.
            choreography.loadingB = Task { @MainActor in
                await manager.playEpisode(episodeB)
                watcherB.hasReturned = true
            }
            let parked = await pollUntil { choreography.bIsParked }
            XCTAssertTrue(parked,
                          "could not park episode B inside its own seek window — this "
                          + "test cannot say anything unless B is still loading when A "
                          + "discovers it was superseded")
        }

        await manager.playEpisode(episodeA)

        // A has just bailed out of its seek window. B is still in flight.
        XCTAssertFalse(watcherB.hasReturned,
                       "scaffolding: B must still be loading at this point, or the "
                       + "window this test is about has already closed")
        XCTAssertTrue(manager.testableIsLoadingNewEpisode,
                      "the superseded load cleared the loading flag the newer, "
                      + "still-loading load owns — for the rest of B's load an "
                      + "AVPlayerItemDidPlayToEndTime is treated as a finished "
                      + "episode (marked played, completion synced, queue advanced) "
                      + "and progress sync stops seeing a transition")
        XCTAssertEqual(manager.testablePlayerItemUrl, fixtureB.url,
                       "…and the engine must be holding the episode the user tapped, "
                       + "not the one the abandoned load inserted")

        choreography.releaseB?()
        await choreography.loadingB?.value

        XCTAssertFalse(manager.testableIsLoadingNewEpisode,
                       "…and the load that owns the flag clears it when it finishes — "
                       + "a flag stuck true silently disables auto-advance for good")
        XCTAssertEqual(manager.currentItem?.id, "episode-B",
                       "the episode the user tapped must still be the one the UI shows")
        XCTAssertEqual(manager.testablePlayerItemUrl, fixtureB.url,
                       "…and the one the engine is holding")
    }

    // MARK: - The isPlaying ⟹ wantsPlayback invariant

    /// The invariant every intent-reading gate depends on: the engine must never
    /// be running while the user has not asked for playback. If it can be, the
    /// interruption gate and the route-change gate both stop pausing — and
    /// pause-on-unplug is a repo hard rule.
    ///
    /// Checks the engine (`player.rate`) as well as the mirrored flag, because
    /// the flag is a KVO mirror updated asynchronously and lags a violation.
    private func assertIntentInvariantHolds(
        _ manager: AudioManager, _ note: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard !manager.wantsPlaybackForTest else { return }
        XCTAssertEqual(manager.testablePlayerRate, 0,
                       "\(note): the engine is running while wantsPlayback is false — "
                       + "both pause gates read intent, so neither would stop this audio",
                       file: file, line: line)
        XCTAssertFalse(manager.isPlaying,
                       "\(note): isPlaying is true while wantsPlayback is false",
                       file: file, line: line)
    }

    /// A deferred rate is armed on behalf of a `play()` request. If it survives
    /// until intent has gone away and is then applied when the item becomes
    /// ready, it starts audio nobody asked for and breaks the invariant.
    ///
    /// Driven through the real `autoPlay: false` path — the cross-device
    /// now-playing handoff, which loads the server's episode paused.
    ///
    /// The fixture is a **real, playable** file on purpose: AVQueuePlayer
    /// silently drops a rate set on an unready item (that is the whole reason
    /// `pendingPlaybackRate` exists), so with a dummy file this test would pass
    /// no matter what the code did.
    func test_deferredRate_cannotStartAudioAfterAPausedLoad() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        // This test drives the real `playEpisode`, which ends in `persistQueue()` —
        // a write straight to `UserDefaults.standard`. Left behind it leaks into any
        // later test whose `AudioManager` is paired with a `PlayerManager`, because
        // `PlayerManager.init` calls `restoreQueue()`. Same snapshot `RecoveryHarness`
        // takes; this test just doesn't need the rest of the harness.
        let persistedDefaults = PersistedQueueDefaults.capture()
        defer { persistedDefaults.restore() }
        let manager = AudioManager()
        defer { manager.stop() }

        var item = QueueItem(
            id: "handoff-ep", title: "Handoff Episode", podcastTitle: "Test Pod",
            audioUrl: "https://unreachable.invalid/handoff.mp3", artworkUrl: nil,
            durationSeconds: 1, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        item.localFileUrl = fixture.url

        // A rate left pending by an earlier play() at non-1.0 speed whose load
        // never reached .readyToPlay.
        manager.testablePendingPlaybackRate = 1.5

        // The handoff: load the server's episode PAUSED.
        await manager.playEpisode(item, autoPlay: false)
        XCTAssertFalse(manager.wantsPlaybackForTest,
                       "an autoPlay:false load must leave playback unwanted")

        let ready = await pollUntil(timeout: 10) { manager.testableCurrentItemIsReady }
        XCTAssertTrue(ready, "the fixture must actually reach .readyToPlay, or this "
                      + "test cannot observe whether a rate was applied")

        manager.testableHandleItemReadyToPlay()

        assertIntentInvariantHolds(manager, "after a deferred rate met a paused load")
    }

    /// The *other* reader of the stale `isPlaying` mirror in the same handler.
    ///
    /// With no deferred rate pending, `handleItemReadyToPlay` fell through to
    /// `else if isPlaying && player.rate == 0 { player.play() }` — an unguarded
    /// second reader of a flag the doc comment eight lines above calls "the one
    /// hole". `isPlaying` is a KVO mirror of `player.rate`, updated
    /// asynchronously, so it lags: `playEpisode(autoPlay: false)` — the
    /// cross-device now-playing handoff — drops intent and calls
    /// `player.removeAllItems()`, but the mirror still reads `true` from the
    /// previous episode until the rate observer catches up. In that window this
    /// branch starts audio nobody asked for, on an adopt that runs from
    /// BGAppRefreshTask and at cold launch.
    ///
    /// Nothing legitimate is lost by gating it on intent: `isPlaying = true` is
    /// only ever set by `play()` (which sets `wantsPlayback = true` synchronously,
    /// first) and by the rate observer, which can only see a non-zero rate if a
    /// play request started the engine.
    ///
    /// The assertion is on the engine (`player.rate`), not on
    /// `assertIntentInvariantHolds`: that helper also asserts the mirror is false,
    /// and this test deliberately stages it true. The engine is the discriminator
    /// anyway — if the branch fires, `player.play()` moves the rate off 0.
    func test_readyToPlayRekick_isGatedOnIntent_notTheStaleIsPlayingMirror() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let persistedDefaults = PersistedQueueDefaults.capture()
        defer { persistedDefaults.restore() }
        let manager = AudioManager()
        defer { manager.stop() }

        var item = QueueItem(
            id: "handoff-ep", title: "Handoff Episode", podcastTitle: "Test Pod",
            audioUrl: "https://unreachable.invalid/handoff.mp3", artworkUrl: nil,
            durationSeconds: 1, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        item.localFileUrl = fixture.url

        // The handoff: load the server's episode PAUSED. No rate is deferred (only
        // a play() request arms one), so the handler takes the re-kick branch.
        await manager.playEpisode(item, autoPlay: false)
        XCTAssertFalse(manager.wantsPlaybackForTest,
                       "an autoPlay:false load must leave playback unwanted")
        XCTAssertNil(manager.testablePendingPlaybackRate,
                     "precondition: no deferred rate, so the handler reaches the re-kick branch")

        let ready = await pollUntil(timeout: 10) { manager.testableCurrentItemIsReady }
        XCTAssertTrue(ready, "the fixture must actually reach .readyToPlay, or this test "
                      + "cannot observe whether the engine was re-kicked")

        // Stage the stale mirror: the rate KVO has not yet caught up with the
        // paused load, so `isPlaying` still reads true from the previous episode.
        manager.isPlaying = true
        XCTAssertEqual(manager.testablePlayerRate, 0, "precondition: the engine is stopped")

        manager.testableHandleItemReadyToPlay()

        XCTAssertEqual(manager.testablePlayerRate, 0,
                       "the ready-to-play re-kick must read playback INTENT, not the stale "
                       + "isPlaying mirror — both pause gates read intent, so audio started "
                       + "here would survive an unplugged headphone and an incoming call")
    }

    // MARK: - Retry cap inside the retry's own seek window (audit 02.3)

    func test_retryCap_holds_whenFailureDuringSeekWindow() async throws {
        let fixture = try PlayableAudioFixture(seconds: 120, sampleRate: 8000)
        defer { fixture.cleanUp() }
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager
        defer { manager.testableSeekWindowHook = nil }
        try await manager.awaitQueueRestoration()
        harness.gate.open()

        var item = harness.episodeA
        item.localFileUrl = fixture.url
        manager.currentItem = item
        manager.currentPosition = 60   // recovery reloads here, so every retry passes through the seek window
        manager.setWantsPlaybackForTest(true)
        let error = NSError(domain: "test", code: -1)
        let window = SeekWindowChoreography()   // fileprivate box: a hook closure cannot mutate a captured local
        manager.testableSeekWindowHook = { [weak manager] in
            // Bounded: today's loop never ends, so the test must stop feeding it.
            guard let manager, window.calls <= AudioManager.maxRecoveryAttempts else { return }
            window.calls += 1
            manager.testableDeliverItemFailure(from: manager.testableActivePlayerItem, error: error)
        }

        manager.testableHandlePlaybackError(error)   // the outage: attempt 1
        let settled = await pollUntil(timeout: 10) {
            manager.errorMessage != nil
                || (window.calls > AudioManager.maxRecoveryAttempts && manager.pendingRecoveryTaskForTest == nil)
        }
        XCTAssertTrue(settled, "scaffolding: the retry loop neither gave up nor drained")
        await manager.pendingRecoveryTaskForTest?.value

        XCTAssertEqual(manager.errorMessage, PlaybackErrorCopy.playbackFailed, "the failure after five retries is terminal")
        XCTAssertLessThanOrEqual(window.calls, AudioManager.maxRecoveryAttempts, "no reload beyond the cap")
        XCTAssertNil(manager.pendingRecoveryTaskForTest)
        XCTAssertFalse(manager.wantsPlaybackForTest)
    }

    // MARK: - Play after recovery gave up (audit 02.5)

    func test_remotePlay_afterRecoveryGaveUp_reloadsTheEpisode() async throws {
        let fixture = try PlayableAudioFixture(seconds: 120, sampleRate: 8000)
        defer { fixture.cleanUp() }
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager
        try await manager.awaitQueueRestoration()
        var item = harness.episodeA
        item.localFileUrl = fixture.url
        await manager.playEpisode(item, autoPlay: false)   // the engine holds the item
        manager.currentPosition = 30
        manager.setWantsPlaybackForTest(true)
        let error = NSError(domain: "test", code: -1)
        for _ in 0..<AudioManager.maxRecoveryAttempts {
            manager.setRecoveringForTest(false)
            manager.testableHandlePlaybackError(error)
        }
        manager.setRecoveringForTest(false)
        manager.testableHandlePlaybackError(error)
        harness.gate.open()
        _ = await pollUntil { harness.gate.entries == AudioManager.maxRecoveryAttempts }   // drain the superseded retries
        XCTAssertEqual(manager.errorMessage, PlaybackErrorCopy.playbackFailed, "precondition: recovery gave up")
        XCTAssertNotNil(manager.testablePlayerItemUrl, "precondition: the engine still holds the item")

        var loads = 0
        manager.onItemChanged = { _ in loads += 1 }
        manager.handleRemotePlay()   // lock screen / AirPods; onRemoteTransport is nil, so this is play()

        let reloaded = await pollUntil(timeout: 5) { loads == 1 }
        XCTAssertTrue(reloaded, "a Play after 'Playback failed' reloads the episode, as the in-app Retry does")
        XCTAssertNil(manager.errorMessage)
        manager.pause()
    }

    // MARK: - A recovery reload is not the listener's act (audit 02.10)

    func test_recoveryRetry_keepsAnAdoptedEpisodesClockAndMarker() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let harness = try RecoveryHarness()
        defer { harness.cleanUp() }
        let manager = harness.manager
        try await manager.awaitQueueRestoration()
        harness.gate.open()
        var item = harness.episodeA
        item.localFileUrl = fixture.url
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        await manager.playEpisode(item, autoPlay: false, eventTime: t0, applyingServerState: true)
        XCTAssertEqual(manager.playbackEventTime, t0, "precondition: the other device's clock")
        XCTAssertTrue(manager.claimAwaitsListener(for: item), "precondition: adopted, awaiting the listener")
        let eventsBefore = manager.localPlaybackEvents

        manager.testableDeliverItemFailure(from: manager.testableActivePlayerItem, error: NSError(domain: "test", code: -1))
        let retry = try XCTUnwrap(manager.pendingRecoveryTaskForTest, "precondition: recovery scheduled a reload")
        await retry.value

        XCTAssertEqual(manager.playbackEventTime, t0, "a recovery reload is not the listener's act")
        XCTAssertEqual(manager.localPlaybackEvents, eventsBefore)
        XCTAssertTrue(manager.claimAwaitsListener(for: item), "nor does it release the awaits-listener marker")
    }
}

// MARK: - Recovery Test Support

/// A backoff the test drives by hand. Recovery parks in `wait()` until `open()`,
/// which is what lets a test act "during" the backoff with no real-time sleep.
@MainActor
fileprivate final class BackoffGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    /// How many times recovery has entered the backoff.
    private(set) var entries = 0

    func wait() async {
        entries += 1
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}

/// Right-hand bound of "the retry is still inside its own `playEpisode`". A local
/// `var` cannot be mutated from an escaping task closure, and the flag has to be
/// readable from the polling loop, so it gets a box.
@MainActor
fileprivate final class RetryWatcher {
    var hasReturned = false
}

/// Shared state for the two-load seek-window interleave: which load is currently
/// inside `testableSeekWindowHook`, and the handle that lets the test release the
/// one it is holding there.
@MainActor
fileprivate final class SeekWindowChoreography {
    var calls = 0
    var bIsParked = false
    var releaseB: (() -> Void)?
    var loadingB: Task<Void, Never>?
}

/// Snapshot/restore of every `UserDefaults` key `AudioManager.persistQueue()`
/// writes (`AudioManager.swift`, "Queue Persistence").
///
/// Any test that drives the **real** `playEpisode`/`stop` writes these keys, and
/// left behind they leak into any later test whose `AudioManager` is paired with
/// a `PlayerManager`: `PlayerManager.init` calls `restoreQueue()` and reloads the
/// leaked queue as `currentItem`. Shared rather than owned by `RecoveryHarness`,
/// because the tests that build a bare `AudioManager()` need exactly the same
/// protection and were silently leaking without it.
@MainActor
fileprivate struct PersistedQueueDefaults {
    private static let keys = [
        "savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime",
    ]

    private let snapshot: [String: Any]

    /// Capture before anything can persist — `AudioManager()` itself only starts a
    /// 30s timer, so constructing one first is safe.
    static func capture() -> PersistedQueueDefaults {
        var snapshot: [String: Any] = [:]
        for key in keys {
            if let value = UserDefaults.standard.object(forKey: key) { snapshot[key] = value }
        }
        return PersistedQueueDefaults(snapshot: snapshot)
    }

    func restore() {
        for key in Self.keys {
            if let restored = snapshot[key] {
                UserDefaults.standard.set(restored, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }
}

/// An `AudioManager` whose stream recovery is gated, with two episodes backed by
/// real on-disk files so `playEpisode` takes its local branch and never touches
/// the network (a remote URL would hit `URLResolver`'s 5s HEAD timeout).
///
/// Snapshots the persisted-queue defaults on the way in and puts them back on the
/// way out — see `PersistedQueueDefaults` for why.
@MainActor
fileprivate final class RecoveryHarness {
    let manager: AudioManager
    let gate = BackoffGate()
    let episodeA: QueueItem
    let episodeB: QueueItem
    let localFileA: URL
    private let localFileB: URL
    private let directory: URL
    private let defaultsSnapshot: PersistedQueueDefaults

    init(urlResolver: any EpisodeURLResolving = URLResolver()) throws {
        manager = AudioManager(urlResolver: urlResolver)
        defaultsSnapshot = PersistedQueueDefaults.capture()

        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("t28-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        localFileA = directory.appendingPathComponent("a.mp3")
        localFileB = directory.appendingPathComponent("b.mp3")
        try Data("a".utf8).write(to: localFileA)
        try Data("b".utf8).write(to: localFileB)

        episodeA = Self.makeItem(id: "episode-A", title: "Episode A", localFile: localFileA)
        episodeB = Self.makeItem(id: "episode-B", title: "Episode B", localFile: localFileB)

        let gate = gate
        manager.recoveryBackoff = { _ in await gate.wait() }
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
        defaultsSnapshot.restore()
    }

    private static func makeItem(id: String, title: String, localFile: URL) -> QueueItem {
        var item = QueueItem(
            id: id, title: title, podcastTitle: "Test Pod",
            audioUrl: "https://unreachable.invalid/\(id).mp3", artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        item.localFileUrl = localFile
        return item
    }
}

/// Poll until `condition` holds or `timeout` elapses, yielding to the main actor
/// between checks. No real-time sleeps — everything here runs on the main actor,
/// so a few yields are enough on the happy path.
@MainActor
fileprivate func pollUntil(timeout: TimeInterval = 2.0, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        await Task.yield()
    }
    return condition()
}

/// A short, genuinely playable silent WAV on disk. Needed because AVQueuePlayer
/// ignores a rate set on an item that never reaches `.readyToPlay`, which would
/// make an invariant test pass for the wrong reason.
@MainActor
final class PlayableAudioFixture {
    let url: URL
    private let directory: URL

    /// `seconds` and `sampleRate` default to a one-second 44.1 kHz file. A test that lets an episode PLAY after
    /// asserting something about it (autoPlay) needs a file that outlasts a starved main actor, or the episode
    /// ends before the first poll looks: use a long, low-rate file (`seconds: 120, sampleRate: 8000` is ~1.9 MB).
    init(seconds: Int = 1, sampleRate: Int = 44100) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("t28-wav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("silence.wav")
        try Self.makeSilentWav(seconds: seconds, sampleRate: sampleRate).write(to: url)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    /// Minimal 16-bit mono PCM RIFF/WAVE file of silence.
    private static func makeSilentWav(seconds: Int, sampleRate: Int) -> Data {
        let bitsPerSample = 16, channels = 1
        let byteRate = sampleRate * channels * bitsPerSample / 8
        let blockAlign = channels * bitsPerSample / 8
        let dataSize = byteRate * seconds

        var d = Data()
        func ascii(_ s: String) { d.append(contentsOf: Array(s.utf8)) }
        func u32(_ v: Int) { var l = UInt32(v).littleEndian; withUnsafeBytes(of: &l) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { var l = UInt16(v).littleEndian; withUnsafeBytes(of: &l) { d.append(contentsOf: $0) } }

        ascii("RIFF"); u32(36 + dataSize); ascii("WAVE")
        ascii("fmt "); u32(16); u16(1); u16(channels)
        u32(sampleRate); u32(byteRate); u16(blockAlign); u16(bitsPerSample)
        ascii("data"); u32(dataSize)
        d.append(Data(count: dataSize))
        return d
    }
}

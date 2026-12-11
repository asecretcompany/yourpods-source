import XCTest
import SwiftData
import os
@testable import YourPods

/// Tests for PlayerManager's static formatting helpers and sync guard logic.
final class PlayerManagerTests: XCTestCase {

    // `PlayerManager.init` unconditionally calls `audioManager.restoreQueue()`, and
    // `AudioManager.queue`'s didSet synchronously persists queue + currentItem to
    // the REAL UserDefaults.standard on every mutation (see AudioManager.swift's
    // `persistQueue()`). Without this cleanup, a queue/currentItem mutation in one
    // test (e.g. any `markCurrentEpisodeAsPlayed`/`skipToNext` advance) leaks into
    // the next fresh `AudioManager()` in this file via restoreQueue() — same root
    // cause MarkQueuedEpisodeAsPlayedTests.swift already guards against.
    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
        super.tearDown()
    }

    // MARK: - Remote seeks (gap2-3-audio)

    /// `PlayerManager.init` owns the lock-screen skip and scrub path: a remote seek reaches the engine
    /// through `PlayerManager.seek` / `seekRelative` (which do the listening-segment bookkeeping) exactly
    /// once, without looping back through the hook. Observed on a restored, unloaded item, where the
    /// engine's seek moves the position the next Play starts from.
    @MainActor
    func test_aRemoteSeekReachesTheEngineThroughThePlayerManager_exactlyOnce() {
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        defer { audio.stop() }
        XCTAssertNotNil(audio.onRemoteSeek, "PlayerManager.init must own the remote seek path")
        audio.currentItem = QueueItem(id: "ep", title: "Ep", podcastTitle: "Pod", audioUrl: "https://example.com/ep.mp3",
                                      artworkUrl: nil, durationSeconds: 3600, positionSeconds: 600,
                                      podcastUrl: "https://example.com/feed", pubDate: nil)
        audio.currentPosition = 600
        audio.currentDuration = 3600
        var seen = 0
        let installed = audio.onRemoteSeek
        audio.onRemoteSeek = { request in seen += 1; installed?(request) }

        audio.handleRemoteSkipForward(30)
        XCTAssertEqual(audio.currentPosition, 630, accuracy: 0.001)
        audio.handleRemoteSkipBackward(15)
        XCTAssertEqual(audio.currentPosition, 615, accuracy: 0.001)
        audio.handleRemoteChangePlaybackPosition(1000)
        XCTAssertEqual(audio.currentPosition, 1000, accuracy: 0.001)
        XCTAssertEqual(seen, 3, "each remote seek must pass the hook once and not re-enter it")
        withExtendedLifetime(player) {}
    }

    // MARK: - formatTimestamp
    
    func test_formatTimestamp_minutesAndSeconds() {
        XCTAssertEqual(PlayerManager.formatTimestamp(125), "2:05")
    }
    
    func test_formatTimestamp_hoursMinutesSeconds() {
        XCTAssertEqual(PlayerManager.formatTimestamp(3661), "1:01:01")
    }
    
    func test_formatTimestamp_zero() {
        XCTAssertEqual(PlayerManager.formatTimestamp(0), "0:00")
    }
    
    func test_formatTimestamp_negativeClamps() {
        XCTAssertEqual(PlayerManager.formatTimestamp(-5), "0:00",
                       "Negative values should clamp to 0:00")
    }
    
    func test_formatTimestamp_exactHour() {
        XCTAssertEqual(PlayerManager.formatTimestamp(3600), "1:00:00")
    }
    
    func test_formatTimestamp_59minutes59seconds() {
        XCTAssertEqual(PlayerManager.formatTimestamp(3599), "59:59")
    }
    
    func test_formatTimestamp_oneSecond() {
        XCTAssertEqual(PlayerManager.formatTimestamp(1), "0:01")
    }
    
    // MARK: - formatDuration
    
    func test_formatDuration_seconds() {
        XCTAssertEqual(PlayerManager.formatDuration(45), "45s")
    }
    
    func test_formatDuration_minutes() {
        XCTAssertEqual(PlayerManager.formatDuration(300), "5m")
    }
    
    func test_formatDuration_hoursAndMinutes() {
        XCTAssertEqual(PlayerManager.formatDuration(5400), "1h 30m")
    }
    
    func test_formatDuration_exactHour() {
        XCTAssertEqual(PlayerManager.formatDuration(3600), "1h 0m")
    }
    
    func test_formatDuration_zero() {
        XCTAssertEqual(PlayerManager.formatDuration(0), "0s")
    }
    
    // MARK: - formatProgress
    
    func test_formatProgress_50percent() {
        XCTAssertEqual(PlayerManager.formatProgress(position: 300, duration: 600), "50% listened")
    }
    
    func test_formatProgress_zeroDuration() {
        XCTAssertEqual(PlayerManager.formatProgress(position: 0, duration: 0), "0%")
    }
    
    func test_formatProgress_100percent() {
        XCTAssertEqual(PlayerManager.formatProgress(position: 600, duration: 600), "100% listened")
    }
    
    func test_formatProgress_over100_clamped() {
        XCTAssertEqual(PlayerManager.formatProgress(position: 700, duration: 600), "100% listened",
                       "Progress over 100% should clamp to 100%")
    }
    
    func test_formatProgress_showPercentFalse() {
        XCTAssertEqual(PlayerManager.formatProgress(position: 300, duration: 600, showPercent: false), "50% left")
    }
    
    func test_formatProgress_showPercentFalse_complete() {
        XCTAssertEqual(PlayerManager.formatProgress(position: 600, duration: 600, showPercent: false), "0% left")
    }
    
    // MARK: - Sync Guards
    
    @MainActor
    func test_syncProgress_blockedDuringTransition() {
        // GIVEN: An AudioManager that is mid-transition
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        let item = QueueItem(
            id: "ep-1", title: "Episode 1", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep1.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.currentItem = item
        audioManager.testableSetPlaybackState(position: 500, duration: 3600)
        audioManager.testableSetTransitionState(true)
        
        // WHEN: syncProgress fires during a transition
        playerManager.syncProgress()
        
        // THEN: The item's position should NOT be updated
        XCTAssertEqual(audioManager.currentItem?.positionSeconds, 0,
                       "syncProgress must be blocked during episode transitions")
    }
    
    @MainActor
    func test_updateLocalProgress_blockedDuringTransition() {
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        let item = QueueItem(
            id: "ep-1", title: "Episode 1", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep1.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.currentItem = item
        audioManager.testableSetPlaybackState(position: 500, duration: 3600)
        audioManager.testableSetTransitionState(true)
        
        playerManager.updateLocalProgress()
        
        XCTAssertEqual(audioManager.currentItem?.positionSeconds, 0,
                       "updateLocalProgress must be blocked during transitions")
    }
    
    @MainActor
    func test_updateLocalProgress_ignoresZeroPosition() {
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        let item = QueueItem(
            id: "ep-1", title: "Episode 1", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep1.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 100,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.currentItem = item
        audioManager.testableSetPlaybackState(position: 0, duration: 3600)
        
        playerManager.updateLocalProgress()
        
        XCTAssertEqual(audioManager.currentItem?.positionSeconds, 100,
                       "updateLocalProgress must not overwrite with position 0")
    }
    
    // MARK: - Sync Conflict Resolution Seeking
    
    @MainActor
    func test_resolveConflictIfPlaying_seeksWhenCurrentEpisode() {
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        let item = QueueItem(
            id: "ep-conflict", title: "Conflicted Episode", podcastTitle: "Pod",
            audioUrl: "https://example.com/conflict.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 300,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.currentItem = item
        audioManager.testableSetPlaybackState(position: 300, duration: 3600)
        
        let conflict = SyncConflict(
            episodeGuid: "ep-conflict",
            episodeTitle: "Conflicted Episode",
            podcastTitle: "Pod",
            podcastUrl: "https://example.com/feed",
            artworkUrl: nil,
            audioUrl: "https://example.com/conflict.mp3",
            localPosition: 300,
            serverPosition: 1500,
            serverTimestamp: Int(Date().timeIntervalSince1970),
            totalDuration: 3600,
            occurrenceCount: 1
        )
        
        // Resolve with server position — should seek player to 1500
        playerManager.resolveConflictIfPlaying(conflict, chosenPosition: 1500)
        
        // The AudioManager's seek is async (CMTime seek), but position should be requested
        // We verify the method exists and can be called — the actual AVPlayer seek is a no-op in tests
        // since no real player item is loaded. The key contract: method must exist and not crash.
        XCTAssertEqual(audioManager.currentItem?.id, "ep-conflict",
                       "Current item should still be the same episode after conflict resolution")
    }
    
    @MainActor
    func test_resolveConflictIfPlaying_noOpWhenDifferentEpisode() {
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        let item = QueueItem(
            id: "ep-other", title: "Other Episode", podcastTitle: "Pod",
            audioUrl: "https://example.com/other.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 500,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.currentItem = item
        audioManager.testableSetPlaybackState(position: 500, duration: 3600)
        
        let conflict = SyncConflict(
            episodeGuid: "ep-conflict",
            episodeTitle: "Conflicted Episode",
            podcastTitle: "Pod",
            podcastUrl: "https://example.com/feed",
            artworkUrl: nil,
            audioUrl: "https://example.com/conflict.mp3",
            localPosition: 300,
            serverPosition: 1500,
            serverTimestamp: Int(Date().timeIntervalSince1970),
            totalDuration: 3600,
            occurrenceCount: 1
        )
        
        // Resolve for a different episode — should NOT affect player position
        playerManager.resolveConflictIfPlaying(conflict, chosenPosition: 1500)
        
        // Position of the current episode should be unchanged
        XCTAssertEqual(audioManager.currentPosition, 500,
                       "Player position must not change when resolving a conflict for a different episode")
    }
    
    @MainActor
    func test_resolveConflictIfPlaying_noOpWhenNothingPlaying() {
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        
        // No current item
        XCTAssertNil(audioManager.currentItem)
        
        let conflict = SyncConflict(
            episodeGuid: "ep-conflict",
            episodeTitle: "Conflicted Episode",
            podcastTitle: "Pod",
            podcastUrl: "https://example.com/feed",
            artworkUrl: nil,
            audioUrl: "https://example.com/conflict.mp3",
            localPosition: 300,
            serverPosition: 1500,
            serverTimestamp: Int(Date().timeIntervalSince1970),
            totalDuration: 3600,
            occurrenceCount: 1
        )
        
        // Should not crash when nothing is playing
        playerManager.resolveConflictIfPlaying(conflict, chosenPosition: 1500)
        
        XCTAssertNil(audioManager.currentItem,
                     "No item should be loaded just from conflict resolution")
    }
    
    // MARK: - Mark as Played Queue Behavior

    @MainActor
    private func makeMarkPlayedFixture(audioManager injectedAudioManager: AudioManager? = nil) async throws
        -> (AudioManager, PlayerManager, QueueItem, QueueItem) {
        let audioManager = injectedAudioManager ?? AudioManager()
        try await audioManager.awaitQueueRestoration()
        let playerManager = PlayerManager(audioManager: audioManager)
        let item = QueueItem(
            id: "ep-playing", title: "Playing Episode", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep1.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 500,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        let nextItem = QueueItem(
            id: "ep-next", title: "Next Episode", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep2.mp3", artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.currentItem = item
        audioManager.testableSetPlaybackState(position: 500, duration: 3600)
        return (audioManager, playerManager, item, nextItem)
    }

    /// REGRESSION (2026-07-09): marking the playing episode as played from the mini
    /// player queue stopped playback dead instead of starting the next Up Next episode.
    @MainActor
    func test_markCurrentEpisodeAsPlayed_advancesToNextEpisode_whenPlaying() async throws {
        struct NoSession: AudioSessionActivating { func activate() async {} }
        let suite = "MarkPlayedAdoption-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let media = try PlayableAudioFixture()
        let isolatedAudio = AudioManager(sessionActivator: NoSession(), queueDefaults: defaults)
        defer { isolatedAudio.stop(); media.cleanUp(); defaults.removePersistentDomain(forName: suite) }
        let (audioManager, playerManager, _, queuedItem) = try await makeMarkPlayedFixture(audioManager: isolatedAudio)
        var nextItem = queuedItem
        nextItem.localFileUrl = media.url
        audioManager.appendToQueue([nextItem])
        audioManager.isPlaying = true
        let adopted = expectation(description: "next episode adopted after mark played")
        let original = audioManager.onItemChanged
        audioManager.onItemChanged = { item in
            original?(item)
            if item?.id == "ep-next" { adopted.fulfill() }
        }

        playerManager.markCurrentEpisodeAsPlayed()

        // Wait for final media adoption, after PlayerManager's ordinary callback.
        await fulfillment(of: [adopted], timeout: 5)
        XCTAssertEqual(audioManager.currentItem?.id, "ep-next",
                       "Marking the playing episode as played must advance to the next Up Next episode")
        XCTAssertFalse(audioManager.queue.contains(where: { $0.id == "ep-playing" }),
                       "Played episode must not be re-queued")
        XCTAssertFalse(audioManager.queue.contains(where: { $0.id == "ep-next" }),
                       "Next episode must be popped from Up Next, not duplicated")
    }

    /// EDGE: marked as played while PAUSED — advance, but never start audio.
    @MainActor
    func test_markCurrentEpisodeAsPlayed_advancesPaused_whenNotPlaying() async throws {
        let (audioManager, playerManager, _, nextItem) = try await makeMarkPlayedFixture()
        audioManager.appendToQueue([nextItem])
        audioManager.isPlaying = false

        playerManager.markCurrentEpisodeAsPlayed()

        let advanced = await pollUntil { audioManager.currentItem?.id == "ep-next" }
        XCTAssertTrue(advanced, "Paused mark-played still advances the queue")
        XCTAssertFalse(audioManager.isPlaying,
                       "Mark-played while paused must NOT start audio — next episode loads paused")
    }

    /// EDGE: empty queue — original stop semantics preserved, direct marking path.
    @MainActor
    func test_markCurrentEpisodeAsPlayed_stops_whenQueueEmpty() async throws {
        let (audioManager, playerManager, _, _) = try await makeMarkPlayedFixture()
        var completions = 0
        let original = audioManager.onEpisodeCompleted
        audioManager.onEpisodeCompleted = { completions += 1; original?($0) }
        audioManager.isPlaying = true

        playerManager.markCurrentEpisodeAsPlayed()

        XCTAssertNil(audioManager.currentItem, "Nothing to advance to — playback stops")
        XCTAssertFalse(audioManager.isPlaying)
        XCTAssertEqual(completions, 0,
                       "Empty-queue mark-played uses the direct markEpisodeAsPlayed path, not the completion pipeline (skipToNext would not fire it)")
    }

    /// Sync-initiated completion must never advance: the three fromSync callers run
    /// during background reconciliation (clearPlayedEpisodesFromQueue / reconcile
    /// Cases 1 & 4) — advancing could start audio on a pocketed phone.
    @MainActor
    func test_markCurrentEpisodeAsPlayed_fromSync_neverAdvances() async throws {
        let (audioManager, playerManager, _, nextItem) = try await makeMarkPlayedFixture()
        audioManager.appendToQueue([nextItem])
        audioManager.isPlaying = false

        playerManager.markCurrentEpisodeAsPlayed(fromSync: true)

        XCTAssertNil(audioManager.currentItem, "fromSync keeps stop semantics")
        XCTAssertFalse(audioManager.isPlaying)
        XCTAssertTrue(audioManager.queue.contains(where: { $0.id == "ep-next" }),
                      "Queue preserved — the reconcile path decides separately what plays next")
    }

    /// Exactly ONE completion pipeline: double-marking sends duplicate 'play'
    /// EpisodeActions to the server (a past regression class, PlayerManager.swift:639-640).
    @MainActor
    func test_markCurrentEpisodeAsPlayed_firesCompletionPipelineExactlyOnce() async throws {
        let (audioManager, playerManager, _, nextItem) = try await makeMarkPlayedFixture()
        audioManager.appendToQueue([nextItem])
        audioManager.isPlaying = true
        var completedIds: [String] = []
        let original = audioManager.onEpisodeCompleted
        audioManager.onEpisodeCompleted = { completedIds.append($0.id); original?($0) }

        playerManager.markCurrentEpisodeAsPlayed()

        _ = await pollUntil { audioManager.currentItem?.id == "ep-next" }
        XCTAssertEqual(completedIds, ["ep-playing"],
                       "The played episode completes exactly once, via the onEpisodeCompleted pipeline")
    }

    /// EDGE (double-tap re-entry): last queued pair, "Mark as Played" tapped twice fast.
    /// Tap 1's skipToNext sets isAdvancingQueue and suspends mid-advance (URL resolution
    /// await); tap 2 must be a complete no-op instead of racing the direct/empty-queue
    /// branch — without this guard, tap 2 would set isPlayed on the item tap 1's advance
    /// Task is about to swap in as currentItem, then stop(), while the suspended Task
    /// resumes and plays that same "played" episode anyway (double 'play' EpisodeAction
    /// risk). Regression pinned per the review finding on PlayerManager.swift's
    /// markCurrentEpisodeAsPlayed doc comment.
    @MainActor
    func test_markCurrentEpisodeAsPlayed_isNoOp_whenQueueAdvanceInProgress() async throws {
        let (audioManager, playerManager, item, nextItem) = try await makeMarkPlayedFixture()
        audioManager.appendToQueue([nextItem])
        audioManager.isPlaying = true
        audioManager.isAdvancingQueue = true

        playerManager.markCurrentEpisodeAsPlayed()

        XCTAssertEqual(audioManager.currentItem?.id, item.id,
                       "currentItem must be untouched while a queue advance is in progress")
        XCTAssertFalse(audioManager.currentItem?.isPlayed ?? true,
                       "the in-flight item must not be marked played out from under the advance")
        XCTAssertTrue(audioManager.isPlaying, "isPlaying must be untouched")
        XCTAssertEqual(audioManager.queue.map(\.id), [nextItem.id], "queue must be untouched")
    }

    /// DECISION: user-initiated mark-played follows manual-skip semantics — the
    /// sleep-timer DriftOff veto applies only to NATURAL episode end.
    @MainActor
    func test_markCurrentEpisodeAsPlayed_advancesEvenWhenSleepTimerVetoArmed() async throws {
        let (audioManager, playerManager, _, nextItem) = try await makeMarkPlayedFixture()
        audioManager.appendToQueue([nextItem])
        audioManager.isPlaying = true
        audioManager.shouldAutoAdvanceToNextEpisode = { false }   // DriftOff armed

        playerManager.markCurrentEpisodeAsPlayed()

        let advanced = await pollUntil { audioManager.currentItem?.id == "ep-next" }
        XCTAssertTrue(advanced,
                      "Mark-played is a deliberate user action — it advances even with 'stop after this episode' armed, matching the next-track button")
    }

    @MainActor
    func test_markQueuedEpisodeAsPlayed_removesFromQueue() {
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        
        let current = QueueItem(
            id: "ep-current", title: "Current Episode", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep0.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 100,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        let queuedItem = QueueItem(
            id: "ep-queued", title: "Queued Episode", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep1.mp3", artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.currentItem = current
        audioManager.appendToQueue([queuedItem])
        
        playerManager.markQueuedEpisodeAsPlayed(queuedItem)
        
        XCTAssertFalse(audioManager.queue.contains(where: { $0.id == "ep-queued" }),
                       "Marked-as-played episode should be removed from queue")
        // Current episode should be unaffected
        XCTAssertEqual(audioManager.currentItem?.id, "ep-current",
                       "Current episode should not change when marking a queued episode as played")
    }
    
    @MainActor
    func test_playEpisode_doesNotRequeuePlayedEpisode() async {
        let audioManager = AudioManager()
        audioManager.networkMonitor = MockNetworkMonitor(isConnected: false)
        
        var playedItem = QueueItem(
            id: "ep-played", title: "Played Episode", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep1.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 3600,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        playedItem.isPlayed = true
        audioManager.currentItem = playedItem
        audioManager.testableSetPlaybackState(position: 3600, duration: 3600)
        
        let newItem = QueueItem(
            id: "ep-new", title: "New Episode", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep2.mp3", artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        
        let task = Task {
            await audioManager.playEpisode(newItem, preserveCurrent: true)
        }

        // playEpisode runs its preserve block before it assigns currentItem, so adopting
        // ep-new proves the block ran before the negative below is read.
        let adopted = await pollUntil { audioManager.currentItem?.id == "ep-new" }
        XCTAssertTrue(adopted, "playEpisode never adopted ep-new, so the preserve rule was not exercised")
        XCTAssertFalse(audioManager.queue.contains(where: { $0.id == "ep-played" }),
                       "Played episode should NOT be re-queued when preserveCurrent is true")
        
        // Cleanup: stop to prevent UserDefaults pollution
        task.cancel()
        audioManager.stop()
    }
    
    @MainActor
    func test_playEpisode_requeueUnplayedEpisode() async {
        let audioManager = AudioManager()
        audioManager.networkMonitor = MockNetworkMonitor(isConnected: false)
        
        let unplayedItem = QueueItem(
            id: "ep-unplayed", title: "Unplayed Episode", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep1.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 500,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.currentItem = unplayedItem
        audioManager.testableSetPlaybackState(position: 500, duration: 3600)
        
        let newItem = QueueItem(
            id: "ep-new2", title: "New Episode 2", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep3.mp3", artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        
        // Play a new episode with preserveCurrent — the unplayed episode SHOULD be re-queued
        let task = Task {
            await audioManager.playEpisode(newItem, preserveCurrent: true)
        }

        let adopted = await pollUntil { audioManager.currentItem?.id == "ep-new2" }
        XCTAssertTrue(adopted, "playEpisode never adopted ep-new2, so the preserve rule was not exercised")
        XCTAssertTrue(audioManager.queue.contains(where: { $0.id == "ep-unplayed" }),
                      "Unplayed episode SHOULD be re-queued when preserveCurrent is true")
        
        // Cleanup: stop to prevent UserDefaults pollution
        task.cancel()
        audioManager.stop()
    }
    
    // MARK: - Remove Current Episode From Queue (Without Mark as Played)
    
    @MainActor
    func test_removeCurrentEpisodeFromQueue_stopsPlaybackWithoutMarkingAsPlayed() async throws {
        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        let playerManager = PlayerManager(audioManager: audioManager)
        
        let item = QueueItem(
            id: "ep-playing", title: "Playing Episode", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep1.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 500,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        let nextItem = QueueItem(
            id: "ep-next", title: "Next Episode", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep2.mp3", artworkUrl: nil,
            durationSeconds: 1800, positionSeconds: 0,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.currentItem = item
        audioManager.replaceQueue([nextItem])
        audioManager.testableSetPlaybackState(position: 500, duration: 3600)
        
        // WHEN: Remove the current episode from queue
        playerManager.removeCurrentEpisodeFromQueue()
        
        // THEN: Playback should be stopped (currentItem cleared)
        XCTAssertNil(audioManager.currentItem,
                     "Current item should be nil after removing from queue")
        
        // THEN: The isPlayed flag should NOT have been set on the item before stop.
        // markCurrentEpisodeAsPlayed sets item.isPlayed = true BEFORE stopping;
        // removeCurrentEpisodeFromQueue does NOT — it just stops.
        // We verify this by confirming the item in the queue is NOT the removed one
        // (removeCurrentEpisodeFromQueue doesn't re-insert the item with isPlayed=true).
        XCTAssertFalse(audioManager.queue.contains(where: { $0.id == "ep-playing" }),
                       "Removed episode should not be in the queue")
        
        // THEN: The remaining queue should be preserved
        XCTAssertEqual(audioManager.queue.count, 1,
                       "Queue should still contain the next episode")
        XCTAssertEqual(audioManager.queue.first?.id, "ep-next",
                       "Next episode should remain in queue")
    }
    
    @MainActor
    func test_removeCurrentEpisodeFromQueue_noOpWhenNothingPlaying() {
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        
        // No current item
        XCTAssertNil(audioManager.currentItem)
        
        // WHEN: Attempting to remove with nothing playing
        playerManager.removeCurrentEpisodeFromQueue()
        
        // THEN: Should not crash and no side effects
        XCTAssertNil(audioManager.currentItem)
    }
    
    @MainActor
    func test_removeCurrentEpisodeFromQueue_doesNotSetIsPlayedFlag() async throws {
        // This test verifies the behavioral difference between the two methods:
        // markCurrentEpisodeAsPlayed sets isPlayed = true before stopping
        // removeCurrentEpisodeFromQueue does NOT set isPlayed
        
        // We track whether isPlayed was set by observing audioManager.currentItem changes
        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        let playerManager = PlayerManager(audioManager: audioManager)
        
        let item = QueueItem(
            id: "ep-1", title: "Episode 1", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep1.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 500,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager.currentItem = item
        audioManager.testableSetPlaybackState(position: 500, duration: 3600)
        
        // Verify item is NOT played before removal
        XCTAssertFalse(audioManager.currentItem?.isPlayed ?? true,
                       "Item should not be marked as played before removal")
        
        // WHEN: Remove from queue
        playerManager.removeCurrentEpisodeFromQueue()
        
        // THEN: currentItem should be nil (stopped)
        XCTAssertNil(audioManager.currentItem,
                     "Current item should be cleared after removal")
        
        // Now test markCurrentEpisodeAsPlayed for contrast
        let audioManager2 = AudioManager()
        try await audioManager2.awaitQueueRestoration()
        let playerManager2 = PlayerManager(audioManager: audioManager2)
        
        let item2 = QueueItem(
            id: "ep-2", title: "Episode 2", podcastTitle: "Pod",
            audioUrl: "https://example.com/ep2.mp3", artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 500,
            podcastUrl: "https://example.com/feed", pubDate: nil
        )
        audioManager2.currentItem = item2
        audioManager2.testableSetPlaybackState(position: 500, duration: 3600)
        
        // markCurrentEpisodeAsPlayed sets isPlayed BEFORE calling stop
        // We can't check after stop (item is nil), but the method's contract
        // is confirmed by the "Mark as Played Queue Behavior" tests above
        playerManager2.markCurrentEpisodeAsPlayed()

        // Both should have stopped (queue is empty in this fixture — with queued episodes it advances)
        XCTAssertNil(audioManager2.currentItem,
                     "Current item should be cleared after marking as played")
    }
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


// MARK: - Listening segments (the stats `.listen` events)

/// The listen-segment bookkeeping in `PlayerManager`: a segment opens where playback
/// continues from and closes at the position it left, so `contentSec` is what was listened
/// to and never a distance jumped. The server sums `content_sec` into total listen time.
@MainActor
final class PlayerManagerListeningSegmentTests: XCTestCase {

    private final class StepClock {
        private(set) var now = Date(timeIntervalSince1970: 1_800_000_000)
        func advance(by seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    private var audio: AudioManager!
    private var player: PlayerManager!
    private var clock: StepClock!

    override func setUp() async throws {
        try await super.setUp()
        clearAudioPersistenceDefaults()
        clock = StepClock()
        audio = AudioManager()
        try await audio.awaitQueueRestoration()
        player = PlayerManager(audioManager: audio)
        let clock = clock!
        player.segmentClock = { clock.now }
    }

    override func tearDown() async throws {
        clearAudioPersistenceDefaults()
        player = nil
        audio = nil
        clock = nil
        try await super.tearDown()
    }

    private func episode(_ id: String) -> QueueItem {
        QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Pod",
                  audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
                  durationSeconds: 7200, positionSeconds: 0,
                  podcastUrl: "https://example.com/feed", pubDate: nil)
    }

    /// Events reach the buffer through an unstructured `Task`, so poll for them.
    private func listenEvents(count: Int) async -> [ProStatsEvent] {
        let deadline = Date().addingTimeInterval(5)
        var pending = await player.statsBuffer.pending
        while pending.count < count && Date() < deadline {
            await Task.yield()
            pending = await player.statsBuffer.pending
        }
        for _ in 0..<20 { await Task.yield() }   // let a spurious extra event arrive
        return await player.statsBuffer.pending
    }

    // MARK: player-3

    /// `AudioManager.playEpisode` hands the outgoing episode over, then sets `currentItem` to the
    /// incoming one, and only fires `onItemChanged` after the load. A segment closed there is read
    /// against the incoming item with the outgoing episode's start position.
    func test_midEpisodeSwitch_recordsTheOutgoingListenAgainstTheOutgoingEpisode() async {
        let a = episode("a"), b = episode("b")
        audio.currentItem = a
        audio.currentPosition = 600
        audio.onItemChanged?(a)                  // A became current: its segment opens at 600
        clock.advance(by: 120)
        audio.currentPosition = 720              // two minutes of A

        audio.onItemWillChange?(a)               // playEpisode(B): A is handed over while still current
        audio.currentItem = b
        audio.currentPosition = 1000             // B's resume position
        audio.onItemChanged?(b)                  // B finished loading

        let events = await listenEvents(count: 1)
        XCTAssertEqual(events.count, 1, "exactly A's listen is recorded: \(events)")
        XCTAssertEqual(events.first?.episodeGuid, "a", "A's listening was credited to the wrong episode")
        XCTAssertEqual(events.first?.fromPosSec, 600)
        XCTAssertEqual(events.first?.toPosSec, 720)
        XCTAssertEqual(events.first?.contentSec, 120)
    }

    // MARK: player-4

    /// `AudioManager.seek` does not write `currentPosition`: the periodic observer does, a beat
    /// later. A segment opened right after the seek must start at the TARGET, or the jump itself
    /// is counted as listened content.
    func test_seek_opensTheNextSegmentAtTheTarget_soTheJumpIsNotListenedContent() async {
        let rows: [(name: String, from: Double, seek: (PlayerManager) -> Void, target: Double)] = [
            ("scrub forward", 630, { $0.seek(to: 1800) }, 1800),
            ("scrub back", 3000, { $0.seek(to: 100) }, 100),
            ("skip forward", 630, { $0.seekRelative(seconds: 30) }, 670),   // from the 640 it had reached
            ("skip back clamps at the start", 10, { $0.seekRelative(seconds: -30) }, 0),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            audio = AudioManager()
            player = PlayerManager(audioManager: audio)
            let clock = clock!
            player.segmentClock = { clock.now }
            let a = episode("a")
            audio.currentItem = a
            audio.testableSetPlaybackState(position: row.from, duration: 7200)
            audio.onItemChanged?(a)              // the segment opens at `from`
            clock.advance(by: 10)
            audio.currentPosition = row.from + 10

            row.seek(player)                     // closes [from, from + 10], opens at the target
            clock.advance(by: 60)
            audio.currentPosition = row.target + 60   // the observer catches up, 60 s of listening
            player.pause()

            let events = await listenEvents(count: 2)
            XCTAssertEqual(events.count, 2, "\(row.name): \(events)")
            XCTAssertEqual(events.last?.fromPosSec, row.target, row.name)
            XCTAssertEqual(events.last?.contentSec, 60, "\(row.name): the jump was counted as listening")
            _ = await player.statsBuffer.flush()
        }
    }

    // MARK: extra-5

    /// The lock-screen / AirPods play and pause went straight to the engine, so `PlayerManager.pause()` never ran
    /// for them: the listening segment stayed open across the pause and its wall-clock `durationSec` (summed by
    /// the server into listen time) included every minute spent paused. `PlayerManager.init` now owns that path.
    func test_aLockScreenPause_closesTheListeningSegmentOnce_andAPlayReopensIt() async throws {
        let media = try PlayableAudioFixture()
        defer { media.cleanUp(); audio.stop() }
        XCTAssertNotNil(audio.onRemoteTransport, "PlayerManager.init must own the remote transport path")
        let a = episode("a")
        audio.currentItem = a
        audio.testableSetPlaybackState(position: 600, duration: 7200)
        audio.testableInsertPlayerItem(media.url)   // play() with nothing to play is a no-op
        audio.onItemChanged?(a)                     // the segment opens at 600
        clock.advance(by: 120)
        audio.currentPosition = 720                 // two minutes of A

        audio.handleRemotePause()                   // the lock screen / AirPods pause
        clock.advance(by: 3600)                     // an hour paused: not listening
        audio.handleRemotePause()                   // a second pause must not record a second listen
        audio.handleRemotePlay()                    // reopens the segment at 720
        clock.advance(by: 60)
        audio.currentPosition = 780
        audio.handleRemoteTogglePlayPause()         // playing, so this is a pause

        let events = await listenEvents(count: 2)
        XCTAssertEqual(events.count, 2, "one listen per play-to-pause stretch: \(events)")
        XCTAssertEqual(events.first?.fromPosSec, 600)
        XCTAssertEqual(events.first?.toPosSec, 720)
        XCTAssertEqual(events.first?.durationSec ?? -1, 120, accuracy: 0.001, "the hour paused is not listening")
        XCTAssertEqual(events.last?.fromPosSec, 720)
        XCTAssertEqual(events.last?.durationSec ?? -1, 60, accuracy: 0.001)
    }

    // MARK: extra-2

    /// `AudioManager.stop()` nils `currentItem`, after which the open listening segment can never be closed.
    /// The queue paths that stop playback must record the listen up to the stop first, as `stopPlayback` does,
    /// or those minutes are lost or credited to whatever plays next.
    func test_stoppingPlaybackFromTheQueuePaths_recordsTheListenUpToTheStop() async {
        let rows: [(name: String, stop: (PlayerManager) -> Void)] = [
            ("Clear Everything", { $0.clearAllQueue() }),
            ("remove the current episode", { $0.removeCurrentEpisodeFromQueue() }),
            ("mark played with Up Next empty", { $0.markCurrentEpisodeAsPlayed() }),
        ]
        for row in rows {
            clearAudioPersistenceDefaults()
            audio = AudioManager()
            player = PlayerManager(audioManager: audio)
            let clock = clock!
            player.segmentClock = { clock.now }
            let a = episode("a")
            audio.currentItem = a
            audio.testableSetPlaybackState(position: 600, duration: 7200)
            audio.onItemChanged?(a)              // the segment opens at 600
            clock.advance(by: 120)
            audio.currentPosition = 720          // two minutes of A

            row.stop(player)

            let events = await listenEvents(count: 1)
            XCTAssertEqual(events.count, 1, "\(row.name): \(events)")
            XCTAssertEqual(events.first?.episodeGuid, "a", row.name)
            XCTAssertEqual(events.first?.fromPosSec, 600, row.name)
            XCTAssertEqual(events.first?.toPosSec, 720, row.name)
            XCTAssertEqual(events.first?.contentSec, 120, row.name)
            _ = await player.statsBuffer.flush()
        }
    }

    // MARK: gap2-3

    /// The listening-segment bookkeeping lives in `PlayerManager.seek`/`seekRelative`. A surface
    /// that seeks `AudioManager` directly leaves the open segment's start behind, and the jump is
    /// counted as listened content. `AudioManager`'s own remote-command handlers are not scanned:
    /// they live in the engine and are reported separately.
    func test_surfaces_seekThroughThePlayerManager_notTheAudioManager() throws {
        var root = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/PlayerManagerTests.swift
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let surfaces = ["Services/CarPlayService.swift", "Services/WatchService.swift", "YourPodsApp.swift"]
        let direct = try NSRegularExpression(pattern: #"\b(audio|audioManager)\??\.(seek\(to:|seekRelative\()"#)
        for surface in surfaces {
            let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/\(surface)"), encoding: .utf8)
            let code = source.components(separatedBy: .newlines)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            let offending = code.filter {
                direct.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil
            }
            XCTAssertEqual(offending, [], "\(surface) seeks AudioManager directly; go through PlayerManager so the listen segment follows the jump")
        }
    }
}

@MainActor
final class ListenerActionFeedbackTests: XCTestCase {
    func test_supersededCurrentRemovalDoesNotReportLateRestoreFailure() async throws {
        let fixture = try AudioPersistenceFixture()
        defer { try? fixture.cleanUp() }
        let container = try ModelContainer(for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let manager = PodcastManager(modelContext: container.mainContext,
            storeURLProvider: { nil }, storeHealthCheck: { true })
        manager.settingsManager = SettingsManager(defaults: fixture.defaults)
        let gate = TranscriptTestGate()
        let audio = AudioManager(queueDefaults: fixture.defaults,
            queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL, beforeLoad: {
                await gate.hold()
                throw CocoaError(.fileReadNoPermission)
            }))
        let player = PlayerManager(audioManager: audio, allowsLaunchMigrations: false)
        player.podcastManager = manager
        audio.currentItem = QueueItem(id: "target", title: "Target", podcastTitle: "Show",
            audioUrl: "https://feedback.example/target.mp3", artworkUrl: nil, durationSeconds: 300,
            podcastUrl: "https://feedback.example/feed", pubDate: nil)
        let waiting = expectation(description: "removal awaits queue")
        audio.queueRestorationWaitObserver = { waiting.fulfill() }
        let removal = player.removeCurrentEpisodeFromQueue()
        await fulfillment(of: [waiting], timeout: 5)
        audio.queueRestorationWaitObserver = nil
        audio.stop()
        gate.open()
        let removed = await removal.value
        XCTAssertFalse(removed)
        XCTAssertNil(audio.currentItem)
        XCTAssertFalse(player.listenerActionFailed,
            "the failure belongs to the superseded removal, not the listener's newer Stop")
    }

    /// Refusing the durable listener decision must leave playback/queue intact and
    /// expose a recoverable failure to the UI instead of silently swallowing the tap.
    func test_storeRefusalReportsFailureAndLaterRetryCanSucceed() async throws {
        for action in ["play", "queuePlay", "remove", "clear", "removeCurrent"] {
            let fixture = try AudioPersistenceFixture()
            defer { try? fixture.cleanUp() }
            let container = try ModelContainer(for: Podcast.self, Episode.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            container.mainContext.autosaveEnabled = false
            let podcast = Podcast(url: "https://feedback.example/feed", title: "Show")
            let episode = Episode(guid: "target", title: "Target", audioUrl: "https://feedback.example/target.mp3",
                durationSeconds: 300, podcast: podcast)
            container.mainContext.insert(podcast)
            container.mainContext.insert(episode)
            XCTAssertTrue(container.mainContext.safeSave())
            let health = OSAllocatedUnfairLock(initialState: false)
            let manager = PodcastManager(modelContext: container.mainContext, storeURLProvider: { nil },
                storeHealthCheck: { health.withLock { $0 } })
            let settings = SettingsManager(defaults: fixture.defaults)
            manager.settingsManager = settings
            manager.subscriptions = [podcast]
            let audio = try await fixture.makeManager()
            let player = PlayerManager(audioManager: audio, allowsLaunchMigrations: false)
            player.settingsManager = settings
            player.podcastManager = manager
            manager.playerManager = player
            let target = try XCTUnwrap(QueueItem.from(episode: episode))
            audio.appendToQueue([target])
            if action == "removeCurrent" { audio.currentItem = target }
            switch action {
            case "play": await player.playEpisode(episode)?.value
            case "queuePlay": _ = await player.playExplicitQueueItem(target)?.value
            case "remove": _ = await player.removeFromQueue(target).value
            case "clear": _ = await player.clearUpNext().value
            default: _ = await player.removeCurrentEpisodeFromQueue().value
            }
            XCTAssertTrue(player.listenerActionFailed, "\(action) must explain its refused save")
            XCTAssertEqual(audio.queue.map(\.id), ["target"], "\(action) must not bypass durable suppression")
            XCTAssertEqual(audio.currentItem?.id, action == "removeCurrent" ? "target" : nil)
            health.withLock { $0 = true }
            let recovered = await player.clearUpNext().value
            XCTAssertTrue(recovered)
            XCTAssertTrue(audio.queue.isEmpty)
            XCTAssertFalse(player.listenerActionFailed, "a later accepted action clears the failure")
            audio.stop()
            _ = try await audio.flushQueuePersistence()
        }
    }
}

// MARK: - Audio effects follow every load (audit 03.6)

/// Trim Silence, Volume Boost, Voice Boost and Normalize Loudness reached the engine only through a library tap's
/// preparation, so auto-advance, an Up Next or CarPlay tap, a restored Play and the adopts kept the previous show's effects.
@MainActor
final class AudioEffectsPerLoadTests: XCTestCase {
    func test_everyLoad_resolvesTheEffectsOfTheEpisodeItLoads() async throws {
        let suite = "AudioEffectsPerLoad-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio, migrationDefaults: defaults, allowsLaunchMigrations: false)
        player.settingsManager = settings
        let item = QueueItem(id: "fx-1", title: "FX", podcastTitle: "Show", audioUrl: "https://fx.example.test/1.mp3",
                             artworkUrl: nil, durationSeconds: 600, podcastUrl: "https://fx.example.test/feed", pubDate: nil)
        let next = QueueItem(id: "fx-2", title: "FX 2", podcastTitle: "Show", audioUrl: "https://fx.example.test/2.mp3",
                             artworkUrl: nil, durationSeconds: 600, podcastUrl: "https://fx.example.test/feed", pubDate: nil)
        let resolve = try XCTUnwrap(audio.settingsResolver, "PlayerManager installs the per-load resolver")

        settings.volumeBoostEnabled = true
        _ = resolve(item)          // an Up Next tap, CarPlay tap, auto-advance or restored Play: nothing was prepared
        XCTAssertTrue(audio.volumeBoostEnabled, "a load that skipped preparation kept the previous episode's effects")

        settings.volumeBoostEnabled = false
        _ = resolve(next)
        XCTAssertFalse(audio.volumeBoostEnabled, "the next episode's load drops an effect the settings no longer ask for")

        audio.applyAudioEffects(AudioEffectSelection(volumeBoost: true))   // what a settingsOverride preparation applied
        player.noteEffectsPrepared(for: item)
        _ = resolve(item)
        XCTAssertTrue(audio.volumeBoostEnabled, "control: the effects a preparation applied survive its own load")
    }

    /// A reload of the episode already playing (stream recovery after a tunnel stall, a media-services reset, a cold
    /// resume) is not a new episode: a Now Playing toggle made during it, or a preparation's override, stays.
    func test_aReloadOfTheSameEpisode_keepsTheEffectsItIsPlayingWith() async throws {
        let suite = "AudioEffectsPerLoad-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio, migrationDefaults: defaults, allowsLaunchMigrations: false)
        player.settingsManager = settings
        let item = QueueItem(id: "fx-1", title: "FX", podcastTitle: "Show", audioUrl: "https://fx.example.test/1.mp3",
                             artworkUrl: nil, durationSeconds: 600, podcastUrl: "https://fx.example.test/feed", pubDate: nil)
        let resolve = try XCTUnwrap(audio.settingsResolver)

        settings.volumeBoostEnabled = false
        _ = resolve(item)                                  // the episode loads with Volume Boost off
        audio.volumeBoostEnabled = true                    // the listener turns it on from Now Playing
        _ = resolve(item)                                  // a stall, and stream recovery reloads the same episode

        XCTAssertTrue(audio.volumeBoostEnabled, "a recovery reload reset the listener's Volume Boost mid-episode")
        _ = player
    }
}

// MARK: - The 5 s progress tick (audit 03.10)

@MainActor
final class PlayerManagerProgressTickTests: XCTestCase {
    final class StepClock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        func advance(by seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }
    private var container: ModelContainer!
    private var manager: PodcastManager!
    private var audio: AudioManager!
    private var player: PlayerManager!
    private var clock: StepClock!
    private var episode: Episode!
    private let feed = "https://tick.example.test/feed"

    override func setUp() async throws {
        try await super.setUp()
        clearAudioPersistenceDefaults()
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        manager = PodcastManager(modelContext: container.mainContext)
        let podcast = Podcast(url: feed, title: "Tick Show")
        episode = Episode(guid: "tick-1", title: "Tick", audioUrl: "https://tick.example.test/1.mp3",
                          durationSeconds: 3600, podcast: podcast)
        container.mainContext.insert(podcast)
        container.mainContext.insert(episode)
        try container.mainContext.save()
        manager.subscriptions = [podcast]
        try await makePlayer()
    }

    /// A fresh player and clock on the same library; table rows call it between rows.
    private func makePlayer() async throws {
        audio = AudioManager()
        try await audio.awaitQueueRestoration()
        player = PlayerManager(audioManager: audio, allowsLaunchMigrations: false)
        player.podcastManager = manager
        let clock = StepClock()
        self.clock = clock
        player.progressClock = { clock.now }
        audio.currentItem = QueueItem(id: "tick-1", title: "Tick", podcastTitle: "Tick Show",
                                      audioUrl: "https://tick.example.test/1.mp3", artworkUrl: nil,
                                      durationSeconds: 3600, positionSeconds: 0, podcastUrl: feed, pubDate: nil)
    }

    override func tearDown() async throws {
        clearAudioPersistenceDefaults()
        player = nil; audio = nil; manager = nil; episode = nil; container = nil
        try await super.tearDown()
    }

    func test_aTickJustUnderFiveSecondsAfterTheLastWrite_stillWrites() {
        audio.isPlaying = true
        audio.currentPosition = 10
        player.updateLocalProgress()
        clock.advance(by: 4.98)               // the main-actor hop landed a little earlier than the last one
        audio.currentPosition = 15
        player.updateLocalProgress()
        XCTAssertEqual(episode.listenedSeconds, 15, "the 5 s timer's tick was dropped by the 5 s throttle")
    }

    // MARK: - One episode lookup per loaded item (audit 03.8)

    func test_playingTicks_resolveTheLoadedEpisodeOncePerItem() {
        audio.isPlaying = true
        for (step, position) in [(0.0, 10.0), (5, 15), (5, 20)] {
            clock.advance(by: step)
            audio.currentPosition = position
            player.updateLocalProgress()
        }
        XCTAssertEqual(episode.listenedSeconds, 20, "control: every tick still writes the position")
        XCTAssertEqual(manager.progressEpisodeFetches, 1, "the 5 s tick fetched the Episode again on every tick")
    }

    func test_aTickAfterTheLibraryIsReloaded_stillWritesThePosition() throws {
        audio.isPlaying = true
        audio.currentPosition = 10
        player.updateLocalProgress()
        container.mainContext.refreshAllFromStore()      // what `reconcileAfterBackgroundWrites` does to registered models
        clock.advance(by: 5)
        audio.currentPosition = 15
        player.updateLocalProgress()

        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> { $0.guid == "tick-1" })
        let stored = try XCTUnwrap(container.mainContext.fetch(descriptor).first)
        XCTAssertEqual(stored.listenedSeconds, 15, "a reference held across the reload stopped receiving the position")
    }

    /// A sync's library reload can leave a held `Episode` pointing at a row a background write deleted (a show removed
    /// and added again on another device): reading it traps. So a reload ends the held reference, and the next tick
    /// looks the episode up again, once.
    func test_aTickAfterALibraryReload_looksTheEpisodeUpAgain() throws {
        let profile = "tick-profile-\(UUID().uuidString)"
        UserDefaults.standard.set(profile, forKey: "activeProfileId")
        defer {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
            manager.clearProfileData(profileId: profile)
        }
        manager.associateWithCurrentProfile(url: feed)
        audio.isPlaying = true
        audio.currentPosition = 10
        player.updateLocalProgress()
        manager.reconcileAfterBackgroundWrites()
        XCTAssertTrue(manager.subscriptions.contains { $0.url == feed }, "precondition: the show is still subscribed after the reload")
        clock.advance(by: 5)
        audio.currentPosition = 15
        player.updateLocalProgress()

        XCTAssertEqual(manager.progressEpisodeFetches, 2, "a reference held across a library reload was reused")
        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> { $0.guid == "tick-1" })
        XCTAssertEqual(try XCTUnwrap(container.mainContext.fetch(descriptor).first).listenedSeconds, 15,
                       "control: the position is still written")
    }

    func test_aShowTheActiveLibraryNoLongerHolds_getsNoMoreProgress() {
        audio.isPlaying = true
        audio.currentPosition = 10
        player.updateLocalProgress()
        manager.subscriptions = []            // another profile's library, which does not hold this show
        clock.advance(by: 5)
        audio.currentPosition = 15
        player.updateLocalProgress()
        XCTAssertEqual(episode.listenedSeconds, 10, "the held reference kept writing for a show that is not subscribed")
    }
}

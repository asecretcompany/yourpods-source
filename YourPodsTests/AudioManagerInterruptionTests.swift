import XCTest
@testable import YourPods

// MARK: - Audio Session Interruption Tests

@MainActor
final class AudioManagerInterruptionTests: XCTestCase {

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

    func test_interruptionBegan_setsWasPlayingFlag() {
        // GIVEN: An AudioManager that is "playing" (isPlaying = true)
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1")
        // Simulate the isPlaying state without AVPlayer
        // Production only reaches isPlaying == true through play(), which sets
        // playback intent first — the rate observer mirrors the engine, it does
        // not express intent. Seed both, or this is an unreachable state.
        manager.setWantsPlaybackForTest(true)
        manager.isPlaying = true

        // WHEN: An interruption begins
        manager.testableHandleInterruption(began: true)

        // THEN: wasPlayingBeforeInterruption should be true
        XCTAssertTrue(manager.wasPlayingBeforeInterruption,
                      "Should record that playback was active before interruption")
        XCTAssertFalse(manager.isPlaying,
                       "Playback should be paused during interruption")
    }

    func test_interruptionBegan_doesNotSetFlagWhenPaused() {
        // GIVEN: An AudioManager that is paused
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1")
        manager.isPlaying = false

        // WHEN: An interruption begins while already paused
        manager.testableHandleInterruption(began: true)

        // THEN: wasPlayingBeforeInterruption should be false
        XCTAssertFalse(manager.wasPlayingBeforeInterruption,
                       "Should record that playback was NOT active before interruption")
    }

    func test_interruptionEnded_withShouldResume_whenWasPlaying() {
        // GIVEN: An AudioManager that was playing before an interruption
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1")
        // Production only reaches isPlaying == true through play(), which sets
        // playback intent first — the rate observer mirrors the engine, it does
        // not express intent. Seed both, or this is an unreachable state.
        manager.setWantsPlaybackForTest(true)
        manager.isPlaying = true
        manager.testableHandleInterruption(began: true)

        // WHEN: The interruption ends with shouldResume = true
        let willResume = manager.testableHandleInterruption(began: false, shouldResume: true)

        // THEN: Should indicate it will resume
        XCTAssertTrue(willResume,
                      "Should resume playback when system says shouldResume and we were playing")
        // Flag should be reset
        XCTAssertFalse(manager.wasPlayingBeforeInterruption,
                       "Flag should be reset after interruption ends")
    }

    func test_interruptionEnded_withShouldResume_whenWasPaused() {
        // GIVEN: An AudioManager that was paused before an interruption
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1")
        manager.isPlaying = false
        manager.testableHandleInterruption(began: true)

        // WHEN: The interruption ends with shouldResume = true
        let willResume = manager.testableHandleInterruption(began: false, shouldResume: true)

        // THEN: Should NOT resume (we weren't playing)
        XCTAssertFalse(willResume,
                       "Should NOT resume if we weren't playing before the interruption")
    }

    func test_interruptionEnded_withoutShouldResume_whenWasPlaying() {
        // GIVEN: An AudioManager that was playing before an interruption
        let manager = AudioManager()
        manager.currentItem = makeItem(id: "ep-1")
        // Production only reaches isPlaying == true through play(), which sets
        // playback intent first — the rate observer mirrors the engine, it does
        // not express intent. Seed both, or this is an unreachable state.
        manager.setWantsPlaybackForTest(true)
        manager.isPlaying = true
        manager.testableHandleInterruption(began: true)

        // WHEN: The interruption ends WITHOUT shouldResume
        let willResume = manager.testableHandleInterruption(began: false, shouldResume: false)

        // THEN: Should NOT resume (system didn't say to)
        XCTAssertFalse(willResume,
                       "Should NOT resume when system does not indicate shouldResume")
    }

    // MARK: - The owner hears what the interruption did

    /// An interruption pauses and resumes the engine without passing through `PlayerManager`, so the engine tells its owner
    /// what happened. One that ends with the player still paused is a pause that sticks: the owner pushes the final position
    /// then. Its start is not booked as a pause (Maps voice prompts interrupt every few minutes and usually resume by
    /// themselves), and an interruption of a player that was not playing paused nothing.
    func test_interruption_raisesTheOwnersBookkeepingEvents_table() {
        let rows: [(name: String, playing: Bool, endsResuming: Bool?, expected: [AudioManager.EngineTransportEvent])] = [
            ("playing; it ends and playback resumes by itself", true, true, [.interruptionBegan, .interruptionResumed]),
            ("playing; it ends with the player still paused", true, false, [.interruptionBegan, .interruptionEndedPaused]),
            ("EDGE: playing; it has begun and not yet ended", true, nil, [.interruptionBegan]),
            ("not playing; nothing was paused", false, false, []),
        ]
        for row in rows {
            let manager = AudioManager()
            manager.currentItem = makeItem(id: "ep-1")
            if row.playing {
                manager.setWantsPlaybackForTest(true)
                manager.isPlaying = true
            }
            var events: [AudioManager.EngineTransportEvent] = []
            manager.onEngineTransportEvent = { events.append($0) }

            manager.testableHandleInterruption(began: true)
            if let resuming = row.endsResuming {
                manager.testableHandleInterruption(began: false, shouldResume: resuming)
            }

            XCTAssertEqual(events, row.expected, row.name)
        }
    }

    // MARK: - A segment driver that means to be playing

    /// The handler records "was playing" and pauses on the engine's intent OR the segment driver's (the run player, during a
    /// topic's jump). With no driver, or one that says no, an ordinary episode behaves exactly as before. `pause()` stamps the
    /// playback clock, so `playbackObservedThisLaunch` is the witness that it ran.
    func test_interruptionBegan_consultsTheSegmentDriver_andAnOrdinaryEpisodeIsUnchanged() {
        let rows: [(wants: Bool, driver: Bool?, intends: Bool)] = [
            (false, nil, false), (true, nil, true),     // no driver: today's behaviour
            (false, false, false), (true, false, true), // a driver that says no changes nothing
            (false, true, true), (true, true, true),    // a driver that means to play counts
        ]
        for row in rows {
            let why = "wantsPlayback \(row.wants), driver \(String(describing: row.driver))"
            let manager = AudioManager()
            manager.currentItem = makeItem(id: "ep-1")
            manager.setWantsPlaybackForTest(row.wants)
            XCTAssertNil(manager.segmentDriverIntendsPlayback, "precondition: no driver is the default")
            manager.segmentDriverIntendsPlayback = row.driver.map { answer in { answer } }

            manager.testableHandleInterruption(began: true)

            XCTAssertEqual(manager.wasPlayingBeforeInterruption, row.intends, "was playing: \(why)")
            XCTAssertEqual(manager.playbackObservedThisLaunch, row.intends, "pause() ran exactly when playback was intended: \(why)")
            XCTAssertFalse(manager.wantsPlaybackForTest, "nothing intends playback during the interruption: \(why)")

            let resumes = manager.testableHandleInterruption(began: false, shouldResume: false)
            XCTAssertFalse(resumes, "no shouldResume, no resume: \(why)")
            XCTAssertFalse(manager.wasPlayingBeforeInterruption, "the flag is reset: \(why)")
        }
    }
}

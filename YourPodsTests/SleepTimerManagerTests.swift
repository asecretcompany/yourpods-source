import XCTest
@testable import YourPods

// File scope: shared by SleepTimerManagerTests and SleepTimerExtendedTests.
@MainActor final class TestClock { var now = Date(timeIntervalSinceReferenceDate: 0) }

/// Extended tests for SleepTimerManager — supplements the basic tests in YourPodsTests.swift
/// with callback behavior, edge cases, and multi-start scenarios.
@MainActor
final class SleepTimerExtendedTests: XCTestCase {
    
    // MARK: - Formatted Remaining Edge Cases
    
    func test_formattedRemaining_zero() {
        let timer = SleepTimerManager()
        timer.remainingSeconds = 0
        XCTAssertEqual(timer.formattedRemaining, "0:00")
    }
    
    func test_formattedRemaining_singleDigitSeconds() {
        let timer = SleepTimerManager()
        timer.remainingSeconds = 5
        XCTAssertEqual(timer.formattedRemaining, "0:05")
    }
    
    func test_formattedRemaining_exactMinute() {
        let timer = SleepTimerManager()
        timer.remainingSeconds = 60
        XCTAssertEqual(timer.formattedRemaining, "1:00")
    }
    
    func test_formattedRemaining_largeValue() {
        let timer = SleepTimerManager()
        timer.remainingSeconds = 3661 // 61 min 1 sec
        XCTAssertEqual(timer.formattedRemaining, "61:01")
    }
    
    // MARK: - Timer Callback
    
    func test_onTimerExpired_callbackFires() {
        let clock = TestClock()
        let timer = SleepTimerManager(now: { clock.now })
        var callbackFired = false
        timer.onTimerExpired = { callbackFired = true }
        
        timer.start(minutes: 1)
        clock.now += 60
        timer.tick()
        
        XCTAssertTrue(callbackFired, "onTimerExpired should fire when timer reaches 0")
        XCTAssertFalse(timer.isActive, "Timer should be inactive after expiry")
    }
    
    func test_stop_preventsCallbackFromFiring() {
        let clock = TestClock()
        let timer = SleepTimerManager(now: { clock.now })
        var callbackFired = false
        timer.onTimerExpired = { callbackFired = true }
        
        timer.start(minutes: 1)
        
        // Stop before it expires
        timer.stop()
        clock.now += 120
        timer.tick()
        
        XCTAssertFalse(callbackFired, "Callback should NOT fire after stop()")
    }
    
    // MARK: - Multiple Starts
    
    func test_consecutiveStarts_firstTimerCancelled() {
        let clock = TestClock()
        let timer = SleepTimerManager(now: { clock.now })
        var callbackCount = 0
        timer.onTimerExpired = { callbackCount += 1 }
        
        // Start and immediately override
        timer.start(minutes: 1)
        timer.start(minutes: 15) // Override — first timer's deadline should be gone
        clock.now += 61
        timer.tick()
        
        XCTAssertEqual(callbackCount, 0,
                       "First timer's callback should not fire after being overridden")
        XCTAssertTrue(timer.isActive, "Second timer should still be active")
        timer.stop()
    }
    
    // MARK: - Extend Edge Case
    
    func test_extend_largeAmount() {
        let timer = SleepTimerManager()
        timer.start(minutes: 5)
        timer.extend(minutes: 120)
        
        XCTAssertEqual(timer.remainingSeconds, 7500, "5 + 120 minutes = 7500 seconds")
        XCTAssertEqual(timer.selectedMinutes, 125)
        
        timer.stop()
    }
}

// MARK: - Extracted from YourPodsTests.swift

// MARK: - Sleep Timer Tests

/// Tests SleepTimerManager logic — start, stop, extend.
/// Timer callback and countdown are Timer-dependent, so we test state only.
@MainActor
final class SleepTimerManagerTests: XCTestCase {
    
    func test_start_setsActiveAndRemainingSeconds() {
        let timer = SleepTimerManager()
        timer.start(minutes: 15)
        
        XCTAssertTrue(timer.isActive, "Timer should be active after start")
        XCTAssertEqual(timer.remainingSeconds, 900, "15 minutes = 900 seconds")
        XCTAssertEqual(timer.selectedMinutes, 15)
        
        timer.stop()  // cleanup
    }
    
    func test_stop_resetsAllState() {
        let timer = SleepTimerManager()
        timer.start(minutes: 30)
        timer.stop()
        
        XCTAssertFalse(timer.isActive, "Timer should be inactive after stop")
        XCTAssertEqual(timer.remainingSeconds, 0)
        XCTAssertEqual(timer.selectedMinutes, 0)
    }
    
    func test_extend_addsMinutesToRemaining() {
        let timer = SleepTimerManager()
        timer.start(minutes: 10)
        timer.extend(minutes: 5)
        
        XCTAssertEqual(timer.remainingSeconds, 900, "10 + 5 minutes = 900 seconds")
        XCTAssertEqual(timer.selectedMinutes, 15, "Selected should show total")
        
        timer.stop()
    }
    
    func test_extend_whenInactive_doesNothing() {
        let timer = SleepTimerManager()
        timer.extend(minutes: 5)
        
        XCTAssertFalse(timer.isActive)
        XCTAssertEqual(timer.remainingSeconds, 0)
    }
    
    func test_formattedRemaining_showsMinutesAndSeconds() {
        let timer = SleepTimerManager()
        timer.remainingSeconds = 632  // 10:32
        
        XCTAssertEqual(timer.formattedRemaining, "10:32")
    }
    
    func test_presets_containsExpectedValues() {
        XCTAssertEqual(SleepTimerManager.presets, [5, 15, 30, 60])
    }
    
    func test_start_overridesPreviousTimer() {
        let timer = SleepTimerManager()
        timer.start(minutes: 30)
        timer.start(minutes: 5)
        
        XCTAssertEqual(timer.remainingSeconds, 300,
                       "Starting a new timer should override the previous one")
        XCTAssertEqual(timer.selectedMinutes, 5)
        
        timer.stop()
    }

    /// AUDIO-11: a missed or late tick (a scroll holds the run loop in tracking mode) must not stretch the timer. Expiry follows the
    /// deadline set at start, not the number of ticks counted.
    func test_sleepTimer_expiresByDeadline_evenWhenTicksAreMissed() {
        let clock = TestClock()
        let manager = SleepTimerManager(now: { clock.now })
        var expirations = 0
        manager.onTimerExpired = { expirations += 1 }
        manager.start(minutes: 1)
        clock.now += 10
        manager.tick()
        XCTAssertEqual(manager.remainingSeconds, 50, "one tick 10 s in reads the deadline, not 59")
        clock.now += 51
        manager.tick()
        XCTAssertEqual(expirations, 1, "61 s after a 1-minute start, one tick expires it")
        XCTAssertFalse(manager.isActive)
    }

    /// Review of 07.4: the deadline is wall-clock time, so it keeps running while iOS suspends a paused app. When the listener
    /// presses play an hour later (lock screen, CarPlay, AirPods), the overdue tick must not pause the play they just started:
    /// a deadline that passed while playback was paused ends the timer quietly. One that passed while playing still pauses.
    func test_aDeadlineThatPassedWhilePaused_endsTheTimerQuietly_withoutPausingAResumedPlay() {
        for pausedBeforeTheDeadline in [true, false] {
            let clock = TestClock()
            let manager = SleepTimerManager(now: { clock.now })
            var meantToPlay = true
            manager.isMeantToPlay = { meantToPlay }
            var expirations = 0
            manager.onTimerExpired = { expirations += 1 }
            manager.start(minutes: 30)
            meantToPlay = !pausedBeforeTheDeadline   // the listener pauses (or not)
            clock.now += 5
            manager.tick()                           // the last tick before iOS suspends the app
            clock.now += 3600                        // an hour later: past the deadline
            meantToPlay = true                       // play pressed on the lock screen
            manager.tick()                           // the overdue tick, about a second later

            XCTAssertEqual(expirations, pausedBeforeTheDeadline ? 0 : 1,
                           "paused before the deadline: \(pausedBeforeTheDeadline)")
            XCTAssertFalse(manager.isActive, "the timer is stopped either way")
        }
    }

    /// The quiet end is for a deadline that passed while the app was suspended, not for a pause in the last second: a
    /// listener who paused at T-1 and resumed (or an interruption that resumed by itself) is paused by an on-time deadline.
    func test_anOnTimeDeadlineTick_pauses_evenRightAfterABriefPause() {
        let clock = TestClock()
        let manager = SleepTimerManager(now: { clock.now })
        var meantToPlay = true
        manager.isMeantToPlay = { meantToPlay }
        var expirations = 0
        manager.onTimerExpired = { expirations += 1 }
        manager.start(minutes: 1)
        clock.now += 59
        meantToPlay = false                      // paused at T-1
        manager.tick()
        meantToPlay = true                       // resumed
        clock.now += 1
        manager.tick()                           // the deadline tick, on time
        XCTAssertEqual(expirations, 1, "an on-time deadline pauses")
        XCTAssertFalse(manager.isActive)
    }

    /// The sleep timer reads "meant to play" from the player, through the same predicate `pauseIfMeantToPlay` uses, so a
    /// topic jump (engine paused, run still playing) counts as playing and the two cannot drift apart.
    func test_appWiring_readsThePlayersMeantToPlay() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains("sleepTimer.isMeantToPlay = { [weak player] in player?.isMeantToPlay ?? false }"),
                      "the sleep timer must read PlayerManager.isMeantToPlay")
        let player = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/State/PlayerManager.swift"),
                                encoding: .utf8)
        XCTAssertTrue(player.contains("guard isMeantToPlay else {"), "pauseIfMeantToPlay must use the same predicate")
    }

    /// The tick the timer runs each second, extracted so its countdown is tested without
    /// waiting on a real timer. It must decrement, then expire exactly once and stop.
    func test_tick_countsDownThenExpiresOnce() {
        let clock = TestClock()
        let manager = SleepTimerManager(now: { clock.now })
        var expirations = 0
        manager.onTimerExpired = { expirations += 1 }
        manager.start(minutes: 1)
        clock.now += 58
        manager.tick()
        XCTAssertEqual(manager.remainingSeconds, 2)
        clock.now += 1
        manager.tick()
        XCTAssertEqual(manager.remainingSeconds, 1)
        XCTAssertEqual(expirations, 0)
        clock.now += 1
        manager.tick()
        XCTAssertEqual(expirations, 1)
        XCTAssertFalse(manager.isActive)
        XCTAssertEqual(manager.remainingSeconds, 0)
        manager.tick()
        XCTAssertEqual(expirations, 1, "a tick after expiry does not expire it again")
    }
}


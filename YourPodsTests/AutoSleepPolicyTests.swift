import Observation
import XCTest
@testable import YourPods

@MainActor
@Observable
private final class AutoSleepTestPlayback {
    var isPlaying = false
    var isCarPlayConnected = false
}

final class AutoSleepPolicyTests: XCTestCase {
    func test_armingRequiresPlaybackAndAnOpenWindowWithoutAnotherTimerOrCarPlay() throws {
        let inside = try date("2026-11-26T01:00:00Z")
        let outside = try date("2026-11-26T12:00:00Z")
        let cases: [(name: String, now: Date, enabled: Bool, hasWindow: Bool,
                     playing: Bool, timer: Bool, carPlay: Bool, arms: Bool)] = [
            ("ready", inside, true, true, true, false, false, true),
            ("disabled", inside, false, true, true, false, false, false),
            ("empty or invalid window", inside, true, false, true, false, false, false),
            ("outside the window", outside, true, true, true, false, false, false),
            ("paused", inside, true, true, false, false, false, false),
            ("timer already active", inside, true, true, true, true, false, false),
            ("CarPlay connected", inside, true, true, true, false, true, false),
        ]
        for row in cases {
            let policy = makePolicy(enabled: row.enabled, start: row.hasWindow ? 1320 : 420)
            XCTAssertEqual(policy.shouldArm(
                at: row.now, isPlaying: row.playing, isTimerRunning: row.timer,
                isCarPlayConnected: row.carPlay, cancelHold: nil
            ), row.arms, row.name)
        }
    }

    func test_cancelHoldsAcrossAPlaybackGapUntilTheNextOpening() throws {
        let policy = makePolicy()
        let cancelledAt = try date("2026-11-25T23:00:00Z")
        let hold = try XCTUnwrap(policy.cancelHold(at: cancelledAt))
        let laterThatNight = try date("2026-11-26T01:00:00Z")
        let justBeforeNextOpening = try date("2026-11-26T21:59:59Z")
        let nextOpening = try date("2026-11-26T22:00:00Z")

        for isPlaying in [false, true] {
            XCTAssertFalse(policy.shouldArm(
                at: laterThatNight, isPlaying: isPlaying, isTimerRunning: false,
                isCarPlayConnected: false, cancelHold: hold
            ))
        }
        XCTAssertNotNil(policy.activeCancelHold(hold, at: justBeforeNextOpening))
        XCTAssertNil(policy.activeCancelHold(hold, at: nextOpening))
        XCTAssertTrue(policy.shouldArm(
            at: nextOpening, isPlaying: true, isTimerRunning: false,
            isCarPlayConnected: false, cancelHold: hold
        ))
    }

    func test_cancelHoldClearsWhenDisabledOrEitherResolvedWindowBoundaryChanges() throws {
        let now = try date("2026-11-25T23:00:00Z")
        let policy = makePolicy()
        let hold = try XCTUnwrap(policy.cancelHold(at: now))
        let disabled = makePolicy(enabled: false)

        XCTAssertNil(disabled.activeCancelHold(hold, at: now))
        XCTAssertNil(disabled.cancelHold(at: now))
        XCTAssertNil(policy.cancelHold(at: try date("2026-11-26T12:00:00Z")))

        for changedPolicy in [makePolicy(start: 1260), makePolicy(end: 480)] {
            XCTAssertNil(changedPolicy.activeCancelHold(hold, at: now))
            XCTAssertTrue(changedPolicy.shouldArm(
                at: now, isPlaying: true, isTimerRunning: false,
                isCarPlayConnected: false, cancelHold: hold
            ))
        }
    }

    private func makePolicy(enabled: Bool = true, start: Int = 1320, end: Int = 420) -> AutoSleepPolicy {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return AutoSleepPolicy(
            isEnabled: enabled,
            window: AutoSleepWindow(startMinute: start, endMinute: end),
            calendar: calendar
        )
    }

    private func date(_ value: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: value))
    }

    func testAppBootstrapInstallsAutomaticSleepLifecycleObserver() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appSource = try String(
            contentsOf: repo.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(appSource.contains("let autoSleepCoordinator = AutoSleepCoordinator("),
                      "App bootstrap must create the automatic sleep lifecycle coordinator")
        XCTAssertTrue(appSource.contains("autoSleepCoordinator.startObserving("),
                      "App bootstrap must start observing playback, settings and timer changes")
    }

    @MainActor
    func testCoordinatorArmsOnObservedPlaybackAndHonorsCancelAcrossRelaunch() async throws {
        let suite = "AutoSleepCoordinatorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.sleepTimerAutoEnabled = true
        let playback = AutoSleepTestPlayback()
        let clock = TestClock()
        clock.now = try date("2026-11-26T01:00:00Z")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let timer = SleepTimerManager(now: { clock.now })
        defer { timer.stop() }

        func makeCoordinator() -> AutoSleepCoordinator {
            AutoSleepCoordinator(settings: settings, sleepTimer: timer, defaults: defaults,
                                 isPlaying: { playback.isPlaying }, now: { clock.now }, calendar: { calendar })
        }

        var coordinator = makeCoordinator()
        coordinator.startObserving()
        XCTAssertFalse(timer.isActive)

        let armed = expectation(description: "Playing arms the timer inside the overnight window")
        withObservationTracking { _ = timer.isActive } onChange: { armed.fulfill() }
        playback.isPlaying = true
        await fulfillment(of: [armed], timeout: 2)
        XCTAssertTrue(timer.isAutomaticallyArmed)
        XCTAssertEqual(timer.selectedMinutes, 30)

        timer.cancelByUser()
        coordinator = makeCoordinator()
        coordinator.startObserving()
        XCTAssertFalse(timer.isActive, "A cancellation holds even if the app relaunches during this window")
        XCTAssertNil(settings.asProfilePayload()["sleepTimerAutoCancelHold"])

        clock.now = try date("2026-11-26T22:00:00Z")
        coordinator.applicationDidBecomeActive()
        XCTAssertTrue(timer.isAutomaticallyArmed, "The next opening releases the local cancel hold")
    }

    @MainActor
    func testCoordinatorPreservesManualTimerAndClearsAutomaticEndTimerForCarPlay() throws {
        let suite = "AutoSleepCoordinatorCarPlayTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.sleepTimerAutoEnabled = true
        settings.sleepTimerAutoMode = .endOfEpisode
        let dawn = try date("2026-11-26T01:00:00Z")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let playback = AutoSleepTestPlayback()
        playback.isPlaying = true
        let timer = SleepTimerManager(now: { dawn })
        defer { timer.stop() }
        let coordinator = AutoSleepCoordinator(
            settings: settings, sleepTimer: timer, defaults: defaults,
            isPlaying: { playback.isPlaying }, isCarPlayConnected: { playback.isCarPlayConnected }, now: { dawn }, calendar: { calendar }
        )

        timer.start(minutes: 15)
        coordinator.startObserving()
        playback.isCarPlayConnected = true
        coordinator.carPlayDidConnect()
        XCTAssertTrue(timer.isActive)
        XCTAssertFalse(timer.isAutomaticallyArmed)
        XCTAssertEqual(timer.selectedMinutes, 15)

        timer.stop()
        playback.isCarPlayConnected = false
        coordinator.carPlayDidDisconnect()
        XCTAssertTrue(timer.isAutomaticallyArmed)
        XCTAssertTrue(timer.stopAfterCurrentEpisode)

        playback.isCarPlayConnected = true
        coordinator.carPlayDidConnect()
        XCTAssertFalse(timer.stopAfterCurrentEpisode)
        XCTAssertFalse(timer.isAutomaticallyArmed)
    }

    // MARK: - Withdrawing an automatic End of episode

    private enum WindowLeaves: CaseIterable {
        /// The switch, or a synced `sleepTimerAutoEnabled: false`.
        case switchedOff
        /// Paused at 01:20, played again at 08:00. Also the shape of a queue that ran out at night (`stop()` is a pause here).
        case resumedNextMorning
        /// Playback runs on through 07:00: the coordinator's scheduled wake-up at the closing.
        case closesWhilePlaying
    }

    /// An End of episode the coordinator armed is withdrawn once the window no longer covers it, as CarPlay withdraws one:
    /// `stop()`, not a listener's cancel, so no hold is recorded. One the listener set is never touched.
    @MainActor
    func testCoordinatorWithdrawsOnlyItsOwnEndOfEpisode_whenTheWindowNoLongerCoversIt() async throws {
        for change in WindowLeaves.allCases {
            for setByHand in [false, true] {
                try await checkWithdrawal(change, setByHand: setByHand)
            }
        }
    }

    @MainActor
    private func checkWithdrawal(_ change: WindowLeaves, setByHand: Bool) async throws {
        let label = "\(change), \(setByHand ? "set by hand" : "armed automatically")"
        let suite = "AutoSleepCoordinatorWithdrawTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.sleepTimerAutoEnabled = true
        settings.sleepTimerAutoMode = .endOfEpisode
        let playback = AutoSleepTestPlayback()
        playback.isPlaying = true
        let clock = TestClock()
        clock.now = try date("2026-11-26T01:00:00Z")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let timer = SleepTimerManager(now: { clock.now })
        defer { timer.stop() }
        if setByHand { timer.startEndOfEpisode() }
        let coordinator = AutoSleepCoordinator(settings: settings, sleepTimer: timer, defaults: defaults,
                                               isPlaying: { playback.isPlaying }, now: { clock.now }, calendar: { calendar })
        coordinator.startObserving()
        XCTAssertTrue(timer.stopAfterCurrentEpisode, label)
        XCTAssertEqual(timer.isAutomaticallyArmed, !setByHand, label)

        // An automatic one is withdrawn through the coordinator's own observation or wake-up; for one set by hand the
        // coordinator is asked again directly, so nothing is waited for.
        let withdrawn = expectation(description: "withdrawn: \(label)")
        if setByHand { withdrawn.fulfill() } else {
            withObservationTracking { _ = timer.stopAfterCurrentEpisode } onChange: { withdrawn.fulfill() }
        }
        switch change {
        case .closesWhilePlaying:
            if setByHand {
                XCTAssertNil(coordinator.wakeUpTimer, "nothing to wake for: \(label)")
                clock.now = try date("2026-11-26T07:00:00Z")
                coordinator.applicationDidBecomeActive()
            } else {
                let wakeUp = try XCTUnwrap(coordinator.wakeUpTimer, "a wake-up at the closing: \(label)")
                // The run loop's clock is real time: six hours from the injected 01:00 is the 07:00 closing.
                XCTAssertEqual(wakeUp.fireDate.timeIntervalSinceNow, 6 * 3600, accuracy: 60, label)
                clock.now = try date("2026-11-26T07:00:00Z")
                wakeUp.fire()
            }
        case .switchedOff:
            settings.sleepTimerAutoEnabled = false
            if setByHand { coordinator.applicationDidBecomeActive() }
        case .resumedNextMorning:
            playback.isPlaying = false
            coordinator.applicationDidBecomeActive()
            XCTAssertTrue(timer.stopAfterCurrentEpisode, "a pause inside the window withdraws nothing: \(label)")
            clock.now = try date("2026-11-26T08:00:00Z")
            playback.isPlaying = true
            if setByHand { coordinator.applicationDidBecomeActive() }
        }
        await fulfillment(of: [withdrawn], timeout: 2)
        XCTAssertEqual(timer.stopAfterCurrentEpisode, setByHand, label)
        XCTAssertNil(defaults.data(forKey: "sleepTimerAutoCancelHold"), "a withdrawal is not a cancel: \(label)")
    }

    /// Minutes mode ends itself at its deadline: switching the feature off or the window closing leaves its countdown alone.
    @MainActor
    func testCoordinatorLeavesAnAutomaticCountdownToItsOwnDeadline() throws {
        let suite = "AutoSleepCoordinatorCountdownTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.sleepTimerAutoEnabled = true
        let playback = AutoSleepTestPlayback()
        playback.isPlaying = true
        let clock = TestClock()
        clock.now = try date("2026-11-26T06:50:00Z")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let timer = SleepTimerManager(now: { clock.now })
        defer { timer.stop() }
        let coordinator = AutoSleepCoordinator(settings: settings, sleepTimer: timer, defaults: defaults,
                                               isPlaying: { playback.isPlaying }, now: { clock.now }, calendar: { calendar })
        coordinator.startObserving()
        XCTAssertTrue(timer.isAutomaticallyArmed)

        clock.now = try date("2026-11-26T07:05:00Z")
        coordinator.applicationDidBecomeActive()
        settings.sleepTimerAutoEnabled = false
        coordinator.applicationDidBecomeActive()

        XCTAssertTrue(timer.isActive, "the 30 minutes armed at 06:50 run to 07:20")
        XCTAssertEqual(timer.selectedMinutes, 30)
    }
}

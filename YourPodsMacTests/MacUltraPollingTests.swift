// YourPodsMacTests/MacUltraPollingTests.swift
import XCTest
@testable import YourPods

/// Mac tests run inside the developer's real Mac app, with their real profile. Coming forward or stepping
/// back must never touch an Ultra scheduler from inside a test run, and these tests never touch the
/// app's own: they hand each hook a bare scheduler of their own, never started, through the hooks' `scheduler:`
/// seam. `BackgroundRefreshService` is never constructed or read here.
@MainActor
final class MacUltraPollingTests: XCTestCase {

    /// A scheduler that is not running and has no store, so even a regression asks nothing.
    private func bareScheduler(foreground: Bool) -> UltraRefreshScheduler {
        let scheduler = UltraRefreshScheduler(sleep: { _ in throw CancellationError() })
        scheduler.setForeground(foreground)
        return scheduler
    }

    // MARK: - The decision

    func test_action_returnsTheValueForTheApp_andNilForATestHost() {
        let rows: [(active: Bool, isTestHost: Bool, expected: Bool?)] = [
            (true, false, true),
            (false, false, false),
            (true, true, nil),
            (false, true, nil),
        ]
        for row in rows {
            XCTAssertEqual(MacUltraPolling.action(active: row.active, isTestHost: row.isTestHost), row.expected,
                           "active \(row.active), test host \(row.isTestHost)")
        }
    }

    // MARK: - In the test host (the real check, as production runs it): nothing is touched

    /// The guard is applied where the decision is carried out, not only in `action`.
    func test_appDidBecomeActive_inATestHost_leavesTheSchedulerUntouched() {
        XCTAssertTrue(MacForegroundSync.isTestHost, "precondition: this suite runs inside the Mac app as its test host")
        let scheduler = bareScheduler(foreground: false)
        MacUltraPolling.appDidBecomeActive(scheduler: scheduler)
        XCTAssertFalse(scheduler.isForeground, "a test host set the scheduler foreground, so it carried the decision out")
    }

    func test_appDidResignActive_inATestHost_leavesTheSchedulerUntouched() {
        XCTAssertTrue(MacForegroundSync.isTestHost, "precondition: this suite runs inside the Mac app as its test host")
        let scheduler = bareScheduler(foreground: true)
        MacUltraPolling.appDidResignActive(scheduler: scheduler)
        XCTAssertTrue(scheduler.isForeground, "a test host set the scheduler background, so it carried the decision out")
    }

    /// A Mac app launched hidden or in the background never sends an
    /// activation change, and the scheduler defaults to foreground. The launch seed carries `NSApp.isActive`
    /// to it (the delegate's scan pins that value). It goes through the same guard as the other two hooks.
    func test_appDidFinishLaunching_inATestHost_leavesTheSchedulerUntouched() {
        XCTAssertTrue(MacForegroundSync.isTestHost, "precondition: this suite runs inside the Mac app as its test host")
        let scheduler = bareScheduler(foreground: true)
        MacUltraPolling.appDidFinishLaunching(isActive: false, scheduler: scheduler)
        XCTAssertTrue(scheduler.isForeground, "a test host seeded the scheduler background, so it carried the decision out")
    }

    // MARK: - Outside a test host (`isTestHost: false`): each hook carries its decision out, in the right direction

    func test_appDidBecomeActive_outsideATestHost_setsTheSchedulerForeground() {
        let scheduler = bareScheduler(foreground: false)
        MacUltraPolling.appDidBecomeActive(scheduler: scheduler, isTestHost: false)
        XCTAssertTrue(scheduler.isForeground, "becoming active left the scheduler in the background")
    }

    func test_appDidResignActive_outsideATestHost_setsTheSchedulerBackground() {
        let scheduler = bareScheduler(foreground: true)
        MacUltraPolling.appDidResignActive(scheduler: scheduler, isTestHost: false)
        XCTAssertFalse(scheduler.isForeground, "resigning active left the scheduler in the foreground, so Ultra polls behind another app")
    }

    /// The seed passes the app's current state through, whichever way the scheduler stood: a constant would pass
    /// one row and fail the other.
    func test_appDidFinishLaunching_outsideATestHost_seedsTheSchedulerWithTheActiveState() {
        let rows: [(isActive: Bool, schedulerStartsForeground: Bool)] = [
            (true, false),
            (false, true),
        ]
        for row in rows {
            let scheduler = bareScheduler(foreground: row.schedulerStartsForeground)
            MacUltraPolling.appDidFinishLaunching(isActive: row.isActive, scheduler: scheduler, isTestHost: false)
            XCTAssertEqual(scheduler.isForeground, row.isActive,
                           "seeded with isActive \(row.isActive), the scheduler started foreground \(row.schedulerStartsForeground)")
        }
    }

    /// `YourPodsApp.init` attaches the scheduler; a build that lost that leaves the hooks nothing to feed. They log
    /// (the iOS scan pins the line) and return: no trap, no force unwrap. The row passes by reaching its end.
    func test_theHooks_outsideATestHost_withNoScheduler_doNothing() {
        MacUltraPolling.appDidFinishLaunching(isActive: true, scheduler: nil, isTestHost: false)
        MacUltraPolling.appDidBecomeActive(scheduler: nil, isTestHost: false)
        MacUltraPolling.appDidResignActive(scheduler: nil, isTestHost: false)
    }
}

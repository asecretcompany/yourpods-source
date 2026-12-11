// YourPodsMacTests/MacForegroundSyncTests.swift
import XCTest
@testable import YourPods

/// Mac tests run inside the developer's real Mac app, with their real profile. Coming
/// forward must never sync from inside a test run.
@MainActor
final class MacForegroundSyncTests: XCTestCase {
    /// This suite runs inside the Mac app, so the app must see itself as a test host.
    /// Without that, the guard below would protect nothing.
    func test_thisProcessIsATestHost() {
        XCTAssertTrue(MacForegroundSync.isTestHost)
    }

    func test_aTestHostRunsNoSync_andTheAppRunsTheDecidedAction() {
        let all: [ForegroundSyncAction] = [.fullSync, .nowPlayingPull, .warmOpenPull(playedState: true, nowPlaying: true),
                                           .warmOpenPull(playedState: false, nowPlaying: true), .none]
        for decided in all {
            XCTAssertEqual(MacForegroundSync.action(decided, isTestHost: true), .none, "test host, \(decided)")
            XCTAssertEqual(MacForegroundSync.action(decided, isTestHost: false), decided, "app, \(decided)")
        }
    }

    /// The guard is applied where the decision is carried out, not only in `action`.
    /// A fresh service with no managers wired, so even a regression does no real work.
    func test_appDidBecomeActive_inATestHost_carriesOutNothing() {
        let bg = BackgroundRefreshService()
        bg.lastForegroundSyncDate = Date()
        XCTAssertEqual(bg.foregroundAction(platform: .mac), .nowPlayingPull, "precondition: the app would pull now-playing")
        MacForegroundSync.appDidBecomeActive(service: bg)
        XCTAssertNil(bg.lastNowPlayingRefocusPullDate, "a test host stamped the refocus pull, so it carried the decision out")
    }
}

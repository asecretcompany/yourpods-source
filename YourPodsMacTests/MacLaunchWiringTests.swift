// YourPodsMacTests/MacLaunchWiringTests.swift
import XCTest
@testable import YourPods

/// The Mac's foreground sync and its Quit save reach the managers through
/// BackgroundRefreshService, and Up Next edits push through the installed closure.
/// Both used to be wired only inside `#if os(iOS)`. Reads the launched app's
/// state only.
@MainActor
final class MacLaunchWiringTests: XCTestCase {
    func test_launch_wiresTheManagersAndTheQueuePush() throws {
        let bg = BackgroundRefreshService.shared
        let player = try XCTUnwrap(bg.playerManager, "BackgroundRefreshService isn't wired on the Mac")
        XCTAssertNotNil(bg.podcastManager)
        XCTAssertNotNil(bg.audioManager)
        XCTAssertNotNil(bg.settingsManager)
        XCTAssertNotNil(bg.downloadManager)
        XCTAssertNotNil(bg.networkMonitor)
        XCTAssertNotNil(player.audioManager.onQueueMembershipChanged, "Up Next edits don't push on the Mac")
    }

    /// The Mac's app delegate reaches Ultra's scheduler through `BackgroundRefreshService`, and a test host is
    /// signed out, so nothing is enabled and nothing may be polling the developer's real account.
    func test_launch_wiresUltrasScheduler_andNothingPollsInATestHost() throws {
        let scheduler = try XCTUnwrap(BackgroundRefreshService.shared.ultraScheduler,
                                      "BackgroundRefreshService has no Ultra scheduler on the Mac")
        XCTAssertFalse(scheduler.isRunning, "a Mac test host launches signed out, so Ultra must not be polling")
    }
}

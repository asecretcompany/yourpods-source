// YourPodsMacTests/MacForegroundUpkeepTests.swift
import XCTest
@testable import YourPods

/// Mac tests run inside the developer's real Mac app. Coming forward must never run the
/// upkeep from inside a test run.
@MainActor
final class MacForegroundUpkeepTests: XCTestCase {
    func test_neverRunsInATestHost() {
        XCTAssertFalse(MacForegroundUpkeep.shouldRun(isTestHost: true))
        XCTAssertTrue(MacForegroundUpkeep.shouldRun(isTestHost: false))
    }
}

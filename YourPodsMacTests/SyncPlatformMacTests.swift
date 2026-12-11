// YourPodsMacTests/SyncPlatformMacTests.swift
import XCTest
@testable import YourPods

/// The Mac's sync behavior is the `.mac` rows of the shared policy tests in YourPodsTests.
/// This pins that the Mac app is the platform those rows describe.
final class SyncPlatformMacTests: XCTestCase {
    func test_current_isMac() {
        XCTAssertEqual(SyncPlatform.current, .mac)
    }
}

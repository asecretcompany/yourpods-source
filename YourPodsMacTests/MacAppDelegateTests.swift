// YourPodsMacTests/MacAppDelegateTests.swift
import AppKit
import XCTest
@testable import YourPods

/// The delegate logs the lifecycle and runs the foreground decision.
/// - `application(_:open:)` must stay unimplemented: it would take URLs away from SwiftUI's
///   `.onOpenURL`, and deep links would stop routing (M4).
/// - Closing the last window keeps the app running, and a Dock click with no window
///   open reopens one.
@MainActor
final class MacAppDelegateTests: XCTestCase {
    func test_delegate_leavesURLsToSwiftUI() {
        XCTAssertFalse(MacAppDelegate().responds(to: #selector(NSApplicationDelegate.application(_:open:))))
    }

    func test_delegate_keepsRunningAfterTheLastWindowCloses() {
        XCTAssertTrue(MacAppDelegate().responds(
            to: #selector(NSApplicationDelegate.applicationShouldTerminateAfterLastWindowClosed(_:))))
        XCTAssertFalse(MacAppDelegate().applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
    }

    func test_delegate_offersADockMenu() {
        XCTAssertTrue(MacAppDelegate().responds(to: #selector(NSApplicationDelegate.applicationDockMenu(_:))))
    }

    func test_delegate_reopensTheWindowFromTheDock() {
        XCTAssertTrue(MacAppDelegate().applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false))
    }
}

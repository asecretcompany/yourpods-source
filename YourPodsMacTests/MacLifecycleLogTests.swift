// YourPodsMacTests/MacLifecycleLogTests.swift
import XCTest
@testable import YourPods

final class MacLifecycleLogTests: XCTestCase {
    func test_line_namesTheEventAndTheVisibleWindowCount() {
        let rows: [(MacLifecycleEvent, Int, String)] = [
            (.didBecomeActive, 1, "⟦mac-lifecycle⟧ event=didBecomeActive visibleWindows=1"),
            (.windowWillClose, 0, "⟦mac-lifecycle⟧ event=windowWillClose visibleWindows=0"),
            (.screensDidSleep, 2, "⟦mac-lifecycle⟧ event=screensDidSleep visibleWindows=2"),
        ]
        for (event, windows, expected) in rows {
            XCTAssertEqual(MacLifecycleLog.line(event, visibleWindows: windows), expected)
        }
    }

    /// The two Quit lines the hands-on check greps for: why Quit replied, and why it quit at once.
    func test_quitLines_nameTheReason() {
        let replies: [(MacQuitReplyReason, String)] = [
            (.pushFinished, "⟦mac-lifecycle⟧ quitReply reason=pushFinished"),
            (.cap, "⟦mac-lifecycle⟧ quitReply reason=cap"),
        ]
        for (reason, expected) in replies {
            XCTAssertEqual(MacLifecycleLog.quitReplyLine(reason), expected)
        }
        let terminations: [(MacTerminateNowReason, String)] = [
            (.testHost, "⟦mac-lifecycle⟧ shouldTerminate terminateNow reason=testHost"),
            (.notWired, "⟦mac-lifecycle⟧ shouldTerminate terminateNow reason=notWired"),
        ]
        for (reason, expected) in terminations {
            XCTAssertEqual(MacLifecycleLog.terminateNowLine(reason), expected)
        }
    }
}

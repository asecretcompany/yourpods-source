// YourPods/YourPods/Mac/MacLifecycleLog.swift
import Foundation

/// The app-level lifecycle events the Mac app logs. On macOS, SwiftUI's `scenePhase` is
/// per window, so `.background` can mean "a window closed" as well as "the app left the
/// foreground". These are the app-level events the M1 spike measures against it,
/// and that P2 drives sync from.
enum MacLifecycleEvent: String, Sendable {
    case didFinishLaunching, didBecomeActive, didResignActive, didHide, didUnhide, willTerminate, shouldTerminate
    case windowDidBecomeMain, windowWillClose, windowDidMiniaturize, windowDidDeminiaturize
    case screensDidSleep, screensDidWake, sessionDidResignActive, sessionDidBecomeActive
}

enum MacLifecycleLog {
    /// One `os_log` line per event, with a marker that the spike and `log stream` filter on.
    static func line(_ event: MacLifecycleEvent, visibleWindows: Int) -> String {
        "⟦mac-lifecycle⟧ event=\(event.rawValue) visibleWindows=\(visibleWindows)"
    }
}

/// Why Quit replied: the pushes finished, or the cap passed first.
enum MacQuitReplyReason: String, Sendable {
    case pushFinished, cap
}

/// Why `applicationShouldTerminate` let the app quit at once.
enum MacTerminateNowReason: String, Sendable {
    case testHost, notWired
}

extension MacLifecycleLog {
    /// The line Quit logs when it replies, with the reason, for the hands-on ⌘Q check to grep.
    static func quitReplyLine(_ reason: MacQuitReplyReason) -> String {
        "⟦mac-lifecycle⟧ quitReply reason=\(reason.rawValue)"
    }

    /// The line Quit logs when it quits at once, with the reason.
    static func terminateNowLine(_ reason: MacTerminateNowReason) -> String {
        "⟦mac-lifecycle⟧ shouldTerminate terminateNow reason=\(reason.rawValue)"
    }
}

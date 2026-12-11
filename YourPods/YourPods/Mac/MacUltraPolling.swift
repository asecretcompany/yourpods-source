// YourPods/YourPods/Mac/MacUltraPolling.swift
import Foundation
import os

/// What the Mac app tells the Ultra refresh scheduler when it comes forward or steps back.
///
/// `scenePhase` is per window on the Mac, so the scheduler's foreground flag is fed from the app delegate
/// instead: YourPods is foreground while it is the active application, whichever of its windows is key.
/// The delegate holds no managers, so it reaches the scheduler the way `MacForegroundSync` reaches the
/// managers, through `BackgroundRefreshService`.
///
/// A Mac app launched hidden or in the background never sends an activation change, and the scheduler
/// starts out foreground, so the delegate also seeds it once at launch with the app's current state
/// (nothing Ultra runs while the app is not frontmost).
///
/// It never runs inside an XCTest host. Mac tests run inside the real Mac app, whose scheduler belongs to
/// the developer's real account, so a test host touches nothing.
@MainActor
enum MacUltraPolling {
    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    /// The scheduler's new foreground value for the app, or nil in a test host, which touches nothing.
    static func action(active: Bool, isTestHost: Bool) -> Bool? {
        isTestHost ? nil : active
    }

    /// The app finished launching: seed the scheduler with whether YourPods is the active application right now.
    /// `isActive` is the delegate's `NSApp.isActive`; it is passed in so this type stays free of AppKit.
    ///
    /// `scheduler` and `isTestHost` are test seams on all three hooks. The delegate passes neither: the scheduler is
    /// the one `YourPodsApp` attached to `BackgroundRefreshService`, and the test-host check is the real one. A Mac test
    /// passes a bare scheduler of its own, so it never touches the app's.
    static func appDidFinishLaunching(isActive: Bool,
                                      scheduler: UltraRefreshScheduler? = BackgroundRefreshService.shared.ultraScheduler,
                                      isTestHost: Bool = MacForegroundSync.isTestHost) {
        apply(active: isActive, to: scheduler, isTestHost: isTestHost)
    }

    /// YourPods became the active application: the scheduler is foreground and asks at once.
    static func appDidBecomeActive(scheduler: UltraRefreshScheduler? = BackgroundRefreshService.shared.ultraScheduler,
                                   isTestHost: Bool = MacForegroundSync.isTestHost) {
        apply(active: true, to: scheduler, isTestHost: isTestHost)
    }

    /// Another application became active: the scheduler is background and its task is cancelled.
    static func appDidResignActive(scheduler: UltraRefreshScheduler? = BackgroundRefreshService.shared.ultraScheduler,
                                   isTestHost: Bool = MacForegroundSync.isTestHost) {
        apply(active: false, to: scheduler, isTestHost: isTestHost)
    }

    private static func apply(active: Bool, to scheduler: UltraRefreshScheduler?, isTestHost: Bool) {
        guard let foreground = action(active: active, isTestHost: isTestHost) else {
            logger.debug("⟦ULTRA⟧ mac polling: test host, scheduler untouched")
            return
        }
        guard let scheduler else {
            logger.debug("⟦ULTRA⟧ mac polling: no scheduler attached")
            return
        }
        logger.info("⟦ULTRA⟧ mac polling: foreground=\(foreground, privacy: .public)")
        scheduler.setForeground(foreground)
    }
}

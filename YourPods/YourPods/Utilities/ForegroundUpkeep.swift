// YourPods/YourPods/Utilities/ForegroundUpkeep.swift
import Foundation

/// The steps of "the app came forward" that have no other trigger on a running Mac.
///
/// iOS runs them from the `scenePhase == .active` branch in `YourPodsApp`; the Mac runs them from
/// `MacForegroundUpkeep` on `applicationDidBecomeActive`, because a running Mac rarely re-enters
/// that branch. Both go through this one function so neither can drift from the other.
@MainActor
enum ForegroundUpkeep {
    /// Retries a failed Up Next restore, then resumes protected-feed downloads held for Wi-Fi.
    static func run(queueRestorationFailed: () -> Bool,
                    retryQueueRestoration: () -> Void,
                    resumeProtectedDownloads: () -> Void) {
        if queueRestorationFailed() { retryQueueRestoration() }
        resumeProtectedDownloads()
    }
}

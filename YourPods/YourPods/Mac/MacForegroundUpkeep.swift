// YourPods/YourPods/Mac/MacForegroundUpkeep.swift
import Foundation
import os

/// Runs the shared `ForegroundUpkeep` when the Mac app becomes active.
///
/// It never runs inside an XCTest host: Mac tests run inside the developer's real Mac app,
/// and resuming downloads or restoring the queue there would touch their real data.
@MainActor
enum MacForegroundUpkeep {
    private static let logger = Logger(subsystem: "com.yourpods", category: "AppLifecycle")

    /// Whether the upkeep runs: never in a test host.
    static func shouldRun(isTestHost: Bool) -> Bool {
        !isTestHost
    }

    /// Retries a failed Up Next restore and resumes held protected downloads when the app comes forward.
    static func appDidBecomeActive(service: BackgroundRefreshService = .shared) {
        guard shouldRun(isTestHost: MacForegroundSync.isTestHost) else {
            logger.debug("⟦mac-upkeep⟧ trigger=didBecomeActive skipped: test host")
            return
        }
        guard let player = service.playerManager, let downloads = service.downloadManager else {
            logger.debug("⟦mac-upkeep⟧ trigger=didBecomeActive skipped: managers not wired")
            return
        }
        let audioManager = player.audioManager
        let restorationFailed = audioManager.queueRestorationState == .failed
        logger.info("⟦mac-upkeep⟧ trigger=didBecomeActive restorationFailed=\(restorationFailed, privacy: .public)")
        ForegroundUpkeep.run(
            queueRestorationFailed: { audioManager.queueRestorationState == .failed },
            retryQueueRestoration: { Task { try? await audioManager.retryQueueRestoration() } },
            resumeProtectedDownloads: { downloads.resumePendingProtectedDownloads() })
    }
}

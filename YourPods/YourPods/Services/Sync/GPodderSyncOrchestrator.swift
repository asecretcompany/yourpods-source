import Foundation
import os

/// Sync orchestrator for gPodder profiles (Nextcloud self-hosted and gpodder.net).
///
/// Holds a `SyncClient` (protocol type, not `YourPodsProClient`) so
/// Pro-only methods are not visible. Two step orders:
/// - **Foreground** (the open app): subscriptions → episode actions → Up Next prune and
///   the paused finished-elsewhere episode cleared from the player → RSS refresh → played state for the new episodes → auto-queue/download. The action
///   pull is one cheap request, so played state from other apps lands a round trip after
///   open instead of after every feed has refreshed — and a new episode already finished
///   elsewhere is marked played before auto-queue can pick it.
/// - **Background** (BGAppRefreshTask): subscriptions → RSS refresh → auto-queue/download →
///   episode actions → Up Next prune and player clear. The time budget must reach RSS and auto-download
///   before the whole-map action apply, which walks every podcast.
///
/// Never calls queue sync, settings sync, stats flush, or groups sync. The Up Next prune
/// is local only (no queue endpoint): it removes episodes finished in another app.
struct GPodderSyncOrchestrator: SyncOrchestrator {
    let client: any SyncClient
    private let logger = Logger(subsystem: "com.yourpods", category: "sync.gpodder")

    func sync(
        podcastManager: PodcastManager,
        playerManager: PlayerManager,
        downloadManager: DownloadManager,
        settingsManager: SettingsManager,
        conflictStrategy: SyncStrategy,
        isBackground: Bool
    ) async -> [SyncConflict] {
        logger.info("gPodder sync: starting (\(isBackground ? "background" : "foreground", privacy: .public) order)")

        // Step gates: once the task is cancelled (BGTask expiration, app
        // backgrounding), no further step may start — later steps open SQLite
        // write transactions, and a write straddling suspension is killed
        // with 0xDEAD10CC.

        // Step 1: Sync subscriptions (push local adds/removes, pull server changes)
        let authFailed = await podcastManager.syncSubscriptionsWithRecovery()
        if authFailed {
            // A fatal answer ends the server half of the cycle, not the library's: feeds still refresh and new
            // episodes are still queued and downloaded (the same rule as the Pro orchestrator). A real gPodder
            // client throws `GPodderError`, which never takes this branch.
            guard !Task.isCancelled else {
                logger.info("gPodder sync: cancelled — stopping before RSS refresh")
                return []
            }
            let newEpisodes = await podcastManager.refreshAllFeeds()
            guard !Task.isCancelled else {
                logger.info("gPodder sync: cancelled — stopping before auto-queue/download")
                return []
            }
            await processNewEpisodes(newEpisodes, podcastManager, playerManager, downloadManager, settingsManager)
            return []
        }

        var conflicts: [SyncConflict] = []
        if isBackground {
            guard !Task.isCancelled else {
                logger.info("gPodder sync: cancelled — stopping before RSS refresh")
                return []
            }
            let newEpisodes = await podcastManager.refreshAllFeeds()
            guard !Task.isCancelled else {
                logger.info("gPodder sync: cancelled — stopping before auto-queue/download")
                return []
            }
            await processNewEpisodes(newEpisodes, podcastManager, playerManager, downloadManager, settingsManager)
            guard !Task.isCancelled else {
                logger.info("gPodder sync: cancelled — stopping before episode action sync")
                return []
            }
            guard let pulled = await syncEpisodeActions(podcastManager, conflictStrategy, isBackground: true) else {
                return conflicts
            }
            conflicts = pulled
            guard !Task.isCancelled else {
                logger.info("gPodder sync: cancelled — stopping before the Up Next prune")
                return conflicts
            }
            playerManager.pruneFinishedFromUpNext()
            playerManager.clearFinishedCurrentItemIfIdle()
        } else {
            guard !Task.isCancelled else {
                logger.info("gPodder sync: cancelled — stopping before episode action sync")
                return []
            }
            guard let pulled = await syncEpisodeActions(podcastManager, conflictStrategy, isBackground: false) else {
                return conflicts
            }
            conflicts = pulled
            guard !Task.isCancelled else {
                logger.info("gPodder sync: cancelled — stopping before the Up Next prune")
                return conflicts
            }
            playerManager.pruneFinishedFromUpNext()
            playerManager.clearFinishedCurrentItemIfIdle()
            guard !Task.isCancelled else {
                logger.info("gPodder sync: cancelled — stopping before RSS refresh")
                return conflicts
            }
            let newEpisodes = await podcastManager.refreshAllFeeds()
            guard !Task.isCancelled else {
                logger.info("gPodder sync: cancelled — stopping before auto-queue/download")
                return conflicts
            }
            // The action apply above ran before these rows existed.
            podcastManager.applyPositionsToNewEpisodes(newEpisodes)
            if podcastManager.markNewEpisodesFinishedElsewhere(newEpisodes) > 0 {
                playerManager.pruneFinishedFromUpNext()
            }
            await processNewEpisodes(newEpisodes, podcastManager, playerManager, downloadManager, settingsManager)
        }

        // Step 5: Optional Nextcloud notes sync (gated by user toggle)
        guard !Task.isCancelled else {
            logger.info("gPodder sync: cancelled — stopping before notes sync")
            return conflicts
        }
        await syncNotesIfEnabled(podcastManager, settingsManager)

        logger.info("gPodder sync: complete")
        return conflicts
    }

    /// Pull and apply episode actions. `nil` means stop the cycle (the task was cancelled).
    ///
    /// A request torn down by URLSession while the task itself is NOT cancelled is not a
    /// reason to stop in the foreground order: the feed refresh still follows. It raises no
    /// banner, and the recorded history is applied instead.
    private func syncEpisodeActions(_ podcastManager: PodcastManager, _ strategy: SyncStrategy,
                                    isBackground: Bool) async -> [SyncConflict]? {
        do {
            let conflicts = try await podcastManager.syncEpisodeActions(
                force: false, strategy: strategy, lookbackSeconds: Self.lookbackSeconds(for: client))
            logger.info("gPodder sync: episode actions complete")
            return conflicts
        } catch {
            if Task.isCancelled || (isBackground && error.isCancellationError) {
                logger.info("gPodder sync: episode action sync cancelled — stopping")
                return nil
            }
            if error.isCancellationError {
                logger.info("gPodder sync: episode action request cancelled (task still live) — applying recorded history and continuing")
            } else {
                logger.error("gPodder sync: episode action sync failed: \(error.localizedDescription)")
                podcastManager.lastSyncError = error.localizedDescription
            }
            return await podcastManager.applyEpisodeActionsAsync(strategy: strategy)
        }
    }

    /// Nextcloud filters `since` on the uploader's event time, so its pull looks back for
    /// late uploads. gpodder.net filters on arrival and needs none.
    static func lookbackSeconds(for client: any SyncClient) -> Int {
        (client as? GPodderClient)?.flavor == .nextcloud ? SyncThresholds.nextcloudLookbackSeconds : 0
    }

    private func processNewEpisodes(_ newEpisodes: [Episode], _ podcastManager: PodcastManager,
                                    _ playerManager: PlayerManager, _ downloadManager: DownloadManager,
                                    _ settingsManager: SettingsManager) async {
        await podcastManager.processNewEpisodes(
            newEpisodes,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager
        )
    }

    private func syncNotesIfEnabled(_ podcastManager: PodcastManager, _ settingsManager: SettingsManager) async {
        if settingsManager.nextcloudNotesSyncEnabled,
           let profile = settingsManager.activeProfile,
           profile.profileType == .gpodder,
           let baseUrl = profile.baseUrl,
           let username = profile.username,
           let password = KeychainHelper.shared.password(forProfileId: profile.id) {
            let annotationService = podcastManager.annotationService!
            let allAnnotations = annotationService.getAllAnnotations()

            switch settingsManager.nextcloudNotesMode {
            case .webdav:
                let result = await NextcloudNotesService.syncToNextcloud(
                    annotations: allAnnotations,
                    baseUrl: baseUrl,
                    username: username,
                    password: password,
                    folder: settingsManager.nextcloudNotesFolder,
                    ledgerProfileId: profile.id
                )
                logger.info("gPodder sync: notes WebDAV sync — \(result.uploaded) uploaded, \(result.skipped) unchanged, \(result.failed) failed")

            case .notesApi:
                let result = await NextcloudNotesAPIService.syncToNextcloud(
                    annotations: allAnnotations,
                    baseUrl: baseUrl,
                    username: username,
                    password: password,
                    ledgerProfileId: profile.id
                )
                logger.info("gPodder sync: notes API sync — \(result.created) created, \(result.updated) updated, \(result.skipped) unchanged, \(result.failed) failed")
            }
        }
    }
}

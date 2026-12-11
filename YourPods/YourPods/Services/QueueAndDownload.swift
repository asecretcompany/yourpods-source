// YourPods/YourPods/Services/QueueAndDownload.swift
import Foundation

/// Download from search or a shared link: add the episode to the end of Up Next if it isn't
/// there yet, then request its download under the tapped rule.
@MainActor
enum QueueAndDownload {
    /// - Parameter privacyMode: the global P3 setting, used when the episode's show has no setting of its own.
    ///   A show opened from search or a shared link can be one the user already follows, so its own
    ///   `privacyMode` wins when it has one: the same order as `DownloadRequest.make`.
    /// - Returns: true when the episode was added to Up Next.
    @discardableResult
    static func perform(_ item: QueueItem, privacyMode: Bool, player: PlayerManager, podcastManager: PodcastManager,
                        downloadManager: DownloadManager, requestDownload: DownloadRequestAction) async throws -> Bool {
        try await player.audioManager.performQueueMutation { [weak player, weak podcastManager, weak downloadManager] in
            guard let player, let podcastManager, let downloadManager else { throw CancellationError() }
            let item = player.preparedExternalItem(item)
            // Adds only when it is neither playing nor queued, with the relisten bookkeeping a drop of the item gets.
            let added = player.enqueueExternalItem(item, playNext: false)
            if !downloadManager.isDownloaded(item.id) {
                let followed = podcastManager.subscriptions.first(where: { $0.url == item.podcastUrl })
                let resolved = followed?.effectiveSettings.privacyMode ?? privacyMode
                requestDownload(DownloadRequest(queueItem: item, privacyMode: resolved), using: downloadManager)
            }
            return added
        }
    }
}

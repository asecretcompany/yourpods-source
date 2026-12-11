import Foundation

/// Which cleanup policy applies to a download: the subscribed
/// show's own setting, else the one captured when it was unsubscribed, else the global one.
enum DownloadCleanupResolver {
    static func policy(perPodcast: DownloadCleanupPolicy?, captured: DownloadCleanupPolicy?,
                       global: DownloadCleanupPolicy) -> DownloadCleanupPolicy {
        perPodcast ?? captured ?? global
    }
}

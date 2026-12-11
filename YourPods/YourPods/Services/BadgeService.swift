import Foundation
import os
import SwiftData
import UserNotifications

/// Manages the app icon badge count showing unplayed episodes.
///
/// Badge count = total unplayed episodes across all subscriptions.
/// Independent from notifications — users can enable badges, notifications, or both.
///
/// Integration points:
/// - `processNewEpisodes()` — update after new episodes discovered
/// - `scenePhase == .active` — recalculate on foreground
/// - Episode marked as played — decrement
///
/// On the Mac, `DockTileBadgeCenter` draws the count on the Dock icon.
@MainActor
final class BadgeService {
    static let shared = BadgeService()
    
    private let logger = Logger(subsystem: "com.yourpods", category: "BadgeService")
    
    /// Injected for testing. Defaults to the real notification center.
    var notificationCenter: BadgeNotificationCenterProtocol = BadgeNotificationCenterWrapper()
    
    weak var podcastManager: PodcastManager?
    weak var settingsManager: SettingsManager?
    
    /// Bumped by every `updateBadgeCount()`, so a count overtaken by a newer update is dropped instead of
    /// overwriting the newer badge.
    private var updateGeneration = 0

    /// Update the app icon badge count based on the current unplayed episode count.
    ///
    /// - When `appBadgeEnabled` is true: badge = total unplayed episodes
    /// - When `appBadgeEnabled` is false: badge = 0 (cleared)
    /// - When the count fails: the badge is left as it is, never set to a silent 0
    func updateBadgeCount() async {
        // Every update bumps it, a clear included: a count still in flight when the badge is turned off must not put
        // the number back after the clear.
        updateGeneration += 1
        let generation = updateGeneration
        guard let settingsManager else {
            logger.warning("BadgeService: settingsManager not available — clearing badge")
            await setBadge(0)
            return
        }
        
        guard settingsManager.appBadgeEnabled else {
            logger.debug("BadgeService: badge disabled — clearing")
            await setBadge(0)
            return
        }
        
        guard let count = await calculateUnplayedCount() else {
            logger.error("BadgeService: unplayed count failed — leaving the badge unchanged")
            return
        }
        guard generation == updateGeneration else {
            logger.debug("BadgeService: count overtaken by a newer update — dropped")
            return
        }
        logger.info("BadgeService: updating badge to \(count) unplayed episodes")
        await setBadge(count)
    }
    
    /// Calculate the number of unplayed episodes across all subscriptions, or nil when the store count fails.
    ///
    /// Counts with the store off the main actor (audit 10.4): it runs after every sync and on every foreground, and
    /// walking each subscription's to-many relationship faulted every `Episode` of the library on main. Reads saved
    /// rows only, because the count runs on its own `ModelContext`.
    func calculateUnplayedCount() async -> Int? {
        guard let podcastManager else {
            logger.debug("BadgeService: podcastManager not available — returning 0")
            return 0
        }
        let subscriptions = podcastManager.subscriptions
        let subscribedURLs = Set(subscriptions.map(\.url))
        guard !subscribedURLs.isEmpty,
              let container = subscriptions.lazy.compactMap({ $0.modelContext }).first?.container else {
            logger.debug("BadgeService: no subscriptions in a store — returning 0")
            return 0
        }
        // Shelved episodes are excluded explicitly. They used to fall out of this count for free, because hiding
        // wrote `isPlayed = true`. Now that hiding leaves played state alone, an omitted hidden check would badge the
        // user with their entire hidden back catalogue.
        let hidden = podcastManager.episodeActionSync.hiddenEpisodeGuids
        do {
            return try await Self.countUnplayed(in: container, subscribedURLs: subscribedURLs, hidden: hidden)
        } catch {
            logger.error("BadgeService: unplayed count fetch failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Hidden guids per `IN` list. Large libraries hide tens of thousands of episodes (the first-subscribe sweep), and
    /// one SQL `IN` list of that size is fragile.
    private nonisolated static let hiddenChunkSize = 500

    /// One `fetchCount` of unplayed, non-stale episodes per subscribed show, minus the hidden ones among them, which are
    /// the only rows this reads.
    @concurrent
    private nonisolated static func countUnplayed(in container: ModelContainer,
                                                  subscribedURLs: Set<String>,
                                                  hidden: Set<String>) async throws -> Int {
        let context = ModelContext(container)
        var total = 0
        for url in subscribedURLs {
            total += try context.fetchCount(FetchDescriptor<Episode>(
                predicate: #Predicate { $0.podcast?.url == url && !$0.isPlayed && !$0.isStale }))
        }
        let hiddenGuids = Array(hidden)
        for start in stride(from: 0, to: hiddenGuids.count, by: hiddenChunkSize) {
            let chunk = Array(hiddenGuids[start..<min(start + hiddenChunkSize, hiddenGuids.count)])
            let rows = try context.fetch(FetchDescriptor<Episode>(
                predicate: #Predicate { chunk.contains($0.guid) && !$0.isPlayed && !$0.isStale }))
            total -= rows.filter { $0.podcast.map { subscribedURLs.contains($0.url) } ?? false }.count
        }
        return total
    }
    
    // MARK: - Private
    
    private func setBadge(_ count: Int) async {
        do {
            try await notificationCenter.setBadgeCount(count)
        } catch {
            logger.error("BadgeService: failed to set badge count: \(error.localizedDescription)")
        }
    }
}

// MARK: - Badge Notification Center Protocol

/// Protocol wrapping badge-setting capability for testability.
protocol BadgeNotificationCenterProtocol: Sendable {
    func setBadgeCount(_ count: Int) async throws
}

/// Production wrapper using UNUserNotificationCenter.
final class BadgeNotificationCenterWrapper: BadgeNotificationCenterProtocol {
    func setBadgeCount(_ count: Int) async throws {
        try await UNUserNotificationCenter.current().setBadgeCount(count)
    }
}

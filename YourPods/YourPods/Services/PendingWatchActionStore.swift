import Foundation
import os

/// A Watch action naming an episode this iPhone has not seen yet: one the Watch found by reading
/// the podcast's feed itself.
struct PendingWatchAction: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case markAsPlayed
        case updateProgress
    }

    let kind: Kind
    let guid: String
    /// The feed the Watch read. Guids are unique per podcast only, so the apply matches on both.
    let feedUrl: String
    /// Seconds into the episode; `updateProgress` only.
    let position: Int?
    /// When the Watch observed it (`sentAt`), so a completion carries that instant.
    let eventTime: Date
}

/// Watch actions kept until a feed refresh brings their episode in. Bounded by count and age, like
/// `BulkActionUndoStore`. One entry per episode and kind; a newer observation replaces an older one,
/// and an older one that arrives late is ignored.
final class PendingWatchActionStore {

    private static let logger = Logger(subsystem: "com.yourpods", category: "sync")

    private let defaults: UserDefaults
    private let key: String
    private let maxEntries: Int
    private let retention: TimeInterval

    init(defaults: UserDefaults = .standard, key: String = "pendingWatchActions",
         maxEntries: Int = 50, retention: TimeInterval = 30 * 86_400) {
        self.defaults = defaults
        self.key = key
        self.maxEntries = maxEntries
        self.retention = retention
    }

    /// Unexpired entries, newest first.
    func entries(now: Date = Date()) -> [PendingWatchAction] {
        guard let data = defaults.data(forKey: key) else { return [] }
        guard let decoded = try? JSONDecoder().decode([PendingWatchAction].self, from: data) else {
            Self.logger.error("Kept Watch actions could not be read — treated as none")
            return []
        }
        let cutoff = now.addingTimeInterval(-retention)
        return decoded
            .filter { $0.eventTime > cutoff }
            .sorted { $0.eventTime > $1.eventTime }
    }

    func record(_ action: PendingWatchAction, now: Date = Date()) {
        var all = entries(now: now)
        // Guids are unique per podcast only: one entry per episode of a feed, and per kind.
        if let existing = all.first(where: {
            $0.guid == action.guid && $0.feedUrl == action.feedUrl && $0.kind == action.kind
        }), existing.eventTime > action.eventTime {
            Self.logger.debug("Kept Watch \(action.kind.rawValue) for \(action.guid) not replaced: a newer one is kept")
            return
        }
        all.removeAll { $0.guid == action.guid && $0.feedUrl == action.feedUrl && $0.kind == action.kind }
        all.append(action)
        persist(Array(all.sorted { $0.eventTime > $1.eventTime }.prefix(maxEntries)))
    }

    func remove(_ applied: [PendingWatchAction], now: Date = Date()) {
        guard !applied.isEmpty else { return }
        persist(entries(now: now).filter { !applied.contains($0) })
    }

    private func persist(_ entries: [PendingWatchAction]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: key)
    }
}

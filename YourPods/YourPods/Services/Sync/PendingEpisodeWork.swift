import Foundation
import CryptoKit
import SwiftData

/// Local, versioned processing owed for one committed RSS discovery.
struct PendingEpisodeWork: Codable, Sendable, Equatable {
    enum Disposition: String, Codable, Sendable {
        case pending, accepted, suppressed
    }

    var version = 1
    let eventID: UUID
    let ownerKey: String
    let notificationBatchID: UUID
    var queue: Disposition = .pending
    var download: Disposition = .pending
    var notification: Disposition = .pending
    /// A listener decision prevents a new alert, while an existing envelope can still
    /// be reconciled against system evidence before its disposition is settled.
    var notificationSuppressedByListener: Bool? = nil
    var automaticQueueIntent: UUID?
    var notificationEnvelope: FrozenEpisodeNotification? = nil
}

/// Immutable request content and membership saved before handing an alert to the system.
struct FrozenEpisodeNotification: Codable, Sendable, Equatable {
    let requestID: UUID
    let memberEventIDs: [UUID]
    let podcastURL: String
    let title: String
    let body: String
    let categoryIdentifier: String

    var systemIdentifier: String { "new-episode-\(requestID.uuidString)" }
}

struct NotificationEnvelopeAssignment: Sendable {
    let envelope: FrozenEpisodeNotification
    let members: [PendingEpisodeWorkSnapshot]
}

/// Value snapshot; persistence updates always match this exact episode, owner and event.
struct PendingEpisodeWorkSnapshot: Sendable, Equatable {
    let episodeID: PersistentIdentifier
    let eventID: UUID
    let ownerKey: String
    let feedURL: String
    let episodeGUID: String
    let work: PendingEpisodeWork
    let queueItem: QueueItem?
    let isPlayed: Bool
    let isStale: Bool
    let isInteracted: Bool
    let autoQueueModeRawValue: String?
    let autoDownloadNewEpisodes: Bool?
    let notificationsEnabled: Bool?
    let episodeTitle: String
    let podcastTitle: String
    let publishedAt: Date?
    let sourceAudioURL: String?
    let seasonNumber: Int?
    let episodeNumber: Double?
    let feedItemIndex: Int?

    func precedes(_ other: PendingEpisodeWorkSnapshot) -> Bool {
        let leftDate = queueItem?.pubDate ?? .distantPast
        let rightDate = other.queueItem?.pubDate ?? .distantPast
        if leftDate != rightDate { return leftDate > rightDate }
        if (seasonNumber ?? -1) != (other.seasonNumber ?? -1) {
            return (seasonNumber ?? -1) > (other.seasonNumber ?? -1)
        }
        if (episodeNumber ?? -1) != (other.episodeNumber ?? -1) {
            return (episodeNumber ?? -1) > (other.episodeNumber ?? -1)
        }
        if (feedItemIndex ?? Int.max) != (other.feedItemIndex ?? Int.max) {
            return (feedItemIndex ?? Int.max) < (other.feedItemIndex ?? Int.max)
        }
        return episodeGUID < other.episodeGUID
    }
}

/// Compact frozen ordering facts for one pending row. No QueueItem or decoded work payload is retained
/// across awaits; exact action snapshots are reread from SyncStore one page at a time.
struct PendingEpisodeWorkOrderEntry: Sendable {
    let episodeID: PersistentIdentifier
    let feedURL: String?
    let episodeGUID: String
    let pubDate: Date?
    let seasonNumber: Int?
    let episodeNumber: Double?
    let feedItemIndex: Int?

    func precedesWithinFeed(_ other: PendingEpisodeWorkOrderEntry) -> Bool {
        let leftDate = pubDate ?? .distantPast
        let rightDate = other.pubDate ?? .distantPast
        if leftDate != rightDate { return leftDate > rightDate }
        if (seasonNumber ?? -1) != (other.seasonNumber ?? -1) {
            return (seasonNumber ?? -1) > (other.seasonNumber ?? -1)
        }
        if (episodeNumber ?? -1) != (other.episodeNumber ?? -1) {
            return (episodeNumber ?? -1) > (other.episodeNumber ?? -1)
        }
        if (feedItemIndex ?? Int.max) != (other.feedItemIndex ?? Int.max) {
            return (feedItemIndex ?? Int.max) < (other.feedItemIndex ?? Int.max)
        }
        return episodeGUID < other.episodeGUID
    }
}

/// Finite, process-local raw identity/order index for one pending-work pass. Full value snapshots are
/// materialized only for one <=100-row page. The raw list is frozen before any effects mutate the query.
struct PendingEpisodeWorkCursor: Sendable {
    let ownerKey: String
    private let entries: [PendingEpisodeWorkOrderEntry]
    private let feedRanges: [String: Range<Int>]
    private let orderedFeedURLs: [String]
    private let notificationEpisodeIDs: [UUID: PersistentIdentifier]
    private(set) var offset = 0

    init(ownerKey: String, entries: [PendingEpisodeWorkOrderEntry],
         notificationEpisodeIDs: [UUID: PersistentIdentifier] = [:]) {
        self.ownerKey = ownerKey
        self.notificationEpisodeIDs = notificationEpisodeIDs
        let sorted = entries.sorted { left, right in
            switch (left.feedURL, right.feedURL) {
            case let (lhs?, rhs?) where lhs != rhs: return lhs < rhs
            case (nil, .some(_)): return false
            case (.some(_), nil): return true
            default: return left.precedesWithinFeed(right)
            }
        }
        self.entries = sorted
        self.orderedFeedURLs = Array(Set(sorted.compactMap(\.feedURL))).sorted()
        var ranges: [String: Range<Int>] = [:]
        var index = 0
        while index < sorted.count {
            guard let feedURL = sorted[index].feedURL else { index += 1; continue }
            let start = index
            while index < sorted.count, sorted[index].feedURL == feedURL { index += 1 }
            ranges[feedURL] = start..<index
        }
        self.feedRanges = ranges
    }

    var isExhausted: Bool { offset >= entries.count }
    var episodeIDs: [PersistentIdentifier] { entries.map(\.episodeID) }
    var feedURLs: [String] { orderedFeedURLs }

    func episodeIDs(forNotificationEvents events: [UUID]) -> [PersistentIdentifier] {
        guard events.count <= 100, Set(events).count == events.count else { return [] }
        return events.compactMap { notificationEpisodeIDs[$0] }
    }

    func pageCount(feedURL: String, limit: Int = 100) -> Int {
        guard limit > 0, let range = feedRanges[feedURL] else { return 0 }
        let size = min(limit, 100)
        return (range.count + size - 1) / size
    }

    /// `page` is the stable forward page number; priority callers reverse page numbers, not row order.
    func pageIDs(feedURL: String, page: Int, limit: Int = 100) -> [PersistentIdentifier] {
        guard limit > 0, page >= 0, let range = feedRanges[feedURL] else { return [] }
        let size = min(limit, 100)
        let start = range.lowerBound + page * size
        guard start < range.upperBound else { return [] }
        return entries[start..<min(start + size, range.upperBound)].map(\.episodeID)
    }

    /// Compatibility traversal for tests and consumers needing one forward raw pass.
    mutating func nextPage(limit: Int = 100) -> [PersistentIdentifier] {
        guard limit > 0, !isExhausted else { return [] }
        let end = min(offset + min(limit, 100), entries.count)
        defer { offset = end }
        return Array(entries[offset..<end].map(\.episodeID))
    }
}

/// Exact source selected by a listener; an optional row ID additionally fences a live library model.
struct EpisodeDiscoveryTarget: Sendable, Hashable {
    var episodeID: PersistentIdentifier?
    let feedURL: String
    let episodeGUID: String
    let audioURL: String?
}

/// Values from an exact committed row, for already-held UI models that a legacy save may write.
/// This is a projection of store authority, never a second processing decision or restore source.
struct EpisodeDiscoverySuppressionReceipt: Sendable {
    struct Row: Sendable, Equatable {
        let episodeID: PersistentIdentifier
        let feedURL: String
        let episodeGUID: String
        let audioURL: String?
        let ownerKey: String?
        let data: Data?
    }
    let rows: [Row]
}

enum PendingEpisodeWorkAction: Sendable { case queue, download }

/// Acknowledges only named terminal actions; nil leaves an independent action unchanged.
struct EpisodeWorkAcknowledgement: Sendable {
    let episodeID: PersistentIdentifier
    let eventID: UUID
    let ownerKey: String
    let feedURL: String
    let episodeGUID: String
    let audioURL: String?
    var queue: PendingEpisodeWork.Disposition?
    var download: PendingEpisodeWork.Disposition?
    var notification: PendingEpisodeWork.Disposition?
    var notificationEnvelopeID: UUID? = nil
}

/// A non-secret local binding identity. Renaming an account display label does not change its binding;
/// editing its backend, address, username or server profile does. An unsaved Vault is a separate owner.
enum EpisodeDiscoveryOwner {
    static func key(profile: ServerProfile?, activeProfileID: String?) -> String {
        guard let profileID = profile?.id ?? activeProfileID else { return "legacy-vault" }
        let components = [
            profile?.isLocal == true ? "vault" : (profile?.profileType.rawValue ?? "unresolved"),
            profile?.baseUrl ?? "", profile?.username ?? "", profile?.proProfileName ?? ""
        ]
        // Length-prefix components so embedded delimiters cannot alias another binding. The fingerprint
        // also keeps usernames and any private feed/server URL components out of the persisted owner key.
        return "profile:\(profileID):\(fingerprint(components))"
    }

    static func profilelessGPodderKey(baseURL: String, username: String, flavor: GPodderClient.ServerFlavor) -> String {
        "profileless-remote:\(fingerprint([flavor.rawValue, baseURL, username]))"
    }

    private static func fingerprint(_ components: [String]) -> String {
        let identity = components.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

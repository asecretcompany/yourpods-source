import Foundation
import os

/// Up Next rows the listener removed, held out of every incoming queue pull until a confirmed push carries the removal.
///
/// A row the listener removed comes back when a pull lands before the write that carries the removal. An episode's
/// `DELETE /queue` tombstone protects it against other devices' stale pushes, not against this device's own pull.
/// A clip or topic row has no tombstone, and only a clips-declared push removes it;
/// a clip row is keyed by `(episodeUrl, clipId)` and requires the hold-out to cover every
/// `GET /queue` and the 409 re-merge. This type is the record and its pure rules; `PlayerManager` records and clears it,
/// one record per profile.
///
/// Every listener removal is held, on every profile type, because a paused Sync Unlock profile resumes with a full sync.
/// On a profile that does not sync the queue nothing reads it, and `maxAge` ages it out.
struct QueueRemovalHoldout: Codable, Equatable, Sendable {
    /// One removed row.
    struct Entry: Codable, Equatable, Sendable {
        let episodeUrl: String
        /// Episode rows: the local row id. Nil on a clip row.
        let episodeGuid: String?
        /// Clip and topic rows: the wire id (`ultra-moment:` / `ultra-topic:`). Nil on an episode row.
        let clipId: String?
        /// The hold's place in this hold-out's order: a push built at `n` carries the removals held at `n` or before.
        let sequence: UInt64
        let removedAt: Date

        /// Whether this entry names the server row. An episode entry names an episode row (no `clip`) by url or by guid,
        /// as `PlayerManager.SyncRowIndex` does. A clip entry names a clip row by its clip id under any url: the server
        /// stores one clip pushed under two url spellings as two rows, and the local queue collapses them to one.
        /// An entry never names a row of the other kind.
        fileprivate func holds(_ row: QueueSyncItem) -> Bool {
            if let clipId { return row.clip?.id == clipId }
            guard row.clip == nil else { return false }
            if row.episodeUrl == episodeUrl { return true }
            guard let episodeGuid, let rowGuid = row.episodeGuid else { return false }
            return rowGuid == episodeGuid
        }

        /// Whether both entries name the same local row (the same removal, recorded again).
        fileprivate func isSameRow(as other: Entry) -> Bool {
            if let clipId { return other.clipId == clipId }
            guard other.clipId == nil else { return false }
            if other.episodeUrl == episodeUrl { return true }
            guard let episodeGuid, let otherGuid = other.episodeGuid else { return false }
            return otherGuid == episodeGuid
        }
    }

    private(set) var entries: [Entry] = []
    /// The sequence of the newest hold. It never goes back, whatever retires or expires, so a push built at `n` compares
    /// correctly against holds made after it.
    private(set) var lastSequence: UInt64 = 0

    var isEmpty: Bool { entries.isEmpty }

    /// How long a removal is held before it ages out. The approved default: a removal whose confirming
    /// push never lands must not hide a row from this profile indefinitely.
    static let maxAge: TimeInterval = 24 * 3600
    static let defaultsKeyPrefix = "proQueueRemovalHoldoutV1."
    /// One key per profile: a hold-out belongs to the profile whose queue the listener edited.
    static func defaultsKey(owner: String) -> String { defaultsKeyPrefix + owner }

    private static let logger = Logger(subsystem: "com.yourpods", category: "sync")

    // MARK: - Recording

    /// Records the removal of `item`, replacing an earlier entry for the same row with a new sequence and date.
    mutating func hold(_ item: QueueItem, at date: Date) {
        lastSequence &+= 1
        let entry = Entry(episodeUrl: item.audioUrl,
                          episodeGuid: item.isClipRow ? nil : item.id,
                          clipId: item.queueClip?.id,
                          sequence: lastSequence,
                          removedAt: date)
        entries.removeAll { $0.isSameRow(as: entry) }
        entries.append(entry)
    }

    // MARK: - Applying

    /// Whether any entry names `row`.
    func holds(_ row: QueueSyncItem) -> Bool {
        entries.contains { $0.holds(row) }
    }

    /// `rows` without the held ones, and how many were held. A held row the local queue has again is kept: the listener
    /// re-added it, and `live` is the queue as it is now.
    func excludingHeld(_ rows: [QueueSyncItem], live: [QueueItem]) -> (kept: [QueueSyncItem], held: Int) {
        guard !entries.isEmpty else { return (rows, 0) }
        var liveClipIds = Set<String>()
        var liveGuids = Set<String>()
        var liveUrls = Set<String>()
        for item in live {
            if let clip = item.queueClip {
                liveClipIds.insert(clip.id)
            } else {
                liveGuids.insert(item.id)
                liveUrls.insert(item.audioUrl)
            }
        }
        var kept: [QueueSyncItem] = []
        var held = 0
        for row in rows {
            guard holds(row) else { kept.append(row); continue }
            let reAdded: Bool
            if let clip = row.clip {
                reAdded = liveClipIds.contains(clip.id)
            } else {
                reAdded = liveUrls.contains(row.episodeUrl) || (row.episodeGuid.map(liveGuids.contains) ?? false)
            }
            if reAdded { kept.append(row) } else { held += 1 }
        }
        return (kept, held)
    }

    // MARK: - Lifecycle

    /// Retires what a confirmed push settled: an entry held at or before `sequence`, the sequence the payload was built at.
    /// A removal held after that is not in the payload, so it stays. A clip entry also stays when the push was not
    /// `declared` and the payload has no row it holds: an undeclared push cannot remove a clip row, so the removal was not
    /// carried. A payload that does carry the row means the listener re-added it, and that entry retires too.
    ///
    /// - Returns: How many entries retired.
    @discardableResult
    mutating func retire(afterConfirmedPush payload: [QueueSyncItem], builtAt sequence: UInt64, declared: Bool) -> Int {
        let before = entries.count
        entries.removeAll { entry in
            guard entry.sequence <= sequence else { return false }
            if entry.clipId != nil, !declared, !payload.contains(where: entry.holds) { return false }
            return true
        }
        return before - entries.count
    }

    /// Drops entries older than `maxAge`.
    ///
    /// - Returns: How many entries dropped.
    @discardableResult
    mutating func dropExpired(now: Date) -> Int {
        let before = entries.count
        entries.removeAll { now.timeIntervalSince($0.removedAt) > Self.maxAge }
        return before - entries.count
    }

    // MARK: - Persistence

    /// The hold-out saved for `owner`; empty when that owner's key is absent or undecodable.
    static func load(owner: String, from defaults: UserDefaults) -> QueueRemovalHoldout {
        let key = defaultsKey(owner: owner)
        guard let data = defaults.data(forKey: key) else { return QueueRemovalHoldout() }
        do {
            return try JSONDecoder().decode(QueueRemovalHoldout.self, from: data)
        } catch {
            logger.error("⟦HOLDOUT⟧ the saved hold-out is unreadable and is treated as empty: \(error.localizedDescription)")
            return QueueRemovalHoldout()
        }
    }

    /// Saves under `owner`'s key, or removes the key when there is nothing to hold.
    func save(owner: String, to defaults: UserDefaults) {
        let key = Self.defaultsKey(owner: owner)
        guard !entries.isEmpty else {
            defaults.removeObject(forKey: key)
            return
        }
        do {
            defaults.set(try JSONEncoder().encode(self), forKey: key)
        } catch {
            Self.logger.error("⟦HOLDOUT⟧ could not save the hold-out: \(error.localizedDescription)")
        }
    }

    /// Removes `owner`'s saved hold-out.
    static func clear(owner: String, from defaults: UserDefaults) {
        defaults.removeObject(forKey: defaultsKey(owner: owner))
    }
}

import Foundation

/// A reversible bulk or multi-select episode action.
///
/// Captures each episode's state *before* the action lands, so undo restores
/// what was actually there rather than applying a guessed inverse. "Mark all
/// as played" over a partially-listened show is the case that makes the
/// difference: inverting it would clear plays the user made by hand.
struct BulkActionUndo: Codable, Equatable, Identifiable {

    enum Kind: String, Codable, CaseIterable {
        case markPlayed
        case markUnplayed
        case hide
        case unhide
    }

    /// One episode's state as it was immediately before the action.
    struct PriorState: Codable, Equatable {
        var guid: String
        var wasPlayed: Bool
        var wasHidden: Bool
        var listenedSeconds: Int
        /// The `play` still waiting in the outbox for this episode when the action ran (a position the server has not
        /// heard). The action replaces that outbox entry, so an undo that the server never learned about puts it back,
        /// with the stamp it was observed at. Nil when nothing was waiting. Optional, so an entry banked by an older build
        /// still decodes.
        var unsentPosition: Int? = nil
        var unsentTotal: Int? = nil
        var unsentTimestamp: Int? = nil
    }

    var id: String
    var kind: Kind
    var podcastUrl: String
    var podcastTitle: String
    var performedAt: Date
    var priorStates: [PriorState]

    var count: Int { priorStates.count }

    /// Names the action for the undo banner and the undo row, so no call site
    /// has to invent its own wording.
    var undoDescription: String {
        switch kind {
        case .markPlayed:
            return String(localized: "bulkUndo.markedPlayed",
                          defaultValue: "Marked \(count) episodes as played",
                          comment: "Undo banner. Argument 1 is the number of episodes.")
        case .markUnplayed:
            return String(localized: "bulkUndo.markedUnplayed",
                          defaultValue: "Marked \(count) episodes as unplayed",
                          comment: "Undo banner. Argument 1 is the number of episodes.")
        case .hide:
            return String(localized: "bulkUndo.hid",
                          defaultValue: "Hid \(count) episodes",
                          comment: "Undo banner. The past tense of 'to hide'. Argument 1 is the number of episodes.")
        case .unhide:
            return String(localized: "bulkUndo.unhid",
                          defaultValue: "Unhid \(count) episodes",
                          comment: "Undo banner. The past tense of 'to unhide' — made hidden episodes visible again. Argument 1 is the number of episodes.")
        }
    }
}

/// Durable log of reversible bulk actions, newest first.
///
/// Durable rather than in-memory on purpose. A toast is the fast path, but the
/// user who realises tomorrow that they wiped a show still needs it back — and
/// the old "Mark All as Played" dialog told them, truthfully, that it could not
/// be undone at all.
///
/// Bounded twice, because this lives in `UserDefaults`: by entry count and by
/// age. A month-old restore would put back state the user has since changed by
/// hand, which is its own kind of data loss.
final class BulkActionUndoStore {

    private let defaults: UserDefaults
    private let key: String
    private let maxEntries: Int
    private let retention: TimeInterval
    /// The log as last read or written, so a view body asking for the newest entry doesn't decode it again.
    /// This store is the key's only writer.
    private var decoded: [BulkActionUndo]?

    init(
        defaults: UserDefaults = .standard,
        key: String = "bulkActionUndoLog",
        maxEntries: Int = 10,
        retention: TimeInterval = 30 * 86_400
    ) {
        self.defaults = defaults
        self.key = key
        self.maxEntries = maxEntries
        self.retention = retention
    }

    /// Newest first, with expired entries dropped.
    func entries(now: Date = Date()) -> [BulkActionUndo] {
        let decoded: [BulkActionUndo]
        if let cached = self.decoded {
            decoded = cached
        } else {
            decoded = defaults.data(forKey: key)
                .flatMap { try? JSONDecoder().decode([BulkActionUndo].self, from: $0) } ?? []
            self.decoded = decoded
        }

        let cutoff = now.addingTimeInterval(-retention)
        return decoded
            .filter { $0.performedAt > cutoff }
            .sorted { $0.performedAt > $1.performedAt }
    }

    func record(_ entry: BulkActionUndo, now: Date = Date()) {
        var all = entries(now: now)
        all.removeAll { $0.id == entry.id }
        all.append(entry)
        let trimmed = Array(all.sorted { $0.performedAt > $1.performedAt }.prefix(maxEntries))
        persist(trimmed)
    }

    /// The newest reversible action for one podcast.
    ///
    /// Scoped rather than global: a newer action on a different show must not
    /// be offered as this show's undo.
    func mostRecent(forPodcastUrl podcastUrl: String, now: Date = Date()) -> BulkActionUndo? {
        entries(now: now).first { $0.podcastUrl == podcastUrl }
    }

    /// Undo is one-shot — applying an entry must consume it, or the button
    /// stays live and a second tap re-applies a now-stale restore.
    func remove(id: String, now: Date = Date()) {
        persist(entries(now: now).filter { $0.id != id })
    }

    private func persist(_ entries: [BulkActionUndo]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: key)
        decoded = entries
    }
}

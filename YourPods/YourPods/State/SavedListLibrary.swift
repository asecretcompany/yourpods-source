import Foundation
import Observation
import OSLog

/// What `SavedListLibrary.add` did with a draft.
enum SavedListAddOutcome: Equatable {
    /// The row went on the end of the list.
    case added
    /// The list already holds the row (same exact episode URL and clip id), so nothing was written.
    case alreadyThere
}

/// Why `SavedListLibrary` refused an edit.
enum SavedListError: Error, Equatable {
    /// The name is empty after trimming, over 120 code points, or holds U+0000.
    case invalidName
    /// The device already holds `SavedListRules.maxLists` live lists.
    case tooManyLists
    /// The list holds, or would hold, more than `SavedListRules.maxItems` items.
    case listFull
    /// An item holds U+0000, or its episode URL is empty or over 2,048 UTF-8 bytes.
    case unstorableItem
    /// There is no live list with that id.
    case notFound
}

/// The saved lists ("Playlists" on screen) this device holds: what the views show, the listener's edits, and the
/// entry points the sync engine uses. Lists are device-wide, not per sync profile, and live in files (see
/// `SavedListFileStore`), never in SwiftData.
///
/// An edit changes memory at once and queues its file write on one ordered chain, so two edits can never land on
/// disk out of order. Only the listener's own edits call `onLocalWrite`; the sync-facing methods never do, so the
/// engine's writes don't ask for another sync.
@MainActor @Observable final class SavedListLibrary {
    private nonisolated static let log = Logger(subsystem: "com.yourpods", category: "lists")

    /// The live lists, oldest first: tombstones are not here. Empty until `load()` has run.
    private(set) var lists: [SavedList] = []
    /// True once `load()` has read the directory.
    private(set) var isLoaded = false
    /// Called after every edit the listener made and the library saved. The sync engine hangs its debounced pass
    /// here. A refused edit, and one that changes nothing, does not call it.
    @ObservationIgnored var onLocalWrite: (() -> Void)?

    private let store: SavedListFileStore
    private let now: () -> Date
    /// Every list the device holds, tombstones included, by `createdAt` then id. `lists` is its live part.
    @ObservationIgnored private var records: [SavedList] = []
    /// The newest queued file operation. Each one waits for the one before it.
    @ObservationIgnored private var writeChain: Task<Void, Never>?

    /// `now` stamps `createdAt` and every `namedAt`; tests inject a clock.
    init(store: SavedListFileStore, now: @escaping () -> Date = Date.init) {
        self.store = store
        self.now = now
    }

    // MARK: - Loading

    /// Reads every list file, and sets `isLoaded` once the lists were really read (a directory that does not exist
    /// yet counts as read; a file that is unreadable or corrupt is skipped). When the directory cannot be listed, or
    /// a file is sealed (before first unlock), this logs, changes no records and leaves `isLoaded` false, and a
    /// later call retries. A list the listener already edited before this finished stays as it is in memory. A load that
    /// ends after another has loaded appends nothing: it read the disk before that one ended, so its snapshot can
    /// hold a list purged since.
    func load() async {
        await flushPendingWrites()
        let onDisk: [SavedList]
        do {
            onDisk = try await store.loadAll()
        } catch {
            Self.log.error("Saved lists: could not read the lists, so the library is not loaded: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard !isLoaded else {
            Self.log.debug("Saved lists: another load ended first; this read is not applied")
            return
        }
        let known = Set(records.map(\.id))
        records.append(contentsOf: onDisk.filter { !known.contains($0.id) })
        records.sort(by: Self.createdOrder)
        publish()
        isLoaded = true
    }

    /// Waits until every file write and removal queued before this call has landed on disk. For tests and the sync
    /// engine; a view never needs it.
    func flushPendingWrites() async {
        await writeChain?.value
    }

    // MARK: - Listener edits (each saves, then calls onLocalWrite)

    /// Makes a list from `drafts`, dropping any draft whose row an earlier one already holds.
    /// - Throws: `.invalidName`, `.tooManyLists` (100 live lists already), `.listFull` (over 500 drafts) or
    ///   `.unstorableItem` (a draft the server would refuse). Nothing is made then.
    @discardableResult
    func create(name: String, drafts: [SavedListItemDraft]) throws(SavedListError) -> SavedList {
        guard let trimmed = SavedListRules.normalizedName(name) else { throw .invalidName }
        guard lists.count < SavedListRules.maxLists else { throw .tooManyLists }
        guard drafts.count <= SavedListRules.maxItems else { throw .listFull }
        guard drafts.allSatisfy(SavedListRules.isStorable) else { throw .unstorableItem }
        var seen = Set<String>()
        let items = drafts
            .filter { seen.insert(SavedListRules.rowKey(episodeUrl: $0.episodeUrl, clipId: $0.clip?.id)).inserted }
            .map(SavedListItem.init(draft:))
        let stamp = now()
        let list = SavedList(id: SavedListRules.newId(), name: trimmed, namedAt: stamp, createdAt: stamp, items: items,
                             bases: [:], deletedLocally: false, needsReread: false, uploadBlocked: false)
        save(list)
        onLocalWrite?()
        return list
    }

    /// Renames the live list and stamps `namedAt` with now. An unknown id does nothing.
    /// - Throws: `.invalidName`.
    func rename(_ id: String, to name: String) throws(SavedListError) {
        guard var current = list(id) else { return Self.logSkipped("rename", "no live list", id: id) }
        guard let trimmed = SavedListRules.normalizedName(name) else { throw .invalidName }
        current.name = trimmed
        current.namedAt = now()
        save(current)
        onLocalWrite?()
    }

    /// Deletes the live list. A list synced with any account, or sent to one in a create whose answer never came
    /// (`createSentTo`), stays on disk as a hidden tombstone until each of those accounts has been told
    /// (`dropBase`); any other is purged at once. An unknown id does nothing.
    func delete(_ id: String) {
        guard var current = list(id) else { return Self.logSkipped("delete", "no live list", id: id) }
        if current.bases.isEmpty && (current.createSentTo ?? []).isEmpty {
            discard(id)
        } else {
            current.deletedLocally = true
            save(current)
        }
        onLocalWrite?()
    }

    /// Appends the row at the end of the list, unless the list already holds it.
    /// - Throws: `.notFound` (no live list has that id), `.unstorableItem`, or `.listFull` (500 items already).
    @discardableResult
    func add(_ draft: SavedListItemDraft, to id: String) throws(SavedListError) -> SavedListAddOutcome {
        guard var current = list(id) else { throw .notFound }
        guard SavedListRules.isStorable(draft) else { throw .unstorableItem }
        let key = SavedListRules.rowKey(episodeUrl: draft.episodeUrl, clipId: draft.clip?.id)
        guard !current.items.contains(where: { $0.rowKey == key }) else {
            Self.logSkipped("add", "the list already holds the row", id: id)
            return .alreadyThere
        }
        guard current.items.count < SavedListRules.maxItems else { throw .listFull }
        current.items.append(SavedListItem(draft: draft))
        save(current)
        onLocalWrite?()
        return .added
    }

    /// Removes the item from the list. An unknown list or item does nothing.
    func remove(itemId: String, from id: String) {
        guard var current = list(id) else { return Self.logSkipped("remove", "no live list", id: id) }
        guard current.items.contains(where: { $0.id == itemId }) else {
            return Self.logSkipped("remove", "no such item", id: id)
        }
        current.items.removeAll { $0.id == itemId }
        save(current)
        onLocalWrite?()
    }

    /// Moves the items at `fromOffsets` so they sit before the item that is now at `toOffset`, the way SwiftUI's
    /// `onMove` hands them over. An unknown list, an offset out of range and a move that changes nothing do nothing.
    func move(in id: String, fromOffsets: IndexSet, toOffset: Int) {
        guard let original = list(id) else { return Self.logSkipped("move", "no live list", id: id) }
        guard !fromOffsets.isEmpty,
              fromOffsets.allSatisfy({ original.items.indices.contains($0) }),
              (0...original.items.count).contains(toOffset) else {
            return Self.logSkipped("move", "an offset is out of range", id: id)
        }
        var moved = original
        let moving = fromOffsets.map { original.items[$0] }
        let removedBefore = fromOffsets.filter { $0 < toOffset }.count
        for index in fromOffsets.reversed() { moved.items.remove(at: index) }
        moved.items.insert(contentsOf: moving, at: toOffset - removedBefore)
        guard moved.items != original.items else { return Self.logSkipped("move", "the order does not change", id: id) }
        save(moved)
        onLocalWrite?()
    }

    /// The live list with that id. Never a tombstone: the engine reaches those through `allRecords()`.
    func list(_ id: String) -> SavedList? {
        lists.first { $0.id == id }
    }

    // MARK: - Sync-facing (the engine's only entry points; they never call onLocalWrite)

    /// Every list the device holds, tombstones included.
    func allRecords() -> [SavedList] {
        records
    }

    /// Replaces the list with the same id, or inserts it, and saves it.
    func apply(_ list: SavedList) {
        save(list)
    }

    /// Forgets the list and deletes its file.
    func purge(_ id: String) {
        discard(id)
    }

    /// Marks every list holding a moment or topic to be read again at the next pass. A tombstone is not read.
    func markClipListsForReread() {
        markForReread { $0.items.contains { $0.clip != nil } }
    }

    /// Marks every list holding one of these rows (`SavedListRules.rowKey`) to be read again at the next pass.
    func markListsForReread(holding rowKeys: Set<String>) {
        markForReread { $0.items.contains { rowKeys.contains($0.rowKey) } }
    }

    /// After an Ultra history purge: removes the moments and topics from every live list that syncs with no account
    /// (no base, no create sent), which no server will purge. A list synced with an account is left to that server's purge and the
    /// re-read it brings. Episode rows stay. Returns the number of rows removed. Not a listener's edit: `onLocalWrite` is not
    /// called.
    @discardableResult
    func removeUltraClipsFromDeviceOnlyLists() -> Int {
        var removed = 0
        for list in lists where list.bases.isEmpty && (list.createSentTo ?? []).isEmpty {
            var stripped = list
            stripped.items.removeAll { $0.clip != nil }
            guard stripped.items.count != list.items.count else { continue }
            removed += list.items.count - stripped.items.count
            save(stripped)
        }
        Self.log.notice("⟦LISTS⟧ purge: removed \(removed, privacy: .public) Ultra rows from lists on this device only")
        return removed
    }

    /// Forgets that the list was synced with `account`, or sent to it in a create, after that account's
    /// `DELETE`. A tombstone left with no base and no create marker is purged: nothing is left to tell.
    func dropBase(for account: String, of id: String) {
        guard var record = records.first(where: { $0.id == id }) else {
            return Self.logSkipped("dropBase", "no such list", id: id)
        }
        let hadBase = record.bases.removeValue(forKey: account) != nil
        let hadMarker = record.createSentTo?.remove(account) != nil
        if record.createSentTo?.isEmpty == true { record.createSentTo = nil }
        if record.deletedLocally && record.bases.isEmpty && record.createSentTo == nil {
            discard(id)
        } else if hadBase || hadMarker {
            save(record)
        }
    }

    /// An account was deleted: every list drops its base and create marker for that account. A tombstone left with
    /// neither is purged.
    func forgetAccount(_ account: String) {
        for record in records where record.bases[account] != nil || record.createSentTo?.contains(account) == true {
            dropBase(for: account, of: record.id)
        }
    }

    // MARK: - Memory and files

    /// Replaces or inserts the record, then queues its file write. Every change to a record comes through here.
    private func save(_ list: SavedList) {
        if let index = records.firstIndex(where: { $0.id == list.id }) {
            records[index] = list
        } else {
            records.append(list)
        }
        records.sort(by: Self.createdOrder)
        publish()
        enqueue { store in
            do {
                try await store.write(list)
            } catch {
                Self.log.error("Saved lists: could not write a list file: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Forgets the record, then queues the removal of its file. Every removal of a record comes through here.
    private func discard(_ id: String) {
        records.removeAll { $0.id == id }
        publish()
        enqueue { store in await store.remove(id: id) }
    }

    private func markForReread(where holds: (SavedList) -> Bool) {
        for var record in records where !record.deletedLocally && !record.needsReread && holds(record) {
            record.needsReread = true
            save(record)
        }
    }

    private func publish() {
        lists = records.filter { !$0.deletedLocally }
    }

    /// Chains the operation behind every earlier one, off the main actor, so file operations run in the order the
    /// edits were made.
    private func enqueue(_ operation: @escaping @Sendable (SavedListFileStore) async -> Void) {
        let store = store
        let previous = writeChain
        writeChain = Task.detached {
            await previous?.value
            await operation(store)
        }
    }

    /// Logs an edit that did nothing, by the list's id only, never its name, items or URLs.
    private static func logSkipped(_ edit: String, _ reason: String, id: String) {
        log.debug("Saved lists: \(edit, privacy: .public) skipped (\(reason, privacy: .public)): \(id, privacy: .public)")
    }

    private static func createdOrder(_ a: SavedList, _ b: SavedList) -> Bool {
        (a.createdAt, a.id) < (b.createdAt, b.id)
    }
}

// MARK: - Items

private extension SavedListItem {
    /// The row for a draft: a new id, and the kind its clip says. The server has not read it, so it is neither
    /// locked nor refused.
    init(draft: SavedListItemDraft) {
        self.init(id: SavedListRules.newId(), kind: Self.kind(of: draft.clip), podcastUrl: draft.podcastUrl,
                  episodeUrl: draft.episodeUrl, episodeGuid: draft.episodeGuid, title: draft.title,
                  podcastTitle: draft.podcastTitle, artUrl: draft.artUrl, clip: draft.clip, locked: false,
                  refused: false)
    }

    /// `episode` without a clip. With one, `moment` or `topic` by the clip id's prefix; an id with neither prefix
    /// is a topic when it has parts, a moment when it has none.
    static func kind(of clip: SavedListClip?) -> String {
        guard let clip else { return "episode" }
        let id = clip.id.lowercased()
        if id.hasPrefix("ultra-topic:") { return "topic" }
        if id.hasPrefix("ultra-moment:") { return "moment" }
        return clip.parts != nil ? "topic" : "moment"
    }

    /// The key two rows share when they are the same row (`SavedListRules.rowKey`).
    var rowKey: String {
        SavedListRules.rowKey(episodeUrl: episodeUrl, clipId: clip?.id)
    }
}

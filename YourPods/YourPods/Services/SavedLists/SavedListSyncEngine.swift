import Foundation
import OSLog

/// Syncs the device's saved lists ("Playlists") with one account's copy on the server.
///
/// A pass reads the index, drops the lists the server tombstoned, walks every list the device holds in `createdAt`
/// order, then pulls the lists the device lacks:
/// - a local tombstone that this account synced is sent its `DELETE`;
/// - a listed list is read when it has no base for this account, its version moved, or it is marked for re-read,
///   merged three ways (`SavedListMerge`), then its diff is pushed;
/// - an unlisted list synced with this account before this pass's index was deleted elsewhere and is purged;
///   any other is uploaded, so switching account never deletes a list.
///
/// Nothing is applied from a copy taken before an await: after each request the engine re-takes the live record and
/// applies only what the answer decided. After every await it stops, applying nothing more, once the
/// account is no longer the current one or the task is cancelled; a systemic failure ends the pass too, with every edit
/// pending. One pass runs at a time.
@MainActor final class SavedListSyncEngine {
    /// What a gated pass syncs with: the client, the account, and a check that both are still the active ones.
    typealias Binding = (client: any SavedListSyncCapable, account: String, isCurrent: @MainActor () -> Bool)

    /// Whether, and with what, `requestPass()` and `passNowIfAllowed(timeout:)` may run a pass. Nil means never: then
    /// lists sync only inside `refreshAndSync()`.
    var gate: (@MainActor () -> Binding?)?

    fileprivate static let log = Logger(subsystem: "com.yourpods", category: "sync")

    /// The lists this engine syncs. Reached from outside only for what is not a pass: an in-app account deletion forgets
    /// that account's bases through it.
    let library: SavedListLibrary
    fileprivate let now: () -> Date
    private let debounce: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    /// The Firebase UID signed in now (`FirebaseAuthProvider.currentUserID`), which `accountKey(for:)` reads.
    private let firebaseUID: @MainActor () -> String?

    /// True from a pass's start to its end.
    private var isRunning = false
    /// Waiting for the running pass to end: a pass waiting its turn, or `waitUntilIdle()`.
    private var passEndWaiters: [CheckedContinuation<Void, Never>] = []
    /// `requestPass()` was called while a pass ran: one more gated pass runs at its end.
    private var rerunRequested = false
    /// The requested pass waiting out the debounce; nil once it has started.
    private var debounced: Task<Void, Never>?
    /// Every task the engine started itself, by serial number; each removes itself when done.
    private var started: [Int: Task<Void, Never>] = [:]
    private var lastSerial = 0
    /// A list a definite `400` refused, as it was then. It is skipped until it changes locally.
    fileprivate var refusedAsInvalid: [String: SavedList] = [:]
    /// The last `/auth/session` Ultra answer `ultraAdvisoryChanged` saw; nil until the first one after launch.
    private var lastUltraAnswer: UltraAnswer?

    /// An `/auth/session` answer as the re-read signal compares it: the account, lowercased, and its Ultra flag.
    private struct UltraAnswer: Equatable {
        let account: String?
        let isUltra: Bool
    }

    /// - Parameters:
    ///   - now: stamps bases and pulled lists; tests inject a clock.
    ///   - debounce: how long `requestPass()` waits for more requests before it runs a pass.
    ///   - sleep: how the engine waits out the debounce and `passNowIfAllowed`'s timeout; tests inject one.
    ///   - firebaseUID: the Firebase UID signed in now; tests inject one, so none reads the simulator's real session.
    init(library: SavedListLibrary, now: @escaping () -> Date = Date.init, debounce: Duration = .seconds(1),
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         firebaseUID: @escaping @MainActor () -> String? = { FirebaseAuthProvider().currentUserID }) {
        self.library = library
        self.now = now
        self.debounce = debounce
        self.sleep = sleep
        self.firebaseUID = firebaseUID
    }

    /// The key (`SavedListAccountKey`) of `profile` signed in as the device's Firebase account now: the account the Pro sync
    /// step passes to `sync`, and the one the views and an account deletion read bases by. Nil when `profile` is not a
    /// YourPods server profile, or no Firebase user is signed in, which is when a Pro request has no token either.
    func accountKey(for profile: ServerProfile?) -> String? {
        SavedListAccountKey.current(profile: profile, firebaseUID: firebaseUID())
    }

    // MARK: - Running

    /// One pass for one account. `isCurrent` is re-checked after every await; false → stop, apply nothing more.
    /// A pass already running is waited for first. Runs in the caller's task, so the caller's cancellation reaches it.
    /// A library a launch could not read (before first unlock) is read again first; the pass skips, logged, only
    /// while it still cannot be read.
    func sync(using client: any SavedListSyncCapable, account: String,
              isCurrent: @escaping @MainActor () -> Bool) async {
        if !library.isLoaded {
            Self.log.notice("Saved lists: the library is not loaded; reading it again before the pass")
            await library.load()
        }
        await exclusively {
            await Pass(engine: self, client: client, account: account, isCurrent: isCurrent).run()
        }
    }

    /// Debounced pass behind the gate, for local edits and Ultra changes. Requests inside the
    /// debounce make one pass; requests while a pass runs make one more pass at its end. Does nothing without a gate.
    func requestPass() {
        guard gate != nil else {
            Self.log.debug("Saved lists: pass not requested: no gate")
            return
        }
        guard !isRunning else {
            Self.log.debug("Saved lists: pass requested during a pass; one more runs at its end")
            rerunRequested = true
            return
        }
        debounced?.cancel()
        debounced = start { engine in
            do {
                try await engine.sleep(engine.debounce)
            } catch {
                return   // a newer request replaced this one
            }
            guard !Task.isCancelled else { return }
            engine.debounced = nil
            await engine.runGatedPass()
        }
    }

    /// Best-effort pass awaited by the queue runner before it queues clip items the server may not hold.
    /// Returns after at most `timeout`; a pass still running then goes on. Does nothing while the gate is shut.
    func passNowIfAllowed(timeout: Duration) async {
        guard let gate, gate() != nil else {
            Self.log.debug("Saved lists: no pass now: the gate is shut")
            return
        }
        debounced?.cancel()   // this pass covers a request still waiting out its debounce
        debounced = nil
        let pass = start { await $0.runGatedPass() }
        let (ended, end) = AsyncStream<Void>.makeStream()
        Task {
            await pass.value
            end.finish()
        }
        let timer = Task { [sleep] in
            try? await sleep(timeout)
            end.finish()
        }
        await withTaskCancellationHandler {
            for await _ in ended {}
        } onCancel: {
            pass.cancel()
            end.finish()
        }
        timer.cancel()
    }

    /// Returns once no pass is running, waiting its turn, or scheduled. For tests.
    func waitUntilIdle() async {
        while true {
            if let task = started.values.first {
                await task.value
            } else if isRunning {
                await withCheckedContinuation { passEndWaiters.append($0) }
            } else {
                return
            }
        }
    }

    /// A pass with what the gate gives when the pass's turn comes; nothing when it is shut by then.
    private func runGatedPass() async {
        await exclusively {
            guard let binding = gate?() else {
                Self.log.debug("Saved lists: gated pass skipped: the gate is shut")
                return
            }
            await Pass(engine: self, client: binding.client, account: binding.account,
                       isCurrent: binding.isCurrent).run()
        }
    }

    /// Runs `body` as the only pass, after the one running ends.
    private func exclusively(_ body: () async -> Void) async {
        while isRunning {
            await withCheckedContinuation { passEndWaiters.append($0) }
        }
        isRunning = true
        defer { endPass() }
        await body()
    }

    private func endPass() {
        isRunning = false
        let waiters = passEndWaiters
        passEndWaiters = []
        waiters.forEach { $0.resume() }
        if rerunRequested {
            rerunRequested = false
            start { await $0.runGatedPass() }
        }
    }

    /// Starts a task the engine owns, so `waitUntilIdle()` can wait for it.
    @discardableResult
    private func start(_ body: @escaping @MainActor (SavedListSyncEngine) async -> Void) -> Task<Void, Never> {
        lastSerial += 1
        let serial = lastSerial
        let task = Task { [weak self] in
            guard let self else { return }
            await body(self)
            self.started[serial] = nil
        }
        started[serial] = task
        return task
    }

    // MARK: - App wiring and the re-read signals

    /// Hangs the engine on the player manager, where the Pro sync step and the views find it, and wires the two hooks
    /// that ask for a pass: the listener's own edits, and Up Next's `clip_not_found` drops. `YourPodsApp` calls it once
    /// at launch. Without a gate a requested pass does nothing, and the next sync carries the change.
    func attach(to player: PlayerManager) {
        player.savedListEngine = self
        library.onLocalWrite = { [weak self] in self?.requestPass() }
        player.onClipRowsDropped = { [weak self] drops in self?.clipRowsDropped(drops) }
    }

    /// An `/auth/session` answer (`isUltra` for `account`). When the account, compared case-insensitively, or its
    /// flag differs from the last answer seen, every list holding a moment or a topic is read again at the next pass,
    /// since `locked` moves without its `version`; then a pass is requested. A repeated answer does nothing. The
    /// first answer after launch is a change, so a launch reads those lists once. An answer seen while the library is
    /// unloaded marks nothing (no list is held yet), so it is not recorded, and the same answer once the lists are read is
    /// still a change.
    func ultraAdvisoryChanged(isUltra: Bool, account: String?) {
        let answer = UltraAnswer(account: account?.lowercased(), isUltra: isUltra)
        guard answer != lastUltraAnswer else {
            Self.log.debug("Saved lists: the Ultra answer did not change; no list is read again")
            return
        }
        if library.isLoaded {
            lastUltraAnswer = answer
        } else {
            Self.log.notice("Saved lists: an Ultra answer while the lists are unread is not recorded; the next one marks them")
        }
        library.markClipListsForReread()
        requestPass()
    }

    /// Up Next's push dropped these clip rows `clip_not_found`. Every list holding one of them is read again at
    /// the next pass; then a pass is requested.
    func clipRowsDropped(_ drops: [(episodeUrl: String, clipId: String)]) {
        let rowKeys = Set(drops.map { SavedListRules.rowKey(episodeUrl: $0.episodeUrl, clipId: $0.clipId) })
        library.markListsForReread(holding: rowKeys)
        requestPass()
    }

    // MARK: - Times

    /// A pulled list's `namedAt`: the server's RFC 3339 `updatedAt`, with or without fractional seconds. Nil
    /// when it does not parse; the caller then uses now.
    static func namedAt(fromServerTime raw: String) -> Date? {
        EpisodeAction.isoWithTZFractional.date(from: raw) ?? EpisodeAction.isoWithTZ.date(from: raw)
    }

    /// `clientUpdatedAt` for a create or a rename.
    fileprivate static func stamp(_ date: Date) -> String {
        EpisodeAction.isoWithTZFractional.string(from: date)
    }
}

// MARK: - One pass

/// A pass for one account. `Stopped` unwinds it once the account is no longer current, the task is cancelled, or a request
/// failed systemically.
@MainActor private final class Pass {
    private struct Stopped: Error {
        /// A request failed systemically, rather than the account changing or the task being cancelled.
        var systemic = false
    }

    /// What a list's handling asks of the pass.
    private enum ListOutcome {
        case done
        /// A version came back off the expected one: read the list once more in this pass.
        case reread
    }

    /// What one write asks of the list's push.
    private enum WriteOutcome {
        case next
        case stopAdds
        case stop(ListOutcome)
    }

    /// A list's base before any write, for working out a create's items.
    private static let noBase = SavedListBase(version: 0, name: "", itemIds: [], appliedAt: .distantPast)
    /// The most writes one list's push sends in a pass: every remove, every add, a rename and an order.
    private static let maxWritesPerList = 2 * SavedListRules.maxItems + 2

    private let engine: SavedListSyncEngine
    private let client: any SavedListSyncCapable
    private let account: String
    private let isCurrent: @MainActor () -> Bool
    private var indexStartedAt = Date.distantPast
    /// Set by the first `409 list_limit`: no more lists are uploaded in this pass.
    private var createsStopped = false

    private var library: SavedListLibrary { engine.library }
    private var log: Logger { SavedListSyncEngine.log }

    init(engine: SavedListSyncEngine, client: any SavedListSyncCapable, account: String,
         isCurrent: @escaping @MainActor () -> Bool) {
        self.engine = engine
        self.client = client
        self.account = account
        self.isCurrent = isCurrent
    }

    /// Runs the pass to its end, or until the account is no longer current, the task is cancelled, or a request fails
    /// systemically.
    func run() async {
        do throws(Stopped) {
            try await walk()
        } catch {
            if error.systemic {
                log.notice("Saved lists: pass ended by a systemic failure (a 429, a 5xx, a locked or refused session); every edit stays pending")
            } else {
                log.notice("Saved lists: pass stopped: the account changed or the task was cancelled")
            }
        }
    }

    /// The pass in order: the index, its tombstones, every record the device holds (with one more
    /// round for the lists a version skip marked), then the lists the device lacks.
    private func walk() async throws(Stopped) {
        guard library.isLoaded else {
            log.notice("Saved lists: pass skipped: the library is not loaded")
            return
        }
        try checkCurrent()
        indexStartedAt = engine.now()
        let index: ServerListIndex
        switch try await call({ () async throws(SavedListWireError) in
            try await client.fetchLists()
        }) {
        case .success(let answer):
            index = answer
        case .failure(let error):
            log.notice("Saved lists: index read failed (\(Self.word(error), privacy: .public)); every edit stays pending")
            return
        }

        // A tombstone is a 410 by other means. A local tombstone only stops owing this account its
        // DELETE: another account may still be owed one.
        let tombstoned = Set(index.deleted.map { $0.id.lowercased() })
        for record in library.allRecords() where tombstoned.contains(record.id) {
            log.notice("Saved lists: \(record.id, privacy: .public) is tombstoned on the server")
            if record.deletedLocally {
                library.dropBase(for: account, of: record.id)
            } else {
                library.purge(record.id)
            }
        }

        let heldAtIndex = Set(library.allRecords().map(\.id))
        let listed = Dictionary(index.lists.map { ($0.id.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        var rereads: [String] = []
        for id in library.allRecords().map(\.id) {
            if try await sync(id, listed: listed) == .reread { rereads.append(id) }
        }
        for id in rereads {
            _ = try await sync(id, listed: listed)
        }

        for summary in index.lists where !heldAtIndex.contains(summary.id.lowercased()) {
            try await pull(summary.id.lowercased())
        }
    }

    // MARK: Each list

    /// One record the device holds, re-taken live: its `DELETE`, its read and push, its upload, or its purge.
    private func sync(_ id: String, listed: [String: ServerListSummary]) async throws(Stopped) -> ListOutcome {
        guard let record = library.allRecords().first(where: { $0.id == id }) else {
            log.debug("Saved lists: \(id, privacy: .public) skipped: no longer held")
            return .done
        }
        if let refused = engine.refusedAsInvalid[id] {
            guard refused != record else {
                log.debug("Saved lists: \(id, privacy: .public) skipped: refused as invalid, unchanged since")
                return .done
            }
            engine.refusedAsInvalid[id] = nil
        }
        if record.deletedLocally {
            try await sendDelete(record)
            return .done
        }
        let base = record.bases[account]
        if let summary = listed[id] {
            return try await reconcile(id, read: base?.version != summary.version || record.needsReread)
        }
        guard let base else { return try await create(record) }
        guard base.appliedAt >= indexStartedAt else {
            log.notice("Saved lists: \(id, privacy: .public) was deleted elsewhere: synced before, now unlisted")
            library.purge(id)
            return .done
        }
        // Synced during this pass, after the index was read: this index says nothing about it.
        return try await reconcile(id, read: record.needsReread)
    }

    /// A local tombstone's `DELETE`, owed to this account when it holds a base or a create marker for it. A
    /// `204` or `.gone` drops both, which purges a tombstone left with neither; anything else leaves it for the next
    /// pass.
    private func sendDelete(_ record: SavedList) async throws(Stopped) {
        guard record.bases[account] != nil || record.createSentTo?.contains(account) == true else {
            log.debug("Saved lists: tombstone \(record.id, privacy: .public) skipped: never synced with this account")
            return
        }
        switch try await call({ () async throws(SavedListWireError) in
            try await client.deleteList(id: record.id)
        }) {
        case .success, .failure(.gone):
            library.dropBase(for: account, of: record.id)
        case .failure(let error):
            log.notice("Saved lists: DELETE \(record.id, privacy: .public) kept for the next pass (\(Self.word(error), privacy: .public))")
        }
    }

    /// Reads and merges the list when `read`, then pushes its diff.
    private func reconcile(_ id: String, read: Bool) async throws(Stopped) -> ListOutcome {
        if read {
            let beforeRead = library.allRecords().first { $0.id == id }
            switch try await call({ () async throws(SavedListWireError) in
                try await client.fetchList(id: id)
            }) {
            case .success(let server):
                guard let live = library.list(id) else {
                    // Deleted during the read. This account holds the list, so its DELETE is owed.
                    if library.allRecords().first(where: { $0.id == id })?.bases[account] == nil {
                        oweDelete(id, shell: beforeRead, base: serverBase(server))
                    }
                    log.debug("Saved lists: \(id, privacy: .public) deleted during its read; its DELETE to this account goes next pass")
                    return .done
                }
                applyMerge(server, into: live)
            case .failure(let error):
                return failed(error, id: id, request: "read")
            }
        }
        return try await push(id)
    }

    /// Pushes the diff against this account's base one write at a time, recomputed from the live record before each
    /// write, so an edit made during the pass goes out in it: the rename, the removes, the adds, then the order.
    private func push(_ id: String) async throws(Stopped) -> ListOutcome {
        var addsStopped = false
        for _ in 0..<Self.maxWritesPerList {
            guard let live = library.list(id), let base = live.bases[account] else {
                log.debug("Saved lists: \(id, privacy: .public) push stopped: no live list with this account's base")
                return .done
            }
            let diff = SavedListMerge.diff(local: live, base: base)
            let outcome: WriteOutcome
            if let name = diff.rename {
                outcome = try await rename(id, to: name, stampedAt: live.namedAt, base: base)
            } else if let itemId = diff.removes.first {
                outcome = try await remove(itemId, from: id, base: base)
            } else if !addsStopped, let item = diff.adds.first {
                outcome = try await add(item, to: id, base: base)
            } else if let order = Self.orderToSend(diff.order, base: base) {
                outcome = try await reorder(id, to: order, base: base)
            } else {
                return .done
            }
            switch outcome {
            case .next: continue
            case .stopAdds: addsStopped = true
            case .stop(let listOutcome): return listOutcome
            }
        }
        log.error("Saved lists: \(id, privacy: .public) stopped at its bound of \(Self.maxWritesPerList, privacy: .public) writes")
        return .done
    }

    // MARK: Writes

    private func rename(_ id: String, to name: String, stampedAt: Date,
                        base: SavedListBase) async throws(Stopped) -> WriteOutcome {
        let stamp = SavedListSyncEngine.stamp(stampedAt)
        switch try await call({ () async throws(SavedListWireError) in
            try await client.putList(id: id, name: name, clientUpdatedAt: stamp, items: nil)
        }) {
        case .failure(let error):
            return .stop(failed(error, id: id, request: "rename"))
        case .success(let answer):
            let expected = base.version + (answer.name == base.name ? 0 : 1)
            // The answer's name is the server's last-writer-wins verdict; a name the listener chose since stays.
            return settle(id, version: answer.version, expected: expected...expected) { live, base in
                base.name = answer.name
                if live.name == name { live.name = answer.name }
            }
        }
    }

    private func remove(_ itemId: String, from id: String, base: SavedListBase) async throws(Stopped) -> WriteOutcome {
        switch try await call({ () async throws(SavedListWireError) in
            try await client.removeListItem(listId: id, itemId: itemId)
        }) {
        case .failure(let error):
            return .stop(failed(error, id: id, request: "remove"))
        case .success(let version):
            // `v`: the item was already gone; `v + 1`: this removed it.
            return settle(id, version: version, expected: base.version...base.version + 1) { _, base in
                base.itemIds.removeAll { $0 == itemId }
            }
        }
    }

    private func add(_ item: SavedListItem, to id: String, base: SavedListBase) async throws(Stopped) -> WriteOutcome {
        switch try await call({ () async throws(SavedListWireError) in
            try await client.addListItem(listId: id, item: Self.input(item))
        }) {
        case .failure(.clipNotFound):
            // Not on the server, and never sent again unchanged (a local-only row).
            if var live = library.list(id), let index = live.items.firstIndex(where: { $0.id == item.id }) {
                live.items[index].refused = true
                library.apply(live)
            }
            return .next
        case .failure(.listFull):
            log.notice("Saved lists: \(id, privacy: .public) is full on the server; no more adds this pass")
            return .stopAdds
        case .failure(let error):
            return .stop(failed(error, id: id, request: "add"))
        case .success(let answer):
            let stored = answer.item
            let expected = base.version + (answer.existed ? 0 : 1)
            return settle(id, version: answer.version, expected: expected...expected) { live, base in
                // `existed`: the stored item replaces the device's, unless the list already holds it.
                if answer.existed, let index = live.items.firstIndex(where: { $0.id == item.id }) {
                    if stored.id != item.id && live.items.contains(where: { $0.id == stored.id }) {
                        live.items.remove(at: index)
                    } else {
                        live.items[index] = stored
                    }
                }
                if !base.itemIds.contains(stored.id) { base.itemIds.append(stored.id) }
            }
        }
    }

    private func reorder(_ id: String, to order: [String], base: SavedListBase) async throws(Stopped) -> WriteOutcome {
        switch try await call({ () async throws(SavedListWireError) in
            try await client.orderList(listId: id, itemIds: order, baseVersion: base.version)
        }) {
        case .failure(.versionConflict(let server)):
            // Take the server's order, and push nothing more for this list in this pass.
            log.notice("Saved lists: \(id, privacy: .public) order conflict; the server's order is taken")
            if let live = library.list(id) {
                applyMerge(server, into: live, preferServerOrder: true)
            }
            return .stop(.done)
        case .failure(let error):
            return .stop(failed(error, id: id, request: "order"))
        case .success(let version):
            let expected = base.version + 1
            return settle(id, version: version, expected: expected...expected) { _, base in
                base.itemIds = order
            }
        }
    }

    /// Applies a write's answer to the live record: `change` records what the answer says about the server in the
    /// base, and about the device's rows in the record. A version in `expected` becomes the base's. One off it is not
    /// adopted: the list is marked for re-read and nothing more is pushed for it.
    private func settle(_ id: String, version: Int, expected: ClosedRange<Int>,
                        _ change: (inout SavedList, inout SavedListBase) -> Void) -> WriteOutcome {
        guard var live = library.list(id), var base = live.bases[account] else {
            log.debug("Saved lists: \(id, privacy: .public) answer not applied: no live list with this account's base")
            return .stop(.done)
        }
        change(&live, &base)
        let inStep = expected.contains(version)
        if inStep {
            base.version = version
        } else {
            log.notice("Saved lists: \(id, privacy: .public) answered version \(version, privacy: .public), off the expected one; reading it again")
            live.needsReread = true
        }
        live.bases[account] = base
        library.apply(live)
        return inStep ? .next : .stop(.reread)
    }

    // MARK: The create

    /// Uploads a list this account doesn't hold: `PUT` with the items that fit one body, then the
    /// rest as adds through the push.
    private func create(_ record: SavedList) async throws(Stopped) -> ListOutcome {
        guard !createsStopped else {
            markUploadBlocked(record.id)
            return .done
        }
        // Marked, and queued for disk, before the request goes out, since its answer may never be applied.
        if record.createSentTo?.contains(account) != true {
            var marked = record
            marked.createSentTo = (record.createSentTo ?? []).union([account])
            library.apply(marked)
        }
        let stamp = SavedListSyncEngine.stamp(record.namedAt)
        // The rows the server may take: not refused, of a kind this build knows (the diff's own rule).
        let creatable = SavedListMerge.diff(local: record, base: Self.noBase).adds.map(Self.input)
        let sent = Self.fittingOneCreate(creatable, name: record.name, stamp: stamp)
        switch try await call({ () async throws(SavedListWireError) in
            try await client.putList(id: record.id, name: record.name, clientUpdatedAt: stamp, items: sent)
        }) {
        case .failure(.listLimit):
            log.notice("Saved lists: the account holds its 100 lists; \(record.id, privacy: .public) stays local")
            createsStopped = true
            library.dropBase(for: account, of: record.id)   // definitely not created, so no marker
            markUploadBlocked(record.id)
            return .done
        case .failure(let error):
            if case .invalid(let word, _, _) = error, !word.isEmpty {
                library.dropBase(for: account, of: record.id)   // definitely not created; before `failed` parks it
            }
            return failed(error, id: record.id, request: "create")
        case .success(let answer):
            guard var live = library.list(record.id) else {
                oweDelete(record.id, shell: record, base: SavedListBase(version: answer.version, name: answer.name,
                                                                        itemIds: [], appliedAt: engine.now()))
                return .done
            }
            live.uploadBlocked = false
            guard answer.created else {
                // A 200 to a create means it already existed (a lost 201); read it and reconcile (union merge).
                // The marker stays until the read's base is applied.
                library.apply(live)
                return try await reconcile(record.id, read: true)
            }
            let refused = Set(answer.refused)
            let merged = Dictionary(answer.merged.map { ($0.id, $0.into) }, uniquingKeysWith: { first, _ in first })
            for (dropped, into) in merged {
                guard let index = live.items.firstIndex(where: { $0.id == dropped }) else { continue }
                if live.items.contains(where: { $0.id == into }) {
                    live.items.remove(at: index)
                } else {
                    live.items[index].id = into
                }
            }
            for index in live.items.indices where refused.contains(live.items[index].id) {
                live.items[index].refused = true
            }
            let stored = sent.map(\.id).filter { !refused.contains($0) && merged[$0] == nil }
            live.bases[account] = SavedListBase(version: answer.version, name: answer.name, itemIds: stored,
                                                appliedAt: engine.now())
            clearCreateMark(&live)
            library.apply(live)
            return try await push(record.id)
        }
    }

    /// The listener deleted the list while a create or read of it was out, and this account's server holds it.
    /// A tombstone with this account's base makes the next pass send its `DELETE`; without one, the next index
    /// would pull it back. `shell` stands in when the library has already forgotten the record.
    private func oweDelete(_ id: String, shell: SavedList?, base: SavedListBase) {
        guard var tombstone = library.allRecords().first(where: { $0.id == id }) ?? shell else { return }
        tombstone.deletedLocally = true
        tombstone.bases[account] = base
        clearCreateMark(&tombstone)
        library.apply(tombstone)
    }

    /// Merges the server's copy into the live record and applies it. The base it sets clears this account's create
    /// marker.
    private func applyMerge(_ server: ServerList, into live: SavedList, preferServerOrder: Bool = false) {
        var merged = SavedListMerge.merge(local: live, base: live.bases[account], server: server, account: account,
                                          preferServerOrder: preferServerOrder, now: engine.now())
        clearCreateMark(&merged)
        library.apply(merged)
    }

    /// A base applied for this account means its create answer was heard, so the marker goes.
    private func clearCreateMark(_ list: inout SavedList) {
        list.createSentTo?.remove(account)
        if list.createSentTo?.isEmpty == true { list.createSentTo = nil }
    }

    /// This account's base as the server's copy gives it, applied now.
    private func serverBase(_ server: ServerList) -> SavedListBase {
        SavedListBase(version: server.version, name: server.name, itemIds: server.items.map(\.id),
                      appliedAt: engine.now())
    }

    private func markUploadBlocked(_ id: String) {
        guard var live = library.list(id), !live.uploadBlocked else { return }
        live.uploadBlocked = true
        library.apply(live)
    }

    // MARK: Pulls

    /// Applies a list the index names and the device doesn't hold, as a new record with this account's base.
    private func pull(_ id: String) async throws(Stopped) {
        switch try await call({ () async throws(SavedListWireError) in
            try await client.fetchList(id: id)
        }) {
        case .failure(let error):
            log.notice("Saved lists: pull of \(id, privacy: .public) failed (\(Self.word(error), privacy: .public))")
        case .success(let server):
            guard !library.allRecords().contains(where: { $0.id == id }) else {
                log.debug("Saved lists: pull of \(id, privacy: .public) not applied: the device holds it now")
                return
            }
            let base = serverBase(server)
            let appliedAt = base.appliedAt
            library.apply(SavedList(id: id, name: server.name,
                                    namedAt: SavedListSyncEngine.namedAt(fromServerTime: server.updatedAt) ?? appliedAt,
                                    createdAt: appliedAt, items: server.items, bases: [account: base],
                                    deletedLocally: false, needsReread: false, uploadBlocked: false))
        }
    }

    // MARK: Requests

    /// Sends one request, then runs the check every await needs, on success and failure alike (a cancelled request
    /// surfaces as `.failed`): throws `Stopped` once the account is no longer current or the task is cancelled.
    ///
    /// A `.systemic` failure (a 429, a 5xx, a locked or refused session) would meet every further request of the pass,
    /// and a 429's bucket is the whole household's, so it ends the pass here, on every route, with every edit pending. No
    /// caller sees it.
    private func call<Answer>(_ request: () async throws(SavedListWireError) -> Answer)
        async throws(Stopped) -> Result<Answer, SavedListWireError> {
        let result: Result<Answer, SavedListWireError>
        do throws(SavedListWireError) {
            result = .success(try await request())
        } catch {
            result = .failure(error)
        }
        try checkCurrent()
        if case .failure(.systemic) = result { throw Stopped(systemic: true) }
        return result
    }

    private func checkCurrent() throws(Stopped) {
        guard isCurrent(), !Task.isCancelled else { throw Stopped() }
    }

    /// A failed read or write of a live list. `.gone` drops the list and its edits. A definite `400`
    /// skips the list until it changes locally; an unreadable one (no word, maybe a proxy's) is like `.failed`: the
    /// edits stay for the next pass, and the pass goes on to the next list. A `.systemic` failure never reaches here:
    /// `call` has already ended the pass.
    private func failed(_ error: SavedListWireError, id: String, request: String) -> ListOutcome {
        switch error {
        case .gone:
            log.notice("Saved lists: \(id, privacy: .public) is gone on the server (\(request, privacy: .public)); dropped")
            library.purge(id)
        case .invalid(let word, _, _) where !word.isEmpty:
            log.error("Saved lists: \(request, privacy: .public) of \(id, privacy: .public) refused: \(word, privacy: .public); skipped until it changes")
            engine.refusedAsInvalid[id] = library.allRecords().first { $0.id == id }
        default:
            log.notice("Saved lists: \(request, privacy: .public) of \(id, privacy: .public) failed (\(Self.word(error), privacy: .public)); kept for the next pass")
        }
        return .done
    }

    // MARK: Pure helpers

    /// The order to send: the diff's order of the ids the server holds now. Nil when that is the base's order,
    /// as when only adds that could not be made (a full list) are out of place.
    private static func orderToSend(_ order: [String]?, base: SavedListBase) -> [String]? {
        guard let order else { return nil }
        let held = Set(base.itemIds)
        let named = order.filter(held.contains)
        return named == base.itemIds ? nil : named
    }

    /// The longest front part of `items` whose create body stays under `SavedListRules.maxBodyBytes`, encoded as the
    /// client encodes it. The rest go as adds.
    private static func fittingOneCreate(_ items: [ServerListItemInput], name: String,
                                         stamp: String) -> [ServerListItemInput] {
        let encoder = YourPodsProClient.camelCaseEncoder()
        guard var size = try? encoder.encode(CreateBody(name: name, clientUpdatedAt: stamp, items: [])).count else {
            return []
        }
        var taken = 0
        for item in items {
            let comma = taken == 0 ? 0 : 1
            guard let element = try? encoder.encode(item).count,
                  size + element + comma < SavedListRules.maxBodyBytes else { break }
            size += element + comma
            taken += 1
        }
        return Array(items.prefix(taken))
    }

    /// The `PUT` body's shape, to measure it.
    private struct CreateBody: Encodable {
        let name: String
        let clientUpdatedAt: String
        let items: [ServerListItemInput]
    }

    private static func input(_ item: SavedListItem) -> ServerListItemInput {
        ServerListItemInput(id: item.id, podcastUrl: item.podcastUrl, episodeUrl: item.episodeUrl,
                            episodeGuid: item.episodeGuid, title: item.title, podcastTitle: item.podcastTitle,
                            artUrl: item.artUrl, clip: item.clip.map { ServerListItemInput.ClipRef(id: $0.id) })
    }

    /// The error as one word for a log line: never a list's name, items or URLs.
    private static func word(_ error: SavedListWireError) -> String {
        switch error {
        case .gone: "gone"
        case .clipNotFound: "clip not found"
        case .listFull: "list full"
        case .listLimit: "list limit"
        case .versionConflict: "version conflict"
        case .invalid(let word, _, _): word.isEmpty ? "invalid" : word
        case .failed: "failed"
        case .systemic: "systemic"
        }
    }
}

import Foundation
import OSLog

/// The translation records this device holds, and the rules that bind them to a YourPods Pro profile.
///
/// A record made with a Pro profile active, and Pro sync writable, is bound to that profile and waits to go up. One made
/// without is local: it shows under every profile and never goes up until its episode is opened under Pro. Every store error is
/// logged here and never thrown, because a translation that cannot be saved must not stop the sheet that made it.
@MainActor final class TranslationLibrary {
    private let logger = Logger(subsystem: "com.yourpods", category: "translation")

    private let store: TranslationRecordStore
    private let activeBinding: () -> String?
    private let proWritesBlocked: () -> Bool
    private let now: () -> Date

#if DEBUG
    /// Test seam: runs between a settlement method's read of the store and the write that depends on it, so a test can land a
    /// newer record exactly there. Never set in the app.
    var readWriteGapHook: (() async -> Void)?
#endif

    /// `activeBinding` is the active Pro profile's id, or nil without one. `proWritesBlocked` is true while the account cannot
    /// write Pro sync (the free Sync tier shares `.yourpodsPro`).
    init(store: TranslationRecordStore, activeBinding: @escaping () -> String?,
         proWritesBlocked: @escaping () -> Bool = { false }, now: @escaping () -> Date = Date.init) {
        self.store = store
        self.activeBinding = activeBinding
        self.proWritesBlocked = proWritesBlocked
        self.now = now
    }

    /// The app's wiring: the active profile's id when it is a YourPods profile, and the settings' Pro-write gate. Both
    /// read `settings` weakly: a gone manager reads as no profile and not blocked.
    convenience init(store: TranslationRecordStore, settings: SettingsManager) {
        self.init(
            store: store,
            activeBinding: { [weak settings] in
                guard let profile = settings?.activeProfile, profile.profileType == .yourpodsPro else { return nil }
                return profile.id
            },
            proWritesBlocked: { [weak settings] in settings?.proSyncWritesBlocked ?? false })
    }

    // MARK: - Reading

    /// The record to show for this episode, kind and language: the newest one that is not a tombstone, among the active
    /// profile's rows and the local ones, under the episode's GUID key and its enclosure key. A tie keeps the first found: the
    /// active profile's, then the GUID's. While Pro writes are blocked, a translation made again sits local beside the profile's
    /// older bound copy, and the newer must show.
    func record(for ref: TranslationEpisodeRef, kind: TranslationKind, lang: String) async -> StoredTranslation? {
        let bindings: [String?] = activeBinding().map { [$0, nil] } ?? [nil]
        var best: StoredTranslation?
        for binding in bindings {
            for episodeKey in ref.storageKeys {
                let key = TranslationStoreKey(binding: binding, feedKey: ref.feedKey, episodeKey: episodeKey, kind: kind, lang: lang)
                guard let stored = await store.get(key), stored.record.deleted != true else { continue }
                if let current = best, !isNewer(stored.record.updatedAt, than: current.record.updatedAt) { continue }
                best = stored
            }
        }
        return best
    }

    /// That profile's records waiting to go up, oldest edit first.
    func pending(binding: String) async -> [StoredTranslation] {
        let waiting = await store.all().filter { $0.binding == binding && $0.dirty }
        return waiting
            .map { (date: stampDate($0.record.updatedAt), key: $0.key?.raw ?? "", stored: $0) }
            .sorted { ($0.date, $0.key) < ($1.date, $1.key) }
            .map(\.stored)
    }

    /// After an Ultra history purge at `purgedAt`: removes Ultra's text from the records bound to
    /// no profile, which no server will purge, when they were stamped at or before the purge or carry no stamp (the server's `stale`
    /// rule); one made after it is new activity and stays. A translation loses its Ultra part and keeps the rest (its title, description and chapters); one left
    /// with nothing goes. A transcript translated from Ultra's transcript (`origin: ultra`) goes. Records bound to a Pro profile are
    /// left to the server's tombstones and the pull that brings them. Returns the number of records changed or removed.
    @discardableResult
    func dropUnboundUltraText(stampedAtOrBefore purgedAt: Date) async -> Int {
        var changed = 0
        for stored in await store.all() where stored.binding == nil && stored.record.deleted != true {
            guard let key = stored.key else { continue }
            if let stamp = TranslationClock.date(stored.record.updatedAt), stamp > purgedAt { continue }
            let record = stored.record
            if record.kind == .transcript {
                guard record.origin == "ultra" else { continue }
                if await discard(key, from: stored) { changed += 1 }
                continue
            }
            guard var text = record.text, text.ultra != nil else { continue }
            text.ultra = nil
            if text.title == nil, text.descriptionHtml == nil, text.chapters == nil {
                if await discard(key, from: stored) { changed += 1 }
            } else {
                var kept = record
                kept.text = text
                kept.source?.ultraGeneration = nil
                if await settle(StoredTranslation(record: kept, binding: nil, dirty: false), from: stored) { changed += 1 }
            }
        }
        logger.notice("Translations: purge removed Ultra text from \(changed, privacy: .public) records on this device only")
        return changed
    }

    // MARK: - Writing

    /// Stores a record the listener just made. It is bound to the active Pro profile and waits to go up, unless there is none or
    /// Pro writes are blocked: then it is local and sends nothing. The caller stamps `updatedAt`.
    func save(_ record: TranslationRecord) async {
        let active = activeBinding()
        let binding = proWritesBlocked() ? nil : active
        if active != nil, binding == nil {
            logger.info("Translations: kept local because Pro writes are blocked; it joins the profile when its episode is opened under Pro")
        }
        await put(StoredTranslation(record: record, binding: binding, dirty: binding != nil))
    }

    /// Moves this episode's local records to the active Pro profile, marked to go up (opened under Pro). A bound
    /// copy already at the destination that is not older wins, and the local file goes with it. The local file stays only when
    /// it was saved again after this read it (the removal is compare-and-set), or when the store could not remove it.
    func adoptUnbound(for ref: TranslationEpisodeRef) async {
        guard let binding = activeBinding() else {
            logger.debug("Translations: nothing to adopt; no Pro profile")
            return
        }
        guard !proWritesBlocked() else {
            logger.debug("Translations: nothing adopted; Pro writes are blocked")
            return
        }
        let local = await store.all().filter { $0.binding == nil && TranslationEpisodeRef.matches($0.record, ref) }
        for stored in local {
            await rekey(stored, binding: binding, dirty: true)
        }
    }

    /// Removes a translation. Unbound rows are deleted. With a Pro profile active, every row it holds for this
    /// episode, kind and language becomes a tombstone by that row's own identity, and each identity of the episode it holds no
    /// row for gets one too (tombstone every row): another device may have written it, and this one may not have
    /// pulled it yet. While Pro writes are blocked a Remove holding no row bound to the profile is local only, as in Vault;
    /// one that holds a bound row still tombstones, because the server may hold that row, and the tombstones wait for Pro.
    func remove(_ ref: TranslationEpisodeRef, kind: TranslationKind, lang: String) async {
        let stamp = TranslationClock.stamp(now())
        let active = activeBinding()
        let held = await store.all().filter {
            $0.record.kind == kind && $0.record.lang == lang && TranslationEpisodeRef.matches($0.record, ref)
                && ($0.binding == nil || $0.binding == active)
        }
        for stored in held where stored.binding == nil {
            if let key = stored.key { await removeFile(key) }
        }
        guard let binding = active else {
            logger.debug("Translations: removed locally; no Pro profile, nothing goes up")
            return
        }
        guard !proWritesBlocked() || held.contains(where: { $0.binding == binding }) else {
            logger.debug("Translations: removed locally; Pro writes are blocked and no row is bound to this profile")
            return
        }
        var tombstoned = Set<String>()
        for stored in held where stored.binding == binding {
            if stored.record.deleted == true, let key = stored.key { tombstoned.insert(key.raw); continue }  // already going up
            await put(StoredTranslation(record: .tombstone(of: stored.record, updatedAt: stamp), binding: binding, dirty: true))
            if let key = stored.key { tombstoned.insert(key.raw) }
        }
        var identities: [String?] = [nil]                       // the enclosure-keyed identity
        if let guid = ref.guid { identities.insert(guid, at: 0) } // the guid-keyed one first
        for guid in identities {
            let identity = TranslationRecord(feedUrl: ref.feedUrl, guid: guid, enclosureUrl: ref.enclosureUrl, kind: kind, lang: lang)
            guard let key = TranslationStoreKey(binding: binding, record: identity), !tombstoned.contains(key.raw) else { continue }
            await put(StoredTranslation(record: .tombstone(of: identity, updatedAt: stamp), binding: binding, dirty: true))
        }
    }

    // MARK: - Sync

    /// Settles a push. `dropped` is keyed by the item's index in `pushed` (the reply's `errors[].index`). An item still at the
    /// stamp that went up is clean, and a dropped one remembers its code (never re-sent unchanged). A
    /// tombstone, taken or dropped, is forgotten. An item edited while the request was in flight stays dirty.
    func markPushed(_ pushed: [StoredTranslation], dropped: [Int: String]) async {
        for (index, item) in pushed.enumerated() {
            guard let key = item.key else {
                logger.error("Translations: a pushed record names no feed key or episode — not settled")
                continue
            }
            guard let read = await store.get(key) else {
                logger.debug("Translations: a pushed record is gone since the push; nothing to settle")
                continue
            }
            await readWriteGap()
            guard read.record.updatedAt == item.record.updatedAt else {
                logger.debug("Translations: a record was edited while its push was in flight; it stays dirty")
                continue
            }
            if read.record.deleted == true {
                await discard(key, from: read)
            } else {
                var settled = read
                settled.dirty = false
                settled.dropCode = dropped[index]
                await settle(settled, from: read)
                if let code = dropped[index] {
                    logger.info("Translations: the server dropped a record (\(code, privacy: .public)); it is not re-sent until it changes")
                }
            }
        }
    }

    /// Applies pulled records and tombstones under `binding`: only when not older than this device's
    /// copy, dirty or clean, live or tombstone; a tie applies; a pulled record without `updatedAt` applies. A transcript is
    /// kept without its cues. `isCurrent` says whether `binding` is still the profile being synced; the page stops at the
    /// first row for which it is not. Returns how many rows it could not write: a write the store refused (its index is not
    /// loaded, or the record changed meanwhile) or that threw, and the rows left after a stop. The caller holds the page's cursor
    /// back, so the page comes again. A row that rule 4 skips is not one of them.
    @discardableResult
    func applyPulled(_ records: [TranslationRecord], binding: String, isCurrent: () -> Bool = { true }) async -> Int {
        var unwritten = 0
        for (offset, var record) in records.enumerated() {
            guard let key = TranslationStoreKey(binding: binding, record: record) else {
                logger.error("Translations: a pulled record names no feed key or episode — skipped")
                continue
            }
            let local = await store.get(key)
            await readWriteGap()
            // `isCurrent` is asked before each write: a profile removed meanwhile has been released already, so a row written
            // now would be bound to it for good. The rest of the page is counted as unwritten and stops here.
            guard isCurrent() else {
                unwritten += records.count - offset
                break
            }
            if let local, !TranslationClock.pulledApplies(record.updatedAt, over: local.record.updatedAt) {
                logger.debug("Translations: kept this device's newer copy over a pulled one")
                continue
            }
            if record.deleted == true {
                if !(await discard(key, from: local)) { unwritten += 1 }
                continue
            }
            record.cues = nil
            if !(await settle(StoredTranslation(record: record, binding: binding, dirty: false), from: local)) { unwritten += 1 }
        }
        if unwritten > 0 {
            logger.error("Translations: \(unwritten) pulled record(s) could not be written — the page's cursor is held back")
        }
        return unwritten
    }

    /// After a push the server answered with its own copies of the episode's rows. When a record now sits at `pushed.key` with
    /// an `updatedAt` other than the pushed one, it was edited since, and is left alone. Otherwise the pushed row is replaced by
    /// the first live server copy with the same kind, language, feed key and server row identity, clean and without cues.
    /// A push targets exactly one row, and the by-episode read returns both identities' rows, so a GUID-keyed push never adopts
    /// the enclosure-keyed row (that would drop this device's own record until the next delta). No such copy means the server
    /// holds a newer delete. `binding` is the pushed record's own, so the copy replaces the pushed row in place. Both writes
    /// are compare-and-set against the row read here: an edit that lands after this method read it is kept.
    func adoptServerCopies(_ items: [TranslationRecord], replacing pushed: StoredTranslation, binding: String) async {
        guard let pushedKey = pushed.key else {
            logger.error("Translations: a pushed record names no feed key or episode — nothing adopted")
            return
        }
        let current = await store.get(pushedKey)
        await readWriteGap()
        if let current, current.record.updatedAt != pushed.record.updatedAt {
            logger.debug("Translations: a record was edited since its push; the server's copy is not adopted")
            return
        }
        guard var copy = Self.serverCopy(of: pushed.record, in: items) else {
            logger.debug("Translations: the server holds no copy of a pushed record; it holds a newer delete")
            await discard(pushedKey, from: current)
            return
        }
        copy.cues = nil
        await settle(StoredTranslation(record: copy, binding: binding, dirty: false), from: current)
    }

    /// The first live record of `items` that is the server's copy of `pushed`: the same kind, language, feed key and server row
    /// identity. Nil when the answer holds none. The sync step asks it too, to tell a record whose copy came through a
    /// partly decoded answer from one whose copy may be the row that did not.
    static func serverCopy(of pushed: TranslationRecord, in items: [TranslationRecord]) -> TranslationRecord? {
        let feedKey = UltraFeedKey.key(pushed.feedUrl)
        let identity = TranslationEpisodeRef.episodeKey(guid: pushed.guid, enclosureUrl: pushed.enclosureUrl)
        return items.first {
            $0.deleted != true && $0.kind == pushed.kind && $0.lang == pushed.lang
                && UltraFeedKey.key($0.feedUrl) == feedKey
                && TranslationEpisodeRef.episodeKey(guid: $0.guid, enclosureUrl: $0.enclosureUrl) == identity
        }
    }

    /// A Pro profile went away (a profile change never deletes a translation the server never took). Its tombstones, and its
    /// live records the server holds (`!dirty`, no drop code), are forgotten. Any other live record is kept as a local one, unless
    /// the local key already holds a record that is not older. With `keepingPushed` (account deletion only: the server holds
    /// nothing any more) every live record is kept as a local one, pushed or not, except a transcript with no cues
    /// (the pulled kind, which holds no text on this device).
    @discardableResult
    func releaseAll(boundTo binding: String, keepingPushed: Bool = false) async -> Int {
        let bound = await store.all().filter { $0.binding == binding }
        var failed = 0
        for stored in bound {
            await readWriteGap()
            let serverHoldsIt = stored.record.deleted != true && !stored.dirty && stored.dropCode == nil
            // A transcript with no cues is one that was pulled (a pull keeps none). As a local record it holds no text, and adopted
            // by the next Pro account it would go up as a cue count with no cues, which the server drops as `bad_cues`.
            let hasNothingToKeep = stored.record.kind == .transcript && stored.record.cues == nil
            if stored.record.deleted != true, !hasNothingToKeep, keepingPushed || !serverHoldsIt {
                if !(await rekey(stored, binding: nil, dirty: false)) { failed += 1 }
            } else if let boundKey = stored.key {
                if !(await discard(boundKey, from: stored)) { failed += 1 }
            }
        }
        if failed > 0 {
            // Every write here is compare-and-set, and the store refuses them while its index is not loaded: the records stay
            // bound to the removed profile until something releases them again.
            logger.error("Translations: \(failed) of \(bound.count) records bound to a removed profile could not be released")
        } else {
            logger.info("Translations: released \(bound.count) records bound to a removed profile")
        }
        return failed
    }

    // MARK: - Private

    /// The point between a read of the store and the write that depends on it. The main actor may run other work here.
    private func readWriteGap() async {
#if DEBUG
        await readWriteGapHook?()
#endif
    }

    /// Moves `stored`'s record to `binding`, unless that key already holds a record that is not older, and removes the file it
    /// came from either way. Both steps are compare-and-set, against the destination as read here and against `stored` as the
    /// caller read it: a record saved in between is kept. A record that goes up dirty carries `updatedAt`, so one
    /// that arrived without a stamp gets it now.
    /// Returns false when a write did not land (see `settle`).
    @discardableResult
    private func rekey(_ stored: StoredTranslation, binding: String?, dirty: Bool) async -> Bool {
        var landed = true
        var moved = StoredTranslation(record: stored.record, binding: binding, dirty: dirty)
        if let key = moved.key {
            let existing = await store.get(key)
            await readWriteGap()
            if let existing, !isNewer(stored.record.updatedAt, than: existing.record.updatedAt) {
                logger.debug("Translations: kept the copy already filed under the destination key")
            } else {
                if dirty, moved.record.updatedAt == nil { moved.record.updatedAt = TranslationClock.stamp(now()) }
                if !(await settle(moved, from: existing)) { landed = false }
            }
        }
        if let sourceKey = stored.key, !(await discard(sourceKey, from: stored)) { landed = false }
        return landed
    }

    /// Writes `new` if the store still holds `old` at its key; if another writer got there first, keeps the newer record.
    /// False when the write did not land: refused (a newer record, or an index that is not loaded) or thrown.
    @discardableResult
    private func settle(_ new: StoredTranslation, from old: StoredTranslation?) async -> Bool {
        do {
            let wrote = try await store.put(new, ifUnchangedFrom: old)
            if !wrote { logger.debug("Translations: a record changed while it was being settled; the newer one is kept") }
            return wrote
        } catch {
            logger.error("Translations: could not save a record: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Removes the record at `key` if the store still holds `old` there; if another writer got there first, keeps the newer one.
    /// False when the removal did not land, for the same reasons as `settle`.
    @discardableResult
    private func discard(_ key: TranslationStoreKey, from old: StoredTranslation?) async -> Bool {
        do {
            let removed = try await store.remove(key, ifUnchangedFrom: old)
            if !removed { logger.debug("Translations: a record changed while it was being removed; the newer one is kept") }
            return removed
        } catch {
            logger.error("Translations: could not delete a record: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// True when `stamp` is later than `other`. A missing or unreadable stamp is the oldest.
    private func isNewer(_ stamp: String?, than other: String?) -> Bool {
        stampDate(stamp) > stampDate(other)
    }

    private func stampDate(_ stamp: String?) -> Date {
        TranslationClock.date(stamp) ?? .distantPast
    }

    private func put(_ stored: StoredTranslation) async {
        do {
            try await store.put(stored)
        } catch {
            logger.error("Translations: could not save a record: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func removeFile(_ key: TranslationStoreKey) async {
        do {
            try await store.remove(key)
        } catch {
            logger.error("Translations: could not delete a record: \(error.localizedDescription, privacy: .public)")
        }
    }
}

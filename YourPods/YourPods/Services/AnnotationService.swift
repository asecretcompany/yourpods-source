import Foundation
import SwiftData
import os

/// Core service for annotation (note) CRUD and sync orchestration.
///
/// All users get local notes. Pro users get cloud sync via
/// `POST /annotations/sync` + `GET /annotations?since=`.
@MainActor
final class AnnotationService {
    private let logger = Logger(subsystem: "com.yourpods", category: "annotations")
    private let modelContext: ModelContext
    /// The episodes whose notes the server refused for the account's episode limit. Held here because the sync that
    /// parks them, the Notes screen that shows them and the profile cleanup that releases them all reach the notes through
    /// this service.
    let limitParking: NotesLimitParking

    init(modelContext: ModelContext, limitParking: NotesLimitParking = NotesLimitParking(defaults: .standard)) {
        self.modelContext = modelContext
        self.limitParking = limitParking
    }

    // MARK: - CRUD

    /// Create a new annotation. Marks as dirty for future sync push.
    ///
    /// Returns the annotation once it is committed, or `nil` when `safeSave()`
    /// skipped or failed the write — callers must not report success on `nil`
    /// (Siri would speak "Bookmarked…" for a note that never reached disk).
    ///
    /// `nil` means nothing was created: a write that was *skipped* (declined
    /// suspension assertion) leaves the insert pending in the context, so it is
    /// discarded here; a write that *threw* was already discarded by
    /// `safeSave()`'s rollback. Without that, a retry — the sheet's Save button
    /// or a second "bookmark this moment" — would leave two pending inserts and
    /// the next successful save would commit both as duplicate notes.
    func createAnnotation(
        episodeUrl: String,
        podcastUrl: String,
        episodeGuid: String? = nil,
        timestampSec: Double,
        noteText: String,
        chapterTitle: String? = nil,
        chapterStartSec: Double? = nil,
        transcriptText: String? = nil,
        transcriptStartSec: Double? = nil,
        transcriptEndSec: Double? = nil,
        color: String? = nil,
        tags: [String] = [],
        podcastTitle: String? = nil,
        episodeTitle: String? = nil,
        artUrl: String? = nil,
        episodeDescription: String? = nil,
        durationSec: Double? = nil,
        transcriptUrl: String? = nil
    ) -> Annotation? {
        let annotation = Annotation(
            episodeUrl: episodeUrl,
            podcastUrl: podcastUrl,
            episodeGuid: episodeGuid,
            timestampSec: timestampSec,
            noteText: noteText,
            chapterTitle: chapterTitle,
            chapterStartSec: chapterStartSec,
            transcriptText: transcriptText,
            transcriptStartSec: transcriptStartSec,
            transcriptEndSec: transcriptEndSec,
            color: color,
            tags: tags.map { Self.normalizeTag($0) }.filter { !$0.isEmpty },
            isDirty: true,
            podcastTitle: podcastTitle,
            episodeTitle: episodeTitle,
            artUrl: artUrl,
            episodeDescription: episodeDescription,
            durationSec: durationSec,
            transcriptUrl: transcriptUrl
        )
        // A new note goes out whole: no pulled row has anything to fill in.
        annotation.editedFields = .all
        modelContext.insert(annotation)
        guard modelContext.safeSave() else {
            logger.error("Create annotation \(annotation.annotationId) not persisted — safeSave skipped or failed")
            // Leave the context as we found it. A skipped save leaves the insert
            // pending; an exception-path save already rolled it back, in which
            // case the model is no longer registered and must not be deleted.
            if modelContext.insertedModelsArray.contains(where: { $0.persistentModelID == annotation.persistentModelID }) {
                modelContext.delete(annotation)
            }
            return nil
        }
        logger.info("Created annotation \(annotation.annotationId) for episode \(episodeUrl)")
        return annotation
    }

    /// Update editable fields: the text, colour and tags, and optionally the note's time and clip range.
    /// The edit is stamped and re-dirtied, so the next push carries it with its own time.
    ///
    /// `timestampSec` of `nil` leaves the time alone. `clip` of `.unchanged` leaves the range alone; `.cleared`
    /// removes it and `.set` replaces it. A cleared or moved range keeps its quoted `transcriptText`, and a moved
    /// time keeps its chapter. An invalid time or range (not finite, negative, or an end that is not after the
    /// start) refuses the whole edit: nothing is written and the result is `false`.
    ///
    /// Only the fields whose value actually changed are added to the note's edited-field set
    /// (`AnnotationEditedFields`): the push that follows pulls first and keeps the server's value for every other field.
    /// A save that changes no field writes nothing and returns `true`: the note keeps its flag, its set and its edit
    /// time, so opening a note to read it and tapping Save cannot re-send its stale copy of the fields it did not touch.
    ///
    /// Returns `false` when the annotation is missing, the edit is refused, or the write was skipped
    /// or failed, so the caller can keep the editor open instead of dismissing
    /// on an edit that never landed.
    func updateAnnotation(id: String, noteText: String, color: String?, tags: [String],
                          timestampSec: Double? = nil, clip: NoteClipEdit = .unchanged) -> Bool {
        if let timestampSec, !(timestampSec.isFinite && timestampSec >= 0) {
            logger.warning("updateAnnotation: refused \(id) — time \(timestampSec) is not a position")
            return false
        }
        if case let .set(startSec, endSec) = clip,
           !(startSec.isFinite && endSec.isFinite && startSec >= 0 && endSec > startSec) {
            logger.warning("updateAnnotation: refused \(id) — clip \(startSec)…\(endSec) is not a range")
            return false
        }
        guard let annotation = fetchAnnotation(id: id) else {
            logger.warning("updateAnnotation: annotation \(id) not found")
            return false
        }
        let normalizedTags = tags.map { Self.normalizeTag($0) }.filter { !$0.isEmpty }
        // Both sides are compared as the editor sends them: a note pulled from the web holds the server's raw text and
        // tags, and opening it and tapping Save must not count as an edit.
        let whitespace = CharacterSet.whitespacesAndNewlines
        let storedTags = annotation.tags.map { Self.normalizeTag($0) }.filter { !$0.isEmpty }
        var changed: AnnotationEditedFields = []
        if annotation.noteText.trimmingCharacters(in: whitespace) != noteText.trimmingCharacters(in: whitespace) { changed.insert(.text) }
        if annotation.color != color { changed.insert(.color) }
        if storedTags != normalizedTags { changed.insert(.tags) }
        if let timestampSec, timestampSec != annotation.timestampSec { changed.insert(.time) }
        switch clip {
        case .unchanged:
            break
        case .cleared:
            if annotation.transcriptStartSec != nil || annotation.transcriptEndSec != nil { changed.insert(.clip) }
        case let .set(startSec, endSec):
            if annotation.transcriptStartSec != startSec || annotation.transcriptEndSec != endSec { changed.insert(.clip) }
        }
        guard !changed.isEmpty else {
            logger.debug("updateAnnotation: \(id) unchanged — nothing written")
            return true
        }
        annotation.noteText = noteText
        annotation.color = color
        annotation.tags = normalizedTags
        if let timestampSec { annotation.timestampSec = timestampSec }
        switch clip {
        case .unchanged:
            break
        case .cleared:
            annotation.transcriptStartSec = nil
            annotation.transcriptEndSec = nil
        case let .set(startSec, endSec):
            annotation.transcriptStartSec = startSec
            annotation.transcriptEndSec = endSec
        }
        // A dirty note whose set is empty is one an older build or the resync heal dirtied: what it changed is unknown, so
        // it stays unknown and is pushed whole, rather than claiming this edit is all there is to merge around.
        if !(annotation.isDirty && annotation.editedFieldsRaw == 0) {
            annotation.editedFields.formUnion(changed)
        }
        annotation.updatedAt = Date()
        annotation.isDirty = true
        guard modelContext.safeSave() else {
            logger.error("Update of annotation \(id) not persisted — safeSave skipped or failed")
            return false
        }
        logger.info("Updated annotation \(id)")
        return true
    }

    /// Soft-delete for tombstone propagation. The annotation remains in the
    /// store until sync confirms deletion, then `hardDeleteSyncedTombstones()`
    /// cleans it up.
    ///
    /// Returns `false` when the annotation is missing or the write was skipped
    /// or failed.
    func deleteAnnotation(id: String) -> Bool {
        guard let annotation = fetchAnnotation(id: id) else {
            logger.warning("deleteAnnotation: annotation \(id) not found")
            return false
        }
        annotation.isSoftDeleted = true
        annotation.isDirty = true
        annotation.updatedAt = Date()
        guard modelContext.safeSave() else {
            logger.error("Soft-delete of annotation \(id) not persisted — safeSave skipped or failed")
            return false
        }
        logger.info("Soft-deleted annotation \(id)")
        return true
    }

    // MARK: - Queries

    /// All non-deleted annotations for a specific episode, sorted by timestamp.
    func getAnnotationsForEpisode(episodeUrl: String) -> [Annotation] {
        let predicate = #Predicate<Annotation> {
            $0.episodeUrl == episodeUrl && !$0.isSoftDeleted
        }
        let descriptor = FetchDescriptor<Annotation>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.timestampSec)]
        )
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    /// The live notes on an episode that quote a stretch of its transcript, in `getAnnotationsForEpisode` order. A note counts only
    /// with both transcript bounds and an end after its start.
    func transcriptHighlights(episodeUrl: String) -> [TranscriptNoteHighlight] {
        getAnnotationsForEpisode(episodeUrl: episodeUrl).compactMap { note in
            guard let start = note.transcriptStartSec, let end = note.transcriptEndSec,
                  start.isFinite, end.isFinite, end > start else { return nil }
            return TranscriptNoteHighlight(annotationId: note.annotationId, colorName: note.color,
                                           noteText: note.noteText, startSec: start, endSec: end)
        }
    }

    /// The live note with this id, or `nil` for a missing or soft-deleted one.
    func annotation(id: String) -> Annotation? {
        guard let note = fetchAnnotation(id: id), !note.isSoftDeleted else {
            logger.debug("annotation(id:): \(id) is missing or deleted")
            return nil
        }
        return note
    }

    /// All non-deleted annotations, with optional tag filter, sorted by creation date (newest first).
    func getAllAnnotations(filterTag: String? = nil) -> [Annotation] {
        let predicate = #Predicate<Annotation> { !$0.isSoftDeleted }
        let descriptor = FetchDescriptor<Annotation>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        var results = (try? modelContext.fetch(descriptor)) ?? []
        if let filterTag {
            results = results.filter { $0.tags.contains(filterTag) }
        }
        return results
    }

    /// All unique tags across non-deleted annotations.
    func getAllTags() -> [String] {
        let annotations = getAllAnnotations()
        var tagSet = Set<String>()
        for annotation in annotations {
            for tag in annotation.tags {
                tagSet.insert(tag)
            }
        }
        return tagSet.sorted()
    }

    /// Whether any dirty, live note has a partial edited-field set, so a pulled row can fill in the fields this device did
    /// not touch. Notes on `parked` episodes are ignored: a parked note is not pushed, so pulling first for it would cost a
    /// request on every sync while it stays parked.
    func hasMergeableEdits(excludingEpisodeUrls parked: Set<String>) -> Bool {
        !mergeableEditIds(excludingEpisodeUrls: parked).isEmpty
    }

    /// The ids of the notes `hasMergeableEdits` counts: dirty, live, partial set, not on a parked episode. These are the
    /// notes a push must not send until a pulled row has filled in their untouched fields. A failed fetch reads as none
    /// (and is logged): the notes then go out whole, as they did before the merge existed.
    func mergeableEditIds(excludingEpisodeUrls parked: Set<String>) -> Set<String> {
        let all = AnnotationEditedFields.all.rawValue
        let predicate = #Predicate<Annotation> {
            $0.isDirty && !$0.isSoftDeleted && $0.editedFieldsRaw != 0 && $0.editedFieldsRaw != all
        }
        do {
            let candidates = try modelContext.fetch(FetchDescriptor<Annotation>(predicate: predicate))
            return Set(candidates.filter { !parked.contains($0.episodeUrl) }.map(\.annotationId))
        } catch {
            logger.error("mergeableEditIds: fetch failed, treating no note as mergeable: \(error.localizedDescription)")
            return []
        }
    }

    /// Annotations that need sync push (`isDirty == true`).
    func dirtyAnnotations() -> [Annotation] {
        let predicate = #Predicate<Annotation> { $0.isDirty }
        let descriptor = FetchDescriptor<Annotation>(predicate: predicate)
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    /// Count of unique episode URLs with annotations (for 100-episode limit display).
    func annotatedEpisodeCount() -> Int {
        let annotations = getAllAnnotations()
        return Set(annotations.map(\.episodeUrl)).count
    }

    /// Whether this is the first annotation for the given episode (no prior synced annotations).
    /// Determines whether to include a snapshot in the sync push.
    func needsSnapshot(for episodeUrl: String) -> Bool {
        let predicate = #Predicate<Annotation> {
            $0.episodeUrl == episodeUrl && $0.syncedAt != nil
        }
        let descriptor = FetchDescriptor<Annotation>(predicate: predicate)
        let count = (try? modelContext.fetchCount(descriptor)) ?? 0
        return count == 0
    }

    // MARK: - Sync

    /// Apply a server delta response to the local store.
    /// Flattens `annotation.episode.*` into the denormalized snapshot fields.
    /// Tombstones (`deleted=true`, `annotation=nil`) trigger local soft-delete.
    ///
    /// A note with an unpushed local change — edit or delete (`isDirty`) — keeps that change
    /// against a row, whatever the row's `updatedAt` says. It is pushed with its own edit time and
    /// the server decides: it applies the push, or refuses it and the
    /// pushed note settles to the server's copy. The client cannot decide it here: a row's
    /// `updatedAt` is the server's ARRIVAL time, so an older edit from a device that was
    /// offline looks newer than the edit it lost to. Rows reach a dirty note from a later push
    /// chunk (the first chunk's response is full server state), a page pulled after a capped
    /// or refused push, a note changed while the exchange was in flight, or the pull
    /// that precedes the push of a partly edited note.
    ///
    /// One thing a row does give a dirty note: a live note that is not deleted here and has a
    /// PARTIAL edited-field set (`AnnotationEditedFields.isPartial`) takes the row's value for
    /// each field this device did not edit: text, colour, tags, time and clip, plus the quote
    /// (this device never edits it, and the push replaces the whole row). The note stays dirty,
    /// with its edit time and its set, so the push carries this device's edit with its own stamp
    /// and the server's values for the rest. No time is compared: the row is the server's
    /// current state, which already holds every write that reached it, and for a field this
    /// device did not touch it is the newest value there is. A tombstone, in either direction,
    /// a new note (all fields) and a note of unknown edits (none) are never merged.
    ///
    /// Returns how many notes were merged, so a caller can tell a row that changed something
    /// from the same row served again (the pull's cursor is inclusive).
    ///
    /// A note already pushed is clean by the time its row arrives (`markClean(pushedAt:)` runs
    /// first), so its row applies whatever it says: the pushed copy, or, for a push the server
    /// refused, the later write that beat it. A live row revives a settled local tombstone
    /// (an edit made after the delete wins).
    @discardableResult
    func applyDelta(_ items: [AnnotationDeltaItem]) -> Int {
        var inserted = 0, updated = 0, tombstoned = 0, revived = 0, skippedNilBody = 0, keptUnpushed = 0, merged = 0
        for item in items {
            if let existing = fetchAnnotation(id: item.id) {
                guard !existing.isDirty else {
                    if !item.deleted, !existing.isSoftDeleted, let body = item.annotation,
                       existing.editedFields.isPartial, mergeUntouchedFields(of: existing, from: body) {
                        merged += 1
                    } else {
                        keptUnpushed += 1
                    }
                    continue
                }
                if item.deleted {
                    // Server tombstone → local soft-delete
                    existing.isSoftDeleted = true
                    existing.isDirty = false
                    existing.syncedAt = Date()
                    tombstoned += 1
                } else if let body = item.annotation {
                    // Update existing annotation from server. A live row for a local tombstone
                    // is a later edit from elsewhere: bring the note back, or the tombstone
                    // sweep would purge a note the server holds live and never re-offers.
                    if existing.isSoftDeleted {
                        existing.isSoftDeleted = false
                        revived += 1
                    }
                    existing.timestampSec = body.timestampSec
                    existing.noteText = body.noteText
                    existing.chapterTitle = body.chapterTitle
                    existing.chapterStartSec = body.chapterStartSec
                    existing.transcriptText = body.transcriptText
                    existing.transcriptStartSec = body.transcriptStartSec
                    existing.transcriptEndSec = body.transcriptEndSec
                    existing.color = body.color
                    existing.tags = body.tags ?? []
                    existing.isDirty = false
                    existing.syncedAt = Date()

                    // Flatten nested episode metadata
                    if let ep = body.episode {
                        if let url = ep.episodeUrl { existing.episodeUrl = url }
                        if let url = ep.podcastUrl { existing.podcastUrl = url }
                        existing.episodeTitle = ep.episodeTitle
                        existing.podcastTitle = ep.podcastTitle
                        existing.artUrl = ep.artUrl
                        existing.durationSec = ep.durationSec
                        existing.transcriptUrl = ep.transcriptUrl
                    }
                    updated += 1
                } else {
                    skippedNilBody += 1
                }
            } else if !item.deleted, let body = item.annotation {
                // New annotation from server. Lowercase defensively —
                // the server always echoes lowercase, but a mismatched case
                // here would silently re-open the duplicate-row bug this
                // insert is the other half of the fix for.
                let annotation = Annotation(
                    annotationId: body.id.lowercased(),
                    episodeUrl: item.episodeUrl ?? body.episode?.episodeUrl ?? "",
                    podcastUrl: body.episode?.podcastUrl ?? "",
                    timestampSec: body.timestampSec,
                    noteText: body.noteText,
                    chapterTitle: body.chapterTitle,
                    chapterStartSec: body.chapterStartSec,
                    transcriptText: body.transcriptText,
                    transcriptStartSec: body.transcriptStartSec,
                    transcriptEndSec: body.transcriptEndSec,
                    color: body.color,
                    tags: body.tags ?? [],
                    isSoftDeleted: false,
                    isDirty: false,
                    syncedAt: Date(),
                    podcastTitle: body.episode?.podcastTitle,
                    episodeTitle: body.episode?.episodeTitle,
                    artUrl: body.episode?.artUrl,
                    durationSec: body.episode?.durationSec,
                    transcriptUrl: body.episode?.transcriptUrl
                )
                modelContext.insert(annotation)
                inserted += 1
            } else {
                skippedNilBody += 1
            }
            // Ignore tombstones for annotations we don't have locally
        }
        if !modelContext.safeSave() {
            logger.error("Annotation delta not persisted — safeSave skipped or failed")
        }
        if merged > 0 {
            logger.info("Annotation delta: merged \(merged) partly edited note(s) — the server's value for every field not edited here")
        }
        if keptUnpushed > 0 {
            logger.info("Annotation delta: kept \(keptUnpushed) unpushed local change(s) — pushed with their edit time, the server decides")
        }
        if revived > 0 {
            logger.info("Annotation delta: \(revived) locally deleted note(s) revived by a later edit from another device")
        }
        logger.info("Applied \(items.count) annotation delta items (inserted=\(inserted) updated=\(updated) tombstoned=\(tombstoned))")
        return merged
    }

    /// Copies the row's value into every field of a dirty, partly edited note that this device did not edit. Returns
    /// whether anything changed, so a row served twice (the pull's cursor is inclusive) merges once.
    private func mergeUntouchedFields(of note: Annotation, from body: AnnotationBody) -> Bool {
        let edited = note.editedFields
        var changed = false
        func take<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<Annotation, Value>, _ value: Value) {
            if note[keyPath: keyPath] != value {
                note[keyPath: keyPath] = value
                changed = true
            }
        }
        if !edited.contains(.text) { take(\.noteText, body.noteText) }
        if !edited.contains(.color) { take(\.color, body.color) }
        if !edited.contains(.tags) { take(\.tags, body.tags ?? []) }
        if !edited.contains(.time) { take(\.timestampSec, body.timestampSec) }
        if !edited.contains(.clip) {
            // Both ends are copied from the row as the server holds them, each taken on its own: a malformed row with
            // only one end gives a half clip here, as it does on the server.
            take(\.transcriptStartSec, body.transcriptStartSec)
            take(\.transcriptEndSec, body.transcriptEndSec)
        }
        // The quote is never edited on this device, and `/annotations/sync` replaces the whole row: the push carries the
        // server's quote, not this device's older copy.
        take(\.transcriptText, body.transcriptText)
        return changed
    }

    /// Remove locally-deleted annotations that have been confirmed synced.
    ///
    /// A dirty tombstone is kept, even with a `syncedAt` from an earlier sync: its delete has
    /// not been pushed yet. Sweeping it — a delete made while a sync was in flight, or one
    /// waiting in a later push chunk — lost the delete: gone here, live everywhere else.
    func hardDeleteSyncedTombstones() {
        let predicate = #Predicate<Annotation> { $0.isSoftDeleted && !$0.isDirty && $0.syncedAt != nil }
        let descriptor = FetchDescriptor<Annotation>(predicate: predicate)
        guard let tombstones = try? modelContext.fetch(descriptor) else { return }
        for tombstone in tombstones {
            modelContext.delete(tombstone)
        }
        if !tombstones.isEmpty {
            if modelContext.safeSave() {
                logger.info("Hard-deleted \(tombstones.count) synced tombstones")
            } else {
                logger.error("Hard-delete of \(tombstones.count) synced tombstones not persisted — safeSave skipped or failed")
            }
        }
    }

    /// One-time heal for the snake_case push regression (notes never reached
    /// the server but got marked clean). Re-dirties every annotation — live and
    /// tombstoned — so the next sync re-pushes them. Preserves `deleted` so
    /// pending deletes re-push rather than resurrecting. Returns the count
    /// re-dirtied. Pair with resetting the pull cursor so the full-state push
    /// response re-imports any server notes that were locally hard-deleted.
    ///
    /// `updatedAt` is left alone: it goes out as each note's edit time,
    /// and the server keeps the later write. Stamping every note "now" would outrank
    /// every newer edit another device made, across the whole library. With the real time,
    /// a note the server never got is still pushed, and a stale one is refused.
    @discardableResult
    func markAllDirtyForResync() -> Int {
        let descriptor = FetchDescriptor<Annotation>()
        guard let all = try? modelContext.fetch(descriptor), !all.isEmpty else { return 0 }
        for annotation in all {
            annotation.isDirty = true
            // Pushed whole: the heal re-sends what this device holds, not a set of edits to merge around.
            annotation.editedFieldsRaw = 0
        }
        if !modelContext.safeSave() {
            logger.error("Re-dirty of \(all.count) annotations not persisted — safeSave skipped or failed")
        }
        logger.info("Re-dirtied \(all.count) annotations for one-time resync heal")
        return all.count
    }

    /// Mark all dirty annotations as synced (after a successful push).
    func markAllClean() {
        let dirty = dirtyAnnotations()
        let now = Date()
        for annotation in dirty {
            annotation.isDirty = false
            annotation.editedFieldsRaw = 0
            annotation.syncedAt = now
        }
        if !modelContext.safeSave() {
            logger.error("Marking \(dirty.count) annotations clean not persisted — safeSave skipped or failed")
        }
    }

    /// Mark exactly the notes that were pushed as synced, keyed by id to the `updatedAt`
    /// each carried on the wire.
    ///
    /// Unlike `markAllClean()`, this does NOT re-query dirty rows — callers
    /// must snapshot what they actually pushed BEFORE the network `await`, so a
    /// note the user saves while that push is still in flight is never marked
    /// clean without having been in the payload. It was never sent, so a
    /// re-query (which would find it dirty at the time `markClean` runs) must
    /// not silently clear its flag. The same holds for a pushed note the user
    /// edits again mid-flight: its `updatedAt` no longer matches the stamp that
    /// went out, so it stays dirty and its newer edit goes out next sync.
    ///
    /// Clean means settled: the server either applied the push, or
    /// refused it because it holds a later write — the push response's row then
    /// applies over the clean note, so a refused note ends with the server's
    /// copy and is never pushed again.
    func markClean(pushedAt stamps: [String: Date]) {
        guard !stamps.isEmpty else { return }
        let ids = Set(stamps.keys)
        let predicate = #Predicate<Annotation> { ids.contains($0.annotationId) }
        let descriptor = FetchDescriptor<Annotation>(predicate: predicate)
        guard let matches = try? modelContext.fetch(descriptor), !matches.isEmpty else { return }
        let now = Date()
        var editedInFlight = 0
        for annotation in matches {
            guard annotation.updatedAt == stamps[annotation.annotationId] else {
                editedInFlight += 1
                continue
            }
            annotation.isDirty = false
            annotation.editedFieldsRaw = 0
            annotation.syncedAt = now
        }
        if editedInFlight > 0 {
            logger.info("markClean: \(editedInFlight) pushed note(s) were edited again while the push was in flight — left dirty for the next sync")
        }
        if !modelContext.safeSave() {
            logger.error("Marking \(matches.count - editedInFlight) annotations clean not persisted — safeSave skipped or failed")
        }
    }

    /// One-time migration for the id-casing bug.
    ///
    /// iOS used to mint `UUID().uuidString` (uppercase); the server
    /// canonicalizes every id to lowercase. A row minted before the fix
    /// shipped still carries its original uppercase id on disk. Lowercasing
    /// it in place is what makes `fetchAnnotation`'s now-lowercased lookups
    /// match it instead of missing and inserting a duplicate.
    ///
    /// Two rows can already exist differing only by case — exactly what the
    /// bug produces (one authored locally pre-fix, one inserted by
    /// `applyDelta` from the server's lowercase echo). Lowercasing both
    /// would collide against `@Attribute(.unique)`, so any such pair is
    /// merged here: the row with the newer `updatedAt` survives (under the
    /// lowercased id) and the other is deleted. This is a discard, not a
    /// field-level merge — the loser's own unsynced edits, if any, are lost;
    /// that matches how the rest of the sync layer treats a losing side of a
    /// conflict.
    ///
    /// Unconditional — the call site (`YourPodsApp.swift`) gates on a
    /// `SettingsManager` flag so this runs exactly once, and it MUST run
    /// before the upgraded build's first annotation sync: syncing first
    /// would let the server's lowercase echo insert a duplicate that this
    /// migration would then be asked to lowercase into a live collision it
    /// no longer has the freedom to avoid creating (it can only merge
    /// collisions that already exist on disk, not ones a save fails on
    /// mid-migration).
    @discardableResult
    func migrateAnnotationIdCasing() -> (migrated: Int, merged: Int) {
        let descriptor = FetchDescriptor<Annotation>()
        guard let all = try? modelContext.fetch(descriptor), !all.isEmpty else { return (0, 0) }

        var byLowerId: [String: Annotation] = [:]
        var migrated = 0
        var merged = 0

        for annotation in all {
            let lower = annotation.annotationId.lowercased()
            guard let existing = byLowerId[lower] else {
                if annotation.annotationId != lower {
                    annotation.annotationId = lower
                    migrated += 1
                }
                byLowerId[lower] = annotation
                continue
            }
            // Collision: `existing` already carries the lowercased id (it was
            // either lowercased above or already lowercase when first seen).
            // Keep whichever row has the newer `updatedAt` and drop the other.
            if existing.updatedAt >= annotation.updatedAt {
                modelContext.delete(annotation)
            } else {
                annotation.annotationId = lower
                modelContext.delete(existing)
                byLowerId[lower] = annotation
            }
            merged += 1
        }

        if migrated > 0 || merged > 0 {
            if !modelContext.safeSave() {
                logger.error("Annotation id-casing migration not persisted — safeSave skipped or failed")
            }
            logger.info("Annotation id-casing migration: lowercased \(migrated), merged \(merged) collision(s)")
        }
        return (migrated, merged)
    }

    // MARK: - Tag Normalization

    /// Normalize a tag to match the web's format exactly:
    /// lowercase, trim, spaces→hyphens, strip non-alphanumeric/hyphen, strip leading/trailing hyphens.
    static func normalizeTag(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespaces)
            .lowercased()
            .replacing(/\s+/, with: "-")
            .replacing(/[^a-z0-9-]/, with: "")
            .replacing(/^-+|-+$/, with: "")
    }

    // MARK: - Private

    /// Lowercases the lookup key: stored ids are always lowercase
    /// (minted lowercase, or normalized by the one-time migration), and the
    /// server is case-insensitive on input but canonical-lowercase on
    /// output — so any caller-supplied case must still resolve to the one
    /// local row rather than missing and letting a caller insert a
    /// duplicate.
    private func fetchAnnotation(id annotationId: String) -> Annotation? {
        let lowerId = annotationId.lowercased()
        let predicate = #Predicate<Annotation> { $0.annotationId == lowerId }
        let descriptor = FetchDescriptor<Annotation>(predicate: predicate)
        return try? modelContext.fetch(descriptor).first
    }
}

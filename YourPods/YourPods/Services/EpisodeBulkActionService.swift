import Foundation
import SwiftData
import os

/// Applies bulk and multi-select episode actions, and reverses them.
///
/// Split out of `PodcastManager` so it can be tested without one: building a
/// manager stands up a `SyncStore` against the real on-disk store together with
/// a raw-write health probe, which puts genuine SQLite contention into the
/// parallel test pool.
///
/// Local state only. Server pushes stay with `PodcastManager`, which already
/// owns the sync client and the best-effort fire-and-forget shape every other
/// hide/play path uses.
@MainActor
final class EpisodeBulkActionService {

    private let modelContext: ModelContext
    private let episodeActionSync: EpisodeActionSyncService
    let undoStore: BulkActionUndoStore
    private let logger = Logger(subsystem: "com.yourpods", category: "sync")

    init(
        modelContext: ModelContext,
        episodeActionSync: EpisodeActionSyncService,
        undoStore: BulkActionUndoStore = BulkActionUndoStore()
    ) {
        self.modelContext = modelContext
        self.episodeActionSync = episodeActionSync
        self.undoStore = undoStore
    }

    // MARK: - Capture

    /// Snapshot `episodes` as they are right now.
    ///
    /// Called *before* the action mutates anything. Capturing both axes plus
    /// the real position is what lets undo restore a mixed selection: over a
    /// partly-listened show, inverting "mark all as played" would clear plays
    /// the user made by hand, and forcing `listenedSeconds` back to zero would
    /// throw away their position in the ones they were midway through.
    func capturePriorState(_ episodes: [Episode]) -> [BulkActionUndo.PriorState] {
        episodes.map { episode in
            BulkActionUndo.PriorState(
                guid: episode.guid,
                wasPlayed: episode.isPlayed,
                wasHidden: episodeActionSync.isHidden(guid: episode.guid),
                listenedSeconds: episode.listenedSeconds
            )
        }
    }

    /// Bank an undo record for an action that has just been applied.
    ///
    /// Returns nil — and banks nothing — for an empty capture. An "Undo"
    /// affordance that restores nothing is worse than no affordance.
    @discardableResult
    func record(
        _ kind: BulkActionUndo.Kind,
        prior: [BulkActionUndo.PriorState],
        podcast: Podcast,
        now: Date = Date(),
        id: String = UUID().uuidString
    ) -> BulkActionUndo? {
        guard !prior.isEmpty else {
            logger.debug("Bulk action \(kind.rawValue) covered no episodes — no undo entry banked")
            return nil
        }
        let entry = BulkActionUndo(
            id: id,
            kind: kind,
            podcastUrl: podcast.url,
            podcastTitle: podcast.title,
            performedAt: now,
            priorStates: prior
        )
        undoStore.record(entry, now: now)
        return entry
    }

    // MARK: - Undo

    /// Restore every episode named by `entry`, then consume the entry.
    ///
    /// Played state and position are restored for every kind; hidden state only for a `.hide` / `.unhide` entry,
    /// the only kinds that changed it.
    ///
    /// - Parameter resolving: maps a guid to the live model object, or nil when
    ///   the episode is no longer in the store (the feed pruned it, or the user
    ///   resubscribed). A missing episode skips rather than aborting the batch —
    ///   the rest of the user's show still comes back.
    func undo(_ entry: BulkActionUndo, resolving resolve: (String) -> Episode?) {
        var restoredPlayState = 0
        var hiddenChanges: [HiddenStateChange] = []
        // Only a hide or unhide changed hidden state, so only its undo puts hidden state back. Bulk mark played and
        // unplayed never touch it: restoring the captured `wasHidden` there would un-hide an episode hidden after the
        // action (a swipe here, or another device's hide) — and `PodcastManager.undoBulkAction` pushes no hide/unhide
        // for these kinds, so the device and the server would then disagree for good (audit 10.1).
        let restoresHiddenState = entry.kind == .hide || entry.kind == .unhide
        if !restoresHiddenState {
            logger.debug("Undo \(entry.kind.rawValue): play-state action — leaving hidden state alone")
        }

        for prior in entry.priorStates {
            // Hidden-ness lives in the guid set, not on the model, so it can be
            // restored whether or not this device still holds the episode.
            if restoresHiddenState {
                hiddenChanges.append(HiddenStateChange(guid: prior.guid, hidden: prior.wasHidden))
            }

            guard let episode = resolve(prior.guid) else {
                logger.debug("Undo \(entry.kind.rawValue): episode \(prior.guid) is no longer in the store — \(restoresHiddenState ? "restoring its hidden state only" : "nothing to restore")")
                continue
            }
            episode.isPlayed = prior.wasPlayed
            episode.listenedSeconds = prior.listenedSeconds
            restoredPlayState += 1
        }

        if !hiddenChanges.isEmpty {
            episodeActionSync.applyHiddenChanges(hiddenChanges, origin: .localUserAction)
        }
        modelContext.safeSave()

        // One-shot. Leaving the entry banked lets a second tap re-apply a
        // restore whose captured state is now stale.
        undoStore.remove(id: entry.id)

        logger.info("Undid \(entry.kind.rawValue) over \(entry.priorStates.count) episode(s) for \(entry.podcastTitle); \(restoredPlayState) still present locally")
    }

    // MARK: - One-time repair

    /// Clear played flags the old hide primitive forged, once.
    ///
    /// See `HiddenPlayedRepair` for the discriminator and the two cases it
    /// deliberately declines. This does **not** unhide anything: the user's
    /// shelving decision was real, only the played flag that rode along with it
    /// was not. And it banks no undo entry — with the action-map and
    /// archive-on-complete guards in place a cleared flag is one nothing local
    /// can attribute to the user, so an "undo" would only put false played flags
    /// back.
    ///
    /// - Parameter archivesOnComplete: resolves a podcast's effective
    ///   archive-on-complete setting (override, else the global default). Not
    ///   defaulted: a podcast wrongly reported as `false` here is one whose
    ///   legitimate web completions this repair would erase.
    /// - Returns: how many episodes were repaired.
    @discardableResult
    func repairForgedPlayedState(
        in podcasts: [Podcast],
        archivesOnComplete: (Podcast) -> Bool,
        defaults: UserDefaults = .standard
    ) -> Int {
        guard HiddenPlayedRepair.shouldRun(defaults: defaults) else { return 0 }

        var repaired = 0
        var declined = 0
        for podcast in podcasts {
            if archivesOnComplete(podcast) {
                declined += 1
                logger.info("Hidden/played repair: declined \(podcast.title) — archive-on-complete makes hidden+played legitimate")
                continue
            }
            let forged = HiddenPlayedRepair.forgedPlays(
                in: podcast.episodes,
                isHidden: { self.episodeActionSync.isHidden(guid: $0.guid) },
                hasPlayAction: { self.episodeActionSync.getLatestAction(for: $0.guid) != nil },
                archivesOnComplete: false
            )
            for episode in forged { episode.isPlayed = false }
            if !forged.isEmpty {
                logger.info("Hidden/played repair: cleared \(forged.count) forged play(s) for \(podcast.title)")
            }
            repaired += forged.count
        }
        if declined > 0 {
            logger.info("Hidden/played repair: skipped \(declined) podcast(s) with archive-on-complete enabled")
        }

        if repaired > 0 { modelContext.safeSave() }
        HiddenPlayedRepair.markCompleted(defaults: defaults)

        logger.info("Hidden/played repair complete: \(repaired) episode(s) across \(podcasts.count) subscription(s)")
        return repaired
    }
}

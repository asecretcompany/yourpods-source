import Foundation
import SwiftData
import CoreData
import os

/// Background write actor for the sync pipeline.
///
/// Owns a private `ModelContext` created lazily inside actor isolation,
/// ensuring the executor is the actor's (background) — NOT the calling
/// actor's. This avoids the `@ModelActor` gotcha where the context runs
/// on main if the actor is instantiated from `@MainActor`.
///
/// All save operations run through `SuspensionGuard` via `safeSave()` to
/// prevent 0xDEAD10CC suspension kills during SQLite write transactions.
///
/// The context uses `NSMergeByPropertyObjectTrumpMergePolicy` so saves
/// don't conflict with the main context's concurrent saves (e.g. the
/// progress timer updating `listenedSeconds` every 60s).
actor SyncStore {
    private let container: ModelContainer
    private let storeURL: URL?
    private let storeHealthCheck: @Sendable () -> Bool
    private let discoveryRetirementWillCommit: (@Sendable () async -> Void)?
    private let discoverySuppressionWillCommit: (@Sendable () async -> Void)?
    private let discoveryCursorDidRead: (@Sendable (Int) async -> Void)?
    private let logger = Logger(subsystem: "com.yourpods", category: "syncStore")

    private var _context: ModelContext?

    init(
        container: ModelContainer,
        storeURL: URL? = nil,
        storeHealthCheck: @escaping @Sendable () -> Bool = { true },
        discoveryRetirementWillCommit: (@Sendable () async -> Void)? = nil,
        discoverySuppressionWillCommit: (@Sendable () async -> Void)? = nil,
        discoveryCursorDidRead: (@Sendable (Int) async -> Void)? = nil
    ) {
        self.container = container
        self.storeURL = storeURL
        self.storeHealthCheck = storeHealthCheck
        self.discoveryRetirementWillCommit = discoveryRetirementWillCommit
        self.discoverySuppressionWillCommit = discoverySuppressionWillCommit
        self.discoveryCursorDidRead = discoveryCursorDidRead
    }

    /// Lazily-created context that runs on this actor's executor.
    /// `autosaveEnabled = false` — all saves are explicit via `safeSave()`.
    ///
    /// Merge policy is set directly on the `NSManagedObjectContext` obtained from
    /// `NSPersistentContainer`, bypassing the `underlyingNSContext` path which
    /// returns nil for background contexts in Xcode 26 (Apple removed `_nsContext`).
    private var context: ModelContext {
        if let c = _context { return c }
        let c = ModelContext(container)
        c.autosaveEnabled = false
        // Set merge policy directly — don't rely on underlyingNSContext which
        // may be nil for background contexts in Xcode 26.
        // Try the Mirror path first (works pre-Xcode 26):
        if let nsCtx = Mirror(reflecting: c)
            .children.first(where: { $0.label == "_nsContext" })?
            .value as? NSManagedObjectContext {
            nsCtx.mergePolicy = NSMergePolicy.mergeByPropertyObjectTrump
        }
        // Also try via ModelContext.underlyingNSContext for completeness:
        c.applyObjectTrumpMergePolicy()
        _context = c
        return c
    }

    /// Internal accessor for test helpers. Production code uses `context` directly.
    var testContext: ModelContext { context }

    /// Returns whether the current thread is the main thread.
    /// Used by tests to verify actor isolation runs off-main.
    func checkIsMainThread() -> Bool {
        Thread.isMainThread
    }

    /// Returns the ObjectIdentifier of the actor's ModelContext.
    /// Used by tests to verify it's a different context than mainContext.
    func contextObjectID() -> ObjectIdentifier {
        ObjectIdentifier(context)
    }


    /// Save the background context with SuspensionGuard protection
    /// and optional store-health pre-check.
    @discardableResult
    func save() -> Bool {
        if let storeURL {
            return context.guardedSave(storeURL: storeURL)
        }
        return context.safeSave()
    }

    // MARK: - Episode Action Apply

    /// Cross-podcast batch save threshold.
    private static let crossPodcastSaveBatchSize = 500

    /// Apply episode actions to Episode models on this actor's background context.
    ///
    /// Ported from `EpisodeActionSyncService.applyEpisodeActionsCore` — preserves
    /// every invariant: 500-episode cross-podcast batching, cancellation gates,
    /// health-check probing, cooperative yields, autoreleasepool layout.
    ///
    /// - Parameters:
    ///   - actionMap: Map of episode GUID → latest action. Snapshot from MainActor.
    ///   - strategy: How to resolve local vs. server position conflicts.
    ///   - deviceId: This device's ID, for same-device conflict suppression.
    ///   - currentlyPlayingGuidProvider: MainActor-isolated read of the GUID the user is
    ///     currently playing. Re-evaluated once **per podcast** (the `await` hops to the
    ///     MainActor for a live value) so an episode the user switches to mid-loop is also
    ///     excluded — a single up-front snapshot would miss the switch and let the
    ///     background write clobber the live position (two-writer race).
    /// - Returns: Outcome with conflicts, counts, and newly-played GUIDs.
    /// - Parameter completionIsServerAuthoritative: when true the caller's profile receives
    ///   completion as an explicit side-channel and the sync contract forbids re-deriving it
    ///   from position here. This actor carries its own copy of the heuristic, so a guard on
    ///   the MainActor path alone would leave the copy that actually runs during a sync.
    /// - Parameter generation: the order in which callers read their `actionMap` snapshot
    ///   on the main actor. This actor is re-entrant at every `await`, and a launch pull, an
    ///   episode-change pull and a full sync can each start an apply, so two applies
    ///   interleave. Once a newer generation has started, an older one stops at its next
    ///   podcast instead of writing its older map over what the newer one settled. It is not
    ///   resumed if the newer one is later cancelled: the persisted map is newer-or-equal,
    ///   so the next apply lands whatever was left. nil opts out (callers without an order).
    func applyEpisodeActions(
        actionMap: [String: EpisodeAction],
        strategy: SyncStrategy,
        deviceId: String,
        completionIsServerAuthoritative: Bool = false,
        completionRemainingSeconds: Int = EpisodeCompletionRule.defaultCompletionRemainingSeconds,
        generation: Int? = nil,
        currentlyPlayingGuidProvider: (@MainActor @Sendable () async -> String?)? = nil
    ) async -> EpisodeActionApplyOutcome {

        // Cancellation gate BEFORE the write probe
        if Task.isCancelled {
            logger.info("applyEpisodeActions cancelled before start — skipping")
            return .empty
        }

        if let generation {
            guard generation >= latestStartedGeneration else {
                logger.info("applyEpisodeActions generation \(generation) superseded by \(self.latestStartedGeneration) before start — skipping")
                return .empty
            }
            latestStartedGeneration = generation
        }

        // Pre-validate store health
        if !storeHealthCheck() {
            logger.warning("Store health check failed — skipping episode action apply")
            return .empty
        }

        // Nothing to apply means nothing an episode could be changed to. The walk below
        // faults in every podcast and every one of its episodes, and this is the
        // steady state — an incremental pull usually returns no actions at all — so on
        // a large library it was the bulk of the cost of an otherwise no-op sync.
        guard !actionMap.isEmpty else {
            logger.debug("applyEpisodeActions: empty action map — nothing to walk")
            return .empty
        }

        // Fetch all podcasts with their episodes on our background context
        let descriptor = FetchDescriptor<Podcast>()
        guard let podcasts = try? context.fetch(descriptor) else {
            logger.error("Failed to fetch podcasts for episode action apply")
            return .empty
        }

        var updatedCount = 0
        var saveCount = 0
        var conflicts: [SyncConflict] = []
        var newlyPlayedGuids: [String] = []
        var dirtyAcrossPodcasts = 0
        var skippedActionsForPlaying: [EpisodeAction] = []

        for podcast in podcasts {
            if Task.isCancelled {
                logger.info("applyEpisodeActions cancelled after \(updatedCount) episodes (\(saveCount) saves)")
                return EpisodeActionApplyOutcome(
                    conflicts: conflicts, updatedCount: updatedCount,
                    saveCount: saveCount, newlyPlayedGuids: newlyPlayedGuids,
                    skippedActionsForPlayingEpisodes: skippedActionsForPlaying
                )
            }
            // The `Task.yield()` at the bottom of the loop is where a newer apply starts
            // when there is no provider hop.
            if isSuperseded(generation) {
                logger.info("applyEpisodeActions superseded by a newer apply after \(updatedCount) episodes (\(saveCount) saves)")
                return EpisodeActionApplyOutcome(
                    conflicts: conflicts, updatedCount: updatedCount,
                    saveCount: saveCount, newlyPlayedGuids: newlyPlayedGuids,
                    skippedActionsForPlayingEpisodes: []
                )
            }

            // Re-read the live now-playing GUID per podcast (the `await` hops to the
            // MainActor). The inter-podcast `Task.yield()` below is exactly when the user
            // can switch episodes, so a value snapshotted once at the top would miss the
            // switch and let this background write clobber the new episode's live position.
            var currentlyPlayingGuid: String?
            if let provider = currentlyPlayingGuidProvider { currentlyPlayingGuid = await provider() }

            // That hop is a suspension point: the task can be cancelled, or a newer apply
            // can start, while it is away. Check both before writing — the gate at the top
            // of the loop ran before the hop.
            if Task.isCancelled || isSuperseded(generation) {
                logger.info("applyEpisodeActions stopped after \(updatedCount) episodes (\(saveCount) saves) — \(Task.isCancelled ? "cancelled" : "superseded by a newer apply", privacy: .public)")
                return EpisodeActionApplyOutcome(
                    conflicts: conflicts, updatedCount: updatedCount,
                    saveCount: saveCount, newlyPlayedGuids: newlyPlayedGuids,
                    skippedActionsForPlayingEpisodes: isSuperseded(generation) ? [] : skippedActionsForPlaying
                )
            }

            let (podcastConflicts, podcastUpdated, podcastNewlyPlayed, podcastSkipped) = applyActionsForPodcast(
                podcast, actionMap: actionMap, strategy: strategy,
                deviceId: deviceId,
                completionIsServerAuthoritative: completionIsServerAuthoritative,
                completionRemainingSeconds: completionRemainingSeconds,
                currentlyPlayingGuid: currentlyPlayingGuid
            )
            conflicts.append(contentsOf: podcastConflicts)
            updatedCount += podcastUpdated
            dirtyAcrossPodcasts += podcastUpdated
            newlyPlayedGuids.append(contentsOf: podcastNewlyPlayed)
            if let podcastSkipped { skippedActionsForPlaying.append(podcastSkipped) }

            // Cross-podcast batch save
            if dirtyAcrossPodcasts >= Self.crossPodcastSaveBatchSize {
                if Task.isCancelled {
                    logger.info("Skipping save — task cancelled (\(updatedCount) episodes mutated, \(saveCount) saves)")
                    return EpisodeActionApplyOutcome(
                        conflicts: conflicts, updatedCount: updatedCount,
                        saveCount: saveCount, newlyPlayedGuids: newlyPlayedGuids,
                        skippedActionsForPlayingEpisodes: skippedActionsForPlaying
                    )
                }
                guard storeHealthCheck() else {
                    logger.warning("Store health check failed mid-loop — aborting (\(updatedCount) mutated, \(saveCount) saves)")
                    return EpisodeActionApplyOutcome(
                        conflicts: conflicts, updatedCount: updatedCount,
                        saveCount: saveCount, newlyPlayedGuids: newlyPlayedGuids,
                        skippedActionsForPlayingEpisodes: skippedActionsForPlaying
                    )
                }
                if save() { saveCount += 1 }
                dirtyAcrossPodcasts = 0
            }

            await Task.yield()
        }

        // A newer apply started during the last yield; it walks every podcast and saves.
        if isSuperseded(generation) {
            logger.info("applyEpisodeActions superseded before its final save — the newer apply saves")
            return EpisodeActionApplyOutcome(
                conflicts: conflicts, updatedCount: updatedCount,
                saveCount: saveCount, newlyPlayedGuids: newlyPlayedGuids,
                skippedActionsForPlayingEpisodes: []
            )
        }

        // Final save for remaining dirty episodes
        if dirtyAcrossPodcasts > 0 {
            if !(Task.isCancelled) {
                guard storeHealthCheck() else {
                    logger.warning("Store health check failed before final save")
                    return EpisodeActionApplyOutcome(
                        conflicts: conflicts, updatedCount: updatedCount,
                        saveCount: saveCount, newlyPlayedGuids: newlyPlayedGuids,
                        skippedActionsForPlayingEpisodes: skippedActionsForPlaying
                    )
                }
                if save() { saveCount += 1 }
            }
        }

        logger.info("Applied episode actions (background): \(updatedCount) episodes, \(conflicts.count) conflicts, \(saveCount) saves")
        return EpisodeActionApplyOutcome(
            conflicts: conflicts, updatedCount: updatedCount,
            saveCount: saveCount, newlyPlayedGuids: newlyPlayedGuids,
            skippedActionsForPlayingEpisodes: skippedActionsForPlaying
        )
    }

    /// The newest apply generation that has started. See `applyEpisodeActions(generation:)`.
    private var latestStartedGeneration = 0

    private func isSuperseded(_ generation: Int?) -> Bool {
        guard let generation else { return false }
        return generation < latestStartedGeneration
    }

    /// Per-podcast episode action processing — ported from
    /// `EpisodeActionSyncService.applyActionsForPodcast`.
    ///
    /// Mutations happen inside autoreleasepools; saves happen in the caller.
    private func applyActionsForPodcast(
        _ podcast: Podcast,
        actionMap: [String: EpisodeAction],
        strategy: SyncStrategy,
        deviceId: String,
        completionIsServerAuthoritative: Bool,
        completionRemainingSeconds: Int,
        currentlyPlayingGuid: String?
    ) -> (conflicts: [SyncConflict], updated: Int, newlyPlayed: [String], skippedAction: EpisodeAction?) {
        var updatedCount = 0
        var unresolvedConflicts: [SyncConflict] = []
        var newlyPlayed: [String] = []
        var skippedAction: EpisodeAction?

        // The caller fetched every podcast once and then suspended (the provider hop, the yield). This actor is
        // re-entrant there, so `deletePodcasts` can have deleted this row and its episodes meanwhile. Same guards as
        // the main-actor twin: a deleted row is neither read, written nor counted.
        guard podcast.modelContext != nil, !podcast.isDeleted else {
            logger.debug("Skipped a podcast deleted while the apply was suspended")
            return ([], 0, [], nil)
        }

        let conflictThreshold = SyncThresholds.applyConflictGapSeconds
        let batchSize = 50
        let episodes = podcast.episodes

        for batchStart in stride(from: 0, to: episodes.count, by: batchSize) {
            let batchEnd = min(batchStart + batchSize, episodes.count)

            autoreleasepool {
                for i in batchStart..<batchEnd {
                    let episode = episodes[i]
                    guard episode.modelContext != nil, !episode.isDeleted else {
                        logger.debug("Skipped an episode deleted while the apply was suspended")
                        continue
                    }

                    // Skip the currently-playing episode to avoid racing
                    // with the 60-second progress timer on MainActor.
                    // Capture the action so the caller can apply it on main.
                    if let playingGuid = currentlyPlayingGuid, episode.guid == playingGuid {
                        let action = actionMap[episode.guid] ?? (episode.audioUrl.flatMap { actionMap[$0] })
                        if let action { skippedAction = action }
                        // Say so when the deferred action is a "new": silence here is
                        // indistinguishable from the defect this branch exists to fix (a
                        // pulled "new" doing nothing at all), and that is precisely the
                        // question anyone debugging "mark-unplayed still doesn't propagate"
                        // needs answered.
                        if let action, action.isMarkUnplayed {
                            logger.info("Deferred action:\"new\" for currently-playing episode \(episode.guid) — a live listen is never reset")
                        }
                        continue
                    }

                    let action = actionMap[episode.guid] ?? (episode.audioUrl.flatMap { actionMap[$0] })
                    guard let action else { continue }

                    // ── action:"new" — an explicit un-complete from another client ──
                    //
                    // Twin of the branch in `EpisodeActionSyncService.applyActionsForPodcast`;
                    // see there for the per-strategy reasoning (`.serverWins`/`.ask` apply,
                    // `.deviceWins` refuses) and for where the ordering safety comes from and
                    // where it ends. The currently-playing episode never reaches here — it is
                    // excluded above — and the action captured for it is dropped by
                    // `applySkippedActionOnMain`, which only applies rows carrying a real
                    // position. That is deliberate: a "new" must not reset the episode the
                    // user is listening to right now.
                    if action.isMarkUnplayed {
                        guard strategy != .deviceWins else {
                            if episode.isPlayed || episode.listenedSeconds != 0 {
                                logger.info("Refused action:\"new\" for \(episode.guid) — deviceWins: local played state is authoritative")
                            }
                            continue
                        }
                        if episode.isPlayed || episode.listenedSeconds != 0 {
                            episode.markUnplayedIfNeeded()
                            updatedCount += 1
                            logger.info("Applied pulled action:\"new\" — \(episode.guid) back to unplayed")
                        }
                        continue
                    }

                    let wasPlayed = episode.isPlayed
                    let positionBefore = episode.listenedSeconds

                    if let serverPosition = action.position, serverPosition > 0 {
                        let localPosition = episode.listenedSeconds

                        switch strategy {
                        case .serverWins:
                            episode.setListenedSecondsIfChanged(serverPosition)

                        case .deviceWins:
                            if localPosition == 0 {
                                episode.setListenedSecondsIfChanged(serverPosition)
                            }

                        case .ask:
                            if episode.isPlayed {
                                episode.setListenedSecondsIfChanged(max(localPosition, serverPosition))
                            } else {
                                let total = episode.durationSeconds ?? 0
                                let skipOutro = podcast.effectiveSettings.skipOutroSeconds ?? 0
                                let completionThreshold = EpisodeActionSyncService.effectiveCompletionThreshold(
                                    totalDuration: total,
                                    skipOutroSeconds: skipOutro,
                                    completionRemainingSeconds: completionRemainingSeconds
                                )
                                let isEffectivelyComplete = total > 60 && (
                                    localPosition >= completionThreshold ||
                                    serverPosition >= completionThreshold
                                )

                                if isEffectivelyComplete {
                                    episode.setListenedSecondsIfChanged(max(localPosition, serverPosition))
                                } else if localPosition == 0 {
                                    episode.setListenedSecondsIfChanged(serverPosition)
                                } else if abs(serverPosition - localPosition) > conflictThreshold {
                                    if action.device != nil && action.device == deviceId {
                                        // Never silently — the twin of
                                        // `EpisodeActionSyncService`'s apply branch, and the
                                        // one production takes on the background actor. A
                                        // question that is not asked leaves no other trace.
                                        logger.info("Suppressed apply conflict for \(episode.guid) — action stamped \(deviceId, privacy: .public) (this install): adopting max(local \(localPosition)s, server \(serverPosition)s)")
                                        episode.setListenedSecondsIfChanged(max(localPosition, serverPosition))
                                    } else {
                                        // SyncStore doesn't track occurrenceCount — that stays
                                        // on MainActor's EpisodeActionSyncService.
                                        unresolvedConflicts.append(SyncConflict(
                                            episodeGuid: episode.guid,
                                            episodeTitle: episode.title,
                                            podcastTitle: podcast.title,
                                            podcastUrl: podcast.url,
                                            artworkUrl: episode.imageUrl ?? podcast.logoUrl,
                                            audioUrl: episode.audioUrl,
                                            localPosition: localPosition,
                                            serverPosition: serverPosition,
                                            serverTimestamp: action.timestamp,
                                            totalDuration: episode.durationSeconds,
                                            occurrenceCount: 0
                                        ))
                                    }
                                } else {
                                    episode.setListenedSecondsIfChanged(max(localPosition, serverPosition))
                                }
                            }
                        }
                    }

                    // Mark as played if position passes completion threshold — judged
                    // against the LARGER of the server total and the local feed duration
                    // so a short/stale server total can't false-complete a mid-episode
                    // position (see EpisodeActionSyncService.positionImpliesCompletion,
                    // which also carries the credibility floor this used to inline).
                    //
                    // Skipped entirely when the server owns the flag (per the sync contract):
                    // on Pro the heuristic is a second, competing authority, and since it
                    // re-runs on every apply it outlasts the one-shot un-complete. The
                    // twin of this gate lives in EpisodeActionSyncService's apply branch.
                    let skipOutro = podcast.effectiveSettings.skipOutroSeconds ?? 0
                    if !completionIsServerAuthoritative,
                       EpisodeActionSyncService.positionImpliesCompletion(
                           position: action.position,
                           actionTotal: action.total,
                           episodeDuration: episode.durationSeconds,
                           skipOutroSeconds: skipOutro,
                           completionRemainingSeconds: completionRemainingSeconds
                       ) {
                        episode.markPlayedIfNeeded()
                    }

                    if !wasPlayed && episode.isPlayed {
                        newlyPlayed.append(episode.guid)
                    }

                    // Dirty means *mutated*, not *considered*.
                    //
                    // `setListenedSecondsIfChanged` and `markPlayedIfNeeded` are both
                    // no-ops when the value already matches, but the counter ticked once
                    // per action regardless. It drives the cross-podcast save batching, so
                    // a history the server re-delivers — a `since=0` pull, or gpodder.net's
                    // append-only action feed — looked like a library-sized change and
                    // opened write transactions that had nothing to write. Pure WAL churn,
                    // and one more chance for a commit to straddle suspension.
                    if episode.listenedSeconds != positionBefore || episode.isPlayed != wasPlayed {
                        updatedCount += 1
                    }
                }
            }
        }

        return (unresolvedConflicts, updatedCount, newlyPlayed, skippedAction)
    }

    // MARK: - Feed Result Apply

    /// Apply parsed RSS feed results to podcast metadata and episodes.
    ///
    /// Ported from `PodcastManager.applyFeedResult` — handles metadata updates,
    /// new episode inserts, existing episode metadata updates, and stale marking.
    /// Feed URL migrations (itunes:new-feed-url) are detected and returned as
    /// `FeedURLMigration` values; the caller handles profile (dis)association.
    ///
    /// Single `guardedSave` at end (matching today's single-save shape).
    func applyFeedResults(_ results: [FeedFetchResult], discoveryOwner: String) async -> FeedApplyOutcome {
        guard !Task.isCancelled else {
            logger.info("applyFeedResults cancelled before start — skipping")
            return .empty
        }

        // Pre-validate store health
        if !storeHealthCheck() {
            logger.warning("Store health check failed — skipping feed result apply")
            return .empty
        }

        // Fetch all podcasts on our background context (keyed by URL for lookup)
        let descriptor = FetchDescriptor<Podcast>()
        guard let podcasts = try? context.fetch(descriptor) else {
            logger.error("Failed to fetch podcasts for feed result apply")
            return .empty
        }
        let byURL = Dictionary(podcasts.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })

        var newEpisodeGuids: [String] = []
        var urlMigrations: [FeedURLMigration] = []

        do {
            for result in results {
                guard !Task.isCancelled else {
                    context.rollback()
                    logger.info("Feed apply cancelled before commit — rolled back episodes and discovery work")
                    return .empty
                }
                guard let podcast = byURL[result.url] else {
                    logger.warning("No subscription found for fetched URL: \(result.url)")
                    continue
                }

                let (guids, migration) = try applyFeedResult(result, to: podcast, discoveryOwner: discoveryOwner)
                newEpisodeGuids.append(contentsOf: guids)
                if let migration { urlMigrations.append(migration) }
            }
        } catch {
            context.rollback()
            logger.error("Could not encode pending discovery work — feed batch rolled back: \(error.localizedDescription)")
            return .empty
        }

        // Both the episode and its event commit together, or neither does. Cancellation may arrive
        // from another executor during the synchronous metadata loop, so check again before the probe.
        let saved = !Task.isCancelled && save()

        // `persisted: false` promises the caller that nothing in this batch reached
        // disk, and the caller acts on it: it drops the batch's conditional validators
        // so the feeds are re-fetched in full, and it discards `urlMigrations`.
        //
        // Without this rollback that promise is false. `save()` can be *skipped* rather
        // than attempted — `withProtectionOrSkip` returns `declined` when the
        // background-task assertion cannot be acquired — and only the ObjC-exception
        // path inside `safeSave` rolls back. Every mutation therefore stays registered
        // on this actor's long-lived context and commits on the next save that succeeds.
        //
        // For an `itunes:new-feed-url` rename that is silent, permanent subscription
        // loss: `podcast.url` moves to the new address while the discarded migration
        // means `disassociateFromCurrentProfile` / `associateWithCurrentProfile` and the
        // pending push queues never run, so the profile's URL set still names the old
        // address, `loadSubscriptions()` filters the podcast out, and the rename is
        // never re-emitted because `parsed.newFeedUrl != podcast.url` is now false.
        if !saved {
            context.rollback()
        }

        logger.info("Applied feed results (background): \(newEpisodeGuids.count) new episodes, \(urlMigrations.count) URL migrations, saved=\(saved)")
        return FeedApplyOutcome(
            newEpisodeGuids: newEpisodeGuids,
            urlMigrations: urlMigrations,
            persisted: saved
        )
    }

    /// Apply a single feed result to a podcast — ported from PodcastManager.applyFeedResult.
    private func applyFeedResult(
        _ result: FeedFetchResult,
        to podcast: Podcast,
        discoveryOwner: String
    ) throws -> (newGuids: [String], migration: FeedURLMigration?) {
        let parsed = result.parsed
        let parsedEpisodes = result.episodes
        var migration: FeedURLMigration?

        // ── Update podcast metadata ──
        FeedMetadataMapper.apply(parsed, to: podcast)

        // ── Handle feed URL migration (itunes:new-feed-url) ──
        // The server can't store an address over the limit and `pushSubscriptions` leaves one out, so the rename
        // would count as pushed and Step 5b would drop the podcast. The show stays at its old address.
        if let newUrl = parsed.newFeedUrl, !FeedURLLimit.isAcceptable(newUrl) {
            logger.warning("Feed \(podcast.title) declares a new URL over \(FeedURLLimit.maxBytes) bytes. Keeping the old address.")
        }
        if let newUrl = parsed.newFeedUrl, !newUrl.isEmpty, newUrl != podcast.url, FeedURLLimit.isAcceptable(newUrl) {
            logger.warning("Feed \(podcast.title) declares new URL: \(newUrl). Recording migration.")
            let oldUrl = podcast.url
            podcast.url = newUrl
            podcast.newFeedUrl = nil
            migration = FeedURLMigration(oldUrl: oldUrl, newUrl: newUrl)
        }

        // ── Create new episodes / update existing ──
        //
        // One pass over the relationship, into a dictionary. The update loop below used
        // to call `podcast.episodes.first(where:)` once per feed item — O(feed × library)
        // per podcast, per refresh — and every `podcast.episodes` access is a SwiftData
        // to-many fault on top of that.
        //
        // `uniquingKeysWith: { first, _ in first }` preserves the exact tie-break
        // `.first(where:)` had. `Episode.guid` carries no uniqueness constraint, so
        // duplicates are legal, and which of them a feed update lands on is observable.
        let localEpisodes = podcast.episodes
        let existingByGuid = Dictionary(
            localEpisodes.map { ($0.guid, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var newGuids: [String] = []
        var knownGuids = Set(existingByGuid.keys)
        let notificationBatchID = UUID()
        for ep in parsedEpisodes where knownGuids.insert(ep.guid).inserted {
            let episode = Episode(
                guid: ep.guid,
                title: ep.title,
                episodeDescription: ep.description,
                audioUrl: ep.audioUrl,
                pubDate: ep.pubDate,
                imageUrl: ep.imageUrl,
                durationSeconds: ep.durationSeconds,
                link: ep.link,
                chaptersUrl: ep.chaptersUrl,
                transcriptUrl: ep.transcriptUrl,
                podcast: podcast
            )
            FeedMetadataMapper.apply(ep, to: episode)
            let work = PendingEpisodeWork(eventID: UUID(), ownerKey: discoveryOwner,
                                          notificationBatchID: notificationBatchID)
            episode.pendingDiscoveryOwnerKey = discoveryOwner
            episode.pendingDiscoveryData = try JSONEncoder().encode(work)
            context.insert(episode)
            newGuids.append(ep.guid)
        }

        // Update existing episodes with new metadata fields. Built before the inserts
        // above, so a freshly-inserted episode is not re-applied — as before.
        for ep in parsedEpisodes {
            guard let existing = existingByGuid[ep.guid] else { continue }
            FeedMetadataMapper.apply(ep, to: existing)
        }

        // ── Mark stale episodes ──
        let feedGuids = Set(parsedEpisodes.map(\.guid))
        let feedAudioBaseURLs = Set(parsedEpisodes.compactMap { ep -> String? in
            guard let url = ep.audioUrl else { return nil }
            return stripQueryParams(url)
        })

        for localEp in localEpisodes {
            let inFeedByGuid = feedGuids.contains(localEp.guid)
            let inFeedByURL: Bool = {
                guard let audioUrl = localEp.audioUrl else { return false }
                return feedAudioBaseURLs.contains(stripQueryParams(audioUrl))
            }()

            if inFeedByGuid || inFeedByURL {
                if localEp.isStale { localEp.isStale = false }
            } else {
                if !localEp.isStale { localEp.isStale = true }
            }
        }

        return (newGuids, migration)
    }

    // MARK: - Pending Discovery Persistence

    /// Capture this cycle's finite set of raw pending row identities before any effect/ack mutation.
    /// nil is read failure/cancellation; an empty cursor is successful exhaustion. Only identifiers
    /// and sort keys are retained; each subsequent episode projection is bounded to 100 rows.
    func capturePendingEpisodeWorkCursor(owner: String,
                                         indexNotificationEvents: Bool = false) async -> PendingEpisodeWorkCursor? {
        guard !Task.isCancelled, !owner.isEmpty, storeHealthCheck() else { return nil }
        do {
            var entries: [PendingEpisodeWorkOrderEntry] = []
            // Only capture the identity/action header; never keep decoded envelopes in the cursor.
            struct NotificationHeader: Decodable {
                let version: Int
                let eventID: UUID
                let notification: PendingEpisodeWork.Disposition
            }
            let decoder = indexNotificationEvents ? JSONDecoder() : nil
            var notificationEpisodeIDs: [UUID: PersistentIdentifier] = [:]
            // Capture compact identities in one store snapshot before any projection or effect.
            let identifiers: [PersistentIdentifier] = try {
                let reader = makeDiscoveryContext()
                let pending = FetchDescriptor<Episode>(predicate: #Predicate {
                    $0.pendingDiscoveryOwnerKey == owner && $0.pendingDiscoveryData != nil
                })
                return try reader.fetchIdentifiers(pending)
            }()
            func record(_ row: Episode) {
                guard row.pendingDiscoveryOwnerKey == owner, row.pendingDiscoveryData != nil else { return }
                entries.append(PendingEpisodeWorkOrderEntry(episodeID: row.persistentModelID,
                    feedURL: row.podcastUrl, episodeGUID: row.guid, pubDate: row.pubDate,
                    seasonNumber: row.seasonNumber, episodeNumber: row.episodeNumber,
                    feedItemIndex: row.feedItemIndex))
                if let decoder, let data = row.pendingDiscoveryData,
                   let header = try? decoder.decode(NotificationHeader.self, from: data),
                   header.version == 1, header.notification == .pending {
                    notificationEpisodeIDs[header.eventID] = row.persistentModelID
                }
            }
            var offset = 0
            while offset < identifiers.count {
                try Task.checkCancellation()
                let end = min(offset + 100, identifiers.count)
                let pageIDs = Array(identifiers[offset..<end])
                // Drop each context after projection so only compact facts survive the await.
                let count: Int = try {
                    let reader = makeDiscoveryContext()
                    var descriptor = FetchDescriptor<Episode>(predicate: #Predicate {
                        pageIDs.contains($0.persistentModelID)
                    })
                    descriptor.fetchLimit = 100
                    let rows = try reader.fetch(descriptor)
                    for row in rows { try Task.checkCancellation(); record(row) }
                    return rows.count
                }()
                if let discoveryCursorDidRead { await discoveryCursorDidRead(count) }
                try Task.checkCancellation()
                offset = end
            }
            return PendingEpisodeWorkCursor(ownerKey: owner, entries: entries,
                                            notificationEpisodeIDs: notificationEpisodeIDs)
        } catch {
            logger.error("Could not capture pending discovery identities: \(error.localizedDescription)")
            return nil
        }
    }

    /// Resolve one exact raw page. Unreadable or removed rows advance the caller's frozen cursor but are not acked.
    func pendingEpisodeWork(owner: String, episodeIDs: [PersistentIdentifier]) async -> [PendingEpisodeWorkSnapshot]? {
        guard !Task.isCancelled, !owner.isEmpty, episodeIDs.count <= 100, storeHealthCheck() else { return nil }
        let reader = makeDiscoveryContext()
        do {
            var snapshots: [PendingEpisodeWorkSnapshot] = []
            snapshots.reserveCapacity(episodeIDs.count)
            for id in episodeIDs {
                try Task.checkCancellation()
                guard let episode = try discoveryEpisode(id, in: reader),
                      episode.pendingDiscoveryOwnerKey == owner,
                      let work = decodeDiscoveryWork(episode), let feedURL = episode.podcastUrl else { continue }
                snapshots.append(pendingEpisodeWorkSnapshot(episode, work: work, owner: owner, feedURL: feedURL))
            }
            return snapshots
        } catch is CancellationError {
            return nil
        } catch {
            logger.error("Could not read pending discovery page: \(error.localizedDescription)")
            return nil
        }
    }

    private func pendingEpisodeWorkSnapshot(_ episode: Episode, work: PendingEpisodeWork,
                                            owner: String, feedURL: String) -> PendingEpisodeWorkSnapshot {
        var queueItem = QueueItem.from(episode: episode, includeAuthHeaders: false)
        queueItem?.isPlayed = episode.isPlayed
        queueItem?.privacyMode = episode.podcast?.effectiveSettings.privacyMode ?? false
        let settings = episode.podcast?.effectiveSettings
        return PendingEpisodeWorkSnapshot(episodeID: episode.persistentModelID, eventID: work.eventID,
            ownerKey: owner, feedURL: feedURL, episodeGUID: episode.guid, work: work, queueItem: queueItem,
            isPlayed: episode.isPlayed, isStale: episode.isStale, isInteracted: episode.isInteracted,
            autoQueueModeRawValue: settings?.autoQueueMode?.rawValue,
            autoDownloadNewEpisodes: settings?.autoDownloadNewEpisodes,
            notificationsEnabled: settings?.notificationsEnabled,
            episodeTitle: episode.title, podcastTitle: episode.podcast?.title ?? NewEpisodeNotificationCopy.podcastFallback,
            publishedAt: episode.pubDate, sourceAudioURL: episode.audioUrl,
            seasonNumber: episode.seasonNumber, episodeNumber: episode.episodeNumber,
            feedItemIndex: episode.feedItemIndex)
    }

    /// Atomically attach a frozen envelope to an exact eligible set before notification delivery.
    func prepareNotificationEnvelope(_ assignment: NotificationEnvelopeAssignment) async -> Bool {
        let envelope = assignment.envelope
        let members = assignment.members
        guard !Task.isCancelled, storeHealthCheck(), notificationAssignmentIsWellFormed(assignment),
              members.allSatisfy({ $0.work.notification == .pending && $0.work.notificationEnvelope == nil }) else { return false }
        let writer = makeDiscoveryContext()
        do {
            for snapshot in members {
                guard let episode = try discoveryEpisode(snapshot.episodeID, in: writer),
                      episode.pendingDiscoveryOwnerKey == snapshot.ownerKey,
                      var work = decodeDiscoveryWork(episode),
                      work.eventID == snapshot.eventID, work.notification == .pending,
                      work.notificationEnvelope == nil, notificationSourceMatches(snapshot, episode) else {
                    writer.rollback()
                    return false
                }
                work.notificationEnvelope = envelope
                episode.pendingDiscoveryData = try JSONEncoder().encode(work)
            }
            return commitDiscoveryChanges(writer)
        } catch {
            writer.rollback()
            logger.error("Could not freeze notification envelope — rolled back: \(error.localizedDescription)")
            return false
        }
    }

    /// Revalidate complete frozen membership and exact current source immediately before delivery.
    func validateNotificationEnvelope(_ envelope: FrozenEpisodeNotification,
                                      members: [PendingEpisodeWorkSnapshot]) async -> Bool {
        guard !Task.isCancelled, storeHealthCheck(), !members.isEmpty, members.count <= 100,
              envelope.memberEventIDs == members.map(\.eventID),
              Set(envelope.memberEventIDs).count == members.count,
              Set(members.map(\.ownerKey)).count == 1,
              members.allSatisfy({ $0.feedURL == envelope.podcastURL })
        else { return false }
        let reader = makeDiscoveryContext()
        do {
            for snapshot in members {
                guard let episode = try discoveryEpisode(snapshot.episodeID, in: reader),
                      episode.pendingDiscoveryOwnerKey == snapshot.ownerKey,
                      let work = decodeDiscoveryWork(episode),
                      work.eventID == snapshot.eventID, work.notification == .pending,
                      work.notificationEnvelope == envelope, notificationSourceMatches(snapshot, episode),
                      episode.podcast?.effectiveSettings.notificationsEnabled == true else { return false }
            }
            return true
        } catch {
            logger.error("Could not validate notification envelope: \(error.localizedDescription)")
            return false
        }
    }

    /// Replace a frozen request after policy/source changes. The caller supplies every extant exact
    /// survivor proved by cursor lookup; missing/deleted/moved events are omitted and never acked.
    /// Survivors may now belong to multiple feeds, each with a new request UUID and frozen content.
    func replaceNotificationEnvelopes(old: FrozenEpisodeNotification,
                                      replacements: [NotificationEnvelopeAssignment],
                                      suppressed: [PendingEpisodeWorkSnapshot]) async -> Bool {
        let replacementMembers = replacements.flatMap(\.members)
        let survivors = replacementMembers + suppressed
        let survivorIDs = Set(survivors.map(\.eventID))
        let oldIDs = Set(old.memberEventIDs)
        let newRequestIDs = replacements.map { $0.envelope.requestID }
        guard !Task.isCancelled, storeHealthCheck(), !survivors.isEmpty, survivors.count <= 100,
              oldIDs.count == old.memberEventIDs.count, oldIDs.count <= 100,
              Set(survivors.map(\.ownerKey)).count == 1,
              survivorIDs.count == survivors.count, survivorIDs.isSubset(of: oldIDs),
              Set(newRequestIDs).count == newRequestIDs.count,
              newRequestIDs.allSatisfy({ $0 != old.requestID }),
              replacements.allSatisfy({ notificationAssignmentIsWellFormed($0) }),
              survivors.allSatisfy({ $0.work.notification == .pending && $0.work.notificationEnvelope == old })
        else { return false }
        let suppressedIDs = Set(suppressed.map(\.eventID))
        let replacementByEvent = Dictionary(uniqueKeysWithValues: replacements.flatMap { assignment in
            assignment.members.map { ($0.eventID, assignment.envelope) }
        })
        let writer = makeDiscoveryContext()
        do {
            for snapshot in survivors {
                guard let episode = try discoveryEpisode(snapshot.episodeID, in: writer),
                      episode.pendingDiscoveryOwnerKey == snapshot.ownerKey,
                      var work = decodeDiscoveryWork(episode),
                      work.eventID == snapshot.eventID, work.notification == .pending,
                      work.notificationEnvelope == old, notificationSourceMatches(snapshot, episode) else {
                    writer.rollback()
                    return false
                }
                if suppressedIDs.contains(snapshot.eventID) {
                    work.notification = .suppressed
                    work.notificationEnvelope = nil
                } else if let envelope = replacementByEvent[snapshot.eventID] {
                    work.notificationEnvelope = envelope
                } else {
                    writer.rollback()
                    return false
                }
                if work.queue != .pending && work.download != .pending && work.notification != .pending {
                    episode.pendingDiscoveryData = nil
                    episode.pendingDiscoveryOwnerKey = nil
                } else {
                    episode.pendingDiscoveryData = try JSONEncoder().encode(work)
                }
            }
            return commitDiscoveryChanges(writer)
        } catch {
            writer.rollback()
            logger.error("Could not replace notification envelope — rolled back: \(error.localizedDescription)")
            return false
        }
    }

    private func notificationAssignmentIsWellFormed(_ assignment: NotificationEnvelopeAssignment) -> Bool {
        let members = assignment.members
        guard !members.isEmpty, members.count <= 100,
              Set(members.map(\.eventID)).count == members.count,
              assignment.envelope.memberEventIDs == members.map(\.eventID),
              Set(members.map(\.ownerKey)).count == 1,
              Set(members.map(\.feedURL)).count == 1,
              let first = members.first,
              assignment.envelope.podcastURL == first.feedURL,
              assignment.envelope.title == first.podcastTitle,
              assignment.envelope.categoryIdentifier == NewEpisodeNotificationService.categoryIdentifier,
              members.allSatisfy({ $0.notificationsEnabled == true }) else { return false }
        let expectedBody = members.count == 1 ? first.episodeTitle : NewEpisodeNotificationCopy.count(members.count)
        return assignment.envelope.body == expectedBody
    }

    private func notificationSourceMatches(_ snapshot: PendingEpisodeWorkSnapshot, _ episode: Episode) -> Bool {
        snapshot.feedURL == episode.podcastUrl && snapshot.episodeGUID == episode.guid &&
        snapshot.sourceAudioURL == episode.audioUrl && snapshot.episodeTitle == episode.title &&
        snapshot.podcastTitle == (episode.podcast?.title ?? NewEpisodeNotificationCopy.podcastFallback) &&
        snapshot.publishedAt == episode.pubDate && snapshot.isPlayed == episode.isPlayed &&
        snapshot.isInteracted == episode.isInteracted &&
        snapshot.work.automaticQueueIntent == decodeDiscoveryWork(episode)?.automaticQueueIntent &&
        snapshot.work.notificationSuppressedByListener == decodeDiscoveryWork(episode)?.notificationSuppressedByListener &&
        snapshot.notificationsEnabled == episode.podcast?.effectiveSettings.notificationsEnabled
    }

    /// Fetch at most one bounded page of local work, without walking the historic library.
    /// Fresh contexts ensure snapshots include external metadata changes and removals.
    func pendingEpisodeWork(owner: String, limit: Int) async -> [PendingEpisodeWorkSnapshot] {
        guard !Task.isCancelled, limit > 0 else { return [] }
        let reader = makeDiscoveryContext()
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.pendingDiscoveryOwnerKey == owner && $0.pendingDiscoveryData != nil },
            sortBy: [SortDescriptor(\Episode.feedItemIndex), SortDescriptor(\Episode.guid)]
        )
        descriptor.fetchLimit = min(limit, 100)
        do {
            return try reader.fetch(descriptor).compactMap { episode in
                guard let work = decodeDiscoveryWork(episode), let feedURL = episode.podcastUrl else { return nil }
                return pendingEpisodeWorkSnapshot(episode, work: work, owner: owner, feedURL: feedURL)
            }
        } catch {
            logger.error("Could not read pending discoveries: \(error.localizedDescription)")
            return []
        }
    }

    /// Retire pending metadata for a removed or rebound owner; ordinary switches do not call this.
    func retirePendingEpisodeWork(owners: Set<String>) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard !owners.isEmpty else { return true }
        guard storeHealthCheck() else { return false }
        for owner in owners.sorted() {
            while !Task.isCancelled {
                let reader = makeDiscoveryContext()
                let writer = makeDiscoveryContext()
                var descriptor = FetchDescriptor<Episode>(predicate: #Predicate {
                    $0.pendingDiscoveryOwnerKey == owner
                })
                descriptor.fetchLimit = 100
                do {
                    // Snapshot values, not live models, across the injected suspension. A fresh
                    // writer rechecks exact owner and payload so a newer discovery is never cleared.
                    let page = try reader.fetch(descriptor).map {
                        ($0.persistentModelID, $0.pendingDiscoveryData)
                    }
                    if page.isEmpty { break }
                    if let discoveryRetirementWillCommit { await discoveryRetirementWillCommit() }
                    guard !Task.isCancelled, storeHealthCheck() else { return false }
                    for (id, data) in page {
                        guard let episode = try discoveryEpisode(id, in: writer),
                              episode.pendingDiscoveryOwnerKey == owner,
                              episode.pendingDiscoveryData == data else {
                            writer.rollback()
                            return false
                        }
                        episode.pendingDiscoveryOwnerKey = nil
                        episode.pendingDiscoveryData = nil
                    }
                    guard commitDiscoveryChanges(writer) else { return false }
                } catch {
                    writer.rollback()
                    logger.error("Could not retire pending discoveries: \(error.localizedDescription)")
                    return false
                }
            }
            if Task.isCancelled { return false }
        }
        return true
    }

    /// Apply terminal action decisions only to their exact persisted episode, event and owner.
    /// Accepted/suppressed actions cannot be reopened or overwritten by a late acknowledgement.
    func acknowledgeEpisodeWork(_ acknowledgements: [EpisodeWorkAcknowledgement]) async -> Bool {
        guard !Task.isCancelled, storeHealthCheck() else { return false }
        let writer = makeDiscoveryContext()
        do {
            for acknowledgement in acknowledgements {
                guard let episode = try discoveryEpisode(acknowledgement.episodeID, in: writer),
                      var work = decodeDiscoveryWork(episode),
                      work.eventID == acknowledgement.eventID,
                      work.ownerKey == acknowledgement.ownerKey,
                      episode.podcastUrl == acknowledgement.feedURL,
                      episode.guid == acknowledgement.episodeGUID,
                      episode.audioUrl == acknowledgement.audioURL else { continue }
                let original = work
                if work.queue == .pending, let value = acknowledgement.queue, value != .pending {
                    work.queue = value
                }
                if work.download == .pending, let value = acknowledgement.download, value != .pending {
                    work.download = value
                }
                if work.notification == .pending, let value = acknowledgement.notification, value != .pending,
                   let envelope = work.notificationEnvelope, envelope.requestID == acknowledgement.notificationEnvelopeID,
                   envelope.memberEventIDs.contains(acknowledgement.eventID) {
                    work.notification = value
                    work.notificationEnvelope = nil
                } else if work.notification == .pending, acknowledgement.notification == .suppressed,
                          acknowledgement.notificationEnvelopeID == nil, work.notificationEnvelope == nil {
                    work.notification = .suppressed
                }
                if original.queue == .pending, acknowledgement.queue == .accepted {
                    episode.isInteracted = true
                }
                guard work != original else { continue }
                if work.queue != .pending && work.download != .pending && work.notification != .pending {
                    episode.pendingDiscoveryData = nil
                    episode.pendingDiscoveryOwnerKey = nil
                } else {
                    episode.pendingDiscoveryData = try JSONEncoder().encode(work)
                }
            }
            return commitDiscoveryChanges(writer)
        } catch {
            writer.rollback()
            logger.error("Could not acknowledge discovery work — rolled back: \(error.localizedDescription)")
            return false
        }
    }

    /// Resolve exact listener sources off-main. A successful empty read is a proven no-match;
    /// callers may use returned IDs only for already-registered model projections on main.
    func listenerEpisodeRows(_ targets: [EpisodeDiscoveryTarget]) -> [EpisodeDiscoverySuppressionReceipt.Row]? {
        guard !Task.isCancelled else { return nil }
        do {
            return try listenerSuppressionRows(targets, in: makeDiscoveryContext()).map(discoverySuppressionProjection)
        } catch {
            logger.error("Could not resolve listener source rows: \(error.localizedDescription)")
            return nil
        }
    }

    /// Settle queue/download decisions before an explicit listener effect. A successful empty
    /// lookup proves no matching work; probe/read/save failure never grants that authority.
    /// Accepted downloads keep running; pending alerts for this listener decision are suppressed.
    func suppressPendingEpisodeWork(_ targets: [EpisodeDiscoveryTarget], ownerKey: String,
                                    authorization: AgentCommandAuthorization? = nil) async -> EpisodeDiscoverySuppressionReceipt? {
        guard !Task.isCancelled, storeHealthCheck() else { return nil }
        do {
            // Capture value preimages, never cached models, across the owned suspension.
            let before = try listenerSuppressionRows(targets, in: makeDiscoveryContext())
                .map(discoverySuppressionProjection)
                .reduce(into: [:]) { $0[$1.episodeID] = $1 }
            if let discoverySuppressionWillCommit { await discoverySuppressionWillCommit() }
            if let authorization, !(await authorization.isCurrent) { return nil }
            guard !Task.isCancelled, storeHealthCheck() else { return nil }
            let writer = makeDiscoveryContext()
            let rows = try listenerSuppressionRows(targets, in: writer)
            let current = rows.map(discoverySuppressionProjection).reduce(into: [:]) { $0[$1.episodeID] = $1 }
            guard current == before else {
                logger.info("Listener suppression rejected a changed source/event batch")
                return nil
            }
            var changed = 0
            do {
                for episode in rows {
                    if episode.pendingDiscoveryOwnerKey == ownerKey, episode.pendingDiscoveryData != nil {
                        guard var work = decodeDiscoveryWork(episode) else {
                            writer.rollback()
                            return nil
                        }
                        changed += 1
                        if work.queue == .pending { work.queue = .suppressed }
                        if work.download == .pending { work.download = .suppressed }
                        if work.notification == .pending {
                            work.notificationSuppressedByListener = true
                        }
                        work.automaticQueueIntent = nil
                        episode.pendingDiscoveryData = try JSONEncoder().encode(work)
                    }
                }
                let projectedRows = rows.map(discoverySuppressionProjection)
                let saved = commitDiscoveryChanges(writer)
                logger.info("Discovery listener suppression: matched=\(changed, privacy: .public) saved=\(saved, privacy: .public)")
                return saved ? EpisodeDiscoverySuppressionReceipt(rows: projectedRows) : nil
            } catch {
                writer.rollback()
                throw error
            }
        } catch {
            logger.error("Could not suppress discovery work for a listener action: \(error.localizedDescription)")
            return nil
        }
    }

    private enum ListenerSuppressionError: Error { case changedSource }

    private func listenerSuppressionRows(_ targets: [EpisodeDiscoveryTarget], in context: ModelContext) throws -> [Episode] {
        var found: [PersistentIdentifier: Episode] = [:]
        for target in targets {
            let rows: [Episode]
            if let id = target.episodeID {
                rows = try discoveryEpisode(id, in: context).map { [$0] } ?? []
            } else {
                let guid = target.episodeGUID
                let feed = target.feedURL
                var descriptor = FetchDescriptor<Episode>(predicate: #Predicate {
                    $0.guid == guid && ($0.podcast?.url ?? "") == feed
                })
                descriptor.fetchLimit = 2
                rows = try context.fetch(descriptor)
                guard rows.count <= 1 else { throw ListenerSuppressionError.changedSource }
            }
            for episode in rows {
                guard episode.guid == target.episodeGUID,
                      (episode.podcastUrl ?? "") == target.feedURL,
                      episode.audioUrl == target.audioURL else { throw ListenerSuppressionError.changedSource }
                found[episode.persistentModelID] = episode
            }
        }
        return Array(found.values)
    }

    private func discoverySuppressionProjection(_ episode: Episode) -> EpisodeDiscoverySuppressionReceipt.Row {
        .init(episodeID: episode.persistentModelID, feedURL: episode.podcastUrl ?? "",
              episodeGUID: episode.guid, audioURL: episode.audioUrl,
              ownerKey: episode.pendingDiscoveryOwnerKey, data: episode.pendingDiscoveryData)
    }

    /// Revalidate exact episode identity and action disposition immediately before an automatic effect.
    func validatePendingEpisodeWork(_ snapshots: [PendingEpisodeWorkSnapshot],
                                    action: PendingEpisodeWorkAction) async -> Bool {
        guard !Task.isCancelled, !snapshots.isEmpty, snapshots.count <= 100, storeHealthCheck() else { return false }
        let reader = makeDiscoveryContext()
        do {
            for snapshot in snapshots {
                guard let episode = try discoveryEpisode(snapshot.episodeID, in: reader),
                      let work = decodeDiscoveryWork(episode), work.eventID == snapshot.eventID,
                      work.ownerKey == snapshot.ownerKey, episode.pendingDiscoveryOwnerKey == snapshot.ownerKey,
                      episode.podcastUrl == snapshot.feedURL, episode.guid == snapshot.episodeGUID,
                      episode.audioUrl == snapshot.queueItem?.audioUrl, !episode.isPlayed, !episode.isStale,
                      !episode.isInteracted || work.automaticQueueIntent == work.eventID else { return false }
                switch action {
                case .queue: guard work.queue == .pending else { return false }
                case .download: guard work.download == .pending else { return false }
                }
            }
            return true
        } catch { return false }
    }

    /// Attribute an automatic queue interaction to its discovery before publishing either effect.
    func prepareAutomaticQueueIntents(_ snapshots: [PendingEpisodeWorkSnapshot]) async -> Bool {
        guard !Task.isCancelled, storeHealthCheck() else { return false }
        let writer = makeDiscoveryContext()
        do {
            for snapshot in snapshots {
                guard let episode = try discoveryEpisode(snapshot.episodeID, in: writer),
                      var work = decodeDiscoveryWork(episode), work.eventID == snapshot.eventID,
                      work.ownerKey == snapshot.ownerKey, work.queue == .pending,
                      episode.podcastUrl == snapshot.feedURL, episode.guid == snapshot.episodeGUID,
                      episode.audioUrl == snapshot.queueItem?.audioUrl else {
                    writer.rollback()
                    logger.info("Automatic queue intent rejected: discovery no longer belongs to this pending event")
                    return false
                }
                if work.automaticQueueIntent != work.eventID {
                    work.automaticQueueIntent = work.eventID
                    episode.pendingDiscoveryData = try JSONEncoder().encode(work)
                }
            }
            return commitDiscoveryChanges(writer)
        } catch {
            writer.rollback()
            logger.error("Could not prepare automatic queue intent — rolled back: \(error.localizedDescription)")
            return false
        }
    }

    /// Suppress every pending discovery for one exact feed and owner in one guarded write.
    /// Rechecking the complete set after suspension rejects arrivals and edits, never a 100-row prefix.
    func suppressPendingEpisodeWork(feedURL: String, ownerKey: String) async -> EpisodeDiscoverySuppressionReceipt? {
        guard !Task.isCancelled, storeHealthCheck() else { return nil }
        do {
            let beforeRows = try pendingDiscoveryEpisodes(feedURL: feedURL, ownerKey: ownerKey, in: makeDiscoveryContext())
            let before = Dictionary(uniqueKeysWithValues: beforeRows.map { ($0.persistentModelID, discoverySuppressionProjection($0)) })
            if let discoverySuppressionWillCommit { await discoverySuppressionWillCommit() }
            guard !Task.isCancelled, storeHealthCheck() else { return nil }
            let writer = makeDiscoveryContext()
            let rows = try pendingDiscoveryEpisodes(feedURL: feedURL, ownerKey: ownerKey, in: writer)
            let current = Dictionary(uniqueKeysWithValues: rows.map { ($0.persistentModelID, discoverySuppressionProjection($0)) })
            guard current == before else {
                writer.rollback()
                logger.info("Feed listener suppression rejected a changed complete event set")
                return nil
            }
            for episode in rows {
                guard var work = decodeDiscoveryWork(episode), work.ownerKey == ownerKey else {
                    writer.rollback()
                    return nil
                }
                if work.queue == .pending { work.queue = .suppressed }
                if work.download == .pending { work.download = .suppressed }
                if work.notification == .pending {
                    work.notificationSuppressedByListener = true
                }
                work.automaticQueueIntent = nil
                episode.pendingDiscoveryData = try JSONEncoder().encode(work)
            }
            guard commitDiscoveryChanges(writer) else { return nil }
            return EpisodeDiscoverySuppressionReceipt(rows: rows.map(discoverySuppressionProjection))
        } catch {
            logger.error("Could not suppress feed discovery work: \(error.localizedDescription)")
            return nil
        }
    }

    private func pendingDiscoveryEpisodes(feedURL: String, ownerKey: String, in context: ModelContext) throws -> [Episode] {
        let feed = feedURL
        let owner = ownerKey
        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate {
            $0.pendingDiscoveryOwnerKey == owner && $0.pendingDiscoveryData != nil && $0.podcast?.url == feed
        })
        return try context.fetch(descriptor)
    }

    private func makeDiscoveryContext() -> ModelContext {
        let fresh = ModelContext(container)
        fresh.autosaveEnabled = false
        fresh.applyObjectTrumpMergePolicy()
        return fresh
    }

    private func discoveryEpisode(_ episodeID: PersistentIdentifier, in context: ModelContext) throws -> Episode? {
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.persistentModelID == episodeID })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    private func decodeDiscoveryWork(_ episode: Episode) -> PendingEpisodeWork? {
        guard let data = episode.pendingDiscoveryData,
              let work = try? JSONDecoder().decode(PendingEpisodeWork.self, from: data),
              work.version == 1, work.ownerKey == episode.pendingDiscoveryOwnerKey else {
            logger.warning("Skipped unreadable or mismatched pending discovery payload")
            return nil
        }
        return work
    }

    private func commitDiscoveryChanges(_ writer: ModelContext) -> Bool {
        guard !Task.isCancelled else {
            writer.rollback()
            logger.info("Discovery persistence cancelled before its guarded save")
            return false
        }
        guard writer.hasChanges else { return true }
        let saved = writer.guardedSave(storeURL: storeURL)
        if !saved {
            writer.rollback()
            logger.warning("Discovery persistence failed or was declined — rolled back")
        }
        return saved
    }

    // MARK: - Subscription Persistence

    /// Insert podcasts + episodes with dedup-by-URL guard.
    ///
    /// Returns URLs actually inserted (dedup skips excluded).
    /// Ported from `PodcastManager.persistPodcastFromSync`.
    func persistNewPodcasts(_ payloads: [NewPodcastPayload]) async -> [String] {
        guard !Task.isCancelled else {
            logger.info("persistNewPodcasts cancelled — skipping")
            return []
        }

        var insertedUrls: [String] = []

        for payload in payloads {
            // Dedup guard: skip if already in store
            let url = payload.url
            let descriptor = FetchDescriptor<Podcast>(predicate: #Predicate { $0.url == url })
            if let existing = try? context.fetch(descriptor), !existing.isEmpty {
                logger.debug("persistNewPodcasts: skipping duplicate URL: \(url)")
                continue
            }

            let podcast = Podcast(
                url: payload.url,
                title: payload.parsed.title,
                podcastDescription: payload.parsed.description,
                logoUrl: payload.parsed.logoUrl,
                website: payload.parsed.website,
                author: payload.parsed.author,
                requiresAuth: payload.feedUsername != nil
            )
            podcast.sortOrder = payload.sortOrder
            podcast.feedUsername = payload.feedUsername

            FeedMetadataMapper.apply(payload.parsed, to: podcast)

            // Set markedPlayedBefore to now so we don't flood the queue with back catalog
            podcast.effectiveSettings.markedPlayedBefore = Date()

            context.insert(podcast)

            for ep in payload.episodes {
                let episode = Episode(
                    guid: ep.guid,
                    title: ep.title,
                    episodeDescription: ep.description,
                    audioUrl: ep.audioUrl,
                    pubDate: ep.pubDate,
                    imageUrl: ep.imageUrl,
                    durationSeconds: ep.durationSeconds,
                    link: ep.link,
                    chaptersUrl: ep.chaptersUrl,
                    transcriptUrl: ep.transcriptUrl,
                    podcast: podcast
                )
                FeedMetadataMapper.apply(ep, to: episode)
                context.insert(episode)
            }

            insertedUrls.append(payload.url)
            logger.info("Persisted from sync (background): \(payload.parsed.title) with \(payload.episodes.count) episodes")
        }

        if !insertedUrls.isEmpty, !save() {
            // `save()` can be skipped rather than attempted (no background time), and then every insert above stays
            // registered on this actor's long-lived context to commit with the next save that succeeds. Roll back, as
            // `applyFeedResults` does, so that what is reported matches what is stored.
            context.rollback()
            logger.error("persistNewPodcasts: the save was declined; rolled back \(insertedUrls.count) show(s)")
            return []
        }

        return insertedUrls
    }

    /// Whether any profile's row for this feed exists in the store.
    func hasPodcast(url: String) -> Bool {
        let descriptor = FetchDescriptor<Podcast>(predicate: #Predicate { $0.url == url })
        do {
            return try context.fetchCount(descriptor) > 0
        } catch {
            logger.error("hasPodcast: the store couldn't be read: \(error.localizedDescription)")
            return false
        }
    }

    /// Delete podcasts by URL (cascade removes episodes via SwiftData relationship).
    ///
    /// - Returns: `false` when the delete did not happen: the podcasts could not be read, or the save was declined and
    ///   rolled back. `true` when it was saved, or when there was nothing to delete.
    @discardableResult
    func deletePodcasts(urls: [String]) async -> Bool {
        guard !urls.isEmpty else { return true }

        let descriptor = FetchDescriptor<Podcast>()
        guard let podcasts = try? context.fetch(descriptor) else {
            logger.error("Failed to fetch podcasts for deletion")
            return false
        }

        let urlSet = Set(urls)
        var deletedCount = 0
        for podcast in podcasts where urlSet.contains(podcast.url) {
            context.delete(podcast)
            deletedCount += 1
            logger.info("Deleted subscription (server initiated, background): \(podcast.url)")
        }

        if deletedCount > 0, !save() {
            // Same as `persistNewPodcasts`: a skipped save must not leave the deletes to commit later.
            context.rollback()
            logger.error("deletePodcasts: the save was declined; rolled back \(deletedCount) delete(s)")
            return false
        }
        return true
    }

    /// Records for downloads made before records existed.
    ///
    /// An unscoped fetch: it also finds `Episode` rows of podcasts a full-list sync disassociated but kept. Runs on
    /// this actor, never the main thread, and returns values. The first row for a GUID wins, and a row with no audio
    /// URL cannot name a download.
    func downloadRecordSeeds(forGuids guids: [String]) async -> [String: DownloadRecord] {
        guard !guids.isEmpty else { return [:] }
        let guidSet = Set(guids)
        let episodes: [Episode]
        do {
            episodes = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { guidSet.contains($0.guid) }))
        } catch {
            // A throw (SwiftData failing to translate the Set-membership predicate on some OS versions) must not
            // silently name nothing. Log it and filter in memory.
            logger.error("downloadRecordSeeds predicate fetch failed: \(error.localizedDescription) — falling back to an in-memory filter")
            do {
                episodes = try context.fetch(FetchDescriptor<Episode>()).filter { guidSet.contains($0.guid) }
            } catch {
                // The downloads stay unnamed until the next launch's backfill, which asks again.
                logger.error("downloadRecordSeeds fallback fetch failed; no download is named this launch: \(error.localizedDescription)")
                episodes = []
            }
        }
        var seeds: [String: DownloadRecord] = [:]
        for episode in episodes where episode.audioUrl != nil && seeds[episode.guid] == nil {
            seeds[episode.guid] = DownloadRecord(episode: episode)
        }
        return seeds
    }

    /// Each episode's audio address and feed, for the hidden and starred episodes a Vault → YourPods promotion hands
    /// to the first sync's drain. Runs on this actor, never the main thread, and returns values. Every row of a GUID, in no
    /// particular order, because two shows can share one; a GUID with no row is left out.
    func episodeAddresses(forGuids guids: [String]) async -> [String: [EpisodeAddress]] {
        guard !guids.isEmpty else { return [:] }
        let guidSet = Set(guids)
        let episodes: [Episode]
        do {
            episodes = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { guidSet.contains($0.guid) }))
        } catch {
            // As in `downloadRecordSeeds`: a predicate SwiftData can't translate falls back to an in-memory filter.
            logger.error("episodeAddresses predicate fetch failed: \(error.localizedDescription) — falling back to an in-memory filter")
            do {
                episodes = try context.fetch(FetchDescriptor<Episode>()).filter { guidSet.contains($0.guid) }
            } catch {
                logger.error("episodeAddresses fallback fetch failed; the promotion hands over no hidden or starred episodes: \(error.localizedDescription)")
                episodes = []
            }
        }
        var addresses: [String: [EpisodeAddress]] = [:]
        for episode in episodes {
            addresses[episode.guid, default: []].append(EpisodeAddress(audioUrl: episode.audioUrl, podcastUrl: episode.podcastUrl))
        }
        return addresses
    }
}

extension SyncStore {
    /// Every episode this device holds as played whose show is one of `feeds`, as values, for "Move my library to YourPods":
    /// the history it uploads says `completed: true` exactly for these. Read only, on this actor, never
    /// the main thread. Nil when the store could not be read, which the move treats as a failed upload rather than "nothing is
    /// played": that would send every finished episode up as unplayed.
    func playedEpisodes(inFeeds feeds: Set<String>) async -> [PlayedEpisodeAddress]? {
        guard !feeds.isEmpty else { return [] }
        let rows: [Episode]
        do {
            rows = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.isPlayed == true }))
        } catch {
            logger.error("playedEpisodes fetch failed; the library move stops: \(error.localizedDescription)")
            return nil
        }
        return rows.compactMap { row in
            guard let feed = row.podcastUrl, feeds.contains(feed) else { return nil }
            return PlayedEpisodeAddress(guid: row.guid, audioUrl: row.audioUrl, podcastUrl: feed)
        }
    }
}

/// A played episode of a moved library (`SyncStore.playedEpisodes(inFeeds:)`).
struct PlayedEpisodeAddress: Sendable, Hashable {
    let guid: String
    let audioUrl: String?
    let podcastUrl: String
}

/// Where an episode is on the wire: its audio address and its show's feed (`SyncStore.episodeAddresses`).
struct EpisodeAddress: Sendable {
    let audioUrl: String?
    let podcastUrl: String?
}

// MARK: - Result Types

/// Sendable outcome from `SyncStore.applyEpisodeActions`.
struct EpisodeActionApplyOutcome: Sendable {
    let conflicts: [SyncConflict]
    let updatedCount: Int
    let saveCount: Int
    let newlyPlayedGuids: [String]
    /// Actions for episodes that were excluded from the background write because they
    /// were the live now-playing episode when their podcast was processed. The main
    /// actor applies these (it owns playback state, serialized with the progress timer).
    /// An array — a mid-loop episode switch can exclude more than one episode per cycle.
    let skippedActionsForPlayingEpisodes: [EpisodeAction]

    static let empty = EpisodeActionApplyOutcome(
        conflicts: [], updatedCount: 0, saveCount: 0, newlyPlayedGuids: [],
        skippedActionsForPlayingEpisodes: []
    )
}

/// Sendable outcome from `SyncStore.applyFeedResults`.
struct FeedApplyOutcome: Sendable {
    let newEpisodeGuids: [String]
    let urlMigrations: [FeedURLMigration]

    /// False when nothing in the batch reached disk — the task was cancelled, the store
    /// failed its health probe, the podcast fetch threw, or the commit itself failed.
    ///
    /// The caller needs to know, because `RSSService` has already recorded the ETag for
    /// every feed in the batch. Left alone, those feeds answer 304 on the next refresh,
    /// `fetchFeed` returns `nil`, the caller reads that as "unchanged", and the episodes
    /// that were fetched but never saved are never seen again.
    var persisted: Bool = true

    static let empty = FeedApplyOutcome(newEpisodeGuids: [], urlMigrations: [], persisted: false)
}

/// A feed URL migration detected during feed apply.
struct FeedURLMigration: Sendable {
    let oldUrl: String
    let newUrl: String
}

/// Payload for inserting a new podcast from sync.
/// sortOrder is snapshotted on main to avoid reading subscriptions.count inside the actor.
struct NewPodcastPayload: Sendable {
    let url: String
    let parsed: ParsedPodcast
    let episodes: [ParsedEpisode]
    let sortOrder: Int
    /// The username of a protected feed: the row is marked `requiresAuth`. The password is in the Keychain.
    var feedUsername: String? = nil
}

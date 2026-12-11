import Foundation
import os

/// Sync orchestrator for YourPods Pro (and YourPods Sync free) profiles.
///
/// Holds a `SyncClient` that is expected to be a `YourPodsProClient` at runtime.
/// The concrete type is checked internally for Pro-only operations (settings,
/// stats, groups), but the protocol typing allows testability with spy clients.
///
/// Runs all sync steps: settings → subscriptions → episode actions → RSS refresh →
/// auto-queue/download → stats → groups → queue.
struct ProSyncOrchestrator: SyncOrchestrator {
    let client: any SyncClient
    private let logger = Logger(subsystem: "com.yourpods", category: "sync.pro")

    func sync(
        podcastManager: PodcastManager,
        playerManager: PlayerManager,
        downloadManager: DownloadManager,
        settingsManager: SettingsManager,
        conflictStrategy: SyncStrategy,
        isBackground: Bool
    ) async -> [SyncConflict] {
        // The settings base is claimed for the active account before any step reads the strategy:
        // a switch detected here has put the device back on the default strategy, and this whole sync, the
        // steps that were handed the caller's strategy included, settles conflicts by it.
        var conflictStrategy = conflictStrategy
        if let profile = settingsManager.activeProfile, profile.profileType == .yourpodsPro,
           settingsManager.claimSettingsBaseAtSyncStart(profileName: profile.proProfileName) {
            conflictStrategy = settingsManager.syncConflictStrategy
        }
        // The account that is active as this sync starts, which is the account the `client` this orchestrator holds was made for.
        // The Ultra done marks are replayed only while it is still the active one at the drain: the cycle runs for minutes, and a
        // switch meanwhile would otherwise send the new account's marks through the old account's client.
        let ultraAccountAtStart = playerManager.ultraPlayedOutbox?.activeAccount
        // The owed Ultra votes follow the same rule, bound to the votes' own outbox: a Pro account may have owed votes and no
        // done-mark outbox, or the reverse, so neither outbox's account stands in for the other's.
        let ultraVoteAccountAtStart = playerManager.ultraVoteOutbox?.activeAccount
        // The profile that is active as this sync starts. A switch mid-sync must not push one profile's translation records through
        // another's client.
        let translationBindingAtStart = settingsManager.activeProfile?.id
        // The listening-stats buffer and the client that uploads it, resolved as one pair from the profile that is active as
        // this sync starts. The stats step sends only while that pair is still the active one (`PlayerManager.uploadStats`).
        let statsBindingAtStart = playerManager.statsUploadBinding(for: client)
        // The account the saved lists sync with: the one active as this sync starts, the account the `client`'s token names. Its
        // key is the active profile's server host and the Firebase UID signed in, not the email. The lists step applies
        // nothing once another is active (a device's lists go to the account it changes to, at that
        // account's own sync).
        let savedListAccountAtStart = playerManager.savedListEngine?.accountKey(for: settingsManager.activeProfile)
        // A 429 set a pause (its Retry-After): every server step of this cycle would be another 429 into the
        // household's empty per-IP bucket. Only the local half runs, the same one a refused subscription pull leaves,
        // and the cycle does not count as completed. Every queued entry stays queued for the first cycle after it.
        let pausedSeconds = podcastManager.syncBackoff.remaining()
        if pausedSeconds > 0 {
            podcastManager.skipServerHalfForRateLimit(remaining: pausedSeconds)
            await refreshLibraryWithoutTheServer(
                podcastManager: podcastManager, playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, logLabel: isBackground ? "Pro sync (bg)" : "Pro sync",
                reason: "a 429's Retry-After is still running")
            return []
        }
        // Whether this profile still owes its one-time hidden re-read, asked before the pull below commits a cursor: a
        // profile with none is reading the account whole anyway and is marked done here. Only a YourPods client has the
        // rows to re-read.
        //
        // Foreground only: a background sync neither plans nor walks it, and leaves its keys as they are. The walk
        // resolves up to 20 pages of rows and may fault the whole library on the main actor, the exposure a background
        // refresh must not have (0x8BADF00D), and a one-time repair gains nothing by running there.
        let hiddenRereadPlan = client is YourPodsProClient && !isBackground
            ? podcastManager.episodeActionSync.planHiddenReread(binding: EpisodeDiscoveryOwner.key(
                profile: settingsManager.activeProfile, activeProfileID: settingsManager.activeProfileId))
            : nil
        if isBackground {
            return await syncBackground(
                podcastManager: podcastManager,
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                conflictStrategy: conflictStrategy,
                ultraAccountAtStart: ultraAccountAtStart,
                ultraVoteAccountAtStart: ultraVoteAccountAtStart,
                translationBindingAtStart: translationBindingAtStart,
                statsBindingAtStart: statsBindingAtStart,
                savedListAccountAtStart: savedListAccountAtStart
            )
        } else {
            return await syncForeground(
                podcastManager: podcastManager,
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                conflictStrategy: conflictStrategy,
                ultraAccountAtStart: ultraAccountAtStart,
                ultraVoteAccountAtStart: ultraVoteAccountAtStart,
                translationBindingAtStart: translationBindingAtStart,
                statsBindingAtStart: statsBindingAtStart,
                savedListAccountAtStart: savedListAccountAtStart,
                hiddenRereadPlan: hiddenRereadPlan
            )
        }
    }

    // MARK: - Foreground Sync


    // MARK: - Background Sync (reordered for BGTask time budget)

    /// Background sync: episode actions → saved lists → queue → Ultra done marks and votes → settings → subscriptions → RSS.
    /// Prioritizes high-value data (resume position, cross-device handoff) because
    /// BGTask gives ~30s and RSS refresh alone can consume most of that.
    private func syncBackground(
        podcastManager: PodcastManager,
        playerManager: PlayerManager,
        downloadManager: DownloadManager,
        settingsManager: SettingsManager,
        conflictStrategy: SyncStrategy,
        ultraAccountAtStart: String?,
        ultraVoteAccountAtStart: String?,
        translationBindingAtStart: String?,
        statsBindingAtStart: PlayerManager.StatsUploadBinding?,
        savedListAccountAtStart: String?
    ) async -> [SyncConflict] {
        logger.info("Pro sync: starting (background — prioritizing episode actions + queue)")

        // ── Priority 1: Episode actions (resume position) ──────────────
        var conflicts: [SyncConflict] = []
        var window = EpisodeActionSyncService.PulledWindow.empty
        do {
            // Incremental pull (force: false) from the persisted cursor. A full
            // re-pull (since=0) on every sync re-fetches + re-applies the entire
            // history, blowing the iOS disk-write budget and stranding the sync in
            // a never-completes loop — see GPodderSyncOrchestrator, which is incremental.
            conflicts = try await podcastManager.syncEpisodeActions(force: false, strategy: conflictStrategy)
            window = podcastManager.episodeActionSync.lastPulledWindow
        } catch {
            if Task.isCancelled || error.isCancellationError {
                logger.info("Pro sync (bg): episode action sync cancelled — stopping")
                return conflicts
            }
            logger.error("Pro sync (bg): episode action sync failed: \(error.localizedDescription)")
            podcastManager.lastSyncError = error.localizedDescription
            conflicts = await podcastManager.applyEpisodeActionsAsync(strategy: conflictStrategy)
        }

        guard !Task.isCancelled else {
            logger.info("Pro sync (bg): cancelled — stopping after episode actions")
            return conflicts
        }

        // Apply this window's side-channels and commit the delta cursor — but only
        // if every channel with changes actually persisted. Shared with the
        // foreground path so the two cannot diverge.
        let firstPageCommitted = await applyPulledWindowAndCommitCursor(
            window: window,
            podcastManager: podcastManager,
            playerManager: playerManager,
            logLabel: "Pro sync (bg)"
        )

        // Drain any additional pages the server reported via hasMore —
        // bounded, cancellation-gated, committing per page. Runs even in the
        // tighter BGTask budget: each page is cheap relative to RSS refresh,
        // and the loop exits immediately on cancellation between pages.
        let drainedWindows = await drainAdditionalDeltaPages(
            after: window,
            firstPageCommitted: firstPageCommitted,
            podcastManager: podcastManager,
            playerManager: playerManager,
            conflictStrategy: conflictStrategy,
            conflicts: &conflicts,
            logLabel: "Pro sync (bg)"
        )
        // The windows this cycle acknowledged, for the episodes the refresh below inserts (Priority 5).
        let committedWindows = (firstPageCommitted ? [window] : []) + drainedWindows

        // ── Priority 2: Saved lists, then the queue (cross-device handoff) ──────────────
        // The list writes go before the queue push. The step's work is bounded by the lists that changed.
        guard !Task.isCancelled else {
            logger.info("Pro sync (bg): cancelled — stopping before saved lists")
            return conflicts
        }

        await syncSavedLists(playerManager: playerManager, settingsManager: settingsManager,
                             bindingAtStart: translationBindingAtStart, accountAtStart: savedListAccountAtStart)

        guard !Task.isCancelled else {
            logger.info("Pro sync (bg): cancelled — stopping before queue sync")
            return conflicts
        }

        let queueConflicts = await playerManager.syncQueueWithServer()
        conflicts.append(contentsOf: queueConflicts)

        // ── Priority 2b: Ultra done marks and votes ────────────────
        // Tiny idempotent requests, so they go early in a ~30 s budget rather than behind the RSS refresh. Best-effort:
        // they send nothing while the Ultra flag is off (a background launch may run before the session has enabled it).
        guard !Task.isCancelled else {
            logger.info("Pro sync (bg): cancelled — stopping before Ultra done marks")
            return conflicts
        }

        await drainUltraDoneMarks(playerManager: playerManager, accountAtStart: ultraAccountAtStart)
        await drainUltraVotes(playerManager: playerManager, accountAtStart: ultraVoteAccountAtStart)

        // ── Priority 3: Playback state reconciliation ──────────────────
        guard !Task.isCancelled else {
            logger.info("Pro sync (bg): cancelled — stopping before playback reconciliation")
            return conflicts
        }

        // Unified with the foreground path: read → clear finished → guarded push
        // → reconcile (clear-before-push prevents now-playing resurrection).
        await syncPlaybackChain(playerManager: playerManager, podcastManager: podcastManager)

        // ── Priority 4: Settings sync ──────────────────────────────────
        guard !Task.isCancelled else {
            logger.info("Pro sync (bg): cancelled — stopping before settings sync")
            return conflicts
        }

        // Unified with the foreground path: pull → three-way merge → sparse push
        // (shared helper, so bg and fg conflict-resolution can never diverge).
        await reconcileGlobalProfileSettings(settingsManager: settingsManager)

        // ── Priority 5: Subscription sync + RSS refresh (large, lower urgency) ──
        guard !Task.isCancelled else {
            logger.info("Pro sync (bg): cancelled — stopping before subscription sync")
            return conflicts
        }

        let authFailed = await podcastManager.syncSubscriptionsWithRecovery()
        if authFailed {
            await refreshLibraryWithoutTheServer(
                podcastManager: podcastManager, playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, logLabel: "Pro sync (bg)")
            return conflicts
        }

        guard !Task.isCancelled else {
            logger.info("Pro sync (bg): cancelled — stopping before RSS refresh")
            return conflicts
        }

        let newEpisodes = await podcastManager.refreshAllFeeds()

        guard !Task.isCancelled else {
            logger.info("Pro sync (bg): cancelled — stopping before auto-queue/download")
            return conflicts
        }

        // This order pulled, applied and committed its windows before the refresh (the BGTask budget), so a position or
        // a completion for an episode the refresh has just inserted found no row. The cursor is already past them and,
        // on Pro, completion is never re-derived from position: without this the episode stays
        // unplayed for good and is auto-queued below. Local only: no request, and nothing is acknowledged here.
        // Residual: the cursor is already committed, so a completion is still lost, for an episode not yet inserted
        // when its window was applied, whenever this re-apply does not land it:
        // - the run is cancelled between a window's commit and this point;
        // - the auth-failed branch above (`refreshLibraryWithoutTheServer`) refreshes and returns with no re-apply;
        // - the episode's feed fails this cycle and inserts it on a later one, when these windows are gone;
        // - the save below fails (store unhealthy): the mark stays in memory only, logged, and is not kept for the
        //   next cycle.
        podcastManager.applyPositionsToNewEpisodes(newEpisodes)
        let lateCompletions = Self.completionsToReapply(from: committedWindows, to: newEpisodes)
        if !lateCompletions.isEmpty {
            if podcastManager.episodeActionSync.applyCompletedChanges(lateCompletions, pulledAt: window.pulledAt) {
                logger.info("Pro sync (bg): applied \(lateCompletions.count) completion(s) from this cycle's window(s) to episodes the refresh inserted")
            } else {
                logger.error("Pro sync (bg): \(lateCompletions.count) completion(s) for episodes the refresh inserted were not saved (cancelled or store unhealthy) — their cursor is already committed, so they are not re-delivered")
            }
        }

        await podcastManager.processNewEpisodes(
            newEpisodes,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager
        )

        // ── Priority 6: Stats + groups (lowest urgency) ────────────────
        guard !Task.isCancelled else {
            logger.info("Pro sync (bg): cancelled — stopping before stats/groups")
            return conflicts
        }

        if let proClient = client as? YourPodsProClient,
           let activeProfile = settingsManager.activeProfile,
           activeProfile.profileType == .yourpodsPro {
            // The groups binding (wire name, local id and account) is read on the same side of the stats await:
            // a profile switch during the upload must not pair one profile's wire name with another's local id.
            let profileName = activeProfile.proProfileName
            let localProfileId = settingsManager.activeProfileId ?? "global"
            let account = settingsManager.activeSyncAccount
            if let statsBindingAtStart { await playerManager.uploadStats(statsBindingAtStart) }
            await podcastManager.syncGroupsPushThenPull(
            profileName: profileName,
            localProfileId: localProfileId,
            account: account,
            client: proClient
        )
        }

        // ── Priority 7: Annotation sync (notes) ────────────────────────
        guard !Task.isCancelled else {
            logger.info("Pro sync (bg): cancelled — stopping before annotation sync")
            return conflicts
        }

        await syncAnnotations(
            podcastManager: podcastManager,
            settingsManager: settingsManager,
            bindingAtStart: translationBindingAtStart
        )

        // ── Priority 8: Translations ──────────────────────────────
        guard !Task.isCancelled else {
            logger.info("Pro sync (bg): cancelled — stopping before translations")
            return conflicts
        }

        await syncTranslations(
            library: podcastManager.translations,
            settingsManager: settingsManager,
            bindingAtStart: translationBindingAtStart
        )

        // The one-time hidden re-read does not run here: it is a foreground step (see `sync`).

        logger.info("Pro sync (bg): complete")
        return conflicts
    }

    /// Foreground sync: (settings ∥ subscriptions) → episode actions → Up Next apply →
    /// RSS → window apply + cursor → auto-queue → (playback chain ∥ stats/groups) → saved lists → queue.
    /// Uses `async let` to overlap independent network waits.
    private func syncForeground(
        podcastManager: PodcastManager,
        playerManager: PlayerManager,
        downloadManager: DownloadManager,
        settingsManager: SettingsManager,
        conflictStrategy: SyncStrategy,
        ultraAccountAtStart: String?,
        ultraVoteAccountAtStart: String?,
        translationBindingAtStart: String?,
        statsBindingAtStart: PlayerManager.StatsUploadBinding?,
        savedListAccountAtStart: String?,
        hiddenRereadPlan: EpisodeActionSyncService.HiddenRereadPlan?
    ) async -> [SyncConflict] {
        logger.info("Pro sync: starting (foreground)")

        // ── Group A: Settings ∥ Subscriptions ──────────────────────────
        // Profile/podcast settings and subscription sync are independent:
        // settings touch SettingsManager + API; subscriptions touch
        // PodcastManager subscription list + API. Both run on @MainActor
        // so local mutations are serial; only the network waits overlap.

        async let settingsResult: Void = syncSettings(
            settingsManager: settingsManager,
            podcastManager: podcastManager
        )
        async let subsResult: Bool = podcastManager.syncSubscriptionsWithRecovery()

        // Await both — settings is fire-and-forget (errors logged internally),
        // subscriptions can signal auth failure.
        _ = await settingsResult
        let authFailed = await subsResult

        if authFailed {
            await refreshLibraryWithoutTheServer(
                podcastManager: podcastManager, playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, logLabel: "Pro sync")
            return []
        }

        // Step gates: once the task is cancelled (BGTask expiration, app
        // backgrounding), no further step may start — later steps open SQLite
        // write transactions, and a write straddling suspension is killed
        // with 0xDEAD10CC.
        guard !Task.isCancelled else {
            logger.info("Pro sync: cancelled — stopping before episode action sync")
            return []
        }

        // Step 3: Episode action sync — BEFORE the feed refresh. It is one cheap request;
        // RSS is the slow part of the cycle. Pulled after RSS, an episode finished on the
        // web stayed in Up Next for the whole refresh, and a new episode already finished
        // elsewhere was auto-queued before its completion arrived.
        var conflicts: [SyncConflict] = []
        var window = EpisodeActionSyncService.PulledWindow.empty
        var pulled = false
        do {
            // Incremental pull (force: false) from the persisted cursor — same
            // anti-thrash reasoning as the background path above.
            conflicts = try await podcastManager.syncEpisodeActions(force: false, strategy: conflictStrategy)
            window = podcastManager.episodeActionSync.lastPulledWindow
            pulled = true
        } catch {
            if Task.isCancelled || error.isCancellationError {
                logger.info("Pro sync: episode action sync cancelled — stopping")
                return conflicts
            }
            logger.error("Pro sync: episode action sync failed: \(error.localizedDescription)")
            podcastManager.lastSyncError = error.localizedDescription
            conflicts = await podcastManager.applyEpisodeActionsAsync(strategy: conflictStrategy)
        }

        guard !Task.isCancelled else {
            logger.info("Pro sync: cancelled — stopping before RSS refresh")
            return conflicts
        }

        // Step 3b: the window's completes and un-completes land on Up Next, and finished
        // episodes leave it, before the refresh — the launch pull's bounded step. The whole
        // window is applied, and its cursor committed, after the refresh (Step 5e): a
        // completion for an episode the refresh has yet to insert must not be acknowledged
        // unapplied.
        if pulled {
            playerManager.applyPulledWindowToUpNext(window)
        }

        // Step 4: Refresh RSS feeds (depends on subscription list from Group A)
        let newEpisodes = await podcastManager.refreshAllFeeds()

        guard !Task.isCancelled else {
            logger.info("Pro sync: cancelled — stopping before applying the pulled window")
            return conflicts
        }

        // The pull's position apply ran before the refresh inserted these rows.
        podcastManager.applyPositionsToNewEpisodes(newEpisodes)

        // Step 5e: Apply this window's side-channels and commit the delta cursor —
        // but only if every channel with changes actually persisted. Shared
        // with the background path so the two cannot diverge. A re-add made during the
        // refresh is a relisten newer than this window, so the window does not re-mark it
        // played (`relistenSupersedesWindow`).
        let firstPageCommitted = await applyPulledWindowAndCommitCursor(
            window: window,
            podcastManager: podcastManager,
            playerManager: playerManager,
            logLabel: "Pro sync"
        )

        // Step 5e.4: Drain any additional pages the server reported via
        // hasMore — bounded, cancellation-gated, committing per page.
        await drainAdditionalDeltaPages(
            after: window,
            firstPageCommitted: firstPageCommitted,
            podcastManager: podcastManager,
            playerManager: playerManager,
            conflictStrategy: conflictStrategy,
            conflicts: &conflicts,
            logLabel: "Pro sync"
        )

        // Step 5e.4b: the one-time hidden re-read, after this cycle's own windows have applied
        // their hidden changes. Hidden-only, bounded per cycle, a no-op once the profile is done. Foreground only.
        await rereadHiddenFlagsOnce(plan: hiddenRereadPlan, podcastManager: podcastManager,
                                    playerManager: playerManager, logLabel: "Pro sync")

        guard !Task.isCancelled else {
            logger.info("Pro sync: cancelled — stopping before auto-queue/download")
            return conflicts
        }

        // Step 5e.5: Auto-queue + auto-download new episodes — after the window, so one
        // already finished elsewhere is played by now and skipped (the background order).
        await podcastManager.processNewEpisodes(
            newEpisodes,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager
        )

        guard !Task.isCancelled else {
            logger.info("Pro sync: cancelled — stopping before server conflicts")
            return conflicts
        }

        // Step 5f: Fetch server-side conflicts
        // Server conflicts are canonical — they track resolutions across devices.
        if let proClient = client as? YourPodsProClient {
            do {
                let serverConflicts = try await proClient.getSyncConflicts()

                // Position conflicts: dedup against locally-detected conflicts by the
                // episode's audio URL (the server keys by `episodeUrl`, which equals
                // the local SyncConflict.audioUrl). Keying on GUID here silently failed.
                let newServerConflicts = Self.mergedServerPositionConflicts(
                    local: conflicts, server: serverConflicts.conflicts
                )
                conflicts.append(contentsOf: newServerConflicts)

                // URL rewrites: surface only when the user wants prompts (.ask) and
                // dedup by oldUrl — respect syncConflictStrategy in all code paths.
                //
                // The handler already splits rewrites into their own array,
                // strips its internal `"url_rewrite:"` prefix and marshals
                // `oldUrl`/`newUrl` — so there is nothing to un-prefix here.
                // Re-stripping a prefix that is no longer there was harmless, but
                // reading these off `episodeUrl`/`podcastUrl` was not: those keys
                // are absent from a rewrite, so the array could not decode.
                let rewrites = serverConflicts.urlRewrites.map { rewrite -> URLRewriteConflict in
                    URLRewriteConflict(
                        oldUrl: rewrite.oldUrl,
                        newUrl: rewrite.newUrl,
                        podcastTitle: nil,
                        artworkUrl: nil
                    )
                }
                playerManager.deliverUrlRewrites(rewrites, strategy: conflictStrategy)

                if serverConflicts.total > 0 {
                    logger.info("Pro sync: fetched \(serverConflicts.total) server conflicts (\(newServerConflicts.count) new position, \(serverConflicts.urlRewrites.count) URL rewrites)")
                }
            } catch {
                // Non-fatal — local conflict detection still works
                logger.error("Pro sync: failed to fetch server conflicts: \(error.localizedDescription)")
            }
        }

        guard !Task.isCancelled else {
            logger.info("Pro sync: cancelled — stopping before playback/stats sync")
            return conflicts
        }

        // ── Group B: Playback chain ∥ Stats/groups ─────────────────────
        // Playback reconciliation (5b-5d) and stats/groups upload (6) are
        // independent — different server endpoints, different local data.
        async let playbackResult: Void = syncPlaybackChain(
            playerManager: playerManager,
            podcastManager: podcastManager
        )
        async let statsResult: Void = syncStatsAndGroups(
            playerManager: playerManager,
            podcastManager: podcastManager,
            settingsManager: settingsManager,
            statsBinding: statsBindingAtStart
        )

        _ = await (playbackResult, statsResult)

        guard !Task.isCancelled else {
            logger.info("Pro sync: cancelled — stopping before saved lists")
            return conflicts
        }

        // Step 6b: Saved lists — their writes go before the queue push.
        await syncSavedLists(playerManager: playerManager, settingsManager: settingsManager,
                             bindingAtStart: translationBindingAtStart, accountAtStart: savedListAccountAtStart)

        guard !Task.isCancelled else {
            logger.info("Pro sync: cancelled — stopping before queue sync")
            return conflicts
        }

        // Step 7: Queue sync — pull → merge → push → adopt
        let queueConflicts = await playerManager.syncQueueWithServer()
        conflicts.append(contentsOf: queueConflicts)

        guard !Task.isCancelled else {
            logger.info("Pro sync: cancelled — stopping before annotation sync")
            return conflicts
        }

        // Step 8: Annotation sync (notes) — push dirty → pull delta → apply
        await syncAnnotations(
            podcastManager: podcastManager,
            settingsManager: settingsManager,
            bindingAtStart: translationBindingAtStart
        )

        guard !Task.isCancelled else {
            logger.info("Pro sync: cancelled — stopping before translations")
            return conflicts
        }

        // Step 8b: Translations — pull the delta, then push what this profile made.
        await syncTranslations(
            library: podcastManager.translations,
            settingsManager: settingsManager,
            bindingAtStart: translationBindingAtStart
        )

        guard !Task.isCancelled else {
            logger.info("Pro sync: cancelled — stopping before Ultra done marks")
            return conflicts
        }

        // Step 9: Ultra done marks, then the owed votes. The marks replay the moments and topics played to their end whose post
        // failed; the votes are the thumbs the listener left that did not reach the server.
        // Last, and only on this profile: each is small, and no other profile's sync touches them.
        await drainUltraDoneMarks(playerManager: playerManager, accountAtStart: ultraAccountAtStart)
        await drainUltraVotes(playerManager: playerManager, accountAtStart: ultraVoteAccountAtStart)

        logger.info("Pro sync: complete")
        return conflicts
    }

    // MARK: - Step Helpers

    /// Posts the Ultra done marks a failed post left in the outbox. The client is the one this orchestrator holds, and only a
    /// YourPods client takes `UltraAPI`: with any other the marks simply wait. The outbox checks cancellation before each post,
    /// and sends nothing while Ultra is off. `accountAtStart` is the account that was active when the sync began (nil: none was,
    /// and the marks wait): the drain posts only while it is still the active one, because that is the account the client is for.
    private func drainUltraDoneMarks(playerManager: PlayerManager, accountAtStart: String?) async {
        guard let outbox = playerManager.ultraPlayedOutbox else { return }
        guard let accountAtStart else {
            logger.debug("Pro sync: no account was active when the sync started — the Ultra done marks wait")
            return
        }
        await outbox.drain(using: client as? any UltraAPI, boundTo: accountAtStart)
    }

    /// Sends the Ultra votes the listener still owes. The client is the one this orchestrator holds, and only
    /// a YourPods client takes `UltraVoteAPI`: with any other the votes simply wait. The outbox checks cancellation before each
    /// send, and sends nothing while Ultra is off. `accountAtStart` is the account that was active when the sync began (nil: none
    /// was, and the votes wait): the drain sends only while it is still the active one, because that is the account the client is for.
    private func drainUltraVotes(playerManager: PlayerManager, accountAtStart: String?) async {
        guard let outbox = playerManager.ultraVoteOutbox else { return }
        guard let accountAtStart else {
            logger.debug("Pro sync: no account was active when the sync started — the owed Ultra votes wait")
            return
        }
        await outbox.drain(using: client as? any UltraVoteAPI, boundTo: accountAtStart)
    }

    /// Syncs the device's saved lists ("Playlists") with the account this sync started for: one engine pass
    /// (`SavedListSyncEngine.sync`), which reads the index, merges what moved and pushes the device's edits. It runs before the
    /// queue push, so a list's writes reach the server first.
    ///
    /// Lists sync is Pro in both directions: while `proSyncWritesBlocked` nothing is read or sent, and every edit stays
    /// pending for the first Pro sync. Only a YourPods server profile takes the list routes. `bindingAtStart` and `accountAtStart`
    /// are the profile and the account key (`SavedListAccountKey`) active as this sync began: the step runs only while both
    /// still are, and the pass re-checks them and cancellation after every request, so nothing from this client is applied once
    /// another account is active, a profile switch or another Firebase sign-in alike.
    private func syncSavedLists(
        playerManager: PlayerManager,
        settingsManager: SettingsManager,
        bindingAtStart: String?,
        accountAtStart: String?
    ) async {
        guard let listClient = client as? any SavedListSyncCapable else {
            logger.debug("Pro sync: skipping saved lists — the client takes no list routes")
            return
        }
        guard let activeProfile = settingsManager.activeProfile, activeProfile.profileType == .yourpodsPro else {
            logger.debug("Pro sync: skipping saved lists — no active YourPods profile")
            return
        }
        guard !activeProfile.isLocal else {
            logger.debug("Pro sync: skipping saved lists — the active profile has no server")
            return
        }
        guard activeProfile.id == bindingAtStart else {
            logger.info("Pro sync: skipping saved lists — the active profile changed since this sync started")
            return
        }
        guard !settingsManager.proSyncWritesBlocked else {
            logger.info("Pro sync: saved lists skipped — this account's tier does not include list sync; local edits stay pending until it does")
            return
        }
        guard let engine = playerManager.savedListEngine else {
            logger.debug("Pro sync: skipping saved lists — no saved-list engine")
            return
        }
        guard let accountAtStart else {
            logger.info("Pro sync: skipping saved lists — no account key when the sync started (no Firebase user signed in, or no server host); local edits stay pending")
            return
        }
        await engine.sync(using: listClient, account: accountAtStart, isCurrent: {
            settingsManager.activeProfile?.id == bindingAtStart
                && engine.accountKey(for: settingsManager.activeProfile) == accountAtStart
                && !Task.isCancelled
        })
    }

    /// What still runs after a fatal answer on the subscription pull (401, 403, or "account pending"): the
    /// LOCAL half of the cycle, the Vault tail. Feed refresh, auto-queue, auto-download and notifications need no
    /// account, so a session the server refuses for up to an hour (a web password change revokes the refresh tokens
    /// and the cached ID token is answered 401) must not stop new episodes arriving. Every server step is skipped:
    /// nothing was pulled, so there is no window to apply and no cursor to commit.
    private func refreshLibraryWithoutTheServer(
        podcastManager: PodcastManager,
        playerManager: PlayerManager,
        downloadManager: DownloadManager,
        settingsManager: SettingsManager,
        logLabel: String,
        reason: String = "the server refused the subscription pull"
    ) async {
        logger.info("\(logLabel): \(reason) — skipping the server steps, refreshing the library locally")
        guard !Task.isCancelled else {
            logger.info("\(logLabel): cancelled — stopping before the local feed refresh")
            return
        }
        let newEpisodes = await podcastManager.refreshAllFeeds()
        guard !Task.isCancelled else {
            logger.info("\(logLabel): cancelled — stopping before auto-queue/download")
            return
        }
        await podcastManager.processNewEpisodes(
            newEpisodes,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager
        )
    }

    /// Applies the hidden / favorite / completed / uncompleted side-channels from
    /// the most recently pulled `/playback/recent` window and commits the delta
    /// cursor — but ONLY when every channel that had changes
    /// actually persisted to SwiftData.
    ///
    /// The old code called `commitCursorToken()` unconditionally right after
    /// these applies, regardless of whether they actually saved. Each apply
    /// method skips its `safeSave()` when the sync `Task` is cancelled (a
    /// suspension-kill guard) but still returns normally — so a cancellation
    /// landing during `drainCompletionOutbox`'s network await left the in-memory
    /// mutation unsaved while the cursor still advanced durably to UserDefaults.
    /// Since `/playback/recent` compares the cursor with an exclusive `>`, the
    /// server never resends that window, and the unsaved mutation dies with the
    /// process. Gating the commit on the applies' own return values closes this:
    /// a `guard !Task.isCancelled` immediately before the commit would not have
    /// been enough, because cancellation can arrive between that guard and the
    /// commit call — the return value has no such gap, since it is computed at
    /// the moment the save was (or was not) attempted.
    ///
    /// Discarding a pending cursor token is always safe (see
    /// `EpisodeActionSyncService.pendingCursorToken`): the window is re-delivered
    /// on the next pull and every apply here is idempotent.
    ///
    /// Shared by `syncForeground` and `syncBackground` so they cannot diverge, and
    /// by the page-drain loop, where this same durability guarantee has to hold
    /// per page, not just once per sync cycle.
    ///
    /// Everything here comes from `window`, captured by the caller right after its own
    /// pull with no `await` in between — never from the service's "last fetched" slots.
    /// Those hold whichever pull landed last, and an episode change pulls during the
    /// outbox drain below. Reading them after that await applied half of one window and
    /// committed the other's cursor. A failed pull passes `.empty`: the drains still run,
    /// and nothing is acknowledged.
    ///
    /// - Returns: whether the cursor may be paged from: `true` when this window's cursor was committed (a withhold's
    ///   escape included) or the window carries none; `false` when it was withheld, refused or the sync was cancelled.
    ///   `drainAdditionalDeltaPages` stops on `false`: the next pull would re-fetch this same window.
    ///
    /// Internal (not `private`) as a test seam — see `ProSyncOrchestratorTests`.
    @discardableResult
    func applyPulledWindowAndCommitCursor(
        window: EpisodeActionSyncService.PulledWindow,
        podcastManager: PodcastManager,
        playerManager: PlayerManager,
        logLabel: String
    ) async -> Bool {
        let sync = podcastManager.episodeActionSync!
        var failedChannels: [String] = []
        // Captured before the network awaits below: a client replaced meanwhile, even under the same profile id, means this
        // sync no longer owns the binding and must not acknowledge the window for it.
        let stillOwned = playerManager.capturePlaybackSyncOwnership(expectedClient: client)

        // Retry any hidden/favorite pushes that failed (or were never
        // attempted) when first applied, BEFORE this window's hidden/favorite
        // server changes are applied below — a push that succeeds here clears
        // the pending guard in time for the guard in `applyHiddenChanges`/
        // `applyFavoriteChanges` to see it and let the now-consistent server
        // state apply normally.
        //
        // `stillOwned`, before and again after the drain (its network await is the last await before the writes below):
        // the pending set is the active profile's, so after a switch it must not go out through this sync's client, and
        // this window's hides and stars are the previous account's.
        guard stillOwned() else {
            logger.info("\(logLabel): cancelled or its binding changed — stopping before pending hidden/favorite drain")
            return false
        }
        await podcastManager.drainPendingHiddenAndFavoritePushes(using: client)
        guard stillOwned() else {
            logger.info("\(logLabel): cancelled or its binding changed during the pending hidden/favorite drain — window not applied; cursor withheld")
            return false
        }

        // Hidden state changes (extracted from episode action response, no extra call)
        let hiddenChanges = window.hidden
        if !hiddenChanges.isEmpty {
            if !sync.applyHiddenChanges(hiddenChanges, origin: .serverDelta) { failedChannels.append("hidden") }
            logger.info("\(logLabel): processed \(hiddenChanges.count) hidden state change(s)")
        }

        // Favorite (starred) state changes — same response, same row, separate axis.
        // Absent means "no opinion" and arrives here as an empty array; only an
        // explicit `false` from the server clears a star.
        let favoriteChanges = window.favorite
        if !favoriteChanges.isEmpty {
            if !sync.applyFavoriteChanges(favoriteChanges, origin: .serverDelta) { failedChannels.append("favorite") }
            logger.info("\(logLabel): processed \(favoriteChanges.count) favorite state change(s)")
        }

        // Drain completion outbox BEFORE applying completed changes from the server.
        // This ensures the completion guard (pendingCompletionGuids) can skip un-completing an
        // episode we are about to re-push as completed. Gate on Task.isCancelled —
        // this is the network await the cursor-commit comment above describes.
        //
        // `stillOwned`, not only cancellation: the drain pairs this sync's client with the player's baseline store, and
        // after a profile switch that no cancel reached, that store is the next profile's. `playback_states` is keyed by
        // account, so this account's versions must not land there.
        guard stillOwned() else {
            logger.info("\(logLabel): cancelled or its binding changed — stopping before completion outbox drain; cursor withheld")
            return false
        }
        await podcastManager.drainCompletionOutbox(using: client, baselines: playerManager.playbackBaselines)
        // Checked again after the drain's network await, the last await before the writes below: a profile switch that
        // cancels nothing can land during it, and this window's completions are the previous account's.
        guard stillOwned() else {
            logger.info("\(logLabel): cancelled or its binding changed during the completion outbox drain — window not applied further; cursor withheld")
            return false
        }

        // Completed state changes (same response): honor the server's authoritative
        // `completed` flag so a finished-on-web episode is marked played here — this
        // is what lets the now-playing cleanup clear the mini player.
        let completedChanges = window.completed
        if !completedChanges.isEmpty {
            if !sync.applyCompletedChanges(completedChanges, pulledAt: window.pulledAt) { failedChannels.append("completed") }
            logger.info("\(logLabel): processed \(completedChanges.count) completed state change(s)")
        }

        // Un-completed state changes: apply server completed:false (relisten / re-add
        // on another device). Runs AFTER the completion outbox drain above so the
        // pending-guid guard in applyUncompletedChanges correctly skips locally
        // just-finished episodes whose push hasn't landed yet.
        let uncompletedChanges = window.uncompleted
        if !uncompletedChanges.isEmpty {
            if !sync.applyUncompletedChanges(uncompletedChanges) { failedChannels.append("uncompleted") }
            logger.info("\(logLabel): processed \(uncompletedChanges.count) uncompleted state change(s)")
        }

        // Seed the CAS baselines from this window's rows, now that it is applied: the first push of an
        // episode this device only read then carries the server's version, not the `0` sentinel.
        // Only when every channel saved and the sync is still live: a window whose saves failed may revert, and
        // agreeing with it would be agreeing with nothing. Never part of the cursor decision below.
        // And only while this sync still owns the binding: the window is this client's account's, and the store the player
        // holds after a profile switch is another account's.
        if failedChannels.isEmpty && stillOwned() {
            let seeded = sync.seedPlaybackBaselines(from: window.versions, into: playerManager.playbackBaselines)
            logger.info("\(logLabel): seeded \(seeded) playback baseline(s) from the window")
        } else if !window.versions.isEmpty {
            let reason = failedChannels.isEmpty ? "the sync was cancelled or its binding changed" : "a channel failed to save: \(failedChannels.joined(separator: ","))"
            logger.info("\(logLabel): playback baselines not seeded from \(window.versions.count) row(s) — \(reason, privacy: .public)")
        }

        // Every side-channel from this window has now been applied, so the cursor can
        // move past it — but only if it actually WAS applied. Before commitCursorToken
        // existed at all, the cursor advanced the moment the window arrived; a cursor committed over
        // unsaved applies is the second-order version of that same bug, one layer down.
        guard let cursor = window.cursor else {
            logger.info("\(logLabel): window carries no cursor — nothing to acknowledge")
            return true
        }
        guard stillOwned() else {
            logger.info("\(logLabel): the sync was cancelled or its binding changed — cursor not committed, window will be re-delivered")
            return false
        }
        if failedChannels.isEmpty {
            return sync.commitCursorToken(matching: cursor)
        } else if Task.isCancelled {
            logger.info("\(logLabel): window not fully applied (cancelled mid-apply) — cursor withheld, window will be re-delivered next sync")
            return false
        } else {
            // Not cancelled, so a save failed (store unhealthy). Withhold, but only up
            // to a limit: a window that fails every cycle would otherwise pin the
            // cursor forever — see `withholdCursorToken`.
            logger.info("\(logLabel): window not fully applied (store unhealthy mid-apply) — failed: \(failedChannels.joined(separator: ","), privacy: .public)")
            return sync.withholdCursorToken(matching: cursor, failedChannels: failedChannels)
        }
    }

    /// How many additional `/playback/recent` pages one sync cycle will
    /// drain beyond the first, while the server keeps reporting `hasMore`.
    /// Bounded so a pathological account (or a server bug) cannot turn one
    /// cycle into an unbounded loop — the remainder simply drains on
    /// subsequent cycles, same as before this fix, just fewer of them.
    /// 20 pages × 500 rows/page = 10,000 rows/cycle, comfortably inside a
    /// foreground sync and a generous slice of a 30s BGTask budget.
    private static let maxDeltaPagesPerCycle = 20

    /// Drains additional `/playback/recent` pages beyond the one the caller
    /// already pulled and applied, while the server reports `hasMore`.
    /// Without this, iOS converges a large backlog (a restore, a long offline
    /// stretch) at one page per sync cycle — foreground sync is debounced at 5
    /// minutes — with visibly wrong played/hidden/favorited state throughout
    /// and no indication the device is behind.
    ///
    /// Each page is applied and its cursor committed via
    /// `applyPulledWindowAndCommitCursor` before the next page is
    /// pulled, so a mid-drain cancellation keeps every page it already
    /// finished instead of losing them or re-fetching from page 1 next cycle.
    ///
    /// A page whose cursor was not committed (withheld on a failed save, or refused)
    /// ends the drain, and so does a first page that was not (`firstPageCommitted`):
    /// the next pull would re-fetch that same window from the unmoved cursor, and each
    /// re-pull withheld it again, so `withholdCursorToken`'s five-CYCLE escape was
    /// spent inside one cycle and the window committed with its changes unsaved.
    ///
    /// The annotations pull has its own drain, `pullAnnotationPages`:
    /// the server reports `hasMore` there too.
    ///
    /// - Parameter firstPageCommitted: what `applyPulledWindowAndCommitCursor` returned for `firstWindow`.
    /// - Returns: the pages drained here whose cursors were committed, in order (never `firstWindow`). The background
    ///   order re-applies their completions to the episodes its refresh inserts (`completionsToReapply`).
    ///
    /// Internal (not `private`) as a test seam — see `ProSyncOrchestratorTests`.
    @discardableResult
    func drainAdditionalDeltaPages(
        after firstWindow: EpisodeActionSyncService.PulledWindow,
        firstPageCommitted: Bool = true,
        podcastManager: PodcastManager,
        playerManager: PlayerManager,
        conflictStrategy: SyncStrategy,
        conflicts: inout [SyncConflict],
        logLabel: String
    ) async -> [EpisodeActionSyncService.PulledWindow] {
        guard firstPageCommitted else {
            if firstWindow.hasMore {
                logger.info("\(logLabel): the first delta page's cursor was not committed — remaining pages drain next sync cycle")
            }
            return []
        }
        var drained: [EpisodeActionSyncService.PulledWindow] = []
        var pagesDrained = 1   // the page the caller already pulled and applied
        var hasMore = firstWindow.hasMore
        while hasMore && pagesDrained < Self.maxDeltaPagesPerCycle {
            guard !Task.isCancelled else {
                logger.info("\(logLabel): cancelled — stopping delta page drain after \(pagesDrained) page(s)")
                return drained
            }
            // A 429 answered the previous page's drain or pull: the remaining pages wait for its Retry-After.
            if podcastManager.syncBackoff.isBlocked() {
                logger.info("\(logLabel): a 429's Retry-After is running — remaining delta pages drain next sync cycle")
                return drained
            }
            let window: EpisodeActionSyncService.PulledWindow
            do {
                let pageConflicts = try await podcastManager.syncEpisodeActions(force: false, strategy: conflictStrategy)
                window = podcastManager.episodeActionSync.lastPulledWindow
                conflicts.append(contentsOf: pageConflicts)
            } catch {
                if Task.isCancelled || error.isCancellationError {
                    logger.info("\(logLabel): delta page pull cancelled after \(pagesDrained) page(s)")
                } else {
                    logger.error("\(logLabel): delta page \(pagesDrained + 1) pull failed: \(error.localizedDescription)")
                }
                return drained
            }

            guard !Task.isCancelled else {
                logger.info("\(logLabel): cancelled — stopping before applying delta page \(pagesDrained + 1); cursor withheld")
                return drained
            }
            guard await applyPulledWindowAndCommitCursor(
                window: window,
                podcastManager: podcastManager,
                playerManager: playerManager,
                logLabel: logLabel
            ) else {
                logger.info("\(logLabel): delta page \(pagesDrained + 1)'s cursor was not committed — remaining pages drain next sync cycle")
                return drained
            }
            drained.append(window)
            hasMore = window.hasMore
            pagesDrained += 1
        }
        if pagesDrained >= Self.maxDeltaPagesPerCycle && hasMore {
            logger.info("\(logLabel): delta page cap (\(Self.maxDeltaPagesPerCycle)) reached — remaining pages drain next sync cycle")
        }
        return drained
    }

    /// How many `/playback/recent` pages one sync's hidden re-read walks, the normal drain's own budget
    /// (`maxDeltaPagesPerCycle`). A larger account resumes on the next sync from the last page applied in full.
    static let maxHiddenRereadPagesPerCycle = 20

    /// The one-time re-read of every row's `hidden` flag for this profile.
    ///
    /// In earlier versions, undoing a bulk Mark as Played/Unplayed restored hidden flags as a local write and pushed
    /// nothing, so a device that ran it can disagree with the server for good, and the server cannot tell which. This
    /// reads the account whole, once, and takes the server's `hidden` for each episode this device disagrees on.
    ///
    /// A hidden-only pass, on purpose. It calls the client directly and uses only the rows' `hidden`: a forced
    /// `syncEpisodeActions` would re-apply the whole history's positions, completions and stars. It never touches the
    /// delta cursor (`storeCursorToken`, `pendingCursorToken`) or any `lastFetched*` slot, and it sends nothing at all:
    /// a re-sent hide bumps the row's `updated_at` and resurfaces it on every device, and the owed outboxes are the
    /// cycle's own window apply's to drain.
    ///
    /// Rules, each from a failure the walk could otherwise cause:
    /// - **Owed.** An episode with a hide or unhide owed now or when its page was requested, or written here after
    ///   that, keeps its local value (`selectHiddenRereadChanges`, evaluated with no `await` before the write). It
    ///   converges when its push lands: the row comes back on the normal delta.
    /// - **This library's episodes only**, resolved on the normal delta's ladder (`hiddenRereadTargets`: two batched
    ///   fetches, then a case-folded guid map built once per walk), one row per episode: the newest
    ///   (`latestHiddenRereadRows`). A row for an episode this library does not hold is left alone.
    /// - **Ownership.** After every await and before every apply: not cancelled, the same client and profile.
    /// - **Paging.** Each page is read from the `timestamp` the page before it returned, verbatim (the server's compare
    ///   is exclusive). The resume point moves only once every chunk of a page has applied. The walk stops at the page
    ///   budget, on a 429's pause, on any error (a failed page, a failed episode lookup, an unsaved chunk), and at a
    ///   page that does not move the cursor; none of those sets the flag, and the next sync resumes.
    /// - **Done.** Only after a page that says `hasMore: false`, still owned. A full page inside the server's 10 s
    ///   settle window can say that with rows behind it; those rows are younger than the stored
    ///   delta cursor, which this walk never moves, so the normal pull delivers them.
    ///
    /// - Parameter plan: `EpisodeActionSyncService.planHiddenReread(binding:)`, taken before a foreground cycle's normal
    ///   pull. `nil`: done, or a background cycle, which never plans or walks.
    ///
    /// Internal (not `private`) as a test seam — see `ProSyncOrchestratorTests`.
    func rereadHiddenFlagsOnce(
        plan: EpisodeActionSyncService.HiddenRereadPlan?,
        podcastManager: PodcastManager,
        playerManager: PlayerManager,
        logLabel: String
    ) async {
        guard let plan, let proClient = client as? YourPodsProClient else { return }
        let sync = podcastManager.episodeActionSync!
        let syncLog = Logger(subsystem: "com.yourpods", category: "sync")
        let bindingHeld = playerManager.capturePlaybackSyncOwnership(expectedClient: client)
        let stillOwned = { bindingHeld() && sync.isCurrent(plan) }
        guard stillOwned() else {
            logger.info("\(logLabel): hidden re-read skipped — cancelled or its binding changed")
            return
        }
        if podcastManager.syncBackoff.isBlocked() {
            logger.info("\(logLabel): hidden re-read waits — a 429's Retry-After is running")
            return
        }

        var since = sync.hiddenRereadResumeToken(for: plan)
        var pages = 0, rows = 0, applied = 0, unresolved = 0, skippedOwed = 0, skippedWrittenHere = 0, skippedNeverPushable = 0
        syncLog.info("\(logLabel): hidden re-read starting (\(since == nil ? "from the first row" : "resuming", privacy: .public))")
        func end(_ outcome: String) {
            syncLog.info("\(logLabel): hidden re-read \(outcome, privacy: .public) — pages=\(pages) rows=\(rows) applied=\(applied) not-in-library=\(unresolved) skipped-owed=\(skippedOwed) skipped-written-here=\(skippedWrittenHere) skipped-never-pushable=\(skippedNeverPushable)")
        }
        let chunkSize = EpisodeActionSyncService.hiddenRereadChunkSize

        // The case-folded guid map for rows that miss both exact lookups: built by the service on first need, kept for
        // this walk. Plain values, so it may cross the yields below.
        var caseFolded: [String: EpisodeActionSyncService.HiddenRereadTarget]?

        sync.beginHiddenRereadWalk()
        defer { sync.endHiddenRereadWalk() }
        while true {
            guard pages < Self.maxHiddenRereadPagesPerCycle else { return end("paused at the page budget; resumes next sync") }
            if podcastManager.syncBackoff.isBlocked() { return end("paused: a 429's Retry-After is running; resumes next sync") }
            // Taken before the request: a hide or unhide made here from now on is newer than the page.
            let writesBeforeRequest = sync.localHiddenWriteMark
            // Also taken before the request: a push owed now can be acknowledged while the page is on the wire, and the
            // page may have been read before it landed.
            let owedBeforeRequest = sync.owedHiddenPushes()
            let page: [HiddenStateChange]
            let token: String?
            let hasMore: Bool
            do {
                let pulled = try await proClient.getEpisodeActionsWithHiddenChanges(sinceToken: since)
                (page, token, hasMore) = (pulled.hiddenChanges, pulled.serverToken, pulled.hasMore)
            } catch {
                logger.error("\(logLabel): hidden re-read page \(pages + 1) failed: \(error.localizedDescription)")
                return end("stopped: a page failed; resumes next sync")
            }
            guard stillOwned() else { return end("stopped: cancelled or its binding changed during a page request") }
            pages += 1
            rows += page.count

            // Bounded slices, with a yield between them so the main actor runs other work: a page can be thousands of
            // rows. First the page is resolved to this library's episodes, in batches only, and reduced to the newest row
            // per episode. Only plain values cross the yields.
            var targets: [String: EpisodeActionSyncService.HiddenRereadTarget] = [:]
            for start in stride(from: 0, to: page.count, by: chunkSize) {
                if start > 0 {
                    await Task.yield()
                    guard stillOwned() else { return end("stopped mid-page: cancelled or its binding changed; the page is read again next sync") }
                }
                // A lookup that failed is not a page of episodes this library does not hold: stop, with the resume point
                // where it was, so the page is read and compared again.
                guard let slice = sync.hiddenRereadTargets(for: Array(page[start ..< min(start + chunkSize, page.count)]),
                                                           caseFolded: &caseFolded) else {
                    logger.error("\(logLabel): hidden re-read page \(pages) could not be matched to the library — the episode lookup failed")
                    return end("stopped: the episode lookup failed; the page is read again next sync")
                }
                targets.merge(slice) { current, _ in current }
            }
            let latest = EpisodeActionSyncService.latestHiddenRereadRows(in: page, targets: targets)
            unresolved += latest.unresolved

            // Then the rows are matched and applied a chunk at a time. Ownership, what is owed and what was written here
            // are read again for each chunk, after its yield and immediately before its write.
            for start in stride(from: 0, to: latest.rows.count, by: chunkSize) {
                await Task.yield()
                guard stillOwned() else { return end("stopped mid-page: cancelled or its binding changed; the page is read again next sync") }
                let chunk = Array(latest.rows[start ..< min(start + chunkSize, latest.rows.count)])
                let (selection, saved) = sync.applyHiddenRereadChunk(chunk, localWritesAfter: writesBeforeRequest,
                                                                     owedAtRequest: owedBeforeRequest)
                skippedOwed += selection.owed
                skippedWrittenHere += selection.writtenHere
                skippedNeverPushable += selection.neverPushable
                guard saved else { return end("stopped mid-page: a chunk was not saved; the page is read again next sync") }
                applied += selection.apply.count
            }

            guard stillOwned() else { return end("stopped: cancelled or its binding changed after a page") }
            guard hasMore else {
                sync.finishHiddenReread(plan)
                return end("complete")
            }
            // The unmoved-cursor guard `pullAnnotationPages` has: `hasMore` with a cursor that did not advance would
            // re-read this same page until the budget ran out.
            guard let token, !token.isEmpty, token != since else {
                return end("stopped: the page did not move the cursor; retried next sync")
            }
            // Every chunk of this page is applied: only now is its `timestamp` a resume point.
            sync.storeHiddenRereadResumeToken(token, for: plan)
            since = token
        }
    }

    /// The completions of one cycle's committed windows that still stand at its end, for episodes a feed refresh
    /// inserted AFTER those windows were applied (the background order). A key a later window un-completed is dropped:
    /// the newest row wins, as it did when each window was applied in turn.
    ///
    /// Internal (not `private`) as a test seam.
    static func completionsToReapply(from windows: [EpisodeActionSyncService.PulledWindow],
                                     to newEpisodes: [Episode]) -> [CompletedStateChange] {
        guard !newEpisodes.isEmpty else { return [] }
        var standing: [String: CompletedStateChange] = [:]
        for window in windows {
            for change in window.completed { standing[change.guid] = change }
            for change in window.uncompleted { standing[change.guid] = nil }
        }
        guard !standing.isEmpty else { return [] }
        var newKeys: Set<String> = []
        for episode in newEpisodes where episode.modelContext != nil && !episode.isDeleted {
            newKeys.insert(episode.guid)
            if let audioUrl = episode.audioUrl { newKeys.insert(audioUrl) }
        }
        return standing.values.filter { newKeys.contains($0.guid) }
    }

    /// Per-podcast overrides in one PATCH to `/settings/profile/podcasts`. The server answers 400 to a body past 1 MiB (the
    /// router's `http.MaxBytesReader`); an override is a few hundred bytes, so 200 of them stay far under it.
    static let podcastSettingsPushChunkSize = 200

    /// Steps 1 + 1b: Profile settings push-then-pull + per-podcast settings.
    ///
    /// Internal (not `private`) as a test seam — see `FreeTierSettingsWriteGateTests`.
    func syncSettings(
        settingsManager: SettingsManager,
        podcastManager: PodcastManager
    ) async {
        // The strategy this sync settles settings conflicts by, read before step 1: that step may adopt the account's stored
        // `syncConflictStrategy`, and its own merge reads the strategy before it applies anything, so step 1b uses the same
        // value and the two steps never disagree within one cycle.
        let strategy = settingsManager.syncConflictStrategy

        // Step 1: Global profile settings — pull → three-way merge → sparse push.
        await reconcileGlobalProfileSettings(settingsManager: settingsManager)

        // Step 1b: Per-podcast settings: push-then-pull once this account has a base on this device; pull → merge → push for
        // its first sync.
        if let activeProfile = settingsManager.activeProfile,
           activeProfile.profileType == .yourpodsPro {
            let profileName = activeProfile.proProfileName
            // The confirmed-push record
            // belongs to one account. With no record for this account (a fresh device, or another account's, dropped), this
            // account's first full pull comes before any push (`claimPodcastSettingsBase`), unless the device carried the
            // shipped first-sync guard before this build: it keeps the shipped push-first sync.
            // A switch the global step saw since this step last claimed is a switch here too, however many
            // background syncs (the global step alone) ran in between.
            // The account is its Firebase UID. One that cannot be read is no switch: nothing is claimed, read,
            // pushed or dropped this sync.
            let account = settingsManager.activeSyncAccount
            guard account != .unavailable else {
                logger.notice("Pro sync: per-podcast settings skipped — the account's Firebase UID cannot be read; nothing read, pushed or dropped")
                return
            }
            let firstPullOwed = podcastManager.claimPodcastSettingsBase(
                profileName: profileName, account: account.key,
                legacyFirstSyncGuard: settingsManager.firstSyncGuardPredatesThisBuild(profileName: profileName),
                accountChanged: settingsManager.podcastSettingsAccountChangePending(profileName: profileName))
            if account.key != nil {
                settingsManager.clearPodcastSettingsAccountChange(profileName: profileName)
            }

            // Per-podcast settings are Pro in both
            // directions. The pull is skipped too: without the push before it, it would
            // lay the server's copy over an override the server was never sent. Nothing
            // is lost — `collectDirtyPodcastSettings` diffs against the confirmed-push
            // record, so a withheld override is still dirty on the first Pro sync of an
            // account that has a base here, or of a device that carried the shipped first-sync
            // guard. An account with neither (`firstPullOwed`, claimed
            // above this gate) reads first on its first Pro sync, and a key it holds too is
            // settled by `syncConflictStrategy` there.
            guard !settingsManager.proSyncWritesBlocked else {
                logger.info("Pro sync: per-podcast settings skipped — this account's tier does not include settings sync; local overrides stay dirty")
                return
            }

            // The server reads at most 1 MiB of a request body and answers 400 beyond it, on every sync, for as long as the
            // overrides stay dirty. A library of ~1,500 shows with overrides is past that in one PATCH, so the push goes up in
            // chunks, each committed when it lands. A closure in this function, not a helper: the 402 arm below is one of the two
            // that `UltraSubscriptionRequiredAllowlistGuardTests` pins in this function. Answers false when the step stops here
            // (cancelled, or a 402).
            var landedSettings: [(podcastUrl: String, payload: [String: AnyCodableValue])] = []
            let pushDirtySettings: ([(podcastUrl: String, payload: [String: AnyCodableValue])]) async -> Bool = { dirtySettings in
                for start in stride(from: 0, to: dirtySettings.count, by: Self.podcastSettingsPushChunkSize) {
                    if start > 0, Task.isCancelled {
                        logger.info("Pro sync: cancelled — stopping the per-podcast settings push after \(landedSettings.count) of \(dirtySettings.count) overrides")
                        return false
                    }
                    let chunk = Array(dirtySettings[start ..< min(start + Self.podcastSettingsPushChunkSize, dirtySettings.count)])
                    do {
                        try await client.pushPodcastSettingsBatch(
                            profileName: profileName,
                            items: chunk
                        )
                        // Only now: the base must record what the server ACCEPTED,
                        // or a lost push reads clean and a clear is never retried.
                        podcastManager.commitPodcastSettingsPush(chunk, profileName: profileName)
                        landedSettings.append(contentsOf: chunk)
                        logger.info("Pro sync: batch-pushed \(chunk.count) per-podcast setting overrides (\(landedSettings.count) of \(dirtySettings.count))")
                    } catch let error as YourPodsProError where error.isSubscriptionRequired {
                        settingsManager.recordProVerdict(isPro: false)
                        logger.info("Pro sync: per-podcast settings PATCH answered 402 — not re-sent until the tier verdict changes; overrides stay dirty")
                        return false
                    } catch {
                        if Task.isCancelled || error.isCancellationError {
                            logger.info("Pro sync: per-podcast settings push cancelled after \(landedSettings.count) of \(dirtySettings.count) overrides")
                            return false
                        }
                        logger.error("Pro sync: failed to batch-push per-podcast settings (\(landedSettings.count) of \(dirtySettings.count) landed; the rest stay dirty): \(error.localizedDescription)")
                        break
                    }
                }
                return true
            }

            if firstPullOwed {
                logger.info("Pro sync: per-podcast settings — this account has no base on this device; reading its document before any push")
            } else {
                guard await pushDirtySettings(podcastManager.collectDirtyPodcastSettings(profileName: profileName)) else { return }
            }

            do {
                // A delta from the stored cursor; a full pull when there is none or it cannot be
                // trusted (`podcastSettingsSince`). The cursor is the server's `timestamp`, sent back as it came.
                let localProfileId = activeProfile.id
                // The account's first pull is a full one: the stored cursor may be another account's.
                let since = firstPullOwed ? nil : podcastManager.podcastSettingsSince(localProfileId: localProfileId, profileName: profileName)
                // The shows a delta page can speak for: those the cursor covered when the request went out.
                let requestedUrls = since == nil ? [] : Set(podcastManager.subscriptions.map(\.url))
                let page = try await client.pullPodcastSettingsPage(profileName: profileName, since: since)
                // The pull is an await a cancel can land in; the apply writes the podcasts' settings and the
                // confirmed-push record. The next sync pulls again.
                guard !Task.isCancelled else {
                    logger.info("Pro sync: cancelled — stopping before applying per-podcast settings")
                    return
                }
                if !page.settings.isEmpty {
                    // After another account's record was dropped, the account's value wins for a key both hold, whatever the
                    // strategy: what the device carries from that account is not held.
                    let firstPullStrategy: SyncStrategy? = !firstPullOwed ? nil
                        : podcastManager.podcastSettingsFirstPullFollowsAccountSwitch(profileName: profileName) ? .serverWins : strategy
                    podcastManager.applyPerPodcastOverridesFromServer(page.settings, profileName: profileName, pushedThisCycle: landedSettings,
                                                                      firstPullStrategy: firstPullStrategy)
                    logger.info("Pro sync: applied \(page.settings.count) per-podcast setting overrides (\(since == nil ? "full pull" : "delta"))")
                }
                // Recorded for an empty page too: its timestamp is the server's pre-query stamp, and not advancing it would
                // have the next pull ask for the same window again. A show subscribed while a delta was in flight is in the
                // library now but not on the page, so nothing is recorded and the next pull is full.
                let showArrivedMidPull = since != nil && podcastManager.subscriptions.contains { !requestedUrls.contains($0.url) }
                if !Task.isCancelled {
                    podcastManager.recordPodcastSettingsCursor(showArrivedMidPull ? nil : page.timestamp, afterFullPull: since == nil,
                                                               localProfileId: localProfileId, profileName: profileName)
                    if firstPullOwed {
                        // After another account's record was dropped, what is still dirty now is carried from that account:
                        // recorded unsent, never pushed. Read before the
                        // landing clears the switch.
                        if podcastManager.podcastSettingsFirstPullFollowsAccountSwitch(profileName: profileName) {
                            podcastManager.recordPodcastSettingsCarriedFromAnotherAccount(profileName: profileName)
                        }
                        podcastManager.markPodcastSettingsFirstPullLanded(profileName: profileName)
                        // The merge with an empty base, then the push: what is still dirty after that pull is a key the device
                        // alone holds (a same-account fresh device), or one both hold that `.deviceWins` kept. Sparse, and never
                        // a `null`: the record now holds only values both sides agreed on.
                        _ = await pushDirtySettings(podcastManager.collectDirtyPodcastSettings(profileName: profileName))
                    }
                }
            } catch let error as YourPodsProError where error.isSubscriptionRequired {
                settingsManager.recordProVerdict(isPro: false)
                logger.info("Pro sync: per-podcast settings pull gated (402) — this account is not Pro; no settings request until the tier verdict changes")
            } catch {
                if Task.isCancelled || error.isCancellationError {
                    logger.info("Pro sync: per-podcast settings pull cancelled")
                } else {
                    logger.error("Pro sync: failed to pull per-podcast settings: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Reconcile global profile settings with the server (Step 1 / Priority 4).
    ///
    /// Order is **pull → merge → sparse push**:
    /// - Pulling first lets `applyFromProfile` detect genuine same-key conflicts
    ///   (both sides changed since the base) instead of having our push mask them.
    /// - We push **only the keys this device changed**. The server merges JSONB per
    ///   key (`payload || EXCLUDED.payload`), so a full-blob PATCH would clobber
    ///   another device's keys — the root cause of "changed on web, not on my phone".
    ///
    /// Shared by the foreground and background paths so they cannot diverge.
    ///
    /// Settings sync is Pro in both directions. The pull
    /// still runs on a free account: it is how a lapsed device notices, in-band, that it
    /// is Pro again (2xx) or not (402). The PATCH never runs while
    /// `proSyncWritesBlocked`, and a withheld key stays dirty — `applyFromProfile` rolls
    /// its base entry back, and only `commitProfilePush` after a 2xx advances it — so the
    /// first Pro sync PATCHes the edit instead of adopting the server's older value.
    private func reconcileGlobalProfileSettings(settingsManager: SettingsManager) async {
        guard await client.supportsSettingsSync,
              let activeProfile = settingsManager.activeProfile,
              activeProfile.profileType == .yourpodsPro else { return }
        let profileName = activeProfile.proProfileName
        // The merge base is the account's, keyed by its Firebase UID. One that cannot be read is no switch: nothing
        // is read, pushed or dropped this sync.
        let account = settingsManager.activeSyncAccount
        guard account != .unavailable else {
            logger.notice("Pro sync: profile settings skipped — the account's Firebase UID cannot be read; nothing read, pushed or dropped")
            return
        }

        var serverSettings: ProProfileSettings?
        do {
            serverSettings = try await client.getProfileSettings(profileName: profileName)
            // `GET /settings/profile` is Pro-only, so a 2xx is the server's Pro verdict.
            // This is how the gate lifts when the account upgrades between /auth/session
            // calls — before the PATCH below, so the edits go out this same cycle.
            settingsManager.recordProVerdict(isPro: true)
        } catch let error as YourPodsProError where error.isSubscriptionRequired {
            // The in-band "not Pro". `proSettingsReadGated` also withholds the layout
            // keys from the push set; the verdict closes the write gate on every Pro
            // surface (a 402 is authoritative).
            settingsManager.proSettingsReadGated = true
            settingsManager.recordProVerdict(isPro: false)
            logger.info("Pro sync: profile settings pull gated (402) — this account is not Pro; no settings PATCH")
        } catch {
            if Task.isCancelled || error.isCancellationError {
                // A cancelled pull is not "offline". Falling through would hand `nil` to
                // `applyFromProfile`, which is NOT a no-op for `nil` — it takes the
                // no-server-view branch and writes a base, indistinguishable from a
                // genuine gated/offline read.
                logger.info("Pro sync: profile settings pull cancelled — stopping before merge")
                return
            }
            // Network or decode failure: leave the entitlement verdict alone
            // rather than downgrading a Pro user who is merely offline.
            logger.error("Pro sync: failed to pull profile settings: \(error.localizedDescription)")
        }

        guard !Task.isCancelled else {
            logger.info("Pro sync: cancelled — stopping before profile settings merge")
            return
        }

        // Three-way merge locally; returns the sparse set of keys to PATCH.
        var pushPayload = settingsManager.applyFromProfile(serverSettings, profileName: profileName)
        // An account that leaves `syncConflictStrategy` unset gets this device's strategy, from this same read (the
        // PATCH has no version guard) and once per account. A key the merge already pushes keeps the merge's value.
        pushPayload.merge(settingsManager.owedConflictStrategyPush(serverSettings, profileName: profileName,
                                                                   profileId: activeProfile.id, account: account.key)) { merged, _ in merged }

        guard !Task.isCancelled else {
            logger.info("Pro sync: cancelled — stopping before profile settings push (stays dirty for next cycle)")
            return
        }

        guard !pushPayload.isEmpty else {
            logger.debug("Pro sync: profile settings already in sync — nothing to push")
            return
        }

        // Settings sync is Pro-only, but the server still ACCEPTS this PATCH from a
        // free account (a carve-out for 26.8), so the client has to hold the line: a
        // free account's settings would otherwise be stored where it can never read them.
        guard !settingsManager.proSyncWritesBlocked else {
            logger.info("Pro sync: profile settings PATCH withheld — this account's tier does not include settings sync; \(pushPayload.count) changed key(s) stay dirty for when it does")
            return
        }
        do {
            try await client.patchProfileSettings(profileName: profileName, payload: pushPayload)
            // The server has the data now, so this is simply true — record it even if this
            // task is cancelled a moment later. Skipping it on cancellation would only cause
            // a redundant re-push next cycle; NOT recording an acknowledged write would be
            // wrong, not merely wasteful.
            settingsManager.commitProfilePush(pushPayload, profileName: profileName)
            settingsManager.recordConflictStrategyStored(pushPayload, profileName: profileName, profileId: activeProfile.id,
                                                         account: account.key)
            logger.info("Pro sync: pushed \(pushPayload.count) changed profile setting(s) for '\(profileName)'")
        } catch let error as YourPodsProError where error.isSubscriptionRequired {
            settingsManager.recordProVerdict(isPro: false)
            logger.info("Pro sync: profile settings PATCH answered 402 — not re-sent until the tier verdict changes; settings stay dirty")
        } catch {
            if Task.isCancelled || error.isCancellationError {
                logger.info("Pro sync: profile settings push cancelled — settings stay dirty for the next cycle")
            } else {
                logger.error("Pro sync: failed to push profile settings: \(error.localizedDescription) — settings stay dirty for the next cycle")
            }
        }
    }

    /// Steps 5a-5e: owed stops → playback state read → clear finished → push now-playing → reconcile.
    /// 5a runs before the wait for Up Next (it reads no queue); 5b-5e run only once the queue is restored.
    ///
    /// Ordering note: the finished-episode cleanup runs
    /// BEFORE the now-playing push. Otherwise a still-loaded finished episode is
    /// re-asserted as `nowPlaying: true` on the server every sync — which (server
    /// mutual-exclusion) un-completes it and republishes it to every device
    /// ("resurrection"). Clearing first means a finished current item is dropped
    /// locally (`currentItem -> nil`) and never pushed. The push is additionally
    /// gated on `isPlayed` (NOT `isPlaying`): a paused-but-unplayed episode must
    /// still push now-playing for cross-device handoff.
    ///
    /// Internal (not `private`) as a test seam — see `SyncWriteCancellationGateTests`.
    func syncPlaybackChain(
        playerManager: PlayerManager,
        podcastManager: PodcastManager
    ) async {
        let stillOwned = playerManager.capturePlaybackSyncOwnership(expectedClient: client)
        guard stillOwned() else { return }
        // Step 5a: the stops this device still owes the server, replayed with their own stamps. First, so the
        // read below and the reconcile behind it see them landed, or the reconcile adopts a stopped episode back into the player.
        // It reads nothing from Up Next, so it runs before the queue wait: while the restore is failed, the stops still go out.
        // A stop whose episode's playlist add is still pending past the lane's deadline stays owed for the next drain.
        await playerManager.drainStopOutbox(using: client, laneWait: .deadlineThenSkip)
        guard await playerManager.awaitQueueForCurrentBinding(), stillOwned() else {
            logger.info("Pro sync: stopping after the owed-stop drain (step 5a) — Up Next is unavailable, or the sync was cancelled or its binding changed; steps 5b–5e skipped")
            return
        }

        // Step 5b-read: Capture server playback state BEFORE we push local state.
        var preFetchedServerState: ProPlaybackState?
        do {
            preFetchedServerState = try await client.getCurrentPlayback()
            if let s = preFetchedServerState {
                // Public: present/shape booleans (no PII). Private: episode title.
                logger.info("Pro sync: pre-fetched server playback present=true nowPlaying=\(s.nowPlaying.map(String.init) ?? "nil", privacy: .public) completed=\(s.completed.map(String.init) ?? "nil", privacy: .public) pos=\(s.positionSec, format: .fixed(precision: 0), privacy: .public)s title='\(s.title ?? "?")'")
            } else {
                logger.info("Pro sync: pre-fetched server playback present=false (nil — no active server state)")
            }
        } catch let error as YourPodsProError where error.isSubscriptionRequired {
            logger.info("Pro sync: playback state pull gated (free tier) — push continues")
        } catch {
            if Task.isCancelled || error.isCancellationError {
                logger.info("Pro sync: playback state pre-fetch cancelled")
            } else {
                logger.error("Pro sync: failed to pre-fetch server playback state: \(error.localizedDescription)")
            }
        }

        // A cancelled pre-fetch is not "no server state", and the steps below write: the clear drops the current item
        // and Up Next entries, and the reconcile marks or adopts the pre-fetched row.
        guard stillOwned() else {
            logger.info("Pro sync: cancelled — stopping before the playback chain's local writes")
            return
        }

        // Step 5c (clear-first): drop any finished current item before pushing,
        // so a completed episode is never re-asserted as now-playing.
        playerManager.clearPlayedEpisodesFromQueue(podcastManager: podcastManager)

        // Step 5d-write: Push current playback state. Gate on isPlayed (NOT isPlaying):
        // a played/finished item must never push nowPlaying:true. (If clear-first
        // already dropped it, this block is skipped entirely.)
        //
        // Not for an item nothing this launch touched. Restored from disk and
        // left alone, its position is the last persist's and its stamp the previous launch's last
        // transition, a pair that describes no observation. A CAS push lands verbatim, and on
        // 2026-10-06 one rewound a newer conflict resolution. The reconcile below still runs.
        if let currentItem = playerManager.audioManager.currentItem,
           !playerManager.audioManager.playbackObservedThisLaunch {
            logger.debug("Pro sync: playback push skipped for \(currentItem.title) — nothing this launch touched it")
        } else if let currentItem = playerManager.audioManager.currentItem {
            let isPlayed = podcastManager.isEpisodePlayed(guid: currentItem.id)
            // This is the periodic push, the highest-frequency one, and the one the
            // reconciler's conflicts come back to — so it goes through the CAS seam rather
            // than straight at the client. `pushPlaybackWithCAS` carries this episode's
            // stored baseline, consumes the answer (acks advance it, adopts are written
            // locally), and routes a divergence neither side can settle to the sheet.
            //
            // Sending `baseVersion: nil` here was not merely "unversioned": a versionless
            // push can never be *refused*, and only a refusal produces the `conflicts[]`
            // entry the server persists as a `sync_conflicts` row. Every divergence
            // arriving on this path was therefore invisible to the entire conflict
            // feature, however correct `PlaybackReconciler` was.
            //
            // `completed: isPlayed` and not `isPlayed ? true : nil` — see the wire comment
            // in `pushPlaybackWithCAS`. Once the push is versioned the server stops
            // merging, so on a build that predates its absent-`completed` handling an
            // omitted flag decodes to `false` and is written verbatim.
            // The two halves of this change are one change: adding the baseline while
            // still omitting the flag would be worse than the versionless push it replaces.
            //
            // Errors are logged and swallowed inside the seam, so there is nothing to catch.
            // A claim whose playhead nobody has heard yet (a cold start, a
            // queue row's load) names no position; the server keeps its own until audio is heard.
            await playerManager.pushPlaybackWithCAS(
                item: currentItem,
                positionSec: playerManager.audioManager.positionAwaitsObservation && !isPlayed ? nil : playerManager.currentPosition,
                nowPlaying: !isPlayed,
                completed: isPlayed,
                client: client,
                // The periodic push carries this device's event time so
                // the server can reject a stale push that would clobber newer state.
                // While actively playing this is `now` (live source → wins); while
                // paused/idle it's the frozen last-change time (stale → loses).
                eventTime: playerManager.audioManager.playbackEventTimeForSync,
                attempt: 1,
                // A playlist add still pending for this episode holds the sync only `playlistLaneFenceDeadline`; the
                // claim then goes out with the next push.
                laneWait: .deadlineThenSkip
            )
            logger.info("Pro sync: pushed playback for \(currentItem.title) (nowPlaying=\(!isPlayed))")
        }

        // Step 5e: Reconcile now-playing with server using PRE-FETCHED state.
        // The push above is an await a cancel can land in, so the first gate does not cover this write.
        guard stillOwned() else {
            logger.info("Pro sync: cancelled — stopping before the now-playing reconcile")
            return
        }
        await playerManager.reconcileNowPlayingWithServer(preFetchedState: preFetchedServerState)
    }

    /// Step 6: Stats flush + groups sync.
    private func syncStatsAndGroups(
        playerManager: PlayerManager,
        podcastManager: PodcastManager,
        settingsManager: SettingsManager,
        statsBinding: PlayerManager.StatsUploadBinding?
    ) async {
        guard let proClient = client as? YourPodsProClient,
              let activeProfile = settingsManager.activeProfile,
              activeProfile.profileType == .yourpodsPro else { return }

        // The groups binding (wire name, local id and account) is read on the same side of the stats await:
        // a profile switch during the upload must not pair one profile's wire name with another's local id.
        let profileName = activeProfile.proProfileName
        let localProfileId = settingsManager.activeProfileId ?? "global"
        let account = settingsManager.activeSyncAccount

        if let statsBinding { await playerManager.uploadStats(statsBinding) }

        await podcastManager.syncGroupsPushThenPull(
            profileName: profileName,
            localProfileId: localProfileId,
            account: account,
            client: proClient
        )
    }

    // MARK: - Annotation Sync

    /// The server caps one `/annotations/sync` push at `capAnnotationSync`
    /// (200 items) and reports overflow via the response's `dropped` count.
    /// The realistic trigger for exceeding it is the free→Pro upgrade: notes
    /// are local-first for every tier and the push is Pro-gated, so a user's
    /// entire lifetime backlog — potentially thousands of notes — becomes
    /// dirty and eligible to push the moment they subscribe.
    private static let annotationPushChunkSize = 200

    /// The most one `/annotations/sync` push carries, by the notes' own encoded size. 200 items is not a byte bound: a
    /// note's first push carries an episode snapshot, and its `description` plus a `transcriptText` can run to kilobytes
    /// each, so 200 of them pass the server's 1 MiB body limit (answered 400, on every sync). Half the limit leaves room
    /// for the envelope, and for a note whose size here is an estimate (see `annotationChunkRanges`).
    static let annotationPushMaxBytes = 512 * 1024

    /// Cuts `itemSizes` (the encoded size of each dirty note, in push order) into consecutive chunks of at most `maxItems`
    /// notes and at most `maxBytes` bytes. A note larger than `maxBytes` cannot be made smaller, so it goes alone.
    nonisolated static func annotationChunkRanges(itemSizes: [Int], maxItems: Int, maxBytes: Int) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = 0
        var bytes = 0
        for (index, size) in itemSizes.enumerated() {
            if index > start, index - start >= maxItems || bytes + size > maxBytes {
                ranges.append(start ..< index)
                start = index
                bytes = 0
            }
            bytes += size
        }
        if start < itemSizes.count { ranges.append(start ..< itemSizes.count) }
        return ranges
    }

    /// How many `GET /annotations?since=` pages one sync cycle will pull while the
    /// server keeps reporting `hasMore`. Bounded like
    /// `maxDeltaPagesPerCycle`, so a server bug cannot turn one cycle into an endless
    /// loop; the remainder drains next cycle. 20 pages × 1000 notes is far past any
    /// real library.
    static let maxAnnotationPagesPerCycle = 20

    /// Push dirty annotations → page the delta → apply to local store.
    ///
    /// Push and pull are separate steps. The POST response is capped full state read
    /// from the ZERO cursor (the oldest 1000 notes, with `syncedAt`/`hasMore`), while
    /// GET ?since= returns a delta. We push first so the server has our latest state;
    /// when the push response was capped, when the server refused a stale push,
    /// or when there was nothing to push, we page `GET ?since=` until
    /// `hasMore` is false.
    ///
    /// Every pushed item carries its local edit time (`updatedAt`), so the server
    /// keeps whichever write is later. Each pushed note still as it was pushed is marked
    /// clean before the response applies, which settles it to the server's verdict: its
    /// own copy, or the later write that beat it. A note refused as stale is never re-pushed.
    ///
    /// A note the server refused for the account's episode limit (`refused` with `episode_limit`) is not marked clean
    /// either: it stays dirty and its episode is parked (`NotesLimitParking`), so later pushes leave its live notes out until
    /// a confirmed delete releases the park. `retry` (and a code this build does not know) leaves the note dirty to be
    /// resent; `invalid` is settled and not resent unchanged.
    ///
    /// A note edited here in only some of its fields (`AnnotationEditedFields.isPartial`) is merged before it is pushed: the
    /// step first pulls `GET /annotations?since=` once, to the end of the delta, and the pulled rows fill in the fields this
    /// device did not edit, so the whole-row push does not put an older value back over another device's change. The
    /// push still carries this device's edit time and the server still decides by it: an edit made here before
    /// another device's later change is refused as stale and settles to the server's copy. If the pull before the push
    /// does not reach the end of the delta (a failed request, the page cap with `hasMore` still true, a cursor that stops
    /// advancing), only the notes that needed the merge are held back this cycle, dirty with their sets; new notes, deletes
    /// and notes pushed whole still go out.
    ///
    /// Notes sync is Pro in both directions. While
    /// `proSyncWritesBlocked`, the step sends nothing: not the push, and not the pull,
    /// which without the push before it would lay the server's copy over unsent local
    /// edits. The notes stay dirty and go out on the first Pro sync.
    ///
    /// `bindingAtStart` is the profile that was active as the sync cycle began. The step runs only while it is still the
    /// active one, and stops before any chunk or page once it is not: a switch mid-step must not send one profile's notes through
    /// another's client, nor file a 402 under the account that is active now. The translation steps bind the same way. The notes pull
    /// cursor is that profile's too (`annotationsSyncedAt(profileId:)`), read and written under it and never a shared one: a cursor
    /// carried to another account would pull a delta from the wrong position, and its older notes would never arrive.
    ///
    /// Must run on `@MainActor` — `AnnotationService` wraps SwiftData's
    /// `ModelContext`, which is not thread-safe. Without this annotation the
    /// method executes on the cooperative pool, causing `dirtyAnnotations()`
    /// to return empty (no push) and `applyDelta` inserts to silently fail
    /// (pull ignored). Other sync steps avoid this because they route through
    /// `@MainActor` methods on `PodcastManager`/`PlayerManager`.
    ///
    /// Internal rather than private so the cancellation gate can be driven
    /// directly by a test with a fake `AnnotationSyncCapable` client.
    @MainActor
    func syncAnnotations(
        podcastManager: PodcastManager,
        settingsManager: SettingsManager,
        bindingAtStart: String?
    ) async {
        guard let proClient = client as? any AnnotationSyncCapable,
              let activeProfile = settingsManager.activeProfile,
              activeProfile.profileType == .yourpodsPro else {
            logger.debug("Pro sync: skipping annotation sync — no annotation-capable client or no active Pro profile")
            return
        }

        guard activeProfile.id == bindingAtStart else {
            logger.info("Pro sync: skipping annotation sync — the active profile changed since this sync started")
            return
        }
        // The notes cursor is this profile's (m-3), and the profile is the one the sync started for: a reply that lands after a
        // switch is stored under it, never under whichever profile is active by then. Equal to `bindingAtStart` by the guard above.
        let binding = activeProfile.id

        // Nothing is sent for a non-Pro account. A free
        // 26.9 device used to re-push every dirty note, 200 at a time, on every tick.
        guard !settingsManager.proSyncWritesBlocked else {
            logger.info("Pro sync: annotation sync skipped — this account's tier does not include notes sync; local notes stay dirty until it does")
            return
        }

        guard let annotationService = podcastManager.annotationService else {
            logger.debug("Pro sync: skipping annotation sync — the annotation service is not available")
            return
        }

        // ── Field merge: pull before pushing a partly edited note ────────
        //
        // `POST /annotations/sync` replaces the whole row, so a push of a note edited here in some of its fields would put
        // this device's older copy of the others back over another device's later change. Pulling first brings the server's
        // values into the note's untouched fields (`AnnotationService.applyDelta`). One pull however many notes qualify,
        // drained to the end of the delta before the push is built. A note on a parked episode does not count: it is not
        // pushed, so the pull would cost a request on every sync for nothing.
        //
        // A pre-pull that did not reach the end of the delta (a request that threw, the page cap with `hasMore` still true, a
        // cursor that stopped advancing) is a failed one for the merge: the newer edit may sit on a page not read. It holds
        // back ONLY the notes that needed the merge, which stay dirty with their sets and are retried next sync. Everything
        // that goes out whole still goes: new notes, deletes, notes of unknown edits (set 0). A 402 or a cancellation stops
        // the notes step altogether.
        let parkingProfileId = settingsManager.activeProfileId ?? "global"
        let parkedBeforePull = annotationService.limitParking.parkedEpisodeUrls(profileId: parkingProfileId)
        var heldBackForMerge: Set<String> = []
        if annotationService.hasMergeableEdits(excludingEpisodeUrls: parkedBeforePull) {
            switch await pullAnnotationPages(from: proClient, into: annotationService, settingsManager: settingsManager,
                                             binding: binding) {
            case .drained:
                break
            case .stopped:
                logger.info("Pro sync: pull before push stopped (402, cancelled or the profile changed) — the notes step ends here, notes stay dirty")
                return
            case .incomplete:
                // Read the parked set again: a delete in a page already applied may have released a park.
                heldBackForMerge = annotationService.mergeableEditIds(
                    excludingEpisodeUrls: annotationService.limitParking.parkedEpisodeUrls(profileId: parkingProfileId))
                logger.info("Pro sync: pull before push did not reach the end of the delta — holding back \(heldBackForMerge.count) note(s) that need the merge; the rest are pushed")
            }
            guard !Task.isCancelled else {
                logger.info("Pro sync: cancelled after the pull before the annotation push — not pushing")
                return
            }
        }

        // ── Push dirty annotations, chunked at the server's caps ───
        //
        // `dirty` is snapshotted once, up front, and sliced into fixed
        // chunks — a note dirtied by the user after this point is never
        // folded into a later chunk, only picked up by the next sync cycle.
        // The chunks are cut on the server's 200-item cap AND on bytes, by
        // each note's encoded size taken here, before any await. A note's
        // snapshot is sized as if it will be sent; a chunk that lands first
        // usually makes a later note's snapshot unnecessary, so the sizes err
        // high, and the byte cap's margin under the limit absorbs the rest.
        //
        // The live notes of a parked episode (the server refused one for the account's episode limit) are left out
        // here, before the chunks are cut: they would be refused again on every sync. A tombstone always goes out — the
        // server never refuses one for the limit, and a confirmed delete is what frees a slot (the park is released when
        // one is confirmed, below, or arrives in a pulled page).
        let limitParking = annotationService.limitParking
        let parkedEpisodes = limitParking.parkedEpisodeUrls(profileId: parkingProfileId)
        let dirty = annotationService.dirtyAnnotations()
            .filter { $0.isSoftDeleted || !parkedEpisodes.contains($0.episodeUrl) }
            .filter { !heldBackForMerge.contains($0.annotationId) }
        if !dirty.isEmpty {
            var pushResponseWasCapped = false
            var serverRefusedStaleItems = false
            let encoder = YourPodsProClient.camelCaseEncoder()
            let itemSizes = dirty.map {
                (try? encoder.encode(Self.syncItem(for: $0, annotationService: annotationService)).count) ?? 0
            }
            // A note over the byte cap cannot be made smaller and goes alone; the server reads at most 1 MiB of a request and
            // answers a body cut mid-JSON with `400 invalid JSON` (its handler reads through its own `io.LimitReader`), so it
            // would be refused on every sync. A note cannot reach this size from the UI (`transcriptText` is an excerpt), so it is
            // logged here rather than handled.
            let oversizedNotes = itemSizes.filter { $0 > Self.annotationPushMaxBytes }.count
            if oversizedNotes > 0 {
                logger.error("Pro sync: \(oversizedNotes) dirty note(s) are over \(Self.annotationPushMaxBytes) bytes encoded and go alone; the server may refuse them (a body past 1 MiB is answered 400)")
            }
            let chunkRanges = Self.annotationChunkRanges(
                itemSizes: itemSizes,
                maxItems: Self.annotationPushChunkSize,
                maxBytes: Self.annotationPushMaxBytes
            )
            for range in chunkRanges {
                // A switch during an earlier chunk's request ends the step: the notes still waiting stay dirty for the profile
                // that owns them.
                guard settingsManager.activeProfile?.id == bindingAtStart else {
                    logger.info("Pro sync: the active profile changed during the annotation push — not sending the chunk at \(range.lowerBound), the notes stay dirty")
                    return
                }
                // An earlier chunk's response never settles a note still waiting here: a
                // dirty note is left for its own push, and the server decides it. The
                // filter is defensive — a note no longer dirty, or gone from the store, is not
                // pushed; reading a deleted model traps, so `modelContext`/`isDeleted` go first.
                let chunk = dirty[range]
                    .filter { $0.modelContext != nil && !$0.isDeleted && $0.isDirty }
                guard !chunk.isEmpty else {
                    logger.info("Pro sync: annotation chunk at \(range.lowerBound) has nothing left dirty — nothing to push in it")
                    continue
                }
                let items = chunk.map { Self.syncItem(for: $0, annotationService: annotationService) }
                // Snapshot exactly what is being pushed BEFORE the network
                // `await` — a note the user saves while this request is in
                // flight must never be marked clean by its response; it was
                // never in the payload that produced it. `markAllClean()`'s
                // re-query used to lose that note silently. Keyed to the stamp
                // each item carried, so a pushed note edited again mid-flight
                // is not mistaken for the one that went out.
                let pushedStamps = Dictionary(items.map { ($0.id, $0.updatedAt) },
                                              uniquingKeysWith: { first, _ in first })
                do {
                    let response = try await proClient.syncAnnotations(items)
                    // Every write below opens a SQLite transaction on the app-group
                    // store. Once the BGTask assertion has expired, a commit that
                    // straddles suspension is a 0xDEAD10CC kill — the push already
                    // reached the server, so the response re-applies next cycle.
                    // Stopping here (rather than continuing to the next chunk)
                    // also avoids issuing further network calls under a task
                    // that is already known to be cancelled.
                    guard !Task.isCancelled else {
                        logger.info("Pro sync: cancelled after annotation push — skipping local apply")
                        return
                    }
                    let dropped = response.dropped ?? 0
                    // What the server named in `refused`, by id and code only. Never reconciled against
                    // `response.annotations`, which is the server's state and not a receipt for this push.
                    let refusals = Self.refusals(in: response, pushed: items)
                    if refusals.unmatchedCount > 0 {
                        logger.info("Pro sync: server named \(refusals.unmatchedCount) refused annotation id(s) this push did not carry — ignored")
                    }
                    if dropped > 0 {
                        // Retryable cap overflow: leave this chunk dirty so
                        // the next sync re-pushes it. Deliberately NOT gated
                        // on `synced == items.count` instead — that would
                        // also catch two never-retryable populations (notes
                        // with empty `noteText`, e.g. every note-less Siri
                        // bookmark, and the server's 100-annotated-episode
                        // snapshot limit) and wedge them into a permanent
                        // retry loop.
                        logger.info("Pro sync: server dropped \(dropped) of \(items.count) pushed annotations (200-item cap) — leaving this chunk dirty for retry")
                    } else {
                        // 1. Clean BEFORE the apply below, stale or not: a push the
                        // server refused lost to a later edit or delete, and the response's
                        // row for it — that later write — then applies over the clean note.
                        // Left dirty, `applyDelta` would never apply that row (a dirty note
                        // is the server's to decide, by its push), and it would be re-pushed
                        // and refused on every sync.
                        //
                        // A note named in `refused` as `episode_limit`, `retry` or a code this
                        // build does not know was NOT written: it stays dirty. `invalid`
                        // is terminal for that body, so it is settled like the rest and not
                        // resent unchanged.
                        annotationService.markClean(pushedAt: pushedStamps.filter { !refusals.keepDirty.contains($0.key) })
                        if refusals.invalidCount > 0 {
                            logger.error("Pro sync: server refused \(refusals.invalidCount) pushed annotation(s) as invalid — terminal for that body, not resent")
                        }
                    }
                    // 2. Park the episodes of the notes refused for the limit, so the next pushes leave their live notes out.
                    if !refusals.limitedEpisodeUrls.isEmpty {
                        limitParking.park(episodeUrls: refusals.limitedEpisodeUrls, profileId: parkingProfileId)
                        logger.info("Pro sync: server refused notes on \(refusals.limitedEpisodeUrls.count) episode(s) for the account's episode limit — kept on this device, not pushed again until a delete frees a slot")
                    }
                    // 3. Release. A tombstone this push carried and the server did not refuse is a delete it confirmed, and it
                    // may have freed a slot: every parked episode is tried again on the next push. After step 2, because the
                    // server applies a push's items in order and a freed slot counts only for the items after it, so a note
                    // refused in this very push must go out again at once. Not read from `response.annotations`:
                    // that is the oldest page of the library, old tombstones included, on every push.
                    if dropped == 0, items.contains(where: { $0.deleted && !refusals.refusedIds.contains($0.id) }) {
                        limitParking.releaseEverything()
                    }
                    let stale = response.stale ?? 0
                    if stale > 0 {
                        // A stale refusal: the server holds something newer. Its copy wins;
                        // the refused items are not retried. The count names no ids, and
                        // needs none: every pushed note is settled to the server's row.
                        serverRefusedStaleItems = true
                        logger.info("Pro sync: server refused \(stale) of \(items.count) pushed annotations as stale — it holds a later edit or delete; adopting its copy, not retrying")
                    }
                    // Apply the full-state response from the push. It is the oldest page
                    // of the library, never the library: notes it leaves out are simply
                    // on a later page, and `applyDelta` only acts on rows it is given.
                    annotationService.applyDelta(response.annotations)
                    if let cursor = response.syncedAt { settingsManager.setAnnotationsSyncedAt(cursor, profileId: binding) }
                    annotationService.hardDeleteSyncedTombstones()
                    pushResponseWasCapped = response.hasMore ?? false
                    logger.info("Pro sync: pushed \(items.count) annotations (synced=\(response.synced ?? 0), dropped=\(dropped))")
                } catch let error as YourPodsProError where error.isSubscriptionRequired {
                    // If the profile changed meanwhile, filing the verdict would mark the new account free (mirrors the pull's 402).
                    if settingsManager.activeProfile?.id == bindingAtStart {
                        settingsManager.recordProVerdict(isPro: false)
                    } else {
                        logger.info("Pro sync: the active profile changed before the annotation push's 402 — no verdict recorded")
                    }
                    logger.info("Pro sync: annotation push answered 402 — this account is not Pro; notes stay dirty, nothing re-sent until the tier verdict changes")
                    return
                } catch {
                    logger.error("Pro sync: annotation push failed: \(error.localizedDescription)")
                    return
                }
            }
            // A capped push response means more notes are
            // waiting past its `syncedAt` — page on from there. After
            // a refusal, pull the delta too, so the server copy wins even for a refused
            // note whose row the push response did not carry.
            guard pushResponseWasCapped || serverRefusedStaleItems else { return }
            guard !Task.isCancelled else {
                logger.info("Pro sync: cancelled — not pulling after the annotation push")
                return
            }
            if pushResponseWasCapped {
                logger.info("Pro sync: annotation push response was capped (hasMore) — paging the rest")
            } else {
                logger.info("Pro sync: the server refused stale annotation pushes — pulling the delta so its copy wins")
            }
        }

        // The pull before the push already failed or fell short, and nothing went out after it: do not ask again this cycle.
        guard !(dirty.isEmpty && !heldBackForMerge.isEmpty) else {
            logger.info("Pro sync: only notes held back for the merge were dirty — not pulling again this cycle")
            return
        }
        await pullAnnotationPages(from: proClient, into: annotationService, settingsManager: settingsManager,
                                  binding: binding)
    }

    /// How a `pullAnnotationPages` drain ended.
    private enum AnnotationPullEnd {
        /// The delta was read to its end (`hasMore` false).
        case drained
        /// Cut short with the delta not fully read: a request that threw, the page cap with `hasMore` still true, or a
        /// cursor that stopped advancing.
        case incomplete
        /// A 402 (the verdict is recorded unless the profile changed), cancellation, or the active profile no longer being the
        /// one the sync started for.
        case stopped
    }

    /// Pull `GET /annotations?since=` pages until `hasMore` is false,
    /// each `since` the previous page's `syncedAt` exactly as the server sent it.
    ///
    /// Bounded three ways, so a server bug cannot spin it: `hasMore` absent (an older
    /// server) reads as false; a cursor that does not advance stops at once
    /// (the compare is inclusive, so a page whose rows all share the cursor would be
    /// re-served forever); and `maxAnnotationPagesPerCycle` caps the count, with the rest
    /// draining next cycle. Each page is applied and its cursor stored before the next
    /// pull, and cancellation stops the loop before any unapplied page moves the cursor.
    ///
    /// Returns how it ended (`AnnotationPullEnd`). Only the pull before a push reads it: a delta that did not reach its end
    /// (`.incomplete`: a thrown request, the page cap with `hasMore` still true, a cursor that stopped advancing) cannot be
    /// trusted to hold the newer edit, so the notes that need the merge are held back. The post-push and the regular pull
    /// ignore it: the rest drains next sync.
    @MainActor
    @discardableResult
    private func pullAnnotationPages(
        from proClient: any AnnotationSyncCapable,
        into annotationService: AnnotationService,
        settingsManager: SettingsManager,
        binding: String
    ) async -> AnnotationPullEnd {
        // `binding` is the profile the whole sync cycle started for, not the one active when this drain opened: a 402
        // is the verdict on the account whose request got it, and a switch earlier in the step must not move the binding.
        // The cursor is that profile's too: read and written under `binding`, never under whichever profile is active by then.
        for page in 1...Self.maxAnnotationPagesPerCycle {
            if page > 1, Task.isCancelled {
                logger.info("Pro sync: cancelled — stopping the annotation page drain after \(page - 1) page(s)")
                return .stopped
            }
            guard settingsManager.activeProfile?.id == binding else {
                logger.info("Pro sync: the active profile changed during the annotation pull — stopping before page \(page)")
                return .stopped
            }
            let since = settingsManager.annotationsSyncedAt(profileId: binding)
            let response: AnnotationSyncResponse
            do {
                response = try await proClient.pullAnnotations(since: since)
            } catch let error as YourPodsProError where error.isSubscriptionRequired {
                // If the profile changed meanwhile, filing the verdict would mark the new account free.
                if settingsManager.activeProfile?.id == binding {
                    settingsManager.recordProVerdict(isPro: false)
                } else {
                    logger.info("Pro sync: the active profile changed before the annotation pull's 402 — no verdict recorded")
                }
                logger.info("Pro sync: annotation pull answered 402 — this account is not Pro; no notes request until the tier verdict changes")
                return .stopped
            } catch {
                logger.error("Pro sync: annotation pull failed: \(error.localizedDescription)")
                return .incomplete
            }
            // Same gate as the push branch: applyDelta and the tombstone sweep are
            // writes, and the cursor must not advance past a delta we never applied.
            guard !Task.isCancelled else {
                logger.info("Pro sync: cancelled after annotation pull — skipping local apply")
                return .stopped
            }
            if !response.annotations.isEmpty {
                annotationService.applyDelta(response.annotations)
                annotationService.hardDeleteSyncedTombstones()
                logger.info("Pro sync: pulled \(response.annotations.count) annotation deltas (page \(page))")
                // A delete in the delta, from another device or this one's own coming back, may have freed an episode slot on
                // the server: the parked notes are tried again on the next push. Only a page that is news: the
                // pull is inclusive (`updated_at >= since`) and the answer's cursor sits on the newest row it returned, so a
                // tombstone that was the last write is served again on every pull until a newer write moves the cursor, and
                // releasing on each would have the parked notes refused and parked again every other sync. The cursor moved when
                // the answer's differs from the one sent — both are the server's strings, compared verbatim and never parsed — or
                // when none was sent (a full pull). The push response's own state never releases: it is the oldest page of the
                // library, old tombstones included, on every push.
                let cursorMoved = since == nil || response.syncedAt != since
                if cursorMoved, response.annotations.contains(where: \.deleted) {
                    annotationService.limitParking.releaseEverything()
                }
            }
            if let cursor = response.syncedAt { settingsManager.setAnnotationsSyncedAt(cursor, profileId: binding) }

            guard response.hasMore == true else { return .drained }
            guard let next = response.syncedAt, next != since else {
                logger.error("Pro sync: annotation delta reported hasMore but its cursor did not advance past \(since ?? "nil", privacy: .public) — stopping this cycle")
                return .incomplete
            }
        }
        logger.info("Pro sync: annotation page cap (\(Self.maxAnnotationPagesPerCycle)) reached — the rest drains next sync")
        return .incomplete
    }

    // MARK: - Translation Sync

    /// The most translation records one `POST /translations/sync` carries: the server's `maxSyncTranslations`. It drops the
    /// rest, uncoded, and counts them in `dropped`.
    static let translationPushBatch = 20

    /// The most one translations push body carries, by its records' own encoded size. The server answers a body past 1 MiB with
    /// `413`, and a long transcript travels alone; the margin under the limit holds the envelope.
    static let translationPushBodyBudget = 900 * 1024

    /// How many `GET /translations?since=` pages one cycle pulls while the server keeps saying `hasMore`. Bounded like
    /// `maxAnnotationPagesPerCycle`, so a server bug cannot spin the cycle; the rest drains next sync.
    static let maxTranslationPagesPerCycle = 20

    /// How one push of a batch ended.
    private enum TranslationPushOutcome {
        /// The server answered `2xx` and the answer decoded.
        case answered(TranslationsPushResponse)
        /// `413`: the body was over the server's 1 MiB limit.
        case tooLarge
        /// A 402, a failure, a reply that did not decode, or a sync that is no longer current: nothing is settled, the step ends.
        case stop
    }

    /// The by-episode read that answers for a set of pushed records: one episode, whichever of its two identities the
    /// records carry.
    private struct TranslationReadBack {
        let feedUrl: String
        let guid: String?
        let enclosureUrl: String?
        var items: [StoredTranslation]
    }

    /// Pull the translations delta, then push this profile's records.
    ///
    /// Runs only for the active YourPods profile the sync started under (`bindingAtStart`), with a translation-capable client and
    /// a library, and never while Pro sync writes are blocked: below Pro the app makes no translation call, and the 402 the
    /// server would answer is the same verdict. It does not check Ultra: the routes are Pro's.
    ///
    /// The pull comes first and a pull that failed or was cut short by a 402 or a cancellation ends the step: the pull's apply
    /// (`TranslationLibrary.applyPulled`) lets the pulled rows land under this device's newer copies, so pull-then-push never
    /// loses an edit. A pull that stopped on a stuck cursor or the page cap still lets the push run, because that apply and the
    /// server's own staleness guard make an unfinished pull safe.
    ///
    /// After each network await, and before any write to the library, the step checks that it is still current: not cancelled,
    /// and the profile it started for is still the active one (a sync that straddles `clearProfileData` would otherwise leave
    /// records bound to a profile that is gone).
    ///
    /// Internal rather than private so the gates can be driven directly by a test with a fake `TranslationSyncCapable` client.
    /// `recordSize` is the test seam of `translationPushPlan`: the encoded size of a record, nil for one that cannot be encoded.
    @MainActor
    func syncTranslations(
        library: TranslationLibrary?,
        settingsManager: SettingsManager,
        bindingAtStart: String?,
        recordSize: ((TranslationRecord) -> Int?)? = nil
    ) async {
        guard let library else {
            logger.debug("Pro sync: skipping translation sync — this device has no translation library")
            return
        }
        guard let translationClient = client as? any TranslationSyncCapable else {
            logger.debug("Pro sync: skipping translation sync — the client has no translation routes")
            return
        }
        guard let profile = settingsManager.activeProfile, profile.profileType == .yourpodsPro else {
            logger.debug("Pro sync: skipping translation sync — no active YourPods profile")
            return
        }
        guard profile.id == bindingAtStart else {
            logger.info("Pro sync: skipping translation sync — the active profile is not the one this sync started under")
            return
        }
        guard !settingsManager.proSyncWritesBlocked else {
            logger.info("Pro sync: translation sync skipped — this account's tier does not include it; local records stay waiting until it does")
            return
        }
        let binding = profile.id

        guard await pullTranslationPages(from: translationClient, into: library, binding: binding, settingsManager: settingsManager) else {
            return
        }
        // The pull can take long, and a 402 elsewhere may have turned the account free meanwhile.
        guard !settingsManager.proSyncWritesBlocked else {
            logger.info("Pro sync: translation push skipped — Pro writes became blocked during the pull")
            return
        }

        let pending = await library.pending(binding: binding)
        guard !pending.isEmpty else {
            logger.debug("Pro sync: no translation records waiting to go up")
            return
        }
        let plan = Self.translationPushPlan(pending, recordSize: recordSize)
        for item in plan.unencodable {
            guard translationStepIsCurrent(binding: binding, settingsManager: settingsManager, at: "before settling an unencodable translation record") else { return }
            // Settled on this device: it is not sent, and not tried again until the listener changes it. `releaseAll` keeps a record
            // with a drop code as a local one, so a profile change loses nothing.
            logger.error("Pro sync: a \(item.record.kind.rawValue, privacy: .public) translation record (\(item.record.lang, privacy: .public)) cannot be encoded — kept on this device, not sent until it changes")
            await library.markPushed([item], dropped: [0: "unencodable"])
        }
        var staleItems: [StoredTranslation] = []
        for batch in plan.batches {
            guard translationStepIsCurrent(binding: binding, settingsManager: settingsManager, at: "before a translation batch") else { return }
            guard await pushAndSettleTranslations(batch, to: translationClient, into: library, binding: binding,
                                                  settingsManager: settingsManager, staleItems: &staleItems) else { return }
        }
        await readBackStaleTranslations(staleItems, from: translationClient, into: library, binding: binding, settingsManager: settingsManager)
    }

    /// True while the translation step may still write: the task is not cancelled and the profile the step started for is still
    /// the active one. `at` names the point for the log.
    private func translationStepIsCurrent(binding: String, settingsManager: SettingsManager, at point: String) -> Bool {
        if Task.isCancelled {
            logger.info("Pro sync: cancelled \(point, privacy: .public) — the translation step stops here")
            return false
        }
        return translationProfileIsStillActive(binding: binding, settingsManager: settingsManager, at: point)
    }

    /// True while the profile the translation step started for is still the active one.
    private func translationProfileIsStillActive(binding: String, settingsManager: SettingsManager, at point: String) -> Bool {
        guard settingsManager.activeProfile?.id == binding else {
            logger.info("Pro sync: the active profile changed \(point, privacy: .public) — the translation step stops here")
            return false
        }
        return true
    }

    /// Pull `GET /translations?since=` pages until `hasMore` is not true, each `since` the previous page's `syncedAt`
    /// exactly as the server sent it, stored per profile.
    ///
    /// A short page can still have `hasMore: true` (the page ends at the 8 MiB text budget), so only `hasMore != true` means
    /// caught up. A cursor that does not advance, or the page cap, ends the pull with the rest left for next cycle, and still
    /// returns `true`: the push may go on. Each page is applied by `TranslationLibrary.applyPulled` and its cursor stored before the next
    /// pull. Returns `false` when the step must end: a 402 (the verdict is recorded), a failed pull, a cancellation, or a
    /// profile change.
    @MainActor
    private func pullTranslationPages(
        from client: any TranslationSyncCapable,
        into library: TranslationLibrary,
        binding: String,
        settingsManager: SettingsManager
    ) async -> Bool {
        for page in 1...Self.maxTranslationPagesPerCycle {
            if page > 1, !translationStepIsCurrent(binding: binding, settingsManager: settingsManager, at: "before translation page \(page)") {
                return false
            }
            let since = settingsManager.translationsSyncedAt(profileId: binding)
            let response: TranslationsDeltaResponse
            do {
                response = try await client.pullTranslations(since: since)
            } catch let error as YourPodsProError where error.isSubscriptionRequired {
                // The 402 is the verdict on the account whose request got it; if the profile changed meanwhile, filing it would
                // mark the new account free.
                if translationProfileIsStillActive(binding: binding, settingsManager: settingsManager, at: "before recording the 402 of the translations pull") {
                    settingsManager.recordProVerdict(isPro: false)
                }
                logger.info("Pro sync: translations pull answered 402 — this account is not Pro; no translation request until the tier verdict changes")
                return false
            } catch {
                if Task.isCancelled || error.isCancellationError {
                    logger.info("Pro sync: translations pull cancelled")
                } else {
                    // A 404 is a server without the translation routes; a DecodingError is a wrong-typed envelope. Either way the
                    // cursor stays and nothing is applied.
                    logger.error("Pro sync: translations pull failed: \(error.localizedDescription) — the cursor stays, the records wait")
                }
                return false
            }
            guard translationStepIsCurrent(binding: binding, settingsManager: settingsManager, at: "after the translations pull") else {
                return false
            }
            let unwritten = await library.applyPulled(response.items, binding: binding) {
                translationProfileIsStillActive(binding: binding, settingsManager: settingsManager, at: "while applying translation page \(page)")
            }
            if response.skipped > 0 {
                logger.info("Pro sync: \(response.skipped) pulled translation record(s) did not decode and were skipped (page \(page))")
            }
            // `applyPulled` stops at the first row for which the profile is no longer the active one, so a page is applied whole
            // only while it is. Its cursor is stored only for a profile that still exists, because `clearProfileData` forgets the
            // cursor with the profile; a page that stopped at a profile change stores none.
            guard translationProfileIsStillActive(binding: binding, settingsManager: settingsManager, at: "while applying translation page \(page)") else {
                return false
            }
            // A row the library could not write (an unloaded store, a failed write) holds the cursor where it was, so the page
            // comes again next cycle. The same `since` would only answer the same page, so the pull ends here; the push may go on.
            guard unwritten == 0 else {
                logger.error("Pro sync: \(unwritten) translation record(s) of page \(page) could not be written — the cursor stays, the page is pulled again next cycle")
                return true
            }
            if let cursor = response.syncedAt { settingsManager.setTranslationsSyncedAt(cursor, profileId: binding) }

            guard response.hasMore == true else { return true }
            guard let next = response.syncedAt, next != since else {
                logger.error("Pro sync: translations delta reported hasMore but its cursor did not advance past \(since ?? "nil", privacy: .public) — stopping this cycle")
                return true
            }
        }
        logger.info("Pro sync: translations page cap (\(Self.maxTranslationPagesPerCycle)) reached — the rest drains next sync")
        return true
    }

    /// Cuts `items` (this profile's records waiting to go up, oldest edit first) into push batches of at most
    /// `translationPushBatch` records and at most `translationPushBodyBudget` bytes of encoded record. A record over the budget
    /// cannot be made smaller and goes alone (the server may still answer it `413`).
    ///
    /// A record whose push body cannot be encoded is in no batch, and comes back in `unencodable`: sized as nothing and sent, it
    /// would fail every batch it sat in, and being the oldest it would sit in the first one on every cycle. `recordSize` is the
    /// encoded size of a record, or nil when it cannot be encoded (a test's seam; nil here means the real camelCase encoder).
    static func translationPushPlan(_ items: [StoredTranslation], recordSize: ((TranslationRecord) -> Int?)? = nil)
        -> (batches: [[StoredTranslation]], unencodable: [StoredTranslation]) {
        let encoder = YourPodsProClient.camelCaseEncoder()
        let size = recordSize ?? { try? encoder.encode($0.forPush).count }
        var sendable: [StoredTranslation] = []
        var sizes: [Int] = []
        var unencodable: [StoredTranslation] = []
        for item in items {
            if let bytes = size(item.record) {
                sendable.append(item)
                sizes.append(bytes)
            } else {
                unencodable.append(item)
            }
        }
        let batches = annotationChunkRanges(itemSizes: sizes, maxItems: translationPushBatch, maxBytes: translationPushBodyBudget)
            .map { Array(sendable[$0]) }
        return (batches, unencodable)
    }

    /// The push batches of `translationPushPlan`, without the records it cannot encode.
    static func translationBatches(_ items: [StoredTranslation]) -> [[StoredTranslation]] {
        translationPushPlan(items).batches
    }

    /// Pushes `batch` and settles the answer in the library. Records the server called stale are added to `staleItems` for the
    /// read-back, except the ones it dropped. A `413` on a batch sends its records one by one; a `413` on one record is final:
    /// it is remembered as `too_large` and not sent again until it changes. Returns `false` when the step must end.
    @MainActor
    private func pushAndSettleTranslations(
        _ batch: [StoredTranslation],
        to client: any TranslationSyncCapable,
        into library: TranslationLibrary,
        binding: String,
        settingsManager: SettingsManager,
        staleItems: inout [StoredTranslation]
    ) async -> Bool {
        switch await pushTranslationBatch(batch, to: client, binding: binding, settingsManager: settingsManager) {
        case .stop:
            return false
        case .answered(let response):
            // The first code per index: a record is named once.
            var dropped: [Int: String] = [:]
            for refusal in response.errors ?? [] where dropped[refusal.index] == nil {
                dropped[refusal.index] = refusal.code
            }
            // Accounting: `dropped` counts the items past the server's batch cap as well, and gives them no `errors[]`
            // entry. The server never looked at those, from the tail of the batch, so they stay pending for the next cycle; only
            // an item with a code is terminal.
            let overflow = min(batch.count, max(0, (response.dropped ?? 0) - (response.errors?.count ?? 0)))
            let looked = batch.count - overflow
            if overflow > 0 {
                logger.error("Pro sync: the server counted \(overflow) translation record(s) past its batch cap as dropped, with no code — they stay pending and go up next cycle")
            }
            await library.markPushed(Array(batch.prefix(looked)), dropped: dropped)
            logger.info("Pro sync: pushed \(batch.count) translation record(s) (synced=\(response.synced ?? 0), stale=\(response.stale ?? 0), dropped=\(response.dropped ?? 0))")
            if (response.stale ?? 0) > 0 {
                // A stale refusal: the server holds something newer. Its copy wins, so each pushed episode is read back; the reply
                // names no ids, and a dropped record is not one the server judged stale, nor is one it never looked at.
                logger.info("Pro sync: the server called \(response.stale ?? 0) translation record(s) stale — reading their episodes back")
                staleItems += batch.prefix(looked).enumerated().filter { dropped[$0.offset] == nil }.map(\.element)
            }
            return true
        case .tooLarge:
            guard batch.count > 1 else {
                logger.error("Pro sync: the server refused a translation record as over its body limit (413) — kept as too_large, not sent again until it changes")
                await library.markPushed(batch, dropped: [0: "too_large"])
                return true
            }
            logger.info("Pro sync: a batch of \(batch.count) translation records was over the body limit (413) — sending them one by one")
            for item in batch {
                guard translationStepIsCurrent(binding: binding, settingsManager: settingsManager, at: "before re-sending a translation record alone") else {
                    return false
                }
                guard await pushAndSettleTranslations([item], to: client, into: library, binding: binding,
                                                      settingsManager: settingsManager, staleItems: &staleItems) else {
                    return false
                }
            }
            return true
        }
    }

    /// `POST /translations/sync` for one batch. The reply is returned only while the sync is still current, because the caller
    /// writes to the library with it.
    @MainActor
    private func pushTranslationBatch(
        _ batch: [StoredTranslation],
        to client: any TranslationSyncCapable,
        binding: String,
        settingsManager: SettingsManager
    ) async -> TranslationPushOutcome {
        do {
            let response = try await client.pushTranslations(batch.map(\.record))
            guard translationStepIsCurrent(binding: binding, settingsManager: settingsManager, at: "after the translations push") else {
                logger.info("Pro sync: the translations push was answered, but the sync is no longer current — the reply is applied next cycle")
                return .stop
            }
            return .answered(response)
        } catch let error as YourPodsProError where error.isSubscriptionRequired {
            // See the pull: the verdict is for the account whose request got the 402.
            if translationProfileIsStillActive(binding: binding, settingsManager: settingsManager, at: "before recording the 402 of the translations push") {
                settingsManager.recordProVerdict(isPro: false)
            }
            logger.info("Pro sync: translations push answered 402 — this account is not Pro; records stay waiting until the tier verdict changes")
            return .stop
        } catch YourPodsProError.httpError(let status) where status == 413 {
            guard translationStepIsCurrent(binding: binding, settingsManager: settingsManager, at: "after the translations push was refused as too large") else {
                return .stop
            }
            return .tooLarge
        } catch is DecodingError {
            // A 2xx whose body does not decode: the server has already written the items, so the outcome is unknown. Nothing is
            // marked pushed or released, and it is not a terminal answer; the server's `updatedAt` guard makes the re-push next cycle
            // idempotent.
            logger.error("Pro sync: the translations push reply did not decode — outcome unknown, the batch is sent again next cycle")
            return .stop
        } catch {
            if Task.isCancelled || error.isCancellationError {
                logger.info("Pro sync: translations push cancelled")
            } else {
                logger.error("Pro sync: translations push failed: \(error.localizedDescription) — the records wait")
            }
            return .stop
        }
    }

    /// Groups pushed records by the by-episode read that answers for them (the read matches the GUID or the enclosure
    /// URL and returns both identities' rows). A record with a GUID joins the group of its feed and GUID; a record with none
    /// joins the group of a GUID record of the same feed and enclosure, so the two tombstones of one remove cost one read.
    nonisolated private static func translationReadBackGroups(_ items: [StoredTranslation]) -> [TranslationReadBack] {
        var groups: [TranslationReadBack] = []
        for item in items where item.record.guid != nil {
            if let index = groups.firstIndex(where: { $0.guid == item.record.guid && UltraFeedKey.key($0.feedUrl) == UltraFeedKey.key(item.record.feedUrl) }) {
                groups[index].items.append(item)
            } else {
                groups.append(TranslationReadBack(feedUrl: item.record.feedUrl, guid: item.record.guid,
                                                  enclosureUrl: item.record.enclosureUrl, items: [item]))
            }
        }
        for item in items where item.record.guid == nil {
            let covering = groups.firstIndex {
                item.record.enclosureUrl != nil && $0.enclosureUrl == item.record.enclosureUrl
                    && UltraFeedKey.key($0.feedUrl) == UltraFeedKey.key(item.record.feedUrl)
            }
            if let covering {
                groups[covering].items.append(item)
            } else {
                groups.append(TranslationReadBack(feedUrl: item.record.feedUrl, guid: nil,
                                                  enclosureUrl: item.record.enclosureUrl, items: [item]))
            }
        }
        return groups
    }

    /// The by-episode read after a stale answer (the server's copy wins): one read per episode, and for
    /// every pushed record of it the library adopts the server's copy, or forgets the record when the server holds none (it holds
    /// a newer delete). A failed read ends the read-back: the next pull brings the same copies.
    @MainActor
    private func readBackStaleTranslations(
        _ items: [StoredTranslation],
        from client: any TranslationSyncCapable,
        into library: TranslationLibrary,
        binding: String,
        settingsManager: SettingsManager
    ) async {
        for group in Self.translationReadBackGroups(items) {
            guard translationStepIsCurrent(binding: binding, settingsManager: settingsManager, at: "before a stale-translation read") else { return }
            let answer: TranslationItemList
            do {
                answer = try await client.episodeTranslations(feedUrl: group.feedUrl, guid: group.guid, enclosureUrl: group.enclosureUrl)
            } catch {
                if Task.isCancelled || error.isCancellationError {
                    logger.info("Pro sync: translation read-back cancelled")
                } else {
                    logger.error("Pro sync: translation read-back failed: \(error.localizedDescription) — the next pull brings the server's copy")
                }
                return
            }
            guard translationStepIsCurrent(binding: binding, settingsManager: settingsManager, at: "after a stale-translation read") else { return }
            if answer.skipped > 0 {
                logger.info("Pro sync: \(answer.skipped) row(s) of a by-episode translation answer did not decode — a record is adopted only when its own server copy is among the rows that did")
            }
            for item in group.items {
                // Each adoption is a library write behind its own await, so each re-checks.
                guard translationStepIsCurrent(binding: binding, settingsManager: settingsManager, at: "before adopting a server copy") else { return }
                // Absence from the answer reads as "the server holds a newer delete" and forgets the record, so it is only safe when
                // nothing was left out of the answer; a skipped row may be this record's own copy.
                if answer.skipped > 0, TranslationLibrary.serverCopy(of: item.record, in: answer.items) == nil {
                    logger.info("Pro sync: a translation record's server copy is not among the rows that decoded — it is left as it is")
                    continue
                }
                await library.adoptServerCopies(answer.items, replacing: item, binding: binding)
            }
        }
    }

    /// What a push's `refused` list says about the items that were pushed. Ids are the ones pushed, so they key
    /// `pushedStamps` directly: the server names a well-formed id in lowercase and a malformed one as sent, and the match is
    /// on the lowercased spelling.
    private struct AnnotationPushRefusals {
        /// Pushed ids the server did not write and that are not settled: `episode_limit`, `retry`, and any code not known.
        var keepDirty: Set<String> = []
        /// Every pushed id the server refused, whatever the code.
        var refusedIds: Set<String> = []
        /// The episodes of the live notes refused for the limit.
        var limitedEpisodeUrls: Set<String> = []
        /// How many pushed notes were refused `invalid`.
        var invalidCount = 0
        /// How many refused ids named no note of this push.
        var unmatchedCount = 0
    }

    private static func refusals(in response: AnnotationSyncResponse, pushed items: [SyncAnnotationItem]) -> AnnotationPushRefusals {
        var result = AnnotationPushRefusals()
        guard let refused = response.refused, !refused.isEmpty else { return result }
        let pushedByLowercasedId = Dictionary(items.map { ($0.id.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        for refusal in refused {
            // An id this push did not carry names nothing of ours to keep or park.
            guard let item = pushedByLowercasedId[refusal.id.lowercased()] else {
                result.unmatchedCount += 1
                continue
            }
            result.refusedIds.insert(item.id)
            switch AnnotationRefusalCode(rawValue: refusal.code) ?? .retry {
            case .episodeLimit:
                result.keepDirty.insert(item.id)
                result.limitedEpisodeUrls.insert(item.episodeUrl)
            case .retry:
                result.keepDirty.insert(item.id)
            case .invalid:
                result.invalidCount += 1
            }
        }
        return result
    }

    /// Build the wire item for one dirty annotation, attaching an episode
    /// snapshot when this is the first annotation synced for that episode.
    /// Factored out of `syncAnnotations` so chunking can call it per-chunk
    /// without duplicating the mapping logic.
    private static func syncItem(for annotation: Annotation, annotationService: AnnotationService) -> SyncAnnotationItem {
        var item = SyncAnnotationItem(
            id: annotation.annotationId,
            episodeUrl: annotation.episodeUrl,
            podcastUrl: annotation.podcastUrl,
            episodeGuid: annotation.episodeGuid,
            timestampSec: annotation.timestampSec,
            noteText: annotation.noteText,
            chapterTitle: annotation.chapterTitle,
            chapterStartSec: annotation.chapterStartSec,
            transcriptText: annotation.transcriptText,
            transcriptStartSec: annotation.transcriptStartSec,
            transcriptEndSec: annotation.transcriptEndSec,
            color: annotation.color,
            tags: annotation.tags,
            deleted: annotation.isSoftDeleted,
            // The local edit or delete time — `deleteAnnotation` moves it too, so a
            // tombstone carries its own moment, not the last edit's.
            updatedAt: annotation.updatedAt
        )
        if annotationService.needsSnapshot(for: annotation.episodeUrl),
           let podcastTitle = annotation.podcastTitle,
           let episodeTitle = annotation.episodeTitle {
            item.snapshot = AnnotationSnapshotInfo(
                podcastTitle: podcastTitle,
                episodeTitle: episodeTitle,
                artUrl: annotation.artUrl,
                description: annotation.episodeDescription,
                durationSec: annotation.durationSec,
                transcriptUrl: annotation.transcriptUrl
            )
        }
        return item
    }

    // MARK: - Server Conflict Merge

    /// Merge server-side position conflicts into the locally-detected set,
    /// de-duplicating by the episode's audio URL. The server keys each conflict by
    /// `episodeUrl`, which equals the local `SyncConflict.audioUrl`; GUIDs are kept
    /// as a fallback key. Previously this compared `episodeUrl` against a set of
    /// local *GUIDs*, so the guard never fired and the same episode surfaced twice
    /// in the Sync Conflicts sheet (one local row with title/artwork, one server
    /// row showing the raw URL).
    static func mergedServerPositionConflicts(
        local: [SyncConflict],
        server: [ProServerConflict]
    ) -> [SyncConflict] {
        var existingKeys = Set(local.compactMap(\.audioUrl))
        existingKeys.formUnion(local.map(\.episodeGuid))

        var result: [SyncConflict] = []
        for sc in server {
            // Seconds arrive as unchecked float64 and `Int(_:)` traps outside `Int`'s range. An absent position is 0, as
            // before; one that is present but not a usable number of seconds raises no row, so nothing offers a position
            // nobody held. Converted before the key is claimed, so an unusable row cannot shadow a usable one.
            guard let localPosition = EpisodeActionSyncService.wholeSeconds(fromWire: sc.localPosition ?? 0),
                  let serverPosition = EpisodeActionSyncService.wholeSeconds(fromWire: sc.serverPosition ?? 0) else {
                Logger(subsystem: "com.yourpods", category: "sync.pro")
                    .error("No conflict row for a server conflict: a position is not a usable number of seconds")
                continue
            }
            guard existingKeys.insert(sc.episodeUrl).inserted else { continue }
            // Carry the metadata the server already resolved. `enrichSyncConflict`
            // backfills title/podcast/art from RSS on the GET, and discarding it here
            // is why a server-surfaced row rendered as a bare URL next to a local row
            // that had all three.
            result.append(SyncConflict(
                // The server's own GUID when it has one; the episode URL stands
                // in when it does not, which `resolveConflict` then detects and
                // withholds from the wire so COALESCE cannot stamp a URL into
                // `playback_states.episode_guid`.
                episodeGuid: sc.episodeGuid ?? sc.episodeUrl,
                // The server enriches these from the feed precisely so clients
                // stop rendering hashed filenames; the model had no field for
                // any of them, so every server row showed a raw URL.
                episodeTitle: sc.episodeTitle,
                podcastTitle: sc.podcastTitle,
                podcastUrl: sc.podcastUrl,
                artworkUrl: sc.artUrl,
                audioUrl: sc.episodeUrl,
                // Seconds arrive as float64; SyncConflict counts whole seconds.
                localPosition: localPosition,
                serverPosition: serverPosition,
                // `deliverConflicts` replaces an already-pending row only when
                // the new one is newer, so a hard-coded 0 meant a re-reported
                // conflict could never refresh its positions.
                serverTimestamp: EpisodeAction.parseTimestamp(sc.updatedAt),
                // An unusable duration is no duration. An in-range one is kept as sent, -1 included.
                totalDuration: sc.duration.flatMap(EpisodeActionSyncService.wholeSeconds(fromWire:)),
                occurrenceCount: sc.occurrenceCount ?? 1,
                // Absent means "not known to be played" — the deployed server predates
                // the field, and reading a missing key as `true` would relabel every
                // conflict on production as finished.
                serverCompleted: sc.serverCompleted ?? false,
                // Whose position `localPosition` is. Dropping it here is what left the
                // sheet unable to tell this device's row from another's.
                deviceId: sc.deviceId,
                // This row came from `GET /sync-conflicts`, so the server is holding it.
                isServerOriginated: true
            ))
        }
        return result
    }
}

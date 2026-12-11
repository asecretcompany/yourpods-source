// ─── YourPods Pro ────────────────────────────────────────────────────────
// SyncClient abstracts the sync backend so PodcastManager and
// PlayerManager work identically with gPodder or YourPods Pro.
// The app does NOT require YourPods Pro — gPodder and Vault Mode
// are fully supported without it.
//
// For up-to-date information on the app source and YourPods Pro
// spec/source, visit: https://opensource.yourpods.app
// ─────────────────────────────────────────────────────────────────────────

import Foundation

/// Unified sync protocol that both `GPodderClient` and `YourPodsProClient` conform to.
///
/// `PodcastManager` and `PlayerManager` depend on this protocol, not concrete client types.
/// This allows the app to swap sync backends transparently based on the profile type.
protocol SyncClient: Actor {
    
    // MARK: - Subscriptions
    
    /// Push subscription changes to the server.
    /// - Parameters:
    ///   - add: Feed URLs to subscribe to.
    ///   - remove: Feed URLs to unsubscribe from.
    ///   - deviceId: The device identifier for this client.
    /// - Returns: Any URL rewrites the server applied.
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite]
    
    /// Pull subscription changes from the server since the given timestamp.
    /// - Parameters:
    ///   - deviceId: The device identifier for this client.
    ///   - since: Unix timestamp of last sync (0 for full sync).
    /// - Returns: Subscription delta (added/removed URLs + server timestamp).
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta
    
    /// Whether `pullSubscriptionChanges` returns the complete subscription list
    /// (not just a delta). When `true`, the `add` array in `SubscriptionDelta`
    /// represents ALL server subscriptions, enabling remote deletion detection
    /// on every sync — not just when `since == 0`.
    var returnsFullSubscriptionList: Bool { get }
    
    // MARK: - Episode Actions / Playback
    
    /// Upload a batch of episode actions (play positions, new, download, etc.).
    /// - Returns: Any URL rewrites the server applied.
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite]
    
    /// Fetch episode actions from the server since the given timestamp.
    /// - Parameter since: Unix timestamp of last sync (0 for full sync).
    /// - Returns: Array of episode actions from the server.
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction]
    
    /// Fetch episode actions with server-provided timestamp for since advancement.
    /// Default implementation wraps `getEpisodeActions` with nil server timestamp.
    /// Clients that parse server timestamps should override this method.
    func getEpisodeActionsPage(since: Int) async throws -> EpisodeActionsPage
    
    // MARK: - Queue Sync (YourPods Pro only)
    
    /// Whether this sync backend supports full queue synchronization.
    /// `false` for gPodder, `true` for YourPods Pro.
    var supportsQueueSync: Bool { get }
    
    /// Push the full queue to the server, replacing server state.
    /// Returns the server's authoritative merged queue from the response, along with any explicitly dropped items.
    /// Only call when `supportsQueueSync` is `true`.
    @discardableResult
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult
    
    /// Pull the server queue.
    /// Only call when `supportsQueueSync` is `true`.
    func getQueue() async throws -> [QueueSyncItem]

    /// Push the full queue with an optimistic-concurrency base version.
    /// The server applies only if `baseVersion` matches its current queue version,
    /// otherwise it returns 409 → `YourPodsProError.conflict`. `nil` = unconditional
    /// full-replace (legacy / no CAS). The default impl ignores the version, so the
    /// many test spies and gPodder need not implement it.
    @discardableResult
    func syncQueue(items: [QueueSyncItem], baseVersion: Int64?) async throws -> QueueSyncResult

    /// Pull the server queue together with its current version token.
    /// The default impl returns `getQueue()`'s items with `version: nil`.
    func getQueueWithVersion() async throws -> QueueSyncPullResult

    /// `syncQueue(items:baseVersion:)` that also declares what this build can hold in Up Next. The default impl ignores
    /// the declaration and forwards to `syncQueue(items:baseVersion:)`.
    @discardableResult
    func syncQueue(items: [QueueSyncItem], baseVersion: Int64?, declaration: QueueClipDeclaration?) async throws -> QueueSyncResult

    /// `getQueueWithVersion()` that also declares what this build can hold in Up Next. The default impl ignores the
    /// declaration and forwards to `getQueueWithVersion()`.
    func getQueueWithVersion(declaration: QueueClipDeclaration?) async throws -> QueueSyncPullResult

    /// Delete a single queue item on the server (tombstone).
    /// Called when the user removes an episode from the queue on a Pro account.
    /// Only call when `supportsQueueSync` is `true`.
    func deleteQueueItem(episodeUrl: String) async throws

    /// Delete one clip row (a moment or topic in Up Next) by its clip id, leaving the episode's own row and its other
    /// clip rows. `deleteQueueItem(episodeUrl:)` would remove every row of that URL. No-op default.
    /// Only call when `supportsQueueSync` is `true`.
    func deleteQueueClip(episodeUrl: String, clipId: String) async throws

    /// Additively add a single episode to the server queue (explicit user re-add).
    /// Goes through POST /queue/add, which server-side clears completed + the deletion
    /// tombstone and resets position — unlike the full-replace syncQueue, this is
    /// additive so it can't clobber an item another device just added. No-op default.
    /// Returns the server queue version when the successful response includes a readable
    /// version; older or stripped response bodies return nil.
    @discardableResult
    func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int?

    // MARK: - Playback Sync (YourPods Sync / Pro)
    
    /// Push current playback state for a specific episode.
    /// Used by the orchestrator to push `nowPlaying: true` with `deviceId`
    /// before queue sync, enabling cross-device handoff.
    ///
    /// `baseVersion` is the CAS baseline and is **required at every call
    /// site** — deliberately not defaulted. Swift protocol requirements cannot carry
    /// default values, so a defaulted parameter on the concrete type would stop it
    /// witnessing this requirement and dispatch silently to the no-op below. That has
    /// shipped twice. It also means every push has to make a conscious baseline decision
    /// at compile time rather than inheriting the legacy last-write-wins path by omission:
    ///
    /// - `nil` → legacy LWW. Correct only where no baseline is tracked yet.
    /// - `0`   → "I believe no row exists" (`PlaybackReconciler.baseVersionForPush`).
    /// - `N`   → the version last agreed with the server.
    ///
    /// `metadata` is what the row says about its episode — its title, its show's title and its artwork URL, so the
    /// web player can list it — and is required at every call site for the same reason: pass `nil` where the caller knows none.
    ///
    /// Returns the per-episode outcome, or `nil` for clients/servers that do not answer
    /// with one. `conflicts[]` is the caller's work: a conflict nobody reads is a conflict
    /// nobody resolves, and the divergence it reported stays on screen.
    @discardableResult
    func syncPlayback(
        podcastUrl: String,
        episodeUrl: String,
        episodeGuid: String?,
        positionSec: Double?,
        durationSec: Double?,
        nowPlaying: Bool?,
        completed: Bool?,
        deviceId: String?,
        clientUpdatedAt: Date?,
        baseVersion: Int64?,
        metadata: PlaybackRowMetadata?
    ) async throws -> ProPlaybackSyncResponse?

    /// Whether `syncPlaybackBatch` sends its items as one request. The completion drain sends a client that does 50
    /// completions a request, and one that does not one `syncPlayback` each.
    var supportsPlaybackBatch: Bool { get }

    /// Push several playback states as one `POST /playback/sync` array body. The server writes each item on its own
    /// and names in `accepted[]` the ones it wrote; a failure of the request is a failure of every item. Returns `nil` when
    /// the answer carries no acks. Only call when `supportsPlaybackBatch` is `true`.
    ///
    /// ⚠️ The concrete witness must match this signature exactly, or every `any SyncClient` caller reaches the no-op default.
    func syncPlaybackBatch(_ items: [ProPlaybackSyncRequest]) async throws -> ProPlaybackSyncResponse?

    /// Push episode actions and report the `version` each accepted write earned.
    ///
    /// On Pro these actions are `POST /playback/sync` items, so every one of them bumps
    /// the row's version — this is the highest-frequency writer there is, firing on the
    /// user's sync interval throughout playback. Discarding the answer is what left every
    /// baseline stale from the first progress ping onward.
    ///
    /// They go out versionless on purpose and stay that way: they are gPodder-shaped rows
    /// replayed from an outbox, carrying their own (often old) event times and no
    /// per-episode baseline to speak for. Making them conditional would strand them.
    /// The ack is the part that was missing, not the baseline.
    ///
    /// - Returns: `nil` when the server's `accepted[]` could not be determined —
    ///   no network call was made (nothing to send), the body predates per-row versions, or it
    ///   failed to decode — and a **present, possibly-empty** array when it was
    ///   determined. `EpisodeActionSyncService.flushOutboxReturningCount` trusts this
    ///   distinction: a present array gates which outbox entries it may remove
    ///   (a 200 is not proof of persistence for entries absent from it);
    ///   `nil` means it cannot know and falls back to trusting the send, exactly as
    ///   before this fix. Collapsing `nil` and `[]` to the same "nothing accepted"
    ///   would strand every gPodder outbox entry (whose protocol default has no ack
    ///   channel at all) forever against the outbox's entry cap.
    func uploadEpisodeActionsRecordingVersions(
        _ actions: [EpisodeAction]
    ) async throws -> [ProPlaybackSyncResponse.Accepted]?

    /// The newest event time (Unix seconds, floored) the server holds for each episode URL: what Force Push compares its
    /// local actions against, so that it sends only an action the server does not already have.
    ///
    /// Event time, not arrival time: a row's `clientUpdatedAt` for YourPods Pro (gate on it, never on
    /// `updatedAt`, which the server bumps on every write including one whose position the merge rejected), an action's
    /// own timestamp for gPodder. An episode the server has no row for is absent.
    func serverEpisodeEventTimes() async throws -> [String: Int]

    /// Get the most recent playback state from the server.
    /// Used by `reconcileNowPlayingWithServer()` to detect cross-device completion.
    /// Returns nil for gPodder/Vault (default no-op).
    func getCurrentPlayback() async throws -> ProPlaybackState?

    /// The server's own playback row for ONE episode (`GET /playback/current?episodeUrl=`), with none of
    /// `getCurrentPlayback()`'s fallback to the newest unfinished row. `nil` when the server holds no row
    /// for the episode. Used by the now-playing reconcile to order a not-now-playing row against the
    /// loaded episode's, and by the read-first re-add before a `/queue/add`
    /// (`PlayerManager.requeueUnlessFinished`), which asks only a client whose
    /// `supportsPlaybackReconciliation` is true. Returns nil for gPodder/Vault (default no-op).
    ///
    /// The signature must match `YourPodsProClient.getPlaybackState(episodeUrl:)` exactly: any difference
    /// silently binds the default below instead (see `GetCurrentPlaybackDispatchTests`).
    func getPlaybackState(episodeUrl: String) async throws -> ProPlaybackState?

    /// Authoritatively mark an episode unplayed on the server (relisten / mark-unplayed):
    /// clears completed + now-playing, resets position to 0, propagates via the delta.
    /// No-op for gPodder/Vault (default).
    func uncompletePlayback(
        podcastUrl: String,
        episodeUrl: String,
        episodeGuid: String?,
        clientUpdatedAt: Date?
    ) async throws

    /// Resolve a proposed feed-URL rewrite.
    ///
    /// `accept` is a required part of the wire shape, not a convenience: the handler renames
    /// the subscription only when it is true, and Go decodes an absent bool to `false`, so
    /// omitting it turns the user's Accept into a Reject.
    ///
    /// **Throws on failure, and the caller must treat that as "not resolved."** The local
    /// rename may only be committed after this returns, or the library and the server end up
    /// permanently disagreeing about the feed with no way to retry.
    @discardableResult
    func resolveUrlRewrite(oldUrl: String, newUrl: String, accept: Bool) async throws -> ProResolveUrlRewriteResponse

    /// Whether this client supports cross-device playback reconciliation.
    /// `true` for YourPods Pro (has `/playback/current` endpoint).
    /// `false` for gPodder/Vault (default).
    var supportsPlaybackReconciliation: Bool { get }
    
    // MARK: - Settings Sync (YourPods Pro only)
    
    /// Whether this sync backend supports settings synchronization.
    /// `false` for gPodder, `true` for YourPods Pro.
    var supportsSettingsSync: Bool { get }
    
    // MARK: - Global Profile Settings Sync (YourPods Pro only)
    
    /// Push global profile settings to the server.
    /// - Parameters:
    ///   - profileName: The profile name to push settings for.
    ///   - payload: The settings payload (server key format).
    func patchProfileSettings(profileName: String, payload: [String: AnyCodableValue]) async throws
    
    /// Pull global profile settings from the server.
    /// - Parameter profileName: The profile name to pull settings for.
    /// - Returns: The server's profile settings, or `nil` if none exist.
    func getProfileSettings(profileName: String) async throws -> ProProfileSettings?
    
    // MARK: - Per-Podcast Settings Sync (YourPods Pro only)
    
    /// Pull every per-podcast setting override from the server: a full pull.
    /// - Parameters:
    ///   - profileName: The profile name to pull settings for.
    ///   - since: Not honored by any client: pass nil. The server's delta cursor is an opaque string a `Date` would
    ///     re-format, so a delta pull is `pullPodcastSettingsPage`.
    /// - Returns: Array of per-podcast setting overrides.
    func pullPodcastSettings(profileName: String, since: Date?) async throws -> [ProPodcastSetting]

    /// Pull per-podcast setting overrides as a delta page.
    ///
    /// `since` is the previous page's `timestamp`, echoed back verbatim: an opaque string the server minted. It is never a
    /// `Date` (re-formatting a cursor to whole seconds breaks the guarantee) and never derived from a client clock.
    /// - Parameters:
    ///   - profileName: The profile name to pull settings for.
    ///   - since: The previous page's `timestamp`. Nil = a full pull.
    /// - Returns: The overrides changed since `since` (all of them for a full pull), and the cursor to send next time. A
    ///   client with no delta endpoint answers a full pull with no cursor.
    func pullPodcastSettingsPage(profileName: String, since: String?) async throws -> PodcastSettingsPage
    
    /// Push a single per-podcast setting override to the server.
    /// - Parameters:
    ///   - profileName: The profile name to push settings for.
    ///   - podcastUrl: The podcast's feed URL.
    ///   - payload: The settings payload (server key format).
    func pushPodcastSetting(profileName: String, podcastUrl: String, payload: [String: AnyCodableValue]) async throws
    
    /// Batch push per-podcast setting overrides to the server in a single request.
    /// Replaces N individual `pushPodcastSetting` calls with one PATCH request,
    /// reducing HTTP calls from O(n) to O(1) and avoiding rate-limit (429) errors.
    /// - Parameters:
    ///   - profileName: The profile name to push settings for.
    ///   - items: Array of (podcastUrl, payload) pairs.
    func pushPodcastSettingsBatch(
        profileName: String,
        items: [(podcastUrl: String, payload: [String: AnyCodableValue])]
    ) async throws
    
    // MARK: - Hidden Episodes (YourPods Sync / Pro)
    
    /// Hide episodes on the server. Sets the `hidden` flag only.
    ///
    /// This used to say "Sets hidden + isPlayed = true", which was never true.
    /// `HideEpisodesBatch` writes `(position_sec: 0, hidden: TRUE)` and its
    /// `ON CONFLICT DO UPDATE` touches only `hidden` and `updated_at`;
    /// `completed` is in neither the column list nor the SET clause. Verified
    /// against the handler 2026-08-19.
    ///
    /// The stale comment mattered: hidden and completed are independent facts
    /// on the server (and now on the client), and reading it the other way
    /// makes the server look like the author of the forged played flags this
    /// build repairs. It is not — the *old client* wrote them, by forging
    /// `isPlayed` locally on hide and then pushing `completed: true` through
    /// `/playback/sync` like any genuine completion. See `HiddenPlayedRepair`.
    /// Only supported by YourPods Sync / Pro backends.
    func hideEpisodes(_ episodes: [ProHideEpisodeRequest]) async throws
    
    /// Unhide a single episode on the server. Clears hidden flag.
    /// Only supported by YourPods Sync / Pro backends.
    func unhideEpisode(episodeUrl: String) async throws

    /// Unhide a batch of episodes on the server in ONE request.
    ///
    /// The symmetric partner of `hideEpisodes`. `POST /episodes/unhide` was
    /// single-object-only until 2026-08-23; it now accepts an array first and falls back to the single
    /// object, so both forms are live and the single one stays pinned by the
    /// server's own test.
    ///
    /// Only supported by YourPods Sync / Pro backends.
    func unhideEpisodes(_ episodeUrls: [String]) async throws

    /// Star episodes on the server. Sets `favorited` on `playback_states`.
    ///
    /// **Pro-gated**, unlike the hide pair: a non-Pro account gets a 402. That
    /// is expected, not an error to surface — favoriting is a free local action
    /// and only its propagation is paid, so callers push best-effort and leave
    /// the local star set either way.
    ///
    /// Only supported by YourPods Pro backends.
    func favoriteEpisodes(_ episodes: [ProFavoriteEpisodeRequest]) async throws

    /// Unstar a single episode on the server.
    /// Only supported by YourPods Pro backends.
    func unfavoriteEpisode(episodeUrl: String) async throws

    /// Unstar a batch of episodes on the server, one request per 200.
    ///
    /// `POST /episodes/unfavorite` takes a single object or an array of `{ episodeUrl }`, like `/episodes/favorite`.
    /// Pro-gated like the star it undoes: a non-Pro account gets a 402.
    ///
    /// Only supported by YourPods Pro backends.
    func unfavoriteEpisodes(_ episodeUrls: [String]) async throws
}

/// One answer of `GET /settings/profile/podcasts`.
struct PodcastSettingsPage: Sendable {
    /// The overrides in the answer: those changed since the request's `since`, or all of them for a full pull.
    let settings: [ProPodcastSetting]
    /// The server's cursor for the next request, exactly as received. Nil when the answer carried none.
    let timestamp: String?
}

/// Paginated response from getEpisodeActions, with an optional server-provided timestamp.
/// When the server provides a timestamp, use it for `since` advancement (spec-compliant).
/// When nil (mock/legacy), fall back to the newest action timestamp or wall-clock.
struct EpisodeActionsPage {
    let actions: [EpisodeAction]
    let serverTimestamp: Int?   // nil when backend/mock didn't provide one
}

// MARK: - Default No-Op Implementations

/// Default no-op for methods that only apply to YourPods Pro.
/// gPodder clients don't need to implement these.
extension SyncClient {
    var returnsFullSubscriptionList: Bool { false }
    
    /// Default implementation wraps getEpisodeActions with nil server timestamp.
    /// Clients that provide server timestamps should override this method.
    func getEpisodeActionsPage(since: Int) async throws -> EpisodeActionsPage {
        EpisodeActionsPage(actions: try await getEpisodeActions(since: since), serverTimestamp: nil)
    }

    /// Default: upload and report no versions. Same shape as `syncQueue(items:baseVersion:)`
    /// — a separate entry point so gPodder and the ~10 test spies keep witnessing the
    /// original `uploadEpisodeActions` requirement without change.
    ///
    /// Returns `nil`, not `[]`: gPodder has no ack channel at all, so "no
    /// information" is the honest answer — not "the server accepted nothing", which
    /// would make the outbox flush retain every entry forever against its cap.
    func uploadEpisodeActionsRecordingVersions(
        _ actions: [EpisodeAction]
    ) async throws -> [ProPlaybackSyncResponse.Accepted]? {
        _ = try await uploadEpisodeActions(actions)
        return nil
    }
    
    /// Default (gPodder and the test spies): the newest `play` action timestamp the server returns for each episode URL. A
    /// gPodder server orders by action timestamp, which is an event time. Only `play` counts: another client's `download`,
    /// `delete` or `new` for the episode says nothing about the position this device would send, and counting it hid this
    /// device's older play from Force Push.
    func serverEpisodeEventTimes() async throws -> [String: Int] {
        var times: [String: Int] = [:]
        for action in try await getEpisodeActions(since: 0) where action.action == "play" {
            times[action.episode] = max(times[action.episode] ?? 0, action.timestamp)
        }
        return times
    }

    func deleteQueueItem(episodeUrl: String) async throws {
        // No-op for gPodder / non-Pro clients
    }

    func deleteQueueClip(episodeUrl: String, clipId: String) async throws {
        // No-op for gPodder / non-Pro clients
    }

    @discardableResult
    func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? {
        // No-op for gPodder / non-Pro clients
        return nil
    }

    @discardableResult
    func syncPlayback(
        podcastUrl: String,
        episodeUrl: String,
        episodeGuid: String?,
        positionSec: Double?,
        durationSec: Double?,
        nowPlaying: Bool?,
        completed: Bool?,
        deviceId: String?,
        clientUpdatedAt: Date?,
        baseVersion: Int64?,
        metadata: PlaybackRowMetadata?
    ) async throws -> ProPlaybackSyncResponse? {
        // No-op for gPodder / non-Pro clients
        return nil
    }

    var supportsPlaybackBatch: Bool { false }

    func syncPlaybackBatch(_ items: [ProPlaybackSyncRequest]) async throws -> ProPlaybackSyncResponse? {
        // No-op for gPodder / non-Pro clients
        return nil
    }
    
    func getCurrentPlayback() async throws -> ProPlaybackState? {
        // No-op for gPodder / non-Pro clients — returns nil
        return nil
    }

    func getPlaybackState(episodeUrl: String) async throws -> ProPlaybackState? {
        // No-op for gPodder / non-Pro clients — returns nil
        return nil
    }

    func uncompletePlayback(
        podcastUrl: String,
        episodeUrl: String,
        episodeGuid: String?,
        clientUpdatedAt: Date?
    ) async throws {
        // No-op for gPodder / non-Pro clients
    }

    /// gPodder / Vault have no rewrite endpoint. Succeeding is correct: the decision is
    /// purely local for them, so Accept must still rename the feed. Failing here would make
    /// Accept a no-op for every non-Pro user.
    @discardableResult
    func resolveUrlRewrite(oldUrl: String, newUrl: String, accept: Bool) async throws -> ProResolveUrlRewriteResponse {
        ProResolveUrlRewriteResponse(message: "no rewrite endpoint for this profile", updated: nil)
    }

    var supportsPlaybackReconciliation: Bool { false }
    
    func patchProfileSettings(profileName: String, payload: [String: AnyCodableValue]) async throws {
        // No-op for gPodder / non-Pro clients
    }
    
    func getProfileSettings(profileName: String) async throws -> ProProfileSettings? {
        // No-op for gPodder / non-Pro clients
        return nil
    }
    
    func pullPodcastSettings(profileName: String, since: Date?) async throws -> [ProPodcastSetting] {
        // No-op for gPodder / non-Pro clients
        return []
    }

    func pullPodcastSettingsPage(profileName: String, since: String?) async throws -> PodcastSettingsPage {
        // A client with no delta endpoint pulls in full and has no cursor to hand back.
        PodcastSettingsPage(settings: try await pullPodcastSettings(profileName: profileName, since: nil), timestamp: nil)
    }
    
    func pushPodcastSetting(profileName: String, podcastUrl: String, payload: [String: AnyCodableValue]) async throws {
        // No-op for gPodder / non-Pro clients
    }
    
    func pushPodcastSettingsBatch(
        profileName: String,
        items: [(podcastUrl: String, payload: [String: AnyCodableValue])]
    ) async throws {
        // Default: fall back to per-item push for non-Pro clients
        for item in items {
            try await pushPodcastSetting(profileName: profileName, podcastUrl: item.podcastUrl, payload: item.payload)
        }
    }
    
    func hideEpisodes(_ episodes: [ProHideEpisodeRequest]) async throws {
        // No-op for gPodder / non-Pro clients
    }
    
    func unhideEpisode(episodeUrl: String) async throws {
        // No-op for gPodder / non-Pro clients
    }

    /// Delegates to the singular call rather than no-oping, unlike its
    /// neighbours here.
    ///
    /// `hideEpisodes` has no singular partner, so a no-op is the only default it
    /// can have. Unhide does have one — and a conformer that implements only the
    /// singular form is a conformer that *can* unhide. Silently dropping its
    /// pushes because a batch method it never heard of defaulted to nothing
    /// would be a regression introduced by adding a convenience. Falling back
    /// costs a round trip per episode, which is exactly what this method exists
    /// to avoid, so it is slow rather than wrong — and the wire tests assert the
    /// real client does NOT land here.
    func unhideEpisodes(_ episodeUrls: [String]) async throws {
        for episodeUrl in episodeUrls {
            try await unhideEpisode(episodeUrl: episodeUrl)
        }
    }

    func favoriteEpisodes(_ episodes: [ProFavoriteEpisodeRequest]) async throws {
        // No-op for gPodder / non-Pro clients
    }

    func unfavoriteEpisode(episodeUrl: String) async throws {
        // No-op for gPodder / non-Pro clients
    }

    /// Delegates to the singular call, as `unhideEpisodes` does: a conformer that implements only the singular form can
    /// still unstar, and a batch method it never heard of must not silently drop its pushes. It costs a round trip per
    /// episode, so it is slow rather than wrong; the wire tests assert the real client does NOT land here.
    func unfavoriteEpisodes(_ episodeUrls: [String]) async throws {
        for episodeUrl in episodeUrls {
            try await unfavoriteEpisode(episodeUrl: episodeUrl)
        }
    }

    // MARK: - Queue version / CAS — default no-CAS behavior

    /// Default: ignore the base version and do an unconditional full-replace
    /// (legacy behavior). `YourPodsProClient` overrides this to send `baseVersion`
    /// and map a 409 to `YourPodsProError.conflict`. Keeps the ~29 test spies and
    /// gPodder working unchanged (they only implement `syncQueue(items:)`).
    @discardableResult
    func syncQueue(items: [QueueSyncItem], baseVersion: Int64?) async throws -> QueueSyncResult {
        try await syncQueue(items: items)
    }

    /// Default: pull via `getQueue()` and report no version.
    func getQueueWithVersion() async throws -> QueueSyncPullResult {
        QueueSyncPullResult(items: try await getQueue(), version: nil)
    }

    /// Default: no declaration. A client that holds no clip rows (gPodder, every test spy that predates clips) never sends it.
    @discardableResult
    func syncQueue(items: [QueueSyncItem], baseVersion: Int64?, declaration: QueueClipDeclaration?) async throws -> QueueSyncResult {
        try await syncQueue(items: items, baseVersion: baseVersion)
    }

    /// Default: no declaration (see `syncQueue(items:baseVersion:declaration:)`).
    func getQueueWithVersion(declaration: QueueClipDeclaration?) async throws -> QueueSyncPullResult {
        try await getQueueWithVersion()
    }
}

/// Simplified queue item for sync transport — avoids coupling to the
/// UI-layer `QueueItem` struct which contains presentation-only fields.
struct QueueSyncItem: Codable {
    let podcastUrl: String
    let episodeUrl: String
    let episodeGuid: String?
    let sortOrder: Int
    let positionSec: Double?
    
    // Metadata for UI display (populated on pull, optional on push)
    let title: String?
    let podcastTitle: String?
    let artworkUrl: String?
    let durationSec: Double?

    /// Set only on a clip row (a moment or topic of an Ultra episode that sits in Up Next as its own row). The row
    /// is then keyed by `clip.id`, never by the episode's guid (`QueueRowKey`).
    let clip: QueueSyncClip?
    
    /// Convenience init without metadata (for push or tests that don't need display fields).
    init(podcastUrl: String, episodeUrl: String, episodeGuid: String?,
         sortOrder: Int, positionSec: Double?,
         title: String? = nil, podcastTitle: String? = nil,
         artworkUrl: String? = nil, durationSec: Double? = nil,
         clip: QueueSyncClip? = nil) {
        self.podcastUrl = podcastUrl
        self.episodeUrl = episodeUrl
        self.episodeGuid = episodeGuid
        self.sortOrder = sortOrder
        self.positionSec = positionSec
        self.title = title
        self.podcastTitle = podcastTitle
        self.artworkUrl = artworkUrl
        self.durationSec = durationSec
        self.clip = clip
    }
}

/// The clip of a clip row on the queue wire. Only `id` is required: the server
/// reads nothing else on a push, and a pulled clip may arrive partial.
struct QueueSyncClip: Codable, Equatable, Sendable {
    let id: String
    let title: String?
    let startSec: Int?
    let endSec: Int?
    let parts: [QueueClipPart]?

    init(id: String, title: String? = nil, startSec: Int? = nil, endSec: Int? = nil, parts: [QueueClipPart]? = nil) {
        self.id = id
        self.title = title
        self.startSec = startSec
        self.endSec = endSec
        self.parts = parts
    }

    /// `id` is required and non-empty, else this throws. Every other field is read defensively: a number is an
    /// `Int` or a finite `Double` rounded down, and a field that fails to read is nil, so a partial clip survives
    /// with its id and round-trips.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        guard !id.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "clip id is empty")
        }
        self.id = id
        title = try? c.decodeIfPresent(String.self, forKey: .title)
        startSec = Self.wholeSeconds(c, .startSec)
        endSec = Self.wholeSeconds(c, .endSec)
        parts = Self.readParts(c)
    }

    private enum CodingKeys: String, CodingKey { case id, title, startSec, endSec, parts }

    private struct LenientSeconds: Decodable {
        let value: Int?
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let whole = try? c.decode(Int.self) {
                value = whole
            } else if let fractional = try? c.decode(Double.self) {
                let floored = fractional.rounded(.down)
                value = floored.isFinite && floored >= Double(Int.min) && floored < Double(Int.max) ? Int(floored) : nil
            } else {
                value = nil
            }
        }
    }

    private struct LenientPart: Decodable {
        let startSec: Int?
        let endSec: Int?
        private enum CodingKeys: String, CodingKey { case startSec, endSec }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            startSec = QueueSyncClip.wholeSeconds(c, .startSec)
            endSec = QueueSyncClip.wholeSeconds(c, .endSec)
        }
    }

    private static func wholeSeconds<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> Int? {
        (try? c.decodeIfPresent(LenientSeconds.self, forKey: key))?.value
    }

    /// The parts, or nil when the key is absent, not an array, or any part is unreadable: playing some of a
    /// topic's ranges would be a different clip.
    private static func readParts(_ c: KeyedDecodingContainer<CodingKeys>) -> [QueueClipPart]? {
        guard let raw = try? c.decodeIfPresent([LenientPart].self, forKey: .parts) else { return nil }
        var parts: [QueueClipPart] = []
        for part in raw {
            guard let start = part.startSec, let end = part.endSec else { return nil }
            parts.append(QueueClipPart(startSec: start, endSec: end))
        }
        return parts
    }
}

extension QueueRowKey {
    /// The identity of a server row: its clip's id, else the episode's guid (its url when it has none).
    static func of(_ item: QueueSyncItem) -> String { item.clip?.id ?? item.episodeGuid ?? item.episodeUrl }

    /// The server's identity of a row: the episode url and the clip id, which is nil on an
    /// episode row. An episode row and each of its clip rows share a url, so a push dedupes by this, never by url.
    struct Wire: Hashable, Sendable {
        let episodeUrl: String
        let clipId: String?
    }

    static func wire(_ item: QueueSyncItem) -> Wire { Wire(episodeUrl: item.episodeUrl, clipId: item.clip?.id) }
}

extension QueueClip {
    /// The local clip for a wire clip. A pulled clip with a missing title or range keeps `""` and `0`, so it
    /// round-trips by id. Nil only for an id with no known prefix: `init(id:…)` derives `kind` from it.
    init?(sync: QueueSyncClip, episodeGuid: String?) {
        self.init(id: sync.id, title: sync.title ?? "", startSec: sync.startSec ?? 0, endSec: sync.endSec ?? 0,
                  parts: sync.parts, episodeGuid: episodeGuid)
    }
}

/// Information about a queue item explicitly dropped by the sync server
struct QueueDroppedItem {
    let episodeUrl: String
    let title: String?
    let guid: String?
    let reason: String
    /// The clip a dropped clip or topic item named; nil for an episode item or a server that does not send it.
    var clipId: String? = nil
}

/// Return type for a full queue sync, containing both the final queue and any explicitly dropped items
struct QueueSyncResult {
    let items: [QueueSyncItem]
    let droppedItems: [QueueDroppedItem]
    /// Server's queue version after this write. `nil` for non-Pro
    /// backends or a server that predates the version token.
    let version: Int64?
    /// False when the server's 200 carried no `queue` key at all (the write committed but its read-back failed). `items` is
    /// then empty because nothing was shown, not because the queue is empty: the response proves nothing about the clip rows.
    /// An empty `queue: []` is a real answer and keeps this true.
    let queueShown: Bool

    init(items: [QueueSyncItem], droppedItems: [QueueDroppedItem], version: Int64? = nil, queueShown: Bool = true) {
        self.items = items
        self.droppedItems = droppedItems
        self.version = version
        self.queueShown = queueShown
    }
}

/// Return type for a queue pull that also carries the server's current version
/// token. `version` is `nil` for non-Pro / legacy servers.
struct QueueSyncPullResult {
    let items: [QueueSyncItem]
    let version: Int64?
}

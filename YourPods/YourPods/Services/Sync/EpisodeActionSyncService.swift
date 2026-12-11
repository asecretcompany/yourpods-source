import Foundation
import SwiftData
import os

// MARK: - Sync Thresholds (values pinned — do NOT change; regression risk)

/// Named constants for the position-gap thresholds used throughout sync.
/// Extracted from inline literals so they can be found, tested, and discussed.
enum SyncThresholds {
    /// Pull phase: position gap above which a conflict is detected in `syncEpisodeActions`.
    static let pullConflictGapSeconds = 5
    /// Apply phase: position gap above which a conflict is detected in `applyActionsForPodcast`.
    static let applyConflictGapSeconds = 5
    /// Pro reconciliation: position gap above which `performReconciliation` acts.
    static let reconcilePositionGapSeconds = 10
    /// Live forward seek: gap above which `syncPlaybackState` auto-seeks on track change.
    static let liveForwardSeekGapSeconds = 5
    /// Nextcloud: how far behind the cursor an orchestrator pull re-requests. Nextcloud's
    /// `since` filters on the UPLOADER's event time, so a finish another app uploads late
    /// (AntennaPod batches 20 s to hours; Kasts queues offline) is stamped before our cursor
    /// and never delivered incrementally. Nextcloud keeps one row per episode, so the
    /// re-requested window is small; re-delivered rows are no-ops under the echo and stale
    /// guards.
    static let nextcloudLookbackSeconds = 72 * 3600
    /// Nextcloud: the lookback runs at most this often per profile.
    static let nextcloudLookbackMinIntervalSeconds: TimeInterval = 300
    /// Pro: how long a local relisten outranks a pulled completion the server may have
    /// read before it learned of the relisten.
    static let relistenIntentWindowSeconds: TimeInterval = 600
    /// Apply-side event-time comparison: how much the server's clock may trail this
    /// device's before a pulled position is judged genuinely stale.
    ///
    /// A server `updatedAt` and a local `playbackEventTime` come from *different* clocks,
    /// so some allowance is required or a device running fast would never adopt anything.
    ///
    /// Kept deliberately small. Too generous and it swallows a genuinely recent local
    /// change — and the backward case does NOT self-heal: our push lands verbatim (fresh
    /// event time + `nowPlaying`), but adopting the pre-push snapshot makes the next push
    /// carry the older position *with the server's older event time*, so the merge falls
    /// to `GREATEST` and the higher, wrong position wins permanently. A few seconds
    /// covers ordinary NTP skew while staying far below any plausible
    /// seek-then-sync interval.
    ///
    /// This guesswork exists only because `/playback/current` exposes `updatedAt`
    /// (server arrival time) and not the row's `clientUpdatedAt`. Once the server
    /// returns the latter, compare event times directly and drop the allowance.
    static let remoteEventTimeSkewSeconds = 5
}

/// Per-cycle sync summary for observability and diagnostics.
struct SyncCycleSummary {
    var pushedCount: Int = 0
    var pulledCount: Int = 0
    var appliedCount: Int = 0
    var conflictCount: Int = 0
    var sinceOld: Int = 0
    var sinceNew: Int = 0
    var profileId: String = ""
}

/// A pending episode action waiting to be uploaded to the server.
struct OutboxEntry: Codable {
    let action: EpisodeAction
    let profileId: String?
    let enqueuedAt: Int
}

/// A pending `completed: true` push waiting to be delivered to the Pro server.
///
/// Fire-and-forget `Task { try? await syncPlayback(..., completed: true) }` silently
/// drops completions on App Check 403, network failures, and background cancellation.
/// The completion outbox persists the push and retries it each sync cycle until success.
struct PendingCompletion: Codable {
    let podcastUrl: String
    let episodeUrl: String
    let episodeGuid: String?
    let durationSec: Double?
    /// Where the listener actually got to, as the completion path reported it on
    /// the gPodder `EpisodeAction` for the same completion.
    ///
    /// The `/playback` row derived its position from the duration alone
    /// (`positionSec: durationSec ?? 0`), so a completion with no
    /// `<itunes:duration>` **and** an asset whose duration never loaded went out as
    /// `positionSec: 0` — "restart from the beginning" — on the one wire the web
    /// player and every other device read back, while the action for the same
    /// completion carried the real position. The two pushes now agree by
    /// construction.
    ///
    /// `0` is the damaging half of that: the versionless merge writes it (the
    /// event-time predicate passes and the row is not now-playing), so completing
    /// an episode whose feed declares no duration erased the stored playhead.
    ///
    /// Optional so completions persisted by an earlier build (whose JSON has no
    /// `positionSec` key at all) still decode instead of throwing away the whole
    /// outbox; the drain falls back to the old derivation for those.
    let positionSec: Double?
    let eventTime: Date
    /// The episode's title, its show's title and its artwork URL as they were when the completion was queued, so the
    /// `/playback/sync` row the drain sends lists on the web player. A snapshot, like `QueueItem`: the
    /// episode may be gone from the store by the time the outbox drains.
    ///
    /// Optional so an outbox written by an earlier build (whose JSON has none of the three keys) still decodes instead
    /// of throwing away every pending completion; such a completion drains without them.
    let title: String?
    let podcastTitle: String?
    let artUrl: String?

    init(
        podcastUrl: String,
        episodeUrl: String,
        episodeGuid: String?,
        durationSec: Double?,
        eventTime: Date,
        positionSec: Double? = nil,
        title: String? = nil,
        podcastTitle: String? = nil,
        artUrl: String? = nil
    ) {
        self.podcastUrl = podcastUrl
        self.episodeUrl = episodeUrl
        self.episodeGuid = episodeGuid
        self.durationSec = durationSec
        self.eventTime = eventTime
        self.positionSec = positionSec
        self.title = title
        self.podcastTitle = podcastTitle
        self.artUrl = artUrl
    }

    /// The three values as one, or `nil` when the completion carries none of them.
    var metadata: PlaybackRowMetadata? {
        guard title != nil || podcastTitle != nil || artUrl != nil else { return nil }
        return PlaybackRowMetadata(title: title, podcastTitle: podcastTitle, artUrl: artUrl)
    }

    /// The position this completion should be pushed with: the reported position
    /// when there is one, else the pre-existing `durationSec ?? 0` derivation that
    /// records on disk from earlier builds were written under.
    var effectivePositionSec: Double { positionSec ?? durationSec ?? 0 }
}

/// Isolated service for episode action synchronization.
///
/// Owns the action map (listen positions), conflict tracking, and all
/// episode action sync operations (pull/push/apply). Extracted from
/// PodcastManager to isolate concerns and reduce God Object risk.
///
/// Dependencies are injected via closures to avoid tight coupling:
/// - `subscriptionsProvider`: returns current podcast subscriptions
/// - `syncClientProvider`: returns the active sync client (nil in Vault mode)
/// - `profileIdProvider`: returns the active profile ID for timestamp keys

/// A single hidden state change from the server.
struct HiddenStateChange: Sendable {
    let guid: String
    let hidden: Bool
    /// The row's `episodeUrl` exactly as the server holds it, when the change came from a `/playback/recent` row. A
    /// pending hide or unhide is matched on it: the server keys the row by the URL the push sent.
    var episodeUrl: String? = nil
}

/// A single favorited (starred) state change from the server.
///
/// Mirrors `HiddenStateChange`. Note what this type does **not** have: a way to
/// express "no opinion". That is deliberate — the decode layer must never
/// manufacture a `FavoriteStateChange(favorited: false)` for an item whose
/// `favorited` field was simply *absent*.
///
/// Absence is not a false. A non-Pro or lapsed account receives playback items
/// with no `favorited` field at all, and decoding that to `false` would clear
/// every star the user had, on their own device, with no action on their part
/// and no way to tell it happened. Only an explicit `false` from the server
/// unstars. See `FavoriteAbsentFieldTests`.
struct FavoriteStateChange: Sendable {
    let guid: String
    let favorited: Bool
    /// What the star should remember about its episode: captured from
    /// the live `Episode` when the user stars it here, or from the server row's own
    /// `title`/`podcastTitle`/`artUrl`/`episodeUrl` when the star arrives by sync. Nil
    /// when there is nothing to add — never a reason to clear what is already known.
    var snapshot: FavoriteEpisodeSnapshot? = nil
    /// The feed URL of the row this change came from — on unstars too, which carry no
    /// snapshot. Scopes the resolution of a URL-keyed change to its own show, because two
    /// `Episode` rows can share one audio URL (a re-published item, two shows syndicating
    /// one file). Nil when unknown.
    var podcastUrl: String? = nil
}

/// A single completed (finished) state change from the server.
/// Mirrors `HiddenStateChange`: the authoritative `completed` flag from
/// `GET /playback/recent` is applied as `isPlayed = true` on iOS, instead of
/// re-deriving completion from a lossy position>=threshold heuristic.
struct CompletedStateChange: Sendable {
    let guid: String
}

/// A single un-complete (relisten / mark-unplayed) state change from the server.
/// Emitted when a `/playback/recent` state has `completed: false`, which indicates
/// deliberate user intent on another device (re-add or start of relisten).
/// Applied by `applyUncompletedChanges` in the orchestrator after the completion
/// outbox is drained so the pending-guid guard is fully populated.
struct UncompletedStateChange: Sendable {
    let guid: String
}

/// The CAS `version` a pulled `/playback/recent` row carries, with what the row said about the episode.
/// `seedPlaybackBaselines` records it as a baseline only where this device agrees with the row.
struct PulledPlaybackVersion: Sendable, Equatable {
    let episodeUrl: String
    let episodeGuid: String?
    let version: Int64
    let completed: Bool
    let positionSec: Double
}

/// What became of one conflict resolution.
///
/// Three outcomes and not two, because `.stale` and `.failed` arrive as the same HTTP
/// status and call for opposite responses. A stale row was pruned server-side and can
/// never resolve, so retrying it loops forever and leaving it on screen offers a button
/// that cannot work; the answer is to re-read the list. A failure is recoverable and the
/// prompt should survive it.
enum ConflictResolveOutcome: Equatable, Sendable {
    /// The authoritative resolve write landed — or there was no Pro client to make it.
    case landed
    /// `409 conflict_stale`: the row no longer describes current state. Refresh, don't retry.
    case stale
    /// Anything else — a 500, a dropped connection, an expired token.
    case failed
}

/// How a side-naming resolve ended.
enum RecordedConflictResolveOutcome: Equatable, Sendable {
    /// The server wrote the named side. `position` is what it holds afterwards, READ BACK
    /// from the server — the only number it is safe to seek to. nil when the read-back
    /// failed: nothing was applied locally, and the caller must not seek.
    case landed(position: Int?)
    /// `409 conflict_stale`, or `404` (no row pending any more). Nothing was written on
    /// either side; re-read the list, don't retry, don't seek.
    case stale
    /// Anything else. Nothing was applied locally; the row stays pending server-side.
    case failed
}

@MainActor
final class EpisodeActionSyncService {
    
    // MARK: - Completion Authority

    /// Whether the SERVER owns the completed flag for this profile.
    ///
    /// A Pro profile receives completion as an explicit side-channel
    /// (`completedChanges` / `uncompletedChanges` → `applyCompletedChanges` /
    /// `applyUncompletedChanges`), and the contract is blunt about what the client may then
    /// do with position: it "MUST NOT re-derive completion from a local position-threshold
    /// heuristic."
    ///
    /// Not pedantry. The two authorities disagree in exactly the case that matters: un-mark
    /// an episode played elsewhere and the server sends `completed: false` while the
    /// position sits past 95%. The side-channel change is one-shot; the heuristic re-runs on
    /// every apply — so it wins by repetition and the un-complete undoes itself, with
    /// nothing on screen to explain it.
    ///
    /// gPodder, Nextcloud and Vault profiles keep the heuristic, because for them it is the
    /// only completion signal there is: those clients mark an episode played *solely* by
    /// reporting `position == total`, which is why the fallback stays scoped to them.
    ///
    /// Decided by the active PROFILE's type, not only by whether a client is wired. The Sync
    /// Unlock gate unwires the client of a locked YourPods account while the Pro profile
    /// stays active and its profile-scoped action map stays loaded; a launch in that state
    /// would otherwise run the client-less heuristic over Pro rows. A wired
    /// `YourPodsProClient` stays authoritative on its own, for a client with no saved profile.
    var completionIsServerAuthoritative: Bool {
        syncClient is YourPodsProClient || profileTypeProvider() == .yourpodsPro
    }

    // MARK: - Completion Threshold
    
    /// Logger for the `nonisolated static` completion helpers below, which run on
    /// whichever actor is applying actions (`SyncStore`'s background actor as well as
    /// this one) and so cannot reach the MainActor-isolated instance `logger`.
    nonisolated private static let completionLogger = Logger(subsystem: "com.yourpods", category: "episodeActionSync")

    /// Forwards to `EpisodeCompletionRule`, which owns the rule and its documentation.
    ///
    /// Kept as a symbol rather than replaced at the call sites because six of them reach the
    /// rule through this type, and only three are gated off for Pro accounts — the two `.ask`
    /// position resolutions and the conflict-sheet suppression run for every account type. A
    /// mechanical rename across those would be a larger diff than the move it accompanies, in
    /// code where a mistake changes which conflict sheet a user is shown.
    nonisolated static func effectiveCompletionThreshold(
        totalDuration: Int,
        skipOutroSeconds: Int,
        completionRemainingSeconds: Int
    ) -> Int {
        EpisodeCompletionRule.effectiveCompletionThreshold(
            totalDuration: totalDuration,
            skipOutroSeconds: skipOutroSeconds,
            completionRemainingSeconds: completionRemainingSeconds
        )
    }

    /// Forwards to `EpisodeCompletionRule.minimumCompletionFraction`, which carries the
    /// "one number with one meaning" reasoning. Still read here by
    /// `positionImpliesCompletion` as the bar a server-reported total must clear.
    nonisolated static var minimumCompletionFraction: Double { EpisodeCompletionRule.minimumCompletionFraction }

    /// Forwards to `EpisodeCompletionRule.minimumCompletionFloor(of:)`, which carries the
    /// reasoning for the truncation.
    nonisolated static func minimumCompletionFloor(of duration: Int) -> Int {
        EpisodeCompletionRule.minimumCompletionFloor(of: duration)
    }

    /// Decide whether a synced listen `position` implies the episode is complete.
    ///
    /// Duration source robustness: a synced `EpisodeAction` carries a `total` that was
    /// pushed by *some* device (possibly echoing a stale/short `QueueItem.durationSeconds`
    /// that no longer matches the real audio). Using that short total alone lets a
    /// legitimately mid-episode position clear the completion threshold and falsely mark
    /// the episode played on the next pull. We therefore judge completion against the
    /// LARGER of the server-reported `actionTotal` and the locally-known `episodeDuration`
    /// (the RSS/feed length this device parsed), so a short server total can never lower
    /// the bar below the real episode length. The failure direction is now safe — an
    /// over-long duration only *misses* an auto-complete (the episode stays in Up Next and
    /// explicit completion still fires), instead of dropping a half-listened episode.
    ///
    /// That miss is not free, though, and it is the second half of this rule. gPodder has
    /// no explicit completed flag: a finish on another client arrives ONLY as
    /// `position == that client's own total`. When the local feed duration overstates the
    /// real audio by more than 5% — rounded-up `<itunes:duration>`, ad-stripped feeds —
    /// the max-based threshold can never be cleared and the episode stays unplayed
    /// forever. So a position landing exactly ON its own reported total is accepted as a
    /// finish, subject to two guards:
    ///
    ///  • **Exactly at, never past.** A position *beyond* the reported total is
    ///    self-contradictory (past its own end) and is the signature of a stale/short
    ///    total paired with a live position — the very shape of the false-completion this
    ///    function was written to stop. Such a total carries no information; the
    ///    max-based rule handles the row instead.
    ///  • **The total must be credible.** A reported total below `minimumCompletionFraction`
    ///    of the locally-known duration is not this episode's length. Without that bar,
    ///    any client pushing `total == position` on every progress update would complete
    ///    an episode at any position over a minute.
    nonisolated static func positionImpliesCompletion(
        position: Int?,
        actionTotal: Int?,
        episodeDuration: Int?,
        skipOutroSeconds: Int,
        completionRemainingSeconds: Int
    ) -> Bool {
        guard let position, position > 60 else { return false }
        // Judge against the LARGER of the server-reported total and the local feed
        // duration (see doc above) so a short/stale server total can't false-complete.
        if let total = [actionTotal, episodeDuration].compactMap({ $0 }).max(), total > 60,
           position >= effectiveCompletionThreshold(totalDuration: total,
                                                    skipOutroSeconds: skipOutroSeconds,
                                                    completionRemainingSeconds: completionRemainingSeconds) {
            return true
        }

        // Cross-device finish: this row sits exactly at the end of its own reported total.
        // No `actionTotal > 60` guard — `position > 60` above plus this equality already
        // implies it, and a condition that cannot be false reads like coverage it isn't.
        guard let actionTotal else { return false }
        guard position == actionTotal else {
            // Log the PAST case only. `position < actionTotal` is the ordinary shape of
            // nearly every row in a cycle and logging it would bury the signal; a position
            // BEYOND its own reported total cannot happen honestly, so each line is a
            // sighting of the stale-total condition that false-completes episodes — and
            // it is the trace to read when a finish did not cross over.
            if position > actionTotal {
                completionLogger.info("Refused completion — position \(position, privacy: .public)s is PAST its own reported total \(actionTotal, privacy: .public)s (stale total; local duration \(episodeDuration ?? -1, privacy: .public)s)")
            }
            return false
        }

        // Never silently: this is the branch that decides a remote client's "I finished
        // it" is not one, and a user asking why a finish did not cross over has nothing
        // else to read.
        if let episodeDuration, episodeDuration > 0 {
            let credibilityFloor = minimumCompletionFloor(of: episodeDuration)
            if actionTotal < credibilityFloor {
                completionLogger.info("Refused completion at reported total's end — reported total \(actionTotal, privacy: .public)s is below the \(credibilityFloor, privacy: .public)s credibility floor of the known duration \(episodeDuration, privacy: .public)s (not this episode's length)")
                return false
            }
        }

        completionLogger.info("Completion implied at the reported total's end — position \(position, privacy: .public)s == reported total \(actionTotal, privacy: .public)s, local duration \(episodeDuration ?? -1, privacy: .public)s")
        return true
    }
    
    // MARK: - State
    
    /// Map of episode GUID → latest EpisodeAction (listen position, timestamp).
    /// Source of truth for server-reported listen positions.
    private(set) var actionMap: [String: EpisodeAction] = [:] {
        didSet { actionMapPersistOwed = true }
    }

    /// Whether `actionMap` changed since it was last written to, or read from, its file. Set on every mutation,
    /// including the ones `throttledPersistActionMap` leaves unwritten; cleared by a successful write and by a load
    /// from the primary file. The pull's tail writes the map only when this is set, so a pull that changed nothing
    /// does not re-encode and rewrite the whole map on the main actor.
    private var actionMapPersistOwed = false
    
    /// Per-episode conflict occurrence counts (for "ask" strategy UI).
    private var conflictCounts: [String: Int] = [:]
    
    /// Summary of the most recent sync cycle (for observability / diagnostics).
    private(set) var lastSyncSummary: SyncCycleSummary?
    
    /// Hidden state changes extracted from the last `syncEpisodeActions` call.
    /// Populated when the sync client is `YourPodsProClient`, which returns
    /// hidden data alongside episode actions from the same API response.
    /// The orchestrator reads this after episode action sync instead of making
    /// a separate `getHiddenStateChanges()` call to the same endpoint.
    private(set) var lastFetchedHiddenChanges: [HiddenStateChange] = []

    /// Completed-episode changes extracted from the last `syncEpisodeActions` call.
    /// Populated (Pro clients only) from the same `/playback/recent` response as
    /// hidden changes. The orchestrator applies these so a finished-on-web episode
    /// is marked played authoritatively rather than via the position heuristic.
    private(set) var lastFetchedCompletedChanges: [CompletedStateChange] = []

    /// Un-completed-episode changes extracted from the last `syncEpisodeActions` call.
    /// Populated (Pro clients only) from the same `/playback/recent` response.
    /// The orchestrator applies these (after draining the completion outbox) so a
    /// re-add or relisten started on another device clears the played state here.
    private(set) var lastFetchedUncompletedChanges: [UncompletedStateChange] = []

    /// Favorited-episode changes extracted from the last `syncEpisodeActions` call.
    /// Populated (Pro clients only) from the same `/playback/recent` response as
    /// hidden changes.
    ///
    /// The server emits `favorited` on **every** row of a
    /// Pro response — including an explicit `false` — and withholds the key entirely
    /// from every row for a non-Pro or lapsed account. So absent is not false here:
    /// it means "not telling you", and only an explicit `false` may clear a star.
    /// `parseRecentResponse` enforces that by emitting nothing for a nil field, which
    /// is why this array is empty rather than full of `false` for a lapsed account.
    ///
    /// ⚠️ The same flag ships as `isFavorited` on `/feed`, `/podcast`, `/library` and
    /// `/episodes/favorites`, where it is `omitempty` and absent DOES mean false
    /// (those endpoints 402 as a whole for an unentitled caller, so "unknown" is
    /// unreachable). A decoder shared across both surfaces gets one of them wrong
    /// silently. Do not reuse this channel's rule there, or that one's rule here.
    private(set) var lastFetchedFavoriteChanges: [FavoriteStateChange] = []

    /// The CAS versions the last `syncEpisodeActions` pull's rows carried (Pro clients only; `[]` for
    /// gPodder, which has no per-episode version). `ProSyncOrchestrator` seeds baselines from them once the
    /// window is applied.
    private(set) var lastFetchedVersions: [PulledPlaybackVersion] = []

    /// Canonical keys whose pull conflict the last syncEpisodeActions call suppressed as this device's own echo.
    private(set) var lastPullOwnEchoKeys: Set<String> = []

    /// Whether the server has more of the current delta window queued up
    /// (a full page, server page size 500). `false` for gPodder/Vault
    /// (no pagination concept) and for a Pro server predating this field.
    /// `ProSyncOrchestrator` loops `syncEpisodeActions` while this is true,
    /// bounded by a page cap, so a large restore converges within one sync
    /// cycle instead of one page per ~5-minute debounced sync.
    private(set) var lastFetchedHasMore: Bool = false

    /// When the last Pro pull asked the server for its window — before the request went
    /// out, so a relisten confirmed after it is known to be newer than the window. nil
    /// for gPodder pulls.
    private(set) var lastFetchedPulledAt: Date?

    /// A delta cursor and the profile it belongs to.
    struct CursorToken: Equatable {
        let token: String
        let profileId: String
        /// The profile's cursor generation when the window was pulled (`cursorGenerations`): a window pulled before the
        /// profile's cursor was reset is never committed.
        var generation = 0
    }

    /// How many times each profile's cursor state was removed in this process (`deleteProfileFiles`). A pulled window
    /// carries the value it was pulled under, so a commit that resumes after the removal cannot write the key back.
    private var cursorGenerations: [String: Int] = [:]

    /// Whether `cursor`'s window may still be acknowledged: its profile is the active one, its cursor state was not
    /// removed since the pull, and the sync holding it was not cancelled. Refusing is always safe (the window is
    /// re-delivered and every apply is idempotent); committing is not.
    private func mayCommit(_ cursor: CursorToken) -> Bool {
        if Task.isCancelled {
            logger.info("Delta cursor not committed: the sync was cancelled — the window will be re-delivered")
            return false
        }
        guard cursor.profileId == activeProfileId ?? "global" else {
            logger.info("Delta cursor not committed: its profile is no longer the active one")
            return false
        }
        guard cursor.generation == cursorGenerations[cursor.profileId, default: 0] else {
            logger.info("Delta cursor not committed: the profile's cursor was removed after this window was pulled")
            return false
        }
        return true
    }

    /// One pulled `/playback/recent` window: its side-channels, whether more is waiting,
    /// and the cursor that acknowledges exactly this window.
    struct PulledWindow {
        let hidden: [HiddenStateChange]
        let favorite: [FavoriteStateChange]
        let completed: [CompletedStateChange]
        let uncompleted: [UncompletedStateChange]
        let hasMore: Bool
        let cursor: CursorToken?
        let pulledAt: Date?
        /// The rows' CAS versions. Defaulted so a window built without them (`.empty`, a test's) still compiles.
        var versions: [PulledPlaybackVersion] = []

        /// No changes and nothing to acknowledge.
        static let empty = PulledWindow(hidden: [], favorite: [], completed: [], uncompleted: [],
                                        hasMore: false, cursor: nil, pulledAt: nil)
    }

    /// The window the most recent pull left behind.
    var lastPulledWindow: PulledWindow {
        PulledWindow(hidden: lastFetchedHiddenChanges, favorite: lastFetchedFavoriteChanges,
                     completed: lastFetchedCompletedChanges, uncompleted: lastFetchedUncompletedChanges,
                     hasMore: lastFetchedHasMore,
                     cursor: pendingCursorToken, pulledAt: lastFetchedPulledAt,
                     versions: lastFetchedVersions)
    }

    /// How many rows of one window may use the bounded fallback lookup (`resolveEpisode`, two to four capped
    /// fetches each, one of them an unindexed scan). Only a row that names NO guid is eligible: a guid the batched
    /// fetch did not find is an episode not in the library, which the fallback would search for in vain. Past the
    /// limit a row is skipped and its first push keeps the `0` sentinel, which is how it behaved before baselines
    /// were seeded.
    static let seedFallbackLookupLimit = 20

    /// Record a CAS baseline for each pulled `/playback/recent` row this device agrees with, so the first push of
    /// an episode it only ever read carries the server's `version` instead of the `0` sentinel (which files a
    /// conflict row the web player then asks about).
    ///
    /// A baseline is an agreement, so a row seeds only where this device now holds what the row says. Seeding a row
    /// it did not take would let the next push land verbatim over another device's newer value, with no `.ask`
    /// prompt and so against `syncConflictStrategy`. Call it AFTER the window has been applied (an un-complete
    /// elsewhere has then reset this copy).
    ///
    /// A row seeds when all of these hold:
    /// - the store holds no baseline for its URL at the row's version or later (so a window mostly made of this
    ///   device's own acked echoes is dropped before any SwiftData read, and a baseline never moves backwards);
    /// - the episode resolves in a subscribed show: by its guid in the batched fetch, or, for a row that names no
    ///   guid (an empty one names none), by the bounded fallback lookup;
    /// - its guid is not in either outbox (an unpushed finish or un-complete is this device acting, not agreeing);
    /// - no local relisten is in flight for it;
    /// - its `isPlayed` equals the row's `completed`;
    /// - the row is a finish, or the saved place is within `SyncThresholds.pullConflictGapSeconds` of the row's.
    ///
    /// Bounded for the main actor: one batched fetch by guid, plus at most `seedFallbackLookupLimit` bounded lookups
    /// for guid-less rows. It never builds the whole-library index, which a window per delta page would pay up to 20
    /// times a cycle. If the batched fetch fails the window records nothing.
    ///
    /// - Returns: how many baselines it recorded. The store is written once, when that is more than 0.
    func seedPlaybackBaselines(from versions: [PulledPlaybackVersion], into store: PlaybackBaselineStore) -> Int {
        let candidates = versions.filter { row in
            guard !row.episodeUrl.isEmpty else { return false }
            guard let held = store.baseline(for: row.episodeUrl) else { return true }
            return held.syncedVersion < row.version
        }
        // Counts for the one summary line (no per-row logs: a window is up to 500 rows). The four reasons a candidate
        // is left at the 0 sentinel, and the rows the store already covered.
        var prefiltered = versions.count - candidates.count
        var unresolved = 0, owed = 0, disagreed = 0, fallbackCapped = 0
        func summary(seeded: Int) {
            logger.info("seedPlaybackBaselines: seeded \(seeded) of \(versions.count) (prefiltered \(prefiltered), unresolved \(unresolved), owed \(owed), disagreed \(disagreed), fallback-capped \(fallbackCapped))")
        }
        guard !candidates.isEmpty else {
            if !versions.isEmpty { summary(seeded: 0) }
            return 0
        }

        guard let byGuid = subscribedEpisodes(forGuids: Set(candidates.compactMap(\.episodeGuid).filter { !$0.isEmpty })) else {
            logger.info("seedPlaybackBaselines: the batched episode fetch failed — nothing recorded for \(candidates.count) row(s)")
            return 0
        }
        let owedCompletions = pendingCompletionGuids()
        let owedUncompletes = pendingUncompleteGuids()

        var agreed: [PulledPlaybackVersion] = []
        var fallbacks = 0
        for row in candidates {
            guard !Task.isCancelled else {
                logger.info("seedPlaybackBaselines: cancelled — nothing recorded")
                return 0
            }
            var resolved: Episode?
            if let guid = row.episodeGuid, !guid.isEmpty {
                // A guid the batch did not find is an episode not in the library: skipped, not searched for again.
                resolved = byGuid[guid]
            } else {
                guard fallbacks < Self.seedFallbackLookupLimit else {
                    fallbackCapped += 1
                    continue
                }
                fallbacks += 1
                resolved = resolveEpisode(guid: row.episodeUrl, audioUrlFallback: row.episodeUrl)?.episode
            }
            guard let episode = resolved else {
                unresolved += 1
                continue
            }
            let guid = episode.guid
            guard !owedCompletions.contains(guid), !owedUncompletes.contains(guid),
                  !hasRecentLocalRelisten(guid: guid, audioUrl: episode.audioUrl) else {
                owed += 1
                continue
            }
            guard episode.isPlayed == row.completed,
                  // A position that is not a usable number of seconds agrees with no saved place.
                  row.completed || Self.wholeSeconds(fromWire: row.positionSec)
                      .map({ abs(episode.listenedSeconds - $0) <= SyncThresholds.pullConflictGapSeconds }) == true
            else {
                disagreed += 1
                continue
            }
            agreed.append(row)
        }

        // The gate before the write, not only inside the loop: cancellation can land after the last row.
        guard !Task.isCancelled else {
            logger.info("seedPlaybackBaselines: cancelled — nothing recorded")
            return 0
        }
        var recorded = 0
        for row in agreed {
            // Re-checked at the write: a window can name one URL twice, and a baseline never moves backwards.
            if let held = store.baseline(for: row.episodeUrl), held.syncedVersion >= row.version {
                prefiltered += 1
                continue
            }
            store.recordAgreement(episodeUrl: row.episodeUrl, version: row.version, completed: row.completed)
            recorded += 1
        }
        if recorded > 0 { store.persist() }
        summary(seeded: recorded)
        return recorded
    }

    /// A wire `Double` of seconds as whole seconds, or nil when it is not a usable number of seconds.
    ///
    /// `Int(_: Double)` traps outside `Int`'s range, and the server's `position_sec` / `duration_sec` are unchecked
    /// doubles that the web player, the gPodder bridge and other clients also write. The bound is `Int32.max` (68 years),
    /// so arithmetic on the result cannot overflow either.
    nonisolated static func wholeSeconds(fromWire value: Double) -> Int? {
        guard value.isFinite, abs(value) <= Double(Int32.max) else { return nil }
        return Int(value)
    }

    // MARK: - ActionMap Persistence Throttle
    
    /// Timestamp of the last `persistActionMap()` disk write.
    private var lastActionMapPersistTime: Date = .distantPast
    
    /// Throttle interval for actionMap persistence (60 seconds).
    /// Critical save points (sync completion, app backgrounding) use
    /// `forcePersistActionMap()` to bypass this throttle.
    private static let actionMapPersistInterval: TimeInterval = 60
    
    /// Counter for test observability — tracks how many times `persistActionMap()` was called.
    private(set) var actionMapPersistCount: Int = 0
    
    // MARK: - Outbox State
    
    /// Pending episode actions waiting to be uploaded.
    /// Key: action.guid ?? action.episode
    private(set) var outbox: [String: OutboxEntry] = [:]
    
    /// Guard to prevent re-entrant flushes.
    private var isFlushingOutbox = false

    /// Set when a flush is asked for while one is in flight. The running flush works from a
    /// snapshot taken before the new row existed, so it runs again for it.
    private var flushRequestedWhileInFlight = false

    /// Passes one flush may make: its own, plus re-runs for rows filed while it was in flight.
    private static let outboxFlushMaxPasses = 3

    /// Maximum number of outbox entries before the oldest are dropped (and the drop is logged). Internal so a test can lower it.
    ///
    /// 5 000, not 500: a bulk "Mark as Played" on a back catalog queues one entry per episode, and a cap below the size of the
    /// catalog silently evicted the oldest entries, unrelated offline positions first and then an arbitrary slice of the bulk
    /// mark's own. A queue this size is about 3 MB of JSON, written only while a backlog exists. The batch enqueue
    /// (`enqueueOutboxActions`) never trims at all, so a single bulk mark is never partly evicted by its own size.
    var outboxCap = 5_000

    /// File URL for outbox persistence.
    private let outboxFileURL: URL

    // MARK: - Completion Outbox State

    /// Pending `completed: true` pushes, keyed by `episodeGuid ?? episodeUrl`.
    /// Retried each sync cycle until the Pro server confirms receipt.
    private(set) var completionOutbox: [String: PendingCompletion] = [:]

    /// Maximum entries for the completion outbox — mirrors the episode-action cap (see `outboxMaxEntries`).
    var completionOutboxCap = 5_000

    /// Test-injected completion outbox path override. When nil, the path is
    /// profile-scoped via `Self.completionOutboxFileURL(forProfile:)`.
    private let injectedCompletionOutboxFileURL: URL?

    /// File URL for completion outbox persistence (profile-scoped unless injected).
    private var completionOutboxFileURL: URL {
        injectedCompletionOutboxFileURL ?? Self.completionOutboxFileURL(forProfile: effectiveProfileId)
    }
    
    // MARK: - Episode Index (O(1) lookup for large libraries)
    
    /// Flat lookup index for episodes — avoids O(N×M) nested loops in metadata lookups.
    struct EpisodeIndex {
        let byGuid: [String: (episode: Episode, podcast: Podcast)]
        let byAudioUrl: [String: (episode: Episode, podcast: Podcast)]
        let byGuidCaseInsensitive: [String: (episode: Episode, podcast: Podcast)]
    }
    
    /// Test seam: how many times `buildEpisodeIndex()` has run on this service. Production code never
    /// reads it; `EpisodeIndexBuildTests` and the sync parity tests pin that an empty pull builds none.
    private(set) var episodeIndexBuildCount = 0
    /// Test seam: how many per-key case-folded guid scans (`subscribedEpisode(caseInsensitiveGuid:)`) have run. Each is
    /// one unindexed fetch on the main actor, so a path that walks many rows must not reach it once per row.
    private(set) var caseFoldedGuidLookupCount = 0
    /// Test seam: how many times a hidden re-read built its case-folded guid map (`hiddenRereadCaseFoldedTargets()`), a
    /// walk of the whole library. Once per walk at most, and only when some row missed both exact lookups.
    private(set) var hiddenRereadCaseFoldBuildCount = 0
    /// Test seam: makes the batched episode fetches (`subscribedEpisodes(forGuids:)` / `(forAudioUrls:)`) answer as they
    /// do when the store throws. Production code never sets it.
    var failsBatchedEpisodeFetchesForTesting = false

    /// Build a flat lookup index from the current subscriptions.
    /// O(N) once, then O(1) per lookup instead of O(N×M) per lookup.
    func buildEpisodeIndex() -> EpisodeIndex {
        episodeIndexBuildCount += 1
        var byGuid: [String: (episode: Episode, podcast: Podcast)] = [:]
        var byAudioUrl: [String: (episode: Episode, podcast: Podcast)] = [:]
        var byGuidCI: [String: (episode: Episode, podcast: Podcast)] = [:]
        for podcast in subscriptions {
            // Same deleted-model hazard as `applyActionsForPodcast`: the subs-delta
            // step of this very cycle can cascade-delete a podcast and its episodes on
            // the background writer. Reading a deleted model's @Persisted properties
            // traps in `_FullFutureBackingData.getValue`, so an unguarded index build
            // would simply relocate the crash.
            guard podcast.modelContext != nil, !podcast.isDeleted else {
                logger.debug("Skipped deleted podcast while building episode index")
                continue
            }
            for episode in podcast.episodes {
                guard episode.modelContext != nil, !episode.isDeleted else {
                    logger.debug("Skipped deleted episode while building episode index")
                    continue
                }
                let entry = (episode: episode, podcast: podcast)
                byGuid[episode.guid] = entry
                byGuidCI[episode.guid.lowercased()] = entry
                if let url = episode.audioUrl {
                    byAudioUrl[url] = entry
                }
            }
        }
        return EpisodeIndex(byGuid: byGuid, byAudioUrl: byAudioUrl, byGuidCaseInsensitive: byGuidCI)
    }
    
    /// Resolve an action key to the episode it names, using the index that
    /// `syncEpisodeActions` already builds.
    ///
    /// This is the single lookup that replaced four. `lookupDevicePosition`,
    /// `lookupEpisodeMetadata`, `isEpisodePlayed` and `lookupSkipOutroSeconds` each
    /// re-implemented the same resolution ladder as a `subscriptions × podcast.episodes`
    /// scan, and the pull loop called all four for every action in conflict — four
    /// library scans per action, on the MainActor. All four have since been deleted:
    /// they outlived their last call site, and a divergent twin of a resolution ladder
    /// is exactly what produced the conflict-targeting bug (see `resolveConflict`).
    ///
    /// The ladder is unchanged and its order is load-bearing: exact GUID, then
    /// case-insensitive GUID (UUIDs are case-insensitive per RFC 4122 and gPodder
    /// servers do not always echo the feed's casing), then the key read as an audio
    /// URL (gpodder.net strips GUIDs), then the action's separate audio URL.
    ///
    /// **One ordering difference, deliberately.** The four helpers searched
    /// podcast-by-podcast — all four rungs within each subscription before moving to the
    /// next — so the *first podcast with any match* won. This searches rung-by-rung
    /// across the whole library, so an exact GUID anywhere beats a case-insensitive or
    /// audio-URL match in an earlier podcast. That is the order `canonicalActionKey`
    /// already uses to derive the key these lookups are handed, so resolving the key a
    /// second time by a different rule was the inconsistency; the two now agree. It can
    /// only diverge when one string is an exact GUID in one subscription and an audio
    /// URL in another — possible, since many feeds use the enclosure URL as the GUID,
    /// but it needs the collision to span two subscribed podcasts.
    ///
    /// Duplicate GUIDs resolve to whichever episode the index kept, which is the last one
    /// in `subscriptions` order — see `buildEpisodeIndex`, and `firstSubscribed`, which
    /// documents and deliberately mirrors that same tie-break. Note this is the opposite
    /// of `SyncStore.applyFeedResult`'s first-wins dictionary, which is matching what
    /// `podcast.episodes.first(where:)` did *there*. Two different questions, two
    /// different pre-existing answers; neither is changed here.
    ///
    /// Same deleted-model hazard as `buildEpisodeIndex`: the subscription-delta step of
    /// this very cycle can cascade-delete a podcast on the background writer between the
    /// index being built and this lookup running, and reading a deleted model's
    /// properties traps. An entry that has since died resolves to `nil`, which the
    /// callers already handle as "unresolvable".
    func resolveEpisode(
        guid: String,
        audioUrlFallback: String?,
        in index: EpisodeIndex
    ) -> (episode: Episode, podcast: Podcast)? {
        func live(_ entry: (episode: Episode, podcast: Podcast)?) -> (episode: Episode, podcast: Podcast)? {
            guard let entry,
                  entry.episode.modelContext != nil, !entry.episode.isDeleted,
                  entry.podcast.modelContext != nil, !entry.podcast.isDeleted else { return nil }
            return entry
        }

        if let hit = live(index.byGuid[guid]) { return hit }
        if let hit = live(index.byGuidCaseInsensitive[guid.lowercased()]) { return hit }
        if let hit = live(index.byAudioUrl[guid]) { return hit }
        if let fallback = audioUrlFallback, fallback != guid, let hit = live(index.byAudioUrl[fallback]) {
            return hit
        }
        return nil
    }

    /// Canonical key for actionMap entries.
    /// Always prefers GUID when the episode is known locally; falls back to URL.
    /// This prevents split-brain where server actions (keyed by URL for gpodder.net
    /// which strips GUIDs) and local actions (keyed by GUID) never meet.
    func canonicalActionKey(for action: EpisodeAction, index: EpisodeIndex) -> String {
        // If action has a GUID and we know that episode locally, use GUID
        if let guid = action.guid, index.byGuid[guid] != nil {
            return guid
        }
        // If action has an episode URL and we can find the episode, use its GUID.
        //
        // The liveness guard is load-bearing: the pull loop now yields every
        // `pullYieldInterval` actions, so the MainActor can run an unsubscribe — or
        // merge the background writer's deletes — between the index being built and
        // this lookup running. The index holds a strong reference to the episode either
        // way, and reading a deleted model's properties traps. `resolveEpisode` guards
        // every rung for this reason; this function runs first, for every action.
        if let entry = index.byAudioUrl[action.episode],
           entry.episode.modelContext != nil,
           !entry.episode.isDeleted {
            return entry.episode.guid
        }
        // Fallback: use whatever the action provides (guid ?? episode URL)
        return action.guid ?? action.episode
    }

    /// Bounded canonical-key lookup for single-action call sites.
    ///
    /// Same contract as `canonicalActionKey(for:index:)` — GUID first, then audio URL,
    /// then whatever the action carries — but it costs two predicate fetches instead of
    /// materializing every episode in the library.
    ///
    /// **Why this exists.** `buildEpisodeIndex()` walks `subscriptions × podcast.episodes`,
    /// and every `podcast.episodes` access is a SwiftData to-many fault: one fetch per
    /// podcast, materializing the whole episode table. This service is `@MainActor`, and an
    /// unstructured `Task {}` inside a `@MainActor` method inherits the actor — so the push
    /// Task in `PlayerManager.syncProgress()` ran that entire traversal on the main thread,
    /// every `syncInterval`, for the length of a playback session. In 26.9.0 the
    /// FRONTBOARD scene-create watchdog caught it mid-fetch after 18 hours of background
    /// playback and killed the app (0x8BADF00D; app CPU was 2%, so it was blocked on store
    /// I/O rather than spinning). Keep the single-action paths bounded —
    /// `MainActorLibraryTraversalGuardTests` is what enforces it, since no unit test can
    /// reproduce a 30-second wall-clock watchdog.
    func canonicalActionKey(for action: EpisodeAction) -> String {
        // If action has a GUID and we know that episode locally, use GUID
        if let guid = action.guid, subscribedEpisode(guid: guid) != nil {
            return guid
        }
        // If action has an episode URL and we can find the episode, use its GUID
        if let episode = subscribedEpisode(audioUrl: action.episode) {
            return episode.guid
        }
        // Fallback: use whatever the action provides (guid ?? episode URL)
        return action.guid ?? action.episode
    }

    /// Candidate cap for the two canonical-key fetches. A GUID or an audio URL identifies
    /// at most a handful of rows in any sane library; the cap exists for the pathological
    /// one — a malformed feed that gives thousands of episodes the same empty GUID — which
    /// is precisely the case that must not be allowed to reintroduce a whole-table read on
    /// the main actor.
    private static let canonicalKeyCandidateLimit = 64

    /// Which show owns a key two subscribed shows share (feeds that number their items "1", "2"…; an ad-free feed
    /// that repeats the free feed's GUIDs).
    enum SubscriptionTie {
        /// The last subscribed, as `buildEpisodeIndex`'s dictionaries resolve it. The action-map paths use this.
        case lastSubscribed
        /// The first subscribed. The Pro side channels (hidden / completed / un-completed) use this: with last-wins,
        /// subscribing to a new show would move the older show's history onto it.
        case firstSubscribed

        /// Whether a candidate at `position` in `subscriptions` replaces the current best at `current`.
        func prefers(_ position: Int, over current: Int) -> Bool {
            self == .lastSubscribed ? position >= current : position < current
        }
    }

    private func subscribedEpisode(guid: String, tie: SubscriptionTie = .lastSubscribed) -> Episode? {
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> { $0.guid == guid })
        descriptor.fetchLimit = Self.canonicalKeyCandidateLimit
        return firstSubscribed(in: descriptor, tie: tie)
    }

    /// Candidate cap per guid for the batched fetch below: a guid is shared by a handful of rows at most (a
    /// re-published item, two subscribed shows syndicating one feed).
    private static let seedCandidatesPerGuid = 16

    /// The subscribed episodes for a set of guids, in ONE predicate fetch: the batched twin of
    /// `subscribedEpisode(guid:)`, in the shape of `PodcastManager.playedStatus(forGuids:)`.
    ///
    /// An episode counts only when it and its podcast are live and the podcast is in `subscriptions`. For a guid two
    /// subscribed podcasts share, `tie` decides (default: the last subscribed, as `firstSubscribed` keeps). A guid with
    /// no subscribed episode is simply absent.
    ///
    /// - Returns: `nil` when the fetch throws, so the caller records nothing for the window, which is different from
    ///   `[:]` (no guid found). It deliberately does not fall back to a whole-table read: that would BE the main-actor
    ///   traversal this exists to avoid, on the one path where the store is already known to be unhappy.
    private func subscribedEpisodes(forGuids guids: Set<String>, tie: SubscriptionTie = .lastSubscribed) -> [String: Episode]? {
        guard !guids.isEmpty else { return [:] }
        guard !failsBatchedEpisodeFetchesForTesting else { return nil }
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> { guids.contains($0.guid) })
        descriptor.fetchLimit = guids.count * Self.seedCandidatesPerGuid

        let candidates: [Episode]
        do {
            candidates = try modelContext.fetch(descriptor)
        } catch {
            logger.error("subscribedEpisodes(forGuids:) fetch failed: \(error.localizedDescription)")
            return nil
        }

        var rank: [PersistentIdentifier: Int] = [:]
        for (position, podcast) in subscriptions.enumerated()
        where podcast.modelContext != nil && !podcast.isDeleted {
            rank[podcast.persistentModelID] = position
        }

        var best: [String: (episode: Episode, rank: Int)] = [:]
        for episode in candidates {
            // Reading a deleted model's persisted properties traps, so liveness comes first.
            guard episode.modelContext != nil, !episode.isDeleted,
                  let podcast = episode.podcast, podcast.modelContext != nil, !podcast.isDeleted,
                  let position = rank[podcast.persistentModelID] else { continue }
            let guid = episode.guid
            if let current = best[guid], !tie.prefers(position, over: current.rank) { continue }
            best[guid] = (episode, position)
        }
        return best.mapValues(\.episode)
    }

    /// The subscribed episodes for a set of audio URLs, in ONE predicate fetch: `subscribedEpisodes(forGuids:)` for the
    /// audio-URL rung, with the same scoping, `tie` and `nil`-on-throw meaning.
    func subscribedEpisodes(forAudioUrls urls: Set<String>, tie: SubscriptionTie = .lastSubscribed) -> [String: Episode]? {
        guard !urls.isEmpty else { return [:] }
        guard !failsBatchedEpisodeFetchesForTesting else { return nil }
        let targets: [String?] = Array(urls)
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> { targets.contains($0.audioUrl) })
        descriptor.fetchLimit = urls.count * Self.seedCandidatesPerGuid

        let candidates: [Episode]
        do {
            candidates = try modelContext.fetch(descriptor)
        } catch {
            logger.error("subscribedEpisodes(forAudioUrls:) fetch failed: \(error.localizedDescription)")
            return nil
        }

        var rank: [PersistentIdentifier: Int] = [:]
        for (position, podcast) in subscriptions.enumerated()
        where podcast.modelContext != nil && !podcast.isDeleted {
            rank[podcast.persistentModelID] = position
        }

        var best: [String: (episode: Episode, rank: Int)] = [:]
        for episode in candidates {
            // Reading a deleted model's persisted properties traps, so liveness comes first.
            guard episode.modelContext != nil, !episode.isDeleted,
                  let podcast = episode.podcast, podcast.modelContext != nil, !podcast.isDeleted,
                  let position = rank[podcast.persistentModelID],
                  let url = episode.audioUrl else { continue }
            if let current = best[url], !tie.prefers(position, over: current.rank) { continue }
            best[url] = (episode, position)
        }
        return best.mapValues(\.episode)
    }

    /// Bounded twin of `resolveEpisode(guid:audioUrlFallback:in:)`.
    ///
    /// Same ladder, same order, same tie-break — but two to four capped predicate
    /// fetches instead of `buildEpisodeIndex()`, which faults `subscriptions ×
    /// podcast.episodes` on the `@MainActor`. That traversal is what blew the
    /// scene-create watchdog budget in 26.9.0, and `MainActorLibraryTraversalGuardTests`
    /// is what keeps single-key call sites off it: the index is for resolving a whole
    /// pulled window at once, not one conflict the user just tapped.
    func resolveEpisode(guid: String, audioUrlFallback: String?,
                        tie: SubscriptionTie = .lastSubscribed) -> (episode: Episode, podcast: Podcast)? {
        func paired(_ episode: Episode?) -> (episode: Episode, podcast: Podcast)? {
            guard let episode, episode.modelContext != nil, !episode.isDeleted,
                  let podcast = episode.podcast, podcast.modelContext != nil, !podcast.isDeleted
            else { return nil }
            return (episode, podcast)
        }

        if let hit = paired(subscribedEpisode(guid: guid, tie: tie)) { return hit }
        if let hit = paired(subscribedEpisode(caseInsensitiveGuid: guid, tie: tie)) { return hit }
        if let hit = paired(subscribedEpisode(audioUrl: guid, tie: tie)) { return hit }
        if let fallback = audioUrlFallback, fallback != guid,
           let hit = paired(subscribedEpisode(audioUrl: fallback, tie: tie)) { return hit }
        return nil
    }

    /// The case-insensitive GUID rung, bounded.
    ///
    /// gpodder.net does not always echo the feed's GUID casing, and UUIDs are
    /// case-insensitive per RFC 4122, so this rung is load-bearing rather than
    /// defensive. `#Predicate` cannot express case-insensitive equality, so the fetch
    /// asks for a *superset* — `localizedStandardContains` is case- and
    /// diacritic-insensitive — and the equality is settled in memory over the capped
    /// candidate set. Same cap and same `firstSubscribed` tie-break as the exact rung,
    /// so it cannot widen what counts as a local match.
    private func subscribedEpisode(caseInsensitiveGuid guid: String, tie: SubscriptionTie = .lastSubscribed) -> Episode? {
        guard !guid.isEmpty else { return nil }
        caseFoldedGuidLookupCount += 1
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate<Episode> { $0.guid.localizedStandardContains(guid) }
        )
        descriptor.fetchLimit = Self.canonicalKeyCandidateLimit
        let lowered = guid.lowercased()
        return firstSubscribed(in: descriptor, tie: tie, matching: { $0.guid.lowercased() == lowered })
    }

    private func subscribedEpisode(audioUrl: String, tie: SubscriptionTie = .lastSubscribed) -> Episode? {
        let target: String? = audioUrl
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> { $0.audioUrl == target })
        descriptor.fetchLimit = Self.canonicalKeyCandidateLimit
        return firstSubscribed(in: descriptor, tie: tie)
    }

    /// Narrow fetched candidates down to one reached through `subscriptions`.
    ///
    /// The scoping is load-bearing and easy to get wrong: `buildEpisodeIndex` only ever
    /// indexes episodes belonging to subscribed podcasts, while a bare
    /// `FetchDescriptor<Episode>` also sees unsubscribed — and other-profile — episodes
    /// (the same hazard called out in `EpisodeDetailSheetHelper`). Trusting the fetch on
    /// its own would silently widen what counts as a local match.
    ///
    /// Ties resolve the way the index's dictionaries do: it fills them in `subscriptions`
    /// order and lets later writes win, so the last subscribed podcast owns a duplicate
    /// (`tie: .lastSubscribed`, the default). The Pro side channels pass `.firstSubscribed`.
    /// - Parameter matching: an extra in-memory predicate for rungs whose comparison
    ///   `#Predicate` cannot express, applied to the same capped candidate set.
    private func firstSubscribed(in descriptor: FetchDescriptor<Episode>,
                                 tie: SubscriptionTie = .lastSubscribed,
                                 matching: (Episode) -> Bool = { _ in true }) -> Episode? {
        guard let candidates = try? modelContext.fetch(descriptor), !candidates.isEmpty else {
            return nil
        }

        var rank: [PersistentIdentifier: Int] = [:]
        for (position, podcast) in subscriptions.enumerated()
        where podcast.modelContext != nil && !podcast.isDeleted {
            rank[podcast.persistentModelID] = position
        }

        var best: (episode: Episode, rank: Int)?
        for episode in candidates {
            // Same deleted-model hazard `buildEpisodeIndex` guards against: reading a
            // deleted model's persisted properties traps in `_FullFutureBackingData`.
            guard episode.modelContext != nil, !episode.isDeleted,
                  let podcast = episode.podcast, !podcast.isDeleted,
                  let position = rank[podcast.persistentModelID],
                  matching(episode) else { continue }
            if let current = best, !tie.prefers(position, over: current.rank) { continue }
            best = (episode, position)
        }
        return best?.episode
    }
    
    // MARK: - File-Based ActionMap Persistence
    
    /// File URL for the action map JSON file (replaces UserDefaults for large maps).
    /// The default (nil / "global") profile keeps the legacy unsuffixed filename for
    /// backward compatibility; named profiles get a `_<profileId>` suffix so positions
    /// never leak across profiles.
    static var actionMapFileURL: URL {
        actionMapFileURL(forProfile: nil)
    }

    /// Profile-scoped action map path. Named profiles get a `_<profileId>` suffix; the
    /// default (nil / "global") profile keeps the legacy unsuffixed filename.
    static func actionMapFileURL(forProfile profileId: String?) -> URL {
        let appSupport = URL.applicationSupportDirectory
        if let profileId, profileId != "global" {
            return appSupport.appendingPathComponent("episodeActionMap_\(profileId).json")
        }
        return appSupport.appendingPathComponent("episodeActionMap.json")
    }

    /// Profile-scoped completion outbox path. Mirrors `actionMapFileURL(forProfile:)`.
    static func completionOutboxFileURL(forProfile profileId: String?) -> URL {
        let appSupport = URL.applicationSupportDirectory
        if let profileId, profileId != "global" {
            return appSupport.appendingPathComponent("pendingCompletionOutbox_\(profileId).json")
        }
        return appSupport.appendingPathComponent("pendingCompletionOutbox.json")
    }
    
    // MARK: - Dependencies (injected)
    
    private let modelContext: ModelContext
    private let subscriptionsProvider: () -> [Podcast]
    private let syncClientProvider: () -> SyncClient?
    private let profileIdProvider: () -> String?
    /// The active profile's type, nil when none is saved. Not a per-episode read: it decodes the saved profiles.
    private let profileTypeProvider: () -> ProfileType?
    private let deviceIdProvider: () -> String

    /// Where to record the versions the outbox flush earns. A closure rather than
    /// the store itself so `PlayerManager.playbackBaselines` stays lazy — it is a file read,
    /// deliberately deferred to first sync rather than paid at launch. `nil` where there is
    /// nothing to record: gPodder, and tests asserting on what went out.
    var playbackBaselinesProvider: (() -> PlaybackBaselineStore?)?

    /// Whether the active profile is paused by the Sync Unlock gate: its client is unwired and the app runs as Vault, but
    /// the profile, its action map and its outboxes stay. `nil` where there is no gate (gPodder, most tests).
    var pausedProfileProvider: (() -> Bool)?

    /// Whether a play-state write (a position, a played flag, a completion) is recorded in the profile's upload queues:
    /// with a live client, or while the profile is paused. A paused profile resumes with its history intact, so plays made
    /// meanwhile wait in the same profile-scoped queues for the first sync after the unlock; they carry the stamps they
    /// were made with. Vault, with no profile at all, has nobody to replay them to and queues nothing.
    var recordsPlayStateForUpload: Bool {
        syncClient != nil || (pausedProfileProvider?() ?? false)
    }

    /// Whether a finish is also queued in the completion outbox: only where something drains it. The outbox is sent by
    /// `ProSyncOrchestrator` (and the bulk mark and undo) as `POST /playback` with `completed: true`. A gPodder or
    /// Nextcloud profile has no such write: its finish is the `play` at `position == total` the action outbox already
    /// carries, so a completion queued there was never sent and never removed. True for a YourPods profile whether its
    /// client is live or paused, because `completionIsServerAuthoritative` also reads the profile's type.
    var queuesCompletionsForUpload: Bool {
        recordsPlayStateForUpload && completionIsServerAuthoritative
    }

    /// The pause a 429 set for sync traffic (gap5-3). When it runs, the outbox flush and the drains send nothing and
    /// leave their entries queued. `nil` where there is none to consult (gPodder, most tests).
    var syncBackoff: SyncBackoff?

    /// Whether the pause a 429 set is still running. While it is, a flush or drain sends nothing: every further request
    /// would be another 429 that keeps the household's per-IP bucket empty. The entries stay queued and the first
    /// trigger after the pause sends them, with the observation stamps they were queued with.
    private func pausedByRateLimit(_ what: String) -> Bool {
        guard let remaining = syncBackoff?.remaining(), remaining > 0 else { return false }
        logger.info("\(what): paused \(Int(remaining.rounded(.up)))s more by a 429's Retry-After — nothing sent, entries stay queued")
        return true
    }
    private let queueItemsProvider: () -> [QueueItem]
    
    /// Pre-save store health check. Returns `true` if the store is safe to write.
    /// Injected for testability — production uses `StoreHealthProbe.rawWriteProbe`.
    private let storeHealthCheck: @Sendable () -> Bool

    /// The global "how near the end counts as finished" setting, read fresh on every use.
    ///
    /// A closure rather than a stored `Int` for the same reason every other dependency here
    /// is one: this service is constructed in `PodcastManager.init`, before `settingsManager`
    /// is assigned, and the user can change the value at any time afterwards. A snapshot
    /// taken at construction would be both nil-at-birth and permanently stale.
    ///
    /// Its default answers `EpisodeCompletionRule.defaultCompletionRemainingSeconds`, never
    /// `0`. The distinction matters: `0` would silently switch the clause off for any
    /// service built without a provider — every test in the suite — which is how a rule can
    /// pass its own unit tests and never fire in the app.
    private let completionRemainingProvider: () -> Int

    /// Convenience for the four call sites below.
    private var completionRemainingSeconds: Int { completionRemainingProvider() }
    
    /// Background write actor — when set, the cooperative apply path delegates here.
    private(set) var syncStore: SyncStore?
    
    /// Live read of the currently-playing episode's GUID (for SyncStore's playing-guid
    /// exclusion). MainActor-isolated and `@Sendable` so the background actor can re-read
    /// it across the actor boundary per podcast (`await`) for a fresh value.
    var currentlyPlayingGuidProvider: (@MainActor @Sendable () -> String?)?
    
    /// Called after SyncStore writes, so the main context can refresh.
    var onMainContextRefreshNeeded: (() -> Void)?
    
    private let logger = Logger(subsystem: "com.yourpods", category: "episodeActionSync")
    
    // MARK: - Init
    
    init(
        modelContext: ModelContext,
        subscriptionsProvider: @escaping () -> [Podcast],
        syncClientProvider: @escaping () -> SyncClient?,
        profileIdProvider: @escaping () -> String?,
        deviceIdProvider: @escaping () -> String,
        queueItemsProvider: @escaping () -> [QueueItem] = { [] },
        storeHealthCheck: @escaping @Sendable () -> Bool = { true },
        completionRemainingProvider: @escaping () -> Int = { EpisodeCompletionRule.defaultCompletionRemainingSeconds },
        profileTypeProvider: @escaping () -> ProfileType? = { nil },
        syncStore: SyncStore? = nil,
        outboxFileURL: URL? = nil,
        completionOutboxFileURL: URL? = nil
    ) {
        self.modelContext = modelContext
        self.subscriptionsProvider = subscriptionsProvider
        self.syncClientProvider = syncClientProvider
        self.profileIdProvider = profileIdProvider
        self.deviceIdProvider = deviceIdProvider
        self.queueItemsProvider = queueItemsProvider
        self.storeHealthCheck = storeHealthCheck
        self.completionRemainingProvider = completionRemainingProvider
        self.profileTypeProvider = profileTypeProvider
        self.syncStore = syncStore

        let appSupport = URL.applicationSupportDirectory
        if let outboxFileURL {
            self.outboxFileURL = outboxFileURL
        } else {
            self.outboxFileURL = appSupport.appendingPathComponent("pendingActionOutbox.json")
        }
        self.injectedCompletionOutboxFileURL = completionOutboxFileURL
    }
    
    /// Set the SyncStore after initialization (called from PodcastManager.init).
    /// Pass nil to disable background delegation (used by parity tests).
    func setSyncStore(_ store: SyncStore?) {
        self.syncStore = store
    }

    // MARK: - Pro delta cursor

    /// Opaque `?since=` cursor for the Pro `/playback/recent` delta, stored per profile.
    /// Kept separate from the Unix `lastEpisodeActionSync_*` cursor, which remains the
    /// gPodder contract — the two servers parse `?since=` differently.
    private static func cursorTokenKey(profileId: String) -> String {
        cursorTokenKeyPrefix + profileId
    }

    /// Prefix of every profile's cursor key. Store recovery removes each key under it (`YourPodsApp
    /// .clearSyncStateForStoreRecovery`): it is NOT covered by the `lastEpisodeActionSync_` prefix reset there.
    nonisolated static let cursorTokenKeyPrefix = "lastEpisodeActionSyncToken_"

    private static func storedCursorToken(profileId: String) -> String? {
        UserDefaults.standard.string(forKey: cursorTokenKey(profileId: profileId))
    }

    /// The cursor the server handed back on the last pull, **not yet committed**.
    ///
    /// The cursor used to be written the moment it arrived, which marks a window consumed
    /// before anything has consumed it. Two ways that loses changes for good, since the
    /// server will not resend a window the client has acknowledged:
    ///
    /// 1. **Routine.** Only `ProSyncOrchestrator` applies the hidden / completed /
    ///    uncompleted side-channels. `PlayerManager.syncPlaybackState` pulls on every
    ///    episode change and applies none of them — so each track change fetched a window
    ///    of state changes, advanced past it, and dropped it.
    /// 2. **On cancellation or crash.** The orchestrator's own comment says the in-memory
    ///    mutations are "re-applied on the next sync if this one is cancelled". That is
    ///    only true while the cursor has not already moved past them.
    ///
    /// Discarding the pending token is always safe: the window is re-delivered and the
    /// applies are idempotent. Committing it without applying is not.
    private var pendingCursorToken: CursorToken?

    /// Acknowledge the last pulled window — call **after** its changes have been applied.
    ///
    /// A caller that does not apply the side-channels simply never calls this, and the
    /// window is re-delivered to one that does. That costs a repeated fetch; the
    /// alternative costs the changes themselves.
    func commitCursorToken() {
        guard let pending = pendingCursorToken else { return }
        commitCursorToken(matching: pending)
    }

    /// Acknowledge exactly the window a caller applied, by the cursor it captured with it.
    ///
    /// The pending slot holds whichever pull landed LAST, and the orchestrator awaits the
    /// network between its pull and its commit. An episode change pulls in that gap and
    /// applies no hidden or favorite changes, so committing "the pending cursor" there
    /// acknowledged a window nothing had applied — and the server never resends it. A
    /// newer pending cursor is left pending for whoever applies its window.
    ///
    /// Refuses (`mayCommit`) when the profile was deleted or switched away from, or the sync cancelled, while the
    /// caller was suspended between its pull and this call.
    /// - Returns: whether the cursor was stored.
    @discardableResult
    func commitCursorToken(matching cursor: CursorToken) -> Bool {
        guard mayCommit(cursor) else { return false }
        Self.storeCursorToken(cursor.token, profileId: cursor.profileId)
        if pendingCursorToken == cursor { pendingCursorToken = nil }
        withheldStreak = nil
        logger.info("Committed delta cursor after applying its changes")
        return true
    }

    /// Test seam: whether a pulled window is still waiting to be acknowledged.
    var hasPendingCursorToken: Bool { pendingCursorToken != nil }

    /// How many consecutive sync cycles may withhold the SAME window before it is
    /// acknowledged anyway. See `withholdCursorToken(failedChannels:)`.
    static let maxConsecutiveWithheldCommits = 5

    /// Consecutive withholds of one window, keyed by the cursor it was pulled from.
    private var withheldStreak: (profileId: String, since: String?, count: Int)?

    /// Record that the last pulled window was NOT fully applied, for a reason other
    /// than cancellation (cancellation is transient and must not count).
    ///
    /// Withholding is the right call for a transient failure — the window comes back
    /// next cycle. It is the wrong call for one that fails every cycle: the cursor
    /// never moves again, every sync re-pulls the same `/playback/recent` since, and
    /// every change after that window is frozen out for good. So after
    /// `maxConsecutiveWithheldCommits` withholds of the same window this commits it
    /// anyway and logs which side-channel kept failing. The changes in that window
    /// are lost on this device — the same outcome the older code had on every
    /// failure, now confined to a window that has already failed five times.
    ///
    /// - Returns: `true` when the window was committed (escaped).
    @discardableResult
    func withholdCursorToken(failedChannels: [String]) -> Bool {
        guard let pending = pendingCursorToken else { return false }
        return withholdCursorToken(matching: pending, failedChannels: failedChannels)
    }

    /// `withholdCursorToken(failedChannels:)` for the window a caller captured — an escape
    /// commits that window's cursor, never a newer pending one.
    @discardableResult
    func withholdCursorToken(matching cursor: CursorToken, failedChannels: [String]) -> Bool {
        // A window that could not be committed is not counted towards the escape either.
        guard mayCommit(cursor) else { return false }
        let since = Self.storedCursorToken(profileId: cursor.profileId)
        var count = 1
        if let streak = withheldStreak, streak.profileId == cursor.profileId, streak.since == since {
            count = streak.count + 1
        }
        let channels = failedChannels.joined(separator: ",")
        guard count >= Self.maxConsecutiveWithheldCommits else {
            withheldStreak = (cursor.profileId, since, count)
            logger.info("Delta cursor withheld (\(count)/\(Self.maxConsecutiveWithheldCommits)) — failed channel(s): \(channels, privacy: .public)")
            return false
        }
        logger.error("Delta cursor withheld \(count) cycles in a row from since=\(since ?? "nil", privacy: .public) — failed channel(s): \(channels, privacy: .public). Committing past the window so later changes can arrive.")
        return commitCursorToken(matching: cursor)
    }

    private static func storeCursorToken(_ token: String, profileId: String) {
        UserDefaults.standard.set(token, forKey: cursorTokenKey(profileId: profileId))
    }

    // MARK: - One-time hidden re-read
    //
    // In earlier versions, undoing a bulk Mark as Played/Unplayed rewrote hidden flags here and pushed nothing, so a device
    // that ran it can hold flags the server disagrees with for good. Each YourPods profile therefore reads every row's
    // `hidden` once more (`ProSyncOrchestrator.rereadHiddenFlagsOnce`). This is that walk's bookkeeping and its row filter.
    //
    // Key names: none starts with `lastEpisodeActionSync`, so store recovery's prefix sweep leaves them alone, on
    // purpose. Recovery resets the delta cursor, and a profile with no cursor reads the account whole on its normal pull
    // (which applies every row's `hidden`), so `planHiddenReread` marks it done and drops the resume point by itself. The
    // hidden set is not store data either: it lives in UserDefaults and survives a recovery.

    /// `<prefix><profileId>`: this profile's hidden flags were re-read to the end, or never needed it.
    nonisolated static let hiddenRereadDoneKeyPrefix = "hiddenRereadDone_"
    /// `<prefix><profileId>`: the `timestamp` of the last page a walk cut short applied in full; the next sync resumes there.
    nonisolated static let hiddenRereadCursorKeyPrefix = "hiddenRereadCursor_"
    /// `<prefix><profileId>`: the account binding (`EpisodeDiscoveryOwner.key`) the two keys above were written under.
    /// Editing a profile can point it at another account and keep its id; the flag and resume point are that account's.
    nonisolated static let hiddenRereadBindingKeyPrefix = "hiddenRereadBinding_"

    /// THE direction switch. `true`: the re-read takes the server's value both ways, so a server `false` un-hides an
    /// episode hidden here, by design. That includes a hide made under another profile of this device
    /// when this account holds a row for the episode, which is what a reset cursor's full pull already does. `false`
    /// makes the re-read hide-only.
    static let hiddenRereadAppliesServerUnhides = true

    /// How many rows of one page are resolved, and how many are matched and applied, at a time. One hide request stamps
    /// all its rows alike and a page covers its last stamp's whole group, so a page can be thousands of rows.
    static let hiddenRereadChunkSize = 500

    /// A re-read owed to one profile, decided as its sync starts.
    struct HiddenRereadPlan: Equatable {
        let profileId: String
    }

    /// Whether the active profile still owes its one-time hidden re-read. Call BEFORE the cycle's normal pull: that pull
    /// commits a cursor, and "no stored cursor" is the question.
    ///
    /// - A flag or resume point written under another account binding, or with none recorded, is dropped first: the
    ///   profile was pointed at another account under the same id, and the walk starts again from the first row.
    /// - A profile with no stored delta cursor is reading the account whole on its normal pull, which applies every
    ///   row's `hidden`. It is marked done here, with no second read, so a profile created on this build never walks.
    ///
    /// - Parameter binding: `EpisodeDiscoveryOwner.key` for the active profile.
    func planHiddenReread(binding: String) -> HiddenRereadPlan? {
        let profileId = activeProfileId ?? "global"
        let defaults = UserDefaults.standard
        let doneKey = Self.hiddenRereadDoneKeyPrefix + profileId
        let cursorKey = Self.hiddenRereadCursorKeyPrefix + profileId
        let bindingKey = Self.hiddenRereadBindingKeyPrefix + profileId
        let hasState = defaults.object(forKey: doneKey) != nil || defaults.object(forKey: cursorKey) != nil
        if hasState, defaults.string(forKey: bindingKey) != binding {
            defaults.removeObject(forKey: doneKey)
            defaults.removeObject(forKey: cursorKey)
            logger.info("Hidden re-read: the profile's account binding changed — its flag and resume point were dropped")
        }
        defaults.set(binding, forKey: bindingKey)
        guard !defaults.bool(forKey: doneKey) else { return nil }
        guard Self.storedCursorToken(profileId: profileId) != nil else {
            defaults.set(true, forKey: doneKey)
            defaults.removeObject(forKey: cursorKey)
            logger.info("Hidden re-read: no stored delta cursor — the normal pull reads the account whole; marked done")
            return nil
        }
        return HiddenRereadPlan(profileId: profileId)
    }

    /// Whether `plan`'s profile is still the active one.
    func isCurrent(_ plan: HiddenRereadPlan) -> Bool { (activeProfileId ?? "global") == plan.profileId }

    /// Where a walk cut short resumes: the `timestamp` of the last page it applied in full, verbatim.
    func hiddenRereadResumeToken(for plan: HiddenRereadPlan) -> String? {
        UserDefaults.standard.string(forKey: Self.hiddenRereadCursorKeyPrefix + plan.profileId)
    }

    /// Records a page's `timestamp` as the resume point. Call only once EVERY row of that page has been applied: the
    /// server's `since` is exclusive, and a page can be one group of rows sharing a stamp, so a resume point set
    /// mid-page skips the rest of the group for good.
    func storeHiddenRereadResumeToken(_ token: String, for plan: HiddenRereadPlan) {
        UserDefaults.standard.set(token, forKey: Self.hiddenRereadCursorKeyPrefix + plan.profileId)
    }

    /// Marks `plan`'s profile done after a complete walk and drops its resume point.
    func finishHiddenReread(_ plan: HiddenRereadPlan) {
        UserDefaults.standard.set(true, forKey: Self.hiddenRereadDoneKeyPrefix + plan.profileId)
        UserDefaults.standard.removeObject(forKey: Self.hiddenRereadCursorKeyPrefix + plan.profileId)
    }

    /// Local hide/unhide writes counted while a re-read walks, and the count each episode was last written at. A hide
    /// made while a page is on the wire is pushed and acknowledged outside the outbox, so it is no longer owed when the
    /// page lands, and the page was read before it. Local bookkeeping, never a clock.
    private var localHiddenWriteCount = 0
    private var localHiddenWriteMarks: [String: Int] = [:]
    private var hiddenRereadWalks = 0

    /// The count of local hidden writes so far. A walk reads it before each page request.
    var localHiddenWriteMark: Int { localHiddenWriteCount }

    /// Starts recording local hidden writes for a walk. Balanced by `endHiddenRereadWalk()`.
    func beginHiddenRereadWalk() { hiddenRereadWalks += 1 }

    /// Stops recording once no walk is left, and forgets what was recorded.
    func endHiddenRereadWalk() {
        hiddenRereadWalks = max(0, hiddenRereadWalks - 1)
        if hiddenRereadWalks == 0 { localHiddenWriteMarks.removeAll() }
    }

    private func noteLocalHiddenWrites(_ changes: [HiddenStateChange], resolved: [String: Episode]) {
        guard hiddenRereadWalks > 0 else { return }
        localHiddenWriteCount += 1
        for change in changes {
            localHiddenWriteMarks[change.guid] = localHiddenWriteCount
            if let guid = resolved[change.guid]?.guid { localHiddenWriteMarks[guid] = localHiddenWriteCount }
        }
    }

    /// The episode a re-read row belongs to, as plain values: no model is held across the walk's awaits (reading a
    /// model after its deletion traps).
    struct HiddenRereadTarget: Equatable {
        /// The episode's own guid, the key hidden state is kept under.
        let guid: String
        /// Whether a hide of it can be sent: `/episodes/hide` needs its feed and audio addresses.
        let hasPushableAddress: Bool
    }

    /// One row of a re-read page with the episode it resolved to.
    struct HiddenRereadRow {
        let change: HiddenStateChange
        let target: HiddenRereadTarget
    }

    /// Resolves re-read rows to this library's episodes on the ladder the normal delta uses
    /// (`episodesForSideChannelKeys`): exact guid, then exact audio URL, then guid ignoring letter case. It must resolve
    /// no less than the delta does: a newer row it missed would leave an older row for the same episode standing.
    ///
    /// The first two rungs are one batched fetch each. The third is NOT the delta's per-key scan (most rows of an
    /// account are for episodes this library does not hold, and that scan is one unindexed fetch on the main actor for
    /// each): it is a lookup in `caseFolded`, built here once per walk and only when some key missed both fetches. A key
    /// that resolves on no rung is simply absent, and its row is left alone.
    ///
    /// - Parameter caseFolded: the walk's map of lowercased guid to episode, `nil` until first needed. Plain values, so
    ///   the walk may keep it across its yields.
    /// - Returns: `nil` when either fetch throws. That is not "none of these is in the library": the walk must stop
    ///   without recording the page, or rows nobody compared would be passed for good and the profile marked done.
    func hiddenRereadTargets(for rows: [HiddenStateChange],
                             caseFolded: inout [String: HiddenRereadTarget]?) -> [String: HiddenRereadTarget]? {
        let keys = Set(rows.map(\.guid)).filter { !$0.isEmpty }
        guard !keys.isEmpty else { return [:] }
        guard var resolved = subscribedEpisodes(forGuids: keys, tie: .firstSubscribed) else {
            logger.error("Hidden re-read: the episode lookup by guid failed for \(keys.count) key(s)")
            return nil
        }
        let missing = keys.subtracting(resolved.keys)
        if !missing.isEmpty {
            guard let byUrl = subscribedEpisodes(forAudioUrls: missing, tie: .firstSubscribed) else {
                logger.error("Hidden re-read: the episode lookup by audio URL failed for \(missing.count) key(s)")
                return nil
            }
            resolved.merge(byUrl) { current, _ in current }
        }
        var targets = resolved.mapValues { HiddenRereadTarget(guid: $0.guid, hasPushableAddress: Self.hasPushableAddress($0)) }
        let unmatched = keys.subtracting(targets.keys)
        if !unmatched.isEmpty {
            let byLoweredGuid = caseFolded ?? hiddenRereadCaseFoldedTargets()
            caseFolded = byLoweredGuid
            for key in unmatched {
                if let target = byLoweredGuid[key.lowercased()] { targets[key] = target }
            }
        }
        return targets
    }

    /// Every subscribed episode by its lowercased guid, as plain values: the re-read's stand-in for the delta's
    /// case-folded rung (`subscribedEpisode(caseInsensitiveGuid:)`), with that rung's scope and tie (live subscribed
    /// shows only; for a guid two shows share, the first subscribed). `buildEpisodeIndex()` is not reused: its
    /// case-folded map keeps the LAST subscribed show.
    ///
    /// This walks `subscriptions × podcast.episodes` on the main actor, faulting the library once. A walk builds it at
    /// most once per sync, and only when a row missed both exact lookups; a per-row scan would cost far more.
    private func hiddenRereadCaseFoldedTargets() -> [String: HiddenRereadTarget] {
        hiddenRereadCaseFoldBuildCount += 1
        var byLoweredGuid: [String: HiddenRereadTarget] = [:]
        for podcast in subscriptions {
            // Reading a deleted model's persisted properties traps, so liveness comes first.
            guard podcast.modelContext != nil, !podcast.isDeleted else { continue }
            for episode in podcast.episodes {
                guard episode.modelContext != nil, !episode.isDeleted else { continue }
                let key = episode.guid.lowercased()
                guard byLoweredGuid[key] == nil else { continue }
                byLoweredGuid[key] = HiddenRereadTarget(guid: episode.guid, hasPushableAddress: Self.hasPushableAddress(episode))
            }
        }
        return byLoweredGuid
    }

    /// Reduces a re-read page to one row per episode: the LAST one. The server keys a row by `(user, episode_url)`, so
    /// an episode whose audio URL changed can have an older row under the previous URL and a newer one under the
    /// current URL. A page is in `updated_at` order, so the last row is the one that stands; comparing each row with
    /// local state on its own would apply the older row and read the newer one as agreement.
    /// - Returns: the rows to consider, in page order, and how many rows resolved to no episode of this library.
    static func latestHiddenRereadRows(in page: [HiddenStateChange],
                                       targets: [String: HiddenRereadTarget]) -> (rows: [HiddenRereadRow], unresolved: Int) {
        var latest: [HiddenRereadRow?] = []
        var indexByGuid: [String: Int] = [:]
        var unresolved = 0
        for change in page {
            guard let target = targets[change.guid] else {
                unresolved += 1
                continue
            }
            if let earlier = indexByGuid[target.guid] { latest[earlier] = nil }
            indexByGuid[target.guid] = latest.count
            latest.append(HiddenRereadRow(change: change, target: target))
        }
        return (latest.compactMap { $0 }, unresolved)
    }

    /// What a re-read applies from one chunk of rows, and why it left the rest.
    struct HiddenRereadSelection {
        /// The rows this device disagrees with and may take.
        var apply: [HiddenRereadRow] = []
        /// Left alone: a hide or unhide is, or was at the page's request, owed for the episode.
        var owed = 0
        /// Left alone: the episode was hidden or unhidden here after the page was requested.
        var writtenHere = 0
        /// Left alone: the episode has no pushable address, so a hide or unhide of it could never have been sent.
        var neverPushable = 0
    }

    /// Applies one chunk of a re-read page: picks the rows to take (`selectHiddenRereadChanges`) and writes them, with
    /// no `await` between the two, so what is owed is read immediately before the write. Server-origin: nothing is
    /// recorded pending and nothing is pushed. A chunk that changes nothing opens no write probe and saves nothing.
    ///
    /// Deliberately hidden-only: a re-read page's stars, positions and completions are not applied anywhere.
    /// - Returns: what was picked, and whether it was durably saved (`true` when there was nothing to apply).
    func applyHiddenRereadChunk(_ rows: [HiddenRereadRow], localWritesAfter mark: Int,
                                owedAtRequest: OwedHiddenPushes) -> (selection: HiddenRereadSelection, saved: Bool) {
        let selection = selectHiddenRereadChanges(from: rows, localWritesAfter: mark, owedAtRequest: owedAtRequest)
        guard !selection.apply.isEmpty else { return (selection, true) }
        for row in selection.apply {
            if row.change.hidden {
                hiddenStore.guids.insert(row.target.guid)
            } else {
                hiddenStore.guids.remove(row.target.guid)
                // Also the row's raw key, which an older build may have banked the hide under (`setHidden`).
                hiddenStore.guids.remove(row.change.guid)
            }
        }
        return (selection, persistAppliedHiddenChanges(count: selection.apply.count, caller: "applyHiddenRereadChunk"))
    }

    /// Picks, from `rows` of a re-read page, the ones to apply now. Call with no `await` between this and the apply.
    ///
    /// Only a row this device disagrees with is a candidate. It is left alone when:
    /// - a hide or unhide is still owed for its episode (`OwedHiddenPushes.covers`: the episode's guid, or the URL the
    ///   push sent), or was owed when the page was requested (`owedAtRequest`): a push acknowledged while the page was
    ///   on the wire is no longer owed, and the page may predate it;
    /// - the episode was hidden or unhidden here after `mark`, taken before the page was requested;
    /// - the episode has no pushable address, in either direction: a hide or unhide of it could never be sent, so the
    ///   local flag is the only record of what the listener did;
    /// - the server says `false` and `hiddenRereadAppliesServerUnhides` is off.
    func selectHiddenRereadChanges(from rows: [HiddenRereadRow], localWritesAfter mark: Int,
                                   owedAtRequest: OwedHiddenPushes) -> HiddenRereadSelection {
        var selection = HiddenRereadSelection()
        guard !rows.isEmpty else { return selection }
        let owed = owedHiddenPushes()
        let hiddenHere = hiddenEpisodeGuids
        for row in rows {
            let change = row.change, key = row.target.guid
            // A hide is read under the episode's own guid; an unhide also clears a raw key an older build banked.
            let isHiddenHere = change.hidden ? hiddenHere.contains(key) : hiddenHere.contains(key) || hiddenHere.contains(change.guid)
            guard isHiddenHere != change.hidden else { continue }
            if owed.covers(change, resolvedGuid: key) || owedAtRequest.covers(change, resolvedGuid: key) {
                selection.owed += 1
                continue
            }
            if max(localHiddenWriteMarks[key] ?? 0, localHiddenWriteMarks[change.guid] ?? 0) > mark {
                selection.writtenHere += 1
                continue
            }
            guard row.target.hasPushableAddress else {
                selection.neverPushable += 1
                continue
            }
            if !change.hidden, !Self.hiddenRereadAppliesServerUnhides { continue }
            selection.apply.append(row)
        }
        return selection
    }

    /// Whether a hide of `episode` can be sent: `/episodes/hide` needs its feed and audio addresses.
    private static func hasPushableAddress(_ episode: Episode) -> Bool {
        func present(_ url: String?) -> Bool { url?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
        return present(episode.podcastUrl) && present(episode.audioUrl)
    }
    
    // MARK: - Convenience accessors
    
    private var subscriptions: [Podcast] { subscriptionsProvider() }
    private var syncClient: SyncClient? { syncClientProvider() }
    private var activeProfileId: String? { profileIdProvider() }
    private var deviceId: String { deviceIdProvider() }

    /// Profile whose episode-action state (action map, completion outbox) is currently
    /// resident in memory. Resolved from `activeProfileId` on load; updated by
    /// `switchProfile`. Tracked separately from `activeProfileId` so a switch can
    /// persist the OUTGOING profile's files before the active id changes.
    private var loadedProfileId: String?

    /// Profile id used to compute scoped file paths — the resident profile if loaded,
    /// otherwise the live active profile, otherwise "global".
    /// Internal, not private, so tests can see which profile's files the service writes to.
    var effectiveProfileId: String { loadedProfileId ?? (activeProfileId ?? "global") }

    /// Profile-scoped action map file URL for the resident profile.
    private var currentActionMapFileURL: URL { Self.actionMapFileURL(forProfile: effectiveProfileId) }
    
    /// Update the queue items provider after initialization.
    /// Called from YourPodsApp.init() once AudioManager is available.
    func setQueueItemsProvider(_ provider: @escaping () -> [QueueItem]) {
        // Work around the let-binding by using a mutable wrapper.
        // Since this is called once during app bootstrap, the overhead is negligible.
        self._mutableQueueItemsProvider = provider
    }
    private var _mutableQueueItemsProvider: (() -> [QueueItem])?
    
    // MARK: - Sync Episode Actions (Pull from Server)
    
    /// Pull episode actions from the server and merge into the local action map.
    ///
    /// The `since` sent on the wire for a gPodder pull: the cursor, less a lookback. A full
    /// pull (0) stays a full pull, and a non-zero cursor never floors to 0 — that would turn
    /// an incremental pull into a whole-history one.
    nonisolated static func wireSince(since: Int, lookbackSeconds: Int) -> Int {
        guard lookbackSeconds > 0, since > 0 else { return since }
        return max(1, since - lookbackSeconds)
    }

    /// When each profile last pulled with a lookback. In memory: a relaunch may look back
    /// once more, which is harmless.
    private var lastLookbackAt: [String: Date] = [:]

    /// The lookback this pull may use: the requested one, unless this profile used one
    /// within `SyncThresholds.nextcloudLookbackMinIntervalSeconds`.
    private func effectiveLookback(_ requested: Int, profileId: String) -> Int {
        guard requested > 0 else { return 0 }
        if let last = lastLookbackAt[profileId],
           Date().timeIntervalSince(last) < SyncThresholds.nextcloudLookbackMinIntervalSeconds {
            return 0
        }
        return requested
    }

    /// - Parameters:
    ///   - force: When true, pulls all history (since=0). Otherwise uses incremental timestamp.
    ///   - strategy: How to resolve conflicts between local and server positions.
    ///   - lookbackSeconds: gPodder only — how far behind the cursor the WIRE `since`
    ///     reaches (Nextcloud late uploads, see `SyncThresholds.nextcloudLookbackSeconds`). The
    ///     stored cursor is unaffected. Pro's cursor is an opaque token and ignores it.
    /// - Returns: the position disagreements to show. `.ask` returns them for the conflict sheet. `.deviceWins`
    ///   returns the pull's too: Force Push pulls with it on purpose and shows them
    ///   (`deliverConflicts(…, bypassStrategyGate: true)`). `.serverWins` returns none: the server's position is
    ///   simply applied, and a conflict here would make `PlayerManager.syncPlaybackState` skip that catch-up.
    func syncEpisodeActions(force: Bool = true, strategy: SyncStrategy = .serverWins,
                            lookbackSeconds: Int = 0) async throws -> [SyncConflict] {
        guard let client = syncClient else {
            logger.info("No sync client — skipping episode action sync")
            return []
        }
        lastPullOwnEchoKeys = []
        
        // One flush per operation, on every exit path including the cancellation
        // returns below.
        defer { persistConflictCountsIfNeeded() }

        // Push-before-pull: flush any pending outbox entries before pulling.
        let pushedCount = await flushOutboxReturningCount()
        
        // When force=true, pull ALL history (since=0).
        // Otherwise use the last sync timestamp for incremental sync.
        let epProfileId = activeProfileId ?? "global"
        let since = force ? 0 : UserDefaults.standard.integer(forKey: "lastEpisodeActionSync_\(epProfileId)")
        logger.info("Fetching episode actions since \(since) (force=\(force))...")

        // Use the combined method for Pro clients to avoid a duplicate
        // network round-trip — getEpisodeActions and getHiddenStateChanges
        // both hit the same /playback/recent endpoint.
        let actions: [EpisodeAction]
        var serverTimestamp: Int? = nil
        // Set only for a Pro pull, so the own-echo gate below can never reach a gPodder row.
        var ownEchoBaselines: PlaybackBaselineStore? = nil
        if let proClient = client as? YourPodsProClient {
            // Pro uses the server's own RFC3339 token as an OPAQUE cursor.
            // The Unix `since` above is the shared SyncClient
            // contract and stays the gPodder cursor; re-deriving Pro's from
            // `max(action.timestamp)` meant following whichever *client* clock wrote
            // the newest action, so a device running fast would starve itself of
            // changes the moment the server honours our cursor.
            let sinceToken = force ? nil : Self.storedCursorToken(profileId: epProfileId)
            let pulledAt = Date()
            let pulled = try await proClient.getEpisodeActionsWithHiddenChanges(sinceToken: sinceToken)
            lastFetchedPulledAt = pulledAt
            actions = pulled.actions
            lastFetchedHiddenChanges = pulled.hiddenChanges
            lastFetchedCompletedChanges = pulled.completedChanges
            lastFetchedUncompletedChanges = pulled.uncompletedChanges
            lastFetchedFavoriteChanges = pulled.favoriteChanges
            lastFetchedVersions = pulled.versions
            ownEchoBaselines = pulled.actions.isEmpty ? nil : playbackBaselinesProvider?()
            lastFetchedHasMore = pulled.hasMore
            // Held, not stored — see `commitCursorToken`. Advancing the cursor here marks
            // this window consumed before anything has consumed it. A response without a
            // cursor clears the slot: an older one left there would be committed later
            // against this window's data, which it does not describe.
            pendingCursorToken = pulled.serverToken.map {
                CursorToken(token: $0, profileId: epProfileId, generation: cursorGenerations[epProfileId, default: 0])
            }
            logger.info("Received \(actions.count) episode actions + \(pulled.hiddenChanges.count) hidden changes + \(pulled.completedChanges.count) completed changes + \(pulled.uncompletedChanges.count) uncompleted changes + \(pulled.favoriteChanges.count) favorite changes from server (combined call, cursor=\(pulled.serverToken ?? "nil", privacy: .public), hasMore=\(pulled.hasMore, privacy: .public))")
        } else {
            let lookback = force ? 0 : effectiveLookback(lookbackSeconds, profileId: epProfileId)
            let wireSince = Self.wireSince(since: since, lookbackSeconds: lookback)
            if wireSince != since {
                logger.info("Looking back \(since - wireSince)s behind the cursor for late uploads (wire since \(wireSince))")
            }
            let page = try await client.getEpisodeActionsPage(since: wireSince)
            if lookback > 0 { lastLookbackAt[epProfileId] = Date() }
            actions = page.actions
            serverTimestamp = page.serverTimestamp
            lastFetchedHiddenChanges = []
            lastFetchedCompletedChanges = []
            lastFetchedUncompletedChanges = []
            lastFetchedFavoriteChanges = []
            lastFetchedVersions = []
            lastFetchedHasMore = false
            lastFetchedPulledAt = nil
            logger.info("Received \(actions.count) episode actions from server (serverTs=\(serverTimestamp.map(String.init) ?? "nil"))")
        }
        
        var conflicts: [SyncConflict] = []
        // Keyed by episodeUrl verbatim: the pulled action's `episode` and the baseline store's key (the server echoes it byte for byte).
        let pulledRowVersions = Dictionary(lastFetchedVersions.map { ($0.episodeUrl, $0.version) },
                                           uniquingKeysWith: { _, last in last })
        // The index is read only inside the loop below, so a pull that returned nothing (the common
        // one) builds none: faulting `subscriptions × episodes` on the main actor would resolve no key.
        let index = actions.isEmpty
            ? EpisodeIndex(byGuid: [:], byAudioUrl: [:], byGuidCaseInsensitive: [:])
            : buildEpisodeIndex()
        var processed = 0
        
        for action in actions {
            // A `BGAppRefreshTask` expiring mid-pull. Without this the loop ran to
            // completion and then wrote the advanced cursor below — marking a delivery
            // window consumed that the apply step, which *does* check cancellation, never
            // applied. Those actions are never offered again. Returning here leaves the
            // cursor where it was, so the whole window is re-pulled next cycle: the
            // fail-safe direction.
            if Task.isCancelled {
                logger.info("Episode action pull cancelled after \(processed)/\(actions.count) action(s) — cursor stays at \(since), the window will be re-pulled")
                return []
            }
            // This loop is MainActor-isolated and a full-history pull from an
            // append-only server can carry tens of thousands of actions. Without a
            // yield the UI is frozen for all of them.
            if processed > 0, processed % Self.pullYieldInterval == 0 { await Task.yield() }
            processed += 1

            let key = canonicalActionKey(for: action, index: index)
            let existing = actionMap[key]

            // A later `download`/`delete` row must never displace the play-state row: it
            // carries no position, so the finish it would replace simply disappears from the
            // action history — and with it the evidence the Up Next prune reads. A key with
            // no play-state row still records the row (Episode Activity lists it).
            if let existing, existing.isPlayStateAction, !action.isPlayStateAction {
                logger.debug("Kept play-state row for \(key); not displaced by action:\"\(action.action)\" @\(action.timestamp)")
                continue
            }

            if let existing, let existingPos = existing.position, let newPos = action.position {
                // Echo guard: identical position is never a conflict.
                // This catches push-before-pull echoes where the server returns
                // our own just-pushed action in the same sync cycle.
                if existingPos == newPos {
                    if action.timestamp >= existing.timestamp {
                        actionMap[key] = action.preservingDevice(from: existing)
                    }
                    continue
                }
                
                // Only overwrite actionMap when the server action is newer
                if action.timestamp >= existing.timestamp {
                    actionMap[key] = action
                } else {
                    // Server action is older than our actionMap entry — this is stale
                    // history from a full pull (since=0), not a new cross-device change.
                    // Skip conflict detection to prevent the "swapped labels" bug where
                    // a re-sync shows Device=server-pos and Server=old-device-pos.
                    continue
                }
                
                // Skip conflict when local position is 0 — episode hasn't been
                // touched on this device, so server position is authoritative.
                // This prevents conflict spam on first sync.
                guard existingPos > 0 else { continue }
                
                // Use the Episode model's listenedSeconds as the true device position.
                // The actionMap's existingPos may contain a server-originated value from
                // a previous sync cycle, which would cause the "Device" label in the
                // conflict wizard to show a server position instead of the actual device position.
                // One indexed resolution replaces four separate library scans. Each of
                // `lookupDevicePosition`, `lookupEpisodeMetadata`, `isEpisodePlayed` and
                // `lookupSkipOutroSeconds` re-implemented the same ladder as a
                // `subscriptions × podcast.episodes` walk, and this loop called all four
                // per conflicting action, on the MainActor. `resolveEpisode` keeps the
                // ladder and its order; only the cost changes.
                let resolved = resolveEpisode(guid: key, audioUrlFallback: action.episode, in: index)
                let devicePos = resolved?.episode.listenedSeconds ?? existingPos
                
                if abs(devicePos - newPos) > SyncThresholds.pullConflictGapSeconds {
                    // Same-device check: if both the existing actionMap entry and
                    // the incoming server action are from THIS device, the gap is
                    // a stale-disk persistence artifact (background RunLoop throttling),
                    // not a real cross-device conflict. Silently keep the newest.
                    if existing.device != nil && existing.device == deviceId,
                       action.device != nil && action.device == deviceId {
                        // Already handled by the timestamp check above — just skip conflict.
                        // Never silently: this is the branch that decides a disagreement is
                        // not one, and an install identity shared by two devices (a restored
                        // backup) would look exactly like this from the inside.
                        logger.info("Suppressed pull conflict for \(key) — both sides stamped \(self.deviceId, privacy: .public) (this install): device \(devicePos)s vs server \(newPos)s")
                        continue
                    }

                    // A pulled Pro row carries no device, so the check above never sees this device's own echo.
                    // Its version (or, with none, its event second) says whether this device already holds it.
                    // The row stays seated; only the prompt goes.
                    if let baselines = ownEchoBaselines,
                       Self.isOwnPlaybackEcho(rowVersion: pulledRowVersions[action.episode], rowEventSecond: action.timestamp,
                                              baseline: baselines.baseline(for: action.episode),
                                              lastLanded: baselines.lastLandedWrite(for: action.episode)) {
                        logger.info("Suppressed pull conflict for \(key) — this device's own state or older: device \(devicePos)s vs server \(newPos)s")
                        lastPullOwnEchoKeys.insert(key)
                        continue
                    }
                    
                    // Look up episode/podcast metadata for the conflict UI.
                    // When the key is a GUID, also try the audio URL as fallback.
                    let (epTitle, podTitle, podUrl, artUrl, audioUrl, totalDur): (String?, String?, String?, String?, String?, Int?) = {
                        guard let resolved else {
                            // Not subscribed — it may still be a queue-only episode.
                            return queueItemMetadata(guid: key, audioUrlFallback: action.episode)
                        }
                        return (resolved.episode.title, resolved.podcast.title, resolved.podcast.url,
                                resolved.episode.imageUrl ?? resolved.podcast.logoUrl,
                                resolved.episode.audioUrl, resolved.episode.durationSeconds)
                    }()
                    
                    // Skip conflict for episodes already marked as played
                    let isAlreadyPlayed = resolved?.episode.isPlayed ?? false
                    
                    // Skip conflict for episodes that are effectively complete
                    // (either position is ≥ the smart completion threshold)
                    let isEffectivelyComplete: Bool = {
                        guard let total = totalDur, total > 60 else { return false }
                        let skipOutro = resolved?.podcast.effectiveSettings.skipOutroSeconds ?? 0
                        let threshold = Self.effectiveCompletionThreshold(
                            totalDuration: total,
                            skipOutroSeconds: skipOutro,
                            completionRemainingSeconds: completionRemainingSeconds
                        )
                        return existingPos >= threshold || newPos >= threshold
                    }()
                    
                    // Skip conflicts for episodes with no resolvable metadata.
                    // These are orphaned actionMap entries (e.g., from podcasts the user
                    // unsubscribed from) that can't be displayed meaningfully to the user.
                    // Single episodes from search are covered by the queue items fallback.
                    let isResolvable = epTitle != nil
                    
                    // Server Wins shows no conflict and counts none: the apply below takes the server's position.
                    if strategy != .serverWins && !isAlreadyPlayed && !isEffectivelyComplete && isResolvable {
                        let count = incrementConflictCount(for: key)
                        conflicts.append(SyncConflict(
                            episodeGuid: key,
                            episodeTitle: epTitle,
                            podcastTitle: podTitle,
                            podcastUrl: podUrl,
                            artworkUrl: artUrl,
                            audioUrl: audioUrl,
                            localPosition: devicePos,
                            serverPosition: newPos,
                            serverTimestamp: action.timestamp,
                            totalDuration: totalDur,
                            occurrenceCount: count
                        ))
                    } else if !isResolvable {
                        logger.debug("Skipping conflict for unresolvable episode: \(key)")
                    }
                }
            } else {
                // Reached when there is no existing entry, OR when either side carries
                // no position. A "new" row is the common case of the latter: Nextcloud
                // omits `position` on it entirely, and `EpisodeAction.from` decodes that
                // to nil.
                //
                // The same staleness rule as the branch above has to hold here. Without
                // it a server row overwrote whatever was in the map *regardless of its
                // timestamp*, so a "new" the server had been holding for months could
                // displace a play recorded here minutes ago — and, now that "new" is
                // applied, roll the episode back to unplayed on the next apply.
                //
                // Staleness is judged only against a row of the same kind or a play-state
                // one: a `download`/`delete` on record never makes a play-state row look
                // stale — it would bury the finish exactly as the guard above prevents, and
                // this is also what repairs a map an older build let a delete overwrite.
                if let existing, action.timestamp < existing.timestamp,
                   existing.isPlayStateAction || !action.isPlayStateAction {
                    logger.debug("Skipped stale server action for \(key): action:\"\(action.action)\" @\(action.timestamp) is older than the stored action:\"\(existing.action)\" @\(existing.timestamp)")
                    continue
                }
                actionMap[key] = action
            }
        }
        
        // Since advancement: prefer server timestamp, fall back to newest action, else keep unchanged.
        let newSinceValue: Int
        if let serverTs = serverTimestamp {
            newSinceValue = serverTs
        } else if let newest = actions.map(\.timestamp).max() {
            newSinceValue = max(since, newest)
        } else {
            newSinceValue = since
        }
        if newSinceValue < since {
            logger.info("Since rewound (\(since) → \(newSinceValue)) — one-time overlap re-pull expected")
        }
        UserDefaults.standard.set(newSinceValue, forKey: "lastEpisodeActionSync_\(epProfileId)")
        // Only when the map changed since its last write (this pull, or a throttled write before it).
        if actionMapPersistOwed { persistActionMap() }
        
        // Apply synced positions to Episode objects using the cooperative async variant.
        // The async path checks Task.isCancelled and calls Task.yield() between per-podcast
        // saves, preventing watchdog kills during background refresh and allowing graceful
        // exit when BGAppRefreshTask expires.
        let applyConflicts = await applyEpisodeActionsAsync(strategy: strategy)
        
        // Merge conflicts — deduplicate by episodeGuid, prefer applyConflicts (has richer metadata)
        let applyGuids = Set(applyConflicts.map(\.episodeGuid))
        let uniqueActionMapConflicts = conflicts.filter { !applyGuids.contains($0.episodeGuid) }
        let allConflicts = uniqueActionMapConflicts + applyConflicts
        
        let totalStored = self.actionMap.count
        logger.info("Episode action sync complete: \(actions.count) received, \(totalStored) total stored, \(allConflicts.count) conflicts")
        
        // Record sync summary for observability
        var summary = SyncCycleSummary()
        summary.pushedCount = pushedCount
        summary.pulledCount = actions.count
        summary.appliedCount = totalStored
        summary.conflictCount = allConflicts.count
        summary.sinceOld = since
        summary.sinceNew = newSinceValue
        summary.profileId = epProfileId
        lastSyncSummary = summary
        
        return allConflicts
    }

    /// A pulled /playback/recent row is this device's own state, or older, when its
    /// version is at or below the version this device last agreed on. A row with no version falls back to its event time
    /// matching the newest stamp this device landed this launch, at whole seconds (the pulled action's timestamp is floored).
    /// A version with no baseline is not this device's: the stamp is not consulted.
    static func isOwnPlaybackEcho(rowVersion: Int64?, rowEventSecond: Int, baseline: PlaybackBaseline?, lastLanded: Date?) -> Bool {
        if let rowVersion {
            guard let baseline else { return false }
            return rowVersion <= baseline.syncedVersion
        }
        guard rowEventSecond > 0, let lastLanded else { return false }
        return Int(lastLanded.timeIntervalSince1970) == rowEventSecond
    }
    
    // MARK: - Apply Episode Actions (Update Models)
    
    /// Apply the action map to Episode model objects to update listen progress.
    @discardableResult
    func applyEpisodeActions(strategy: SyncStrategy = .serverWins) -> [SyncConflict] {
        let (conflicts, _) = applyEpisodeActionsWithStats(strategy: strategy)
        return conflicts
    }
    
    /// Async variant that yields cooperatively and respects cancellation.
    func applyEpisodeActionsAsync(strategy: SyncStrategy = .serverWins) async -> [SyncConflict] {
        let (conflicts, _) = await applyEpisodeActionsCore(strategy: strategy, cooperative: true)
        return conflicts
    }
    
    /// Async variant of applyEpisodeActionsWithStats.
    func applyEpisodeActionsWithStatsAsync(strategy: SyncStrategy = .serverWins) async -> ([SyncConflict], Int) {
        return await applyEpisodeActionsCore(strategy: strategy, cooperative: true)
    }
    
    /// Cross-podcast batch save threshold.
    /// Saves are batched across podcasts to reduce WAL checkpoint overhead.
    /// With 5000 episodes, this yields ~10 saves instead of ~100 per-podcast saves.
    private static let crossPodcastSaveBatchSize = 500

    /// How many pulled actions to process between cooperative yields.
    private static let pullYieldInterval = 256
    
    /// Synchronous variant with save count stats.
    func applyEpisodeActionsWithStats(strategy: SyncStrategy = .serverWins) -> ([SyncConflict], Int) {
        defer { persistConflictCountsIfNeeded() }
        // Pre-validate store health before attempting any saves.
        // modelContext.save() can trigger a WAL checkpoint that crashes with
        // guarded_pwrite_np / pread if pages are corrupt. The sqlite3 C API
        // probe returns an error code instead of crashing with a signal.
        if !storeHealthCheck() {
            logger.warning("Store health check failed — skipping episode action apply to prevent WAL crash")
            return ([], 0)
        }
        
        var updatedCount = 0
        var saveCount = 0
        var unresolvedConflicts: [SyncConflict] = []
        var dirtyAcrossPodcasts = 0
        // Read once per apply: the profile's type is a decode of the saved profiles, not worth paying per podcast.
        let serverOwnsCompletion = completionIsServerAuthoritative
        
        for podcast in subscriptions {
            let (podcastConflicts, podcastUpdated) = applyActionsForPodcast(
                podcast, strategy: strategy, cooperative: false,
                completionIsServerAuthoritative: serverOwnsCompletion
            )
            unresolvedConflicts.append(contentsOf: podcastConflicts)
            updatedCount += podcastUpdated
            dirtyAcrossPodcasts += podcastUpdated
            
            // Batch save across podcasts
            if dirtyAcrossPodcasts >= Self.crossPodcastSaveBatchSize {
                // Re-validate store health before each batch save.
                // The store may have become unhealthy since the initial check
                // (e.g., iOS revoking file access during background task expiration).
                guard storeHealthCheck() else {
                    logger.warning("Store health check failed mid-loop — aborting saves (\(updatedCount) episodes mutated, \(saveCount) saves completed)")
                    return (unresolvedConflicts, saveCount)
                }
                if modelContext.safeSave() {
                    saveCount += 1
                } else {
                    logger.error("Batch save failed at \(updatedCount) episodes")
                }
                dirtyAcrossPodcasts = 0
            }
        }
        
        // Final save for remaining dirty episodes
        if dirtyAcrossPodcasts > 0 {
            guard storeHealthCheck() else {
                logger.warning("Store health check failed before final save — skipping (\(updatedCount) episodes mutated, \(saveCount) saves completed)")
                return (unresolvedConflicts, saveCount)
            }
            if modelContext.safeSave() {
                saveCount += 1
            } else {
                logger.error("Final save failed at \(updatedCount) episodes")
            }
        }
        
        logger.info("Applied listen status (sync) to \(updatedCount) episodes (strategy: \(strategy.rawValue), \(unresolvedConflicts.count) unresolved, \(saveCount) saves)")
        return (unresolvedConflicts, saveCount)
    }
    
    /// How many off-main applies have started — see `SyncStore.applyEpisodeActions(generation:)`.
    private var applyGeneration = 0

    /// Unified async core with cooperative yielding support.
    func applyEpisodeActionsCore(strategy: SyncStrategy, cooperative: Bool) async -> ([SyncConflict], Int) {
        defer { persistConflictCountsIfNeeded() }
        // ── SyncStore delegation (background actor) ──
        // When cooperative mode is on AND a SyncStore is wired, delegate the
        // heavy write loop to the background actor. The main-context mutations
        // are replaced by a single reconcile after the actor saves.
        if cooperative, let store = syncStore {
            // Numbered here, on the main actor, at the moment the map is read — so the
            // store can tell an older snapshot from a newer one when two applies overlap.
            applyGeneration += 1
            let outcome = await store.applyEpisodeActions(
                actionMap: actionMap,
                strategy: strategy,
                deviceId: deviceId,
                completionIsServerAuthoritative: completionIsServerAuthoritative,
                completionRemainingSeconds: completionRemainingSeconds,
                generation: applyGeneration,
                currentlyPlayingGuidProvider: currentlyPlayingGuidProvider
            )
            // Reload the main context only when the store apply saved something. An apply that saved nothing left the
            // store as the main context already holds it, and the reload drops every relationship cache.
            if outcome.saveCount > 0 { onMainContextRefreshNeeded?() }
            // Apply the skipped now-playing-episode actions on main. SyncStore excludes
            // them (re-evaluated per podcast) to avoid racing with the progress timer; we
            // can safely apply them here since MainActor owns playback state. A mid-loop
            // switch can leave more than one excluded episode, so iterate.
            for skippedAction in outcome.skippedActionsForPlayingEpisodes {
                guard let guid = skippedAction.guid,
                      let position = skippedAction.position, position > 0 else {
                    // A "new" carries no position, so it is dropped here by design — the
                    // episode is playing right now and must not be reset. Never silently:
                    // an unlogged drop looks exactly like the defect this fix removes.
                    // It re-applies on a later cycle if it is still the newest action.
                    if skippedAction.isMarkUnplayed {
                        logger.info("Dropped action:\"new\" for the currently-playing episode — will re-apply on a later cycle if still newest")
                    }
                    continue
                }
                applySkippedActionOnMain(guid: guid, action: skippedAction, strategy: strategy)
            }
            // Re-apply occurrence counts (tracked on MainActor, not in SyncStore)
            let countedConflicts = outcome.conflicts.map { conflict in
                SyncConflict(
                    episodeGuid: conflict.episodeGuid,
                    episodeTitle: conflict.episodeTitle,
                    podcastTitle: conflict.podcastTitle,
                    podcastUrl: conflict.podcastUrl,
                    artworkUrl: conflict.artworkUrl,
                    audioUrl: conflict.audioUrl,
                    localPosition: conflict.localPosition,
                    serverPosition: conflict.serverPosition,
                    serverTimestamp: conflict.serverTimestamp,
                    totalDuration: conflict.totalDuration,
                    occurrenceCount: incrementConflictCount(for: conflict.episodeGuid)
                )
            }
            return (countedConflicts, outcome.saveCount)
        }
        
        // Cancellation gate BEFORE the write probe: a cancelled task (BGTask
        // expiration, app backgrounding) must not open new SQLite write
        // transactions on its way out — the probe itself is 3 write
        // transactions, each a suspension-kill window (0xDEAD10CC).
        if cooperative && Task.isCancelled {
            logger.info("applyEpisodeActionsCore cancelled before start — skipping probe and apply")
            return ([], 0)
        }

        // Pre-validate store health before attempting any saves.
        // modelContext.save() can trigger a WAL checkpoint that crashes with
        // guarded_pwrite_np / pread if pages are corrupt. The sqlite3 C API
        // probe returns an error code instead of crashing with a signal.
        if !storeHealthCheck() {
            logger.warning("Store health check failed — skipping episode action apply to prevent WAL crash")
            return ([], 0)
        }
        
        var updatedCount = 0
        var saveCount = 0
        var unresolvedConflicts: [SyncConflict] = []
        var dirtyAcrossPodcasts = 0
        // Read once per apply: the profile's type is a decode of the saved profiles, not worth paying per podcast.
        let serverOwnsCompletion = completionIsServerAuthoritative
        
        for podcast in subscriptions {
            if cooperative && Task.isCancelled {
                logger.info("applyEpisodeActionsCore cancelled after \(updatedCount) episodes (\(saveCount) saves)")
                return (unresolvedConflicts, saveCount)
            }
            
            let (podcastConflicts, podcastUpdated) = applyActionsForPodcast(
                podcast, strategy: strategy, cooperative: cooperative,
                completionIsServerAuthoritative: serverOwnsCompletion
            )
            unresolvedConflicts.append(contentsOf: podcastConflicts)
            updatedCount += podcastUpdated
            dirtyAcrossPodcasts += podcastUpdated
            
            // Cross-podcast batch save
            if dirtyAcrossPodcasts >= Self.crossPodcastSaveBatchSize {
                if cooperative && Task.isCancelled {
                    logger.info("Skipping save — task cancelled (\(updatedCount) episodes mutated, \(saveCount) saves completed)")
                    return (unresolvedConflicts, saveCount)
                }
                // Re-validate store health before each batch save.
                // The store may have become unhealthy since the initial check
                // (e.g., iOS revoking file access during background task expiration).
                guard storeHealthCheck() else {
                    logger.warning("Store health check failed mid-loop — aborting saves (\(updatedCount) episodes mutated, \(saveCount) saves completed)")
                    return (unresolvedConflicts, saveCount)
                }
                if modelContext.safeSave() {
                    saveCount += 1
                } else {
                    logger.error("Batch save failed at \(updatedCount) episodes")
                }
                dirtyAcrossPodcasts = 0
            }
            
            if cooperative {
                await Task.yield()
            }
        }
        
        // Final save for remaining dirty episodes
        if dirtyAcrossPodcasts > 0 {
            if !(cooperative && Task.isCancelled) {
                guard storeHealthCheck() else {
                    logger.warning("Store health check failed before final save — skipping (\(updatedCount) episodes mutated, \(saveCount) saves completed)")
                    return (unresolvedConflicts, saveCount)
                }
                if modelContext.safeSave() {
                    saveCount += 1
                } else {
                    logger.error("Final save failed at \(updatedCount) episodes")
                }
            }
        }
        
        let modeLabel = cooperative ? "async/cooperative" : "sync"
        logger.info("Applied listen status (\(modeLabel)) to \(updatedCount) episodes (strategy: \(strategy.rawValue), \(unresolvedConflicts.count) unresolved, \(saveCount) saves)")
        return (unresolvedConflicts, saveCount)
    }
    
    /// Shared per-podcast episode action processing.
    ///
    /// Processes all episodes for a single podcast: looks up actions in the action map,
    /// applies the strategy (serverWins/deviceWins/ask), marks played at 95%, and saves
    /// in batched autoreleasepools.
    ///
    /// **Crash fix:** `modelContext.save()` is now called OUTSIDE the
    /// autoreleasepool. Previously, `save()` was inside the pool, which drained
    /// temporary NSString bridge objects before Core Data finished column comparison
    /// in `-[NSSQLRow newColumnMaskFrom:columnInclusionOptions:]`, causing a
    /// `__CFStringEqual` signal crash. Moving save outside ensures all bridged
    /// strings remain alive until after the save completes.
    /// Shared per-podcast episode action processing.
    ///
    /// Processes all episodes for a single podcast: looks up actions in the action map,
    /// applies the strategy (serverWins/deviceWins/ask), marks played at 95%.
    ///
    /// **Performance fix:** Saves are now handled by the caller
    /// (`applyEpisodeActionsCore` / `applyEpisodeActionsWithStats`) using cross-podcast
    /// batch saves. This reduces save count from O(podcasts) to O(total_episodes/500).
    ///
    /// **Crash fix:** Episode mutations happen inside autoreleasepools
    /// but saves happen outside — prevents `__CFStringEqual` signal crash from
    /// bridged NSString temporaries being drained before Core Data's column diff.
    private func applyActionsForPodcast(
        _ podcast: Podcast,
        strategy: SyncStrategy,
        cooperative: Bool = false,
        completionIsServerAuthoritative: Bool
    ) -> (conflicts: [SyncConflict], updated: Int) {
        var updatedCount = 0
        var unresolvedConflicts: [SyncConflict] = []

        // A background step earlier in this same sync cycle can delete this podcast
        // out from under us — `SyncStore.deletePodcasts(urls:)` cascade-deletes the
        // Podcast and its Episodes on the subs-delta step while the main context is
        // still holding them. Reading any @Persisted property on a deleted model
        // traps in `_FullFutureBackingData.getValue` (an uncatchable
        // `_assertionFailure`, not a Swift error) — see `Podcast.effectiveSettings`,
        // which guards the identical hazard.
        guard podcast.modelContext != nil, !podcast.isDeleted else {
            logger.debug("Skipped deleted podcast during episode-action apply")
            return ([], 0)
        }

        let conflictThreshold = SyncThresholds.applyConflictGapSeconds
        let batchSize = 50
        let episodes = podcast.episodes

        // Only read for the `"new"` branch below — SyncStore's twin excludes the
        // playing episode from the whole loop; this path never has, and widening it
        // here would change position-apply behaviour that is not part of this fix.
        let currentlyPlayingGuid = currentlyPlayingGuidProvider?()

        for batchStart in stride(from: 0, to: episodes.count, by: batchSize) {
            let batchEnd = min(batchStart + batchSize, episodes.count)

            // Mutate episode properties inside the autoreleasepool to contain
            // temporary Obj-C objects from SwiftData property access.
            autoreleasepool {
                for i in batchStart..<batchEnd {
                    let episode = episodes[i]

                    // Same hazard per-episode: the cascade can invalidate an
                    // individual Episode even when its Podcast survives.
                    guard episode.modelContext != nil, !episode.isDeleted else {
                        logger.debug("Skipped deleted episode during episode-action apply")
                        continue
                    }

                    let action = actionMap[episode.guid] ?? (episode.audioUrl.flatMap { actionMap[$0] })
                    guard let action else { continue }

                    // ── action:"new" — an explicit un-complete from another client ──
                    //
                    // gPodder's "new" means the episode goes back to unplayed: clear the
                    // played flag AND reset the position, which is what `markUnplayedIfNeeded`
                    // does and what a local mark-unplayed does.
                    //
                    // Per strategy, deliberately:
                    //
                    //  • `.serverWins` — applied. Nothing to weigh.
                    //  • `.ask`        — applied, WITHOUT prompting. `.ask` means "when the
                    //    two sides disagree about a position, ask me", and a "new" makes no
                    //    competing position claim — it carries none at all from Nextcloud.
                    //    The conflict sheet's only affordance is Use Device / Use Server over
                    //    two positions, so prompting would mean inventing a "server says 0"
                    //    choice that misdescribes what arrived. This also matches the Pro
                    //    path, where `applyUncompletedChanges` applies a server un-complete
                    //    without prompting regardless of strategy — an `.ask` user on Cloud
                    //    already gets exactly this behaviour.
                    //  • `.deviceWins` — REFUSED. The user has declared this device
                    //    authoritative, and this is the one branch that would discard local
                    //    played state and position on a remote instruction. It is also the
                    //    only lever a user has against the ordering limit below, so it must
                    //    stay a real one.
                    //
                    // Ordering safety otherwise lives in the pull merge (`syncEpisodeActions`),
                    // the rule this codebase already uses: an action is only seated in the map
                    // when its timestamp is at least that of the entry it replaces. Its limit
                    // is that gPodder timestamps are *client* event times — a marking device
                    // whose clock runs ahead can outrank a genuinely later local play, and
                    // with no existing map entry (first sync, or after a Force Pull clears it)
                    // there is nothing to outrank. Hence `.deviceWins` above.
                    if action.isMarkUnplayed {
                        // Never yank the position out from under a live listen. The
                        // progress timer owns that episode on MainActor; the map entry
                        // stays put and applies on a later cycle if it is still newest.
                        if let currentlyPlayingGuid, currentlyPlayingGuid == episode.guid {
                            logger.info("Deferred action:\"new\" for currently-playing episode \(episode.guid) — a live listen is never reset")
                            continue
                        }
                        guard strategy != .deviceWins else {
                            // Log only when something was actually refused, so a library-wide
                            // apply doesn't emit a line per untouched episode.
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
                            // When localPosition > 0, device position is always kept
                            
                        case .ask:
                            if episode.isPlayed {
                                episode.setListenedSecondsIfChanged(max(localPosition, serverPosition))
                            } else {
                                let total = episode.durationSeconds ?? 0
                                let skipOutro = podcast.effectiveSettings.skipOutroSeconds ?? 0
                                let completionThreshold = Self.effectiveCompletionThreshold(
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
                                    // Same-device check: if the actionMap entry was written by
                                    // THIS device, the gap is a stale SwiftData disk save from
                                    // iOS background RunLoop throttling, not a real cross-device
                                    // conflict. Silently adopt max(local, server).
                                    if action.device != nil && action.device == deviceId {
                                        // Never silently — see the twin in `syncEpisodeActions`.
                                        // This is the branch users actually hit, and the only
                                        // trace that a question was not asked.
                                        logger.info("Suppressed apply conflict for \(episode.guid) — action stamped \(self.deviceId, privacy: .public) (this install): adopting max(local \(localPosition)s, server \(serverPosition)s)")
                                        episode.setListenedSecondsIfChanged(max(localPosition, serverPosition))
                                    } else {
                                        let count = incrementConflictCount(for: episode.guid)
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
                                            occurrenceCount: count
                                        ))
                                    }
                                } else {
                                    episode.setListenedSecondsIfChanged(max(localPosition, serverPosition))
                                }
                            }
                        }
                    }
                    
                    // Mark as played if position is at or past the completion threshold,
                    // judged against the LARGER of the server total and the local feed
                    // duration so a short/stale server total can't false-complete a
                    // mid-episode position (see positionImpliesCompletion, which also
                    // falls back to episode.durationSeconds when the action carries no
                    // `total` — optional in the gPodder spec — and carries the
                    // credibility floor this branch used to inline).
                    //
                    // Skipped entirely when the server owns the flag — see
                    // `completionIsServerAuthoritative`.
                    let skipOutro = podcast.effectiveSettings.skipOutroSeconds ?? 0
                    if !completionIsServerAuthoritative,
                       Self.positionImpliesCompletion(
                           position: action.position,
                           actionTotal: action.total,
                           episodeDuration: episode.durationSeconds,
                           skipOutroSeconds: skipOutro,
                           completionRemainingSeconds: completionRemainingSeconds
                       ) {
                        episode.markPlayedIfNeeded()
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
                    //
                    // The twin of this lives in `SyncStore.applyActionsForPodcast`; a fix
                    // to one alone leaves the copy that the other profile actually runs.
                    if episode.listenedSeconds != positionBefore || episode.isPlayed != wasPlayed {
                        updatedCount += 1
                    }
                }
            }
        }
        
        return (unresolvedConflicts, updatedCount)
    }
    // MARK: - Skipped Action Application (Main Context)

    /// Apply a single episode action that was skipped by SyncStore because
    /// the episode was currently playing.
    ///
    /// Called on MainActor after SyncStore completes. Since the main actor owns
    /// the playback state, it can safely update the episode's listened position
    /// without racing with the progress timer.
    ///
    /// For `serverWins` and `deviceWins` (from 0), the server position is applied.
    /// For `ask`, only applies if the position doesn't create a conflict.
    private func applySkippedActionOnMain(guid: String, action: EpisodeAction, strategy: SyncStrategy) {
        guard let position = action.position, position > 0 else { return }

        // One capped exact-GUID fetch scoped through `subscriptions`, never a walk of `subscriptions × podcast.episodes`:
        // this runs after every SyncStore apply while audio plays, right after the main-context refresh dropped every
        // relationship cache (`MainActorLibraryTraversalGuardTests`). A GUID two subscribed shows share resolves to the
        // first subscribed, as the walk did.
        guard let episode = subscribedEpisode(guid: guid, tie: .firstSubscribed), let podcast = episode.podcast else { return }

        let localPosition = episode.listenedSeconds

        switch strategy {
        case .serverWins:
            episode.setListenedSecondsIfChanged(position)
        case .deviceWins:
            if localPosition == 0 {
                episode.setListenedSecondsIfChanged(position)
            }
        case .ask:
            // For the playing episode, adopt max to avoid overwriting
            // the user's current position mid-listen
            episode.setListenedSecondsIfChanged(max(localPosition, position))
        }

        // Mark played at completion threshold — judged against the LARGER of the
        // server total and the local feed duration (see positionImpliesCompletion),
        // and with the same profile-type exclusion as the main loop.
        let skipOutro = podcast.effectiveSettings.skipOutroSeconds ?? 0
        if !completionIsServerAuthoritative,
           Self.positionImpliesCompletion(
               position: position,
               actionTotal: action.total,
               episodeDuration: episode.durationSeconds,
               skipOutroSeconds: skipOutro,
               completionRemainingSeconds: completionRemainingSeconds
           ) {
            episode.markPlayedIfNeeded()
        }

        logger.info("Applied skipped playing-episode action for \(guid): position=\(position)")
    }

    // MARK: - Send / Get Actions
    
    /// Push a single episode action to the server and update local map.
    /// Uses the outbox for reliability — enqueues, then flushes.
    func sendEpisodeAction(_ action: EpisodeAction) async {
        enqueueOutboxAction(action)
        await flushOutbox()
    }
    
    /// Persist action map with 60s throttle — for hot-path calls during playback.
    /// Reduces UserDefaults write pressure from ~2,640 writes/22h to ~44 writes/22h.
    private func throttledPersistActionMap() {
        let now = Date()
        guard now.timeIntervalSince(lastActionMapPersistTime) >= Self.actionMapPersistInterval else { return }
        lastActionMapPersistTime = now
        persistActionMap()
    }
    
    /// Force-persist action map, bypassing the 60s throttle.
    /// Call on sync completion, conflict resolution, and app backgrounding.
    func forcePersistActionMap() {
        lastActionMapPersistTime = Date()
        persistActionMap()
    }
    
    /// Look up the latest action for an episode by GUID.
    func getLatestAction(for guid: String) -> EpisodeAction? {
        actionMap[guid]
    }

    // MARK: - Up Next Evidence (gPodder)

    /// Whether this profile infers completion from its action history: gPodder, Nextcloud
    /// and gpodder.net. False for Pro, where the server owns completion,
    /// and for Vault, where no client means no other device writes history.
    var infersCompletionFromActionHistory: Bool {
        syncClient != nil && !completionIsServerAuthoritative
    }

    /// The newest play-state action on record for an episode, looked up under both keys
    /// `canonicalActionKey` can file it under (GUID, then audio URL). `nil` when neither
    /// holds a `play`/`new` row. In-memory only — no fetch.
    func newestPlayStateAction(guid: String, audioUrl: String?) -> EpisodeAction? {
        [actionMap[guid], audioUrl.flatMap { actionMap[$0] }]
            .compactMap { $0 }
            .filter(\.isPlayStateAction)
            .max { $0.timestamp < $1.timestamp }
    }

    /// Whether the newest play-state action says the episode was finished — the evidence a
    /// gPodder Up Next prune needs on top of the played flag. A later listen, a `new`, or the
    /// relisten marker a re-add records (`play` at 0) all answer false, which is what keeps
    /// a deliberate relisten queued. Decided by the one canonical completion rule.
    func newestActionImpliesCompletion(guid: String, audioUrl: String?,
                                       episodeDuration: Int?, skipOutroSeconds: Int) -> Bool {
        guard let action = newestPlayStateAction(guid: guid, audioUrl: audioUrl),
              !action.isMarkUnplayed else { return false }
        return Self.positionImpliesCompletion(position: action.position,
                                              actionTotal: action.total,
                                              episodeDuration: episodeDuration,
                                              skipOutroSeconds: skipOutroSeconds,
                                              completionRemainingSeconds: completionRemainingSeconds)
    }

    /// gPodder, Nextcloud and gpodder.net: whether ANOTHER app finished the episode loaded in
    /// the player, judged on the action record.
    ///
    /// Not the played flag: the apply never marks the loaded episode played through SyncStore
    /// (it is excluded from the walk), and the main-actor fallback drops a finish with no guid
    /// — every gpodder.net row. For exactly this episode the flag lags the record.
    ///
    /// True only when the episode resolves (bounded — never a library walk), the newest
    /// play-state row is a `play` from another device (a device-less row counts: Nextcloud
    /// strips it), and the canonical completion rule holds against the LONGEST known
    /// duration, so this is never looser than the verdict SyncStore would reach. This
    /// install's own later pause row — a paused relisten — answers false.
    func finishedElsewhereForPlayback(guid: String, audioUrl: String?, knownDurations: [Int?]) -> Bool {
        guard infersCompletionFromActionHistory,
              let action = newestPlayStateAction(guid: guid, audioUrl: audioUrl),
              !action.isMarkUnplayed,
              action.device != InstallIdentity.installId,
              let resolved = resolveEpisode(guid: guid, audioUrlFallback: audioUrl) else { return false }
        let longest = (knownDurations + [resolved.episode.durationSeconds]).compactMap { $0 }.filter { $0 > 0 }.max()
        return Self.positionImpliesCompletion(
            position: action.position,
            actionTotal: action.total,
            episodeDuration: longest,
            skipOutroSeconds: resolved.podcast.effectiveSettings.skipOutroSeconds ?? 0,
            completionRemainingSeconds: completionRemainingSeconds)
    }

    /// Gives episodes the feed refresh just inserted the position the pulled action history
    /// holds for them. The foreground syncs pull before the refresh, so their apply ran
    /// before these rows existed: an episode another device or app had started showed 0
    /// until a later apply. Only unplayed episodes still at 0 — there is no local position
    /// to weigh, and every conflict strategy adopts the server's into a zero. Completion is
    /// not decided here (`markNewEpisodesFinishedElsewhere` on gPodder; Step 5e on Pro).
    /// - Returns: how many episodes took a position.
    @discardableResult
    func applyPositionsToNewEpisodes(_ episodes: [Episode]) -> Int {
        var positioned = 0
        for episode in episodes where episode.modelContext != nil && !episode.isDeleted
            && !episode.isPlayed && episode.listenedSeconds == 0 {
            guard let action = newestPlayStateAction(guid: episode.guid, audioUrl: episode.audioUrl),
                  !action.isMarkUnplayed, let position = action.position, position > 0 else { continue }
            episode.setListenedSecondsIfChanged(position)
            positioned += 1
        }
        guard positioned > 0 else { return 0 }
        guard !Task.isCancelled, storeHealthCheck() else {
            logger.warning("Positioned \(positioned) new episode(s) from the pulled history, but did not save (cancelled or store unhealthy) — the next apply re-derives them")
            return positioned
        }
        modelContext.safeSave()
        logger.info("Positioned \(positioned) new episode(s) from the pulled history")
        return positioned
    }


    /// Played state for episodes a feed refresh just inserted, from the action history the
    /// pull already holds. The gPodder foreground cycle pulls and applies actions BEFORE
    /// RSS, so that apply ran before these rows existed — without this, an episode
    /// finished in another app would be auto-queued as new.
    ///
    /// Bounded to the rows passed in: no whole-map walk. Same evidence as the Up Next
    /// prune, decided by the one canonical completion rule.
    /// - Returns: how many were marked played.
    @discardableResult
    func markNewEpisodesFinishedElsewhere(_ episodes: [Episode]) -> Int {
        guard infersCompletionFromActionHistory else { return 0 }
        var marked = 0
        for episode in episodes where episode.modelContext != nil && !episode.isDeleted && !episode.isPlayed {
            guard newestActionImpliesCompletion(
                guid: episode.guid, audioUrl: episode.audioUrl,
                episodeDuration: episode.durationSeconds,
                skipOutroSeconds: episode.podcast?.effectiveSettings.skipOutroSeconds ?? 0) else { continue }
            episode.markPlayedIfNeeded()
            marked += 1
        }
        guard marked > 0 else { return 0 }
        guard !Task.isCancelled, storeHealthCheck() else {
            logger.warning("Marked \(marked) new episode(s) finished elsewhere, but did not save (cancelled or store unhealthy) — the next apply re-derives them")
            return marked
        }
        modelContext.safeSave()
        logger.info("Marked \(marked) new episode(s) finished elsewhere before auto-queue")
        return marked
    }

    /// Update the action map locally without uploading to server.
    /// Used by batch operations (e.g., markAllEpisodesAsPlayed) that handle
    /// persistence and upload separately.
    func sendActionLocally(_ action: EpisodeAction) {
        let key = canonicalActionKey(for: action)
        actionMap[key] = action
    }
    
    // MARK: - Outbox (Push Reliability)
    
    /// Enqueue an episode action for later upload.
    /// Updates actionMap immediately (local-first); if no sync client is configured
    /// (Vault mode), only the actionMap is updated.
    /// - Returns: The canonical key the action was filed under, so a caller that needs
    ///   to report on this specific push can look it up afterwards.
    @discardableResult
    func enqueueOutboxAction(_ action: EpisodeAction) -> String {
        let key = canonicalActionKey(for: action)
        actionMap[key] = action
        throttledPersistActionMap()
        
        // Vault mode (no profile): nobody to upload to. A paused profile queues, for its resume (gap5-2).
        guard recordsPlayStateForUpload else { return key }
        
        let entry = OutboxEntry(
            action: action,
            profileId: activeProfileId,
            enqueuedAt: nextEnqueuedAt(replacing: key)
        )
        outbox[key] = entry
        trimOutboxToCap()
        persistOutbox()
        return key
    }

    /// The last `enqueuedAt` this service issued.
    private var lastEnqueuedAt = 0

    /// A fresh `enqueuedAt` for an entry about to take `key`. It identifies the entry: a flush removes an entry on success
    /// only if the one under its key still has the `enqueuedAt` it took its snapshot at, so a replacement filed within the
    /// same second as the entry in flight (a bulk finish, then its undo's marker, even if the undo cleared the old entry
    /// first) must not look like it, or the flush deletes the replacement. Strictly greater than anything issued before
    /// and than the entry it replaces; it runs a little ahead of the clock only while entries are filed faster than one
    /// per second.
    private func nextEnqueuedAt(replacing key: String) -> Int {
        let now = Int(Date().timeIntervalSince1970)
        let next = max(now, lastEnqueuedAt + 1, (outbox[key]?.enqueuedAt ?? 0) + 1)
        lastEnqueuedAt = next
        return next
    }

    /// Cap enforcement: drop oldest entries beyond the limit.
    private func trimOutboxToCap() {
        guard outbox.count > outboxCap else { return }
        let sortedKeys = outbox.sorted {
            if $0.value.enqueuedAt != $1.value.enqueuedAt {
                return $0.value.enqueuedAt < $1.value.enqueuedAt
            }
            return $0.value.action.timestamp < $1.value.action.timestamp
        }
        let excess = outbox.count - outboxCap
        for (dropKey, _) in sortedKeys.prefix(excess) {
            outbox.removeValue(forKey: dropKey)
        }
        logger.warning("Outbox over its \(self.outboxCap)-entry cap: dropped the \(excess) oldest entr(ies) — their positions never reached the server")
    }

    /// `enqueueOutboxAction` for many actions at once (a bulk "Mark as Played"): the same local-first update of the action
    /// map and the same queueing, but the outbox is trimmed and written to disk once, not once per action.
    ///
    /// Each action keeps the stamp it carries (its observation time); nothing here restamps it.
    @discardableResult
    func enqueueOutboxActions(_ actions: [EpisodeAction]) -> [String] {
        guard !actions.isEmpty else { return [] }
        // One fetch for the batch's GUIDs instead of one or two unindexed fetches per action. A subscribed hit keys
        // by GUID, exactly as `canonicalActionKey(for:)` does; a miss (or a failed batch fetch) takes that per-action path.
        let known = subscribedEpisodes(forGuids: Set(actions.compactMap(\.guid)))
        var keys: [String] = []
        keys.reserveCapacity(actions.count)
        for action in actions {
            if let guid = action.guid, known?[guid] != nil {
                keys.append(guid)
            } else {
                keys.append(canonicalActionKey(for: action))
            }
        }
        for (key, action) in zip(keys, actions) { actionMap[key] = action }
        throttledPersistActionMap()

        guard recordsPlayStateForUpload else { return keys }
        let profileId = activeProfileId
        // One value for the batch, greater than any entry it replaces: the batch's keys are distinct entries.
        let replacedMax = keys.compactMap { outbox[$0]?.enqueuedAt }.max() ?? 0
        let enqueuedAt = max(Int(Date().timeIntervalSince1970), lastEnqueuedAt + 1, replacedMax + 1)
        lastEnqueuedAt = enqueuedAt
        for (key, action) in zip(keys, actions) {
            outbox[key] = OutboxEntry(action: action, profileId: profileId, enqueuedAt: enqueuedAt)
        }
        // No trim: a batch is one user action (a bulk "Mark as Played"), and trimming would evict unrelated older entries,
        // then part of the batch itself. The single-entry paths enforce the cap.
        persistOutbox()
        return keys
    }
    
    /// Flush all outbox entries for the active profile to the server.
    /// On success, removes entries. On failure, entries remain for retry.
    func flushOutbox() async {
        _ = await flushOutboxReturningCount()
    }
    
    /// Flush outbox and return the number of actions successfully pushed.
    ///
    /// A request that arrives while a flush is in flight returns 0 at once and is served by
    /// that flush running again: its snapshot predates the new row, so without the re-run a
    /// pause row filed during an unrelated upload waited for the next flush of any kind.
    /// The count returned covers every pass.
    func flushOutboxReturningCount() async -> Int {
        guard !isFlushingOutbox else {
            // A bulk conflict resolve calls this once per conflict; all but the first
            // land here. Silent, it looked exactly like a flush that had nothing to do.
            flushRequestedWhileInFlight = true
            logger.debug("Outbox flush requested while another is in flight — that flush runs again for rows filed since its snapshot")
            return 0
        }
        guard !Task.isCancelled else { return 0 }
        guard let client = syncClient else { return 0 }
        
        let currentProfileId = activeProfileId
        var snapshot = outbox.filter { $0.value.profileId == currentProfileId }
        guard !snapshot.isEmpty else { return 0 }
        if pausedByRateLimit("Outbox flush") { return 0 }
        
        isFlushingOutbox = true
        defer { isFlushingOutbox = false }
        
        var totalPushed = 0
        for pass in 1...Self.outboxFlushMaxPasses {
            flushRequestedWhileInFlight = false
            let result = await uploadOutboxSnapshot(snapshot, client: client)
            totalPushed += result.pushed
            // A failed or cancelled pass leaves its rows for the next flush; retrying at
            // once would only fail again.
            guard result.finished, flushRequestedWhileInFlight else { break }
            guard pass < Self.outboxFlushMaxPasses else {
                logger.info("Outbox flush: re-run cap reached — the next flush serves the rest")
                break
            }
            guard !Task.isCancelled, syncClient != nil, activeProfileId == currentProfileId else { break }
            snapshot = outbox.filter { $0.value.profileId == currentProfileId }
            guard !snapshot.isEmpty else { break }
            logger.info("Outbox flush: re-running for \(snapshot.count) entr(ies) filed while in flight")
        }
        
        if totalPushed > 0 {
            persistOutbox()
            logger.info("Flushed \(totalPushed) outbox entries to server")
        }
        
        return totalPushed
    }

    /// One flush pass over `snapshot`. `finished` is false when a chunk failed or the task
    /// was cancelled — the rest stay queued.
    ///
    /// - Parameter isolating: this snapshot is one entry of a chunk the server refused for good, being sent on its own.
    ///   A refusal is then reported to the caller (`refusedForGood`), which decides whether to drop the entry.
    private func uploadOutboxSnapshot(_ snapshot: [String: OutboxEntry], client: SyncClient,
                                      isolating: Bool = false) async -> (pushed: Int, finished: Bool, refusedForGood: Bool) {
        // Chunk over the snapshot's own (key, action) pairs. The key an entry was FILED
        // under is the only key that can remove it: `enqueueOutboxAction` files under
        // `canonicalActionKey`, which resolves the action's guid against the local
        // episode index. Recomputing `action.guid ?? action.episode` here diverged
        // whenever that guid is not a local episode guid but the audio URL still
        // resolves — the normal shape of a server-originated conflict resolution, whose
        // guid IS the episode URL, and of any gpodder.net action, which carries no guid
        // at all. A key that misses makes the removal a silent no-op, so the entry
        // survives its own SUCCESSFUL push and re-uploads on every sync thereafter.
        let entries = snapshot.map { (key: $0.key, action: $0.value.action) }
        var totalPushed = 0
        var finished = true
        var refusedForGood = false
        
        // Upload in chunks of 50
        for chunkStart in stride(from: 0, to: entries.count, by: 50) {
            guard !Task.isCancelled else { finished = false; break }
            // The chunk before this one may have been answered 429: the rest wait for the Retry-After.
            if chunkStart > 0, pausedByRateLimit("Outbox flush") { finished = false; break }
            
            let chunkEnd = min(chunkStart + 50, entries.count)
            // Only an entry that is still exactly the one in the snapshot is sent. One taken back since (an undo) is
            // gone; one filed again under the same key holds a newer action, which the next flush sends: sending the
            // snapshot's older action in its place would put a stale reading on the wire.
            let chunk = Array(entries[chunkStart..<chunkEnd]).filter {
                outbox[$0.key]?.enqueuedAt == snapshot[$0.key]?.enqueuedAt && outbox[$0.key] != nil
            }
            guard !chunk.isEmpty else { continue }
            let wireGuids = Set(chunk.flatMap { [$0.key] + [$0.action.guid].compactMap { $0 } })
            let requestId = beginRequest(carrying: wireGuids)
            
            do {
                // These writes bump each row's `version`, so their acks are the only
                // thing keeping the per-episode baselines current during playback. Dropping
                // them made every later versioned push stale on arrival — and a refusal is
                // persisted as a `sync_conflicts` row, so the device raised a sheet against
                // its own progress reporting. See `PlaybackBaselineStore.advanceVersion`.
                //
                // `chunk` carries each action beside the outbox key it was stored under, so
                // the removal below can't miss; the client wants the actions alone.
                //
                // The store is read BEFORE the request: `playback_states` is keyed by account, so the versions this
                // upload earns belong to the store it was sent under. Read after the answer, a store the player
                // rebuilt for another profile meanwhile would take this account's versions as its own baselines.
                let baselinesAtSend = playbackBaselinesProvider?()
                let acks = try await client.uploadEpisodeActionsRecordingVersions(chunk.map(\.action))
                var retainedGuids = Set<String>()
                defer { endRequest(requestId, .acknowledged, retained: retainedGuids) }
                if let acks, let baselines = baselinesAtSend, !acks.isEmpty {
                    for ack in acks {
                        baselines.advanceVersion(episodeUrl: ack.episodeUrl, version: ack.version)
                    }
                    // The stamp each acknowledged row was sent with: the client builds `clientUpdatedAt`
                    // from the action's whole-second timestamp exactly like this. A later stop for the
                    // episode must not carry a stamp older than the row these writes left.
                    let acknowledged = Set(acks.map(\.episodeUrl))
                    for entry in chunk where entry.action.action == "play" && entry.action.timestamp > 0
                        && acknowledged.contains(entry.action.episode) {
                        baselines.recordLandedWrite(episodeUrl: entry.action.episode,
                                                    stamp: Date(timeIntervalSince1970: TimeInterval(entry.action.timestamp)))
                    }
                    baselines.persist()
                }

                // A 200 is not proof of persistence for every entry in the chunk —
                // an item in neither `accepted[]` nor `conflicts[]` was not
                // accepted (the server can early-return on a store error
                // partway through a batch). The old code removed the whole chunk on any
                // non-throwing return, using `acks` only to advance baselines.
                //
                // `acks` is `nil` for four populations that were never going to be
                // ack'd and must NOT be read as "nothing accepted" (that reading would
                // strand them forever against the 500-entry outbox cap): an empty
                // play-action batch (no network call at all), the gPodder/Vault
                // protocol default (no ack channel), and a decode failure against a
                // request the server already committed. All four fall back to trusting
                // the send — the behavior before this fix, unchanged for them.
                //
                // A present (possibly empty) `acks` is authoritative. Gate retention on
                // whether an entry could plausibly appear in it at all: only "play"
                // actions with a non-empty episode URL are ever sent to
                // `/playback/sync` (see the client's own `playActions` filter and the
                // server's empty-`episodeUrl` skip) — an entry outside that set was
                // never eligible for an ack and removing it is not this bug.
                if let acks {
                    let acceptedUrls = Set(acks.map(\.episodeUrl))
                    var removedCount = 0
                    for entry in chunk {
                        let wasEligibleForAck = entry.action.action == "play" && !entry.action.episode.isEmpty
                        if wasEligibleForAck && !acceptedUrls.contains(entry.action.episode) {
                            logger.info("Outbox flush: \(entry.action.episode) sent but absent from accepted[] — retaining for retry")
                            retainedGuids.insert(entry.key)
                            if let guid = entry.action.guid { retainedGuids.insert(guid) }
                            continue
                        }
                        if let current = outbox[entry.key],
                           current.enqueuedAt == snapshot[entry.key]?.enqueuedAt {
                            outbox.removeValue(forKey: entry.key)
                            removedCount += 1
                        }
                    }
                    totalPushed += removedCount
                } else {
                    totalPushed += chunk.count
                    // Remove entries only if they haven't been replaced since the snapshot
                    for entry in chunk {
                        if let current = outbox[entry.key],
                           current.enqueuedAt == snapshot[entry.key]?.enqueuedAt {
                            outbox.removeValue(forKey: entry.key)
                        }
                    }
                }
            } catch is CancellationError {
                endRequest(requestId, .mayHaveLanded)
                finished = false
                break
            } catch where YourPodsProError.isItemRefusal(error) {
                endRequest(requestId, .rejected)
                if isolating {
                    // One entry of a refused chunk, on its own: the caller decides.
                    refusedForGood = true
                    break
                }
                guard chunk.count > 1 else {
                    // Nothing else to tell it apart from: a refusal of the only request is as likely an encoding bug, a proxy
                    // or a server regression as this entry. Kept; the flush stops like any failed chunk.
                    logger.error("Outbox flush: \(chunk.first?.action.episode ?? "?") was refused (\(error.localizedDescription)) and nothing else has landed — kept")
                    finished = false
                    break
                }
                // The server refused the chunk. /playback/sync refuses only a whole body, never one bad item, so this is
                // probably not one entry's fault: send the entries one at a time. An entry is dropped only if at least one of
                // its siblings lands (so the refusal is about that entry), and if the first three are all refused it is
                // systemic: stop, drop nothing.
                logger.error("Outbox flush: a chunk of \(chunk.count) was refused (\(error.localizedDescription)) — sending its entries one at a time")
                var landed = 0
                var refusedKeys: [String] = []
                var consecutiveRefusals = 0
                var stopped = false
                for entry in chunk {
                    guard !Task.isCancelled else { stopped = true; break }
                    guard let original = snapshot[entry.key] else { continue }
                    let single = await uploadOutboxSnapshot([entry.key: original], client: client, isolating: true)
                    totalPushed += single.pushed
                    if single.refusedForGood {
                        refusedKeys.append(entry.key)
                        consecutiveRefusals += 1
                        if landed == 0, consecutiveRefusals >= Self.maxConsecutiveServerErrorsPerDrain {
                            logger.error("Outbox flush: the first \(consecutiveRefusals) entries of a refused chunk were each refused — systemic, nothing dropped, \(self.outbox.count) entr(ies) kept")
                            stopped = true
                            break
                        }
                    } else if !single.finished {
                        stopped = true
                        break
                    } else {
                        if single.pushed > 0 { landed += 1 }
                        consecutiveRefusals = 0
                    }
                }
                if stopped || landed == 0 {
                    // Never any proof the refusal was about an entry: keep every one.
                    finished = false
                    break
                }
                var dropped = 0
                for key in refusedKeys {
                    if let current = outbox[key], current.enqueuedAt == snapshot[key]?.enqueuedAt {
                        logger.error("Outbox flush: \(current.action.episode) was refused on its own while \(landed) sibling(s) landed — dropped")
                        outbox.removeValue(forKey: key)
                        dropped += 1
                    }
                }
                if dropped > 0 { persistOutbox() }
            } catch {
                logger.error("Outbox flush failed: \(error.localizedDescription)")
                endRequest(requestId, Self.playRequestOutcome(for: error))
                finished = false
                break
            }
        }
        
        return (totalPushed, finished, refusedForGood)
    }
    
    // MARK: - Force Push: the whole action map

    /// What `uploadActionMap` did.
    struct ActionMapUpload: Equatable, Sendable {
        /// Actions the server accepted.
        var sent = 0
        /// Actions left out because no observation time was ever recorded for them.
        var skippedWithoutStamp = 0
        /// Actions left out because the server already holds this action or something newer for the episode.
        var skippedAlreadyOnServer = 0
        /// Why the upload ended before the map did; nil when it covered the whole map.
        var stoppedBy: String?
    }

    /// A request body stays well under the server's global 1 MiB limit: at most this many actions...
    nonisolated static let uploadChunkMaxActions = 50
    /// ...and at most this many estimated bytes: half the limit, because the estimate is conservative.
    nonisolated static let uploadChunkMaxBytes = 512 * 1024
    /// Retry-After waits one request of a Force Push (the listing, or one chunk) will sit through before the push gives up
    /// and says so.
    private static let maxRetryAfterWaitsPerRequest = 3

    /// A conservative estimate of one action's size in a request body: JSON escapes every `/` in a URL (`\/`), so the
    /// strings count double, plus the keys and numbers.
    nonisolated static func estimatedUploadBytes(_ actions: [EpisodeAction]) -> Int {
        actions.reduce(0) { total, action in
            let strings = action.podcast.utf8.count + action.episode.utf8.count
                + (action.guid?.utf8.count ?? 0) + (action.device?.utf8.count ?? 0)
            return total + 300 + 2 * strings
        }
    }

    /// Splits `actions` into request-sized chunks: at most `uploadChunkMaxActions` each and, unless one action alone is
    /// larger, at most `uploadChunkMaxBytes` estimated.
    nonisolated static func uploadChunks(_ actions: [EpisodeAction]) -> [[EpisodeAction]] {
        var chunks: [[EpisodeAction]] = []
        var current: [EpisodeAction] = []
        var currentBytes = 0
        for action in actions {
            let size = estimatedUploadBytes([action])
            if !current.isEmpty, current.count >= uploadChunkMaxActions || currentBytes + size > uploadChunkMaxBytes {
                chunks.append(current)
                current = []
                currentBytes = 0
            }
            current.append(action)
            currentBytes += size
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// Uploads the local action map's history to the server, for Settings' "Force Push to Server" (gap5-8): the positions and
    /// played flags that were never queued (the paused era, a Vault library promoted to a server) are exactly what a recovery
    /// tool has to be able to repair. Only what the server does not already have.
    ///
    /// - **Only actions the server has not acknowledged** (gap5-8b). On the versionless arm a push strictly older than the row
    ///   does not lose its position: it falls to `GREATEST(stored, pushed)`, so an older but larger position still moves the
    ///   row forward. Re-sending an action that already landed adds nothing, and one that another device
    ///   has moved past does harm: the episode was rewound or marked unplayed elsewhere (uncomplete leaves position 0 with a
    ///   newer stamp), and this device's old end-of-episode action then lands by GREATEST. The action map does not record
    ///   which actions landed (and a device upgraded from an older build has none recorded), so the server is asked first:
    ///   `serverEpisodeEventTimes()` lists the event time of every row it holds, and an action goes out only if its stamp is
    ///   strictly newer than its episode's row (or the server has no row). If the listing cannot be completed the push stops:
    ///   not knowing what the server holds is not permission to send everything.
    /// - Every action keeps the stamp it was observed at. Nothing is restamped: a send-time stamp would outrank every other
    ///   device's newer reading and rewind them all. An action with no stamp (0: a pulled row whose time was
    ///   unreadable) is left out, because no stamp reads to the server as "no event time", its gPodder-origin marker.
    /// - Requests are chunks of at most 50 actions and 512 KiB (estimated), well under the server's 1 MiB body limit, oldest
    ///   first.
    /// - Pacing: a Retry-After already running is waited out first. A 429 (on the listing or an upload) waits its Retry-After
    ///   (1–300 s) and sends the same request again, up to three waits per request (the listing, or one chunk); after that, or at any other systemic failure
    ///   (account lock, 401, 5xx), the push stops and says why. A permanent rejection of one chunk skips that chunk. Nothing
    ///   is queued: the user taps again, and what already landed is left out the next time.
    /// - The acks keep the per-episode baselines current, as the outbox flush does, and a delivered action leaves the outbox
    ///   so the next flush does not send it again.
    /// - `isStillCurrent` optionally fences a captured binding across suspension. Ordinary Force Push keeps
    ///   its existing contract; promotion supplies its publication lease/client/scope predicate.
    /// - `beforeSending` is called once with every action the server lacks (stamped, and strictly newer than its row), before
    ///   the first chunk goes out; not at all when the listing could not be read.
    func uploadActionMap(
        using client: any SyncClient,
        waitForRetryAfter: (TimeInterval) async -> Void = { seconds in try? await Task.sleep(for: .seconds(seconds)) },
        isStillCurrent: @MainActor () -> Bool = { true },
        beforeSending: ([EpisodeAction]) -> Void = { _ in }
    ) async -> ActionMapUpload {
        var result = ActionMapUpload()
        guard isStillCurrent() else { result.stoppedBy = "cancelled"; return result }
        let everything = Array(actionMap.values)
        let stamped = everything.filter { $0.timestamp > 0 }
        result.skippedWithoutStamp = everything.count - stamped.count
        if result.skippedWithoutStamp > 0 {
            logger.info("Force push: \(result.skippedWithoutStamp) action(s) have no observation time — not sent")
        }
        guard !stamped.isEmpty else { return result }

        if let remaining = syncBackoff?.remaining(), remaining > 0 {
            logger.info("Force push: a 429's Retry-After is running — waiting \(Int(remaining.rounded(.up)))s before the first request")
            await waitForRetryAfter(remaining)
        }

        var listingWaits = 0

        // What the server holds, so that only what it lacks is sent.
        var serverTimes: [String: Int]?
        while serverTimes == nil {
            guard !Task.isCancelled, isStillCurrent() else { result.stoppedBy = "cancelled"; return result }
            do {
                serverTimes = try await client.serverEpisodeEventTimes()
            } catch where error.isCancellationError {
                result.stoppedBy = "cancelled"
                return result
            } catch {
                guard !Task.isCancelled, isStillCurrent() else { result.stoppedBy = "cancelled"; return result }
                if case .rateLimited(let seconds)? = error as? YourPodsProError, listingWaits < Self.maxRetryAfterWaitsPerRequest {
                    listingWaits += 1
                    let wait = min(max(seconds, SyncBackoff.minimumSeconds), SyncBackoff.maximumSeconds)
                    logger.info("Force push: 429 on the server listing — waiting \(wait)s for its Retry-After (wait \(listingWaits) of \(Self.maxRetryAfterWaitsPerRequest))")
                    await waitForRetryAfter(TimeInterval(wait))
                } else {
                    logger.error("Force push: could not read what the server holds, nothing sent: \(error.localizedDescription)")
                    result.stoppedBy = error.localizedDescription
                    return result
                }
            }
        }
        guard !Task.isCancelled, isStillCurrent() else { result.stoppedBy = "cancelled"; return result }
        let onServer = serverTimes ?? [:]
        let candidates = stamped
            .filter { action in
                guard let row = onServer[action.episode] else { return true }
                return action.timestamp > row
            }
            .sorted { ($0.timestamp, $0.episode) < ($1.timestamp, $1.episode) }
        result.skippedAlreadyOnServer = stamped.count - candidates.count
        if result.skippedAlreadyOnServer > 0 {
            logger.info("Force push: \(result.skippedAlreadyOnServer) action(s) are already on the server or older than its row — not sent")
        }
        beforeSending(candidates)

        for planned in Self.uploadChunks(candidates) {
            var settled = false
            // The Retry-After budget is per chunk: a large map must not use it up early and give up at the same place on
            // every tap. (What already landed is left out the next time anyway.)
            var chunkWaits = 0
            while !settled {
                guard !Task.isCancelled, isStillCurrent() else { result.stoppedBy = "cancelled"; return result }
                // The candidates were chosen up front, and a Retry-After wait (or just the earlier chunks) can be long: an
                // undo that landed meanwhile replaced an episode's action in the map. The superseded action is not sent;
                // the next tap sends the new one if the server lacks it. Checked again before every attempt of a chunk.
                // By the (episode, stamp) the action carries rather than by its map key: a map written by an older build may
                // hold it under a key that is no longer the canonical one, and that must not read as "replaced".
                let current = Set(actionMap.values.map { "\($0.episode)|\($0.timestamp)" })
                let chunk = planned.filter { current.contains("\($0.episode)|\($0.timestamp)") }
                if chunk.count < planned.count {
                    logger.info("Force push: \(planned.count - chunk.count) action(s) were replaced since the push began — not sent")
                }
                guard !chunk.isEmpty else { settled = true; continue }
                let requestId = beginRequest(carrying: Set(chunk.compactMap(\.guid)))
                do {
                    let acks = try await client.uploadEpisodeActionsRecordingVersions(chunk)
                    guard !Task.isCancelled, isStillCurrent() else {
                        // Release the captured transport's waiters, but never apply its answer to
                        // another account's baselines/outbox or classify the new scope as accepted.
                        endRequest(requestId, .mayHaveLanded)
                        result.stoppedBy = "cancelled"
                        return result
                    }
                    if let acks, let baselines = playbackBaselinesProvider?(), !acks.isEmpty {
                        for ack in acks { baselines.advanceVersion(episodeUrl: ack.episodeUrl, version: ack.version) }
                        baselines.persist()
                    }
                    // A 200 is not proof of persistence for every item: one in neither `accepted[]` nor
                    // `conflicts[]` was not accepted, and the outbox flush retains it. `acks` is nil where there is no ack
                    // channel (gPodder): the send is trusted then.
                    let acknowledged = Self.acknowledgedActions(in: chunk, acks: acks)
                    if acknowledged.count < chunk.count {
                        logger.info("Force push: \(chunk.count - acknowledged.count) action(s) sent but absent from accepted[] — not counted, kept queued")
                    }
                    result.sent += acknowledged.count
                    dropFromOutbox(delivered: acknowledged)
                    endRequest(requestId, .acknowledged)
                    settled = true
                } catch where error.isCancellationError {
                    endRequest(requestId, .mayHaveLanded)
                    result.stoppedBy = "cancelled"
                    return result
                } catch let error as YourPodsProError {
                    endRequest(requestId, Self.playRequestOutcome(for: error))
                    guard !Task.isCancelled, isStillCurrent() else { result.stoppedBy = "cancelled"; return result }
                    if case .rateLimited(let seconds) = error, chunkWaits < Self.maxRetryAfterWaitsPerRequest {
                        chunkWaits += 1
                        let wait = min(max(seconds, SyncBackoff.minimumSeconds), SyncBackoff.maximumSeconds)
                        logger.info("Force push: 429 — waiting \(wait)s for its Retry-After (wait \(chunkWaits) of \(Self.maxRetryAfterWaitsPerRequest))")
                        await waitForRetryAfter(TimeInterval(wait))
                    } else if YourPodsProError.isPermanentRejection(error) {
                        logger.error("Force push: a chunk of \(chunk.count) action(s) was rejected for good (\(error.localizedDescription)) — skipped")
                        settled = true
                    } else {
                        logger.error("Force push stopped after \(result.sent) action(s): \(error.localizedDescription)")
                        result.stoppedBy = error.localizedDescription
                        return result
                    }
                } catch {
                    endRequest(requestId, Self.playRequestOutcome(for: error))
                    guard !Task.isCancelled, isStillCurrent() else { result.stoppedBy = "cancelled"; return result }
                    logger.error("Force push stopped after \(result.sent) action(s): \(error.localizedDescription)")
                    result.stoppedBy = error.localizedDescription
                    return result
                }
            }
        }
        logger.info("Force push: \(result.sent) action(s) uploaded with their original stamps")
        return result
    }

    /// The actions of a delivered chunk the server acknowledged. With no ack channel (`acks == nil`) every one; otherwise only
    /// a play action whose episode is in `accepted[]`, as the outbox flush decides it (an action that is never sent to
    /// `/playback/sync` could not have appeared there).
    nonisolated private static func acknowledgedActions(
        in chunk: [EpisodeAction], acks: [ProPlaybackSyncResponse.Accepted]?
    ) -> [EpisodeAction] {
        guard let acks else { return chunk }
        let acceptedUrls = Set(acks.map(\.episodeUrl))
        return chunk.filter { action in
            let eligibleForAck = action.action == "play" && !action.episode.isEmpty
            return !eligibleForAck || acceptedUrls.contains(action.episode)
        }
    }

    /// Takes the outbox entries that are exactly these delivered actions (same episode, same stamp) out of the outbox: the
    /// next flush has nothing to say about them. An entry that has since been replaced by a newer action stays.
    private func dropFromOutbox(delivered chunk: [EpisodeAction]) {
        guard !outbox.isEmpty else { return }
        let delivered = Set(chunk.map { "\($0.episode)|\($0.timestamp)" })
        let profileId = activeProfileId        // the outbox file is global: another profile's entry is not this push's to drop
        let stale = outbox.filter {
            $0.value.profileId == profileId && delivered.contains("\($0.value.action.episode)|\($0.value.action.timestamp)")
        }.map(\.key)
        guard !stale.isEmpty else { return }
        for key in stale { outbox.removeValue(forKey: key) }
        persistOutbox()
    }

    /// Load outbox from disk.
    func loadOutbox() {
        guard FileManager.default.fileExists(atPath: outboxFileURL.path) else { return }
        do {
            let data = try Data(contentsOf: outboxFileURL)
            outbox = try JSONDecoder().decode([String: OutboxEntry].self, from: data)
            let count = outbox.count
            logger.info("Loaded \(count) pending outbox entries from file")
        } catch {
            logger.error("Failed to load outbox: \(error.localizedDescription)")
        }
    }
    
    /// Persist outbox to disk.
    func persistOutbox() {
        do {
            let data = try JSONEncoder().encode(outbox)
            try FileManager.default.createDirectory(
                at: outboxFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: outboxFileURL, options: .atomic)
        } catch {
            logger.error("Failed to persist outbox: \(error.localizedDescription)")
        }
    }
    
    /// Remove all outbox entries for a specific profile (used during profile deletion).
    func removeOutboxEntries(forProfileId profileId: String) {
        let before = outbox.count
        outbox = outbox.filter { $0.value.profileId != profileId }
        let removed = before - outbox.count
        if removed > 0 {
            persistOutbox()
            logger.info("Removed \(removed) outbox entries for profile \(profileId)")
        }
    }

    // MARK: - Completion Outbox

    /// Enqueue a `completed: true` push for later delivery.
    ///
    /// Key: `episodeGuid ?? episodeUrl`. A second enqueue for the same episode
    /// overwrites the entry (idempotent — the server is the arbiter of completion).
    /// Persists to disk immediately so restarts don't lose the push.
    func enqueueCompletion(_ pending: PendingCompletion) {
        enqueueCompletions([pending])
    }

    /// `enqueueCompletion` for many completions at once: queued, trimmed and written to disk once. Each keeps its own
    /// `eventTime`; an entry with no audio URL is skipped (see below).
    func enqueueCompletions(_ list: [PendingCompletion]) {
        var inserted = 0
        for pending in list where insertCompletion(pending) { inserted += 1 }
        guard inserted > 0 else { return }
        // A single completion is trimmed to the cap; a batch (a bulk mark) is not, for the reason `enqueueOutboxActions` gives.
        if list.count == 1 { trimCompletionOutboxToCap() }
        persistCompletionOutbox()
        logger.debug("Enqueued \(inserted) completion(s) (outbox size: \(self.completionOutbox.count))")
    }

    /// - Returns: whether the entry was queued.
    private func insertCompletion(_ pending: PendingCompletion) -> Bool {
        // An episode with no audio URL (a feed item with no <enclosure>, or one already
        // gone from the store) can never be accepted: /playback/sync requires
        // episodeUrl, and the drain pushes one item per request, so the server answers
        // 400 every time and the entry was re-sent every sync, forever.
        guard !pending.episodeUrl.isEmpty else {
            logger.info("enqueueCompletion: skipped — no episode URL for \(pending.episodeGuid ?? "nil")")
            return false
        }
        let key = pending.episodeGuid ?? pending.episodeUrl
        completionOutbox[key] = pending
        if pending.durationSec == nil && pending.positionSec == nil {
            logger.debug("Enqueued completion for \(key) with neither a duration nor a reported position — positionSec will be sent as 0")
        }
        return true
    }

    /// Cap enforcement: drop oldest entries beyond the limit.
    private func trimCompletionOutboxToCap() {
        guard completionOutbox.count > completionOutboxCap else { return }
        let sorted = completionOutbox.sorted { $0.value.eventTime < $1.value.eventTime }
        let excess = completionOutbox.count - completionOutboxCap
        for (dropKey, _) in sorted.prefix(excess) {
            completionOutbox.removeValue(forKey: dropKey)
        }
        logger.warning("Completion outbox over its \(self.completionOutboxCap)-entry cap: dropped the \(excess) oldest completion(s) — they never reached the server")
    }

    // MARK: - Taking plays back (the undo of a bulk "Mark as Played")

    /// How a request that carried play state for an episode ended, as far as the server's state is concerned.
    enum PlayRequestOutcome: Sendable, Equatable {
        /// The server answered success.
        case acknowledged
        /// It failed in a way that may have followed the server applying it (a 5xx, a dropped connection).
        case mayHaveLanded
        /// The server refused it (a 429, an auth or other 4xx answer): nothing was applied.
        case rejected
    }

    /// Requests on the wire right now, each with the episode guids and outbox keys it carries.
    private var requestsOnTheWire: [UUID: Set<String>] = [:]

    /// Callers suspended until a set of requests has ended (`waitUntilEnded`).
    private var requestWaiters: [UUID: (requests: Set<UUID>, continuation: CheckedContinuation<Void, Never>)] = [:]

    /// Outcomes of requests that ended, for the episodes an undo is watching (see `beginCancellingPlayState`).
    private var watchedOutcomes: [String: [PlayRequestOutcome]] = [:]

    /// Marks a request as on the wire before the `await` that sends it. Every `beginRequest` has exactly one `endRequest`.
    private func beginRequest(carrying guids: Set<String>) -> UUID {
        let id = UUID()
        requestsOnTheWire[id] = guids
        return id
    }

    /// Marks the request as over, after the queue bookkeeping for its answer has run. `retained` are guids whose entries
    /// stayed queued although the request itself succeeded (absent from `accepted[]`): not acknowledged.
    private func endRequest(_ id: UUID, _ outcome: PlayRequestOutcome, retained: Set<String> = []) {
        guard let guids = requestsOnTheWire.removeValue(forKey: id) else { return }
        for guid in guids where watchedOutcomes[guid] != nil {
            watchedOutcomes[guid]?.append(retained.contains(guid) ? .rejected : outcome)
        }
        for (waiterId, waiter) in requestWaiters where waiter.requests.isDisjoint(with: requestsOnTheWire.keys) {
            requestWaiters.removeValue(forKey: waiterId)
            waiter.continuation.resume()
        }
    }

    /// What a failed request tells about the server's state.
    nonisolated static func playRequestOutcome(for error: Error) -> PlayRequestOutcome {
        switch error as? YourPodsProError {
        case .rateLimited, .unauthorized, .forbidden, .accountLocked, .subscriptionRequired, .conflict, .conflictStale, .invalidURL:
            return .rejected
        case .httpError(let code) where (400..<500).contains(code):
            return .rejected
        default:
            return .mayHaveLanded
        }
    }

    /// Suspends until every request in `ids` has ended; returns at once if none is on the wire. Cancellable: a cancelled
    /// caller resumes immediately (backgrounding cancels sync work), and the caller checks `Task.isCancelled`.
    private func waitUntilEnded(_ ids: Set<UUID>) async {
        guard !ids.isDisjoint(with: requestsOnTheWire.keys) else { return }
        let waiterId = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                requestWaiters[waiterId] = (ids, continuation)
                // Cancelled before the handler could find this waiter, or the requests ended meanwhile.
                if Task.isCancelled || ids.isDisjoint(with: requestsOnTheWire.keys) {
                    requestWaiters.removeValue(forKey: waiterId)
                    continuation.resume()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.requestWaiters.removeValue(forKey: waiterId)?.continuation.resume()
            }
        }
    }

    /// Where an undo of a bulk "Mark as Played" stands for the episodes it takes back (`beginCancellingPlayState`).
    struct PlayStateCancellation: Sendable {
        fileprivate let guids: Set<String>
        /// Episodes with a play or a completion that was no longer queued when the undo was tapped: it went out earlier.
        fileprivate let acknowledgedBeforeTheTap: Set<String>
        /// Episodes with a queued play or completion that was on the wire when the undo was tapped.
        fileprivate let onTheWireAtTheTap: Set<String>
        /// Episodes whose play and completion were both still queued and neither on the wire: nothing has gone out.
        let nothingWentOutAtTheTap: Set<String>
        fileprivate let requestsToWaitFor: Set<UUID>

        /// Episodes the server may have been told about: the undo owes it an uncomplete (a).
        var mayNeedUncomplete: Set<String> { acknowledgedBeforeTheTap.union(onTheWireAtTheTap) }
    }

    /// Steps 1 and 2 of taking back the plays queued for these episodes, at the moment the undo is tapped. Synchronous, so
    /// nothing new can start for them afterwards.
    ///
    /// Every queued play (outbox) and completion (completion outbox) for these episodes is removed now, persisted: a request
    /// that is already on the wire cannot be recalled, but whatever is left in the queues must not go out again, and a kill
    /// before the undo's own requests would otherwise resend it after the relaunch. Removing an entry whose request is on the
    /// wire is safe: its success path finds nothing to remove, and its failure path has nothing to retry.
    ///
    /// The server requests wait for the requests that were on the wire (`finishCancellingPlayState`): a bulk play that lands
    /// after the uncomplete (or after the restored position) takes GREATEST(stored, pushed) on the server and leaves the
    /// episode at its end.
    ///
    /// - Parameter pendingUncompletes: the (a) the undo owes each episode, by guid. Those the server may have been told
    ///   about are recorded durably right here (held back from `drainPendingUncompletes` until the requests on the wire have
    ///   ended); the others are not recorded.
    func beginCancellingPlayState(
        forGuids guids: Set<String>,
        pendingUncompletes: [String: PendingUncomplete]
    ) -> PlayStateCancellation {
        var onWire = Set<String>()
        var playQueued = Set<String>()
        var completionQueued = Set<String>()
        var outboxChanged = false
        var completionsChanged = false
        var wireRequests = Set<UUID>()

        func carrying(_ ids: String...) -> Set<UUID> {
            Set(requestsOnTheWire.filter { !$0.value.isDisjoint(with: ids) }.keys)
        }
        // The outbox file is global: only this profile's entries are this undo's to cancel.
        let profileId = activeProfileId
        for (key, entry) in outbox where entry.action.action == "play" && entry.profileId == profileId {
            guard let guid = entry.action.guid, guids.contains(guid) else { continue }
            playQueued.insert(guid)
            let requests = carrying(guid, key)
            if !requests.isEmpty { onWire.insert(guid); wireRequests.formUnion(requests) }
            outbox.removeValue(forKey: key)
            outboxChanged = true
        }
        for guid in guids {
            guard completionOutbox[guid] != nil else { continue }
            completionQueued.insert(guid)
            let requests = carrying(guid)
            if !requests.isEmpty { onWire.insert(guid); wireRequests.formUnion(requests) }
            completionOutbox.removeValue(forKey: guid)
            completionsChanged = true
        }

        // A play or a completion that is no longer queued went out earlier, or was never queued (nothing to undo there).
        // Only a YourPods profile queues a completion at all: on gPodder the play alone decides.
        let expectsCompletion = queuesCompletionsForUpload
        let stillQueued = guids.filter { playQueued.contains($0) && (!expectsCompletion || completionQueued.contains($0)) }
        let acknowledged = guids.subtracting(stillQueued)
        let nothing = stillQueued.subtracting(onWire)
        for guid in onWire { watchedOutcomes[guid] = [] }

        // The uncompletes owed: durable at once, held while an earlier request for the episode is still on the wire. They are
        // written BEFORE the outboxes lose the entries: a kill between the two writes then leaves an owed (a) with a play
        // that is merely sent again, never a play taken out of the queue with its (a) lost.
        let owedNow = pendingUncompletes.filter { acknowledged.union(onWire).contains($0.key) }
        recordPendingUncompletes(owedNow)
        for guid in owedNow.keys where onWire.contains(guid) { heldUncompletes.insert(guid) }
        if outboxChanged { persistOutbox() }
        if completionsChanged { persistCompletionOutbox() }
        return PlayStateCancellation(guids: guids, acknowledgedBeforeTheTap: acknowledged, onTheWireAtTheTap: onWire,
                                     nothingWentOutAtTheTap: nothing, requestsToWaitFor: wireRequests)
    }

    /// Steps 1 and 3 for the undo's server requests: waits for the requests that were on the wire at the tap to end (success
    /// or failure; cancellable), then settles which episodes the server was told about.
    ///
    /// - Returns: the guids for which NOTHING went out: no play or completion was acknowledged, and a request that was on the
    ///   wire at the tap was refused (a 429, an auth or other 4xx answer) rather than possibly applied. The server never learned
    ///   these episodes were played, so the uncomplete the undo owed them is dropped. Every other episode keeps its pending
    ///   uncomplete, which `drainPendingUncompletes` sends. Empty if the wait was cancelled: the uncompletes stay queued
    ///   (an unneeded uncomplete is harmless; a missing one leaves the episode completed on the server).
    func finishCancellingPlayState(_ cancellation: PlayStateCancellation) async -> Set<String> {
        await waitUntilEnded(cancellation.requestsToWaitFor)
        defer { heldUncompletes.subtract(cancellation.onTheWireAtTheTap) }
        // Cancelled while a request was still on the wire: how it ended is unknown, so nothing is decided and every
        // uncomplete stays queued.
        guard cancellation.requestsToWaitFor.isDisjoint(with: requestsOnTheWire.keys) else {
            for guid in cancellation.onTheWireAtTheTap { watchedOutcomes.removeValue(forKey: guid) }
            return []
        }
        var nothing = cancellation.nothingWentOutAtTheTap
        var settled = Set<String>()
        for guid in cancellation.onTheWireAtTheTap {
            // Nothing went out only if every request that ended was refused. A missing or empty record is not that: a second
            // undo while the first's request was in flight reset the record, and the first read it back empty. It is
            // unknown, and the owed (a) stays (an unneeded uncomplete is harmless; a missing one leaves the episode completed).
            let outcomes = watchedOutcomes.removeValue(forKey: guid) ?? []
            if !cancellation.acknowledgedBeforeTheTap.contains(guid), !outcomes.isEmpty, outcomes.allSatisfy({ $0 == .rejected }) {
                nothing.insert(guid)
                settled.insert(guid)
            }
        }
        clearPendingUncompletes(guids: settled)
        return Task.isCancelled ? [] : nothing
    }

    // MARK: - Pending uncompletes (the undo of a bulk "Mark as Played")

    /// The `POST /playback/uncomplete` (a) an undo owes the server for one episode, kept until the server confirms it.
    ///
    /// Recorded at the tap, before any request, so one that is never attempted (an outage, a 429 pause, a kill) is as durable
    /// as one that is attempted and fails. Like the pending hides and stars: read straight from UserDefaults, cleared only on a
    /// confirmed 2xx (or an answer that will never change). (a) keeps the stamp of the tap across every retry, so a retry hours
    /// later is still judged by the server as the undo it was; if another device has written since, it is ignored there.
    struct PendingUncomplete: Codable, Equatable, Sendable {
        let podcastUrl: String
        let episodeUrl: String
        /// (a)'s stamp: the moment of the undo tap.
        let stamp: Date
        /// (b): where the listener was, queued durably the moment (a) lands. `nil` for an episode that was at 0, which needs
        /// only (a). `restoredTimestamp` is strictly after `stamp`, so event-time-wins lands it.
        let restoredPosition: Int?
        let restoredTotal: Int?
        let restoredTimestamp: Int?
    }

    private func pendingUncompletesKey() -> String { "pendingUncompletes_\(effectiveProfileId)" }

    /// Uncompletes owed to the server, by episode guid.
    func pendingUncompletes() -> [String: PendingUncomplete] {
        guard let data = UserDefaults.standard.data(forKey: pendingUncompletesKey()),
              let decoded = try? JSONDecoder().decode([String: PendingUncomplete].self, from: data)
        else { return [:] }
        return decoded
    }

    /// Episodes whose undo's uncomplete is still waiting for the server. A pulled `completed: true` for one of these is the
    /// stale state the undo is taking back, not news.
    ///
    /// An entry stuck for longer than `pendingUncompleteMaxAge` no longer counts: it is dropped by the next drain, and until
    /// then it must not block a genuine later completion pulled from the server for ever.
    func pendingUncompleteGuids() -> Set<String> {
        Set(pendingUncompletes().filter { !Self.isExpired($0.value) }.keys)
    }

    /// How long a pending uncomplete may stay queued before it is given up (logged): a stuck entry must not block a genuine
    /// later completion of the episode for ever.
    static let pendingUncompleteMaxAge: TimeInterval = 30 * 24 * 60 * 60

    private static func isExpired(_ owed: PendingUncomplete) -> Bool {
        Date().timeIntervalSince(owed.stamp) > pendingUncompleteMaxAge
    }

    /// How many times in a row each pending uncomplete has failed in this process: failing entries are tried after healthy
    /// ones, so one the server always refuses cannot starve those behind it on every pass.
    private var uncompleteDrainFailures: [String: Int] = [:]

    /// The least time between two uncompletes (a). The server's limit is 600 requests a minute per IP, shared by every device
    /// on the connection (phone, Mac, web); a 700-episode undo is up to 1,400 requests, and sent flat out would 429 the whole
    /// household for a minute or more. Five a second keeps the undo near a third of the budget.
    var uncompleteMinInterval: TimeInterval = 0.2
    /// The clock and the sleep the pace uses: injected by tests, which must not wait.
    var uncompleteClock: () -> Date = { Date() }
    var uncompleteSleep: (TimeInterval) async -> Void = { seconds in try? await Task.sleep(for: .seconds(seconds)) }
    private var lastUncompleteSentAt: Date?

    /// Uncompletes a running pass has delivered (or given up) whose store entry it has not cleared yet.
    private var uncompletesAwaitingClear: Set<String> = []

    /// Records many at once: one read and one write for the whole batch. A per-episode record re-encoded the whole dictionary
    /// for each episode, on the main thread (an undo of 700 episodes rewrote it 700 times).
    private func recordPendingUncompletes(_ owed: [String: PendingUncomplete]) {
        guard !owed.isEmpty else { return }
        var pending = pendingUncompletes()
        pending.merge(owed) { _, new in new }
        savePendingUncompletes(pending)
    }

    /// Clears many at once (see `recordPendingUncompletes`).
    private func clearPendingUncompletes(guids: some Collection<String>) {
        guard !guids.isEmpty else { return }
        var pending = pendingUncompletes()
        var changed = false
        for guid in guids where pending.removeValue(forKey: guid) != nil { changed = true }
        guard changed else { return }
        savePendingUncompletes(pending)
    }

    /// Clears the entries a send settled, each only while it is still the one that was sent: an entry whose stored stamp is
    /// not the one in `sent` was replaced by a newer tap while the older request was on the wire, and that tap is still owed.
    /// One read, and one write only if something was removed.
    ///
    /// "The one sent" is within a millisecond, not `==`: a live clear compares the in-memory `Date` it sent with the one that
    /// went through `JSONEncoder`/`JSONDecoder` (`.deferredToDate`, a `Double`), and that round trip need not be bit-exact.
    /// Two taps less than a millisecond apart read as one, which is harmless.
    private func clearPendingUncompletes(matching sent: [String: Date]) {
        guard !sent.isEmpty else { return }
        var pending = pendingUncompletes()
        var changed = false
        for (guid, stamp) in sent {
            guard let stored = pending[guid], abs(stored.stamp.timeIntervalSince(stamp)) < 0.001 else { continue }
            pending.removeValue(forKey: guid)
            changed = true
        }
        guard changed else { return }
        savePendingUncompletes(pending)
    }

    /// Keeps one un-complete this device owes the server (a Mark as Unplayed, or a relisten that un-completes), durably, until
    /// a send or a sync's drain delivers it. A newer record for the same guid replaces the older one.
    func recordPendingUncomplete(guid: String, _ owed: PendingUncomplete) {
        recordPendingUncompletes([guid: owed])
    }

    /// Clears the owed un-complete for `guid` once the request carrying `stamp` landed. An entry a newer tap recorded since
    /// stays owed (see `clearPendingUncompletes(matching:)`).
    func clearPendingUncomplete(guid: String, stamp: Date) {
        clearPendingUncompletes(matching: [guid: stamp])
    }

    /// The live sends of one multi-select Mark as Unplayed. Its entries are recorded in one write when it begins, and the ones
    /// whose request landed are cleared in one more write once every send has ended (rvb-5: never one write per episode).
    @MainActor
    final class UncompleteBatch {
        private weak var service: EpisodeActionSyncService?
        private let stamps: [String: Date]
        private var unsettled: Set<String>
        private var landed: [String: Date] = [:]

        fileprivate init(service: EpisodeActionSyncService, owed: [String: PendingUncomplete]) {
            self.service = service
            self.stamps = owed.mapValues(\.stamp)
            self.unsettled = Set(owed.keys)
        }

        /// One send ended: `landed` says whether the server answered 2xx. Settling a guid that is not in the batch, or one
        /// twice, does nothing. A send that never ends (a paused profile makes none) leaves the batch open and its entries owed.
        func settle(guid: String, landed didLand: Bool) {
            guard unsettled.remove(guid) != nil else { return }
            if didLand, let stamp = stamps[guid] { landed[guid] = stamp }
            guard unsettled.isEmpty else { return }
            service?.clearPendingUncompletes(matching: landed)
        }
    }

    /// Records a multi-select's owed un-completes in one write, and returns the batch its live sends report to.
    func beginUncompleteBatch(_ owed: [String: PendingUncomplete]) -> UncompleteBatch {
        recordPendingUncompletes(owed)
        return UncompleteBatch(service: self, owed: owed)
    }

    /// How many times the pending-uncomplete dictionary has been written (a test seam: a batch is one write).
    private(set) var pendingUncompleteWriteCount = 0

    private func savePendingUncompletes(_ pending: [String: PendingUncomplete]) {
        pendingUncompleteWriteCount += 1
        guard let data = try? JSONEncoder().encode(pending) else { return }
        UserDefaults.standard.set(data, forKey: pendingUncompletesKey())
    }

    /// Guids whose uncomplete is recorded but must not be sent yet: a request for the episode was on the wire when the undo
    /// was tapped, and (a) must not overtake it. In memory: after a relaunch nothing is on the wire.
    private var heldUncompletes: Set<String> = []

    /// Sends each pending uncomplete (a), oldest first, and queues its (b) the moment (a) lands.
    ///
    /// - Per episode, in this order: wait for any request still on the wire for it; send (a) with the stamp of the tap; queue
    ///   (b) in the outbox (durable, stamped strictly after (a)) BEFORE the pending entry is cleared, so a kill between the two
    ///   resends (a) (the server ignores it once (b) has moved the row on) and never loses (b).
    /// - A failure leaves the entry queued. An account lock, a 401, a 429, a dropped connection, any other 4xx or a run of
    ///   three 5xx (or 408s) in a row ends the pass, and so does a running Retry-After: the rest stay queued for the next
    ///   sync, none is dropped. One 5xx alone is one bad entry: the pass goes on, and on the next pass that entry goes
    ///   behind the healthy ones. A refusal of the request (400, 404, 422) drops the entry only if another (a) landed in the
    ///   same pass; three in a row stop the pass and drop none. An age of over 30 days drops the entry too.
    /// - gPodder-style clients answer `uncompletePlayback` with a no-op, so for them it simply clears.
    /// - Returns: false when a systemic failure or a Retry-After stopped the pass.
    @discardableResult
    func drainPendingUncompletes(using client: any SyncClient) async -> Bool {
        let stored = pendingUncompletes()
        // Each keeps the stamp its entry had in `stored`: a tap recorded while the request is on the wire is newer, still owed,
        // and must survive this pass's clear.
        var finished: [String: Date] = [:]   // landed, or given up: cleared from the store in one write when the pass ends
        var refused: [String: Date] = [:]    // refused for good (400/404/422): dropped at the end only if another (a) landed
        var landed = 0
        var consecutiveRefusals = 0
        for (guid, owed) in stored where Self.isExpired(owed) {
            logger.error("Pending uncomplete for \(guid, privacy: .public) is older than \(Int(Self.pendingUncompleteMaxAge / 86_400)) days — given up")
            finished[guid] = owed.stamp
        }
        // A kill before the clear resends (a): the server ignores it once (b) has moved the row on, and (b) is already queued.
        // The guids stay out of a concurrent pass until the clear has been written.
        uncompletesAwaitingClear.formUnion(finished.keys)
        defer {
            // A refusal is about the episode only if some other (a) went through in the same pass; otherwise it is as
            // likely an encoding bug, a proxy or a server regression, and the entry stays owed.
            if landed > 0 { finished.merge(refused) { current, _ in current } }
            clearPendingUncompletes(matching: finished)
            uncompletesAwaitingClear.subtract(finished.keys)
        }
        // Oldest first, and entries that have failed go behind those that have not.
        let pending = stored.filter {
            !heldUncompletes.contains($0.key) && !uncompletesAwaitingClear.contains($0.key) && !Self.isExpired($0.value)
        }
            .sorted { lhs, rhs in
                let lhsFailures = uncompleteDrainFailures[lhs.key, default: 0]
                let rhsFailures = uncompleteDrainFailures[rhs.key, default: 0]
                if lhsFailures != rhsFailures { return lhsFailures < rhsFailures }
                return (lhs.value.stamp, lhs.key) < (rhs.value.stamp, rhs.key)
            }
        guard !pending.isEmpty, recordsPlayStateForUpload else { return true }
        var consecutiveServerErrors = 0
        for (guid, owed) in pending {
            guard !Task.isCancelled else { return true }
            if pausedByRateLimit("drainPendingUncompletes") { return false }
            // (a) must not overtake a play or completion for this episode that is still on the wire.
            await waitUntilEnded(Set(requestsOnTheWire.filter { $0.value.contains(guid) }.keys))
            guard !Task.isCancelled else { return true }
            // Paced: no (a) sooner than `uncompleteMinInterval` after the one before. The wait ends early, and the pass with
            // it, when sync is cancelled (backgrounding); what is left stays owed.
            if let last = lastUncompleteSentAt {
                let wait = uncompleteMinInterval - uncompleteClock().timeIntervalSince(last)
                if wait > 0 {
                    await uncompleteSleep(wait)
                    guard !Task.isCancelled else { return true }
                }
            }
            lastUncompleteSentAt = uncompleteClock()
            do {
                try await client.uncompletePlayback(podcastUrl: owed.podcastUrl, episodeUrl: owed.episodeUrl,
                                                    episodeGuid: guid, clientUpdatedAt: owed.stamp)
                if let position = owed.restoredPosition, let timestamp = owed.restoredTimestamp {
                    let restored = EpisodeAction(
                        podcast: owed.podcastUrl, episode: owed.episodeUrl, guid: guid, action: "play", timestamp: timestamp,
                        position: position, started: 0, total: owed.restoredTotal, device: InstallIdentity.installId)
                    // (b) is where the listener was at the undo. If they have listened further, or marked the episode again,
                    // while (a) waited, a newer play is already in the map or the outbox, and (b) would overwrite it.
                    let key = canonicalActionKey(for: restored)
                    let newest = max(actionMap[key]?.timestamp ?? 0, outbox[key]?.action.timestamp ?? 0)
                    if newest > timestamp {
                        logger.info("Pending uncomplete for \(guid, privacy: .public): a newer play exists — the restored position is not queued")
                    } else {
                        enqueueOutboxAction(restored)
                    }
                }
                finished[guid] = owed.stamp
                uncompletesAwaitingClear.insert(guid)
                // A window pulled before this landed cannot speak for the episode (`relistenSupersedesWindow`); after a relaunch no note is left from the tap.
                noteLocalRelisten(guid: guid, audioUrl: owed.episodeUrl)
                confirmLocalRelisten(guid: guid, audioUrl: owed.episodeUrl)
                consecutiveServerErrors = 0
                consecutiveRefusals = 0
                landed += 1
                uncompleteDrainFailures.removeValue(forKey: guid)
            } catch is CancellationError {
                return true
            } catch {
                logger.error("Pending uncomplete for \(guid, privacy: .public) failed — stays queued: \(error.localizedDescription)")
                uncompleteDrainFailures[guid, default: 0] += 1
                if YourPodsProError.isItemRefusal(error) {
                    consecutiveServerErrors = 0
                    refused[guid] = owed.stamp
                    consecutiveRefusals += 1
                    if consecutiveRefusals >= Self.maxConsecutiveServerErrorsPerDrain {
                        // /playback/uncomplete refuses one episode's request only for that episode, but three in a row says
                        // an encoding bug, a proxy or a server regression: stop and keep every one of them owed.
                        logger.error("Pending uncomplete: \(consecutiveRefusals) refused in a row — systemic, none dropped, the rest stay owed")
                        refused.removeAll()
                        return false
                    }
                } else {
                    consecutiveRefusals = 0
                    if Self.isTransientServerSide(error) {
                        // One entry the server chokes on (a 5xx, or a 408 Request Timeout) is not an outage; a run of them is.
                        consecutiveServerErrors += 1
                        if consecutiveServerErrors >= Self.maxConsecutiveServerErrorsPerDrain { return false }
                    } else if YourPodsProError.isSystemic(error) {
                        return false
                    } else if case .connectionFailed? = error as? YourPodsProError {
                        // The connection is down: each remaining entry would meet the same wall.
                        return false
                    } else if case .httpError? = error as? YourPodsProError {
                        // Any other 4xx is not this episode's refusal: kept, and the pass ends.
                        return false
                    }
                }
            }
        }
        return true
    }

    /// A failure on the server's side of the exchange that a retry can clear: a 5xx, or a 408 Request Timeout.
    nonisolated private static func isTransientServerSide(_ error: Error) -> Bool {
        switch error as? YourPodsProError {
        case .serverError?: return true
        case .httpError(408)?: return true
        default: return false
        }
    }

    /// The `play` actions still waiting in the outbox for these episodes, by guid: the positions the server has not heard.
    func unsentPlayActions(forGuids guids: Set<String>) -> [String: EpisodeAction] {
        var found: [String: EpisodeAction] = [:]
        let profileId = activeProfileId
        for entry in outbox.values where entry.action.action == "play" && entry.profileId == profileId {
            guard let guid = entry.action.guid, guids.contains(guid) else { continue }
            if let existing = found[guid], existing.timestamp >= entry.action.timestamp { continue }
            found[guid] = entry.action
        }
        return found
    }


    /// Returns the set of GUIDs (or episode URLs for guid-less entries) that are
    /// waiting in the completion outbox. Used as a guard to skip applying
    /// a server-side un-complete for an episode we're about to re-complete.
    func pendingCompletionGuids() -> Set<String> {
        Set(completionOutbox.keys)
    }

    /// How many times in a row each completion entry has failed in this process: failing entries are tried after healthy ones.
    private var completionDrainFailures: [String: Int] = [:]

    /// Server errors (5xx) in a row that end one completion drain: fewer is one bad entry, this many is an outage.
    private static let maxConsecutiveServerErrorsPerDrain = 3

    /// Drain all pending completions to the server.
    ///
    /// Each entry is pushed via `syncPlayback(... completed: true, clientUpdatedAt: eventTime)`.
    /// An entry is removed ONLY on success; on throw it stays for the next cycle.
    /// The drain is gated on `Task.isCancelled` at the top and between entries so
    /// a cancelled sync (BGTask expiration) cannot keep pushing after the deadline.
    ///
    /// - Parameter baselines: where to record the CAS version each push earns. `nil`
    ///   for clients that have no version to report — gPodder, and tests asserting on what
    ///   went out rather than what came back. Not optional in spirit: without it the device
    ///   argues with its own completion on the next push (see the ack handling below).
    func drainCompletionOutbox(using client: any SyncClient, baselines: PlaybackBaselineStore?) async {
        guard !Task.isCancelled else {
            logger.debug("drainCompletionOutbox: cancelled before start — skipping")
            return
        }
        guard !completionOutbox.isEmpty else { return }
        if pausedByRateLimit("drainCompletionOutbox") { return }

        // Purge entries an earlier build persisted with no episode URL — the enqueue
        // guard stops new ones, but devices already holding one would stay stuck.
        let unsendable = completionOutbox.filter { $0.value.episodeUrl.isEmpty }.map(\.key)
        if !unsendable.isEmpty {
            for key in unsendable { completionOutbox.removeValue(forKey: key) }
            persistCompletionOutbox()
            logger.info("drainCompletionOutbox: purged \(unsendable.count) entr(ies) with no episode URL")
        }

        // Oldest first, and entries that have failed go behind those that have not: a dictionary's order is fixed for the life
        // of the process, so one entry the server always answers 500 used to block every entry behind it, every sync.
        let snapshot = completionOutbox.sorted {
            let lhsFailures = completionDrainFailures[$0.key, default: 0]
            let rhsFailures = completionDrainFailures[$1.key, default: 0]
            if lhsFailures != rhsFailures { return lhsFailures < rhsFailures }
            if $0.value.eventTime != $1.value.eventTime { return $0.value.eventTime < $1.value.eventTime }
            return $0.key < $1.key
        }
        // A client that takes `/playback/sync` as an array gets the completions 50 a request.
        if await client.supportsPlaybackBatch {
            await drainCompletionBatches(snapshot, using: client, baselines: baselines)
            return
        }
        var droppedCount = 0
        var successCount = 0
        var recordedBaseline = false
        var consecutiveServerErrors = 0

        for (key, pending) in snapshot {
            guard !Task.isCancelled else {
                logger.debug("drainCompletionOutbox: cancelled after \(successCount) pushes — stopping")
                break
            }
            // A 429 answered an earlier request (this drain's, or another sync operation's) and set the pause.
            if pausedByRateLimit("drainCompletionOutbox") { break }
            // Taken back (an undo) or replaced since the snapshot was taken: not this entry's to send any more.
            guard let current = completionOutbox[key], current.eventTime == pending.eventTime else {
                logger.debug("drainCompletionOutbox: \(key) is no longer queued as it was — skipped")
                continue
            }
            let requestId = beginRequest(carrying: Set([key] + [pending.episodeGuid].compactMap { $0 }))

            do {
                let response = try await client.syncPlayback(
                    podcastUrl: pending.podcastUrl,
                    episodeUrl: pending.episodeUrl,
                    episodeGuid: pending.episodeGuid,
                    // The position that was actually observed when the episode was
                    // completed. `durationSec` is the fallback for entries written before
                    // `positionSec` existed — an episode marked played is at its end, so
                    // that keeps their behaviour — and `0` only when neither is known.
                    //
                    // `durationSec ?? 0` alone was the bug: a feed that declares no
                    // duration pushed a literal `positionSec: 0`, and the versionless
                    // merge writes it. The event-time predicate passes (this push is the
                    // newest) and `(EXCLUDED.now_playing OR NOT playback_states.now_playing)`
                    // holds for a paused row, so the `THEN EXCLUDED.position_sec` branch
                    // takes it: completing the episode erased where the user was in it.
                    positionSec: pending.effectivePositionSec,
                    durationSec: pending.durationSec,
                    nowPlaying: false,
                    completed: true,
                    deviceId: deviceId,
                    clientUpdatedAt: pending.eventTime,
                    // Still legacy last-write-wins on the way OUT. A completion must
                    // land unconditionally — it is a decision the user already made — and a
                    // baseline here would let it conflict instead. The answer is still worth
                    // keeping, which is what the ack below is for.
                    baseVersion: nil,
                    // What the entry said about its episode when it was queued (nil for one queued by 26.10.0 or earlier).
                    metadata: pending.metadata
                )

                // The push bumped the server's `version`, and this device has to keep it.
                // Discarding the ack is what made mark-as-played raise a sheet against its
                // own completion: the baseline stayed at the pre-completion version, the
                // next versioned push carried it, the server refused, and since a server update a
                // refusal persists as a `sync_conflicts` row. Reported as "I marked an
                // episode as played from ios and immediately got a sync conflict".
                //
                // Matched on `episodeUrl` rather than trusted positionally: the server
                // echoes it byte-for-byte and `PlaybackBaselineStore` keys on it
                // verbatim, so an ack that does not match what this entry pushed did not
                // round-trip and there is no agreement to record. Same guard as
                // `PlaybackSyncCoordinator.apply`.
                //
                // The flag comes from the SERVER, not from what this push asserted. Because
                // the push is versionless it goes through the merge, where a strictly-older
                // event time keeps the stored flag — so a completion can be accepted and
                // still not land, and recording the asserted `true` would claim an
                // agreement this device never had. `syncedCompleted` is what attributes the
                // next completion divergence in the step (0) ladder, so a wrong flag
                // resolves a later conflict the wrong way.
                //
                // `nil` means the server predates the field: fall back to what was
                // asserted, which is the behaviour before it existed and is correct against
                // the currently-deployed build.
                if let baselines, let response {
                    for ack in response.accepted where ack.episodeUrl == pending.episodeUrl {
                        // This push asserted `nowPlaying: false`, so an ack reading `true` names a row another device holds.
                        if ack.nowPlaying == true {
                            logger.info("Completion ack v\(ack.version) reads nowPlaying=true (another device's claim): keeping the prior baseline")
                            continue
                        }
                        baselines.recordAgreement(
                            episodeUrl: ack.episodeUrl,
                            version: ack.version,
                            completed: ack.completed ?? true
                        )
                        recordedBaseline = true
                    }
                }

                // Remove only on success — keep on throw for retry. And only the entry that was sent: if it was taken back
                // (an undo) and queued again (marked played again) while this request was in flight, the entry under the key
                // is a new completion that has not been sent.
                if completionOutbox[key]?.eventTime == pending.eventTime {
                    completionOutbox.removeValue(forKey: key)
                }
                successCount += 1
                consecutiveServerErrors = 0
                completionDrainFailures.removeValue(forKey: key)
                endRequest(requestId, .acknowledged)
            } catch is CancellationError {
                logger.debug("drainCompletionOutbox: CancellationError for \(key) — stopping drain")
                endRequest(requestId, .mayHaveLanded)
                break
            } catch where YourPodsProError.isPermanentRejection(error) {
                // The server rejected the item itself; resending gets the same answer. (Only this entry, as above.)
                if completionOutbox[key]?.eventTime == pending.eventTime {
                    completionOutbox.removeValue(forKey: key)
                }
                droppedCount += 1
                endRequest(requestId, .rejected)
                logger.error("drainCompletionOutbox: permanently rejected for \(key): \(error.localizedDescription) — dropped")
            } catch {
                endRequest(requestId, Self.playRequestOutcome(for: error))
                logger.error("drainCompletionOutbox: failed for \(key): \(error.localizedDescription) — will retry next sync")
                completionDrainFailures[key, default: 0] += 1
                if case .serverError? = error as? YourPodsProError {
                    // One entry the server chokes on is not an outage; a run of them is.
                    consecutiveServerErrors += 1
                    if consecutiveServerErrors >= Self.maxConsecutiveServerErrorsPerDrain {
                        logger.info("drainCompletionOutbox: \(consecutiveServerErrors) server errors in a row — stopping with \(self.completionOutbox.count) entr(ies) kept for the next sync")
                        break
                    }
                } else if YourPodsProError.isSystemic(error) {
                    // The same answer awaits every remaining entry; each would be one more doomed request.
                    logger.info("drainCompletionOutbox: systemic failure — stopping with \(self.completionOutbox.count) entr(ies) kept for the next sync")
                    break
                }
            }
        }

        if droppedCount > 0 && successCount == 0 {
            persistCompletionOutbox()
        }
        if successCount > 0 {
            persistCompletionOutbox()
            logger.info("drainCompletionOutbox: pushed \(successCount) completion(s) (\(self.completionOutbox.count) remaining)")
        }
        // Once per drain, not per entry: a baseline that only lives in memory is worse than
        // none — the next cold start pushes the pre-completion version and re-raises the
        // sheet this fix exists to prevent, while looking correct for one session.
        if recordedBaseline {
            baselines?.persist()
        }
    }

    /// What sending one batch of completions proved.
    private enum CompletionBatchResult {
        /// The request succeeded: this many entries left the outbox (one `accepted[]` did not name stays).
        case answered(landed: Int)
        /// The server refused the body for good (400, 404, 422).
        case refused
        /// Any other failure, cancellation included: the batch stays.
        case failed
    }

    /// The completion drain for a client that takes `/playback/sync` items as one array (`supportsPlaybackBatch`): up to
    /// `uploadChunkMaxActions` completions a request instead of one each, so marking a back catalogue played costs a few
    /// requests, not thousands.
    /// - An entry leaves the outbox only when `accepted[]` names it, since each item is written on its own. A nil
    ///   answer (no ack payload) is trusted, as the per-entry drain trusts it.
    /// - A refused batch goes again one entry at a time, as a refused outbox chunk does: `/playback/sync` refuses only a
    ///   whole body, so the refusal is no proof against any one entry. One refused on its own is dropped once a sibling
    ///   has landed; three refused in a row with none landed is systemic, and nothing is dropped.
    /// - Any other failure keeps the batch and stops the drain: the rest would meet the same answer.
    private func drainCompletionBatches(
        _ snapshot: [(key: String, value: PendingCompletion)], using client: any SyncClient, baselines: PlaybackBaselineStore?
    ) async {
        var landed = 0
        var dropped = 0
        drain: for start in stride(from: 0, to: snapshot.count, by: Self.uploadChunkMaxActions) {
            guard !Task.isCancelled else { break }
            if pausedByRateLimit("drainCompletionOutbox") { break }
            // Taken back (an undo) or replaced since the snapshot was taken: not this drain's to send any more.
            let batch = snapshot[start..<min(start + Self.uploadChunkMaxActions, snapshot.count)]
                .filter { completionOutbox[$0.key]?.eventTime == $0.value.eventTime }
            guard !batch.isEmpty else { continue }
            switch await sendCompletionBatch(batch, using: client, baselines: baselines) {
            case .answered(let count):
                landed += count
            case .failed:
                break drain
            case .refused:
                guard batch.count > 1 else {
                    logger.error("drainCompletionOutbox: \(batch[0].key) was refused and nothing else has landed — kept")
                    break drain
                }
                logger.error("drainCompletionOutbox: a batch of \(batch.count) was refused — sending its entries one at a time")
                var landedAlone = 0
                var refused: [(key: String, value: PendingCompletion)] = []
                for entry in batch {
                    guard !Task.isCancelled else { break drain }
                    switch await sendCompletionBatch([entry], using: client, baselines: baselines) {
                    case .answered(let count):
                        landed += count
                        landedAlone += 1
                    case .refused:
                        refused.append(entry)
                        if landedAlone == 0, refused.count >= Self.maxConsecutiveServerErrorsPerDrain {
                            logger.error("drainCompletionOutbox: the first \(refused.count) entries of a refused batch were each refused — systemic, nothing dropped")
                            break drain
                        }
                    case .failed:
                        break drain
                    }
                }
                // Never any proof the refusal was about an entry: keep every one.
                guard landedAlone > 0 else { break drain }
                for entry in refused where completionOutbox[entry.key]?.eventTime == entry.value.eventTime {
                    logger.error("drainCompletionOutbox: \(entry.key) was refused on its own while \(landedAlone) sibling(s) landed — dropped")
                    completionOutbox.removeValue(forKey: entry.key)
                    completionDrainFailures.removeValue(forKey: entry.key)
                    dropped += 1
                }
            }
        }
        if landed > 0 || dropped > 0 {
            persistCompletionOutbox()
        }
        if landed > 0 {
            logger.info("drainCompletionOutbox: pushed \(landed) completion(s) in batches (\(self.completionOutbox.count) remaining)")
        }
    }

    /// Sends one batch and settles what its answer proves: an entry `accepted[]` names (every entry, for a nil answer) leaves
    /// the outbox and records the version it earned; one it does not name stays, behind the others next time.
    private func sendCompletionBatch(
        _ batch: [(key: String, value: PendingCompletion)], using client: any SyncClient, baselines: PlaybackBaselineStore?
    ) async -> CompletionBatchResult {
        let items = batch.map { entry in
            ProPlaybackSyncRequest(
                podcastUrl: entry.value.podcastUrl, episodeUrl: entry.value.episodeUrl, episodeGuid: entry.value.episodeGuid,
                // The position observed at completion, or the duration for an entry written before positions were recorded.
                // Absent when neither is known: the versionless merge writes a 0 and erases the stored playhead.
                positionSec: entry.value.positionSec ?? entry.value.durationSec, durationSec: entry.value.durationSec,
                nowPlaying: false, completed: true, deviceId: deviceId, clientUpdatedAt: entry.value.eventTime,
                // Versionless, as every completion: a decision the user already made lands rather than conflicts.
                baseVersion: nil,
                title: entry.value.title, podcastTitle: entry.value.podcastTitle, artUrl: entry.value.artUrl)
        }
        let requestId = beginRequest(carrying: Set(batch.flatMap { [$0.key] + [$0.value.episodeGuid].compactMap { $0 } }))
        do {
            let response = try await client.syncPlaybackBatch(items)
            let acks = response.map { Dictionary($0.accepted.map { ($0.episodeUrl, $0) }, uniquingKeysWith: { _, last in last }) }
            var landed = 0
            var retained = Set<String>()
            var recordedBaseline = false
            for (key, pending) in batch {
                if let acks {
                    guard let ack = acks[pending.episodeUrl] else {
                        logger.info("drainCompletionOutbox: \(key) sent but absent from accepted[] — kept for the next sync")
                        completionDrainFailures[key, default: 0] += 1
                        retained.formUnion([key] + [pending.episodeGuid].compactMap { $0 })
                        continue
                    }
                    if let baselines {
                        // As in the per-entry drain: an ack reading `nowPlaying: true` names a row another device holds.
                        if ack.nowPlaying == true {
                            logger.info("Completion ack v\(ack.version) reads nowPlaying=true (another device's claim): keeping the prior baseline")
                        } else {
                            // As the per-entry drain: the server's flag, or what this push asserted when it predates the field.
                            baselines.recordAgreement(episodeUrl: ack.episodeUrl, version: ack.version, completed: ack.completed ?? true)
                            recordedBaseline = true
                        }
                    }
                }
                if completionOutbox[key]?.eventTime == pending.eventTime {
                    completionOutbox.removeValue(forKey: key)
                }
                completionDrainFailures.removeValue(forKey: key)
                landed += 1
            }
            if recordedBaseline { baselines?.persist() }
            endRequest(requestId, .acknowledged, retained: retained)
            return .answered(landed: landed)
        } catch where error.isCancellationError {
            endRequest(requestId, .mayHaveLanded)
            return .failed
        } catch where YourPodsProError.isItemRefusal(error) {
            endRequest(requestId, .rejected)
            return .refused
        } catch {
            endRequest(requestId, Self.playRequestOutcome(for: error))
            for (key, _) in batch { completionDrainFailures[key, default: 0] += 1 }
            logger.error("drainCompletionOutbox: a batch of \(batch.count) failed: \(error.localizedDescription) — kept for the next sync")
            return .failed
        }
    }

    /// Load completion outbox from disk (call once during init/restore).
    func loadCompletionOutbox() {
        // One-time migration: a named profile adopts the pre-scoping global outbox file.
        if injectedCompletionOutboxFileURL == nil {
            migrateLegacyGlobalFileIfNeeded(
                legacy: Self.completionOutboxFileURL(forProfile: nil),
                scoped: completionOutboxFileURL, label: "completion outbox")
        }
        guard FileManager.default.fileExists(atPath: completionOutboxFileURL.path) else { return }
        do {
            let data = try Data(contentsOf: completionOutboxFileURL)
            completionOutbox = try JSONDecoder().decode([String: PendingCompletion].self, from: data)
            logger.info("Loaded \(self.completionOutbox.count) pending completion(s) from disk")
        } catch {
            logger.error("Failed to load completion outbox: \(error.localizedDescription)")
        }
    }

    /// Persist completion outbox to disk (atomic write).
    private func persistCompletionOutbox() {
        do {
            let data = try JSONEncoder().encode(completionOutbox)
            try FileManager.default.createDirectory(
                at: completionOutboxFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: completionOutboxFileURL, options: .atomic)
        } catch {
            logger.error("Failed to persist completion outbox: \(error.localizedDescription)")
        }
    }

    // MARK: - Conflict Resolution

    /// The identifier to send in the `episodeUrl` field when resolving a conflict.
    ///
    /// A `SyncConflict` carries an optional `audioUrl`, so reaching straight for the GUID
    /// whenever it was nil put a GUID in a field named for a URL — which matched no stored
    /// conflict row, 404'd, and wrote nothing. The episode is usually in the library even
    /// when the conflict record isn't, so look there before giving up on having a URL.
    /// The GUID is the last resort, not the default.
    nonisolated static func conflictResolutionIdentifier(
        conflictAudioUrl: String?,
        lookedUpAudioUrl: String?,
        episodeGuid: String
    ) -> String {
        if let url = conflictAudioUrl, !url.isEmpty { return url }
        if let url = lookedUpAudioUrl, !url.isEmpty { return url }
        return episodeGuid
    }

    /// Resolve a conflict **this device detected** — one the server never recorded — by
    /// updating the local model, actionMap, and server (the explicit-position shape).
    /// A conflict from `GET /sync-conflicts` goes through
    /// `resolveRecordedConflict(_:side:)` instead.
    ///
    /// **Local first, deliberately.** The write is the user's statement about their own
    /// device and has to land whether or not the network does — resolving offline works
    /// today and must keep working. The return value is what the sheet needs in order to
    /// tell "that row is gone, re-read the list" from "that failed, try again": the two
    /// arrive as the same 409 and mean opposite things about retrying.
    @discardableResult
    func resolveConflict(_ conflict: SyncConflict, chosenPosition: Int) async -> ConflictResolveOutcome {
        let target = resolutionTarget(for: conflict)

        // 1–4. The local write, before the network — see the doc comment.
        let outboxKey = applyResolutionLocally(conflict, target: target, position: chosenPosition)

        // 5. Report the resolution through the normal push. A failure here is not a
        //    loss: the entry stays in the outbox and the next sync cycle flushes it
        //    (push-before-pull). This is a *report* — it goes through the server's
        //    merge, which may refuse a backwards resolution; step 6 is the write that
        //    actually decides.
        //
        //    Awaited inline rather than spawned: this function's return value is what the
        //    sheet uses to tell "gone, re-read the list" from "failed, try again", and a
        //    detached Task would return before either had been established.
        guard let client = syncClient else { return .landed }
        await flushOutbox()
        logResolutionPush(conflict, position: chosenPosition, outboxKey: outboxKey)

        // 6. Resolve authoritatively. Step 5 is a *report*: it goes
        //    through the merge, which may refuse a backwards resolution. This is the write
        //    that decides. It lands second and wins, and it needs no stored row — the
        //    explicit-position shape is authoritative on its own, which is exactly why a
        //    locally-detected conflict (no row to name a side of) uses it.
        guard let proClient = client as? YourPodsProClient else { return .landed }
        do {
            try await proClient.resolveConflict(
                episodeUrl: target.episodeUrl,
                podcastUrl: target.podcastUrl,
                position: chosenPosition,
                duration: target.totalDuration
            )
            logger.info("Resolved conflict for \(conflict.episodeGuid) authoritatively at \(chosenPosition)")
            return .landed
        } catch YourPodsProError.conflictStale {
            // The row was real a moment ago and describes state that has since moved on,
            // so the server pruned it rather than writing its snapshot over live values.
            // Retrying re-sends the same dead row; the answer is to re-read the list.
            logger.info("Conflict for \(conflict.episodeGuid) is stale — refreshing rather than retrying")
            return .stale
        } catch {
            logger.error("Failed to resolve conflict for \(conflict.episodeGuid): \(error.localizedDescription)")
            return .failed
        }
    }

    /// Resolve a conflict **the server recorded** (it came from `GET /sync-conflicts`) by
    /// naming a side.
    ///
    /// **Server first, local second — the reverse of `resolveConflict(_:chosenPosition:)`,
    /// on purpose.** The sheet's numbers are a snapshot from the last `GET`, and the sheet
    /// can sit open indefinitely. The side-naming shape is the only one the server
    /// revalidates: it re-prunes the row against live state, refuses a stale one with
    /// `409 conflict_stale`, and compare-and-sets the write. Everything that used to
    /// happen first here would defeat that:
    ///
    /// - **the local write** queues the snapshot for the next push with a fresh event
    ///   time, which lands on the merge's verbatim arm and makes the stale value durable
    ///   everywhere — even after the server refused it;
    /// - **the report push** did the same thing immediately, before revalidation ran, and
    ///   by converging the row made the resolve itself answer 409.
    ///
    /// After a 2xx the landed position is READ BACK (`GET /playback/current?episodeUrl=`):
    /// the 2xx body carries no position, and for `.server` the handler writes the live
    /// server position the prune restamped, which moves while another device keeps
    /// playing. Only that number is applied locally and returned for the sheet to seek to.
    /// If the read-back fails, nothing is applied — never the snapshot; the next sync
    /// pulls the resolved row (fresh event time, bumped version).
    ///
    /// Outcomes: `.stale` for `409 conflict_stale` **and** `404` (no row pending any more —
    /// another device answered it, or the prune removed it; either way the answer is to
    /// re-read the list, and nothing was written). `.failed` for anything else; the row
    /// stays pending server-side and the next sync brings it back.
    func resolveRecordedConflict(_ conflict: SyncConflict, side: ConflictSide) async -> RecordedConflictResolveOutcome {
        guard let proClient = syncClient as? YourPodsProClient else {
            // A recorded conflict only ever comes from the Pro server. Without a Pro client
            // (the profile changed while the sheet was open) there is nobody to name a side
            // to, and writing the snapshot locally is the one thing this path must not do.
            logger.warning("Recorded conflict for \(conflict.episodeGuid) not resolved — no Pro client to resolve it against")
            return .failed
        }
        let target = resolutionTarget(for: conflict)

        do {
            try await proClient.resolveConflict(episodeUrl: target.episodeUrl, resolution: side)
        } catch YourPodsProError.conflictStale {
            logger.info("Recorded conflict for \(conflict.episodeGuid) is stale — refreshing, applying nothing")
            return .stale
        } catch YourPodsProError.httpError(404) {
            logger.info("Recorded conflict for \(conflict.episodeGuid) is no longer pending (404) — refreshing, applying nothing")
            return .stale
        } catch {
            logger.error("Failed to resolve recorded conflict for \(conflict.episodeGuid): \(error.localizedDescription)")
            return .failed
        }

        // Landed. Read back what the server now holds; apply that, and nothing else.
        let landed: Int
        do {
            // `Int(exactly:)` of the truncated value, not `Int(_:)`: a non-finite or
            // out-of-range number from the wire must read as "no usable row", not trap.
            guard let state = try await proClient.getPlaybackState(episodeUrl: target.episodeUrl),
                  let position = Int(exactly: state.positionSec.rounded(.towardZero)) else {
                logger.warning("Resolved \(conflict.episodeGuid) as \(side.rawValue, privacy: .public), but the read-back found no usable row — applying nothing; the next sync pulls it")
                return .landed(position: nil)
            }
            landed = position
        } catch {
            logger.warning("Resolved \(conflict.episodeGuid) as \(side.rawValue, privacy: .public), but the read-back failed — applying nothing; the next sync pulls it: \(error.localizedDescription)")
            return .landed(position: nil)
        }

        // The same local write the explicit path makes, with the server's number. The push
        // that follows reports a value the server already holds — harmless under the
        // server's merge ("either matches the stored value or is refused by the merge") —
        // and replaces any older queued position for this episode, which is the one
        // report that could otherwise walk the resolution back through the merge.
        let outboxKey = applyResolutionLocally(conflict, target: target, position: landed)
        await flushOutbox()
        logResolutionPush(conflict, position: landed, outboxKey: outboxKey)
        logger.info("Resolved recorded conflict for \(conflict.episodeGuid) as \(side.rawValue, privacy: .public) — server holds \(landed)")
        return .landed(position: landed)
    }

    /// Where a resolution lands: one episode, looked up once.
    private struct ResolutionTarget {
        let episode: Episode?
        /// The identifier sent as `episodeUrl` — see `conflictResolutionIdentifier`.
        let episodeUrl: String
        let podcastUrl: String?
        /// nil when unknown — never 0 and never the position (see `ProResolveConflictRequest`).
        let totalDuration: Int?
    }

    private func resolutionTarget(for conflict: SyncConflict) -> ResolutionTarget {
        // Resolve once, through the same index and the same ladder the pull loop used to
        // *detect* this conflict. The two lines this replaces each walked `subscriptions`
        // by their own rules, and both were wrong in a way the user would see:
        //
        // - `updateEpisodeProgressByGuid` compared `guid ==` and nothing else. A conflict
        //   matched on the case-insensitive-GUID or audio-URL rung — the gpodder.net
        //   shape, where the server does not echo the feed's GUID casing — found no
        //   episode, so the local write silently did nothing: the user's choice went to
        //   the server and the episode on this device never moved.
        // - Where a GUID is duplicated across two subscribed podcasts the two helpers
        //   walked `subscriptions` to opposite ends from the index, so the sheet could
        //   show one podcast, the local write land on another, and `conflict.podcastUrl`
        //   push a third answer to the server.
        //
        // One resolution, one episode, one podcast, and it is the same episode the
        // conflict was raised about.
        let resolved = resolveEpisode(
            guid: conflict.episodeGuid,
            audioUrlFallback: conflict.audioUrl
        )

        // Recover whatever the conflict record didn't carry from the local library.
        // `resolveEpisode` covers exactly the subscription rungs `lookupEpisodeMetadata`
        // does, so a nil here means no subscribed episode matches and the only remaining
        // source is the queue — an episode added straight from search without subscribing.
        let meta: (episodeTitle: String?, podcastTitle: String?, podcastUrl: String?,
                   artworkUrl: String?, audioUrl: String?, totalDuration: Int?) = {
            guard let resolved else {
                return queueItemMetadata(guid: conflict.episodeGuid, audioUrlFallback: conflict.audioUrl)
            }
            return (resolved.episode.title, resolved.podcast.title, resolved.podcast.url,
                    resolved.episode.imageUrl ?? resolved.podcast.logoUrl,
                    resolved.episode.audioUrl, resolved.episode.durationSeconds)
        }()
        return ResolutionTarget(
            episode: resolved?.episode,
            episodeUrl: Self.conflictResolutionIdentifier(
                conflictAudioUrl: conflict.audioUrl,
                lookedUpAudioUrl: meta.audioUrl,
                episodeGuid: conflict.episodeGuid
            ),
            podcastUrl: conflict.podcastUrl ?? meta.podcastUrl,
            // nil, never the position. A duration equal to the position satisfies the
            // server's `position >= duration` auto-complete, so the old fallback turned
            // "we don't know how long this is" into "the user finished it".
            totalDuration: conflict.totalDuration ?? meta.totalDuration
        )
    }

    /// Steps 1–4 of a resolution — the local half, shared by both request shapes. Returns
    /// the outbox key the resolution was queued under.
    private func applyResolutionLocally(_ conflict: SyncConflict,
                                        target: ResolutionTarget,
                                        position: Int) -> String {
        // 1. Update local Episode.listenedSeconds
        if let episode = target.episode {
            episode.setListenedSecondsIfChanged(position)
            if storeHealthCheck() {
                modelContext.safeSave()
            }
        }

        // 2. Build an EpisodeAction with the resolved position
        let action = EpisodeAction(
            podcast: target.podcastUrl ?? "",
            episode: target.episodeUrl,
            guid: conflict.episodeGuid,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: position,
            started: 0,
            total: target.totalDuration,
            device: deviceId
        )

        // 3. Update actionMap so next sync won't re-detect this conflict, and queue
        //    the push durably. This is the one action the user *explicitly chose*:
        //    an upload that is merely attempted loses that choice on any transient
        //    failure — silently, and with the server still holding the position they
        //    rejected, so the next sync re-detects the same conflict and asks again.
        //    `enqueueOutboxAction` writes the actionMap under the same canonical key
        //    the pull path uses, persists the entry to disk before the network is
        //    touched, and leaves it there until a push is confirmed.
        let outboxKey = enqueueOutboxAction(action)
        // Conflict resolution is a critical save point — bypass the 60s throttle
        // that `enqueueOutboxAction` uses for hot playback writes.
        forcePersistActionMap()

        // 4. Clear conflict count since user resolved it
        clearConflictCount(for: conflict.episodeGuid)
        return outboxKey
    }

    /// Never silent, and never generic. `flushOutbox` logs a count, and on a bulk
    /// "All from Device" all but one call returns early on `isFlushingOutbox` —
    /// served later by that flush's re-run, with no per-resolution record — so
    /// without this, resolving twelve conflicts could leave no record of eleven of them. Whether a resolution is
    /// still queued is the difference between "the server has the user's choice"
    /// and "it will be asked again", and it is the only thing anyone investigating
    /// a re-prompted conflict wants to read.
    private func logResolutionPush(_ conflict: SyncConflict, position: Int, outboxKey: String) {
        if outbox[outboxKey] == nil {
            logger.info("Uploaded conflict resolution for \(conflict.episodeGuid) at position \(position)")
        } else {
            logger.warning("Conflict resolution for \(conflict.episodeGuid) at position \(position) is still queued — the push has not landed yet; the next flush retries it")
        }
    }

    // MARK: - Metadata Lookup

    /// Conflict metadata for an episode that is not in any subscription — added
    /// straight from search, so it only exists in the queue. Split out of the former
    /// `lookupEpisodeMetadata` (since deleted) so the indexed pull path could reuse the
    /// fallback without also re-running the library scan it replaced.
    private func queueItemMetadata(guid: String, audioUrlFallback: String? = nil) -> (episodeTitle: String?, podcastTitle: String?, podcastUrl: String?, artworkUrl: String?, audioUrl: String?, totalDuration: Int?) {
        let guidLower = guid.lowercased()
        // Episode rows only: a clip row names the same audio URL as its episode's row, and its id is a clip's.
        let queueItems = (_mutableQueueItemsProvider ?? queueItemsProvider)().filter { !$0.isClipRow }
        if let item = queueItems.first(where: { $0.id == guid }) {
            return (
                item.title,
                item.podcastTitle,
                item.podcastUrl,
                item.artworkUrl,
                item.audioUrl,
                item.durationSeconds
            )
        }
        // Case-insensitive queue item ID match
        if let item = queueItems.first(where: { $0.id.lowercased() == guidLower }) {
            return (
                item.title,
                item.podcastTitle,
                item.podcastUrl,
                item.artworkUrl,
                item.audioUrl,
                item.durationSeconds
            )
        }
        if let item = queueItems.first(where: { $0.audioUrl == guid }) {
            return (
                item.title,
                item.podcastTitle,
                item.podcastUrl,
                item.artworkUrl,
                item.audioUrl,
                item.durationSeconds
            )
        }
        // Fallback 2: try separate audio URL in queue items
        if let fallbackUrl = audioUrlFallback, fallbackUrl != guid,
           let item = queueItems.first(where: { $0.audioUrl == fallbackUrl || $0.id == fallbackUrl }) {
            return (
                item.title,
                item.podcastTitle,
                item.podcastUrl,
                item.artworkUrl,
                item.audioUrl,
                item.durationSeconds
            )
        }
        
        return (nil, nil, nil, nil, nil, nil)
    }
    
    /// Load action map from UserDefaults (legacy/migration) or file (primary).
    ///
    /// Order: UserDefaults first (for backward compat during migration and tests),
    /// then file. When UserDefaults data is found, it's migrated to file and the
    /// key is removed.
    func loadActionMap() {
        // Resolve which profile's state we're loading into memory (drives scoped paths).
        loadedProfileId = activeProfileId ?? "global"

        // 1. Check UserDefaults first (migration path + test compat)
        if let data = UserDefaults.standard.data(forKey: "episodeActionMap"),
           let decoded = try? JSONDecoder().decode([String: EpisodeAction].self, from: data) {
            self.actionMap = decoded
            let count = self.actionMap.count
            logger.info("Migrated \(count) episode actions from UserDefaults to file")
            // Persist to file and remove legacy key
            persistActionMap()
            UserDefaults.standard.removeObject(forKey: "episodeActionMap")
            return
        }
        
        // 2. Load the resident profile's persisted map from disk.
        loadActionMapFromDisk()
    }

    /// Load the action map from the profile-scoped file (with one-time legacy migration
    /// and a `.bak` fallback). Uses the already-resolved `loadedProfileId` — it does NOT
    /// re-read the provider, so `switchProfile` can target a profile the provider hasn't
    /// caught up to yet.
    private func loadActionMapFromDisk() {
        // One-time migration: a named profile adopts the pre-scoping global file.
        migrateLegacyGlobalFileIfNeeded(
            legacy: Self.actionMapFileURL, scoped: currentActionMapFileURL, label: "action map")

        let fileURL = currentActionMapFileURL
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            self.actionMap = try JSONDecoder().decode([String: EpisodeAction].self, from: data)
            actionMapPersistOwed = false   // memory and the primary file agree (a `.bak` recovery below stays owed)
            logger.info("Loaded \(self.actionMap.count) persisted episode actions from file")
        } catch {
            logger.error("Failed to load action map from file: \(error.localizedDescription)")
            // Fallback: try .bak file
            let bakURL = fileURL.appendingPathExtension("bak")
            if FileManager.default.fileExists(atPath: bakURL.path) {
                do {
                    let bakData = try Data(contentsOf: bakURL)
                    self.actionMap = try JSONDecoder().decode([String: EpisodeAction].self, from: bakData)
                    logger.warning("Recovered \(self.actionMap.count) persisted episode actions from .bak file")
                } catch {
                    logger.error("Failed to recover action map from .bak: \(error.localizedDescription)")
                }
            }
        }
    }

    /// One-time migration: when a named profile has no scoped file yet but the legacy
    /// pre-scoping global file exists, adopt it (move the file and its `.bak`). Other
    /// profiles re-pull from `since=0`. No-op for the "global" profile (scoped == legacy).
    private func migrateLegacyGlobalFileIfNeeded(legacy: URL, scoped: URL, label: String) {
        guard scoped != legacy else { return }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: scoped.path), fm.fileExists(atPath: legacy.path) else { return }
        do {
            try fm.createDirectory(at: scoped.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: legacy, to: scoped)
            let legacyBak = legacy.appendingPathExtension("bak")
            if fm.fileExists(atPath: legacyBak.path) {
                try? fm.moveItem(at: legacyBak, to: scoped.appendingPathExtension("bak"))
            }
            logger.info("Migrated legacy global \(label) to profile-scoped file for \(self.effectiveProfileId)")
        } catch {
            logger.error("Failed to migrate legacy global \(label): \(error.localizedDescription)")
        }
    }

    /// Persist the resident profile's state, swap in-memory to another profile, and load
    /// the target profile's persisted state. Prevents one profile's positions from
    /// leaking into another's conflict detection (and onward to its server).
    func switchProfile(to profileId: String?) {
        let newId = profileId ?? "global"
        guard newId != effectiveProfileId else { return }
        // Persist the OUTGOING profile's resident state to its scoped files.
        writeHeldPendingHiddenPushes()
        persistActionMap()
        persistCompletionOutbox()
        // Clear in-memory state so the incoming profile starts clean.
        actionMap.removeAll()
        conflictCounts.removeAll()
        completionOutbox.removeAll()
        // Switch the resident profile and load its persisted state from disk.
        loadedProfileId = newId
        loadActionMapFromDisk()
        loadCompletionOutbox()
        logger.info("Switched episode-action state to profile \(newId)")
    }

    /// Delete a profile's scoped action map + completion outbox files. If the profile is
    /// the resident one, also clear the in-memory state so nothing lingers for re-push.
    func deleteProfileFiles(forProfileId profileId: String) {
        let fm = FileManager.default
        let am = Self.actionMapFileURL(forProfile: profileId)
        try? fm.removeItem(at: am)
        try? fm.removeItem(at: am.appendingPathExtension("bak"))
        try? fm.removeItem(at: Self.completionOutboxFileURL(forProfile: profileId))
        // The Pro delta cursor, stored and still pending: a profile recreated with the same id must start with a full
        // pull (no `?since=`), since the server never re-serves rows before an echoed cursor. Removed, never zeroed.
        UserDefaults.standard.removeObject(forKey: Self.cursorTokenKey(profileId: profileId))
        if pendingCursorToken?.profileId == profileId { pendingCursorToken = nil }
        if withheldStreak?.profileId == profileId { withheldStreak = nil }
        // A window already captured by a suspended orchestrator must not write the key back (`mayCommit`).
        cursorGenerations[profileId, default: 0] += 1
        // The one-time hidden re-read's flag, resume point and binding: a profile recreated with the same id starts with no cursor,
        // so `planHiddenReread` marks it done again on its first sync.
        UserDefaults.standard.removeObject(forKey: Self.hiddenRereadDoneKeyPrefix + profileId)
        UserDefaults.standard.removeObject(forKey: Self.hiddenRereadCursorKeyPrefix + profileId)
        UserDefaults.standard.removeObject(forKey: Self.hiddenRereadBindingKeyPrefix + profileId)
        if profileId == effectiveProfileId {
            actionMap.removeAll()
            conflictCounts.removeAll()
            completionOutbox.removeAll()
        }
        logger.info("Deleted episode-action files for profile \(profileId)")
    }

    /// Persist action map to a dedicated JSON file.
    /// Uses atomic writes to prevent partial-write corruption.
    func persistActionMap() {
        actionMapPersistCount += 1
        do {
            let data = try JSONEncoder().encode(actionMap)
            let fileURL = currentActionMapFileURL
            // Ensure directory exists
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            // Create .bak from existing file before overwriting
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let bakURL = fileURL.appendingPathExtension("bak")
                try? FileManager.default.removeItem(at: bakURL)
                try? FileManager.default.copyItem(at: fileURL, to: bakURL)
            }
            try data.write(to: fileURL, options: .atomic)
            actionMapPersistOwed = false
        } catch {
            logger.error("Failed to persist action map to file: \(error.localizedDescription)")
        }
    }
    
    /// Test-only: override lastActionMapPersistTime to simulate time passing.
    func testOverrideLastActionMapPersistTime(_ date: Date) {
        lastActionMapPersistTime = date
    }
    
    /// Replace the entire action map and persist (used by pruning).
    func replaceActionMap(_ newMap: [String: EpisodeAction]) {
        actionMap = newMap
        persistActionMap()
    }
    
    /// Clear the action map and conflict counts (used during Force Pull).
    func clearActionMapAndConflicts() {
        actionMap.removeAll()
        conflictCounts.removeAll()
        persistActionMap()
        persistConflictCounts()
    }
    
    // MARK: - Conflict Count Tracking
    
    /// Load conflict counts from UserDefaults.
    func loadConflictCounts() {
        if let data = UserDefaults.standard.data(forKey: "syncConflictCounts"),
           let decoded = try? JSONDecoder().decode([String: Int].self, from: data) {
            conflictCounts = decoded
        }
    }
    
    @discardableResult
    /// Bump the in-memory occurrence counter. Flushing is the enclosing operation's
    /// job — see `persistConflictCountsIfNeeded()`.
    private func incrementConflictCount(for guid: String) -> Int {
        let count = (conflictCounts[guid] ?? 0) + 1
        conflictCounts[guid] = count
        conflictCountsDirty = true
        return count
    }

    /// Flush the occurrence counters once per operation.
    ///
    /// Every increment used to JSON-encode the whole dictionary and write it to
    /// `UserDefaults`, and all three call sites sit inside loops that run once per
    /// conflicting action or episode. A pull producing N conflicts therefore did N
    /// encodes of an N-entry dictionary — quadratic, on the MainActor, and after the
    /// lookups were made O(1) it was what remained of the cost of a large first sync.
    private func persistConflictCountsIfNeeded() {
        guard conflictCountsDirty else { return }
        conflictCountsDirty = false
        persistConflictCounts()
    }
    
    private func clearConflictCount(for guid: String) {
        conflictCounts.removeValue(forKey: guid)
        persistConflictCounts()
    }
    
    /// Set by `incrementConflictCount`, cleared by the flush.
    private var conflictCountsDirty = false

    private func persistConflictCounts() {
        if let data = try? JSONEncoder().encode(conflictCounts) {
            UserDefaults.standard.set(data, forKey: "syncConflictCounts")
        }
    }
    
    // MARK: - Hidden Episodes Store
    
    /// Set of episode GUIDs that the user has hidden.
    ///
    /// This is the sole source of truth for hidden-ness. Hidden episodes carry
    /// no played state of their own — shelving an episode says nothing about
    /// whether it was listened to, and the two are filtered independently
    /// (`EpisodeVisibility`).
    ///
    /// Held in an `@Observable` box rather than inline, so that hiding an
    /// episode invalidates the views filtering on it. See `HiddenEpisodesStore`
    /// for why the box is a separate type — and mutate through it directly
    /// (`hiddenStore.guids.insert`) rather than through this projection, which
    /// would copy the set on every change.
    /// Called once per applied batch of hidden-state changes, after the set has
    /// been updated and persisted.
    ///
    /// SwiftUI needs nothing here — it observes `HiddenEpisodesStore` directly.
    /// This exists for the two surfaces Observation cannot reach: CarPlay, which
    /// rebuilds off `audioManager.onQueueChanged` and the playback handler, and
    /// the Watch, which is only pushed to on library sync or when it asks. Both
    /// filter hidden episodes out correctly when they DO rebuild; neither had
    /// any way to learn that it should.
    ///
    /// Hung on `applyHiddenChanges` rather than on the `PodcastManager` entry
    /// points because this is the one choke point every hide funnels through —
    /// including the two `ProSyncOrchestrator` ingest sites, i.e. a hide made on
    /// another device, which is precisely when the car is the screen in use.
    ///
    /// Once per BATCH, never per change: the first-subscribe sweep shelves
    /// hundreds of episodes in a single call, and a per-episode announcement
    /// would put that many WatchConnectivity sends behind one user action.
    var onHiddenChanged: (() -> Void)?

    private let hiddenStore = HiddenEpisodesStore()

    var hiddenEpisodeGuids: Set<String> { hiddenStore.guids }

    /// Check if an episode is hidden.
    func isHidden(guid: String) -> Bool {
        hiddenEpisodeGuids.contains(guid)
    }

    // MARK: - Favorites

    /// Called once per applied batch of favorite-state changes, after the set
    /// has been updated and persisted. Same contract as `onHiddenChanged`: for
    /// the surfaces Observation cannot reach, and once per BATCH, never per
    /// change.
    var onFavoriteChanged: (() -> Void)?

    /// Held in an `@Observable` box for the same reason `hiddenStore` is — see
    /// `FavoriteEpisodesStore`. Mutate through it directly
    /// (`favoriteStore.guids.insert`) rather than through the projection below,
    /// which would copy the set on every change.
    private let favoriteStore = FavoriteEpisodesStore()

    var favoriteEpisodeGuids: Set<String> { favoriteStore.guids }

    /// What each star remembers about its episode, keyed like `favoriteEpisodeGuids`.
    var favoriteSnapshots: [String: FavoriteEpisodeSnapshot] { favoriteStore.snapshots }

    func favoriteSnapshot(guid: String) -> FavoriteEpisodeSnapshot? {
        favoriteStore.snapshots[guid]
    }

    /// Check if an episode is favorited. The single funnel every reader goes
    /// through — the row star, the Favorites tab, the Home section and the
    /// Library chip — so one tracked property invalidates all of them.
    func isFavorite(guid: String) -> Bool {
        favoriteEpisodeGuids.contains(guid)
    }

    /// Star or unstar an episode.
    ///
    /// Touches favorited-ness and nothing else: not played state, not hidden
    /// state. Those are independent axes, and the whole reason this state lives
    /// in its own store is that one write must not carry three jobs.
    ///
    /// Note: does NOT save. Callers are responsible for `modelContext.safeSave()`.
    /// For batches use `applyFavoriteChanges(_:)`, which handles health check +
    /// save once for the whole batch.
    func setFavorite(guid: String, favorited: Bool, snapshot: FavoriteEpisodeSnapshot? = nil) {
        if favorited {
            favoriteStore.guids.insert(guid)
            // Merged, never replaced: a bare server star must not blank what is known.
            if let snapshot {
                let merged = (favoriteStore.snapshots[guid] ?? FavoriteEpisodeSnapshot()).merged(with: snapshot)
                if favoriteStore.snapshots[guid] != merged {
                    favoriteStore.snapshots[guid] = merged
                }
            }
        } else {
            favoriteStore.guids.remove(guid)
            // A snapshot only describes a star; with the star gone it describes nothing.
            if favoriteStore.snapshots[guid] != nil {
                favoriteStore.snapshots.removeValue(forKey: guid)
            }
        }
    }

    /// Refresh the snapshots of starred episodes from their live `Episode` rows.
    ///
    /// This is what protects stars made before snapshots existed: each one is described
    /// from its `Episode` while that row still exists, so the Favorites list can still
    /// draw it after the feed prunes it or the show is unsubscribed. The feed's current
    /// metadata wins over what the star remembered, field by field.
    ///
    /// Episodes that are not starred are ignored — this never creates a star. Persists
    /// once, and only if something changed; UserDefaults only, no SQLite write.
    ///
    /// - Returns: whether any snapshot changed.
    @discardableResult
    func backfillFavoriteSnapshots(from episodes: [Episode]) -> Bool {
        var changed = 0
        for episode in episodes where episode.modelContext != nil && !episode.isDeleted {
            let guid = episode.guid
            guard favoriteStore.guids.contains(guid) else { continue }
            let live = FavoriteEpisodeSnapshot(episode: episode)
            let merged = (favoriteStore.snapshots[guid] ?? FavoriteEpisodeSnapshot()).merged(with: live)
            guard favoriteStore.snapshots[guid] != merged else { continue }
            favoriteStore.snapshots[guid] = merged
            changed += 1
        }
        guard changed > 0 else { return false }
        persistFavoriteGuids()
        logger.info("Favorite snapshots: backfilled \(changed) star(s) from their live episodes")
        return true
    }

    /// The key a server favorite change should land on.
    ///
    /// `parseRecentResponse` keys a row `episodeGuid ?? episodeUrl`, and a star made by
    /// `POST /episodes/favorite` — including this device's own — creates a row with no
    /// GUID, so it comes back keyed by its audio URL. Stored raw, that echo was a second
    /// star under a different key (invisible before snapshots, a duplicate fallback row after)
    /// and an unstar from web never reached the GUID-keyed star at all.
    ///
    /// The ladder, cheapest first and exact at every step:
    /// 1. the key is already a star;
    /// 2. a star remembers this audio URL (in memory — no fetch);
    /// 3. for a STAR only, a local episode with this audio URL (one bounded fetch). Unstar
    ///    rows skip it: every Pro row carries `favorited`, almost all of them `false`, and a
    ///    fetch per row would be a full-table scan per row per sync. Step 2 covers every
    ///    star that could be cleared, because the backfill records each one's URL.
    /// Nothing resolves → the raw key, so a star for an episode this device never fetched
    /// still lands.
    ///
    /// **Steps 2 and 3 map only on EXACTLY ONE candidate.** Two `Episode` rows can share an
    /// audio URL — a re-published or duplicated feed item, two shows syndicating one file —
    /// so "the first match" can be a different episode than the one the user starred. Both
    /// steps are scoped to the row's own show when it is known (`podcastUrl`), which is what
    /// tells the two apart; with no show, or two candidates even within it, nothing is
    /// mapped and the change keeps its URL key. A URL-keyed star still lands and draws as a
    /// fallback row — recoverable, where starring the wrong episode is not.
    private func canonicalFavoriteKey(for key: String, favorited: Bool, podcastUrl: String?) -> String {
        if favoriteStore.guids.contains(key) { return key }

        // A remembered show that differs from the row's rules a star out; an unknown one
        // on either side leaves it in, and the exactly-one rule decides.
        let remembered = favoriteStore.snapshots.filter { entry in
            guard entry.value.episodeUrl == key else { return false }
            guard let podcastUrl, let own = entry.value.podcastUrl else { return true }
            return own == podcastUrl
        }
        if remembered.count == 1, let only = remembered.first { return only.key }
        if remembered.count > 1 {
            logger.info("applyFavoriteChanges: \(remembered.count) stars remember \(key, privacy: .public) (show: \(podcastUrl ?? "unknown", privacy: .public)) — ambiguous, left URL-keyed")
            return key
        }

        guard favorited, key.contains("://") else { return key }
        var descriptor: FetchDescriptor<Episode>
        if let podcastUrl {
            descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> {
                $0.audioUrl == key && $0.podcast?.url == podcastUrl
            })
        } else {
            descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> { $0.audioUrl == key })
        }
        // Two is enough to tell "one" from "more than one".
        descriptor.fetchLimit = 2
        let candidates = ((try? modelContext.fetch(descriptor)) ?? [])
            .filter { $0.modelContext != nil && !$0.isDeleted }
        if candidates.count == 1, let only = candidates.first { return only.guid }
        if candidates.count > 1 {
            logger.info("applyFavoriteChanges: several episodes share \(key, privacy: .public) (show: \(podcastUrl ?? "unknown", privacy: .public)) — ambiguous, left URL-keyed")
        }
        return key
    }

    /// Batch-apply favorite state changes with a single health check and save.
    ///
    /// Mirrors `applyHiddenChanges`, including its cancellation gate: a
    /// cancelled sync must not open the write probe or save, or the write can
    /// straddle suspension and take a 0xDEAD10CC kill. In-memory state is
    /// persisted to UserDefaults regardless and re-saved on the next sync.
    ///
    /// - Returns: whether the batch was durably saved to SwiftData. `true`
    ///   for an empty batch (nothing to persist). `false` when cancelled or the
    ///   store health probe failed — the in-memory mutation above still happened,
    ///   but a caller deciding whether to commit the `/playback/recent` delta
    ///   cursor for this window MUST treat that as "not applied": the mutation
    ///   dies with the process if it is never saved, while the cursor commit is
    ///   durable UserDefaults the instant it runs. Committing the cursor for a
    ///   window whose apply returned `false` is exactly the data-loss shape this guards against.
    @discardableResult
    func applyFavoriteChanges(_ changes: [FavoriteStateChange], origin: ApplyOrigin) -> Bool {
        guard !changes.isEmpty else { return true }

        // Skip any guid with a local favorite/unfavorite push still pending
        // confirmation — same reachable shape as `applyHiddenChanges`'s guard,
        // on the star-then-play axis instead of unhide-then-play. Server deltas only,
        // for the same reason: `toggleFavorite` routes its own change through here.
        // A server delta may name a star by its audio URL; land it on the key this device
        // keeps it under BEFORE the pending-push check, which is keyed the same way.
        let keyed: [FavoriteStateChange] = origin == .serverDelta
            ? changes.map { change in
                let key = canonicalFavoriteKey(for: change.guid, favorited: change.favorited,
                                               podcastUrl: change.podcastUrl ?? change.snapshot?.podcastUrl)
                guard key != change.guid else { return change }
                logger.debug("applyFavoriteChanges: server key \(change.guid) resolved to local \(key)")
                return FavoriteStateChange(guid: key, favorited: change.favorited,
                                           snapshot: change.snapshot, podcastUrl: change.podcastUrl)
            }
            : changes
        let pendingPushes = origin == .serverDelta ? pendingFavoriteGuids() : []
        let toApply = keyed.filter { !pendingPushes.contains($0.guid) }
        if toApply.count < keyed.count {
            logger.info("applyFavoriteChanges: skipped \(keyed.count - toApply.count) change(s) with a pending local push")
        }
        guard !toApply.isEmpty else { return true }

        for change in toApply {
            setFavorite(guid: change.guid, favorited: change.favorited, snapshot: change.snapshot)
        }
        defer { onFavoriteChanged?() }

        let persisted: Bool
        if Task.isCancelled {
            logger.info("applyFavoriteChanges cancelled — skipping probe + save (\(toApply.count) changes kept in memory)")
            persisted = false
        } else if storeHealthCheck() {
            persisted = modelContext.safeSave()
        } else {
            logger.info("applyFavoriteChanges: store unhealthy — skipping save (\(toApply.count) changes kept in memory)")
            persisted = false
        }

        persistFavoriteGuids()
        return persisted
    }

    /// Load favorited GUIDs from UserDefaults.
    ///
    /// Called once at launch from `YourPodsApp`, beside `loadHiddenGuids()`.
    /// That call site is the whole feature, not belt-and-braces: `loadHiddenGuids`
    /// shipped with no caller at all for months, so every hidden episode came
    /// back at the next launch. Restoring in `YourPodsApp` rather than in this
    /// service's `init` is also deliberate — a service-init restore reads real
    /// UserDefaults from inside tests and pollutes them.
    /// `FavoriteStateObservationTests` pins the call site.
    func loadFavoriteGuids() {
        let defaults = UserDefaults.standard
        guard let decoded = FavoriteEpisodesPersistence.decode(
            guidsData: defaults.data(forKey: FavoriteEpisodesPersistence.guidsKey),
            snapshotsData: defaults.data(forKey: FavoriteEpisodesPersistence.snapshotsKey)
        ) else {
            return
        }
        favoriteStore.guids = decoded.guids
        favoriteStore.snapshots = decoded.snapshots
    }

    /// Persist favorited GUIDs (and what each star remembers) to UserDefaults.
    func persistFavoriteGuids() {
        guard let encoded = FavoriteEpisodesPersistence.encode(
            guids: favoriteStore.guids, snapshots: favoriteStore.snapshots
        ) else {
            logger.error("persistFavoriteGuids: encode failed — favorites kept in memory only")
            return
        }
        UserDefaults.standard.set(encoded.guidsData, forKey: FavoriteEpisodesPersistence.guidsKey)
        UserDefaults.standard.set(encoded.snapshotsData, forKey: FavoriteEpisodesPersistence.snapshotsKey)
    }
    
    /// Find the episode a side-channel change names.
    ///
    /// `parseRecentResponse` keys the completed / uncompleted / hidden channels as
    /// `episodeGuid ?? episodeUrl`, so the key is an **audio URL** for any row the server
    /// holds without a GUID — which is what web and the gPodder bridge write. Matching
    /// those against local GUIDs never succeeds, so those changes were dropped 100% of the
    /// time while the server counted them delivered.
    ///
    /// The ladder is the one every other resolver here uses, in the same order:
    ///
    /// 1. exact GUID — the common case, and the only one before this;
    /// 2. case-folded GUID — RFC 4122 says UUIDs are case-insensitive and some servers
    ///    return them in a different case than the feed wrote them;
    /// 3. audio URL — the documented fallback key.
    ///
    /// Exact and whole-value at every step. Widening matching is not the same as guessing:
    /// a key that names nothing must still change nothing.
    ///
    /// One key, so the bounded `resolveEpisode(guid:audioUrlFallback:)`: capped predicate fetches, never a walk of
    /// `subscriptions × podcast.episodes` on the main actor (`MainActorLibraryTraversalGuardTests`). A whole pulled
    /// window goes through `episodesForSideChannelKeys(_:)` instead.
    private func episodeForSideChannelKey(_ key: String) -> Episode? {
        resolveEpisode(guid: key, audioUrlFallback: nil, tie: .firstSubscribed)?.episode
    }

    /// `episodeForSideChannelKey(_:)` for a whole window of keys: one fetch for the exact GUIDs, one for the audio URLs
    /// of the misses, then the case-folded rung per key still unresolved. A key that names nothing is absent.
    ///
    /// One difference from the walk this replaced: the URL rung runs before the case-folded one, so the URL-keyed rows
    /// web and the bridge write do not each pay a `localizedStandardContains` scan. That reorders only a key that is one
    /// show's exact audio URL and another show's case-variant GUID.
    ///
    /// A key two subscribed shows share resolves, on every rung, to the FIRST subscribed, as the walk did
    /// (`SubscriptionTie.firstSubscribed`): shared GUIDs are real, and last-wins would move the older show's played and
    /// hidden history onto a show subscribed later.
    func episodesForSideChannelKeys(_ keys: Set<String>) -> [String: Episode] {
        let keys = keys.filter { !$0.isEmpty }
        guard !keys.isEmpty else { return [:] }
        guard var resolved = subscribedEpisodes(forGuids: keys, tie: .firstSubscribed) else {
            // The batched fetch threw: resolve each key on its own bounded ladder rather than drop the window.
            return keys.reduce(into: [:]) { $0[$1] = episodeForSideChannelKey($1) }
        }
        var missing = keys.subtracting(resolved.keys)
        if !missing.isEmpty {
            if let byUrl = subscribedEpisodes(forAudioUrls: missing, tie: .firstSubscribed) {
                resolved.merge(byUrl) { current, _ in current }
            } else {
                for key in missing { resolved[key] = subscribedEpisode(audioUrl: key, tie: .firstSubscribed) }
            }
            missing.subtract(resolved.keys)
        }
        for key in missing { resolved[key] = subscribedEpisode(caseInsensitiveGuid: key, tie: .firstSubscribed) }
        return resolved
    }

    /// Mark an episode as hidden or unhidden.
    ///
    /// Adds the episode's GUID to `hiddenEpisodeGuids`, or removes it. Played
    /// state is not touched in either direction — see the comment in the body
    /// for what this used to do and why it stopped.
    ///
    /// Note: This method does NOT save. Callers are responsible for calling
    /// `modelContext.safeSave()` after mutations. For batch operations, use
    /// `applyHiddenChanges(_:)` which handles health check + save.
    func setHidden(guid: String, hidden: Bool) {
        setHidden(guid: guid, hidden: hidden, resolved: episodeForSideChannelKey(guid))
    }

    /// `setHidden(guid:hidden:)` with the episode already resolved (`nil`: the key names no local episode), for a batch
    /// that resolved its keys in one go.
    private func setHidden(guid: String, hidden: Bool, resolved: Episode?) {

        // Normalize to the episode's own guid. The server may key a hidden row
        // by audio URL when it holds no guid for the episode, and `isHidden` is
        // only ever asked about real guids — so storing the raw key left such a
        // row invisible to every reader and impossible to un-hide from the UI.
        // Falls back to the raw key when nothing resolves, so a hide for an
        // episode this device has not fetched yet still lands.
        let key = resolved?.guid ?? guid

        if hidden {
            hiddenStore.guids.insert(key)
        } else {
            hiddenStore.guids.remove(key)
            // Also drop the un-normalized form, so a row banked under an audio
            // URL by an older build is genuinely cleared rather than resurrected.
            if key != guid { hiddenStore.guids.remove(guid) }
        }

        // Deliberately does NOT touch `Episode.isPlayed`.
        //
        // It used to: hiding wrote `isPlayed = true` and unhiding wrote `false`,
        // so hidden-ness was expressed as played-ness. That is what reported a
        // freshly added 360-episode subscription as "357 played" — the
        // on-by-default first-subscribe sweep (`PodcastManager
        // .autoHideOldEpisodes`) shelves everything past the newest few, and
        // every one of those shelved episodes was written to disk as listened
        // to. It also meant unhiding erased a genuine play, and that a server
        // `hidden: false` row could clear played state it knew nothing about.
        //
        // Hidden-ness lives here, in `hiddenEpisodeGuids`, and every reader
        // consults it directly (`EpisodeVisibility`, `EpisodeFilterPredicate`).
        // Nothing needs the played flag to stand in for it.
    }
    
    /// Who is asking for this change to be applied.
    ///
    /// Deliberately has NO default value. The pending-push guard must fire for a server
    /// delta and must NOT fire for the user's own tap, and those two callers share this
    /// one entry point — so every call site is required to say which it is rather than
    /// inheriting an answer. Defaulting it either way silently reintroduces one of the
    /// two bugs, and the Full suite caught exactly that: the guard blocked the user.
    enum ApplyOrigin {
        /// A `/playback/recent` delta. Subject to the pending-push guard.
        case serverDelta
        /// The user acted on this device — a tap, a bulk action, an auto-hide sweep.
        /// Never filtered: this call IS the local intent, not something that could
        /// revert one.
        case localUserAction
    }

    /// Batch-apply hidden state changes with a single health check and save.
    ///
    /// Replaces the per-change setHidden + safeSave loop in ProSyncOrchestrator
    /// to prevent N rawWriteProbe opens during sync.
    ///
    /// - Parameter holdingWrite: an import's sweep. The hides apply in memory, and the hidden-set write and
    ///   `onHiddenChanged` wait for `heldSweepsPerWrite` sweeps or `writeHeldPendingHiddenPushes()`.
    /// - Returns: whether the batch was durably saved to SwiftData — see
    ///   `applyFavoriteChanges` for the full rationale. `true` for an empty batch, `false` for a held one.
    @discardableResult
    func applyHiddenChanges(_ changes: [HiddenStateChange], origin: ApplyOrigin, holdingWrite: Bool = false) -> Bool {
        guard !changes.isEmpty else { return true }

        // Skip any guid with a local hide/unhide push still pending
        // confirmation. Without this, a server echo of the state that push is
        // trying to overwrite reverts it mid-cycle — the reachable shape is
        // unhide-then-play: `unhideEpisodes` chunks at 200, a mid-batch failure
        // leaves some rows `hidden=true` server-side, and the very next
        // `/playback/recent` pull (this method) re-applies that stale `true`
        // over the local unhide, hiding the episode while it plays. Mirrors the
        // completion outbox's `pendingCompletionGuids()` guard below.
        // ...but ONLY for a server delta. `toggleHidden` applies the user's own change
        // through this same method BEFORE recording its pending push, so a guid left
        // pending by an earlier failed push would make the user's next tap a silent
        // no-op — hiding would stop working for that episode entirely, which is worse
        // than the revert this guard exists to prevent.
        //
        // A pulled row is matched on the episode it resolves to and on the URL the push sent, never on its raw key
        // alone: the server keys the row by `episodeUrl`, and a row a hide created carries no guid, so its change
        // arrives keyed by that URL while the push is pending under the episode's guid.
        //
        // The episodes are resolved once, for the changes that will be applied. Only when something is owed are all of
        // them resolved first, since the guard needs the episode each row belongs to; with nothing owed it filters
        // nothing and resolves nothing of its own.
        let owed = origin == .serverDelta ? owedHiddenPushes() : nil
        let resolved: [String: Episode]
        let toApply: [HiddenStateChange]
        if let owed, !owed.guids.isEmpty {
            resolved = episodesForSideChannelKeys(Set(changes.map(\.guid)))
            toApply = changes.filter { !owed.covers($0, resolvedGuid: resolved[$0.guid]?.guid) }
            if toApply.count < changes.count {
                logger.info("applyHiddenChanges: skipped \(changes.count - toApply.count) change(s) with a pending local push")
            }
            guard !toApply.isEmpty else { return true }
        } else {
            toApply = changes
            resolved = episodesForSideChannelKeys(Set(changes.map(\.guid)))
        }
        // A hidden re-read in progress must know which episodes were written here after its page was requested.
        if origin == .localUserAction { noteLocalHiddenWrites(toApply, resolved: resolved) }

        // Apply all in-memory mutations first
        for change in toApply {
            setHidden(guid: change.guid, hidden: change.hidden, resolved: resolved[change.guid])
        }
        if holdingWrite {
            heldHiddenSetSweeps += 1
            if heldHiddenSetSweeps >= Self.heldSweepsPerWrite { writeHeldHiddenSet() }
            return false
        }
        return persistAppliedHiddenChanges(count: toApply.count, caller: "applyHiddenChanges")
    }

    /// The write half of a hidden apply, after the hidden set changed in memory: one health check and save for the
    /// batch, the hidden set to UserDefaults, then `onHiddenChanged`. Shared by `applyHiddenChanges` and the re-read's
    /// `applyHiddenRereadChunk`.
    /// - Returns: whether the batch was durably saved.
    private func persistAppliedHiddenChanges(count: Int, caller: String) -> Bool {
        heldHiddenSetSweeps = 0    // the write below carries every held sweep's hides
        defer { onHiddenChanged?() }

        // Cancellation gate: a cancelled sync must not open the write probe
        // or save (suspension-kill windows). The in-memory hidden state above
        // is persisted to UserDefaults below and re-saved on the next sync.
        let persisted: Bool
        if Task.isCancelled {
            logger.info("\(caller, privacy: .public) cancelled — skipping probe + save (\(count) changes kept in memory)")
            persisted = false
        } else if storeHealthCheck() {
            // Single health check + save for the entire batch
            persisted = modelContext.safeSave()
        } else {
            logger.info("\(caller, privacy: .public): store unhealthy — skipping save (\(count) changes kept in memory)")
            persisted = false
        }

        persistHiddenGuids()
        return persisted
    }

    /// Batch-apply completed (finished) state changes with a single health check
    /// and save. Mirrors `applyHiddenChanges`: marks each episode `isPlayed = true`
    /// directly (no outbound `EpisodeAction`, so no echo back to the server).
    ///
    /// This honors the server's authoritative `completed` flag for cross-device
    /// completion, so a finished-on-web episode is reliably cleared from the iOS
    /// now-playing mini player instead of depending on the position heuristic.
    /// - Returns: whether the batch was durably saved to SwiftData.
    ///   `true` for an empty batch. `false` when cancelled or the store health
    ///   probe failed. **This is the return value the delta cursor commit must
    ///   gate on** — see `ProSyncOrchestrator`'s `applyPulledWindowAndCommitCursor`.
    ///   The old code committed the cursor unconditionally right after this call
    ///   returned `Void`; a `Task.isCancelled` guard placed *before* the commit
    ///   is not equivalent, because cancellation can land during the
    ///   `drainCompletionOutbox` await between this call and the commit — the
    ///   guard would then be checking a flag that was still `false` when it ran.
    ///   A `Bool` computed at the moment the save was (or was not) attempted has
    ///   no such window.
    // MARK: - Local relistens (Pro)

    private struct LocalRelisten {
        let noted: Date
        var confirmed: Date?
    }

    /// Relistens made on this device, keyed by guid and by lowercased audio URL. In memory:
    /// they only have to outlive the few pulls in flight around them.
    private var localRelistens: [String: LocalRelisten] = [:]

    private func relistenKeys(guid: String, audioUrl: String?) -> [String] {
        [guid, guid.lowercased(), audioUrl?.lowercased()].compactMap { $0 }.filter { !$0.isEmpty }
    }

    private func localRelisten(guid: String, audioUrl: String?) -> LocalRelisten? {
        let cutoff = Date().addingTimeInterval(-SyncThresholds.relistenIntentWindowSeconds)
        return relistenKeys(guid: guid, audioUrl: audioUrl)
            .compactMap { localRelistens[$0] }
            .filter { $0.noted > cutoff }
            .max { $0.noted < $1.noted }
    }

    /// Whether the listener chose, on this device within `SyncThresholds.relistenIntentWindowSeconds`, to
    /// hear this played episode again. In memory only: it does not survive a relaunch.
    func hasRecentLocalRelisten(guid: String, audioUrl: String?) -> Bool {
        localRelisten(guid: guid, audioUrl: audioUrl) != nil
    }

    /// Record, at the tap, that the listener chose to hear a played episode again (Play on
    /// it, Mark Unplayed, re-adding it). Synchronous, before any server call.
    func noteLocalRelisten(guid: String, audioUrl: String?) {
        let entry = LocalRelisten(noted: Date(), confirmed: nil)
        for key in relistenKeys(guid: guid, audioUrl: audioUrl) { localRelistens[key] = entry }
    }

    /// Withdraws a relisten noted for a write that will never land: a playlist add dropped before it was sent (its row left Up
    /// Next, the episode was marked played, the account changed, the lane drained) or given up on. A pulled window then
    /// applies to the episode again.
    func forgetLocalRelisten(guid: String, audioUrl: String?) {
        for key in relistenKeys(guid: guid, audioUrl: audioUrl) { localRelistens[key] = nil }
    }

    /// The relisten's `/playback/uncomplete` or `/queue/add` succeeded: the server knows.
    func confirmLocalRelisten(guid: String, audioUrl: String?) {
        let now = Date()
        for key in relistenKeys(guid: guid, audioUrl: audioUrl) where localRelistens[key] != nil {
            localRelistens[key]?.confirmed = now
        }
    }

    /// Whether a pulled `completed:true` for this episode is older than the listener's
    /// relisten: the window was read before the server had confirmed it (or before it was
    /// made), so it cannot speak for what the listener chose since. A relisten confirmed
    /// BEFORE the pull started is not superseding — a completion then is a genuine newer
    /// finish. `pulledAt` nil (unknown) takes the conservative side.
    func relistenSupersedesWindow(guid: String, audioUrl: String?, pulledAt: Date?) -> Bool {
        guard let relisten = localRelisten(guid: guid, audioUrl: audioUrl) else { return false }
        guard let pulledAt, let confirmed = relisten.confirmed else { return true }
        return confirmed > pulledAt
    }

    /// Apply the last pull's completes, then un-completes, to Up Next and to a played
    /// current item — right after the launch and episode-change pulls, before any feed
    /// refresh. Pro and free Sync only.
    ///
    /// Bounded: only the rows passed in, each through the bounded resolver. Never commits
    /// the cursor (Step 5e re-applies the whole window and commits), never applies a
    /// completion to the current item, and never overrides a local relisten the window
    /// predates. Completes then un-completes, the order Step 5e uses.
    /// - Returns: how many episodes changed.
    @discardableResult
    func applyStagedPlayedState(forQueueItems items: [QueueItem], currentItem: QueueItem?) -> Int {
        applyStagedPlayedState(window: lastPulledWindow, forQueueItems: items, currentItem: currentItem)
    }

    /// The same, for a window the caller captured — the Pro full sync applies it before the
    /// feed refresh and the rest of it after.
    @discardableResult
    func applyStagedPlayedState(window: PulledWindow, forQueueItems queueItems: [QueueItem], currentItem: QueueItem?) -> Int {
        guard completionIsServerAuthoritative else { return 0 }
        let completes = window.completed
        let uncompletes = window.uncompleted
        guard !completes.isEmpty || !uncompletes.isEmpty else { return 0 }
        // Episode rows only: a clip row names its episode's audio URL, which would resolve the episode and
        // mark it played (or unplayed) for a row that is not the episode.
        let items = queueItems.filter { !$0.isClipRow }
        if items.count < queueItems.count {
            logger.info("⟦CLIPROW⟧ applyStagedPlayedState: skipped \(queueItems.count - items.count) clip rows")
        }

        func keySet(_ guids: [String]) -> Set<String> { Set(guids.flatMap { [$0, $0.lowercased()] }) }
        func matches(_ item: QueueItem, _ keys: Set<String>) -> Bool {
            [item.id, item.id.lowercased(), item.audioUrl, item.audioUrl.lowercased()].contains { keys.contains($0) }
        }

        var changed = 0
        let completeKeys = keySet(completes.map(\.guid))
        let owed = pendingUncompleteGuids()
        for item in items where matches(item, completeKeys) {
            guard !owed.contains(item.id), !owed.contains(item.audioUrl) else {
                logger.info("Staged apply: kept \(item.title) unplayed — its un-complete is still owed to the server")
                continue
            }
            if relistenSupersedesWindow(guid: item.id, audioUrl: item.audioUrl, pulledAt: window.pulledAt) {
                logger.info("Staged apply: kept \(item.title) unplayed — a local relisten is newer than this window")
                continue
            }
            guard let episode = resolveEpisode(guid: item.id, audioUrlFallback: item.audioUrl)?.episode,
                  !episode.isPlayed else { continue }
            episode.markPlayedIfNeeded()
            changed += 1
        }

        let uncompleteKeys = keySet(uncompletes.map(\.guid))
        let pending = pendingCompletionGuids()
        for item in items + [currentItem].compactMap({ $0 }) where matches(item, uncompleteKeys) {
            guard !pending.contains(item.id), !pending.contains(item.audioUrl) else { continue }
            guard let episode = resolveEpisode(guid: item.id, audioUrlFallback: item.audioUrl)?.episode,
                  episode.isPlayed else { continue }
            episode.markUnplayedIfNeeded()
            changed += 1
        }

        guard changed > 0 else { return 0 }
        guard !Task.isCancelled, storeHealthCheck() else {
            logger.info("Staged apply: \(changed) change(s) kept in memory (cancelled or store unhealthy) — Step 5e re-applies")
            return changed
        }
        modelContext.safeSave()
        logger.info("Staged apply: \(changed) Up Next played-state change(s) from the pulled window")
        return changed
    }

    /// Step 5e's apply, skipping a completion a local relisten supersedes (see
    /// `relistenSupersedesWindow`). A skip is not a failure: the relisten's own server
    /// write lands after this window and leaves the server un-completed too.
    @discardableResult
    func applyCompletedChanges(_ changes: [CompletedStateChange], pulledAt: Date?) -> Bool {
        let undone = pendingUncompleteGuids()
        let applicable = changes.filter { change in
            if undone.contains(change.guid) {
                logger.info("Skipped pulled completion for \(change.guid, privacy: .public) — an undo's uncomplete is still to reach the server")
                return false
            }
            guard relistenSupersedesWindow(guid: change.guid, audioUrl: change.guid, pulledAt: pulledAt) else { return true }
            logger.info("Skipped pulled completion for \(change.guid, privacy: .public) — a local relisten is newer than this window")
            return false
        }
        return applyCompletedChanges(applicable, supersedingChecked: true)
    }

    /// Without a pull time: any recent unconfirmed relisten supersedes (the conservative side).
    @discardableResult
    func applyCompletedChanges(_ changes: [CompletedStateChange]) -> Bool {
        applyCompletedChanges(changes, pulledAt: nil)
    }

    private func applyCompletedChanges(_ changes: [CompletedStateChange], supersedingChecked: Bool) -> Bool {
        guard !changes.isEmpty else { return true }

        // Apply all in-memory mutations first: mark each episode played.
        // Direct mutation (like `setHidden`) — no outbound `EpisodeAction`, so
        // this never echoes back to the server (the server is the source of the
        // completion we're applying).
        let resolved = episodesForSideChannelKeys(Set(changes.map(\.guid)))
        for change in changes {
            resolved[change.guid]?.markPlayedIfNeeded()
        }

        // Cancellation gate: a cancelled sync must not open the write probe or
        // save (suspension-kill windows). The in-memory mutations above are
        // re-saved on the next sync if this one is cancelled.
        if Task.isCancelled {
            logger.info("applyCompletedChanges cancelled — skipping probe + save (\(changes.count) changes kept in memory)")
            return false
        } else if storeHealthCheck() {
            // Single health check + save for the entire batch
            return modelContext.safeSave()
        } else {
            logger.info("applyCompletedChanges: store unhealthy — skipping save (\(changes.count) changes kept in memory)")
            return false
        }
    }

    /// Apply authoritative server un-completes: mark each episode unplayed and reset
    /// its listen position so a re-add/relisten started on another device clears the
    /// played state here.
    ///
    /// Safety: Applying server `completed:false` is safe because the server NEVER
    /// spontaneously un-completes. Position pushes merge `completed` via GREATEST (stays
    /// true), and the only ways a stored `completed` flips true→false are (a) an explicit
    /// un-complete or (b) a `now_playing:true` push (another device started relistening) —
    /// both deliberate user intent, both bump `updated_at` so they appear in the delta.
    /// So `completed:false` in the delta is always authoritative.
    ///
    /// Guard: skips any guid present in the completion outbox (a locally just-finished
    /// episode whose `completed:true` push hasn't landed yet) so we don't revert it
    /// mid-cycle. The outbox is drained BEFORE this method is called by the orchestrator,
    /// so the pending-guid set is correct at call time.
    /// - Returns: whether the batch was durably saved to SwiftData — see
    ///   `applyCompletedChanges` for the full rationale. `true` for an empty batch.
    @discardableResult
    func applyUncompletedChanges(_ changes: [UncompletedStateChange]) -> Bool {
        guard !changes.isEmpty else { return true }

        let pending = pendingCompletionGuids()   // completion outbox
        let resolved = episodesForSideChannelKeys(Set(changes.map(\.guid).filter { !pending.contains($0) }))
        for change in changes where !pending.contains(change.guid) {
            resolved[change.guid]?.markUnplayedIfNeeded()
        }

        // Cancellation gate: a cancelled sync must not open the write probe or
        // save (suspension-kill windows). The in-memory mutations above are
        // re-applied on the next sync if this one is cancelled.
        if Task.isCancelled {
            logger.info("applyUncompletedChanges cancelled — skipping save; mutations re-applied next sync (\(changes.count) change(s))")
            return false
        } else if storeHealthCheck() {
            return modelContext.safeSave()
        } else {
            logger.info("applyUncompletedChanges: store unhealthy — skipping save (\(changes.count) change(s) kept in memory)")
            return false
        }
    }

    /// Returns the GUIDs of hidden episodes belonging to a specific podcast.
    func hiddenGuids(for podcast: Podcast) -> [String] {
        podcast.episodes
            .map(\.guid)
            .filter { hiddenEpisodeGuids.contains($0) }
    }
    
    /// Load hidden GUIDs from UserDefaults.
    ///
    /// Called once at launch from `YourPodsApp`, beside `loadActionMap()` — and
    /// that call is the whole feature, not belt-and-braces. This method existed
    /// from the start with no caller anywhere in the app: the set was written on
    /// every change and read never, so every hidden episode came back at the next
    /// launch. It went unnoticed for as long as hiding also wrote
    /// `Episode.isPlayed`, because SwiftData persisted that and the lists
    /// filtered on it — the model was carrying the state this set was supposed
    /// to carry. `HiddenStateObservationTests` pins the call site.
    func loadHiddenGuids() {
        guard let data = UserDefaults.standard.data(forKey: "hiddenEpisodeGuids"),
              let decoded = try? JSONDecoder().decode(Set<String>.self, from: data) else {
            return
        }
        hiddenStore.guids = decoded
    }
    
    /// Persist hidden GUIDs to UserDefaults.
    func persistHiddenGuids() {
        if let data = try? JSONEncoder().encode(hiddenEpisodeGuids) {
            UserDefaults.standard.set(data, forKey: "hiddenEpisodeGuids")
        }
    }

    // MARK: - Pending Hidden / Favorite Pushes
    //
    // `hideEpisodes`/`unhideEpisodes`/`toggleHidden`/`toggleFavorite` apply local
    // state immediately and push in a detached `Task {}` with a log-only catch —
    // there was no outbox, dirty set, or pending queue for this state anywhere,
    // in contrast with `pendingSubscriptionRemovals` (PodcastManager) and the
    // completion outbox above. A push that failed (offline, timeout, 5xx) was
    // simply gone: never retried, and the next `/playback/recent` delta would
    // apply the server's still-stale value right back over the local change
    // (guarded against above by `owedHiddenPushes()`/`pendingFavoriteGuids()`).
    //
    // Recorded at mutation time — BEFORE the network attempt — so a push that is
    // never even attempted (offline, or a paused YourPods profile) is exactly as
    // durable as one that is attempted and fails. Recorded only on a YourPods
    // profile, whose sync is the one that drains them
    // (`PodcastManager.activeProfileDrainsPendingPushes`): anywhere else nothing
    // would ever send or clear them. Cleared ONLY on a confirmed
    // 2xx. Read directly from UserDefaults on every call, like
    // `PodcastManager.pendingSubscriptionRemovals()` — no cached in-memory copy
    // to forget to load at launch, the exact failure mode `loadHiddenGuids`'
    // doc comment describes.

    /// A locally-initiated hide/unhide push waiting for server confirmation.
    struct PendingHiddenPush: Codable {
        let episodeUrl: String
        /// `nil` when the episode has no known podcast URL — such a push can
        /// only ever be an unhide (`unhideEpisodes` needs just the audio URL);
        /// a hide with no podcast URL is never recorded pending in the first
        /// place, since `ProHideEpisodeRequest.podcastUrl` is not optional.
        let podcastUrl: String?
        let hidden: Bool
    }

    /// A locally-initiated favorite/unfavorite push waiting for server confirmation.
    struct PendingFavoritePush: Codable {
        let episodeUrl: String
        let podcastUrl: String?
        let favorited: Bool
    }

    private static func pendingPushKeys(forProfile profileId: String) -> [String] {
        ["pendingHiddenPushes_\(profileId)", "pendingFavoritePushes_\(profileId)"]
    }
    private func pendingHiddenPushesKey() -> String { "pendingHiddenPushes_\(effectiveProfileId)" }
    private func pendingFavoritePushesKey() -> String { "pendingFavoritePushes_\(effectiveProfileId)" }

    /// Removes the pending hide and star pushes of a profile that is going away: nothing drains them, and a profile
    /// recreated with the same id would send them.
    ///
    /// Its owed un-completes (`pendingUncompletes_<id>`) stay: each is the listener's "Mark as Unplayed" with its own
    /// event time, the server merges `/playback/uncomplete` on that time, so a late replay cannot
    /// undo a newer finish, and dropping them loses the act.
    func removePendingPushes(forProfileId profileId: String) {
        if profileId == effectiveProfileId {
            heldHiddenPushes = []
            heldSweeps = 0
        }
        for key in Self.pendingPushKeys(forProfile: profileId) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// Removes the pending hide and star maps of every scope whose sync never drains them: each saved profile that
    /// isn't a YourPods one, and the profile-less scope. Until only a YourPods profile recorded them, every profile
    /// did, so elsewhere they only grew; a 26.9 import could leave megabytes on a Vault device, loaded at every launch.
    /// A YourPods profile's map stays, paused or not: its next sync sends it.
    static func removeUndrainedPendingPushes(savedProfiles: [ServerProfile], defaults: UserDefaults = .standard) {
        let scopes = savedProfiles.filter { $0.profileType != .yourpodsPro }.map(\.id) + ["global"]
        let keys = scopes.flatMap(pendingPushKeys(forProfile:)).filter { defaults.object(forKey: $0) != nil }
        guard !keys.isEmpty else { return }
        for key in keys { defaults.removeObject(forKey: key) }
        Logger(subsystem: "com.yourpods", category: "episodeActionSync")
            .info("Removed \(keys.count) pending hide/star map(s) that no sync drains")
    }

    /// Pending local hide/unhide pushes, keyed by the episode's guid. `applyHiddenChanges`'s pending guard reads them
    /// through `owedHiddenPushes()`, which matches a pulled row on that guid and on the `episodeUrl` each push sent.
    func pendingHiddenPushes() -> [String: PendingHiddenPush] {
        guard let data = UserDefaults.standard.data(forKey: pendingHiddenPushesKey()),
              let decoded = try? JSONDecoder().decode([String: PendingHiddenPush].self, from: data)
        else { return [:] }
        return decoded
    }

    /// GUIDs with a hide/unhide push still pending confirmation, held ones included: the guid half of
    /// `owedHiddenPushes()`, which is what the guard uses. Kept as a test seam.
    func pendingHiddenGuids() -> Set<String> { owedHiddenPushes().guids }

    /// The hides and unhides this device still owes the server, held ones included, as a pulled row is matched against
    /// them: by episode guid, and by the `episodeUrl` each push sends (the drain's request body), which is the key the
    /// server stores the row under, verbatim.
    struct OwedHiddenPushes {
        let guids: Set<String>
        let wireUrls: Set<String>

        /// Whether `change` is for an episode with a push still owed. `resolvedGuid` is the guid of the episode its key
        /// resolved to, when one did.
        func covers(_ change: HiddenStateChange, resolvedGuid: String?) -> Bool {
            if guids.isEmpty { return false }
            return guids.contains(change.guid) || resolvedGuid.map(guids.contains) == true
                || wireUrls.contains(change.episodeUrl ?? change.guid)
        }
    }

    func owedHiddenPushes() -> OwedHiddenPushes {
        let pending = pendingHiddenPushes()
        return OwedHiddenPushes(guids: Set(pending.keys).union(heldHiddenPushes.map(\.guid)),
                                wireUrls: Set(pending.values.map(\.episodeUrl)).union(heldHiddenPushes.map(\.episodeUrl)))
    }

    /// An import's sweep hides not yet in the pending map. The map is decoded and encoded whole on every write and
    /// grows by each show's hides, so a 200-show import spent seconds rewriting it once per show. They are written
    /// every `heldSweepsPerWrite` sweeps, at the end of the import, before a profile switch, before a drain, and with
    /// any other record (which keeps a later change to the same episode the one that stays).
    private var heldHiddenPushes: [(guid: String, episodeUrl: String, podcastUrl: String?, hidden: Bool)] = []
    private var heldSweeps = 0
    static let heldSweepsPerWrite = 25

    /// Holds one import sweep's hides for a later write, and writes them all once `heldSweepsPerWrite` sweeps are held.
    func holdPendingHiddenPushes(_ pushes: [(guid: String, episodeUrl: String, podcastUrl: String?, hidden: Bool)]) {
        guard !pushes.isEmpty else { return }
        heldHiddenPushes += pushes
        heldSweeps += 1
        if heldSweeps >= Self.heldSweepsPerWrite { writeHeldPendingHiddenPushes() }
    }

    /// Writes the held sweep hides to the resident profile's pending map, in one write, and the hidden set they joined.
    func writeHeldPendingHiddenPushes() {
        writeHeldHiddenSet()
        recordPendingHiddenPushes([])
    }

    /// Import sweeps whose hides are in `hiddenEpisodeGuids` but not yet in UserDefaults or announced. The set is encoded
    /// whole on every write, and `onHiddenChanged` sends the watch every episode, so an import did both once per show.
    private var heldHiddenSetSweeps = 0

    private func writeHeldHiddenSet() {
        guard heldHiddenSetSweeps > 0 else { return }
        heldHiddenSetSweeps = 0
        persistHiddenGuids()
        onHiddenChanged?()
    }

    /// Records a hide/unhide push as pending. Call BEFORE attempting the network
    /// push, so a push that never gets attempted at all is still tracked.
    func recordPendingHiddenPush(guid: String, episodeUrl: String, podcastUrl: String?, hidden: Bool) {
        recordPendingHiddenPushes([(guid: guid, episodeUrl: episodeUrl, podcastUrl: podcastUrl, hidden: hidden)])
    }

    /// `recordPendingHiddenPush` for many at once: one read and one write (an undo of a bulk action records every episode).
    /// Any held sweep hides are written first, in the same write.
    func recordPendingHiddenPushes(_ pushes: [(guid: String, episodeUrl: String, podcastUrl: String?, hidden: Bool)]) {
        let pushes = heldHiddenPushes + pushes
        heldHiddenPushes = []
        heldSweeps = 0
        guard !pushes.isEmpty else { return }
        var pending = pendingHiddenPushes()
        for push in pushes {
            pending[push.guid] = PendingHiddenPush(episodeUrl: push.episodeUrl, podcastUrl: push.podcastUrl, hidden: push.hidden)
        }
        savePendingHiddenPushes(pending)
    }

    /// `clearPendingHiddenPush` for many at once — call ONLY after a confirmed successful push.
    func clearPendingHiddenPushes(guids: [String]) {
        guard !guids.isEmpty else { return }
        var pending = pendingHiddenPushes()
        var changed = false
        for guid in guids where pending.removeValue(forKey: guid) != nil { changed = true }
        guard changed else { return }
        savePendingHiddenPushes(pending)
    }

    /// Clears a hide/unhide push — call ONLY after a confirmed successful push.
    func clearPendingHiddenPush(guid: String) {
        var pending = pendingHiddenPushes()
        guard pending.removeValue(forKey: guid) != nil else { return }
        savePendingHiddenPushes(pending)
    }

    private func savePendingHiddenPushes(_ pending: [String: PendingHiddenPush]) {
        guard let data = try? JSONEncoder().encode(pending) else { return }
        UserDefaults.standard.set(data, forKey: pendingHiddenPushesKey())
    }

    /// Pending local favorite/unfavorite pushes, keyed by guid.
    func pendingFavoritePushes() -> [String: PendingFavoritePush] {
        guard let data = UserDefaults.standard.data(forKey: pendingFavoritePushesKey()),
              let decoded = try? JSONDecoder().decode([String: PendingFavoritePush].self, from: data)
        else { return [:] }
        return decoded
    }

    /// GUIDs with a favorite/unfavorite push still pending confirmation.
    func pendingFavoriteGuids() -> Set<String> { Set(pendingFavoritePushes().keys) }

    func recordPendingFavoritePush(guid: String, episodeUrl: String, podcastUrl: String?, favorited: Bool) {
        var pending = pendingFavoritePushes()
        pending[guid] = PendingFavoritePush(episodeUrl: episodeUrl, podcastUrl: podcastUrl, favorited: favorited)
        savePendingFavoritePushes(pending)
    }

    /// `recordPendingFavoritePush` for many at once: one read and one write.
    func recordPendingFavoritePushes(_ pushes: [(guid: String, episodeUrl: String, podcastUrl: String?, favorited: Bool)]) {
        guard !pushes.isEmpty else { return }
        var pending = pendingFavoritePushes()
        for push in pushes {
            pending[push.guid] = PendingFavoritePush(episodeUrl: push.episodeUrl, podcastUrl: push.podcastUrl,
                                                     favorited: push.favorited)
        }
        savePendingFavoritePushes(pending)
    }

    func clearPendingFavoritePush(guid: String) {
        var pending = pendingFavoritePushes()
        guard pending.removeValue(forKey: guid) != nil else { return }
        savePendingFavoritePushes(pending)
    }

    /// Clears the stars and unstars the server settled, each only while it is still the change that was sent.
    private func clearSettledFavoritePushes(_ settled: [String: Bool]) {
        guard !settled.isEmpty else { return }
        let pending = pendingFavoritePushes()
        let remaining = pending.filter { guid, push in settled[guid] != push.favorited }
        guard remaining.count < pending.count else { return }
        savePendingFavoritePushes(remaining)
    }

    private func savePendingFavoritePushes(_ pending: [String: PendingFavoritePush]) {
        guard let data = try? JSONEncoder().encode(pending) else { return }
        UserDefaults.standard.set(data, forKey: pendingFavoritePushesKey())
    }

    /// Retries any pending hidden/favorite pushes — a durable drain step, run by
    /// the orchestrator once per sync cycle. Mirrors `syncSubscriptionsBody`'s
    /// push-first handling of `pendingSubscriptionRemovals`: pushed again here,
    /// cleared ONLY on a confirmed 2xx, left in place (retried next cycle) on
    /// any failure.
    ///
    /// Must run BEFORE `applyHiddenChanges`/`applyFavoriteChanges` consume this
    /// same cycle's `/playback/recent` window, so a push that succeeds here
    /// clears the pending guard in time for the server's now-consistent state to
    /// apply normally instead of being (correctly, but needlessly) skipped.
    func drainPendingHiddenAndFavoritePushes(using client: any SyncClient) async {
        writeHeldPendingHiddenPushes()    // a sync mid-import sends the sweeps' hides held so far
        guard !Task.isCancelled else {
            logger.debug("drainPendingHiddenAndFavoritePushes: cancelled before start — skipping")
            return
        }
        if (!pendingHiddenPushes().isEmpty || !pendingFavoritePushes().isEmpty),
           pausedByRateLimit("drainPendingHiddenAndFavoritePushes") { return }
        guard await drainPendingHidden(using: client) else { return }
        guard !Task.isCancelled else { return }
        if !pendingFavoritePushes().isEmpty, pausedByRateLimit("drainPendingFavorites") { return }
        guard await drainPendingFavorites(using: client) else { return }
        guard !Task.isCancelled else { return }
        // The undo of a bulk "Mark as Played" owes the server these (a)s; every sync cycle retries them.
        await drainPendingUncompletes(using: client)
    }

    /// - Returns: false when a systemic failure (see `YourPodsProError.isSystemic`) stopped the drain, so the caller
    ///   sends nothing more this cycle: the same answer awaits the next request.
    private func drainPendingHidden(using client: any SyncClient) async -> Bool {
        let pending = pendingHiddenPushes()
        guard !pending.isEmpty else { return true }
        // What the server stored, cleared in one write however the drain ends.
        var stored: [String: Bool] = [:]
        defer { clearStoredHiddenPushes(stored) }

        let hides = pending.compactMap { guid, push -> (guid: String, request: ProHideEpisodeRequest)? in
            guard push.hidden, let podcastUrl = push.podcastUrl else { return nil }
            return (guid, ProHideEpisodeRequest(episodeUrl: push.episodeUrl, podcastUrl: podcastUrl))
        }
        for start in stride(from: 0, to: hides.count, by: Self.pendingPushesPerRequest) {
            if start > 0 {
                guard !Task.isCancelled else { return true }
                if pausedByRateLimit("Pending hide drain") { return false }
            }
            let chunk = hides[start ..< min(start + Self.pendingPushesPerRequest, hides.count)]
            do {
                try await client.hideEpisodes(chunk.map(\.request))
                for entry in chunk { stored[entry.guid] = true }
                logger.info("Drained \(chunk.count) pending hide push(es)")
            } catch {
                logger.error("Pending hide drain failed for \(chunk.count) episode(s) — will retry next sync: \(error.localizedDescription)")
                if YourPodsProError.isSystemic(error) { return false }
                break
            }
        }

        guard !Task.isCancelled else { return true }

        let unhides = pending.filter { !$0.value.hidden }.map { (guid: $0.key, url: $0.value.episodeUrl) }
        for start in stride(from: 0, to: unhides.count, by: Self.pendingPushesPerRequest) {
            if start > 0 {
                guard !Task.isCancelled else { return true }
                if pausedByRateLimit("Pending unhide drain") { return false }
            }
            let chunk = unhides[start ..< min(start + Self.pendingPushesPerRequest, unhides.count)]
            do {
                try await client.unhideEpisodes(chunk.map(\.url))
                for entry in chunk { stored[entry.guid] = false }
                logger.info("Drained \(chunk.count) pending unhide push(es)")
            } catch {
                logger.error("Pending unhide drain failed for \(chunk.count) episode(s) — will retry next sync: \(error.localizedDescription)")
                if YourPodsProError.isSystemic(error) { return false }
                break
            }
        }
        return true
    }

    /// How many pending hides, unhides, stars or unstars one drain request carries: the client's own hide and unhide
    /// request size (`YourPodsProClient.unhideChunkSize`), so each answer says which ones the server stored. A failed
    /// request leaves only its own pending, where one failure used to resend every stored one, and each re-hide brings
    /// its row back into the other devices' next delta. A star or unstar request has no item cap on the server, only the
    /// 1 MB body limit, which it answers as a 400 "invalid JSON". An unstar item is one address,
    /// far under it. A star item can carry up to six strings (two URLs, a guid, two titles and an artwork URL), roughly
    /// 0.6 to 1.5 KB, so 200 of them are about 120 to 300 KB: still well under the limit.
    private static let pendingPushesPerRequest = 200

    /// Clears the hides and unhides the server stored, each only while it is still the change that was sent: one the
    /// user made again while its request was out stays pending.
    private func clearStoredHiddenPushes(_ stored: [String: Bool]) {
        guard !stored.isEmpty else { return }
        let pending = pendingHiddenPushes()
        let remaining = pending.filter { guid, push in stored[guid] != push.hidden }
        guard remaining.count < pending.count else { return }
        savePendingHiddenPushes(remaining)
    }

    private func drainPendingFavorites(using client: any SyncClient) async -> Bool {
        let pending = pendingFavoritePushes()
        guard !pending.isEmpty else { return true }
        // What the server settled (stored, or refused for good), cleared in one write however the drain ends.
        var settled: [String: Bool] = [:]
        defer { clearSettledFavoritePushes(settled) }

        // A blank address can never be stored, and a request of only blank ones is a permanent 400 that would stop
        // this drain every sync, so it is settled unsent.
        var stars: [(guid: String, request: ProFavoriteEpisodeRequest)] = []
        for (guid, push) in pending where push.favorited {
            guard let podcastUrl = push.podcastUrl else { continue }
            guard !push.episodeUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                settled[guid] = true
                continue
            }
            // What the star remembers about its episode goes with it, so the web can name it after it leaves the feed.
            stars.append((guid, ProFavoriteEpisodeRequest(episodeUrl: push.episodeUrl, podcastUrl: podcastUrl,
                                                          snapshot: favoriteSnapshot(guid: guid), episodeGuid: guid)))
        }
        for start in stride(from: 0, to: stars.count, by: Self.pendingPushesPerRequest) {
            if start > 0 {
                guard !Task.isCancelled else { return true }
                if pausedByRateLimit("Pending favorite drain") { return false }
            }
            let chunk = stars[start ..< min(start + Self.pendingPushesPerRequest, stars.count)]
            do {
                try await client.favoriteEpisodes(chunk.map(\.request))
                for entry in chunk { settled[entry.guid] = true }
                logger.info("Drained \(chunk.count) pending favorite push(es)")
            } catch let proError as YourPodsProError where proError.isSubscriptionRequired {
                // Expected non-Pro path — clear rather than retry forever every cycle. Every later request gets the
                // same answer, so the rest are settled unsent.
                for entry in stars[start...] { settled[entry.guid] = true }
                logger.debug("Pending favorite drain gated (free tier) for \(stars.count - start) episode(s) — cleared, not retried")
                break
            } catch {
                logger.error("Pending favorite drain failed for \(chunk.count) episode(s) — will retry next sync: \(error.localizedDescription)")
                if YourPodsProError.isSystemic(error) { return false }
                break
            }
        }

        guard !Task.isCancelled else { return true }

        // Unstars go up in requests of `pendingPushesPerRequest` too (`/episodes/unfavorite` takes an array). The server
        // skips only an empty address (`""`); a whitespace-only one is a no-op there. Either names no episode, so an address
        // that is empty or only whitespace is settled unsent here, as a star's is.
        var unstars: [(guid: String, episodeUrl: String)] = []
        for (guid, push) in pending where !push.favorited {
            guard !push.episodeUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                settled[guid] = false
                continue
            }
            unstars.append((guid, push.episodeUrl))
        }
        unstarRequests: for start in stride(from: 0, to: unstars.count, by: Self.pendingPushesPerRequest) {
            if start > 0 {
                guard !Task.isCancelled else { return true }
                if pausedByRateLimit("Pending unfavorite drain") { return false }
            }
            let chunk = Array(unstars[start ..< min(start + Self.pendingPushesPerRequest, unstars.count)])
            do {
                try await client.unfavoriteEpisodes(chunk.map(\.episodeUrl))
                for entry in chunk { settled[entry.guid] = false }
                logger.info("Drained \(chunk.count) pending unfavorite push(es)")
            } catch let proError as YourPodsProError where proError.isSubscriptionRequired {
                // As for stars: every later request gets the same answer, so the rest are settled unsent.
                for entry in unstars[start...] { settled[entry.guid] = false }
                logger.debug("Pending unfavorite drain gated (free tier) for \(unstars.count - start) episode(s) — cleared, not retried")
                break
            } catch where YourPodsProError.isItemRefusal(error) {
                // The completion drain's rule (`drainCompletionBatches`): the server answers 400 only for a whole body,
                // so the refusal is no proof against any one entry. Send the entries one at a time. One refused on its
                // own is settled only once a sibling has landed; three refused with none landed is a server refusing
                // everything, and nothing is settled.
                guard chunk.count > 1 else {
                    logger.error("Pending unfavorite drain: \(chunk[0].episodeUrl) was refused and nothing else has landed — kept")
                    break
                }
                logger.error("Pending unfavorite drain: a request of \(chunk.count) was refused — sending its entries one at a time")
                var landedAlone = 0
                var refused: [(guid: String, episodeUrl: String)] = []
                for entry in chunk {
                    guard !Task.isCancelled else { break unstarRequests }
                    do {
                        try await client.unfavoriteEpisodes([entry.episodeUrl])
                        settled[entry.guid] = false
                        landedAlone += 1
                    } catch where YourPodsProError.isItemRefusal(error) {
                        refused.append(entry)
                        if landedAlone == 0, refused.count >= Self.maxConsecutiveServerErrorsPerDrain {
                            logger.error("Pending unfavorite drain: the first \(refused.count) entries of a refused request were each refused — systemic, nothing settled")
                            break unstarRequests
                        }
                    } catch {
                        logger.error("Pending unfavorite drain failed for \(entry.episodeUrl): \(error.localizedDescription)")
                        if YourPodsProError.isSystemic(error) { return false }
                        break unstarRequests
                    }
                }
                // Never any proof the refusal was about an entry: keep every one.
                guard landedAlone > 0 else { break unstarRequests }
                for entry in refused {
                    logger.error("Pending unfavorite drain: \(entry.episodeUrl) was refused on its own while \(landedAlone) sibling(s) landed — settled")
                    settled[entry.guid] = false
                }
            } catch {
                logger.error("Pending unfavorite drain failed for \(chunk.count) episode(s) — will retry next sync: \(error.localizedDescription)")
                if YourPodsProError.isSystemic(error) { return false }
                break
            }
        }
        return true
    }
}

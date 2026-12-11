import Foundation

/// One-time repair for libraries carrying the hidden/played conflation.
///
/// Until this build, hiding an episode wrote `Episode.isPlayed = true`
/// (`EpisodeActionSyncService.setHidden`), because hidden-ness had no storage
/// of its own on the visible side and the played flag was borrowed to stand in
/// for it. Auto-hide-on-subscribe is on by default and keeps only the 3 most
/// recent episodes, so a fresh 360-episode subscription reported "357 played"
/// for episodes the user had never opened.
///
/// Separating the axes stops new hides forging a play, but cannot un-forge the
/// ones already on disk. This names them.
///
/// ## What the discriminator rests on
///
/// The old primitive wrote `isPlayed` and *nothing else*: no `listenedSeconds`,
/// no `isInteracted`, and — the load-bearing one — no entry in the action map.
/// Every genuine play route seats an action (`sendActionLocally` from
/// `markEpisodesAsPlayed`, `enqueueOutboxAction` from real playback); the hide
/// path seated none.
///
/// The action-map axis is not redundant with the other two, which is why it is
/// here. An earlier version of this repair used only position + interaction and
/// was wrong on a case that is neither rare nor hypothetical:
/// `markEpisodesAsPlayed` writes `listenedSeconds` only `if let total =
/// episode.durationSeconds`, and never calls `markEpisodeAsInteracted`. On a
/// feed that declares no duration, a deliberate bulk mark-played is therefore
/// `isPlayed = true, listenedSeconds = 0, isInteracted = false` — identical to a
/// forged hide on every axis the repair originally had. Hiding those episodes
/// afterwards would have let the repair erase the user's own decision.
///
/// ## The residual, and why it is a whole-podcast opt-out
///
/// Archive-on-complete pairs the two flags *legitimately*: the web client
/// finishes an episode (`completed: true`) and, when the podcast's
/// `archiveOnComplete` override is on, hides it in the same gesture. That
/// reaches iOS through `EpisodeActionSyncService.applyCompletedChanges`, which
/// calls `markPlayedIfNeeded()` and nothing else — no position, no
/// `isInteracted`, and no action-map entry, because a *pulled* completion is not
/// an outbound action. Such a row is indistinguishable from a forged one by any
/// local signal.
///
/// So when archive-on-complete is enabled for a podcast the repair declines that
/// podcast wholesale rather than guess. The opt-out exists for the archives the
/// web makes, which carry no local signal. iOS now hides on natural completion
/// too (the episode plays to the end, or Skip Outro skips its outro), but its own
/// archives are no forged plays: a natural completion seats an action-map entry.
///
/// Deliberately conservative in the ambiguous direction throughout: wrongly
/// keeping a played flag costs the user a row in a list; wrongly clearing one
/// destroys listening history.
enum HiddenPlayedRepair {

    /// Set once the repair has run. Re-running would clear plays the user has
    /// legitimately made *since* the repair, on episodes they have since hidden.
    static let defaultsKey = "hiddenPlayedRepairV1Completed"

    /// Whether a single episode's played flag was forged by the hide path.
    ///
    /// `hasPlayAction` carries no default on purpose. A defaulted parameter here
    /// would let a call site keep the old, wrong three-axis behaviour silently —
    /// the same failure mode that `RecentlyUpdatedFilter.isHidden` was changed to
    /// prevent.
    static func isForgedPlay(
        isHidden: Bool,
        isPlayed: Bool,
        listenedSeconds: Int,
        isInteracted: Bool,
        hasPlayAction: Bool
    ) -> Bool {
        isHidden && isPlayed && listenedSeconds == 0 && !isInteracted && !hasPlayAction
    }

    /// The episodes in `episodes` whose played flag the hide path forged.
    ///
    /// - Parameter archivesOnComplete: whether this podcast archives episodes on
    ///   completion. When true the whole set is declined — see the type comment.
    static func forgedPlays(
        in episodes: [Episode],
        isHidden: (Episode) -> Bool,
        hasPlayAction: (Episode) -> Bool,
        archivesOnComplete: Bool
    ) -> [Episode] {
        guard !archivesOnComplete else { return [] }
        return episodes.filter { episode in
            isForgedPlay(
                isHidden: isHidden(episode),
                isPlayed: episode.isPlayed,
                listenedSeconds: episode.listenedSeconds,
                isInteracted: episode.isInteracted,
                hasPlayAction: hasPlayAction(episode)
            )
        }
    }

    static func shouldRun(defaults: UserDefaults = .standard) -> Bool {
        !defaults.bool(forKey: defaultsKey)
    }

    static func markCompleted(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: defaultsKey)
    }
}

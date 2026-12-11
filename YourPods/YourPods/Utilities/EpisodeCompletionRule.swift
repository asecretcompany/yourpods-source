import Foundation

/// The single definition of "finished" — how far into an episode counts as the end.
///
/// Extracted from `EpisodeActionSyncService`, which still exposes all three symbols and
/// forwards them here. It lived on a sync service for historical reasons and was therefore
/// consulted **only while applying inbound sync**; local playback never measured itself
/// against it, which is half of why leaving an episode near its end was never recorded as a
/// finish on this device. Moving it out of the sync layer is what lets the audio layer ask
/// the same question without importing a sync service.
///
/// ## This is a cross-client contract
///
/// The web player implements the identical rule and is **deployed to production** against
/// it. Four properties are load-bearing for that agreement, and each has a row in
/// `EpisodeCompletionRuleTests` that fails if it is broken:
///
/// 1. `totalDuration <= 60` returns **the duration itself**, not a fraction, so a short item
///    completes only at a genuine 100%.
/// 2. Both conversions **truncate** (`Math.floor` on the other side, never `round`).
/// 3. The floor is applied **last** — `max(floor, min(...))`.
/// 4. An unknown or non-positive duration is unanswerable rather than zero. Note the
///    consequence: a duration of `0` returns a threshold of `0`, which **every** position
///    clears. The function is right; it simply cannot be asked about an episode whose length
///    is unknown, and "unknown" is spelled `0` in both clients. The positive-duration guard
///    belongs at the call site, and neither client gets it for free.
///
/// Changing any of the four changes shipped behaviour on another platform. Agree it first.
///
/// ## What the clients cannot agree on
///
/// The *rule* is shared; the *duration* is not. `AVFoundation` parses the container, while a
/// browser estimates a VBR file's length from bitrate and size and can be out by seconds. Two
/// clients can apply this function identically to identical settings and still disagree,
/// because the disagreement is in the input. No amount of tuning here closes that.
enum EpisodeCompletionRule {

    /// The factory value of `SettingsManager.completionRemainingSeconds`, in seconds.
    ///
    /// Lives here rather than on `SettingsManager` because three places need it and they
    /// must not disagree: the setting's own getter (an absent key reads as this), the
    /// fallback a sync service uses when it was constructed without a settings provider,
    /// and the fallback `SyncStore` uses for the same reason. Three literal `60`s would be
    /// three chances for a device to answer a completion question with a number the user
    /// never chose, and the divergence would be invisible — every path would still return
    /// *some* plausible threshold. `CompletionRemainingSettingTests` pins that they agree.
    static let defaultCompletionRemainingSeconds = 60

    /// The lowest fraction of a duration this app ever treats as end-of-episode.
    ///
    /// Deliberately ONE number with ONE meaning, used in both places that need it: as the
    /// floor under the outro-adjusted threshold below, and as the bar a *server-reported*
    /// total must clear before it is accepted as an episode's real length
    /// (`EpisodeActionSyncService.positionImpliesCompletion`). Two different definitions of
    /// "finished" is how the completion heuristic acquired its previous defects.
    static let minimumCompletionFraction = 0.80

    /// 80% of `duration`, in whole seconds, truncated.
    ///
    /// The truncation is deliberate and not merely inherited. 80% of a duration is fractional
    /// for four in five whole-second durations measured over 61…36000s, and rounding up would
    /// make the credibility bar a second stricter than the floor it has to agree with.
    static func minimumCompletionFloor(of duration: Int) -> Int {
        Int(Double(duration) * minimumCompletionFraction)
    }

    /// The position at or above which an episode is effectively complete.
    ///
    /// `max(0.80·total, min(0.95·total, total − skipOutro, total − completionRemaining))`.
    ///
    /// The `min` means **the most generous clause wins**, which is the whole design: a
    /// per-podcast Skip Outro is not the mechanism, it is one clause among several, so a show
    /// configured with a long outro completes earlier while a show with nothing configured is
    /// still covered. The `max` is applied last, so no clause can push the bar below the
    /// floor however it is configured.
    ///
    /// - Parameters:
    ///   - totalDuration: Episode duration in seconds.
    ///   - skipOutroSeconds: The podcast's configured outro skip, `0` if unset. Negative
    ///     values are clamped rather than added to the total.
    ///   - completionRemainingSeconds: How near the end counts as finished. `0` turns the
    ///     clause off — `total - 0 == total` can never be the `min`, which is exactly how
    ///     the extraction that introduced this parameter was kept inert. **Deliberately
    ///     un-defaulted:** every caller states its answer, because the two plausible
    ///     defaults mean opposite things (`0` = off, `60` = the shipped setting) and a
    ///     caller that silently got the wrong one would still return a plausible number.
    ///     The compiler asking is cheaper than finding out from a user's play history.
    static func effectiveCompletionThreshold(
        totalDuration: Int,
        skipOutroSeconds: Int,
        completionRemainingSeconds: Int
    ) -> Int {
        guard totalDuration > 60 else { return totalDuration }

        let standard = Int(Double(totalDuration) * 0.95)
        let outroAdjusted = totalDuration - max(skipOutroSeconds, 0)
        let remainingAdjusted = totalDuration - max(completionRemainingSeconds, 0)
        let minimumFloor = minimumCompletionFloor(of: totalDuration)

        return max(minimumFloor, min(standard, outroAdjusted, remainingAdjusted))
    }

    /// Did this listener finish the episode they are leaving?
    ///
    /// The question local playback asks, and the half the app never had. `effectiveCompletionThreshold`
    /// says where the line is; this says whether it was crossed, and it is the only entry
    /// point that takes the `Double` seconds the audio layer actually holds.
    ///
    /// **Every guard runs before any `Int` conversion, and that ordering is the point.**
    /// `AVPlayerItem.duration` is `NaN` until the asset loads and `Int(Double.nan)` is a
    /// runtime **trap**, not a wrong answer — the same trap `PlayerManager.authoritativePushDuration`
    /// exists to avoid. `isFinite` is this codebase's guard for it; a merely-huge finite
    /// duration would also overflow, but nothing in `AVFoundation` produces one and a bound
    /// invented here would be a literal nobody could justify.
    ///
    /// **A duration of `0` returns `false`, and that is a decision, not a fallthrough.** The
    /// threshold for a zero duration is zero, which *every* position clears — including
    /// position zero. An episode whose length is unknown is unanswerable, never finished, and
    /// this is the one input where a missing guard reads as "the listener finished it" rather
    /// than as a crash. Both clients spell "unknown" as `0`; neither gets the guard for free.
    static func leavingImpliesCompletion(
        positionSeconds: Double,
        durationSeconds: Double,
        skipOutroSeconds: Int,
        completionRemainingSeconds: Int
    ) -> Bool {
        guard positionSeconds.isFinite, durationSeconds.isFinite, durationSeconds > 0 else {
            return false
        }
        let total = Int(durationSeconds)
        return Int(positionSeconds) >= effectiveCompletionThreshold(
            totalDuration: total,
            skipOutroSeconds: skipOutroSeconds,
            completionRemainingSeconds: completionRemainingSeconds
        )
    }
}

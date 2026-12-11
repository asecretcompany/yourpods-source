import Foundation

/// Episode list visibility and counting, as pure functions.
///
/// Extracted from `PodcastDetailView` so the rules are unit-testable and so the
/// detail view, the header counts and any other surface share one definition
/// rather than each re-deriving it — the divergence that let the same podcast
/// report different unplayed totals on different screens.
///
/// Hidden-ness and played-ness are two **independent** axes:
///  - `isHidden` — the user shelved it. Governed by *Show Hidden*.
///  - `isPlayed` — the user listened to it. Governed by *Hide Played*.
///
/// They used to be one bit: every hide path wrote `Episode.isPlayed = true`, so
/// "hidden" was expressed *as* "played". That made the on-by-default
/// first-subscribe sweep report a brand-new 360-episode subscription as "357
/// played", and left no way for any screen — or the user — to tell shelving
/// from listening.
enum EpisodeVisibility {

    /// Episodes that should appear in the list.
    ///
    /// Each rule stands on its own: an episode is dropped because it is hidden
    /// (and *Show Hidden* is off), or because it is played (and *Hide Played*
    /// is on). Neither rule needs the other's flag to be set.
    static func visible(
        _ episodes: [Episode],
        hidePlayed: Bool,
        showHidden: Bool,
        isHidden: (Episode) -> Bool
    ) -> [Episode] {
        episodes.filter { episode in
            if !showHidden && isHidden(episode) { return false }
            if hidePlayed && episode.isPlayed { return false }
            return true
        }
    }

    /// Number of episodes the user actually listened to.
    ///
    /// Hidden episodes are excluded regardless of their `isPlayed` value. That
    /// is not just tidiness: libraries that predate the split still carry the
    /// old conflation on disk, and this keeps their header honest before — and
    /// independently of — any repair pass.
    static func playedCount(
        _ episodes: [Episode],
        isHidden: (Episode) -> Bool
    ) -> Int {
        episodes.filter { $0.isPlayed && !isHidden($0) }.count
    }

    /// Episodes shelved rather than listened to. Complements `playedCount` so a
    /// caller can report the two separately instead of summing them into one
    /// misleading number.
    static func hiddenCount(
        _ episodes: [Episode],
        isHidden: (Episode) -> Bool
    ) -> Int {
        episodes.filter(isHidden).count
    }
}

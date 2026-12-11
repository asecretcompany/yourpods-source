import Foundation

/// Label, glyph, start position and VoiceOver name for the play button on an
/// episode row.
///
/// A direct sibling of `EpisodeDownloadHelper`, and deliberately the same shape:
/// one producer per output, all keyed on the same state, so the row's label, its
/// glyph and what VoiceOver announces can never disagree about which action the
/// button performs.
///
/// The reason this is a helper at all rather than a ternary in the row body is
/// `startPosition`. `PlayerManager.playEpisode` resumes at `listenedSeconds`, so
/// a plain play-now on a finished episode starts it at its own end and appears
/// to do nothing — on exactly the episodes a user is most likely to re-tap.
/// `EpisodeDetailSheet` already solved this with a separate Replay branch that
/// resets progress to zero first; putting the rule here is what stops the row
/// and the sheet from drifting apart.
///
/// Pinned by `EpisodePlayAffordanceTests`.
enum EpisodePlayHelper {

    /// The button's label. "Playing" for the current episode in either played
    /// state — once it is the thing coming out of the speaker, whether it was
    /// previously finished is not the useful fact.
    static func playLabel(isPlayed: Bool, isCurrentlyPlaying: Bool) -> String {
        if isCurrentlyPlaying {
            return String(localized: "episode.play.nowPlaying",
                          defaultValue: "Playing",
                          comment: "Label on an episode row's play button for the episode that is currently playing. Reads as a state, not a command — the button is disabled. Keep it to one short word; it sits under a small glyph.")
        }
        if isPlayed {
            return String(localized: "episode.play.replay",
                          defaultValue: "Replay",
                          comment: "Label on an episode row's play button for an episode the user has already finished. Activating it restarts from the beginning rather than resuming at the end. Pairs with 'Play' — keep the two visibly different.")
        }
        return String(localized: "episode.play.play",
                      defaultValue: "Play",
                      comment: "Label on an episode row's play button for an episode that has not been finished. Activating it resumes where the user left off. Keep it to one short word.")
    }

    /// The SF Symbol drawn in the button.
    static func playIcon(isPlayed: Bool, isCurrentlyPlaying: Bool) -> String {
        if isCurrentlyPlaying { return "speaker.wave.2.circle" }
        return isPlayed ? "arrow.counterclockwise.circle" : "play.circle"
    }

    /// The `position` to hand `PlayerManager.playEpisode(_:position:)`.
    ///
    /// `nil` means "resume wherever this episode left off" — `playEpisode`'s own
    /// default, so an unfinished episode keeps the exact behaviour every other
    /// play entry point already has. A finished episode returns `0`, restarting
    /// it, because resuming a played episode puts the playhead at its own end
    /// and the button appears to do nothing.
    ///
    /// Returning the optional the call site actually passes, rather than a
    /// computed second-guess at the resume position, keeps this helper from
    /// asserting a value production never uses.
    static func startPosition(isPlayed: Bool) -> TimeInterval? {
        isPlayed ? 0 : nil
    }

    /// The VoiceOver action name.
    ///
    /// The button is icon-only, so this is the *only* thing a VoiceOver user
    /// hears. It tracks the same state the glyph does, which is what keeps a
    /// finished episode distinguishable from a fresh one without sight.
    static func accessibilityActionName(isPlayed: Bool, isCurrentlyPlaying: Bool) -> String {
        playLabel(isPlayed: isPlayed, isCurrentlyPlaying: isCurrentlyPlaying)
    }
}

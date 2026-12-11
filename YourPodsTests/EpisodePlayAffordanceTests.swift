import XCTest
@testable import YourPods

/// The play button added beside the download button on every episode row.
///
/// `EpisodeRow` already carried a `.play` menu action and an `EpisodeSwipeAction
/// .playNow`, so the *pipeline* existed — what was missing was a visible
/// affordance. This pins the part that is easy to get wrong once it is visible:
/// a played episode.
///
/// `PlayerManager.playEpisode` resumes at `listenedSeconds`, so a plain
/// play-now on a finished episode starts it at its own end and appears to do
/// nothing. `EpisodeDetailSheet` already solved this by branching to a Replay
/// action that resets progress to zero first (`actionButtonsSection`); the row
/// button has to make the same distinction, or it ships a button that visibly
/// does nothing on exactly the episodes a user is most likely to re-tap.
///
/// Mirrors `EpisodeDownloadHelper` deliberately — same three producers, so the
/// row's label, glyph and VoiceOver action name can never disagree about state.
final class EpisodePlayAffordanceTests: XCTestCase {

    // MARK: - The three producers agree, state by state

    /// Table-driven rather than six near-identical methods, per the repo's
    /// "parameterize, don't copy-paste" rule.
    func test_theHelper_namesAndDrawsTheRightAction_forEachPlaybackState() {
        let cases: [(played: Bool, current: Bool, label: String, icon: String)] = [
            (false, false, "Play",    "play.circle"),
            (true,  false, "Replay",  "arrow.counterclockwise.circle"),
            (false, true,  "Playing", "speaker.wave.2.circle"),
            (true,  true,  "Playing", "speaker.wave.2.circle"),
        ]

        for c in cases {
            XCTAssertEqual(
                EpisodePlayHelper.playLabel(isPlayed: c.played, isCurrentlyPlaying: c.current),
                c.label,
                "played=\(c.played) currentlyPlaying=\(c.current) named the wrong action"
            )
            XCTAssertEqual(
                EpisodePlayHelper.playIcon(isPlayed: c.played, isCurrentlyPlaying: c.current),
                c.icon,
                "played=\(c.played) currentlyPlaying=\(c.current) drew the wrong glyph"
            )
        }
    }

    // MARK: - The behavioural claim

    /// The whole reason the helper exists: a finished episode must restart from
    /// zero, not resume at its own end.
    func test_playedEpisode_startsFromZero_notFromItsOwnEnd() {
        XCTAssertEqual(
            EpisodePlayHelper.startPosition(isPlayed: true),
            0,
            "A played episode resumed at listenedSeconds, so tapping Play on a finished "
            + "episode starts it at the end and looks like a dead button."
        )
    }

    /// `nil` is `playEpisode`'s own default — "resume where it left off". An
    /// unfinished episode must keep exactly the behaviour every other play entry
    /// point already has, rather than this helper second-guessing the position.
    func test_unplayedEpisode_defersToTheNormalResumeBehaviour() {
        XCTAssertNil(
            EpisodePlayHelper.startPosition(isPlayed: false),
            "An unfinished episode was given an explicit start position, overriding the "
            + "resume logic every other play entry point shares."
        )
    }

    // MARK: - VoiceOver

    /// The button is icon-only, so the accessibility action name is the *only*
    /// thing a VoiceOver user hears. It must track the same state the glyph does.
    func test_accessibilityActionName_distinguishesReplayFromPlay() {
        XCTAssertNotEqual(
            EpisodePlayHelper.accessibilityActionName(isPlayed: true, isCurrentlyPlaying: false),
            EpisodePlayHelper.accessibilityActionName(isPlayed: false, isCurrentlyPlaying: false),
            "VoiceOver announced the same action name for Play and Replay, so a "
            + "VoiceOver user cannot tell a finished episode from a fresh one."
        )
    }
}

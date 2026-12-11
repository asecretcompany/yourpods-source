// YourPodsTests/PlaybackMenuCommandTests.swift
import XCTest
@testable import YourPods

@MainActor
final class PlaybackMenuCommandTests: XCTestCase {
    // MARK: - Rate steps

    func test_rateStep_followsTheLadderWithoutWrapping() {
        // (current rate, Faster, Slower). The ladder is 0.5 0.75 1 1.25 1.5 1.75 2 2.5 3.
        let rows: [(Float, Float, Float)] = [
            (1.0, 1.25, 0.75),
            (3.0, 3.0, 2.5),    // EDGE: the top doesn't wrap to 0.5
            (0.5, 0.75, 0.5),   // EDGE: the bottom doesn't wrap to 3.0
            (1.1, 1.25, 1.0),   // EDGE: a per-podcast speed between two steps
            (2.25, 2.5, 2.0),
        ]
        for (rate, faster, slower) in rows {
            XCTAssertEqual(PlaybackRateStep.faster(than: rate), faster, "Faster from \(rate)")
            XCTAssertEqual(PlaybackRateStep.slower(than: rate), slower, "Slower from \(rate)")
        }
    }

    // MARK: - Enabled

    func test_isEnabled_followsWhatIsPlaying() {
        let idle = PlaybackMenuCommand.State(hasCurrentEpisode: false, upNextCount: 0, rate: 1.0)
        let queuedOnly = PlaybackMenuCommand.State(hasCurrentEpisode: false, upNextCount: 2, rate: 1.0)
        let playingAlone = PlaybackMenuCommand.State(hasCurrentEpisode: true, upNextCount: 0, rate: 1.0)
        let playingAtTop = PlaybackMenuCommand.State(hasCurrentEpisode: true, upNextCount: 1, rate: 3.0)
        let playingAtBottom = PlaybackMenuCommand.State(hasCurrentEpisode: true, upNextCount: 0, rate: 0.5)
        // An Ultra run owns the player (final review A M3): Next is the jump to the next part, so it needs no Up Next.
        let runAlone = PlaybackMenuCommand.State(hasCurrentEpisode: true, upNextCount: 0, rate: 1.0, runOwnsPlayer: true)
        let runWithQueue = PlaybackMenuCommand.State(hasCurrentEpisode: true, upNextCount: 2, rate: 1.0, runOwnsPlayer: true)
        let runWithNothingLoaded = PlaybackMenuCommand.State(hasCurrentEpisode: false, upNextCount: 0, rate: 1.0, runOwnsPlayer: true)
        let rows: [(PlaybackMenuCommand, PlaybackMenuCommand.State, Bool)] = [
            (.playPause, idle, false),
            (.playPause, queuedOnly, true),
            (.playPause, playingAlone, true),
            (.skipBack, idle, false),
            (.skipBack, playingAlone, true),
            (.skipForward, queuedOnly, false),
            (.skipForward, playingAlone, true),
            (.nextEpisode, playingAlone, false),
            (.nextEpisode, playingAtTop, true),
            (.nextEpisode, runAlone, true),               // a topic plays and Up Next is empty: Next still jumps to the next part
            (.nextEpisode, runWithQueue, true),
            (.nextEpisode, runWithNothingLoaded, false),  // EDGE: the run cannot own a player with nothing loaded
            (.skipForward, runAlone, true),
            (.playPause, runAlone, true),
            (.faster, playingAtTop, false),
            (.faster, playingAlone, true),
            (.slower, playingAtTop, true),
            (.slower, playingAtBottom, false),
            (.slower, idle, false),
        ]
        for (command, state, expected) in rows {
            XCTAssertEqual(command.isEnabled(in: state), expected, "\(command) with \(state)")
        }
    }
}

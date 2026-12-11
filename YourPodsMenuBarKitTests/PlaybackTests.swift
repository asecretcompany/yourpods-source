import CoreMedia
import XCTest

@testable import YourPodsMenuBarKit

/// The menu bar player's playback rules, kept away from `AVPlayer` so the cases that matter — a stream
/// that dies pretending to have finished, a duration that never arrived — are reachable
/// in a test.
@MainActor final class PlaybackCompletionTests: XCTestCase {

    func test_aStreamThatDiedFarFromTheEndIsNotACompletion() {
        // Ported from the iOS app: a dead stream raises DidPlayToEndTime exactly like a
        // real ending, and treating it as one marks a barely-started episode played.
        XCTAssertTrue(Playback.isSpuriousCompletion(position: 60, duration: 3_300))
        XCTAssertTrue(!Playback.isSpuriousCompletion(position: 3_295, duration: 3_300))
        // Under 30 s there is no room for the test to mean anything.
        XCTAssertTrue(!Playback.isSpuriousCompletion(position: 0, duration: 25))
        XCTAssertTrue(!Playback.isSpuriousCompletion(position: 0, duration: 0))
    }
}

@MainActor final class StallPolicyTests: XCTestCase {

    func test_backoffIsOneTwoFourThenGiveUp() {
        XCTAssertTrue(Playback.stallBackoff(attempt: 0) == 1)
        XCTAssertTrue(Playback.stallBackoff(attempt: 1) == 2)
        XCTAssertTrue(Playback.stallBackoff(attempt: 2) == 4)
        XCTAssertTrue(Playback.stallBackoff(attempt: 3) == nil)
        XCTAssertTrue(Playback.stallBackoff(attempt: 99) == nil)
    }

    func test_aNegativeAttemptCannotResurrectTheRetry() {
        XCTAssertTrue(Playback.stallBackoff(attempt: -1) == nil)
    }
}

@MainActor final class PublishableDurationTests: XCTestCase {

    func test_onlyARealDurationIsPublished() {
        XCTAssertTrue(Playback.seconds(CMTime(seconds: 42, preferredTimescale: 600)) == 42)
    }

    func test_anIndefiniteOrInvalidDurationIsNothing() {
        // The guard used to be `!= .indefinite` alone in the iOS app, which is not
        // enough: an *invalid* CMTime — what an item that failed to load reports — is
        // neither indefinite nor finite, sailed through, and published NaN. `Int(NaN)`
        // then traps.
        XCTAssertTrue(Playback.seconds(.indefinite) == nil)
        XCTAssertTrue(Playback.seconds(.invalid) == nil)
        XCTAssertTrue(Playback.seconds(.positiveInfinity) == nil)
    }
}

@MainActor final class PlaybackStatusTests: XCTestCase {

    func test_errorOutranksEverythingWeCouldBeDoing() {
        XCTAssertTrue(Playback.status(hasItem: true, isPlaying: true,
                                isBuffering: true, hasError: true) == .error)
    }



    func test_bufferingOutranksPlaying() {
        // Otherwise the glyph says "playing" through a stall, which is the one moment
        // the user is looking at it to find out why there is no sound.
        XCTAssertTrue(Playback.status(hasItem: true, isPlaying: true,
                                isBuffering: true, hasError: false) == .buffering)
    }

    func test_nothingLoadedIsIdleRatherThanPaused() {
        XCTAssertTrue(Playback.status(hasItem: false, isPlaying: false,
                                isBuffering: false, hasError: false) == .idle)
        XCTAssertTrue(Playback.status(hasItem: true, isPlaying: false,
                                isBuffering: false, hasError: false) == .paused)
        XCTAssertTrue(Playback.status(hasItem: true, isPlaying: true,
                                isBuffering: false, hasError: false) == .playing)
    }
}

@MainActor final class PlaybackSyncPrecedenceTests: XCTestCase {
    func test_playbackAndSyncAttentionPrecedence() {
        let cases: [(String, Bool, Bool, Bool, Bool, Bool, Bool, BarStatus)] = [
            ("idle sync attention", false, false, false, false, false, true, .needsAttention),
            ("plain idle", false, false, false, false, false, false, .idle),
            ("playing through sync error", true, true, false, false, false, true, .playing),
            ("paused through sync error", true, false, false, false, false, true, .paused),
            ("buffering through sync error", true, true, true, false, false, true, .buffering),
            ("loading precedes idle attention", false, false, false, false, true, true, .buffering),
            ("idle playback failure", false, false, false, true, false, true, .error),
            ("loaded playback failure", true, true, false, true, false, true, .error),
            ("failure precedes loading", true, true, true, true, true, true, .error)
        ]
        for (name, item, playing, buffering, error, loading, sync, expected) in cases {
            XCTAssertEqual(Playback.status(hasItem: item, isPlaying: playing, isBuffering: buffering,
                                           hasError: error, isLoading: loading, hasSyncError: sync), expected, name)
        }
    }
    func test_loadingHasItsOwnStatus() {
        XCTAssertEqual(Playback.status(hasItem: false, isPlaying: false, isBuffering: false,
                                       hasError: false, isLoading: true), .buffering)
    }
}

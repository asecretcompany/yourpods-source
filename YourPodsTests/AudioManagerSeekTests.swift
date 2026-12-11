import XCTest
@testable import YourPods

// MARK: - seekRelative must not clamp to an unknown duration

/// `seekRelative` (skip-forward/back) delegates to `seek(to:)`, which drives
/// a real `AVPlayer`. With nothing loaded there is nothing observable, so
/// these tests drive the pure static clamping rule directly —
/// `AudioManager.clampedSeekTarget` — mirroring how `nowPlayingRate` is
/// tested in `CarPlayOfflineNowPlayingTests`.
@MainActor
final class AudioManagerSeekTests: XCTestCase {

    /// Table-driven over (position, delta, duration) -> expected clamped target.
    func test_clampedSeekTarget_boundsCorrectly() {
        typealias A = AudioManager
        let cases: [(position: TimeInterval, delta: TimeInterval, duration: TimeInterval, expected: TimeInterval, note: String)] = [
            // THE BUG: duration unknown (nil itunes:duration, asset still
            // loading, indefinite stream) must not clamp the target to 0.
            (500, 30, 0, 530, "unknown duration: skip-forward must not restart the episode"),
            // The bug is direction-agnostic: `currentDuration` was the upper
            // clamp regardless of sign, so an ordinary skip-BACK also
            // collapsed to 0 whenever duration was unknown (with no fix,
            // min(485, 0) == 0 here too, even though nothing overshot zero).
            (500, -15, 0, 485, "unknown duration: skip-back must not also jump to the start"),
            // Ordinary bounded case: known duration, well within range.
            (500, 30, 1800, 530, "known duration: seeks forward normally within bounds"),
            // Upper bound still enforced once duration is known.
            (1790, 30, 1800, 1800, "known duration: clamps to the end"),
            // Lower bound always enforced, whether or not duration is known.
            (10, -30, 1800, 0, "known duration: clamps to zero on skip-back past start"),
            (10, -30, 0, 0, "unknown duration: still clamps to zero on skip-back past start"),
        ]

        for c in cases {
            let result = A.clampedSeekTarget(position: c.position, delta: c.delta, duration: c.duration)
            XCTAssertEqual(result, c.expected, c.note)
        }
    }
}

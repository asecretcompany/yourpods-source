import SwiftUI
import XCTest
@testable import YourPods

/// Tests for the mini player progress bar calculation.
/// Bug: progress bar doesn't calculate correctly — no clamping, edge cases uncovered.
final class MiniPlayerProgressTests: XCTestCase {

    @MainActor
    func test_accessibilityTextGivesEpisodeInfoAndTransportSeparateRows() {
        func height(at size: DynamicTypeSize) -> CGFloat {
            let layout = NowPlayingBar.controlsLayout(for: size)
            let row = layout {
                Text("Episode").frame(width: 80, height: 30)
                Text("Transport").frame(width: 100, height: 36)
            }
            return UIHostingController(rootView: row).sizeThatFits(in: CGSize(width: 320, height: 200)).height
        }
        XCTAssertEqual(height(at: .large), 36, accuracy: 1)
        XCTAssertGreaterThanOrEqual(height(at: .accessibility3), 66)
    }

    
    // MARK: - playbackProgress: Normal Cases
    
    func test_playbackProgress_normalMidpoint() {
        // 50% through an episode
        let progress = PlayerManager.playbackProgress(position: 300, duration: 600)
        XCTAssertEqual(progress, 0.5, accuracy: 0.001,
                       "300/600 should be 0.5")
    }
    
    func test_playbackProgress_oneThird() {
        let progress = PlayerManager.playbackProgress(position: 1312, duration: 3712)
        let expected = 1312.0 / 3712.0
        XCTAssertEqual(progress, expected, accuracy: 0.001,
                       "1312/3712 should be ~0.353")
    }
    
    func test_playbackProgress_atStart() {
        let progress = PlayerManager.playbackProgress(position: 0, duration: 3600)
        XCTAssertEqual(progress, 0.0, accuracy: 0.001,
                       "Position 0 should be 0% progress")
    }
    
    func test_playbackProgress_atEnd() {
        let progress = PlayerManager.playbackProgress(position: 3600, duration: 3600)
        XCTAssertEqual(progress, 1.0, accuracy: 0.001,
                       "Position == duration should be 100% progress")
    }
    
    // MARK: - playbackProgress: Edge Cases
    
    func test_playbackProgress_zeroDuration() {
        // Duration is 0 (not yet loaded or invalid) — progress should be 0
        let progress = PlayerManager.playbackProgress(position: 1312, duration: 0)
        XCTAssertEqual(progress, 0.0, accuracy: 0.001,
                       "Zero duration should always return 0 progress")
    }
    
    func test_playbackProgress_negativeDuration() {
        // Invalid negative duration — progress should be 0
        let progress = PlayerManager.playbackProgress(position: 300, duration: -100)
        XCTAssertEqual(progress, 0.0, accuracy: 0.001,
                       "Negative duration should return 0 progress")
    }
    
    func test_EDGE_playbackProgress_positionExceedsDuration() {
        // Position > duration (AVPlayer quirk during seeks) — should clamp to 1.0
        let progress = PlayerManager.playbackProgress(position: 3700, duration: 3600)
        XCTAssertEqual(progress, 1.0, accuracy: 0.001,
                       "Position beyond duration should clamp to 1.0, not overflow")
    }
    
    func test_EDGE_playbackProgress_negativePosition() {
        // Negative position — should clamp to 0.0
        let progress = PlayerManager.playbackProgress(position: -5, duration: 3600)
        XCTAssertEqual(progress, 0.0, accuracy: 0.001,
                       "Negative position should clamp to 0.0")
    }
    
    func test_EDGE_playbackProgress_bothZero() {
        let progress = PlayerManager.playbackProgress(position: 0, duration: 0)
        XCTAssertEqual(progress, 0.0, accuracy: 0.001,
                       "Both zero should return 0 progress")
    }
    
    func test_EDGE_playbackProgress_verySmallDuration() {
        // Duration very small, position larger — should clamp to 1.0
        let progress = PlayerManager.playbackProgress(position: 1312, duration: 0.001)
        XCTAssertEqual(progress, 1.0, accuracy: 0.001,
                       "Very small duration with larger position should clamp to 1.0")
    }
    
    func test_EDGE_playbackProgress_nanSafe() {
        // Ensure result is never NaN
        let progress = PlayerManager.playbackProgress(position: 0, duration: 0)
        XCTAssertFalse(progress.isNaN, "Progress must never be NaN")
    }
    
    // MARK: - Scenario: Restore + Play cycle
    
    @MainActor
    func test_Scenario_progressConsistencyAfterRestore() {
        // Simulates the mini player reading progress from AudioManager state
        // GIVEN: an episode at position 1312s with AVPlayer duration 3712s
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        audioManager.testableSetPlaybackState(position: 1312, duration: 3712)
        
        // WHEN: calculating progress for the mini player bar
        let progress = PlayerManager.playbackProgress(
            position: playerManager.currentPosition,
            duration: playerManager.currentDuration
        )
        
        // THEN: progress should be ~35%, NOT 4% or 95%+
        XCTAssertEqual(progress, 1312.0 / 3712.0, accuracy: 0.001,
                       "Progress should match position/duration exactly")
        XCTAssertGreaterThan(progress, 0.3, "Should be more than 30%")
        XCTAssertLessThan(progress, 0.4, "Should be less than 40%")
    }
    
    @MainActor
    func test_Scenario_progressDuringDurationLoading() {
        // GIVEN: position is set but duration is still 0 (AVPlayer loading)
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        audioManager.testableSetPlaybackState(position: 1312, duration: 0)
        
        // WHEN: calculating progress
        let progress = PlayerManager.playbackProgress(
            position: playerManager.currentPosition,
            duration: playerManager.currentDuration
        )
        
        // THEN: should be 0 (not infinity or NaN)
        XCTAssertEqual(progress, 0.0, accuracy: 0.001,
                       "Progress should be 0 when duration hasn't loaded")
    }
    
    @MainActor
    func test_Scenario_progressWithRSSDurationMismatch() {
        // GIVEN: RSS says duration is 32800s (bad metadata), but AVPlayer says 3712s
        // After AVPlayer loads, duration should be the AVPlayer value
        let audioManager = AudioManager()
        let playerManager = PlayerManager(audioManager: audioManager)
        
        // Simulate restore with RSS duration
        audioManager.testableSetPlaybackState(position: 1312, duration: 32800)
        let progressWithRSS = PlayerManager.playbackProgress(
            position: playerManager.currentPosition,
            duration: playerManager.currentDuration
        )
        
        // Then AVPlayer updates duration to real value
        audioManager.testableSetPlaybackState(position: 1312, duration: 3712)
        let progressWithAVPlayer = PlayerManager.playbackProgress(
            position: playerManager.currentPosition,
            duration: playerManager.currentDuration
        )
        
        // The AVPlayer progress should be higher since the real duration is shorter
        XCTAssertGreaterThan(progressWithAVPlayer, progressWithRSS,
                             "Real AVPlayer duration should yield higher progress than inflated RSS duration")
        XCTAssertEqual(progressWithRSS, 1312.0 / 32800.0, accuracy: 0.001)
        XCTAssertEqual(progressWithAVPlayer, 1312.0 / 3712.0, accuracy: 0.001)
    }

    // MARK: - Seeking from the progress band

    /// A tap on the band (the time labels included) or a mostly vertical swipe commits nothing on iOS; a deliberate sideways
    /// drag commits exactly the time under the finger on release, as the release notes promise.
    @MainActor
    func test_seekTarget_onlyADeliberateSidewaysDragSeeks() {
        let width: CGFloat = 400
        let duration: TimeInterval = 2550
        let cases: [(name: String, scrubbing: Bool, translation: CGSize, x: CGFloat, rtl: Bool, expected: TimeInterval?)] = [
            ("a plain tap on the remaining-time label", false, .zero, 360, false, nil),
            ("a tap that wobbles under the threshold", false, CGSize(width: 6, height: 3), 40, false, nil),
            ("a vertical swipe begun on the band", false, CGSize(width: 2, height: 120), 200, false, nil),
            ("a mostly vertical diagonal", false, CGSize(width: 30, height: 45), 230, false, nil),
            ("a sideways drag", false, CGSize(width: 80, height: 10), 200, false, 1275),
            ("a sideways drag, right to left", false, CGSize(width: -80, height: 4), 100, true, 1912.5),
            ("past the end clamps", false, CGSize(width: 120, height: 0), 520, false, 2550),
            ("a scrub that came back to its start still commits its preview", true, CGSize(width: 2, height: 1), 120, false, 765),
        ]
        for row in cases {
            let target = MiniPlayerSeekGesture.seekTarget(scrubbing: row.scrubbing, translation: row.translation, locationX: row.x,
                                                          width: width, duration: duration, rightToLeft: row.rtl,
                                                          requiresScrub: true)
            if let expected = row.expected {
                XCTAssertEqual(target ?? -1, expected, accuracy: 0.001, row.name)
            } else {
                XCTAssertNil(target, row.name)
            }
        }
        XCTAssertNil(MiniPlayerSeekGesture.seekTarget(scrubbing: true, translation: CGSize(width: 80, height: 0), locationX: 200,
                                                      width: width, duration: .nan, rightToLeft: false, requiresScrub: true),
                     "an unknown length seeks nowhere")
        XCTAssertNil(MiniPlayerSeekGesture.seekTarget(scrubbing: true, translation: CGSize(width: 80, height: 0), locationX: 200,
                                                      width: width, duration: 0, rightToLeft: false, requiresScrub: true))
        // The preview shows from the same rule, so it never shows a time a release would not commit.
        XCTAssertFalse(MiniPlayerSeekGesture.isScrub(CGSize(width: 2, height: 120), requiresScrub: true))
        XCTAssertTrue(MiniPlayerSeekGesture.isScrub(CGSize(width: 12, height: 3), requiresScrub: true))
        // The Mac keeps click-to-seek on its bar.
        XCTAssertEqual(MiniPlayerSeekGesture.seekTarget(scrubbing: false, translation: .zero, locationX: 100, width: width,
                                                        duration: duration, rightToLeft: false, requiresScrub: false) ?? -1,
                       637.5, accuracy: 0.001)
    }

    /// This platform's rule: iOS needs the drag, with the system's drag threshold (SwiftUI's own `DragGesture` default).
    @MainActor
    func test_iOSRequiresADragPastTheSystemThreshold() {
        XCTAssertTrue(MiniPlayerSeekGesture.requiresScrub)
        XCTAssertEqual(MiniPlayerSeekGesture.minimumDistance, 10)
    }

    /// The drag's preview, step by step, through a system-cancelled scrub. It latches once the drag is a scrub and
    /// holds until release, even if the finger comes back to its start or turns up and down; a tap or a vertical swipe never
    /// shows one. The same step feeds the gesture state that draws the bar and the latch the release reads, so a release
    /// commits exactly the preview that was showing.
    @MainActor
    func test_nextPreview_latchesOnceADragIsAScrub_andNeverShowsForATapOrAVerticalSwipe() {
        let width: CGFloat = 400
        let duration: TimeInterval = 2550
        let cases: [(name: String, previous: Double?, translation: CGSize, x: CGFloat, rtl: Bool, duration: TimeInterval,
                     requiresScrub: Bool, expected: Double?)] = [
            ("a plain tap", nil, .zero, 360, false, duration, true, nil),
            ("a tap that wobbles under the threshold", nil, CGSize(width: 6, height: 3), 40, false, duration, true, nil),
            ("a vertical swipe begun on the band", nil, CGSize(width: 2, height: 120), 200, false, duration, true, nil),
            ("a mostly vertical diagonal", nil, CGSize(width: 30, height: 45), 230, false, duration, true, nil),
            ("a sideways drag latches at the finger", nil, CGSize(width: 80, height: 10), 200, false, duration, true, 0.5),
            ("a sideways drag, right to left", nil, CGSize(width: -80, height: 4), 100, true, duration, true, 0.75),
            ("past the end clamps", nil, CGSize(width: 120, height: 0), 520, false, duration, true, 1),
            ("a scrub that came back to its start keeps its preview", 0.5, CGSize(width: 2, height: 1), 120, false, duration, true, 0.3),
            ("a scrub that turned vertical keeps its preview", 0.5, CGSize(width: 2, height: 120), 200, false, duration, true, 0.5),
            ("an unknown length shows none", 0.5, CGSize(width: 80, height: 0), 200, false, .nan, true, nil),
            ("a zero length shows none", nil, CGSize(width: 80, height: 0), 200, false, 0, true, nil),
            ("the Mac shows it from the first touch", nil, .zero, 100, false, duration, false, 0.25),
        ]
        for row in cases {
            let preview = MiniPlayerSeekGesture.nextPreview(previous: row.previous, translation: row.translation, locationX: row.x,
                                                            width: width, duration: row.duration, rightToLeft: row.rtl,
                                                            requiresScrub: row.requiresScrub)
            if let expected = row.expected {
                XCTAssertEqual(preview ?? -1, expected, accuracy: 0.0001, row.name)
            } else {
                XCTAssertNil(preview, row.name)
            }
        }
    }

    /// The policy is only as good as its wiring: the band's gesture takes the policy's threshold and asks it on release, and
    /// the preview that draws the bar and both time labels is gesture state. A system cancel never calls `onEnded`, and only
    /// gesture state resets itself then: with the preview in `@State` the bar and both labels stayed on it until the next drag.
    func test_nowPlayingBarSeeksThroughThePolicy() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/Components/NowPlayingBar.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(source.contains("DragGesture(minimumDistance: 0)"), "a touch-down must not start a seek")
        for needle in ["DragGesture(minimumDistance: MiniPlayerSeekGesture.minimumDistance)",
                       "@GestureState private var seekPreview", ".updating($seekPreview)",
                       "MiniPlayerSeekGesture.nextPreview(", "MiniPlayerSeekGesture.seekTarget("] {
            XCTAssertTrue(source.contains(needle), "NowPlayingBar no longer uses `\(needle)`")
        }
        for stale in ["@State private var isDraggingSeekBar", "@State private var dragProgress"] {
            XCTAssertFalse(source.contains(stale), "`\(stale)` would keep the preview on screen after a cancelled scrub")
        }
    }
}

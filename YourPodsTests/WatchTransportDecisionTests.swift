import XCTest
@testable import YourPods

/// The watch's play/pause rule. Compiled into the iOS app and the watch app.
/// `isPlaying` is the listener's intent; it stays true through a buffer stall, which is the point.
final class WatchTransportDecisionTests: XCTestCase {
    func test_action_followsTheCommandAndTheListenersIntent() {
        let rows: [(String, WatchTransportDecision.Command, Bool, WatchTransportDecision.Action)] = [
            ("toggle while playing or buffering pauses", .toggle, true, .pause),
            ("toggle while paused resumes", .toggle, false, .resume),
            ("pause while playing or buffering pauses", .pause, true, .pause),
            ("play while paused resumes", .play, false, .resume),
            ("EDGE: play while already playing does nothing", .play, true, .none),
            ("EDGE: pause while already paused does nothing", .pause, false, .none),
        ]
        for (name, command, isPlaying, expected) in rows {
            XCTAssertEqual(WatchTransportDecision.action(for: command, isPlaying: isPlaying), expected, name)
        }
    }

    // MARK: - System pause (audit 08.1 review)

    /// The watch has no interruption observer: after Siri, an alarm or a route drop the player is `.paused` while
    /// `isPlaying` stays true. A stall is `.waitingToPlayAtSpecifiedRate`, not `.paused`, so it still counts as playing.
    func test_effectiveIsPlaying_treatsASystemPauseAsPaused_butAStallAsPlaying() {
        let rows: [(String, Bool, Bool, Bool)] = [   // name, intent, playerIsPaused, expected
            ("playing", true, false, true),
            ("buffering (waiting to play) still counts as playing", true, false, true),
            ("system pause: intent says playing, player is paused", true, true, false),
            ("paused by the listener", false, true, false),
            ("EDGE: intent off while the player is not paused", false, false, false),
        ]
        for (name, intent, paused, expected) in rows {
            XCTAssertEqual(WatchTransportDecision.effectiveIsPlaying(intent: intent, playerIsPaused: paused), expected, name)
        }
    }

    func test_afterASystemPause_oneCommandResumes() {
        let isPlaying = WatchTransportDecision.effectiveIsPlaying(intent: true, playerIsPaused: true)
        XCTAssertEqual(WatchTransportDecision.action(for: .play, isPlaying: isPlaying), .resume, "AirPods Play after Siri must resume")
        XCTAssertEqual(WatchTransportDecision.action(for: .toggle, isPlaying: isPlaying), .resume, "one tap resumes")
        let buffering = WatchTransportDecision.effectiveIsPlaying(intent: true, playerIsPaused: false)
        XCTAssertEqual(WatchTransportDecision.action(for: .pause, isPlaying: buffering), .pause, "Pause during Buffering still pauses")
        XCTAssertEqual(WatchTransportDecision.action(for: .play, isPlaying: buffering), .none, "Play while buffering does nothing")
    }
}

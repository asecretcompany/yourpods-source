import Foundation

/// The watch's play/pause rule. Shared with the iOS app so `YourPodsTests` can test it.
/// `isPlaying` is the listener's intent, not `AVPlayer.timeControlStatus`: it stays true through a buffer stall,
/// so a Pause pressed while "Buffering…" shows still pauses.
enum WatchTransportDecision {
    enum Command { case play, pause, toggle }
    enum Action: Equatable { case pause, resume, none }

    /// Toggle flips the intent; Play only ever resumes and Pause only ever pauses, so a remote command that arrives
    /// in the state it asks for (AirPods Play while playing) does nothing instead of flipping it.
    static func action(for command: Command, isPlaying: Bool) -> Action {
        switch command {
        case .toggle: return isPlaying ? .pause : .resume
        case .play: return isPlaying ? .none : .resume
        case .pause: return isPlaying ? .pause : .none
        }
    }

    /// The `isPlaying` input to `action(for:isPlaying:)`. The watch has no interruption observer, so after Siri, an
    /// alarm or a route drop the player is `.paused` while the intent stays true: that counts as paused, so one Play
    /// resumes. A buffer stall is `.waitingToPlayAtSpecifiedRate`, not `.paused`, so it still counts as playing.
    static func effectiveIsPlaying(intent: Bool, playerIsPaused: Bool) -> Bool { intent && !playerIsPaused }
}

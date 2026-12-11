// YourPods/YourPods/Audio/NowPlayingPlaybackStateRule.swift
import MediaPlayer

/// What `MPNowPlayingInfoCenter.playbackState` should say. Pure, so the iOS suite
/// tests the rule the Mac reports through `AudioManager.onNowPlayingPlaybackStateChanged`.
/// Playing means the engine runs without an error, the rule the YourPods Menu shipped.
/// Buffering stays `.playing`, because the user hasn't halted playback.
enum NowPlayingPlaybackStateRule {
    static func state(hasItem: Bool, isPlaying: Bool, errorMessage: String?) -> MPNowPlayingPlaybackState {
        guard hasItem else { return .stopped }
        return isPlaying && errorMessage == nil ? .playing : .paused
    }
}

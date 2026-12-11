import CoreMedia
import Foundation

/// Pure display/recovery decisions; these helpers never create or control a player.
nonisolated public enum Playback {

    /// Identifies a stream ending far before its known duration.
    public static func isSpuriousCompletion(position: Double, duration: Double) -> Bool {
        guard duration.isFinite, position.isFinite else { return false }
        return duration > 30 && (duration - position) > 10
    }

    public static let maxStallRetries = 3

    /// Returns the 1, 2, 4 second retry delays, then nil after three attempts.
    public static func stallBackoff(attempt: Int) -> Double? {
        guard attempt >= 0, attempt < maxStallRetries else { return nil }
        return pow(2, Double(attempt))
    }

    /// Returns only valid, finite durations.
    public static func seconds(_ time: CMTime) -> Double? {
        guard time.isValid, time.seconds.isFinite else { return nil }
        return time.seconds
    }

    /// Playback errors outrank all states; sync errors never replace an active episode.
    public static func status(hasItem: Bool, isPlaying: Bool,
                       isBuffering: Bool, hasError: Bool,
                       isLoading: Bool = false,
                       hasSyncError: Bool = false) -> BarStatus {
        if hasError { return .error }
        if isLoading { return .buffering }
        if !hasItem { return hasSyncError ? .needsAttention : .idle }
        if isBuffering { return .buffering }
        return isPlaying ? .playing : .paused
    }
}

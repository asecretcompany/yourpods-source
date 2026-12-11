import Foundation

/// Whether the audio the listener has loaded runs a different length from the audio Ultra measured, so Ultra's times (the
/// transcript's, the chapters', the moments' and the topic parts') are only approximate for this copy.
///
/// The web's `isTimelineShifted`, plus `UltraCaveat`'s "the loaded copy is this episode" condition. A pure comparison of two values
/// a view already holds: it reads nothing, writes nothing and is safe to call on every render.
enum UltraTimelineShift {
    /// How far the two lengths may differ, in seconds, before the times are called approximate (the web's tolerance).
    static let toleranceSec: TimeInterval = 2

    /// - Parameters:
    ///   - loadedDuration: the length of the loaded audio, in seconds, as the player reports it.
    ///   - measuredDurationSec: the length Ultra measured for the episode, or nil when it holds none.
    ///   - loadedMatches: whether the loaded audio is this episode at all.
    /// - Returns: false unless `loadedMatches`; false for a nil or zero measured length, a zero or non-finite loaded length, and a
    ///   difference of at most `toleranceSec`.
    static func isShifted(loadedDuration: TimeInterval, measuredDurationSec: Int?, loadedMatches: Bool) -> Bool {
        guard loadedMatches, let measuredDurationSec, measuredDurationSec > 0, loadedDuration.isFinite, loadedDuration > 0 else { return false }
        return abs(loadedDuration - TimeInterval(measuredDurationSec)) > toleranceSec
    }
}

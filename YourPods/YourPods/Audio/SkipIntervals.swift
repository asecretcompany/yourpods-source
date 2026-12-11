import Foundation

/// How far a manual skip moves, in seconds, for the episode that is loaded.
///
/// `AudioManager.skipIntervals` holds the resolved pair, and every surface reads it: the player buttons with their glyphs
/// and VoiceOver labels, the lock screen, CarPlay and headphones (`MPRemoteCommandCenter`), AirPods double-tap, the Live
/// Activity and widgets, Siri, the Mac menu bar and keyboard commands, and Watch skips relayed to the phone. Standalone Watch
/// playback is the exception: it uses the global.
struct SkipIntervals: Equatable, Sendable {
    var forward: Int
    var backward: Int
}

extension SkipIntervals {
    /// The last resort: no show value and no global.
    static let fallback = SkipIntervals(forward: 30, backward: 15)

    /// Per direction: the show's own value, else the global, else 30/15. A show value outside
    /// `PodcastSettings.validSkipDistance` is ignored, so a damaged local blob can never make a 0-second skip.
    static func resolve(show: PodcastSettings?, globalForward: Int?, globalBackward: Int?) -> SkipIntervals {
        func own(_ value: Int?) -> Int? { value.flatMap { PodcastSettings.validSkipDistance.contains($0) ? $0 : nil } }
        return SkipIntervals(forward: own(show?.skipForwardSeconds) ?? globalForward ?? fallback.forward,
                             backward: own(show?.skipBackwardSeconds) ?? globalBackward ?? fallback.backward)
    }
}

/// Skip Outro, the one rule for play time (`PlayerManager`'s `settingsResolver`) and the mid-episode tracking
/// (`PlayerManager.startTrackingSkipIntervals`): a change to it reaches the loaded episode at once.
enum SkipOutro {
    /// The show's own Skip Outro, else the global, else 0.
    static func resolve(show: PodcastSettings?, global: Int?) -> Int {
        show?.skipOutroSeconds ?? global ?? 0
    }
}

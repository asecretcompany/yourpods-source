import Foundation

// MARK: - Clip range

/// A bounded range of one episode: the receiving side of a clip share
/// (`yourpods://episode?…&t=<start>&tEnd=<end>`).
///
/// Only ever built from a range that already passed `DeepLinkParser.honoredClipEnd`,
/// so `endSec > startSec` and `startSec >= 0` hold for every value in circulation.
/// A link whose `tEnd` is missing, zero, unparseable or not after `t` never produces
/// one of these, and the app then behaves exactly as it did before clips existed.
struct PlaybackClipRange: Equatable, Hashable, Sendable {
    let startSec: Int
    let endSec: Int
    /// What reaching `endSec` does. A shared clip pauses there; a segment hands off to
    /// the next one. One bound, two endings — segment playback reuses this rather than
    /// a parallel mechanism.
    let onEnd: ClipEndAction

    init(startSec: Int, endSec: Int, onEnd: ClipEndAction = .pause) {
        self.startSec = startSec
        self.endSec = endSec
        self.onEnd = onEnd
    }
}

/// What a bounded range does when the playhead reaches its end.
enum ClipEndAction: Hashable, Sendable {
    /// A shared clip: pause there and offer Replay / Play Full Episode.
    /// Any plain "play" afterwards continues the full episode.
    case pause
    /// A segment: report the end through `AudioManager.onSegmentEvent`, so whatever drives
    /// segment playback can load the next one. Never releases into the rest of the episode:
    /// seeks keep the bound, and a resume after the last segment re-arms it.
    case handOff
}

// MARK: - Clip playback state

/// Where the player stands with respect to a clip.
///
/// One value rather than two flags, so "armed" and "ended" can never both be true.
///
/// - `armed`: the bound is live. `AudioManager` pauses when the playhead reaches
///   `range.endSec`, and Skip Outro is suspended so it cannot cut the clip short.
/// - `ended`: the clip reached its end and playback paused there. The bound itself is
///   already gone, which is what makes any plain "play" — the lock screen, CarPlay, the
///   watch, headphones — simply continue the full episode. The state only survives to
///   drive the Replay Clip / Play Full Episode affordance.
///
/// Neither state is ever a completion: reaching `endSec` does not mark the episode
/// played, does not auto-advance, and suppresses the position-based leave rules for
/// the episode while it lasts.
enum ClipPlaybackState: Equatable, Sendable {
    case none
    case armed(itemId: String, range: PlaybackClipRange)
    case ended(itemId: String, range: PlaybackClipRange)

    /// The episode this state is about, or nil when there is no clip.
    var itemId: String? {
        switch self {
        case .none: return nil
        case .armed(let id, _), .ended(let id, _): return id
        }
    }

    /// The clip's range, or nil when there is no clip.
    var range: PlaybackClipRange? {
        switch self {
        case .none: return nil
        case .armed(_, let range), .ended(_, let range): return range
        }
    }

    /// True while the bound is live for `itemId`.
    func isArmed(for itemId: String?) -> Bool {
        guard let itemId, case .armed(let id, _) = self else { return false }
        return id == itemId
    }

    /// True while `itemId` is a segment playing under its hand-off bound — armed,
    /// or parked at the end of the last moment.
    func isSegment(for itemId: String?) -> Bool {
        covers(itemId) && range?.onEnd == .handOff
    }

    /// True when `itemId` was last being listened to as a clip — armed or ended.
    ///
    /// While this holds, the playhead's position says where the *clip* stopped, not how
    /// much of the episode the listener heard, so no position-based completion rule may
    /// read it as a finish.
    func covers(_ itemId: String?) -> Bool {
        guard let itemId else { return false }
        return self.itemId == itemId
    }
}

// MARK: - Segment events

/// What the engine tells whatever drives segment playback about a moment it is playing.
///
/// `AudioManager` raises these only while a segment is loaded (or its session is open);
/// an ordinary episode never produces one. The driver, not the engine, decides what
/// plays next.
enum SegmentPlaybackEvent: Equatable, Sendable {
    /// The playhead reached the moment's end (or the file ran out inside it).
    case reachedEnd(itemId: String)
    /// Next / previous from anywhere — the player, the lock screen, headphones, CarPlay.
    case requestNext
    case requestPrevious
    /// The engine paused or resumed a moment, whoever asked.
    case paused
    case resumed
    /// The session is over without the driver ending it: the listener started an
    /// ordinary episode, or playback was stopped.
    case sessionEnded
    /// The session is over because another episode started playing over it (`playEpisode`), as opposed to
    /// playback being stopped (`.sessionEnded`). `byItemId` is the episode that took over.
    case sessionReplaced(byItemId: String)
    /// A segment item's stream recovery gave up (`AudioManager.maxRecoveryAttempts` spent) and
    /// the engine stopped. Raised once per terminal failure, for a segment item only; an ordinary
    /// episode's failure is the listener's to see and raises nothing. A failed part ends the run:
    /// it never skips ahead to the next part.
    case failed(itemId: String)
}

/// The engine segment playback drives: `PlayerManager` in the app. A caller opens a
/// session (the listener's episode is set aside, locally, with nothing pushed), loads
/// bounded `QueueItem`s one at a time, and closes the session to put the listener's
/// episode back, paused and unloaded. The engine reports what happens through
/// `AudioManager.onSegmentEvent`.
@MainActor
protocol PlaylistSegmentEngine: AnyObject {
    /// True while a segment session holds the engine (the listener's episode set aside).
    var isInSegmentSession: Bool { get }
    /// Absolute seconds within the loaded episode FILE.
    var enginePosition: TimeInterval { get }
    var engineIsPlaying: Bool { get }
    /// The engine means to play, even while a stall or a load holds `engineIsPlaying` false. The resume rule reads this
    /// one: a listener whose episode was buffering when a topic started still gets it back afterwards.
    var engineIntendsPlayback: Bool { get }
    /// Set the listener's episode aside (locally — nothing is pushed) and open a session.
    func beginSegmentSession()
    /// Load one segment, playing it when `autoPlay` is true and loading it paused otherwise. Returns once the
    /// load has settled. A paused load honours a Play that arrives while it is still in flight.
    ///
    /// `keepingRate` keeps the engine's current playback rate instead of resolving the segment's show's speed, which is what
    /// a load does otherwise. A run's later parts keep the rate the listener chose in it (A5); only its
    /// first load resolves the show's speed. There is deliberately no default: a witness that drifts must fail to compile.
    func loadSegment(_ item: QueueItem, autoPlay: Bool, keepingRate: Bool) async
    /// Seek inside the loaded segment (the segment's own bound is kept, as for any seek in a clip).
    func seekSegment(to seconds: TimeInterval)
    /// Pause/resume the segment. The engine reports both back as `.paused` / `.resumed`.
    func pauseSegment()
    func resumeSegment()
    /// Close the session and put the listener's episode back, paused and unloaded.
    func endSegmentSession()
}

extension PlaylistSegmentEngine {
    /// Load and play one segment, at its show's resolved speed.
    func loadSegment(_ item: QueueItem) async {
        await loadSegment(item, autoPlay: true, keepingRate: false)
    }
}

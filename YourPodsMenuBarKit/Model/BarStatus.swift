import Foundation

/// Playback state glyphs and distinct framework-localized VoiceOver labels.
nonisolated public enum BarStatus: String, Sendable, CaseIterable {
    case idle
    case buffering
    case playing
    case paused
    case error
    case needsAttention

    public var symbolName: String? {
        switch self {
        case .idle, .buffering: "waveform"
        case .playing: "play.fill"
        case .paused: "pause.fill"
        case .error: "exclamationmark.triangle.fill"
        case .needsAttention: nil
        }
    }

    public var accessibilityDescription: String {
        switch self {
        case .idle: KitLocalization.text("YourPods — nothing playing")
        case .buffering: KitLocalization.text("YourPods — loading")
        case .playing: KitLocalization.text("YourPods — playing")
        case .paused: KitLocalization.text("YourPods — paused")
        case .error: KitLocalization.text("YourPods — error")
        case .needsAttention: KitLocalization.text("YourPods — sync needs attention")
        }
    }

    /// Idle sync attention uses a brand mark, separate from the playback triangle.
    public var usesBrandMark: Bool { self == .needsAttention }
    /// Sync attention must never dim an otherwise available player.
    public var appearsDisabled: Bool { false }
    /// The attention state badges its brand mark without implying failed playback.
    public var showsAttentionBadge: Bool { self == .needsAttention }

    public var pulses: Bool { self == .buffering }

    public var isPlaying: Bool { self == .playing }

    public var hasEpisode: Bool { self == .playing || self == .paused || self == .buffering }
}

import Foundation

/// Panel key mapping: Enter selects a row, Space toggles playback, Escape closes.
nonisolated public enum PanelKey: Sendable, Equatable {
    case up, down, activate, togglePlayPause, escape

    /// Whether the auto-repeat of a held key keeps acting. The arrows keep moving the
    /// cursor; Space and Return act once per press, or holding one slightly too long
    /// would flap playback or replay the row several times over.
    public var repeatsWhileHeld: Bool {
        switch self {
        case .up, .down: true
        case .activate, .togglePlayPause, .escape: false
        }
    }

    /// Computes from from presentation values.
    public static func from(keyCode: UInt16, characters: String?) -> PanelKey? {
        switch keyCode {
        case 126: return .up
        case 125: return .down
        case 36, 76: return .activate
        case 49: return .togglePlayPause
        case 53: return .escape
        default: break
        }
        return nil
    }
}

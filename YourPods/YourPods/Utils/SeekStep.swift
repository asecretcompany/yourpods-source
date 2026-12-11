import Foundation

/// The seek interval used by the mini player's keyboard and VoiceOver controls.
enum SeekStep {
    enum Direction: Equatable { case backward, forward }

    /// Seconds to add to the position: negative for `.backward`.
    static func seconds(_ direction: Direction, skipBack: Int, skipForward: Int) -> Double {
        switch direction {
        case .backward: return -Double(skipBack)
        case .forward: return Double(skipForward)
        }
    }
}

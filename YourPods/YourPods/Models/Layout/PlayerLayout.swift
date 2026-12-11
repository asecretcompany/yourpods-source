import SwiftUI

/// Stateless layout policy for players on systems without ArrangementView.
enum PlayerLayout {
    static func preferredAxis(for size: CGSize, isAccessibilitySize: Bool) -> Axis {
        !isAccessibilitySize && size.width >= 640 && size.width > size.height ? .horizontal : .vertical
    }

    /// Fits the artwork to its usable pane, after padding, without inventing a minimum size.
    static func artworkSide(in availableSize: CGSize) -> CGFloat {
        guard availableSize.width.isFinite, availableSize.height.isFinite,
              availableSize.width > 0, availableSize.height > 0 else { return 0 }
        return min(availableSize.width, availableSize.height, 300)
    }

    #if os(iOS)
    /// Whether the full player's controls leave room for the episode's notes: regular width (iPad, the unfolded Duo). Compact width
    /// (iPhone, the folded Duo, a narrow iPad split) keeps the player as it was. Every Mac window has room.
    static func hasRoomForNotes(horizontalSizeClass: UserInterfaceSizeClass?) -> Bool {
        horizontalSizeClass == .regular
    }
    #endif

    /// Whether the full player shows the episode's notes under its controls: where there is room, and only when there are notes.
    static func showsNotes(hasRoom: Bool, notes: String?) -> Bool {
        guard hasRoom, let notes else { return false }
        return notes.contains(where: { !$0.isWhitespace })
    }
}

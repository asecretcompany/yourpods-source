import Foundation

/// Panel positioning in AppKit screen coordinates, with no window access.
nonisolated public enum PanelPlacement {
    public static let gap: CGFloat = 6
    public static let edgeInset: CGFloat = 8

    /// Computes origin from presentation values.
    public static func origin(size: CGSize, anchor: CGRect?, visibleFrame: CGRect) -> CGPoint {
        let anchor = anchor.flatMap { $0.maxY > visibleFrame.maxY ? $0 : nil }

        let desired: CGPoint = if let anchor {
            CGPoint(x: anchor.midX - size.width / 2, y: anchor.minY - gap - size.height)
        } else {
            CGPoint(x: visibleFrame.maxX - size.width - edgeInset,
                    y: visibleFrame.maxY - size.height - edgeInset)
        }

        return CGPoint(
            x: clamp(desired.x,
                     low: visibleFrame.minX + edgeInset,
                     high: visibleFrame.maxX - size.width - edgeInset),
            y: clamp(desired.y,
                     low: visibleFrame.minY + edgeInset,
                     high: visibleFrame.maxY - size.height))
    }

    /// Computes screenIndex from presentation values.
    public static func screenIndex(anchor: CGRect?, mouse: CGPoint, frames: [CGRect]) -> Int? {
        guard !frames.isEmpty else { return nil }
        if let anchor, let i = frames.firstIndex(where: { $0.intersects(anchor) }) { return i }
        if let i = frames.firstIndex(where: { $0.contains(mouse) }) { return i }
        return 0
    }

    /// Where the panel's bottom-left corner goes, given every display's geometry.
    ///
    /// The display is chosen from the full `frames`, because the status item (and the pointer
    /// when it is clicked) sits in the menu bar strip, which `visibleFrames` exclude. Only
    /// then is the panel clamped to that display's `visibleFrame`. `frames[i]` and
    /// `visibleFrames[i]` describe the same display.
    public static func origin(size: CGSize, anchor: CGRect?, mouse: CGPoint,
                              frames: [CGRect], visibleFrames: [CGRect]) -> CGPoint? {
        guard let index = screenIndex(anchor: anchor, mouse: mouse, frames: frames),
              visibleFrames.indices.contains(index) else { return nil }
        return origin(size: size, anchor: anchor, visibleFrame: visibleFrames[index])
    }

    private static func clamp(_ value: CGFloat, low: CGFloat, high: CGFloat) -> CGFloat {
        max(min(value, high), low)
    }
}

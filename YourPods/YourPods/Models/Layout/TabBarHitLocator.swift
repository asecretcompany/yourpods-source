import CoreGraphics

/// Which tab a point on the tab bar lands on, read from the frames of the bar's buttons alone.
///
/// UIKit gives no public way to ask a `UITabBar` which item sits under a point. What it does expose is that each item is a
/// `UIControl` inside the bar, drawn in item order. iOS 26 draws every button twice, a plain layer and a selected layer at the
/// same frame, so the frames are de-duplicated first. Anything that doesn't add up to one frame per item answers nil, and the
/// caller does nothing: a long press that misfires on the wrong tab is worse than one that doesn't fire.
enum TabBarHitLocator {
    /// The item index under `point`, in the bar's item order, or nil.
    static func index(at point: CGPoint, buttonFrames: [CGRect], itemCount: Int, rightToLeft: Bool) -> Int? {
        var unique: [CGRect] = []
        for frame in buttonFrames where !unique.contains(where: { isSame($0, frame) }) { unique.append(frame) }
        let xs = unique.map(\.midX), ys = unique.map(\.midY)
        guard itemCount > 0, unique.count == itemCount, let minX = xs.min(), let maxX = xs.max(),
              let minY = ys.min(), let maxY = ys.max() else { return nil }
        // A bar drawn down the side of the screen (iPhone Duo) orders its items top to bottom.
        let vertical = maxY - minY > maxX - minX
        var ordered = unique.sorted { vertical ? $0.minY < $1.minY : $0.minX < $1.minX }
        if rightToLeft && !vertical { ordered.reverse() }
        // Neighboring buttons overlap, so a point can sit in two: the nearer center wins.
        let candidates = ordered.indices.filter { ordered[$0].contains(point) }
        return candidates.min { distance(point, ordered[$0], vertical) < distance(point, ordered[$1], vertical) }
    }

    /// The same, over the bar's buttons grouped by the layer that draws them (one group per superview).
    ///
    /// While a finger is down iOS animates one layer (the pressed button grows) and not the other, so the two layers' frames
    /// stop pairing up. Each layer is read on its own, and the first that maps the point to a single item answers.
    static func index(at point: CGPoint, buttonLayers: [[CGRect]], itemCount: Int, rightToLeft: Bool) -> Int? {
        for layer in buttonLayers {
            if let index = index(at: point, buttonFrames: layer, itemCount: itemCount, rightToLeft: rightToLeft) { return index }
        }
        return nil
    }

    private static func isSame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 1 && abs(a.minY - b.minY) < 1 && abs(a.width - b.width) < 1 && abs(a.height - b.height) < 1
    }

    private static func distance(_ point: CGPoint, _ frame: CGRect, _ vertical: Bool) -> CGFloat {
        vertical ? abs(point.y - frame.midY) : abs(point.x - frame.midX)
    }
}

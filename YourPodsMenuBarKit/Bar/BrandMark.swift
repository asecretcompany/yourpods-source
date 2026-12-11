import AppKit

/// The YourPods mark in the menu bar.
///
/// The art is **not** redrawn. `Resources/Brand/YourPodsMark.png` is the shipping iOS
/// app icon — `YourPods1024.png` — thresholded on luminance to a monochrome template
/// and trimmed to the mark, so the menu bar and the app icon cannot drift apart the way
/// two separately-maintained drawings would. Regenerating it is a one-liner over the
/// same source.
///
/// Sizing was measured rather than guessed (2026-08-24): at 15 pt the ring, orbit and
/// cloud collapse into a blob, and thickening the strokes first makes it worse — the
/// counters fill in. At 19 pt in the 30 pt menu bar every element still reads.
enum BrandMark {

    /// Measured: the smallest height at which the ring, the play triangle and the orbit
    /// are all still distinguishable at 1×.
    static let preferredHeight: Double = 19

    /// The signed-out marker. Drawn as a knockout badge at the shoulder, the way SF
    /// Symbols badges are, so it reads at any tint.
    enum Badge: String, Sendable, CaseIterable {
        case none
        case exclamation
    }

    /// Loaded once. `NSImage` is expensive to build and the bar redraws every frame
    /// while the marquee or the visualizer is running.
    static var resourceURL: URL? { KitLocalization.bundle.url(forResource: "YourPodsMark", withExtension: "png") }

    static let template: NSImage? = {
        guard let url = resourceURL, let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        return image
    }()

    /// The badge overhangs the mark's square, so the bar has to budget for it rather
    /// than assume the glyph is as wide as it is tall.
    static func width(forHeight height: Double, badge: Badge) -> Double {
        badge == .none ? height : height * 1.14
    }

    /// - Parameters:
    ///   - rect: the square the mark occupies. The badge is drawn at its bottom-right
    ///     shoulder and extends a little beyond it.
    ///   - tint: resolved by the caller against the *menu bar's* appearance.
    ///   - badgeTint: the badge is the one thing that must not dim with the mark —
    ///     a signed-out bar is drawn dimmed, and dimming the "sign in" marker along
    ///     with it would mute the only prompt on screen.
    static func draw(in rect: NSRect, tint: NSColor, badge: Badge,
                     badgeTint: NSColor? = nil) {
        guard let template, let context = NSGraphicsContext.current else { return }

        // One transparency layer for the whole mark: the badge is separated from the
        // artwork by erasing, and destination-out has to act on the mark alone rather
        // than on whatever the bar has already drawn behind it.
        context.saveGraphicsState()
        let bleed = rect.insetBy(dx: -rect.width * 0.3, dy: -rect.height * 0.3)
        context.cgContext.beginTransparencyLayer(in: bleed, auxiliaryInfo: nil)
        context.imageInterpolation = .high

        BarInk.drawTinted(template, in: rect, tint: tint)

        if badge != .none {
            drawBadge(in: rect, tint: badgeTint ?? tint, context: context)
        }

        context.cgContext.endTransparencyLayer()
        context.restoreGraphicsState()
    }

    private static func drawBadge(in rect: NSRect, tint: NSColor,
                                  context: NSGraphicsContext) {
        let side = rect.width
        let radius = side * 0.21
        let centre = NSPoint(x: rect.maxX - radius * 0.55, y: rect.minY + radius * 0.55)
        // Wide enough to survive 1×, where a hairline gap erases to nothing.
        let gap = max(0.75, side * 0.055)

        func disc(_ r: Double) -> NSBezierPath {
            NSBezierPath(ovalIn: NSRect(x: centre.x - r, y: centre.y - r,
                                        width: r * 2, height: r * 2))
        }

        // Punch a clear ring so the badge separates from the artwork it overlaps.
        erase(disc(radius + gap), context: context)

        tint.setFill()
        disc(radius).fill()

        // The exclamation is knocked out of the disc rather than drawn on top of it,
        // so it works whatever colour the menu bar asks for.
        let stemWidth = max(0.75, radius * 0.30)
        erase(NSBezierPath(roundedRect: NSRect(x: centre.x - stemWidth / 2,
                                               y: centre.y - radius * 0.08,
                                               width: stemWidth,
                                               height: radius * 0.70),
                           xRadius: stemWidth / 2, yRadius: stemWidth / 2),
              context: context)
        let dotRadius = stemWidth * 0.55
        erase(NSBezierPath(ovalIn: NSRect(x: centre.x - dotRadius,
                                          y: centre.y - radius * 0.62,
                                          width: dotRadius * 2,
                                          height: dotRadius * 2)),
              context: context)
    }

    private static func erase(_ path: NSBezierPath, context: NSGraphicsContext) {
        context.saveGraphicsState()
        context.compositingOperation = .destinationOut
        NSColor.black.setFill()
        path.fill()
        context.restoreGraphicsState()
    }
}

/// Drawing that the bar and the mark share.
enum BarInk {
    /// Draws a template image in `tint`.
    ///
    /// AppKit does **not** tint a template image drawn through `NSImage.draw(in:…)` —
    /// measured 2026-08-24: the artwork's own pixels come out, which for an SF Symbol
    /// means black in every appearance. Template tinting is something `NSImageView` and
    /// cells do; a hand-drawn view has to do it itself. Compositing source-atop inside
    /// a transparency layer keeps the glyph's own antialiasing, so the coverage is
    /// identical to the untinted draw — only the colour changes.
    static func drawTinted(_ image: NSImage, in rect: NSRect, tint: NSColor) {
        guard let context = NSGraphicsContext.current else { return }
        context.saveGraphicsState()

        // The opacity is applied to the **layer**, and the fill is done with the tint
        // at full strength. Filling source-atop with a translucent colour instead
        // *blends* it into the artwork's own black, so a dimmed white came out as
        // opaque mid-grey — measured 2026-08-25: a 45% white tint produced 0 white
        // pixels and 3021 grey ones, which on a dark menu bar is a dark smudge beside
        // white system icons. Alpha belongs to the whole glyph, not to the ink.
        let opacity = tint.alphaComponent
        let opaqueTint = tint.withAlphaComponent(1)
        context.cgContext.setAlpha(opacity)

        context.cgContext.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1,
                   respectFlipped: true, hints: nil)
        opaqueTint.set()
        rect.fill(using: .sourceAtop)
        context.cgContext.endTransparencyLayer()

        context.restoreGraphicsState()
    }
}

extension BarStatus {
    var badge: BrandMark.Badge { showsAttentionBadge ? .exclamation : .none }
}

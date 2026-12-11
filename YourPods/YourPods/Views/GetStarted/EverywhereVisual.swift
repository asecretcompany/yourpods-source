import SwiftUI

/// The abstract "Listen everywhere" picture (spec D), on the welcome page and at the top of the everywhere sheet: one line runs
/// unbroken through five outlined devices (phone, Lock Screen, car dashboard, watch, laptop) and a playhead travels it, so
/// "one listen, carried everywhere" reads at a glance. Drawn, not pictured: paths in the tint (the app's accent, or Graphite on a
/// Mac set to it) and the primary colour, no bitmap and no words, so nothing to translate and both themes work.
///
/// Two fits (`EverywhereLayout.Style`). `.row`, the sheet's header: every device inside the frame; it fills the width offered and
/// takes its natural height, or a shorter one when the caller gives one, but not less than `EverywhereLayout.minimumHeight`
/// (64 pt) unless its natural height is lower still. A wider canvas keeps the devices centred at a capped size and only the line
/// grows to the edges. `.hero`, the welcome page: larger, so on a phone the first and last devices run off the edges into a faded
/// band, as if the row went on; on a wide window the whole row fits and nothing is cut.
///
/// The loop is calm and cheap: a `TimelineView` at 30 frames a second redraws one `Canvas` from the clock, with no state written
/// per frame and nothing read from the app. Each showing (each `onAppear`) opens with the playhead entering from the left;
/// scrolled out of view the clock pauses, and scrolled back it carries on where it stopped. Under Reduce Motion it shows a still
/// drawing (the whole line lit, the playhead resting in the car, the car drawn as the device playing) rather than a frozen frame.
///
/// VoiceOver reads it as one image with one label, `EverywhereRows.visualLabel`, which names the Mac only once the Mac build is on
/// the listing. The laptop stays in the art either way: it is a picture, not a claim.
struct EverywhereVisual: View {
    var macIsOnTheAppStore: Bool = GetStartedLinks.macIsOnTheAppStore
    /// How the row is fitted to the frame: `.row` keeps every device inside it (the sheet), `.hero` lets the ends bleed off a
    /// phone-width frame (the welcome page).
    var style: EverywhereLayout.Style = .row

    /// The devices, drawn left to right in this order: the listen starts on the phone, carries on from its Lock Screen into the
    /// car, then on the watch, then at the desk.
    enum Device: CaseIterable { case phone, lockScreen, car, watch, laptop }

    /// Seconds for one loop of the playhead.
    static let period: TimeInterval = 6

    /// Where in its loop the playhead is: a 0..<1 sawtooth over `period`. Zero for a non-positive time or period.
    static func playheadFraction(elapsed: TimeInterval, period: TimeInterval) -> Double {
        guard elapsed > 0, period > 0 else { return 0 }
        return elapsed.truncatingRemainder(dividingBy: period) / period
    }

    /// What the art shows at `elapsed`: the loop's fraction, or nil, the still drawing, when Reduce Motion is on.
    static func shownFraction(elapsed: TimeInterval, reduceMotion: Bool) -> Double? {
        guard MotionPreference.allowsLoopingEffects(reduceMotion: reduceMotion) else { return nil }
        return playheadFraction(elapsed: elapsed, period: period)
    }

    /// Where each showing of the row starts in the loop: a little way in, so the first frame already has the playhead, fully
    /// shown, entering from the left with the line behind it lit, its halo clear of the faded edge.
    static let openingPhase = 0.06

    /// The opening phase for a fit. The hero's line starts off the frame, behind the cut phone, so it opens further in, with the
    /// playhead past the faded edge.
    static func openingPhase(for style: EverywhereLayout.Style) -> Double {
        switch style {
        case .row: openingPhase
        case .hero: 0.13
        }
    }

    /// Seconds into the loop at `date` for a showing of `style` that started at `start`: the opening phase plus the time since,
    /// never less. With no start yet (a renderer, or the frame before `onAppear`) it is the opening frame.
    static func elapsed(at date: Date, since start: Date?, style: EverywhereLayout.Style = .row) -> TimeInterval {
        let opening = openingPhase(for: style) * period
        guard let start else { return opening }
        return opening + max(0, date.timeIntervalSince(start))
    }

    /// Where the clock's start moves when the picture scrolls back into view: on by the time it spent out of view, so the loop
    /// carries on where it paused rather than jumping ahead or starting over. Unchanged if it never paused (or the clock ran
    /// backwards); now, if nothing had started.
    static func resumedStart(_ start: Date?, pausedAt: Date?, now: Date) -> Date {
        guard let start else { return now }
        guard let pausedAt else { return start }
        return start.addingTimeInterval(max(0, now.timeIntervalSince(pausedAt)))
    }

    /// Whether the clock stops: under Reduce Motion, when the picture is not in the hierarchy, or when it is scrolled out of view.
    static func isPaused(reduceMotion: Bool, isOnScreen: Bool, isScrollVisible: Bool) -> Bool {
        !MotionPreference.allowsLoopingEffects(reduceMotion: reduceMotion) || !isOnScreen || !isScrollVisible
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Written only on appear, disappear and a scroll-visibility change, never per frame.
    @State private var isOnScreen = false
    @State private var isScrollVisible = true
    @State private var startDate: Date?
    @State private var pausedAt: Date?

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0,
                                paused: Self.isPaused(reduceMotion: reduceMotion, isOnScreen: isOnScreen,
                                                      isScrollVisible: isScrollVisible))) { timeline in
            EverywhereArt(fraction: Self.shownFraction(elapsed: Self.elapsed(at: timeline.date, since: startDate, style: style),
                                                       reduceMotion: reduceMotion),
                          style: style)
        }
        .onAppear {
            startDate = Date()
            pausedAt = nil
            isOnScreen = true
        }
        .onDisappear { isOnScreen = false }
        .onScrollVisibilityChange(threshold: 0.05) { visible in
            if visible, !isScrollVisible {
                startDate = Self.resumedStart(startDate, pausedAt: pausedAt, now: Date())
                pausedAt = nil
            } else if !visible, isScrollVisible {
                pausedAt = Date()
            }
            isScrollVisible = visible
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(EverywhereRows.visualLabel(macIsOnTheAppStore: macIsOnTheAppStore))
        .accessibilityAddTraits(.isImage)
    }
}

/// One frame of the picture: `fraction` is the moment in the loop, nil is the still drawing. Separate from the clock so a test can
/// render any moment, and the still, through `ImageRenderer`.
struct EverywhereArt: View {
    /// The moment in the loop to draw, 0..<1 (see `EverywhereVisual.playheadFraction`); nil draws the still that Reduce Motion
    /// shows.
    let fraction: Double?
    /// How the row is fitted to the frame.
    var style: EverywhereLayout.Style = .row

    /// The share of the loop the playhead spends travelling; the rest holds the lit line, then fades it before the next pass.
    static let travel = 0.78

    /// How lit the played line and the devices are at `fraction`: rising from 0 at the start, full while the playhead travels and
    /// holds, back to 0 before the wrap, so the jump from 1 to 0 shows nothing.
    static func envelope(_ fraction: Double) -> Double {
        smoothstep(0, 0.02, fraction) * (1 - smoothstep(0.86, 0.98, fraction))
    }

    /// How visible the playhead is at `fraction`: fading in over the first moments, out as it leaves the right edge.
    static func headAlpha(_ fraction: Double) -> Double {
        smoothstep(0, 0.04, fraction) * (1 - smoothstep(travel - 0.05, travel, fraction))
    }

    /// The unplayed track's opacity: quiet in light mode, a little stronger in dark, where it would vanish against black.
    static func trackOpacity(for scheme: ColorScheme) -> Double {
        scheme == .dark ? 0.24 : 0.16
    }

    /// The unplayed track's width as a share of the played line's: thinner, so played and unplayed differ by weight as well as
    /// colour (a grey accent has no hue to tell them apart).
    static let trackWidthShare: CGFloat = 0.5

    /// How one device is inked. `strokeScale` multiplies its outline's width; `outline` is the neutral outline's opacity; `screen`
    /// the tint over its screen; `art` the tint of its artwork square.
    struct Ink: Equatable {
        let strokeScale: CGFloat
        let outline: Double
        let screen: Double
        let art: Double
    }

    /// The ink for a device `lit` (0...1, the playhead has passed it) and `active` (0...1, the playhead is in it). Lit fills the
    /// artwork square; active draws the outline heavier, in the tint, over a fuller screen. Weight and fill carry the meaning, so
    /// it reads with a grey accent too.
    static func ink(lit: Double, active: Double) -> Ink {
        Ink(strokeScale: 1 + 0.8 * active, outline: 0.42 + 0.22 * lit, screen: 0.035 + 0.07 * lit + 0.1 * active,
            art: 0.16 + 0.78 * lit)
    }

    var body: some View {
        NaturalHeight(style: style) {
            Canvas { context, size in
                Self.draw(fraction: fraction, style: style, in: &context, size: size)
            }
        }
    }

    // MARK: - Drawing

    /// The tint at `opacity`: whatever tint the surrounding UI sets, the app's accent colour by default.
    private static func tint(_ opacity: Double = 1) -> GraphicsContext.Shading {
        .style(TintShapeStyle().opacity(opacity))
    }

    private static func draw(fraction: Double?, style: EverywhereLayout.Style, in context: inout GraphicsContext, size: CGSize) {
        let layout = EverywhereLayout.make(in: size, style: style)
        let u = layout.unit
        guard u > 0 else { return }
        let lineWidth = layout.lineWidth
        let line = layout.linePath
        let fade = layout.edgeFadeLength
        let scheme = context.environment.colorScheme

        // Where the playhead is and how lit everything is.
        let glow: Double
        let head: CGPoint?
        let headAlpha: Double
        let progress: Double
        if let fraction {
            progress = min(fraction / travel, 1)
            glow = envelope(fraction)
            headAlpha = Self.headAlpha(fraction)
            head = progress > 0 ? line.trimmedPath(from: 0, to: progress).currentPoint : nil
        } else {
            progress = 1
            glow = 1
            headAlpha = 1
            head = layout.stillHead
        }
        let headX = fraction == nil ? size.width + u : (head?.x ?? -u)

        context.drawLayer { layer in
            // Everything dissolves into the frame's edges: the line's ends, and in the hero the devices cut by the frame.
            if fade > 0 {
                let share = min(0.5, fade / max(size.width, 1))
                layer.clipToLayer { mask in
                    mask.fill(Path(CGRect(origin: .zero, size: size)),
                              with: .linearGradient(Gradient(stops: [.init(color: .black.opacity(0), location: 0),
                                                                     .init(color: .black, location: share),
                                                                     .init(color: .black, location: 1 - share),
                                                                     .init(color: .black.opacity(0), location: 1)]),
                                                    startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
                }
            }

            // The devices, lit as the playhead reaches them; the one it is in drawn as the device playing.
            for placed in layout.placed {
                let lit = smoothstep(placed.display.minX - u * 0.1, placed.display.midX, headX) * glow
                let active: Double
                if fraction == nil {
                    active = placed.device == .car ? 1 : 0
                } else {
                    let reach = placed.display.width / 2 + u * 0.3
                    active = max(0, 1 - abs(headX - placed.display.midX) / reach) * headAlpha
                }
                drawDevice(placed, ink: ink(lit: lit, active: smoothstep(0, 0.5, active)), layout: layout, in: &layer)
            }

            // The line: a thin quiet track, the played part heavier in the tint over it.
            let track = Color.primary.opacity(trackOpacity(for: scheme))
            layer.stroke(line, with: .color(track), style: StrokeStyle(lineWidth: lineWidth * trackWidthShare, lineCap: .round))
            if progress > 0, glow > 0 {
                layer.stroke(progress < 1 ? line.trimmedPath(from: 0, to: progress) : line, with: tint(glow),
                             style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            }

            // The playhead: a soft halo, a ring of the page's background that lifts it off the line, and the dot.
            if let head, headAlpha > 0 {
                let radius = lineWidth * 2.1
                let halo = layout.haloRadius
                func circle(_ r: CGFloat) -> Path {
                    Path(ellipseIn: CGRect(x: head.x - r, y: head.y - r, width: r * 2, height: r * 2))
                }
                layer.fill(circle(halo), with: tint(0.16 * headAlpha))
                layer.fill(circle(radius + max(1, lineWidth * 0.45)), with: .style(BackgroundStyle().opacity(headAlpha)))
                layer.fill(circle(radius), with: tint(headAlpha))
            }
        }
    }

    /// One device: a neutral outline (heavier and in the tint while the playhead is in it), its screen tinted, its artwork square,
    /// and the details that make it that device.
    private static func drawDevice(_ placed: EverywhereLayout.Placed, ink: Ink, layout: EverywhereLayout,
                                   in context: inout GraphicsContext) {
        let u = layout.unit
        let stroke = max(1, u * 0.027)
        let display = placed.display
        let outline: Path
        var details = Path()     // filled in the outline colour
        var parts = Path()       // stroked in the outline colour, no screen tint
        var panel = Path()       // a quiet neutral panel inside the screen
        var faint = Path()       // filled in a faint neutral
        switch placed.device {
        case .phone:
            outline = RoundedRectangle(cornerRadius: u * 0.1, style: .continuous).path(in: display)
            details.addRoundedRect(in: CGRect(x: display.midX - u * 0.075, y: display.minY + u * 0.045, width: u * 0.15, height: u * 0.042),
                                   cornerSize: CGSize(width: u * 0.021, height: u * 0.021))
        case .lockScreen:
            outline = RoundedRectangle(cornerRadius: u * 0.1, style: .continuous).path(in: display)
            let lock = layout.lockScreenParts(for: placed)
            details.addPath(clockDigits(in: lock.clock))
            panel.addRoundedRect(in: lock.player, cornerSize: CGSize(width: u * 0.045, height: u * 0.045), style: .continuous)
            // Pause: the episode is playing.
            let bar = lock.glyph.width * 0.36
            for x in [lock.glyph.minX, lock.glyph.maxX - bar] {
                details.addRoundedRect(in: CGRect(x: x, y: lock.glyph.minY, width: bar, height: lock.glyph.height),
                                       cornerSize: CGSize(width: bar / 2, height: bar / 2))
            }
            for button in lock.buttons { faint.addEllipse(in: button) }
        case .car:
            outline = RoundedRectangle(cornerRadius: u * 0.07, style: .continuous).path(in: display)
            // The title of what's playing, two quiet lines beside the artwork.
            let art = layout.artwork(for: placed)
            let barHeight = max(1, u * 0.032)
            for (row, length) in [(0.32, 0.34), (0.68, 0.22)] as [(CGFloat, CGFloat)] {
                faint.addRoundedRect(in: CGRect(x: art.maxX + u * 0.06, y: art.minY + art.height * row - barHeight / 2,
                                                width: u * length, height: barHeight),
                                     cornerSize: CGSize(width: barHeight / 2, height: barHeight / 2))
            }
        case .watch:
            outline = RoundedRectangle(cornerRadius: u * 0.14, style: .continuous).path(in: display)
            let strap = u * 0.2
            for top in [true, false] {
                var band = Path()
                let inner = top ? display.minY : display.maxY
                let outer = top ? display.minY - strap : display.maxY + strap
                band.move(to: CGPoint(x: display.midX - u * 0.15, y: inner))
                band.addLine(to: CGPoint(x: display.midX - u * 0.125, y: outer))
                band.addLine(to: CGPoint(x: display.midX + u * 0.125, y: outer))
                band.addLine(to: CGPoint(x: display.midX + u * 0.15, y: inner))
                parts.addPath(band)
            }
            details.addRoundedRect(in: CGRect(x: display.maxX - stroke / 2, y: display.midY - u * 0.15, width: u * 0.045, height: u * 0.1),
                                   cornerSize: CGSize(width: u * 0.015, height: u * 0.015))
        case .laptop:
            outline = UnevenRoundedRectangle(topLeadingRadius: u * 0.06, bottomLeadingRadius: u * 0.015, bottomTrailingRadius: u * 0.015,
                                             topTrailingRadius: u * 0.06, style: .continuous).path(in: display)
            let base = CGRect(x: display.minX - u * 0.12, y: display.maxY + stroke, width: display.width + u * 0.24, height: u * 0.06)
            parts.addPath(UnevenRoundedRectangle(topLeadingRadius: u * 0.01, bottomLeadingRadius: u * 0.03, bottomTrailingRadius: u * 0.03,
                                                 topTrailingRadius: u * 0.01, style: .continuous).path(in: base))
        }

        let neutral = Color.primary.opacity(ink.outline)
        let style = StrokeStyle(lineWidth: stroke, lineCap: .round, lineJoin: .round)

        context.fill(outline, with: tint(ink.screen))
        context.fill(panel, with: .color(Color.primary.opacity(0.08)))
        context.fill(faint, with: .color(Color.primary.opacity(0.22)))
        if placed.device == .car { drawDashboard(placed, layout: layout, outlineOpacity: ink.outline, in: &context) }
        context.stroke(parts, with: .color(neutral), style: style)
        context.fill(details, with: .color(neutral))
        let art = layout.artwork(for: placed)
        context.fill(RoundedRectangle(cornerRadius: art.width * 0.22, style: .continuous).path(in: art), with: tint(ink.art))
        // The outline last: neutral at rest; heavier and in the tint while the playhead is in it.
        context.stroke(outline, with: .color(neutral), style: style)
        if ink.strokeScale > 1.001 {
            let active = Double((ink.strokeScale - 1) / 0.8)
            context.stroke(outline, with: tint(active), style: StrokeStyle(lineWidth: stroke * ink.strokeScale, lineJoin: .round))
        }
    }

    /// The car around its screen: the dash's sweep under the screen, passing behind a steering wheel at the left (a ring, a hub
    /// and three spokes).
    private static func drawDashboard(_ placed: EverywhereLayout.Placed, layout: EverywhereLayout, outlineOpacity: Double,
                                      in context: inout GraphicsContext) {
        let color = Color.primary.opacity(outlineOpacity)
        let u = layout.unit
        let display = placed.display
        let wheel = layout.carWheel(for: placed)
        let ring = layout.wheelRingWidth
        let stroke = max(1, u * 0.027)

        // The dash: a long, shallow arch just under the screen, from behind the wheel's upper half to past the screen's right edge.
        var dash = Path()
        let dashY = display.maxY + u * 0.05
        dash.move(to: CGPoint(x: wheel.center.x, y: dashY + u * 0.06))
        dash.addQuadCurve(to: CGPoint(x: placed.footprint.maxX - stroke, y: dashY + u * 0.06),
                          control: CGPoint(x: (wheel.center.x + placed.footprint.maxX) / 2, y: dashY - u * 0.06))
        var behind = context
        var outside = Path(CGRect(x: placed.footprint.minX - u, y: placed.footprint.minY - u,
                                  width: placed.footprint.width + 2 * u, height: placed.footprint.height + 2 * u))
        let clearance = wheel.radius + ring / 2 + u * 0.035
        outside.addEllipse(in: CGRect(x: wheel.center.x - clearance, y: wheel.center.y - clearance, width: 2 * clearance, height: 2 * clearance))
        behind.clip(to: outside, style: FillStyle(eoFill: true))
        behind.stroke(dash, with: .color(color), style: StrokeStyle(lineWidth: stroke, lineCap: .round))

        // The wheel: a ring; inside it a wide hub just below the centre, joined to the ring by a spoke at each side and one below.
        // Drawn opaque in one layer at the outline's opacity, so the joins don't darken where parts overlap.
        var group = context
        group.opacity = outlineOpacity
        group.drawLayer { wheelLayer in
            let c = wheel.center, r = wheel.radius
            wheelLayer.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)), with: .color(.primary),
                              style: StrokeStyle(lineWidth: ring))
            let innerRadius = r - ring * 0.25
            wheelLayer.clip(to: Path(ellipseIn: CGRect(x: c.x - innerRadius, y: c.y - innerRadius, width: 2 * innerRadius,
                                                       height: 2 * innerRadius)))
            var hub = Path()
            let hubRect = CGRect(x: c.x - r * 0.42, y: c.y - r * 0.12, width: r * 0.84, height: r * 0.46)
            hub.addRoundedRect(in: hubRect, cornerSize: CGSize(width: r * 0.2, height: r * 0.2), style: .continuous)
            let spoke = r * 0.2
            hub.addRect(CGRect(x: c.x - r, y: hubRect.midY - spoke / 2 - r * 0.02, width: 2 * r, height: spoke))
            hub.addRect(CGRect(x: c.x - spoke / 2, y: hubRect.midY, width: spoke, height: r))
            wheelLayer.fill(hub, with: .color(.primary))
        }
    }

    /// "9:41" drawn as strokes filling `rect` (no text: the art has no words), the time the Lock Screen shows.
    private static func clockDigits(in rect: CGRect) -> Path {
        let h = rect.height
        let weight = h * 0.17
        let w = h * 0.52                  // a digit's width
        let gap = h * 0.16
        var x = rect.minX + weight / 2
        let top = rect.minY + weight / 2, bottom = rect.maxY - weight / 2
        let inner = bottom - top
        var strokes = Path()
        // 9: a bowl over a stem that curls left at the foot.
        let bowl = w - weight
        strokes.addEllipse(in: CGRect(x: x, y: top, width: bowl, height: inner * 0.52))
        strokes.move(to: CGPoint(x: x + bowl, y: top + inner * 0.26))
        strokes.addLine(to: CGPoint(x: x + bowl, y: top + inner * 0.72))
        strokes.addQuadCurve(to: CGPoint(x: x + bowl * 0.15, y: bottom), control: CGPoint(x: x + bowl, y: bottom))
        x += w + gap * 0.6
        // :
        var dots = Path()
        for y in [top + inner * 0.3, top + inner * 0.78] {
            dots.addEllipse(in: CGRect(x: x - weight * 0.6, y: y - weight * 0.6, width: weight * 1.2, height: weight * 1.2))
        }
        x += gap * 1.1
        // 4
        let four = w - weight
        strokes.move(to: CGPoint(x: x + four * 0.72, y: bottom))
        strokes.addLine(to: CGPoint(x: x + four * 0.72, y: top))
        strokes.addLine(to: CGPoint(x: x, y: top + inner * 0.66))
        strokes.addLine(to: CGPoint(x: x + four, y: top + inner * 0.66))
        x += w + gap
        // 1
        strokes.move(to: CGPoint(x: x, y: top + inner * 0.2))
        strokes.addLine(to: CGPoint(x: x + w * 0.3, y: top))
        strokes.addLine(to: CGPoint(x: x + w * 0.3, y: bottom))
        var digits = strokes.strokedPath(StrokeStyle(lineWidth: weight, lineCap: .round, lineJoin: .round))
        digits.addPath(dots)
        return digits
    }
}

/// Where everything sits in a canvas of a given size, in points. Measured in `unit`, the phone's height: the devices keep their
/// proportions, sit on a gentle wave (shallower, or flat, when the height is short), and are capped in size on wide canvases.
/// The line runs from the left edge, straight across each device's screen at its middle, in an S-curve between devices, to the
/// right edge.
struct EverywhereLayout: Equatable {
    /// How the row is fitted to the canvas.
    enum Style: Equatable {
        /// Every device inside the canvas, centred (the sheet's header).
        case row
        /// Larger: on a phone-width canvas the first and last devices run off the edges into a faded band; on a wide canvas the
        /// whole row, larger than `.row` would draw it (the welcome page).
        case hero
    }

    /// One device where it is drawn.
    struct Placed: Equatable {
        /// Which device.
        let device: EverywhereVisual.Device
        /// Everything drawn for the device: straps, the dashboard and steering wheel, the laptop's base.
        let footprint: CGRect
        /// The device's screen (the watch's face, the laptop's lid, the car's display): the line crosses it straight at `midY`.
        let display: CGRect
    }

    /// The Lock Screen's parts, in points: the clock at the top; the player (a panel the line runs through as its progress), its
    /// artwork and its pause glyph above the line; the flashlight and camera buttons at the bottom.
    struct LockScreenParts: Equatable {
        /// The clock's box.
        let clock: CGRect
        /// The player's panel.
        let player: CGRect
        /// The player's artwork square.
        let art: CGRect
        /// The pause glyph's box.
        let glyph: CGRect
        /// The two round buttons at the bottom.
        let buttons: [CGRect]
    }

    /// Points per unit (the phone's height).
    let unit: CGFloat
    /// The devices in `EverywhereVisual.Device` order, left to right; empty for an empty canvas.
    let placed: [Placed]
    /// The line's corners, left to right: its start (the left edge, or further left when the first device runs off it), each
    /// screen's left and right edge at its middle, its end (the right edge, or further right).
    let lineAnchors: [CGPoint]
    /// How far everything fades in from the left edge and out at the right. In `.row`: at most 28 pt, and never into the first or
    /// last device (the shorter of the lead-in and the tail, so both ends match). In a bleeding hero: a band the cut devices
    /// dissolve into, clear of the inner devices.
    let edgeFadeLength: CGFloat

    /// The line's stroke width.
    var lineWidth: CGFloat { max(1.5, unit * 0.046) }

    /// The playhead's soft halo: about five line widths, held to under a quarter of a unit so it fits inside the car's screen.
    var haloRadius: CGFloat { min(lineWidth * 5, unit * 0.23) }

    /// The steering wheel's ring width.
    var wheelRingWidth: CGFloat { max(1.5, unit * 0.045) }

    /// Where the playhead rests in the still drawing: on the line in the car's screen, right of centre, so its halo clears the
    /// artwork square at the screen's left.
    var stillHead: CGPoint? {
        guard let car = placed.first(where: { $0.device == .car }) else { return nil }
        return CGPoint(x: car.display.maxX - unit * 0.3, y: car.display.midY)
    }

    /// The car's steering wheel: left of the screen and low, its top below the line, so the line (which meets the car from
    /// above) never runs through it.
    func carWheel(for placed: Placed) -> (center: CGPoint, radius: CGFloat) {
        let u = unit
        let radius = u * Self.wheelRadius
        return (CGPoint(x: placed.display.minX - u * Self.wheelInset - radius, y: placed.display.maxY + u * Self.wheelDrop), radius)
    }

    /// The Lock Screen's parts for `placed` (see `LockScreenParts`).
    func lockScreenParts(for placed: Placed) -> LockScreenParts {
        let u = unit
        let d = placed.display
        let clockHeight = u * 0.15
        let clockWidth = clockHeight * 1.95
        let clock = CGRect(x: d.midX - clockWidth / 2, y: d.minY + u * 0.11, width: clockWidth, height: clockHeight)
        let player = CGRect(x: d.minX + u * 0.05, y: d.midY - u * 0.17, width: d.width - u * 0.1, height: u * 0.24)
        let artSide = u * 0.1
        let art = CGRect(x: player.minX + u * 0.035, y: d.midY - u * 0.145, width: artSide, height: artSide)
        let glyphHeight = u * 0.07
        let glyph = CGRect(x: player.maxX - u * 0.04 - glyphHeight * 0.75, y: art.midY - glyphHeight / 2, width: glyphHeight * 0.75,
                           height: glyphHeight)
        let buttonSide = u * 0.085
        let buttonY = d.maxY - u * 0.06 - buttonSide
        let buttons = [CGRect(x: d.minX + u * 0.07, y: buttonY, width: buttonSide, height: buttonSide),
                       CGRect(x: d.maxX - u * 0.07 - buttonSide, y: buttonY, width: buttonSide, height: buttonSide)]
        return LockScreenParts(clock: clock, player: player, art: art, glyph: glyph, buttons: buttons)
    }

    /// The device's artwork square: centred above the line in the screen's upper part on the phone and watch; at the left on the
    /// car's wide screen and the laptop; the player's artwork on the Lock Screen.
    func artwork(for placed: Placed) -> CGRect {
        let u = unit
        let display = placed.display
        let side: CGFloat
        let x: CGFloat
        switch placed.device {
        case .phone: side = u * 0.2; x = display.midX - side / 2
        case .watch: side = u * 0.13; x = display.midX - side / 2
        case .car: side = u * 0.15; x = display.minX + u * 0.08
        case .laptop: side = u * 0.15; x = display.minX + u * 0.13
        case .lockScreen: return lockScreenParts(for: placed).art
        }
        let gap = (display.midY - display.minY - side) / 2
        return CGRect(x: x, y: display.minY + max(gap, u * 0.05), width: side, height: side)
    }

    /// The line through `lineAnchors`: straight across each screen and at the ends, curved between devices.
    var linePath: Path {
        var path = Path()
        guard let first = lineAnchors.first else { return path }
        path.move(to: first)
        for index in 1..<lineAnchors.count {
            let from = lineAnchors[index - 1], to = lineAnchors[index]
            if index % 2 == 1, index > 1, index < lineAnchors.count - 1 {
                // Between two devices: leave and arrive level.
                let handle = (to.x - from.x) * 0.55
                path.addCurve(to: to, control1: CGPoint(x: from.x + handle, y: from.y), control2: CGPoint(x: to.x - handle, y: to.y))
            } else {
                path.addLine(to: to)
            }
        }
        return path
    }

    /// Screen size and the extra drawn around it (top, bottom, left, right), in units.
    private struct Spec {
        let display: CGSize
        let top: CGFloat, bottom: CGFloat, left: CGFloat, right: CGFloat
        /// Up (−) or down (+) on the wave, as a share of the amplitude.
        let wave: CGFloat
        var width: CGFloat { left + display.width + right }
    }

    private static let wheelRadius: CGFloat = 0.24
    private static let wheelInset: CGFloat = 0.07   // between the wheel's ring and the car's screen
    private static let wheelDrop: CGFloat = 0.09    // the wheel's centre below the screen's bottom edge

    // The car sits just below the wave's middle (+0.15: higher than the phone and the laptop, lower than the Lock Screen and the
    // watch), so the line comes down into it from the Lock Screen, from above, clear of the steering wheel at its left.
    private static func spec(_ device: EverywhereVisual.Device) -> Spec {
        switch device {
        case .phone: Spec(display: CGSize(width: 0.5, height: 1), top: 0, bottom: 0, left: 0, right: 0, wave: 0.3)
        case .lockScreen: Spec(display: CGSize(width: 0.54, height: 0.92), top: 0, bottom: 0, left: 0, right: 0, wave: -0.4)
        case .car:
            Spec(display: CGSize(width: 0.86, height: 0.5), top: 0, bottom: wheelDrop + wheelRadius + 0.03,
                 left: wheelInset + 2 * wheelRadius + 0.05, right: 0.1, wave: 0.15)
        case .watch: Spec(display: CGSize(width: 0.46, height: 0.56), top: 0.21, bottom: 0.21, left: 0, right: 0.05, wave: -0.45)
        case .laptop: Spec(display: CGSize(width: 0.9, height: 0.58), top: 0, bottom: 0.1, left: 0.12, right: 0.12, wave: 0.3)
        }
    }

    private static let gap: CGFloat = 0.42          // between footprints
    private static let margin: CGFloat = 0.24       // line-only lead at each end, at the least
    private static let verticalPad: CGFloat = 0.09  // room for the playhead's glow and the strokes
    private static let maxAmplitude: CGFloat = 0.62
    private static let maxUnit: CGFloat = 92

    // The hero.
    private static let heroGap: CGFloat = 0.28
    private static let heroAmplitude: CGFloat = 0.85
    /// How much of the first and last devices' footprints shows when the hero bleeds.
    private static let heroFirstShown: CGFloat = 0.55
    private static let heroLastShown: CGFloat = 0.4
    /// The bleeding hero's fade band, in units.
    private static let heroFade: CGFloat = 0.2
    /// The largest unit the hero bleeds at; a canvas wide enough for more shows the whole row instead.
    private static let heroMaxBleedUnit: CGFloat = 110
    /// The largest unit for the hero's whole row on a wide canvas.
    private static let heroMaxUnit: CGFloat = 104

    private static var devices: [EverywhereVisual.Device] { EverywhereVisual.Device.allCases }

    /// The devices' footprints and the gaps between them, in units, without the line's lead at the ends.
    private static func contentUnits(gap: CGFloat) -> CGFloat {
        devices.reduce(0) { $0 + spec($1).width } + gap * CGFloat(devices.count - 1)
    }

    private static var widthUnits: CGFloat { contentUnits(gap: gap) + margin * 2 }

    /// The width, in units, a bleeding hero fits to the canvas: the shown parts of the end devices and everything between.
    private static var heroSpanUnits: CGFloat {
        guard let first = devices.first, let last = devices.last else { return 1 }
        return contentUnits(gap: heroGap) - spec(first).width * (1 - heroFirstShown) - spec(last).width * (1 - heroLastShown)
    }

    /// Top and bottom of the drawing, in units from the wave's middle, at amplitude `a`.
    private static func extent(amplitude a: CGFloat) -> (top: CGFloat, bottom: CGFloat) {
        var top = CGFloat.infinity, bottom = -CGFloat.infinity
        for device in devices {
            let s = spec(device)
            let center = s.wave * a
            top = min(top, center - s.display.height / 2 - s.top)
            bottom = max(bottom, center + s.display.height / 2 + s.bottom)
        }
        return (top - verticalPad, bottom + verticalPad)
    }

    private static func heightUnits(amplitude a: CGFloat) -> CGFloat {
        let e = extent(amplitude: a)
        return e.bottom - e.top
    }

    private static func unit(forWidth width: CGFloat) -> CGFloat {
        min(max(width, 0) / widthUnits, maxUnit)
    }

    /// The bleeding hero's unit for a canvas `width`, or nil when the canvas is wide enough to show the whole row instead.
    private static func heroBleedUnit(forWidth width: CGFloat) -> CGFloat? {
        let u = max(width, 0) / heroSpanUnits
        return u <= heroMaxBleedUnit ? u : nil
    }

    /// The least height the picture takes when a container squeezes it, unless its natural height is lower still (a very narrow
    /// canvas): 64 pt keeps a phone-width row of devices at nearly full size, with a flat line.
    static let minimumHeight: CGFloat = 64

    /// The height for an offer: the natural height when unlimited or roomy, the offer when shorter, and not below `minimumHeight`
    /// unless the natural height is lower, which is then kept.
    static func fittedHeight(offered: CGFloat?, width: CGFloat, style: Style = .row) -> CGFloat {
        let natural = naturalHeight(forWidth: width, style: style)
        guard let offered, offered.isFinite else { return natural }
        return max(min(offered, natural), min(natural, minimumHeight))
    }

    /// The height the picture takes when nothing limits it: the full wave at the width's unit.
    static func naturalHeight(forWidth width: CGFloat, style: Style = .row) -> CGFloat {
        switch style {
        case .row:
            return unit(forWidth: width) * heightUnits(amplitude: maxAmplitude)
        case .hero:
            let u = heroBleedUnit(forWidth: width) ?? min(max(width, 0) / widthUnits, heroMaxUnit)
            return u * heightUnits(amplitude: heroAmplitude)
        }
    }

    /// The layout for a canvas of `size`.
    static func make(in size: CGSize, style: Style = .row) -> EverywhereLayout {
        guard size.width > 0, size.height > 0 else { return EverywhereLayout(unit: 0, placed: [], lineAnchors: [], edgeFadeLength: 0) }
        guard style == .hero else { return row(in: size, maxUnit: maxUnit, maxAmplitude: maxAmplitude) }
        guard let u = heroBleedUnit(forWidth: size.width) else {
            return row(in: size, maxUnit: heroMaxUnit, maxAmplitude: heroAmplitude)
        }
        // Too short to bleed at this size even flat: the whole row, smaller, rather than slivers at the edges.
        guard size.height / u >= heightUnits(amplitude: 0) else { return row(in: size, maxUnit: maxUnit, maxAmplitude: maxAmplitude) }
        let amplitude = fittedAmplitude(available: size.height / u, maxAmplitude: heroAmplitude)
        let firstWidth = devices.first.map { spec($0).width } ?? 0
        return place(in: size, unit: u, amplitude: amplitude, gap: heroGap, startX: -firstWidth * (1 - heroFirstShown) * u,
                     fade: heroFade * u)
    }

    /// The whole row inside the canvas, centred, at most `maxUnit`: a shorter canvas flattens the wave before it shrinks anything.
    private static func row(in size: CGSize, maxUnit: CGFloat, maxAmplitude: CGFloat) -> EverywhereLayout {
        var u = min(size.width / widthUnits, maxUnit)
        var amplitude = maxAmplitude
        let available = size.height / u
        if available < heightUnits(amplitude: maxAmplitude) {
            if available >= heightUnits(amplitude: 0) {
                amplitude = fittedAmplitude(available: available, maxAmplitude: maxAmplitude)
            } else {
                amplitude = 0
                u = size.height / heightUnits(amplitude: 0)
            }
        }
        let startX = (size.width - contentUnits(gap: gap) * u) / 2
        return place(in: size, unit: u, amplitude: amplitude, gap: gap, startX: startX, fade: nil)
    }

    /// The largest amplitude, up to `maxAmplitude`, whose drawing fits `available` units of height.
    private static func fittedAmplitude(available: CGFloat, maxAmplitude: CGFloat) -> CGFloat {
        guard available < heightUnits(amplitude: maxAmplitude) else { return maxAmplitude }
        var low: CGFloat = 0, high = maxAmplitude
        for _ in 0..<24 {
            let mid = (low + high) / 2
            if heightUnits(amplitude: mid) <= available { low = mid } else { high = mid }
        }
        return low
    }

    /// The devices from `startX`, left to right, centred vertically; `fade` nil is the row's own edge fade.
    private static func place(in size: CGSize, unit u: CGFloat, amplitude: CGFloat, gap: CGFloat, startX: CGFloat,
                              fade: CGFloat?) -> EverywhereLayout {
        let e = extent(amplitude: amplitude)
        let middleY = size.height / 2 - (e.top + e.bottom) / 2 * u
        var x = startX
        var placed: [Placed] = []
        var anchors: [CGPoint] = []
        for device in devices {
            let s = spec(device)
            let centerY = middleY + s.wave * amplitude * u
            let display = CGRect(x: x + s.left * u, y: centerY - s.display.height / 2 * u,
                                 width: s.display.width * u, height: s.display.height * u)
            let footprint = CGRect(x: x, y: display.minY - s.top * u, width: s.width * u,
                                   height: (s.top + s.display.height + s.bottom) * u)
            placed.append(Placed(device: device, footprint: footprint, display: display))
            anchors.append(CGPoint(x: display.minX, y: display.midY))
            anchors.append(CGPoint(x: display.maxX, y: display.midY))
            x += (s.width + gap) * u
        }
        if let first = anchors.first, let last = anchors.last {
            anchors.insert(CGPoint(x: min(0, first.x), y: first.y), at: 0)
            anchors.append(CGPoint(x: max(size.width, last.x), y: last.y))
        }
        let edgeFade: CGFloat
        if let fade {
            edgeFade = fade
        } else if anchors.count >= 4 {
            let lead = anchors[1].x - anchors[0].x
            let tail = anchors[anchors.count - 1].x - anchors[anchors.count - 2].x
            edgeFade = max(0, min(28, lead, tail))
        } else {
            edgeFade = 0
        }
        return EverywhereLayout(unit: u, placed: placed, lineAnchors: anchors, edgeFadeLength: edgeFade)
    }
}

/// Takes the width offered and `EverywhereLayout.fittedHeight`: the natural height, or less when the caller offers less, but not
/// below the 64 pt minimum unless the natural height is lower.
private struct NaturalHeight: Layout {
    let style: EverywhereLayout.Style

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let offeredWidth = proposal.width ?? 361
        let width = offeredWidth.isFinite ? offeredWidth : 361
        return CGSize(width: width, height: EverywhereLayout.fittedHeight(offered: proposal.height, width: width, style: style))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews { subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
    }
}

/// 0 below `low`, 1 above `high`, an S-curve between.
private func smoothstep(_ low: Double, _ high: Double, _ value: Double) -> Double {
    guard high > low else { return value >= high ? 1 : 0 }
    let t = min(max((value - low) / (high - low), 0), 1)
    return t * t * (3 - 2 * t)
}

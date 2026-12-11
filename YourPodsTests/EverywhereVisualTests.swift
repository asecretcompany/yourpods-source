import XCTest
import SwiftUI
import os
@testable import YourPods

/// The abstract "Listen everywhere" picture (spec D): one line through five outlined devices, a playhead that loops slowly and
/// holds still under Reduce Motion, one VoiceOver label, and no words or bitmaps inside the art.
///
/// The clock, the geometry and the drawing are split so each is pinned on its own: `playheadFraction` and `shownFraction` are
/// the loop and its Reduce Motion switch, `EverywhereLayout` is where each device sits at a width and height, and `EverywhereArt`
/// draws one frame (or the still) for `ImageRenderer`, which cannot set Reduce Motion through the environment.
@MainActor
final class EverywhereVisualTests: XCTestCase {

    private static let logger = Logger(subsystem: "com.yourpods", category: "getStarted")
    private static let sourcePath = "YourPods/YourPods/Views/GetStarted/EverywhereVisual.swift"

    // MARK: - The loop

    func test_playheadFraction() {
        let rows: [(elapsed: TimeInterval, expected: Double)] = [(0, 0), (3, 0.5), (6, 0), (7.5, 0.25), (-1, 0)]
        for row in rows {
            XCTAssertEqual(EverywhereVisual.playheadFraction(elapsed: row.elapsed, period: EverywhereVisual.period),
                           row.expected, accuracy: 1e-9, "elapsed \(row.elapsed)")
        }
        XCTAssertEqual(EverywhereVisual.playheadFraction(elapsed: 5, period: 0), 0, "a zero period never divides")
    }

    /// Reduce Motion gives the still drawing (nil), not a frozen frame of the loop.
    func test_shownFraction_isNilUnderReduceMotion_andTheLoopOtherwise() {
        XCTAssertNil(EverywhereVisual.shownFraction(elapsed: 3, reduceMotion: true))
        XCTAssertEqual(EverywhereVisual.shownFraction(elapsed: 3, reduceMotion: false) ?? -1, 0.5, accuracy: 1e-9)
    }

    /// The sawtooth snaps from 1 back to 0; the envelope is zero at both ends, so nothing pops at the wrap, and full in between.
    func test_loopEnvelope_isDarkAtTheWrap_andFullMidLoop() {
        XCTAssertEqual(EverywhereArt.envelope(0), 0, accuracy: 1e-9)
        XCTAssertEqual(EverywhereArt.envelope(0.9999), 0, accuracy: 0.01)
        XCTAssertEqual(EverywhereArt.envelope(0.5), 1, accuracy: 1e-9)
    }

    // MARK: - Polish round 1: phase, pausing, track

    /// Each appearance starts its own loop: the clock counts from the moment the picture appeared, a little way in, so the first
    /// frame already shows the playhead entering from the left, lit, never an unlit strip or a pass half done.
    func test_everyAppearance_opensWithThePlayheadEnteringFromTheLeft() {
        let appeared = Date(timeIntervalSinceReferenceDate: 812_345_678.9)
        let opening = EverywhereVisual.shownFraction(elapsed: EverywhereVisual.elapsed(at: appeared, since: appeared),
                                                     reduceMotion: false) ?? -1
        XCTAssertEqual(opening, EverywhereVisual.openingPhase, accuracy: 1e-9)
        XCTAssertGreaterThan(opening, 0)
        XCTAssertLessThan(opening, 0.1, "the playhead is still at the left")
        XCTAssertEqual(EverywhereArt.headAlpha(opening), 1, accuracy: 1e-9, "the playhead is fully shown on the first frame")
        XCTAssertEqual(EverywhereArt.envelope(opening), 1, accuracy: 1e-9, "the played line is lit on the first frame")
        let later = EverywhereVisual.elapsed(at: appeared.addingTimeInterval(1.5), since: appeared)
        XCTAssertEqual(later, EverywhereVisual.openingPhase * EverywhereVisual.period + 1.5, accuracy: 1e-9)
        XCTAssertEqual(EverywhereVisual.elapsed(at: appeared, since: nil), EverywhereVisual.openingPhase * EverywhereVisual.period,
                       accuracy: 1e-9, "before it has appeared (a renderer), the opening frame")
        XCTAssertEqual(EverywhereVisual.elapsed(at: appeared.addingTimeInterval(-3), since: appeared),
                       EverywhereVisual.openingPhase * EverywhereVisual.period, accuracy: 1e-9, "a clock before the start never runs backwards")
    }

    /// The clock runs only when motion is allowed, the view is in the hierarchy, and it is visible in its scroll view.
    func test_isPaused_unlessMotionIsAllowed_andThePictureIsOnScreen_andScrolledIntoView() {
        for reduceMotion in [false, true] {
            for isOnScreen in [false, true] {
                for isScrollVisible in [false, true] {
                    let expected = reduceMotion || !isOnScreen || !isScrollVisible
                    XCTAssertEqual(EverywhereVisual.isPaused(reduceMotion: reduceMotion, isOnScreen: isOnScreen,
                                                             isScrollVisible: isScrollVisible), expected,
                                   "reduceMotion \(reduceMotion), onScreen \(isOnScreen), scrollVisible \(isScrollVisible)")
                }
            }
        }
    }

    /// The unplayed track is quiet, and a little stronger in dark mode, where 16% vanished against black.
    func test_trackOpacity_isStrongerInDarkMode() {
        XCTAssertEqual(EverywhereArt.trackOpacity(for: .light), 0.16, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(EverywhereArt.trackOpacity(for: .dark), 0.22)
        XCTAssertLessThanOrEqual(EverywhereArt.trackOpacity(for: .dark), 0.25)
    }

    // MARK: - Geometry

    /// Hero, sheet header, the Mac sheet's width, a narrow phone squeezed hard, and a very wide window.
    private static let sizes: [(why: String, width: CGFloat, height: CGFloat?)] = [
        ("welcome hero on an iPhone", 361, nil), ("sheet header on an iPhone", 361, 96),
        ("the Mac sheet's width", 520, nil), ("the Mac sheet's header", 520, 110),
        ("a small phone, squeezed", 288, 56), ("a very wide window", 1000, nil),
    ]

    func test_layout_placesEveryDeviceInOrder_insideTheCanvas_withoutOverlap() {
        for size in Self.sizes {
            let height = size.height ?? EverywhereLayout.naturalHeight(forWidth: size.width)
            let canvas = CGSize(width: size.width, height: height)
            let layout = EverywhereLayout.make(in: canvas)
            XCTAssertEqual(layout.placed.map(\.device), EverywhereVisual.Device.allCases, size.why)
            let bounds = CGRect(origin: .zero, size: canvas).insetBy(dx: -0.5, dy: -0.5)
            for placed in layout.placed {
                XCTAssertTrue(bounds.contains(placed.footprint), "\(size.why): \(placed.device) clips: \(placed.footprint) in \(canvas)")
                XCTAssertTrue(placed.footprint.insetBy(dx: -0.01, dy: -0.01).contains(placed.display), "\(size.why): \(placed.device)'s screen is inside its outline")
                XCTAssertGreaterThan(placed.display.width, 8, "\(size.why): \(placed.device) is drawn, not a speck")
            }
            for (left, right) in zip(layout.placed, layout.placed.dropFirst()) {
                XCTAssertLessThan(left.footprint.maxX, right.footprint.minX, "\(size.why): \(left.device) and \(right.device) overlap")
            }
        }
    }

    /// One unbroken line: it runs edge to edge, and straight across every device's screen at the screen's middle.
    func test_line_runsEdgeToEdge_throughTheMiddleOfEveryScreen() {
        for size in Self.sizes {
            let height = size.height ?? EverywhereLayout.naturalHeight(forWidth: size.width)
            let layout = EverywhereLayout.make(in: CGSize(width: size.width, height: height))
            let points = layout.lineAnchors
            XCTAssertEqual(points.first?.x ?? -1, 0, accuracy: 0.01, "\(size.why): the line starts at the left edge")
            XCTAssertEqual(points.last?.x ?? -1, size.width, accuracy: 0.01, "\(size.why): the line ends at the right edge")
            XCTAssertEqual(points.map(\.x), points.map(\.x).sorted(), "\(size.why): the line only moves right")
            for placed in layout.placed {
                let crossing = CGPoint(x: placed.display.midX, y: placed.display.midY)
                XCTAssertTrue(points.contains { $0 == CGPoint(x: placed.display.minX, y: crossing.y) }
                              && points.contains { $0 == CGPoint(x: placed.display.maxX, y: crossing.y) },
                              "\(size.why): the line crosses \(placed.device)'s screen straight, at its middle")
            }
        }
    }

    /// The line's edge fade ends before the first device's screen and starts after the last one's, the same length at both ends.
    func test_edgeFade_neverReachesTheFirstOrLastDevice() {
        for size in Self.sizes {
            let height = size.height ?? EverywhereLayout.naturalHeight(forWidth: size.width)
            let layout = EverywhereLayout.make(in: CGSize(width: size.width, height: height))
            guard let first = layout.placed.first, let last = layout.placed.last else { return XCTFail(size.why) }
            XCTAssertGreaterThan(layout.edgeFadeLength, 0, size.why)
            XCTAssertLessThanOrEqual(layout.edgeFadeLength, first.display.minX + 0.001, "\(size.why): the fade bleeds into the phone")
            XCTAssertLessThanOrEqual(layout.edgeFadeLength, size.width - last.display.maxX + 0.001,
                                     "\(size.why): the fade bleeds into the widget")
        }
    }

    /// Under Reduce Motion the playhead rests in the car display, on the line, and its halo clears the car's artwork square.
    func test_stillPlayhead_restsInTheCar_clearOfItsArtwork() {
        for size in Self.sizes {
            let height = size.height ?? EverywhereLayout.naturalHeight(forWidth: size.width)
            let layout = EverywhereLayout.make(in: CGSize(width: size.width, height: height))
            guard let car = layout.placed.first(where: { $0.device == .car }), let head = layout.stillHead else {
                return XCTFail(size.why)
            }
            XCTAssertEqual(head.y, car.display.midY, accuracy: 0.001, "\(size.why): the playhead is on the line")
            let r = layout.haloRadius
            XCTAssertGreaterThan(r, 0, size.why)
            let halo = CGRect(x: head.x - r, y: head.y - r, width: 2 * r, height: 2 * r)
            XCTAssertTrue(car.display.contains(halo), "\(size.why): the halo stays inside the car's screen")
            XCTAssertFalse(halo.intersects(layout.artwork(for: car)), "\(size.why): the halo covers the car's artwork")
        }
    }

    /// The line's shape, element by element: a straight lead-in, straight across each screen at its middle, a curve between each
    /// pair of devices, and a straight run out to the right edge.
    func test_linePath_isStraightAcrossScreens_andAtTheEnds_curvedBetweenDevices() {
        for size in Self.sizes {
            let height = size.height ?? EverywhereLayout.naturalHeight(forWidth: size.width)
            let layout = EverywhereLayout.make(in: CGSize(width: size.width, height: height))
            // The element kinds in order, and where each straight segment ends (points compared to a hundredth: `Path` may store
            // them at a lower precision than `CGFloat`).
            var kinds: [String] = []
            var lineEnds: [CGPoint] = []
            layout.linePath.forEach { element in
                switch element {
                case .move: kinds.append("move")
                case .line(let to): kinds.append("line"); lineEnds.append(to)
                case .curve: kinds.append("curve")
                default: kinds.append("other")
                }
            }
            var expectedKinds = ["move", "line"]                    // the lead-in from the left edge
            var expectedEnds = [CGPoint]()
            for (index, placed) in layout.placed.enumerated() {
                if index == 0 {
                    expectedEnds.append(CGPoint(x: placed.display.minX, y: placed.display.midY))
                } else {
                    expectedKinds.append("curve")                   // between two devices
                }
                expectedKinds.append("line")                        // straight across the screen
                expectedEnds.append(CGPoint(x: placed.display.maxX, y: placed.display.midY))
            }
            expectedKinds.append("line")                            // out to the right edge
            expectedEnds.append(CGPoint(x: size.width, y: layout.placed.last?.display.midY ?? -1))
            XCTAssertEqual(kinds, expectedKinds, size.why)
            XCTAssertEqual(lineEnds.count, expectedEnds.count, size.why)
            for (end, expected) in zip(lineEnds, expectedEnds) {
                XCTAssertEqual(end.x, expected.x, accuracy: 0.01, size.why)
                XCTAssertEqual(end.y, expected.y, accuracy: 0.01, size.why)
            }
        }
    }

    /// A container squeezing the picture gets at least `minimumHeight`, so the devices never shrink to specks; a natural height
    /// below that (a very narrow width) is kept, and a roomy offer never makes it taller than natural.
    func test_fittedHeight_hasAFloor_andNeverExceedsNatural() {
        let natural = EverywhereLayout.naturalHeight(forWidth: 361)
        XCTAssertEqual(EverywhereLayout.fittedHeight(offered: nil, width: 361), natural, accuracy: 0.001)
        XCTAssertEqual(EverywhereLayout.fittedHeight(offered: 1000, width: 361), natural, accuracy: 0.001)
        XCTAssertEqual(EverywhereLayout.fittedHeight(offered: 80, width: 361), 80, accuracy: 0.001)
        XCTAssertEqual(EverywhereLayout.fittedHeight(offered: 12, width: 361), EverywhereLayout.minimumHeight, accuracy: 0.001)
        XCTAssertEqual(EverywhereLayout.fittedHeight(offered: 0, width: 361), EverywhereLayout.minimumHeight, accuracy: 0.001)
        let narrow = EverywhereLayout.naturalHeight(forWidth: 120)
        XCTAssertLessThan(narrow, EverywhereLayout.minimumHeight)
        XCTAssertEqual(EverywhereLayout.fittedHeight(offered: 10, width: 120), narrow, accuracy: 0.001)
        // At the floor, the devices keep a readable size on a phone.
        let floor = EverywhereLayout.make(in: CGSize(width: 361, height: EverywhereLayout.minimumHeight))
        XCTAssertGreaterThanOrEqual(floor.placed.first?.display.height ?? 0, 40, "the phone is still a phone at the floor")
    }

    /// The hero gets presence, a height cap keeps a wide window from turning it into a poster, and a header height is kept.
    func test_naturalHeight_givesTheHeroRoom_andIsCappedOnWideWindows() {
        let hero = EverywhereLayout.naturalHeight(forWidth: 361)
        XCTAssertGreaterThanOrEqual(hero, 84, "the welcome hero is a picture, not a strip")
        XCTAssertLessThanOrEqual(hero, 150)
        XCTAssertLessThanOrEqual(EverywhereLayout.naturalHeight(forWidth: 2000), 190, "a wide window does not blow the picture up")
    }

    // MARK: - Polish round 2: the car, the Lock Screen, colour, the hero, resuming

    /// Every size the picture is drawn at: the row sizes above, and the welcome hero at phone, Mac sheet and iPad widths.
    private static func allLayouts() -> [(why: String, layout: EverywhereLayout, size: CGSize)] {
        var all: [(String, EverywhereLayout, CGSize)] = Self.sizes.map { size in
            let canvas = CGSize(width: size.width, height: size.height ?? EverywhereLayout.naturalHeight(forWidth: size.width))
            return (size.why, EverywhereLayout.make(in: canvas), canvas)
        }
        for width in Self.heroWidths {
            let canvas = CGSize(width: width, height: EverywhereLayout.naturalHeight(forWidth: width, style: .hero))
            all.append(("hero at \(Int(width))", EverywhereLayout.make(in: canvas, style: .hero), canvas))
        }
        return all
    }

    private static let heroWidths: [CGFloat] = [375, 402, 500, 820, 1032]

    /// The car reads as a dashboard: a steering wheel beside a wide screen. The wheel sits left of the screen and below the line,
    /// and the line never runs through it (the line meets the car from above), at every size.
    func test_carWheel_sitsBesideTheScreen_andTheLineNeverCrossesIt() throws {
        for (why, layout, _) in Self.allLayouts() {
            let car = try XCTUnwrap(layout.placed.first { $0.device == .car }, why)
            let wheel = layout.carWheel(for: car)
            XCTAssertGreaterThan(car.display.width / car.display.height, 1.5, "\(why): a wide screen")
            XCTAssertLessThan(wheel.center.x + wheel.radius, car.display.minX, "\(why): the wheel is beside the screen")
            XCTAssertGreaterThan(wheel.center.y - wheel.radius, car.display.midY, "\(why): the wheel sits below the line")
            let ring = CGRect(x: wheel.center.x - wheel.radius, y: wheel.center.y - wheel.radius, width: 2 * wheel.radius,
                              height: 2 * wheel.radius).insetBy(dx: -layout.wheelRingWidth / 2, dy: -layout.wheelRingWidth / 2)
            XCTAssertTrue(car.footprint.insetBy(dx: -0.5, dy: -0.5).contains(ring), "\(why): the wheel is inside the car's footprint")
            let clearance = wheel.radius + layout.wheelRingWidth / 2 + layout.lineWidth / 2
            for step in 1...400 {
                let point = try XCTUnwrap(layout.linePath.trimmedPath(from: 0, to: Double(step) / 400).currentPoint)
                XCTAssertGreaterThan(hypot(point.x - wheel.center.x, point.y - wheel.center.y), clearance,
                                     "\(why): the line runs through the steering wheel at \(point)")
            }
        }
    }

    /// The Lock Screen: a clock at the top, a compact player (artwork and a pause glyph) just above the line, the line itself
    /// the player's progress, and the two Lock Screen buttons at the bottom. No padlock.
    func test_lockScreen_clockAndPlayerSitAboveTheLine_whichIsTheProgress() throws {
        for (why, layout, _) in Self.allLayouts() {
            let lock = try XCTUnwrap(layout.placed.first { $0.device == .lockScreen }, why)
            let parts = layout.lockScreenParts(for: lock)
            let line = lock.display.midY, half = layout.lineWidth / 2
            for (name, rect) in [("clock", parts.clock), ("player", parts.player), ("art", parts.art), ("glyph", parts.glyph)]
                + parts.buttons.map({ ("button", $0) }) {
                XCTAssertTrue(lock.display.contains(rect), "\(why): the \(name) is on the screen: \(rect) in \(lock.display)")
            }
            XCTAssertLessThan(parts.clock.maxY, parts.player.minY, "\(why): the clock is above the player")
            XCTAssertLessThan(parts.art.maxY, line - half, "\(why): the artwork is above the line")
            XCTAssertLessThan(parts.glyph.maxY, line - half, "\(why): the pause glyph is above the line")
            XCTAssertTrue(parts.player.minY < line - half && parts.player.maxY > line + half, "\(why): the line runs through the player")
            XCTAssertEqual(parts.buttons.count, 2, why)
            for button in parts.buttons {
                XCTAssertGreaterThan(button.minY, line + half, "\(why): the buttons sit below the line")
            }
            XCTAssertEqual(layout.artwork(for: lock), parts.art, "\(why): the lit artwork is the player's")
        }
        let source = try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(Self.sourcePath), encoding: .utf8)
        XCTAssertFalse(source.lowercased().contains("padlock"), "no padlock left in the drawing")
    }

    /// With a grey accent (Graphite) hue says nothing, so a lit device differs by fill and a device the playhead is in by
    /// stroke weight and fill; the played line is heavier than the track.
    func test_activeAndLitDevices_differByWeightAndFill_notOnlyHue() {
        let idle = EverywhereArt.ink(lit: 0, active: 0)
        let lit = EverywhereArt.ink(lit: 1, active: 0)
        let active = EverywhereArt.ink(lit: 1, active: 1)
        XCTAssertGreaterThanOrEqual(active.strokeScale, 1.6 * idle.strokeScale, "the device being played is drawn heavier")
        XCTAssertEqual(lit.strokeScale, idle.strokeScale, accuracy: 1e-9, "lit alone does not change the weight")
        XCTAssertGreaterThanOrEqual(lit.art - idle.art, 0.6, "a lit artwork square is filled, an unlit one faint")
        XCTAssertGreaterThan(lit.screen, idle.screen)
        XCTAssertGreaterThanOrEqual(active.screen - lit.screen, 0.06, "the active screen is filled more")
        XCTAssertGreaterThan(lit.outline, idle.outline)
        XCTAssertLessThanOrEqual(EverywhereArt.trackWidthShare, 0.6, "the unplayed track is thinner than the played line")
    }

    /// The colour follows the tint the surrounding UI uses (the app's accent, Graphite on a Mac set to it), not a fixed colour.
    func test_colour_followsTheTint() throws {
        let source = try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(Self.sourcePath), encoding: .utf8)
        XCTAssertTrue(source.contains("TintShapeStyle()"), "the art is shaded with the tint")
        XCTAssertFalse(source.contains("Color.accentColor"), "no fixed accent colour")
        XCTAssertFalse(source.contains("Color(red:"), "no fixed brand colour")
    }

    /// Scrolled out of view and back, the loop carries on where it stopped (no jump, no restart); a fresh showing still opens
    /// on the opening frame.
    func test_scrollingBackIntoView_resumesTheLoop() throws {
        let start = Date(timeIntervalSinceReferenceDate: 812_345_678.9)
        let paused = start.addingTimeInterval(2.2), now = start.addingTimeInterval(11)
        let resumed = EverywhereVisual.resumedStart(start, pausedAt: paused, now: now)
        XCTAssertEqual(EverywhereVisual.elapsed(at: now, since: resumed), EverywhereVisual.elapsed(at: paused, since: start), accuracy: 1e-6)
        XCTAssertEqual(EverywhereVisual.resumedStart(nil, pausedAt: nil, now: now), now, "nothing started: start now")
        XCTAssertEqual(EverywhereVisual.resumedStart(start, pausedAt: nil, now: now), start, "never paused: unchanged")
        XCTAssertEqual(EverywhereVisual.resumedStart(start, pausedAt: now.addingTimeInterval(5), now: now), start, "a clock that ran backwards never rewinds")
        let source = SourceScanning.prepared(try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(Self.sourcePath),
                                                        encoding: .utf8)).filter { !$0.isWhitespace }
        XCTAssertTrue(String(source).contains("startDate=Self.resumedStart(startDate,pausedAt:pausedAt,now:"), "the scroll handler resumes")
        XCTAssertTrue(String(source).contains("pausedAt=Date()"), "and leaving view records when it paused")
    }

    /// The welcome hero is larger than the row the sheet draws: on a phone the end devices are cut by the frame, inside the
    /// faded band, never to a sliver, and the inner devices stay whole and clear of the fade. On a wide window nothing is cut.
    func test_hero_isLarger_andCutsOnlyTheEndDevices_insideTheFade() throws {
        for width in Self.heroWidths {
            let height = EverywhereLayout.naturalHeight(forWidth: width, style: .hero)
            let layout = EverywhereLayout.make(in: CGSize(width: width, height: height), style: .hero)
            try assertNoSlivers(layout, width: width, height: height, why: "hero at \(Int(width))")
        }
        for width in [375, 402] as [CGFloat] {
            let hero = EverywhereLayout.make(in: CGSize(width: width, height: EverywhereLayout.naturalHeight(forWidth: width, style: .hero)),
                                             style: .hero)
            let row = EverywhereLayout.make(in: CGSize(width: width, height: EverywhereLayout.naturalHeight(forWidth: width)))
            XCTAssertGreaterThanOrEqual(hero.unit, 1.25 * row.unit, "\(Int(width)): the hero is at least a quarter larger")
            let ends = [hero.placed.first, hero.placed.last].compactMap { $0 }
            for end in ends {
                XCTAssertLessThan(Self.visibleShare(end.footprint, width: width), 0.8, "\(Int(width)): \(end.device) bleeds off the edge")
            }
            XCTAssertGreaterThan(EverywhereLayout.naturalHeight(forWidth: width, style: .hero),
                                 1.2 * EverywhereLayout.naturalHeight(forWidth: width), "\(Int(width)): the hero is taller")
        }
        for width in [820, 1032] as [CGFloat] {
            let layout = EverywhereLayout.make(in: CGSize(width: width, height: EverywhereLayout.naturalHeight(forWidth: width, style: .hero)),
                                               style: .hero)
            for placed in layout.placed {
                XCTAssertEqual(Self.visibleShare(placed.footprint, width: width), 1, accuracy: 1e-6, "\(Int(width)): nothing is cut")
            }
        }
    }

    /// Each showing opens with the playhead already in view: clear of the faded edge (where the hero's line starts off-screen),
    /// with its halo whole, and still early in the pass.
    func test_openingFrame_showsThePlayheadClearOfTheFade() throws {
        for (style, widths) in [(EverywhereLayout.Style.row, [375, 402, 520] as [CGFloat]), (.hero, Self.heroWidths)] {
            for width in widths {
                let size = CGSize(width: width, height: EverywhereLayout.naturalHeight(forWidth: width, style: style))
                let layout = EverywhereLayout.make(in: size, style: style)
                let opening = EverywhereVisual.openingPhase(for: style)
                XCTAssertLessThan(opening, 0.2, "\(style) \(Int(width)): still early in the pass")
                XCTAssertEqual(EverywhereArt.headAlpha(opening), 1, accuracy: 1e-9, "\(style) \(Int(width)): fully shown")
                let head = try XCTUnwrap(layout.linePath.trimmedPath(from: 0, to: opening / EverywhereArt.travel).currentPoint)
                XCTAssertGreaterThanOrEqual(head.x - layout.haloRadius, layout.edgeFadeLength,
                                            "\(style) \(Int(width)): the opening playhead sits in the fade at x \(head.x)")
            }
        }
        let appeared = Date(timeIntervalSinceReferenceDate: 812_345_678.9)
        XCTAssertEqual(EverywhereVisual.elapsed(at: appeared, since: appeared, style: .hero),
                       EverywhereVisual.openingPhase(for: .hero) * EverywhereVisual.period, accuracy: 1e-9)
    }

    /// Squeezed (a short phone or Mac window), the hero flattens its wave first, then falls back to the whole row at a smaller
    /// size; at no height is an end device cut to a sliver or anything clipped top or bottom.
    func test_hero_atShortHeights_neverCutsASliver() throws {
        for width in [375, 402, 500] as [CGFloat] {
            let natural = EverywhereLayout.naturalHeight(forWidth: width, style: .hero)
            for height in stride(from: natural, through: EverywhereLayout.minimumHeight, by: -3) {
                let layout = EverywhereLayout.make(in: CGSize(width: width, height: height), style: .hero)
                try assertNoSlivers(layout, width: width, height: height, why: "hero \(Int(width))×\(Int(height))")
            }
        }
    }

    private static func visibleShare(_ rect: CGRect, width: CGFloat) -> CGFloat {
        max(0, min(width, rect.maxX) - max(0, rect.minX)) / rect.width
    }

    private func assertNoSlivers(_ layout: EverywhereLayout, width: CGFloat, height: CGFloat, why: String) throws {
        XCTAssertEqual(layout.placed.map(\.device), EverywhereVisual.Device.allCases, why)
        let fade = layout.edgeFadeLength
        for (index, placed) in layout.placed.enumerated() {
            let f = placed.footprint
            XCTAssertGreaterThanOrEqual(f.minY, -0.5, "\(why): \(placed.device) is clipped at the top")
            XCTAssertLessThanOrEqual(f.maxY, height + 0.5, "\(why): \(placed.device) is clipped at the bottom")
            let share = Self.visibleShare(f, width: width)
            if index == 0 || index == layout.placed.count - 1 {
                XCTAssertTrue(share > 0.999 || (0.3...0.75).contains(share), "\(why): \(placed.device) is cut to a sliver (\(share))")
                if share < 0.999 {
                    XCTAssertGreaterThan(fade, 4, "\(why): a cut device dissolves into a faded edge")
                }
            } else {
                XCTAssertGreaterThanOrEqual(f.minX, fade - 0.5, "\(why): \(placed.device) reaches into the fade")
                XCTAssertLessThanOrEqual(f.maxX, width - fade + 0.5, "\(why): \(placed.device) reaches into the fade")
            }
        }
        for (left, right) in zip(layout.placed, layout.placed.dropFirst()) {
            XCTAssertLessThan(left.footprint.maxX, right.footprint.minX, "\(why): \(left.device) and \(right.device) overlap")
        }
    }

    // MARK: - Source

    func test_visual_isAbstract_andStillUnderReduceMotion() throws {
        let url = SourceScanning.repoRoot().appendingPathComponent(Self.sourcePath)
        let source = try String(contentsOf: url, encoding: .utf8)
        for required in ["MotionPreference.allowsLoopingEffects", ".accessibilityElement(children: .ignore)",
                         "EverywhereRows.visualLabel", ".accessibilityAddTraits(.isImage)",
                         "paused: Self.isPaused(", ".onScrollVisibilityChange(", "Self.elapsed(at: timeline.date, since: startDate, style: style)"] {
            XCTAssertTrue(source.contains(required), "the visual uses \(required)")
        }
        for forbidden in ["Image(\"", "Text("] {
            XCTAssertFalse(source.contains(forbidden), "no bitmap and no words in the art (\(forbidden))")
        }
    }

    // MARK: - Rendering

    func test_visual_rendersInBothThemes_atPhoneAndMacSheetWidths() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("everywhere-renders", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for width in [393, 520] as [CGFloat] {
            for scheme in [ColorScheme.light, .dark] {
                let image = try render(EverywhereVisual(), width: width, height: nil, scheme: scheme, scale: 2)
                XCTAssertGreaterThan(image.size.width, 0)
                XCTAssertGreaterThan(image.size.height, 40, "\(width) \(scheme): the picture has its natural height")
                XCTAssertGreaterThan(try inkedShare(image, scheme: scheme), 0.01, "\(width) \(scheme): something is drawn")
                let name = "everywhere-\(Int(width))-\(scheme == .light ? "light" : "dark").png"
                try write(image, to: folder.appendingPathComponent(name))
            }
        }
        Self.logger.info("⟦GETSTARTED⟧ everywhere renders: \(folder.path, privacy: .public)")
    }

    /// The still drawing and two moments of the loop, at hero and header size, for the owner's review. The still is what Reduce
    /// Motion shows; it is drawn, not empty.
    func test_art_rendersTheStill_andMomentsOfTheLoop() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("everywhere-renders", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let frames: [(name: String, fraction: Double?)] = [("still", nil), ("loop30", 0.3), ("loop62", 0.62),
                                                       ("loop76", 0.76), ("loop92", 0.92)]
        let sizes: [(name: String, width: CGFloat, height: CGFloat?)] = [("hero-393", 393, nil), ("header-393", 393, 80),
                                                                       ("hero-520", 520, nil), ("header-520", 520, 96)]
        for frame in frames {
            for size in sizes {
                for scheme in [ColorScheme.light, .dark] {
                    let art = EverywhereArt(fraction: frame.fraction)
                    let image = try render(art, width: size.width, height: size.height, scheme: scheme, scale: 3)
                    XCTAssertGreaterThan(try inkedShare(image, scheme: scheme), 0.01, "\(frame.name) \(size.name) \(scheme)")
                    let name = "art-\(frame.name)-\(size.name)-\(scheme == .light ? "light" : "dark").png"
                    try write(image, to: folder.appendingPathComponent(name))
                }
            }
        }
        Self.logger.info("⟦GETSTARTED⟧ everywhere art renders: \(folder.path, privacy: .public)")
    }

    // MARK: - Helpers

    /// The view on an opaque backdrop for the scheme (the art itself is transparent), padded like a screen's 16 pt gutters.
    private func render(_ view: some View, width: CGFloat, height: CGFloat?, scheme: ColorScheme, scale: CGFloat) throws -> UIImage {
        let backdrop: Color = scheme == .light ? .white : .black
        let content = view
            .frame(height: height)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(backdrop)
            .environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: content)
        renderer.proposedSize = ProposedViewSize(width: width, height: nil)
        renderer.scale = scale
        return try XCTUnwrap(renderer.uiImage, "\(width) \(scheme): no image")
    }

    /// The share of pixels that differ visibly from the backdrop.
    private func inkedShare(_ image: UIImage, scheme: ColorScheme) throws -> Double {
        let cg = try XCTUnwrap(image.cgImage)
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        XCTAssertTrue(drawn)
        let backdrop: Int = scheme == .light ? 255 : 0
        var inked = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let distance = abs(Int(pixels[index]) - backdrop) + abs(Int(pixels[index + 1]) - backdrop) + abs(Int(pixels[index + 2]) - backdrop)
            if distance > 24 { inked += 1 }
        }
        return Double(inked) / Double(width * height)
    }

    private func write(_ image: UIImage, to url: URL) throws {
        try XCTUnwrap(image.pngData()).write(to: url)
    }
}

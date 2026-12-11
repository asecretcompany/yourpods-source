import AppKit
import XCTest
@testable import YourPodsMenuBarKit

/// Render the actual AppKit view; no status item, display link or ordered window.
@MainActor final class BarRenderingTests: XCTestCase {
    private func view(_ status: BarStatus = .playing, chomper: Bool = false) -> BarContentView {
        let view = BarContentView(frame: NSRect(x: 0, y: 0, width: 180, height: 30))
        view.state = BarState(status: status, settings: AppSettings(showChomper: chomper))
        return view
    }

    private func render(_ view: BarContentView, appearance: NSAppearance.Name) throws -> NSBitmapImageRep {
        let saved = view.appearance
        defer { view.appearance = saved }
        view.appearance = NSAppearance(named: appearance)
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private func pixels(_ rep: NSBitmapImageRep, alpha: Double = 0.2) -> [(Int, Int, NSColor)] {
        var result: [(Int, Int, NSColor)] = []
        for x in 0..<rep.pixelsWide {
            for y in 0..<rep.pixelsHigh {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.alphaComponent > alpha {
                    result.append((x, y, c))
                }
            }
        }
        return result
    }

    func test_statusGlyphsStraddleTheMidlineAtFullSize() throws {
        for status in BarStatus.allCases {
            let rep = try render(view(status), appearance: .vibrantDark)
            let ink = pixels(rep)
            XCTAssertGreaterThan(ink.count, 20, status.rawValue)
            let low = try XCTUnwrap(ink.map { $0.1 }.min())
            let high = try XCTUnwrap(ink.map { $0.1 }.max())
            // A detached view's display cache can be 1x or 2x. Measure in points
            // so both retain the original 2x size and centering tolerances.
            let pointsPerPixel = rep.size.height / Double(rep.pixelsHigh)
            let centerOffset = abs(Double(low + high) / 2 - Double(rep.pixelsHigh) / 2) * pointsPerPixel
            XCTAssertLessThan(centerOffset, 1.5, status.rawValue)
            XCTAssertGreaterThan(Double(high - low + 1) * pointsPerPixel, 9, status.rawValue)
        }
    }

    func test_everyStatusGlyphFollowsBothMenuBarAppearances() throws {
        for status in BarStatus.allCases {
            for (appearance, light): (NSAppearance.Name, Bool) in [(.vibrantLight, false), (.vibrantDark, true)] {
                let ink = pixels(try render(view(status), appearance: appearance), alpha: 0.5)
                XCTAssertGreaterThan(ink.count, 20)
                let brightest = try XCTUnwrap(ink.map { $0.2.redComponent }.max())
                if light { XCTAssertGreaterThan(brightest, 0.6, status.rawValue) }
                else { XCTAssertLessThan(brightest, 0.4, status.rawValue) }
            }
        }
    }

    func test_chomperRingAndGlyphTintTogether() throws {
        let ink = pixels(try render(view(chomper: true), appearance: .vibrantDark), alpha: 0.5)
        XCTAssertGreaterThan(ink.count, 20)
        let peakAlpha = try XCTUnwrap(ink.map { $0.2.alphaComponent }.max())
        let darkest = try XCTUnwrap(ink.map { $0.2.redComponent }.min())
        print("Task5 chomper sample: pixels=\(ink.count) peakAlpha=\(peakAlpha) darkestRed=\(darkest)")
        XCTAssertEqual(ink.filter { $0.2.redComponent < 0.3 }.count, 0)
    }

    func test_framesReuseGlyphAndDoNotRemeasureTitle() throws {
        let drawing = view()
        drawing.state.title = "A long episode title that travels through the menu bar"
        drawing.state.settings.titleMode = .scroll
        let measurements = drawing.titleMeasureCountForTesting
        for frame in 0..<60 {
            drawing.advanceForTesting(elapsed: Double(frame) / 30)
            _ = try render(drawing, appearance: .vibrantDark)
        }
        XCTAssertEqual(drawing.glyphRenderCountForTesting, 1)
        XCTAssertEqual(drawing.titleMeasureCountForTesting, measurements)
        XCTAssertTrue(drawing.animationEnabled, "live drawing keeps animation eligibility")
        XCTAssertLessThanOrEqual(BarClock.marqueeFrameRate, 30)
        XCTAssertGreaterThan(BarClock.marqueeFrameRate, 0)
    }

    // menubarkit-7: the item must not change width as the clock's digits change width.
    func test_theItemKeepsOneWidthWhileTheClockDigitsChange() {
        let drawing = BarContentView(animationEnabled: false)
        var pushed: [Double] = []
        drawing.onWidthChange = { pushed.append($0) }
        var settings = AppSettings()
        settings.titleMode = .scroll; settings.timeDisplay = .elapsed
        drawing.state = BarState(status: .playing, title: "Ep 12", positionSec: 0, durationSec: 600, settings: settings)
        let base = drawing.intrinsicContentSize.width
        XCTAssertEqual(pushed, [base], "the first layout reaches the status item")
        for position in [41.0, 49, 51, 71, 111, 359, 599] {
            drawing.state.positionSec = position
            XCTAssertEqual(drawing.intrinsicContentSize.width, base, accuracy: 0.001, "at \(position) s")
        }
        XCTAssertEqual(pushed, [base], "no new width goes to the status item")
    }

    func test_aLongerEpisodeReservesRoomForItsLongerClockOnce() {
        let drawing = BarContentView(animationEnabled: false)
        var settings = AppSettings()
        settings.titleMode = .scroll; settings.timeDisplay = .elapsed
        drawing.state = BarState(status: .playing, title: "Ep 12", positionSec: 0, durationSec: 600, settings: settings)
        let short = drawing.intrinsicContentSize.width
        drawing.state = BarState(status: .playing, title: "Ep 12", positionSec: 0, durationSec: 7200, settings: settings)
        let long = drawing.intrinsicContentSize.width
        XCTAssertGreaterThan(long, short, "h:mm:ss needs more room than mm:ss")
        for position in [5.0, 599, 600, 3599, 3600, 7199] {
            drawing.state.positionSec = position
            XCTAssertEqual(drawing.intrinsicContentSize.width, long, accuracy: 0.001, "at \(position) s")
        }
    }

    // menubarkit-6: a playback tick that moves nothing visible costs nothing.
    func test_aPositionTickWithNoReadoutDoesNotRelayoutOrRedraw() {
        let drawing = BarContentView(animationEnabled: false)
        var settings = AppSettings()
        settings.titleMode = .scroll
        drawing.state = BarState(status: .playing, title: "A title", positionSec: 1, durationSec: 600, settings: settings)
        let measured = drawing.titleMeasureCountForTesting
        let redraws = drawing.redrawCountForTesting
        var pushed = 0
        drawing.onWidthChange = { _ in pushed += 1 }
        for tick in 1...40 { drawing.state.positionSec = 1 + Double(tick) * 0.5 }
        XCTAssertEqual(drawing.titleMeasureCountForTesting, measured, "no relayout")
        XCTAssertEqual(drawing.redrawCountForTesting, redraws, "no redraw")
        XCTAssertEqual(pushed, 0, "no width push")
    }

    func test_withAReadoutOnlyAChangedLabelRedrawsAndNeverRelaysOut() {
        let drawing = BarContentView(animationEnabled: false)
        var settings = AppSettings()
        settings.titleMode = .scroll; settings.timeDisplay = .elapsed
        drawing.state = BarState(status: .playing, title: "A title", positionSec: 1, durationSec: 600, settings: settings)
        let measured = drawing.titleMeasureCountForTesting
        let redraws = drawing.redrawCountForTesting
        drawing.state.positionSec = 1.5            // still "0:01"
        XCTAssertEqual(drawing.redrawCountForTesting, redraws, "the label did not change")
        drawing.state.positionSec = 2              // "0:02"
        XCTAssertEqual(drawing.redrawCountForTesting, redraws + 1)
        XCTAssertEqual(drawing.titleMeasureCountForTesting, measured, "the title is not measured again")
    }

    func test_alternatingAppearancesReuseTwoCachedGlyphs() throws {
        let drawing = view()
        for frame in 0..<40 {
            drawing.advanceForTesting(elapsed: Double(frame) / 30)
            _ = try render(drawing, appearance: frame.isMultiple(of: 2) ? .vibrantDark : .vibrantLight)
        }
        XCTAssertEqual(drawing.glyphRenderCountForTesting, 2)
    }

    func test_appearanceChangeRequestsRedrawWithoutPinningView() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 180, height: 30),
                              styleMask: [], backing: .buffered, defer: true)
        let drawing = view()
        let savedContent = window.contentView
        let savedAppearance = window.appearance
        defer { window.contentView = savedContent; window.appearance = savedAppearance; drawing.invalidate() }
        window.contentView = drawing
        XCTAssertNil(drawing.appearance)
        drawing.needsDisplay = false
        drawing.viewDidChangeEffectiveAppearance()
        XCTAssertTrue(drawing.needsDisplay)
    }

    func test_lightAndDarkActualRendersDifferAndRestoreAppearance() throws {
        let drawing = view()
        let light = try render(drawing, appearance: .vibrantLight).representation(using: .png, properties: [:])
        let dark = try render(drawing, appearance: .vibrantDark).representation(using: .png, properties: [:])
        XCTAssertNotNil(light); XCTAssertNotNil(dark); XCTAssertNotEqual(light, dark)
        XCTAssertNil(drawing.appearance)
    }

    private func mark(tint: NSColor, badge: BrandMark.Badge) throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 80, pixelsHigh: 80,
             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        BrandMark.draw(in: NSRect(x: 8, y: 8, width: 60, height: 60), tint: tint, badge: badge)
        return rep
    }

    func test_attentionBadgeAddsVisibleInkAndWidth() throws {
        let plain = try mark(tint: .white, badge: .none)
        let badged = try mark(tint: .white, badge: .exclamation)
        XCTAssertGreaterThan(pixels(plain).count, 20)
        XCTAssertNotEqual(plain.representation(using: .png, properties: [:]), badged.representation(using: .png, properties: [:]))
        XCTAssertEqual(BrandMark.width(forHeight: 19, badge: .none), 19)
        XCTAssertGreaterThan(BrandMark.width(forHeight: 19, badge: .exclamation), 19)
    }

    func test_markTintAndDimmingPreserveWhiteInkAndActualAlpha() throws {
        for (tint, expected): (NSColor, Double) in [(.black, 0), (.white, 1), (.white.withAlphaComponent(0.45), 1)] {
            let ink = pixels(try mark(tint: tint, badge: .none), alpha: 0.15)
            XCTAssertGreaterThan(ink.count, 20)
            let peak = try XCTUnwrap(ink.map { $0.2.redComponent }.max())
            XCTAssertEqual(peak, expected, accuracy: 0.1)
            if tint.alphaComponent < 1 {
                XCTAssertLessThan(try XCTUnwrap(ink.map { $0.2.alphaComponent }.max()), 0.75)
            }
        }
    }
}

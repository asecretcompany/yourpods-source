import Foundation
import XCTest

@testable import YourPodsMenuBarKit

/// The Omarchy width budget (`Panel.qml:53-63`) is exact and is ported as an identity,
/// not re-derived: `chrome + label + padding == ceiling`. Widening the budget is what
/// would overrun the ceiling, so the accounting is asserted directly.
@MainActor final class BarLayoutTests: XCTestCase {

    private func input(
        maxWidth: Double = 200,
        titleMode: TitleMode = .scroll,
        chomper: Bool = false,
        glyph: Double = 14,
        chomperSize: Double = 18,
        visualizer: Bool = false,
        visualizerWidth: Double = 26,
        time: Double = 0,
        naturalLabel: Double = 400
    ) -> BarLayout.Input {
        BarLayout.Input(
            maxWidgetWidth: maxWidth, titleMode: titleMode,
            chomperActive: chomper, glyphWidth: glyph, chomperSize: chomperSize,
            visualizerActive: visualizer, visualizerWidth: visualizerWidth,
            timeWidth: time, naturalLabelWidth: naturalLabel
        )
    }

    func test_chromeChargesOneGapPerElement() {
        // Glyph only: one element, one gap.
        let glyphOnly = BarLayout(input()).chromeWidth
        XCTAssertTrue(glyphOnly == 14 + BarLayout.gap)

        // Glyph + visualizer + time: three elements, three gaps.
        let all = BarLayout(input(visualizer: true, time: 30)).chromeWidth
        XCTAssertTrue(all == 14 + 26 + 30 + 3 * BarLayout.gap)
    }

    func test_theChomperReplacesTheGlyphRatherThanJoiningIt() {
        let plain = BarLayout(input(chomper: false, glyph: 14, chomperSize: 18))
        let chomping = BarLayout(input(chomper: true, glyph: 14, chomperSize: 18))
        XCTAssertTrue(plain.chromeWidth == 14 + BarLayout.gap)
        XCTAssertTrue(chomping.chromeWidth == 18 + BarLayout.gap)
    }

    func test_chromePlusLabelPlusPaddingEqualsTheCeiling() {
        // A title far wider than the budget: the label is what gives way, and the
        // three parts must add back up to exactly the ceiling.
        for maxWidth in [80.0, 140.0, 200.0, 260.0] {
            for time in [0.0, 30.0] {
                for viz in [false, true] {
                    let l = BarLayout(input(maxWidth: maxWidth, visualizer: viz,
                                            time: time, naturalLabel: 9999))
                    XCTAssertTrue(l.labelWidth == l.labelBudget)
                    guard l.labelBudget > 0 else {
                        // Chrome alone already overran; covered by the test below.
                        XCTAssertTrue(l.overflowsCeiling)
                        continue
                    }
                    XCTAssertTrue(l.chromeWidth + l.labelWidth + BarLayout.outerPadding == maxWidth,
                            "budget must close exactly at ceiling \(maxWidth)")
                    XCTAssertTrue(!l.overflowsCeiling)
                }
            }
        }
    }

    func test_chromeAloneCanOverrunTheCeiling() {
        // The ported budget only ever takes width from the title. Once the label is at
        // zero there is nothing left to give, so the identity stops closing and the
        // item paints wider than its ceiling. Reachable here — unlike in Omarchy —
        // because the bar count, the time readout and maxWidth are all user settings.
        let l = BarLayout(input(maxWidth: 80, visualizer: true, visualizerWidth: 40,
                                time: 30, naturalLabel: 9999))
        XCTAssertTrue(l.labelBudget == 0)
        XCTAssertTrue(l.totalWidth > l.ceiling)
        XCTAssertTrue(l.overflowsCeiling)
    }

    func test_aBarThatFitsNeverReportsOverflow() {
        XCTAssertTrue(!BarLayout(input(maxWidth: 200, naturalLabel: 20)).overflowsCeiling)
        XCTAssertTrue(!BarLayout(input(maxWidth: 200, naturalLabel: 9999)).overflowsCeiling)
        XCTAssertTrue(!BarLayout(input(maxWidth: 200, titleMode: .hidden)).overflowsCeiling)
    }

    func test_theTitleIsWhatGivesWay() {
        // Everything else has a fixed size, so growing the chrome shrinks the label
        // and never the ceiling.
        let narrow = BarLayout(input(visualizer: true, time: 40, naturalLabel: 9999))
        let wide = BarLayout(input(visualizer: false, time: 0, naturalLabel: 9999))
        XCTAssertTrue(narrow.labelWidth < wide.labelWidth)
        XCTAssertTrue(narrow.totalWidth <= 200)
        XCTAssertTrue(wide.totalWidth <= 200)
    }

    func test_theBudgetNeverGoesNegative() {
        let crushed = BarLayout(input(maxWidth: 80, visualizer: true,
                                      visualizerWidth: 200, time: 90, naturalLabel: 9999))
        XCTAssertTrue(crushed.labelBudget == 0)
        XCTAssertTrue(crushed.labelWidth == 0)
    }

    func test_aShortTitleKeepsItsNaturalWidth() {
        let l = BarLayout(input(naturalLabel: 40))
        XCTAssertTrue(l.labelWidth == 40)
        XCTAssertTrue(!l.needsScroll)
        XCTAssertTrue(l.totalWidth == l.chromeWidth + 40 + BarLayout.outerPadding)
    }

    func test_theBudgetIsTheOnlyCapOnTheTitle() {
        // The layout dropped Omarchy's `maxLabelWidth`: two overlapping ceilings on one box,
        // where `min(maxLabelWidth, natural, budget)` made it impossible to say which
        // one was binding. `maxWidth` is now the single knob.
        let wide = BarLayout(input(maxWidth: 400, naturalLabel: 9999))
        let narrow = BarLayout(input(maxWidth: 200, naturalLabel: 9999))
        XCTAssertTrue(wide.labelWidth == wide.labelBudget)
        XCTAssertTrue(narrow.labelWidth == narrow.labelBudget)
        XCTAssertTrue(wide.labelWidth > narrow.labelWidth)
    }

    func test_hiddenDropsTheTitleEntirely() {
        let l = BarLayout(input(titleMode: .hidden, naturalLabel: 9999))
        XCTAssertTrue(l.labelWidth == 0)
        XCTAssertTrue(!l.needsScroll)
        XCTAssertTrue(l.totalWidth == l.chromeWidth + BarLayout.outerPadding)
    }

    func test_onlyScrollModeMarquees() {
        XCTAssertTrue(BarLayout(input(titleMode: .scroll, naturalLabel: 9999)).needsScroll)
        XCTAssertTrue(!BarLayout(input(titleMode: .static, naturalLabel: 9999)).needsScroll)
        XCTAssertTrue(!BarLayout(input(titleMode: .hidden, naturalLabel: 9999)).needsScroll)
    }

    func test_aLabelTooNarrowToReadIsNotDrawn() {
        // Below a few points the title is noise rather than information.
        let l = BarLayout(input(maxWidth: 80, visualizer: true, visualizerWidth: 30,
                                time: 26, naturalLabel: 9999))
        XCTAssertTrue(l.labelWidth <= 12)
        XCTAssertTrue(!l.showsLabel)
    }

    func test_theCeilingHasAFloorOfEighty() {
        XCTAssertTrue(BarLayout(input(maxWidth: 10)).ceiling == 80)
        XCTAssertTrue(BarLayout(input(maxWidth: 0)).ceiling == 80)
    }
}

@MainActor final class VisualizerGeometryTests: XCTestCase {
    func test_barCountIsClampedToTheDrawableRange() {
        XCTAssertTrue(BarLayout.visualizerBarCount(1) == 3)
        XCTAssertTrue(BarLayout.visualizerBarCount(9) == 9)
        XCTAssertTrue(BarLayout.visualizerBarCount(99) == 24)
    }

    func test_widthIsBarsPlusInternalGaps() {
        // n bars have n-1 gaps between them, never n.
        XCTAssertTrue(BarLayout.visualizerWidth(count: 9, barWidth: 3)
                == 9 * 3 + 8 * BarLayout.visualizerBarGap)
    }

    func test_aSingleBarHasNoGaps() {
        XCTAssertTrue(BarLayout.visualizerWidth(count: 1, barWidth: 3) == 3)
    }

    func test_noBarsIsNoWidth() {
        // The thickness floor moved to `AppSettings.clamped` when it was split out of
        // `titleFontSize`; the geometry is now told the width rather than deriving it.
        XCTAssertTrue(BarLayout.visualizerWidth(count: 0, barWidth: 3) == 0)
    }
}

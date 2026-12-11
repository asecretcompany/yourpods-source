import Foundation
import XCTest

@testable import YourPodsMenuBarKit

/// A marquee that scrolls for ever is a redraw that never stops, and on a status
/// item a redraw is not cheap — AppKit re-snapshots the whole item once per menu bar
/// every time. So the title says its piece and then rests, and how long it keeps going
/// is the listener's call.
@MainActor final class TitleScrollExtentTests: XCTestCase {

    /// The title keeps scrolling while it plays unless the listener picks
    /// Briefly, which still rests after three passes.
    func test_theDefaultScrollsForAsLongAsItPlays_andBrieflyRestsAfterThree() {
        XCTAssertTrue(AppSettings().titleScrollExtent == .always)
        XCTAssertTrue(BarAnimation.restAfterPasses == 3)
    }

    func test_anUnreadableSettingRestsRatherThanScrollingForEver() {
        // Corruption must not pick the most expensive option.
        XCTAssertTrue(TitleScrollExtent(setting: "nonsense") == .passes)
        XCTAssertTrue(TitleScrollExtent(setting: nil) == .passes)
    }

    func test_eachModeParsesFromWhatWeStore() {
        for mode in TitleScrollExtent.allCases {
            XCTAssertTrue(TitleScrollExtent(setting: mode.rawValue) == mode)
        }
    }

    func test_alwaysNeverRests() {
        XCTAssertTrue(BarAnimation.marqueeHasMoreToShow(extent: .always, passesCompleted: 99,
                                                  isHovered: false))
    }

    func test_passesStopAfterTheThirdOne() {
        XCTAssertTrue(BarAnimation.marqueeHasMoreToShow(extent: .passes, passesCompleted: 0,
                                                  isHovered: false))
        XCTAssertTrue(BarAnimation.marqueeHasMoreToShow(extent: .passes, passesCompleted: 2.9,
                                                  isHovered: false))
        XCTAssertTrue(!BarAnimation.marqueeHasMoreToShow(extent: .passes, passesCompleted: 3,
                                                   isHovered: false))
    }

    /// Hovering is the whole gesture in that mode, so it overrides a spent pass count.
    func test_hoverScrollsOnlyUnderThePointer() {
        XCTAssertTrue(!BarAnimation.marqueeHasMoreToShow(extent: .hover, passesCompleted: 0,
                                                   isHovered: false))
        XCTAssertTrue(BarAnimation.marqueeHasMoreToShow(extent: .hover, passesCompleted: 99,
                                                  isHovered: true))
    }

    /// The count is in whole trips of the label past the clip, not in seconds — a long
    /// title and a short one both get three readings.
    func test_passesAreCountedInTripsNotSeconds() {
        let clip = 100.0, label = 200.0, speed = 30.0
        let one = BarAnimation.marqueeDuration(clipWidth: clip, labelWidth: label,
                                               pointsPerSecond: speed)
        XCTAssertTrue(BarAnimation.marqueePassesCompleted(elapsed: one, clipWidth: clip,
                                                    labelWidth: label,
                                                    pointsPerSecond: speed) == 1)
        XCTAssertTrue(BarAnimation.marqueePassesCompleted(elapsed: one * 3, clipWidth: clip,
                                                    labelWidth: label,
                                                    pointsPerSecond: speed) == 3)
    }

    // menubarkit-1: resting is decided once and is sticky, for `.passes` only.
    func test_restingIsStickyForPassesAndMeansNothingForTheOtherExtents() {
        let rows: [(extent: TitleScrollExtent, passes: Double, was: Bool, settled: Bool)] = [
            (.passes, 2.9, false, false), (.passes, 3, false, true),
            (.passes, 0.5, true, true),    // the clip widened: fewer passes by the new measure, still rested
            (.always, 99, true, false), (.hover, 99, true, false)]
        for row in rows {
            XCTAssertEqual(BarAnimation.marqueeSettled(extent: row.extent, passesCompleted: row.passes,
                                                       wasSettled: row.was), row.settled, "\(row)")
        }
        XCTAssertFalse(BarAnimation.marqueeHasMoreToShow(extent: .passes, passesCompleted: 0.5,
                                                         isHovered: false, settled: true))
        XCTAssertTrue(BarAnimation.marqueeHasMoreToShow(extent: .always, passesCompleted: 99,
                                                        isHovered: false, settled: true))
    }

    // MARK: - The visualizer's own version of the same question

    func test_theVisualizerAlsoSettlesByDefault() {
        XCTAssertTrue(AppSettings().visualizerMotion == .brief)
        XCTAssertTrue(BarAnimation.visualizerMotionSeconds == 5)
    }

    func test_anUnreadableVisualizerSettingSettles() {
        XCTAssertTrue(VisualizerMotion(setting: "nonsense") == .brief)
        XCTAssertTrue(VisualizerMotion(setting: nil) == .brief)
    }

    func test_eachVisualizerModeParsesFromWhatWeStore() {
        for motion in VisualizerMotion.allCases {
            XCTAssertTrue(VisualizerMotion(setting: motion.rawValue) == motion)
        }
    }

    /// Seconds, not passes: the cluster has no natural length to run to.
    func test_briefStopsAfterItsFewSeconds() {
        XCTAssertTrue(BarAnimation.visualizerKeepsMoving(motion: .brief, secondsSinceRestart: 4.9,
                                                   isHovered: false))
        XCTAssertTrue(!BarAnimation.visualizerKeepsMoving(motion: .brief, secondsSinceRestart: 5,
                                                    isHovered: false))
    }

    func test_theVisualizersOtherTwoModesMatchTheTitles() {
        XCTAssertTrue(BarAnimation.visualizerKeepsMoving(motion: .always, secondsSinceRestart: 999,
                                                   isHovered: false))
        XCTAssertTrue(!BarAnimation.visualizerKeepsMoving(motion: .hover, secondsSinceRestart: 0,
                                                    isHovered: false))
        XCTAssertTrue(BarAnimation.visualizerKeepsMoving(motion: .hover, secondsSinceRestart: 999,
                                                   isHovered: true))
    }

    /// The clock is shared, so a settled cluster must not keep it alive on its own.
    func test_aSettledClusterAndAParkedTitleStopTheClockTogether() {
        XCTAssertTrue(!BarAnimation.shouldRunClock(
            titleNeedsScroll: true, visualizerActive: true, isPlaying: true,
            isOnScreen: true, isPanelOpen: false,
            marqueeHasMoreToShow: false, visualizerKeepsMoving: false))
        // Either one still moving is reason enough to keep it.
        XCTAssertTrue(BarAnimation.shouldRunClock(
            titleNeedsScroll: true, visualizerActive: true, isPlaying: true,
            isOnScreen: true, isPanelOpen: false,
            marqueeHasMoreToShow: false, visualizerKeepsMoving: true))
    }




}

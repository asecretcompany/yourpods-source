import Foundation
import XCTest

@testable import YourPodsMenuBarKit

/// A menu bar app is judged on what it costs when you are not using it. The clock
/// runs only when something in the bar actually moves, and never when the bar is off
/// screen. This is the whole 0%-idle promise, so it is a pure decision with tests
/// rather than a condition scattered through the view.
@MainActor final class BarAnimationTests: XCTestCase {

    private func policy(
        scroll: Bool = false, visualizer: Bool = false,
        playing: Bool = false, onScreen: Bool = true, panelOpen: Bool = false
    ) -> Bool {
        BarAnimation.shouldRunClock(titleNeedsScroll: scroll, visualizerActive: visualizer,
                                    isPlaying: playing, isOnScreen: onScreen,
                                    isPanelOpen: panelOpen)
    }

    func test_displayWakeCannotResumeAnimationWhileTheSessionRemainsLocked() {
        assertVisibilitySequence([(.sessionLock, false), (.displaySleep, false),
                                  (.displayWake, false), (.sessionUnlock, true)])
    }

    func test_sessionUnlockCannotResumeAnimationWhileTheDisplayRemainsAsleep() {
        assertVisibilitySequence([(.displaySleep, false), (.sessionLock, false),
                                  (.sessionUnlock, false), (.displayWake, true)])
    }

    private func assertVisibilitySequence(_ events: [(BarContentView.VisibilityEvent, Bool)]) {
        let view = BarContentView()
        var settings = AppSettings()
        settings.titleMode = .scroll
        settings.titleScrollExtent = .always
        settings.showVisualizer = true
        settings.visualizerMotion = .always
        view.state = BarState(status: .playing, title: String(repeating: "Long title ", count: 30), settings: settings)
        XCTAssertTrue(view.shouldRunClock(isWindowVisible: true))
        for (event, visible) in events {
            view.receiveVisibility(event)
            XCTAssertEqual(view.shouldRunClock(isWindowVisible: true), visible, "\(event): clock admission")
            XCTAssertEqual(view.isMarqueeMovingForTesting, visible, "\(event): marquee")
            XCTAssertEqual(view.isVisualizerMovingForTesting, visible, "\(event): visualizer")
            XCTAssertFalse(view.shouldRunClock(isWindowVisible: false), "A missing or minimized window always parks")
        }
        view.isPanelOpen = true
        view.state.status = .paused
        XCTAssertFalse(view.shouldRunClock(isWindowVisible: true), "An open panel parks the paused marquee")
        view.isPanelOpen = false
        XCTAssertTrue(view.shouldRunClock(isWindowVisible: true), "A visible paused title can scroll")
        view.state = BarState()
        XCTAssertFalse(view.shouldRunClock(isWindowVisible: true), "Idle stays parked after resuming visibility")
    }

    // menubarkit-1: a title that has said its piece stays at rest.
    private func scrollingView(extent: TitleScrollExtent = .passes) -> BarContentView {
        let view = BarContentView(animationEnabled: false)
        var settings = AppSettings()
        settings.titleMode = .scroll; settings.titleScrollExtent = extent
        view.state = BarState(status: .playing,
                              title: String(repeating: "A long episode title ", count: 6),
                              positionSec: 0, durationSec: 600, settings: settings)
        return view
    }

    func test_aRestedTitleStaysRestedWhenTheClipWidthChanges() {
        let view = scrollingView()
        XCTAssertTrue(view.isMarqueeMovingForTesting)
        view.advanceForTesting(elapsed: view.marqueePassDurationForTesting * 3 + 0.01)
        XCTAssertFalse(view.isMarqueeMovingForTesting, "three passes spent")
        // The clip widens (or the time label narrows): the pass duration grows, so the same
        // elapsed time is now fewer passes. Resting is not undone by that.
        for width in [190.0, 210.0, 170.0] {
            view.state.settings.maxWidth = width
            XCTAssertFalse(view.isMarqueeMovingForTesting, "maxWidth \(width)")
        }
    }

    func test_aRestedTitleReadsAgainOnPlayPauseNewEpisodeAndExtentChange() {
        func rested() -> BarContentView {
            let view = scrollingView()
            view.advanceForTesting(elapsed: view.marqueePassDurationForTesting * 3 + 0.01)
            XCTAssertFalse(view.isMarqueeMovingForTesting)
            return view
        }
        let paused = rested(); paused.state.status = .paused
        XCTAssertTrue(paused.isMarqueeMovingForTesting, "pause is one of the three moments")
        let next = rested(); next.state.title = "A different, equally long episode title for the bar"
        XCTAssertTrue(next.isMarqueeMovingForTesting, "a new episode reads from the top")
        let always = rested(); always.state.settings.titleScrollExtent = .always
        XCTAssertTrue(always.isMarqueeMovingForTesting, "always never rests")
        always.state.settings.titleScrollExtent = .passes
        XCTAssertTrue(always.isMarqueeMovingForTesting, "switching back is a fresh reading")
    }

    /// Turning an animation on in Settings is a fresh reading as well. A bar whose title had
    /// already rested kept a newly enabled visualizer or scrolling title still until the next
    /// play, pause, episode or hover, because only the extent restarted the clock (2026-10-23).
    func test_turningAnAnimationOnInSettingsSetsItMoving() {
        func rested() -> BarContentView {
            let view = scrollingView()
            view.advanceForTesting(elapsed: view.marqueePassDurationForTesting * 3 + 0.01)
            XCTAssertFalse(view.isMarqueeMovingForTesting)
            return view
        }
        let visualizer = rested(); visualizer.state.settings.showVisualizer = true
        XCTAssertTrue(visualizer.isVisualizerMovingForTesting, "a visualizer just switched on moves")
        let title = rested()
        title.state.settings.titleMode = .static
        title.state.settings.titleMode = .scroll
        XCTAssertTrue(title.isMarqueeMovingForTesting, "a title switched back to scrolling reads from the top")
    }

    func test_anIdleBarRunsNoClock() {
        XCTAssertTrue(!policy())
    }

    func test_aScrollingTitleRunsTheClockEvenWhenPaused() {
        // The marquee is about the title not fitting, not about playback.
        XCTAssertTrue(policy(scroll: true, playing: false))
    }

    func test_theVisualizerRunsOnlyWhileAudioIsPlaying() {
        XCTAssertTrue(policy(visualizer: true, playing: true))
        XCTAssertTrue(!policy(visualizer: true, playing: false))
    }

    func test_nothingAnimatesWhileTheBarIsOffScreen() {
        XCTAssertTrue(!policy(scroll: true, playing: true, onScreen: false))
        XCTAssertTrue(!policy(visualizer: true, playing: true, onScreen: false))
    }

    func test_theMarqueeStopsWhileThePanelIsOpen() {
        // The panel shows the full title, so the bar has nothing left to reveal.
        XCTAssertTrue(!policy(scroll: true, panelOpen: true))
    }

    func test_theVisualizerKeepsRunningWhileThePanelIsOpen() {
        // It is a level meter, not a reveal; it stays live behind the panel.
        XCTAssertTrue(policy(visualizer: true, playing: true, panelOpen: true))
    }

    func test_theChomperNeverOutlivesTheMarquee() {
        // One boolean owns both, so a jaw still chewing beside a stopped title —
        // which would read as a bug — is unrepresentable.
        XCTAssertTrue(BarAnimation.chomperChews(titleNeedsScroll: true, isPlaying: true, isPanelOpen: false))
        XCTAssertTrue(!BarAnimation.chomperChews(titleNeedsScroll: false, isPlaying: true, isPanelOpen: false))
        XCTAssertTrue(!BarAnimation.chomperChews(titleNeedsScroll: true, isPlaying: false, isPanelOpen: false))
        XCTAssertTrue(!BarAnimation.chomperChews(titleNeedsScroll: true, isPlaying: true, isPanelOpen: true))
    }

    func test_marqueeDurationScalesWithDistanceNotAFixedTime() {
        // A marquee that always took the same time would crawl for long titles and
        // race for short ones, so the setting is a speed and the duration follows.
        let shortTitle = BarAnimation.marqueeDuration(clipWidth: 100, labelWidth: 120, pointsPerSecond: 30)
        let longTitle = BarAnimation.marqueeDuration(clipWidth: 100, labelWidth: 600, pointsPerSecond: 30)
        XCTAssertTrue(longTitle > shortTitle)
        XCTAssertTrue(shortTitle == (100.0 + 120.0) / 30.0)
    }

    func test_marqueeDurationHasAFloorAndSurvivesJunkSpeed() {
        XCTAssertTrue(BarAnimation.marqueeDuration(clipWidth: 1, labelWidth: 1, pointsPerSecond: 30) >= 1.0)
        XCTAssertTrue(BarAnimation.marqueeDuration(clipWidth: 100, labelWidth: 200, pointsPerSecond: 0) > 0)
        XCTAssertTrue(BarAnimation.marqueeDuration(clipWidth: 100, labelWidth: 200, pointsPerSecond: -5) > 0)
    }

    func test_marqueeOffsetWrapsOverTheFullTravel() {
        // Offset runs from +clipWidth down to -labelWidth, then repeats.
        let travel = 100.0 + 200.0
        let speed = 30.0
        let period = travel / speed
        XCTAssertTrue(BarAnimation.marqueeOffset(elapsed: 0, clipWidth: 100, labelWidth: 200,
                                           pointsPerSecond: speed) == 100)
        let atEnd = BarAnimation.marqueeOffset(elapsed: period, clipWidth: 100, labelWidth: 200,
                                               pointsPerSecond: speed)
        XCTAssertTrue(abs(atEnd - 100) < 0.001, "one full period returns to the start")
        let mid = BarAnimation.marqueeOffset(elapsed: period / 2, clipWidth: 100, labelWidth: 200,
                                             pointsPerSecond: speed)
        XCTAssertTrue(mid < 100 && mid > -200)
    }
}

/// What drives the visualizer now that real audio levels are impossible.
///
/// Measured 2026-08-24: `MTAudioProcessingTap` never fires for a remote asset, so a
/// streaming player can never have a genuine level. Rather than ship a control that
/// sits at its floor for every real episode, the bars respond to **playback state** —
/// and the Settings copy says so rather than implying a meter.
@MainActor final class VisualizerActivityTests: XCTestCase {

    func test_playingDrivesTheBars() {
        let level = BarAnimation.activityLevel(isPlaying: true)
        XCTAssertTrue(level > 0.5, "playing has to move the bars visibly")
        XCTAssertTrue(level <= 1)
    }

    func test_pausedRestsTheBars() {
        XCTAssertTrue(BarAnimation.activityLevel(isPlaying: false) == 0)
    }

    func test_theClusterIsDrawnWheneverAnEpisodeIsLoaded() {
        // Not "while playing": removing the bars on pause changes the status item's
        // width, so the menu bar item jumps every time playback pauses.
        XCTAssertTrue(BarStatus.playing.hasEpisode)
        XCTAssertTrue(BarStatus.paused.hasEpisode)
        XCTAssertTrue(BarStatus.buffering.hasEpisode)
        for status in [BarStatus.idle, .error] {
            XCTAssertTrue(!status.hasEpisode, "\(status) has no episode to visualise")
        }
    }

    func test_aPausedClusterNeedsNoClock() {
        // A static resting line does not need a display link.
        XCTAssertTrue(!BarAnimation.shouldRunClock(titleNeedsScroll: false, visualizerActive: true,
                                             isPlaying: false, isOnScreen: true,
                                             isPanelOpen: false))
        XCTAssertTrue(BarAnimation.shouldRunClock(titleNeedsScroll: false, visualizerActive: true,
                                            isPlaying: true, isOnScreen: true,
                                            isPanelOpen: false))
    }

    func test_aRestingClusterIsStillVisible() {
        // Model.visualizerBars keeps a thin resting line at 0.06 so the widget reads as
        // "here, idle" rather than "broken" — that property has to survive the change.
        let bars = Model.visualizerBars(level: BarAnimation.activityLevel(isPlaying: false),
                                        count: 9, tick: 3.2)
        XCTAssertTrue(bars.count == 9)
        XCTAssertTrue(bars.allSatisfy { $0 > 0 && $0 < 0.1 })
    }

    func test_aPlayingClusterActuallyVaries() {
        // A constant level still has to produce motion, or the bars are a static block.
        let level = BarAnimation.activityLevel(isPlaying: true)
        let first = Model.visualizerBars(level: level, count: 9, tick: 0)
        let later = Model.visualizerBars(level: level, count: 9, tick: 1.7)
        XCTAssertTrue(first != later, "the clock alone must move the bars")
        XCTAssertTrue(Set(first).count > 1, "the bars must differ from each other")
    }
}

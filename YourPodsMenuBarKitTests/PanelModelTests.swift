import AppKit
import Foundation
import XCTest

@testable import YourPodsMenuBarKit

/// The panel's behaviour with no window in the way: what each key does, and which
/// episode a keystroke actually plays.
@MainActor final class PanelModelTests: XCTestCase {

    private func loaded(_ titles: [String]) -> PanelModel {
        let model = PanelModel()
        model.content = PanelContent.make(from: PanelState(
                        queue: titles.enumerated().map {
                QueueItem(title: $1, episodeUrl: "https://cdn/\($0).mp3", sortOrder: Double($0))
            }))
        return model
    }

    private func playing(_ episode: NowPlaying, position: Double, duration: Double = 120,
                         seekable: Bool = true) -> PanelContent {
        PanelContent.make(from: PanelState(hasLocalPlayback: true, currentTitle: "Current Episode",
            positionSec: position, durationSec: duration,
            queue: [QueueItem(title: "Next", episodeGuid: "next")], nowPlaying: episode,
            canSeekCurrentEpisode: seekable))
    }

    func test_pointerPreviewSurvivesClockTicksAndCommitsOnceWithoutMovingTheQueueCursor() {
        let episode = NowPlaying(url: "enclosure", guid: "episode")
        let model = PanelModel()
        model.content = playing(episode, position: 30)
        var seeks: [Double] = []
        var played: String?
        model.onSeek = { _, time in seeks.append(time) }
        model.onPlay = { played = $0.episodeGuid }
        model.handle(.down)

        model.beginSeek(for: episode)
        model.previewSeek(to: 80, for: episode)
        model.content = playing(episode, position: 31)

        XCTAssertEqual(model.seekPosition, 80)
        XCTAssertEqual(seeks, [])
        XCTAssertEqual(model.selectedRowID, "next")

        model.previewSeek(to: 140, for: episode)
        XCTAssertEqual(model.seekPosition, 120)
        model.finishSeek(for: episode)
        model.finishSeek(for: episode)
        XCTAssertEqual(seeks, [120])

        XCTAssertTrue(model.handle(.activate))
        XCTAssertEqual(played, "next")
    }

    func test_episodeChangeOrPanelCloseDiscardsAnInFlightSeek() {
        let original = NowPlaying(url: "enclosure", guid: "episode", podcastURL: "feed", selectionRevision: 5)
        let replacements = [
            NowPlaying(url: "next enclosure", guid: "next episode", podcastURL: "feed", selectionRevision: 6),
            NowPlaying(url: "enclosure", guid: "episode", podcastURL: "other feed", selectionRevision: 5),
            NowPlaying(url: "enclosure", guid: "episode", podcastURL: "feed", selectionRevision: 7)
        ]

        for replacement in replacements {
            let model = PanelModel()
            model.content = playing(original, position: 30)
            var seeks: [Double] = []
            model.onSeek = { _, time in seeks.append(time) }

            model.beginSeek(for: original)
            model.previewSeek(to: 80, for: original)
            model.content = playing(replacement, position: 32)
            model.previewSeek(to: 90, for: original)
            model.finishSeek(for: original)
            XCTAssertEqual(model.seekPosition, 32)
            XCTAssertTrue(seeks.isEmpty)
        }

        let closing = PanelModel()
        closing.content = playing(original, position: 30)
        var seeks: [Double] = []
        var closed = false
        closing.onSeek = { _, time in seeks.append(time) }
        closing.onClose = { closed = true }
        closing.beginSeek(for: original)
        closing.previewSeek(to: 80, for: original)
        XCTAssertTrue(closing.handle(.escape))
        closing.finishSeek(for: original)
        XCTAssertTrue(closed)
        XCTAssertTrue(seeks.isEmpty)
    }

    func test_discreteAdjustmentSeeksTheCurrentEpisodeAndRejectsAnInvalidPosition() {
        let current = NowPlaying(url: "enclosure", guid: "current")
        let model = PanelModel()
        model.content = playing(current, position: 30)
        var seeks: [Double] = []
        var episodes: [NowPlaying] = []
        model.onSeek = { episode, time in
            episodes.append(episode)
            seeks.append(time)
        }

        model.seek(to: 75, for: current)
        model.seek(to: .nan, for: current)
        model.seek(to: 50, for: NowPlaying(url: "enclosure", guid: "old"))
        model.seek(to: -5, for: current)

        XCTAssertEqual(seeks, [75, 0])
        XCTAssertEqual(episodes, [current, current])
    }

    func test_nativeSliderAccessibilityAdjustmentUsesThePanelSeekAction() throws {
        _ = NSApplication.shared
        let episode = NowPlaying(url: "enclosure", guid: "episode")
        let model = PanelModel()
        model.content = playing(episode, position: 30)
        let timeline = try XCTUnwrap(model.content.nowPlaying?.seekTimeline)
        var seeks: [Double] = []
        model.onSeek = { _, time in seeks.append(time) }

        let slider = PanelSeekSlider()
        slider.display(timeline, position: 30, model: model)

        XCTAssertTrue(slider.isAccessibilityElement())
        XCTAssertEqual(slider.accessibilityRole(), .slider)
        XCTAssertEqual(slider.accessibilityLabel(), KitLocalization.text("Playback position"))
        XCTAssertEqual(slider.accessibilityValueDescription(), "0:30")
        // AppKit reports the hidden test control's action as unsuccessful even when it sends the change.
        _ = slider.accessibilityPerformIncrement()
        XCTAssertGreaterThan(slider.doubleValue, 30)
        XCTAssertEqual(seeks, [slider.doubleValue])
        XCTAssertNotEqual(slider.accessibilityValueDescription(), "0:30")
    }

    func test_nativeLeftAndRightArrowAdjustmentsUseThePanelSeekAction() throws {
        _ = NSApplication.shared
        let episode = NowPlaying(url: "enclosure", guid: "episode")
        let model = PanelModel()
        model.content = playing(episode, position: 30)
        let timeline = try XCTUnwrap(model.content.nowPlaying?.seekTimeline)
        var seeks: [Double] = []
        model.onSeek = { _, time in seeks.append(time) }

        let slider = PanelSeekSlider()
        slider.display(timeline, position: 30, model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 160, height: 40),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = slider
        XCTAssertTrue(window.makeFirstResponder(slider))
        XCTAssertTrue(window.firstResponder === slider)
        for (code, character): (UInt16, String) in [(124, "\u{F703}"), (123, "\u{F702}")] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: character,
                charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
            window.firstResponder?.keyDown(with: event)
        }

        XCTAssertEqual(seeks.count, 2)
        XCTAssertGreaterThan(seeks.first ?? 0, 30)
        XCTAssertEqual(seeks.last, 30)
    }

    func test_sliderAdoptsTheNewEpisodesTimelineWhenAStaleDragEnds() throws {
        _ = NSApplication.shared
        let original = NowPlaying(url: "original", guid: "one")
        let replacement = NowPlaying(url: "replacement", guid: "two")
        let model = PanelModel()
        model.content = playing(original, position: 30)
        var seeks: [Double] = []
        var episodes: [NowPlaying] = []
        model.onSeek = { episode, seconds in
            episodes.append(episode)
            seeks.append(seconds)
        }
        let slider = PanelSeekSlider()
        slider.display(try XCTUnwrap(model.content.nowPlaying?.seekTimeline), position: 30, model: model)
        slider.beginPointerTracking()
        slider.moveRight(nil)
        XCTAssertEqual(slider.doubleValue, 36)
        XCTAssertTrue(seeks.isEmpty)

        model.content = playing(replacement, position: 20, duration: 60)
        slider.display(try XCTUnwrap(model.content.nowPlaying?.seekTimeline), position: 20, model: model)
        XCTAssertEqual(slider.doubleValue, 36, "the control stays under the pointer")
        slider.endPointerTracking()

        XCTAssertTrue(seeks.isEmpty)
        XCTAssertEqual(slider.maxValue, 60)
        XCTAssertEqual(slider.doubleValue, 20)
        slider.moveRight(nil)
        XCTAssertEqual(episodes, [replacement])
        XCTAssertEqual(seeks, [23])
    }

    func test_sliderDisablesItselfWhenSeekabilityDisappearsDuringADrag() throws {
        _ = NSApplication.shared
        let episode = NowPlaying(url: "enclosure", guid: "current")
        let model = PanelModel()
        model.content = playing(episode, position: 30)
        var seeks: [Double] = []
        model.onSeek = { _, time in seeks.append(time) }

        let slider = PanelSeekSlider()
        slider.display(try XCTUnwrap(model.content.nowPlaying?.seekTimeline), position: 30, model: model)
        slider.beginPointerTracking()
        slider.moveRight(nil)
        model.content = playing(episode, position: 31, seekable: false)
        slider.endPointerTracking()

        XCTAssertFalse(slider.isEnabled)
        XCTAssertTrue(seeks.isEmpty)
    }

    func test_arrowingAndPressingEnterPlaysTheHighlightedEpisode() {
        let model = loaded(["one", "two", "three"])
        var played: QueueItem?
        model.onPlay = { played = $0 }

        _ = model.handle(.down)   // reveals the cursor on "one"
        _ = model.handle(.down)   // moves to "two"
        _ = model.handle(.activate)

        XCTAssertTrue(played?.title == "two")
    }

    func test_playingClosesThePanel() {
        let model = loaded(["one"])
        var closed = false
        model.onClose = { closed = true }
        model.onPlay = { _ in }

        _ = model.handle(.down)
        _ = model.handle(.activate)

        XCTAssertTrue(closed)
    }

    func test_enterBeforeAnyArrowPlaysNothing() {
        // The cursor is not showing, so there is no "highlighted" episode to mean.
        let model = loaded(["one", "two"])
        var played: QueueItem?
        model.onPlay = { played = $0 }

        _ = model.handle(.activate)

        XCTAssertTrue(played == nil)
    }

    func test_escapeClosesWithoutPlaying() {
        let model = loaded(["one"])
        var closed = false
        var played = false
        model.onClose = { closed = true }
        model.onPlay = { _ in played = true }

        _ = model.handle(.down)
        _ = model.handle(.escape)

        XCTAssertTrue(closed)
        XCTAssertTrue(!played)
    }



    func test_everyHandledKeyReportsItselfHandled() {
        let model = loaded(["one"])
        model.onPlay = { _ in }
        model.onClose = {}

        for key in [PanelKey.down, .up, .activate, .escape] {
            XCTAssertTrue(model.handle(key), "\(key) must be consumed, not passed to the system")
        }
    }

    func test_reopeningStartsWithNoSelection() {
        // A cursor left over from last time would highlight a row the user never chose,
        // and Enter would play it.
        let model = loaded(["one", "two"])
        _ = model.handle(.down)
        _ = model.handle(.down)

        model.prepareForDisplay()

        XCTAssertTrue(!model.selection.isActive)
        XCTAssertTrue(model.selection.index == 0)
    }

    func test_keysAgainstAnEmptyQueueDoNothingDangerous() {
        let model = PanelModel()
        model.content = PanelContent.make(from: PanelState())
        var played = false
        model.onPlay = { _ in played = true }

        _ = model.handle(.down)
        _ = model.handle(.activate)

        XCTAssertTrue(!played)
    }

    func test_retryAndSkipAreOfferedSeparatelyOnAFailure() {
        // On a hard failure the user chooses. Skipping silently would look
        // identical to having played the episode.
        let model = PanelModel()
        var retried = 0
        var skipped = 0
        model.onRetry = { retried += 1 }
        model.onSkipEpisode = { skipped += 1 }

        model.retry()
        model.skipEpisode()
        XCTAssertTrue(retried == 1)
        XCTAssertTrue(skipped == 1)
    }

    func test_retryAndSkipLeaveThePanelOpen() {
        // Unlike playing a row: the user is mid-decision about a failure, and closing
        // the panel under them hides the outcome of the button they just pressed.
        let model = PanelModel()
        var closed = 0
        model.onClose = { closed += 1 }
        model.onRetry = {}
        model.onSkipEpisode = {}

        model.retry()
        model.skipEpisode()
        XCTAssertTrue(closed == 0)
    }

    /// The panel's two skips are one word apart in English and opposite in effect:
    /// one throws the episode away, the other nudges thirty seconds inside it.
    func test_skippingWithinAnEpisodeIsNotSkippingTheEpisode() {
        let model = PanelModel()
        var episodesSkipped = 0
        var offsets: [Double] = []
        model.onSkipEpisode = { episodesSkipped += 1 }
        model.onSkipBy = { offsets.append($0) }

        model.skip(30, .forward)
        model.skip(15, .backward)

        XCTAssertTrue(offsets == [30, -15])
        XCTAssertTrue(episodesSkipped == 0, "nudging the playhead must not drop the episode")
    }

    func test_skippingWithinAnEpisodeLeavesThePanelOpen() {
        // Someone getting past a sponsor read is going to press it more than once.
        let model = PanelModel()
        var closed = 0
        model.onClose = { closed += 1 }
        model.onSkipBy = { _ in }

        model.skip(30, .forward)
        XCTAssertTrue(closed == 0)
    }
    func test_spaceTogglesPlaybackWithoutActivatingOrClosing() {
        let model = loaded(["one"])
        var toggles = 0
        var played = 0
        var closed = 0
        model.onTogglePlayPause = { toggles += 1 }
        model.onPlay = { _ in played += 1 }
        model.onClose = { closed += 1 }
        _ = model.handle(.down)
        XCTAssertTrue(model.handle(.togglePlayPause))
        XCTAssertEqual(toggles, 1)
        XCTAssertEqual(played, 0)
        XCTAssertEqual(closed, 0)
    }
    func test_keyMappingReservesSpaceForPlaybackAndDropsRefresh() {
        for code: UInt16 in [36, 76] {
            XCTAssertEqual(PanelKey.from(keyCode: code, characters: nil), .activate)
        }
        XCTAssertEqual(PanelKey.from(keyCode: 49, characters: " "), .togglePlayPause)
        XCTAssertEqual(PanelKey.from(keyCode: 126, characters: nil), .up)
        XCTAssertEqual(PanelKey.from(keyCode: 125, characters: nil), .down)
        XCTAssertEqual(PanelKey.from(keyCode: 53, characters: nil), .escape)
        XCTAssertNil(PanelKey.from(keyCode: 123, characters: nil)) // Left and Right reach a focused native slider.
        XCTAssertNil(PanelKey.from(keyCode: 124, characters: nil))
        XCTAssertNil(PanelKey.from(keyCode: 15, characters: "r"))
        XCTAssertNil(PanelKey.from(keyCode: 15, characters: "R"))
    }
    func test_contentChangesRequestResizeOnlyWhenSnapshotChanges() {
        let model = PanelModel()
        var changed = 0
        model.onContentChange = { changed += 1 }
        let content = PanelContent.make(from: PanelState(currentTitle: "Episode"))
        model.content = content
        model.content = content
        XCTAssertEqual(changed, 1)
    }
    // menubarkit-5: the list scrolls to the row the keyboard cursor is on.
    func test_theSelectedRowIDTracksTheKeyboardCursorThroughALongQueue() {
        let model = PanelModel()
        model.content = PanelContent.make(from: PanelState(queue: (1...15).map {
            QueueItem(title: "Episode \($0)", episodeGuid: "guid-\($0)", sortOrder: Double($0)) }))
        XCTAssertNil(model.selectedRowID, "no cursor until a key reveals it")
        model.handle(.down)
        XCTAssertEqual(model.selectedRowID, "guid-1", "the first arrow reveals the cursor on the first row")
        for _ in 0..<10 { model.handle(.down) }
        XCTAssertEqual(model.selectedRowID, "guid-11", "well past the first seven rows a 280 pt list shows")
        for _ in 0..<40 { model.handle(.down) }
        XCTAssertEqual(model.selectedRowID, "guid-15", "clamps at the last row")
        model.handle(.up)
        XCTAssertEqual(model.selectedRowID, "guid-14")
        model.prepareForDisplay()
        XCTAssertNil(model.selectedRowID, "opening the panel clears the cursor")
    }
}

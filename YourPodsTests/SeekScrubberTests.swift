import XCTest
@testable import YourPods

final class SeekScrubberTests: XCTestCase {

    func test_aDrag_holdsTheValue_andSeeksOnceAtTheEnd() {
        var scrubber = SeekScrubber()
        XCTAssertEqual(scrubber.editingChanged(true, current: 10), .none)
        XCTAssertTrue(scrubber.isEditing)
        XCTAssertEqual(scrubber.valueChanged(20), .none)
        XCTAssertEqual(scrubber.valueChanged(30), .none)
        XCTAssertEqual(scrubber.displayed(current: 11), 30, "the drag position, not playback, while dragging")
        XCTAssertEqual(scrubber.editingChanged(false, current: 12), .seek(30))
        XCTAssertFalse(scrubber.isEditing)
        XCTAssertEqual(scrubber.displayed(current: 12), 12, "playback again once the drag ended")
    }

    func test_keyboardAndVoiceOverSteps_seekAtOnce_withoutAnEditingSession() {
        var scrubber = SeekScrubber()
        XCTAssertEqual(scrubber.valueChanged(40), .seek(40))
        XCTAssertEqual(scrubber.valueChanged(70), .seek(70))
        XCTAssertFalse(scrubber.isEditing)
        XCTAssertEqual(scrubber.displayed(current: 7), 7)
    }

    func test_EDGE_endingWithoutBeginning_doesNothing() {
        var scrubber = SeekScrubber()
        XCTAssertEqual(scrubber.editingChanged(false, current: 5), .none)
        XCTAssertFalse(scrubber.isEditing)
    }

    func test_EDGE_aClickWithoutMovement_doesNotSeek() {
        var scrubber = SeekScrubber()
        XCTAssertEqual(scrubber.editingChanged(true, current: 50), .none)
        XCTAssertEqual(scrubber.editingChanged(false, current: 50), .none, "no value changed, so there is nothing to commit")
    }

    func test_EDGE_aSecondDragDoesNotReuseTheFirstOnesValue() {
        var scrubber = SeekScrubber()
        _ = scrubber.editingChanged(true, current: 10)
        _ = scrubber.valueChanged(20)
        XCTAssertEqual(scrubber.editingChanged(false, current: 10), .seek(20))
        _ = scrubber.editingChanged(true, current: 50)
        XCTAssertEqual(scrubber.editingChanged(false, current: 50), .none, "the stale 20 must not come back")
    }

    func test_EDGE_aBeginInsideADrag_restartsFromPlayback() {
        var scrubber = SeekScrubber()
        _ = scrubber.editingChanged(true, current: 10)
        _ = scrubber.valueChanged(20)
        _ = scrubber.editingChanged(true, current: 60)
        XCTAssertEqual(scrubber.displayed(current: 60), 60)
        XCTAssertEqual(scrubber.editingChanged(false, current: 60), .none)
    }
}

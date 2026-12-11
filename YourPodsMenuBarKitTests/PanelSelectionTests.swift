import Foundation
import XCTest

@testable import YourPodsMenuBarKit

/// The keyboard cursor, ported from `Panel.qml:745-763` behaviour-for-behaviour.
///
/// Two rules are easy to get wrong and both are deliberate: the **first** arrow press
/// reveals the cursor without moving it, and the selection **clamps rather than wraps**
/// — arrowing past the end of a queue must not silently jump back to the top.
@MainActor final class PanelSelectionTests: XCTestCase {

    func test_nothingIsSelectedBeforeTheFirstKeyPress() {
        let selection = PanelSelection()
        XCTAssertTrue(!selection.isActive)
        XCTAssertTrue(selection.activatableIndex(count: 5) == nil)
    }

    func test_theFirstArrowRevealsTheCursorWithoutMovingIt() {
        var selection = PanelSelection()
        selection.move(by: 1, count: 5)

        XCTAssertTrue(selection.isActive)
        XCTAssertTrue(selection.index == 0)
    }

    func test_subsequentArrowsMove() {
        var selection = PanelSelection()
        selection.move(by: 1, count: 5)   // reveal
        selection.move(by: 1, count: 5)
        selection.move(by: 1, count: 5)

        XCTAssertTrue(selection.index == 2)
    }

    func test_theSelectionClampsAtTheEndRatherThanWrapping() {
        var selection = PanelSelection()
        for _ in 0..<10 { selection.move(by: 1, count: 3) }

        XCTAssertTrue(selection.index == 2)
    }

    func test_theSelectionClampsAtTheTopRatherThanWrapping() {
        var selection = PanelSelection()
        selection.move(by: 1, count: 3)
        selection.move(by: 1, count: 3)
        for _ in 0..<10 { selection.move(by: -1, count: 3) }

        XCTAssertTrue(selection.index == 0)
    }

    func test_anEmptyQueueSwallowsTheKeyPressEntirely() {
        // Not even the reveal: there is nothing to point at.
        var selection = PanelSelection()
        selection.move(by: 1, count: 0)

        XCTAssertTrue(!selection.isActive)
        XCTAssertTrue(selection.activatableIndex(count: 0) == nil)
    }

    func test_enterPlaysTheHighlightedRow() {
        var selection = PanelSelection()
        selection.move(by: 1, count: 4)
        selection.move(by: 1, count: 4)

        XCTAssertTrue(selection.activatableIndex(count: 4) == 1)
    }

    func test_aQueueThatShrankUnderTheCursorActivatesNothing() {
        // A 45 s refresh can remove rows while the panel is open. Activating a stale
        // index would play the wrong episode, so it activates none.
        var selection = PanelSelection()
        for _ in 0..<6 { selection.move(by: 1, count: 6) }
        XCTAssertTrue(selection.index == 5)

        XCTAssertTrue(selection.activatableIndex(count: 2) == nil)
    }

    func test_closingResetsTheCursor() {
        var selection = PanelSelection()
        selection.move(by: 1, count: 4)
        selection.move(by: 1, count: 4)
        selection.reset()

        XCTAssertTrue(!selection.isActive)
        XCTAssertTrue(selection.index == 0)
    }
}

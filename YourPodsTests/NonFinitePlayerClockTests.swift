import XCTest
@testable import YourPods

/// The periodic time observer hands `AudioManager` `CMTime.seconds`, which is NaN for an invalid time and ±∞ for
/// an indefinite one. `currentPosition` feeds dozens of `Int(_:)` conversions (the Now Playing bar, the player and
/// episode sheets, Siri, bookmarks, progress sync), and `Int(.nan)` traps. A non-finite reading is not a position:
/// the tick is dropped and the last real position stands (audit 05.11 sweep follow-up).
@MainActor
final class NonFinitePlayerClockTests: XCTestCase {

    func test_aNonFiniteClockTick_isDropped_andTheLastRealPositionStands() {
        for bad in [Double.nan, .infinity, -.infinity] {
            let audioManager = AudioManager()
            var reported: [TimeInterval] = []
            audioManager.onPositionChanged = { reported.append($0) }

            audioManager.testablePlayerTick(42)
            audioManager.testablePlayerTick(bad)

            XCTAssertEqual(audioManager.currentPosition, 42, "[\(bad)] a non-finite tick must not replace the position")
            XCTAssertEqual(reported, [42], "[\(bad)] a non-finite tick must not reach the position listeners")
        }
    }
}

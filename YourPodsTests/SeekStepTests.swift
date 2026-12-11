import XCTest
@testable import YourPods

final class SeekStepTests: XCTestCase {
    func test_seconds_followTheConfiguredSkipIntervals() {
        // (direction, skipBack, skipForward) -> seconds to seek by
        let rows: [(SeekStep.Direction, Int, Int, Double)] = [
            (.forward, 15, 30, 30),
            (.backward, 15, 30, -15),
            (.backward, 10, 45, -10),
            (.forward, 10, 45, 45),
            (.forward, 5, 5, 5),
        ]
        for (direction, back, forward, expected) in rows {
            XCTAssertEqual(SeekStep.seconds(direction, skipBack: back, skipForward: forward), expected,
                           "\(direction) with back \(back) and forward \(forward)")
        }
    }
}

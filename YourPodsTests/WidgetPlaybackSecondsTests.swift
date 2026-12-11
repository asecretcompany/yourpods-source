import XCTest
@testable import YourPods

@MainActor
final class WidgetPlaybackSecondsTests: XCTestCase {
    func test_widgetSecondsAreBoundedAndKeepFrozenDurationPreference() {
        let limit = Int(Int32.max)
        let rows: [(position: Double, frozen: Int?, live: Double, positionResult: Int, durationResult: Int)] = [
            (.nan, nil, .nan, 0, 0),
            (.infinity, nil, .infinity, 0, 0),
            (-.infinity, nil, -.infinity, 0, 0),
            (-20, nil, -40, 0, 0),
            (.greatestFiniteMagnitude, nil, .greatestFiniteMagnitude, limit, limit),
            (Double(Int.max), nil, Double(Int.max), limit, limit),
            (680.75, 1560, 2421.9, 680, 1560),
            (680.75, nil, 2421.9, 680, 2421),
            (0, 0, 2421, 0, 0),
            (1, Int.max, 2421, 1, limit),
            (1, -1, 2421, 1, 0)
        ]
        for row in rows {
            let result = PlayerManager.widgetPlaybackSeconds(position: row.position,
                frozenDuration: row.frozen, liveDuration: row.live)
            XCTAssertEqual(result.position, row.positionResult)
            XCTAssertEqual(result.duration, row.durationResult)
        }
    }
}

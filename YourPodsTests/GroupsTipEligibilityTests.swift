import XCTest
@testable import YourPods

/// When tip 8 (groups) may show: a library big enough to want groups, and no group yet.
final class GroupsTipEligibilityTests: XCTestCase {

    func test_verdict() {
        let rows: [(followed: Int, groups: Int, expected: TipVerdict)] = [
            (7, 0, .notYet),
            (8, 0, .eligible),
            (30, 1, .retire),
            (0, 2, .retire),
        ]
        for row in rows {
            XCTAssertEqual(GroupsTipEligibility.verdict(followedShows: row.followed, groupCount: row.groups), row.expected, "\(row)")
        }
    }
}

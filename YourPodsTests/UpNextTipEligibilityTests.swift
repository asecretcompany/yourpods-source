import XCTest
@testable import YourPods

/// When tip 7 (arranging Up Next) may show: enough episodes, and the one-time banner gone.
final class UpNextTipEligibilityTests: XCTestCase {

    func test_isEligible() {
        let rows: [(count: Int, bannerGone: Bool, expected: Bool)] = [
            (2, true, false),
            (3, false, false),
            (3, true, true),
            (40, true, true),
        ]
        for row in rows {
            XCTAssertEqual(UpNextTipEligibility.isEligible(queueCount: row.count, bannerGone: row.bannerGone), row.expected, "\(row)")
        }
    }
}

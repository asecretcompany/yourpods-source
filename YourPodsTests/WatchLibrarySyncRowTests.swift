import XCTest
@testable import YourPods

/// The Sync with iPhone row at the top of the Apple Watch Library. It replaced the Library's toolbar refresh control,
/// which sent SwiftUI into a layout loop on watchOS 27 (0x8BADF00D, 2026-11-22).
final class WatchLibrarySyncRowTests: XCTestCase {

    // MARK: - State

    func test_rowState_followsTheLoadStateAndWhetherTheIPhoneIsInReach_table() {
        let cases: [(load: WatchLibraryLoadState, reachable: Bool, expected: WatchLibrarySyncRow)] = [
            (.idle, true, .syncNow),
            (.loading, true, .syncing),
            (.failed, true, .failed),
            (.idle, false, .phoneNotReachable),
            (.failed, false, .phoneNotReachable),
            // A request already sent ends in a reply or a failure on its own; until then it is still syncing.
            (.loading, false, .syncing),
        ]
        for c in cases {
            XCTAssertEqual(WatchLibrarySyncRow(loadState: c.load, isPhoneReachable: c.reachable), c.expected,
                           "\(c.load), iPhone reachable: \(c.reachable)")
        }
    }

    // MARK: - Tapping

    func test_onlySyncNowAndFailed_canBeTapped() {
        let all: [WatchLibrarySyncRow] = [.syncNow, .syncing, .failed, .phoneNotReachable]
        XCTAssertEqual(all.filter(\.isTappable), [.syncNow, .failed],
                       "a tap asks the iPhone again: pointless while a request is in flight or the iPhone is out of reach")
    }
}

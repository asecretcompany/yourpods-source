import UserNotifications
import XCTest
@testable import YourPods

/// When tip 6 (new-episode notifications) may show, from the library, the two settings and the system's permission.
final class NotificationsTipEligibilityTests: XCTestCase {

    func test_verdict() {
        let rows: [(followed: Int, refresh: Bool, notifications: Bool, permission: NotificationPermission, expected: TipVerdict)] = [
            (2, true, false, .notDetermined, .notYet),
            (3, true, false, .notDetermined, .eligible),
            (3, true, false, .allowed, .eligible),
            (3, false, false, .notDetermined, .notYet),   // Background Refresh off: nothing would find new episodes
            (9, true, true, .allowed, .retire),           // already on
            (9, true, false, .denied, .retire),           // only the system's Settings can change a denial
        ]
        for row in rows {
            XCTAssertEqual(NotificationsTipEligibility.verdict(followedShows: row.followed, backgroundRefreshOn: row.refresh,
                                                               notificationsOn: row.notifications, permission: row.permission),
                           row.expected, "\(row)")
        }
    }

    /// Whether tip 6 takes the Library's tip slot, decided from its own verdict before either tip draws: nil until the verdict
    /// is known, so tip 8 is not mounted in the meantime (TipKit would draw it, give it the day, and the slot would then pull
    /// it). A tip 6 already retired (✕, its action, its two days) leaves the slot to tip 8.
    func test_takesTheLibrarySlot_fromItsOwnVerdict() {
        let rows: [(verdict: TipVerdict?, invalidated: Bool, expected: Bool?)] = [
            (nil, false, nil),
            (.notYet, false, false),
            (.retire, false, false),
            (.eligible, false, true),
            (.eligible, true, false),
        ]
        for row in rows {
            XCTAssertEqual(NotificationsTipEligibility.takesTheSlot(verdict: row.verdict, invalidated: row.invalidated),
                           row.expected, "\(String(describing: row.verdict)), invalidated \(row.invalidated)")
        }
    }

    func test_permission_fromTheSystemStatus() {
        let rows: [(UNAuthorizationStatus, NotificationPermission)] = [
            (.notDetermined, .notDetermined), (.denied, .denied), (.authorized, .allowed), (.provisional, .allowed),
        ]
        for (status, expected) in rows {
            XCTAssertEqual(NotificationPermission(status), expected, "\(status.rawValue)")
        }
    }
}

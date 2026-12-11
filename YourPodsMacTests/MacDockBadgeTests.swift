// YourPodsMacTests/MacDockBadgeTests.swift
import XCTest
@testable import YourPods

/// The Mac Dock badge. Read-only: pure rules, and which setter the badge service holds.
@MainActor
final class MacDockBadgeTests: XCTestCase {
    func test_label_perCount() {
        let rows: [(count: Int, label: String?)] = [
            (0, nil), (-1, nil), (1, "1"), (42, "42"), (1234, "1234"),
        ]
        for row in rows {
            XCTAssertEqual(DockTileBadgeCenter.label(for: row.count), row.label, "\(row.count)")
        }
    }

    /// Installed in the test host too, so no path here reaches the real `setBadgeCount`.
    func test_launch_installsTheDockSetter() {
        XCTAssertTrue(BadgeService.shared.notificationCenter is DockTileBadgeCenter)
    }

    func test_aTestHost_neverRefreshesOnActivation() {
        XCTAssertTrue(MacDockBadge.refreshesOnActivation(isTestHost: false))
        XCTAssertFalse(MacDockBadge.refreshesOnActivation(isTestHost: true))
    }

    /// In front means active, so a fresh episode isn't announced while you're looking at the app.
    /// A test host is always in the background, as on iOS.
    func test_notificationState_perActivity() {
        let rows: [(active: Bool, testHost: Bool, expected: ApplicationState)] = [
            (false, false, .background),
            (true, false, .active),
            (true, true, .background),
        ]
        for row in rows {
            XCTAssertEqual(NewEpisodeNotificationService.applicationState(isActive: row.active,
                                                                          isTestHost: row.testHost),
                           row.expected, "active=\(row.active) testHost=\(row.testHost)")
        }
    }
}

// YourPodsMacTests/MacBackgroundRefreshTests.swift
import XCTest
import UserNotifications
@testable import YourPods

/// Read-only: the pure reconcile decision, the log line, and that this test host has
/// no scheduler.
@MainActor
final class MacBackgroundRefreshTests: XCTestCase {
    func test_change_perSettingsAndSchedule() {
        let rows: [(name: String, enabled: Bool, interval: TimeInterval, scheduled: TimeInterval?,
                    testHost: Bool, expected: MacBackgroundRefresh.Change)] = [
            ("first launch", true, 3600, nil, false, .start(3600)),
            ("nothing changed", true, 3600, 3600, false, .none),
            ("a new interval", true, 900, 3600, false, .restart(900)),
            ("turned off", false, 3600, 3600, false, .stop),
            ("off, nothing scheduled", false, 3600, nil, false, .none),
            ("a test host", true, 3600, nil, true, .none),
        ]
        for row in rows {
            XCTAssertEqual(MacBackgroundRefresh.change(enabled: row.enabled, interval: row.interval,
                                                       scheduled: row.scheduled, isTestHost: row.testHost),
                           row.expected, row.name)
        }
    }

    func test_thisTestHost_hasNoScheduler() {
        XCTAssertFalse(MacBackgroundRefresh.shared.isScheduled,
                       "a test run must never refresh the developer's real library")
    }

    func test_runLine_perOutcome() {
        XCTAssertEqual(MacBackgroundRefresh.runLine(.finished), "⟦mac-refresh⟧ run outcome=finished")
        XCTAssertEqual(MacBackgroundRefresh.runLine(.deferred), "⟦mac-refresh⟧ run outcome=deferred")
        XCTAssertEqual(MacBackgroundRefresh.runLine(.skipped), "⟦mac-refresh⟧ run outcome=skipped")
    }

    // MARK: - Notifications permission

    /// A Don't Allow at the first prompt sticks: macOS never asks again, so the pane says so.
    func test_theDeniedNote_showsOnlyWhenNotificationsAreOnAndMacOSSaysNo() {
        let rows: [(status: UNAuthorizationStatus, on: Bool, shows: Bool)] = [
            (.denied, true, true), (.denied, false, false),
            (.authorized, true, false), (.provisional, true, false), (.notDetermined, true, false),
        ]
        for row in rows {
            XCTAssertEqual(MacNotificationPermission.showsDeniedNote(status: row.status, notificationsOn: row.on),
                           row.shows, "\(row.status.rawValue) on=\(row.on)")
        }
    }

    func test_openSystemSettings_goesToNotificationsAtThisApp() {
        XCTAssertEqual(MacNotificationPermission.settingsURL(bundleID: "com.asecretcompany.yourpods")?.absoluteString,
                       "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=com.asecretcompany.yourpods")
    }
}

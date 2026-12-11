import XCTest
@testable import YourPods

final class AutoSleepWindowTests: XCTestCase {
    func test_windowIncludesOpeningAndExcludesClosing() throws {
        let cases: [(start: Int, end: Int, now: String, isOpen: Bool, next: String)] = [
            (1320, 420, "2026-11-25T21:59:59-06:00", false, "2026-11-25T22:00:00-06:00"),
            (1320, 420, "2026-11-25T22:00:00-06:00", true, "2026-11-26T22:00:00-06:00"),
            (1320, 420, "2026-11-26T00:00:00-06:00", true, "2026-11-26T22:00:00-06:00"),
            (1320, 420, "2026-11-26T06:59:59-06:00", true, "2026-11-26T22:00:00-06:00"),
            (1320, 420, "2026-11-26T07:00:00-06:00", false, "2026-11-26T22:00:00-06:00"),
            (540, 660, "2026-11-26T08:59:59-06:00", false, "2026-11-26T09:00:00-06:00"),
            (540, 660, "2026-11-26T09:00:00-06:00", true, "2026-11-27T09:00:00-06:00"),
            (540, 660, "2026-11-26T11:00:00-06:00", false, "2026-11-27T09:00:00-06:00"),
            (0, 1439, "2026-11-26T00:00:00-06:00", true, "2026-11-27T00:00:00-06:00"),
        ]
        try check(cases)
    }

    /// The coordinator's one wake-up while its End of episode is armed: the end of the window it was armed in.
    func test_closingIsTheEndOfTheWindowThatHoldsTheDate_andNilOutsideIt() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Chicago"))
        let formatter = ISO8601DateFormatter()
        let cases: [(start: Int, end: Int, now: String, closing: String?)] = [
            (1320, 420, "2026-11-25T22:00:00-06:00", "2026-11-26T07:00:00-06:00"),
            (1320, 420, "2026-11-25T23:30:00-06:00", "2026-11-26T07:00:00-06:00"),
            (1320, 420, "2026-11-26T01:00:00-06:00", "2026-11-26T07:00:00-06:00"),
            (1320, 420, "2026-11-26T07:00:00-06:00", nil),
            (1320, 420, "2026-11-26T12:00:00-06:00", nil),
            (540, 660, "2026-11-26T09:30:00-06:00", "2026-11-26T11:00:00-06:00"),
            (540, 660, "2026-11-26T11:00:00-06:00", nil),
            // Daylight saving: the 01:15–01:45 window closes on the last 01:45.
            (75, 105, "2026-11-01T01:00:00-06:00", "2026-11-01T01:45:00-06:00"),
        ]
        for row in cases {
            let window = try XCTUnwrap(AutoSleepWindow(startMinute: row.start, endMinute: row.end))
            let now = try XCTUnwrap(formatter.date(from: row.now))
            XCTAssertEqual(window.closing(containing: now, calendar: calendar), row.closing.flatMap(formatter.date(from:)),
                           "\(row.start) to \(row.end) at \(row.now)")
        }
    }

    func test_rejectsEmptyAndOutOfRangeWindows() {
        for (start, end) in [(420, 420), (-1, 420), (1440, 420), (1320, -1), (1320, 1440)] {
            XCTAssertNil(AutoSleepWindow(startMinute: start, endMinute: end), "\(start) to \(end)")
        }
    }

    func test_daylightSavingKeepsOneContinuousWindow() throws {
        let cases: [(start: Int, end: Int, now: String, isOpen: Bool, next: String)] = [
            (1320, 420, "2026-03-08T06:59:59-05:00", true, "2026-03-08T22:00:00-05:00"),
            (1320, 420, "2026-03-08T07:00:00-05:00", false, "2026-03-08T22:00:00-05:00"),
            // The 02:30 opening is skipped by the clock and resolves to 03:00.
            (150, 240, "2026-03-08T01:59:59-06:00", false, "2026-03-08T03:00:00-05:00"),
            (150, 240, "2026-03-08T03:00:00-05:00", true, "2026-03-09T02:30:00-05:00"),
            (1320, 150, "2026-03-08T01:59:59-06:00", true, "2026-03-08T22:00:00-05:00"),
            (1320, 150, "2026-03-08T03:00:00-05:00", false, "2026-03-08T22:00:00-05:00"),
            // A window entirely inside the skipped hour does not open that day.
            (135, 150, "2026-03-07T12:00:00-06:00", false, "2026-03-09T02:15:00-05:00"),
            // Open on the first occurrence of 01:15 and close on the last 01:45.
            (75, 105, "2026-11-01T01:14:59-05:00", false, "2026-11-01T01:15:00-05:00"),
            (75, 105, "2026-11-01T01:00:00-06:00", true, "2026-11-02T01:15:00-06:00"),
            (75, 105, "2026-11-01T01:45:00-06:00", false, "2026-11-02T01:15:00-06:00"),
        ]
        try check(cases)
    }

    private func check(
        _ cases: [(start: Int, end: Int, now: String, isOpen: Bool, next: String)]
    ) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Chicago"))
        let formatter = ISO8601DateFormatter()

        for row in cases {
            let window = try XCTUnwrap(AutoSleepWindow(startMinute: row.start, endMinute: row.end))
            let now = try XCTUnwrap(formatter.date(from: row.now))
            let next = try XCTUnwrap(formatter.date(from: row.next))
            let context = "\(row.start) to \(row.end) at \(row.now)"
            XCTAssertEqual(window.contains(now, calendar: calendar), row.isOpen, context)
            XCTAssertEqual(window.nextOpening(after: now, calendar: calendar), next, context)
        }
    }
}

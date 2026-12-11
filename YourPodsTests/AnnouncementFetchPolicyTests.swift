import XCTest
@testable import YourPods

/// The fetch gate for What's New and News: the app asks yourpods.app on its own only for a
/// listener with a YourPods account, or one who switched on News from YourPods. Everyone else gets the bundled snapshot and no
/// request. The gate must never contradict the Get Started card's isolation note, which promises such a listener no contact.
final class AnnouncementFetchPolicyTests: XCTestCase {

    // MARK: - The gate

    func test_mayFetch() {
        let table: [(name: String, firebase: Bool, ultraOnly: Bool, host: String?, optIn: Bool, expected: Bool)] = [
            ("no account, opt-in off", false, false, nil, false, false),
            ("no account, opt-in on", false, false, nil, true, true),
            ("own server elsewhere, opt-in off", false, false, "nc.example.org", false, false),
            ("own server elsewhere, opt-in on", false, false, "nc.example.org", true, true),
            ("a lookalike host is not ours", false, false, "yourpods.app.evil.com", false, false),
            ("Firebase user signed in", true, false, nil, false, true),
            ("Ultra-only account stored", false, true, nil, false, true),
            ("sync host is ours", false, false, "sync.yourpods.app", false, true),
            ("sync host is ours, stored as a URL", false, false, "https://sync.yourpods.app/api/2", false, true),
            ("account and opt-in both", true, true, "sync.yourpods.app", true, true),
        ]
        for row in table {
            XCTAssertEqual(AnnouncementFetchPolicy.mayFetch(firebaseSignedIn: row.firebase, ultraOnlyModeStored: row.ultraOnly,
                                                            activeServerHost: row.host, newsFromYourPodsOptIn: row.optIn),
                           row.expected, row.name)
        }
    }

    // MARK: - Agreement with the isolation note

    /// Over the full cross product of the note's inputs plus the opt-in: wherever the note shows and the opt-in is off, the gate
    /// says no fetch; and the opt-in on hides the note on every row (the app then does contact us). Both functions get the same
    /// values, as the card and the fetcher read them from the same settings.
    func test_wheneverTheIsolationNoteShows_andOptInIsOff_mayFetchIsFalse() {
        var noteShownOptInOff = 0
        var violations: [String] = []
        for row in IsolationNoteRow.all {
            let shows = row.noteShows
            let mayFetch = AnnouncementFetchPolicy.mayFetch(firebaseSignedIn: row.firebase, ultraOnlyModeStored: row.ultraOnly,
                                                            activeServerHost: row.host, newsFromYourPodsOptIn: row.optIn)
            if shows && !row.optIn {
                noteShownOptInOff += 1
                if mayFetch { violations.append("note shows but mayFetch: " + row.description) }
            }
            if shows && row.optIn { violations.append("opt-in on, note still shows: " + row.description) }
        }
        XCTAssertEqual(IsolationNoteRow.all.count, IsolationNoteRow.expectedCount)
        XCTAssertGreaterThan(noteShownOptInOff, 0, "no row shows the note, so the invariant proves nothing")
        XCTAssertTrue(violations.isEmpty, "\(violations.count) violations, first: \(violations.prefix(3).joined(separator: " | "))")
    }
}

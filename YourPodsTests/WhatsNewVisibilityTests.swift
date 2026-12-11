import XCTest
@testable import YourPods

/// When the What's New highlights show: an updater sees them once per marketing version until
/// "Got it", a fresh install never sees the version it installed, and the switch in Settings › Home turns them off for good.
final class WhatsNewVisibilityTests: XCTestCase {

    // MARK: - Showing the highlights

    func test_showsHighlights() {
        let table: [(name: String, current: String, marker: String?, switchOn: Bool, onboarded: Bool, expected: Bool)] = [
            ("switch off, updater", "26.11.0", "26.9.0", false, true, false),
            ("switch off, existing install with no marker", "26.11.0", nil, false, true, false),
            ("no marker, onboarding complete: an existing install", "26.11.0", nil, true, true, true),
            ("no marker, onboarding not complete: a fresh install", "26.11.0", nil, true, false, false),
            ("marker is this version", "26.11.0", "26.11.0", true, true, false),
            ("marker older", "26.11.0", "26.10.0", true, true, true),
            // Numeric per component, never as strings: "26.9.0" sorts after "26.11.0" as text.
            ("marker older by number, newer as text", "26.11.0", "26.9.0", true, true, true),
            ("current older by number, newer as text", "26.9.0", "26.11.0", true, true, false),
            ("marker older in the patch", "26.11.1", "26.11.0", true, true, true),
            ("marker older in the year", "27.1.0", "26.12.4", true, true, true),
            // EDGE: a missing component counts as zero.
            ("EDGE: 26.11 is 26.11.0", "26.11.0", "26.11", true, true, false),
            ("EDGE: 26.11.0 is 26.11", "26.11", "26.11.0", true, true, false),
            ("EDGE: 26.11 is older than 26.11.1", "26.11.1", "26.11", true, true, true),
            // EDGE: a marker newer than this build (a downgrade, or TestFlight then App Store) hides them.
            ("EDGE: marker newer than current", "26.11.0", "26.12.0", true, true, false),
            // EDGE: a marker that can't be read is no marker: an onboarded install sees them (and "Got it" writes a good marker), a
            // fresh one does not. Hiding them would hide them forever, since only "Got it" on a shown card rewrites the marker.
            ("EDGE: unparseable marker, onboarded", "26.11.0", "garbage", true, true, true),
            ("EDGE: empty marker, onboarded", "26.11.0", "", true, true, true),
            ("EDGE: whitespace-only marker, onboarded", "26.11.0", "   ", true, true, true),
            ("EDGE: unparseable marker, onboarding not complete", "26.11.0", "garbage", true, false, false),
            ("EDGE: empty marker, onboarding not complete", "26.11.0", "", true, false, false),
            ("EDGE: unparseable marker, switch off", "26.11.0", "garbage", false, true, false),
            // EDGE: a current version that can't be read never shows them (and never crashes).
            ("EDGE: unparseable current, marker older", "garbage", "26.10.0", true, true, false),
            ("EDGE: unparseable current, no marker, onboarded", "garbage", nil, true, true, false),
            ("EDGE: empty current, no marker, onboarded", "", nil, true, true, false),
            ("EDGE: marker with spaces around this version", "26.11.0", " 26.11.0 ", true, true, false),
            // EDGE: the marker counts even before onboarding is recorded (it is set when onboarding completes).
            ("EDGE: marker is this version, onboarding not recorded", "26.11.0", "26.11.0", true, false, false),
            ("EDGE: marker older, onboarding not recorded", "26.11.0", "26.10.0", true, false, true),
        ]
        for row in table {
            XCTAssertEqual(WhatsNewVisibility.showsHighlights(currentVersion: row.current, lastSeenVersion: row.marker,
                                                              showOnHome: row.switchOn, hasCompletedOnboarding: row.onboarded),
                           row.expected, row.name)
        }
    }

    func test_compareVersions() {
        let table: [(a: String, b: String, expected: ComparisonResult?)] = [
            ("26.9.0", "26.11.0", .orderedAscending),
            ("26.11.0", "26.9.0", .orderedDescending),
            ("26.11.0", "26.11.0", .orderedSame),
            ("26.11", "26.11.0", .orderedSame),
            ("26.11.0.0", "26.11", .orderedSame),
            ("26.10.9", "26.11", .orderedAscending),
            ("abc", "26.11.0", nil),
            ("26.x.0", "26.11.0", nil),
            ("", "26.11.0", nil),
            ("26..0", "26.11.0", nil),
            ("26.11.0", "-1", nil),
        ]
        for row in table {
            XCTAssertEqual(WhatsNewVisibility.compare(row.a, row.b), row.expected, "\(row.a) vs \(row.b)")
        }
    }

    // MARK: - Writing the marker

    func test_gotIt_marksThisVersion() {
        XCTAssertEqual(WhatsNewVisibility.markerAfterGotIt(currentVersion: "26.11.0"), "26.11.0")
        XCTAssertFalse(WhatsNewVisibility.showsHighlights(currentVersion: "26.11.0",
                                                          lastSeenVersion: WhatsNewVisibility.markerAfterGotIt(currentVersion: "26.11.0"),
                                                          showOnHome: true, hasCompletedOnboarding: true))
    }

    func test_markerWhenOnboardingCompletes() {
        let table: [(name: String, current: String, marker: String?, expected: String?)] = [
            ("a fresh install marks the version it installed", "26.11.0", nil, "26.11.0"),
            ("a marker already there is left alone", "26.11.0", "26.10.0", nil),
            // EDGE: a version compare cannot read is never stamped (a bundle with no CFBundleShortVersionString reads as "").
            ("EDGE: empty current, no marker: stamp nothing", "", nil, nil),
            ("EDGE: unparseable current, no marker: stamp nothing", "garbage", nil, nil),
            ("EDGE: whitespace-only current, no marker: stamp nothing", "   ", nil, nil),
            ("EDGE: unparseable current, unreadable marker: stamp nothing", "", "garbage", nil),
            // EDGE: an unreadable marker is no marker (as in showsHighlights), so a fresh install still marks its own version.
            ("EDGE: unparseable marker is replaced", "26.11.0", "garbage", "26.11.0"),
            ("EDGE: empty marker is replaced", "26.11.0", "", "26.11.0"),
        ]
        for row in table {
            XCTAssertEqual(WhatsNewVisibility.markerWhenOnboardingCompletes(currentVersion: row.current, lastSeenVersion: row.marker),
                           row.expected, row.name)
        }
    }
}

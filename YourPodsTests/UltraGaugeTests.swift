import XCTest
@testable import YourPods

/// The allowance as a share of the period, ported from the web player's gauge.
/// Pure: no defaults, no store.
final class UltraGaugeTests: XCTestCase {

    // MARK: - The model

    func test_share_isTheBalanceOverTheAllowance_heldToZeroAndOne_andNilWithoutAUsableAllowance() throws {
        let rows: [(balance: Double, allowance: Double?, expected: Double?, why: String)] = [
            (1934, 2000, 0.967, "the credits fixture"),
            (2500, 2000, 1, "past the allowance is full, never past it"),
            (-5, 2000, 0, "a negative balance is empty"),
            (0, 2000, 0, "zero"),
            (100, nil, nil, "EDGE: no allowance: nothing is drawn"),
            (100, 0, nil, "EDGE: a zero allowance: nothing is drawn"),
            (100, -50, nil, "EDGE: a negative allowance: nothing is drawn"),
            (100, .nan, nil, "EDGE: an allowance that is not a number is not above zero"),
            (.nan, 2000, 0, "EDGE: a share that is not finite reads 0, as the web's"),
            (.infinity, 2000, 0, "EDGE: an infinite share reads 0, as the web's"),
            (100, .infinity, 0, "EDGE: an infinite allowance is a share of 0"),
        ]
        for row in rows {
            let share = UltraGauge.share(balance: row.balance, allowance: row.allowance)
            if let expected = row.expected {
                XCTAssertEqual(try XCTUnwrap(share, row.why), expected, accuracy: 0.0001, row.why)
            } else {
                XCTAssertNil(share, row.why)
            }
        }
        XCTAssertNil(UltraGauge.share(nil), "no credits read yet")
    }

    func test_percent_isTheRoundedWholeShare_andLevel_isAmberAtAQuarter_andRedAtATenth_fromTheUnroundedShare() {
        let rows: [(share: Double, percent: Int, level: UltraGaugeLevel, why: String)] = [
            (1, 100, .ok, "full"),
            (0.996, 100, .ok, "rounds up to 100"),
            (0.967, 97, .ok, "the fixture"),
            (0.26, 26, .ok, "above a quarter"),
            (0.25, 25, .low, "a quarter is amber"),
            (0.11, 11, .low, "still amber"),
            (0.104, 10, .low, "EDGE: shows 10% but is amber, as the web's (level from the share, not the rounded percent)"),
            (0.1, 10, .critical, "a tenth is red"),
            (0.004, 0, .critical, "rounds down to 0"),
            (0, 0, .critical, "empty"),
        ]
        for row in rows {
            XCTAssertEqual(UltraGauge.percent(row.share), row.percent, row.why)
            XCTAssertEqual(UltraGauge.level(row.share), row.level, row.why)
        }
        // The clamp. `percent` holds a share outside 0...1, or one that is not finite, to the range before `Int(_:)`, which traps on NaN.
        // Percent only: `level` is never handed such a share (`share(balance:allowance:)` clamps first), and `level(.nan)` is `.ok` only
        // because both comparisons are false, which is not a behaviour to pin.
        let outOfRange: [(share: Double, percent: Int, why: String)] = [
            (.nan, 0, "EDGE: not a number reads as empty, and does not trap"),
            (.infinity, 0, "EDGE: not finite reads as empty (`UltraGauge.percent` holds a finite share to the range and anything else to 0), not as full"),
            (1.5, 100, "EDGE: above full is held to 100"),
            (-0.5, 0, "EDGE: below empty is held to 0"),
        ]
        for row in outOfRange {
            XCTAssertEqual(UltraGauge.percent(row.share), row.percent, row.why)
        }
    }

    func test_ringShare_needsUltra_theSwitch_andAnAllowance() throws {
        let fixture = try JSONDecoder().decode(UltraCredits.self, from: UltraFixtures.data("ultra-credits-response"))
        let noAllowance = UltraCredits(balance: 100, allowance: nil, periodStart: nil, refillAt: nil, creditsPerMinute: 1.1,
                                       cacheHitFraction: nil, minCharge: 0, defaultEstimateMin: 60, supportedLanguages: nil)
        XCTAssertEqual(try XCTUnwrap(UltraGauge.ringShare(isUltra: true, gaugeOn: true, credits: fixture)), 0.967, accuracy: 0.0001)
        XCTAssertNil(UltraGauge.ringShare(isUltra: false, gaugeOn: true, credits: fixture), "an account without Ultra")
        XCTAssertNil(UltraGauge.ringShare(isUltra: true, gaugeOn: false, credits: fixture), "the switch is off")
        XCTAssertNil(UltraGauge.ringShare(isUltra: true, gaugeOn: true, credits: noAllowance), "EDGE: no allowance")
        XCTAssertNil(UltraGauge.ringShare(isUltra: true, gaugeOn: true, credits: nil), "credits not read yet")
    }

    /// iPhone (compact tabs) draws the ring in the mini player; iPad in regular width and the Mac (the sidebar) draw it in the
    /// sidebar's bottom bar, never both.
    func test_placement_followsThePresentation() {
        XCTAssertEqual(UltraGaugePlacement.current(for: .compactTabs), .miniPlayer)
        XCTAssertEqual(UltraGaugePlacement.current(for: .sidebar), .sidebar)
    }

    /// The first press shows the popover; a press while it shows opens the Ultra page (the web's `open ? navigate : setOpen(true)`).
    func test_press_showsThePopoverFirst_thenOpensUltra() {
        XCTAssertEqual(UltraGaugePress.next(popoverShown: false), .showPopover)
        XCTAssertEqual(UltraGaugePress.next(popoverShown: true), .openUltra)
    }

    // MARK: - The words (English; the catalog test in UltraCopyGuardTests holds the five translations)

    func test_theGaugeWords_areTheWebsEnglish() {
        let en = Locale(identifier: "en_US")
        XCTAssertEqual(UltraGaugeCopy.percentLeft(62, locale: en), "62% left")
        XCTAssertEqual(UltraGaugeCopy.percentLeft(0, locale: en), "0% left")
        XCTAssertEqual(UltraGaugeCopy.month(62), "Monthly · 62% left")
        XCTAssertEqual(UltraGaugeCopy.accessibilityLabel(62), "Ultra allowance: 62% of this month's left")
        XCTAssertEqual(UltraGaugeCopy.openHint, "Opens Ultra.")
        XCTAssertEqual(UltraGaugeCopy.settingsTitle, "Show allowance gauge")
        XCTAssertEqual(UltraGaugeCopy.renewalValue(nil), "", "no renewal date: nothing is said")
        let renews = Date(timeIntervalSince1970: 1_793_523_600)   // 2026-11-01T09:00:00Z
        XCTAssertEqual(UltraGaugeCopy.renewalValue(renews), UltraPageCopy.refill(renews))
        XCTAssertEqual(UltraPageCopy.note,
                       "A longer episode uses more, and one that has already been processed uses less. Unused allowance doesn't carry over.")
        XCTAssertNil(UltraPageCopy.note.range(of: #"\d"#, options: .regularExpression), "the note gives no figure")
    }
}

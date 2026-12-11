import Foundation
import XCTest

@testable import YourPodsMenuBarKit

/// The skip buttons' glyph and their VoiceOver label, derived from one interval so the
/// two can never disagree — a `goforward.30` glyph beside a label saying 15 seconds is
/// worse than no number at all.
@MainActor final class SkipIntervalTests: XCTestCase {

    func test_theNumberedGlyphIsUsedWhereSFSymbolsHasOne() {
        // The same eight the iOS app offers, because they are the ones SF Symbols
        // draws a numeral into.
        XCTAssertTrue(SkipInterval.symbolName(30, .forward) == "goforward.30")
        XCTAssertTrue(SkipInterval.symbolName(15, .backward) == "gobackward.15")
        for seconds in [5, 10, 15, 30, 45, 60, 75, 90] {
            XCTAssertTrue(SkipInterval.symbolName(seconds, .forward) == "goforward.\(seconds)")
            XCTAssertTrue(SkipInterval.symbolName(seconds, .backward) == "gobackward.\(seconds)")
        }
    }

    func test_anIntervalWithNoNumeralFallsBackToThePlainArrow() {
        // A phone set to 20 seconds must not render `goforward.20`, which is not a
        // symbol: SwiftUI draws a missing symbol as an empty frame, so the button
        // would simply vanish.
        XCTAssertTrue(SkipInterval.symbolName(20, .forward) == "goforward")
        XCTAssertTrue(SkipInterval.symbolName(7, .backward) == "gobackward")
        XCTAssertTrue(SkipInterval.symbolName(0, .forward) == "goforward")
        XCTAssertTrue(SkipInterval.symbolName(-15, .backward) == "gobackward")
    }

    func test_theLabelSaysTheDirectionAndTheNumber() {
        // VoiceOver reads this instead of the glyph, so the interval has to be in the
        // words — "Skip forward" alone does not say how far.
        XCTAssertTrue(SkipInterval.label(30, .forward) == "Skip forward 30 seconds")
        XCTAssertTrue(SkipInterval.label(15, .backward) == "Skip back 15 seconds")
        XCTAssertTrue(SkipInterval.label(20, .forward) == "Skip forward 20 seconds")
    }

    func test_oneSecondIsNotOneSeconds() {
        XCTAssertTrue(SkipInterval.label(1, .forward) == "Skip forward 1 second")
        XCTAssertTrue(SkipInterval.label(1, .backward) == "Skip back 1 second")
    }

    func test_theSignedOffsetCarriesTheDirection() {
        // What the button hands the player. Backward is negative *here*, once, rather
        // than at each of the call sites that could forget the minus.
        XCTAssertTrue(SkipInterval.offset(30, .forward) == 30)
        XCTAssertTrue(SkipInterval.offset(15, .backward) == -15)
    }
}

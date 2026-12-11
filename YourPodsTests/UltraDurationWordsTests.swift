import XCTest
@testable import YourPods

/// The episode map's duration words, row for row from the web's `durationWords.test.ts`
/// Pure: functions of their arguments. `YourPodsMacTests` compiles this file too
/// (it runs inside the real Mac app), so it names no writer.
/// The web's 0.2 s and 59.6 s rows are replaced by whole-second rows (0 s; 59 s and 60 s), because this API
/// takes whole seconds.
final class UltraDurationWordsTests: XCTestCase {

    private let en = Locale(identifier: "en_US")

    /// Foundation puts a no-break space (U+00A0) or a narrow no-break space (U+202F) between a number and
    /// its unit on some OS builds. The words are compared with a plain space.
    private func plain(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "\u{202F}", with: " ")
    }

    // MARK: - The English pieces pin

    /// The English pieces `Measurement.formatted` writes on this OS. Every later map string's
    /// web parity rests on these six rows.
    func test_string_pinsTheEnglishPieces_onThisOS() {
        let rows: [(seconds: Int, width: UltraDurationWords.Width, expected: String)] = [
            (10888, .short, "3 hr 1 min"),
            (37, .short, "37 sec"),
            (60, .short, "1 min"),
            (10888, .long, "3 hours 1 minute"),
            (37, .long, "37 seconds"),
            (7200, .long, "2 hours"),
        ]
        for row in rows {
            XCTAssertEqual(plain(UltraDurationWords.string(wholeSeconds: row.seconds, width: row.width, locale: en)),
                           row.expected, "\(row.seconds) s, \(row.width)")
        }
    }

    // MARK: - Parts

    func test_parts_matchTheWebsRows() {
        let rows: [(seconds: Int, expected: UltraDurationWords.Parts)] = [
            (10888, .hoursMinutes(3, 1)),
            (3720, .hoursMinutes(1, 2)),
            (7200, .hours(2)),
            (7210, .hours(2)),
            (1920, .minutes(32)),
            (725, .minutes(12)),
            (3590, .hours(1)),
            (37, .seconds(37)),
            (0, .seconds(1)),
            (59, .seconds(59)),
            (60, .minutes(1)),
            (89, .minutes(1)),
            (90, .minutes(2)),
        ]
        for row in rows {
            XCTAssertEqual(UltraDurationWords.parts(wholeSeconds: row.seconds), row.expected, "\(row.seconds) s")
        }
    }

    // MARK: - Strings

    func test_string_short_matchesTheWebsEnglish() {
        let rows: [(seconds: Int, expected: String)] = [
            (10888, "3 hr 1 min"), (3720, "1 hr 2 min"), (7200, "2 hr"), (7210, "2 hr"),
            (1920, "32 min"), (725, "12 min"), (3590, "1 hr"), (37, "37 sec"),
            (0, "1 sec"), (59, "59 sec"), (60, "1 min"), (90, "2 min"),
        ]
        for row in rows {
            XCTAssertEqual(plain(UltraDurationWords.string(wholeSeconds: row.seconds, width: .short, locale: en)),
                           row.expected, "\(row.seconds) s")
        }
    }

    func test_string_followsTheLocale() {
        let de = plain(UltraDurationWords.string(wholeSeconds: 10888, width: .short, locale: Locale(identifier: "de_DE")))
        XCTAssertTrue(de.contains("3"), de)
        XCTAssertNotEqual(de, "3 hr 1 min")
    }

    // MARK: - Edges

    func test_EDGE_parts_atTheClampCeiling_doNotTrap() {
        XCTAssertEqual(UltraDurationWords.parts(wholeSeconds: UltraResultsLayout.maxSec), .hours(1_000_000))
        XCTAssertFalse(UltraDurationWords.string(wholeSeconds: UltraResultsLayout.maxSec, width: .short, locale: en).isEmpty)
    }
}

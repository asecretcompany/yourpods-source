import XCTest
@testable import YourPods

/// The episode map's words in English, composed from the web test's data: length 10888 s; topics
/// 950-1172 + 2334-2466 and 3000-3600; moments 2864-2901 and 5000-5060; three visible chapters with two ticks.
/// Lengths and counts are asserted through the public functions at count 1 and count 2, so a hand-rolled plural
/// cannot hide behind the catalog. U+00A0 and U+202F are read as a space.
final class UltraEpisodeMapCopyTests: XCTestCase {

    private typealias Copy = UltraEpisodeMapCopy
    private let en = Locale(identifier: "en_US")
    private let length = 10888.0

    private func span(_ start: Double, _ end: Double) -> UltraMapSpan { UltraMapSpan(startSec: start, endSec: end) }

    private var twoTopics: [[UltraMapSpan]] { [[span(950, 1172), span(2334, 2466)], [span(3000, 3600)]] }
    private var oneTopic: [[UltraMapSpan]] { [[span(3000, 3600)]] }
    private var twoMoments: [UltraMapSpan] { [span(2864, 2901), span(5000, 5060)] }
    private var oneMoment: [UltraMapSpan] { [span(2864, 2901)] }

    private func summary(rows: UltraMapRows = .all, topics: [[UltraMapSpan]], moments: [UltraMapSpan],
                         length: Double? = 10888) throws -> UltraMapSummary {
        try XCTUnwrap(UltraEpisodeMap.summary(rows: rows, topics: topics, moments: moments, length: length))
    }

    private func plain(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "\u{202F}", with: " ")
    }

    private func label(_ s: UltraMapSummary, rows: UltraMapRows = .all, chapters: Int = 3, ticks: Int = 2) -> String {
        plain(Copy.label(s, rows: rows, chapterCount: chapters, tickCount: ticks, locale: en))
    }

    private func sentence(_ s: UltraMapSummary) -> String { plain(Copy.sentence(s, locale: en)) }
    private func total(_ s: UltraMapSummary, _ rows: UltraMapRows) -> String { plain(Copy.total(s, rows: rows, locale: en)) }

    // MARK: - The full map

    func test_label_full() throws {
        let s = try summary(topics: twoTopics, moments: twoMoments)
        XCTAssertEqual(label(s), "Map of this 3 hours 1 minute episode: 3 chapters; 2 topics, 16 minutes in all; 2 moments, 2 minutes in all.")
    }

    func test_label_noTicks_noChaptersPart() throws {
        let s = try summary(topics: twoTopics, moments: twoMoments)
        XCTAssertEqual(label(s, chapters: 3, ticks: 0), "Map of this 3 hours 1 minute episode: 2 topics, 16 minutes in all; 2 moments, 2 minutes in all.")
    }

    func test_sentence_full() throws {
        let s = try summary(topics: twoTopics, moments: twoMoments)
        XCTAssertEqual(sentence(s), "The topics give you 16 min of this 3 hr 1 min episode, in 2 subjects heard start to finish. The moments are 2 highlights, 2 min in all.")
    }

    func test_sentence_oneTopic() throws {
        let s = try summary(topics: oneTopic, moments: [])
        XCTAssertEqual(sentence(s), "The topic gives you 10 min of this 3 hr 1 min episode, one subject heard start to finish.")
    }

    func test_sentence_oneMomentOnly() throws {
        let s = try summary(topics: [], moments: oneMoment)
        XCTAssertEqual(sentence(s), "The moment is one highlight, 37 sec long.")
    }

    func test_clippedMoment() throws {
        let s = try summary(topics: [], moments: [span(10000, 12000)])
        XCTAssertEqual(label(s, ticks: 0), "Map of this 3 hours 1 minute episode: 1 moment, 15 minutes.")
        XCTAssertTrue(sentence(s).hasSuffix(", 15 min long."), sentence(s))
    }

    // MARK: - The compact maps

    func test_compactTotals() throws {
        let s = try summary(topics: twoTopics, moments: twoMoments)
        XCTAssertEqual(total(s, .topics), "2 topics · 16 min of 3 hr 1 min")
        XCTAssertEqual(total(s, .moments), "2 moments · 2 min of 3 hr 1 min")
        XCTAssertEqual(total(s, .all), "", "the full map has no total line")
    }

    func test_compactLabels_haveNoChaptersPart() throws {
        let topics = try summary(rows: .topics, topics: twoTopics, moments: twoMoments)
        let moments = try summary(rows: .moments, topics: twoTopics, moments: twoMoments)
        XCTAssertEqual(label(topics, rows: .topics), "Map of this 3 hours 1 minute episode: 2 topics, 16 minutes in all.")
        XCTAssertEqual(label(moments, rows: .moments), "Map of this 3 hours 1 minute episode: 2 moments, 2 minutes in all.")
    }

    // MARK: - Plurals at one and two

    func test_everyPluralKey_atCountOneAndTwo() throws {
        let one = try summary(topics: oneTopic, moments: oneMoment)
        let two = try summary(topics: twoTopics, moments: twoMoments)
        let rows: [(key: String, got: String, expected: String)] = [
            ("ultra.map.aria + ariaChapters/Topics/Moments, 1", label(one, chapters: 1, ticks: 1),
             "Map of this 3 hours 1 minute episode: 1 chapter; 1 topic, 10 minutes; 1 moment, 37 seconds."),
            ("ultra.map.aria + ariaChapters/Topics/Moments, 2", label(two, chapters: 2, ticks: 1),
             "Map of this 3 hours 1 minute episode: 2 chapters; 2 topics, 16 minutes in all; 2 moments, 2 minutes in all."),
            ("ultra.map.compactTopics, 1", total(one, .topics), "1 topic · 10 min of 3 hr 1 min"),
            ("ultra.map.compactTopics, 2", total(two, .topics), "2 topics · 16 min of 3 hr 1 min"),
            ("ultra.map.compactMoments, 1", total(one, .moments), "1 moment · 37 sec of 3 hr 1 min"),
            ("ultra.map.compactMoments, 2", total(two, .moments), "2 moments · 2 min of 3 hr 1 min"),
            ("ultra.map.topicsSentence + momentsSentence, 1", sentence(one),
             "The topic gives you 10 min of this 3 hr 1 min episode, one subject heard start to finish. The moment is one highlight, 37 sec long."),
            ("ultra.map.topicsSentence + momentsSentence, 2", sentence(two),
             "The topics give you 16 min of this 3 hr 1 min episode, in 2 subjects heard start to finish. The moments are 2 highlights, 2 min in all."),
        ]
        for row in rows { XCTAssertEqual(row.got, row.expected, row.key) }
    }

    func test_rowCount() {
        XCTAssertEqual(plain(Copy.rowCount(2, seconds: 954, locale: en)), "2 · 16 min")
        XCTAssertEqual(plain(Copy.length(10888, locale: en)), "3 hr 1 min")
    }

    // MARK: - The strip (plan 5, task 9)

    func test_stripLabel() {
        XCTAssertEqual(Copy.stripLabel, "In the episode")
    }

    func test_stripOf() {
        XCTAssertEqual(plain(Copy.stripOf(runSec: 354, lengthSec: length, locale: en)), "6 min of 3 hr 1 min")
    }

    /// The count varies the topic's form: two parts name the count, one part says "across the episode" without it.
    func test_stripAccessibilityLabel_atOneAndTwoParts_andForAMoment() {
        func aria(_ kind: UltraRun.Kind, parts: Int, run: Double) -> String {
            plain(Copy.stripAccessibilityLabel(kind: kind, partCount: parts, runSec: run, lengthSec: length, locale: en))
        }
        XCTAssertEqual(aria(.topic, parts: 2, run: 354), "This topic's 2 parts across the episode: 6 minutes of 3 hours 1 minute")
        XCTAssertEqual(aria(.topic, parts: 1, run: 600), "This topic across the episode: 10 minutes of 3 hours 1 minute")
        XCTAssertEqual(aria(.moment, parts: 1, run: 37), "This moment across the episode: 37 seconds of 3 hours 1 minute")
    }

    /// Hostile seconds reach the strip's words through the same clamp as the map's.
    func test_EDGE_stripWords_atTheClampCeiling_doNotTrap() {
        XCTAssertFalse(Copy.stripOf(runSec: .infinity, lengthSec: 1e300, locale: en).isEmpty)
        XCTAssertFalse(Copy.stripAccessibilityLabel(kind: .topic, partCount: 3, runSec: .nan, lengthSec: 1e300, locale: en).isEmpty)
    }

    // MARK: - Edges

    /// `words` relies on `UltraResultsLayout.wholeSeconds` clamping before `UltraDurationWords.parts` adds 30: this
    /// row is the pin. A length of 1e300 and an infinite sum must come back as text and never trap.
    func test_EDGE_label_atTheClampCeiling_doesNotTrap() {
        let s = UltraMapSummary(showTopics: true, showMoments: true, topicCount: 1, momentCount: 1,
                                topicSeconds: .infinity, momentSeconds: .nan, length: 1e300)
        XCTAssertFalse(Copy.label(s, rows: .all, chapterCount: 1, tickCount: 1, locale: en).isEmpty)
        XCTAssertFalse(Copy.sentence(s, locale: en).isEmpty)
        XCTAssertFalse(Copy.total(s, rows: .topics, locale: en).isEmpty)
    }

    // MARK: - The row labels

    func test_rowLabels_areNotEmpty() {
        for text in [Copy.heading, Copy.chaptersRow, Copy.topicsRow, Copy.momentsRow] { XCTAssertFalse(text.isEmpty) }
    }
}

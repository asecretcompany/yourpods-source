import SwiftUI
import UIKit
import XCTest
@testable import YourPods

/// The decisions and the drawing behind the Ultra episode screen's redesign. Each part of the
/// redesign has its section here: functions of their arguments, plus the
/// few views whose size is the behaviour. iOS only: it hosts views, so it is not compiled into `YourPodsMacTests`.
final class UltraEpisodeRedesignLayoutTests: XCTestCase {

    // MARK: - The roster chips

    private func person(_ name: String, _ role: UltraPerson.Role = .other) -> UltraPerson {
        UltraPerson(name: name, role: role)
    }

    private var threePeople: [UltraPerson] {
        [person("Dana Reyes", .host), person("Prof. Ankit Rao", .guest), person("Narrator")]
    }

    func test_showsRoster_onlyOnAll_withPeople_table() {
        let rows: [(tab: UltraResultsTab, roster: [UltraPerson]?, expected: Bool, why: String)] = [
            (.all, threePeople, true, "All, with people: the chips are drawn"),
            (.summary, threePeople, false, "Summary has no roster"),
            (.topics, threePeople, false, "Topics has no roster"),
            (.moments, threePeople, false, "Moments has no roster"),
            (.notes, threePeople, false, "Show notes has no roster"),
            (.all, nil, false, "EDGE: an episode with no roster field draws nothing"),
            (.all, [], false, "EDGE: an empty roster draws nothing"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.showsRoster(tab: row.tab, roster: row.roster), row.expected, row.why)
        }
    }

    func test_roleLabel_namesOnlyHostAndGuest() {
        XCTAssertNil(UltraResultsCopy.roleLabel(.other), "any other role gets a chip with no role label")
        let host = UltraResultsCopy.roleLabel(.host)
        let guest = UltraResultsCopy.roleLabel(.guest)
        XCTAssertNotNil(host, "a host is labelled")
        XCTAssertNotNil(guest, "a guest is labelled")
        XCTAssertNotEqual(host, guest, "the two labels are different words")
    }

    /// Long names wrap inside their chip and the chips wrap onto lines of their own, even at AX5. This measures heights only: the
    /// layout answers `sizeThatFits` with the width it was proposed, so no hosted measurement can show a chip overflowing. The rule
    /// that no line is wider than the line is pinned on the measured widths, in `test_rosterLines_table`.
    @MainActor
    func test_theRosterChips_wrapInsideANarrowWidth_atAX5() {
        let people = [person("Professor Maximilian Alexander von Hohenzollern-Sigmaringen", .host),
                      person("Dr. Wilhelmina Konstantinopoulos-Featherstonehaugh", .guest),
                      person("Bartholomew Montgomery-Throckmorton the Third")]
        func size(_ typeSize: DynamicTypeSize, width: CGFloat) -> CGSize {
            let host = UIHostingController(rootView: UltraRosterChips(people: people).environment(\.dynamicTypeSize, typeSize))
            return host.sizeThatFits(in: CGSize(width: width, height: 10_000))
        }
        let wide = size(.large, width: 1000)
        XCTAssertGreaterThan(wide.height, 0, "the chips draw")
        XCTAssertGreaterThan(size(.large, width: 120).height, wide.height, "narrow: the chips wrap onto more lines")
        let ax5 = size(.accessibility5, width: 320)
        XCTAssertGreaterThan(ax5.height, 0, "the chips draw at AX5")
    }

    /// The line breaking behind the roster, as a function of the chips' measured widths. It is checked twice: against the exact lines
    /// each row should give, and against the rules every row must keep, so a wrong row cannot hide a wrong rule.
    func test_rosterLines_table() {
        typealias Row = (widths: [CGFloat], lineWidth: CGFloat, spacing: CGFloat, expected: [[Int]], why: String)
        let rows: [Row] = [
            ([], 300, 8, [], "(d) EDGE: no chips, no lines"),
            ([50, 60, 70], 300, 8, [[0, 1, 2]], "chips that fit share one line (50 + 8 + 60 + 8 + 70 = 196)"),
            ([100, 100, 100], 220, 10, [[0, 1], [2]], "two chips fit (100 + 10 + 100 = 210), a third would need 320: it starts a new line"),
            ([100, 100], 210, 10, [[0, 1]], "EDGE: content exactly the line's width still fits"),
            ([100, 100], 209, 10, [[0], [1]], "EDGE: a point less and the second chip wraps"),
            ([50, 400, 50], 300, 8, [[0], [1], [2]], "(b) a chip wider than the line is alone, with a line either side"),
            ([400, 50, 60], 300, 8, [[0], [1, 2]], "(b) EDGE: a wider chip first is placed alone, the rest start a new line"),
            ([120, 200, 60, 60, 150], 300, 10, [[0], [1, 2], [3, 4]], "(c) order is kept across lines of different content"),
            ([100, 100, 100], 200, 0, [[0, 1], [2]], "EDGE: no spacing between chips"),
            ([500, 600, 700], .infinity, 8, [[0, 1, 2]], "EDGE: no width proposed (an infinite line) is one line"),
            ([10, 10], 0, 8, [[0], [1]], "EDGE: a zero-width line holds one chip per line"),
            ([0, 500], 300, 0, [[0], [1]], "(b) EDGE: a zero-width chip with no gap does not let a wider-than-line chip share its line"),
        ]
        for row in rows {
            let lines = UltraRosterLayout.lines(widths: row.widths, lineWidth: row.lineWidth, spacing: row.spacing)
            XCTAssertEqual(lines, row.expected, row.why)
            XCTAssertEqual(lines.flatMap { $0 }, Array(row.widths.indices), "(c) order kept, no chip dropped or repeated: \(row.why)")
            for line in lines {
                XCTAssertFalse(line.isEmpty, "no empty line: \(row.why)")
                let used = line.map { row.widths[$0] }.reduce(0, +) + row.spacing * CGFloat(line.count - 1)
                let aloneAndTooWide = line.count == 1 && used > row.lineWidth
                if !aloneAndTooWide {
                    XCTAssertLessThanOrEqual(used, row.lineWidth, "(a) a line's widths and gaps fit the line: \(row.why)")
                }
                if line.contains(where: { row.widths[$0] > row.lineWidth }) {
                    XCTAssertEqual(line.count, 1, "(b) a chip wider than the line is alone: \(row.why)")
                }
            }
        }
    }

    /// The layout breaks lines where the function does. Fixed-size chips make the height say how many lines there are, so this fails
    /// if `UltraRosterLayout` stops using `lines(widths:lineWidth:spacing:)` or uses it with the wrong widths.
    @MainActor
    func test_theRosterLayout_stacksFixedSizeChips_asTheFunctionBreaksThem() {
        func height(of widths: [CGFloat], in lineWidth: CGFloat) -> CGFloat {
            let host = UIHostingController(rootView: UltraRosterLayout(spacing: 8) {
                ForEach(Array(widths.enumerated()), id: \.offset) { _, width in
                    Color.clear.frame(width: width, height: 20)
                }
            })
            return host.sizeThatFits(in: CGSize(width: lineWidth, height: 10_000)).height
        }
        // Chips are 20 pt tall and 8 pt apart, so n lines are 20n + 8(n - 1).
        XCTAssertEqual(height(of: [100, 100, 100], in: 1000), 20, accuracy: 0.5, "all three fit on one line")
        XCTAssertEqual(height(of: [100, 100, 100], in: 220), 48, accuracy: 0.5, "two fit, the third wraps: two lines")
        XCTAssertEqual(height(of: [100, 400, 100], in: 300), 76, accuracy: 0.5, "a chip wider than the line is alone: three lines")
    }

    // MARK: - The bottom line and the summary headings

    /// A bottom line shown takes the summary's place on All and leads the Summary tab with the summary under its own
    /// sub-heading; a translated summary hides the bottom line everywhere and keeps its own "Summary" heading.
    func test_summaryBlock_table() {
        typealias Row = (tab: UltraResultsTab, bottomLine: String?, hasSummary: Bool, translated: Bool, expected: UltraSummaryBlock, why: String)
        let rows: [Row] = [
            (.all, "B", true, false,
             UltraSummaryBlock(heading: .bottomLine, bottomLine: "B", summarySubheading: false, showsSummary: false),
             "All, with a bottom line: it takes the summary's place, no Summary heading and no summary paragraph"),
            (.summary, "B", true, false,
             UltraSummaryBlock(heading: .bottomLine, bottomLine: "B", summarySubheading: true, showsSummary: true),
             "Summary, with a bottom line and a summary: the bottom line leads, then a Summary sub-heading and the summary"),
            (.summary, "B", false, false,
             UltraSummaryBlock(heading: .bottomLine, bottomLine: "B", summarySubheading: false, showsSummary: false),
             "EDGE: Summary, a bottom line and no summary: no sub-heading over nothing"),
            (.all, nil, true, false,
             UltraSummaryBlock(heading: .summary, bottomLine: nil, summarySubheading: false, showsSummary: true),
             "All without a bottom line: today's Summary heading and paragraph"),
            (.summary, nil, true, false,
             UltraSummaryBlock(heading: .summary, bottomLine: nil, summarySubheading: false, showsSummary: true),
             "Summary without a bottom line: today's Summary heading and paragraph"),
            (.all, "B", true, true,
             UltraSummaryBlock(heading: .summary, bottomLine: nil, summarySubheading: false, showsSummary: true),
             "All with the summary shown translated: the untranslated bottom line is hidden, the translated summary keeps its place"),
            (.summary, "B", true, true,
             UltraSummaryBlock(heading: .summary, bottomLine: nil, summarySubheading: false, showsSummary: true),
             "Summary with the summary shown translated: no bottom line, no sub-heading, the Summary heading"),
            (.all, nil, false, false,
             UltraSummaryBlock(heading: .summary, bottomLine: nil, summarySubheading: false, showsSummary: false),
             "EDGE: nothing to say: the heading stands with no paragraph, as today"),
        ]
        for row in rows {
            let block = UltraResultsLayout.summaryBlock(tab: row.tab, bottomLine: row.bottomLine, hasSummary: row.hasSummary,
                                                        summaryTranslated: row.translated)
            XCTAssertEqual(block, row.expected, row.why)
        }
    }

    // MARK: - Key points with their why and the clip they came from

    private func detail(_ text: String = "A point", why: String? = nil, momentId: String? = nil, topicId: String? = nil) -> UltraKeyPointDetail {
        UltraKeyPointDetail(text: text, why: why, momentId: momentId, topicId: topicId)
    }

    private func clipMoment(_ id: String, start: Int = 10, end: Int = 70, topicId: String? = nil) -> UltraMoment {
        UltraMoment(id: id, startSec: start, endSec: end, title: "A moment", quote: nil, topicId: topicId, played: false)
    }

    private func clipTopic(_ id: String, parts: [(Int, Int)] = [(0, 60)]) -> UltraTopic {
        UltraTopic(id: id, title: "A topic", summary: nil, parts: parts.map { UltraPart(startSec: $0.0, endSec: $0.1) },
                   totalSec: nil, played: false)
    }

    /// The All tab shows the first six with "See all N"; Summary shows every one; no details (or none left) is today's plain list.
    func test_keyPointsMode_table() {
        let ten = (1...10).map { detail("Point \($0)") }
        let four = Array(ten.prefix(4))
        typealias Row = (tab: UltraResultsTab, details: [UltraKeyPointDetail]?, expected: UltraKeyPointsMode, why: String)
        let rows: [Row] = [
            (.all, ten, .detailed(ten, limit: 6), "ten details on All: all ten, six shown"),
            (.summary, ten, .detailed(ten, limit: nil), "ten details on Summary: every one"),
            (.all, four, .detailed(four, limit: 6), "four details on All: all four, under the limit"),
            (.all, nil, .plain, "no details field: today's plain list"),
            (.all, [], .plain, "EDGE: an empty list is the plain list"),
            (.summary, nil, .plain, "no details on Summary: the plain list"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.keyPointsMode(details: row.details, tab: row.tab), row.expected, row.why)
        }
    }

    /// A card is drawn from the ids only, only for a clip a player can run, never by time.
    func test_sourceClip_table() {
        let m1 = clipMoment("ultra-moment:1")
        let m1InTopic = clipMoment("ultra-moment:2", topicId: "ultra-topic:2")
        let m1InGoneTopic = clipMoment("ultra-moment:3", topicId: "ultra-topic:bad")
        let backwards = clipMoment("ultra-moment:4", start: 90, end: 90)
        let t1 = clipTopic("ultra-topic:1")
        let bad = clipTopic("ultra-topic:bad", parts: [(50, 50)])
        let t2 = clipTopic("ultra-topic:2", parts: [(0, 30), (60, 90)])
        // A topic that cannot play sits before the second drawable one, so "number" is its place among the drawable topics (the
        // map's lane), not its place in the response.
        let topics = [t1, bad, t2]
        let moments = [m1, m1InTopic, m1InGoneTopic, backwards]
        typealias Row = (detail: UltraKeyPointDetail, expected: UltraSourceClip?, why: String)
        let rows: [Row] = [
            (detail(momentId: m1.id), .moment(m1, wholeTopic: nil), "a moment hit with no topic"),
            (detail(momentId: m1InTopic.id), .moment(m1InTopic, wholeTopic: t2), "a moment hit whose topic is drawable offers the whole topic"),
            (detail(momentId: m1InGoneTopic.id), .moment(m1InGoneTopic, wholeTopic: nil), "a moment whose topic was dropped offers no whole topic"),
            (detail(topicId: t2.id), .topic(t2, number: 2), "a topic hit is numbered among the drawable topics"),
            (detail(topicId: t1.id), .topic(t1, number: 1), "the first drawable topic is number 1"),
            (detail(momentId: backwards.id), nil, "a moment with an end that is not after its start draws no card"),
            (detail(topicId: bad.id), nil, "a topic whose parts break the rule draws no card"),
            (detail(momentId: "ultra-moment:gone", topicId: "ultra-topic:gone"), nil, "both ids name nothing"),
            (detail(), nil, "both ids nil, as after a re-run, draws no card"),
            (detail(momentId: "ultra-moment:gone", topicId: t1.id), .topic(t1, number: 1), "a moment id that names nothing falls to a valid topic id"),
            (detail(momentId: backwards.id, topicId: t2.id), .topic(t2, number: 2), "a moment that cannot play falls to a valid topic id"),
            (detail(momentId: m1.id, topicId: t2.id), .moment(m1, wholeTopic: nil), "a moment that can play wins over the topic id"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.sourceClip(for: row.detail, moments: moments, topics: topics), row.expected, row.why)
        }
    }

    /// The translation is used by position, and only while it lines up with the details.
    func test_keyPointText_table() {
        let details = [detail("one"), detail("two"), detail("three")]
        let overlay = UltraTextOverlay(TranslatedUltraText(keyPoints: ["eins", "zwei", "drei"]))
        typealias Row = (index: Int, keyPoints: [String]?, overlay: UltraTextOverlay?, expected: String, why: String)
        let rows: [Row] = [
            (1, ["one", "two", "three"], overlay, "zwei", "aligned at index 1: the translation"),
            (0, ["one", "two", "three"], overlay, "eins", "aligned at index 0: the translation"),
            (1, ["one", "two"], overlay, "two", "two key points against three details: the detail's own text"),
            (1, ["one", "other", "three"], overlay, "two", "a key point that is not the detail's text: the detail's own text"),
            (1, ["one", "two", "three"], nil, "two", "no translation shown: the detail's own text"),
            (1, nil, overlay, "two", "no key points list: the detail's own text"),
            (3, ["one", "two", "three"], overlay, "", "EDGE: an index past the details is empty"),
            (-1, ["one", "two", "three"], overlay, "", "EDGE: a negative index is empty"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.keyPointText(at: row.index, details: details, keyPoints: row.keyPoints, overlay: row.overlay),
                           row.expected, row.why)
        }
    }

    func test_clipKind_namesATopicAndAMomentDifferently() {
        let topic = UltraResultsCopy.clipKind(.topic)
        let moment = UltraResultsCopy.clipKind(.moment)
        XCTAssertFalse(topic.isEmpty, "a topic card says what it is")
        XCTAssertFalse(moment.isEmpty, "a moment card says what it is")
        XCTAssertNotEqual(topic, moment, "the two words differ")
    }

    // MARK: - Ultra's chapters on All, with the claims under them

    private func decodedState(_ fixture: String) throws -> UltraEpisodeState {
        try JSONDecoder().decode(UltraEpisodeState.self, from: UltraFixtures.data(fixture))
    }

    private func claim(_ chapterStartSec: Int, _ startSec: Int) -> UltraChapterNote {
        UltraChapterNote(chapterStartSec: chapterStartSec, startSec: startSec, speaker: nil, claim: "A claim at \(startSec)", basis: nil)
    }

    /// A note goes under the chapter whose `startTime`, truncated (never rounded), equals its `chapterStartSec`. A start that is
    /// not a finite number of seconds in range has no key, and `Int(_:)` is never asked about it.
    func test_noteChapterKey_table() {
        let rows: [(start: Double, expected: Int?, why: String)] = [
            (244.6, 244, "truncated, never rounded up"),
            (245.0, 245, "a whole second is itself"),
            (0.4, 0, "under a second is zero"),
            (0, 0, "zero"),
            (.nan, nil, "EDGE: NaN has no key"),
            (-1, nil, "EDGE: before the start has no key"),
            (.infinity, nil, "EDGE: infinity has no key"),
            (1e20, nil, "EDGE: past the cap has no key (Int(1e20) would trap)"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.noteChapterKey(row.start), row.expected, row.why)
        }
    }

    /// The rows are the visible chapters with a usable start; a note lands under the first row whose truncated start is
    /// its key, never under two; a note with no row is counted, not drawn.
    func test_chapterRows_table() throws {
        let fixtureNotes = try XCTUnwrap(try decodedState("ultra-episode-redesign-response").chapterNotes)
        XCTAssertEqual(fixtureNotes.map(\.startSec), [262, 330], "control: the fixture's two notes, in server order, both at chapter 245")
        func chapter(_ start: Double, hidden: Bool = false) -> Chapter { Chapter(startTime: start, title: "c\(start)", isHidden: hidden) }
        typealias Row = (chapters: [Chapter], notes: [UltraChapterNote]?, starts: [Double], noteStarts: [[Int]], unmatched: Int, why: String)
        let rows: [Row] = [
            ([chapter(0), chapter(245.9), chapter(600)], fixtureNotes, [0, 245.9, 600], [[], [262, 330], []], 0,
             "the fixture's two notes at 245 go under the chapter at 245.9, in server order"),
            ([chapter(0), chapter(245.9), chapter(600)], [claim(999, 1000)], [0, 245.9, 600], [[], [], []], 1,
             "a note that matches no chapter is counted"),
            ([chapter(244.2), chapter(244.8)], [claim(244, 250)], [244.2, 244.8], [[250], []], 0,
             "two chapters truncate to one second: the first in file order has the note"),
            ([chapter(245, hidden: true)], [claim(245, 250)], [], [], 1,
             "a note under a hidden chapter is not shown, and a hidden chapter alone leaves no row"),
            ([chapter(245.3, hidden: true), chapter(245.8)], [claim(245, 250)], [245.8], [[250]], 0,
             "a hidden chapter does not take the key: the visible one that truncates the same has the note"),
            ([chapter(.nan), chapter(-5), chapter(10)], [claim(10, 12)], [10], [[12]], 0,
             "EDGE: a chapter at NaN or before the start is not a row"),
            ([], [claim(0, 1), claim(5, 6)], [], [], 2,
             "EDGE: no chapters, two notes: nothing to draw and both counted"),
            ([chapter(0), chapter(60)], nil, [0, 60], [[], []], 0,
             "no chapterNotes field: every row has none"),
        ]
        for row in rows {
            let result = UltraResultsLayout.chapterRows(row.chapters, notes: row.notes)
            XCTAssertEqual(result.rows.map(\.chapter.startTime), row.starts, "starts: \(row.why)")
            XCTAssertEqual(result.rows.map { $0.notes.map(\.startSec) }, row.noteStarts, "notes: \(row.why)")
            XCTAssertEqual(result.unmatchedNotes, row.unmatched, "unmatched: \(row.why)")
        }
    }

    /// The section is All's, and only when there is a chapter to list.
    func test_showsChapters_onlyOnAll_withRows_table() {
        let one = [UltraChapterRow(chapter: Chapter(startTime: 0, title: "a"), notes: [])]
        let rows: [(tab: UltraResultsTab, rows: [UltraChapterRow], expected: Bool, why: String)] = [
            (.all, one, true, "All, with a chapter: the section is drawn"),
            (.all, [], false, "EDGE: All with no visible chapter draws no section, no heading"),
            (.summary, one, false, "Summary has no chapters"),
            (.topics, one, false, "Topics has no chapters"),
            (.moments, one, false, "Moments has no chapters"),
            (.notes, one, false, "Show notes has no chapters"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.showsChapters(tab: row.tab, rows: row.rows), row.expected, row.why)
        }
    }

    /// An episode without the new fields draws today's screen, with one exception: Ultra's chapters.
    func test_anEpisodeWithoutTheNewFields_drawsTodaysScreen_exceptUltrasChapters() throws {
        let someChapters = [Chapter(startTime: 0, title: "a"), Chapter(startTime: 245, title: "b")]
        for fixture in ["ultra-episode-ready-response", "ultra-episode-topics-response"] {
            let state = try decodedState(fixture)
            XCTAssertFalse(UltraResultsLayout.showsRoster(tab: .all, roster: state.roster), "\(fixture): no roster")
            XCTAssertEqual(UltraResultsLayout.summaryBlock(tab: .all, bottomLine: state.bottomLine, hasSummary: true, summaryTranslated: false),
                           UltraSummaryBlock(heading: .summary, bottomLine: nil, summarySubheading: false, showsSummary: true),
                           "\(fixture): the Summary heading and paragraph, as today")
            XCTAssertEqual(UltraResultsLayout.keyPointsMode(details: state.keyPointDetails, tab: .all), .plain, "\(fixture): the plain key points")
            XCTAssertFalse(UltraResultsLayout.showsChapters(tab: .all, rows: UltraResultsLayout.chapterRows([], notes: state.chapterNotes).rows),
                           "\(fixture): no chapters file, no section")
            XCTAssertTrue(UltraResultsLayout.showsChapters(tab: .all, rows: UltraResultsLayout.chapterRows(someChapters, notes: state.chapterNotes).rows),
                          "\(fixture): All lists Ultra's chapters for any episode whose file has visible chapters")
            XCTAssertFalse(UltraResultsLayout.showsChapters(tab: .summary, rows: UltraResultsLayout.chapterRows(someChapters, notes: state.chapterNotes).rows),
                           "\(fixture): and only on All")
        }
    }
}

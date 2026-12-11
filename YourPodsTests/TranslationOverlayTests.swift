import XCTest
@testable import YourPods

final class TranslationOverlayTests: XCTestCase {
    private let text = TranslationText(
        title: "Titel",
        chapters: [TranslatedChapter(startSec: 0, title: "Begin"), TranslatedChapter(startSec: 61.5, title: "Deel twee")],
        ultra: TranslatedUltraText(summary: "Samenvatting", keyPoints: ["A", "B"],
                                   moments: [TranslatedUltraItem(id: "ultra-moment:m", title: "Moment")],
                                   topics: [TranslatedUltraItem(id: "ultra-topic:t", title: "Onderwerp", summary: "Over")]))

    // MARK: - Title

    func test_title_isTheTranslation_whenThereIsOne() {
        XCTAssertEqual(TranslationOverlay.title("Title", text), "Titel")
        XCTAssertEqual(TranslationOverlay.title("Title", nil), "Title")
        XCTAssertEqual(TranslationOverlay.title("Title", TranslationText()), "Title")
    }

    func test_EDGE_title_isTheOriginal_whenTheTranslatedTitleIsEmpty() {
        XCTAssertEqual(TranslationOverlay.title("Title", TranslationText(title: "")), "Title")
    }

    // MARK: - Chapters

    func test_chapterTitle_matchesByStartWithinHalfASecond() {
        let map = TranslationOverlay.chapterTitles(text)
        for (start, expected) in [(0.0, "Begin"), (61.4, "Deel twee"), (61.5, "Deel twee"), (62.2, nil), (300, nil)] as [(Double, String?)] {
            XCTAssertEqual(TranslationOverlay.chapterTitle(for: Chapter(startTime: start, title: "x"), in: map), expected, "\(start)")
        }
    }

    func test_EDGE_chapterTitle_halfASecondApartIsStillTheSameChapter_andJustOverIsNot() {
        let map = TranslationOverlay.chapterTitles(text)
        XCTAssertEqual(TranslationOverlay.chapterTitle(for: Chapter(startTime: 61.0, title: "x"), in: map), "Deel twee")
        XCTAssertEqual(TranslationOverlay.chapterTitle(for: Chapter(startTime: 62.0, title: "x"), in: map), "Deel twee")
        XCTAssertNil(TranslationOverlay.chapterTitle(for: Chapter(startTime: 62.01, title: "x"), in: map))
        XCTAssertNil(TranslationOverlay.chapterTitle(for: Chapter(startTime: 60.99, title: "x"), in: map))
    }

    func test_EDGE_chapterTitle_theNearestStartWins_whenTwoAreWithinHalfASecond() {
        let map: [Double: String] = [10.0: "ten", 10.4: "ten-point-four"]
        // 10.2 reads as the midpoint but is not one in binary: it is 0.19999999999999929 from 10.0 and
        // 0.20000000000000107 from 10.4, so 10.0 is simply nearer. The real tie is the next test.
        for (start, expected) in [(10.0, "ten"), (10.4, "ten-point-four"), (10.1, "ten"), (10.3, "ten-point-four"), (10.2, "ten")] as [(Double, String)] {
            XCTAssertEqual(TranslationOverlay.chapterTitle(for: Chapter(startTime: start, title: "x"), in: map), expected, "\(start)")
        }
    }

    func test_EDGE_chapterTitle_aTieBetweenTwoStartsTakesTheEarlierOne() {
        let map: [Double: String] = [10.0: "earlier", 11.0: "later"]
        XCTAssertEqual(TranslationOverlay.chapterTitle(for: Chapter(startTime: 10.5, title: "x"), in: map), "earlier")
    }

    func test_EDGE_chapterTitles_keepsTheFirstEntry_whenTwoShareAStart() {
        let dup = TranslationText(chapters: [TranslatedChapter(startSec: 5, title: "first"), TranslatedChapter(startSec: 5, title: "second")])
        XCTAssertEqual(TranslationOverlay.chapterTitles(dup), [5: "first"])
    }

    func test_EDGE_chapterTitles_isEmpty_whenThereIsNothingToShow() {
        XCTAssertEqual(TranslationOverlay.chapterTitles(nil), [:])
        XCTAssertEqual(TranslationOverlay.chapterTitles(TranslationText(title: "x")), [:])
        XCTAssertEqual(TranslationOverlay.chapterTitles(TranslationText(chapters: [])), [:])
    }

    func test_EDGE_chapterTitle_isNil_whenTheMapIsEmpty() {
        XCTAssertNil(TranslationOverlay.chapterTitle(for: Chapter(startTime: 0, title: "x"), in: [:]))
    }

    // MARK: - Ultra

    func test_ultra_byIdOnly_andKeyPointsOnlyWhenTheCountsMatch() throws {
        let overlay = try XCTUnwrap(TranslationOverlay.ultra(text))
        XCTAssertEqual(overlay.summary, "Samenvatting")
        XCTAssertEqual(overlay.momentTitles["ultra-moment:m"], "Moment")
        XCTAssertNil(overlay.momentTitles["ultra-moment:gone"], "a row the episode no longer has is ignored")
        XCTAssertEqual(overlay.topicTitles["ultra-topic:t"], "Onderwerp")
        XCTAssertEqual(overlay.topicSummaries["ultra-topic:t"], "Over")
        XCTAssertEqual(overlay.keyPoint(at: 1, of: 2), "B")
        XCTAssertNil(overlay.keyPoint(at: 1, of: 3), "the Ultra result changed shape: show the originals")
        XCTAssertNil(TranslationOverlay.ultra(TranslationText(title: "x")))
    }

    func test_EDGE_keyPoint_isNil_forAnIndexOutsideTheList_andWhenThereAreNoKeyPoints() throws {
        let overlay = try XCTUnwrap(TranslationOverlay.ultra(text))
        XCTAssertEqual(overlay.keyPoint(at: 0, of: 2), "A")
        XCTAssertNil(overlay.keyPoint(at: 2, of: 2))
        XCTAssertNil(overlay.keyPoint(at: -1, of: 2))
        let none = UltraTextOverlay(TranslatedUltraText(summary: "s"))
        XCTAssertNil(none.keyPoint(at: 0, of: 0))
        XCTAssertNil(none.keyPoint(at: 0, of: 2))
    }

    func test_EDGE_ultra_keepsTheFirstRow_whenTwoShareAnId_andOmitsATopicSummaryThereIsNone() throws {
        let overlay = UltraTextOverlay(TranslatedUltraText(
            moments: [TranslatedUltraItem(id: "m", title: "first"), TranslatedUltraItem(id: "m", title: "second")],
            topics: [TranslatedUltraItem(id: "t", title: "Topic", summary: nil),
                     TranslatedUltraItem(id: "t", title: "Again", summary: "dup"),
                     TranslatedUltraItem(id: "u", title: "Other", summary: "Kept")]))
        XCTAssertEqual(overlay.momentTitles, ["m": "first"])
        XCTAssertEqual(overlay.topicTitles, ["t": "Topic", "u": "Other"])
        XCTAssertEqual(overlay.topicSummaries, ["u": "Kept"])
        XCTAssertNil(overlay.summary)
    }

    func test_EDGE_ultra_isAnOverlay_whenTheTextCarriesAnUltraPart_evenAnEmptyOne() {
        XCTAssertEqual(TranslationOverlay.ultra(TranslationText(ultra: TranslatedUltraText())),
                       UltraTextOverlay(TranslatedUltraText()))
        XCTAssertNil(TranslationOverlay.ultra(nil))
    }

    func test_ultraOverlay_isEquatableOnWhatItShows() {
        let a = TranslatedUltraText(summary: "s", keyPoints: ["x"])
        XCTAssertEqual(UltraTextOverlay(a), UltraTextOverlay(a))
        XCTAssertNotEqual(UltraTextOverlay(a), UltraTextOverlay(TranslatedUltraText(summary: "s", keyPoints: ["y"])))
        XCTAssertNotEqual(UltraTextOverlay(a), UltraTextOverlay(TranslatedUltraText(summary: "t", keyPoints: ["x"])))
    }

    // MARK: - Empty translated strings

    // An empty translated string is absent in every field, as in the web's translation overlay:
    // `c.title === ''` (chapters), `t.title !== ''` and `t.summary !== ''` (Ultra rows),
    // `tr?.summary || …` (summary) and `p !== ''` for every key point. Only the exact empty string counts.
    func test_EDGE_anEmptyTranslatedString_isAbsent_inEveryField() {
        let cases: [(field: String, text: (String) -> TranslationText, shown: (TranslationText) -> String?)] = [
            ("title",
             { TranslationText(title: $0) },
             { let shown = TranslationOverlay.title("original", $0); return shown == "original" ? nil : shown }),
            ("chapter title",
             { TranslationText(chapters: [TranslatedChapter(startSec: 5, title: $0)]) },
             { TranslationOverlay.chapterTitle(for: Chapter(startTime: 5, title: "original"), in: TranslationOverlay.chapterTitles($0)) }),
            ("Ultra summary",
             { TranslationText(ultra: TranslatedUltraText(summary: $0)) },
             { TranslationOverlay.ultra($0)?.summary }),
            ("Ultra key point",
             { TranslationText(ultra: TranslatedUltraText(keyPoints: ["A", $0])) },
             { TranslationOverlay.ultra($0)?.keyPoint(at: 1, of: 2) }),
            ("Ultra moment title",
             { TranslationText(ultra: TranslatedUltraText(moments: [TranslatedUltraItem(id: "m", title: $0)])) },
             { TranslationOverlay.ultra($0)?.momentTitles["m"] }),
            ("Ultra topic title",
             { TranslationText(ultra: TranslatedUltraText(topics: [TranslatedUltraItem(id: "t", title: $0)])) },
             { TranslationOverlay.ultra($0)?.topicTitles["t"] }),
            ("Ultra topic summary",
             { TranslationText(ultra: TranslatedUltraText(topics: [TranslatedUltraItem(id: "t", title: "Topic", summary: $0)])) },
             { TranslationOverlay.ultra($0)?.topicSummaries["t"] }),
        ]
        for (field, text, shown) in cases {
            XCTAssertEqual(shown(text("translated")), "translated", "\(field): control, a non-empty value is shown")
            XCTAssertNil(shown(text("")), "\(field): an empty value is absent, so the original shows")
        }
    }

    func test_EDGE_anEmptyTranslatedString_isNotTrimmed_soWhitespaceStillShows() {
        // Parity with the web: only the exact empty string is absent.
        let cases: [(field: String, text: TranslationText, shown: (TranslationText) -> String?)] = [
            ("title", TranslationText(title: " "), { TranslationOverlay.title("original", $0) }),
            ("chapter title", TranslationText(chapters: [TranslatedChapter(startSec: 5, title: " ")]),
             { TranslationOverlay.chapterTitle(for: Chapter(startTime: 5, title: "original"), in: TranslationOverlay.chapterTitles($0)) }),
            ("Ultra summary", TranslationText(ultra: TranslatedUltraText(summary: " ")), { TranslationOverlay.ultra($0)?.summary }),
            ("Ultra key point", TranslationText(ultra: TranslatedUltraText(keyPoints: ["A", " "])), { TranslationOverlay.ultra($0)?.keyPoint(at: 1, of: 2) }),
        ]
        for (field, text, shown) in cases { XCTAssertEqual(shown(text), " ", field) }
    }

    func test_EDGE_anEmptyChapterTitle_neverShadowsANonEmptyOneNearby() {
        let nearby = TranslationText(chapters: [TranslatedChapter(startSec: 61.5, title: ""), TranslatedChapter(startSec: 61.0, title: "Near")])
        XCTAssertEqual(TranslationOverlay.chapterTitles(nearby), [61.0: "Near"])
        XCTAssertEqual(TranslationOverlay.chapterTitle(for: Chapter(startTime: 61.5, title: "x"), in: TranslationOverlay.chapterTitles(nearby)), "Near")
        let sameStart = TranslationText(chapters: [TranslatedChapter(startSec: 5, title: ""), TranslatedChapter(startSec: 5, title: "second")])
        XCTAssertEqual(TranslationOverlay.chapterTitles(sameStart), [5: "second"], "the empty entry is dropped before the first-wins rule")
    }

    func test_EDGE_keyPoints_areAllOrNothing_whenOneIsEmpty() throws {
        let overlay = try XCTUnwrap(TranslationOverlay.ultra(TranslationText(ultra: TranslatedUltraText(keyPoints: ["A", "", "C"]))))
        for index in 0..<3 { XCTAssertNil(overlay.keyPoint(at: index, of: 3), "\(index): the whole list falls back, not just the empty point") }
        // Dropping only the empty point would leave ["A"], and a result with one key point would then show it.
        let shorter = try XCTUnwrap(TranslationOverlay.ultra(TranslationText(ultra: TranslatedUltraText(keyPoints: ["A", ""]))))
        XCTAssertNil(shorter.keyPoint(at: 0, of: 1))
    }

    func test_EDGE_aTopic_keepsItsSummary_whenOnlyItsTitleIsEmpty() throws {
        let overlay = try XCTUnwrap(TranslationOverlay.ultra(TranslationText(ultra: TranslatedUltraText(
            topics: [TranslatedUltraItem(id: "t", title: "", summary: "Over")]))))
        XCTAssertNil(overlay.topicTitles["t"])
        XCTAssertEqual(overlay.topicSummaries["t"], "Over", "title and summary are judged on their own, as on the web")
    }

    // MARK: - Freshness

    func test_isOutOfDate_comparesOnlyWhatTheEpisodeHasNow() {
        let saved = TranslationRecord(feedUrl: "f", kind: .translation, lang: "nl",
                                      source: TranslationSourceHashes(title: "t1", description: "d1", chapters: nil, ultraGeneration: 2))
        let cases: [(String, TranslationSourceHashes, Bool)] = [
            ("all match", TranslationSourceHashes(title: "t1", description: "d1"), false),
            ("the title changed", TranslationSourceHashes(title: "t2", description: "d1"), true),
            ("the notes changed", TranslationSourceHashes(title: "t1", description: "d2"), true),
            ("chapters arrived after the translation", TranslationSourceHashes(title: "t1", chapters: "c1"), true),
            ("Ultra re-ran", TranslationSourceHashes(title: "t1", ultraGeneration: 3), true),
            ("Ultra is gone from the episode", TranslationSourceHashes(title: "t1"), false),
        ]
        for (name, current, expected) in cases { XCTAssertEqual(TranslationOverlay.isOutOfDate(saved, current: current), expected, name) }
    }

    func test_isOutOfDate_everyPartIsComparedOnItsOwn() {
        let all = TranslationSourceHashes(title: "t", description: "d", chapters: "c", ultraGeneration: 1)
        let saved = TranslationRecord(feedUrl: "f", kind: .translation, lang: "nl", source: all)
        XCTAssertFalse(TranslationOverlay.isOutOfDate(saved, current: all), "negative control: nothing differs")
        let cases: [(String, TranslationSourceHashes)] = [
            ("title", TranslationSourceHashes(title: "x", description: "d", chapters: "c", ultraGeneration: 1)),
            ("description", TranslationSourceHashes(title: "t", description: "x", chapters: "c", ultraGeneration: 1)),
            ("chapters", TranslationSourceHashes(title: "t", description: "d", chapters: "x", ultraGeneration: 1)),
            ("ultraGeneration", TranslationSourceHashes(title: "t", description: "d", chapters: "c", ultraGeneration: 2)),
        ]
        for (name, current) in cases { XCTAssertTrue(TranslationOverlay.isOutOfDate(saved, current: current), name) }
    }

    func test_EDGE_isOutOfDate_aPartTheRecordNeverHadCountsAsDifferent() {
        let current = TranslationSourceHashes(title: "t", description: "d", chapters: "c", ultraGeneration: 1)
        let cases: [(String, TranslationSourceHashes?)] = [
            ("no source at all", nil),
            ("no title hash", TranslationSourceHashes(description: "d", chapters: "c", ultraGeneration: 1)),
            ("no description hash", TranslationSourceHashes(title: "t", chapters: "c", ultraGeneration: 1)),
            ("no chapters hash", TranslationSourceHashes(title: "t", description: "d", ultraGeneration: 1)),
            ("no Ultra generation", TranslationSourceHashes(title: "t", description: "d", chapters: "c")),
        ]
        for (name, source) in cases {
            let saved = TranslationRecord(feedUrl: "f", kind: .translation, lang: "nl", source: source)
            XCTAssertTrue(TranslationOverlay.isOutOfDate(saved, current: current), name)
        }
    }

    func test_EDGE_isOutOfDate_aPartTheEpisodeNoLongerHasIsIgnored() {
        let saved = TranslationRecord(feedUrl: "f", kind: .translation, lang: "nl",
                                      source: TranslationSourceHashes(title: "t", description: "d", chapters: "c", ultraGeneration: 1))
        XCTAssertFalse(TranslationOverlay.isOutOfDate(saved, current: TranslationSourceHashes(title: "t", description: "d")), "chapters and Ultra are gone")
        XCTAssertFalse(TranslationOverlay.isOutOfDate(saved, current: TranslationSourceHashes(title: "t", chapters: "c")), "the notes are gone")
        XCTAssertFalse(TranslationOverlay.isOutOfDate(saved, current: TranslationSourceHashes()), "nothing to compare")
        let bare = TranslationRecord(feedUrl: "f", kind: .translation, lang: "nl")
        XCTAssertFalse(TranslationOverlay.isOutOfDate(bare, current: TranslationSourceHashes()), "no source and nothing to compare")
    }
}

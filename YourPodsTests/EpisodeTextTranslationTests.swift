import SwiftData
import XCTest
@testable import YourPods

/// Answers one string more than it was asked.
@MainActor
private final class PaddingTranslator: TextTranslating {
    func translate(_ texts: [String]) async throws -> TranslatedBatch {
        TranslatedBatch(texts: texts + ["extra"], sourceLanguage: nil)
    }
}

@MainActor
final class EpisodeTextTranslationTests: XCTestCase {
    private var container: ModelContainer!

    override func setUp() async throws {
        try await super.setUp()
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    override func tearDown() async throws {
        container = nil
        try await super.tearDown()
    }

    private func source(title: String = "Title", notes: String? = "<p>Notes</p>",
                        chapters: [TranslatedChapter] = [TranslatedChapter(startSec: 0, title: "Intro"), TranslatedChapter(startSec: 60, title: "1.")],
                        ultra: UltraTextSource? = nil, language: String? = "en") -> EpisodeTextSource {
        EpisodeTextSource(title: title, descriptionHtml: notes, chapters: chapters, ultra: ultra, sourceLanguage: language)
    }

    /// An inserted episode of a podcast whose feed language is `language`.
    private func episode(title: String = "Ep Title", notes: String? = "<p>Notes</p>", language: String? = "en-US") -> Episode {
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Show")
        podcast.language = language
        let episode = Episode(guid: "ep", title: title, episodeDescription: notes, audioUrl: "https://cdn.example.com/a.mp3")
        container.mainContext.insert(podcast)
        container.mainContext.insert(episode)
        episode.podcast = podcast
        return episode
    }

    /// `UltraEpisodeState` has eighteen fields and no defaulted initializer; the tests vary these.
    private func ultraState(generation: Int? = 3, summary: String? = nil, keyPoints: [String]? = nil,
                            moments: [UltraMoment]? = nil, topics: [UltraTopic]? = nil) -> UltraEpisodeState {
        UltraEpisodeState(guid: "ep", enclosureUrl: nil, state: .ready, stage: nil, delayed: nil, estimatedCredits: nil,
                          reason: nil, generation: generation, language: nil, measuredDurationSec: nil, contentLength: nil,
                          summary: summary, keyPoints: keyPoints, moments: moments, transcriptUrl: nil, chaptersUrl: nil,
                          charged: nil, cacheHit: nil, topics: topics)
    }

    // MARK: - The job

    func test_oneBatch_inDocumentOrder_skippingStringsWithNoLetters() async throws {
        let translator = FakeTextTranslator()
        let result = try await EpisodeTextTranslation.translate(source(), with: translator)
        XCTAssertEqual(translator.calls, [["Title", "Notes", "Intro"]], "one batch; \"1.\" is kept as is")
        XCTAssertEqual(result.text.title, "nl:Title")
        XCTAssertEqual(result.text.descriptionHtml, "<p>nl:Notes</p>")
        XCTAssertEqual(result.text.chapters, [TranslatedChapter(startSec: 0, title: "nl:Intro"), TranslatedChapter(startSec: 60, title: "1.")])
    }

    func test_ultraText_isTranslatedById_withKeyPointsInOrder_andMomentQuotesLeftAlone() async throws {
        let ultra = UltraTextSource(generation: 2, summary: "Sum", keyPoints: ["K1", "K2"],
                                    moments: [TranslatedUltraItem(id: "ultra-moment:a", title: "M")],
                                    topics: [TranslatedUltraItem(id: "ultra-topic:b", title: "T", summary: "TS")])
        let translator = FakeTextTranslator()
        let result = try await EpisodeTextTranslation.translate(source(notes: nil, chapters: [], ultra: ultra), with: translator)
        XCTAssertEqual(translator.calls, [["Title", "Sum", "K1", "K2", "M", "T", "TS"]])
        XCTAssertEqual(result.text.ultra, TranslatedUltraText(summary: "nl:Sum", keyPoints: ["nl:K1", "nl:K2"],
            moments: [TranslatedUltraItem(id: "ultra-moment:a", title: "nl:M")],
            topics: [TranslatedUltraItem(id: "ultra-topic:b", title: "nl:T", summary: "nl:TS")]))
        XCTAssertEqual(result.hashes.ultraGeneration, 2)
    }

    func test_sourceLanguage_isTheFeeds_elseWhatTheEngineDetected() async throws {
        let translator = FakeTextTranslator(); translator.detected = "de"
        let fromFeed = try await EpisodeTextTranslation.translate(source(language: "en"), with: translator)
        XCTAssertEqual(fromFeed.sourceLanguage, "en")
        let fromEngine = try await EpisodeTextTranslation.translate(source(language: nil), with: translator)
        XCTAssertEqual(fromEngine.sourceLanguage, "de")
    }

    func test_hashes_areTheSourcesHashes() async throws {
        let text = source()
        let result = try await EpisodeTextTranslation.translate(text, with: FakeTextTranslator())
        XCTAssertEqual(result.hashes, text.hashes)
        XCTAssertEqual(text.hashes.title, TranslationHashes.sha256Hex("Title"))
        XCTAssertEqual(text.hashes.chapters, TranslationHashes.sha256Hex("0\tIntro\n60\t1."))
    }

    func test_EDGE_anAnswerShortOfTheAsk_throws_andNothingIsGuessed() async {
        let translator = FakeTextTranslator(); translator.dropsOne = true
        do { _ = try await EpisodeTextTranslation.translate(source(), with: translator); XCTFail("expected countMismatch") }
        catch { XCTAssertEqual(error as? TextTranslationError, .countMismatch(expected: 3, got: 2)) }
    }

    func test_EDGE_textWithNoLetters_throwsNothingToTranslate_andAsksNothing() async {
        let translator = FakeTextTranslator()
        do { _ = try await EpisodeTextTranslation.translate(source(title: "42", notes: nil, chapters: []), with: translator); XCTFail("expected nothingToTranslate") }
        catch { XCTAssertEqual(error as? TextTranslationError, .nothingToTranslate); XCTAssertEqual(translator.calls, []) }
    }

    /// The adapter's id-to-index assembly, without the framework. Ids are the offsets the strings were asked under.
    func test_assemble_putsAnswersBackInTheOrderAsked_andFailsClosedOnAPartialFill() {
        let asked = ["a", "b", "c"]
        // (name, answers, expected result or nil for countMismatch(3, got))
        let cases: [(String, [(id: String?, text: String)], [String]?, Int)] = [
            ("in order", [("0", "A"), ("1", "B"), ("2", "C")], ["A", "B", "C"], 3),
            ("reordered", [("2", "C"), ("0", "A"), ("1", "B")], ["A", "B", "C"], 3),
            ("one missing", [("0", "A"), ("2", "C")], nil, 2),
            ("an unknown id beside a full set is skipped", [("0", "A"), ("9", "X"), ("1", "B"), ("2", "C")], ["A", "B", "C"], 3),
            ("an unknown id does not fill a gap", [("0", "A"), ("1", "B"), ("9", "X")], nil, 2),
            ("no id is skipped", [("0", "A"), (nil, "X"), ("1", "B"), ("2", "C")], ["A", "B", "C"], 3),
            ("a non-numeric id is skipped", [("0", "A"), ("one", "X"), ("2", "C")], nil, 2),
            ("a negative id is skipped", [("-1", "X"), ("0", "A"), ("1", "B"), ("2", "C")], ["A", "B", "C"], 3),
            ("a duplicate fills once: the later wins", [("0", "A"), ("1", "B"), ("1", "B2"), ("2", "C")], ["A", "B2", "C"], 3),
            ("a duplicate does not stand in for a missing string", [("0", "A"), ("0", "A2"), ("1", "B")], nil, 2),
            ("no answers", [], nil, 0),
        ]
        for (name, answers, expected, filled) in cases {
            if let expected {
                XCTAssertEqual(try TextTranslationAnswers.assemble(answers, asked: asked), expected, name)
            } else {
                XCTAssertThrowsError(try TextTranslationAnswers.assemble(answers, asked: asked), name) {
                    XCTAssertEqual($0 as? TextTranslationError, .countMismatch(expected: 3, got: filled), name)
                }
            }
        }
    }

    func test_recordFromAResult_namesTheEpisodeTheEngineAndTheTime() throws {
        let ref = try XCTUnwrap(TranslationEpisodeRef(feedUrl: "https://example.com/feed.xml", guid: "ep", audioUrl: "https://cdn.example.com/a.mp3"))
        let result = TranslationResult(text: TranslationText(title: "T"), hashes: TranslationSourceHashes(title: "h"), sourceLanguage: "en")
        XCTAssertEqual(TranslationRecord.translation(result, ref: ref, lang: "nl", updatedAt: "2026-10-16T18:02:11.412Z"), TranslationRecord(
            feedUrl: "https://example.com/feed.xml", guid: "ep", enclosureUrl: "https://cdn.example.com/a.mp3",
            kind: .translation, lang: "nl", sourceLang: "en", engine: TranslationEngine(translate: "apple-translation"),
            updatedAt: "2026-10-16T18:02:11.412Z", source: TranslationSourceHashes(title: "h"), text: TranslationText(title: "T")))
    }

    // MARK: - Further cases

    func test_aTitleWithNoLetters_isKept_whileTheRestIsTranslated() async throws {
        let translator = FakeTextTranslator()
        let result = try await EpisodeTextTranslation.translate(source(title: "42"), with: translator)
        XCTAssertEqual(translator.calls, [["Notes", "Intro"]])
        XCTAssertEqual(result.text.title, "42")
        XCTAssertEqual(result.text.descriptionHtml, "<p>nl:Notes</p>")
    }

    func test_absentParts_stayAbsent_inTheText() async throws {
        let result = try await EpisodeTextTranslation.translate(source(notes: nil, chapters: []), with: FakeTextTranslator())
        XCTAssertEqual(result.text, TranslationText(title: "nl:Title"))
        XCTAssertNil(result.hashes.description)
        XCTAssertNil(result.hashes.chapters)
        XCTAssertNil(result.hashes.ultraGeneration)
    }

    func test_ultraLists_thatAreEmpty_areNilInTheText_andAnAbsentTopicSummaryIsNotAsked() async throws {
        let summaryOnly = UltraTextSource(generation: 1, summary: "Sum", keyPoints: [], moments: [], topics: [])
        let topicOnly = UltraTextSource(generation: 1, summary: nil, keyPoints: [], moments: [],
                                        topics: [TranslatedUltraItem(id: "ultra-topic:b", title: "T")])
        let translator = FakeTextTranslator()
        let first = try await EpisodeTextTranslation.translate(source(notes: nil, chapters: [], ultra: summaryOnly), with: translator)
        XCTAssertEqual(first.text.ultra, TranslatedUltraText(summary: "nl:Sum"))
        let second = try await EpisodeTextTranslation.translate(source(notes: nil, chapters: [], ultra: topicOnly), with: translator)
        XCTAssertEqual(second.text.ultra, TranslatedUltraText(topics: [TranslatedUltraItem(id: "ultra-topic:b", title: "nl:T")]))
        XCTAssertEqual(translator.calls, [["Title", "Sum"], ["Title", "T"]])
    }

    func test_anEngineFailure_reachesTheCaller_unchanged() async {
        struct Refused: Error, Equatable {}
        let translator = FakeTextTranslator(); translator.failure = Refused()
        do { _ = try await EpisodeTextTranslation.translate(source(), with: translator); XCTFail("expected the engine's error") }
        catch { XCTAssertEqual(error as? Refused, Refused()); XCTAssertEqual(translator.calls.count, 1) }
    }

    func test_EDGE_anAnswerLongerThanTheAsk_throws_too() async {
        do { _ = try await EpisodeTextTranslation.translate(source(), with: PaddingTranslator()); XCTFail("expected countMismatch") }
        catch { XCTAssertEqual(error as? TextTranslationError, .countMismatch(expected: 3, got: 4)) }
    }

    func test_EDGE_notesThatAreOnlyALink_andNoOtherText_throwNothingToTranslate() async {
        let translator = FakeTextTranslator()
        do {
            _ = try await EpisodeTextTranslation.translate(source(title: "42", notes: "<p>https://example.com/a</p>", chapters: []), with: translator)
            XCTFail("expected nothingToTranslate")
        } catch { XCTAssertEqual(error as? TextTranslationError, .nothingToTranslate); XCTAssertEqual(translator.calls, []) }
    }

    // MARK: - The source of an episode

    func test_sourceFromAnEpisode_takesVisibleChapters_theFeedsBareLanguage_andTheNotesAsReceived() {
        let notes = "<p>Notes</p>\n  "
        let chapters = [Chapter(startTime: 0, title: "Intro"),
                        Chapter(startTime: 30, title: "Hidden bonus", isHidden: true),
                        Chapter(startTime: 60, title: "Main")]
        let text = EpisodeTextSource(episode: episode(notes: notes), chapters: chapters, ultra: nil)
        XCTAssertEqual(text, source(title: "Ep Title", notes: notes,
                                    chapters: [TranslatedChapter(startSec: 0, title: "Intro"), TranslatedChapter(startSec: 60, title: "Main")]))
        XCTAssertEqual(text.hashes.description, TranslationHashes.sha256Hex(notes), "the hash is of the notes exactly as received")
        XCTAssertEqual(text.hashes.chapters, TranslationHashes.sha256Hex("0\tIntro\n60\tMain"), "a hidden chapter is not part of the source")
    }

    func test_sourceLanguageFromTheFeed_table() {
        let rows: [(String?, String?)] = [("en-US", "en"), ("DE_de", "de"), ("pt", "pt"), ("", nil), ("x", nil), (nil, nil)]
        for (raw, expected) in rows {
            let text = EpisodeTextSource(episode: episode(language: raw), chapters: [], ultra: nil)
            XCTAssertEqual(text.sourceLanguage, expected, "feed language \(raw ?? "nil")")
        }
        let orphan = Episode(guid: "o", title: "Orphan")
        XCTAssertNil(EpisodeTextSource(episode: orphan, chapters: [], ultra: nil).sourceLanguage, "no podcast, no language")
    }

    func test_isEmpty_table() {
        let chapter = [TranslatedChapter(startSec: 0, title: "1.")]
        let ultra = UltraTextSource(generation: 1, summary: nil, keyPoints: [], moments: [], topics: [])
        let rows: [(String, EpisodeTextSource, Bool)] = [
            ("a title with a letter", source(title: "Hello", notes: nil, chapters: []), false),
            ("nothing with a letter and nothing else", source(title: "42", notes: nil, chapters: []), true),
            ("no letters but notes", source(title: "42", notes: "<p>1</p>", chapters: []), false),
            ("notes of only spaces", source(title: "42", notes: " \n ", chapters: []), true),
            ("no letters but a chapter", source(title: "42", notes: nil, chapters: chapter), false),
            ("no letters but Ultra text", source(title: "42", notes: nil, chapters: [], ultra: ultra), false)
        ]
        for (name, text, expected) in rows {
            XCTAssertEqual(text.isEmpty, expected, name)
        }
    }

    // MARK: - The Ultra part of the source

    func test_ultraTextSource_isNilWithoutAGeneration() {
        XCTAssertNil(UltraTextSource(state: ultraState(generation: nil, summary: "Sum")))
    }

    func test_ultraTextSource_mapsTheStatesText_andNeverTakesAMomentsQuote() throws {
        let part = UltraPart(startSec: 0, endSec: 30)
        let state = ultraState(
            generation: 3, summary: "Sum", keyPoints: ["K1", "K2"],
            moments: [UltraMoment(id: "ultra-moment:a", startSec: 5, endSec: 9, title: "M", quote: "A spoken quote")],
            topics: [UltraTopic(id: "ultra-topic:b", title: "T", summary: "TS", parts: [part], totalSec: 30, played: false),
                     UltraTopic(id: "ultra-topic:c", title: "U", summary: nil, parts: [part], totalSec: 30, played: false)])
        XCTAssertEqual(UltraTextSource(state: state), UltraTextSource(
            generation: 3, summary: "Sum", keyPoints: ["K1", "K2"],
            moments: [TranslatedUltraItem(id: "ultra-moment:a", title: "M")],
            topics: [TranslatedUltraItem(id: "ultra-topic:b", title: "T", summary: "TS"), TranslatedUltraItem(id: "ultra-topic:c", title: "U")]))
        let bare = try XCTUnwrap(UltraTextSource(state: ultraState(generation: 0)))
        XCTAssertEqual(bare, UltraTextSource(generation: 0, summary: nil, keyPoints: [], moments: [], topics: []), "absent lists read as empty")
    }

    func test_aMomentsQuote_neverReachesTheTranslator() async throws {
        let state = ultraState(generation: 3, summary: "Sum", moments: [UltraMoment(id: "ultra-moment:a", startSec: 5, endSec: 9, title: "M", quote: "A spoken quote")])
        let text = EpisodeTextSource(episode: episode(title: "Hello", notes: nil), chapters: [], ultra: state)
        let translator = FakeTextTranslator()
        let result = try await EpisodeTextTranslation.translate(text, with: translator)
        XCTAssertEqual(translator.calls, [["Hello", "Sum", "M"]])
        XCTAssertEqual(result.text.ultra?.moments, [TranslatedUltraItem(id: "ultra-moment:a", title: "nl:M")])
        XCTAssertEqual(result.hashes.ultraGeneration, 3)
    }
}

// YourPodsTests/EpisodeExportSourcesTests.swift
import SwiftData
import XCTest
@testable import YourPods

// MARK: - Fakes

/// The Ultra store as the export sees it. Its calls are recorded in order, and the protocol it conforms to has no
/// unlock, so no code path through `LiveEpisodeNoteSources` can spend allowance.
@MainActor
final class FakeUltraReader: EpisodeNoteUltraReading {
    var isEnabled = true
    var isConnected = true
    /// What the store holds now.
    var held: UltraEpisodeState?
    /// What the store holds once `exportLoad` has run.
    var heldAfterLoad: UltraEpisodeState?
    /// Whether the podcast's read or the request list says the episode is ready.
    var isReportedReady = true
    /// Becomes the answer of `exportIsReportedReady` once the podcast's feed has been read.
    var readyAfterFeedRead: Bool?
    private(set) var calls: [String] = []

    func exportHeldState(for subject: UltraSubject) -> UltraEpisodeState? {
        calls.append("held")
        return held
    }

    func exportIsReportedReady(for subject: UltraSubject) -> Bool {
        calls.append("ready")
        return isReportedReady
    }

    func exportLoadFeed(_ subject: UltraSubject) async {
        calls.append("feed")
        if let readyAfterFeedRead { isReportedReady = readyAfterFeedRead }
    }

    func exportLoad(_ subject: UltraSubject) async {
        calls.append("load")
        held = heldAfterLoad
    }
}

actor FakeFeedChapters: FeedChapterProviding {
    struct Request: Equatable {
        let chaptersUrl: String?
        let chaptersJSON: String?
        let description: String?
    }

    private let result: [Chapter]
    private(set) var requests: [Request] = []

    init(result: [Chapter] = []) { self.result = result }

    func chapters(chaptersUrl: String?, chaptersJSON: String?, description: String?) async -> [Chapter] {
        requests.append(Request(chaptersUrl: chaptersUrl, chaptersJSON: chaptersJSON, description: description))
        return result
    }
}

/// The transcript reader's presentation provider as Ultra's chapters and transcript source would leave it: it hands the reader inputs that
/// choose Ultra and carry a file URL, claims an Ultra transcript may exist, and counts the two calls that would read
/// Ultra's files or record a pick. The export must make none of the three uses of it.
///
/// Each witness has the protocol's exact signature, with no defaulted parameters: a method that exists only in the
/// protocol extension is statically dispatched, so an override with a different shape would never be called.
@MainActor
final class FakeExportPresentation: TranscriptPresentationProviding {
    let episodeResolver: PlaybackEpisodeResolver? = nil
    let transcriptGenerator: (any TranscriptGenerating)? = nil
    var expectsGenerator = true
    var isBootstrapping = false
    let actionOwner: TranscriptGenerationActionOwner? = nil
    let preferGeneratedOnThisMac = false
    let preferenceRevision: UInt64 = 0
    private(set) var prepareCalls = 0
    private(set) var chooseCalls = 0
    /// How many times the export asked for the reader's inputs: a load that never asks has dropped the Mac's podcast override
    /// and the listener's one-off pick.
    private(set) var inputsCalls = 0

    func transcriptSourceInputs(for episode: TranscriptEpisodeDescriptor) -> TranscriptSourceInputs? {
        inputsCalls += 1
        return TranscriptSourceInputs(episodeChoice: .ultra, podcastOverride: nil, global: "ultra",
                               ultraURL: "https://cdn.yourpods.app/transcripts/\(UUID().uuidString).json")
    }

    func chooseUltraSource(_ source: UltraSource, kind: UltraSourceKind, for episode: TranscriptEpisodeDescriptor) {
        chooseCalls += 1
    }

    func prepareUltraFiles(for episode: TranscriptEpisodeDescriptor) async {
        prepareCalls += 1
    }

    func ultraTranscriptMayExist(for episode: TranscriptEpisodeDescriptor) -> Bool { true }

    func ultraMeasuredDuration(for episode: TranscriptEpisodeDescriptor) -> Int? { 3600 }
}

/// Every URL a publisher loader was asked for.
@MainActor
final class FetchedURLs {
    private(set) var urls: [String] = []
    func record(_ url: String) { urls.append(url) }
}

/// The translation store as the export sees it. It answers a record for the kind and language it holds and records every
/// question, so a test can prove which kinds and languages were asked for.
@MainActor
final class FakeTranslationReader: EpisodeNoteTranslationReading {
    struct Question: Hashable {
        let kind: TranslationKind
        let lang: String
    }

    /// Keyed by kind and language.
    var held: [Question: TranslationRecord] = [:]
    private(set) var questions: [Question] = []

    func exportRecord(for ref: TranslationEpisodeRef, kind: TranslationKind, lang: String) async -> StoredTranslation? {
        let question = Question(kind: kind, lang: lang)
        questions.append(question)
        return held[question].map { StoredTranslation(record: $0, binding: nil, dirty: false) }
    }
}

// MARK: - Tests

@MainActor
final class EpisodeExportSourcesTests: XCTestCase {
    private typealias Fixtures = EpisodeExportFixtures

    private var container: ModelContainer!
    private var service: AnnotationService!

    override func setUp() async throws {
        try await super.setUp()
        container = try ModelContainer(for: Schema([Annotation.self]),
                                       configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        service = AnnotationService(modelContext: container.mainContext)
    }

    override func tearDown() async throws {
        service = nil
        container = nil
        try await super.tearDown()
    }

    private func makeSources(ultra: FakeUltraReader? = nil, feed: FakeFeedChapters = FakeFeedChapters(),
                             playing: [String: [Chapter]] = [:], presentation: (any TranscriptPresentationProviding)? = nil,
                             transcript: Transcript? = nil) -> LiveEpisodeNoteSources {
        LiveEpisodeNoteSources(annotations: service, ultra: ultra, feedChapters: feed,
                               playingChapters: { playing[$0] ?? [] }, presentation: presentation,
                               publisherLoader: { _, _ in transcript })
    }

    private func subject(transcriptUrl: String? = nil) -> EpisodeNoteSubject {
        let episode = Fixtures.episode()
        episode.transcriptUrl = transcriptUrl
        return EpisodeNoteSubject(episode: episode)
    }

    // MARK: Notes: matched by audio URL

    func test_notes_areMatchedByAudioUrl_sortedByPositionThenCreation_withoutDeletedOnes() throws {
        let audio = Fixtures.audioUrl
        func add(_ audio: String, guid: String?, at seconds: Double, _ text: String, chapter: String? = nil,
                 quote: String? = nil, tags: [String] = [], created: TimeInterval) throws -> Annotation {
            let annotation = try XCTUnwrap(service.createAnnotation(
                episodeUrl: audio, podcastUrl: Fixtures.feedUrl, episodeGuid: guid, timestampSec: seconds, noteText: text,
                chapterTitle: chapter, transcriptText: quote, tags: tags))
            annotation.createdAt = Date(timeIntervalSince1970: created)
            return annotation
        }
        _ = try add(audio, guid: nil, at: 60, "later", created: 10)
        _ = try add(audio, guid: "a-different-guid", at: 12.5, "tie, created second", created: 30)
        _ = try add(audio, guid: "hf-0042", at: 12.5, "tie, created first", chapter: "Polls", quote: "the highlighted line", tags: ["ai"], created: 20)
        _ = try add(audio, guid: nil, at: 5, "", created: 40)
        _ = try add("https://cdn.example.com/other-episode.mp3", guid: "hf-0042", at: 1, "another episode, same guid", created: 1)
        let deleted = try add(audio, guid: nil, at: 2, "deleted", created: 2)
        XCTAssertTrue(service.deleteAnnotation(id: deleted.annotationId), "precondition: the note is soft-deleted")

        let notes = makeSources().notes(forAudioUrl: audio)

        XCTAssertEqual(notes.map(\.text), ["", "tie, created first", "tie, created second", "later"],
                       "by audio URL (any guid), by position then creation time, never a deleted note or another episode's")
        let first = try XCTUnwrap(notes.first { $0.text == "tie, created first" })
        XCTAssertEqual(first.chapter, "Polls")
        XCTAssertEqual(first.quote, "the highlighted line")
        XCTAssertEqual(first.tags, ["ai"])
        let bookmark = try XCTUnwrap(notes.first { $0.text.isEmpty })
        XCTAssertNil(bookmark.chapter, "no chapter recorded")
        XCTAssertNil(bookmark.quote)
    }

    func test_notes_withNoAudioUrl_areEmpty() {
        XCTAssertTrue(makeSources().notes(forAudioUrl: nil).isEmpty)
        XCTAssertTrue(makeSources().notes(forAudioUrl: "").isEmpty)
    }

    func test_notes_mapping_clampsAnUnusablePosition_andBlanksBecomeNil() throws {
        let wild = Annotation(episodeUrl: "u", podcastUrl: "p", timestampSec: .nan, noteText: "n", chapterTitle: "  ", transcriptText: "")
        let negative = Annotation(episodeUrl: "u", podcastUrl: "p", timestampSec: -4, noteText: "m")
        let notes = LiveEpisodeNoteSources.notes(from: [wild, negative])
        XCTAssertEqual(notes.map(\.seconds), [0, 0])
        let blanks = try XCTUnwrap(notes.first { $0.text == "n" })
        XCTAssertNil(blanks.chapter)
        XCTAssertNil(blanks.quote)
    }

    // MARK: Plan

    func test_loadPlan_table() {
        let ultraOn = FakeUltraReader()
        let ultraOff = FakeUltraReader()
        ultraOff.isEnabled = false
        let rows: [(name: String, sources: LiveEpisodeNoteSources, subject: EpisodeNoteSubject, plan: EpisodeNoteLoadPlan)] = [
            ("Ultra on, description, publisher transcript", makeSources(ultra: ultraOn), subject(transcriptUrl: "https://example.com/t.vtt"),
             EpisodeNoteLoadPlan(ultra: true, chapters: true, transcript: true)),
            ("Ultra store disabled", makeSources(ultra: ultraOff), subject(transcriptUrl: "https://example.com/t.vtt"),
             EpisodeNoteLoadPlan(ultra: false, chapters: true, transcript: true)),
            ("no Ultra store at all", makeSources(), subject(transcriptUrl: "https://example.com/t.vtt"),
             EpisodeNoteLoadPlan(ultra: false, chapters: true, transcript: true)),
            ("no transcript URL and no generator", makeSources(ultra: ultraOn), subject(),
             EpisodeNoteLoadPlan(ultra: true, chapters: true, transcript: false)),
            ("Ultra on, but the episode has no Ultra subject", makeSources(ultra: ultraOn),
             EpisodeNoteSubject(episode: Fixtures.episode(audioUrl: nil)),
             EpisodeNoteLoadPlan(ultra: false, chapters: true, transcript: false)),
        ]
        for row in rows {
            XCTAssertEqual(row.sources.loadPlan(for: row.subject), row.plan, row.name)
        }

        // A bootstrapping composition stands for a generator on its way only where one is expected: on iOS without a
        // generator, an episode with no transcript link plans no transcript section, as before the composition existed there.
        for (expectsGenerator, bootstrapping, planned) in [(false, true, false), (true, true, true), (false, false, false), (true, false, false)] {
            let presentation = FakeExportPresentation()
            presentation.expectsGenerator = expectsGenerator
            presentation.isBootstrapping = bootstrapping
            XCTAssertEqual(makeSources(presentation: presentation).loadPlan(for: subject()).transcript, planned,
                           "expectsGenerator \(expectsGenerator), bootstrapping \(bootstrapping)")
        }

        let bare = Fixtures.episode(description: nil)
        XCTAssertFalse(makeSources().loadPlan(for: EpisodeNoteSubject(episode: bare)).chapters,
                       "no chapter URL, no inline chapters and no description: nothing to parse")
        XCTAssertTrue(makeSources(playing: ["hf-0042": [Chapter(startTime: 0, title: "Embedded")]])
            .loadPlan(for: EpisodeNoteSubject(episode: bare)).chapters, "the playing episode's chapters count")
    }

    // MARK: Ultra

    private func ultraState(_ state: UltraState, generation: Int? = nil, summary: String? = nil, keyPoints: [String]? = nil,
                            moments: [UltraMoment]? = nil, topics: [UltraTopic]? = nil, transcriptUrl: String? = nil) -> UltraEpisodeState {
        UltraEpisodeState(guid: "hf-0042", enclosureUrl: Fixtures.audioUrl, state: state, stage: nil, delayed: nil,
                          estimatedCredits: nil, reason: nil, generation: generation, language: nil, measuredDurationSec: nil,
                          contentLength: nil, summary: summary, keyPoints: keyPoints, moments: moments, transcriptUrl: transcriptUrl,
                          chaptersUrl: nil, charged: nil, cacheHit: nil, topics: topics)
    }

    func test_ultraResult_isIncludedOnlyWhenReadyWithAGeneration() {
        let rows: [(name: String, state: UltraEpisodeState, included: Bool)] = [
            ("ready with results", ultraState(.ready, generation: 1, summary: "S"), true),
            ("ready, list form (no generation)", ultraState(.ready, summary: "S"), false),
            ("processing", ultraState(.processing, generation: 1, summary: "S"), false),
            ("available (never unlocked)", ultraState(.available), false),
            ("failed", ultraState(.failed, generation: 1), false),
            ("unknown word", ultraState(.unknown("novel"), generation: 1), false),
        ]
        for row in rows {
            XCTAssertEqual(LiveEpisodeNoteSources.ultraResult(from: row.state) != nil, row.included, row.name)
        }
    }

    /// The export learns that Ultra holds a transcript from the state it already reads, and never opens the file.
    func test_ultraResult_saysWhetherUltraHoldsATranscriptFile() throws {
        let rows: [(why: String, transcriptUrl: String?, expected: Bool)] = [
            ("a transcript file", "https://cdn.yourpods.app/transcripts/x.json", true),
            ("no transcript file", nil, false),
            ("EDGE: an empty address is no file, as the store reads it", "", false),
        ]
        for row in rows {
            let result = try XCTUnwrap(LiveEpisodeNoteSources.ultraResult(from: ultraState(.ready, generation: 1, transcriptUrl: row.transcriptUrl)), row.why)
            XCTAssertEqual(result.hasTranscript, row.expected, row.why)
        }
    }

    func test_ultraResult_mapsSummaryKeyPointsTopicsAndMoments() throws {
        let moments = [UltraMoment(id: "m1", startSec: 12, endSec: 40, title: "A moment", quote: "q"),
                       UltraMoment(id: "m2", startSec: -3, endSec: 9, title: "Odd", quote: nil)]
        let topics = [UltraTopic(id: "t1", title: "Polling", summary: "About polls.",
                                 parts: [UltraPart(startSec: 10, endSec: 20), UltraPart(startSec: 30, endSec: 44)], totalSec: 24, played: false),
                      UltraTopic(id: "t2", title: "Ads", summary: nil, parts: [UltraPart(startSec: 50, endSec: 60)], totalSec: 10, played: true)]
        let result = try XCTUnwrap(LiveEpisodeNoteSources.ultraResult(from: ultraState(
            .ready, generation: 2, summary: " A summary. ", keyPoints: ["One", "  ", "Two", ""], moments: moments, topics: topics)))

        XCTAssertEqual(result.summary, "A summary.")
        XCTAssertEqual(result.keyPoints, ["One", "Two"], "blank key points are dropped")
        XCTAssertEqual(result.moments, [EpisodeNoteContent.Moment(start: 12, title: "A moment", quote: "q"),
                                        EpisodeNoteContent.Moment(start: 0, title: "Odd", quote: nil)])
        XCTAssertEqual(result.topics.map(\.title), ["Polling", "Ads"], "the server's order")
        let polling = try XCTUnwrap(result.topics.first { $0.title == "Polling" })
        let ads = try XCTUnwrap(result.topics.first { $0.title == "Ads" })
        XCTAssertEqual(polling.summary, "About polls.")
        XCTAssertNil(ads.summary)
        XCTAssertEqual(polling.parts.map(\.start), [10, 30])
        XCTAssertEqual(polling.parts.map(\.end), [20, 44])

        let bare = try XCTUnwrap(LiveEpisodeNoteSources.ultraResult(from: ultraState(.ready, generation: 1)))
        XCTAssertNil(bare.summary)
        XCTAssertTrue(bare.keyPoints.isEmpty && bare.topics.isEmpty && bare.moments.isEmpty)
    }

    func test_ultra_offWhenNoStoreDisabledOrNoSubject() async {
        let disabled = FakeUltraReader()
        disabled.isEnabled = false
        disabled.held = ultraState(.ready, generation: 1, summary: "S")
        let noSubject = Fixtures.episode(audioUrl: nil)

        let withoutStore = await makeSources().ultra(for: subject())
        let withDisabledStore = await makeSources(ultra: disabled).ultra(for: subject())
        let withoutSubject = await makeSources(ultra: FakeUltraReader()).ultra(for: EpisodeNoteSubject(episode: noSubject))

        XCTAssertEqual(withoutStore, .off)
        XCTAssertEqual(withDisabledStore, .off)
        XCTAssertEqual(withoutSubject, .off)
        XCTAssertTrue(disabled.calls.isEmpty, "a disabled store is not asked anything")
    }

    func test_ultra_heldResultsAreUsedWithoutAReadEvenOffline() async {
        let reader = FakeUltraReader()
        reader.isConnected = false
        reader.held = ultraState(.ready, generation: 1, summary: "Held summary")

        let outcome = await makeSources(ultra: reader).ultra(for: subject())

        guard case .ready(let result) = outcome else { return XCTFail("held results must export offline, got \(outcome)") }
        XCTAssertEqual(result.summary, "Held summary")
        XCTAssertEqual(reader.calls, ["held"], "nothing is read when the results are already held")
    }

    func test_ultra_notHeldAndOffline_isOffline_whenTheStoreReportsItReady_andReadsNothing() async {
        let reader = FakeUltraReader()
        reader.isConnected = false
        reader.held = ultraState(.ready, summary: "list form only")  // ready, but without results

        let outcome = await makeSources(ultra: reader).ultra(for: subject())

        XCTAssertEqual(outcome, .offline)
        XCTAssertEqual(reader.calls, ["held", "ready"], "no read of any kind is attempted offline")
    }

    func test_ultra_notHeldAndOffline_isNone_whenTheStoreDoesNotKnowItReady() async {
        let reader = FakeUltraReader()
        reader.isConnected = false
        reader.isReportedReady = false

        let outcome = await makeSources(ultra: reader).ultra(for: subject())

        XCTAssertEqual(outcome, .none, "no disabled Ultra rows for an episode with nothing known about it")
        XCTAssertEqual(reader.calls, ["held", "ready"])
    }

    func test_ultra_online_readsThePodcastsStatesFirst_thenTheEpisode_inTheSheetsOrder() async {
        let reader = FakeUltraReader()
        reader.isReportedReady = false          // nothing known yet: only the podcast's read can say
        reader.readyAfterFeedRead = true
        reader.heldAfterLoad = ultraState(.ready, generation: 3, summary: "Loaded summary")

        let outcome = await makeSources(ultra: reader).ultra(for: subject())

        guard case .ready(let result) = outcome else { return XCTFail("expected ready, got \(outcome)") }
        XCTAssertEqual(result.summary, "Loaded summary")
        XCTAssertEqual(reader.calls, ["held", "feed", "ready", "load", "held"],
                       "the feed read comes before the episode read, as in EpisodeDetailSheet.loadUltraResults; nothing else is called")
    }

    func test_ultra_online_withTheEpisodeAlreadyKnownReady_stillReadsTheFeedFirst() async {
        let reader = FakeUltraReader()
        reader.heldAfterLoad = ultraState(.ready, generation: 3, summary: "Loaded summary")

        _ = await makeSources(ultra: reader).ultra(for: subject())

        XCTAssertEqual(reader.calls, ["held", "feed", "ready", "load", "held"], "the sheet reads the feed fresh at every open")
    }

    func test_ultra_readThatFindsNoResults_isNone() async {
        let reader = FakeUltraReader()
        reader.heldAfterLoad = ultraState(.available)

        let outcome = await makeSources(ultra: reader).ultra(for: subject())

        XCTAssertEqual(outcome, .none)
        XCTAssertEqual(reader.calls, ["held", "feed", "ready", "load", "held"])
    }

    func test_ultra_anEpisodeTheFeedReadDoesNotReportReady_isNeverReadIndividually() async {
        let reader = FakeUltraReader()
        reader.isReportedReady = false
        reader.heldAfterLoad = ultraState(.ready, generation: 1, summary: "must never be read")

        let outcome = await makeSources(ultra: reader).ultra(for: subject())

        XCTAssertEqual(outcome, .none)
        XCTAssertEqual(reader.calls, ["held", "feed", "ready"],
                       "after the podcast's read the episode is still not ready, so nothing else goes out")
    }

    // MARK: Chapters

    func test_chapters_playingEpisodeUsesTheCoordinatorsChapters_andNeverTouchesTheFeed() async {
        let feed = FakeFeedChapters(result: [Chapter(startTime: 0, title: "Feed")])
        let sources = makeSources(feed: feed, playing: ["hf-0042": [Chapter(startTime: 0, title: "Embedded")]])

        let chapters = await sources.chapters(for: subject())

        XCTAssertEqual(chapters.map(\.title), ["Embedded"])
        let requests = await feed.requests
        XCTAssertTrue(requests.isEmpty, "embedded chapters win and the feed is not asked")
    }

    func test_chapters_otherEpisodesUseTheFeedChain_withTheEpisodesOwnFields() async {
        let feed = FakeFeedChapters(result: [Chapter(startTime: 300, title: "Second"), Chapter(startTime: 0, title: "First")])
        let episode = Fixtures.episode(description: "0:00 Intro")
        episode.chaptersUrl = "https://example.com/chapters.json"
        episode.chaptersJSON = "[]"
        let sources = makeSources(feed: feed, playing: ["some-other-guid": [Chapter(startTime: 0, title: "Embedded")]])

        let chapters = await sources.chapters(for: EpisodeNoteSubject(episode: episode))

        XCTAssertEqual(chapters.map(\.title), ["First", "Second"], "sorted by start")
        let requests = await feed.requests
        XCTAssertEqual(requests, [FakeFeedChapters.Request(chaptersUrl: "https://example.com/chapters.json",
                                                           chaptersJSON: "[]", description: "0:00 Intro")])
    }

    func test_chapters_mapping_dropsHiddenAndUntitled_keepsOnlyHttpLinks() {
        let mapped = LiveEpisodeNoteSources.chapters(from: [
            Chapter(startTime: 60, title: "Sponsor", url: "https://sponsor.example"),
            Chapter(startTime: 0, title: "Intro", url: "javascript:alert(1)"),
            Chapter(startTime: 30, title: "Art only", isHidden: true),
            Chapter(startTime: 45, title: "   "),
            Chapter(startTime: .nan, title: "Broken"),
            Chapter(startTime: -5, title: "Early"),
        ])
        XCTAssertEqual(mapped.map(\.title), ["Intro", "Early", "Sponsor"], "by start, then feed order")
        XCTAssertEqual(mapped.map(\.start), [0, 0, 60], "a negative start reads as 0")
        XCTAssertEqual(mapped.map(\.url), [nil, nil, "https://sponsor.example"])
    }

    // MARK: Transcript

    private func publisherTranscript() -> Transcript {
        Transcript(items: [TranscriptItem(text: "Hello.", start: 0, duration: 4, speaker: "Kara"),
                           TranscriptItem(text: "Welcome.", start: 4, duration: 3, speaker: "  ")],
                   type: "text/vtt")
    }

    func test_transcript_publisherOnly_offersItAsThePreferredSource_andMapsCuesWithSpeakers() async {
        let sources = makeSources(transcript: publisherTranscript())
        let subject = subject(transcriptUrl: "https://example.com/t.vtt")

        let offer = await sources.transcriptSources(for: subject)
        let cues = await sources.transcriptCues(for: subject, source: .publisher)

        XCTAssertEqual(offer, .available(sources: [.publisher], preferred: .publisher))
        XCTAssertEqual(cues, [EpisodeNoteCue(start: 0, duration: 4, text: "Hello.", speaker: "Kara"),
                              EpisodeNoteCue(start: 4, duration: 3, text: "Welcome.", speaker: nil)])
    }

    func test_transcript_namedByTheFeedButUnreadable_isFailed_andWithoutAUrl_isNone() async {
        let failing = makeSources(transcript: nil)
        let withUrl = await failing.transcriptSources(for: subject(transcriptUrl: "https://example.com/t.vtt"))
        let withoutUrl = await failing.transcriptSources(for: subject())
        XCTAssertEqual(withUrl, .failed)
        XCTAssertEqual(withoutUrl, .none)
    }

    func test_transcriptCues_ofASourceThatIsNotThere_areNil() async {
        let sources = makeSources(transcript: publisherTranscript())
        let subject = subject(transcriptUrl: "https://example.com/t.vtt")
        _ = await sources.transcriptSources(for: subject)

        let device = await sources.transcriptCues(for: subject, source: .device)
        let ultra = await sources.transcriptCues(for: subject, source: .ultra)

        XCTAssertNil(device, "no generated transcript exists, so the fallback publisher text must not be passed off as one")
        XCTAssertNil(ultra, "the export never takes the Ultra transcript")
    }

    func test_sourceMapping_roundTrips_andUltraMapsToNothing() {
        let readerSources: [(note: EpisodeNoteTranscriptSource, reader: TranscriptReaderSource?)] = [
            (.publisher, .publisher), (.device, .generatedOnThisMac), (.ultra, nil),
        ]
        for row in readerSources {
            XCTAssertEqual(LiveEpisodeNoteSources.readerSource(for: row.note), row.reader, "\(row.note)")
        }
        let noteSources: [(reader: TranscriptReaderSource, note: EpisodeNoteTranscriptSource?)] = [
            (.publisher, .publisher), (.generatedOnThisMac, .device), (.ultra, nil),
        ]
        for row in noteSources {
            XCTAssertEqual(LiveEpisodeNoteSources.noteSource(for: row.reader), row.note, "\(row.reader)")
        }
    }

    // MARK: The export never takes the Ultra transcript

    func test_exportInputs_dropTheUltraURL_keepTheReadersChoices_andAPickWins() {
        let url = "https://cdn.yourpods.app/t/x.json"
        let reader = TranscriptSourceInputs(episodeChoice: .ultra, podcastOverride: "publisher", global: "ultra", ultraURL: url)
        let rows: [(name: String, reader: TranscriptSourceInputs?, preferGenerated: Bool, choice: UltraSource?,
                    expected: TranscriptSourceInputs)] = [
            ("the reader's choices, no URL", reader, false, nil,
             TranscriptSourceInputs(episodeChoice: .ultra, podcastOverride: "publisher", global: "ultra", ultraURL: nil)),
            ("a pick replaces the one-off choice", reader, false, .publisher,
             TranscriptSourceInputs(episodeChoice: .publisher, podcastOverride: "publisher", global: "ultra", ultraURL: nil)),
            ("no reader, Prefer Generated on", nil, true, nil,
             TranscriptSourceInputs(episodeChoice: nil, podcastOverride: nil, global: "mine", ultraURL: nil)),
            ("no reader, Prefer Generated off", nil, false, nil,
             TranscriptSourceInputs(episodeChoice: nil, podcastOverride: nil, global: nil, ultraURL: nil)),
        ]
        for row in rows {
            let inputs = LiveEpisodeNoteSources.exportInputs(row.reader, preferGenerated: row.preferGenerated, choice: row.choice)
            XCTAssertEqual(inputs, row.expected, row.name)
            XCTAssertNil(inputs.ultraURL, "\(row.name): the export has no Ultra file URL, ever")
        }
    }

    func test_transcript_whenTheReaderWouldOpenUltra_exportsThePublishers_orNone() async throws {
        let presentation = FakeExportPresentation()
        let ultraUUID = UUID().uuidString
        let held = UltraEpisodeState(
            guid: "hf-0042", enclosureUrl: Fixtures.audioUrl, state: .ready, stage: nil, delayed: nil, estimatedCredits: nil,
            reason: nil, generation: 4, language: nil, measuredDurationSec: nil, contentLength: nil, summary: "Ultra summary",
            keyPoints: nil, moments: nil, transcriptUrl: "https://cdn.yourpods.app/transcripts/\(ultraUUID).json",
            chaptersUrl: "https://cdn.yourpods.app/chapters/\(ultraUUID).json", charged: nil, cacheHit: nil, topics: nil)
        let reader = FakeUltraReader()
        reader.held = held
        let feed = FakeFeedChapters()
        let fetched = FetchedURLs()
        let sources = LiveEpisodeNoteSources(
            annotations: service, ultra: reader, feedChapters: feed, playingChapters: { _ in [] }, presentation: presentation,
            publisherLoader: { url, _ in
                fetched.record(url)
                return self.publisherTranscript()
            })

        // Row (a): the feed names a publisher transcript, the reader would open Ultra's.
        let withPublisher = subject(transcriptUrl: "https://example.com/t.vtt")
        let offer = await sources.transcriptSources(for: withPublisher)
        let cues = await sources.transcriptCues(for: withPublisher, source: .publisher)
        let ultra = await sources.ultra(for: withPublisher)
        let chapters = await sources.chapters(for: withPublisher)

        XCTAssertEqual(offer, .available(sources: [.publisher], preferred: .publisher))
        XCTAssertEqual(cues?.map(\.text), ["Hello.", "Welcome."], "the publisher's cues, never Ultra's")
        guard case .ready(let result) = ultra else { return XCTFail("Ultra's summary still exports, got \(ultra)") }
        XCTAssertEqual(result.summary, "Ultra summary")
        XCTAssertTrue(chapters.isEmpty)
        let feedRequests = await feed.requests
        XCTAssertEqual(fetched.urls, ["https://example.com/t.vtt"], "only the publisher's URL was fetched")
        XCTAssertFalse(fetched.urls.contains { $0.contains("cdn.yourpods.app") }, "no Ultra transcript file")
        XCTAssertFalse(feedRequests.contains { $0.chaptersUrl?.contains("cdn.yourpods.app") == true }, "no Ultra chapters file")
        XCTAssertEqual([presentation.prepareCalls, presentation.chooseCalls], [0, 0],
                       "the export never reads Ultra's files and never records a pick")
        // The loads did ask the reader for its inputs (`exportInputs(nil, …)` would pass every check above while losing
        // the Mac's podcast override and the one-off pick), and what they were handed has no Ultra file.
        XCTAssertGreaterThanOrEqual(presentation.inputsCalls, 1, "the export builds its inputs from the reader's")
        let loadedInputs = try XCTUnwrap(sources.transcriptAccess.currentKey?.inputs, "the load carried the export's inputs")
        XCTAssertNil(loadedInputs.ultraURL, "the inputs the access resolved with have no Ultra file URL")
        XCTAssertEqual(loadedInputs.global, "ultra", "and keep the reader's own choice, so the Mac's override still applies")

        // Row (b): no publisher URL. Ultra's transcript is not a fallback.
        let withoutPublisher = subject()
        XCTAssertFalse(sources.loadPlan(for: withoutPublisher).transcript, "no URL and no generator: no transcript row is planned")
        let noOffer = await sources.transcriptSources(for: withoutPublisher)
        let noCues = await sources.transcriptCues(for: withoutPublisher, source: .ultra)
        XCTAssertEqual(noOffer, .none)
        XCTAssertNil(noCues)
        XCTAssertEqual(fetched.urls, ["https://example.com/t.vtt"])
        XCTAssertEqual([presentation.prepareCalls, presentation.chooseCalls], [0, 0])
    }

    // MARK: Notes quote a translated line verbatim (Review Focus 4)

    func test_notes_quoteATranslatedLineVerbatim() throws {
        _ = try XCTUnwrap(service.createAnnotation(
            episodeUrl: Fixtures.audioUrl, podcastUrl: Fixtures.feedUrl, episodeGuid: "hf-0042", timestampSec: 12,
            noteText: "Gut.", transcriptText: "  Das ist der übersetzte Satz.  "))

        let notes = makeSources().notes(forAudioUrl: Fixtures.audioUrl)

        XCTAssertEqual(notes.first?.quote, "Das ist der übersetzte Satz.", "trimmed by the export set only")
        var content = EpisodeNoteContent.hardFork
        content.notes = notes
        let note = EpisodeNoteBuilder.build(content, sections: [.myNotes], wording: .english, linkBase: .app,
                                            exportedOn: Date(timeIntervalSince1970: 1_792_290_600), timeZone: try XCTUnwrap(TimeZone(identifier: "UTC")))
        XCTAssertTrue(note.components(separatedBy: "\n").contains("  > \"Das ist der übersetzte Satz.\""),
                      "the quoted line reaches the note as the listener's transcript line, untranslated")
    }

    // MARK: Translations

    /// The list the note exports, and the source hash a record translated from exactly that list carries. The literal is
    /// `printf '0\tIntro\n75\tPolls' | shasum -a 256`.
    private static let exportedChapters = [EpisodeNoteContent.Chapter(start: 0, title: "Intro", url: nil),
                                           EpisodeNoteContent.Chapter(start: 75, title: "Polls", url: "https://example.com/p")]
    private static let exportedChaptersHash = "a187cda67b1647effcc284a11d696f056a29165a88e00d837002c04e6aae170e"
    private static let matchingSource = TranslationSourceHashes(chapters: exportedChaptersHash)

    private func translationRecord(lang: String = "de", kind: TranslationKind = .translation, origin: String? = nil,
                                   source: TranslationSourceHashes? = EpisodeExportSourcesTests.matchingSource,
                                   text: TranslationText?) -> TranslationRecord {
        TranslationRecord(feedUrl: Fixtures.feedUrl, guid: "hf-0042", enclosureUrl: Fixtures.audioUrl, kind: kind, lang: lang,
                          origin: origin, source: source, text: text)
    }

    private var fullGerman: TranslationText {
        TranslationText(
            title: "Die KI-Wahl",
            descriptionHtml: "<p>Notizen.</p>",
            chapters: [TranslatedChapter(startSec: 0, title: "Einleitung"), TranslatedChapter(startSec: 75, title: "Umfragen")],
            ultra: TranslatedUltraText(
                summary: "Eine Zusammenfassung.", keyPoints: ["Eins", "Zwei"],
                moments: [TranslatedUltraItem(id: "m1", title: "Ein Moment", summary: nil)],
                topics: [TranslatedUltraItem(id: "t1", title: "Umfragen", summary: "Über Umfragen.")]))
    }

    private func makeTranslationSources(reader: FakeTranslationReader?, target: String?, preferred: [String] = ["en"],
                                        ultra: FakeUltraReader? = FakeUltraReader())
        -> LiveEpisodeNoteSources {
        LiveEpisodeNoteSources(annotations: service, ultra: ultra, feedChapters: FakeFeedChapters(), playingChapters: { _ in [] },
                               presentation: nil, publisherLoader: { _, _ in nil }, translations: reader, targetLanguage: { target },
                               preferredLanguages: preferred)
    }

    func test_translations_askOnlyForKindTranslation_inTheChosenLanguage() async {
        let reader = FakeTranslationReader()
        reader.held[.init(kind: .translation, lang: "de")] = translationRecord(text: fullGerman)
        reader.held[.init(kind: .transcript, lang: "de")] = translationRecord(kind: .transcript, text: fullGerman)

        let result = await makeTranslationSources(reader: reader, target: "de").translations(for: subject(), chapters: Self.exportedChapters)

        XCTAssertEqual(reader.questions, [.init(kind: .translation, lang: "de")],
                       "one question: kind .translation, in the listener's language; a transcript record is never asked for")
        XCTAssertEqual(result.map(\.section), [.summary, .topics, .moments, .chapters, .showNotes],
                       "EpisodeNoteSection order, and the title is not a section")
        XCTAssertTrue(result.allSatisfy { $0.languageCode == "de" && $0.cues == nil && $0.text != nil })
    }

    /// The language is the one the episode page shows: `TranslationLanguage.target(chosen:preferred:)`. An unset, blank,
    /// unparseable or unoffered pick falls to the device's first offered language, so there is always one.
    func test_translations_targetLanguage_table() async {
        let table: [(raw: String?, asks: String)] = [
            ("de", "de"), ("fr", "fr"), ("de-DE", "de"), ("  ES  ", "es"), ("nl_NL", "nl"),
            (nil, "fr"), ("", "fr"), ("   ", "fr"), ("pt", "fr"), ("1", "fr"), ("not a tag", "fr"),
        ]
        for row in table {
            let reader = FakeTranslationReader()
            let result = await makeTranslationSources(reader: reader, target: row.raw, preferred: ["fr-FR"]).translations(for: subject(), chapters: Self.exportedChapters)
            XCTAssertEqual(reader.questions, [.init(kind: .translation, lang: row.asks)], "target \(String(describing: row.raw))")
            XCTAssertTrue(result.isEmpty, "nothing held, so nothing exported")
        }
    }

    func test_translations_whenTheListenerNeverChose_readTheDeviceLanguage() async {
        let reader = FakeTranslationReader()
        reader.held[.init(kind: .translation, lang: "fr")] = translationRecord(lang: "fr", text: fullGerman)

        let result = await makeTranslationSources(reader: reader, target: nil, preferred: ["fr-FR", "en-US"]).translations(for: subject(), chapters: Self.exportedChapters)

        XCTAssertEqual(result.map(\.section), [.summary, .topics, .moments, .chapters, .showNotes],
                       "what the episode page shows for an unset language is what the export carries")
        XCTAssertTrue(result.allSatisfy { $0.languageCode == "fr" })
    }

    func test_translations_noLibrary_orNoEpisodeIdentity_exportNothingAndAskNothing() async {
        let reader = FakeTranslationReader()
        reader.held[.init(kind: .translation, lang: "de")] = translationRecord(text: fullGerman)
        let noLibrary = await makeTranslationSources(reader: nil, target: "de").translations(for: subject(), chapters: Self.exportedChapters)
        let noIdentity = await makeTranslationSources(reader: reader, target: "de")
            .translations(for: EpisodeNoteSubject(episode: Fixtures.episode(audioUrl: nil)), chapters: Self.exportedChapters)
        XCTAssertTrue(noLibrary.isEmpty)
        XCTAssertTrue(noIdentity.isEmpty)
        XCTAssertTrue(reader.questions.isEmpty, "an episode the store cannot file is not asked about")
    }

    /// Contract pin (no mutation can fail it: there is no freshness code to break). "May be out
    /// of date" is advisory by design, so the overlay's out-of-date check is not used here.
    func test_translations_includeAStoredTranslation_whetherOrNotItIsOutOfDate() async {
        let reader = FakeTranslationReader()
        let stale = TranslationSourceHashes(title: "not-the-current-hash", description: "nor-this", chapters: Self.exportedChaptersHash, ultraGeneration: 0)
        reader.held[.init(kind: .translation, lang: "de")] = translationRecord(source: stale, text: fullGerman)

        let result = await makeTranslationSources(reader: reader, target: "de").translations(for: subject(), chapters: Self.exportedChapters)

        XCTAssertEqual(result.count, 5, "a stale translation is included, like a current one")
    }

    func test_translations_ultraSections_needTheEnabledStoreAndAnUltraSubject() async {
        let off = FakeUltraReader()
        off.isEnabled = false
        let table: [(name: String, ultra: FakeUltraReader?, sections: [EpisodeNoteSection])] = [
            ("Ultra enabled", FakeUltraReader(), [.summary, .topics, .moments, .chapters, .showNotes]),
            ("Ultra store disabled", off, [.chapters, .showNotes]),
            ("no Ultra store", nil, [.chapters, .showNotes]),
        ]
        for row in table {
            let reader = FakeTranslationReader()
            reader.held[.init(kind: .translation, lang: "de")] = translationRecord(text: fullGerman)
            let result = await makeTranslationSources(reader: reader, target: "de", ultra: row.ultra).translations(for: subject(), chapters: Self.exportedChapters)
            XCTAssertEqual(result.map(\.section), row.sections, row.name)
            XCTAssertTrue(off.calls.isEmpty && (row.ultra?.calls.isEmpty ?? true), "\(row.name): the Ultra store is never read for this")
        }
    }

    func test_translations_neverIncludeAnUltraTranscriptsTranslation() async {
        // The live source asks for kind .translation only (the first test pins it); this pins what the mapper does with a
        // transcript-kind record that reaches it anyway, whatever its origin.
        let cues = [TranslationCue(start: 1, duration: 2, text: "Hallo.")]
        for origin in ["ultra", nil, "publisher", "mine"] as [String?] {
            var record = translationRecord(kind: .transcript, origin: origin, text: fullGerman)
            record.cues = cues
            XCTAssertTrue(LiveEpisodeNoteSources.translations(from: record, includeUltra: true, chapters: Self.exportedChapters).isEmpty,
                          "a transcript-kind record (origin \(String(describing: origin))) yields no Translation")
        }
        let reader = FakeTranslationReader()
        reader.held[.init(kind: .transcript, lang: "de")] = translationRecord(kind: .transcript, origin: "ultra", text: fullGerman)
        let result = await makeTranslationSources(reader: reader, target: "de").translations(for: subject(), chapters: Self.exportedChapters)
        XCTAssertTrue(result.isEmpty, "an Ultra transcript translation is unreachable")
        XCTAssertFalse(result.contains { $0.section == .transcript })
    }

    // MARK: Translations: the chapters gate

    func test_chaptersHash_isTheTranslationRecordsHash() {
        let translated = EpisodeTextSource(title: "t", descriptionHtml: nil,
                                           chapters: [TranslatedChapter(startSec: 0, title: "Intro"), TranslatedChapter(startSec: 75, title: "Polls")],
                                           ultra: nil, sourceLanguage: nil)
        XCTAssertEqual(translated.hashes.chapters, Self.exportedChaptersHash, "the literal is the hash the translation records carry for this list")
    }

    func test_chaptersGate_table() {
        let other = [EpisodeNoteContent.Chapter(start: 0, title: "Ultra Intro", url: nil),
                     EpisodeNoteContent.Chapter(start: 75, title: "Ultra Polls", url: nil)]
        let otherHash = TranslationHashes.sha256Hex(TranslationHashes.chaptersString(other.map { (startSec: $0.start, title: $0.title) }))
        let table: [(name: String, source: TranslationSourceHashes?, exported: [EpisodeNoteContent.Chapter], emits: Bool)] = [
            ("the hash of the exported list", Self.matchingSource, Self.exportedChapters, true),
            ("an Ultra chapters translation against the publisher list", TranslationSourceHashes(chapters: otherHash), Self.exportedChapters, false),
            ("the publisher list's translation against Ultra's list", Self.matchingSource, other, false),
            ("no source hashes at all", nil, Self.exportedChapters, false),
            ("source hashes without a chapters hash", TranslationSourceHashes(title: "x"), Self.exportedChapters, false),
            ("the chapters load found none or failed", Self.matchingSource, [], false),
            ("a title that differs by a letter", Self.matchingSource,
             [Self.exportedChapters[0], EpisodeNoteContent.Chapter(start: 75, title: "Poll", url: nil)], false),
        ]
        for row in table {
            let result = LiveEpisodeNoteSources.translations(from: translationRecord(source: row.source, text: fullGerman),
                                                             includeUltra: true, chapters: row.exported)
            XCTAssertEqual(result.contains { $0.section == .chapters }, row.emits, row.name)
            XCTAssertEqual(result.map(\.section).filter { $0 != .chapters }, [.summary, .topics, .moments, .showNotes],
                           "\(row.name): the other sections do not depend on the chapters")
        }
    }

    func test_chaptersGate_throughTheLiveRead_omitsWhenTheChaptersLoadIsEmpty() async {
        let reader = FakeTranslationReader()
        reader.held[.init(kind: .translation, lang: "de")] = translationRecord(text: fullGerman)
        let sources = makeTranslationSources(reader: reader, target: "de")

        let withList = await sources.translations(for: subject(), chapters: Self.exportedChapters)
        let withNone = await sources.translations(for: subject(), chapters: [])

        XCTAssertTrue(withList.contains { $0.section == .chapters })
        XCTAssertFalse(withNone.contains { $0.section == .chapters }, "an empty or failed chapters load: no translated chapters")
    }

    // MARK: Translations: the join rule

    private func mapped(_ text: TranslationText, ultra: Bool = true) -> [EpisodeNoteSection: String] {
        let result = LiveEpisodeNoteSources.translations(from: translationRecord(text: text), includeUltra: ultra, chapters: Self.exportedChapters)
        return Dictionary(uniqueKeysWithValues: result.map { ($0.section, $0.text ?? "<nil>") })
    }

    func test_joinRule_showNotes_isTheTrimmedHtmlUnconverted() {
        XCTAssertEqual(mapped(TranslationText(descriptionHtml: "  <p>Hallo <b>Welt</b></p>\n")), [.showNotes: "<p>Hallo <b>Welt</b></p>"])
        XCTAssertEqual(mapped(TranslationText(descriptionHtml: " \n ")), [:], "blank: omitted")
        XCTAssertEqual(mapped(TranslationText(title: "Nur ein Titel")), [:], "the title is not a section")
    }

    func test_joinRule_chapters_isOneTimestampedLinePerChapter_inRecordOrder() {
        let chapters = [TranslatedChapter(startSec: 3725, title: "Fazit"), TranslatedChapter(startSec: 0, title: "Einleitung"),
                        TranslatedChapter(startSec: 10, title: "   "), TranslatedChapter(startSec: 75.9, title: "  Umfragen ")]
        XCTAssertEqual(mapped(TranslationText(chapters: chapters)),
                       [.chapters: "1:02:05 Fazit\n\n0:00 Einleitung\n\n1:15 Umfragen"],
                       "record order, not sorted; EpisodeNoteText.timestamp, no link; a blank title is dropped; joined by a blank line")
        XCTAssertEqual(mapped(TranslationText(chapters: [TranslatedChapter(startSec: 5, title: " ")])), [:])
        XCTAssertEqual(mapped(TranslationText(chapters: [])), [:])
    }

    func test_joinRule_summary_isTheSummaryThenEachKeyPoint() {
        let table: [(name: String, ultra: TranslatedUltraText, expected: String?)] = [
            ("summary and key points", TranslatedUltraText(summary: " Zusammenfassung. ", keyPoints: ["Eins", "  ", "Zwei"]),
             "Zusammenfassung.\n\nEins\n\nZwei"),
            ("key points only", TranslatedUltraText(summary: nil, keyPoints: ["Eins"]), "Eins"),
            ("summary only", TranslatedUltraText(summary: "Nur Text."), "Nur Text."),
            ("blank summary", TranslatedUltraText(summary: "  ", keyPoints: ["Eins"]), "Eins"),
            ("all blank", TranslatedUltraText(summary: " ", keyPoints: [" ", ""]), nil),
        ]
        for row in table {
            XCTAssertEqual(mapped(TranslationText(ultra: row.ultra))[.summary], row.expected, row.name)
        }
    }

    func test_joinRule_topicsAndMoments_areOneParagraphPerItem() {
        func items(_ prefix: String) -> [TranslatedUltraItem] {
            [TranslatedUltraItem(id: "1", title: " \(prefix)Umfragen ", summary: " Über Umfragen. "),
             TranslatedUltraItem(id: "2", title: "\(prefix)Werbung", summary: nil),
             TranslatedUltraItem(id: "3", title: "\(prefix)Leer", summary: "   "),
             TranslatedUltraItem(id: "4", title: "  ", summary: "Ohne Titel")]
        }
        let result = mapped(TranslationText(ultra: TranslatedUltraText(moments: items("M-"), topics: items("T-"))))
        XCTAssertEqual(result[.topics], "T-Umfragen \u{2014} Über Umfragen.\n\nT-Werbung\n\nT-Leer",
                       "title + em dash + summary; title alone when the summary is blank; a blank title is dropped")
        XCTAssertEqual(result[.moments], "M-Umfragen \u{2014} Über Umfragen.\n\nM-Werbung\n\nM-Leer", "moments join the same way, from their own list")
        XCTAssertEqual(mapped(TranslationText(ultra: TranslatedUltraText(moments: [], topics: nil))), [:])
    }

    func test_joinRule_dropsUltraSectionsWhenUltraIsOff_andKeepsTheOthers() {
        XCTAssertEqual(Set(mapped(fullGerman, ultra: false).keys), [.chapters, .showNotes])
        XCTAssertEqual(Set(mapped(fullGerman, ultra: true).keys), [.summary, .topics, .moments, .chapters, .showNotes])
    }

    func test_joinRule_languageCodeIsTheStoredTag_andNoSectionCarriesCues() {
        let result = LiveEpisodeNoteSources.translations(from: translationRecord(lang: "fr", text: fullGerman), includeUltra: true, chapters: Self.exportedChapters)
        XCTAssertEqual(result.map(\.section), [.summary, .topics, .moments, .chapters, .showNotes], "the sections first: allSatisfy is true of nothing")
        XCTAssertTrue(result.allSatisfy { $0.languageCode == "fr" && $0.cues == nil })
    }
}

// YourPodsTests/EpisodeExportGathererTests.swift
import XCTest
@testable import YourPods

// MARK: - Fakes

/// One suspended call that a test releases when it chooses. Opening it before the call arrives answers the call at once.
@MainActor
final class EpisodeExportGate<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Never>?
    private var early: Value?
    private(set) var isWaiting = false

    func wait() async -> Value {
        if let early {
            self.early = nil
            return early
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            isWaiting = true
        }
    }

    func open(_ value: Value) {
        if let continuation {
            self.continuation = nil
            isWaiting = false
            continuation.resume(returning: value)
        } else {
            early = value
        }
    }
}

/// A scripted `EpisodeNoteSources`. Every slow call parks on a gate, and none of them honours cancellation, like the
/// Ultra store's shared read: the gatherer, not the source, must keep a cancelled load from writing.
///
/// The protocol has no unlock requirement, so a gatherer cannot unlock Ultra through it; `EpisodeExportSourceGuardTests`
/// pins the same for the live conformer.
@MainActor
final class FakeEpisodeNoteSources: EpisodeNoteSources {
    struct CuesCall {
        let source: EpisodeNoteTranscriptSource
        let gate: EpisodeExportGate<[EpisodeNoteCue]?>
    }

    var plan = EpisodeNoteLoadPlan(ultra: true, chapters: true, transcript: true)
    var noteList: [EpisodeNoteContent.Note] = []
    let ultraGate = EpisodeExportGate<EpisodeNoteUltraOutcome>()
    let chaptersGate = EpisodeExportGate<[EpisodeNoteContent.Chapter]>()
    let offerGate = EpisodeExportGate<EpisodeNoteTranscriptOffer>()
    /// What `translations(for:)` answers at once: it is a local read with nothing to park on.
    var translationsAnswer: [EpisodeNoteContent.Translation] = []
    /// When set, `translations(for:)` parks on it, so a test can cancel before the answer arrives.
    var translationsGate: EpisodeExportGate<[EpisodeNoteContent.Translation]>?
    private(set) var translationsCalls = 0
    /// The chapter list each `translations(for:chapters:)` call was given.
    private(set) var translationsChapters: [[EpisodeNoteContent.Chapter]] = []
    private(set) var notesRequests: [String?] = []
    private(set) var ultraCalls = 0
    private(set) var chaptersCalls = 0
    private(set) var offerCalls = 0
    private(set) var cuesCalls: [CuesCall] = []

    func notes(forAudioUrl audioUrl: String?) -> [EpisodeNoteContent.Note] {
        notesRequests.append(audioUrl)
        return noteList
    }

    func loadPlan(for subject: EpisodeNoteSubject) -> EpisodeNoteLoadPlan { plan }

    func ultra(for subject: EpisodeNoteSubject) async -> EpisodeNoteUltraOutcome {
        ultraCalls += 1
        return await ultraGate.wait()
    }

    func chapters(for subject: EpisodeNoteSubject) async -> [EpisodeNoteContent.Chapter] {
        chaptersCalls += 1
        return await chaptersGate.wait()
    }

    func transcriptSources(for subject: EpisodeNoteSubject) async -> EpisodeNoteTranscriptOffer {
        offerCalls += 1
        return await offerGate.wait()
    }

    func translations(for subject: EpisodeNoteSubject, chapters: [EpisodeNoteContent.Chapter]) async -> [EpisodeNoteContent.Translation] {
        translationsCalls += 1
        translationsChapters.append(chapters)
        if let translationsGate { return await translationsGate.wait() }
        return translationsAnswer
    }

    func transcriptCues(for subject: EpisodeNoteSubject, source: EpisodeNoteTranscriptSource) async -> [EpisodeNoteCue]? {
        let gate = EpisodeExportGate<[EpisodeNoteCue]?>()
        cuesCalls.append(CuesCall(source: source, gate: gate))
        return await gate.wait()
    }
}

// MARK: - Tests

@MainActor
final class EpisodeExportGathererTests: XCTestCase {
    private typealias Fixtures = EpisodeExportFixtures

    private var sources: FakeEpisodeNoteSources!

    override func setUp() async throws {
        try await super.setUp()
        sources = FakeEpisodeNoteSources()
    }

    override func tearDown() async throws {
        sources = nil
        try await super.tearDown()
    }

    private func makeGatherer(_ episode: Episode? = nil) -> EpisodeNoteGatherer {
        EpisodeNoteGatherer(episode: episode ?? Fixtures.episode(), sources: sources, copy: Fixtures.copy,
                            translationsStartTicked: false, languageName: EpisodeNoteWording.english.languageName)
    }

    /// Polls without sleeping until `condition` holds (every wait here is a main-actor turn, not a clock).
    private func until(_ message: String, _ condition: @MainActor () -> Bool) async {
        var spins = 0
        while !condition(), spins < 5_000 {
            await Task.yield()
            spins += 1
        }
        XCTAssertTrue(condition(), message)
    }

    /// Lets every task already queued on the main actor run to its next suspension, for "nothing changed" assertions.
    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }


    /// The n-th transcript-cues call that reached the fake. Fails the test, rather than trapping, when it has not.
    private func cuesCall(_ index: Int, file: StaticString = #filePath, line: UInt = #line) throws -> FakeEpisodeNoteSources.CuesCall {
        try XCTUnwrap(sources.cuesCalls.indices.contains(index) ? sources.cuesCalls[index] : nil,
                      "cues call \(index) must have reached the fake", file: file, line: line)
    }

    private func startAndWaitForLoads(_ gatherer: EpisodeNoteGatherer) async {
        gatherer.start()
        await until("the three loads must reach the fake") {
            self.sources.ultraGate.isWaiting && self.sources.chaptersGate.isWaiting && self.sources.offerGate.isWaiting
        }
    }

    // MARK: Init: the main-actor parts

    func test_init_fillsMetadataNotesAndShowNotes_beforeStart() {
        sources.noteList = [Fixtures.note(12, "first"), Fixtures.note(60, "second")]
        let gatherer = makeGatherer()

        let content = gatherer.content
        XCTAssertEqual(content.podcastTitle, "Hard Fork")
        XCTAssertEqual(content.episodeTitle, "The AI Election")
        XCTAssertEqual(content.published, Date(timeIntervalSince1970: 1_792_000_000))
        XCTAssertEqual(content.durationSeconds, 3733)
        XCTAssertEqual(content.season, 3)
        XCTAssertEqual(content.episodeNumber, 42)
        XCTAssertEqual(content.link, "https://example.com/episodes/ai-election")
        XCTAssertEqual(content.audio, Fixtures.audioUrl)
        XCTAssertEqual(content.feed, Fixtures.feedUrl)
        XCTAssertEqual(content.guid, "hf-0042")
        XCTAssertEqual(content.cover, "https://cdn.example.com/hf.jpg", "no episode artwork: the podcast's logo")
        XCTAssertEqual(content.showNotesHTML, "<p>Show notes.</p>")
        XCTAssertEqual(content.notes.map(\.text), ["first", "second"])
        XCTAssertTrue(content.translations.isEmpty, "translations are empty until the read answers")

        XCTAssertEqual(gatherer.rows[.myNotes], .ready(detail: "2 notes"))
        XCTAssertEqual(gatherer.rows[.showNotes], .ready(detail: "Show notes"))
        XCTAssertEqual(gatherer.rows[.translations], .empty)
        for section in [EpisodeNoteSection.summary, .topics, .moments, .chapters, .transcript] {
            XCTAssertEqual(gatherer.rows[section], .loading, "\(section) loads after start()")
        }
        XCTAssertEqual(sources.ultraCalls + sources.chaptersCalls + sources.offerCalls, 0, "nothing loads before start()")
    }

    func test_init_readsNotesByAudioUrl_notGuid() {
        _ = makeGatherer()
        XCTAssertEqual(sources.notesRequests, [Fixtures.audioUrl], "server-pulled notes carry no guid, so the audio URL is the key")

        sources = FakeEpisodeNoteSources()
        _ = makeGatherer(Fixtures.episode(audioUrl: nil))
        XCTAssertEqual(sources.notesRequests, [nil], "an episode with no audio address asks with nil, never with the guid")
    }

    func test_init_withNoNotesAndNoShowNotes_hasEmptyRows() {
        let gatherer = makeGatherer(Fixtures.episode(description: "  \n "))
        XCTAssertEqual(gatherer.rows[.myNotes], .empty)
        XCTAssertEqual(gatherer.rows[.showNotes], .empty)
        XCTAssertNil(gatherer.content.showNotesHTML)
    }

    func test_init_metadataRules_table() {
        struct Row {
            let name: String
            let episode: Episode
            let cover: String?
            let link: String?
            let duration: Int?
            let season: Int?
        }
        let rows = [
            Row(name: "episode artwork beats the logo", episode: Fixtures.episode(imageUrl: "https://cdn.example.com/ep.jpg"),
                cover: "https://cdn.example.com/ep.jpg", link: "https://example.com/episodes/ai-election", duration: 3733, season: 3),
            Row(name: "a non-http artwork falls through to the logo", episode: Fixtures.episode(imageUrl: "data:image/png;base64,AAAA"),
                cover: "https://cdn.example.com/hf.jpg", link: "https://example.com/episodes/ai-election", duration: 3733, season: 3),
            Row(name: "no artwork anywhere", episode: Fixtures.episode(logoUrl: nil),
                cover: nil, link: "https://example.com/episodes/ai-election", duration: 3733, season: 3),
            Row(name: "a non-http link is dropped", episode: Fixtures.episode(link: "javascript:alert(1)"),
                cover: "https://cdn.example.com/hf.jpg", link: nil, duration: 3733, season: 3),
            Row(name: "an uppercase scheme is http", episode: Fixtures.episode(link: " HTTPS://example.com/e "),
                cover: "https://cdn.example.com/hf.jpg", link: "HTTPS://example.com/e", duration: 3733, season: 3),
            Row(name: "duration 0 and season 0 are absent", episode: Fixtures.episode(durationSeconds: 0, season: 0),
                cover: "https://cdn.example.com/hf.jpg", link: "https://example.com/episodes/ai-election", duration: nil, season: nil),
            Row(name: "nil duration and season", episode: Fixtures.episode(durationSeconds: nil, season: nil),
                cover: "https://cdn.example.com/hf.jpg", link: "https://example.com/episodes/ai-election", duration: nil, season: nil),
        ]
        for row in rows {
            let content = makeGatherer(row.episode).content
            XCTAssertEqual(content.cover, row.cover, row.name)
            XCTAssertEqual(content.link, row.link, row.name)
            XCTAssertEqual(content.durationSeconds, row.duration, row.name)
            XCTAssertEqual(content.season, row.season, row.name)
        }
    }

    func test_episodeNumber_isAnIntegerTruncatedTowardZero_amendmentA3() {
        let rows: [(number: Double?, expected: Int?)] = [
            (nil, nil), (0, nil), (0.5, nil), (-0.5, nil), (42, 42), (42.5, 42), (42.999, 42), (-3.7, -3),
            (.nan, nil), (.infinity, nil), (-.infinity, nil), (1e30, nil),
        ]
        for row in rows {
            XCTAssertEqual(makeGatherer(Fixtures.episode(number: row.number)).content.episodeNumber, row.expected,
                           "episode number \(String(describing: row.number))")
        }
    }

    // MARK: Rows: each load updates its own row

    func test_rows_transitionIndependently_asEachLoadFinishes() async throws {
        let gatherer = makeGatherer()
        await startAndWaitForLoads(gatherer)

        sources.chaptersGate.open([EpisodeNoteContent.Chapter(start: 0, title: "Intro", url: nil)])
        await until("chapters must become ready") { gatherer.rows[.chapters] == .ready(detail: "1 chapters") }
        XCTAssertEqual(gatherer.content.chapters.map(\.title), ["Intro"])
        XCTAssertEqual(gatherer.rows[.summary], .loading, "a finished load must not touch the other rows")
        XCTAssertEqual(gatherer.rows[.transcript], .loading)

        sources.ultraGate.open(.ready(Fixtures.ultraResult))
        await until("Ultra rows must become ready") { gatherer.rows[.moments] == .ready(detail: "2 moments") }
        XCTAssertEqual(gatherer.rows[.summary], .ready(detail: "Summary and 2 key points"))
        XCTAssertEqual(gatherer.rows[.topics], .ready(detail: "1 topics"))
        XCTAssertEqual(gatherer.content.summary, "A summary.")
        XCTAssertEqual(gatherer.content.keyPoints, ["One", "Two"])
        XCTAssertEqual(gatherer.content.moments.count, 2)
        XCTAssertEqual(gatherer.rows[.transcript], .loading, "the transcript is still on its way")

        sources.offerGate.open(.none)
        await until("the transcript row must settle") { gatherer.rows[.transcript] == .empty }
    }

    func test_start_launchesEachLoadOnce() async throws {
        let gatherer = makeGatherer()
        await startAndWaitForLoads(gatherer)
        gatherer.start()
        await settle()
        XCTAssertEqual([sources.ultraCalls, sources.chaptersCalls, sources.offerCalls], [1, 1, 1])
    }

    func test_chapters_empty_hasNoRow() async throws {
        let gatherer = makeGatherer()
        await startAndWaitForLoads(gatherer)
        sources.chaptersGate.open([])
        await until("an episode with no chapters must settle to empty") { gatherer.rows[.chapters] == .empty }
        XCTAssertTrue(gatherer.content.chapters.isEmpty)
    }

    // MARK: Ultra

    func test_ultraOffline_disablesOnlyTheUltraRows() async throws {
        sources.noteList = [Fixtures.note(12, "note")]
        let gatherer = makeGatherer()
        await startAndWaitForLoads(gatherer)

        sources.ultraGate.open(.offline)
        sources.chaptersGate.open([EpisodeNoteContent.Chapter(start: 0, title: "Intro", url: nil)])
        sources.offerGate.open(.available(sources: [.publisher], preferred: .publisher))
        await until("a publisher transcript load must start") { !self.sources.cuesCalls.isEmpty }
        try cuesCall(0).gate.open([Fixtures.cue(0, "Hello.")])
        await until("every row must settle") { gatherer.rows[.transcript] == .ready(detail: "Publisher transcript") }

        for section in [EpisodeNoteSection.summary, .topics, .moments] {
            XCTAssertEqual(gatherer.rows[section], .unavailable(reason: "Needs a connection"), "\(section)")
        }
        XCTAssertEqual(gatherer.rows[.myNotes], .ready(detail: "1 notes"))
        XCTAssertEqual(gatherer.rows[.showNotes], .ready(detail: "Show notes"))
        XCTAssertEqual(gatherer.rows[.chapters], .ready(detail: "1 chapters"))
        XCTAssertEqual(gatherer.rows[.transcript], .ready(detail: "Publisher transcript"))
        XCTAssertNil(gatherer.content.summary)
        XCTAssertTrue(gatherer.content.moments.isEmpty)
    }

    func test_ultraOutcomes_table() async throws {
        let momentsOnly = EpisodeNoteUltraResult(summary: nil, keyPoints: [], topics: [],
                                                 moments: [EpisodeNoteContent.Moment(start: 5, title: "M", quote: nil)])
        let keyPointsOnly = EpisodeNoteUltraResult(summary: nil, keyPoints: ["Only a point"], topics: [], moments: [])
        let rows: [(name: String, outcome: EpisodeNoteUltraOutcome, summary: EpisodeNoteRowState,
                    topics: EpisodeNoteRowState, moments: EpisodeNoteRowState)] = [
            ("off", .off, .empty, .empty, .empty),
            ("none", .none, .empty, .empty, .empty),
            ("offline", .offline, .unavailable(reason: "Needs a connection"), .unavailable(reason: "Needs a connection"),
             .unavailable(reason: "Needs a connection")),
            ("moments only", .ready(momentsOnly), .empty, .empty, .ready(detail: "1 moments")),
            ("key points only", .ready(keyPointsOnly), .ready(detail: "Summary and 1 key points"), .empty, .empty),
        ]
        for row in rows {
            sources = FakeEpisodeNoteSources()
            let gatherer = makeGatherer()
            await startAndWaitForLoads(gatherer)
            sources.ultraGate.open(row.outcome)
            await until("\(row.name): the Ultra rows must settle") { gatherer.rows[.summary] != .loading }
            XCTAssertEqual(gatherer.rows[.summary], row.summary, row.name)
            XCTAssertEqual(gatherer.rows[.topics], row.topics, row.name)
            XCTAssertEqual(gatherer.rows[.moments], row.moments, row.name)
        }
    }

    func test_ultraNotInThePlan_showsNoRowAndLoadsNothing() async throws {
        sources.plan = EpisodeNoteLoadPlan(ultra: false, chapters: true, transcript: true)
        let gatherer = makeGatherer()
        gatherer.start()
        await until("chapters and the transcript still load") { self.sources.chaptersGate.isWaiting && self.sources.offerGate.isWaiting }
        for section in [EpisodeNoteSection.summary, .topics, .moments] {
            XCTAssertEqual(gatherer.rows[section], .empty, "no Ultra row, not even a loading one, for \(section)")
        }
        XCTAssertEqual(sources.ultraCalls, 0)
    }

    // MARK: Transcript

    /// The web's `onlyUltra` (useEpisodeExport.ts): when Ultra's transcript is the only one, the row stays on screen, disabled,
    /// saying why, instead of disappearing. Answer order must not matter.
    func test_transcript_ultraOnly_showsADisabledRowSayingWhy() async {
        let withTranscript = EpisodeNoteUltraResult(summary: "S", keyPoints: [], topics: [], moments: [], hasTranscript: true)
        let reason = EpisodeNoteRowState.unavailable(reason: "Ultra transcripts can't be exported.")
        let rows: [(why: String, planned: Bool, offer: EpisodeNoteTranscriptOffer?, ultra: EpisodeNoteUltraOutcome, ultraFirst: Bool,
                    expected: EpisodeNoteRowState)] = [
            ("iPhone: no publisher transcript, no generator, Ultra has one", false, nil, .ready(withTranscript), true, reason),
            ("Mac: nothing generated, Ultra has one; the offer answers first", true, EpisodeNoteTranscriptOffer.none, .ready(withTranscript), false, reason),
            ("Mac: the same, Ultra answers first", true, EpisodeNoteTranscriptOffer.none, .ready(withTranscript), true, reason),
            ("EDGE: a feed transcript that failed keeps Couldn't load", true, .failed, .ready(withTranscript), false,
             .unavailable(reason: "Couldn't load")),
            ("Ultra holds no transcript file: no row", false, nil, .ready(Fixtures.ultraResult), true, .empty),
            ("EDGE: Ultra offline with nothing held: nothing says a transcript exists, no row", false, nil, .offline, true, .empty),
        ]
        for row in rows {
            sources = FakeEpisodeNoteSources()
            sources.plan = EpisodeNoteLoadPlan(ultra: true, chapters: false, transcript: row.planned)
            let gatherer = makeGatherer()
            gatherer.start()
            await until("\(row.why): the loads must reach the fake") {
                self.sources.ultraGate.isWaiting && (!row.planned || self.sources.offerGate.isWaiting)
            }
            if row.ultraFirst { sources.ultraGate.open(row.ultra) }
            if let offer = row.offer { sources.offerGate.open(offer) }
            if !row.ultraFirst { sources.ultraGate.open(row.ultra) }
            await until("\(row.why): the rows must settle") {
                gatherer.rows[.summary] != .loading && gatherer.rows[.transcript] != .loading
            }
            await settle()
            XCTAssertEqual(gatherer.rows[.transcript], row.expected, row.why)
            XCTAssertTrue(gatherer.transcriptChoices.isEmpty, "\(row.why): Ultra is never a choice")
            XCTAssertTrue(gatherer.content.transcriptCues.isEmpty, "\(row.why): no transcript in the note")
        }
    }

    /// A transcript the export can take is never replaced, even when Ultra's answer arrives after it.
    func test_transcript_aPublisherTranscript_isNeverReplacedByTheUltraOnlyRow() async throws {
        let gatherer = makeGatherer()
        await startAndWaitForLoads(gatherer)
        sources.offerGate.open(.available(sources: [.publisher], preferred: .publisher))
        await until("a publisher transcript load must start") { !self.sources.cuesCalls.isEmpty }
        try cuesCall(0).gate.open([Fixtures.cue(0, "Hello.")])
        await until("the transcript row is ready") { gatherer.rows[.transcript] == .ready(detail: "Publisher transcript") }
        sources.ultraGate.open(.ready(EpisodeNoteUltraResult(summary: "S", keyPoints: [], topics: [], moments: [], hasTranscript: true)))
        await until("the Ultra rows settle") { gatherer.rows[.summary] != .loading }
        await settle()
        XCTAssertEqual(gatherer.rows[.transcript], .ready(detail: "Publisher transcript"))
    }

    func test_transcript_noneAndFailed() async throws {
        for (offer, expected) in [(EpisodeNoteTranscriptOffer.none, EpisodeNoteRowState.empty),
                                  (.failed, .unavailable(reason: "Couldn't load"))] {
            sources = FakeEpisodeNoteSources()
            let gatherer = makeGatherer()
            await startAndWaitForLoads(gatherer)
            sources.offerGate.open(offer)
            await until("\(offer): the transcript row must settle") { gatherer.rows[.transcript] != .loading }
            XCTAssertEqual(gatherer.rows[.transcript], expected, "\(offer)")
            XCTAssertTrue(gatherer.transcriptChoices.isEmpty)
            XCTAssertNil(gatherer.transcriptChoice)
        }
    }

    func test_transcript_defaultChoiceIsTheReadersPreference_andItsCuesLoad() async throws {
        let gatherer = makeGatherer()
        await startAndWaitForLoads(gatherer)

        sources.offerGate.open(.available(sources: [.publisher, .device], preferred: .device))
        await until("the preferred source's cues must be requested") { !self.sources.cuesCalls.isEmpty }
        XCTAssertEqual(gatherer.transcriptChoices, [.publisher, .device], "two sources show the picker")
        XCTAssertEqual(gatherer.transcriptChoice, .device, "the default is the reader's preference, not the first source")
        XCTAssertEqual(sources.cuesCalls.map(\.source), [.device])
        XCTAssertEqual(gatherer.rows[.transcript], .loading)

        let cues = [Fixtures.cue(0, "Hello.", speaker: "Kara"), Fixtures.cue(6, "Welcome.", speaker: "Casey")]
        try cuesCall(0).gate.open(cues)
        await until("the transcript must become ready") { gatherer.rows[.transcript] != .loading }
        XCTAssertEqual(gatherer.rows[.transcript], .ready(detail: "Transcript (transcribed on this Mac)"))
        XCTAssertEqual(gatherer.content.transcriptSource, .device)
        XCTAssertEqual(gatherer.content.transcriptCues, cues, "speakers must reach the content")
    }

    func test_transcript_cuesThatNeverArrive_orArriveEmpty_keepTheRowAndThePicker() async throws {
        for cues: [EpisodeNoteCue]? in [nil, []] {
            sources = FakeEpisodeNoteSources()
            let gatherer = makeGatherer()
            await startAndWaitForLoads(gatherer)
            sources.offerGate.open(.available(sources: [.publisher, .device], preferred: .publisher))
            await until("cues must be requested") { !self.sources.cuesCalls.isEmpty }
            try cuesCall(0).gate.open(cues)
            await until("the row must settle") { gatherer.rows[.transcript] != .loading }
            XCTAssertEqual(gatherer.rows[.transcript], .unavailable(reason: "Couldn't load"),
                           "a source that was offered and gave nothing is a failure, never 'no transcript'")
            XCTAssertEqual(gatherer.transcriptChoices, [.publisher, .device], "the listener can still pick the other source")
            XCTAssertTrue(gatherer.content.transcriptCues.isEmpty)
            XCTAssertNil(gatherer.content.transcriptSource)
        }
    }

    func test_transcriptChoice_switching_loadsTheOtherSource_andDropsAStaleAnswer() async throws {
        let gatherer = makeGatherer()
        await startAndWaitForLoads(gatherer)
        sources.offerGate.open(.available(sources: [.publisher, .device], preferred: .publisher))
        await until("the publisher cues must be requested") { self.sources.cuesCalls.count == 1 }
        let publisherCues = [Fixtures.cue(0, "Publisher line.")]
        try cuesCall(0).gate.open(publisherCues)
        await until("the publisher transcript must be ready") { gatherer.rows[.transcript] == .ready(detail: "Publisher transcript") }

        // Switch to the generated source: the row goes back to loading and the old cues leave the content.
        gatherer.transcriptChoice = .device
        XCTAssertEqual(gatherer.rows[.transcript], .loading)
        XCTAssertTrue(gatherer.content.transcriptCues.isEmpty, "the export must never pair the picker's new choice with the old source's cues")
        XCTAssertNil(gatherer.content.transcriptSource)
        await until("the device cues must be requested") { self.sources.cuesCalls.count == 2 }
        XCTAssertEqual(try cuesCall(1).source, .device)

        // Change of mind before the generated cues arrive: back to the publisher.
        gatherer.transcriptChoice = .publisher
        await until("the publisher cues must be requested again") { self.sources.cuesCalls.count == 3 }
        XCTAssertEqual(try cuesCall(2).source, .publisher)

        // The abandoned device answer arrives late and must change nothing.
        try cuesCall(1).gate.open([Fixtures.cue(0, "Stale generated line.")])
        await settle()
        XCTAssertEqual(gatherer.rows[.transcript], .loading)
        XCTAssertTrue(gatherer.content.transcriptCues.isEmpty)

        let again = [Fixtures.cue(0, "Publisher line, again.")]
        try cuesCall(2).gate.open(again)
        await until("the publisher transcript must be ready again") { gatherer.rows[.transcript] == .ready(detail: "Publisher transcript") }
        XCTAssertEqual(gatherer.content.transcriptSource, .publisher)
        XCTAssertEqual(gatherer.content.transcriptCues, again)
    }

    func test_transcriptChoice_toTheSameSourceOrAStranger_loadsNothing() async throws {
        let gatherer = makeGatherer()
        await startAndWaitForLoads(gatherer)
        sources.offerGate.open(.available(sources: [.publisher], preferred: .publisher))
        await until("the publisher cues must be requested") { self.sources.cuesCalls.count == 1 }
        try cuesCall(0).gate.open([Fixtures.cue(0, "Line.")])
        await until("ready") { gatherer.rows[.transcript] == .ready(detail: "Publisher transcript") }

        gatherer.transcriptChoice = .publisher
        gatherer.transcriptChoice = .ultra
        await settle()
        XCTAssertEqual(sources.cuesCalls.count, 1, "neither the current source nor one that was never offered may start a load")
        XCTAssertEqual(gatherer.rows[.transcript], .ready(detail: "Publisher transcript"))
    }

    // MARK: Cancel

    func test_cancel_stopsPendingLoads_andNothingIsWrittenAfterwards() async throws {
        let gatherer = makeGatherer()
        await startAndWaitForLoads(gatherer)
        let rowsBefore = gatherer.rows
        let contentBefore = gatherer.content

        gatherer.cancel()
        // The sources ignore cancellation and answer anyway, as the Ultra store's shared read does.
        sources.ultraGate.open(.ready(Fixtures.ultraResult))
        sources.chaptersGate.open([EpisodeNoteContent.Chapter(start: 0, title: "Late", url: nil)])
        sources.offerGate.open(.available(sources: [.publisher], preferred: .publisher))
        await settle()

        XCTAssertEqual(gatherer.rows, rowsBefore, "a cancelled gatherer must not update a row")
        XCTAssertEqual(gatherer.content, contentBefore, "a cancelled gatherer must not update the content")
        XCTAssertTrue(sources.cuesCalls.isEmpty, "a late offer must not start a cues load")
        XCTAssertNil(gatherer.transcriptChoice)
    }

    func test_cancel_whileTheTranscriptCuesAreLoading_writesNoTranscript() async throws {
        let gatherer = makeGatherer()
        await startAndWaitForLoads(gatherer)
        sources.offerGate.open(.available(sources: [.publisher], preferred: .publisher))
        await until("the cues must be requested") { self.sources.cuesCalls.count == 1 }

        gatherer.cancel()
        try cuesCall(0).gate.open([Fixtures.cue(0, "Late line.")])
        await settle()

        XCTAssertTrue(gatherer.content.transcriptCues.isEmpty)
        XCTAssertNil(gatherer.content.transcriptSource)
        XCTAssertEqual(gatherer.rows[.transcript], .loading)
    }

    func test_cancel_thenChoosingASource_startsNoLoad() async throws {
        let gatherer = makeGatherer()
        await startAndWaitForLoads(gatherer)
        sources.offerGate.open(.available(sources: [.publisher, .device], preferred: .publisher))
        await until("the cues must be requested") { self.sources.cuesCalls.count == 1 }

        gatherer.cancel()
        gatherer.transcriptChoice = .device
        await settle()
        XCTAssertEqual(sources.cuesCalls.count, 1, "a closed sheet must not start another load")
    }

    func test_start_afterCancel_launchesNothing() async throws {
        let gatherer = makeGatherer()
        gatherer.cancel()
        gatherer.start()
        await settle()
        XCTAssertEqual(sources.ultraCalls + sources.chaptersCalls + sources.offerCalls + sources.translationsCalls, 0)
    }

    // MARK: Translations

    private func translation(_ section: EpisodeNoteSection, _ code: String, _ text: String) -> EpisodeNoteContent.Translation {
        EpisodeNoteContent.Translation(section: section, languageCode: code, text: text, cues: nil)
    }

    private func makeGatherer(startTicked: Bool = false, languageName: @escaping @Sendable (String) -> String) -> EpisodeNoteGatherer {
        EpisodeNoteGatherer(episode: Fixtures.episode(), sources: sources, copy: Fixtures.copy,
                            translationsStartTicked: startTicked, languageName: languageName)
    }

    /// A gatherer whose episode has no chapters to wait for, so the translations load runs at once.
    private func makeTranslationGatherer(startTicked: Bool = false,
                                         languageName: @escaping @Sendable (String) -> String = EpisodeNoteWording.english.languageName)
        -> EpisodeNoteGatherer {
        sources.plan.chapters = false
        return makeGatherer(startTicked: startTicked, languageName: languageName)
    }

    func test_translations_fillTheContent_andTheRowStartsUnticked() async throws {
        let answer = [translation(.summary, "de", "Zusammenfassung."), translation(.showNotes, "fr", "<p>Notes.</p>")]
        sources.translationsAnswer = answer
        let gatherer = makeTranslationGatherer()
        XCTAssertEqual(gatherer.rows[.translations], .empty, "an unticked row shows nothing before the read answers")

        gatherer.start()
        await until("the translations must arrive") { gatherer.rows[.translations] != .empty }

        XCTAssertEqual(gatherer.content.translations, answer)
        XCTAssertEqual(gatherer.rows[.translations], .ready(detail: Fixtures.copy.translations(["German", "French"])),
                       "the names of the languages, in the order of the answer")
        XCTAssertEqual(gatherer.rows[.translations], .ready(detail: "Translations: German, French"))

        let suite = "EpisodeExportGathererTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let unchecked = SettingsManager(defaults: defaults).episodeExportUncheckedSections
        XCTAssertTrue(unchecked.contains("translations"), "the seeded unchecked set still holds translations: the row starts unticked")
        XCTAssertFalse(EpisodeExportSelection.sectionsToBuild(unchecked: unchecked, rows: gatherer.rows).contains(.translations),
                       "a ready translations row adds nothing until the listener ticks it")
    }

    func test_translations_aTickedRowShowsProgressUntilTheReadAnswers() async {
        let gate = EpisodeExportGate<[EpisodeNoteContent.Translation]>()
        sources.translationsGate = gate
        let ticked = makeTranslationGatherer(startTicked: true)
        XCTAssertEqual(ticked.rows[.translations], .loading, "a ticked row would otherwise be skipped by a quick Export…")
        ticked.start()
        await until("the read must park") { gate.isWaiting }
        XCTAssertEqual(ticked.rows[.translations], .loading)

        gate.open([])
        await until("an empty answer clears the progress row") { ticked.rows[.translations] == .empty }
        XCTAssertTrue(ticked.content.translations.isEmpty)
    }

    func test_translations_aLanguageIsNamedOnce_andTheNameFallsBackToTheCode() async {
        sources.translationsAnswer = [translation(.summary, "de", "a"), translation(.chapters, "de", "b"), translation(.showNotes, "zz-unknown", "c")]
        let gatherer = makeTranslationGatherer(languageName: { code in code == "zz-unknown" ? code : "Deutsch" })

        gatherer.start()
        await until("the translations must arrive") { gatherer.rows[.translations] != .empty }

        XCTAssertEqual(gatherer.rows[.translations], .ready(detail: "Translations: Deutsch, zz-unknown"))
    }

    /// The row names a language with the note's wording (`EpisodeNoteWording.languageName`), so the row and the note's headings
    /// agree. Literals: the wording's own locale decides, whatever the device is set to.
    func test_translations_theRowNamesLanguagesWithTheWordingsLocale() async {
        sources.translationsAnswer = [translation(.summary, "de", "a"), translation(.showNotes, "fr", "b")]
        let german = makeTranslationGatherer(languageName: EpisodeNoteWording.forLanguage("de").languageName)
        let english = makeGatherer(languageName: EpisodeNoteWording.forLanguage("en").languageName)

        german.start()
        english.start()
        await until("the translations must arrive") { german.rows[.translations] != .empty && english.rows[.translations] != .empty }

        XCTAssertEqual(german.rows[.translations], .ready(detail: "Translations: Deutsch, Französisch"))
        XCTAssertEqual(english.rows[.translations], .ready(detail: "Translations: German, French"))
    }

    func test_translations_noneStored_leavesTheRowEmpty() async {
        sources.translationsAnswer = []
        let gatherer = makeTranslationGatherer()
        gatherer.start()
        await until("the read must reach the fake") { self.sources.translationsCalls == 1 }
        await settle()
        XCTAssertEqual(gatherer.rows[.translations], .empty)
        XCTAssertTrue(gatherer.content.translations.isEmpty)
    }

    func test_cancel_beforeTheTranslationsArrive_writesNothing() async {
        let gate = EpisodeExportGate<[EpisodeNoteContent.Translation]>()
        sources.translationsGate = gate
        let gatherer = makeTranslationGatherer()
        gatherer.start()
        await until("the read must park") { gate.isWaiting }

        gatherer.cancel()
        gate.open([translation(.summary, "de", "Zu spät.")])
        await settle()

        XCTAssertTrue(gatherer.content.translations.isEmpty)
        XCTAssertEqual(gatherer.rows[.translations], .empty)
    }

    // MARK: Translations wait for the chapters load

    func test_translations_waitForTheChaptersLoad_andAreGivenTheChaptersItExports() async {
        let chapters = [EpisodeNoteContent.Chapter(start: 0, title: "Intro", url: nil)]
        sources.translationsAnswer = [translation(.chapters, "de", "0:00 Einleitung")]
        let gatherer = makeGatherer(languageName: EpisodeNoteWording.english.languageName)
        await startAndWaitForLoads(gatherer)
        await settle()
        XCTAssertEqual(sources.translationsCalls, 0, "the translations read has not been asked while the chapters load is unanswered")

        sources.chaptersGate.open(chapters)
        await until("the translations must be asked once the chapters have landed") { self.sources.translationsCalls == 1 }

        XCTAssertEqual(sources.translationsChapters, [chapters], "the list the note exports, so the source can compare hashes")
        await until("the answer must land") { gatherer.rows[.translations] != .empty }
    }

    func test_translations_areGivenNoChapters_whenTheChaptersLoadIsNotPlanned() async {
        let gatherer = makeTranslationGatherer()
        gatherer.start()
        await until("the read must reach the fake") { self.sources.translationsCalls == 1 }
        XCTAssertEqual(sources.translationsChapters, [[]])
        XCTAssertEqual(sources.chaptersCalls, 0)
        _ = gatherer
    }

    func test_cancel_whileTheChaptersLoadIsOpen_asksNoTranslations() async {
        let gatherer = makeGatherer(languageName: EpisodeNoteWording.english.languageName)
        await startAndWaitForLoads(gatherer)

        gatherer.cancel()
        sources.chaptersGate.open([EpisodeNoteContent.Chapter(start: 0, title: "Intro", url: nil)])
        await settle()

        XCTAssertEqual(sources.translationsCalls, 0, "a closed sheet asks nothing more")
        XCTAssertEqual(gatherer.rows[.translations], .empty)
    }
}

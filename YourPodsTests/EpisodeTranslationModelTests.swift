import XCTest
import os
@testable import YourPods

@MainActor
final class EpisodeTranslationModelTests: XCTestCase {
    private var directory: URL!
    private var binding: String? = "pro-1"
    private let ref = TranslationEpisodeRef(feedUrl: "https://example.com/feed.xml", guid: "ep", audioUrl: "https://cdn.example.com/a.mp3")

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("EpisodeTranslationModelTests-\(UUID().uuidString)")
        binding = "pro-1"
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory); try await super.tearDown() }

    private func library() -> TranslationLibrary {
        TranslationLibrary(store: TranslationRecordStore(directory: directory), activeBinding: { [unowned self] in self.binding },
                           now: { Date(timeIntervalSince1970: 1_792_173_731) })
    }
    private func source(title: String = "Title", notes: String? = "<p>Notes</p>", chapters: [TranslatedChapter] = [],
                        ultra: UltraTextSource? = nil, language: String? = "en") -> EpisodeTextSource {
        EpisodeTextSource(title: title, descriptionHtml: notes, chapters: chapters, ultra: ultra, sourceLanguage: language)
    }
    private func model(_ availability: FakeTranslationAvailability) -> EpisodeTranslationModel {
        EpisodeTranslationModel(availability: availability, now: { Date(timeIntervalSince1970: 1_792_173_731) })
    }
    /// A model that has translated `source` into `target` and saved it in `shared`.
    private func translated(in shared: TranslationLibrary, source: EpisodeTextSource? = nil, target: String = "nl") async -> EpisodeTranslationModel {
        let sut = model(FakeTranslationAvailability())
        let shown = source ?? self.source()
        await sut.load(library: shared, ref: ref, source: shown, target: target, auto: false)
        await sut.translateTapped()
        await sut.run(using: FakeTextTranslator(), prepare: {})
        return sut
    }
    private func savedTranslation(in shared: TranslationLibrary, lang: String = "nl") async throws -> StoredTranslation? {
        let identity = try XCTUnwrap(ref)
        return await shared.record(for: identity, kind: .translation, lang: lang)
    }

    // MARK: Always translate (translateAuto)

    func test_alwaysTranslate_startsAJob_onlyWhenThePairIsInstalled() async {
        for (status, starts) in [(TranslationPairStatus.installed, true), (.needsDownload, false), (.unsupported, false)] {
            let availability = FakeTranslationAvailability(); availability.answer = status
            let sut = model(availability)
            await sut.load(library: library(), ref: ref, source: source(), target: "nl", auto: true)
            XCTAssertEqual(sut.request != nil, starts, "\(status)")
            XCTAssertEqual(sut.phase, starts ? .translating : .idle, "\(status): no sheet, no message unprompted")
        }
    }

    func test_alwaysTranslateOff_neverAsksTheEngine() async {
        let availability = FakeTranslationAvailability()
        let sut = model(availability)
        await sut.load(library: library(), ref: ref, source: source(), target: "nl", auto: false)
        XCTAssertEqual(availability.asked, 0); XCTAssertNil(sut.request); XCTAssertTrue(sut.offersTranslate)
    }

    func test_EDGE_anEpisodeAlreadyInTheTarget_offersNothing_andAutoDoesNothing() async {
        let availability = FakeTranslationAvailability()
        let sut = model(availability)
        await sut.load(library: library(), ref: ref, source: source(language: "nl"), target: "nl", auto: true)
        XCTAssertFalse(sut.offersTranslate); XCTAssertEqual(availability.asked, 0)
    }

    func test_alwaysTranslate_doesNothing_whenTheSavedTranslationIsFresh() async {
        let shared = library()
        _ = await translated(in: shared)
        let availability = FakeTranslationAvailability()
        let sut = model(availability)
        await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: true)
        XCTAssertNotNil(sut.translated); XCTAssertFalse(sut.isOutOfDate)
        XCTAssertNil(sut.request); XCTAssertEqual(availability.asked, 0, "a current translation needs no job and no question")
    }

    func test_alwaysTranslate_doesNothing_whenAJobIsAlreadyRunning() async {
        let availability = FakeTranslationAvailability()
        let sut = model(availability)
        await sut.load(library: library(), ref: ref, source: source(), target: "nl", auto: true)
        await sut.load(library: library(), ref: ref, source: source(), target: "nl", auto: true)
        XCTAssertEqual(sut.requestCount, 1, "a second load never starts a second job"); XCTAssertEqual(availability.asked, 1)
    }

    func test_alwaysTranslate_standsDown_whenATapStartedTheJobWhileItWasAsking() async {
        let availability = FakeTranslationAvailability()
        let sut = model(availability)
        availability.beforeAnswer = { availability.beforeAnswer = nil; await sut.translateTapped() }
        await sut.load(library: library(), ref: ref, source: source(), target: "nl", auto: true)
        XCTAssertEqual(availability.asked, 2, "the load asked, and so did the tap that landed meanwhile")
        XCTAssertEqual(sut.requestCount, 1, "one job, not two"); XCTAssertEqual(sut.phase, .translating)
    }

    func test_alwaysTranslate_standsDown_whenThePairChangedWhileItWasAsking() async {
        let availability = FakeTranslationAvailability()
        let shared = library()
        let sut = model(availability)
        availability.beforeAnswer = {
            availability.beforeAnswer = nil
            await sut.load(library: shared, ref: self.ref, source: self.source(), target: "de", auto: false)
        }
        await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: true)
        XCTAssertEqual(availability.asked, 1)
        XCTAssertEqual(sut.requestCount, 0, "the answer was for another pair"); XCTAssertEqual(sut.phase, .idle); XCTAssertEqual(sut.target, "de")
    }

    func test_availability_isAskedWithTheFeedLanguage_andTheTitleAsTheSample() async {
        for language in ["fr", nil] as [String?] {
            for auto in [true, false] {
                let availability = FakeTranslationAvailability()
                let sut = model(availability)
                await sut.load(library: library(), ref: ref, source: source(title: "Een titel", language: language), target: "nl", auto: auto)
                if !auto { await sut.translateTapped() }
                XCTAssertEqual(availability.questions.count, 1, "auto \(auto)")
                XCTAssertEqual(availability.questions.first?.source, language, "auto \(auto): the feed's language, or nil to detect")
                XCTAssertEqual(availability.questions.first?.target, "nl")
                XCTAssertEqual(availability.questions.first?.sample, "Een titel")
            }
        }
    }

    func test_offersTranslate_needsSomethingToTranslate_andADifferentLanguage() async {
        let sut = model(FakeTranslationAvailability())
        XCTAssertFalse(sut.offersTranslate, "before any load")
        let cases: [(EpisodeTextSource, Bool, String)] = [
            (source(), true, "an English episode, Dutch target"),
            (source(language: nil), true, "no feed language: the engine detects it"),
            (source(language: "nl"), false, "already in the target"),
            (source(title: "123", notes: nil), false, "no letter anywhere"),
            (source(title: "", notes: "  \n"), false, "blank notes are none"),
        ]
        for (shown, offers, why) in cases {
            await sut.load(library: library(), ref: ref, source: shown, target: "nl", auto: false)
            XCTAssertEqual(sut.offersTranslate, offers, why)
        }
    }

    // MARK: The Translate offer is observed

    func test_offersTranslate_isObserved_whenALoadChangesIt() async {
        let sut = model(FakeTranslationAvailability())
        // The bar first reads it before any load, as the sheet's first render does.
        let first = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = sut.offersTranslate } onChange: { first.withLock { $0 = true } }
        await sut.load(library: library(), ref: ref, source: source(language: "de"), target: "en", auto: false)
        XCTAssertTrue(first.withLock { $0 }, "a first load with no saved record still tells the bar")
        XCTAssertTrue(sut.offersTranslate)

        let second = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = sut.offersTranslate } onChange: { second.withLock { $0 = true } }
        await sut.load(library: library(), ref: ref, source: source(language: "en"), target: "en", auto: false)
        XCTAssertTrue(second.withLock { $0 }, "a source already in the target takes the offer away")
        XCTAssertFalse(sut.offersTranslate)
    }

    // MARK: A dropped job is started again

    func test_alwaysTranslate_startsAgain_whenTheSourceChangedWhileItsJobRan() async throws {
        let shared = library()
        let availability = FakeTranslationAvailability()
        let translator = FakeTextTranslator()
        let sut = model(availability)
        await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: true)
        XCTAssertEqual(sut.requestCount, 1)
        // The Ultra results arrive a moment after the sheet opened: the same pair, other text.
        translator.beforeAnswer = { await sut.load(library: shared, ref: self.ref, source: self.source(title: "New title"), target: "nl", auto: true) }
        await sut.run(using: translator, prepare: {})
        XCTAssertEqual(sut.requestCount, 2, "the old answer is dropped and the new text is translated")
        XCTAssertEqual(sut.request, EpisodeTranslationModel.Request(source: "en", target: "nl")); XCTAssertEqual(sut.phase, .translating)
        XCTAssertNil(sut.translated); XCTAssertEqual(sut.completedCount, 0)
        XCTAssertEqual(availability.asked, 1, "the pair was ready a moment ago: it is not asked about again")
        let dropped = try await savedTranslation(in: shared)
        XCTAssertNil(dropped)

        translator.beforeAnswer = nil
        await sut.run(using: translator, prepare: {})
        XCTAssertEqual(sut.translated?.title, "nl:New title"); XCTAssertEqual(sut.completedCount, 1); XCTAssertEqual(sut.phase, .idle)
        let saved = try await savedTranslation(in: shared)
        XCTAssertNotNil(saved)
    }

    func test_alwaysTranslate_asksAgain_whenThePairChangedWhileItsJobRan() async throws {
        let scenarios: [(String, String, String?)] = [("the target", "de", "en"), ("the feed's language", "nl", "fr")]
        for (what, newTarget, newLanguage) in scenarios {
            for (status, starts) in [(TranslationPairStatus.installed, true), (.needsDownload, false), (.unsupported, false)] {
                try? FileManager.default.removeItem(at: directory)
                let shared = library()
                let availability = FakeTranslationAvailability()
                let translator = FakeTextTranslator()
                let sut = model(availability)
                await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: true)
                translator.beforeAnswer = {
                    availability.answer = status
                    await sut.load(library: shared, ref: self.ref, source: self.source(language: newLanguage), target: newTarget, auto: true)
                }
                await sut.run(using: translator, prepare: {})
                let why = "\(what) changed, \(status)"
                XCTAssertEqual(availability.questions.count, 2, why)
                XCTAssertEqual(availability.questions.last?.target, newTarget, why); XCTAssertEqual(availability.questions.last?.source, newLanguage, why)
                XCTAssertEqual(sut.requestCount, starts ? 2 : 1, why)
                XCTAssertEqual(sut.request, starts ? EpisodeTranslationModel.Request(source: newLanguage, target: newTarget) : nil, why)
                XCTAssertEqual(sut.phase, starts ? .translating : .idle, "\(why): a download waits for a tap")
                XCTAssertNil(sut.translated, why)
                let stored = try await savedTranslation(in: shared)
                XCTAssertNil(stored, why)
            }
        }
    }

    func test_aDroppedJob_isNotStartedAgain_whenAlwaysTranslateIsOff() async {
        let availability = FakeTranslationAvailability()
        let translator = FakeTextTranslator()
        let sut = model(availability)
        let shared = library()
        await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: false)
        await sut.translateTapped()
        translator.beforeAnswer = { await sut.load(library: shared, ref: self.ref, source: self.source(title: "New title"), target: "nl", auto: false) }
        await sut.run(using: translator, prepare: {})
        XCTAssertEqual(sut.requestCount, 1, "the listener asked for the old text; nothing else asks"); XCTAssertNil(sut.request)
        XCTAssertEqual(sut.phase, .idle); XCTAssertNil(sut.translated)
    }

    // MARK: The tap

    func test_translateTapped_mapsTheStatus() async {
        let cases: [(TranslationPairStatus, EpisodeTranslationModel.Phase, Bool)] = [(.unsupported, .unavailable, false), (.needsDownload, .downloading, true), (.installed, .translating, true)]
        for (status, phase, requested) in cases {
            let availability = FakeTranslationAvailability(); availability.answer = status
            let sut = model(availability)
            await sut.load(library: library(), ref: ref, source: source(), target: "nl", auto: false)
            await sut.translateTapped()
            XCTAssertEqual(sut.phase, phase, "\(status)"); XCTAssertEqual(sut.request != nil, requested, "\(status)")
            XCTAssertEqual(sut.request, requested ? EpisodeTranslationModel.Request(source: "en", target: "nl") : nil, "\(status): the pair the sheet configures")
            XCTAssertEqual(sut.requestCount, requested ? 1 : 0, "\(status)")
        }
    }

    func test_translateTapped_isIgnored_whenThereIsNothingToTranslate_orAJobIsRunning() async {
        let availability = FakeTranslationAvailability()
        let sut = model(availability)
        await sut.load(library: library(), ref: ref, source: source(language: "nl"), target: "nl", auto: false)
        await sut.translateTapped()
        XCTAssertEqual(availability.asked, 0); XCTAssertEqual(sut.phase, .idle); XCTAssertEqual(sut.requestCount, 0)

        await sut.load(library: library(), ref: ref, source: source(), target: "nl", auto: false)
        await sut.translateTapped()
        await sut.translateTapped()
        XCTAssertEqual(availability.asked, 1, "the second tap meets a running job"); XCTAssertEqual(sut.requestCount, 1)
    }

    func test_translateTapped_startsNothing_whenTheTargetChangedDuringTheQuestion() async {
        for status in [TranslationPairStatus.installed, .needsDownload, .unsupported] {
            let availability = FakeTranslationAvailability(); availability.answer = status
            let shared = library()
            let sut = model(availability)
            await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: false)
            availability.beforeAnswer = { await sut.load(library: shared, ref: self.ref, source: self.source(), target: "de", auto: false) }
            await sut.translateTapped()
            XCTAssertEqual(sut.phase, .idle, "\(status): the answer was for another pair")
            XCTAssertNil(sut.request, "\(status)"); XCTAssertEqual(sut.requestCount, 0, "\(status)"); XCTAssertEqual(sut.target, "de")
        }
    }

    // MARK: The job

    func test_run_savesABoundRecord_showsIt_andCountsTheCompletion() async throws {
        let shared = library()
        let sut = model(FakeTranslationAvailability())
        await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: false)
        await sut.translateTapped()
        await sut.run(using: FakeTextTranslator(), prepare: {})
        XCTAssertEqual(sut.translated?.title, "nl:Title"); XCTAssertTrue(sut.showsTranslation)
        XCTAssertEqual(sut.phase, .idle); XCTAssertNil(sut.request); XCTAssertEqual(sut.completedCount, 1)
        let storedRecord = try await savedTranslation(in: shared)
        let stored = try XCTUnwrap(storedRecord)
        XCTAssertEqual(stored.binding, "pro-1"); XCTAssertTrue(stored.dirty)
        XCTAssertEqual(stored.record.updatedAt, "2026-10-16T18:02:11.000Z")
    }

    func test_run_showsTheNewTranslation_evenWhenTheListenerWasReadingTheOriginal() async {
        let sut = await translated(in: library())
        sut.showOriginal = true
        XCTAssertFalse(sut.showsTranslation)
        await sut.translateTapped()
        await sut.run(using: FakeTextTranslator(), prepare: {})
        XCTAssertFalse(sut.showOriginal); XCTAssertTrue(sut.showsTranslation); XCTAssertEqual(sut.completedCount, 2)
    }

    func test_run_whenALanguageMustBeDownloaded_preparesFirst() async {
        let availability = FakeTranslationAvailability(); availability.answer = .needsDownload
        let sut = model(availability)
        await sut.load(library: library(), ref: ref, source: source(), target: "nl", auto: false)
        await sut.translateTapped()
        var prepared = 0
        await sut.run(using: FakeTextTranslator(), prepare: { prepared += 1 })
        XCTAssertEqual(prepared, 1); XCTAssertEqual(sut.translated?.title, "nl:Title")
    }

    func test_run_whenPreparingThrows_cancellationGoesIdle_andAnyOtherErrorFails() async {
        let cases: [(Error, EpisodeTranslationModel.Phase)] = [(CancellationError(), .idle), (URLError(.notConnectedToInternet), .failed)]
        for (error, phase) in cases {
            let availability = FakeTranslationAvailability(); availability.answer = .needsDownload
            let translator = FakeTextTranslator()
            let sut = model(availability)
            await sut.load(library: library(), ref: ref, source: source(), target: "nl", auto: false)
            await sut.translateTapped()
            await sut.run(using: translator, prepare: { throw error })
            XCTAssertEqual(sut.phase, phase, "\(error)"); XCTAssertNil(sut.request); XCTAssertNil(sut.translated)
            XCTAssertTrue(translator.calls.isEmpty, "nothing is translated when the language never arrived")
        }
    }

    func test_run_failure_showsFailed_andSavesNothing() async throws {
        let shared = library()
        let translator = FakeTextTranslator(); translator.failure = URLError(.cannotConnectToHost)
        let sut = model(FakeTranslationAvailability())
        await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: false)
        await sut.translateTapped()
        await sut.run(using: translator, prepare: {})
        XCTAssertEqual(sut.phase, .failed); XCTAssertNil(sut.translated)
        let stored = try await savedTranslation(in: shared)
        XCTAssertNil(stored)
    }

    func test_run_withNoJobWaiting_doesNothing() async {
        let translator = FakeTextTranslator()
        let sut = model(FakeTranslationAvailability())
        await sut.run(using: translator, prepare: {})
        await sut.load(library: library(), ref: ref, source: source(), target: "nl", auto: false)
        await sut.run(using: translator, prepare: {})
        XCTAssertTrue(translator.calls.isEmpty); XCTAssertEqual(sut.phase, .idle); XCTAssertNil(sut.translated)
    }

    func test_EDGE_noEpisodeIdentity_translatesForThisVisitOnly() async {
        let sut = model(FakeTranslationAvailability())
        await sut.load(library: library(), ref: nil, source: source(), target: "nl", auto: false)
        await sut.translateTapped()
        await sut.run(using: FakeTextTranslator(), prepare: {})
        XCTAssertEqual(sut.translated?.title, "nl:Title")
        let all = await TranslationRecordStore(directory: directory).all()
        XCTAssertEqual(all, [])
    }

    func test_EDGE_aTargetChangedWhileTheJobRan_discardsItsResult() async {
        let sut = model(FakeTranslationAvailability())
        await sut.load(library: library(), ref: ref, source: source(), target: "nl", auto: false)
        await sut.translateTapped()
        await sut.load(library: library(), ref: ref, source: source(), target: "de", auto: false)
        await sut.run(using: FakeTextTranslator(), prepare: {})
        XCTAssertNil(sut.translated); XCTAssertEqual(sut.phase, .idle)
    }

    // MARK: A late answer is never applied

    func test_EDGE_aSourceChangedWhileTheJobRan_discardsItsResult_andSavesNothing() async throws {
        let shared = library()
        let translator = FakeTextTranslator()
        let sut = model(FakeTranslationAvailability())
        await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: false)
        await sut.translateTapped()
        translator.beforeAnswer = { await sut.load(library: shared, ref: self.ref, source: self.source(title: "New title"), target: "nl", auto: false) }
        await sut.run(using: translator, prepare: {})
        XCTAssertEqual(translator.calls.count, 1, "the job did run")
        XCTAssertNil(sut.translated); XCTAssertEqual(sut.phase, .idle); XCTAssertNil(sut.request); XCTAssertEqual(sut.completedCount, 0)
        let stored = try await savedTranslation(in: shared)
        XCTAssertNil(stored, "a translation of the old text is not filed under the new text")
    }

    func test_EDGE_aCancelledJob_savesNothing_andGoesIdle() async throws {
        let shared = library()
        let translator = FakeTextTranslator()
        let sut = model(FakeTranslationAvailability())
        await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: false)
        await sut.translateTapped()
        translator.beforeAnswer = { withUnsafeCurrentTask { $0?.cancel() } }   // the sheet went away; the engine still answers
        let job = Task { await sut.run(using: translator, prepare: {}) }
        await job.value
        XCTAssertEqual(translator.calls.count, 1, "the engine did answer")
        XCTAssertNil(sut.translated); XCTAssertEqual(sut.phase, .idle); XCTAssertNil(sut.request); XCTAssertEqual(sut.completedCount, 0)
        let stored = try await savedTranslation(in: shared)
        XCTAssertNil(stored)
    }

    func test_remove_whileAJobRuns_dropsItsAnswer_andItsFailure() async throws {
        for failure in [nil, URLError(.cannotConnectToHost)] as [Error?] {
            try? FileManager.default.removeItem(at: directory)
            let shared = library()
            let translator = FakeTextTranslator(); translator.failure = failure
            let sut = await translated(in: shared)
            await sut.translateTapped()                       // "Translate again"
            translator.beforeAnswer = { await sut.remove() }  // the listener removes the translation meanwhile
            await sut.run(using: translator, prepare: {})
            let why = failure == nil ? "answer" : "failure"
            XCTAssertEqual(translator.calls.count, 1, why)
            XCTAssertNil(sut.translated, why); XCTAssertEqual(sut.phase, .idle, "\(why): not completed, not failed")
            XCTAssertNil(sut.request, why); XCTAssertEqual(sut.completedCount, 1, why)
            let stored = try await savedTranslation(in: shared)
            XCTAssertNil(stored, "\(why): a removed translation does not come back when the old job answers")
        }
    }

    func test_remove_whileTheLanguageDownloads_withdrawsTheJob() async throws {
        let availability = FakeTranslationAvailability(); availability.answer = .needsDownload
        let translator = FakeTextTranslator()
        let shared = library()
        let sut = model(availability)
        await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: false)
        await sut.translateTapped()
        XCTAssertEqual(sut.phase, .downloading)
        await sut.run(using: translator, prepare: { await sut.remove() })
        XCTAssertEqual(sut.phase, .idle, "the download finishing does not revive a withdrawn job")
        XCTAssertNil(sut.request); XCTAssertNil(sut.translated); XCTAssertEqual(sut.completedCount, 0)
        XCTAssertTrue(translator.calls.isEmpty, "a withdrawn job does not ask the engine after its download")
        let stored = try await savedTranslation(in: shared)
        XCTAssertNil(stored)
    }

    func test_aWithdrawnJobEnding_doesNotEndTheLiveOne() async {
        let cases: [(Error?, Bool)] = [(nil, true), (URLError(.cannotConnectToHost), false)]   // (the engine fails, the task is cancelled)
        for (failure, cancels) in cases {
            let translator = FakeTextTranslator(); translator.failure = failure
            let sut = model(FakeTranslationAvailability())
            await sut.load(library: library(), ref: ref, source: source(), target: "nl", auto: false)
            await sut.translateTapped()                                    // job 1
            translator.beforeAnswer = {
                await sut.remove()                                         // job 1 is withdrawn,
                await sut.translateTapped()                                // and job 2 starts with an equal request
                if cancels { withUnsafeCurrentTask { $0?.cancel() } }
            }
            let first = Task { await sut.run(using: translator, prepare: {}) }
            await first.value                                              // job 1 ends by cancellation or by an error
            let why = cancels ? "cancelled" : "failed"
            XCTAssertNotNil(sut.request, "\(why): job 2 is still the model's")
            XCTAssertEqual(sut.phase, .translating, "\(why): not idle and not failed"); XCTAssertEqual(sut.requestCount, 2, why)
        }
    }

    func test_aJobAnotherSessionAlreadyFinished_isNotAppliedTwice() async {
        let sut = model(FakeTranslationAvailability())
        await sut.load(library: library(), ref: ref, source: source(), target: "nl", auto: false)
        await sut.translateTapped()
        let translator = FakeTextTranslator()
        let other = FakeTextTranslator()
        // A second session for the same job finishes while the first is still waiting for the engine.
        // And a second tap starts a new job meanwhile; only `start`'s bump keeps the first session from applying its answer to it.
        translator.beforeAnswer = { await sut.run(using: other, prepare: {}); await sut.translateTapped() }
        await sut.run(using: translator, prepare: {})
        XCTAssertEqual(other.calls.count, 1); XCTAssertEqual(translator.calls.count, 1)
        XCTAssertEqual(sut.completedCount, 1, "one job, one completion"); XCTAssertEqual(sut.translated?.title, "nl:Title")
        XCTAssertEqual(sut.phase, .translating, "the second tap's job is still waiting for its own session")
        XCTAssertNotNil(sut.request); XCTAssertEqual(sut.requestCount, 2)
    }

    /// A tap whose question was overtaken by a target change (with Always translate on) lets the new pair's Always translate
    /// step run; the load's own step had stood down because the tap held the phase.
    func test_translateTapped_overtakenByANewTarget_startsAlwaysTranslateForTheNewPair() async {
        let availability = FakeTranslationAvailability(); availability.answer = .needsDownload
        let shared = library()
        let sut = model(availability)
        await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: true)
        XCTAssertNil(sut.request, "a pair that needs a download waits for a tap")
        availability.beforeAnswer = {
            availability.beforeAnswer = nil
            availability.answer = .installed
            await sut.load(library: shared, ref: self.ref, source: self.source(), target: "de", auto: true)
        }
        await sut.translateTapped()
        XCTAssertEqual(sut.request, EpisodeTranslationModel.Request(source: "en", target: "de"))
        XCTAssertEqual(sut.phase, .translating)
    }

    func test_aNewTarget_clearsATerminalPhase_andAlwaysTranslateRuns() async {
        for how in ["unavailable", "failed"] {
            let availability = FakeTranslationAvailability()
            let shared = library()
            let sut = model(availability)
            if how == "unavailable" {
                availability.answer = .unsupported
                await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: false)
                await sut.translateTapped()
                XCTAssertEqual(sut.phase, .unavailable)
            } else {
                let translator = FakeTextTranslator(); translator.failure = URLError(.cannotConnectToHost)
                await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: false)
                await sut.translateTapped()
                await sut.run(using: translator, prepare: {})
                XCTAssertEqual(sut.phase, .failed)
            }
            availability.answer = .installed
            await sut.load(library: shared, ref: ref, source: source(), target: "de", auto: true)
            XCTAssertEqual(sut.request, EpisodeTranslationModel.Request(source: "en", target: "de"), "\(how): a statement about the old pair is gone")
            XCTAssertEqual(sut.phase, .translating, how)
        }
    }

    // MARK: Nothing to translate is not a failure

    func test_EDGE_aSourceWithNoLetterToTranslate_endsIdle_notFailed() async throws {
        for auto in [false, true] {
            try? FileManager.default.removeItem(at: directory)
            let shared = library()
            // Notes that are only a number: the sheet offers Translate (there is text), but no string has a letter.
            let numbers = source(title: "123", notes: "<p>42</p>")
            let translator = FakeTextTranslator()
            let sut = model(FakeTranslationAvailability())
            await sut.load(library: shared, ref: ref, source: numbers, target: "nl", auto: auto)
            if !auto { await sut.translateTapped() }
            XCTAssertNotNil(sut.request, "auto \(auto): the job was started")
            await sut.run(using: translator, prepare: {})
            XCTAssertTrue(translator.calls.isEmpty, "the engine is never asked")
            XCTAssertEqual(sut.phase, .idle, "auto \(auto): never the failed message"); XCTAssertNil(sut.translated); XCTAssertNil(sut.request)
            XCTAssertEqual(sut.completedCount, 0)
            let stored = try await savedTranslation(in: shared)
            XCTAssertNil(stored)
        }
    }

    // MARK: Freshness and the limit

    func test_load_marksASavedTranslationOutOfDate_andAlwaysTranslateMakesItAgain() async throws {
        let shared = library()
        await shared.save(TranslationRecord(feedUrl: "https://example.com/feed.xml", guid: "ep", enclosureUrl: "https://cdn.example.com/a.mp3",
                                            kind: .translation, lang: "nl", updatedAt: "2026-10-01T00:00:00.000Z",
                                            source: TranslationSourceHashes(title: TranslationHashes.sha256Hex("Old title")),
                                            text: TranslationText(title: "Oude titel")))
        let sut = model(FakeTranslationAvailability())
        await sut.load(library: shared, ref: ref, source: source(title: "New title"), target: "nl", auto: false)
        XCTAssertTrue(sut.isOutOfDate)
        XCTAssertEqual(sut.translated?.title, "Oude titel", "out of date is a label, never a hide")
        XCTAssertNil(sut.request)
        await sut.load(library: shared, ref: ref, source: source(title: "New title"), target: "nl", auto: true)
        XCTAssertNotNil(sut.request)
    }

    func test_roundTrip_aTranslationJustMade_readsFresh_untilTheSourceChanges() async throws {
        let rich = { (title: String, notes: String, chapter: String, generation: Int) in
            self.source(title: title, notes: notes,
                        chapters: [TranslatedChapter(startSec: 0, title: "Intro"), TranslatedChapter(startSec: 61.5, title: chapter)],
                        ultra: UltraTextSource(generation: generation, summary: "Summary", keyPoints: ["Point"],
                                               moments: [TranslatedUltraItem(id: "m1", title: "Moment")],
                                               topics: [TranslatedUltraItem(id: "t1", title: "Topic", summary: "About it")]))
        }
        let notes = "<p>Show <a href=\"https://example.com/x\">notes</a></p><ul><li>One</li></ul>"
        let sut = model(FakeTranslationAvailability())
        await sut.load(library: library(), ref: ref, source: rich("Title", notes, "Part two", 2), target: "nl", auto: false)
        XCTAssertFalse(sut.isOutOfDate, "nothing is saved yet")
        await sut.translateTapped()
        await sut.run(using: FakeTextTranslator(), prepare: {})
        XCTAssertNotNil(sut.translated)

        // A new library over the same folder reads the record back from disk, as the next visit does.
        await sut.load(library: library(), ref: ref, source: rich("Title", notes, "Part two", 2), target: "nl", auto: false)
        XCTAssertNotNil(sut.translated)
        XCTAssertFalse(sut.isOutOfDate, "hashed the way the translator hashed: source.hashes of the very source loaded")

        // Each part of the source, changed on its own, reads as out of date, and the translation is still shown.
        let changes: [(String, EpisodeTextSource)] = [
            ("title", rich("New title", notes, "Part two", 2)),
            ("notes", rich("Title", notes + "<p>More</p>", "Part two", 2)),
            ("a chapter title", rich("Title", notes, "Part 2", 2)),
            ("a newer Ultra run", rich("Title", notes, "Part two", 3)),
        ]
        for (what, changed) in changes {
            await sut.load(library: library(), ref: ref, source: changed, target: "nl", auto: false)
            XCTAssertTrue(sut.isOutOfDate, what); XCTAssertNotNil(sut.translated, "\(what): and still shown")
        }
        await sut.load(library: library(), ref: ref, source: rich("Title", notes, "Part two", 2), target: "nl", auto: false)
        XCTAssertFalse(sut.isOutOfDate, "back to the translated text: fresh again")
    }

    func test_load_showsTheLimit_onlyForATranslationLimitDrop_andARerunClearsIt() async throws {
        for (code, shows) in [("translation_limit", true), ("too_large", false), ("bad_identity", false)] {
            try? FileManager.default.removeItem(at: directory)
            let shared = library()
            let sut = model(FakeTranslationAvailability())
            await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: false)
            await sut.translateTapped()
            await sut.run(using: FakeTextTranslator(), prepare: {})
            await shared.markPushed(await shared.pending(binding: "pro-1"), dropped: [0: code])
            await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: false)
            XCTAssertEqual(sut.syncLimitReached, shows, code)
            await sut.translateTapped()
            await sut.run(using: FakeTextTranslator(), prepare: {})
            XCTAssertFalse(sut.syncLimitReached, "\(code): a new translation is a change, and goes up again")
        }
    }

    // MARK: What the screen reads

    func test_overlays_followTheShownTranslation_andTheRevisionMovesOnlyWhenItChanges() async throws {
        let shared = library()
        let rich = source(chapters: [TranslatedChapter(startSec: 0, title: "Intro"), TranslatedChapter(startSec: 61.5, title: "Part two")],
                          ultra: UltraTextSource(generation: 2, summary: "Summary", keyPoints: ["Point"], moments: [], topics: []))
        let sut = model(FakeTranslationAvailability())
        await sut.load(library: shared, ref: ref, source: rich, target: "nl", auto: false)
        XCTAssertEqual(sut.chapterTitleOverlay, [:]); XCTAssertNil(sut.ultraOverlay)
        let beforeRun = sut.loadRevision

        await sut.translateTapped()
        await sut.run(using: FakeTextTranslator(), prepare: {})
        XCTAssertEqual(sut.chapterTitleOverlay, [0: "nl:Intro", 61.5: "nl:Part two"])
        XCTAssertEqual(sut.ultraOverlay?.summary, "nl:Summary")
        XCTAssertEqual(sut.ultraOverlay?.keyPoint(at: 0, of: 1), "nl:Point")
        let afterRun = sut.loadRevision
        XCTAssertGreaterThan(afterRun, beforeRun)

        await sut.load(library: shared, ref: ref, source: rich, target: "nl", auto: false)
        XCTAssertEqual(sut.loadRevision, afterRun, "reading the same translation again is not a change: the notes are not drawn again")
        XCTAssertEqual(sut.chapterTitleOverlay.count, 2)

        await sut.remove()
        XCTAssertEqual(sut.chapterTitleOverlay, [:]); XCTAssertNil(sut.ultraOverlay)
        XCTAssertGreaterThan(sut.loadRevision, afterRun)
    }

    func test_aNewTarget_clearsEverythingThatBelongedToTheOldOne() async throws {
        let shared = library()
        let rich = source(chapters: [TranslatedChapter(startSec: 0, title: "Intro")],
                          ultra: UltraTextSource(generation: 2, summary: "Summary", keyPoints: [], moments: [], topics: []))
        let sut = await translated(in: shared, source: rich)
        await shared.markPushed(await shared.pending(binding: "pro-1"), dropped: [0: "translation_limit"])
        await sut.load(library: shared, ref: ref, source: source(title: "Changed", chapters: rich.chapters, ultra: rich.ultra), target: "nl", auto: false)
        sut.showOriginal = true
        XCTAssertTrue(sut.isOutOfDate); XCTAssertTrue(sut.syncLimitReached); XCTAssertNotNil(sut.translated)
        XCTAssertFalse(sut.chapterTitleOverlay.isEmpty); XCTAssertNotNil(sut.ultraOverlay)
        let revision = sut.loadRevision

        await sut.load(library: shared, ref: ref, source: rich, target: "de", auto: false)
        XCTAssertNil(sut.translated); XCTAssertFalse(sut.isOutOfDate); XCTAssertFalse(sut.syncLimitReached); XCTAssertFalse(sut.showOriginal)
        XCTAssertEqual(sut.chapterTitleOverlay, [:]); XCTAssertNil(sut.ultraOverlay)
        XCTAssertGreaterThan(sut.loadRevision, revision); XCTAssertEqual(sut.target, "de")

        // The reset belongs to the target change itself, not to finding no record: a load without an episode identity clears it too.
        await sut.load(library: shared, ref: ref, source: rich, target: "nl", auto: false)
        XCTAssertTrue(sut.syncLimitReached)
        await sut.load(library: shared, ref: nil, source: rich, target: "fr", auto: false)
        XCTAssertFalse(sut.syncLimitReached); XCTAssertFalse(sut.isOutOfDate); XCTAssertNil(sut.translated)
    }

    // MARK: A load that was replaced does nothing

    func test_load_whenItsTaskWasCancelled_changesNothing() async throws {
        let shared = library()
        let identity = ref
        let shown = source()

        // Cancelled while the engine was asked whether the pair is ready: no job starts.
        let availability = FakeTranslationAvailability()
        let late = model(availability)
        availability.beforeAnswer = { withUnsafeCurrentTask { $0?.cancel() } }
        let second = Task { await late.load(library: shared, ref: identity, source: shown, target: "nl", auto: true) }
        await second.value
        XCTAssertEqual(availability.asked, 1, "the question was asked")
        XCTAssertNil(late.request); XCTAssertEqual(late.phase, .idle); XCTAssertEqual(late.requestCount, 0)

        // Cancelled before the saved translation came back: it is not applied.
        _ = await translated(in: shared)
        let early = model(FakeTranslationAvailability())
        let first = Task { await early.load(library: shared, ref: identity, source: shown, target: "nl", auto: false) }
        first.cancel()
        await first.value
        XCTAssertNil(early.translated, "a newer load owns the model"); XCTAssertFalse(early.isOutOfDate)
    }

    func test_load_adoptsALocalRecord_whenAProProfileIsActive() async throws {
        let shared = library()
        binding = nil
        _ = await translated(in: shared)                   // made with no profile: local, nothing goes up
        let before = await shared.pending(binding: "pro-1")
        XCTAssertTrue(before.isEmpty)
        binding = "pro-1"
        let sut = model(FakeTranslationAvailability())
        await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: false)
        let after = await shared.pending(binding: "pro-1")
        XCTAssertEqual(after.count, 1, "opened under Pro, the local translation joins the profile")
        XCTAssertEqual(sut.translated?.title, "nl:Title")
    }

    // MARK: Remove

    func test_remove_tombstonesTheRecord_andShowsTheOriginal() async throws {
        let shared = library()
        let sut = model(FakeTranslationAvailability())
        await sut.load(library: shared, ref: ref, source: source(), target: "nl", auto: false)
        await sut.translateTapped()
        await sut.run(using: FakeTextTranslator(), prepare: {})
        await sut.remove()
        XCTAssertNil(sut.translated); XCTAssertFalse(sut.showsTranslation)
        let pending = await shared.pending(binding: "pro-1")
        XCTAssertTrue(!pending.isEmpty && pending.allSatisfy { $0.record.deleted == true })
    }

    func test_remove_clearsWhatTheSheetShowed_evenWithNoEpisodeIdentity() async {
        let sut = model(FakeTranslationAvailability())
        await sut.load(library: library(), ref: nil, source: source(), target: "nl", auto: false)
        await sut.translateTapped()
        await sut.run(using: FakeTextTranslator(), prepare: {})
        sut.showOriginal = true
        await sut.remove()
        XCTAssertNil(sut.translated); XCTAssertFalse(sut.showOriginal); XCTAssertEqual(sut.phase, .idle); XCTAssertFalse(sut.isOutOfDate)
    }
}

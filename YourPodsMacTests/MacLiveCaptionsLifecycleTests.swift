import XCTest
@testable import YourPods

@MainActor
final class MacLiveCaptionsLifecycleTests: XCTestCase {
    func test_initialLoadAndClockTicksPauseSpeedAndSeeksUseOnlyRetainedValues() async {
        let context = CaptionContextBox(captionContext())
        let record = captionRecord(cues: [captionCue("first", 0, 2), captionCue("second", 4, 3)])
        var loads = 0
        let subject = LiveCaptionsController(currentContext: { context.read() }, load: { _ in loads += 1; return record })
        await subject.refresh()
        XCTAssertEqual(loads, 1)
        let readsAfterLoad = context.reads
        let rows: [(Double, Bool, Float, LiveCaptionState)] = [
            (1, true, 1, .caption(record.cues[0])), (1, false, 1, .caption(record.cues[0])),
            (1, false, 3, .caption(record.cues[0])), (4, true, 2, .caption(record.cues[1])),
            (0.5, true, 0.5, .caption(record.cues[0])), (3, true, 2, .gap), (7, false, 1, .gap)
        ]
        for (position, playing, rate, state) in rows {
            subject.tick(position: position, isPlaying: playing, playbackRate: rate)
            XCTAssertEqual(subject.presentation, .ready(state))
        }
        XCTAssertEqual(loads, 1, "The sole source-work boundary must stay untouched by every clock tick")
        XCTAssertEqual(context.reads, readsAfterLoad, "Ticks are in-memory projection, not source preflight")
    }

    func test_hiddenLockedAndNoEpisodeNeverStartSourceWork() async {
        var hidden = captionContext(); hidden.isVisible = false
        var locked = captionContext(); locked.isUnlocked = false
        var empty = captionContext(); empty.request = nil
        for (context, expected) in [(hidden, LiveCaptionsPresentation.hidden), (locked, .locked), (empty, .ready(.noEpisode))] {
            var loads = 0
            let subject = LiveCaptionsController(currentContext: { context }, load: { _ in loads += 1; return captionRecord() })
            await subject.refresh()
            XCTAssertEqual(subject.presentation, expected)
            XCTAssertEqual(loads, 0)
        }
    }

    func test_sameRequestDoesNotReloadUntilExplicitRetryOrOwnershipEvent() async {
        let box = CaptionContextBox(captionContext())
        var loads = 0
        let subject = LiveCaptionsController(currentContext: { box.read() }, load: { _ in loads += 1; return captionRecord() })
        await subject.refresh()
        await subject.refresh()
        XCTAssertEqual(loads, 1)
        subject.tick(position: 1, isPlaying: true, playbackRate: 1)
        XCTAssertEqual(subject.presentation, .ready(.caption(captionCue("caption", 0, 10))))
    }

    func test_sameGUIDOtherFeedCancelsOldLoadAndNeverPublishesItsText() async {
        let old = captionContext()
        let other = captionDescriptor(feed: "https://other.example/feed")
        let box = CaptionContextBox(old)
        let entered = expectation(description: "first source entered")
        let pause = CaptionSuspension(record: captionRecord("old"), entered: entered)
        let subject = LiveCaptionsController(currentContext: { box.read() }, load: { request in
            if request.sourceKey.episodeID.feedURL == old.request?.sourceKey.episodeID.feedURL { return try await pause.load() }
            return captionRecord("new", episode: other)
        })
        let first = Task { await subject.refresh() }
        await fulfillment(of: [entered], timeout: 1)
        XCTAssertEqual(subject.presentation, .loading)
        box.value = captionContext(episode: other)
        await subject.refresh()
        subject.tick(position: 1, isPlaying: true, playbackRate: 1)
        XCTAssertEqual(subject.presentation, .ready(.caption(captionCue("new", 0, 10))))
        pause.release()
        await first.value
        XCTAssertTrue(pause.resumedCancelled)
        XCTAssertEqual(subject.presentation, .ready(.caption(captionCue("new", 0, 10))))
    }

    func test_eachSourceAndLifetimeDimensionRejectsLatePublicationEvenBeforeObserverRefresh() async {
        let changes: [(String, (inout LiveCaptionsContext) -> Void)] = [
            ("same GUID another feed", { $0.request?.sourceKey = .init(episode: captionDescriptor(feed: "https://two.example/feed"), preferenceRevision: 0, transcriptRevision: 0, generatorAvailable: true) }),
            ("original audio", { $0.request?.sourceKey = .init(episode: captionDescriptor(audio: "https://one.example/new.mp3"), preferenceRevision: 0, transcriptRevision: 0, generatorAvailable: true) }),
            ("publisher URL", { $0.request?.sourceKey = .init(episode: captionDescriptor(publisher: "https://one.example/new.vtt"), preferenceRevision: 0, transcriptRevision: 0, generatorAvailable: true) }),
            ("publisher MIME", { $0.request?.sourceKey = .init(episode: captionDescriptor(type: "application/srt"), preferenceRevision: 0, transcriptRevision: 0, generatorAvailable: true) }),
            ("preference", { $0.request?.sourceKey = .init(episode: captionDescriptor(), preferenceRevision: 1, transcriptRevision: 0, generatorAvailable: true) }),
            ("transcript revision", { $0.request?.sourceKey = .init(episode: captionDescriptor(), preferenceRevision: 0, transcriptRevision: 1, generatorAvailable: true) }),
            ("source choice", { $0.request?.sourceKey = .init(episode: captionDescriptor(), preferenceRevision: 0, transcriptRevision: 0, generatorAvailable: true, selectedSource: .generatedOnThisMac) }),
            ("generator availability", { $0.request?.sourceKey = .init(episode: captionDescriptor(), preferenceRevision: 0, transcriptRevision: 0, generatorAvailable: false) }),
            ("preference value", { $0.request?.preferGenerated = true }),
            ("store revision", { $0.request?.storeRevision += 1 }),
            ("source request ABA", { $0.request?.sourceRequestRevision += 1 }),
            ("input fingerprint", { $0.request?.currentInputSource = captionInput(size: 999) }),
            ("gate revoked", { $0.isUnlocked = false }),
            ("gate ABA", { $0.gateRevision += 1 }),
            ("window closed", { $0.isVisible = false }),
            ("window ABA", { $0.visibilityRevision += 1 }),
            ("episode cleared", { $0.request = nil })
        ]
        for (name, change) in changes {
            let box = CaptionContextBox(captionContext())
            let entered = expectation(description: name)
            let pause = CaptionSuspension(record: captionRecord("obsolete"), entered: entered)
            let subject = LiveCaptionsController(currentContext: { box.read() }, load: { _ in try await pause.load() })
            let task = Task { await subject.refresh() }
            await fulfillment(of: [entered], timeout: 1)
            change(&box.value)
            pause.release()
            await task.value
            subject.tick(position: 1, isPlaying: true, playbackRate: 1)
            XCTAssertNotEqual(subject.presentation, .ready(.caption(captionCue("obsolete", 0, 10))), name)
        }
    }

    func test_preferenceStoreAndGeneratedRevisionEventsReloadCurrentSourceOnce() async {
        let box = CaptionContextBox(captionContext())
        var loads = 0
        let subject = LiveCaptionsController(currentContext: { box.read() }, load: { _ in loads += 1; return captionRecord("version \(loads)") })
        await subject.refresh()
        let changes: [(inout LiveCaptionsContext) -> Void] = [
            { $0.request?.sourceKey = .init(episode: captionDescriptor(), preferenceRevision: 1, transcriptRevision: 0, generatorAvailable: true) },
            { $0.request?.storeRevision += 1 },
            { $0.request?.sourceKey = .init(episode: captionDescriptor(), preferenceRevision: 1, transcriptRevision: 1, generatorAvailable: true) }
        ]
        for (index, change) in changes.enumerated() {
            change(&box.value)
            await subject.refresh()
            await subject.refresh()
            subject.tick(position: 1, isPlaying: false, playbackRate: 1)
            XCTAssertEqual(loads, index + 2)
            XCTAssertEqual(subject.presentation, .ready(.caption(captionCue("version \(index + 2)", 0, 10))))
        }
    }

    // MARK: - mactx-3: an event for some other episode must not blank the captions on screen

    func test_relation_tableClassifiesEachDimensionOfTheContext() {
        typealias Relation = LiveCaptionsContext.Relation
        let base = captionContext()
        let flap = captionContext(input: captionInput())
        let rows: [(String, LiveCaptionsContext, LiveCaptionsContext, TranscriptRecordSource?, Relation)] = [
            ("identical", base, base, .publisher, .same),
            ("store revision", base, mutated(base) { $0.request?.storeRevision += 1 }, .publisher, .contentOnly),
            ("download settled", base, mutated(base) { $0.request?.sourceRequestRevision += 1 }, .publisher, .contentOnly),
            ("generated revision", base, captionContext(transcriptRevision: 1), .publisher, .contentOnly),
            ("proof appears, publisher shown", base, flap, .publisher, .unaffected),
            ("proof flaps away, publisher shown", flap, base, .publisher, .unaffected),
            ("proof flaps away, nothing found", flap, base, nil, .unaffected),
            ("proof flaps away, generated shown", flap, base, .generatedOnThisMac, .replaced),
            ("proof changes, generated shown", flap, captionContext(input: captionInput(size: 999)), .generatedOnThisMac, .replaced),
            ("proof and revision, publisher shown", base, mutated(flap) { $0.request?.storeRevision += 1 }, .publisher, .contentOnly),
            ("another episode", base, captionContext(episode: captionDescriptor(guid: "other")), .publisher, .replaced),
            ("audio replaced", base, captionContext(episode: captionDescriptor(audio: "https://one.example/new.mp3")), .publisher, .replaced),
            ("publisher URL", base, captionContext(episode: captionDescriptor(publisher: "https://one.example/new.vtt")), .publisher, .replaced),
            ("preference revision", base, captionContext(preference: 1), .publisher, .replaced),
            ("source choice", base, captionContext(source: .generatedOnThisMac), .publisher, .replaced),
            ("preference value", base, mutated(base) { $0.request?.preferGenerated = true }, .publisher, .replaced),
            ("episode cleared", base, mutated(base) { $0.request = nil }, .publisher, .replaced),
            ("window closed", base, mutated(base) { $0.isVisible = false }, .publisher, .replaced),
            ("window ABA", base, mutated(base) { $0.visibilityRevision += 1 }, .publisher, .replaced),
            ("gate revoked", base, mutated(base) { $0.isUnlocked = false }, .publisher, .replaced),
            ("gate ABA", base, mutated(base) { $0.gateRevision += 1 }, .publisher, .replaced)
        ]
        for (name, loaded, new, source, expected) in rows {
            XCTAssertEqual(new.relation(toLoaded: loaded, loadedRecordSource: source), expected, name)
        }
    }

    func test_contentOnlyChangeKeepsTheCaptionOnScreenUntilTheNewRecordArrives() async {
        let box = CaptionContextBox(captionContext())
        var loads = 0
        let entered = expectation(description: "quiet reload")
        let pause = CaptionSuspension(record: captionRecord("version 2"), entered: entered)
        let subject = LiveCaptionsController(currentContext: { box.read() }, load: { _ in
            loads += 1
            return loads == 1 ? captionRecord("version 1") : try await pause.load()
        })
        await subject.refresh()
        subject.tick(position: 1, isPlaying: true, playbackRate: 1)
        XCTAssertEqual(subject.presentation, .ready(.caption(captionCue("version 1", 0, 10))))
        box.value.request?.sourceRequestRevision += 1      // some download settled
        box.value.request?.storeRevision += 1              // some transcript was saved
        subject.contextDidChange()
        XCTAssertEqual(subject.presentation, .ready(.caption(captionCue("version 1", 0, 10))), "no eager loading state")
        let reload = Task { await subject.refresh() }
        await fulfillment(of: [entered], timeout: 1)
        subject.tick(position: 2, isPlaying: true, playbackRate: 1)
        XCTAssertEqual(subject.presentation, .ready(.caption(captionCue("version 1", 0, 10))), "the old caption stays while the reload runs")
        pause.release()
        await reload.value
        subject.tick(position: 3, isPlaying: true, playbackRate: 1)
        XCTAssertEqual(subject.presentation, .ready(.caption(captionCue("version 2", 0, 10))))
        XCTAssertEqual(loads, 2)
    }

    func test_aQuietReloadSupersededMidFlightNeitherBlanksNorPublishesTheStaleRecord() async {
        let box = CaptionContextBox(captionContext())
        var loads = 0
        let entered = expectation(description: "first quiet reload")
        let pause = CaptionSuspension(record: captionRecord("obsolete"), entered: entered)
        let subject = LiveCaptionsController(currentContext: { box.read() }, load: { _ in
            loads += 1
            if loads == 2 { return try await pause.load() }
            return captionRecord(loads == 1 ? "version 1" : "version 3")
        })
        await subject.refresh()
        box.value.request?.storeRevision += 1
        subject.contextDidChange()
        let first = Task { await subject.refresh() }
        await fulfillment(of: [entered], timeout: 1)
        box.value.request?.storeRevision += 1              // another event lands before the reload finishes
        subject.contextDidChange()
        pause.release()
        await first.value
        subject.tick(position: 1, isPlaying: true, playbackRate: 1)
        XCTAssertEqual(subject.presentation, .ready(.caption(captionCue("version 1", 0, 10))), "the superseded result is dropped, the screen stays")
        await subject.refresh()
        subject.tick(position: 1, isPlaying: true, playbackRate: 1)
        XCTAssertEqual(subject.presentation, .ready(.caption(captionCue("version 3", 0, 10))))
        XCTAssertEqual(loads, 3)
    }

    func test_proofFlapsDuringAnotherEpisodesDownloadNeverTouchPublisherCaptions() async {
        let box = CaptionContextBox(captionContext(input: captionInput()))
        var loads = 0
        let subject = LiveCaptionsController(currentContext: { box.read() }, load: { _ in loads += 1; return captionRecord() })
        await subject.refresh()
        // Another episode's download withdraws every checked proof, then restores them.
        for proof in [nil, captionInput(), nil, captionInput()] {
            box.value.request?.currentInputSource = proof
            subject.contextDidChange()
            subject.tick(position: 1, isPlaying: true, playbackRate: 1)
            XCTAssertEqual(subject.presentation, .ready(.caption(captionCue("caption", 0, 10))))
            await subject.refresh()
        }
        XCTAssertEqual(loads, 1, "a publisher record does not depend on the input proof, so nothing reloads")
    }

    func test_generatedCaptionsStillDropWhenTheirInputProofIsWithdrawn() async {
        let proof = captionInput()
        let box = CaptionContextBox(captionContext(source: .generatedOnThisMac, input: proof))
        var loads = 0
        let subject = LiveCaptionsController(currentContext: { box.read() }, load: { _ in
            loads += 1
            return captionRecord("generated", source: .generatedOnThisMac, input: proof)
        })
        await subject.refresh()
        subject.tick(position: 1, isPlaying: true, playbackRate: 1)
        XCTAssertEqual(subject.presentation, .ready(.caption(captionCue("generated", 0, 10))))
        box.value.request?.currentInputSource = nil
        subject.contextDidChange()
        XCTAssertEqual(subject.presentation, .loading, "exact-proof timing is withdrawn at once")
        await subject.refresh()
        subject.tick(position: 1, isPlaying: true, playbackRate: 1)
        XCTAssertEqual(subject.presentation, .ready(.noTimedTranscript))
        XCTAssertEqual(loads, 2)
    }

    func test_contextChangesThatReplaceTheEpisodeOrLifetimeStillInvalidateAtOnce() async {
        let changes: [(String, (inout LiveCaptionsContext) -> Void, LiveCaptionsPresentation)] = [
            ("another episode", { $0 = captionContext(episode: captionDescriptor(guid: "other")) }, .loading),
            ("preference", { $0 = captionContext(preference: 1) }, .loading),
            ("episode cleared", { $0.request = nil }, .ready(.noEpisode)),
            ("gate revoked", { $0.isUnlocked = false; $0.gateRevision += 1 }, .locked),
            ("window closed", { $0.isVisible = false; $0.visibilityRevision += 1 }, .hidden)
        ]
        for (name, change, expected) in changes {
            let box = CaptionContextBox(captionContext())
            let subject = LiveCaptionsController(currentContext: { box.read() }, load: { _ in captionRecord() })
            await subject.refresh()
            change(&box.value)
            subject.contextDidChange()
            XCTAssertEqual(subject.presentation, expected, name)
        }
    }

    func test_closeCancelsOnlyLoadAndReopenUsesANewVisibilityLifetime() async {
        let box = CaptionContextBox(captionContext())
        let saved = captionRecord("saved")
        let entered = expectation(description: "open load")
        let pause = CaptionSuspension(record: captionRecord("old open"), entered: entered)
        var loads = 0
        let subject = LiveCaptionsController(currentContext: { box.read() }, load: { _ in
            loads += 1
            if loads == 1 { return try await pause.load() }
            return saved
        })
        let task = Task { await subject.refresh() }
        await fulfillment(of: [entered], timeout: 1)
        box.value.isVisible = false
        box.value.visibilityRevision += 1
        subject.invalidate()
        XCTAssertEqual(subject.presentation, .hidden)
        pause.release()
        await task.value
        XCTAssertTrue(pause.resumedCancelled)
        box.value.isVisible = true
        box.value.visibilityRevision += 1
        await subject.refresh()
        subject.tick(position: 1, isPlaying: true, playbackRate: 1)
        XCTAssertEqual(loads, 2)
        XCTAssertEqual(subject.presentation, .ready(.caption(saved.cues[0])))
        XCTAssertEqual(saved.transcript.items.first?.text, "saved")
    }

    func test_revocationImmediatelyClearsLoadedTextAndReunlockReloads() async {
        let box = CaptionContextBox(captionContext())
        var loads = 0
        let subject = LiveCaptionsController(currentContext: { box.read() }, load: { _ in loads += 1; return captionRecord() })
        await subject.refresh()
        subject.tick(position: 1, isPlaying: true, playbackRate: 1)
        XCTAssertEqual(subject.presentation, .ready(.caption(captionCue("caption", 0, 10))))
        box.value.isUnlocked = false
        box.value.gateRevision += 1
        subject.invalidate()
        XCTAssertEqual(subject.presentation, .locked)
        subject.tick(position: 2, isPlaying: true, playbackRate: 2)
        await subject.refresh()
        XCTAssertEqual(loads, 1)
        XCTAssertEqual(subject.presentation, .locked)
        box.value.isUnlocked = true
        box.value.gateRevision += 1
        await subject.refresh()
        subject.tick(position: 2, isPlaying: false, playbackRate: 2)
        XCTAssertEqual(loads, 2)
        XCTAssertEqual(subject.presentation, .ready(.caption(captionCue("caption", 0, 10))))
    }

    func test_revocationCancelsSuspendedWorkAndOldUnlockedLifetimeCannotPublish() async {
        let box = CaptionContextBox(captionContext())
        let entered = expectation(description: "gated load")
        let pause = CaptionSuspension(record: captionRecord("obsolete"), entered: entered)
        let subject = LiveCaptionsController(currentContext: { box.read() }, load: { _ in try await pause.load() })
        let task = Task { await subject.refresh() }
        await fulfillment(of: [entered], timeout: 1)
        box.value.isUnlocked = false
        box.value.gateRevision += 1
        subject.invalidate()
        pause.release()
        await task.value
        XCTAssertTrue(pause.resumedCancelled)
        XCTAssertEqual(subject.presentation, .locked)
    }

    func test_callerCancellationPropagatesToSuspendedSourceWithoutPublishingOrFailureUI() async {
        let context = captionContext()
        let entered = expectation(description: "caller owned load")
        let pause = CaptionSuspension(record: captionRecord(), entered: entered)
        let subject = LiveCaptionsController(currentContext: { context }, load: { _ in try await pause.load() })
        let task = Task { await subject.refresh() }
        await fulfillment(of: [entered], timeout: 1)
        task.cancel()
        pause.release()
        await task.value
        XCTAssertTrue(pause.resumedCancelled)
        XCTAssertNotEqual(subject.presentation, .failed)
        XCTAssertNotEqual(subject.presentation, .ready(.caption(captionCue("caption", 0, 10))))
    }

    func test_loadFailureHasExplicitStateAndRetriesWithoutClockTriggeredWork() async {
        let context = captionContext()
        var loads = 0
        let subject = LiveCaptionsController(currentContext: { context }, load: { _ in
            loads += 1
            if loads == 1 { throw CaptionFixtureError.unavailable }
            return captionRecord("retry")
        })
        await subject.refresh()
        XCTAssertEqual(subject.presentation, .failed)
        for position in [0.0, 1, 4] { subject.tick(position: position, isPlaying: true, playbackRate: 2) }
        XCTAssertEqual(loads, 1)
        XCTAssertEqual(subject.presentation, .failed)
        await subject.refresh()
        subject.tick(position: 1, isPlaying: false, playbackRate: 1)
        XCTAssertEqual(loads, 2)
        XCTAssertEqual(subject.presentation, .ready(.caption(captionCue("retry", 0, 10))))
    }

    func test_returnedRecordMustMatchExactCompositeAudioAndExplicitSource() async {
        let context = captionContext(source: .publisher)
        let records = [captionRecord(episode: captionDescriptor(guid: "another-guid")), captionRecord(episode: captionDescriptor(feed: "https://other.example/feed")),
                       captionRecord(episode: captionDescriptor(audio: "https://one.example/replaced.mp3")),
                       captionRecord(episode: captionDescriptor(publisher: "https://one.example/replaced.vtt")),
                       captionRecord(episode: captionDescriptor(type: "application/srt")),
                       captionRecord(source: .generatedOnThisMac, input: captionInput())]
        for record in records {
            let subject = LiveCaptionsController(currentContext: { context }, load: { _ in record })
            await subject.refresh()
            subject.tick(position: 1, isPlaying: true, playbackRate: 1)
            XCTAssertEqual(subject.presentation, .ready(.noTimedTranscript))
        }
    }

    func test_generatedTimingRequiresExactKnownInputButSavedTextStaysFreelyReadable() async {
        let exact = captionInput()
        let cases: [(DownloadSourceIdentity?, DownloadSourceIdentity?, Bool)] = [
            (exact, exact, true), (nil, exact, false), (exact, nil, false),
            (captionInput(feed: "https://other.example/feed"), exact, false),
            (captionInput(audio: "https://one.example/replaced.mp3"), exact, false),
            (captionInput(size: 301), exact, false), (captionInput(modified: 101), exact, false),
            (captionInput(feed: "https://other.example/feed"), captionInput(feed: "https://other.example/feed"), false),
            (captionInput(audio: "https://one.example/replaced.mp3"), captionInput(audio: "https://one.example/replaced.mp3"), false)
        ]
        for (savedInput, currentInput, usable) in cases {
            let record = captionRecord("saved generated", source: .generatedOnThisMac, input: savedInput)
            let context = captionContext(source: .generatedOnThisMac, input: currentInput)
            let subject = LiveCaptionsController(currentContext: { context }, load: { _ in record })
            await subject.refresh()
            subject.tick(position: 1, isPlaying: true, playbackRate: 1)
            XCTAssertEqual(subject.presentation, .ready(usable ? .caption(record.cues[0]) : .noTimedTranscript))
            let reader = TranscriptSourceAccess(generator: CaptionSavedReader(record), publisherLoader: { _, _ in nil })
            let readable = await reader.load(record.episode, preferGenerated: true, preferenceRevision: 0, transcriptRevision: 0)
            XCTAssertEqual(readable?.items.first?.text, "saved generated")
            if let readable { XCTAssertEqual(TranscriptSearchHelper.findMatches(query: "generated", in: readable), [0]) }
        }
    }

    func test_publisherTimingDoesNotRequireGeneratedInputFingerprintAndUntimedTextIsExplicit() async {
        for record in [captionRecord("publisher"), captionRecord(cues: [captionCue("plain text", 0, 0)])] {
            let context = captionContext(input: nil)
            let subject = LiveCaptionsController(currentContext: { context }, load: { _ in record })
            await subject.refresh()
            subject.tick(position: 1, isPlaying: false, playbackRate: 1)
            XCTAssertEqual(subject.presentation, .ready(record.cues[0].duration > 0 ? .caption(record.cues[0]) : .noTimedTranscript))
        }
    }

    func test_captionsUnlockPresentationWorksWithoutMainWindowAndSharesOneP5SheetOwner() {
        let presenter = MacUnlockPresenter()
        let captionUnlock = presenter.requestCallback(for: .liveCaptionsWindow)
        captionUnlock()
        XCTAssertEqual(presenter.activeContext, .liveCaptionsWindow)
        XCTAssertTrue(presenter.binding(for: .liveCaptionsWindow).wrappedValue)
        for context in MacUnlockPresentationContext.allCases where context != .liveCaptionsWindow {
            presenter.requestCallback(for: context)()
            presenter.binding(for: context).wrappedValue = false
            XCTAssertEqual(presenter.activeContext, .liveCaptionsWindow)
            XCTAssertFalse(presenter.binding(for: context).wrappedValue)
        }
        presenter.binding(for: .liveCaptionsWindow).wrappedValue = false
        XCTAssertNil(presenter.activeContext)
        presenter.requestCallback(for: .transcriptSearchWindow)()
        captionUnlock()
        XCTAssertEqual(presenter.activeContext, .transcriptSearchWindow)
    }
}

private func mutated(_ context: LiveCaptionsContext, _ change: (inout LiveCaptionsContext) -> Void) -> LiveCaptionsContext {
    var copy = context
    change(&copy)
    return copy
}

@MainActor
private final class CaptionContextBox {
    var value: LiveCaptionsContext
    private(set) var reads = 0
    init(_ value: LiveCaptionsContext) { self.value = value }
    func read() -> LiveCaptionsContext { reads += 1; return value }
}

/// Deliberately returns after cancellation so controller publication fencing is independently tested.
@MainActor
private final class CaptionSuspension {
    let record: TranscriptRecord
    let entered: XCTestExpectation
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var resumedCancelled = false
    init(record: TranscriptRecord, entered: XCTestExpectation) { self.record = record; self.entered = entered }
    func load() async throws -> TranscriptRecord? {
        entered.fulfill()
        if !released { await withCheckedContinuation { continuation = $0 } }
        resumedCancelled = Task.isCancelled
        return record
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
private enum CaptionFixtureError: Error { case unavailable }

@MainActor
private final class CaptionSavedReader: TranscriptGenerating {
    let speechIsAvailable = false
    let record: TranscriptRecord
    init(_ record: TranscriptRecord) { self.record = record }
    func transcript(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> Transcript? {
        id == record.episode.id && source == record.source ? record.transcript : nil
    }
    func readiness(for episode: TranscriptEpisodeDescriptor) async -> TranscriptGenerationReadiness { .speechUnavailable }
    func generate(_ episode: TranscriptEpisodeDescriptor, progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void) async throws -> Transcript { throw CaptionFixtureError.unavailable }
    func cancel(episodeID: TranscriptEpisodeID) {}
}

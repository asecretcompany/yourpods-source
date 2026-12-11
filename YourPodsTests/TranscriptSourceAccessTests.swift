import XCTest
@testable import YourPods

@MainActor
final class TranscriptSourceAccessTests: XCTestCase {
    func test_nilProviderLoadsPublisherTranscriptWithoutMacActions() async {
        let expected = Self.transcript("publisher")
        var fetches: [(String, String?)] = []
        let access = TranscriptSourceAccess(generator: nil) { url, type in
            fetches.append((url, type))
            return expected
        }

        let result = await access.load(Self.episode(), preferGenerated: false,
                                       preferenceRevision: 0, transcriptRevision: 0)

        XCTAssertEqual(result?.items.first?.text, "publisher")
        XCTAssertEqual(access.loadedSource, .publisher)
        XCTAssertEqual(fetches.count, 1)
        XCTAssertEqual(fetches.first?.0, "https://feed.example/transcript.vtt")
    }

    func test_savedGeneratedTranscriptLoadsWithoutPublisherURLEvenWhenGenerationIsUnavailable() async {
        let generated = Self.transcript("saved generated")
        let generator = GeneratorStub(ready: false, generated: generated)
        var publisherFetches = 0
        let access = TranscriptSourceAccess(generator: generator) { _, _ in
            publisherFetches += 1
            return nil
        }

        let result = await access.load(Self.episode(transcriptURL: nil), preferGenerated: true,
                                       preferenceRevision: 0, transcriptRevision: 3)

        XCTAssertEqual(result?.items.first?.text, "saved generated")
        XCTAssertEqual(access.loadedSource, .generatedOnThisMac)
        XCTAssertEqual(generator.readSources, [.generatedOnThisMac])
        XCTAssertEqual(generator.readinessCalls, 0, "Saved reading is independent of generation readiness")
        XCTAssertEqual(publisherFetches, 0)
    }

    func test_sourcePreferenceAndExplicitSelectionUseAvailableFallback() async {
        let generated = Self.transcript("generated")
        let publisher = Self.transcript("publisher")
        let generator = GeneratorStub(ready: true, generated: generated)
        let access = TranscriptSourceAccess(generator: generator) { _, _ in publisher }

        let publisherDefault = await access.load(Self.episode(), preferGenerated: false,
            preferenceRevision: 0, transcriptRevision: 0)
        XCTAssertEqual(publisherDefault?.items.first?.text, "publisher")
        XCTAssertEqual(access.loadedSource, .publisher)

        let generatedDefault = await access.load(Self.episode(), preferGenerated: true,
            preferenceRevision: 1, transcriptRevision: 0)
        XCTAssertEqual(generatedDefault?.items.first?.text, "generated")
        XCTAssertEqual(access.loadedSource, .generatedOnThisMac)

        let explicitPublisher = await access.load(Self.episode(), preferGenerated: true,
            preferenceRevision: 1, transcriptRevision: 0, selectedSource: .publisher)
        XCTAssertEqual(explicitPublisher?.items.first?.text, "publisher")
        XCTAssertEqual(access.loadedSource, .publisher)
    }

    func test_contentRevisionTracksAcceptedReplacementWithStableFirstCueAndIgnoresCanceledLoad() async {
        let firstCue = TranscriptItem(text: "unchanged first cue", start: 1, duration: 2)
        let original = Transcript(items: [firstCue, TranscriptItem(text: "old second cue", start: 4, duration: 2)],
                                  type: "text/plain")
        let replacement = Transcript(items: [firstCue, TranscriptItem(text: "new second cue", start: 4, duration: 2)],
                                     type: "text/plain")
        let gate = PublisherSuspension()
        var fetchCount = 0
        let access = TranscriptSourceAccess(generator: nil) { _, _ in
            fetchCount += 1
            if fetchCount == 1 { return original }
            if fetchCount == 2 { return replacement }
            return await gate.fetch(url: "https://feed.example/transcript.vtt", type: "text/vtt")
        }
        let episode = Self.episode()

        _ = await access.load(episode, preferGenerated: false, preferenceRevision: 0, transcriptRevision: 0)
        let originalRevision = access.contentRevision
        XCTAssertEqual(access.transcript?.items.first?.id, firstCue.id)

        _ = await access.load(episode, preferGenerated: false, preferenceRevision: 0, transcriptRevision: 0)
        let replacementRevision = access.contentRevision
        XCTAssertEqual(access.transcript?.items.first?.id, firstCue.id)
        XCTAssertEqual(access.transcript?.items.last?.text, "new second cue")
        XCTAssertGreaterThan(replacementRevision, originalRevision,
                             "changed content must invalidate cached search indices even when the first cue is stable")

        let canceledLoad = Task {
            await access.load(episode, preferGenerated: false, preferenceRevision: 0, transcriptRevision: 0)
        }
        await gate.waitForRequests(1)
        canceledLoad.cancel()
        await gate.resolve(url: "https://feed.example/transcript.vtt", type: "text/vtt",
                           with: Transcript(items: [firstCue, TranscriptItem(text: "stale canceled cue", start: 4, duration: 2)],
                                            type: "text/plain"))
        _ = await canceledLoad.value

        XCTAssertEqual(access.contentRevision, replacementRevision,
                       "a canceled load cannot advance the revision of accepted content")
        XCTAssertEqual(access.transcript?.items.last?.text, "new second cue")
    }

    func test_sameGuidOnAnotherFeedCannotPublishSuspendedOldResponse() async {
        let gate = PublisherSuspension()
        let access = TranscriptSourceAccess(generator: nil) { url, type in
            await gate.fetch(url: url, type: type)
        }
        let oldEpisode = Self.episode(feed: "https://first.example/feed", guid: "shared",
                                      transcriptURL: "https://first.example/transcript")
        let newEpisode = Self.episode(feed: "https://second.example/feed", guid: "shared",
                                      transcriptURL: "https://second.example/transcript")

        let oldLoad = Task {
            await access.load(oldEpisode, preferGenerated: false, preferenceRevision: 0, transcriptRevision: 0)
        }
        await gate.waitForRequests(1)
        let newLoad = Task {
            await access.load(newEpisode, preferGenerated: false, preferenceRevision: 0, transcriptRevision: 0)
        }
        await gate.waitForRequests(2)
        await gate.resolve(url: "https://first.example/transcript", type: "text/vtt", with: Self.transcript("stale first feed"))
        _ = await oldLoad.value
        XCTAssertNil(access.transcript, "A response from the prior feed must not publish while the new load is pending")
        await gate.resolve(url: "https://second.example/transcript", type: "text/vtt", with: Self.transcript("current second feed"))
        _ = await newLoad.value

        XCTAssertEqual(access.transcript?.items.first?.text, "current second feed")
        XCTAssertEqual(access.loadedSource, .publisher)
    }

    func test_newCompositeEpisodeClearsPreviouslyPublishedTranscriptBeforeLoading() async {
        let gate = PublisherSuspension()
        var fetchCount = 0
        let access = TranscriptSourceAccess(generator: nil) { url, type in
            fetchCount += 1
            if fetchCount == 1 { return Self.transcript("first episode") }
            return await gate.fetch(url: url, type: type)
        }
        let firstEpisode = Self.episode(feed: "https://first.example/feed", guid: "first")
        let secondEpisode = Self.episode(feed: "https://second.example/feed", guid: "second",
                                         transcriptURL: "https://second.example/transcript")

        _ = await access.load(firstEpisode, preferGenerated: false,
                              preferenceRevision: 0, transcriptRevision: 1)
        XCTAssertEqual(access.transcript?.items.first?.text, "first episode")

        let secondLoad = Task {
            await access.load(secondEpisode, preferGenerated: false,
                              preferenceRevision: 0, transcriptRevision: 1)
        }
        await gate.waitForRequests(1)

        XCTAssertNil(access.transcript, "A completed record for the previous episode must clear as soon as the new composite load begins")
        XCTAssertNil(access.loadedSource)

        await gate.resolve(url: "https://second.example/transcript", type: "text/vtt",
                           with: Self.transcript("second episode"))
        _ = await secondLoad.value
        XCTAssertEqual(access.transcript?.items.first?.text, "second episode")
    }

    func test_cancellingCallerReadFencesPendingLoadWithoutWaitingForCloseCallback() async {
        let gate = PublisherSuspension()
        let access = TranscriptSourceAccess(generator: nil) { url, type in
            await gate.fetch(url: url, type: type)
        }
        let episode = Self.episode()

        let caller = Task {
            await access.load(episode, preferGenerated: false,
                              preferenceRevision: 0, transcriptRevision: 0)
        }
        await gate.waitForRequests(1)
        caller.cancel()
        await gate.resolve(url: "https://feed.example/transcript.vtt", type: "text/vtt",
                           with: Self.transcript("cancelled caller result"))

        _ = await caller.value
        XCTAssertNil(access.transcript, "Caller cancellation must fence publication even before the reader close callback runs")
        XCTAssertNil(access.loadedSource)
    }

    func test_changedSourceAndRevisionsReplaceSuspendedRequest() async {
        let gate = PublisherSuspension()
        let access = TranscriptSourceAccess(generator: nil) { url, type in
            await gate.fetch(url: url, type: type)
        }
        let oldEpisode = Self.episode(audioURL: "https://feed.example/old.mp3",
                                      transcriptURL: "https://feed.example/old.vtt", transcriptType: "text/vtt")
        let newEpisode = Self.episode(audioURL: "https://feed.example/new.mp3",
                                      transcriptURL: "https://feed.example/new.vtt", transcriptType: "application/json")

        let oldLoad = Task {
            await access.load(oldEpisode, preferGenerated: false, preferenceRevision: 0, transcriptRevision: 4)
        }
        await gate.waitForRequests(1)
        let newLoad = Task {
            await access.load(newEpisode, preferGenerated: true, preferenceRevision: 1, transcriptRevision: 5)
        }
        await gate.waitForRequests(2)
        await gate.resolve(url: "https://feed.example/old.vtt", type: "text/vtt", with: Self.transcript("stale source"))
        _ = await oldLoad.value
        XCTAssertNil(access.transcript, "A response for old audio/transcript metadata must not publish")
        await gate.resolve(url: "https://feed.example/new.vtt", type: "application/json", with: Self.transcript("updated source"))
        _ = await newLoad.value

        XCTAssertEqual(access.transcript?.items.first?.text, "updated source")
        XCTAssertEqual(access.loadedSource, .publisher, "Unavailable generated content falls back to publisher")
    }

    func test_invalidateOnCloseRevokesLateLoadButDoesNotCancelGeneration() async {
        let gate = PublisherSuspension()
        let generatedGate = GenerationSuspension()
        let generator = GeneratorStub(ready: true, generated: nil, generationGate: generatedGate)
        let access = TranscriptSourceAccess(generator: generator) { url, type in
            await gate.fetch(url: url, type: type)
        }
        let owner = TranscriptGenerationActionOwner(generator: generator)
        let episode = Self.episode()

        guard owner.start(episode) else {
            XCTFail("An explicit Generate action should claim the app-owned task")
            return
        }
        await generatedGate.waitUntilEntered()
        let load = Task {
            await access.load(episode, preferGenerated: false, preferenceRevision: 0, transcriptRevision: 0)
        }
        await gate.waitForRequests(1)
        access.invalidate()
        await gate.resolve(url: "https://feed.example/transcript.vtt", type: "text/vtt", with: Self.transcript("closed reader"))
        await generatedGate.release()
        _ = await load.value
        await generatedGate.waitUntilFinished()

        XCTAssertNil(access.transcript)
        XCTAssertEqual(generator.generateCalls, 1)
        XCTAssertEqual(generator.cancelledEpisodes, [])
    }

    func test_readinessResolutionNeverStartsGenerationOrTransferAndActionsAreExplicit() async {
        let generator = GeneratorStub(ready: true, generated: nil)
        let access = TranscriptSourceAccess(generator: generator) { _, _ in nil }

        _ = await access.load(Self.episode(), preferGenerated: false, preferenceRevision: 0, transcriptRevision: 0)

        XCTAssertEqual(generator.generateCalls, 0)
        XCTAssertEqual(generator.readinessCalls, 0)
        XCTAssertEqual(TranscriptSourceAccess.downloadAction(for: .downloadRequired), .download)
        XCTAssertEqual(TranscriptSourceAccess.downloadAction(for: .downloadSourceMismatch), .downloadAgain)
        XCTAssertEqual(TranscriptSourceAccess.downloadAction(for: .downloadSourceConflict), .none)
    }

    func test_invalidatingReaderFencesSuspendedReadinessResult() async {
        let gate = ReadinessSuspension()
        let generator = GeneratorStub(ready: true, generated: nil, readinessGate: gate)
        let access = TranscriptSourceAccess(generator: generator) { _, _ in nil }
        let episode = Self.episode()
        _ = await access.load(episode, preferGenerated: false, preferenceRevision: 0, transcriptRevision: 0)

        let readinessTask = Task { await access.updateReadiness(for: episode) }
        await gate.waitUntilEntered()
        access.invalidate()
        await gate.release()
        await readinessTask.value

        XCTAssertNil(access.readiness, "A closed reader cannot receive readiness from its previous presentation lifetime")
    }

    // MARK: - Three sources: Ultra, the publisher, mine

    private static let ultraFile = "https://ultra.example/transcript.json"
    private static let publisherFile = "https://feed.example/transcript.vtt"

    /// Switches the publisher's loader from answering at once to waiting on a gate.
    private final class HoldFlag {
        var on = false
    }

    /// What each source's loader was asked, and how often the publisher's open was recorded.
    private final class SourceCalls {
        var ultra: [String] = []
        var publisher: [String] = []
        var recorded = 0
    }

    private func makeAccess(generator: (any TranscriptGenerating)? = nil, ultra: Transcript? = nil,
                        publisher: Transcript? = nil, calls: SourceCalls) -> TranscriptSourceAccess {
        let access = TranscriptSourceAccess(generator: generator, publisherLoader: { url, _ in
            calls.publisher.append(url)
            return publisher
        }, ultraLoader: { url in
            calls.ultra.append(url)
            return ultra
        })
        access.setPublisherRecorder { _, _ in calls.recorded += 1 }
        return access
    }

    private func inputs(choice: UltraSource? = nil, podcast: String? = nil, global: String? = nil,
                        ultraFile: Bool = true) -> TranscriptSourceInputs {
        TranscriptSourceInputs(episodeChoice: choice, podcastOverride: podcast, global: global,
                               ultraURL: ultraFile ? Self.ultraFile : nil)
    }

    private func load(_ access: TranscriptSourceAccess, _ inputs: TranscriptSourceInputs?,
                      episode: TranscriptEpisodeDescriptor = TranscriptSourceAccessTests.episode(),
                      revision: UInt64 = 0) async -> Transcript? {
        await access.load(episode, preferGenerated: false, preferenceRevision: 0,
                          transcriptRevision: revision, inputs: inputs)
    }

    /// With no key set the resolver must open what today's two-way rule opens. The oracle is that existing
    /// rule, never the resolver. The second load gives `inputs` alone the decision (`preferGenerated: false`),
    /// so a loader that ignored them would open the publisher where Prefer Generated says generated.
    func test_equivalence_withNoKeySet_theResolverPicksWhatTodaysRulePicks() async {
        enum PublisherState: CaseIterable { case noURL, failing, works }
        let generated = Self.transcript("generated")
        let publisher = Self.transcript("publisher")
        for preferGenerated in [false, true] {
            for publisherState in PublisherState.allCases {
                for hasGenerated in [false, true] {
                    let oracle = TranscriptSourcePreference.resolve(preferGeneratedOnThisMac: preferGenerated,
                        generated: hasGenerated ? generated : nil,
                        publisher: publisherState == .works ? publisher : nil)?.items.first?.text
                    let name = "preferGenerated=\(preferGenerated) publisher=\(publisherState) generated=\(hasGenerated)"
                    let episode = Self.episode(transcriptURL: publisherState == .noURL ? nil : Self.publisherFile)
                    let keyed = TranscriptSourceInputs(episodeChoice: nil, podcastOverride: nil,
                        global: preferGenerated ? "mine" : nil, ultraURL: nil)
                    for useInputs in [false, true] {
                        let access = TranscriptSourceAccess(
                            generator: hasGenerated ? GeneratorStub(ready: true, generated: generated) : nil,
                            publisherLoader: { _, _ in publisherState == .works ? publisher : nil })
                        let result = await access.load(episode, preferGenerated: useInputs ? false : preferGenerated,
                            preferenceRevision: 0, transcriptRevision: 0, inputs: useInputs ? keyed : nil)
                        XCTAssertEqual(result?.items.first?.text, oracle, "\(name) inputs=\(useInputs)")
                        XCTAssertEqual(access.transcript?.items.first?.text, oracle, "\(name) inputs=\(useInputs)")
                        XCTAssertEqual(access.loadedSource == nil, oracle == nil, "\(name) inputs=\(useInputs)")
                    }
                }
            }
        }
    }

    func test_ultraWanted_fetchesOnlyTheUltraFile_withItsURL_andListsUltraAndPublisher() async {
        let calls = SourceCalls()
        let access = makeAccess(ultra: Self.transcript("ultra"), publisher: Self.transcript("publisher"), calls: calls)

        let result = await load(access, inputs())

        XCTAssertEqual(result?.items.first?.text, "ultra")
        XCTAssertEqual(calls.ultra, [Self.ultraFile])
        XCTAssertEqual(calls.publisher.count, 0, "only the resolved source is fetched")
        XCTAssertEqual(access.loadedSource, .ultra)
        XCTAssertEqual(access.availableSources, [.ultra, .publisher])
    }

    func test_globalPublisher_opensThePublisher_andNeverFetchesUltra() async {
        let calls = SourceCalls()
        let access = makeAccess(ultra: Self.transcript("ultra"), publisher: Self.transcript("publisher"), calls: calls)

        let result = await load(access, inputs(global: "publisher"))

        XCTAssertEqual(result?.items.first?.text, "publisher")
        XCTAssertEqual(calls.ultra.count, 0)
        XCTAssertEqual(calls.publisher, [Self.publisherFile])
        XCTAssertEqual(access.loadedSource, .publisher)
        XCTAssertEqual(access.availableSources, [.ultra, .publisher], "Ultra stays on offer though it was not read")
    }

    /// A stored value this build does not know reads as unset, so Ultra is the default. Each row names the
    /// level that holds the value, and the wanted source that wins over it.
    func test_unknownGlobal_readsAsUltra() async {
        let rows: [(name: String, inputs: TranscriptSourceInputs, expected: TranscriptReaderSource)] = [
            ("an unknown global", inputs(global: "someFuture"), .ultra),
            ("an unknown podcast override over a publisher global", inputs(podcast: "someFuture", global: "publisher"), .publisher),
            ("an unknown podcast override over no global", inputs(podcast: "someFuture"), .ultra),
        ]
        for row in rows {
            let access = makeAccess(ultra: Self.transcript("ultra"), publisher: Self.transcript("publisher"), calls: SourceCalls())
            _ = await load(access, row.inputs)
            XCTAssertEqual(access.loadedSource, row.expected, row.name)
        }
    }

    /// Without a generator `mine` never exists, as on iOS, so wanting it falls through the fixed order.
    func test_wantedMine_onIOS_fallsToUltraThenPublisher() async {
        let rows: [(name: String, inputs: TranscriptSourceInputs, expected: TranscriptReaderSource)] = [
            ("an Ultra file exists", inputs(global: "mine"), .ultra),
            ("no Ultra file", inputs(global: "mine", ultraFile: false), .publisher),
            ("this episode's switch says mine", inputs(choice: .mine, ultraFile: false), .publisher),
        ]
        for row in rows {
            let calls = SourceCalls()
            let access = makeAccess(generator: nil, ultra: Self.transcript("ultra"), publisher: Self.transcript("publisher"), calls: calls)
            _ = await load(access, row.inputs)
            XCTAssertEqual(access.loadedSource, row.expected, row.name)
            XCTAssertFalse(access.availableSources.contains(.generatedOnThisMac), row.name)
        }
    }

    /// The Mac's path with every source in play: this Mac's own transcript is the third version, behind
    /// Ultra's and the podcast's, and when the two before it cannot be read it is what opens.
    func test_allThreeSources_areOnOffer_inTheFixedOrder_andMineOpensWhenUltraAndThePublisherFail() async {
        typealias Row = (name: String, ultra: Bool, publisher: Bool, inputs: TranscriptSourceInputs,
                         loaded: TranscriptReaderSource, text: String, available: Set<TranscriptReaderSource>)
        let rows: [Row] = [
            ("all three exist and nothing is set: Ultra first", true, true, inputs(), .ultra, "ultra",
             [.ultra, .publisher, .generatedOnThisMac]),
            ("wanting mine with all three: mine, and the others stay on offer", true, true, inputs(global: "mine"),
             .generatedOnThisMac, "generated", [.ultra, .publisher, .generatedOnThisMac]),
            ("Ultra fails: the podcast's opens, mine stays on offer", false, true, inputs(), .publisher, "publisher",
             [.publisher, .generatedOnThisMac]),
            ("Ultra and the publisher both fail: mine opens, the chain's last resort", false, false, inputs(),
             .generatedOnThisMac, "generated", [.generatedOnThisMac]),
        ]
        for row in rows {
            let calls = SourceCalls()
            let access = makeAccess(generator: GeneratorStub(ready: true, generated: Self.transcript("generated")),
                                    ultra: row.ultra ? Self.transcript("ultra") : nil,
                                    publisher: row.publisher ? Self.transcript("publisher") : nil, calls: calls)

            let result = await load(access, row.inputs)

            XCTAssertEqual(result?.items.first?.text, row.text, row.name)
            XCTAssertEqual(access.loadedSource, row.loaded, row.name)
            XCTAssertEqual(access.availableSources, row.available, row.name)
        }
    }

    /// An Ultra file that cannot be read must not leave the reader empty or keep offering it.
    func test_EDGE_anUltraFileThatFails_fallsToThePublisher_andIsNotListed() async {
        let calls = SourceCalls()
        let access = makeAccess(ultra: nil, publisher: Self.transcript("publisher"), calls: calls)

        let result = await load(access, inputs())

        XCTAssertEqual(calls.ultra, [Self.ultraFile], "Ultra was wanted, so it was tried first")
        XCTAssertEqual(result?.items.first?.text, "publisher")
        XCTAssertEqual(access.loadedSource, .publisher)
        XCTAssertEqual(access.availableSources, [.publisher], "a file that failed is not a version the listener can pick")
        XCTAssertEqual(calls.recorded, 1, "the publisher's open is recorded as it is today")
    }

    /// Nothing Ultra is saved, recorded or exported. The publisher load beside it
    /// proves this harness would see a record and a recorder call.
    func test_anUltraLoad_hasNoExportRecord_andNeverCallsThePublisherRecorder() async {
        let calls = SourceCalls()
        let access = makeAccess(ultra: Self.transcript("ultra"), publisher: Self.transcript("publisher"), calls: calls)

        _ = await load(access, inputs())
        XCTAssertEqual(access.loadedSource, .ultra)
        XCTAssertNil(access.exportRecord, "Ultra transcripts are never exported")
        XCTAssertNil(access.loadedRecord)
        XCTAssertEqual(calls.recorded, 0)

        _ = await load(access, inputs(global: "publisher"), revision: 1)
        XCTAssertEqual(access.loadedSource, .publisher)
        XCTAssertEqual(access.exportRecord?.source, .publisher)
        XCTAssertEqual(calls.recorded, 1)
    }

    /// The behavioural half of the files gate: with no Ultra URL handed in, the Ultra loader is unreachable.
    func test_withoutAnUltraURL_theUltraLoaderIsNeverCalled() async {
        let calls = SourceCalls()
        let access = makeAccess(ultra: Self.transcript("ultra"), publisher: Self.transcript("publisher"), calls: calls)

        _ = await load(access, inputs(choice: .ultra, ultraFile: false))

        XCTAssertEqual(calls.ultra.count, 0)
        XCTAssertEqual(access.loadedSource, .publisher)
        XCTAssertEqual(access.availableSources, [.publisher])
    }

    /// When Ultra ends (the store turns off, the file goes), the reader must not keep showing
    /// the Ultra text under the new key, and the reload must open what is left.
    func test_whenUltraEnds_theNextKeyIsNotRetained_andTheReloadOpensThePublisher() async {
        let gate = PublisherSuspension()
        let episode = Self.episode()
        let withFile = inputs()
        let withoutFile = inputs(ultraFile: false)
        let keyWith = TranscriptSourceLoadKey(episode: episode, preferenceRevision: 0, transcriptRevision: 0, inputs: withFile)
        let keyWithout = TranscriptSourceLoadKey(episode: episode, preferenceRevision: 0, transcriptRevision: 0, inputs: withoutFile)
        XCTAssertTrue(keyWith.retainsReadableContent(from: keyWith), "control: the same key keeps what it read")
        XCTAssertFalse(keyWithout.retainsReadableContent(from: keyWith))

        let hold = HoldFlag()
        let access = TranscriptSourceAccess(generator: nil, publisherLoader: { url, type in
            // Held only for the reload, so a wrong first pick fails an assertion instead of hanging the load.
            hold.on ? await gate.fetch(url: url, type: type) : Self.transcript("publisher at first")
        }, ultraLoader: { _ in Self.transcript("ultra") })
        _ = await load(access, withFile, episode: episode)
        XCTAssertEqual(access.transcript?.items.first?.text, "ultra")
        XCTAssertEqual(access.loadedSource, .ultra)

        hold.on = true
        let reload = Task { await self.load(access, withoutFile, episode: episode) }
        await gate.waitForRequests(1)
        XCTAssertNil(access.transcript, "Ultra's text must not stay on screen under a key without its file")
        XCTAssertNil(access.loadedSource)
        await gate.resolve(url: Self.publisherFile, type: "text/vtt", with: Self.transcript("publisher"))
        _ = await reload.value

        XCTAssertEqual(access.transcript?.items.first?.text, "publisher")
        XCTAssertEqual(access.loadedSource, .publisher)
        XCTAssertEqual(access.availableSources, [.publisher])
    }

    /// Ownership is re-checked after every await in the source loop. A reader that moved on while Ultra's file
    /// was still loading must not go on to read the publisher, or record that open, for the episode it left.
    func test_aSupersededUltraLoad_neverFallsThroughToThePublisherOrItsRecorder() async {
        let gate = PublisherSuspension()
        let calls = SourceCalls()
        var recordedGUIDs: [String] = []
        let access = TranscriptSourceAccess(generator: nil, publisherLoader: { url, _ in
            calls.publisher.append(url)
            return Self.transcript("publisher")
        }, ultraLoader: { url in await gate.fetch(url: url, type: nil) })
        access.setPublisherRecorder { episode, _ in recordedGUIDs.append(episode.id.guid) }
        let first = Self.episode(guid: "first", transcriptURL: "https://feed.example/first.vtt")
        let second = Self.episode(guid: "second", transcriptURL: "https://feed.example/second.vtt")

        let stale = Task { await self.load(access, self.inputs(), episode: first) }
        await gate.waitForRequests(1)
        _ = await load(access, inputs(ultraFile: false), episode: second)
        await gate.resolve(url: Self.ultraFile, type: nil, with: nil)
        _ = await stale.value

        XCTAssertEqual(calls.publisher, ["https://feed.example/second.vtt"], "the abandoned load never reaches the publisher")
        XCTAssertEqual(recordedGUIDs, ["second"], "and never records an open the listener did not make")
        XCTAssertEqual(access.loadedSource, .publisher)
        XCTAssertEqual(access.currentKey?.episodeID.guid, "second")
    }

    /// Speaker labels are judged once, when the content is published, and go when the content goes.
    func test_speakerLabels_arePublishedWithTheContent_andClearedWithIt() async {
        let items = [TranscriptItem(text: "Hello.", start: 1, duration: 1, speaker: "Ana"),
                     TranscriptItem(text: "Welcome.", start: 2, duration: 1, speaker: "Ana"),
                     TranscriptItem(text: "Thanks.", start: 3, duration: 1, speaker: "Ben"),
                     TranscriptItem(text: "No speaker.", start: 4, duration: 1)]
        let gate = PublisherSuspension()
        let hold = HoldFlag()
        let access = TranscriptSourceAccess(generator: nil, publisherLoader: { url, type in
            hold.on ? await gate.fetch(url: url, type: type) : Self.transcript("publisher at first")
        }, ultraLoader: { _ in Transcript(items: items, type: "application/json") })
        XCTAssertFalse(access.hasSpeakers)

        _ = await load(access, inputs())

        XCTAssertEqual(access.speakerLabels, [items[0].id: "Ana", items[2].id: "Ben"],
                       "a label sits on the first line of each run, and never on a line with no speaker")
        XCTAssertTrue(access.hasSpeakers)

        hold.on = true
        let other = Self.episode(guid: "another", transcriptURL: "https://feed.example/another.vtt")
        let next = Task { await self.load(access, nil, episode: other) }
        await gate.waitForRequests(1)
        XCTAssertNil(access.transcript)
        XCTAssertTrue(access.speakerLabels.isEmpty, "labels belong to the content they were judged on")
        XCTAssertFalse(access.hasSpeakers)
        await gate.resolve(url: "https://feed.example/another.vtt", type: "text/vtt", with: Self.transcript("no speakers"))
        _ = await next.value
        XCTAssertEqual(access.transcript?.items.first?.text, "no speakers")
        XCTAssertFalse(access.hasSpeakers)
    }

    /// The Mac's Prefer Generated is the lowest-priority default: it fills an unset global and nothing else,
    /// and an unknown stored value reads as unset without being rewritten.
    func test_applyingMacPreference_foldsOnlyIntoAnUnsetGlobal() {
        let rows: [(name: String, input: TranscriptSourceInputs?, prefer: Bool, expected: TranscriptSourceInputs)] = [
            ("no inputs, preferred", nil, true, inputs(global: "mine", ultraFile: false)),
            ("no inputs, not preferred", nil, false, inputs(ultraFile: false)),
            ("unset global, preferred", inputs(), true, inputs(global: "mine")),
            ("unset global, not preferred", inputs(), false, inputs()),
            ("an unknown global reads as unset", inputs(global: "someFuture"), true, inputs(global: "mine")),
            ("an unknown global is left as stored when not preferred", inputs(global: "someFuture"), false, inputs(global: "someFuture")),
            ("a global ultra wins over the preference", inputs(global: "ultra"), true, inputs(global: "ultra")),
            ("a global publisher wins over the preference", inputs(global: "publisher"), true, inputs(global: "publisher")),
            ("a global mine stays", inputs(global: "mine"), true, inputs(global: "mine")),
            ("the other levels are untouched", inputs(choice: .publisher, podcast: "ultra"), true,
             inputs(choice: .publisher, podcast: "ultra", global: "mine")),
        ]
        for row in rows {
            XCTAssertEqual(TranscriptSourceInputs.applyingMacPreference(row.input, preferGenerated: row.prefer),
                           row.expected, row.name)
        }
    }

    /// On the Mac the inputs are never nil (the fold always runs), so they alone decide what opens and the old record-source pick no
    /// longer does. The reader's pick reaches the load as `episodeChoice`, the store's one-off, and it wins over the folded default.
    func test_aPick_onTopOfTheMacFold_decidesWhatOpens() async {
        let generated = Self.transcript("generated")
        let publisher = Self.transcript("publisher")
        let rows: [(name: String, pick: UltraSource?, preferGenerated: Bool, opens: String)] = [
            ("no pick, Prefer Generated", nil, true, "generated"),
            ("no pick, not preferred", nil, false, "publisher"),
            ("the podcast's, over Prefer Generated", .publisher, true, "publisher"),
            ("this Mac's, over the default", .mine, false, "generated"),
            ("this Mac's, again", .mine, true, "generated"),
        ]
        for row in rows {
            let folded = TranscriptSourceInputs.applyingMacPreference(
                inputs(choice: row.pick, ultraFile: false), preferGenerated: row.preferGenerated)
            let access = TranscriptSourceAccess(generator: GeneratorStub(ready: true, generated: generated),
                                                publisherLoader: { _, _ in publisher })
            let result = await access.load(Self.episode(), preferGenerated: row.preferGenerated, preferenceRevision: 0,
                                           transcriptRevision: 0, selectedSource: nil, inputs: folded)
            XCTAssertEqual(result?.items.first?.text, row.opens, row.name)
            XCTAssertEqual(access.availableSources, [.publisher, .generatedOnThisMac], "\(row.name): the picker has both to offer")
        }
    }

    private static func episode(feed: String = "https://feed.example/feed", guid: String = "episode",
                                audioURL: String = "https://feed.example/audio.mp3",
                                transcriptURL: String? = "https://feed.example/transcript.vtt",
                                transcriptType: String? = "text/vtt") -> TranscriptEpisodeDescriptor {
        TranscriptEpisodeDescriptor(id: TranscriptEpisodeID(feedURL: feed, guid: guid), episodeTitle: "Episode",
            podcastTitle: "Podcast", feedLanguage: "en", audioURL: audioURL, transcriptURL: transcriptURL,
            transcriptType: transcriptType, durationSeconds: 60, publishedAt: nil, artworkURL: nil)
    }

    private static func transcript(_ text: String) -> Transcript {
        Transcript(items: [TranscriptItem(text: text, start: 1, duration: 2)], type: "text/plain")
    }
}

@MainActor
private final class GeneratorStub: TranscriptGenerating {
    let isReady: Bool
    let speechIsAvailable = true
    private let generated: Transcript?
    private let generationGate: GenerationSuspension?
    private let readinessGate: ReadinessSuspension?
    private(set) var readSources: [TranscriptRecordSource] = []
    private(set) var readinessCalls = 0
    private(set) var generateCalls = 0
    private(set) var cancelledEpisodes: [TranscriptEpisodeID] = []

    init(ready: Bool, generated: Transcript?, generationGate: GenerationSuspension? = nil,
         readinessGate: ReadinessSuspension? = nil) {
        isReady = ready
        self.generated = generated
        self.generationGate = generationGate
        self.readinessGate = readinessGate
    }

    func readiness(for episode: TranscriptEpisodeDescriptor) async -> TranscriptGenerationReadiness {
        readinessCalls += 1
        await readinessGate?.pause()
        return isReady ? .ready : .speechUnavailable
    }

    func transcript(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> Transcript? {
        readSources.append(source)
        return source == .generatedOnThisMac ? generated : nil
    }

    func generate(_ episode: TranscriptEpisodeDescriptor,
                  progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void) async throws -> Transcript {
        generateCalls += 1
        await generationGate?.pause()
        return generated ?? Transcript(items: [], type: "text/plain")
    }

    func cancel(episodeID: TranscriptEpisodeID) { cancelledEpisodes.append(episodeID) }
}

private actor ReadinessSuspension {
    private var entered = false
    private var released = false
    private var enterWaiter: CheckedContinuation<Void, Never>?
    private var continuation: CheckedContinuation<Void, Never>?

    func pause() async {
        entered = true
        enterWaiter?.resume()
        enterWaiter = nil
        if !released { await withCheckedContinuation { continuation = $0 } }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enterWaiter = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor PublisherSuspension {
    private var continuations: [String: CheckedContinuation<Transcript?, Never>] = [:]
    private var requestCount = 0
    private var requestWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func fetch(url: String, type: String?) async -> Transcript? {
        let key = Self.key(url, type)
        requestCount += 1
        let ready = requestWaiters.filter { requestCount >= $0.0 }
        requestWaiters.removeAll { requestCount >= $0.0 }
        ready.forEach { $0.1.resume() }
        return await withCheckedContinuation { continuations[key] = $0 }
    }

    func waitForRequests(_ count: Int) async {
        if requestCount >= count { return }
        await withCheckedContinuation { requestWaiters.append((count, $0)) }
    }

    func resolve(url: String, type: String? = nil, with transcript: Transcript?) {
        continuations.removeValue(forKey: Self.key(url, type))?.resume(returning: transcript)
    }

    private static func key(_ url: String, _ type: String?) -> String { "\(url)|\(type ?? "")" }
}

private actor GenerationSuspension {
    private var entered = false
    private var released = false
    private var finished = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []
    private var continuation: CheckedContinuation<Void, Never>?

    func pause() async {
        entered = true
        enterWaiters.forEach { $0.resume() }
        enterWaiters.removeAll()
        if !released { await withCheckedContinuation { continuation = $0 } }
        finished = true
        finishWaiters.forEach { $0.resume() }
        finishWaiters.removeAll()
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enterWaiters.append($0) }
    }

    func waitUntilFinished() async {
        if finished { return }
        await withCheckedContinuation { finishWaiters.append($0) }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

/// The transcript screen with nothing to show yet.
final class TranscriptEmptyStateTests: XCTestCase {
    func test_aFeedWithNoTranscript_saysThePodcastDoesNotSupplyOne() {
        let rows: [(url: String?, expected: TranscriptEmptyHeadline)] = [
            (nil, .notSuppliedByPodcast),
            ("", .notSuppliedByPodcast),
            ("https://example.com/ep1.vtt", .noneYet),
        ]
        for row in rows {
            XCTAssertEqual(TranscriptEmptyHeadline.make(transcriptURL: row.url), row.expected, "\(String(describing: row.url))")
        }
    }

    /// Download is a button until it starts, then a ring that fills with the download.
    func test_theDownloadControl_becomesARingThatFillsAsItDownloads() {
        func task(_ status: DownloadStatus, written: Int64 = 0, expected: Int64 = 0) -> DownloadTask {
            var task = DownloadTask(guid: "g", url: "https://example.com/a.mp3", progress: 0, status: status)
            task.recordProgress(written: written, expected: expected)
            return task
        }
        let rows: [(name: String, task: DownloadTask?, expected: TranscriptDownloadControl)] = [
            ("not started", nil, .button),
            ("failed: Download again", task(.failed, written: 10, expected: 100), .button),
            ("started, nothing to measure", task(.downloading), .progress(nil)),
            ("a quarter in", task(.downloading, written: 25, expected: 100), .progress(0.25)),
            ("paused halfway", task(.paused, written: 50, expected: 100), .progress(0.5)),
            ("waiting for Wi-Fi", task(.waitingForWiFi), .progress(nil)),
            ("done, not yet settled", task(.completed, written: 100, expected: 100), .progress(1)),
        ]
        for row in rows {
            XCTAssertEqual(TranscriptDownloadControl.make(row.task), row.expected, row.name)
        }
    }
}

/// Time left in a transcription (a real progress bar, and maybe an estimated time).
final class TranscriptionTimeEstimatorTests: XCTestCase {
    func test_timeLeft_isExtrapolatedFromTheFirstReading_onceThereIsEnoughToGoOn() {
        let start = Date(timeIntervalSince1970: 1_000)
        var estimator = TranscriptionTimeEstimator()
        XCTAssertNil(estimator.record(nil, at: start), "nothing measured yet")
        XCTAssertNil(estimator.record(0.1, at: start), "one reading is not a rate")
        XCTAssertNil(estimator.record(0.12, at: start.addingTimeInterval(2)), "under 3 s: too early to say")
        XCTAssertNil(estimator.record(0.1, at: start.addingTimeInterval(5)), "no movement: no estimate")
        // 0.1 -> 0.3 in 10 s is 0.02 a second, so 0.7 left takes 35 s.
        let left = estimator.record(0.3, at: start.addingTimeInterval(10))
        XCTAssertEqual(left ?? -1, 35, accuracy: 0.001)
        XCTAssertEqual(estimator.record(1, at: start.addingTimeInterval(45)) ?? -1, 0, accuracy: 0.001)
    }
}


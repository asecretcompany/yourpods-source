import XCTest
@testable import YourPods

/// Review Focus 4: a device that can't transcribe still keeps, reads and records saved transcripts.
@MainActor
final class TranscriptStoreWithoutGeneratorTests: XCTestCase {
    private func store() -> TranscriptLocalFileStore {
        TranscriptLocalFileStore(directory: URL(fileURLWithPath: "/memory/library"), fileAccess: LibraryMemoryFiles())
    }

    private func make(_ local: TranscriptLocalFileStore, generator: (any TranscriptGenerating)? = nil,
                      startGate: TranscriptStartGate? = nil,
                      calls: @escaping @MainActor () -> Void = {}) -> MacTranscriptUIComposition {
        MacTranscriptUIComposition(readPreference: { _ in false }, writePreference: { _, _ in }, servicesFactory: {
            calls()
            return MacTranscriptServices(generator: generator, localFiles: local,
                publisherIndexer: Self.indexer(local), startGate: startGate)
        })
    }

    private static func indexer(_ local: TranscriptLocalFileStore) -> DownloadedPublisherTranscriptIndexer {
        DownloadedPublisherTranscriptIndexer(localFiles: local, inputIdentity: { _ in nil }, loadLiveDescriptor: { _ in nil }, fetch: { _, _ in nil }, prefetchPolicy: { _ in .fetch }, withSourceLease: { _, operation in try await operation() })
    }

    func test_storeWithoutGenerator_bootstrapsOnce_andInstallsStoreIndexerAndLibrary() async {
        let local = store(); var factoryCalls = 0
        let composition = make(local, calls: { factoryCalls += 1 })
        await composition.bootstrapIfNeeded(); await composition.bootstrapIfNeeded(); await composition.bootstrapIfNeeded()
        XCTAssertEqual(factoryCalls, 1)
        XCTAssertTrue(composition.isBootstrapped)
        XCTAssertNil(composition.transcriptGenerator); XCTAssertNil(composition.actionOwner)
        XCTAssertTrue(composition.localFiles === local)
        XCTAssertNotNil(composition.libraryStore); XCTAssertNotNil(composition.publisherIndexer)
        XCTAssertNil(composition.bootstrapFailure); XCTAssertFalse(composition.isBootstrapping)
    }

    func test_sceneBackground_reachesTheRunner_andIsHarmlessWithoutOne() async throws {
        let inner = RunnerInner()
        let runner = BackgroundTranscriptJobRunner(inner: inner, scheduler: FakeJobScheduler(),
            title: { ("Transcribing Episode", $0.episodeTitle) })
        let local = store()
        let composition = make(local, generator: runner)
        await composition.bootstrapIfNeeded()
        let owner = try XCTUnwrap(composition.actionOwner)
        let episode = libraryRecord().episode
        defer { inner.gate.open() }
        owner.request(episode, from: .reader)
        await transcriptPoll("inline generation has started") { inner.gate.arrived }
        composition.sceneDidEnterBackground()
        XCTAssertEqual(inner.cancelled, [episode.id])
        inner.gate.open()
        await transcriptPoll("owner retired the job") { owner.activeEpisodeID == nil }
        XCTAssertFalse(inner.committed)
        XCTAssertNil(owner.lastError)

        let withoutRunner = make(local)
        await withoutRunner.bootstrapIfNeeded()
        withoutRunner.sceneDidEnterBackground()
        withoutRunner.sceneDidBecomeActive()
        XCTAssertNil(withoutRunner.actionOwner)
        XCTAssertTrue(withoutRunner.localFiles === local)
    }

    func test_sceneBackground_cancelsSuspendedPreflightAndPendingModelQuestion_untilAFreshTap() async throws {
        for pendingQuestion in [false, true] {
            let inner = RunnerInner()
            let scheduler = FakeJobScheduler()
            let runner = BackgroundTranscriptJobRunner(inner: inner, scheduler: scheduler,
                title: { ("Transcribing Episode", $0.episodeTitle) })
            let preflight = TranscriptTestGate()
            defer { preflight.open() }
            var checks = 0
            var returned = false
            let composition = make(store(), generator: runner, startGate: { _ in
                checks += 1
                if checks == 1 {
                    if pendingQuestion { return .ask(languageName: "German") }
                    await preflight.hold()
                    returned = true
                }
                return .proceed
            })
            await composition.bootstrapIfNeeded()
            let owner = try XCTUnwrap(composition.actionOwner)
            let episode = libraryRecord().episode
            inner.gate.open()

            owner.request(episode, from: .reader)
            if pendingQuestion {
                await transcriptPoll("model question presented") { owner.modelQuestion != nil }
            } else {
                await transcriptPoll("first model check suspended") { preflight.arrived }
            }
            let questionID = owner.modelQuestion?.id
            composition.sceneDidEnterBackground()
            if let questionID {
                owner.answerModelQuestion(download: true, questionID: questionID)
            } else {
                preflight.open()
                await transcriptPoll("obsolete model check returned") { returned }
            }
            if owner.activeEpisodeID != nil {
                await transcriptPoll("a wrongly started job retired") { owner.activeEpisodeID == nil }
            }
            XCTAssertNil(owner.modelQuestion)
            XCTAssertNil(owner.activeEpisodeID)
            XCTAssertNil(owner.lastError)
            XCTAssertEqual(scheduler.submissions.count, 0, "An obsolete model decision cannot start a job")
            XCTAssertTrue(inner.started.isEmpty)
            XCTAssertFalse(inner.committed)

            composition.sceneDidBecomeActive()
            XCTAssertEqual(checks, 1, "Foregrounding does not retry the request")
            owner.request(episode, from: .reader)
            await transcriptPoll("fresh tap finishes generation") { checks == 2 && inner.committed && owner.activeEpisodeID == nil }
            XCTAssertEqual(checks, 2)
            XCTAssertEqual(scheduler.submissions.count, 1)
            XCTAssertEqual(inner.started, [episode.id])
        }
    }

    func test_sceneBackground_preservesAnAlreadyRunningGrantedJob() async throws {
        let inner = RunnerInner()
        let task = FakeJobSystemTask()
        let scheduler = FakeJobScheduler(next: task)
        let runner = BackgroundTranscriptJobRunner(inner: inner, scheduler: scheduler,
            title: { ("Transcribing Episode", $0.episodeTitle) })
        let composition = make(store(), generator: runner)
        await composition.bootstrapIfNeeded()
        let owner = try XCTUnwrap(composition.actionOwner)
        let episode = libraryRecord().episode
        defer { inner.gate.open() }
        owner.request(episode, from: .reader)
        await transcriptPoll("granted job is running") { inner.gate.arrived }
        composition.sceneDidEnterBackground()
        XCTAssertEqual(owner.activeEpisodeID, episode.id)
        XCTAssertTrue(inner.cancelled.isEmpty)
        XCTAssertTrue(task.completions.isEmpty)
        inner.gate.open()
        await transcriptPoll("granted job drained while backgrounded") { owner.activeEpisodeID == nil }
        XCTAssertTrue(inner.committed)
        XCTAssertEqual(task.completions, [true])
        XCTAssertEqual(scheduler.submissions.count, 1)
    }

    func test_storeWithoutGenerator_readsASavedRecord_andLoadsTheLibrary() async throws {
        let local = store()
        try await local.save(libraryRecord())
        let composition = make(local)
        let saved = await composition.savedRecord(for: libraryRecord().episode.id, source: .publisher)
        XCTAssertEqual(saved?.cues.first?.text, "common words")
        let snapshot = try await XCTUnwrap(composition.libraryStore).loadSnapshot()
        XCTAssertEqual(snapshot.records.count, 1)
    }

    func test_storeWithoutGenerator_savesAnOpenedPublisherTranscript() async throws {
        let local = store()
        let episode = libraryRecord().episode
        let composition = make(local)
        await composition.recordOpenedPublisher(episode, cues: [.init(text: "opened", start: 0, duration: 1)])
        let saved = try await local.record(for: episode.id, source: .publisher)
        XCTAssertEqual(saved?.cues.first?.text, "opened")
    }

    func test_storeWithoutGenerator_aFailedBootstrap_staysUninstalled_andARetrySucceeds() async {
        let local = store(); var attempts = 0
        let composition = MacTranscriptUIComposition(readPreference: { _ in false }, writePreference: { _, _ in }, servicesFactory: {
            attempts += 1
            if attempts == 1 { throw CancellationError() }
            return MacTranscriptServices(generator: nil, localFiles: local, publisherIndexer: Self.indexer(local))
        })
        await composition.bootstrapIfNeeded()
        XCTAssertFalse(composition.isBootstrapped)
        XCTAssertNotNil(composition.bootstrapFailure)
        XCTAssertNil(composition.localFiles)
        await composition.bootstrapIfNeeded()
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(composition.isBootstrapped)
        XCTAssertNil(composition.bootstrapFailure)
        XCTAssertTrue(composition.localFiles === local)
    }

    /// The reader's "Preparing transcription…" and its retry show only where a generator is expected and not yet installed.
    func test_showsGeneratorPreparation_onlyWhereAGeneratorIsExpected_andMissing() async {
        let table: [(expectsGenerator: Bool, installsGenerator: Bool, shows: Bool)] = [
            (false, false, false),
            (true, false, true),
            (true, true, false),
        ]
        for row in table {
            let local = store()
            let generator: (any TranscriptGenerating)? = row.installsGenerator ? PreparationGeneratorStub() : nil
            let composition = MacTranscriptUIComposition(expectsGenerator: row.expectsGenerator,
                readPreference: { _ in false }, writePreference: { _, _ in }, servicesFactory: {
                    MacTranscriptServices(generator: generator, localFiles: local, publisherIndexer: Self.indexer(local))
                })
            await composition.bootstrapIfNeeded()
            XCTAssertEqual(composition.expectsGenerator, row.expectsGenerator)
            XCTAssertEqual(composition.showsGeneratorPreparation, row.shows, "\(row)")
        }
        XCTAssertFalse(TranscriptPresentationContext().expectsGenerator, "the default context never expects a generator")
    }

    /// The reader's controls block counts the bootstrap state only where a generator is expected; elsewhere it adds nothing.
    func test_bootstrapContributesControls_onlyWhereAGeneratorIsExpected() {
        let table: [(expectsGenerator: Bool, state: String, contributes: Bool)] = [
            (false, "bootstrapping", false), (false, "failed", false), (false, "idle", false),
            (true, "bootstrapping", true), (true, "failed", true), (true, "idle", false),
        ]
        for row in table {
            let presentation = BootstrapStatePresentation(expectsGenerator: row.expectsGenerator,
                isBootstrapping: row.state == "bootstrapping", bootstrapFailure: row.state == "failed" ? "failed" : nil)
            XCTAssertEqual(presentation.bootstrapContributesControls, row.contributes, "\(row)")
            XCTAssertEqual(presentation.generatorIsOnItsWay, row.expectsGenerator && row.state == "bootstrapping", "\(row)")
        }
    }

    func test_preferGeneratedKey_perPlatform() {
        XCTAssertEqual(MacTranscriptUIComposition.preferGeneratedKey(for: .macOS), "mac.transcript.preferGenerated.v1")
        XCTAssertEqual(MacTranscriptUIComposition.preferGeneratedKey(for: .iOS), "transcript.preferGenerated.v1")
        var written: [String] = []
        let composition = MacTranscriptUIComposition(readPreference: { _ in nil }, writePreference: { key, _ in written.append(key) },
                                                     servicesFactory: { throw CancellationError() })
        composition.setPreferGeneratedOnThisMac(true)
        XCTAssertEqual(written, ["transcript.preferGenerated.v1"], "the iOS bundle writes the iOS key")
    }
}

@MainActor
private final class PreparationGeneratorStub: TranscriptGenerating {
    let speechIsAvailable = true
    func readiness(for episode: TranscriptEpisodeDescriptor) async -> TranscriptGenerationReadiness { .ready }
    func transcript(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> Transcript? { nil }
    func generate(_ episode: TranscriptEpisodeDescriptor,
                  progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void) async throws -> Transcript {
        Transcript(items: [], type: "text/plain")
    }
    func cancel(episodeID: TranscriptEpisodeID) {}
}

@MainActor
private final class BootstrapStatePresentation: TranscriptPresentationProviding {
    let episodeResolver: PlaybackEpisodeResolver? = nil
    let transcriptGenerator: (any TranscriptGenerating)? = nil
    let expectsGenerator: Bool
    let actionOwner: TranscriptGenerationActionOwner? = nil
    let preferGeneratedOnThisMac = false
    let preferenceRevision: UInt64 = 0
    let isBootstrapping: Bool
    let bootstrapFailure: String?
    init(expectsGenerator: Bool, isBootstrapping: Bool, bootstrapFailure: String?) {
        self.expectsGenerator = expectsGenerator
        self.isBootstrapping = isBootstrapping
        self.bootstrapFailure = bootstrapFailure
    }
}

import XCTest
@testable import YourPods

@MainActor
final class SpeechModelQuestionTests: XCTestCase {
    func test_decide_table() {
        let german = Locale(identifier: "de-DE"), english = Locale(identifier: "en_US")
        let rows: [(model: Locale?, AutoDownloadNetworkPolicy, expensive: Bool, connected: Bool, DevicePlatform, SpeechModelDownloadDecision)] = [
            (german, .wifiOnly, true, true, .iOS, .ask(languageName: "German")),
            (german, .wifiOnly, false, true, .iOS, .proceed),
            (german, .wifiOnly, true, false, .iOS, .proceed),
            (german, .cellularOnly, true, true, .iOS, .proceed),
            (german, .wifiAndCellular, true, true, .iOS, .proceed),
            (nil, .wifiOnly, true, true, .iOS, .proceed),
            (german, .wifiOnly, true, true, .macOS, .proceed),
        ]
        for row in rows {
            XCTAssertEqual(SpeechModelDownloadPolicy.decide(modelToDownload: row.model, displayLocale: english, policy: row.1,
                isExpensive: row.expensive, isConnected: row.connected, platform: row.4), row.5, "\(row)")
        }
        XCTAssertEqual(SpeechModelDownloadPolicy.decide(modelToDownload: german, displayLocale: Locale(identifier: "de-DE"),
            policy: .wifiOnly, isExpensive: true, isConnected: true, platform: .iOS), .ask(languageName: "Deutsch"))
    }

    func test_decline_startsNothing_andPendingQuestionKeepsItsOriginalEpisodeAndSurface() async {
        let generator = QuestionGenerator()
        let owner = TranscriptGenerationActionOwner(generator: generator, startGate: { _ in .ask(languageName: "German") })
        owner.request(Self.episode(), from: .reader)
        guard await transcriptPoll("reader question", { owner.modelQuestion != nil }) else { return }
        XCTAssertEqual(owner.modelQuestion?.languageName, "German")
        XCTAssertEqual(owner.modelQuestion?.surface, .reader)
        XCTAssertNil(owner.lastAttemptedEpisode)
        XCTAssertEqual(generator.generated, [])
        XCTAssertNil(owner.activeEpisodeID)
        let questionID = owner.modelQuestion?.id
        owner.request(Self.episode(guid: "another"), from: .settings)
        XCTAssertEqual(owner.modelQuestion?.id, questionID)
        XCTAssertEqual(owner.modelQuestion?.episode.id, Self.episode().id)

        owner.answerModelQuestion(download: false)
        XCTAssertNil(owner.modelQuestion)
        XCTAssertEqual(generator.generated, [])
        XCTAssertNil(owner.activeEpisodeID)
    }

    func test_acceptStartsOnlyTheQuestionEpisodeOnce() async {
        let generator = QuestionGenerator()
        let owner = TranscriptGenerationActionOwner(generator: generator, startGate: { _ in .ask(languageName: "German") })
        let episode = Self.episode()
        owner.request(episode, from: .reader)
        guard await transcriptPoll("awaiting consent", { owner.modelQuestion != nil }) else { return }
        owner.answerModelQuestion(download: true)
        owner.answerModelQuestion(download: true)
        XCTAssertNil(owner.modelQuestion)
        await transcriptPoll("accepted job completes") { owner.activeEpisodeID == nil }
        XCTAssertEqual(generator.generated, [episode.id])
    }

    func test_proceedNeverAsks_andNoGateStartsSynchronously() async {
        let gates: [TranscriptStartGate?] = [{ _ in .proceed }, nil]
        for gate in gates {
            let job = TranscriptTestGate()
            let generator = QuestionGenerator(job: job)
            let owner = TranscriptGenerationActionOwner(generator: generator, startGate: gate)
            let episode = Self.episode()
            owner.request(episode, from: .reader)
            if gate == nil { XCTAssertEqual(owner.activeEpisodeID, episode.id) }
            await transcriptPoll("job started") { job.arrived }
            XCTAssertEqual(owner.activeEpisodeID, episode.id)
            XCTAssertNil(owner.modelQuestion)
            owner.dismissModelQuestion(from: .reader)
            XCTAssertTrue(generator.cancelled.isEmpty, "Closing the reader must not cancel an app-owned job")
            owner.request(Self.episode(guid: "while busy"), from: .settings)
            job.open()
            await transcriptPoll("job finished") { owner.activeEpisodeID == nil }
            XCTAssertEqual(generator.generated, [episode.id])
        }
    }

    func test_settingsRetry_checksLastAttemptAgain_andDeclinePreservesTheFailure() async {
        let generator = QuestionGenerator(shouldFail: true)
        let episode = Self.episode()
        var checked: [TranscriptEpisodeID] = []
        let owner = TranscriptGenerationActionOwner(generator: generator, startGate: { attempt in
            checked.append(attempt.id)
            return checked.count == 1 ? .proceed : .ask(languageName: "German")
        })
        owner.requestRetry(from: .settings) // No attempt yet.
        owner.request(episode, from: .reader)
        guard await transcriptPoll("first attempt failed", { owner.lastError != nil }) else { return }
        owner.requestRetry(from: .settings)
        guard await transcriptPoll("Settings retry question", { owner.modelQuestion != nil }) else { return }
        XCTAssertEqual(owner.modelQuestion?.surface, .settings)
        XCTAssertEqual(owner.modelQuestion?.episode.id, episode.id)
        XCTAssertEqual(checked, [episode.id, episode.id])
        XCTAssertEqual(generator.generated, [episode.id])
        owner.answerModelQuestion(download: false)
        XCTAssertNotNil(owner.lastError)
        XCTAssertEqual(owner.lastAttemptedEpisode?.id, episode.id)
        XCTAssertEqual(generator.generated, [episode.id])

        owner.request(episode, from: .reader)
        await transcriptPoll("reader retry question") { owner.modelQuestion?.surface == .reader }
        owner.answerModelQuestion(download: true)
        await transcriptPoll("retry starts") { generator.generated.count == 2 }
        XCTAssertEqual(checked, [episode.id, episode.id, episode.id])
    }

    func test_pendingGateIgnoresOtherRequests_andClosingItsSurfaceFencesLateProceed() async throws {
        let pause = TranscriptTestGate()
        let generator = QuestionGenerator()
        let reader = Self.episode(), settings = Self.episode(guid: "settings")
        var checked: [TranscriptEpisodeID] = []
        var resumedReaderCheck = false
        let owner = TranscriptGenerationActionOwner(generator: generator, startGate: { episode in
            checked.append(episode.id)
            guard episode.id == reader.id else { return .ask(languageName: "German") }
            await pause.hold() // Deliberately does not cooperate with cancellation.
            resumedReaderCheck = true
            return .proceed
        })
        defer { pause.open() }
        owner.request(reader, from: .reader)
        guard await transcriptPoll("reader check suspended", { pause.arrived }) else { return }
        owner.dismissModelQuestion(from: .settings) // Not the owner.
        owner.request(settings, from: .settings)
        // Before any suspension, closing the reader releases just its own gate slot.
        owner.dismissModelQuestion(from: .reader)
        owner.request(settings, from: .settings)
        guard await transcriptPoll("Settings owns the new question", { owner.modelQuestion != nil }) else { return }
        let currentQuestion = try XCTUnwrap(owner.modelQuestion)
        XCTAssertEqual(currentQuestion.surface, .settings)
        XCTAssertEqual(checked, [reader.id, settings.id])

        pause.open()
        await transcriptPoll("obsolete preflight returned") { resumedReaderCheck }
        XCTAssertEqual(owner.modelQuestion?.id, currentQuestion.id)
        XCTAssertEqual(generator.generated, [])
        XCTAssertNil(owner.activeEpisodeID)
        owner.dismissModelQuestion(from: .settings)
        XCTAssertNil(owner.modelQuestion)
    }

    func test_staleDialogCallbacksCannotAnswerAReplacementQuestion() async throws {
        let generator = QuestionGenerator()
        let owner = TranscriptGenerationActionOwner(generator: generator, startGate: { _ in .ask(languageName: "German") })
        let episode = Self.episode()
        owner.request(episode, from: .reader)
        guard await transcriptPoll("first dialog", { owner.modelQuestion != nil }) else { return }
        let oldID = try XCTUnwrap(owner.modelQuestion?.id)
        owner.dismissModelQuestion(from: .reader)
        owner.request(episode, from: .reader)
        guard await transcriptPoll("replacement dialog", { owner.modelQuestion != nil }) else { return }
        let newID = try XCTUnwrap(owner.modelQuestion?.id)
        XCTAssertNotEqual(newID, oldID)
        for download in [false, true] {
            owner.answerModelQuestion(download: download, questionID: oldID)
            XCTAssertEqual(owner.modelQuestion?.id, newID)
            XCTAssertEqual(generator.generated, [])
            XCTAssertNil(owner.activeEpisodeID)
        }
        owner.answerModelQuestion(download: false, questionID: newID)
        XCTAssertNil(owner.modelQuestion)
    }

    func test_servicesBootstrapPassesTheGateToItsInstalledOwner() async throws {
        let generator = QuestionGenerator()
        let local = TranscriptLocalFileStore(directory: URL(fileURLWithPath: "/memory/library"), fileAccess: LibraryMemoryFiles())
        let composition = MacTranscriptUIComposition(readPreference: { _ in nil }, writePreference: { _, _ in },
            servicesFactory: {
                let indexer = DownloadedPublisherTranscriptIndexer(localFiles: local, inputIdentity: { _ in nil },
                    loadLiveDescriptor: { _ in nil }, fetch: { _, _ in nil }, prefetchPolicy: { _ in .fetch },
                    withSourceLease: { _, operation in try await operation() })
                return MacTranscriptServices(generator: generator, localFiles: local, publisherIndexer: indexer,
                    startGate: { _ in .ask(languageName: "German") })
            })
        await composition.bootstrapIfNeeded()
        let owner = try XCTUnwrap(composition.actionOwner)
        owner.request(Self.episode(), from: .reader)
        await transcriptPoll("composition's owner uses its service gate") { owner.modelQuestion != nil }
        XCTAssertEqual(generator.generated, [])
    }

    private static func episode(guid: String = "episode") -> TranscriptEpisodeDescriptor {
        TranscriptEpisodeDescriptor(id: TranscriptEpisodeID(feedURL: "https://feed.example/feed", guid: guid),
            episodeTitle: "Episode", podcastTitle: "Podcast", feedLanguage: "de",
            audioURL: "https://feed.example/\(guid).mp3", transcriptURL: nil, transcriptType: nil,
            durationSeconds: 60, publishedAt: nil, artworkURL: nil)
    }
}

@MainActor
private final class QuestionGenerator: TranscriptGenerating {
    let speechIsAvailable = true
    private let job: TranscriptTestGate?
    private let shouldFail: Bool
    private(set) var generated: [TranscriptEpisodeID] = []
    private(set) var cancelled: [TranscriptEpisodeID] = []

    init(job: TranscriptTestGate? = nil, shouldFail: Bool = false) {
        self.job = job
        self.shouldFail = shouldFail
    }

    func readiness(for episode: TranscriptEpisodeDescriptor) async -> TranscriptGenerationReadiness { .ready }
    func transcript(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> Transcript? { nil }
    func generate(_ episode: TranscriptEpisodeDescriptor,
                  progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void) async throws -> Transcript {
        generated.append(episode.id)
        await job?.hold()
        if shouldFail { throw Failure.synthetic }
        return Transcript(items: [], type: "text/plain")
    }
    func cancel(episodeID: TranscriptEpisodeID) { cancelled.append(episodeID) }

    private enum Failure: Error { case synthetic }
}

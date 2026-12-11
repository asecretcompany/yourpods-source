import XCTest
@testable import YourPods

@MainActor
final class TranscriptCompositionLifecycleTests: XCTestCase {
    func test_appOwnedGenerationTaskSurvivesReaderLoadInvalidation() async {
        let gate = GenerationSuspension()
        let generator = GeneratorStub(gate: gate)
        let composition = MacTranscriptUIComposition(generator: generator,
            readPreference: { _ in nil }, writePreference: { _, _ in })
        let reader = TranscriptSourceAccess(generator: composition.transcriptGenerator) { _, _ in nil }
        let episode = Self.episode()

        guard composition.actionOwner?.start(episode) == true else {
            XCTFail("An explicit Generate action should claim the app-owned task")
            return
        }
        await gate.waitUntilEntered()
        reader.invalidate()
        XCTAssertEqual(generator.cancelledEpisodes, [], "Closing a reader cancels its load only")

        await gate.release()
        await gate.waitUntilFinished()
        XCTAssertEqual(generator.generateCalls, 1)
        XCTAssertEqual(generator.cancelledEpisodes, [])
    }

    func test_readyGenerator_isBootstrapped_soALaterBootstrapKeepsTheOwnerOfAJobInFlight() async {
        let gate = GenerationSuspension()
        let generator = GeneratorStub(gate: gate)
        let composition = MacTranscriptUIComposition(generator: generator,
            readPreference: { _ in nil }, writePreference: { _, _ in })
        XCTAssertTrue(composition.isBootstrapped)
        let owner = composition.actionOwner
        let episode = Self.episode()
        XCTAssertEqual(owner?.start(episode), true)
        await gate.waitUntilEntered()

        await composition.bootstrapIfNeeded()
        _ = await composition.savedRecord(for: episode.id, source: .publisher)

        XCTAssertTrue(composition.actionOwner === owner, "a later bootstrap must not replace the owner of a job in flight")
        XCTAssertEqual(composition.actionOwner?.activeEpisodeID, episode.id)
        await gate.release()
        await gate.waitUntilFinished()
        XCTAssertEqual(generator.generateCalls, 1)
    }

    func test_bootstrapIsSharedAcrossWindows_surfacesFailure_andCanRetryWithoutReplacingGenerator() async {
        let gate = BootstrapSuspension()
        let generator = GeneratorStub()
        var attempts = 0
        let composition = MacTranscriptUIComposition(resolver: nil,
            readPreference: { _ in nil }, writePreference: { _, _ in },
            generatorFactory: {
                attempts += 1
                if attempts == 1 {
                    await gate.pause()
                    throw BootstrapError.unavailable
                }
                return generator
            })

        let mainWindowBootstrap = Task { await composition.bootstrapIfNeeded() }
        await gate.waitUntilEntered()
        let settingsWindowBootstrap = Task { await composition.bootstrapIfNeeded() }
        await gate.release()
        await mainWindowBootstrap.value
        await settingsWindowBootstrap.value

        XCTAssertEqual(attempts, 1, "both windows share one in-flight bootstrap")
        XCTAssertNotNil(composition.bootstrapFailure, "bootstrap failure must be visible and offer a retry")

        await composition.bootstrapIfNeeded()

        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(composition.transcriptGenerator === generator)
        let installed = composition.transcriptGenerator
        await composition.bootstrapIfNeeded()
        XCTAssertTrue(composition.transcriptGenerator === installed, "later callers must reuse the app-owned generator")
    }

    func test_generationFailureIsRetryable_butCancellationIsNotAnError() async {
        let cases: [(Error, Bool)] = [(GenerationStubError.failed, true), (CancellationError(), false)]
        for (failure, expectsRetryableError) in cases {
            let generator = GeneratorStub(generateFailure: failure)
            let owner = TranscriptGenerationActionOwner(generator: generator)
            XCTAssertTrue(owner.start(Self.episode()))
            while owner.activeEpisodeID != nil { await Task.yield() }
            XCTAssertEqual(owner.lastError != nil, expectsRetryableError)
        }
    }

    private static func episode() -> TranscriptEpisodeDescriptor {
        TranscriptEpisodeDescriptor(id: TranscriptEpisodeID(feedURL: "https://feed.example/feed", guid: "episode"),
            episodeTitle: "Episode", podcastTitle: "Podcast", feedLanguage: "en",
            audioURL: "https://feed.example/audio.mp3", transcriptURL: nil, transcriptType: nil,
            durationSeconds: 60, publishedAt: nil, artworkURL: nil)
    }
}

private enum BootstrapError: Error {
    case unavailable
}

private actor BootstrapSuspension {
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

@MainActor
private final class GeneratorStub: TranscriptGenerating {
    let speechIsAvailable = true
    let gate: GenerationSuspension?
    let generateFailure: Error?
    private(set) var generateCalls = 0
    private(set) var cancelledEpisodes: [TranscriptEpisodeID] = []

    init(gate: GenerationSuspension? = nil, generateFailure: Error? = nil) {
        self.gate = gate
        self.generateFailure = generateFailure
    }

    func readiness(for episode: TranscriptEpisodeDescriptor) async -> TranscriptGenerationReadiness { .ready }
    func transcript(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> Transcript? { nil }
    func generate(_ episode: TranscriptEpisodeDescriptor,
                  progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void) async throws -> Transcript {
        generateCalls += 1
        await gate?.pause()
        if let generateFailure { throw generateFailure }
        return Transcript(items: [], type: "text/plain")
    }
    func cancel(episodeID: TranscriptEpisodeID) { cancelledEpisodes.append(episodeID) }
}

private enum GenerationStubError: Error {
    case failed
}

private actor GenerationSuspension {
    private var entered = false
    private var released = false
    private var finished = false
    private var enterWaiter: CheckedContinuation<Void, Never>?
    private var finishWaiter: CheckedContinuation<Void, Never>?
    private var continuation: CheckedContinuation<Void, Never>?

    func pause() async {
        entered = true
        enterWaiter?.resume()
        enterWaiter = nil
        if !released { await withCheckedContinuation { continuation = $0 } }
        finished = true
        finishWaiter?.resume()
        finishWaiter = nil
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enterWaiter = $0 }
    }

    func waitUntilFinished() async {
        if finished { return }
        await withCheckedContinuation { finishWaiter = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

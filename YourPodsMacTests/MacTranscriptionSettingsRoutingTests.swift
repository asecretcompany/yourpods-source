import XCTest
@testable import YourPods

@MainActor
final class MacTranscriptionSettingsRoutingTests: XCTestCase {
    func test_macTranscriptionTabUsesADedicatedPaneAndRequiresAProvider() {
        guard let pane = SettingsPane(rawValue: "transcription") else {
            XCTFail("SettingsPane must define the transcription route")
            return
        }

        XCTAssertTrue(SettingsPane.macTabs.contains(pane))
        XCTAssertFalse(SettingsPane.all.shows(pane), "Transcription belongs in its own pane, not the shared Settings form")
        XCTAssertFalse(SettingsPane.visibleMacTabs(transcriptProviderAvailable: false, ultraEnabled: false).contains(pane))
        XCTAssertTrue(SettingsPane.visibleMacTabs(transcriptProviderAvailable: true, ultraEnabled: false).contains(pane))
        XCTAssertEqual(pane.title, "Transcription")
        XCTAssertEqual(pane.systemImage, "waveform")
    }

    func test_compositionRetainsOneProviderAndLocalPreferenceAcrossScenes() {
        let generator = GeneratorStub()
        var persisted: [(String, Bool)] = []
        let composition = MacTranscriptUIComposition(generator: generator,
            readPreference: { key in
                XCTAssertEqual(key, "mac.transcript.preferGenerated.v1")
                return nil
            },
            writePreference: { key, value in persisted.append((key, value)) })

        XCTAssertTrue(composition.transcriptGenerator === generator)
        XCTAssertTrue(composition.actionOwner?.generator === generator)
        XCTAssertFalse(composition.preferGeneratedOnThisMac)
        XCTAssertEqual(composition.preferenceRevision, 0)

        composition.setPreferGeneratedOnThisMac(true)

        XCTAssertTrue(composition.preferGeneratedOnThisMac)
        XCTAssertEqual(composition.preferenceRevision, 1)
        XCTAssertEqual(persisted.map(\.0), ["mac.transcript.preferGenerated.v1"])
        XCTAssertEqual(persisted.map(\.1), [true])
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

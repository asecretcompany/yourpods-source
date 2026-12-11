import AVFoundation
import Synchronization
import XCTest
@testable import YourPods

@available(iOS 26, macOS 26, *)
@MainActor
final class MacSpeechAnalyzerTranscriptEngineTests: XCTestCase {
    private let localURL = URL(fileURLWithPath: "/synthetic/episode.m4a")
    private let locale = Locale(identifier: "en-US")

    func test_modelStatusQueriesOnlyInventoryAndClosesSession_evenOnError() async throws {
        for (installed, failure, expected) in [(true, nil as String?, true), (false, nil, false), (false, "inventory", true)] {
            let session = try SyntheticSpeechSession(installed: installed, failure: failure)
            let engine = SpeechAnalyzerTranscriptEngine(makeSession: { _ in session })
            let answer = await engine.languageModelInstalled(for: locale)
            let events = await session.events
            XCTAssertEqual(answer, expected)
            XCTAssertEqual(events, ["inventory", "cancel"], "Status must neither install assets nor analyze")
        }
        let unavailable = SpeechAnalyzerTranscriptEngine(makeSession: { _ in throw SyntheticSpeechFailure.transient })
        let unknown = await unavailable.languageModelInstalled(for: locale)
        XCTAssertTrue(unknown, "An unknown status must never ask for consent")
    }

    func test_mapper_keepsOnlyFinalNonemptyFinitePositiveTimedResults() {
        let rows = [
            SpeechResultSnapshot(isFinal: true, text: "Final sentence", start: 2, duration: 3),
            SpeechResultSnapshot(isFinal: false, text: "Volatile", start: 0, duration: 1),
            SpeechResultSnapshot(isFinal: true, text: "  \n", start: 0, duration: 1),
            SpeechResultSnapshot(isFinal: true, text: "Bad", start: -1, duration: 1),
            SpeechResultSnapshot(isFinal: true, text: "Bad", start: .nan, duration: 1),
            SpeechResultSnapshot(isFinal: true, text: "Bad", start: .infinity, duration: 1),
            SpeechResultSnapshot(isFinal: true, text: "Bad", start: 0, duration: 0),
            SpeechResultSnapshot(isFinal: true, text: "Bad", start: 0, duration: -1),
            SpeechResultSnapshot(isFinal: true, text: "Bad", start: 0, duration: .nan),
            SpeechResultSnapshot(isFinal: true, text: "Bad", start: 0, duration: .infinity)
        ]
        XCTAssertEqual(SpeechResultMapper.cues(from: rows), [TranscriptCue(text: "Final sentence", start: 2, duration: 3)])
    }

    func test_session_collectsBeforeAnalyzeAndFinalizesBeforeDrainingResults() async throws {
        let session = try SyntheticSpeechSession()
        let engine = SpeechAnalyzerTranscriptEngine(makeSession: { _ in session })
        let result = try await engine.transcribe(audioFileURL: localURL, locale: locale, progress: { _ in })
        XCTAssertEqual(result, [TranscriptCue(text: "Completed", start: 1, duration: 2)])
        let events = await session.events
        XCTAssertEqual(events, ["available", "inventory", "natural", "format", "prepare", "collect", "analyze", "finalize", "drain"])
        let through = await session.finalizedTime
        XCTAssertEqual(through?.seconds, 3)
    }

    func test_noSamples_cancelsWithoutFinalizationOrReturningPartialResults() async throws {
        let session = try SyntheticSpeechSession(lastSample: nil)
        let result = try await SpeechAnalyzerTranscriptEngine(makeSession: { _ in session })
            .transcribe(audioFileURL: localURL, locale: locale, progress: { _ in })
        XCTAssertTrue(result.isEmpty)
        let events = await session.events
        XCTAssertTrue(events.contains("cancel"))
        XCTAssertFalse(events.contains("finalize"))
        XCTAssertFalse(events.contains("drain"))
    }

    func test_failuresCancelAttemptAndNeverReturnItsPartialResults() async throws {
        for phase in ["available", "install", "prepare", "analyze", "finalize", "drain"] {
            let session = try SyntheticSpeechSession(installed: phase != "install", failure: phase)
            do {
                _ = try await SpeechAnalyzerTranscriptEngine(makeSession: { _ in session })
                    .transcribe(audioFileURL: localURL, locale: locale, progress: { _ in })
                XCTFail("A failed \(phase) must throw, never return partial cues")
            } catch SyntheticSpeechFailure.transient {} catch { XCTFail("Unexpected error: \(error)") }
            let events = await session.events
            XCTAssertTrue(events.contains("cancel"), phase)
            if ["available", "install", "prepare"].contains(phase) { XCTAssertFalse(events.contains("analyze"), phase) }
        }
    }

    func test_cancellationReachesEverySuspendedPhaseAndDiscardsResults() async throws {
        for phase in ["install", "prepare", "analyze", "finalize", "drain"] {
            let entered = expectation(description: phase)
            let session = try SyntheticSpeechSession(installed: phase != "install", pause: phase, onPause: { entered.fulfill() })
            let engine = SpeechAnalyzerTranscriptEngine(makeSession: { _ in session })
            let url = localURL, language = locale
            let task = Task { try await engine.transcribe(audioFileURL: url, locale: language, progress: { _ in }) }
            await fulfillment(of: [entered], timeout: 1)
            task.cancel()
            do { _ = try await task.value; XCTFail("Cancellation at \(phase) must throw") }
            catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
            let events = await session.events
            XCTAssertTrue(events.contains("cancel"), phase)
            if ["install", "prepare"].contains(phase) { XCTAssertFalse(events.contains("analyze"), phase) }
        }
    }

    func test_retryConstructsFreshSessionAndRechecksTransientAvailabilityAndAssets() async throws {
        for phase in ["available", "install", "analyze"] {
            let first = try SyntheticSpeechSession(installed: false, failure: phase)
            let second = try SyntheticSpeechSession(installed: false)
            let factory = SyntheticSpeechFactory(sessions: [first, second])
            let engine = SpeechAnalyzerTranscriptEngine(makeSession: { _ in await factory.next() })
            do { _ = try await engine.transcribe(audioFileURL: localURL, locale: locale, progress: { _ in }); XCTFail("First attempt must fail") }
            catch SyntheticSpeechFailure.transient {} catch { XCTFail("Unexpected error: \(error)") }
            let result = try await engine.transcribe(audioFileURL: localURL, locale: locale, progress: { _ in })
            XCTAssertEqual(result.map(\.text), ["Completed"])
            let attempts = await factory.count
            XCTAssertEqual(attempts, 2)
            let events = await second.events
            XCTAssertTrue(events.starts(with: ["available", "inventory", "install", "natural", "format"]))
        }
    }

    func test_unavailableHardwareDoesNotInstallOrAnalyze() async throws {
        let session = try SyntheticSpeechSession(available: false)
        do {
            _ = try await SpeechAnalyzerTranscriptEngine(makeSession: { _ in session })
                .transcribe(audioFileURL: localURL, locale: locale, progress: { _ in })
            XCTFail("Unavailable hardware must be reported")
        } catch MacSpeechError.speechUnavailable {} catch { XCTFail("Unexpected error: \(error)") }
        let events = await session.events
        XCTAssertEqual(events, ["available", "cancel"])
    }
}

enum SyntheticSpeechFailure: Error { case transient }

/// All lifecycle values and suspension points are in memory; no Speech model is constructed.
actor SyntheticSpeechSession: MacSpeechSession {
    private(set) var events: [String] = []
    private(set) var consideredRates: [Double] = []
    private(set) var preparedRates: [Double] = []
    private(set) var finalizedTime: CMTime?
    private let available: Bool
    private var installed: Bool
    private var formats: [AVAudioFormat?]
    private let natural: AVAudioFormat
    private let lastSample: CMTime?
    private let failure: String?
    private let pause: String?
    private let onPause: @Sendable () -> Void
    private var suspended: CheckedContinuation<Void, any Error>?
    private var cancelled = false

    init(available: Bool = true, installed: Bool = true, nilFormats: Int = 0,
         lastSample: CMTime? = CMTime(seconds: 3, preferredTimescale: 48000),
         failure: String? = nil, pause: String? = nil, onPause: @escaping @Sendable () -> Void = {}) throws {
        self.available = available; self.installed = installed; self.lastSample = lastSample
        self.failure = failure; self.pause = pause; self.onPause = onPause
        natural = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let selected = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1))
        formats = Array(repeating: nil, count: nilFormats) + [selected]
    }

    private func step(_ name: String) async throws {
        events.append(name)
        if failure == name { throw SyntheticSpeechFailure.transient }
        if pause == name {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if cancelled { continuation.resume(throwing: CancellationError()) }
                else { suspended = continuation; onPause() }
            }
        }
        try Task.checkCancellation()
    }

    func isAvailable() async throws -> Bool { try await step("available"); return available }
    func assetsInstalled() async throws -> Bool { try await step("inventory"); return installed }
    func installAssets(progress: @escaping @Sendable (TranscriptGenerationProgress) -> Void) async throws {
        progress(.init(phase: .installingLanguageAsset, fractionCompleted: 0.25))
        try await step("install"); installed = true
    }
    func naturalFormat(for url: URL) async throws -> AVAudioFormat { try await step("natural"); return natural }
    func bestFormat(considering natural: AVAudioFormat) async throws -> AVAudioFormat? {
        try await step("format"); consideredRates.append(natural.sampleRate)
        return formats.count > 1 ? formats.removeFirst() : formats.first ?? nil
    }
    func prepare(format: AVAudioFormat, progress: @escaping @Sendable (TranscriptGenerationProgress) -> Void) async throws {
        preparedRates.append(format.sampleRate)
        progress(.init(phase: .preparingAnalyzer, fractionCompleted: 0.5))
        try await step("prepare")
    }
    func startCollectingResults(progress: @escaping @Sendable (TranscriptGenerationProgress) -> Void) async { events.append("collect") }
    func analyze(url: URL, format: AVAudioFormat) async throws -> CMTime? { try await step("analyze"); return lastSample }
    func finalize(through time: CMTime) async throws { try await step("finalize"); finalizedTime = time }
    func finishCollectingResults() async throws -> [SpeechResultSnapshot] {
        try await step("drain")
        guard finalizedTime != nil else { throw SyntheticSpeechFailure.transient }
        return [.init(isFinal: false, text: "Draft", start: 0, duration: 1),
                .init(isFinal: true, text: "Completed", start: 1, duration: 2)]
    }
    func cancel() async {
        events.append("cancel"); cancelled = true
        suspended?.resume(throwing: CancellationError()); suspended = nil
    }
}

actor SyntheticSpeechFactory {
    private var sessions: [SyntheticSpeechSession]
    private(set) var count = 0
    init(sessions: [SyntheticSpeechSession]) { self.sessions = sessions }
    func next() -> any MacSpeechSession { count += 1; return sessions.removeFirst() }
}

final class SpeechProgressValues: Sendable {
    private let values = Mutex<[TranscriptGenerationProgress]>([])
    func append(_ value: TranscriptGenerationProgress) { values.withLock { $0.append(value) } }
    var snapshot: [TranscriptGenerationProgress] { values.withLock { $0 } }
}

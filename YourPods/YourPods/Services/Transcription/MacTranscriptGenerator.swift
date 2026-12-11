import Foundation
import Observation
import Speech
import Synchronization
import os

enum MacTranscriptGenerationError: Error, Equatable {
    case notReady(TranscriptGenerationReadiness)
    case sourceChanged
    case episodeUnavailable
    case noResults
}

/// One app-owned manual transcription job, shared by all windows.
@available(iOS 26, macOS 26, *)
@Observable @MainActor
final class MacTranscriptGenerator: TranscriptGenerating {
    typealias SourceLease = @Sendable (String, @Sendable () async throws -> Void) async throws -> Void

    private static let logger = Logger(subsystem: "com.yourpods", category: "transcription")
    private(set) var activeEpisodeID: TranscriptEpisodeID?
    private(set) var generationProgress: TranscriptGenerationProgress?
    private(set) var transcriptRevision: UInt64 = 0
    var speechIsAvailable: Bool { availability() }

    private let audioProvider: any LocalEpisodeAudioProviding
    private let store: TranscriptLocalFileStore
    private let engine: any MacSpeechTranscribing
    private let availability: @MainActor () -> Bool
    private let supportedLocales: @Sendable () async throws -> [Locale]
    private let loadLiveDescriptor: @Sendable (TranscriptEpisodeID) async throws -> TranscriptEpisodeDescriptor?
    private let withSourceLease: SourceLease
    private let progressCoalescer: TranscriptProgressCoalescer?
    private let now: @MainActor () -> Date
    @ObservationIgnored private var jobToken: UUID?
    @ObservationIgnored private var cancellation: TranscriptJobCancellation?
    /// The running job's time left, measured from its first transcribing reading.
    @ObservationIgnored private var timeEstimator = TranscriptionTimeEstimator()

    /// Read-only internal ownership witness for deterministic job lifetime verification.
    var activeJobLifetime: AnyObject? { cancellation }

    /// Inject local sources, storage and speech boundaries. Generation is free: it needs no purchase
    /// (transcription with Apple's speech model is free on every platform).
    init(audioProvider: any LocalEpisodeAudioProviding,
         store: TranscriptLocalFileStore,
         engine: any MacSpeechTranscribing,
         speechIsAvailable: @escaping @MainActor () -> Bool = { SpeechTranscriber.isAvailable },
         supportedLocales: @escaping @Sendable () async throws -> [Locale] = { await SpeechTranscriber.supportedLocales },
         loadLiveDescriptor: @escaping @Sendable (TranscriptEpisodeID) async throws -> TranscriptEpisodeDescriptor?,
         withSourceLease: @escaping SourceLease,
         progressCoalescer: TranscriptProgressCoalescer? = nil,
         now: @escaping @MainActor () -> Date = { Date() }) {
        self.now = now
        self.audioProvider = audioProvider
        self.store = store
        self.engine = engine
        availability = speechIsAvailable
        self.supportedLocales = supportedLocales
        self.loadLiveDescriptor = loadLiveDescriptor
        self.withSourceLease = withSourceLease
        self.progressCoalescer = progressCoalescer
    }

    /// Query readiness without starting analysis, installation or a download.
    func readiness(for episode: TranscriptEpisodeDescriptor) async -> TranscriptGenerationReadiness {
        guard activeEpisodeID == nil else { return .busy }
        let readiness = await readinessAndLocale(for: episode).0
        return activeEpisodeID == nil ? readiness : .busy
    }

    /// Return the ready episode's speech locale only when its model is known to be missing.
    func languageModelToDownload(for episode: TranscriptEpisodeDescriptor) async -> Locale? {
        let (readiness, locale) = await readinessAndLocale(for: episode)
        guard readiness == .ready, let locale else {
            Self.logger.debug("Skipping speech model status for an episode that is not ready")
            return nil
        }
        return await engine.languageModelInstalled(for: locale) ? nil : locale
    }

    /// Existing records remain readable independently of speech availability.
    func transcript(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> Transcript? {
        do { return try await store.record(for: id, source: source)?.transcript }
        catch {
            Self.logger.debug("Stored transcript lookup failed; preserving its record for a later retry")
            return nil
        }
    }

    /// Claim a single job and propagate intentional caller cancellation into its retained task.
    func generate(_ episode: TranscriptEpisodeDescriptor,
                  progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void) async throws -> Transcript {
        try Task.checkCancellation()
        guard activeEpisodeID == nil else {
            Self.logger.debug("Transcription request rejected while another job owns the slot")
            throw MacTranscriptGenerationError.notReady(.busy)
        }
        let token = UUID()
        let handle = TranscriptJobCancellation()
        jobToken = token
        cancellation = handle
        activeEpisodeID = episode.id
        generationProgress = nil
        timeEstimator = TranscriptionTimeEstimator()
        progressCoalescer?.reset()
        let task = Task {
            defer { self.finish(token: token) }
            do {
                return try await self.perform(episode, token: token, handle: handle, progress: progress)
            } catch {
                if handle.isCancelled || Task.isCancelled { throw CancellationError() }
                Self.logger.debug("Local transcription attempt failed; existing transcript remains readable")
                throw error
            }
        }
        handle.install(task)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let transcript = try await task.value
            try Task.checkCancellation()
            return transcript
        } onCancel: {
            handle.cancel()
        }
    }

    /// Cancel only the matching episode and immediately retire its visible ownership.
    func cancel(episodeID: TranscriptEpisodeID) {
        guard activeEpisodeID == episodeID, let token = jobToken else { return }
        cancellation?.cancel()
        finish(token: token)
    }

    private func readinessAndLocale(for episode: TranscriptEpisodeDescriptor) async
        -> (TranscriptGenerationReadiness, Locale?) {
        guard speechIsAvailable else { return (.speechUnavailable, nil) }
        guard let language = episode.feedLanguage?.trimmingCharacters(in: .whitespacesAndNewlines),
              !language.isEmpty else { return (.missingFeedLanguage, nil) }
        do {
            let supported = try await supportedLocales()
            try Task.checkCancellation()
            guard speechIsAvailable else { return (.speechUnavailable, nil) }
            guard let locale = MacSpeechLocalePolicy.locale(feedLanguage: language, supported: supported) else {
                return (.unsupportedLanguage, nil)
            }
            let source = await audioProvider.resolveDownloadedAudio(for: episode)
            try Task.checkCancellation()
            switch source {
            case .available: return (.ready, locale)
            case .missing: return (.downloadRequired, nil)
            case .sourceMismatch: return (.downloadSourceMismatch, nil)
            case .sourceConflict: return (.downloadSourceConflict, nil)
            }
        } catch {
            Self.logger.debug("Speech readiness is temporarily unavailable; the next request will query again")
            return (.speechUnavailable, nil)
        }
    }

    private func perform(_ episode: TranscriptEpisodeDescriptor, token: UUID, handle: TranscriptJobCancellation,
                         progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void) async throws -> Transcript {
        try checkOwnership(token: token, handle: handle)
        let (readiness, locale) = await readinessAndLocale(for: episode)
        try checkOwnership(token: token, handle: handle)
        guard readiness == .ready, let locale else { throw MacTranscriptGenerationError.notReady(readiness) }
        guard case .available(let url) = await audioProvider.resolveDownloadedAudio(for: episode),
              let input = await audioProvider.inputIdentity(for: episode),
              input.podcastURL == episode.id.feedURL, input.originalAudioURL == episode.audioURL else {
            throw MacTranscriptGenerationError.sourceChanged
        }
        try checkOwnership(token: token, handle: handle)
        let cues = try await engine.transcribe(audioFileURL: url, locale: locale) { [weak self, progressCoalescer] value in
            if let progressCoalescer, !handle.admits(value, through: progressCoalescer) { return }
            Task { @MainActor in
                guard let self, self.jobToken == token, !handle.isCancelled else { return }
                let estimated = value.phase == .transcribing
                    ? TranscriptGenerationProgress(phase: value.phase, fractionCompleted: value.fractionCompleted,
                        completedAudioSeconds: value.completedAudioSeconds,
                        estimatedSecondsRemaining: self.timeEstimator.record(value.fractionCompleted, at: self.now()))
                    : value
                self.generationProgress = estimated
                progress(estimated)
            }
        }
        try checkOwnership(token: token, handle: handle)
        guard !cues.isEmpty else { throw MacTranscriptGenerationError.noResults }
        let record = TranscriptRecord(source: .generatedOnThisMac, episode: episode, createdAt: Date(),
            languageIdentifier: locale.identifier, cues: cues, inputSource: input)
        try await withSourceLease(episode.id.guid) {
            try await self.validateCommit(episode, inputURL: url, input: input, token: token, handle: handle)
            try Task.checkCancellation()
            try await self.store.save(record)
        }
        try checkOwnership(token: token, handle: handle)
        transcriptRevision += 1
        return record.transcript
    }

    private func validateCommit(_ episode: TranscriptEpisodeDescriptor, inputURL: URL, input: DownloadSourceIdentity,
                                token: UUID, handle: TranscriptJobCancellation) async throws {
        try checkOwnership(token: token, handle: handle)
        guard let live = try await loadLiveDescriptor(episode.id) else {
            throw MacTranscriptGenerationError.episodeUnavailable
        }
        try checkOwnership(token: token, handle: handle)
        guard live.id == episode.id, live.audioURL == episode.audioURL else {
            throw MacTranscriptGenerationError.sourceChanged
        }
        let resolution = await audioProvider.resolveDownloadedAudio(for: live)
        let currentInput = await audioProvider.inputIdentity(for: live)
        try checkOwnership(token: token, handle: handle)
        guard resolution == .available(inputURL), currentInput == input else {
            throw MacTranscriptGenerationError.sourceChanged
        }
    }

    private func checkOwnership(token: UUID, handle: TranscriptJobCancellation) throws {
        try Task.checkCancellation()
        guard jobToken == token, !handle.isCancelled else { throw CancellationError() }
    }

    private func finish(token: UUID) {
        guard jobToken == token else { return }
        if progressCoalescer != nil { cancellation?.retireProgress() }
        jobToken = nil
        cancellation = nil
        activeEpisodeID = nil
        generationProgress = nil
    }
}

/// Synchronous cancellation is safe from Observation callbacks on any executor.
private final class TranscriptJobCancellation: Sendable {
    private struct State {
        var task: Task<Transcript, any Error>?
        var cancelled = false
        var progressRetired = false
    }
    private let state = Mutex(State())
    var isCancelled: Bool { state.withLock { $0.cancelled } }

    func admits(_ progress: TranscriptGenerationProgress, through coalescer: TranscriptProgressCoalescer) -> Bool {
        // A retired callback must not advance the throttle after the next job resets it.
        state.withLock { !$0.cancelled && !$0.progressRetired && coalescer.admits(progress) }
    }

    func retireProgress() {
        state.withLock { $0.progressRetired = true }
    }

    func install(_ task: Task<Transcript, any Error>) {
        let cancelled = state.withLock { state in
            state.task = task
            return state.cancelled
        }
        if cancelled { task.cancel() }
    }

    func cancel() {
        let task = state.withLock { state in
            state.cancelled = true
            return state.task
        }
        // Cancellation handlers may re-enter this handle, so never invoke them under its lock.
        task?.cancel()
    }
}

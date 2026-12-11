import Foundation
import Observation
import OSLog

/// Which transcript the reader opened: Ultra's, the one the listener's own device made, or the publisher's.
///
/// `TranscriptRecordSource` keeps only the two sources a record is saved under: nothing Ultra is persisted
/// (C4), so Ultra exists here and nowhere a record is written.
enum TranscriptReaderSource: Hashable, Sendable {
    case ultra, generatedOnThisMac, publisher

    /// The source a saved record carries, or nil for Ultra, which is never saved or exported.
    var recordSource: TranscriptRecordSource? {
        switch self {
        case .ultra: nil
        case .generatedOnThisMac: .generatedOnThisMac
        case .publisher: .publisher
        }
    }

    /// The same source in the resolver's vocabulary: this device's own transcript is "mine".
    var ultraSource: UltraSource {
        switch self {
        case .ultra: .ultra
        case .generatedOnThisMac: .mine
        case .publisher: .publisher
        }
    }

    init(ultraSource: UltraSource) {
        switch ultraSource {
        case .ultra: self = .ultra
        case .mine: self = .generatedOnThisMac
        case .publisher: self = .publisher
        }
    }

    init(record: TranscriptRecordSource) {
        switch record {
        case .generatedOnThisMac: self = .generatedOnThisMac
        case .publisher: self = .publisher
        }
    }
}

/// What decides which transcript opens. `global` has the Mac fold applied.
struct TranscriptSourceInputs: Hashable, Sendable {
    /// The switch flipped on this episode this session.
    let episodeChoice: UltraSource?
    /// The podcast's raw `ultraTranscriptSource` override, as stored.
    let podcastOverride: String?
    /// The raw global `ultraTranscriptSource`, as stored, after `applyingMacPreference`.
    let global: String?
    /// Ultra's transcript file; non-nil only for an enabled store and a ready episode whose results are loaded.
    let ultraURL: String?

    /// The Mac's lowest-priority default: when `global` reads as unset for the transcript, it becomes
    /// "mine" if `preferGenerated`, else stays as it was. Never written anywhere.
    static func applyingMacPreference(_ inputs: TranscriptSourceInputs?, preferGenerated: Bool) -> TranscriptSourceInputs {
        let base = inputs ?? TranscriptSourceInputs(episodeChoice: nil, podcastOverride: nil, global: nil, ultraURL: nil)
        guard preferGenerated, UltraSourceResolver.value(base.global, kind: .transcript) == nil else { return base }
        return TranscriptSourceInputs(episodeChoice: base.episodeChoice, podcastOverride: base.podcastOverride,
                                      global: UltraSource.mine.rawValue, ultraURL: base.ultraURL)
    }
}

struct TranscriptSourceLoadKey: Hashable, Sendable {
    let episodeID: TranscriptEpisodeID
    let audioURL: String
    let publisherURL: String?
    let publisherType: String?
    let preferenceRevision: UInt64
    let transcriptRevision: UInt64
    let generatorAvailable: Bool
    let selectedSource: TranscriptRecordSource?
    /// What the source resolver reads. Nil for a reader that does not use it. Ultra's file URL is part of the
    /// key, so a key whose Ultra file has gone is not the same load and keeps nothing of the old one.
    let inputs: TranscriptSourceInputs?

    init(episode: TranscriptEpisodeDescriptor, preferenceRevision: UInt64, transcriptRevision: UInt64,
         generatorAvailable: Bool = false, selectedSource: TranscriptRecordSource? = nil,
         inputs: TranscriptSourceInputs? = nil) {
        episodeID = episode.id
        audioURL = episode.audioURL
        publisherURL = episode.transcriptURL
        publisherType = episode.transcriptType
        self.preferenceRevision = preferenceRevision
        self.transcriptRevision = transcriptRevision
        self.generatorAvailable = generatorAvailable
        self.selectedSource = selectedSource
        self.inputs = inputs
    }

    func retainsReadableContent(from previous: Self) -> Bool {
        episodeID == previous.episodeID && audioURL == previous.audioURL &&
        publisherURL == previous.publisherURL && publisherType == previous.publisherType &&
        preferenceRevision == previous.preferenceRevision && selectedSource == previous.selectedSource &&
        inputs == previous.inputs
    }
}

@Observable @MainActor
final class TranscriptSourceAccess {
    enum DownloadAction: Equatable {
        case download
        case downloadAgain
        case none
    }

    private(set) var generator: (any TranscriptGenerating)?
    private let publisherLoader: @MainActor (String, String?) async -> Transcript?
    private var savedRecordLoader: @MainActor (TranscriptEpisodeID, TranscriptRecordSource) async -> TranscriptRecord?
    /// Reads Ultra's transcript file at a URL the caller handed in through `TranscriptSourceInputs.ultraURL`.
    /// It is never called without one.
    private let ultraLoader: @MainActor (String) async -> Transcript?
    private var publisherRecorder: (@MainActor (TranscriptEpisodeDescriptor, [TranscriptCue]) async -> Void)?
    private var ownership = TranscriptLoadOwnership()
    /// What a finished load hands back to be published: the text, where it came from, which sources are on offer,
    /// and the saved record behind it (this device's own transcript only).
    private struct LoadedTranscript: Sendable {
        let transcript: Transcript
        let source: TranscriptReaderSource
        let available: Set<TranscriptReaderSource>
        let record: TranscriptRecord?
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "transcript")
    private static let ultraLogger = Logger(subsystem: "com.yourpods", category: "ultra")
    private var activeLoad: Task<LoadedTranscript?, Never>?
    private var readinessLifetime = UUID()
    private(set) var availableSources: Set<TranscriptReaderSource> = []
    private(set) var transcript: Transcript?
    private(set) var loadedSource: TranscriptReaderSource?
    private(set) var loadedRecord: TranscriptRecord?
    /// Export-only immutable snapshot of actual readable content; wrappers carry no invented input proof.
    private(set) var exportRecord: TranscriptRecord?
    var exportSourceRevision: UInt64 { ownership.currentIdentity?.requestToken ?? 0 }
    private(set) var currentKey: TranscriptSourceLoadKey?
    private(set) var isLoading = false
    private(set) var readiness: TranscriptGenerationReadiness?
    private(set) var contentRevision: UInt64 = 0
    /// The speaker name to print above each line that starts a new speaker, judged once when the content is
    /// published so a view never walks the transcript to find out.
    private(set) var speakerLabels: [UUID: String] = [:]
    var hasSpeakers: Bool { !speakerLabels.isEmpty }

    init(generator: (any TranscriptGenerating)?,
         publisherLoader: @escaping @MainActor (String, String?) async -> Transcript?,
         savedRecordLoader: @escaping @MainActor (TranscriptEpisodeID, TranscriptRecordSource) async -> TranscriptRecord? = { _, _ in nil },
         ultraLoader: @escaping @MainActor (String) async -> Transcript? = { _ in nil }) {
        self.generator = generator
        self.publisherLoader = publisherLoader
        self.savedRecordLoader = savedRecordLoader
        self.ultraLoader = ultraLoader
    }

    /// The shown episode, as the request the load key names: what a tap is judged against.
    private var presentationRequest: TranscriptPresentationRequest? {
        guard let key = currentKey else { return nil }
        return TranscriptPresentationRequest(TranscriptEpisodeDescriptor(
            id: key.episodeID, episodeTitle: "", podcastTitle: "", feedLanguage: nil,
            audioURL: key.audioURL, transcriptURL: key.publisherURL,
            transcriptType: key.publisherType, durationSeconds: nil, publishedAt: nil, artworkURL: nil))
    }

    func canSeek(cue: TranscriptCue, playback: TranscriptPresentationRequest?,
                 currentInput: DownloadSourceIdentity?) -> Bool {
        guard let presentation = presentationRequest, let source = loadedSource else { return false }
        return TranscriptReaderTimingPolicy.canSeek(cue: cue, source: source,
            recordedInput: loadedRecord?.inputSource, currentInput: currentInput,
            presentation: presentation, playback: playback)
    }

    /// What a tap on `cue` does, judged against the loaded transcript: `.none` while nothing is loaded.
    func tapAction(cue: TranscriptCue, playback: TranscriptPresentationRequest?, currentInput: DownloadSourceIdentity?,
                   playbackIsLoading: Bool, canStart: Bool) -> TranscriptCueTapAction {
        guard let presentation = presentationRequest, let source = loadedSource else { return .none }
        return TranscriptReaderTimingPolicy.tapAction(cue: cue, source: source,
            recordedInput: loadedRecord?.inputSource, currentInput: currentInput,
            presentation: presentation, playback: playback,
            playbackIsLoading: playbackIsLoading, canStart: canStart)
    }

    /// Whether a tap on a valid line starts the shown episode: the one answer the reader reads once per render for every
    /// row's hint, so no row rebuilds a request or looks at the player.
    func startsEpisodeOnTap(playback: TranscriptPresentationRequest?, playbackIsLoading: Bool, canStart: Bool) -> Bool {
        guard let presentation = presentationRequest, let source = loadedSource else { return false }
        return TranscriptReaderTimingPolicy.startsEpisodeOnTap(source: source, presentation: presentation,
            playback: playback, playbackIsLoading: playbackIsLoading, canStart: canStart)
    }

    func setSavedRecordLoader(_ loader: @escaping @MainActor (TranscriptEpisodeID, TranscriptRecordSource) async -> TranscriptRecord?) {
        savedRecordLoader = loader
    }

    func setPublisherRecorder(_ recorder: @escaping @MainActor (TranscriptEpisodeDescriptor, [TranscriptCue]) async -> Void) {
        publisherRecorder = recorder
    }

    func setGenerator(_ generator: (any TranscriptGenerating)?) {
        guard self.generator !== generator else { return }
        self.generator = generator
    }

    /// Loads the transcript the listener's settings and the episode's own sources agree on.
    ///
    /// `inputs` carries everything the source resolver reads. Without them the reader behaves as it always
    /// has: `selectedSource` is this episode's pick, and `preferGenerated` is Prefer Generated. When `inputs`
    /// is non-nil it alone decides the resolution, and `selectedSource` and `preferGenerated` are ignored
    /// for it (`selectedSource` still goes into the load key). Only the resolved source is read first; a
    /// source that cannot be read is skipped, and the next one in the resolver's fixed order opens instead.
    func load(_ episode: TranscriptEpisodeDescriptor, preferGenerated: Bool,
              preferenceRevision: UInt64, transcriptRevision: UInt64,
              selectedSource: TranscriptRecordSource? = nil, inputs: TranscriptSourceInputs? = nil) async -> Transcript? {
        activeLoad?.cancel()
        readinessLifetime = UUID()
        let effective = inputs ?? TranscriptSourceInputs(
            episodeChoice: selectedSource.map { TranscriptReaderSource(record: $0).ultraSource },
            podcastOverride: nil, global: preferGenerated ? UltraSource.mine.rawValue : nil, ultraURL: nil)
        let wanted = UltraSourceResolver.wanted(kind: .transcript, episodeChoice: effective.episodeChoice,
            podcastOverride: effective.podcastOverride, global: effective.global)
        let key = TranscriptSourceLoadKey(episode: episode, preferenceRevision: preferenceRevision,
            transcriptRevision: transcriptRevision, generatorAvailable: generator != nil,
            selectedSource: selectedSource, inputs: inputs)
        let identity = ownership.begin(episodeID: episode.id, source: TranscriptReaderSource(ultraSource: wanted),
                                      preferenceRevision: preferenceRevision)
        if currentKey.map({ !key.retainsReadableContent(from: $0) }) ?? true {
            clearPublishedContent()
            readiness = nil
        }
        currentKey = key
        isLoading = true
        let generatedProvider = generator
        let loadPublisher = publisherLoader
        let loadUltra = ultraLoader
        let recordPublisher = publisherRecorder
        let loadSavedRecord = savedRecordLoader
        let task = Task { [weak self] () -> LoadedTranscript? in
            guard let self else { return nil }

            @MainActor func owns() -> Bool { !Task.isCancelled && self.ownership.owns(identity) }

            @MainActor func generatedContent() async -> (Transcript?, TranscriptRecord?) {
                let record = await loadSavedRecord(episode.id, .generatedOnThisMac)
                guard owns() else { return (nil, nil) }
                if let record, record.source == .generatedOnThisMac,
                   record.episode.id == episode.id, record.episode.audioURL == episode.audioURL {
                    return (record.transcript, record)
                }
                // Legacy generator-only text remains readable, but has no trusted provenance.
                let text = await generatedProvider?.transcript(for: episode.id, source: .generatedOnThisMac)
                guard owns() else { return (nil, nil) }
                return (text, nil)
            }

            let ultraURL = effective.ultraURL.flatMap { $0.isEmpty ? nil : $0 }
            let publisherURL = episode.transcriptURL.flatMap { $0.isEmpty ? nil : $0 }

            // This device's own transcript is read once, and only when it can decide the outcome. Reading it
            // for a publisher or Ultra open would add a saved-record read that open never made.
            var mine: (text: Transcript?, record: TranscriptRecord?)?
            @MainActor func readMine() async -> Bool {
                if mine != nil { return true }
                let content = await generatedContent()
                guard owns() else { return false }
                mine = content
                return true
            }

            if wanted == .mine || (ultraURL == nil && publisherURL == nil) {
                guard await readMine() else { return nil }
            }
            let has = UltraSourceAvailability(ultra: ultraURL != nil, publisher: publisherURL != nil,
                                              mine: mine?.text != nil)
            guard let first = UltraSourceResolver.resolve(kind: .transcript, episodeChoice: effective.episodeChoice,
                podcastOverride: effective.podcastOverride, global: effective.global, has: has) else {
                Self.logger.debug("No transcript source exists for this episode")
                return nil
            }
            // The fixed order, with `mine` still a candidate when it has not been read: it is read if reached.
            let order = UltraSourceResolver.available(
                UltraSourceAvailability(ultra: has.ultra, publisher: has.publisher, mine: true), kind: .transcript)
            var failed: Set<UltraSource> = []
            for source in [first] + order.filter({ $0 != first }) {
                let text: Transcript?
                switch source {
                case .ultra:
                    if let url = ultraURL { text = await loadUltra(url) } else { text = nil }
                case .publisher:
                    if let url = publisherURL { text = await loadPublisher(url, episode.transcriptType) } else { text = nil }
                case .mine:
                    guard await readMine() else { return nil }
                    text = mine?.text
                }
                guard owns() else { return nil }
                guard let text else {
                    if source == .ultra {
                        Self.ultraLogger.debug("⟦ULTRA⟧ transcript file did not load; trying the next source")
                    }
                    failed.insert(source)
                    continue
                }

                var available = Set(order.filter { $0 != .mine && !failed.contains($0) }.map(TranscriptReaderSource.init(ultraSource:)))
                let mineExists: Bool
                if let mine {
                    mineExists = mine.text != nil
                } else if let generatedProvider {
                    mineExists = await generatedProvider.transcript(for: episode.id, source: .generatedOnThisMac) != nil
                    guard owns() else { return nil }
                } else {
                    mineExists = false
                }
                if mineExists { available.insert(.generatedOnThisMac) }

                // Only the publisher's open is recorded; nothing Ultra is ever persisted.
                if source == .publisher {
                    await recordPublisher?(episode, text.items.map(TranscriptCue.init(item:)))
                    guard owns() else { return nil }
                }
                return LoadedTranscript(transcript: text, source: TranscriptReaderSource(ultraSource: source),
                                        available: available, record: source == .mine ? mine?.record : nil)
            }
            Self.logger.debug("Every transcript source for this episode failed to load")
            return nil
        }
        activeLoad = task
        let candidate = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard ownership.owns(identity) else { return nil }
        activeLoad = nil
        isLoading = false
        guard !Task.isCancelled else { return nil }
        if let candidate {
            transcript = candidate.transcript
            loadedSource = candidate.source
            availableSources = candidate.available
            loadedRecord = candidate.record
            // Ultra has no record source, so it has no export snapshot either.
            exportRecord = candidate.source.recordSource.map { recordSource in
                candidate.record ?? TranscriptRecord(source: recordSource, episode: episode,
                    createdAt: Date(), languageIdentifier: episode.feedLanguage,
                    cues: candidate.transcript.items.map(TranscriptCue.init(item:)), inputSource: nil)
            }
            speakerLabels = TranscriptSpeakerLabels.labels(for: candidate.transcript.items)
            contentRevision &+= 1
        } else {
            clearPublishedContent()
        }
        return candidate?.transcript
    }

    private func clearPublishedContent() {
        let hadPublishedContent = transcript != nil || loadedSource != nil || loadedRecord != nil || exportRecord != nil || !availableSources.isEmpty
        transcript = nil
        loadedSource = nil
        loadedRecord = nil
        exportRecord = nil
        availableSources = []
        if !speakerLabels.isEmpty { speakerLabels = [:] }
        if hadPublishedContent { contentRevision &+= 1 }
    }

    func updateReadiness(for episode: TranscriptEpisodeDescriptor) async {
        guard let generator else {
            readiness = nil
            return
        }
        let lifetime = UUID()
        readinessLifetime = lifetime
        let key = currentKey
        let result = await generator.readiness(for: episode)
        guard !Task.isCancelled, readinessLifetime == lifetime,
              currentKey == key, key?.episodeID == episode.id else { return }
        readiness = result
    }

    func invalidate() {
        activeLoad?.cancel()
        activeLoad = nil
        isLoading = false
        readinessLifetime = UUID()
        ownership.invalidate()
    }

    static func downloadAction(for readiness: TranscriptGenerationReadiness) -> DownloadAction {
        return switch readiness {
        case .downloadRequired: .download
        case .downloadSourceMismatch: .downloadAgain
        case .downloadSourceConflict, .speechUnavailable, .missingFeedLanguage,
             .unsupportedLanguage, .busy, .installingLanguageAsset, .ready: .none
        }
    }
}

enum TranscriptGenerationSurface: Sendable { case reader, settings }

struct SpeechModelQuestion: Identifiable {
    let id: UUID
    let episode: TranscriptEpisodeDescriptor
    let languageName: String
    let surface: TranscriptGenerationSurface
}

typealias TranscriptStartGate = @MainActor (TranscriptEpisodeDescriptor) async -> SpeechModelDownloadDecision

/// Owns the caller task for an explicit Generate action independently of any reader task.
@Observable @MainActor
final class TranscriptGenerationActionOwner {
    private static let logger = Logger(subsystem: "com.yourpods", category: "transcription")
    let generator: any TranscriptGenerating
    private let startGate: TranscriptStartGate?
    private(set) var activeEpisodeID: TranscriptEpisodeID?
    private(set) var lastError: Error?
    private(set) var lastAttemptedEpisode: TranscriptEpisodeDescriptor?
    private(set) var modelQuestion: SpeechModelQuestion?
    @ObservationIgnored private var actionTask: Task<Void, Never>?
    @ObservationIgnored private var gateCheck: (id: UUID, surface: TranscriptGenerationSurface, task: Task<Void, Never>)?
    @ObservationIgnored private var foregroundToken: UUID? = UUID()

    init(generator: any TranscriptGenerating, startGate: TranscriptStartGate? = nil) {
        self.generator = generator
        self.startGate = startGate
    }

    /// Check before claiming the generation slot. On the Mac there is no check or suspension.
    func request(_ episode: TranscriptEpisodeDescriptor, from surface: TranscriptGenerationSurface) {
        guard foregroundToken != nil else {
            Self.logger.debug("Ignoring a transcript request while the app is backgrounded")
            return
        }
        guard actionTask == nil, gateCheck == nil, modelQuestion == nil else {
            Self.logger.debug("Ignoring a transcript request while a job or speech model decision is pending")
            return
        }
        guard let startGate else {
            start(episode)
            return
        }
        let id = UUID()
        let task = Task { [weak self] in
            guard !Task.isCancelled else {
                Self.logger.debug("Skipping a cancelled speech model check")
                return
            }
            let decision = await startGate(episode)
            guard let self, gateCheck?.id == id else {
                Self.logger.debug("Dropping a speech model decision from a closed presentation")
                return
            }
            gateCheck = nil
            switch decision {
            case .proceed:
                start(episode)
            case .ask(let languageName):
                modelQuestion = SpeechModelQuestion(id: id, episode: episode, languageName: languageName, surface: surface)
            }
        }
        gateCheck = (id, surface, task)
    }

    /// Retry is another explicit request, with a fresh inventory and network check.
    func requestRetry(from surface: TranscriptGenerationSurface) {
        guard let lastAttemptedEpisode else {
            Self.logger.debug("Ignoring transcript retry without a previous attempt")
            return
        }
        request(lastAttemptedEpisode, from: surface)
    }

    /// Resolve the current question. Declining does not claim a generation job.
    func answerModelQuestion(download: Bool) {
        if let question = modelQuestion { answerModelQuestion(download: download, questionID: question.id) }
    }

    /// A callback from a replaced dialog must not accept or dismiss the new question.
    func answerModelQuestion(download: Bool, questionID: UUID) {
        guard let question = modelQuestion, questionID == question.id else {
            Self.logger.debug("Ignoring a stale speech model question answer")
            return
        }
        modelQuestion = nil
        if download { start(question.episode) }
    }

    /// Leaving a surface releases its preflight and question, but never cancels a started job.
    func dismissModelQuestion(from surface: TranscriptGenerationSurface) {
        if let check = gateCheck, check.surface == surface {
            gateCheck = nil
            check.task.cancel()
        }
        if let question = modelQuestion, question.surface == surface {
            answerModelQuestion(download: false, questionID: question.id)
        }
    }

    /// Retire preflight and invalidate any queued generation that hasn't entered the runner.
    func sceneDidEnterBackground() {
        foregroundToken = nil
        let check = gateCheck
        gateCheck = nil
        check?.task.cancel()
        modelQuestion = nil
    }

    /// A new foreground visit allows fresh taps, not old work. Inactive does not close a visit.
    func sceneDidBecomeActive() {
        if foregroundToken == nil { foregroundToken = UUID() }
    }

    @discardableResult
    func start(_ episode: TranscriptEpisodeDescriptor) -> Bool {
        guard let token = foregroundToken else {
            Self.logger.debug("Ignoring transcript generation while the app is backgrounded")
            return false
        }
        guard actionTask == nil else { return false }
        let episodeID = episode.id
        lastAttemptedEpisode = episode
        activeEpisodeID = episodeID
        lastError = nil
        let generator = self.generator
        actionTask = Task { [weak self] in
            do {
                guard self?.foregroundToken == token else {
                    Self.logger.debug("Discarding queued transcription from an earlier foreground visit")
                    throw CancellationError()
                }
                _ = try await generator.generate(episode) { _ in }
            } catch {
                if !(error is CancellationError) {
                    self?.lastError = error
                }
            }
            guard self?.activeEpisodeID == episodeID else { return }
            self?.activeEpisodeID = nil
            self?.actionTask = nil
        }
        return true
    }

    func cancel(episodeID: TranscriptEpisodeID) {
        guard activeEpisodeID == episodeID else { return }
        generator.cancel(episodeID: episodeID)
    }
}

/// What the reader says about a generated transcript's timings.
///
/// "The downloaded audio has changed" is a claim about the file, so it needs a proof of the audio now
/// playing to differ from the one the transcript was made from. That proof is missing whenever this episode
/// is not the one playing, or is streaming, which says nothing about the file.
enum TranscriptTimingNotice: Equatable, Sendable {
    /// Nothing to say.
    case none
    /// This episode plays, but not from a verified download, so its timings cannot be matched to the audio.
    case needsDownloadedPlayback
    /// The recorded input differs from the audio playing now, or was never recorded.
    case audioChanged

    static func notice(loadedSource: TranscriptReaderSource?, recordedInput: DownloadSourceIdentity?,
                       isPlayingThisEpisode: Bool, currentInput: DownloadSourceIdentity?) -> TranscriptTimingNotice {
        guard loadedSource == .generatedOnThisMac else { return .none }
        guard let recordedInput else { return .audioChanged }
        guard isPlayingThisEpisode else { return .none }
        guard let currentInput else { return .needsDownloadedPlayback }
        return currentInput == recordedInput ? .none : .audioChanged
    }
}

import Foundation
import Observation
import SwiftUI

struct TranscriptEpisodeID: Codable, Hashable, Sendable {
    let feedURL: String
    let guid: String
    var entityIdentifier: String { "\(feedURL)|\(guid)" }
}

struct TranscriptCue: Codable, Equatable, Sendable {
    let text: String
    let start: TimeInterval
    let duration: TimeInterval
    let speaker: String?
    var end: TimeInterval { start + duration }

    init(text: String, start: TimeInterval, duration: TimeInterval, speaker: String? = nil) {
        self.text = text
        self.start = start
        self.duration = duration
        self.speaker = speaker
    }

    init(item: TranscriptItem) {
        self.init(text: item.text, start: item.start, duration: item.duration, speaker: item.speaker)
    }

    var transcriptItem: TranscriptItem {
        TranscriptItem(text: text, start: start, duration: duration, speaker: speaker)
    }
}

struct TranscriptEpisodeDescriptor: Codable, Sendable {
    let id: TranscriptEpisodeID
    let episodeTitle: String
    let podcastTitle: String
    let feedLanguage: String?
    let audioURL: String
    let transcriptURL: String?
    let transcriptType: String?
    let durationSeconds: Int?
    let publishedAt: Date?
    let artworkURL: String?

}

extension TranscriptEpisodeDescriptor {
    init?(queueItem: QueueItem) {
        guard !queueItem.podcastUrl.isEmpty, !queueItem.id.isEmpty, !queueItem.audioUrl.isEmpty else { return nil }
        id = TranscriptEpisodeID(feedURL: queueItem.podcastUrl, guid: queueItem.id)
        episodeTitle = queueItem.title
        podcastTitle = queueItem.podcastTitle
        feedLanguage = nil
        audioURL = queueItem.audioUrl
        transcriptURL = queueItem.transcriptUrl
        transcriptType = queueItem.transcriptType
        durationSeconds = queueItem.durationSeconds
        publishedAt = queueItem.pubDate
        artworkURL = queueItem.artworkUrl
    }

    init?(episode: Episode) {
        guard let podcast = episode.podcast, !podcast.url.isEmpty,
              !episode.guid.isEmpty, let audioURL = episode.audioUrl, !audioURL.isEmpty else { return nil }
        id = TranscriptEpisodeID(feedURL: podcast.url, guid: episode.guid)
        episodeTitle = episode.title
        podcastTitle = podcast.title
        feedLanguage = podcast.language
        self.audioURL = audioURL
        transcriptURL = episode.transcriptUrl
        transcriptType = episode.transcriptType
        durationSeconds = episode.durationSeconds
        publishedAt = episode.pubDate
        artworkURL = episode.imageUrl ?? podcast.logoUrl
    }
}

/// Composite identity for a visible transcript descriptor while live metadata is resolving.
struct TranscriptPresentationRequest: Hashable, Sendable {
    let episodeID: TranscriptEpisodeID
    let audioURL: String
    let transcriptURL: String?
    let transcriptType: String?

    init(_ descriptor: TranscriptEpisodeDescriptor) {
        episodeID = descriptor.id
        audioURL = descriptor.audioURL
        transcriptURL = descriptor.transcriptURL
        transcriptType = descriptor.transcriptType
    }

    func hasSamePlaybackSource(as other: TranscriptPresentationRequest) -> Bool {
        episodeID == other.episodeID && audioURL == other.audioURL
    }
}

/// Shared state seam for fencing descriptor publication and actions to the exact reader request.
@Observable @MainActor
final class TranscriptDescriptorPresentationState {
    private(set) var request: TranscriptPresentationRequest?
    private(set) var descriptor: TranscriptEpisodeDescriptor?
    private var requestToken = UUID()

    @discardableResult
    func beginResolution(for request: TranscriptPresentationRequest) -> UUID {
        if self.request != request { descriptor = nil }
        self.request = request
        let token = UUID()
        requestToken = token
        return token
    }

    func resolve(for request: TranscriptPresentationRequest,
                 using operation: @MainActor () async -> TranscriptEpisodeDescriptor?) async {
        let token = beginResolution(for: request)
        let resolved = await operation()
        guard !Task.isCancelled, requestToken == token, self.request == request,
              let resolved,
              request.hasSamePlaybackSource(as: TranscriptPresentationRequest(resolved)) else { return }
        descriptor = resolved
    }

    func descriptor(for request: TranscriptPresentationRequest) -> TranscriptEpisodeDescriptor? {
        guard self.request == request else { return nil }
        return descriptor
    }

    func permitsAction(for request: TranscriptPresentationRequest,
                       descriptor: TranscriptEpisodeDescriptor) -> Bool {
        guard let lifetimeRequest = self.request, let currentDescriptor = self.descriptor else { return false }
        return lifetimeRequest.hasSamePlaybackSource(as: request) &&
            TranscriptPresentationRequest(descriptor) == request &&
            TranscriptPresentationRequest(currentDescriptor) == request
    }

    func invalidate() {
        requestToken = UUID()
        request = nil
        descriptor = nil
    }
}

/// Event identity for generator readiness; playback position is deliberately absent.
struct TranscriptReadinessEventKey: Hashable, Sendable {
    let episodeID: TranscriptEpisodeID
    let audioURL: String
    let feedLanguage: String?
    let publisherURL: String?
    let publisherType: String?
    let downloadRevision: UInt64
    let provenanceRevision: UInt64
    let downloadInitializationRevision: UInt64
    let isDownloaded: Bool
    let generatorAvailable: Bool
    let speechIsAvailable: Bool
    let activeEpisodeID: TranscriptEpisodeID?
    let languageRevision: UInt64
}

enum TranscriptRecordSource: String, Codable, Hashable, Sendable {
    case generatedOnThisMac
    case publisher
}

struct DownloadSourceIdentity: Codable, Equatable, Sendable {
    let podcastURL: String
    let originalAudioURL: String
    let fileSizeBytes: Int64
    let fileModificationTimeMilliseconds: Int64
}

enum DownloadedAudioResolution: Equatable, Sendable {
    case available(URL)
    case missing
    case sourceMismatch
    case sourceConflict
}

struct TranscriptRecord: Codable, Sendable {
    var schemaVersion: Int = 1
    let source: TranscriptRecordSource
    let episode: TranscriptEpisodeDescriptor
    let createdAt: Date
    let languageIdentifier: String?
    let cues: [TranscriptCue]
    var inputSource: DownloadSourceIdentity? = nil

    var transcript: Transcript {
        Transcript(items: cues.map(\.transcriptItem), type: "text/plain")
    }
}

enum TranscriptGenerationReadiness: Equatable, Sendable {
    case speechUnavailable
    case missingFeedLanguage
    case unsupportedLanguage
    case downloadRequired
    case downloadSourceMismatch
    case downloadSourceConflict
    case busy
    case installingLanguageAsset(progress: Double)
    case ready
}

struct TranscriptGenerationProgress: Equatable, Sendable {
    enum Phase: String, Sendable {
        case installingLanguageAsset
        case preparingAnalyzer
        case transcribing
    }

    let phase: Phase
    let fractionCompleted: Double?
    let completedAudioSeconds: Double?
    /// Seconds of work left, once the generator has measured enough of the job to say.
    let estimatedSecondsRemaining: Double?

    init(phase: Phase, fractionCompleted: Double? = nil, completedAudioSeconds: Double? = nil,
         estimatedSecondsRemaining: Double? = nil) {
        self.phase = phase
        self.fractionCompleted = fractionCompleted.flatMap { value in
            value.isFinite ? min(1, max(0, value)) : nil
        }
        self.completedAudioSeconds = completedAudioSeconds
        self.estimatedSecondsRemaining = estimatedSecondsRemaining
    }

    var localizedPhaseDescription: String {
        switch phase {
        case .installingLanguageAsset:
            String(localized: "Installing Speech Language", defaultValue: "Installing Speech Language")
        case .preparingAnalyzer:
            String(localized: "Preparing Speech Recognition", defaultValue: "Preparing Speech Recognition")
        case .transcribing:
            String(localized: "Transcribing Audio", defaultValue: "Transcribing Audio")
        }
    }

    var localizedAccessibilityDescription: String {
        String(localized: "a11y.transcript.progress",
               defaultValue: "Transcription progress: \(localizedPhaseDescription).")
    }
}

/// Time left in a transcription, extrapolated from the job's first reading at the rate it has kept since.
/// Silent until progress has moved over at least `minimumElapsed` seconds.
struct TranscriptionTimeEstimator {
    static let minimumElapsed: TimeInterval = 3
    private var first: (fraction: Double, at: Date)?

    mutating func record(_ fraction: Double?, at now: Date) -> TimeInterval? {
        guard let fraction else { return nil }
        guard let first else {
            self.first = (fraction, now)
            return nil
        }
        let elapsed = now.timeIntervalSince(first.at)
        let moved = fraction - first.fraction
        guard elapsed >= Self.minimumElapsed, moved > 0 else { return nil }
        return max(0, (1 - fraction) * elapsed / moved)
    }
}

@MainActor
protocol TranscriptGenerating: AnyObject, Sendable {
    var speechIsAvailable: Bool { get }
    var activeEpisodeID: TranscriptEpisodeID? { get }
    var generationProgress: TranscriptGenerationProgress? { get }
    var transcriptRevision: UInt64 { get }
    func readiness(for episode: TranscriptEpisodeDescriptor) async -> TranscriptGenerationReadiness
    func transcript(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> Transcript?
    func generate(_ episode: TranscriptEpisodeDescriptor,
                  progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void) async throws -> Transcript
    func cancel(episodeID: TranscriptEpisodeID)
}

extension TranscriptGenerating {
    var activeEpisodeID: TranscriptEpisodeID? { nil }
    var generationProgress: TranscriptGenerationProgress? { nil }
    var transcriptRevision: UInt64 { 0 }
}

/// Ultra's side of the reader, as closures over the store. Built only by `UltraStore.transcriptLookup()`.
///
/// The transcript reader never names the store: it asks the presentation provider, which holds one of these. Each closure takes
/// the episode as the reader knows it, and the lookup keys it for the store.
struct UltraTranscriptLookup: Sendable {
    /// What decides which transcript opens: the one-off pick, the two settings levels and Ultra's file address. Every read it
    /// makes is observable, so a `TrackedValue` over it recomputes when one of them changes and not on a playback tick. The podcast
    /// override level is observable through the app root's closure, which reads the subscription's SwiftData `Podcast.settings`; a
    /// lookup built over a plain dictionary (a test harness) does not exercise that.
    let inputs: @MainActor @Sendable (TranscriptEpisodeDescriptor) -> TranscriptSourceInputs
    /// Holds the listener's one-off pick for this episode until relaunch. It writes no setting and reaches no server.
    let choose: @MainActor @Sendable (UltraSource, UltraSourceKind, TranscriptEpisodeDescriptor) -> Void
    /// Reads the episode's Ultra results when the store holds none, so the files are there to read. It is called once per
    /// subject change, never per recompute or render: the store keeps no negative cache, so an episode that is not unlocked sends
    /// its request again on every call. The reader is the caller.
    let prepare: @MainActor @Sendable (TranscriptEpisodeDescriptor) async -> Void
    /// Whether an Ultra transcript may exist for the episode: a ready row whose results are not loaded yet, or that name one.
    let mayExist: @MainActor @Sendable (TranscriptEpisodeDescriptor) -> Bool
    /// The length Ultra measured for the episode's audio, once its results are held.
    let measuredDurationSec: @MainActor @Sendable (TranscriptEpisodeDescriptor) -> Int?
    /// The target of the thumbs under Ultra's transcript, or nil unless Ultra is on and the held answer can be rated. Declared
    /// last, with a default, so a lookup built without ratings still compiles.
    var ratingTarget: @MainActor @Sendable (TranscriptEpisodeDescriptor) -> UltraVoteTarget? = { _ in nil }
    /// The book that holds the listener's ratings, for the thumbs row's `\.ultraVotes`: a Mac reader window inherits no environment.
    var votes: @MainActor @Sendable () -> UltraVoteBook? = { nil }
}

/// Shared presentation seam for transcript readers: both platforms inject their app-retained
/// composition, with a local generator on iOS 26 and macOS 26 or later.
@MainActor
protocol TranscriptPresentationProviding: AnyObject, Sendable {
    var episodeResolver: PlaybackEpisodeResolver? { get }
    var transcriptGenerator: (any TranscriptGenerating)? { get }
    /// Whether this platform installs a generator once bootstrapped. Where it doesn't, the reader never shows its preparation.
    var expectsGenerator: Bool { get }
    var actionOwner: TranscriptGenerationActionOwner? { get }
    var preferGeneratedOnThisMac: Bool { get }
    var preferenceRevision: UInt64 { get }
    var bootstrapFailure: String? { get }
    var isBootstrapping: Bool { get }
    func bootstrapIfNeeded() async
    func recordOpenedPublisher(_ episode: TranscriptEpisodeDescriptor, cues: [TranscriptCue]) async
    func savedRecord(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> TranscriptRecord?
    func checkedInputSource(for episode: TranscriptEpisodeDescriptor, currentItem: QueueItem?) -> DownloadSourceIdentity?
    /// What decides which transcript opens, or nil for a provider with no Ultra side and no preference to fold in. Read it
    /// through a `TrackedValue`, never from `body`: the reader re-renders on every playback tick.
    func transcriptSourceInputs(for episode: TranscriptEpisodeDescriptor) -> TranscriptSourceInputs?
    /// Holds the listener's one-off pick of `source` for `kind` on this episode until relaunch.
    func chooseUltraSource(_ source: UltraSource, kind: UltraSourceKind, for episode: TranscriptEpisodeDescriptor)
    /// Reads the episode's Ultra results when none are held. Once per subject change, never per recompute or render.
    func prepareUltraFiles(for episode: TranscriptEpisodeDescriptor) async
    /// Whether an Ultra transcript may exist for the episode (the Transcript button's third term).
    func ultraTranscriptMayExist(for episode: TranscriptEpisodeDescriptor) -> Bool
    /// The length Ultra measured for the episode's audio, once its results are held.
    func ultraMeasuredDuration(for episode: TranscriptEpisodeDescriptor) -> Int?
    /// The target of the thumbs that rate this episode's Ultra transcript, or nil while ratings are closed. Read it through a
    /// `TrackedValue`, never from `body`: the reader re-renders on every playback tick.
    func ultraRatingTarget(for episode: TranscriptEpisodeDescriptor) -> UltraVoteTarget?
    /// The book the thumbs row reads, handed over here because the reader's window inherits no environment. A `func`, so the witness
    /// scan in `TranscriptSourceInputsTests` can see it.
    func ultraVoteBook() -> UltraVoteBook?
}

extension TranscriptPresentationProviding {
    /// Whether the reader shows "Preparing transcription…" or the bootstrap retry: a generator is expected and not installed.
    var showsGeneratorPreparation: Bool { expectsGenerator && transcriptGenerator == nil }
    /// Whether the bootstrap state adds the reader's controls block (its "Preparing" line or retry): only where a generator is expected.
    var bootstrapContributesControls: Bool { expectsGenerator && (isBootstrapping || bootstrapFailure != nil) }
    /// Whether a bootstrap in flight stands for a generator on its way: only where one is expected.
    var generatorIsOnItsWay: Bool { expectsGenerator && isBootstrapping }
    var bootstrapFailure: String? { nil }
    var isBootstrapping: Bool { false }
    func bootstrapIfNeeded() async {}
    func recordOpenedPublisher(_ episode: TranscriptEpisodeDescriptor, cues: [TranscriptCue]) async {}
    func savedRecord(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> TranscriptRecord? { nil }
    func checkedInputSource(for episode: TranscriptEpisodeDescriptor, currentItem: QueueItem?) -> DownloadSourceIdentity? { nil }
    func transcriptSourceInputs(for episode: TranscriptEpisodeDescriptor) -> TranscriptSourceInputs? { nil }
    func chooseUltraSource(_ source: UltraSource, kind: UltraSourceKind, for episode: TranscriptEpisodeDescriptor) {}
    func prepareUltraFiles(for episode: TranscriptEpisodeDescriptor) async {}
    func ultraTranscriptMayExist(for episode: TranscriptEpisodeDescriptor) -> Bool { false }
    func ultraMeasuredDuration(for episode: TranscriptEpisodeDescriptor) -> Int? { nil }
    func ultraRatingTarget(for episode: TranscriptEpisodeDescriptor) -> UltraVoteTarget? { nil }
    func ultraVoteBook() -> UltraVoteBook? { nil }
}

private struct TranscriptPresentationKey: EnvironmentKey {
    static let defaultValue: (any TranscriptPresentationProviding)? = nil
}

private struct TranscriptGeneratorKey: EnvironmentKey {
    static let defaultValue: (any TranscriptGenerating)? = nil
}

extension EnvironmentValues {
    /// Optional on-device generator; reading transcripts does not require it.
    var transcriptGenerator: (any TranscriptGenerating)? {
        get { self[TranscriptGeneratorKey.self] }
        set { self[TranscriptGeneratorKey.self] = newValue }
    }

    var transcriptPresentation: (any TranscriptPresentationProviding)? {
        get { self[TranscriptPresentationKey.self] }
        set { self[TranscriptPresentationKey.self] = newValue }
    }
}

@MainActor
final class TranscriptPresentationContext: TranscriptPresentationProviding {
    let episodeResolver: PlaybackEpisodeResolver?
    var transcriptGenerator: (any TranscriptGenerating)? { nil }
    var expectsGenerator: Bool { false }
    var actionOwner: TranscriptGenerationActionOwner? { nil }
    let preferGeneratedOnThisMac = false
    let preferenceRevision: UInt64 = 0
    /// Ultra's side of the reader. Set once at launch, after the store exists; nil answers every member's default.
    var ultraLookup: UltraTranscriptLookup?

    init(resolver: PlaybackEpisodeResolver? = nil) { episodeResolver = resolver }

    func transcriptSourceInputs(for episode: TranscriptEpisodeDescriptor) -> TranscriptSourceInputs? {
        ultraLookup?.inputs(episode)
    }

    func chooseUltraSource(_ source: UltraSource, kind: UltraSourceKind, for episode: TranscriptEpisodeDescriptor) {
        ultraLookup?.choose(source, kind, episode)
    }

    func prepareUltraFiles(for episode: TranscriptEpisodeDescriptor) async {
        await ultraLookup?.prepare(episode)
    }

    func ultraTranscriptMayExist(for episode: TranscriptEpisodeDescriptor) -> Bool {
        ultraLookup?.mayExist(episode) ?? false
    }

    func ultraMeasuredDuration(for episode: TranscriptEpisodeDescriptor) -> Int? {
        ultraLookup?.measuredDurationSec(episode)
    }

    func ultraRatingTarget(for episode: TranscriptEpisodeDescriptor) -> UltraVoteTarget? {
        ultraLookup?.ratingTarget(episode)
    }

    func ultraVoteBook() -> UltraVoteBook? {
        ultraLookup?.votes()
    }
}

/// When the Transcript button is drawn: the episode names a publisher transcript, a generator exists
/// and its speech recognition is available right now, or Ultra may have a transcript for it.
enum TranscriptButtonGate {
    /// A publisher URL, a generator that can transcribe now, or an Ultra transcript that may exist. A nil descriptor (not yet
    /// resolved) still shows the button when such a generator exists, as it does today on the Mac, and cannot ask Ultra anything.
    /// `speechIsAvailable` is read live on every call, never cached, so a device that cannot transcribe draws no button that only
    /// leads to "Unavailable".
    ///
    /// The Ultra term reads the store's held rows, so a caller that re-renders on a playback tick pays that read each time.
    @MainActor static func isShown(descriptor: TranscriptEpisodeDescriptor?,
                                   presentation: (any TranscriptPresentationProviding)?) -> Bool {
        if descriptor?.transcriptURL?.isEmpty == false { return true }
        if let generator = presentation?.transcriptGenerator, generator.speechIsAvailable { return true }
        guard let descriptor else { return false }
        return presentation?.ultraTranscriptMayExist(for: descriptor) == true
    }
}

enum TranscriptSourcePreference {
    /// Choose the preferred locally available source, falling back to the other.
    static func resolve(preferGeneratedOnThisMac: Bool, generated: Transcript?, publisher: Transcript?) -> Transcript? {
        preferGeneratedOnThisMac ? generated ?? publisher : publisher ?? generated
    }
}

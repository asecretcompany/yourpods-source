import Foundation

enum TranscriptActivationResult: Equatable, Sendable {
    case accepted, locked, untimed, sourceChanged, episodeUnavailable, queueCollision, superseded
}

/// Immutable request/playback observations; the existing scene and command owners provide revisions.
struct TranscriptPlaybackRequestContext: Equatable, Sendable {
    var isUnlocked: Bool
    var isVisible: Bool
    var query: String
    var corpusRevision: UInt64
    var sourcePreferenceRevision: UInt64
    var sourceRevision: UInt64
    var gateRevision: UInt64
    var commandRevision: UInt64
    var current: QueueItem?
    var queue: [QueueItem]
    var isSourceSettled: Bool = true

    func matchesRequest(_ other: Self) -> Bool {
        isUnlocked == other.isUnlocked && isVisible == other.isVisible && query == other.query
            && corpusRevision == other.corpusRevision
            && sourcePreferenceRevision == other.sourcePreferenceRevision
            && sourceRevision == other.sourceRevision && gateRevision == other.gateRevision
            && commandRevision == other.commandRevision && isSourceSettled == other.isSourceSettled
    }
}

typealias TranscriptPlaybackRequestFence = @MainActor () -> Bool

@MainActor
final class TranscriptSearchPlaybackRouter {
    private let resolveLocalAudio: @MainActor (TranscriptEpisodeDescriptor) async -> DownloadedAudioResolution
    private let currentInputIdentity: @MainActor (TranscriptEpisodeDescriptor) async -> DownloadSourceIdentity?
    private let checkedInputIdentity: (@MainActor (TranscriptEpisodeDescriptor) -> DownloadSourceIdentity?)?
    private let loadPlaybackSnapshot: @MainActor (PlaybackEpisodeIdentity) async -> PlaybackEpisodeSnapshot?
    private let activateSnapshotAt: @MainActor (PlaybackEpisodeSnapshot, TimeInterval,
        DownloadedAudioResolution, @escaping TranscriptPlaybackRequestFence) -> Bool
    private let context: @MainActor () -> TranscriptPlaybackRequestContext
    private var activationToken: UUID?
    convenience init(resolveLocalAudio: @escaping @MainActor (TranscriptEpisodeDescriptor) async -> DownloadedAudioResolution,
         currentInputIdentity: @escaping @MainActor (TranscriptEpisodeDescriptor) async -> DownloadSourceIdentity?,
         loadPlaybackSnapshot: @escaping @MainActor (PlaybackEpisodeIdentity) async -> PlaybackEpisodeSnapshot?,
         activateSnapshotAt: @escaping @MainActor (PlaybackEpisodeSnapshot, TimeInterval, DownloadedAudioResolution) -> Bool,
         checkedInputIdentity: (@MainActor (TranscriptEpisodeDescriptor) -> DownloadSourceIdentity?)? = nil,
         context: @escaping @MainActor () -> TranscriptPlaybackRequestContext) {
        self.init(resolveLocalAudio: resolveLocalAudio,
                  currentInputIdentity: currentInputIdentity,
                  loadPlaybackSnapshot: loadPlaybackSnapshot,
                  activateSnapshotAtWithFence: { snapshot, position, localAudio, _ in
                      activateSnapshotAt(snapshot, position, localAudio)
                  }, checkedInputIdentity: checkedInputIdentity, context: context)
    }

    // Production composition must carry this fence into its deferred preparation.
    init(resolveLocalAudio: @escaping @MainActor (TranscriptEpisodeDescriptor) async -> DownloadedAudioResolution,
         currentInputIdentity: @escaping @MainActor (TranscriptEpisodeDescriptor) async -> DownloadSourceIdentity?,
         loadPlaybackSnapshot: @escaping @MainActor (PlaybackEpisodeIdentity) async -> PlaybackEpisodeSnapshot?,
         activateSnapshotAtWithFence: @escaping @MainActor (PlaybackEpisodeSnapshot, TimeInterval,
             DownloadedAudioResolution, @escaping TranscriptPlaybackRequestFence) -> Bool,
         checkedInputIdentity: (@MainActor (TranscriptEpisodeDescriptor) -> DownloadSourceIdentity?)? = nil,
         context: @escaping @MainActor () -> TranscriptPlaybackRequestContext) {
        self.resolveLocalAudio = resolveLocalAudio
        self.currentInputIdentity = currentInputIdentity
        self.checkedInputIdentity = checkedInputIdentity
        self.loadPlaybackSnapshot = loadPlaybackSnapshot
        self.activateSnapshotAt = activateSnapshotAtWithFence
        self.context = context
    }

    /// Verify an explicit passage request without mutating audio on rejection.
    func activate(_ result: TranscriptSearchResult) async -> TranscriptActivationResult {
        let token = UUID()
        activationToken = token
        let captured = context()
        guard captured.isUnlocked else { return .locked }
        guard captured.isVisible, captured.isSourceSettled, !Task.isCancelled else { return .superseded }
        guard let position = result.seekPosition, position < Double(Int.max) else { return .untimed }
        let requestFence: TranscriptPlaybackRequestFence = { [weak self] in
            guard let self, !Task.isCancelled, self.activationToken == token else { return false }
            let live = self.context()
            return live.isUnlocked && live.isVisible && live.isSourceSettled && live.matchesRequest(captured)
        }
        let localAudio = await resolveLocalAudio(result.episode)
        guard requestFence() else { return .superseded }
        if result.source == .generatedOnThisMac {
            let currentInput = await currentInputIdentity(result.episode)
            guard requestFence() else { return .superseded }
            guard case .available = localAudio, let recorded = result.inputSource,
                  recorded.podcastURL == result.episodeID.feedURL,
                  recorded.originalAudioURL == result.episode.audioURL,
                  currentInput == recorded else { return .sourceChanged }
        }
        let snapshot = await loadPlaybackSnapshot(.init(feedURL: result.episodeID.feedURL,
                                                       guid: result.episodeID.guid))
        guard requestFence() else { return .superseded }
        guard let snapshot else { return .episodeUnavailable }
        let item = snapshot.queueItem
        guard item.id == result.episodeID.guid, item.podcastUrl == result.episodeID.feedURL,
              item.audioUrl == result.episode.audioURL,
              TranscriptPlaybackItemBuilder.build(snapshot, position: position) != nil else { return .sourceChanged }
        let live = context()
        guard TranscriptPlaybackCollisionPolicy.permits(item, current: live.current, queue: live.queue) else {
            return .queueCollision
        }
        guard requestFence() else { return .superseded }
        // Production supplies the same checked-cache accessor as the engine. Keep this proof
        // check live through the canonical deferred task, even before a mutation settles.
        let canonicalFence: TranscriptPlaybackRequestFence = { [weak self] in
            guard requestFence() else { return false }
            if result.source == .generatedOnThisMac, let readProof = self?.checkedInputIdentity {
                guard let recorded = result.inputSource, readProof(result.episode) == recorded else { return false }
            }
            return true
        }
        guard canonicalFence() else { return .sourceChanged }
        return activateSnapshotAt(snapshot, position, localAudio, canonicalFence) ? .accepted : .superseded
    }
}

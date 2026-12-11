#if os(macOS)
import Foundation
import Observation
import OSLog

enum LiveCaptionState: Equatable, Sendable {
    case noEpisode, noTimedTranscript, gap
    case caption(TranscriptCue)
}

enum LiveCaptionsProjection {
    static func captionState(itemIdentity: TranscriptEpisodeID?, transcript: Transcript?,
                             position: TimeInterval) -> LiveCaptionState {
        guard itemIdentity != nil else { return .noEpisode }
        guard let transcript, transcript.items.contains(where: {
            TranscriptTimeline.hasValidTiming(start: $0.start, duration: $0.duration)
        }) else { return .noTimedTranscript }
        guard let index = TranscriptTimeline.currentIndex(in: transcript.items, at: position) else { return .gap }
        return .caption(TranscriptCue(item: transcript.items[index]))
    }
}

/// sourceKey retains exact feed/GUID, original audio URL, publisher URL/type and preference revision.
/// sourceRequestRevision is a captions source-request lifetime, advanced only by source events.
/// Do not bind it to the playback command counter: pause and seek must not reload captions.
struct LiveCaptionsSourceRequest: Equatable, Sendable {
    var sourceKey: TranscriptSourceLoadKey
    var preferGenerated: Bool
    var sourceRequestRevision: UInt64
    var storeRevision: UInt64
    var currentInputSource: DownloadSourceIdentity?
}

/// Mutable values permit tests to vary one ownership dimension at a time.
struct LiveCaptionsContext: Equatable, Sendable {
    var request: LiveCaptionsSourceRequest?
    var isVisible: Bool
    var isUnlocked: Bool
    var visibilityRevision: UInt64
    var gateRevision: UInt64
}

extension LiveCaptionsContext {
    /// How a new context relates to the one whose record is on screen.
    enum Relation: Equatable, Sendable {
        /// Identical.
        case same
        /// Different in a way that cannot change what is shown.
        case unaffected
        /// The same episode and source, but its saved record may have been rewritten.
        case contentOnly
        /// A different episode, source, lifetime or proof: what is on screen is no longer authorized.
        case replaced
    }

    /// Classify this context against the one whose record is on screen.
    ///
    /// The revisions in `LiveCaptionsSourceRequest` are global counters: they move when any download settles
    /// or any transcript is saved, usually for some other episode. They can only mean "this episode's record
    /// may have been rewritten", which a quiet reload settles without blanking the caption. The input proof
    /// is different. It authorizes generated timing only, and another episode's download withdraws every
    /// episode's proof for a moment, so it is ignored for any other record but a generated one.
    func relation(toLoaded loaded: LiveCaptionsContext, loadedRecordSource: TranscriptRecordSource?) -> Relation {
        if self == loaded { return .same }
        guard isVisible == loaded.isVisible, isUnlocked == loaded.isUnlocked,
              visibilityRevision == loaded.visibilityRevision, gateRevision == loaded.gateRevision,
              let new = request, let old = loaded.request,
              new.preferGenerated == old.preferGenerated,
              new.sourceKey.sameEpisodeAndChoice(as: old.sourceKey) else { return .replaced }
        if new.currentInputSource != old.currentInputSource, loadedRecordSource == .generatedOnThisMac {
            return .replaced
        }
        let moved = new.sourceKey.transcriptRevision != old.sourceKey.transcriptRevision
            || new.sourceRequestRevision != old.sourceRequestRevision || new.storeRevision != old.storeRevision
        return moved ? .contentOnly : .unaffected
    }
}

private extension TranscriptSourceLoadKey {
    /// Everything but the generated-transcript revision: which episode, which audio, which transcript, which choice.
    func sameEpisodeAndChoice(as other: TranscriptSourceLoadKey) -> Bool {
        episodeID == other.episodeID && audioURL == other.audioURL && publisherURL == other.publisherURL
            && publisherType == other.publisherType && preferenceRevision == other.preferenceRevision
            && generatorAvailable == other.generatorAvailable && selectedSource == other.selectedSource
    }
}

enum LiveCaptionsPresentation: Equatable, Sendable {
    case hidden, locked, loading, failed
    case ready(LiveCaptionState)
}

@Observable @MainActor
final class LiveCaptionsController {
    private static let logger = Logger(subsystem: "com.yourpods", category: "transcript")
    private(set) var presentation: LiveCaptionsPresentation = .hidden
    @ObservationIgnored private let currentContext: @MainActor () -> LiveCaptionsContext
    @ObservationIgnored private let load: @MainActor (LiveCaptionsSourceRequest) async throws -> TranscriptRecord?
    @ObservationIgnored private var sourceTask: Task<TranscriptRecord?, any Error>?
    @ObservationIgnored private var requestToken = UUID()
    @ObservationIgnored private var loadedContext: LiveCaptionsContext?
    @ObservationIgnored private var loadedRecordSource: TranscriptRecordSource?
    @ObservationIgnored private var retainedTranscript: Transcript?
    @ObservationIgnored private var hasTimedContent = false
    @ObservationIgnored private var position: TimeInterval = 0

    init(currentContext: @escaping @MainActor () -> LiveCaptionsContext,
         load: @escaping @MainActor (LiveCaptionsSourceRequest) async throws -> TranscriptRecord?) {
        self.currentContext = currentContext
        self.load = load
    }

    /// SwiftUI event task; caller cancellation must cancel owned inner source work.
    func refresh() async {
        let context = currentContext()
        guard context.isVisible, context.isUnlocked, let request = context.request else {
            invalidate()
            return
        }
        // A reload that cannot change what is shown keeps it on screen and swaps on arrival.
        var quiet = false
        if let loaded = loadedContext {
            switch context.relation(toLoaded: loaded, loadedRecordSource: loadedRecordSource) {
            case .same: return
            case .unaffected: loadedContext = context; return
            case .contentOnly: quiet = true
            case .replaced: break
            }
        }
        sourceTask?.cancel()
        let token = UUID()
        requestToken = token
        if !quiet {
            loadedContext = nil
            loadedRecordSource = nil
            retainedTranscript = nil
            hasTimedContent = false
            publish(.loading)
        }
        let task = Task { @MainActor [load] in
            try Task.checkCancellation()
            return try await load(request)
        }
        sourceTask = task
        do {
            let record = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard requestToken == token else { return }
            sourceTask = nil
            guard !Task.isCancelled, !task.isCancelled else { cancelledWhileLoading(context, quiet: quiet); return }
            guard mayPublish(context, recordSource: record?.source) else { return }
            retainedTranscript = nil
            hasTimedContent = false
            if let record, Self.permitsTiming(record, request: request) {
                retainedTranscript = record.transcript
                hasTimedContent = record.cues.contains {
                    TranscriptTimeline.hasValidTiming(start: $0.start, duration: $0.duration)
                }
            }
            loadedContext = context
            loadedRecordSource = record?.source
            project()
        } catch {
            guard requestToken == token else { return }
            sourceTask = nil
            if Task.isCancelled || task.isCancelled || error is CancellationError {
                cancelledWhileLoading(context, quiet: quiet)
            } else if quiet {
                // A failed background reload is not worth a working caption.
                Self.logger.error("Saved captions could not be refreshed: \(String(describing: error), privacy: .private)")
            } else {
                guard currentContext() == context else { invalidate(); return }
                Self.logger.error("Saved captions could not be loaded: \(String(describing: error), privacy: .private)")
                publish(.failed)
            }
        }
    }

    /// Whether a finished load may publish. The context moved on while it ran: a change that cannot alter what
    /// is shown just drops this result (the restarted refresh loads again); anything else invalidates.
    private func mayPublish(_ loadedFor: LiveCaptionsContext, recordSource: TranscriptRecordSource?) -> Bool {
        let current = currentContext()
        guard current != loadedFor else { return true }
        if current.relation(toLoaded: loadedFor, loadedRecordSource: recordSource) == .replaced { invalidate() }
        return false
    }

    /// A cancelled quiet reload, typically cut short by the restart of the window's task for a newer context
    /// that cannot alter what is shown, leaves the caption alone. Everything else is withdrawn.
    private func cancelledWhileLoading(_ context: LiveCaptionsContext, quiet: Bool) {
        if quiet, currentContext().relation(toLoaded: context, loadedRecordSource: loadedRecordSource) != .replaced { return }
        invalidate()
    }

    /// The window's context changed: invalidate only what the change makes wrong.
    func contextDidChange() {
        let context = currentContext()
        guard let loaded = loadedContext else { invalidate(); return }
        switch context.relation(toLoaded: loaded, loadedRecordSource: loadedRecordSource) {
        case .same, .contentOnly: break              // refresh() reloads quietly and swaps on arrival
        case .unaffected: loadedContext = context
        case .replaced: invalidate()
        }
    }

    /// Synchronous visibility/gate/source invalidation, before replacement async work starts.
    func invalidate() {
        requestToken = UUID()
        sourceTask?.cancel()
        sourceTask = nil
        loadedContext = nil
        loadedRecordSource = nil
        retainedTranscript = nil
        hasTimedContent = false
        let context = currentContext()
        if !context.isVisible { publish(.hidden) }
        else if !context.isUnlocked { publish(.locked) }
        else if context.request == nil { publish(.ready(.noEpisode)) }
        else { publish(.loading) }
    }

    /// Existing playback clock only. This method may not call either injected closure.
    func tick(position: TimeInterval, isPlaying: Bool, playbackRate: Float) {
        self.position = position
        // AudioManager supplies the absolute clock, including paused and rate-adjusted playback.
        guard loadedContext != nil else { return }
        project()
    }

    private func project() {
        guard let loadedContext else { return }
        guard loadedContext.request != nil else { publish(.ready(.noEpisode)); return }
        guard hasTimedContent, let retainedTranscript else { publish(.ready(.noTimedTranscript)); return }
        if let index = TranscriptTimeline.currentIndex(in: retainedTranscript.items, at: position) {
            publish(.ready(.caption(TranscriptCue(item: retainedTranscript.items[index]))))
        } else {
            publish(.ready(.gap))
        }
    }

    private func publish(_ value: LiveCaptionsPresentation) {
        if presentation != value { presentation = value }
    }

    private static func permitsTiming(_ record: TranscriptRecord, request: LiveCaptionsSourceRequest) -> Bool {
        let key = request.sourceKey
        guard record.episode.id == key.episodeID, record.episode.audioURL == key.audioURL,
              key.selectedSource == nil || record.source == key.selectedSource else { return false }
        if record.source == .publisher {
            return record.episode.transcriptURL == key.publisherURL && record.episode.transcriptType == key.publisherType
        }
        guard let input = record.inputSource, input == request.currentInputSource,
              input.podcastURL == key.episodeID.feedURL, input.originalAudioURL == key.audioURL else { return false }
        return true
    }
}
#endif

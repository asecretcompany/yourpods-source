import Foundation
import Observation
import os

/// Projection of existing scene/source/selection owners, never a new authority.
struct TranscriptExportOwnership: Equatable, Sendable {
    let windowID: UUID
    var windowRevision: UInt64 = 0
    var gateRevision: UInt64 = 0
    var sourceRevision: UInt64 = 0
    var preferenceRevision: UInt64 = 0
    var selectionRevision: UInt64 = 0
}

struct TranscriptExportContext: Sendable {
    var ownership: TranscriptExportOwnership
    var isVisible: Bool
    var isUnlocked: Bool
    var record: TranscriptRecord?
    /// The reader has Ultra's transcript open. An Ultra transcript is never exported, locked or unlocked (parity doc C7).
    var isUltraSource: Bool = false
}

enum TranscriptExportAvailability: Equatable, Sendable {
    case available, locked, inactive, noSelection, invalidTiming, ultraSource
}

enum TranscriptExportOutcome: Equatable, Sendable {
    case exported, cancelled, formattingFailed, exportFailed
}

/// UI-local immutable document. Its ID owns one system exporter completion.
struct TranscriptExportPresentation: Identifiable {
    let id: UUID
    let document: TranscriptExportDocument
    let format: TranscriptExportFormat
}

/// Owns formatting and one system presentation; authorization is always read from existing live owners.
@Observable @MainActor
final class TranscriptExportController {
    private(set) var presentation: TranscriptExportPresentation?
    private(set) var isFormatting = false
    private(set) var outcome: TranscriptExportOutcome?
    @ObservationIgnored private let currentContext: @MainActor () -> TranscriptExportContext
    @ObservationIgnored private let format: @Sendable (TranscriptRecord, TranscriptExportFormat) async throws -> Data?
    @ObservationIgnored private var worker: Task<Data?, Error>?
    @ObservationIgnored private var request: (id: UUID, context: TranscriptExportContext)?
    @ObservationIgnored private let timedFormatCheck: ([TranscriptCue]) -> Bool
    /// The SRT/WebVTT verdict for the selection it was computed for. The export controls ask for
    /// availability about ten times per render and the reader renders twice a second while playing; the
    /// verdict reads every cue, and the cues only change with the selection, which the ownership tracks.
    @ObservationIgnored private var timedVerdict: (ownership: TranscriptExportOwnership, cueCount: Int, value: Bool)?
    private static let logger = Logger(subsystem: "com.yourpods", category: "transcript")

    init(currentContext: @escaping @MainActor () -> TranscriptExportContext,
         format: @escaping @Sendable (TranscriptRecord, TranscriptExportFormat) async throws -> Data?,
         timedFormatCheck: @escaping ([TranscriptCue]) -> Bool = TranscriptExportFormatter.canExportTimedFormats) {
        self.currentContext = currentContext
        self.format = format
        self.timedFormatCheck = timedFormatCheck
    }

    func availability(for format: TranscriptExportFormat) -> TranscriptExportAvailability {
        availability(for: format, context: currentContext())
    }

    func prepare(as format: TranscriptExportFormat) async {
        let context = currentContext()
        guard availability(for: format, context: context) == .available, let record = context.record else { return }
        invalidate()
        let id = UUID()
        request = (id, context)
        isFormatting = true
        let formatSnapshot = self.format
        let task = Task.detached(priority: .userInitiated) { try await formatSnapshot(record, format) }
        worker = task
        do {
            let data = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            guard request?.id == id else { return }
            guard ownsCurrentContext(context) else { invalidate(); return }
            worker = nil
            isFormatting = false
            if Task.isCancelled || task.isCancelled {
                request = nil
                outcome = .cancelled
            } else if let data {
                presentation = .init(id: id, document: .init(payload: data), format: format)
            } else {
                request = nil
                outcome = .formattingFailed
            }
        } catch {
            guard request?.id == id else { return }
            guard ownsCurrentContext(context) else { invalidate(); return }
            worker = nil
            request = nil
            isFormatting = false
            outcome = error is CancellationError || Task.isCancelled || task.isCancelled ? .cancelled : .formattingFailed
        }
    }
    /// Called promptly for scene/gate/source/preference/selection changes, even when an old worker ignores cancellation.
    func invalidate() {
        worker?.cancel()
        worker = nil
        request = nil
        presentation = nil
        isFormatting = false
        outcome = nil
    }
    func cancel() {
        let hadRequest = request != nil || isFormatting || presentation != nil
        invalidate()
        if hadRequest { outcome = .cancelled }
    }
    /// Multi-document FileExporter callback shape; a single-document success URL adapts to [URL].
    func complete(presentationID: UUID, result: Result<[URL], Error>) {
        guard let request, request.id == presentationID, presentation?.id == presentationID else { return }
        guard ownsCurrentContext(request.context) else { invalidate(); return }
        invalidate()
        switch result {
        case .success(let urls): outcome = urls.isEmpty ? .cancelled : .exported
        case .failure(let error):
            let cocoa = error as NSError
            outcome = error is CancellationError || (cocoa.domain == NSCocoaErrorDomain && cocoa.code == CocoaError.userCancelled.rawValue)
                ? .cancelled : .exportFailed
        }
    }

    /// Both exporting surfaces inject this same formatter and UTF-8 conversion into the owned worker.
    nonisolated static func formatSnapshot(_ record: TranscriptRecord, _ format: TranscriptExportFormat) async throws -> Data? {
        try Task.checkCancellation()
        let text = TranscriptExportFormatter.format(record.transcript, as: format,
            episodeTitle: record.episode.episodeTitle, podcastTitle: record.episode.podcastTitle)
        try Task.checkCancellation()
        guard let text else { return nil }
        let payload = Data(text.utf8)
        try Task.checkCancellation()
        return payload
    }

    private func availability(for format: TranscriptExportFormat, context: TranscriptExportContext) -> TranscriptExportAvailability {
        guard context.isVisible else { return .inactive }
        // Before `.locked`: an Ultra transcript is not "locked behind Mac Extras", it is never exported (parity doc C7).
        guard !context.isUltraSource else { return .ultraSource }
        guard context.isUnlocked else { return .locked }
        guard let record = context.record else { return .noSelection }
        if (format == .srt || format == .vtt) && !canExportTimedFormats(record, ownership: context.ownership) { return .invalidTiming }
        return .available
    }

    private func canExportTimedFormats(_ record: TranscriptRecord, ownership: TranscriptExportOwnership) -> Bool {
        if let verdict = timedVerdict, verdict.ownership == ownership, verdict.cueCount == record.cues.count {
            return verdict.value
        }
        let value = timedFormatCheck(record.cues)
        // The check stops early, and answers false, when the calling task is cancelled: not a verdict.
        if !Task.isCancelled { timedVerdict = (ownership, record.cues.count, value) }
        return value
    }

    private func ownsCurrentContext(_ captured: TranscriptExportContext) -> Bool {
        let live = currentContext()
        if live.isUltraSource {
            Self.logger.debug("Transcript export dropped: the reader has Ultra's transcript open, which is never exported")
            return false
        }
        return live.isVisible && live.isUnlocked && live.ownership == captured.ownership
            && Self.sameRecord(live.record, captured.record)
    }

    private static func sameRecord(_ lhs: TranscriptRecord?, _ rhs: TranscriptRecord?) -> Bool {
        guard let lhs, let rhs else { return false }
        guard lhs.schemaVersion == rhs.schemaVersion, lhs.source == rhs.source,
              lhs.createdAt == rhs.createdAt, lhs.languageIdentifier == rhs.languageIdentifier,
              lhs.inputSource == rhs.inputSource, sameDescriptor(lhs.episode, rhs.episode), lhs.cues.count == rhs.cues.count else { return false }
        return zip(lhs.cues, rhs.cues).allSatisfy { pair in
            let (left, right) = pair
            return left.text.utf8.elementsEqual(right.text.utf8) && left.start.bitPattern == right.start.bitPattern
                && left.duration.bitPattern == right.duration.bitPattern
        }
    }

    private static func sameDescriptor(_ lhs: TranscriptEpisodeDescriptor, _ rhs: TranscriptEpisodeDescriptor) -> Bool {
        lhs.id == rhs.id && lhs.audioURL == rhs.audioURL && lhs.transcriptURL == rhs.transcriptURL
            && lhs.transcriptType == rhs.transcriptType && lhs.episodeTitle == rhs.episodeTitle
            && lhs.podcastTitle == rhs.podcastTitle && lhs.feedLanguage == rhs.feedLanguage
            && lhs.durationSeconds == rhs.durationSeconds && lhs.publishedAt == rhs.publishedAt && lhs.artworkURL == rhs.artworkURL
    }
}

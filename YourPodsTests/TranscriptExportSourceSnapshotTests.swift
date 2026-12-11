import Foundation
import XCTest
@testable import YourPods

@MainActor
final class TranscriptExportSourceSnapshotTests: XCTestCase {
    func test_successfulPublisherLoadCapturesExactImmutableExportSnapshot() async throws {
        let episode = Self.episode()
        let text = Self.transcript("publisher free text", start: .nan, duration: 0)
        var publisherCalls = 0
        var savedReads = 0
        var recordedCues: [TranscriptCue] = []
        let access = TranscriptSourceAccess(generator: nil, publisherLoader: { _, _ in
            publisherCalls += 1
            return text
        }, savedRecordLoader: { _, _ in savedReads += 1; return nil })
        access.setPublisherRecorder { _, cues in recordedCues = cues }
        let loaded = await access.load(episode, preferGenerated: false, preferenceRevision: 0, transcriptRevision: 0)
        XCTAssertEqual(loaded?.items.map(\.text), ["publisher free text"])
        XCTAssertNil(access.loadedRecord, "export wrapper must not change the trusted saved-record contract")
        let captured = try XCTUnwrap(access.exportRecord)
        Self.assertSnapshot(captured, episode: episode, source: .publisher, text: "publisher free text")
        XCTAssertTrue(captured.cues[0].start.isNaN)
        XCTAssertEqual(captured.cues[0].duration, 0)
        XCTAssertNil(captured.inputSource)
        XCTAssertEqual(publisherCalls, 1)
        XCTAssertEqual(savedReads, 0, "publisher export must not add a permanent-record read")
        XCTAssertEqual(recordedCues.map(\.text), ["publisher free text"])
        XCTAssertGreaterThan(access.exportSourceRevision, 0)
        let controller = Self.controller(access)
        await controller.prepare(as: .plainText)
        XCTAssertEqual(controller.presentation?.document.payload, Data("publisher free text".utf8))
        controller.cancel()
        XCTAssertEqual(access.transcript?.items.map(\.text), ["publisher free text"])
        XCTAssertEqual(access.exportRecord?.cues.map(\.text), ["publisher free text"])
        XCTAssertNil(access.loadedRecord)
    }

    func test_legacyGeneratedFallbackCapturesTextWithoutTrustedTiming() async throws {
        let episode = Self.episode(publisher: false)
        let generator = ExportLegacyGenerator(text: Self.transcript("legacy readable text"))
        var savedReads = 0
        let access = TranscriptSourceAccess(generator: generator, publisherLoader: { _, _ in nil },
            savedRecordLoader: { _, _ in savedReads += 1; return nil })
        let loaded = await access.load(episode, preferGenerated: true, preferenceRevision: 0, transcriptRevision: 0)
        XCTAssertEqual(loaded?.items.map(\.text), ["legacy readable text"])
        let captured = try XCTUnwrap(access.exportRecord)
        Self.assertSnapshot(captured, episode: episode, source: .generatedOnThisMac, text: "legacy readable text")
        XCTAssertNil(captured.inputSource)
        XCTAssertNil(access.loadedRecord)
        XCTAssertFalse(access.canSeek(cue: captured.cues[0], playback: .init(episode), currentInput: nil))
        XCTAssertFalse(generator.speechIsAvailable)
        XCTAssertEqual(savedReads, 1, "reuse the actual free load's existing generated-record attempt")
        XCTAssertEqual(generator.readinessCalls, 0)
        let controller = Self.controller(access)
        await controller.prepare(as: .plainText)
        XCTAssertEqual(controller.presentation?.document.payload, Data("legacy readable text".utf8))
        controller.cancel()
        XCTAssertEqual(access.transcript?.items.map(\.text), ["legacy readable text"])
        XCTAssertNil(access.loadedRecord)
    }

    func test_sourceSupersessionAndSameIDReplacementFenceReaderExport() async throws {
        let episode = Self.episode()
        let input = DownloadSourceIdentity(podcastURL: episode.id.feedURL, originalAudioURL: episode.audioURL,
            fileSizeBytes: 11, fileModificationTimeMilliseconds: 4)
        let generated = TranscriptRecord(source: .generatedOnThisMac, episode: episode,
            createdAt: Date(timeIntervalSince1970: 1), languageIdentifier: "en",
            cues: [.init(text: "trusted generated text", start: 1, duration: 2)], inputSource: input)
        let sourceEntered = expectation(description: "obsolete source load entered")
        let sourcePause = ExportSourcePause { sourceEntered.fulfill() }
        var publisherCalls = 0
        let access = TranscriptSourceAccess(generator: ExportLegacyGenerator(text: generated.transcript), publisherLoader: { _, _ in
            publisherCalls += 1
            if publisherCalls == 2 { await sourcePause.wait(); return Self.transcript("obsolete publisher") }
            return Self.transcript(publisherCalls == 1 ? "original publisher" : "replacement publisher")
        }, savedRecordLoader: { _, source in source == .generatedOnThisMac ? generated : nil })
        _ = await access.load(episode, preferGenerated: false, preferenceRevision: 0, transcriptRevision: 0)
        let originalRevision = access.exportSourceRevision
        XCTAssertGreaterThan(originalRevision, 0)
        let exportEntered = expectation(description: "obsolete export entered")
        let exportPause = ExportSourcePause { exportEntered.fulfill() }
        let controller = Self.controller(access, format: { _, _ in
            await exportPause.wait()
            return Data("obsolete export".utf8)
        })
        let heldExport = Task { await controller.prepare(as: .plainText) }
        await fulfillment(of: [exportEntered], timeout: 2)
        access.invalidate()
        XCTAssertEqual(access.transcript?.items.map(\.text), ["original publisher"], "source invalidation keeps free reading")
        let heldSource = Task { await access.load(episode, preferGenerated: false,
            preferenceRevision: 0, transcriptRevision: 1, selectedSource: .publisher) }
        await fulfillment(of: [sourceEntered], timeout: 2)
        XCTAssertNil(access.transcript, "replacement source clears obsolete readable content before awaiting")
        XCTAssertNil(access.exportRecord, "replacement source cannot export the previous readable snapshot")
        _ = await access.load(episode, preferGenerated: true, preferenceRevision: 0,
            transcriptRevision: 1, selectedSource: .generatedOnThisMac)
        XCTAssertGreaterThan(access.exportSourceRevision, originalRevision)
        XCTAssertEqual(access.exportRecord?.inputSource, input)
        XCTAssertEqual(access.loadedRecord?.inputSource, input)
        await sourcePause.release()
        await exportPause.release()
        _ = await heldSource.value
        await heldExport.value
        XCTAssertNil(controller.presentation)
        XCTAssertNil(controller.outcome)
        XCTAssertEqual(access.transcript?.items.map(\.text), ["trusted generated text"])
        let current = Self.controller(access)
        await current.prepare(as: .plainText)
        let shown = try XCTUnwrap(current.presentation)
        let beforeReplacement = access.exportSourceRevision
        _ = await access.load(episode, preferGenerated: false, preferenceRevision: 0,
            transcriptRevision: 2, selectedSource: .publisher)
        XCTAssertGreaterThan(access.exportSourceRevision, beforeReplacement)
        XCTAssertEqual(access.exportRecord?.cues.map(\.text), ["replacement publisher"])
        XCTAssertNil(access.exportRecord?.inputSource)
        current.complete(presentationID: shown.id, result: .success([Self.destination]))
        XCTAssertNil(current.presentation)
        XCTAssertNil(current.outcome)
        XCTAssertEqual(access.transcript?.items.map(\.text), ["replacement publisher"])
        let fresh = Self.controller(access)
        await fresh.prepare(as: .plainText)
        XCTAssertEqual(fresh.presentation?.document.payload, Data("replacement publisher".utf8))
    }

    private static let destination = URL(fileURLWithPath: "/fixture-only/export.txt")
    private static func controller(_ access: TranscriptSourceAccess,
        format: @escaping @Sendable (TranscriptRecord, TranscriptExportFormat) async throws -> Data? = {
            record, _ in Data(record.cues.map(\.text).joined(separator: "\n").utf8)
        }
    ) -> TranscriptExportController {
        let windowID = UUID()
        return TranscriptExportController(currentContext: { [weak access] in
            var ownership = TranscriptExportOwnership(windowID: windowID)
            ownership.sourceRevision = access?.exportSourceRevision ?? 0
            ownership.selectionRevision = access?.contentRevision ?? 0
            return .init(ownership: ownership, isVisible: true, isUnlocked: true, record: access?.exportRecord)
        }, format: format)
    }
    private static func episode(publisher: Bool = true) -> TranscriptEpisodeDescriptor {
        .init(id: .init(feedURL: "https://fixture.example/feed", guid: "one"), episodeTitle: "Captured Episode",
            podcastTitle: "Captured Show", feedLanguage: "en", audioURL: "https://fixture.example/audio.mp3",
            transcriptURL: publisher ? "https://fixture.example/transcript.vtt" : nil,
            transcriptType: publisher ? "text/vtt" : nil, durationSeconds: 60, publishedAt: nil, artworkURL: nil)
    }
    private static func transcript(_ text: String, start: Double = 1, duration: Double = 2) -> Transcript {
        .init(items: [.init(text: text, start: start, duration: duration)], type: "text/plain")
    }
    private static func assertSnapshot(_ record: TranscriptRecord, episode: TranscriptEpisodeDescriptor,
                                       source: TranscriptRecordSource, text: String) {
        XCTAssertEqual(record.source, source)
        XCTAssertEqual(record.episode.id, episode.id)
        XCTAssertEqual(record.episode.audioURL, episode.audioURL)
        XCTAssertEqual(record.episode.transcriptURL, episode.transcriptURL)
        XCTAssertEqual(record.episode.episodeTitle, episode.episodeTitle)
        XCTAssertEqual(record.episode.podcastTitle, episode.podcastTitle)
        XCTAssertEqual(record.cues.map(\.text), [text])
    }
}

@MainActor private final class ExportLegacyGenerator: TranscriptGenerating {
    let speechIsAvailable = false
    let text: Transcript
    private(set) var readinessCalls = 0
    init(text: Transcript) { self.text = text }
    func readiness(for episode: TranscriptEpisodeDescriptor) async -> TranscriptGenerationReadiness {
        readinessCalls += 1
        return .speechUnavailable
    }
    func transcript(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> Transcript? { text }
    func generate(_ episode: TranscriptEpisodeDescriptor,
                  progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void) async throws -> Transcript {
        throw CancellationError()
    }
    func cancel(episodeID: TranscriptEpisodeID) {}
}
private actor ExportSourcePause {
    private let onEnter: @Sendable () -> Void
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    init(_ onEnter: @escaping @Sendable () -> Void) { self.onEnter = onEnter }
    func wait() async {
        onEnter()
        if !released { await withCheckedContinuation { continuation = $0 } }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

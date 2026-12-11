import Foundation
import XCTest
@testable import YourPods

@MainActor
final class TranscriptExportAccessMacTests: XCTestCase {
    func test_currentAcceptedExportCapturesRecordTitlesFormatAndRunsWorkerOffMain() async throws {
        let box = ExportContextBox()
        let original = try fingerprint(box.value.record)
        let probe = ExportWorkProbe()
        let controller = makeController(box, format: { record, format in
            await probe.note(record: record, format: format, onMain: snapshotExportWorkerMainThread())
            return Data("immutable bytes".utf8)
        })
        XCTAssertEqual(controller.availability(for: .markdown), .available)
        await controller.prepare(as: .markdown)
        let shown = try XCTUnwrap(controller.presentation)
        XCTAssertEqual(shown.document.payload, Data("immutable bytes".utf8))
        XCTAssertEqual(shown.format, .markdown)
        XCTAssertFalse(controller.isFormatting)
        XCTAssertNil(controller.outcome)
        let captured = await probe.records
        let formats = await probe.formats
        let main = await probe.mainThreadWork
        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(try fingerprint(captured.first), original)
        XCTAssertEqual(captured.first?.episode.episodeTitle, "Captured Episode")
        XCTAssertEqual(captured.first?.episode.podcastTitle, "Captured Show")
        XCTAssertEqual(formats, [.markdown])
        XCTAssertEqual(main, [false])
        controller.complete(presentationID: shown.id, result: .success([Self.destination]))
        XCTAssertEqual(controller.outcome, .exported)
        XCTAssertNil(controller.presentation)
        XCTAssertEqual(try fingerprint(box.value.record), original)
    }

    func test_suspendedCurrentRequestPublishesAndFormatterCancellationIsQuiet() async throws {
        for cancels in [false, true] {
            let box = ExportContextBox()
            let original = try fingerprint(box.value.record)
            let entered = expectation(description: "current format entered \(cancels)")
            let pause = ExportWorkPause(onEnter: { entered.fulfill() })
            let controller = makeController(box, format: { record, _ in
                await pause.wait()
                if cancels { throw CancellationError() }
                return Data(record.cues.map(\.text).joined(separator: "\n").utf8)
            })
            let job = Task { await controller.prepare(as: .plainText) }
            await fulfillment(of: [entered], timeout: 2)
            XCTAssertTrue(controller.isFormatting)
            await pause.release()
            await job.value
            if cancels {
                XCTAssertNil(controller.presentation)
                XCTAssertEqual(controller.outcome, .cancelled)
            } else {
                XCTAssertEqual(controller.presentation?.document.payload, Data("saved text".utf8))
                XCTAssertNil(controller.outcome)
            }
            XCTAssertFalse(controller.isFormatting)
            XCTAssertEqual(try fingerprint(box.value.record), original)
        }
    }

    func test_lockedClosedAndMissingSelectionNeverFormatAndRetainFreeSavedText() async throws {
        for axis in ["locked", "closed", "missing"] {
            let box = ExportContextBox()
            let original = try fingerprint(box.value.record)
            let probe = ExportWorkProbe()
            let controller = makeController(box, format: { record, format in
                await probe.note(record: record, format: format)
                return Data()
            })
            let expected: TranscriptExportAvailability
            switch axis {
            case "locked": box.value.isUnlocked = false; expected = .locked
            case "closed": box.value.isVisible = false; expected = .inactive
            default: box.value.record = nil; expected = .noSelection
            }
            XCTAssertEqual(controller.availability(for: .plainText), expected, axis)
            await controller.prepare(as: .plainText)
            let count = await probe.records.count
            XCTAssertEqual(count, 0, axis)
            XCTAssertNil(controller.presentation, axis)
            XCTAssertFalse(controller.isFormatting, axis)
            XCTAssertNil(controller.outcome, axis)
            if axis != "missing" { XCTAssertEqual(try fingerprint(box.value.record), original, axis) }
        }
    }

    func test_invalidTimingDisablesOnlyTimedFormatsAndKeepsTextExportAvailable() async throws {
        let box = ExportContextBox()
        box.value.record = Self.record(cues: [.init(text: "saved free text", start: .nan, duration: 0)])
        let probe = ExportWorkProbe()
        let controller = makeController(box, format: { record, format in
            await probe.note(record: record, format: format)
            return Data("saved free text".utf8)
        })
        for format in [TranscriptExportFormat.srt, .vtt] {
            XCTAssertEqual(controller.availability(for: format), .invalidTiming)
            await controller.prepare(as: format)
        }
        let count = await probe.records.count
        XCTAssertEqual(count, 0)
        XCTAssertEqual(controller.availability(for: .markdown), .available)
        XCTAssertEqual(controller.availability(for: .plainText), .available)
        await controller.prepare(as: .plainText)
        XCTAssertEqual(controller.presentation?.document.payload, Data("saved free text".utf8))
        XCTAssertTrue(try XCTUnwrap(box.value.record?.cues.first?.start).isNaN)
        XCTAssertEqual(box.value.record?.cues.first?.text, "saved free text")
    }

    func test_validTimingEnablesBothTimedFormats() {
        let controller = makeController(ExportContextBox())
        XCTAssertEqual(controller.availability(for: .srt), .available)
        XCTAssertEqual(controller.availability(for: .vtt), .available)
    }

    // Deliberately omit invalidate(): publication must re-read the getter after await.
    func test_suspendedFormattingRechecksEveryCurrentOwnershipAxisWithoutNotification() async throws {
        for axis in Self.axes {
            let box = ExportContextBox()
            let original = try fingerprint(box.value.record)
            let entered = expectation(description: "format entered \(axis)")
            let pause = ExportWorkPause(onEnter: { entered.fulfill() })
            let controller = makeController(box, format: { _, _ in
                await pause.wait()
                return Data("obsolete".utf8)
            })
            let old = Task { await controller.prepare(as: .plainText) }
            await fulfillment(of: [entered], timeout: 2)
            XCTAssertTrue(controller.isFormatting, axis)
            Self.change(axis, box: box)
            await pause.release()
            await old.value
            XCTAssertNil(controller.presentation, axis)
            XCTAssertNil(controller.outcome, axis)
            XCTAssertFalse(controller.isFormatting, axis)
            XCTAssertEqual(try fingerprint(box.value.record), original, axis)
        }
    }

    func test_contextInvalidationCancelsWorkerAndFreshSelectionCanExport() async throws {
        for axis in Self.axes {
            let box = ExportContextBox()
            let entered = expectation(description: "invalidate \(axis)")
            let pause = ExportWorkPause(onEnter: { entered.fulfill() })
            let probe = ExportWorkProbe()
            let controller = makeController(box, format: { record, format in
                let ordinal = await probe.note(record: record, format: format)
                if ordinal == 1 { await pause.wait() }
                return Data(record.episode.episodeTitle.utf8)
            })
            let old = Task { await controller.prepare(as: .plainText) }
            await fulfillment(of: [entered], timeout: 2)
            Self.change(axis, box: box)
            controller.invalidate()
            XCTAssertNil(controller.presentation)
            XCTAssertFalse(controller.isFormatting)
            box.value.isVisible = true
            box.value.isUnlocked = true
            box.value.ownership.selectionRevision += 1
            box.value.record = Self.record(title: "Replacement Episode")
            await controller.prepare(as: .markdown)
            let fresh = try XCTUnwrap(controller.presentation)
            await pause.release()
            await old.value
            XCTAssertEqual(controller.presentation?.id, fresh.id)
            XCTAssertEqual(controller.presentation?.document.payload, Data("Replacement Episode".utf8))
            let cancelled = await pause.resumedCancelled
            XCTAssertTrue(cancelled, axis)
        }
    }

    func test_newerFormatRequestWinsAndCancelsOldWorker() async throws {
        let box = ExportContextBox()
        let original = try fingerprint(box.value.record)
        let entered = expectation(description: "old format entered")
        let pause = ExportWorkPause(onEnter: { entered.fulfill() })
        let controller = makeController(box, format: { _, format in
            if format == .plainText { await pause.wait() }
            return Data(format.rawValue.utf8)
        })
        let old = Task { await controller.prepare(as: .plainText) }
        await fulfillment(of: [entered], timeout: 2)
        await controller.prepare(as: .markdown)
        let fresh = try XCTUnwrap(controller.presentation)
        await pause.release()
        await old.value
        XCTAssertEqual(controller.presentation?.id, fresh.id)
        XCTAssertEqual(controller.presentation?.format, .markdown)
        XCTAssertEqual(controller.presentation?.document.payload, Data("markdown".utf8))
        let cancelled = await pause.resumedCancelled
        XCTAssertTrue(cancelled)
        XCTAssertEqual(try fingerprint(box.value.record), original)
    }

    func test_parentAndExplicitCancellationReachWorkerWithoutSourceMutationAndPermitRetry() async throws {
        for explicit in [false, true] {
            let box = ExportContextBox()
            let original = try fingerprint(box.value.record)
            let entered = expectation(description: "cancel format \(explicit)")
            let pause = ExportWorkPause(onEnter: { entered.fulfill() })
            let probe = ExportWorkProbe()
            let controller = makeController(box, format: { record, format in
                if await probe.note(record: record, format: format) == 1 { await pause.wait() }
                return Data("retry".utf8)
            })
            let job = Task { await controller.prepare(as: .plainText) }
            await fulfillment(of: [entered], timeout: 2)
            if explicit { controller.cancel() } else { job.cancel() }
            await pause.release()
            await job.value
            XCTAssertNil(controller.presentation)
            XCTAssertEqual(controller.outcome, .cancelled)
            XCTAssertFalse(controller.isFormatting)
            let cancelled = await pause.resumedCancelled
            XCTAssertTrue(cancelled)
            await controller.prepare(as: .plainText)
            XCTAssertEqual(controller.presentation?.document.payload, Data("retry".utf8))
            XCTAssertNil(controller.outcome)
            XCTAssertEqual(try fingerprint(box.value.record), original)
        }
    }

    func test_formatterFailureAndNilCanRetryButEmptyPayloadIsValid() async throws {
        for returnsNil in [false, true] {
            let box = ExportContextBox()
            let original = try fingerprint(box.value.record)
            let probe = ExportWorkProbe()
            let controller = makeController(box, format: { record, format in
                if await probe.note(record: record, format: format) == 1 {
                    if returnsNil { return nil }
                    throw ExportFixtureFailure.temporary
                }
                return Data()
            })
            await controller.prepare(as: .plainText)
            XCTAssertEqual(controller.outcome, .formattingFailed)
            XCTAssertNil(controller.presentation)
            XCTAssertFalse(controller.isFormatting)
            await controller.prepare(as: .plainText)
            XCTAssertEqual(try XCTUnwrap(controller.presentation).document.payload, Data())
            XCTAssertNil(controller.outcome)
            XCTAssertEqual(try fingerprint(box.value.record), original)
        }
    }

    func test_staleFormatterFailureCannotPublishErrorIntoNewContext() async {
        let box = ExportContextBox()
        let entered = expectation(description: "failing formatter entered")
        let pause = ExportWorkPause(onEnter: { entered.fulfill() })
        let controller = makeController(box, format: { _, _ in
            await pause.wait()
            throw ExportFixtureFailure.temporary
        })
        let old = Task { await controller.prepare(as: .plainText) }
        await fulfillment(of: [entered], timeout: 2)
        box.value.ownership.selectionRevision += 1
        await pause.release()
        await old.value
        XCTAssertNil(controller.outcome)
        XCTAssertNil(controller.presentation)
        XCTAssertFalse(controller.isFormatting)
    }

    func test_systemExporterSuccessEmptySuccessCancellationAndFailureLeaveRecordUnchanged() async throws {
        let results: [(Result<[URL], Error>, TranscriptExportOutcome)] = [
            (.success([Self.destination]), .exported),
            (.success([]), .cancelled),
            (.failure(CocoaError(.userCancelled)), .cancelled),
            (.failure(CancellationError()), .cancelled),
            (.failure(ExportFixtureFailure.temporary), .exportFailed)
        ]
        for (result, expected) in results {
            let box = ExportContextBox()
            let original = try fingerprint(box.value.record)
            let controller = makeController(box)
            await controller.prepare(as: .plainText)
            let shown = try XCTUnwrap(controller.presentation)
            controller.complete(presentationID: shown.id, result: result)
            XCTAssertEqual(controller.outcome, expected)
            XCTAssertNil(controller.presentation)
            XCTAssertFalse(controller.isFormatting)
            XCTAssertEqual(try fingerprint(box.value.record), original)
            await controller.prepare(as: .plainText)
            XCTAssertNotNil(controller.presentation)
            XCTAssertNil(controller.outcome)
        }
    }

    func test_oldOrRepeatedSystemCompletionCannotClearCurrentPresentation() async throws {
        let box = ExportContextBox()
        let controller = makeController(box)
        await controller.prepare(as: .plainText)
        let old = try XCTUnwrap(controller.presentation)
        await controller.prepare(as: .markdown)
        let current = try XCTUnwrap(controller.presentation)
        XCTAssertNotEqual(old.id, current.id)
        controller.complete(presentationID: old.id, result: .failure(CocoaError(.userCancelled)))
        XCTAssertEqual(controller.presentation?.id, current.id)
        XCTAssertNil(controller.outcome)
        controller.complete(presentationID: current.id, result: .success([Self.destination]))
        XCTAssertEqual(controller.outcome, .exported)
        controller.complete(presentationID: current.id, result: .failure(ExportFixtureFailure.temporary))
        XCTAssertEqual(controller.outcome, .exported)
    }

    func test_systemCompletionAlsoRechecksLiveOwnershipAndInvalidationDismissesDocument() async throws {
        for axis in Self.axes {
            let box = ExportContextBox()
            let original = try fingerprint(box.value.record)
            let controller = makeController(box)
            await controller.prepare(as: .plainText)
            let shown = try XCTUnwrap(controller.presentation)
            Self.change(axis, box: box)
            controller.complete(presentationID: shown.id, result: .success([Self.destination]))
            XCTAssertNil(controller.outcome, axis)
            XCTAssertNil(controller.presentation, axis)
            XCTAssertEqual(try fingerprint(box.value.record), original, axis)
        }
        let controller = makeController(ExportContextBox())
        await controller.prepare(as: .plainText)
        XCTAssertNotNil(controller.presentation)
        controller.invalidate()
        XCTAssertNil(controller.presentation)
        XCTAssertNil(controller.outcome)
    }

    private static let axes = ["gate", "gateEpoch", "window", "windowEpoch", "otherWindow", "source", "preference", "selection"]
    private static let destination = URL(fileURLWithPath: "/fixture-only/transcript.txt")

    private static func change(_ axis: String, box: ExportContextBox) {
        switch axis {
        case "gate": box.value.isUnlocked = false
        case "gateEpoch": box.value.ownership.gateRevision += 1
        case "window": box.value.isVisible = false
        case "windowEpoch": box.value.ownership.windowRevision += 1
        case "otherWindow": box.value.ownership = TranscriptExportOwnership(windowID: UUID())
        case "source": box.value.ownership.sourceRevision += 1
        case "preference": box.value.ownership.preferenceRevision += 1
        default: box.value.ownership.selectionRevision += 1
        }
    }

    fileprivate static func record(title: String = "Captured Episode", cues: [TranscriptCue]? = nil) -> TranscriptRecord {
        TranscriptRecord(source: .generatedOnThisMac,
            episode: TranscriptEpisodeDescriptor(
                id: .init(feedURL: "https://fixture.example/feed", guid: "fixture"),
                episodeTitle: title, podcastTitle: "Captured Show", feedLanguage: "en",
                audioURL: "https://fixture.example/audio", transcriptURL: nil, transcriptType: nil,
                durationSeconds: 60, publishedAt: nil, artworkURL: nil),
            createdAt: Date(timeIntervalSince1970: 1), languageIdentifier: "en",
            cues: cues ?? [.init(text: "saved text", start: 1, duration: 2)],
            inputSource: .init(podcastURL: "https://fixture.example/feed",
                originalAudioURL: "https://fixture.example/audio", fileSizeBytes: 9,
                fileModificationTimeMilliseconds: 1))
    }

    private func fingerprint(_ record: TranscriptRecord?) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(record)
    }

    private func makeController(_ box: ExportContextBox,
        format: @escaping @Sendable (TranscriptRecord, TranscriptExportFormat) async throws -> Data? = { _, _ in Data("ready".utf8) }
    ) -> TranscriptExportController {
        TranscriptExportController(currentContext: { box.value }, format: format)
    }
}

@MainActor
private final class ExportContextBox {
    var value = TranscriptExportContext(ownership: .init(windowID: UUID()), isVisible: true,
        isUnlocked: true, record: TranscriptExportAccessMacTests.record())
}

private enum ExportFixtureFailure: Error { case temporary }

private actor ExportWorkProbe {
    private(set) var records: [TranscriptRecord] = []
    private(set) var formats: [TranscriptExportFormat] = []
    private(set) var mainThreadWork: [Bool] = []
    @discardableResult func note(record: TranscriptRecord, format: TranscriptExportFormat, onMain: Bool? = nil) -> Int {
        records.append(record)
        formats.append(format)
        if let onMain { mainThreadWork.append(onMain) }
        return records.count
    }
}

private actor ExportWorkPause {
    private let onEnter: @Sendable () -> Void
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var resumedCancelled = false
    init(onEnter: @escaping @Sendable () -> Void) { self.onEnter = onEnter }
    func wait() async {
        onEnter()
        if !released { await withCheckedContinuation { continuation = $0 } }
        resumedCancelled = Task.isCancelled
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

/// Synchronous capture on the executing worker; no actor hop is introduced.
private nonisolated func snapshotExportWorkerMainThread() -> Bool {
    Thread.isMainThread
}

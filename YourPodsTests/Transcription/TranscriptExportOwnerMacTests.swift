import Foundation
import XCTest
@testable import YourPods

@MainActor
final class TranscriptExportOwnerMacTests: XCTestCase {
    func test_actualSearchSelectionAwayAndBackRejectsHeldExport() async throws {
        let model = Self.model()
        await model.updateContext(Self.open)
        await model.updateQuery("passage")
        let first = try XCTUnwrap(model.results.first)
        let second = try XCTUnwrap(model.results.last)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertTrue(model.select(first))
        let revision = model.selectionRevision
        let entered = expectation(description: "selected snapshot formatting entered")
        let pause = ExportOwnerPause { entered.fulfill() }
        let controller = Self.controller(model, format: { _, _ in
            await pause.wait()
            return Data("old selection".utf8)
        })
        let job = Task { await controller.prepare(as: .plainText) }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertTrue(model.select(second))
        XCTAssertTrue(model.select(first))
        XCTAssertGreaterThan(model.selectionRevision, revision)
        XCTAssertEqual(model.selectedPassage?.record.cues.first?.text, "first passage")
        await pause.release()
        await job.value
        XCTAssertNil(controller.presentation)
        XCTAssertNil(controller.outcome)
        XCTAssertFalse(controller.isFormatting)

        let current = Self.controller(model)
        await current.prepare(as: .plainText)
        let shown = try XCTUnwrap(current.presentation)
        XCTAssertEqual(shown.document.payload, Data("current snapshot".utf8))
        XCTAssertTrue(model.select(second))
        XCTAssertTrue(model.select(first))
        current.complete(presentationID: shown.id, result: .success([Self.destination]))
        XCTAssertNil(current.presentation)
        XCTAssertNil(current.outcome)
    }

    func test_actualSearchRepublishedSnapshotAndClearedSelectionRejectHeldExport() async throws {
        for axis in ["republish", "query", "failed selection", "close/reopen"] {
            let model = Self.model()
            await model.updateContext(Self.open)
            await model.updateQuery("passage")
            let hit = try XCTUnwrap(model.results.first)
            XCTAssertTrue(model.select(hit))
            let before = model.selectionRevision
            let entered = expectation(description: "producer format entered \(axis)")
            let pause = ExportOwnerPause { entered.fulfill() }
            let controller = Self.controller(model, format: { _, _ in
                await pause.wait()
                return Data("obsolete".utf8)
            })
            let job = Task { await controller.prepare(as: .plainText) }
            await fulfillment(of: [entered], timeout: 2)
            switch axis {
            case "republish":
                await model.retry()
                XCTAssertEqual(model.corpusRevision, 7, "fixture deliberately republishes the same revision")
            case "query": await model.updateQuery("first")
            case "failed selection":
                let unrelated = TranscriptSearchResult(episode: Self.record("unowned", "outsider passage").episode,
                    cue: .init(text: "outsider passage", start: 1, duration: 2), cueIndex: 0, source: .publisher, inputSource: nil)
                XCTAssertFalse(model.select(unrelated))
            default:
                model.close()
                await model.updateContext(Self.open)
            }
            XCTAssertGreaterThan(model.selectionRevision, before, axis)
            await model.updateQuery("passage")
            if let freshHit = model.results.first { XCTAssertTrue(model.select(freshHit), axis) }
            await pause.release()
            await job.value
            XCTAssertNil(controller.presentation, axis)
            XCTAssertNil(controller.outcome, axis)
            XCTAssertFalse(controller.isFormatting, axis)
            XCTAssertEqual(model.selectedPassage?.record.cues.first?.text, "first passage", axis)
            let current = Self.controller(model)
            await current.prepare(as: .plainText)
            XCTAssertNotNil(current.presentation, axis)
            XCTAssertNil(current.outcome, axis)
        }
    }

    private static let destination = URL(fileURLWithPath: "/fixture-only/export.txt")
    private static var open: TranscriptSearchWindowContext { .init(isUnlocked: true, isVisible: true) }
    private static func model() -> TranscriptSearchWindowModel {
        TranscriptSearchWindowModel(loadSnapshot: {
            TranscriptLibrarySnapshot(records: [record("one", "first passage"), record("two", "second passage")], revision: 7)
        }, prepareCorpus: { try TranscriptLibrarySearch.prepare(records: $0.records) },
            match: { TranscriptLibrarySearch.findMatches(query: $0, in: $1) }, activate: { _, _ in .accepted })
    }
    private static func controller(_ model: TranscriptSearchWindowModel,
        format: @escaping @Sendable (TranscriptRecord, TranscriptExportFormat) async throws -> Data? = { _, _ in Data("current snapshot".utf8) }
    ) -> TranscriptExportController {
        let windowID = UUID()
        return TranscriptExportController(currentContext: { [weak model] in
            var ownership = TranscriptExportOwnership(windowID: windowID)
            ownership.selectionRevision = model?.selectionRevision ?? 0
            ownership.sourceRevision = model?.context.sourceRevision ?? 0
            ownership.preferenceRevision = model?.context.preferenceRevision ?? 0
            ownership.gateRevision = model?.gateRevision ?? 0
            return TranscriptExportContext(ownership: ownership, isVisible: model?.context.isVisible ?? false,
                isUnlocked: model?.context.isUnlocked ?? false, record: model?.selectedPassage?.record)
        }, format: format)
    }
    private static func record(_ guid: String, _ text: String) -> TranscriptRecord {
        TranscriptRecord(source: .publisher, episode: .init(id: .init(feedURL: "https://fixture.example/feed", guid: guid),
            episodeTitle: guid, podcastTitle: "Fixture Show", feedLanguage: "en", audioURL: "https://fixture.example/\(guid).mp3",
            transcriptURL: nil, transcriptType: nil, durationSeconds: 60, publishedAt: nil, artworkURL: nil),
            createdAt: Date(timeIntervalSince1970: 1), languageIdentifier: "en", cues: [.init(text: text, start: 1, duration: 2)])
    }
}

private actor ExportOwnerPause {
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

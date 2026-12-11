import Foundation
import XCTest
@testable import YourPods

@MainActor
final class TranscriptExportGateProjectionMacTests: XCTestCase {
    func test_existingGateAndToolsAdapterForwardCanonicalProducerRevision() async throws {
        let provider = ExportCanonicalGateValue()
        let gate = MacFeatureGate(provider: provider, debugOverride: false, isRunningTests: false)
        var unlockRequests = 0
        let tools = MacTranscriptToolsAdapter(isMacUnlocked: { gate.isMacUnlocked },
            requestMacUnlock: { unlockRequests += 1 }, openTranscriptSearch: {}, openLiveCaptions: {},
            macUnlockRevision: { gate.macUnlockRevision })
        let windowID = UUID()
        let record = Self.record()
        let controller = TranscriptExportController(currentContext: {
            var ownership = TranscriptExportOwnership(windowID: windowID)
            ownership.gateRevision = tools.macUnlockRevision
            return .init(ownership: ownership, isVisible: true, isUnlocked: tools.isMacUnlocked, record: record)
        }, format: { _, _ in Data("accepted".utf8) })
        for (unlocked, revision) in [(true, UInt64(11)), (false, 12), (true, 13)] {
            provider.macUnlocked = unlocked
            provider.macUnlockRevision = revision
            XCTAssertEqual(gate.isMacUnlocked, unlocked)
            XCTAssertEqual(gate.macUnlockRevision, revision)
            XCTAssertEqual(tools.macUnlockRevision, revision)
            XCTAssertEqual(tools.isMacUnlocked, unlocked)
        }
        await controller.prepare(as: .plainText)
        let old = try XCTUnwrap(controller.presentation)
        provider.macUnlocked = false
        provider.macUnlockRevision = 14
        provider.macUnlocked = true
        provider.macUnlockRevision = 15
        controller.complete(presentationID: old.id, result: .success([Self.destination]))
        XCTAssertNil(controller.outcome)
        XCTAssertNil(controller.presentation)
        await controller.prepare(as: .plainText)
        let current = try XCTUnwrap(controller.presentation)
        controller.complete(presentationID: current.id, result: .success([Self.destination]))
        XCTAssertEqual(controller.outcome, .exported)
        tools.requestMacUnlock()
        XCTAssertEqual(unlockRequests, 1)
    }

    func test_oldProviderAndToolsConformersRetainDefaultCompatibility() {
        let provider = ExportOldGateValue()
        let gate = MacFeatureGate(provider: provider, debugOverride: false, isRunningTests: false)
        let oldTools: any TranscriptToolsProviding = ExportOldToolsValue()
        XCTAssertTrue(gate.isMacUnlocked)
        XCTAssertEqual(provider.macUnlockRevision, 0)
        XCTAssertEqual(gate.macUnlockRevision, 0)
        XCTAssertEqual(oldTools.macUnlockRevision, 0)
        let legacyAdapter = MacTranscriptToolsAdapter(isMacUnlocked: { gate.isMacUnlocked },
            requestMacUnlock: {}, openTranscriptSearch: {}, openLiveCaptions: {})
        XCTAssertTrue(legacyAdapter.isMacUnlocked)
        XCTAssertEqual(legacyAdapter.macUnlockRevision, 0)
        // Positive forwarding assertion ensures this is not solely a passing default0 control.
        let revisioned = ExportCanonicalGateValue()
        revisioned.macUnlockRevision = 31
        let currentGate = MacFeatureGate(provider: revisioned, debugOverride: false, isRunningTests: false)
        let currentAdapter = MacTranscriptToolsAdapter(isMacUnlocked: { currentGate.isMacUnlocked },
            requestMacUnlock: {}, openTranscriptSearch: {}, openLiveCaptions: {},
            macUnlockRevision: { currentGate.macUnlockRevision })
        XCTAssertEqual(currentAdapter.macUnlockRevision, 31)
    }

    private static let destination = URL(fileURLWithPath: "/fixture-only/export.txt")
    private static func record() -> TranscriptRecord {
        TranscriptRecord(source: .publisher, episode: .init(id: .init(feedURL: "https://fixture.example/feed", guid: "one"),
            episodeTitle: "Episode", podcastTitle: "Show", feedLanguage: nil, audioURL: "https://fixture.example/one.mp3",
            transcriptURL: nil, transcriptType: nil, durationSeconds: nil, publishedAt: nil, artworkURL: nil),
            createdAt: Date(timeIntervalSince1970: 1), languageIdentifier: nil, cues: [.init(text: "free text", start: 0, duration: 0)])
    }
}

@MainActor private final class ExportCanonicalGateValue: MacUnlockStateProviding {
    var macUnlocked = true
    var channel = BuildChannel.appStore
    var macUnlockRevision: UInt64 = 0
}
@MainActor private final class ExportOldGateValue: MacUnlockStateProviding {
    let macUnlocked = true
    let channel = BuildChannel.appStore
}
@MainActor private final class ExportOldToolsValue: TranscriptToolsProviding {
    let isMacUnlocked = true
    func requestMacUnlock() {}
    func openTranscriptSearch() {}
    func openLiveCaptions() {}
}

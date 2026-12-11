import Foundation
import XCTest
@testable import YourPods

/// Proves actual view attachment beyond injected value-only controller tests.
final class TranscriptExportSceneWiringTests: XCTestCase {
    func test_bothSurfacesUseSharedControllerAndSystemExporterWithLiveGateRevision() throws {
        for path in ["YourPods/YourPods/Views/Transcription/TranscriptLibrarySearchView.swift",
                     "YourPods/YourPods/Views/Components/TranscriptListSheet.swift"] {
            let view = try read(path)
            for seam in ["TranscriptExportController", ".fileExporter(", "macUnlockRevision", "requestMacUnlock()"] {
                XCTAssertTrue(view.contains(seam), "\(path) missing actual export seam \(seam)")
            }
            XCTAssertTrue(view.contains("presentationID:"), "system callback must return captured presentation ownership")
        }
        let reader = try read("YourPods/YourPods/Views/Components/TranscriptListSheet.swift")
        XCTAssertTrue(reader.contains("access.exportRecord"), "reader exports actual loaded free snapshot")
        XCTAssertTrue(reader.contains("exportSourceRevision"), "reader projects existing source request ownership")
        XCTAssertTrue(reader.contains("isUltraSource: access?.loadedSource == .ultra"),
                      "the reader tells the export gate when Ultra's transcript is open: an Ultra transcript is never exported")
        XCTAssertTrue(reader.contains(".searchable(text: $searchText"), "one-episode search remains free")
        let search = try read("YourPods/YourPods/Views/Transcription/TranscriptLibrarySearchView.swift")
        XCTAssertTrue(search.contains("selectionRevision"), "search exports are fenced by the actual selected snapshot owner")
    }

    func test_sceneAdaptersProjectExistingGateAndReaderCallersSupplyDisplayedTitles() throws {
        let app = try read("YourPods/YourPods/YourPodsApp.swift")
        XCTAssertTrue(app.contains("macUnlockRevision: { macFeatureGate.macUnlockRevision }"),
                      "production optional tools adapters must forward canonical authority")
        for path in ["YourPods/YourPods/Views/EpisodeDetailSheet.swift", "YourPods/YourPods/Views/PlayerView.swift",
                     "YourPods/YourPods/Views/Components/NowPlayingBar.swift"] {
            let source = try read(path)
            let call = try XCTUnwrap(source.range(of: "TranscriptListSheet("))
            let tail = source[call.upperBound...].prefix(1600)
            XCTAssertTrue(tail.contains("episodeTitle:"), "\(path) must supply displayed episode title")
            XCTAssertTrue(tail.contains("podcastTitle:"), "\(path) must supply displayed podcast title")
        }
    }

    /// What turns the controller's cancel-on-switch on in the real view: without these two calls, a source switch or a reload while a
    /// system exporter is open would leave the old presentation owning the new transcript.
    func test_theReader_invalidatesTheExportController_whenItsKeyOrItsContentChanges() throws {
        let reader = try read("YourPods/YourPods/Views/Components/TranscriptListSheet.swift").filter { !$0.isWhitespace }
        for trigger in ["loadKey", "access.contentRevision"] {
            XCTAssertTrue(reader.contains(".onChange(of:\(trigger)){_,_inexportController?.invalidate()}"),
                          "the reader's `.onChange(of: \(trigger))` must call `exportController?.invalidate()`")
        }
    }

    /// An Ultra transcript is never exported, so `ownsCurrentContext` drops its context. A guard that fires logs.
    func test_theExportController_logsWhenAnUltraSourceDropsAContext() throws {
        let source = try read("YourPods/YourPods/Services/TranscriptExportController.swift").filter { !$0.isWhitespace }
        XCTAssertTrue(source.contains("privatestaticletlogger=Logger(subsystem:\"com.yourpods\",category:\"transcript\")"),
                      "the controller has a logger in the transcript category")
        XCTAssertTrue(source.contains("iflive.isUltraSource{Self.logger.debug(\""), "and the Ultra drop logs at debug before it returns")
    }

    private func read(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
}

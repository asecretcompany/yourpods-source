import XCTest
@testable import YourPods

@MainActor
final class IOSTranscriptToolsTests: XCTestCase {
    func test_toolsAreAlwaysUnlocked_andOnlySearchDoesAnything() {
        let tools = IOSTranscriptTools()
        let provider: any TranscriptToolsProviding = tools
        XCTAssertTrue(provider.isMacUnlocked)
        XCTAssertEqual(provider.macUnlockRevision, 0)
        provider.requestMacUnlock()
        provider.openLiveCaptions()
        XCTAssertFalse(tools.isSearchPresented)
        provider.openTranscriptSearch()
        XCTAssertTrue(tools.isSearchPresented)
    }

    func test_exportIsNeverLocked_withTheIOSTools() async {
        let tools = IOSTranscriptTools()
        let ownership = TranscriptExportOwnership(windowID: UUID())
        let record = libraryRecord()
        let controller = TranscriptExportController(currentContext: {
            .init(ownership: ownership, isVisible: true, isUnlocked: tools.isMacUnlocked, record: record)
        }, format: TranscriptExportController.formatSnapshot)

        for format in TranscriptExportFormat.allCases {
            XCTAssertEqual(controller.availability(for: format), .available, "\(format)")
            await controller.prepare(as: format)
            XCTAssertEqual(controller.presentation?.format, format)
            XCTAssertTrue(controller.presentation?.document.payload.range(of: Data("common words".utf8)) != nil, "\(format)")
        }
    }
}

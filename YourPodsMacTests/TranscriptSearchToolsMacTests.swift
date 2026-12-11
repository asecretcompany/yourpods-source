import XCTest
@testable import YourPods

@MainActor
final class TranscriptSearchToolsMacTests: XCTestCase {
    // Catches a utility action depending on main-window presentation or stealing another sheet.
    func test_searchUnlockUsesSharedPresenterWithMainWindowAbsentAndFirstSheetWins() {
        let presenter = MacUnlockPresenter()
        var unlocked = false
        let searchTools = MacTranscriptToolsAdapter(isMacUnlocked: { unlocked },
            requestMacUnlock: presenter.requestCallback(for: .transcriptSearchWindow),
            openTranscriptSearch: {}, openLiveCaptions: {})
        searchTools.requestMacUnlock()
        XCTAssertEqual(presenter.activeContext, .transcriptSearchWindow)
        XCTAssertTrue(presenter.binding(for: .transcriptSearchWindow).wrappedValue)
        XCTAssertFalse(presenter.binding(for: .mainWindow).wrappedValue)
        presenter.requestMacUnlock(from: .mainWindow)
        XCTAssertEqual(presenter.activeContext, .transcriptSearchWindow)
        presenter.binding(for: .mainWindow).wrappedValue = false
        XCTAssertEqual(presenter.activeContext, .transcriptSearchWindow)
        presenter.binding(for: .transcriptSearchWindow).wrappedValue = false
        XCTAssertNil(presenter.activeContext)
        unlocked = true
        XCTAssertTrue(searchTools.isMacUnlocked)
        unlocked = false
        XCTAssertFalse(searchTools.isMacUnlocked)
    }

    // Catches gating window presentation itself so locked users cannot reach the shared Unlock UI.
    func test_lockedCommandsCanOpenNamedUtilityWindowsWithoutPresentingPurchaseAutomatically() {
        let presenter = MacUnlockPresenter()
        var opened: [String] = []
        let tools = MacTranscriptToolsAdapter(isMacUnlocked: { false },
            requestMacUnlock: presenter.requestCallback(for: .transcriptSearchWindow),
            openTranscriptSearch: { opened.append("transcript-search") },
            openLiveCaptions: { opened.append("live-captions") })
        tools.openTranscriptSearch()
        tools.openLiveCaptions()
        XCTAssertEqual(opened, ["transcript-search", "live-captions"])
        XCTAssertNil(presenter.activeContext)
    }
}

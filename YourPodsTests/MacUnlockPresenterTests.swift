import Observation
import XCTest
@testable import YourPods

@MainActor
final class MacUnlockPresenterTests: XCTestCase {
    // Stealing presentation ownership or dismissing through an inactive window breaks these context pairs.
    func test_firstRequestWins_acrossEveryContextPair_untilDismissed() {
        for first in MacUnlockPresentationContext.allCases {
            for next in MacUnlockPresentationContext.allCases {
                let presenter = MacUnlockPresenter()
                presenter.requestCallback(for: first)()
                presenter.requestMacUnlock(from: next)
                XCTAssertEqual(presenter.activeContext, first)
                for context in MacUnlockPresentationContext.allCases {
                    XCTAssertEqual(presenter.binding(for: context).wrappedValue, context == first)
                    if context != first { presenter.binding(for: context).wrappedValue = false }
                }
                XCTAssertEqual(presenter.activeContext, first)
                presenter.binding(for: first).wrappedValue = false
                XCTAssertNil(presenter.activeContext)
                presenter.dismiss()
                presenter.binding(for: next).wrappedValue = true
                XCTAssertEqual(presenter.activeContext, next)
            }
        }
    }

    func test_repeatRequestsAndDismiss_publishOnlyOneDismissal() {
        let presenter = MacUnlockPresenter()
        presenter.requestMacUnlock(from: .mainWindow)
        let dismissed = expectation(description: "dismissal")
        dismissed.assertForOverFulfill = true
        withObservationTracking { _ = presenter.activeContext } onChange: { dismissed.fulfill() }
        presenter.requestMacUnlock(from: .mainWindow)
        presenter.requestMacUnlock(from: .settingsWindow)
        presenter.dismiss(); presenter.dismiss()
        wait(for: [dismissed], timeout: 1)
        XCTAssertNil(presenter.activeContext)
    }
}

// MARK: - The transcript sheet hosts its own Mac Unlock sheet (entitlements-1)

/// A root-level sheet requested while a descendant's sheet is attached is queued behind it, so the tap looks
/// dead and `activeContext` stays occupied. The transcript sheet therefore presents the unlock from inside
/// itself, as its own context. Sheet presentation has no XCTest seam: this pins which context each entry
/// point asks for, and the source checks pin that the sheet attaches that context and the hosts supply it.
@MainActor
final class TranscriptSheetUnlockContextTests: XCTestCase {
    func test_lockedEntryPoints_askForTheSheetsOwnContext_whenItCanHostOne() {
        XCTAssertEqual(TranscriptUnlockRouting.requestedContext(sheetHostAvailable: true), .transcriptSheet)
        XCTAssertNil(TranscriptUnlockRouting.requestedContext(sheetHostAvailable: false),
                     "with no host the sheet falls back to the app's own callback")
    }

    func test_firstRequestStillWins_whenTheSheetAsksWhileAnotherWindowHoldsThePresentation() {
        for held in MacUnlockPresentationContext.allCases where held != .transcriptSheet {
            let presenter = MacUnlockPresenter()
            presenter.requestMacUnlock(from: held)
            presenter.requestMacUnlock(from: .transcriptSheet)
            XCTAssertEqual(presenter.activeContext, held)
            XCTAssertFalse(presenter.binding(for: .transcriptSheet).wrappedValue)
        }
        let presenter = MacUnlockPresenter()
        presenter.requestMacUnlock(from: .transcriptSheet)
        presenter.requestMacUnlock(from: .mainWindow)
        XCTAssertEqual(presenter.activeContext, .transcriptSheet)
        presenter.binding(for: .transcriptSheet).wrappedValue = false
        XCTAssertNil(presenter.activeContext)
    }

    private func source(_ path: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent(); root.deleteLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func test_sheetAttachesItsUnlockSheet_andTheExportEntryPointUsesIt() throws {
        let sheet = try source("YourPods/YourPods/Views/Components/TranscriptListSheet.swift")
        XCTAssertTrue(sheet.contains(".macUnlockSheet(context: .transcriptSheet"), "the unlock presents inside the transcript sheet")
        XCTAssertFalse(sheet.contains("{ transcriptTools.requestMacUnlock() }"), "the export controls' unlock goes through the sheet's own request")
        XCTAssertGreaterThanOrEqual(sheet.components(separatedBy: "requestUnlock(").count - 1, 2,
                                    "the definition and the export entry point")
    }

    func test_hostsForwardTheSheetHost_andTheMacRootSeedsIt() throws {
        for path in ["YourPods/YourPods/Views/PlayerView.swift", "YourPods/YourPods/Views/Components/NowPlayingBar.swift",
                     "YourPods/YourPods/Views/EpisodeDetailSheet.swift", "YourPods/YourPods/Views/Components/AddEditNoteSheet.swift"] {
            XCTAssertTrue(try source(path).contains("\\.macUnlockSheetHost"), "\(path) must pass the host to the transcript sheet")
        }
        XCTAssertTrue(try source("YourPods/YourPods/YourPodsApp.swift").contains(".environment(\\.macUnlockSheetHost,"))
    }
}

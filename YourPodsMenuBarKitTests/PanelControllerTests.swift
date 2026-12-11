import AppKit
import XCTest
@testable import YourPodsMenuBarKit

@MainActor final class PanelControllerTests: XCTestCase {
    private final class Visibility {
        var visible = false
        var presentations = 0
        var dismissals = 0
    }

    private func controller(_ visibility: Visibility) -> PanelController {
        PanelController(model: PanelModel(), presentation: .init(
            permitsPresentation: { true }, isVisible: { _ in visibility.visible },
            present: { _ in visibility.visible = true; visibility.presentations += 1 },
            dismiss: { _ in visibility.visible = false; visibility.dismissals += 1 },
            installsMonitors: false))
    }

    func test_sharedLifecycleReportsOneOpenAndOneCloseAndRetainsHiddenWindow() throws {
        let visibility = Visibility()
        let controller = controller(visibility)
        defer { controller.invalidate() }
        var changes: [Bool] = []
        controller.onOpenChange = { changes.append($0) }
        XCTAssertFalse(controller.isOpen)
        controller.show(anchor: nil)
        XCTAssertTrue(controller.isOpen)
        let window = try XCTUnwrap(controller.window)
        XCTAssertFalse(window.isVisible, "the fake driver never orders a native window")
        controller.show(anchor: nil)
        XCTAssertEqual(visibility.presentations, 1)
        controller.close(); controller.close()
        XCTAssertFalse(controller.isOpen)
        XCTAssertEqual(visibility.dismissals, 1)
        XCTAssertEqual(changes, [true, false])
        controller.show(anchor: nil)
        XCTAssertTrue(controller.window === window)
        controller.close()
        XCTAssertEqual(changes, [true, false, true, false])
    }

    func test_defaultPresentationStillRefusesHostedTests() {
        let controller = PanelController(model: PanelModel())
        defer { controller.invalidate() }
        var changes: [Bool] = []
        controller.onOpenChange = { changes.append($0) }
        controller.show(anchor: nil)
        XCTAssertNil(controller.window)
        XCTAssertFalse(controller.isOpen)
        XCTAssertTrue(changes.isEmpty)
    }

    private func populated() -> PanelContent {
        var state = PanelState()
        state.hasLocalPlayback = true
        state.isPlaying = true
        state.currentTitle = "A current podcast episode"
        state.currentShow = "A podcast show"
        state.durationSec = 3600
        state.queue = (1...5).map { QueueItem(title: "Episode \($0)", podcastTitle: "A podcast show", episodeUrl: "https://example.invalid/\($0).mp3") }
        return PanelContent.make(from: state)
    }

    func test_sharedWindowFitAndContentArrivalResizeHiddenPanel() async throws {
        let visibility = Visibility()
        let controller = controller(visibility)
        defer { controller.invalidate() }
        controller.show(anchor: nil)
        let window = try XCTUnwrap(controller.window)
        let before = window.frame.height
        controller.model.content = populated()
        // Yield to the actual deferred fit, without a timer or real-time sleep.
        for _ in 0..<100 where window.frame.height <= before { await Task.yield() }
        let fitting = try XCTUnwrap(window.contentView).fittingSize.height
        XCTAssertGreaterThan(window.frame.height, before)
        XCTAssertGreaterThan(fitting, 0)
        XCTAssertGreaterThanOrEqual(window.frame.height, fitting - 1)
        XCTAssertFalse(window.isVisible)
    }

    // menubarkit-9: a display change must not tear an open panel away from its icon.
    func test_displayChangeKeepsAnOpenPanelUnderItsStatusItem() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first, "a Mac with a display")
        let visible = screen.visibleFrame
        func icon(at x: CGFloat) -> CGRect { CGRect(x: x, y: visible.maxY + 2, width: 30, height: 22) }
        let opened = icon(at: visible.minX + 400)
        let moved = icon(at: visible.minX + 700)
        let controller = controller(Visibility())
        defer { controller.invalidate() }
        controller.statusAnchor = { moved }
        controller.show(anchor: opened)
        let window = try XCTUnwrap(controller.window)
        XCTAssertEqual(window.frame.midX, opened.midX, accuracy: 1)

        controller.screenParametersDidChange()
        XCTAssertEqual(window.frame.midX, moved.midX, accuracy: 1, "follows the live status item")

        controller.statusAnchor = { nil }
        controller.screenParametersDidChange()
        XCTAssertEqual(window.frame.midX, opened.midX, accuracy: 1, "falls back to where it was opened")
        XCTAssertLessThan(window.frame.maxX, visible.maxX - PanelPlacement.edgeInset + 1,
                          "not the top-right corner fallback")
    }

    func test_displayChangeLeavesAClosedPanelAlone() throws {
        let controller = controller(Visibility())
        defer { controller.invalidate() }
        controller.screenParametersDidChange()
        XCTAssertNil(controller.window)
    }

    func test_nativeWindowKeyAndResignCallbacksUseSharedModelAndFocusRoute() throws {
        let visibility = Visibility()
        let controller = controller(visibility)
        defer { controller.invalidate() }
        var toggles = 0
        controller.model.onTogglePlayPause = { toggles += 1 }
        controller.show(anchor: nil)
        let window = try XCTUnwrap(controller.window)
        window.onKey?(.togglePlayPause)
        XCTAssertEqual(toggles, 1)
        window.onResignKey?()
        XCTAssertFalse(controller.isOpen)
        XCTAssertEqual(visibility.dismissals, 1)
        controller.invalidate()
        XCTAssertNil(window.onKey); XCTAssertNil(window.onResignKey)
        XCTAssertNil(controller.model.onContentChange)
    }
}

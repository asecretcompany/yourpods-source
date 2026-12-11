import AppKit
import XCTest
@testable import YourPodsMenuBarKit

@MainActor final class PanelWindowTests: XCTestCase {
    func test_retainedPanelWindowPolicy() {
        let panel = PanelWindow()
        defer { panel.contentView = nil }
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.isFloatingPanel); XCTAssertEqual(panel.level, .popUpMenu)
        XCTAssertEqual(panel.collectionBehavior, [.canJoinAllSpaces, .fullScreenAuxiliary])
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertTrue(panel.canBecomeKey); XCTAssertFalse(panel.canBecomeMain)
        XCTAssertFalse(panel.isOpaque); XCTAssertEqual(panel.backgroundColor, .clear)
        XCTAssertTrue(panel.hasShadow); XCTAssertFalse(panel.isRestorable)
        XCTAssertFalse(panel.isMovableByWindowBackground)
        XCTAssertEqual(panel.titleVisibility, .hidden); XCTAssertTrue(panel.titlebarAppearsTransparent)
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            XCTAssertTrue(panel.standardWindowButton(button)?.isHidden ?? true)
        }
        XCTAssertNil(panel.appearance)
    }

    func test_panelFollowsAppAppearanceAndSystemClearsOverride() {
        let saved = NSApp.appearance
        let panel = PanelWindow()
        let savedPanel = panel.appearance
        defer { NSApp.appearance = saved; panel.appearance = savedPanel }
        for name: NSAppearance.Name in [.darkAqua, .aqua] {
            NSApp.appearance = NSAppearance(named: name)
            XCTAssertEqual(panel.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), name)
            XCTAssertNil(panel.appearance)
        }
        NSApp.appearance = nil
        XCTAssertEqual(panel.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]),
                       NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]))
    }
}

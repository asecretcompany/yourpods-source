// YourPodsTests/MacWindowSeamTests.swift
import XCTest
@testable import YourPods

/// Pins the Mac main window's scene setup in `YourPodsApp` (by design: one main window).
/// The behaviour itself is checked on a real Mac.
final class MacWindowSeamTests: XCTestCase {
    func test_mainWindow_hostsTheMacModifiers_andRoutesURLsToTheOpenWindow() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let app = root.appendingPathComponent("YourPods/YourPods")
        let source = try String(contentsOf: app.appendingPathComponent("YourPodsApp.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains(".modifier(MacWindowHost("), "the main window hosts the Mac window behaviour")
        XCTAssertTrue(source.contains(".handlesExternalEvents(matching: [\"*\"])"), "URLs reach the window scene")
        XCTAssertTrue(source.contains(".windowResizability(.contentMinSize)"), "the window keeps a minimum size")
        let host = try String(contentsOf: app.appendingPathComponent("Mac/MacWindowHost.swift"), encoding: .utf8)
        XCTAssertTrue(host.contains(".handlesExternalEvents(preferring: [\"*\"], allowing: [\"*\"])"),
                      "an open window takes the URL instead of a new window opening")
        XCTAssertTrue(host.contains("AllRecentEpisodesView.performRefreshAndSync("),
                      "Refresh routes through the shared refresh-and-sync entry point")
    }

    func test_menuBar_isAttached_andRemovesNewWindow() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let app = root.appendingPathComponent("YourPods/YourPods")
        let source = try String(contentsOf: app.appendingPathComponent("YourPodsApp.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains(".commands {"), "the main window scene carries the menu bar")
        XCTAssertTrue(source.contains("MacCommands("), "the menu bar is MacCommands")
        let commands = try String(contentsOf: app.appendingPathComponent("Mac/MacCommands.swift"), encoding: .utf8)
        XCTAssertTrue(commands.contains("CommandGroup(replacing: .newItem) { }"), "one main window")
        XCTAssertTrue(commands.contains(".keyboardShortcut(.space, modifiers: [])"), "Space plays and pauses")
    }
}

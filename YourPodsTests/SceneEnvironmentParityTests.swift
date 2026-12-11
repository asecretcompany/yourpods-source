// YourPodsTests/SceneEnvironmentParityTests.swift
import XCTest
@testable import YourPods

/// Every scene in `YourPodsApp.body` must give its root the same environment. On the Mac each scene
/// is its own window and inherits nothing, so a manager missing from one traps on the first read.
/// That is a crash class that has shipped before. `MacSheetEnvironmentSweepTests` checks sheets, not scenes.
final class SceneEnvironmentParityTests: XCTestCase {
    func test_settingsScene_injectsWhatTheMainWindowInjects() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
        let body = try XCTUnwrap(source.range(of: "var body: some Scene {"))
        let window = try XCTUnwrap(source.range(of: "WindowGroup(id: \"main\") {", range: body.upperBound..<source.endIndex))
        let settings = try XCTUnwrap(source.range(of: "Settings {", range: window.upperBound..<source.endIndex),
                                     "the Mac has a Settings scene")
        func injections(_ text: Substring) -> Set<String> {
            Set(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix(".environment(") || $0.hasPrefix(".modelContainer(") || $0.hasPrefix(".preferredColorScheme(") })
        }
        // The Settings scene runs to the next scene. A fixed-length slice stopped working once its chain grew past it: the saved-list
        // key pushed `.preferredColorScheme` out of a 2,000-character window and the scan read a shorter chain than the scene has.
        let nextScene = try XCTUnwrap(source.range(of: "Window(\"Transcript Search\"", range: settings.upperBound..<source.endIndex),
                                      "the Mac has a Transcript Search scene after Settings")
        let windowSet = injections(source[window.upperBound..<settings.lowerBound])
        let settingsSet = injections(source[settings.upperBound..<nextScene.lowerBound])
        XCTAssertGreaterThanOrEqual(windowSet.count, 14, "eleven managers, one key, the container and the color scheme")
        XCTAssertEqual(settingsSet, windowSet, "the Settings scene injects exactly what the main window does")
    }
    func test_menuBarUsesTheNamedSceneOnlyWhenTheCapturedMainWindowIsAbsent() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
        let lifecycle = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Mac/MacMenuBarLifecycle.swift"), encoding: .utf8)
        let host = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Mac/MacMenuBarLiveSource.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains("WindowGroup(id: \"main\") {"))
        XCTAssertTrue(app.contains("MacMenuBarWindowHost(lifecycle: macMenuBarLifecycle, gate: macFeatureGate, settings: settingsManager)"))
        XCTAssertTrue(lifecycle.contains("if let mainWindow { mainWindow.makeKeyAndOrderFront(nil) }"))
        XCTAssertTrue(lifecycle.contains("else { recreateMainWindow?() }"))
        XCTAssertTrue(host.contains("openWindow(id: \"main\")"))
        XCTAssertTrue(host.contains("lifecycle?.mainWindow = window"))
        XCTAssertTrue(host.contains("if lifecycle?.mainWindow === attached { lifecycle?.mainWindow = nil }"))
    }
}

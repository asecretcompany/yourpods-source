// YourPodsTests/LifecycleSavesWiringTests.swift
import XCTest

/// `.background` (every platform) and Quit (the Mac) save and push the same list, so a save
/// added for one reaches the other. A test host quits at once: its
/// process is the developer's real Mac app. The Mac files aren't compiled here; this reads
/// their source, as the other guards do.
final class LifecycleSavesWiringTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func test_lifecycleAssertionsOwnTheirOperations() throws {
        let app = try source("YourPods/YourPods/YourPodsApp.swift")
        XCTAssertTrue(app.contains("foregroundSyncRun = LifecycleBackgroundRun.start"),
                      "foreground expiration must own the exact run it cancels")
        XCTAssertTrue(app.contains("backgroundSaveRun = LifecycleBackgroundRun.start"),
                      "background flush must be retained and cancelled when its assertion expires")
    }

    func test_liveMacQuitSuppliesAnAwaitedLocalReceiptBeforeItsNetworkPhase() throws {
        let source = try source("YourPods/YourPods/Mac/MacQuitCoordinator.swift")
        let live = try XCTUnwrap(source.range(of: "static func live("))
        let composition = String(source[live.upperBound...])
        XCTAssertTrue(composition.contains("flushLocalState:"),
                      "production must explicitly supply the async local durability phase")
        XCTAssertTrue(composition.contains("await audio.flushQueuePersistence()"),
                      "the fake closure default must never silently skip the real queue receipt")
    }

    func test_backgroundAndQuit_shareLifecycleSaves_andATestHostQuitsAtOnce() throws {
        let app = try source("YourPods/YourPods/YourPodsApp.swift")
        let start = try XCTUnwrap(app.range(of: "if newPhase == .background {"))
        let background = String(app[start.upperBound...].prefix(6_000))
        XCTAssertTrue(background.contains("LifecycleSaves.saveLocalState(player: playerManager, audio: audioManager, podcast: podcastManager)"))
        XCTAssertTrue(background.contains("await LifecycleSaves.pushPendingState(player: playerManager, podcast: podcastManager)"))
        XCTAssertFalse(background.contains("playerManager.forceSyncProgress()"), "the save list lives in LifecycleSaves only")

        let quit = try source("YourPods/YourPods/Mac/MacQuitCoordinator.swift")
        XCTAssertTrue(quit.contains("LifecycleSaves.saveLocalState("))
        XCTAssertTrue(quit.contains("LifecycleSaves.pushPendingState("))
        XCTAssertTrue(quit.contains("LifecycleSaves.pushPendingState(player: player, podcast: podcast, quitting: true)"),
                      "only Quit ends a playing claim")
        XCTAssertFalse(background.contains("quitting:"), "a window close or .background is not a Quit")

        let delegate = try source("YourPods/YourPods/Mac/MacAppDelegate.swift")
        let terminate = try XCTUnwrap(delegate.range(of: "func applicationShouldTerminate("), "Quit isn't handled")
        let body = String(delegate[terminate.upperBound...].prefix(800))
        XCTAssertTrue(body.contains("MacForegroundSync.isTestHost"), "a test host must quit without saving or pushing")
        let testHostGuard = try XCTUnwrap(body.range(of: "MacForegroundSync.isTestHost"))
        let liveCoordinator = try XCTUnwrap(body.range(of: "MacQuitCoordinator.live("))
        XCTAssertLessThan(testHostGuard.lowerBound, liveCoordinator.lowerBound,
                          "a test host must return before MacQuitCoordinator.live() is reached")
        XCTAssertTrue(body.contains(".terminateLater"))
        XCTAssertTrue(body.contains("NSApp.reply(toApplicationShouldTerminate: true)"), "without the reply, Quit hangs")
    }
}

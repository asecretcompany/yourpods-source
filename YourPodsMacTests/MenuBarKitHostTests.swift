import XCTest
import YourPodsMenuBarKit
@testable import YourPods

@MainActor final class MenuBarKitHostTests: XCTestCase {
    func test_hostSuppressesCreationEvenWithUnlockedOverride() {
        var creations = 0, cleanups = 0
        let lifecycle = MacMenuBarLifecycle(isRunningTests: true, make: {
            creations += 1
            return MenuBarController(state: BarState(), content: PanelContent(), model: PanelModel(), settings: AppSettings())
        }, cleanup: { cleanups += 1 })
        lifecycle.update(unlocked: true); lifecycle.update(unlocked: false); lifecycle.stop()
        XCTAssertEqual(creations, 0); XCTAssertEqual(cleanups, 0)
        XCTAssertNil(lifecycle.controller); XCTAssertEqual(MenuBarController.liveStatusItemCount, 0)
    }
    func test_unlockedLifecycleStartsOnceAndDefinitiveLossCleansUpOnce() {
        var creations = 0, cleanups = 0
        let lifecycle = MacMenuBarLifecycle(isRunningTests: false, make: {
            creations += 1
            return MenuBarController(state: BarState(), content: PanelContent(), model: PanelModel(), settings: AppSettings())
        }, cleanup: { cleanups += 1 })
        lifecycle.update(unlocked: false); XCTAssertEqual(creations, 0)
        lifecycle.update(unlocked: true); lifecycle.update(unlocked: true)
        XCTAssertEqual(creations, 1); XCTAssertNotNil(lifecycle.controller)
        lifecycle.update(unlocked: false); lifecycle.update(unlocked: false); lifecycle.stop()
        XCTAssertNil(lifecycle.controller); XCTAssertEqual(cleanups, 1)
        lifecycle.update(unlocked: true); XCTAssertEqual(creations, 2)
        lifecycle.stop(); XCTAssertEqual(cleanups, 2)
        XCTAssertEqual(MenuBarController.liveStatusItemCount, 0)
    }
    func test_hostedControllerNeverCreatesNativePresentation() {
        let controller = MenuBarController(state: BarState(), content: PanelContent(), model: PanelModel(), settings: AppSettings())
        controller.setVisible(true); controller.togglePanel(); controller.closePanel(); controller.invalidate()
        XCTAssertFalse(controller.isVisible); XCTAssertEqual(MenuBarController.liveStatusItemCount, 0)
    }
}

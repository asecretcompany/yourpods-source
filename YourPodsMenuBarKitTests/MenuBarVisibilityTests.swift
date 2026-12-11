import XCTest
@testable import YourPodsMenuBarKit

@MainActor final class MenuBarVisibilityTests: XCTestCase {
    func test_newItemHonorsStartupAutosaveButExplicitShowOverridesIt() {
        let cases: [(saved: Bool, initialRestore: Bool, visible: Bool, requests: [Bool])] = [
            (false, false, true, [true]), (true, false, true, [true]),
            (false, true, false, []), (true, true, true, [])
        ]
        for row in cases {
            let created = VisibilityItem(visible: row.saved)
            var creations = 0
            let status = MenuBarController.statusForShowing(retained: nil,
                restoringSavedVisibility: row.initialRestore, make: {
                    creations += 1
                    return created
                })
            XCTAssertTrue(status === created)
            XCTAssertEqual(creations, 1)
            XCTAssertEqual(status.isVisible, row.visible)
            XCTAssertEqual(created.requests, row.requests)
        }
        let refused = VisibilityItem(visible: false)
        refused.accepts = false
        let status = MenuBarController.statusForShowing(retained: nil,
            restoringSavedVisibility: false, make: { refused })
        XCTAssertFalse(status.isVisible, "actual native refusal remains authoritative")
        XCTAssertEqual(refused.requests, [true])
    }
    func test_explicitOffThenOnRestoresNewHiddenItemAndRetainedItemUsesSameTransition() {
        let old = VisibilityItem(visible: true)
        XCTAssertEqual(MenuBarController.applyRequestedVisibility(false, to: old), false)
        let recreated = VisibilityItem(visible: false) // same autosave name restores Off
        var creations = 0
        let shown = MenuBarController.statusForShowing(retained: nil,
            restoringSavedVisibility: false, make: { creations += 1; return recreated })
        XCTAssertTrue(shown.isVisible)
        XCTAssertEqual(old.requests, [false])
        XCTAssertEqual(recreated.requests, [true])
        XCTAssertEqual(creations, 1)
        recreated.isVisible = false // native drag-out retains the wrapper
        let restored = MenuBarController.statusForShowing(retained: recreated,
            restoringSavedVisibility: false, make: { creations += 1; return VisibilityItem(visible: false) })
        XCTAssertTrue(restored === recreated)
        XCTAssertTrue(restored.isVisible)
        XCTAssertEqual(recreated.requests, [true, true])
        XCTAssertEqual(creations, 1)
    }
    func test_requestedVisibilityUsesNativeItemAndReturnsActualResult() {
        for initial in [false, true] {
            for requested in [false, true] {
                let status = VisibilityItem(visible: initial)
                XCTAssertEqual(MenuBarController.applyRequestedVisibility(requested, to: status), requested)
                XCTAssertEqual(status.requests, [requested])
                XCTAssertEqual(status.isVisible, requested)
            }
        }
        XCTAssertNil(MenuBarController.applyRequestedVisibility(true, to: nil))
        XCTAssertNil(MenuBarController.applyRequestedVisibility(false, to: nil))
        let refused = VisibilityItem(visible: false)
        refused.accepts = false
        XCTAssertEqual(MenuBarController.applyRequestedVisibility(true, to: refused), false)
    }
    func test_deliveryReadsCurrentNativeValueAndIgnoresInvalidatedItems() {
        var actual = false, reads = 0
        let delivered = { MenuBarController.visibilityForDelivery(active: true, current: { reads += 1; return actual }) }
        actual = true // the queued removal event's false payload is now stale
        XCTAssertEqual(delivered(), true)
        actual = false
        XCTAssertEqual(delivered(), false)
        XCTAssertEqual(reads, 2)
        XCTAssertNil(MenuBarController.visibilityForDelivery(active: false, current: { reads += 1; return true }))
        XCTAssertEqual(reads, 2)
    }
    func test_actualControllerRestoresAndExplicitlyHidesWithoutChangingNormalDisposal() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let controller = try String(contentsOf: root.appendingPathComponent("YourPodsMenuBarKit/MenuBarController.swift"), encoding: .utf8)
        let status = try String(contentsOf: root.appendingPathComponent("YourPodsMenuBarKit/Bar/StatusItemController.swift"), encoding: .utf8)
        let lifecycle = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Mac/MacMenuBarLifecycle.swift"), encoding: .utf8)
        XCTAssertTrue(controller.contains("Self.applyRequestedVisibility(true, to: status)"))
        XCTAssertTrue(controller.contains("Self.applyRequestedVisibility(false, to: status)"))
        XCTAssertTrue(controller.contains("Self.statusForShowing(retained: status, restoringSavedVisibility: restoringSavedVisibility)"))
        XCTAssertTrue(controller.contains("setVisible(visible, restoringSavedVisibility: false)"))
        XCTAssertTrue(controller.contains("setVisible(true, restoringSavedVisibility: true)"))
        XCTAssertTrue(lifecycle.contains("controller?.restoreVisibility()"))
        XCTAssertFalse(lifecycle.contains("controller?.setVisible(true)"))
        let disposal = try XCTUnwrap(controller.range(of: "public func invalidate()"))
        XCTAssertFalse(controller[disposal.lowerBound...].contains("applyRequestedVisibility(false"))
        XCTAssertTrue(status.contains("item.isVisible = visible"))
        XCTAssertTrue(status.contains("visibilityForDelivery(active: !self.invalidated"))
        XCTAssertFalse(status.contains("change.newValue"))
    }

    // gap8-3: the global shortcut is "the way back" (spec 5.6); it must not go silently dead
    // when the item is hidden or dragged out while still owning the chord.
    func test_theShortcutOpensAndClosesThePanelWhileTheItemIsHidden() {
        var shown = false
        var presentations = 0
        let model = PanelModel()
        let controller = MenuBarController(state: BarState(), content: PanelContent(), model: model, settings: AppSettings())
        let panel = PanelController(model: model, presentation: .init(
            permitsPresentation: { true }, isVisible: { _ in shown },
            present: { _ in shown = true; presentations += 1 }, dismiss: { _ in shown = false },
            installsMonitors: false))
        defer { panel.invalidate() }
        controller.attachPanelForTesting(panel)
        XCTAssertFalse(controller.isVisible, "no status item is showing")
        controller.togglePanel()
        XCTAssertTrue(panel.isOpen)
        XCTAssertEqual(presentations, 1)
        XCTAssertFalse(controller.isOpeningPanel)
        XCTAssertFalse(controller.isVisible, "the shortcut never turns an explicit hide back on")
        controller.togglePanel()
        XCTAssertFalse(panel.isOpen)
    }

    func test_thePanelHangsFromTheStatusItemOnlyWhileTheItemIsShowing() {
        let anchor = CGRect(x: 100, y: 900, width: 30, height: 22)
        let rows: [(Bool, CGRect?, CGRect?)] = [
            (true, anchor, anchor), (false, anchor, nil), (true, nil, nil), (false, nil, nil)]
        for (visible, given, expected) in rows {
            XCTAssertEqual(MenuBarController.panelAnchor(isStatusVisible: visible, statusAnchor: given), expected,
                           "visible \(visible), anchor \(String(describing: given))")
        }
    }

    func test_hidingTheItemParksThePanelForTheShortcutInsteadOfDiscardingIt() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPodsMenuBarKit/MenuBarController.swift"), encoding: .utf8)
        let begin = try XCTUnwrap(source.range(of: "private func setVisible(_ visible: Bool, restoringSavedVisibility: Bool)"))
        let end = try XCTUnwrap(source.range(of: "public func setAppearance"))
        let body = String(source[begin.lowerBound..<end.lowerBound])
        XCTAssertTrue(body.contains("self.panel ?? PanelController(model: model)"), "showing again reuses the parked panel")
        let hide = try XCTUnwrap(body.range(of: "// An explicit user hide"))
        let hideBranch = String(body[hide.lowerBound...])
        XCTAssertFalse(hideBranch.contains("panel = nil"), "hiding must not discard the panel")
        XCTAssertTrue(hideBranch.contains("panel?.close()"))
        XCTAssertTrue(hideBranch.contains("status = nil"))
    }
}

@MainActor private final class VisibilityItem: MenuBarStatusVisibility {
    var isVisible: Bool
    var accepts = true
    var requests: [Bool] = []
    init(visible: Bool) { isVisible = visible }
    func setVisible(_ visible: Bool) { requests.append(visible); if accepts { isVisible = visible } }
}

import XCTest
@testable import YourPods

/// Source contracts for observed clipping. Native pose/large-text QA remains necessary.
final class CustomPresentationTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func test_bothSpeedPickers_scrollAllContent_offerMedium_andAdaptColumnsToTextSize() throws {
        for (path, declaration) in [
            ("YourPods/YourPods/Views/PlayerView.swift", "private struct SpeedPickerView: View"),
            ("YourPods/YourPods/Views/Components/NowPlayingBar.swift", "private struct SpeedPickerSheet: View")
        ] {
            let host = try source(path)
            let start = try XCTUnwrap(host.range(of: declaration))
            let picker = String(host[start.lowerBound...])
            XCTAssertTrue(picker.contains("ScrollView {"), "\(path): heading, every speed and Mac Done must scroll")
            XCTAssertTrue(picker.contains("GridItem(.adaptive("), "\(path): large labels must receive enough column width")
            XCTAssertTrue(picker.contains("dynamicTypeSize.isAccessibilitySize"), "\(path): accessibility text needs wider columns")
            let sheet = try XCTUnwrap(host.range(of: ".sheet(isPresented: $showSpeedPicker)"))
            let speedPresentation = String(host[sheet.upperBound...].prefix(330))
            XCTAssertTrue(speedPresentation.contains(".presentationDetents([.medium, .large])"), path)
            XCTAssertFalse(speedPresentation.contains(".height(200)"), path)
            XCTAssertTrue(picker.contains("playerManager.audioManager.playbackRate"), "selection is the effective rate")
            XCTAssertTrue(picker.contains("playerManager.setPlaybackRate(Float(speed))"), "preserve the existing action")
            XCTAssertTrue(picker.contains("Button(\"Done\") { dismiss() }"), "preserve the Mac close control")
        }
    }
}

#if os(iOS)
import UIKit

/// Local fixtures only: these tests never call present() or select a connected scene.
@MainActor
final class SharePresentationAnchorTests: XCTestCase {
    private final class HierarchyController: UIViewController {
        var fixturePresented: UIViewController?
        override var presentedViewController: UIViewController? { fixturePresented }
    }

    private func attachedOrigin() -> (window: UIWindow, root: HierarchyController, origin: UIViewController, anchor: SharePresentationAnchor) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 700))
        let root = HierarchyController()
        let origin = UIViewController()
        let anchor = SharePresentationAnchor()
        window.rootViewController = root
        window.addSubview(root.view)
        root.addChild(origin)
        root.view.addSubview(origin.view)
        origin.didMove(toParent: root)
        anchor.viewController = origin
        return (window, root, origin, anchor)
    }

    func test_resolvesOnlyTheOriginWindowsCurrentVisibleHierarchy() {
        for kind in 0..<3 {
            let fixture = attachedOrigin()
            let unrelated = attachedOrigin()
            let leaf = UIViewController()
            let expected: UIViewController
            switch kind {
            case 1:
                fixture.root.fixturePresented = UINavigationController(rootViewController: leaf)
                expected = leaf
            case 2:
                let tabs = UITabBarController()
                tabs.viewControllers = [UIViewController(), UINavigationController(rootViewController: leaf)]
                tabs.selectedIndex = 1
                fixture.root.fixturePresented = tabs
                expected = leaf
            default: expected = fixture.root
            }
            withExtendedLifetime((fixture.window, unrelated.window)) {
                XCTAssertTrue(fixture.origin.view.window === fixture.window, "fixture must be attached locally")
                XCTAssertTrue(fixture.anchor.resolvePresenter() === expected, "hierarchy case \(kind)")
                XCTAssertFalse(fixture.anchor.resolvePresenter() === unrelated.root)
            }
        }
    }

    func test_detachedOriginCancelsEvenWhileOtherWindowsRemainAttached() {
        let fixture = attachedOrigin()
        let unrelated = attachedOrigin()
        fixture.origin.view.removeFromSuperview()
        fixture.origin.removeFromParent()
        withExtendedLifetime((fixture.window, unrelated.window)) {
            XCTAssertNil(fixture.origin.view.window)
            XCTAssertNil(fixture.anchor.resolvePresenter(), "a detached source must cancel rather than borrow another window")
        }
    }

    func test_resolvesAgainAfterTheOriginMovesToADifferentWindow() {
        let first = attachedOrigin()
        let second = attachedOrigin()
        withExtendedLifetime((first.window, second.window)) {
            XCTAssertTrue(first.anchor.resolvePresenter() === first.root)
            first.origin.view.removeFromSuperview()
            first.origin.removeFromParent()
            second.root.addChild(first.origin)
            second.root.view.addSubview(first.origin.view)
            first.origin.didMove(toParent: second.root)
            XCTAssertTrue(first.origin.view.window === second.window)
            XCTAssertTrue(first.anchor.resolvePresenter() === second.root, "resolve after async preparation, never cache a previous presenter")
        }
    }

    func test_anchorDoesNotKeepItsControllerAlive_andEmptyOriginCancels() {
        let anchor = SharePresentationAnchor()
        var controller: UIViewController? = UIViewController()
        anchor.viewController = controller
        weak var weakController = controller
        controller = nil
        XCTAssertNil(weakController)
        XCTAssertNil(anchor.viewController)
        XCTAssertNil(anchor.resolvePresenter())
    }

    func test_iOSPresentationUsesTheLocalAnchorAfterMenuDismissal_andEveryCallerSuppliesIt() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }
        let raw = try source("YourPods/YourPods/Views/Components/ActivityViewSheet.swift")
        let iOS = try XCTUnwrap(raw.components(separatedBy: "#if os(macOS)").first)
        for global in ["UIApplication.shared", "connectedScenes", "windows.first"] {
            XCTAssertFalse(iOS.contains(global), "no arbitrary window lookup: \(global)")
        }
        let delayed = try XCTUnwrap(iOS.range(of: "DispatchQueue.main.asyncAfter"))
        XCTAssertTrue(iOS[delayed.upperBound...].contains("anchor.resolvePresenter()"), "resolve only after menu dismissal")
        XCTAssertTrue(iOS.contains(".now() + 0.4"))
        for (path, directCount) in [
            ("YourPods/YourPods/Views/Components/NowPlayingBar.swift", 3),
            ("YourPods/YourPods/Views/EpisodeDetailSheet.swift", 3),
            ("YourPods/YourPods/Views/Ultra/UltraClipShareButton.swift", 0),
            ("YourPods/YourPods/Views/QueueView.swift", 0)
        ] {
            let view = try source(path)
            XCTAssertEqual(view.components(separatedBy: "SharePresenter.present(outcome, from: shareAnchor)").count - 1, directCount, path)
            XCTAssertTrue(view.contains("SharePresentationAnchorView(anchor: shareAnchor)"), "stable originating host: \(path)")
            if path.hasSuffix("QueueView.swift") {
                let row = try XCTUnwrap(view.range(of: "private struct UpNextClipRow: View"))
                let body = String(view[row.upperBound...])
                let anchor = try XCTUnwrap(body.range(of: "SharePresentationAnchorView(anchor: shareAnchor)"))
                let menu = try XCTUnwrap(body.range(of: ".contextMenu {"))
                XCTAssertLessThan(anchor.lowerBound, menu.lowerBound, "anchor belongs to stable row content, not the context menu label")
            }
            if directCount != 3 || path.hasSuffix("NowPlayingBar.swift") {
                XCTAssertTrue(view.contains("episodeLink:") && view.contains("from: shareAnchor"), "clip UI bridge: \(path)")
            }
        }
        let bridge = try source("YourPods/YourPods/Services/ShareLinkBuilder.swift")
        XCTAssertTrue(bridge.contains("SharePresenter.present(outcome, from: anchor)"), "clip bridge carries the origin past async item creation")
    }
}
#endif

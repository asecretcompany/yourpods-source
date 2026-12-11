#if os(iOS)
import SwiftUI
import UIKit
import os

/// Puts a long press on the Home tab's button, which opens All Screens.
///
/// SwiftUI's `TabView` has no API for a press on a tab item, so this finds the `UITabBar` UIKit draws for it and adds a
/// `UILongPressGestureRecognizer`. Which button was pressed comes from `TabBarHitLocator`, over the bar's `UIControl`s grouped
/// by the layer that draws them, read when the finger lands: by the time the press is long enough to begin, iOS has grown the
/// pressed button in one layer, and the layers no longer pair up (seen on a simulator, 2026-11-08). Only a press that landed on
/// Home begins. The bar's own press-and-drag selection keeps running beside it.
///
/// The tab bar is rebuilt whenever the tab style changes (`ContentView` keys the `TabView` on it), so `installKey` changes with
/// it and the press is installed again on the new bar. Anything this can't find leaves the bar exactly as UIKit made it.
struct TabBarLongPressInstaller: UIViewRepresentable {
    /// Home's position in the tabs as drawn, or nil when Home is not in the tab bar.
    let homeIndex: Int?
    /// Changes whenever the tab bar may have been rebuilt.
    let installKey: String
    let onLongPressHome: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> InstallerView {
        let view = InstallerView()
        view.coordinator = context.coordinator
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: InstallerView, context: Context) {
        context.coordinator.homeIndex = homeIndex
        context.coordinator.onLongPressHome = onLongPressHome
        context.coordinator.install(from: view, attempt: 0)
    }

    /// A zero-size view whose only job is to know its window.
    final class InstallerView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            coordinator?.install(from: self, attempt: 0)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var homeIndex: Int?
        var onLongPressHome: () -> Void = {}
        private weak var bar: UITabBar?
        private var press: UILongPressGestureRecognizer?
        /// The item the current touch landed on, read before any press animation moves the buttons.
        private var landedIndex: Int?
        private static let logger = Logger(subsystem: "com.yourpods", category: "navigation")
        private static let homeHint = String(localized: "allScreens.homeHint", defaultValue: "Double-tap and hold to see all screens.",
                                             comment: "VoiceOver hint on the Home tab. Double-tap and hold is VoiceOver's touch-and-hold, which opens the All Screens sheet.")

        func install(from view: UIView, attempt: Int) {
            guard let window = view.window else { return }   // `didMoveToWindow` calls again once there is one
            guard let bar = Self.tabBarController(in: window.rootViewController)?.tabBar else {
                // A rebuilt `TabView` hands over its controller a turn later.
                guard attempt < 5 else {
                    Self.logger.debug("Tab bar long press: no tab bar found, nothing installed")
                    return
                }
                Task { @MainActor [weak self, weak view] in
                    guard let view else { return }
                    self?.install(from: view, attempt: attempt + 1)
                }
                return
            }
            if bar !== self.bar {
                if let press { press.view?.removeGestureRecognizer(press) }
                let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
                press.delegate = self
                bar.addGestureRecognizer(press)
                self.bar = bar
                self.press = press
            }
            // The tab button is not an accessibility element of its own, so a custom action can't attach to it. VoiceOver's
            // double-tap-and-hold passes through to the long press; the hint on the Home item says so.
            for (index, item) in (bar.items ?? []).enumerated() {
                if index == homeIndex {
                    item.accessibilityHint = Self.homeHint
                } else if item.accessibilityHint == Self.homeHint {
                    item.accessibilityHint = nil   // Home moved: take the hint off the item it left
                }
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            landedIndex = bar.flatMap { bar in Self.index(of: touch.location(in: bar), in: bar) }
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let homeIndex, let landedIndex else { return false }
            return landedIndex == homeIndex
        }

        /// The item under `point`, or nil (logged with what the bar held) when no layer of buttons maps it to one item.
        private static func index(of point: CGPoint, in bar: UITabBar) -> Int? {
            let itemCount = bar.items?.count ?? 0
            let layers = Dictionary(grouping: controls(in: bar), by: { $0.superview.map(ObjectIdentifier.init) })
                .values.map { $0.map { $0.convert($0.bounds, to: bar) } }
            let index = TabBarHitLocator.index(at: point, buttonLayers: layers, itemCount: itemCount,
                                               rightToLeft: bar.effectiveUserInterfaceLayoutDirection == .rightToLeft)
            if index == nil {
                let shapes = layers.map { $0.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } }
                logger.debug("Tab bar long press: the press matched no single tab (\(itemCount) items, layers \(shapes, privacy: .public))")
            }
            return index
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        @objc private func pressed(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began else { return }
            Self.logger.notice("⟦allScreens⟧ long press on Home")
            onLongPressHome()
        }

        private static func controls(in view: UIView) -> [UIView] {
            view.subviews.flatMap { ($0 is UIControl ? [$0] : []) + controls(in: $0) }
        }

        private static func tabBarController(in controller: UIViewController?) -> UITabBarController? {
            guard let controller else { return nil }
            if let tabs = controller as? UITabBarController { return tabs }
            for child in controller.children {
                if let tabs = tabBarController(in: child) { return tabs }
            }
            return nil
        }
    }
}
#endif

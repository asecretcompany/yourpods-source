import SwiftUI

// MARK: - Cross-Platform View Extensions

/// Provides macOS-safe versions of iOS-only modifiers.
/// Platform-specific modifiers let views share code without #if os() at every call site.

extension View {
    /// Adds a localized Mac help tag while preserving specific accessibility hints on iOS.
    @ViewBuilder
    func macTooltip(_ key: LocalizedStringKey) -> some View {
        #if os(macOS)
        self.help(key)
        #else
        self
        #endif
    }

    /// Keeps already-localized and runtime strings verbatim, matching SwiftUI's help overloads.
    @_disfavoredOverload
    @ViewBuilder
    func macTooltip<S: StringProtocol>(_ text: S) -> some View {
        #if os(macOS)
        self.help(text)
        #else
        self
        #endif
    }

    /// Lets a finger on a Mac touch display hit a small control a little outside what's drawn, without
    /// moving or resizing anything (HIG › Gestures › macOS: make tap targets bigger, not the controls).
    /// Apply it to a button's label, not the button, so the larger shape is the button's own. Keep
    /// `horizontal` at or under half the gap to the neighbouring control, or a near miss lands on it.
    /// No-op off the Mac: iOS sizes its targets for touch already.
    @ViewBuilder
    func macTouchTarget(horizontal: CGFloat = 5, vertical: CGFloat = 10) -> some View {
        #if os(macOS)
        self
            .padding(.horizontal, horizontal)
            .padding(.vertical, vertical)
            .contentShape(Rectangle())
            .padding(.horizontal, -horizontal)
            .padding(.vertical, -vertical)
        #else
        self
        #endif
    }

    /// Cross-platform wrapper for `.navigationBarTitleDisplayMode(.inline)`.
    /// No-op on macOS; applies `.inline` on iOS.
    @ViewBuilder
    func inlineNavigationBarTitle() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    /// A pull-down menu button with no bezel on the Mac, where a menu with an icon label draws one; unchanged elsewhere. Shared by the
    /// clip queue menu and the Translate bar's options menu.
    @ViewBuilder
    func pullDownOnMac() -> some View {
        #if os(macOS)
        self.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        #else
        self
        #endif
    }

    /// Keep one native tab container. The system owns the accessible sidebar toggle and
    /// remembers its manual placement within the scene, independently of our width policy.
    @ViewBuilder
    func adaptiveSidebarTabStyle() -> some View {
        #if os(iOS)
        if #available(iOS 27.0, *) {
            self.tabViewStyle(.sidebarAdaptable)
                .defaultAdaptableTabBarPlacement(.sidebar)
                .defaultTabBarPlacement(.sidebar)
        } else {
            self.tabViewStyle(.sidebarAdaptable)
                .defaultAdaptableTabBarPlacement(.sidebar)
        }
        #else
        self.tabViewStyle(.sidebarAdaptable)
        #endif
    }

}

/// Which platform this build runs on, for rules that differ.
enum DevicePlatform: Sendable {
    case iOS, macOS
    static var current: DevicePlatform {
        #if os(iOS)
        .iOS
        #else
        .macOS
        #endif
    }
}

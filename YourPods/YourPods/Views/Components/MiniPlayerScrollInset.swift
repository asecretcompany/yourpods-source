import SwiftUI

/// The bottom space a scroll view reserves so its last row can be scrolled
/// clear of the floating mini player.
///
/// ## Why this is not `ContentView`'s job
///
/// `ContentView` draws the bar as a bottom `safeAreaInset` on the tab's content
/// (see `tabContentRoot(for:)`), which is what puts it above the tab bar and
/// what keeps it on screen through a push. An earlier build recorded that scrollable
/// content "inherits the same inset" from that placement. It does not: the
/// inset is applied *outside* a `NavigationStack`, and a `NavigationStack` does
/// not carry it down to the scroll views inside it. Every list in the app has
/// stranded its last row behind the bar since then — `HomeView` was the
/// only screen that looked right, and only because it happened to keep a
/// hand-rolled 100pt bottom pad from before.
///
/// Four placements were measured on an iPhone 17 (iOS 26.5) with an isolated
/// probe before settling here; the three that were rejected are recorded in
/// `MiniPlayerScrollInsetGuardTests`, because each looks correct in source and
/// fails only on screen.
///
/// ## The rule
///
/// Apply ``SwiftUI/View/miniPlayerScrollInset()`` to a screen's **vertical**
/// scroll container — the `List`, `ScrollView` or `Form` itself, not an
/// enclosing `VStack` and never a `ScrollView(.horizontal)`. On a horizontal
/// row this adds the bar's height as dead space *below* its content instead of
/// moving anything clear, which is exactly what ruled out applying it once at
/// the tab root.
enum MiniPlayerInset {

    /// The space owed to the bar.
    ///
    /// Zero when nothing is playing: the bar is not drawn, so reserving for it
    /// would leave a gap under the last row. The height is measured rather than
    /// constant because the bar is 97pt normally and 107pt with a
    /// Chapters/Transcript row — an earlier hand-computed `90` was wrong by
    /// 17pt against the taller shape, and no single literal is right for both.
    static func reserved(barHeight: CGFloat, isPlaying: Bool) -> CGFloat {
        guard isPlaying else { return 0 }
        return max(0, barHeight)
    }
}

// MARK: - Environment

private struct MiniPlayerHeightKey: EnvironmentKey {
    /// Zero, so a screen rendered outside `ContentView` — a preview, or a
    /// sheet's own hierarchy — reserves nothing rather than trapping or
    /// guessing. A defaulted key, so a hierarchy that never injects it can't
    /// trap.
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    /// The mini player's measured height, or 0 when it is not on screen.
    /// Written once by `ContentView`; read by ``MiniPlayerScrollInsetModifier``.
    var miniPlayerHeight: CGFloat {
        get { self[MiniPlayerHeightKey.self] }
        set { self[MiniPlayerHeightKey.self] = newValue }
    }
}

// MARK: - Modifier

/// A `ViewModifier` rather than an inline `.contentMargins(...)` at each call
/// site so the environment read is scoped to this modifier's own body, and so
/// there is one place to change if the mechanism ever moves again.
struct MiniPlayerScrollInsetModifier: ViewModifier {
    @Environment(\.miniPlayerHeight) private var miniPlayerHeight

    func body(content: Content) -> some View {
        content.contentMargins(.bottom, miniPlayerHeight, for: .scrollContent)
    }
}

extension View {
    /// Reserves the mini player's height at the bottom of **this** scroll view.
    ///
    /// Belongs on the vertical scroll container itself. See ``MiniPlayerInset``
    /// for why it cannot be applied once, higher up.
    func miniPlayerScrollInset() -> some View {
        modifier(MiniPlayerScrollInsetModifier())
    }
}

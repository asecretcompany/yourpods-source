import Foundation

/// Render-time resolution from a stored nav layout to the tabs actually drawn.
///
/// Pure, and platform-free by design: the caller passes the cap. That keeps the
/// rule testable and keeps capacity out of the stored array, where it would
/// propagate to devices with no such limit.
enum NavLayout {

    /// A compact container shows five tabs. Beyond that SwiftUI creates a UIKit "More"
    /// bucket, which is not customizable, ignores the tab-style modes, and can
    /// bury the pinned Settings tab.
    static let phoneCap = 5

    /// Who the tab list is being built for. Today that is one fact: whether the
    /// account has YourPods Ultra (`UltraStore.isEnabled`).
    ///
    /// Required by every entry point and never defaulted: a forgotten context
    /// would silently hide Ultra for everyone, and the compiler listing every
    /// call site is the better guard. `NavLayout` stays a pure enum.
    struct RenderContext: Sendable, Equatable {
        let ultra: Bool
    }

    /// Whether `destination` may be drawn for this user. Only `.ultra` is
    /// conditional: it is stored, ordered and re-emitted whatever the answer, like
    /// other foreign entries, and drawn only for an Ultra account.
    ///
    /// Consulted inside `destinations(_:context:)`, not only in the view, so an
    /// entry that cannot be drawn never costs a tab slot.
    static func isRenderable(_ destination: TabDestination, in context: RenderContext) -> Bool {
        destination != .ultra || context.ultra
    }

    /// `LayoutItem` identity is (type, param), so `settings#x` and `settings#`
    /// are two distinct stored entries that both resolve to `.settings`. Without
    /// this, that renders two TabView children with the same tag — an ambiguous
    /// selection target that also burns two of the five iPhone slots. First wins,
    /// matching the reconciler's duplicate rule.
    private static func destinations(_ layout: [LayoutItem], context: RenderContext) -> [TabDestination] {
        var seen = Set<TabDestination>()
        return layout.compactMap { TabDestination(rawValue: $0.type) }
                     .filter { isRenderable($0, in: context) }
                     .filter { seen.insert($0).inserted }
    }

    /// Destinations this build can draw for this user, in layout order, ignoring
    /// visibility.
    ///
    /// Foreign entries (`playlists`, `stats`, anything a newer client added)
    /// drop out here, and so does `ultra` for an account without it — which is
    /// exactly why cap arithmetic must run over this list and not over the raw
    /// visible count.
    static func renderable(_ layout: [LayoutItem], context: RenderContext) -> [TabDestination] {
        destinations(layout, context: context)
    }

    /// Renderable, visible, in order — with the cap applied and `settings`
    /// guaranteed present.
    ///
    /// - Parameter capped: the container limit, or `nil` for a sidebar. A
    ///   non-positive value is "no room" and is handled the same as an empty
    ///   result — see the guard below — rather than being treated as an
    ///   error, so this stays a total function over any `Int`.
    static func visibleTabs(from layout: [LayoutItem], capped: Int?, context: RenderContext) -> [TabDestination] {
        let candidates = destinations(layout.filter(\.visible), context: context)

        guard let cap = capped, candidates.count > cap else {
            // Reconciliation coerces `settings` visible, so an empty result
            // should be unreachable — but an empty tab bar would be
            // unrecoverable, so fall back rather than trust it.
            return candidates.isEmpty ? [TabDestination.pinned] : candidates
        }

        // `cap` is a platform slot count, not a piece of user data — so
        // rather than requiring every future caller to prove it derived a
        // positive number (a size class, an available width…), a cap that
        // leaves no room gets the same "unrecoverable, fall back" treatment
        // as an empty candidate list a few lines up: Settings is the one tab
        // that must always render, since it's the only route back to the
        // editor. Without this, `capped: 0` would assign `shown[-1]` below
        // and `capped: -1` would trap one line earlier in `prefix(_:)`.
        guard cap > 0 else {
            return [TabDestination.pinned]
        }

        var shown = Array(candidates.prefix(cap))
        // Settings can be reordered but never lost. A layout synced in from
        // iPad or web can push it past the cap; swap it into the last slot
        // rather than drop it — it is the only route back to the editor.
        if !shown.contains(.settings) && candidates.contains(.settings) {
            shown[shown.count - 1] = .settings
        }
        return shown
    }

    /// Renderable, visible entries the cap excluded.
    ///
    /// Surfaced in the editor when the current tab bar has no room, so the state is
    /// visible and directly fixable where it was created, rather than silently
    /// dropped from the user's view of the world. These items stay enabled and
    /// keep rendering in the sidebar and on the web.
    static func overflow(from layout: [LayoutItem], capped: Int?, context: RenderContext) -> [TabDestination] {
        let all = destinations(layout.filter(\.visible), context: context)
        let shown = Set(visibleTabs(from: layout, capped: capped, context: context))
        return all.filter { !shown.contains($0) }
    }
}

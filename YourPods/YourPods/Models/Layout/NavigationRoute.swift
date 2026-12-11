import Foundation

/// How a programmatic navigation request should be honored.
///
/// Pure and separate from `NavigationState` so the rule is testable on its own
/// and every entry point demonstrably shares it.
enum NavigationRoute: Equatable {
    case switchTab(TabDestination)
    case presentModally(TabDestination)

    /// A request to a hidden destination is presented modally rather than
    /// switched to. Every entry point keeps working — Siri, deep links, the Add
    /// Podcast action — and the user's layout is respected rather than
    /// overridden by whatever code path fired.
    ///
    /// An empty `visible` means the tab bar has not published yet. Treat that as
    /// "visible": the worst case is a tab switch to a tab the user can see, and
    /// the alternative would make every early navigation modal.
    static func route(to destination: TabDestination, visible: [TabDestination]) -> NavigationRoute {
        if visible.isEmpty || visible.contains(destination) {
            return .switchTab(destination)
        }
        return .presentModally(destination)
    }
}

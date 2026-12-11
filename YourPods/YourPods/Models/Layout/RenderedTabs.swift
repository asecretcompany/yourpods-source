// YourPods/YourPods/Models/Layout/RenderedTabs.swift
import Foundation

/// The tabs `ContentView` draws on this platform, and how their labels read.
///
/// iOS projects the stored layout into the current container's capacity. The Mac draws the tabs
/// as a sidebar and opens Settings in its own window with ⌘,, so it leaves
/// Settings out **while drawing, never in the stored layout**. The layout syncs, and dropping
/// Settings from it would remove the iPhone's Settings tab.
enum RenderedTabs {
    /// Keep an enabled overflow selection visible during a container resize without
    /// changing the synced layout. Settings retains its protected slot.
    static func forIOS(from layout: [LayoutItem], context: NavLayout.RenderContext,
                       presentation: NavigationPresentation, selection: TabDestination) -> [TabDestination] {
        var shown = NavLayout.visibleTabs(from: layout, capped: presentation.capacity, context: context)
        guard presentation.capacity != nil, !shown.contains(selection),
              NavLayout.visibleTabs(from: layout, capped: nil, context: context).contains(selection),
              let replacement = shown.lastIndex(where: { $0 != .settings }) else { return shown }
        shown[replacement] = selection
        return shown
    }

    /// Launch selection considers every enabled destination, before container capacity.
    static func initialDestinations(from layout: [LayoutItem], context: NavLayout.RenderContext) -> [TabDestination] {
        let visible = NavLayout.visibleTabs(from: layout, capped: nil, context: context)
        #if os(iOS)
        return visible
        #else
        return macSidebar(from: visible)
        #endif
    }

    static func labelMode(_ stored: TabBarDisplayMode, presentation: NavigationPresentation) -> TabBarDisplayMode {
        #if os(iOS)
        return presentation == .sidebar ? .textAndIcon : stored
        #else
        return macLabelMode
        #endif
    }

    /// The Mac's sidebar: the visible tabs without Settings, or Home when nothing else is left.
    static func macSidebar(from visible: [TabDestination]) -> [TabDestination] {
        let shown = visible.filter { $0 != .settings }
        return shown.isEmpty ? [.home] : shown
    }

    /// The Mac's sidebar always shows an icon and a title. The tab bar style is an iPhone-local
    /// setting (never synced); the Mac ignores it.
    static let macLabelMode: TabBarDisplayMode = .textAndIcon

}

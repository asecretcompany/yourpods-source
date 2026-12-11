import Foundation

/// The list a long press on the Home tab opens: the same screens as the web's sidebar.
enum AllScreens {
    /// Every screen the user has switched on that this build can draw, in their order, with no tab bar cap.
    ///
    /// The tab bar draws the first five of these (`NavLayout.visibleTabs(capped:)`); the rest are reachable only from here on
    /// an iPhone, as the web's phone layout puts them under "More". This never writes the layout: the order and the switches
    /// stay the synced `navItems` the editor owns.
    static func destinations(layout: [LayoutItem], context: NavLayout.RenderContext) -> [TabDestination] {
        NavLayout.visibleTabs(from: layout, capped: nil, context: context)
    }
}

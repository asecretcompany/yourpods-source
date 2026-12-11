import SwiftUI

/// Pure resolution from a stored layout to what Home actually draws.
///
/// Separate from the view so it is testable without a hierarchy, and so the
/// render-skip rule has one home.
enum HomeSectionResolver {

    /// Visible entries this build can render for this account, in the user's order.
    ///
    /// Foreign types (`upNext`, `allEpisodes`, anything a newer client added)
    /// are dropped *here*, at render time — never from the stored array. So is
    /// `ultraAllowance` for an account without Ultra (`HomeSectionType.isRenderable`,
    /// The sync contract): it stays stored and visible, and is not drawn. There is
    /// no default `context`: a forgotten one would hide the section for everyone.
    static func sections(from layout: [LayoutItem], context: NavLayout.RenderContext) -> [LayoutItem] {
        layout.filter { item in
            guard item.visible, let type = HomeSectionType.renderable(item) else { return false }
            return HomeSectionType.isRenderable(type, in: context)
        }
    }

    /// The episode source and heading for a `filter` or `group` section, or
    /// `nil` for every other type — including a group whose UUID does not
    /// resolve, which renders nothing at all rather than an empty state under a
    /// blank heading.
    static func sourceAndTitle(for item: LayoutItem,
                               groupNames: [String: String]) -> (HomeEpisodeSource, String)? {
        switch HomeSectionType.renderable(item) {
        case .filter:
            guard let filter = HomeSectionType.libraryFilter(forParam: item.param) else { return nil }
            // Reuse the Library's own localized name so the two screens cannot
            // disagree about what a filter is called.
            return (.filter(filter), filter.displayName)
        case .group:
            guard let name = groupNames[item.param] else { return nil }
            return (.group(id: item.param), name)
        default:
            return nil
        }
    }
}

/// Instantiates one section. Deliberately thin: it reads `item` and nothing
/// else, so the `switch` does not pull every section's `@Observable` reads into
/// a single tracked scope.
struct HomeSectionView: View {
    let item: LayoutItem
    let groupNames: [String: String]

    var body: some View {
        switch HomeSectionType.renderable(item) {
        case .recentlyUpdated:
            RecentlyUpdatedSection()
        case .nowPlaying:
            NowPlayingSection()
        case .quickActions:
            QuickActionsSection()
        case .ultraAllowance:
            UltraHomeAllowanceSection()
        case .filter, .group:
            if let (source, title) = HomeSectionResolver.sourceAndTitle(for: item, groupNames: groupNames) {
                EpisodePreviewSection(source: source, title: title)
            }
        case nil:
            // Render-skip. The entry stays in the array untouched.
            EmptyView()
        }
    }
}

import Foundation

/// How a podcast's episode list is ordered on its detail screen.
///
/// Per-podcast, because the right answer is a property of the show rather than
/// of the user. A news podcast is read newest-first; a serial like "The History
/// of Rome" is meant to be heard from episode 1, and newest-first opens it on
/// the end of the story.
///
/// The raw values are the wire values pushed under the `episodeSort` key in a
/// podcast's synced settings. Changing one is a wire break, not a rename.
enum EpisodeSortOrder: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Most recent first. What every screen did before this existed.
    case newestFirst
    /// Oldest first — the exact inverse of `newestFirst`.
    case oldestFirst
    /// Season then episode number, ascending. Untagged episodes sort last.
    case seasonEpisode
    /// Unplayed ahead of played; newest-first within each group.
    case unplayedFirst

    var id: String { rawValue }

    /// What a podcast with no stored preference uses.
    ///
    /// Deliberately the pre-existing behaviour: an upgrade must not silently
    /// reorder every library in the app.
    static let `default`: EpisodeSortOrder = .newestFirst

    var title: LocalizedStringResource {
        switch self {
        case .newestFirst:
            return LocalizedStringResource(
                "episodeSort.newestFirst",
                defaultValue: "Newest First",
                comment: "Episode sort option: most recently published episode at the top.")
        case .oldestFirst:
            return LocalizedStringResource(
                "episodeSort.oldestFirst",
                defaultValue: "Oldest First",
                comment: "Episode sort option: earliest published episode at the top, for shows meant to be heard in order.")
        case .seasonEpisode:
            return LocalizedStringResource(
                "episodeSort.seasonEpisode",
                defaultValue: "Season & Episode",
                comment: "Episode sort option: ordered by season number then episode number, ascending. 'Season' is the noun for a run of episodes, not a time of year.")
        case .unplayedFirst:
            return LocalizedStringResource(
                "episodeSort.unplayedFirst",
                defaultValue: "Unplayed First",
                comment: "Episode sort option: episodes the user has not listened to are grouped above ones they have.")
        }
    }

    var systemImage: String {
        switch self {
        case .newestFirst:   return "arrow.down"
        case .oldestFirst:   return "arrow.up"
        case .seasonEpisode: return "list.number"
        case .unplayedFirst: return "circle"
        }
    }
}

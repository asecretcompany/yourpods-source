import SwiftUI

/// The "Show Settings" route: how a tip opens the settings sheet of a show the listener follows.
enum PodcastSettingsRoute {
    /// The followed show whose feed URL is `feedURL`, or nil when `feedURL` is nil or empty, nobody follows it, or the show
    /// is being unfollowed. A show that was just unfollowed can linger in `subscriptions` for a moment, deleted but not yet
    /// saved or already detached, and its sheet would read a model that is going away, so such a model never matches (and
    /// its URL is never read: liveness is checked first).
    /// Matches on `Podcast.url`, as `PlayerManager` does for a queue item.
    static func followedPodcast(feedURL: String?, in subscriptions: [Podcast]) -> Podcast? {
        guard let feedURL, !feedURL.isEmpty else { return nil }
        return subscriptions.first { $0.modelContext != nil && !$0.isDeleted && $0.url == feedURL }
    }
}

extension View {
    /// Presents `PodcastSettingsSheet` for the show in `item`, and clears `item` when the sheet closes. Hands the sheet the
    /// same environment `PodcastDetailView`'s settings sheet gets, read from the presenting view's own environment: a
    /// macOS sheet is a window that inherits nothing.
    func podcastSettingsSheet(item: Binding<Podcast?>) -> some View {
        modifier(PodcastSettingsSheetPresenter(item: item))
    }
}

private struct PodcastSettingsSheetPresenter: ViewModifier {
    @Binding var item: Podcast?
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.savedListLibrary) private var savedListLibrary
    // Optional on purpose, as in `PodcastSettingsSheet`: a missing object read as a non-optional traps.
    @Environment(SettingsManager.self) private var settings: SettingsManager?

    func body(content: Content) -> some View {
        content.sheet(item: $item) { podcast in
            PodcastSettingsSheet(podcast: podcast)
                // A macOS sheet inherits nothing: the Ultra section of the sheet reads the store's flag, and the
                // Archive on Complete switch reads the global default.
                .environment(\.ultraStore, ultraStore)
                .environment(\.savedListLibrary, savedListLibrary)
                .environment(settings)
        }
    }
}

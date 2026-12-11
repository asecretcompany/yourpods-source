import Foundation

/// A tab bar destination, identified by name rather than by position.
///
/// Tab identity was a positional `Int` matched to `.tag(0…4)`, hardcoded in
/// `NavigationState`, `SiriIntentHandler` and two test files. Once tabs can be
/// hidden or reordered those integers point at the wrong screen and fail
/// silently — no crash, no warning, just the wrong tab. Changing the type is
/// what makes the compiler enumerate every site.
///
/// The raw values are the `type` strings in the synced `navItems` array and are
/// shared with web. Changing one is a wire break, not a rename.
enum TabDestination: String, Codable, CaseIterable, Identifiable {
    // Shipped today, in today's order.
    case home
    case library
    case upNext
    case addPodcasts
    case settings
    // Available to enable; each already has a backing view reachable elsewhere.
    case notes
    case downloads
    case history
    case player
    case favorites
    // A YourPods Ultra account's page. Stored, ordered and synced for
    // everyone, but drawn only where `NavLayout.isRenderable(_:in:)` allows it.
    case ultra
    // The listener's saved playlists. Unlike `ultra` it is drawn for every account, and its
    // wire string is `lists`: never `playlists`, which is the retired add-on's web-only entry.
    case lists

    var id: String { rawValue }

    /// `settings` can be reordered but never hidden: a user without it has no
    /// way back to the editor that hid it.
    static let pinned: TabDestination = .settings

    /// Map the stored `defaultStartPage` vocabulary onto a destination.
    ///
    /// `defaultStartPage` keeps its own local spelling (`home`/`library`/`upnext`)
    /// and its existing web wire translation, both of which already sync. This
    /// is a read-side mapping only — nothing about the stored value changes.
    static func forStartPage(_ startPage: String) -> TabDestination {
        switch startPage {
        case "library": return .library
        case "upnext":  return .upNext
        default:        return .home
        }
    }

    /// The tab to open on launch, given the user's start page and what is visible.
    ///
    /// A start page the user has since hidden falls back to the first visible
    /// tab rather than selecting a tag no `TabView` child carries.
    static func resolvedStartTab(startPage: String, visible: [TabDestination]) -> TabDestination {
        let preferred = forStartPage(startPage)
        if visible.contains(preferred) { return preferred }
        return visible.first ?? pinned
    }

    /// `LocalizedStringResource`, not `String`: a `String` literal at a call
    /// site binds the non-localizing overload, which is how Home's Quick Action
    /// titles once shipped in English to every locale.
    var title: LocalizedStringResource {
        switch self {
        case .home:
            return LocalizedStringResource("tab.home", defaultValue: "Home",
                comment: "Tab bar item for the app's home screen. Keep it very short — it sits under a small icon.")
        case .library:
            return LocalizedStringResource("tab.library", defaultValue: "Library",
                comment: "Tab bar item for the user's own subscribed podcasts. Keep it very short — it sits under a small icon.")
        case .upNext:
            return LocalizedStringResource("tab.upNext", defaultValue: "Up Next",
                comment: "Tab bar item for the playback queue — what plays after the current episode. Keep it very short.")
        case .addPodcasts:
            return LocalizedStringResource("tab.addPodcasts", defaultValue: "Add Podcasts",
                comment: "Tab bar item for searching and subscribing to new shows. Keep it very short.")
        case .settings:
            return LocalizedStringResource("tab.settings", defaultValue: "Settings",
                comment: "Tab bar item for app settings. Keep it very short.")
        case .notes:
            return LocalizedStringResource("tab.notes", defaultValue: "Notes",
                comment: "Tab bar item for the user's saved notes and highlights on episodes. Keep it very short.")
        case .downloads:
            return LocalizedStringResource("tab.downloads", defaultValue: "Downloads",
                comment: "Tab bar item for episodes saved to the device for offline listening. Keep it very short.")
        case .history:
            return LocalizedStringResource("tab.history", defaultValue: "History",
                comment: "Tab bar item for a list of episodes the user has already listened to. Keep it very short.")
        case .player:
            return LocalizedStringResource("tab.player", defaultValue: "Player",
                comment: "Tab bar item that opens the full-screen playback screen. Keep it very short.")
        case .favorites:
            return LocalizedStringResource("tab.favorites", defaultValue: "Favorites",
                comment: "Tab bar item for episodes the user has starred to save for later. A hand-curated list, not a recommendation or a 'most played' list. Keep it very short — it sits under a small icon.")
        case .ultra:
            return LocalizedStringResource("tab.ultra", defaultValue: "Ultra",
                comment: "Tab bar item for YourPods Ultra, the add-on that turns an episode into a transcript, chapters, a summary and best moments. 'Ultra' is a product name and is never translated. Keep it very short — it sits under a small icon.")
        case .lists:
            // The key the Playlists screen's own title already uses, so the tab and the screen read the same in every language.
            return LocalizedStringResource("Playlists",
                comment: "Tab bar item for the listener's saved playlists: named lists of episodes, topics and moments they keep and play. Not the Up Next queue and not a podcast Group. Use the word the language's music apps use for a playlist. Keep it very short — it sits under a small icon.")
        }
    }

    var systemImage: String {
        switch self {
        case .home:        return "house.fill"
        case .library:     return "books.vertical.fill"
        case .upNext:      return "list.bullet"
        case .addPodcasts: return "plus.circle"
        case .settings:    return "gear"
        case .notes:       return "note.text"
        case .downloads:   return "arrow.down.circle"
        case .history:     return "clock.arrow.circlepath"
        case .player:      return "play.circle"
        case .favorites:   return "star.fill"
        case .ultra:       return "sparkles"
        case .lists:       return "music.note.list"
        }
    }

    /// True when the destination does not own a `NavigationStack` and needs one
    /// supplied by whoever presents it. Consulted by both presenters — the
    /// `TabView` child and the modal sheet for a hidden destination. The sheet
    /// used to supply one unconditionally, which gave every stack-owning
    /// destination two stacked navigation bars.
    ///
    /// `HomeView`, `LibraryView`, `QueueView`, `PodcastSearchView`, `SettingsView`
    /// and `PlayerView` all wrap their own body in `NavigationStack` already —
    /// wrapping again here would nest a stack inside a stack and break the back
    /// button. `NotesView`, `DownloadsView` and `HistoryView` do not: today they
    /// are reached by pushing onto an existing stack (Library / Settings rows),
    /// so as a bare tab root they need one supplied.
    var needsNavigationStack: Bool {
        switch self {
        case .home, .library, .upNext, .addPodcasts, .settings, .player:
            return false
        case .notes, .downloads, .history, .favorites, .ultra, .lists:
            return true
        }
    }
}

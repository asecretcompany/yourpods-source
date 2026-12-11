import Foundation

/// Which lens the Library presents. Podcasts (the classic list) is the default;
/// Episodes is a flat, filterable cross-show list. Persisted by SettingsManager.
enum LibraryLens: String, CaseIterable {
    case podcasts
    case episodes
}

/// How the Episode lens arranges its flat list. Persisted by SettingsManager.
enum EpisodeArrangement: String, CaseIterable {
    case newest   // one flat list, pubDate descending
    case byDate   // Today / This Week / Earlier sections
    case byShow   // one section per podcast

    var displayName: String {
        switch self {
        case .newest: return String(localized: "library.arrange.newest", defaultValue: "Newest First", comment: "Library Episodes 'Arrange By' picker option: one flat list, newest episode first.")
        case .byDate: return String(localized: "library.arrange.byDate", defaultValue: "By Date", comment: "Library Episodes 'Arrange By' picker option: episodes grouped under Today / This Week / Earlier headers.")
        case .byShow: return String(localized: "library.arrange.byShow", defaultValue: "By Show", comment: "Library Episodes 'Arrange By' picker option: episodes grouped under one header per podcast. 'Show' means the podcast (the series); use the same word as for 'podcast' elsewhere.")
        }
    }
}

/// A user-assignable episode swipe action. Maps onto the existing `EpisodeMenuAction`
/// so swipes and the row "…" menu share one action pipeline.
enum EpisodeSwipeAction: String, CaseIterable {
    case addToQueue
    case playNext
    case markPlayed
    case hide
    case playNow
    case favorite

    /// The menu action this swipe triggers. `markPlayed`/`hide` toggle based on the
    /// episode's current state inside each call site's handler (unchanged semantics).
    var menuAction: EpisodeMenuAction {
        switch self {
        case .addToQueue: return .addToQueue
        case .playNext:   return .playNext
        case .markPlayed: return .markPlayed
        case .hide:       return .hide
        case .playNow:    return .play
        case .favorite:   return .favorite
        }
    }

    var displayName: String {
        switch self {
        case .addToQueue: return String(localized: "episode.swipe.addToQueue", defaultValue: "Add to Queue", comment: "Name of the swipe action that appends an episode to the end of the Up Next queue, shown in the settings picker where the user assigns swipe actions and on the swipe button. A verb the user performs.")
        case .playNext:   return String(localized: "episode.swipe.playNext", defaultValue: "Play Next", comment: "Name of the swipe action that moves an episode to the top of the Up Next queue, shown in the swipe-action settings picker and on the swipe button. It does not start playback.")
        case .markPlayed: return String(localized: "episode.swipe.markPlayed", defaultValue: "Mark as Played", comment: "Name of the swipe action that marks an episode as fully listened to, shown in the swipe-action settings picker and on the swipe button. 'Played' means listened-to.")
        case .hide:       return String(localized: "episode.swipe.hide", defaultValue: "Hide", comment: "Name of the swipe action that hides an episode from the app's lists (it can be brought back), shown in the swipe-action settings picker and on the swipe button. The VERB; not 'delete'.")
        case .playNow:    return String(localized: "episode.swipe.playNow", defaultValue: "Play Now", comment: "Name of the swipe action that starts playing the episode immediately, shown in the swipe-action settings picker and on the swipe button.")
        case .favorite:
            return String(localized: "episode.swipe.favorite",
                          defaultValue: "Favorite",
                          comment: "Name of the swipe action that stars an episode, shown in the settings picker where the user assigns swipe actions. A verb the user performs, not a state.")
        }
    }

    var systemImage: String {
        switch self {
        case .addToQueue: return "text.append"
        case .playNext:   return "text.insert"
        case .markPlayed: return "checkmark.circle"
        case .hide:       return "eye.slash"
        case .playNow:    return "play.fill"
        case .favorite:   return "star.fill"
        }
    }
}

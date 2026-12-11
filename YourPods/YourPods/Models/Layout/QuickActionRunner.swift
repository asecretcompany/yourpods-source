import Foundation

/// What tapping a Quick Action does.
///
/// A value rather than a closure so the branching — which depends on playback
/// state — is testable without standing up a player, and so a missing case is a
/// compile error rather than a button that silently does nothing.
enum QuickActionEffect: Equatable {
    case none
    case refreshAndSync
    case navigate(TabDestination)
    case togglePlayPause
    case playTopOfQueue
    case shuffleQueue
    case presentSleepTimer
    case presentImport
    case presentListeningStats
}

enum QuickActionRunner {
    /// Deliberately does NOT take `isPlaying`. `.resume` resolves to
    /// `.togglePlayPause`, and the toggle reads playback state live at the
    /// moment it runs — a snapshot taken here would be one render stale, and a
    /// parameter that changes nothing invites a future reader to branch on it.
    static func effect(for action: QuickActionType,
                       hasCurrentEpisode: Bool,
                       queueCount: Int) -> QuickActionEffect {
        switch action {
        case .refreshSync:    return .refreshAndSync
        case .addPodcast:     return .navigate(.addPodcasts)
        case .search:         return .navigate(.addPodcasts)
        case .notes:          return .navigate(.notes)
        case .downloads:      return .navigate(.downloads)
        case .history:        return .navigate(.history)
        case .importOPML:     return .presentImport
        case .listeningStats: return .presentListeningStats
        case .sleepTimer:     return .presentSleepTimer
        case .resume:
            // With something loaded this is play/pause. With nothing loaded but
            // a queue behind it, "Resume" means start the queue — doing nothing
            // would read as a broken button.
            if hasCurrentEpisode { return .togglePlayPause }
            return queueCount > 0 ? .playTopOfQueue : .none
        case .shuffleUpNext:
            // A one-item queue has no meaningful shuffle; `.none` keeps that an
            // explicit outcome rather than a no-op the user cannot explain.
            return queueCount > 1 ? .shuffleQueue : .none
        }
    }
}

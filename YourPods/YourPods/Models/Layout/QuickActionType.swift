import Foundation

/// The Quick Action buttons available on Home.
///
/// The two defaults — `refreshSync` and `addPodcast` — reproduce today's Home
/// exactly. Everything else is reachable elsewhere in the app already and is
/// offered here as a shortcut, except `resume` and `shuffleUpNext`, which are new.
enum QuickActionType: String, CaseIterable, Identifiable {
    case refreshSync
    case addPodcast
    case search
    case importOPML
    case resume
    case sleepTimer
    case shuffleUpNext
    case notes
    case downloads
    case history
    case listeningStats

    var id: String { rawValue }

    /// Shipped on by default — today's two buttons, in today's order.
    static let defaultsOn: Set<QuickActionType> = [.refreshSync, .addPodcast]

    var icon: String {
        switch self {
        case .refreshSync:    return "arrow.triangle.2.circlepath"
        case .addPodcast:     return "plus.circle"
        case .search:         return "magnifyingglass"
        case .importOPML:     return "square.and.arrow.down"
        case .resume:         return "play.circle"
        case .sleepTimer:     return "moon.zzz"
        case .shuffleUpNext:  return "shuffle"
        case .notes:          return "note.text"
        case .downloads:      return "arrow.down.circle"
        case .history:        return "clock.arrow.circlepath"
        case .listeningStats: return "chart.bar"
        }
    }

    /// `LocalizedStringResource`, not `String` — see `QuickActionButton.title`.
    /// A `String` here would bind the non-localizing overload at every call site.
    var title: LocalizedStringResource {
        switch self {
        case .refreshSync:
            return LocalizedStringResource("quickAction.refreshSync", defaultValue: "Refresh & Sync",
                comment: "Home screen button that checks every subscribed show for new episodes and syncs with the server. Keep it short — it sits on a small card.")
        case .addPodcast:
            return LocalizedStringResource("quickAction.addPodcast", defaultValue: "Add Podcast",
                comment: "Home screen button that opens the screen for finding and following a new show. Keep it short.")
        case .search:
            return LocalizedStringResource("quickAction.search", defaultValue: "Search",
                comment: "Home screen button that opens podcast search. Keep it short.")
        case .importOPML:
            return LocalizedStringResource("quickAction.importOPML", defaultValue: "Import",
                comment: "Home screen button that imports a subscription list from another podcast app. OPML is the file format; do not translate the format name if you mention it. Keep it short.")
        case .resume:
            return LocalizedStringResource("quickAction.resume", defaultValue: "Resume",
                comment: "Home screen button that continues playing where the user left off. Keep it short.")
        case .sleepTimer:
            return LocalizedStringResource("quickAction.sleepTimer", defaultValue: "Sleep Timer",
                comment: "Home screen button that opens the timer which stops playback after a chosen time. Keep it short.")
        case .shuffleUpNext:
            return LocalizedStringResource("quickAction.shuffleUpNext", defaultValue: "Shuffle",
                comment: "Home screen button that randomises the order of the playback queue. Keep it short.")
        case .notes:
            return LocalizedStringResource("quickAction.notes", defaultValue: "Notes",
                comment: "Home screen button that opens the user's saved notes and highlights. Keep it short.")
        case .downloads:
            return LocalizedStringResource("quickAction.downloads", defaultValue: "Downloads",
                comment: "Home screen button that opens episodes saved to the device. Keep it short.")
        case .history:
            return LocalizedStringResource("quickAction.history", defaultValue: "History",
                comment: "Home screen button that opens the list of episodes already listened to. Keep it short.")
        case .listeningStats:
            return LocalizedStringResource("quickAction.listeningStats", defaultValue: "Stats",
                comment: "Home screen button that opens listening statistics — time listened, shows played. Keep it short.")
        }
    }

    /// The actions to draw, in the user's order. Unknown entries are skipped,
    /// exactly as elsewhere.
    static func visibleActions(from layout: [LayoutItem]) -> [QuickActionType] {
        layout.filter(\.visible).compactMap { QuickActionType(rawValue: $0.type) }
    }
}

extension LayoutCatalog {
    /// Quick Actions in catalog order. Not shared with web — web has no Quick
    /// Actions concept — but it lives in the same registry so the shape and the
    /// reconciliation rules are identical to the other two arrays.
    static let quickActions: [LayoutItem] = QuickActionType.allCases.map {
        LayoutItem($0.rawValue, visible: QuickActionType.defaultsOn.contains($0))
    }
}

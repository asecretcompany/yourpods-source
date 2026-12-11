import Foundation

/// What the What's New card on Home draws: this build's highlights, the news items, both, or nothing.
/// Pure and unlogged: the card reads its inputs once per appearance or refresh and draws the result.
///
/// - The Settings › Home switch off hides the whole card, news included.
/// - Highlights follow `WhatsNewVisibility.showsHighlights` and `WhatsNewHighlights.card`. They need no open gate: the bundled
///   snapshot shows before the first refresh and with no account and News from YourPods off.
/// - News shows only while the gate is open (the store already serves none when it is closed; this checks again), through
///   `NewsVisibility`, with a repeated `id` shown once (the first).
/// - With highlights the title is "What's New"; with news alone it is "News".
struct WhatsNewCardState: Equatable {
    enum Title: Equatable { case whatsNew, news }

    struct Inputs {
        /// `SettingsManager.showWhatsNewOnHome`.
        var showOnHome: Bool
        /// `SettingsManager.whatsNewLastSeenVersion`.
        var lastSeenVersion: String?
        /// `SettingsManager.hasCompletedOnboarding`.
        var hasCompletedOnboarding: Bool
        /// This build's marketing version.
        var appVersion: String
        /// `AnnouncementStore.whatsNew`.
        var whatsNew: WhatsNewFile?
        /// `AnnouncementStore.news`.
        var news: NewsFeed?
        /// `AnnouncementFetchPolicy.mayFetch` now.
        var newsGateOpen: Bool
        /// `SettingsManager.newsDismissedIDs`.
        var dismissed: Set<String>
        var now: Date
        var platform: AnnouncementPlatform
        var accountHasUltra: Bool
    }

    /// This build's highlights, when they show.
    let highlights: WhatsNewCardContent?
    /// The news items that show, each `id` once.
    let news: [NewsCardItem]

    /// Nothing to draw.
    var isEmpty: Bool { highlights == nil && news.isEmpty }
    var title: Title { highlights == nil ? .news : .whatsNew }

    /// What happened to the card that may make it read the time again.
    enum ClockEvent: Equatable { case appeared, newsChanged, sceneBecameActive, sceneLeftActive }

    /// Whether the card reads the time again on `event`.
    static func refreshesClock(on event: ClockEvent) -> Bool {
        switch event {
        // Becoming active too: Home can stay on screen across a night in the background, and news expires by the clock.
        case .appeared, .newsChanged, .sceneBecameActive: true
        case .sceneLeftActive: false
        }
    }

    static func resolve(_ inputs: Inputs) -> WhatsNewCardState {
        guard inputs.showOnHome else { return WhatsNewCardState(highlights: nil, news: []) }
        let showsHighlights = WhatsNewVisibility.showsHighlights(currentVersion: inputs.appVersion, lastSeenVersion: inputs.lastSeenVersion,
                                                                 showOnHome: inputs.showOnHome,
                                                                 hasCompletedOnboarding: inputs.hasCompletedOnboarding)
        let highlights = showsHighlights ? inputs.whatsNew.flatMap {
            WhatsNewHighlights.card(from: $0, appVersion: inputs.appVersion, platform: inputs.platform,
                                    accountHasUltra: inputs.accountHasUltra)
        } : nil
        var news: [NewsCardItem] = []
        if inputs.newsGateOpen, let feed = inputs.news {
            var seen: Set<String> = []
            news = NewsVisibility.visibleItems(in: feed, platform: inputs.platform, appVersion: inputs.appVersion, now: inputs.now,
                                               dismissed: inputs.dismissed, accountHasUltra: inputs.accountHasUltra)
                .filter { seen.insert($0.id).inserted }
        }
        return WhatsNewCardState(highlights: highlights, news: news)
    }
}

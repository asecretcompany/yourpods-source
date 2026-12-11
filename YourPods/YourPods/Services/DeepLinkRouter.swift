import Foundation
import os

/// Provider-agnostic feed data so the router is testable without RSSService.
struct ResolvedEpisode: Equatable, Sendable {
    let guid: String; let title: String; let audioUrl: String?
    let imageUrl: String?; let durationSeconds: Int?; let description: String?; let pubDate: Date?
}
struct ResolvedPodcast: Equatable, Sendable {
    let title: String; let author: String?; let logoUrl: String?; let description: String?
}

protocol FeedResolving {
    func resolveFeed(_ feedUrl: String) async -> (podcast: ResolvedPodcast, episodes: [ResolvedEpisode])?
}

/// What the router decided to present for a deep link.
enum DeepLinkOutcome: Equatable, Sendable {
    /// `clip` is set only for a clip share whose `tEnd` was honored. `playFrom` is set for a timestamp link
    /// (`t`, no honored `tEnd`) to a library episode: the episode sheet then offers "Play from m:ss", and
    /// nothing plays until it is chosen. A link with neither keeps the plain shape.
    case knownEpisode(guid: String, clip: PlaybackClipRange? = nil, playFrom: Int? = nil)
    case previewEpisode(SharedEpisode)
    case knownPodcast(feed: String)
    case previewPodcast(SharedPodcast)
    case failed
    /// Open one of the app's own screens (`NavigationState.open(_:)`).
    case screen(DeepLinkScreen)
    /// Understood, but there is nothing to open (Ultra for an account without it): nothing is presented and no alert is raised.
    case ignored
}

/// Resolves a `SharedLink` into a presentation outcome (known library item vs. transient preview).
struct DeepLinkRouter {
    let resolver: FeedResolving
    /// Main actor: the production predicates read `PodcastManager`'s SwiftData context.
    /// `resolve` runs off main (feed fetches belong there) and awaits these.
    let isEpisodeKnown: @MainActor @Sendable (String) -> Bool   // guid → in a subscription?
    let isPodcastKnown: @MainActor @Sendable (String) -> Bool   // feed → subscribed?
    /// Whether this account has YourPods Ultra (`UltraStore.isEnabled`). Without it a `screen` link to Ultra is ignored, because the
    /// Ultra page draws nothing for an account without Ultra. Defaults to false, so a router that never opens screens needs no store.
    var isUltraEnabled: @MainActor @Sendable () -> Bool = { false }
    private var logger: Logger { Logger(subsystem: "com.yourpods", category: "share") }

    func resolve(_ link: SharedLink) async -> DeepLinkOutcome {
        switch link {
        case .episode(let feed, let guid, let audioUrl, let startSec, let endSec):
            // The web writes `url=` only for an episode with no guid, and RSSService stores that episode's guid as its audio
            // URL, so a url-only link asks the library by that URL. A link with a guid is never retried by its url. Inside this
            // `if`, `guid` is the library key: the link's guid, else its url.
            let isUrlOnly = guid == nil
            if let guid = guid ?? audioUrl, await isEpisodeKnown(guid) {
                if isUrlOnly { logger.debug("Deep link: url-only link found in the library by its enclosure") }
                // An honored clip bound travels to the library episode's sheet as a clip. Without one, a
                // timestamp travels as `playFrom` and the sheet offers "Play from m:ss".
                // `t=0` counts: it differs from Play, which resumes where the listener left off. A negative
                // `t` is no position at all, so that link behaves as one without `t`.
                let clip = endSec.map { PlaybackClipRange(startSec: max(startSec ?? 0, 0), endSec: $0) }
                let playFrom = clip == nil ? startSec.flatMap { $0 >= 0 ? $0 : nil } : nil
                return .knownEpisode(guid: guid, clip: clip, playFrom: playFrom)
            }
            guard let (podcast, episodes) = await resolver.resolveFeed(feed) else { return .failed }
            // A link names a guid OR a url, so the side it leaves out is nil. Never let that nil match an audio-less item's nil.
            guard let ep = episodes.first(where: { (guid != nil && $0.guid == guid) || (audioUrl != nil && $0.audioUrl == audioUrl) })
            else { logger.info("Deep link: episode not in feed"); return .failed }
            let shared = SharedEpisode(
                guid: ep.guid, title: ep.title, podcastTitle: podcast.title, podcastAuthor: podcast.author,
                audioUrl: ep.audioUrl ?? audioUrl ?? "", feedUrl: feed,
                artworkUrl: ep.imageUrl ?? podcast.logoUrl, durationSeconds: ep.durationSeconds,
                episodeDescription: ep.description, startSec: startSec, endSec: endSec, pubDate: ep.pubDate)
            return .previewEpisode(shared)

        case .podcast(let feed):
            if await isPodcastKnown(feed) { return .knownPodcast(feed: feed) }
            guard let (podcast, _) = await resolver.resolveFeed(feed) else { return .failed }
            return .previewPodcast(SharedPodcast(
                feedUrl: feed, title: podcast.title, author: podcast.author,
                artworkUrl: podcast.logoUrl, podcastDescription: podcast.description))

        case .screen(let screen):
            if screen == .ultra, !(await isUltraEnabled()) {
                logger.info("⟦DEEPLINK⟧ screen link to Ultra ignored: this account has no Ultra")
                return .ignored
            }
            return .screen(screen)
        }
    }
}

extension DeepLinkRouter {
    /// The router the app uses for a link or an action that opens a podcast or an episode: the feed read through `RSSFeedResolver`,
    /// and "known" decided by the library through `podcastManager`. Both `.onOpenURL` and the free example card's "About this podcast"
    /// build it here, so they cannot disagree about what the library holds.
    ///
    /// `isUltraEnabled` stays at its default (never Ultra); the two callers that resolve `screen` links, `.onOpenURL` and the What's
    /// New card's Open button, set it.
    @MainActor
    static func live(podcastManager: PodcastManager) -> sending DeepLinkRouter {
        DeepLinkRouter(
            resolver: RSSFeedResolver(),
            isEpisodeKnown: { guid in
                // Bounded predicate fetch scoped to `subscriptions`, never a
                // nested walk of every subscribed podcast's to-many
                // relationship — that faults every Episode row in the library.
                // This runs while the app is opening, and the router asks it
                // before any feed fetch, so a link to an episode the user does
                // NOT have paid the full walk. Same helper the deepLinkEpisode
                // sheet resolves with, so the two cannot disagree.
                podcastManager.isEpisodeKnown(guid: guid)
            },
            isPodcastKnown: { feed in
                podcastManager.subscriptions.contains { $0.url == feed }
            })
    }
}

/// Production adapter: bridges RSSService.fetchFeed → the router's resolved types.
struct RSSFeedResolver: FeedResolving {
    let rss: RSSService
    init(rss: RSSService = RSSService()) { self.rss = rss }
    func resolveFeed(_ feedUrl: String) async -> (podcast: ResolvedPodcast, episodes: [ResolvedEpisode])? {
        // Resolving a shared link needs the feed body — the router has nothing cached to
        // revalidate against, and a `nil` here becomes `.failed`, so the share sheet
        // never opens. Persisted validators made that reachable for any feed the library
        // had already refreshed, which is precisely the podcasts the user follows.
        await rss.invalidateValidators(for: [feedUrl])
        guard let result = try? await rss.fetchFeed(url: feedUrl) else { return nil }
        let podcast = ResolvedPodcast(title: result.podcast.title, author: result.podcast.author,
                                      logoUrl: result.podcast.logoUrl, description: result.podcast.description)
        let episodes = result.episodes.map {
            ResolvedEpisode(guid: $0.guid, title: $0.title, audioUrl: $0.audioUrl,
                            imageUrl: $0.imageUrl, durationSeconds: $0.durationSeconds,
                            description: $0.description, pubDate: $0.pubDate)
        }
        return (podcast, episodes)
    }
}

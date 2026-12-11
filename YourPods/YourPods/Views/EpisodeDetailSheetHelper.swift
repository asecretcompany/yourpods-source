import Foundation
import OSLog

/// Testable helper for EpisodeDetailSheet logic.
/// Extracted to allow unit testing without SwiftUI view dependencies.
enum EpisodeDetailSheetHelper {
    private static let translationLog = Logger(subsystem: "com.yourpods", category: "translation")

    /// Whether a tap on a chapter of the shown episode starts it instead of seeking: the episode is not the loaded one, or the
    /// player is still switching episodes, in which case a seek could land on the wrong one and a start re-aims the load.
    static func tapStartsEpisode(isShownEpisodeCurrent: Bool, isInEpisodeTransition: Bool) -> Bool {
        !isShownEpisodeCurrent || isInEpisodeTransition
    }
    
    /// Whether a link in the show notes may be opened: `http`, `https` and `mailto` only, in any case, as on the web
    /// (`/^(?:https?|mailto):/i`). A feed's notes are untrusted HTML, and a `javascript:`, `file:`, `data:` or app-scheme link must not
    /// reach the system. Runs in a link tap, never in a render, so the page logs the discarded scheme (never the address).
    static func allowsShowNotesLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return ["http", "https", "mailto"].contains(scheme)
    }

    /// The two languages of a translation job or of the engine's configuration for it. A nil source means the feed declared none and the
    /// engine detects it.
    struct LanguagePair: Equatable {
        var source: Locale.Language?
        var target: Locale.Language?
    }

    /// What the page does with the engine's configuration when the model starts a job.
    enum ConfigurationStep: Equatable {
        /// The configuration already names this pair: invalidate it so `.translationTask` runs again.
        case invalidate
        /// There is none, or it names another pair: make a new one.
        case replace
    }

    /// Whether a new job for `wanted` re-runs the engine's current configuration or needs a new one. Assigning an equal configuration
    /// would not re-run `.translationTask`, which is why the same pair is invalidated instead (Always translate's re-queue
    /// starts a second job for the same pair).
    static func configurationStep(current: LanguagePair?, wanted: LanguagePair) -> ConfigurationStep {
        current == wanted ? .invalidate : .replace
    }

    /// The translated show notes as the page draws them, or nil so the original notes show (as on the web): when the
    /// translation has no notes, when they are `""`, or when `render` (the WebKit-backed `htmlAttributedString()`, only ever called
    /// from a task, never from a body) gives nothing to read, white space included. The last two are logged; no translated notes at
    /// all is the designed answer for most episodes, so that one is not.
    @MainActor
    static func translatedNotes(html: String?, render: @MainActor (String) -> AttributedString) -> AttributedString? {
        guard let html else { return nil }
        guard !html.isEmpty else {
            translationLog.debug("Translation: the translated notes are empty, so the original notes show")
            return nil
        }
        let rendered = render(html)
        guard rendered.characters.contains(where: { !$0.isWhitespace }) else {
            translationLog.debug("Translation: the translated notes render to nothing, so the original notes show")
            return nil
        }
        return rendered
    }

    /// The translated notes the description section draws, or nil to draw the original: only while the translation is shown
    /// and the episode still has notes of its own. Without the second condition an episode whose publisher removed its notes would
    /// keep showing the stale translated ones, with nothing to say so. A selector in the page's body path, so it logs nothing.
    static func translatedNotesToDraw(_ translated: AttributedString?, showsTranslation: Bool, hasNotes: Bool) -> AttributedString? {
        guard showsTranslation, hasNotes else { return nil }
        return translated
    }

    /// Resolve a podcast URL for the "Mark as Played" action.
    /// Falls back through: episode.podcastUrl → currentItem.podcastUrl → subscription search.
    ///
    /// - Parameters:
    ///   - episodePodcastUrl: The episode's podcast?.url (may be nil from SwiftData lazy loading)
    ///   - currentItemPodcastUrl: The currently playing QueueItem's podcastUrl (non-optional on QueueItem)
    ///   - episodeGuid: The episode GUID for subscription search fallback
    ///   - subscriptions: All subscribed podcasts to search through
    /// - Returns: A resolved podcast URL, or nil if all sources fail
    static func resolvePodcastUrl(
        episodePodcastUrl: String?,
        currentItemPodcastUrl: String?,
        episodeGuid: String,
        subscriptions: [Podcast]
    ) -> String? {
        // 1. Prefer the episode's own podcast URL (most common path)
        if let episodePodcastUrl, !episodePodcastUrl.isEmpty {
            return episodePodcastUrl
        }
        
        // 2. Fall back to the currently playing QueueItem's podcastUrl
        if let currentItemPodcastUrl, !currentItemPodcastUrl.isEmpty {
            return currentItemPodcastUrl
        }
        
        // 3. Search subscriptions by episode GUID
        for podcast in subscriptions {
            if podcast.episodes.contains(where: { $0.guid == episodeGuid }) {
                return podcast.url
            }
        }
        
        return nil
    }
    
    /// Determines whether marking an episode as played should route through PlayerManager
    /// (which advances to the next Up Next episode, stopping only when Up Next is empty)
    /// vs. PodcastManager only (data-layer update).
    ///
    /// - Parameters:
    ///   - episodeGuid: The GUID of the episode being marked as played
    ///   - currentEpisodeGuid: The GUID of the currently playing episode (nil if nothing playing)
    /// - Returns: true if the episode is currently playing and PlayerManager should handle it
    static func shouldUsePlayerManager(
        episodeGuid: String,
        currentEpisodeGuid: String?
    ) -> Bool {
        guard let currentEpisodeGuid else { return false }
        return episodeGuid == currentEpisodeGuid
    }
    
    /// Marks an episode played the way the detail sheet's Played button always has. The playing
    /// episode goes through `PlayerManager`, which advances Up Next. Any other episode gets a
    /// data-only update on its resolved podcast.
    @MainActor
    static func markPlayed(_ episode: Episode, player: PlayerManager, podcast: PodcastManager) {
        if shouldUsePlayerManager(episodeGuid: episode.guid, currentEpisodeGuid: player.currentEpisodeGuid) {
            player.markCurrentEpisodeAsPlayed()
        } else if let resolvedUrl = resolvePodcastUrl(
            episodePodcastUrl: episode.podcastUrl,
            currentItemPodcastUrl: player.audioManager.currentItem?.podcastUrl,
            episodeGuid: episode.guid,
            subscriptions: podcast.subscriptions
        ) {
            // The episode's own audio URL: a transient episode (opened from a queue row or a note)
            // has no stored row for `markEpisodeAsPlayed` to read it from, and without one the
            // completion went out with an empty episode URL and was never recorded.
            podcast.markEpisodeAsPlayed(podcastUrl: resolvedUrl, episodeGuid: episode.guid,
                                        fallbackAudioUrl: episode.audioUrl)
        }
    }

    /// Find the subscribed podcast matching the given URL.
    /// Returns nil if the podcast is not in the user's subscriptions.
    ///
    /// - Parameters:
    ///   - podcastUrl: The podcast feed URL to search for
    ///   - subscriptions: All subscribed podcasts to search through
    /// - Returns: The matching Podcast, or nil if not found
    static func findSubscribedPodcast(
        podcastUrl: String?,
        subscriptions: [Podcast]
    ) -> Podcast? {
        guard let podcastUrl, !podcastUrl.isEmpty else { return nil }
        return subscriptions.first(where: { $0.url == podcastUrl })
    }
    
    /// Resolve an Episode for display in the detail sheet.
    ///
    /// First searches subscribed podcasts for a matching episode (by GUID).
    /// If not found and a `fallbackQueueItem` is provided, creates a transient
    /// (non-persisted) Episode from the QueueItem's data so the full detail sheet
    /// can be shown even for episodes not in the user's library.
    ///
    /// - Parameters:
    ///   - guid: The episode GUID to search for
    ///   - subscriptions: All subscribed podcasts to search through
    ///   - fallbackQueueItem: The currently playing or queued QueueItem to use as fallback data
    /// - Returns: An Episode (either from subscriptions or synthesized from QueueItem), or nil
    static func resolveEpisodeForDisplay(
        guid: String,
        subscriptions: [Podcast],
        fallbackQueueItem: QueueItem?
    ) -> Episode? {
        // 1. Search subscribed podcasts for the episode (preferred — has full podcast relationship)
        for podcast in subscriptions {
            if let ep = podcast.episodes.first(where: { $0.guid == guid }) {
                return ep
            }
        }

        // 2. Fall back to creating a transient Episode from QueueItem data.
        //    This allows non-subscribed episodes (e.g. from search) to show the
        //    full detail sheet with chapters, transcript, description, etc.
        return transientEpisode(fromQueueItem: fallbackQueueItem, guid: guid)
    }

    /// Resolve an episode via a batched candidate lookup (e.g.
    /// `PodcastManager.episodes(withGuids:)`), SCOPED to `subscriptions` —
    /// the active profile's subscribed podcasts — falling back to
    /// `transientEpisode` when no candidate belongs to a subscribed podcast.
    ///
    /// `PodcastManager.episodes(withGuids:)` is an unscoped, whole-store
    /// `FetchDescriptor<Episode>` fetch with no profile filter — it can
    /// return a row that belongs to a podcast NOT in `subscriptions`.
    /// Concretely: `PodcastManager.syncSubscriptions()`'s remote-deletion
    /// step disassociates a podcast from the active profile's URL set
    /// WITHOUT deleting its `Podcast`/`Episode` rows ("may belong to other
    /// profiles or be recoverable"), so a disassociated-but-undeleted (or
    /// other-local-profile) row can persist in the shared SwiftData store
    /// and be found by guid — something the original linear scan over
    /// `subscriptions` could never do, since it only ever walked
    /// `podcast.episodes` for podcasts already in that array. This function
    /// closes that gap by checking each candidate's `podcast?.url` against
    /// `subscriptions` before accepting it, so a caller preferring the
    /// batched fetch (`NowPlayingBar`) gets the exact same
    /// acceptance criteria the linear scan had — while keeping the fetch
    /// itself batched: this is one `Set` membership check per resolution
    /// (once per episode change), not a re-introduction of the O(podcasts ×
    /// episodes) scan.
    ///
    /// - Parameters:
    ///   - guid: The episode GUID being resolved (also the `transientEpisode` fallback key).
    ///   - candidateEpisodes: Results of a batched fetch for `guid` (may contain 0+ episodes;
    ///     realistically 0 or 1, since `guid` is expected unique, but no candidate is assumed).
    ///   - subscriptions: The active profile's subscribed podcasts — the scope to enforce.
    ///   - fallbackQueueItem: Passed through to `transientEpisode` unchanged.
    static func resolveSubscribedEpisode(
        guid: String,
        candidateEpisodes: [Episode],
        subscriptions: [Podcast],
        fallbackQueueItem: QueueItem?
    ) -> Episode? {
        let subscribedUrls = Set(subscriptions.map(\.url))
        if let episode = candidateEpisodes.first(where: { candidate in
            guard let podcastUrl = candidate.podcast?.url else { return false }
            return subscribedUrls.contains(podcastUrl)
        }) {
            return episode
        }
        return transientEpisode(fromQueueItem: fallbackQueueItem, guid: guid)
    }

    /// Build a transient (non-persisted) Episode from a QueueItem's snapshot
    /// data, for an episode not found in any subscription (e.g. queued from
    /// search without subscribing to its podcast). This is branch 2 of
    /// `resolveEpisodeForDisplay`, extracted so callers with a FASTER branch-1
    /// lookup than the linear subscription scan above (e.g. `NowPlayingBar`'s
    /// `PodcastManager.episodes(withGuids:)` batched fetch) can
    /// reuse this fallback without duplicating it or silently dropping the
    /// non-subscribed-episode case. Returns nil unless `item.id == guid`.
    static func transientEpisode(fromQueueItem item: QueueItem?, guid: String) -> Episode? {
        guard let item, item.id == guid else { return nil }

        // Create a transient Podcast to carry the title and URL.
        // Episode.podcastTitle and .podcastUrl are computed from podcast?.title / podcast?.url,
        // so without this the detail sheet would miss the podcast name row.
        let transientPodcast = Podcast(
            url: item.podcastUrl,
            title: item.podcastTitle,
            logoUrl: item.artworkUrl,
            author: item.podcastAuthor
        )

        let episode = Episode(
            guid: item.id,
            title: item.title,
            episodeDescription: item.episodeDescription,
            audioUrl: item.audioUrl,
            pubDate: item.pubDate,
            imageUrl: item.artworkUrl,
            durationSeconds: item.durationSeconds,
            chaptersUrl: item.chaptersUrl,
            transcriptUrl: item.transcriptUrl,
            podcast: transientPodcast
        )
        episode.listenedSeconds = item.positionSeconds
        episode.chaptersJSON = item.chaptersJSON
        // Note: The transient podcast is NOT in subscriptions, so EpisodeDetailSheet's
        // findSubscribedPodcast will return nil — the podcast title shows as plain text
        // (not a navigation link), which is correct for non-subscribed podcasts.
        return episode
    }
}

import Foundation

/// One Ultra episode, as the store keys it: a tagged string, so a guid is never compared with an audio
/// address.
///
/// ```
/// <feedKey>\ng\n<trimmedGuid>      // UltraEpisodeKey.guid(feedKey:guid:)
/// <feedKey>\na\n<audioUrl>         // UltraEpisodeKey.audio(feedKey:url:)
/// ```
struct UltraEpisodeKey: Hashable, Sendable {
    let raw: String

    /// The key from an episode guid. The guid is trimmed of whitespace and newlines.
    static func guid(feedKey: String, guid: String) -> UltraEpisodeKey {
        UltraEpisodeKey(raw: "\(feedKey)\ng\n\(guid.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    /// The key from an audio address, kept verbatim: it is a lookup, not an identity.
    static func audio(feedKey: String, url: String) -> UltraEpisodeKey {
        UltraEpisodeKey(raw: "\(feedKey)\na\n\(url)")
    }
}

/// The episode an Ultra surface is about, built from a library episode or a queue item.
///
/// A subject exists only when the server could be asked about it: the podcast URL has a feed key and there
/// is an audio URL. `RSSService` sets `guid = audioUrl ?? UUID().uuidString` for an item with no `<guid>`,
/// so a missing audio URL is the only way to detect the UUID case: no audio URL, no subject, no card, no
/// request.
struct UltraSubject: Sendable, Equatable, Hashable {
    /// The podcast URL as stored (`Podcast.url`, `QueueItem.podcastUrl`), untrimmed.
    let podcastUrl: String
    /// `UltraFeedKey.key(podcastUrl)`, non-nil by construction.
    let feedKey: String
    /// The episode guid, trimmed; nil when empty after trimming.
    let guid: String?
    /// The audio URL as stored, non-empty by construction.
    let audioUrl: String

    /// nil when there is no podcast URL, the podcast URL has no feed key, or the audio URL is nil or empty.
    init?(podcastUrl: String?, guid: String?, audioUrl: String?) {
        guard let podcastUrl, let feedKey = UltraFeedKey.key(podcastUrl),
              let audioUrl, !audioUrl.isEmpty else { return nil }
        self.podcastUrl = podcastUrl
        self.feedKey = feedKey
        let trimmedGuid = guid?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.guid = trimmedGuid?.isEmpty == false ? trimmedGuid : nil
        self.audioUrl = audioUrl
    }

    /// From `Episode.podcastUrl`, `Episode.guid` and `Episode.audioUrl`.
    init?(episode: Episode) {
        self.init(podcastUrl: episode.podcastUrl, guid: episode.guid, audioUrl: episode.audioUrl)
    }

    /// From `QueueItem.podcastUrl`, `QueueItem.id` (the episode guid) and `QueueItem.audioUrl`.
    /// `QueueItem.from(episode:)` writes `podcastUrl: episode.podcastUrl ?? ""`, which has no feed key.
    init?(queueItem: QueueItem) {
        self.init(podcastUrl: queueItem.podcastUrl, guid: queueItem.id, audioUrl: queueItem.audioUrl)
    }

    /// The guid key when there is a guid, then the audio key: the order lookups try them in.
    var keys: [UltraEpisodeKey] {
        var result: [UltraEpisodeKey] = []
        if let guid { result.append(.guid(feedKey: feedKey, guid: guid)) }
        result.append(.audio(feedKey: feedKey, url: audioUrl))
        return result
    }

    /// The feed URL as sent on the wire: `podcastUrl` trimmed, never the key.
    var wireFeedUrl: String { UltraFeedKey.wireValue(podcastUrl) }
}

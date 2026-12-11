import Foundation

/// What YourPods knows about one download, kept beside the audio file.
///
/// An episode from a show the user doesn't subscribe to never gets a SwiftData row, so this
/// is the only place its title, show and artwork survive. It also outlives an unsubscribe.
/// The fields are `QueueItem`'s, so a record plays and queues like any queued episode.
struct DownloadRecord: Codable, Sendable, Equatable {
    let guid: String
    var title: String
    var podcastTitle: String
    /// The show's feed URL. Empty when nothing knew it.
    var podcastUrl: String
    /// The enclosure URL as the feed gave it, before P3 stripping.
    var audioUrl: String
    var artworkUrl: String?
    var durationSeconds: Int?
    var pubDate: Date?
    var episodeDescription: String?
    var createdAt: Date
    /// P3 for this download, so a restart strips the same prefixes.
    var privacyMode: Bool
    /// Which background session it belongs to.
    var cellularAllowed: Bool
    /// The show's per-podcast cleanup policy, captured when it was unsubscribed.
    var capturedCleanupPolicy: DownloadCleanupPolicy?
    var failure: DownloadFailureReason?
    var isPaused: Bool
    /// The episode was played, or marked played, while this download was still in flight. When the file lands its
    /// cleanup policy applies, as it would have had the file been there at the play.
    var playedBeforeLanding: Bool

    init(guid: String, title: String, podcastTitle: String, podcastUrl: String, audioUrl: String,
         artworkUrl: String?, durationSeconds: Int?, pubDate: Date?, episodeDescription: String?,
         createdAt: Date = Date(), privacyMode: Bool = false, cellularAllowed: Bool = true,
         capturedCleanupPolicy: DownloadCleanupPolicy? = nil, failure: DownloadFailureReason? = nil,
         isPaused: Bool = false, playedBeforeLanding: Bool = false) {
        self.guid = guid
        self.title = title
        self.podcastTitle = podcastTitle
        self.podcastUrl = podcastUrl
        self.audioUrl = audioUrl
        self.artworkUrl = artworkUrl
        self.durationSeconds = durationSeconds
        self.pubDate = pubDate
        self.episodeDescription = episodeDescription
        self.createdAt = createdAt
        self.privacyMode = privacyMode
        self.cellularAllowed = cellularAllowed
        self.capturedCleanupPolicy = capturedCleanupPolicy
        self.failure = failure
        self.isPaused = isPaused
        self.playedBeforeLanding = playedBeforeLanding
    }

    private enum CodingKeys: String, CodingKey {
        case guid, title, podcastTitle, podcastUrl, audioUrl, artworkUrl, durationSeconds, pubDate
        case episodeDescription, createdAt, privacyMode, cellularAllowed, capturedCleanupPolicy, failure, isPaused
        case playedBeforeLanding
    }

    /// Every field after `createdAt` decodes leniently, so a file from an older or newer build
    /// still loads.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guid = try c.decode(String.self, forKey: .guid)
        title = try c.decode(String.self, forKey: .title)
        podcastTitle = try c.decode(String.self, forKey: .podcastTitle)
        podcastUrl = try c.decodeIfPresent(String.self, forKey: .podcastUrl) ?? ""
        audioUrl = try c.decode(String.self, forKey: .audioUrl)
        artworkUrl = try c.decodeIfPresent(String.self, forKey: .artworkUrl)
        durationSeconds = try c.decodeIfPresent(Int.self, forKey: .durationSeconds)
        pubDate = try c.decodeIfPresent(Date.self, forKey: .pubDate)
        episodeDescription = try c.decodeIfPresent(String.self, forKey: .episodeDescription)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        privacyMode = try c.decodeIfPresent(Bool.self, forKey: .privacyMode) ?? false
        cellularAllowed = try c.decodeIfPresent(Bool.self, forKey: .cellularAllowed) ?? true
        capturedCleanupPolicy = try? c.decodeIfPresent(DownloadCleanupPolicy.self, forKey: .capturedCleanupPolicy)
        failure = try? c.decodeIfPresent(DownloadFailureReason.self, forKey: .failure)
        isPaused = try c.decodeIfPresent(Bool.self, forKey: .isPaused) ?? false
        playedBeforeLanding = try c.decodeIfPresent(Bool.self, forKey: .playedBeforeLanding) ?? false
    }
}

// MARK: - Conversions

extension DownloadRecord {
    /// From a queued episode: Up Next, search, shared links, Siri.
    init(queueItem item: QueueItem, createdAt: Date = Date()) {
        self.init(guid: item.id, title: item.title, podcastTitle: item.podcastTitle, podcastUrl: item.podcastUrl,
                  audioUrl: item.audioUrl, artworkUrl: item.artworkUrl ?? item.fallbackArtworkUrl,
                  durationSeconds: item.durationSeconds, pubDate: item.pubDate,
                  episodeDescription: item.episodeDescription, createdAt: createdAt, privacyMode: item.privacyMode)
    }

    /// From a library episode. Its artwork falls back to the show's logo, as `EpisodeRow`'s does.
    init(episode: Episode, createdAt: Date = Date()) {
        self.init(guid: episode.guid, title: episode.title, podcastTitle: episode.podcast?.title ?? "",
                  podcastUrl: episode.podcast?.url ?? "", audioUrl: episode.audioUrl ?? "",
                  artworkUrl: episode.imageUrl ?? episode.podcast?.logoUrl,
                  durationSeconds: episode.durationSeconds, pubDate: episode.pubDate,
                  episodeDescription: episode.episodeDescription, createdAt: createdAt)
    }

    /// The record as a queue item, to play or queue it.
    func queueItem() -> QueueItem {
        QueueItem(id: guid, title: title, podcastTitle: podcastTitle, audioUrl: audioUrl, artworkUrl: artworkUrl,
                  durationSeconds: durationSeconds, podcastUrl: podcastUrl, pubDate: pubDate,
                  episodeDescription: episodeDescription, privacyMode: privacyMode)
    }
}

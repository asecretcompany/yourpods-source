import Foundation

/// Value snapshots of app-owned queue and current-episode identity.
nonisolated public struct QueueItem: Sendable, Hashable {
    /// Creates a read-only queue snapshot from app-owned episode values.
    public init(title: String? = nil, podcastTitle: String? = nil, episodeUrl: String? = nil,
                podcastUrl: String? = nil, episodeGuid: String? = nil, artUrl: String? = nil,
                durationSec: Double? = nil, positionSec: Double? = nil, sortOrder: Double? = nil,
                isClip: Bool = false) {
        self.title = title
        self.podcastTitle = podcastTitle
        self.episodeUrl = episodeUrl
        self.podcastUrl = podcastUrl
        self.episodeGuid = episodeGuid
        self.artUrl = artUrl
        self.durationSec = durationSec
        self.positionSec = positionSec
        self.sortOrder = sortOrder
        self.isClip = isClip
    }

    public var title: String?
    public var podcastTitle: String?
    public var episodeUrl: String?
    public var podcastUrl: String?
    public var episodeGuid: String?
    public var artUrl: String?
    public var durationSec: Double?
    public var positionSec: Double?
    public var sortOrder: Double?
    /// True for an Up Next clip row: a moment or topic of an episode, whose `episodeUrl` is that episode's audio,
    /// so a row of this kind is not the episode at that address.
    public var isClip: Bool
}

nonisolated public struct NowPlaying: Sendable, Hashable {
    /// Identifies the app-owned current episode for filtering Up Next and validating a seek.
    public init(url: String? = nil, guid: String? = nil, isClip: Bool = false,
                podcastURL: String? = nil, selectionRevision: UInt64 = 0) {
        self.url = url
        self.guid = guid
        self.isClip = isClip
        self.podcastURL = podcastURL
        self.selectionRevision = selectionRevision
    }

    public var url: String?
    public var guid: String?
    public var podcastURL: String?
    /// Distinguishes separate selections of the same episode.
    public var selectionRevision: UInt64
    /// True while one part of a clip plays: its `url` is the episode's audio, but the thing playing is not the
    /// episode.
    public var isClip: Bool
}

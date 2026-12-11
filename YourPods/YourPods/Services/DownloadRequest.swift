import Foundation

/// Everything `DownloadManager` needs to start one download and remember what it is
/// Every download path builds one of these.
struct DownloadRequest: Sendable, Equatable {
    let guid: String
    let audioUrl: String
    let authHeaders: [String: String]?
    let privacyMode: Bool
    let podcastUrl: String?
    let record: DownloadRecord

    init(guid: String, audioUrl: String, authHeaders: [String: String]?, privacyMode: Bool,
         podcastUrl: String?, record: DownloadRecord) {
        self.guid = guid
        self.audioUrl = audioUrl
        self.authHeaders = authHeaders
        self.privacyMode = privacyMode
        self.podcastUrl = podcastUrl
        var record = record
        record.privacyMode = privacyMode
        self.record = record
    }

    /// From a library episode, with the same header and P3 rules every Episode call site used to copy. Nil when the
    /// episode has no audio URL.
    ///
    /// P3 resolves in this order: `privacyOverride` (the Episode sheet's snapshot settings), then the show's own
    /// setting, then `p3Default` (the global setting).
    @MainActor
    static func make(episode: Episode, p3Default: Bool, privacyOverride: Bool? = nil) -> DownloadRequest? {
        guard let audioUrl = episode.audioUrl else { return nil }
        let podcast = episode.podcast
        let authHeaders: [String: String]? = podcast.flatMap { podcast in
            guard podcast.requiresAuth else { return nil }
            return KeychainHelper.shared.buildBasicAuthHeader(forPodcastUrl: podcast.url).map { ["Authorization": $0] }
        }
        let privacyMode = privacyOverride ?? podcast?.effectiveSettings.privacyMode ?? p3Default
        return DownloadRequest(guid: episode.guid, audioUrl: audioUrl, authHeaders: authHeaders,
                               privacyMode: privacyMode, podcastUrl: podcast?.url,
                               record: DownloadRecord(episode: episode))
    }

    /// From a queued episode. `privacyMode` overrides the item's own: search and shared links resolve it first
    /// (`QueueAndDownload.perform`): the followed show's own setting, else the global P3 setting.
    init(queueItem item: QueueItem, privacyMode: Bool? = nil) {
        self.init(guid: item.id, audioUrl: item.audioUrl, authHeaders: item.authHeaders,
                  privacyMode: privacyMode ?? item.privacyMode, podcastUrl: item.podcastUrl,
                  record: DownloadRecord(queueItem: item))
    }
}

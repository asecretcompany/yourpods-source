import Foundation
import OSLog

/// An episode's identity on the translations route: the feed it belongs to, the GUID
/// when the feed gave one, and the enclosure URL.
struct TranslationEpisodeRef: Sendable, Hashable {
    private static let log = Logger(subsystem: "com.yourpods", category: "translation")

    let feedUrl: String
    let feedKey: String
    let guid: String?
    let enclosureUrl: String

    /// Nil when the episode has no identity the server can file it under: no feed URL the Ultra feed key
    /// accepts, or no enclosure URL. Such a record never leaves the device. The GUID is kept only when the
    /// feed gave one: RSSService's made-up GUID (the enclosure URL itself) is not sent.
    init?(feedUrl: String?, guid: String?, audioUrl: String?) {
        let feed = (feedUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let audio = (audioUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // Each nil means this episode's record never leaves the device, so each says which guard fired. Only
        // the guard is logged, never a URL.
        guard !feed.isEmpty else {
            Self.log.debug("Translation ref skipped: the episode has no feed URL")
            return nil
        }
        guard !audio.isEmpty else {
            Self.log.debug("Translation ref skipped: the episode has no enclosure URL")
            return nil
        }
        guard let key = UltraFeedKey.key(feed) else {
            Self.log.debug("Translation ref skipped: the feed URL has no Ultra feed key")
            return nil
        }
        let trimmedGuid = (guid ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.feedUrl = feed
        self.feedKey = key
        self.guid = trimmedGuid.isEmpty || trimmedGuid == audio ? nil : trimmedGuid
        self.enclosureUrl = audio
    }

    @MainActor
    init?(episode: Episode) {
        self.init(feedUrl: episode.podcastUrl, guid: episode.guid, audioUrl: episode.audioUrl)
    }

    /// The key the server files the episode under: the GUID, else the enclosure URL.
    var serverKey: String { guid ?? enclosureUrl }

    /// The on-disk keys for this episode: the GUID's first, then the enclosure's.
    var storageKeys: [String] {
        (guid.map { ["g\n\($0)"] } ?? []) + ["a\n\(enclosureUrl)"]
    }

    /// The server's coalesce of a record's identity, or nil when it has neither part.
    static func episodeKey(guid: String?, enclosureUrl: String?) -> String? {
        if let guid, !guid.isEmpty { return "g\n\(guid)" }
        if let enclosureUrl, !enclosureUrl.isEmpty { return "a\n\(enclosureUrl)" }
        return nil
    }

    /// True when `record` is for this episode: the same feed, and the same GUID or the same enclosure URL.
    static func matches(_ record: TranslationRecord, _ ref: TranslationEpisodeRef) -> Bool {
        guard UltraFeedKey.key(record.feedUrl) == ref.feedKey else { return false }
        if let guid = ref.guid, record.guid == guid { return true }
        return record.enclosureUrl == ref.enclosureUrl
    }
}

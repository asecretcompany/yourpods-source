// YourPods/YourPods/Services/WatchWireFormat.swift
import Foundation

/// Single source of truth for every phone↔watch dictionary payload.
/// Compiled into BOTH the iOS app target and the watch app target so the
/// producer and parser can never drift (the guid/imageUrl mismatch of 2026-07
/// made watch library browsing silently return zero episodes).
enum WatchWireFormat {

    // MARK: - Queue items (applicationContext "queue" array + refresh_queue replies)

    struct QueueItemPayload {
        let id: String
        let title: String
        let album: String
        let artist: String
        let duration: Int
        let position: Int
        let url: String?
        let artUri: String?
        let autoDownload: Bool
        let isAvailableOnPhone: Bool
        let chapters: [[String: Any]]?
        /// Podcast artwork — what the watch falls back to when `artUri` won't load.
        var podcastArtUri: String? = nil
        /// The podcast's feed URL, so the watch can look up that feed's login. Nil when unknown.
        var podcastUrl: String? = nil
    }

    static func encodeQueueItem(_ item: QueueItemPayload) -> [String: Any] {
        var dict: [String: Any] = [
            "id": item.id,
            "title": item.title,
            "album": item.album,
            "artist": item.artist,
            "duration": item.duration,
            "position": item.position,
            "url": item.url ?? "",
            "artUri": item.artUri ?? "",
            "autoDownload": item.autoDownload,
            "isAvailableOnPhone": item.isAvailableOnPhone,
        ]
        if let chapters = item.chapters { dict["chapters"] = chapters }
        // Omitted rather than "" when absent: up to 50 rows ride in one context.
        if let podcastArtUri = nonEmpty(item.podcastArtUri) { dict["podcastArtUri"] = podcastArtUri }
        if let podcastUrl = nonEmpty(item.podcastUrl) { dict["podcastUrl"] = podcastUrl }
        return dict
    }

    static func decodeQueueItem(_ dict: [String: Any]) -> QueueItemPayload? {
        guard let id = dict["id"] as? String else { return nil }
        return QueueItemPayload(
            id: id,
            title: dict["title"] as? String ?? WireString.unknownTitle,
            album: dict["album"] as? String ?? "",
            artist: dict["artist"] as? String ?? "",
            duration: dict["duration"] as? Int ?? 0,
            position: dict["position"] as? Int ?? 0,
            url: dict["url"] as? String,
            artUri: nonEmpty(dict["artUri"]),
            autoDownload: dict["autoDownload"] as? Bool ?? false,
            isAvailableOnPhone: dict["isAvailableOnPhone"] as? Bool ?? false,
            chapters: dict["chapters"] as? [[String: Any]],
            podcastArtUri: nonEmpty(dict["podcastArtUri"]),
            podcastUrl: nonEmpty(dict["podcastUrl"])
        )
    }

    // MARK: - Episode list items (episodes_for_feed / recent_episodes)

    struct EpisodeListItem {
        let guid: String
        let title: String
        let duration: Int
        let audioUrl: String?
        let imageUrl: String?
        /// Podcast artwork — what the watch falls back to when `imageUrl` won't load.
        var podcastImageUrl: String? = nil
        /// The feed the episode belongs to, so the watch can look up that feed's login. Nil when unknown.
        var feedUrl: String? = nil
    }

    static func encodeEpisodeListItem(_ item: EpisodeListItem) -> [String: Any] {
        var dict: [String: Any] = [
            "guid": item.guid,
            "title": item.title,
            "duration": item.duration,
            "audioUrl": item.audioUrl ?? "",
            "imageUrl": item.imageUrl ?? "",
        ]
        if let podcastImageUrl = nonEmpty(item.podcastImageUrl) { dict["podcastArtUri"] = podcastImageUrl }
        if let feedUrl = nonEmpty(item.feedUrl) { dict["feedUrl"] = feedUrl }
        return dict
    }

    static func decodeEpisodeListItem(_ dict: [String: Any]) -> EpisodeListItem? {
        // Legacy fallbacks: pre-fix iOS builds sent "id" and "artUri".
        guard let guid = (dict["guid"] as? String) ?? (dict["id"] as? String) else { return nil }
        return EpisodeListItem(
            guid: guid,
            title: dict["title"] as? String ?? WireString.unknownTitle,
            duration: dict["duration"] as? Int ?? 0,
            audioUrl: dict["audioUrl"] as? String,
            imageUrl: nonEmpty(dict["imageUrl"]) ?? nonEmpty(dict["artUri"]),
            podcastImageUrl: nonEmpty(dict["podcastArtUri"]),
            feedUrl: nonEmpty(dict["feedUrl"])
        )
    }

    // MARK: - Library items ("library" push + request_library replies)

    struct LibraryItem: Equatable {
        let feedUrl: String
        let title: String
        let artUri: String?
        let author: String
        /// The podcast's P3 setting: the watch strips tracking prefixes from this podcast's episode URLs.
        var privacyMode: Bool = false
        var folderId: String? = nil
        var folderName: String? = nil
        var folderOrder: Int? = nil
    }

    static func encodeLibraryItem(_ item: LibraryItem) -> [String: Any] {
        var dict: [String: Any] = [
            "feedUrl": item.feedUrl,
            "title": item.title,
            "artUri": item.artUri ?? "",
            "author": item.author,
        ]
        // Omitted rather than `false`, so a row from an older iPhone and one with P3 off read the same.
        if item.privacyMode { dict["privacyMode"] = true }
        // All three fields travel together; bound user-supplied metadata in this size-limited message.
        if let id = nonEmpty(item.folderId), id.utf8.count <= 128,
           let name = nonEmpty(item.folderName), name.utf8.count <= 256,
           let order = item.folderOrder {
            dict["folderId"] = id
            dict["folderName"] = name
            dict["folderOrder"] = order
        }
        return dict
    }

    static func decodeLibraryItem(_ dict: [String: Any]) -> LibraryItem? {
        guard let feedUrl = dict["feedUrl"] as? String else { return nil }
        return LibraryItem(
            feedUrl: feedUrl,
            title: dict["title"] as? String ?? WireString.unknownTitle,
            artUri: nonEmpty(dict["artUri"]),
            author: dict["author"] as? String ?? "",
            privacyMode: dict["privacyMode"] as? Bool ?? false,
            folderId: nonEmpty(dict["folderId"]),
            folderName: nonEmpty(dict["folderName"]),
            folderOrder: dict["folderOrder"] as? Int
        )
    }

    /// What the phone's answer to `request_library` means to the watch.
    enum LibraryReply: Equatable {
        /// The phone answered. An empty list is a real answer: the library is empty.
        case library([LibraryItem])
        /// An iPhone build from before the reply carried the library. It answers a bare `ok`
        /// and sends the library as its own `library` message.
        case sentSeparately
        /// The phone could not read its library.
        case unavailable
    }

    static func decodeLibraryReply(_ reply: [String: Any]) -> LibraryReply {
        if let rows = reply["library"] as? [[String: Any]] {
            return .library(rows.compactMap(decodeLibraryItem))
        }
        return reply["status"] as? String == "ok" ? .sentSeparately : .unavailable
    }

    /// The encoders write a missing string as `""` (payloads can't carry nil).
    /// Decoding it back to nil keeps `""` from beating every `??` fallback
    /// behind it — an empty artwork URL otherwise wins over the real one.
    static func nonEmpty(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty else { return nil }
        return string
    }

    // MARK: - Feed credentials (iPhone → Watch)

    /// One feed's login. The wire shape is `["feedUrl", "username", "password"]`.
    struct FeedCredential: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let feedUrl: String
        let username: String
        let password: String

        /// `Basic <base64("username:password")>`, the encoding `KeychainHelper.buildBasicAuthHeader` uses.
        var basicAuthHeader: String {
            "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
        }

        /// Never shows the password: a login ends up in string interpolation and in XCTest failure messages.
        /// (`dump()` reads the fields through `Mirror` and still shows them.)
        var description: String {
            "FeedCredential(feedUrl: \(feedUrl), username: \(username), password: <redacted>)"
        }

        var debugDescription: String { description }
    }

    /// Every login the iPhone holds, versioned. A newer set replaces the Watch's whole store, so an
    /// empty `items` is an answer, not an absence: it wipes the Watch.
    struct FeedCredentialSet: Equatable, Sendable {
        /// `Int64`: a millisecond clock overflows the Watch's 32-bit `Int`.
        let version: Int64
        let items: [FeedCredential]
    }

    /// The `transferUserInfo` key the credential set rides under.
    static let feedCredentialsKey = "feed_credentials"

    static func encodeFeedCredentials(_ set: FeedCredentialSet) -> [String: Any] {
        let items: [[String: Any]] = set.items.map {
            ["feedUrl": $0.feedUrl, "username": $0.username, "password": $0.password]
        }
        return [feedCredentialsKey: ["version": set.version, "items": items] as [String: Any]]
    }

    /// - Returns: nil when the key, the version or the `items` array is missing (not a credential message,
    ///   and a malformed one must not wipe the Watch). An item missing any of its three strings is dropped,
    ///   not the set.
    static func decodeFeedCredentials(_ userInfo: [String: Any]) -> FeedCredentialSet? {
        guard let body = userInfo[feedCredentialsKey] as? [String: Any],
              let version = body["version"] as? Int64,
              let rows = body["items"] as? [Any] else { return nil }
        let items = rows.compactMap { raw -> FeedCredential? in
            guard let row = raw as? [String: Any],
                  let feedUrl = row["feedUrl"] as? String,
                  let username = row["username"] as? String,
                  let password = row["password"] as? String else { return nil }
            return FeedCredential(feedUrl: feedUrl, username: username, password: password)
        }
        return FeedCredentialSet(version: version, items: items)
    }

    // MARK: - P3

    /// The URL to play or download for `raw`. With `privacyMode` (the podcast's P3 setting) known tracking
    /// prefixes are stripped, as the iPhone does before playback; otherwise, and for nil or empty input,
    /// `raw` is returned as it is.
    static func playableURL(_ raw: String?, privacyMode: Bool) -> String? {
        guard privacyMode, let raw, !raw.isEmpty else { return raw }
        return TrackingURLStripper.strip(raw).url
    }

    // MARK: - Watch→phone actions

    enum Action: String {
        case markAsPlayed = "mark_as_played"
        case removeFromQueue = "remove_from_queue"
        case updateProgress = "update_progress"
    }

    struct DecodedAction {
        let action: Action
        let episodeId: String
        let position: Int?
        let sentAt: TimeInterval?
        /// The feed a Watch feed check found the episode in; nil for every other episode.
        var feedUrl: String? = nil
    }

    /// - Parameter feedUrl: only for an episode a Watch feed check found, so the phone can keep the
    ///   action until its own refresh brings that episode in. Older phones ignore the key.
    static func encodeAction(_ action: Action, episodeId: String,
                             position: Int?, sentAt: TimeInterval, feedUrl: String? = nil) -> [String: Any] {
        var dict: [String: Any] = [
            "command": action.rawValue,
            "episodeId": episodeId,
            "sentAt": sentAt,
        ]
        if let position { dict["position"] = position }
        if let feedUrl { dict["feedUrl"] = feedUrl }
        return dict
    }

    static func decodeAction(_ dict: [String: Any]) -> DecodedAction? {
        guard let raw = dict["command"] as? String,
              let action = Action(rawValue: raw),
              let episodeId = dict["episodeId"] as? String else { return nil }
        return DecodedAction(
            action: action,
            episodeId: episodeId,
            position: dict["position"] as? Int,
            sentAt: dict["sentAt"] as? TimeInterval,
            feedUrl: nonEmpty(dict["feedUrl"])
        )
    }
}

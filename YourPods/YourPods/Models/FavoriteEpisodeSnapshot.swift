import Foundation

// MARK: - Snapshot

/// What a favorite remembers about its episode, so the Favorites list can draw it after
/// its feed entry is gone (per the sync contract).
///
/// The feed is not the authority on what a user favorited. Publishers prune back
/// catalogues, swap CDNs and reissue GUIDs; unsubscribing cascade-deletes a show's
/// `Episode` rows. None of that is the user un-starring anything, so the star carries
/// enough to render — and, with an audio URL, to play — without a live `Episode`.
///
/// Every field is optional on purpose. A star made on another device can arrive with
/// nothing but the audio URL it is keyed by (a bare `POST /episodes/favorite` row has no
/// title), and a star made here before this type existed has nothing at all until a live
/// `Episode` backfills it. An absent field is drawn as a placeholder, never a reason to
/// drop the entry.
struct FavoriteEpisodeSnapshot: Codable, Equatable, Sendable {
    var title: String?
    var podcastTitle: String?
    /// The feed URL — the `podcastUrl` the server keys the star's row under.
    var podcastUrl: String?
    var artworkUrl: String?
    /// The audio URL: what a fallback row streams, and the `episodeUrl` the server keys
    /// the star by — which is how a server delta that names only a URL finds this star.
    var episodeUrl: String?
    var pubDate: Date?
    var durationSeconds: Int?

    init(title: String? = nil, podcastTitle: String? = nil, podcastUrl: String? = nil,
         artworkUrl: String? = nil, episodeUrl: String? = nil, pubDate: Date? = nil,
         durationSeconds: Int? = nil) {
        self.title = title
        self.podcastTitle = podcastTitle
        self.podcastUrl = podcastUrl
        self.artworkUrl = artworkUrl
        self.episodeUrl = episodeUrl
        self.pubDate = pubDate
        self.durationSeconds = durationSeconds
    }

    /// Everything a live `Episode` knows that a fallback row needs.
    @MainActor
    init(episode: Episode) {
        self.init(
            title: episode.title,
            podcastTitle: episode.podcast?.title,
            podcastUrl: episode.podcast?.url,
            artworkUrl: episode.imageUrl ?? episode.podcast?.logoUrl,
            episodeUrl: episode.audioUrl,
            pubDate: episode.pubDate,
            durationSeconds: episode.durationSeconds
        )
    }

    /// `newer`'s fields where it has them, this snapshot's everywhere else.
    ///
    /// Field by field, never wholesale: a bare star from the server carries nothing but
    /// its URL, and adopting it whole would blank the title the star already knew. An
    /// empty string is not information either.
    func merged(with newer: FavoriteEpisodeSnapshot) -> FavoriteEpisodeSnapshot {
        func pick(_ new: String?, _ old: String?) -> String? {
            if let new, !new.isEmpty { return new }
            return old
        }
        return FavoriteEpisodeSnapshot(
            title: pick(newer.title, title),
            podcastTitle: pick(newer.podcastTitle, podcastTitle),
            podcastUrl: pick(newer.podcastUrl, podcastUrl),
            artworkUrl: pick(newer.artworkUrl, artworkUrl),
            episodeUrl: pick(newer.episodeUrl, episodeUrl),
            pubDate: newer.pubDate ?? pubDate,
            durationSeconds: newer.durationSeconds ?? durationSeconds
        )
    }
}

// MARK: - Persistence

/// The favorites store's on-disk form.
///
/// **Two UserDefaults keys, and the first one never changed.** `favoriteEpisodeGuids`
/// is still exactly the JSON array of GUIDs every build since favorites shipped has
/// written and read, so old data decodes losslessly with no migration step, and a
/// rollback to an older build still reads every star. The snapshots live beside it
/// under `favoriteEpisodeSnapshots`, keyed by the same GUID.
///
/// The GUID set is the source of truth for *whether* something is starred; a snapshot
/// only describes a star. So a snapshot whose GUID is not in the set is dropped on both
/// read and write, and snapshot data that fails to decode costs the snapshots — never a
/// star.
enum FavoriteEpisodesPersistence {
    static let guidsKey = "favoriteEpisodeGuids"
    static let snapshotsKey = "favoriteEpisodeSnapshots"

    /// Nil only when there is no readable GUID set at all — the "nothing saved yet" case.
    static func decode(guidsData: Data?, snapshotsData: Data?) -> (guids: Set<String>, snapshots: [String: FavoriteEpisodeSnapshot])? {
        guard let guidsData,
              let guids = try? JSONDecoder().decode(Set<String>.self, from: guidsData) else {
            return nil
        }
        let decoded = snapshotsData.flatMap {
            try? JSONDecoder().decode([String: FavoriteEpisodeSnapshot].self, from: $0)
        } ?? [:]
        return (guids, decoded.filter { guids.contains($0.key) })
    }

    static func encode(guids: Set<String>, snapshots: [String: FavoriteEpisodeSnapshot]) -> (guidsData: Data, snapshotsData: Data)? {
        guard let guidsData = try? JSONEncoder().encode(guids),
              let snapshotsData = try? JSONEncoder().encode(snapshots.filter { guids.contains($0.key) }) else {
            return nil
        }
        return (guidsData, snapshotsData)
    }
}

// MARK: - Playback

extension FavoriteEpisodeSnapshot {
    /// A queue item that streams this favorite, or nil when no audio URL is known.
    ///
    /// Streams via the ordinary play path — the item carries no local file, so
    /// `AudioManager.playEpisode` resolves a download if one exists and otherwise streams
    /// with `AVPlayer(url:)`. It never downloads first.
    func queueItem(id: String) -> QueueItem? {
        guard let audioUrl = episodeUrl, !audioUrl.isEmpty else { return nil }
        return QueueItem(
            id: id,
            title: displayTitle,
            podcastTitle: podcastTitle ?? "",
            audioUrl: audioUrl,
            artworkUrl: artworkUrl,
            durationSeconds: durationSeconds,
            positionSeconds: 0,
            podcastUrl: podcastUrl ?? "",
            pubDate: pubDate
        )
    }

    /// The title to draw: the remembered one, or a placeholder when none was ever known.
    var displayTitle: String {
        if let title, !title.isEmpty { return title }
        return Self.placeholderTitle
    }

    /// Drawn for a star that remembers nothing but its key — still better than losing it.
    static var placeholderTitle: String {
        String(localized: "favorites.stored.untitled",
               defaultValue: "Untitled Episode",
               comment: "Placeholder title for a favorited episode the app knows almost nothing about — its feed entry is gone and the star saved no title. Shown in the Favorites list and, if played, in the player.")
    }
}

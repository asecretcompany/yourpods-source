import Foundation

// MARK: - Saved lists

/// The clip a moment or topic row of a saved list plays: a copy of what the server stores for it.
///
/// `startSec` and `endSec` are the clip's outer bounds. For a topic they are the first part's start and the
/// last part's end and never a range to play: the listener hears `parts`, which is nil for a moment.
struct SavedListClip: Codable, Equatable, Sendable {
    /// `ultra-moment:<uuid>` or `ultra-topic:<uuid>`, lowercase as the server stores it.
    let id: String
    var title: String
    var startSec: Int
    var endSec: Int
    /// A topic's ranges in episode order; nil for a moment.
    var parts: [QueueClipPart]?
}

/// One row of a saved list: an episode, or a moment or topic of an Ultra episode.
struct SavedListItem: Codable, Equatable, Identifiable, Sendable {
    /// A lowercase UUID, made by this device when the listener adds the row, or the server's own.
    var id: String
    /// `episode`, `moment` or `topic`; a later server's word is kept as sent and never played.
    var kind: String
    var podcastUrl: String
    /// The enclosure URL, verbatim: the row's identity together with `clip`.
    var episodeUrl: String
    /// Nil when the feed gave the episode no guid (never `""`).
    var episodeGuid: String?
    var title: String
    var podcastTitle: String
    var artUrl: String
    var clip: SavedListClip?
    /// The server's last verdict on whether this account may play the row. False on a row no server
    /// has read.
    var locked: Bool
    /// Planner's call 6: the server refused the row, so it stays on this device only and is never sent again.
    var refused: Bool
}

extension SavedListItem {
    /// One decoder for the wire `Item` and for this device's list files. The wire never carries
    /// `refused`, so an absent one is false; an absent `locked` is false too, as on a row no server has read.
    /// `episodeGuid` (`null` on the wire when the item has none) and `clip` are optional, and keys this build does not
    /// know are ignored. Encoding stays synthesized.
    ///
    /// A moment's or topic's clip is read strictly. Any other kind's clip that does not read as a `SavedListClip` is nil:
    /// a later server's kind may carry a clip of another shape, and a row of an unknown kind is kept, so it must not make
    /// the whole list undecodable.
    ///
    /// In an extension, not the struct body, so the memberwise initializer is kept.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        let clip: SavedListClip?
        if kind == "moment" || kind == "topic" {
            clip = try container.decodeIfPresent(SavedListClip.self, forKey: .clip)
        } else {
            clip = try? container.decodeIfPresent(SavedListClip.self, forKey: .clip)
        }
        self.init(id: try container.decode(String.self, forKey: .id),
                  kind: kind,
                  podcastUrl: try container.decode(String.self, forKey: .podcastUrl),
                  episodeUrl: try container.decode(String.self, forKey: .episodeUrl),
                  episodeGuid: try container.decodeIfPresent(String.self, forKey: .episodeGuid),
                  title: try container.decode(String.self, forKey: .title),
                  podcastTitle: try container.decode(String.self, forKey: .podcastTitle),
                  artUrl: try container.decode(String.self, forKey: .artUrl),
                  clip: clip,
                  locked: try container.decodeIfPresent(Bool.self, forKey: .locked) ?? false,
                  refused: try container.decodeIfPresent(Bool.self, forKey: .refused) ?? false)
    }
}

/// The server's copy of one list as this device last applied it, for one account. The next pass diffs the
/// local list against it, and a version that moved triggers a three-way merge.
struct SavedListBase: Codable, Equatable, Sendable {
    var version: Int
    var name: String
    /// The server's item ids, in the server's order.
    var itemIds: [String]
    var appliedAt: Date
}

/// A saved list ("Playlist" on screen) as the device holds it. Lists are device-wide, not per sync profile.
struct SavedList: Codable, Equatable, Identifiable, Sendable {
    /// A lowercase UUID.
    let id: String
    var name: String
    /// When the listener last named the list here: the `clientUpdatedAt` of every create and rename.
    var namedAt: Date
    let createdAt: Date
    var items: [SavedListItem]
    /// Keyed by account (`SavedListAccountKey`: the server host and the Firebase UID). A key means "synced with that account".
    var bases: [String: SavedListBase]
    /// A tombstone awaiting its `DELETE` (planner's call 13).
    var deletedLocally: Bool
    /// Read the list again at the next pass.
    var needsReread: Bool
    /// Planner's call 7: the list is over the server's list cap on its first upload. The next pass that is
    /// under the cap clears it.
    var uploadBlocked: Bool
    /// The accounts a create `PUT` was sent to whose answer this device never applied, so their server
    /// may hold the list. A delete then leaves a tombstone, and that account's pass sends its `DELETE`. Nil when
    /// there are none, and in files written before it existed.
    var createSentTo: Set<String>? = nil
}

/// An item before it has an id: what the listener chose to add, as plain values.
struct SavedListItemDraft: Equatable, Sendable {
    var podcastUrl: String
    var episodeUrl: String
    var episodeGuid: String?
    var title: String
    var podcastTitle: String
    var artUrl: String
    var clip: SavedListClip?

    /// The draft for an episode row of Up Next, read the way Up Next pushes it: `audioUrl` is the raw enclosure
    /// string, never P3-stripped, and `id` is the guid. Nil for a clip row and for a segment, which are not
    /// episodes.
    static func episode(_ item: QueueItem) -> SavedListItemDraft? {
        guard item.queueClip == nil, !item.isPlaylistSegment else { return nil }
        return SavedListItemDraft(podcastUrl: item.podcastUrl, episodeUrl: item.audioUrl,
                                  episodeGuid: guidOrNil(item.id, audioUrl: item.audioUrl),
                                  title: item.title, podcastTitle: item.podcastTitle,
                                  artUrl: item.artworkUrl ?? "", clip: nil)
    }

    /// The draft for a moment or topic of `source`'s episode. The row carries the episode's own fields; the
    /// clip carries the moment's or topic's. The clip id is stored lowercase, and a topic keeps its
    /// parts with the outer bounds as `startSec` and `endSec`.
    static func clip(_ run: UltraRun, source: UltraRunSource) -> SavedListItemDraft {
        let clip = SavedListClip(
            id: run.clipId.lowercased(),
            title: run.title,
            startSec: run.parts.first?.startSec ?? 0,
            endSec: run.parts.last?.endSec ?? 0,
            parts: run.kind == .topic ? run.parts.map { QueueClipPart(startSec: $0.startSec, endSec: $0.endSec) } : nil)
        return SavedListItemDraft(podcastUrl: source.podcastUrl, episodeUrl: source.audioUrl,
                                  episodeGuid: guidOrNil(source.episodeGuid, audioUrl: source.audioUrl),
                                  title: source.episodeTitle, podcastTitle: source.podcastTitle,
                                  artUrl: source.artworkUrl ?? "", clip: clip)
    }

    /// A guid-less episode is keyed by its audio URL (`episodeGuid ?? episodeUrl` in `PlayerManager`), so a
    /// guid equal to the audio URL is no guid and goes out as nil, never as the URL. An empty guid is no guid
    /// either: the wire carries `null`, never `""`.
    private static func guidOrNil(_ guid: String, audioUrl: String) -> String? {
        guid.isEmpty || guid == audioUrl ? nil : guid
    }
}

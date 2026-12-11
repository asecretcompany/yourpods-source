// ─── YourPods Pro ────────────────────────────────────────────────────────
// These models are used EXCLUSIVELY for YourPods Pro sync features
// (queue sync, settings sync, playback handoff). They are NOT required
// to build or run the app — Vault Mode and gPodder sync work without them.
//
// For up-to-date information on the app source and YourPods Pro
// spec/source, visit: https://opensource.yourpods.app
// ─────────────────────────────────────────────────────────────────────────

import Foundation
import os

// MARK: - Queue

/// Server response for `GET /api/yourpods/queue` and `POST /api/yourpods/queue/sync`.
///
/// Both write `{queue, version, timestamp}` (plus `droppedItems` when the sync
/// dropped anything).
struct ProQueueResponse: Codable {
    /// Defaulted rather than required. `SyncQueue` has one 200 that omits it: if
    /// the post-write read-back fails, the handler answers
    /// `{"message":"synced","count":N,"version":V}`. The
    /// write succeeded there, so throwing `keyNotFound` would report a stored
    /// queue as a sync failure.
    let queue: [ProQueueItem]
    /// The server's key is `timestamp`, not `updatedAt` — this was declared
    /// against a name neither handler emits, so it decoded `nil` on every
    /// response. Nothing reads it (both call sites use `queue` / `droppedItems`
    /// / `version`), so the mismatch cost nothing; it is corrected rather than
    /// deleted so the model can be read as the wire contract.
    let timestamp: String?
    let droppedItems: [ProQueueDroppedItem]?
    /// Server's current queue version. Absent/nil on a server that
    /// predates the version token — clients then fall back to no-CAS behavior.
    let version: Int64?
    /// Whether the response carried a `queue` key. Absent is not empty: see `QueueSyncResult.queueShown`.
    let queueShown: Bool

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let shown = try container.decodeIfPresent([ProQueueItem].self, forKey: .queue)
        queueShown = shown != nil
        queue = shown ?? []
        timestamp = try container.decodeIfPresent(String.self, forKey: .timestamp)
        droppedItems = try container.decodeIfPresent([ProQueueDroppedItem].self, forKey: .droppedItems)
        version = try container.decodeIfPresent(Int64.self, forKey: .version)
    }
}

/// Information about a queue item that was explicitly dropped by the server
struct ProQueueDroppedItem: Codable {
    let episodeUrl: String
    let title: String?
    let guid: String?
    let reason: String
    /// The clip a dropped clip or topic item named. Absent on an episode item
    /// and on a server that predates it, so decoding never requires it.
    let clipId: String?
}

/// A single item in the YourPods Pro queue.
struct ProQueueItem: Codable {
    let podcastUrl: String
    let episodeUrl: String
    let episodeGuid: String?
    let sortOrder: Int
    let title: String?
    let podcastTitle: String?
    let artworkUrl: String?
    let durationSec: Double?
    let positionSec: Double?
    let addedAt: String?
    /// The clip of a clip row; nil on an episode row.
    let clip: QueueSyncClip?
    /// The `clip` key is present and not null, but did not decode. Such a row is never an episode row.
    let hasUnreadableClip: Bool
    
    /// Custom decoding to handle server key variations:
    /// - Server sends `artUrl` / `art_url` → model uses `artworkUrl`
    /// - Server sends `duration` → model uses `durationSec`
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: FlexKeys.self)
        podcastUrl = try container.decode(String.self, forKey: .podcastUrl)
        episodeUrl = try container.decode(String.self, forKey: .episodeUrl)
        episodeGuid = try container.decodeIfPresent(String.self, forKey: .episodeGuid)
        sortOrder = try container.decode(Int.self, forKey: .sortOrder)
        // `""` is the server's unknown, not a value: read a blank title, show or art as nil so it never blanks a local twin.
        title = PlaybackRowMetadata.present(try container.decodeIfPresent(String.self, forKey: .title))
        podcastTitle = PlaybackRowMetadata.present(try container.decodeIfPresent(String.self, forKey: .podcastTitle))
        addedAt = try container.decodeIfPresent(String.self, forKey: .addedAt)
        // `clip` present and not null but unreadable (no id, wrong type): the row is a clip row the app cannot
        // represent, so `QueueSyncItem(_:)` drops it rather than let it pass as an episode row.
        if container.contains(.clip), !(try container.decodeNil(forKey: .clip)) {
            do {
                clip = try container.decode(QueueSyncClip.self, forKey: .clip)
                hasUnreadableClip = false
            } catch {
                clip = nil
                hasUnreadableClip = true
            }
        } else {
            clip = nil
            hasUnreadableClip = false
        }
        
        // artworkUrl: try artworkUrl first, fall back to artUrl
        artworkUrl = try PlaybackRowMetadata.present(container.decodeIfPresent(String.self, forKey: .artworkUrl))
            ?? PlaybackRowMetadata.present(container.decodeIfPresent(String.self, forKey: .artUrl))
        
        // durationSec: try durationSec first, fall back to duration
        durationSec = try container.decodeIfPresent(Double.self, forKey: .durationSec)
            ?? container.decodeIfPresent(Double.self, forKey: .duration)
        
        // positionSec: try positionSec first, fall back to position
        positionSec = try container.decodeIfPresent(Double.self, forKey: .positionSec)
            ?? container.decodeIfPresent(Double.self, forKey: .position)
    }
    
    private enum FlexKeys: String, CodingKey {
        case podcastUrl, episodeUrl, episodeGuid, sortOrder
        case title, podcastTitle, addedAt, clip
        case artworkUrl, artUrl     // server sends artUrl
        case durationSec, duration  // server sends duration
        case positionSec, position  // server may send position
    }
}

/// Request body for POST /api/yourpods/queue/sync
struct ProQueueSyncRequest: Codable {
    let items: [ProQueueSyncItem]
    /// Optimistic-concurrency base version. When non-nil, the server
    /// applies the replace only if it matches the current queue version, else 409.
    /// `encode(to:)` uses `encodeIfPresent`, so `nil` is omitted entirely —
    /// a legacy/no-token push is byte-identical to today.
    let baseVersion: Int64?
    /// What this push declares it can hold in Up Next. Its keys join this object's own at the
    /// top level of the body (`clips`, `topics`), and `nil` adds none: an undeclared push is byte-identical to one from before
    /// the declaration existed.
    let declaration: QueueClipDeclaration?

    init(items: [ProQueueSyncItem], baseVersion: Int64? = nil, declaration: QueueClipDeclaration? = nil) {
        self.items = items
        self.baseVersion = baseVersion
        self.declaration = declaration
    }

    private enum CodingKeys: String, CodingKey { case items, baseVersion }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(items, forKey: .items)
        try container.encodeIfPresent(baseVersion, forKey: .baseVersion)
        // The declaration encodes into this same object, as a superclass's `encode(to:)` adds its keys to a subclass's.
        try declaration?.encode(to: encoder)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        items = try container.decode([ProQueueSyncItem].self, forKey: .items)
        baseVersion = try container.decodeIfPresent(Int64.self, forKey: .baseVersion)
        // Only tests decode this request (the server decodes it in production), so a body with `clips` and no `topics` reading as
        // undeclared costs nothing.
        declaration = try? QueueClipDeclaration(from: decoder)
    }
}

/// A queue item for sync (upload) — includes metadata so the server/web has display info.
struct ProQueueSyncItem: Codable {
    let podcastUrl: String
    let episodeUrl: String
    let episodeGuid: String?
    let sortOrder: Int
    let positionSec: Double?
    let title: String?
    let podcastTitle: String?
    let artworkUrl: String?
    let durationSec: Double?
    let clip: QueueSyncClip?
}

extension QueueDroppedItem {
    /// The dropped entry as the sync layer reads it.
    init(_ dropped: ProQueueDroppedItem) {
        self.init(episodeUrl: dropped.episodeUrl, title: dropped.title, guid: dropped.guid, reason: dropped.reason, clipId: dropped.clipId)
    }
}

extension QueueSyncItem {
    /// The pulled row as a sync item; nil for a row the app cannot represent (an unreadable `clip`), logged
    /// `⟦CLIPROW⟧`.
    init?(_ item: ProQueueItem) {
        if item.hasUnreadableClip {
            Logger(subsystem: "com.yourpods", category: "sync")
                .warning("⟦CLIPROW⟧ dropped a pulled queue row with an unreadable clip (sortOrder=\(item.sortOrder), url=\(item.episodeUrl))")
            return nil
        }
        self.init(
            podcastUrl: item.podcastUrl,
            episodeUrl: item.episodeUrl,
            episodeGuid: item.episodeGuid,
            sortOrder: item.sortOrder,
            positionSec: item.positionSec,
            title: item.title,
            podcastTitle: item.podcastTitle,
            artworkUrl: item.artworkUrl,
            durationSec: item.durationSec,
            clip: item.clip
        )
    }
}

/// Request body for POST /api/yourpods/queue/add
struct ProQueueAddRequest: Codable {
    let podcastUrl: String
    let episodeUrl: String
    let episodeGuid: String?
    let title: String?
    let podcastTitle: String?
}

// MARK: - Playback

/// Server response for GET /api/yourpods/playback/current (wrapped in `{ "state": { ... } }`)
struct ProPlaybackState: Codable {
    let podcastUrl: String
    let episodeUrl: String
    let episodeGuid: String?
    let positionSec: Double
    let durationSec: Double?
    let title: String?
    let podcastTitle: String?
    let artUrl: String?        // server field name (not artworkUrl)
    let updatedAt: String?
    let nowPlaying: Bool?
    let completed: Bool?
    let hidden: Bool?          // episode is hidden from feed
    /// The row's *event* time — when a client asserted this state, as
    /// opposed to `updatedAt`, which is merely when the server last touched the row. Sent on
    /// `/playback/current` since a server update; the sibling `ProPlaybackAction`
    /// (`/playback/recent`) has decoded the same wire field for a while. `nil` for a
    /// legacy/gPodder-bridge row that never set one — see `clientUpdatedAtDate`.
    let clientUpdatedAt: String?
    /// The CAS `version` this row currently carries. `nil` for a deployment
    /// predating the field. Decoding it is necessary but not sufficient — a caller that
    /// *adopts* this state must also call `PlaybackBaselineStore.recordAgreement` with it,
    /// or the next push still carries the `0` sentinel and gets refused.
    let version: Int64?

    /// Explicit memberwise init with the two CAS/event-time fields defaulted to `nil`. Every
    /// pre-existing call site (production JSON decode, and ~30 test fixtures across the
    /// suite) constructs this without them; a synthesized memberwise init would make both
    /// fields non-optional-but-required and break every one of those call sites for two
    /// fields most of them have no opinion about.
    init(
        podcastUrl: String,
        episodeUrl: String,
        episodeGuid: String?,
        positionSec: Double,
        durationSec: Double?,
        title: String?,
        podcastTitle: String?,
        artUrl: String?,
        updatedAt: String?,
        nowPlaying: Bool?,
        completed: Bool?,
        hidden: Bool?,
        clientUpdatedAt: String? = nil,
        version: Int64? = nil
    ) {
        self.podcastUrl = podcastUrl
        self.episodeUrl = episodeUrl
        self.episodeGuid = episodeGuid
        self.positionSec = positionSec
        self.durationSec = durationSec
        self.title = title
        self.podcastTitle = podcastTitle
        self.artUrl = artUrl
        self.updatedAt = updatedAt
        self.nowPlaying = nowPlaying
        self.completed = completed
        self.hidden = hidden
        self.clientUpdatedAt = clientUpdatedAt
        self.version = version
    }
}

extension ProPlaybackState {
    /// `updatedAt` parsed as a `Date`, or nil when absent/unparseable.
    ///
    /// The server emits RFC3339 with and without fractional seconds depending on the
    /// column, and `ISO8601DateFormatter` rejects the form it was not configured for,
    /// so both are tried. Note this is the server's **arrival** time — bumped
    /// unconditionally by `UpsertPlaybackState`, even when the merge rejects the
    /// incoming position — not the originating device's event time. Callers using it
    /// for event-time ordering are working with an upper bound; see the apply-side
    /// rule in the sync contract.
    var updatedAtDate: Date? {
        guard let updatedAt else { return nil }
        return Self.fractionalISO8601.date(from: updatedAt)
            ?? Self.plainISO8601.date(from: updatedAt)
    }

    /// `clientUpdatedAt` parsed as a `Date`, or nil when absent/unparseable — the
    /// row's actual event time, not the server's arrival time. Callers that need "when did
    /// this state really change" should read `clientUpdatedAtDate ?? updatedAtDate`, never
    /// `updatedAtDate` alone: the `??` is what keeps a genuinely-null legacy/gPodder row
    /// working exactly as before.
    var clientUpdatedAtDate: Date? {
        guard let clientUpdatedAt else { return nil }
        return Self.fractionalISO8601.date(from: clientUpdatedAt)
            ?? Self.plainISO8601.date(from: clientUpdatedAt)
    }

    // Concurrency-safety: configured once in the initializer closure and never mutated;
    // assumes a configured ISO8601DateFormatter is safe to share (the SDK documents that for DateFormatter only).
    private nonisolated(unsafe) static let fractionalISO8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    // Concurrency-safety: default-configured once and never mutated;
    // assumes a configured ISO8601DateFormatter is safe to share (the SDK documents that for DateFormatter only).
    private nonisolated(unsafe) static let plainISO8601 = ISO8601DateFormatter()
}

/// What a `/playback/sync` row says about its episode, so the web player can list a row it never saw the feed for: the
/// episode's title, its show's title and its artwork URL. Each is optional because a row may be
/// pushed from somewhere that knows none of them (an `EpisodeAction` replayed from the outbox is one).
struct PlaybackRowMetadata: Equatable, Sendable {
    let title: String?
    let podcastTitle: String?
    let artUrl: String?

    init(title: String?, podcastTitle: String?, artUrl: String?) {
        self.title = title
        self.podcastTitle = podcastTitle
        self.artUrl = artUrl
    }

    /// The one rule for text that rides on a row or a star: a value that is empty or only whitespace says nothing and is
    /// left out, and any other is sent as it is (not trimmed). The server's `NULLIF($n, '')` turns `""` into NULL but keeps
    /// `"  "`, which would overwrite the stored value with blanks. `ProFavoriteEpisodeRequest` and `ProPlaybackSyncRequest`
    /// both go through it.
    static func present(_ value: String?) -> String? {
        value.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }

    /// What the player knows about the episode it is playing: the item's titles and its artwork URL.
    init(_ item: QueueItem) {
        self.init(rebuiltFrom: item.title, podcastTitle: item.podcastTitle, artUrl: item.artworkUrl)
    }

    /// What a star remembers about its episode (`/episodes/favorite`): the same rule as for a playing
    /// item, read from the snapshot's raw titles. Never `displayTitle`, which turns a missing title into the localized
    /// "Untitled Episode" the Favorites list draws.
    init(_ snapshot: FavoriteEpisodeSnapshot) {
        self.init(rebuiltFrom: snapshot.title, podcastTitle: snapshot.podcastTitle, artUrl: snapshot.artworkUrl)
    }

    /// A title that is only the placeholder a rebuilt item carries (`WireString.unknownEpisode`, `.unknownPodcast`: the
    /// item was made from a server row that had no title) is left out, as an empty one is. It isn't the episode's name, and
    /// the server writes any non-empty title over the stored one, which would also stop it filling the real title in from
    /// the feed when it reads the row. The one copy of that rule: both public initializers go through it.
    private init(rebuiltFrom title: String?, podcastTitle: String?, artUrl: String?) {
        self.init(
            title: title == WireString.unknownEpisode ? nil : title,
            podcastTitle: podcastTitle == WireString.unknownPodcast ? nil : podcastTitle,
            artUrl: artUrl)
    }
}

/// Request body for POST /api/yourpods/playback/sync
struct ProPlaybackSyncRequest: Codable {
    let podcastUrl: String
    let episodeUrl: String
    let episodeGuid: String?
    let positionSec: Double?
    let durationSec: Double?
    let nowPlaying: Bool?
    /// Marks the episode as finished. Server auto-clears `nowPlaying` when set.
    /// `GET /playback/current` excludes completed episodes.
    let completed: Bool?
    /// Device identifier for cross-device now-playing handoff.
    /// Lets the server attribute playback state to a specific device.
    let deviceId: String?
    /// Client event time: the wall-clock instant this device's playback state last
    /// changed. Encoded as an RFC3339 / ISO8601 string. The server
    /// honors the newest event time, so a stale offline device cannot clobber newer
    /// cross-device state. Omitted when nil (legacy arrival-time behavior).
    let clientUpdatedAt: Date?
    /// CAS baseline — the `version` this client last **agreed** with the server on
    /// Tri-state, and it has to stay tri-state on the wire:
    ///
    /// - `nil`  → key omitted → legacy last-write-wins (gPodder bridge, early builds)
    /// - `0`    → "I believe no row exists" — conflicts against any existing row
    /// - `N`    → "I last agreed at N" — the write lands only if the row still carries N
    ///
    /// `0` and omitted are read as different things by the server (`*int64`), so
    /// collapsing them client-side would turn every legacy push into a fresh-install
    /// claim. `encodeIfPresent` preserves the distinction; a plain `encode` would not.
    let baseVersion: Int64?
    /// The episode's title, its show's title and its artwork URL, so the web player can list the row. Each is
    /// omitted when nil, empty or whitespace-only, and the shared encoder's snake case spells them `title`, `podcast_title` and `art_url`.
    let title: String?
    let podcastTitle: String?
    let artUrl: String?

    init(
        podcastUrl: String,
        episodeUrl: String,
        episodeGuid: String?,
        positionSec: Double?,
        durationSec: Double?,
        nowPlaying: Bool? = nil,
        completed: Bool? = nil,
        deviceId: String? = nil,
        clientUpdatedAt: Date? = nil,
        baseVersion: Int64? = nil,
        title: String? = nil,
        podcastTitle: String? = nil,
        artUrl: String? = nil
    ) {
        self.podcastUrl = podcastUrl
        self.episodeUrl = episodeUrl
        self.episodeGuid = episodeGuid
        self.positionSec = positionSec
        self.durationSec = durationSec
        self.nowPlaying = nowPlaying
        self.completed = completed
        self.deviceId = deviceId
        self.clientUpdatedAt = clientUpdatedAt
        self.baseVersion = baseVersion
        self.title = title
        self.podcastTitle = podcastTitle
        self.artUrl = artUrl
    }

    /// Custom encoding that omits nil fields entirely (instead of sending `"key": null`).
    /// Some servers reject or crash on unexpected null fields.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(podcastUrl, forKey: .podcastUrl)
        try container.encode(episodeUrl, forKey: .episodeUrl)
        // The guid is sent only when it is a real one: not blank, and not the episode's own address. An episode kept under its
        // audio URL (a star or an action that arrived with no GUID) carries that URL as its guid, `parsePlaybackItem` takes
        // any string, and both write arms store `COALESCE(EXCLUDED.episode_guid, stored)`: the URL would replace the real
        // GUID (confirmed by the server side). One rule here serves the single form, the array form and the
        // action upload, which all encode this type.
        if let guid = PlaybackRowMetadata.present(episodeGuid), guid != episodeUrl {
            try container.encode(guid, forKey: .episodeGuid)
        }
        // The sync contract: absent, never `null`, when the device cannot say when it
        // observed a playhead. The server keeps the stored position only for a missing key.
        try container.encodeIfPresent(positionSec, forKey: .positionSec)
        try container.encodeIfPresent(durationSec, forKey: .durationSec)
        try container.encodeIfPresent(nowPlaying, forKey: .nowPlaying)
        try container.encodeIfPresent(completed, forKey: .completed)
        try container.encodeIfPresent(deviceId, forKey: .deviceId)
        // Encode the client event time as an RFC3339 / ISO8601 string
        // (with fractional seconds), omitted entirely when nil.
        if let clientUpdatedAt {
            try container.encode(Self.iso8601.string(from: clientUpdatedAt), forKey: .clientUpdatedAt)
        }
        // `encodeIfPresent`, never `encode(baseVersion ?? 0)`. Absent means legacy
        // last-write-wins; 0 is a positive claim that no row exists. A push that means
        // the former and says the latter conflicts on every episode it owns.
        try container.encodeIfPresent(baseVersion, forKey: .baseVersion)
        // What the row says about its episode. A nil is a key left out, and so is an empty or whitespace-only
        // string, which says nothing about the episode (`PlaybackRowMetadata.present`, the star body's rule too). The shared
        // encoder's snake case spells the keys `title`, `podcast_title`, `art_url`.
        for (value, key) in [(title, CodingKeys.title), (podcastTitle, .podcastTitle), (artUrl, .artUrl)] {
            if let value = PlaybackRowMetadata.present(value) { try container.encode(value, forKey: key) }
        }
    }

    /// ISO8601 formatter for the client event time. Fractional seconds give the
    /// server sub-second ordering precision between near-simultaneous device writes.
    // Concurrency-safety: configured once in the initializer closure and never mutated;
    // assumes a configured ISO8601DateFormatter is safe to share (the SDK documents that for DateFormatter only).
    private nonisolated(unsafe) static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

/// Response body for POST /api/yourpods/playback/sync.
///
/// ```json
/// {"message":"synced","count":49,
///  "accepted":[{"episodeUrl":"…","version":42}],
///  "conflicts":[{"episodeUrl":"…","server":{"positionSec":2167.4,"completed":true,
///                                           "nowPlaying":false,"version":12}}]}
/// ```
///
/// Always **HTTP 200**, including an all-conflicts batch. Playback is per-episode partial
/// success — 50 items with one stale baseline commits 49 and reports one conflict — so a
/// conflict is an honest answer with work attached, not a failed request. (Queue CAS
/// answers 409 because it replaces the queue atomically. Different shape, different code.)
struct ProPlaybackSyncResponse: Codable, Equatable {
    /// Items **accepted** — `len(accepted)` server-side, not the size of the batch sent.
    /// A partial batch answers 200 with a short count; an all-conflict batch answers 200
    /// with `0`. Neither is an error, so this is a statistic and never a success test.
    let count: Int
    let accepted: [Accepted]
    let conflicts: [Conflict]

    struct Accepted: Codable, Equatable {
        /// Echoed byte-for-byte. The client has no other key to map
        /// an ack back to the episode it pushed, so any normalization here — percent
        /// decoding, host case folding, a dropped query — leaves the row dirty forever.
        let episodeUrl: String
        /// The version the row now carries. `syncedVersion` advances to this **on the
        /// ack** — never on receipt of a conflict payload, which would claim agreement on
        /// a value the server does not hold.
        let version: Int64
        /// The `completed` flag the ROW ended up with, which is not always the one this
        /// push asserted. A completion is pushed versionless by
        /// design — it carries a decision the user already made and must land rather than
        /// conflict — so it goes through the server's merge, where a strictly-older event
        /// time keeps the stored flag. `positionSec` cannot stand in for this: the two
        /// columns have separate predicates, and a completion for an episode with no known
        /// duration pushes position 0, which never lands.
        ///
        /// Optional because the deployed server predates the field. `nil` means "no
        /// opinion" and callers fall back to what they asserted — the behaviour before the
        /// field existed. It is NOT `false`: decoding absent as `false` would tell every
        /// client its completions are being discarded.
        let completed: Bool?
        /// The position the ROW holds after the write (sent by newer servers). It is
        /// not always the one this push asserted: a versioned push whose `clientUpdatedAt` is strictly older than the
        /// row's keeps the stored position, is accepted anyway, and bumps the version. "A client whose pushed position
        /// differs from the ack's adopts the ack's position and records the episode clean."
        ///
        /// Optional because a deployment predating the field, and a gPodder-written row, send none. `nil` is "no
        /// opinion", never `0`: decoding absent as zero would tell every client to rewind to the start.
        let positionSec: Double?
        /// The `now_playing` flag the ROW holds after the write (an older server sends none). For a
        /// stop (`nowPlaying: false`), `true` means a newer claim kept the stop out. That answer is final: the stop is dropped
        /// from the outbox, never replayed, because each versioned replay would be accepted and bump the
        /// version under the playing device. The outbox retires an accepted stop either way. What the value changes is the
        /// baseline: a value other than the one pushed names a row this device does not hold, so `PlaybackSyncCoordinator`
        /// keeps the prior baseline instead of recording this ack's `version`.
        ///
        /// Optional: `nil` is "no opinion", never `false`.
        let nowPlaying: Bool?

        init(episodeUrl: String, version: Int64, completed: Bool? = nil, positionSec: Double? = nil, nowPlaying: Bool? = nil) {
            self.episodeUrl = episodeUrl
            self.version = version
            self.completed = completed
            self.positionSec = positionSec
            self.nowPlaying = nowPlaying
        }
    }

    struct Conflict: Codable, Equatable {
        let episodeUrl: String
        let server: ServerState

        /// The server's current state: the other side of the conflict, which this push did not overwrite.
        struct ServerState: Codable, Equatable {
            let positionSec: Double
            let completed: Bool
            /// Required, not decorative: ladder steps (b) and (c) cannot be evaluated
            /// without it, and a dropped `false` is indistinguishable from a dropped `true`.
            let nowPlaying: Bool
            let version: Int64

            /// Bridge into `PlaybackReconciler`'s input type.
            var asPlaybackConflict: ServerPlaybackConflict {
                ServerPlaybackConflict(
                    positionSec: positionSec,
                    completed: completed,
                    nowPlaying: nowPlaying,
                    version: version
                )
            }
        }
    }

    /// Tolerant by design. An older deployment answers
    /// `{"message":"synced","count":1}` with no arrays at all; throwing there would break
    /// every push against an un-migrated server, turning a rollout ordering problem into
    /// total playback-sync loss. Absent arrays mean "this server has nothing to say about
    /// CAS", which is exactly an empty list.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        count = try c.decodeIfPresent(Int.self, forKey: .count) ?? 0
        accepted = try c.decodeIfPresent([Accepted].self, forKey: .accepted) ?? []
        conflicts = try c.decodeIfPresent([Conflict].self, forKey: .conflicts) ?? []
    }

    init(count: Int, accepted: [Accepted], conflicts: [Conflict]) {
        self.count = count
        self.accepted = accepted
        self.conflicts = conflicts
    }
}

// MARK: - Subscriptions

/// Request body for POST /api/yourpods/subscriptions/add
struct ProSubscriptionAddRequest: Codable {
    let podcastUrl: String
}

/// Request body for POST /api/yourpods/subscriptions/remove
struct ProSubscriptionRemoveRequest: Codable {
    let podcastUrl: String
}

// MARK: - Settings

// v1 `ProGlobalSettings` removed — global settings use v2 `ProProfileSettings`.

/// Server response for GET /api/yourpods/settings/profile (v2)
struct ProProfileSettings: Codable {
    let profileName: String
    let payload: [String: AnyCodableValue]?
    let updatedAt: String?

    /// Resolved payload dict — always non-optional for convenience.
    var resolvedPayload: [String: AnyCodableValue] { payload ?? [:] }
}

/// Entry in GET /api/yourpods/settings/profiles list
struct ProProfileInfo: Codable {
    let profileName: String
    let updatedAt: String?
}

/// Per-podcast settings from GET /api/yourpods/settings/profile/podcasts (v2)
struct ProPodcastSetting: Codable {
    let podcastUrl: String
    let payload: [String: AnyCodableValue]?
    // Fallback key — v2 responses use `payload`, but legacy responses may use `settings`.
    let settings: [String: AnyCodableValue]?
    let updatedAt: String?

    /// Resolved payload: prefer `payload`, fall back to `settings` for legacy responses.
    var resolvedPayload: [String: AnyCodableValue] {
        payload ?? settings ?? [:]
    }
}

// v1 `ProEpisodeSetting` removed — no v2 equivalent exists.
// Episode-level overrides (per-episode played/starred state) are handled
// by episode actions and queue sync, not a separate settings endpoint.

// MARK: - Hidden Episodes

/// Request body for POST /api/yourpods/episodes/hide.
/// Accepts single object or array of these.
struct ProHideEpisodeRequest: Codable {
    let episodeUrl: String
    let podcastUrl: String
}

/// Response from POST /api/yourpods/episodes/hide or /unhide.
struct ProHideResponse: Codable {
    let message: String
    let count: Int?
}

// MARK: - Favorite Episodes

/// Request body for POST /api/yourpods/episodes/favorite.
/// Accepts single object or array of these, exactly like the hide pair.
///
/// `podcastUrl` is ignored by /unfavorite but is sent on both for symmetry —
/// the server keys on `(user_id, episode_url)`.
///
/// A star may also carry the episode's display metadata: its guid, its title, its show's title and its artwork URL
/// (newer servers). With them the server can name a starred episode after the publisher drops it
/// from the feed, where a bare star lists as a bare address. Each is optional, and the body is camelCase only, like the
/// rest of this endpoint. The server stores `COALESCE(NULLIF(new, ''), stored)`: a non-empty value replaces what it holds
/// and an empty or absent one never erases it, so a key with nothing to say is left out, never sent empty or as `null`.
struct ProFavoriteEpisodeRequest: Codable {
    let episodeUrl: String
    let podcastUrl: String
    let title: String?
    let podcastTitle: String?
    let artUrl: String?
    let episodeGuid: String?

    /// - Note: no default values. A construction site that forgets the metadata would send a bare star and look exactly
    ///   like working code, so each site says what it has, and a bare star is four `nil`s.
    ///
    /// A title, show, artwork URL or guid that is empty or only whitespace is left out, and any other is sent as it is (not
    /// trimmed). The server's `NULLIF($n, '')` turns `""` into NULL but keeps `"  "`, which would overwrite the stored value
    /// with blanks.
    ///
    /// An `episodeGuid` equal to `episodeUrl` is left out. A star that arrived by sync with no GUID is kept under its audio
    /// URL, and the server writes a star's `episodeGuid` into the playback row's own `episode_guid`
    /// (`COALESCE(EXCLUDED.episode_guid, stored)`), so the URL would replace the episode's real GUID.
    init(episodeUrl: String, podcastUrl: String, title: String?, podcastTitle: String?, artUrl: String?, episodeGuid: String?) {
        self.episodeUrl = episodeUrl
        self.podcastUrl = podcastUrl
        self.title = PlaybackRowMetadata.present(title)
        self.podcastTitle = PlaybackRowMetadata.present(podcastTitle)
        self.artUrl = PlaybackRowMetadata.present(artUrl)
        self.episodeGuid = episodeGuid == episodeUrl ? nil : PlaybackRowMetadata.present(episodeGuid)
    }

    /// A star carrying what its `snapshot` remembers about the episode, and the `episodeGuid` the star is kept under (not sent
    /// when that key is the audio URL: see the designated init).
    ///
    /// A star with no snapshot is the bare shape, with no guid either: nothing is known about the episode beyond where it is.
    /// The titles go through `PlaybackRowMetadata`, so the placeholder names a rebuilt item carries are left out as they are
    /// on a playback row (the server would store them over the real titles).
    init(episodeUrl: String, podcastUrl: String, snapshot: FavoriteEpisodeSnapshot?, episodeGuid: String?) {
        guard let snapshot else {
            self.init(episodeUrl: episodeUrl, podcastUrl: podcastUrl, title: nil, podcastTitle: nil, artUrl: nil, episodeGuid: nil)
            return
        }
        let metadata = PlaybackRowMetadata(snapshot)
        self.init(episodeUrl: episodeUrl, podcastUrl: podcastUrl, title: metadata.title, podcastTitle: metadata.podcastTitle,
                  artUrl: metadata.artUrl, episodeGuid: episodeGuid)
    }
}

// MARK: - Sync Conflicts

/// One entry in the `conflicts` array of GET /api/yourpods/sync-conflicts.
///
/// Field-for-field with the server handler's response struct:
///
/// ```go
/// EpisodeURL      string  `json:"episodeUrl"`
/// EpisodeGUID     *string `json:"episodeGuid,omitempty"`
/// PodcastURL      string  `json:"podcastUrl"`
/// LocalPosition   float64 `json:"localPosition"`
/// ServerPosition  float64 `json:"serverPosition"`
/// Duration        float64 `json:"duration"`
/// OccurrenceCount int     `json:"occurrenceCount"`
/// UpdatedAt       string  `json:"updatedAt"`
/// EpisodeTitle    string  `json:"episodeTitle,omitempty"`
/// PodcastTitle    string  `json:"podcastTitle,omitempty"`
/// ArtURL          string  `json:"artUrl,omitempty"`
/// ```
///
/// There is **no `id`**, and never has been — every revision of the handler
/// emits this same key set. A non-optional `id: Int` here made every non-empty response throw
/// `keyNotFound`, which `ProSyncOrchestrator` step 5f catches and logs, so
/// server-side conflicts were silently absent rather than visibly broken —
/// and `resolveConflict` / `resolveUrlRewrite`, whose only call paths are fed
/// by this response, were unreachable.
///
/// The positions are Go `float64` and marshal with a decimal part whenever the
/// stored position is not a whole second; decoding those into `Int?` throws
/// `typeMismatch` (a present key of the wrong type is an error, not a `nil`).
/// The client narrows to `Int` at the `SyncConflict` boundary instead.
///
/// The name mismatches were `devicePosition` (server: `localPosition`) and
/// `createdAt` (server: `updatedAt`). Both are underscore-free, so
/// `.convertFromSnakeCase` left them untouched and no casing sweep could have
/// found them.
///
/// Every field except `episodeUrl` is optional: `enrichSyncConflict` backfills the
/// metadata from RSS on the GET, so a row read before that fetch lands carries none.
struct ProServerConflict: Codable, Sendable {
    let episodeUrl: String
    let episodeGuid: String?
    let podcastUrl: String?
    /// Position asserted by `deviceId`. The server's key is `localPosition`; "local"
    /// means the device that authored the row, NOT necessarily the one reading it.
    let localPosition: Double?
    let serverPosition: Double?
    let duration: Double?
    /// Which device asserted `localPosition`. Nil for rows written by
    /// the gPodder bridge, where the local side is YourPods itself rather than a device.
    /// Compare against this device's own id before labelling a position "This Device".
    let deviceId: String?
    /// Whether the server holds this episode as finished.
    ///
    /// **Optional because the deployed server predates it.** A completed row stores
    /// `position_sec = duration`, so without this the sheet shows `1:00:00` and asks the
    /// user to compare a position against a number that is not one. Absent means "not
    /// known to be played" — never `true`.
    let serverCompleted: Bool?
    let occurrenceCount: Int?
    let updatedAt: String?
    /// Server-side RSS enrichment, added so clients stop rendering hashed
    /// filenames in the conflict sheet. Omitted when
    /// the server could not resolve the feed.
    let episodeTitle: String?
    let podcastTitle: String?
    let artUrl: String?
}

/// One entry in the `urlRewrites` array of GET /api/yourpods/sync-conflicts.
///
/// A *different shape* from `ProServerConflict`, not a variant of it:
///
/// ```go
/// OldURL          string `json:"oldUrl"`
/// NewURL          string `json:"newUrl"`
/// OccurrenceCount int    `json:"occurrenceCount"`
/// UpdatedAt       string `json:"updatedAt"`
/// ```
///
/// The `"url_rewrite:"` prefix and the `duration == -1` sentinel are the
/// server's *internal* storage convention: the handler splits the two kinds
/// apart and strips the prefix before marshalling, so neither ever reaches the
/// wire. Decoding this array as `[ProServerConflict]` additionally demanded an
/// `episodeUrl` the item does not carry — so a single rewrite made the whole
/// response fail to decode and took the position conflicts down with it.
struct ProServerURLRewrite: Codable, Sendable {
    let oldUrl: String
    let newUrl: String
    let occurrenceCount: Int?
    let updatedAt: String?
}

/// Response from GET /api/yourpods/sync-conflicts.
struct ProSyncConflictsResponse: Codable, Sendable {
    let conflicts: [ProServerConflict]
    let urlRewrites: [ProServerURLRewrite]
    let total: Int
}

/// Request body for POST /api/yourpods/sync-conflicts/resolve — the sync contract,
/// the authoritative (explicit-position) shape.
///
/// **Only for a conflict the server never recorded** — one this
/// device detected itself, which has no stored row for the side-naming shape to read.
/// A conflict that came from `GET /sync-conflicts` uses `ProResolveConflictBySideRequest`
/// instead: this shape consults no row and passes no compare-and-set,
/// so it writes whatever the sheet showed, however long ago that was.
///
/// (Historically the side-naming shape failed silently — a snake_case body 400'd and a
/// GUID in `episodeUrl` 404'd — which is why every resolve once went through this shape.
/// Both were fixed server-side: rule 7 matches URL-then-GUID and rule 8 reads both
/// casings.)
///
/// `duration` is the server's only evidence that the position is short of the end, and
/// therefore the only thing that can clear a stale `completed`. Leave it nil when
/// unknown — never 0, which is not "missing" to a `position >= duration` comparison but
/// a duration every position exceeds.
///
/// Wire format is camelCase — the handler's tags are `episodeUrl`/`podcastUrl`/
/// `position`/`duration`; see
/// `YourPodsProClient.camelCaseEncoder()`. There is deliberately no `episodeGuid`:
/// the server keys the delete on `episodeUrl`, and the stand-in GUID the old shape
/// sent could overwrite a real stored GUID through the column's `COALESCE`.
struct ProResolveConflictRequest: Codable {
    let episodeUrl: String
    let podcastUrl: String?
    let position: Int
    let duration: Int?
}

/// Which side of a STORED conflict row a resolution names — the wire vocabulary of
/// `POST /sync-conflicts/resolve`'s side-naming shape (`normalizeConflictSide` on
/// the server; `"device"` is a legacy alias nothing sends).
///
/// ⚠️ `local` is the row's `localPosition`: the position its **author** asserted (the
/// row's `deviceId`), or YourPods' own stored position on a bridge row. It is "this
/// device" only when that author is this install. The sheet's left button shows
/// `localPosition` whoever wrote it, so it names `local` in every case — see
/// `ConflictResolution.wireSide`.
enum ConflictSide: String, Codable, Sendable {
    case local
    case server
}

/// Request body for POST /api/yourpods/sync-conflicts/resolve — the SIDE-NAMING shape,
/// for a conflict the server recorded.
///
/// Only this shape reaches the handler's revalidation: `ResolveSyncConflict` re-prunes the
/// row against live `playback_states`, answers `409 conflict_stale` when it no longer
/// describes current state, and compare-and-sets the write against the server position
/// it validated — all inside `if position == nil`. So there is deliberately no `position`
/// here: its presence alone selects the unconditional explicit-position write, which is
/// how a sheet left open overwrote newer progress on every device.
///
/// camelCase (`decodeResolveBody` reads `episodeUrl`/`episode_url` and `resolution`).
struct ProResolveConflictBySideRequest: Codable {
    let episodeUrl: String
    let resolution: ConflictSide
}

/// Request body for POST /api/yourpods/sync-conflicts/resolve-all.
///
/// The property is named `strategy`, not `resolution`, because that is the field
/// the handler decodes (`Strategy string json:"strategy"`) — a `CodingKeys`
/// mapping would have left the Swift name disagreeing with the wire, which is
/// the divergence that hid this bug in the first place.
struct ProResolveAllConflictsRequest: Codable {
    let strategy: String  // "local" | "server"
}

/// Request body for POST /api/yourpods/sync-conflicts/resolve-url-rewrite.
///
/// Mirrors the handler's anonymous struct exactly:
/// `oldUrl`, `newUrl`, `accept`. Wire format is camelCase; see
/// `YourPodsProClient.camelCaseEncoder()`.
///
/// `accept` is **not** optional and has no default. It gates the only thing the
/// endpoint does beyond clearing the conflict:
///
/// ```go
/// if body.Accept && body.NewURL != "" { /* swap the subscription */ }
/// ```
///
/// The field was missing from this struct entirely. Nothing was mis-recorded
/// because of it — the same request also carried `old_url`/`new_url`, so the
/// handler 400'd before decoding mattered — but it made a casing-only fix
/// actively harmful: Go decodes an absent bool as `false`, so the first request
/// that ever reached the handler would have cleared the conflict, left the
/// subscription on the old URL, and answered "url rewrite rejected" for a
/// rewrite the user accepted. Anything that makes the value implicit invites
/// that back.
struct ProResolveUrlRewriteRequest: Codable {
    let oldUrl: String
    let newUrl: String
    /// `true` = adopt the server's new URL; `false` = keep the local one.
    ///
    /// **Required, and it is not a formality.** The handler reads `Accept bool json:"accept"`
    /// and renames the subscription only when it is true. Go decodes an absent bool to its
    /// zero value, so omitting this field is not "unspecified" — it is an explicit reject.
    /// iOS omitted it entirely, which meant every Accept the user ever tapped reached the
    /// server as a Reject: the local library renamed the feed, the server kept the old URL,
    /// and newer servers also record a permanent rejection that stops the prompt ever
    /// being offered again.
    let accept: Bool
}

/// Response from POST /api/yourpods/sync-conflicts/resolve-url-rewrite.
///
/// The handler returns `map[string]string{"message": "url rewrite accepted"}`
/// (or `"… rejected"`); newer servers also return `updated` (rows moved).
///
/// **Every field is optional by design.** The success signal for this endpoint is the HTTP
/// status — `performPOST` throws on anything non-2xx — so nothing in the body is load-bearing
/// and a decode failure must never be able to turn a successful rename into a reported one.
/// This is not hypothetical: iOS shipped a required `affected` that **no deployment has ever
/// returned**, so a fully successful resolve threw on decode and was logged as a failure.
struct ProResolveUrlRewriteResponse: Codable {
    let message: String?
    /// Rows actually moved. Informational — `0` is a real, successful outcome meaning the
    /// rename matched nothing, and is worth surfacing rather than hiding behind a 200.
    let updated: Int?
}

/// Event types for POST /api/yourpods/stats/events
enum ProStatsEventType: String, Codable {
    case listen       = "listen"
    case skipManual   = "skip_manual"
    case skipAuto     = "skip_auto"
    case skipChapter  = "skip_chapter"
}

/// A single listening or skip event buffered locally and uploaded in batch.
///
/// Wire format is camelCase — see `YourPodsProClient.camelCaseEncoder()`.
struct ProStatsEvent: Codable {
    /// Client-generated UUID v4 for server-side deduplication.
    /// Ships as `clientUuid` (see `CodingKeys`), the server's `ON CONFLICT` key.
    let id: String
    /// ISO 8601 (RFC 3339) timestamp when the client created the event.
    ///
    /// The server stores it as the event's time (`statsEventTime`, called by the
    /// stats-events ingest handler), and stats bucket days by it,
    /// so a batch held in the buffer across failed flushes still lands on the day
    /// it was listened. A stamp ahead of the server's clock, a missing stamp and
    /// one that is not RFC 3339 all fall back to the time the batch arrived.
    let timestamp: String
    let podcastUrl: String?
    let episodeUrl: String
    let episodeGuid: String?
    let eventType: ProStatsEventType
    /// Start position of the segment (seconds).
    let fromPosSec: Double
    /// End position of the segment (seconds).
    let toPosSec: Double
    /// Wall clock time spent (seconds); 0 for instant skip events.
    let durationSec: Double
    /// Content time covered at any playback speed (seconds).
    let contentSec: Double
    /// Playback speed at time of event.
    let speed: Double
    let deviceId: String
    /// `true` = real listening; `false` = a skip or a manual mark-played
    /// (the server's documented meaning).
    ///
    /// Derived from `eventType` at construction and deliberately has no
    /// initialiser parameter, so no call site can label a real listen segment as
    /// not-actually-played. All three producers agree with the mapping:
    /// `PlayerManager.closeAndRecordSegment` emits `.listen` only for a measured
    /// wall-clock playback segment, and `skipToNext`/`skipToPrevious` emit
    /// `.skipManual`. iOS previously omitted the field entirely, so every real
    /// iOS listen was stored `false`.
    let actuallyPlayed: Bool

    /// Wire keys for `POST /api/yourpods/stats/events`. Only `id` differs from
    /// the property name: the server reads the dedup UUID as `clientUuid` and
    /// dedups on it (`ON CONFLICT (client_uuid)`), so under `id` it was silently
    /// dropped and a retried batch double-counted.
    enum CodingKeys: String, CodingKey {
        case id = "clientUuid"
        case timestamp
        case podcastUrl
        case episodeUrl
        case episodeGuid
        case eventType
        case fromPosSec
        case toPosSec
        case durationSec
        case contentSec
        case speed
        case deviceId
        case actuallyPlayed
    }

    // Concurrency-safety: configured once in the initializer closure and never mutated;
    // assumes a configured ISO8601DateFormatter is safe to share (the SDK documents that for DateFormatter only).
    private nonisolated(unsafe) static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    
    init(
        podcastUrl: String?,
        episodeUrl: String,
        episodeGuid: String?,
        eventType: ProStatsEventType,
        fromPosSec: Double,
        toPosSec: Double,
        durationSec: Double,
        contentSec: Double,
        speed: Double,
        deviceId: String
    ) {
        self.id = UUID().uuidString
        self.timestamp = Self.isoFormatter.string(from: Date())
        self.podcastUrl = podcastUrl
        self.episodeUrl = episodeUrl
        self.episodeGuid = episodeGuid
        self.eventType = eventType
        self.fromPosSec = fromPosSec
        self.toPosSec = toPosSec
        self.durationSec = durationSec
        self.contentSec = contentSec
        self.speed = speed
        self.deviceId = deviceId
        self.actuallyPlayed = (eventType == .listen)
    }

    /// Custom encoding that omits nil fields entirely.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encodeIfPresent(podcastUrl, forKey: .podcastUrl)
        try container.encode(episodeUrl, forKey: .episodeUrl)
        try container.encodeIfPresent(episodeGuid, forKey: .episodeGuid)
        try container.encode(eventType, forKey: .eventType)
        try container.encode(fromPosSec, forKey: .fromPosSec)
        try container.encode(toPosSec, forKey: .toPosSec)
        try container.encode(durationSec, forKey: .durationSec)
        try container.encode(contentSec, forKey: .contentSec)
        try container.encode(speed, forKey: .speed)
        try container.encode(deviceId, forKey: .deviceId)
        try container.encode(actuallyPlayed, forKey: .actuallyPlayed)
    }
}

/// Top podcast entry in the stats response.
struct ProTopPodcastStat: Codable {
    let podcastUrl: String
    let listenTimeSec: Double
    let episodeCount: Int
}

/// Aggregated listening stats from GET /api/yourpods/stats.
///
/// Basic fields (`totalListenTimeSec`, `uniqueEpisodes`, `uniquePodcasts`)
/// are always present for both Sync and Pro tiers. Pro-only fields
/// (skip breakdowns, content time) are optional and absent in Sync-tier responses.
struct ProStats: Codable {
    let totalListenTimeSec: Double
    let totalContentTimeSec: Double?        // Pro only
    let totalSkippedSec: Double?            // Pro only
    let manualSkipsSec: Double?             // Pro only
    let autoSkipsSec: Double?               // Pro only
    let chapterSkipsSec: Double?            // Pro only
    let manualSkipCount: Int?               // Pro only
    let autoSkipCount: Int?                 // Pro only
    let chapterSkipCount: Int?              // Pro only
    let uniqueEpisodes: Int
    let uniquePodcasts: Int
}

/// A single day's aggregated listening data from the `dailyTrend` array (Pro only).
struct DailyTrendEntry: Codable, Identifiable {
    let date: String            // "2026-05-05"
    let listenTimeSec: Double
    let episodeCount: Int

    var id: String { date }
}

/// Full response for GET /api/yourpods/stats.
///
/// The `tier` field determines which UI to render:
/// - `"sync"` → basic stat cards (listen time, episodes, podcasts, streak)
/// - `"pro"` → full dashboard (+ skip breakdown, daily trend chart, top podcasts)
struct ProStatsResponse: Codable {
    let tier: String                        // "sync" or "pro"
    let since: String?
    let streak: Int?
    let stats: ProStats
    let topPodcasts: [ProTopPodcastStat]?   // nil for sync tier
    let dailyTrend: [DailyTrendEntry]?      // nil for sync tier
}

// MARK: - Session

/// Server response for POST /auth/session
struct ProSessionResponse: Codable {
    let user: ProUser
    let appPassword: ProAppPassword?
    let isNewUser: Bool?
    /// Account tier from the server: "pending", "sync", or "pro".
    /// Optional for backward compatibility with older servers that omit it.
    let accountTier: String?
    /// The durable early-adopter flag. Drives *pricing* eligibility, NOT entitlement —
    /// a lapsed early adopter keeps this flag but is no longer Pro. Never derive Pro
    /// from it locally (see `isProEntitled`).
    let isEarlyAdopter: Bool?
    /// The server's authoritative Pro verdict (POST /auth/session `isPro`). The server
    /// is the single source of truth; prefer this over any local re-derivation.
    /// Optional so a legacy server that omits it still decodes.
    let isPro: Bool?
    /// Whether to surface the `early_adopter` offering vs the `default` one.
    /// A server pricing-window decision (`is_early_adopter` OR within the launch window)
    /// so web and app agree on who gets the early price. Optional on legacy servers.
    let earlyAdopterPricingEligible: Bool?

    /// The YourPods Ultra flag, `POST /auth/session` `ultra`. ADVISORY only: it can be
    /// five minutes stale, and the enriched 402 (`requiredTier:"ultra"`) on an Ultra route stays
    /// authoritative. Absent = an older server = false. Unpersisted on the device. `ultra` has no
    /// underscore, so the client's `.convertFromSnakeCase` decoder passes it through unchanged.
    let ultra: Bool?

    /// Whether the server's Ultra ratings switch is on (the sync contract `ultraRatingsOpen`), `POST /auth/session`. ADVISORY
    /// only, like `ultra`: it can be five minutes stale, and the `403 ratings_closed` on a feedback route stays the gate. Absent = an
    /// older server = false. Unpersisted on the device. It is the same switch for every account, and iOS reads it only for the surface
    /// tied to no episode (the data-transparency ratings row). `ultraRatingsOpen` has no underscore, so the client's
    /// `.convertFromSnakeCase` decoder passes it through unchanged.
    let ultraRatingsOpen: Bool?

    /// The account's latest Ultra history purge (the sync contract `ultraPurgedAt`), an RFC 3339 UTC string, `POST /auth/session`.
    /// Absent until the account first purges, and from an older server. Kept as sent: `UltraPurgeClock.parse` reads it, and the
    /// purger compares it as a time. `ultraPurgedAt` has no underscore, so the client's `.convertFromSnakeCase` decoder passes it through.
    var ultraPurgedAt: String? = nil

    /// `ultra`, true only together with Pro. The server sets `ultra` true only when the same answer's `isPro`
    /// is true; re-applying it here means a contradictory answer can never enable Ultra without Pro.
    var isUltra: Bool { (ultra ?? false) && isProEntitled }

    /// Whether this account is entitled to Pro features.
    /// Honors the server's authoritative `isPro` when present; otherwise falls back to
    /// the tier alone. The durable `isEarlyAdopter` flag is deliberately NOT consulted —
    /// pricing eligibility (`earlyAdopterPricingEligible`) is a separate concern, and
    /// treating the flag as entitlement leaves lapsed early adopters permanently "Pro".
    var isProEntitled: Bool {
        isPro ?? (accountTier == "pro")
    }
}

/// User info from session response.
struct ProUser: Codable {
    let id: String
    let email: String
    /// Firebase Auth UID — RevenueCat's `appUserID`. Ties a web purchase and an
    /// app (App Store) purchase to the same RevenueCat customer and server account.
    /// Optional so a legacy server response without it still decodes.
    let firebaseUid: String?
}

/// App password from session response (for legacy gPodder compat).
struct ProAppPassword: Codable {
    let id: String
    let password: String
    let server: String
    let username: String
}

// MARK: - Groups

/// A single podcast library group (folder).
/// UUIDs are client-generated and stable across renames and reorders.
struct ProGroup: Codable, Equatable {
    let id: String
    var name: String
    var sortOrder: Int
    var iconName: String?
    var colorHex: String?
}

/// A podcast→group assignment.
struct ProGroupAssignment: Codable, Equatable {
    let podcastUrl: String
    let groupId: String?
}

/// Server response for GET /api/yourpods/groups
struct ProGroupsResponse: Codable {
    let profileName: String
    let groups: [ProGroup]
    let timestamp: String?
    /// Groups CAS version (the sync contract groups). Absent on a server that predates
    /// the version token; a nil value is a legitimate "unversioned" push target for
    /// `POST /groups/sync`'s `baseVersion`, not an error.
    let groupsVersion: Int64?
}

/// Server response for GET /api/yourpods/groups/assignments
struct ProGroupAssignmentsResponse: Codable {
    let profileName: String
    let assignments: [ProGroupAssignment]
    let timestamp: String?
    /// The assignments CAS version, echoed as `baseVersion` on the push. Independent of
    /// `groupsVersion`. Nil on a body that lacks it, and the caller then pushes nothing.
    let assignmentsVersion: Int64?
}

// MARK: - Migration (legacy)

/// Request body for POST /api/yourpods/migrate
///
/// **camelCase endpoint** — encode with `YourPodsProClient.camelCaseEncoder()`,
/// never the shared `.convertToSnakeCase` encoder. `subscriptions` is a single
/// lowercase word and survives that strategy untouched, so it always imported;
/// `episodeActions` does not, and arrived as `episode_actions`, which the
/// handler has no field for. Go zero-fills the unknown key, so every migration
/// imported the subscriptions and **none** of the listening history.
struct ProMigrateRequest: Codable {
    let subscriptions: [String]
    let episodeActions: [ProMigrateAction]
}

/// One episode action in a migration upload.
///
/// Field-for-field with the server handler's request struct:
///
/// ```go
/// PodcastURL  string  `json:"podcastUrl"`
/// EpisodeURL  string  `json:"episodeUrl"`
/// EpisodeGUID *string `json:"episodeGuid"`
/// Action      string  `json:"action"`
/// PositionSec *int    `json:"positionSec"`
/// TotalSec    *int    `json:"totalSec"`
/// Timestamp   string  `json:"timestamp"`
/// ```
///
/// `timestamp` is a **String**, not a number. Go decodes it into a `string`, and
/// a type mismatch fails the *whole* request body — the handler answers
/// 400 "invalid body" before the subscriptions loop, so a number here loses the
/// subscriptions as well as the history. It must also be RFC 3339 *with* a
/// timezone designator: the handler parses with `time.Parse(time.RFC3339, …)`
/// and falls back to `time.Now()` on any failure, which would re-date a user's
/// entire listening history to the moment of migration.
///
/// `EpisodeAction.started` has no counterpart here — the handler's body struct
/// carries no `startedSec`, so it would be ignored. Adding one is a server change.
struct ProMigrateAction: Codable {
    let podcastUrl: String
    let episodeUrl: String
    let episodeGuid: String?
    let action: String
    let positionSec: Int?
    let totalSec: Int?
    /// RFC 3339 with a timezone designator, e.g. `2025-06-15T14:26:40Z`.
    let timestamp: String
}

/// Server response for POST /api/yourpods/migrate
///
/// The handler's 200 is `{"message", "subscriptionsCount", "episodeActionsCount"}`,
/// sent unconditionally — hence non-optional counts.
/// It has never sent `subscriptionsImported` / `episodeActionsImported`, and
/// `.convertFromSnakeCase` leaves an underscore-free key like
/// `subscriptionsCount` unchanged, so those names could never match and every
/// successful 200 threw `keyNotFound`.
///
/// `CodingKeys` rather than renaming the properties: the wire spelling belongs
/// in one place, next to the quoted handler, while the property names stay the
/// ones the three call sites and the user-facing "Migrated N subscriptions"
/// string read from.
///
/// Note the asymmetry the server bakes in: `episodeActionsCount` counts only
/// successful `InsertEpisodeAction` calls, whereas `subscriptionsCount` is
/// `len(body.Subscriptions)` — the number *accepted for import*, since
/// `UpsertSubscription` errors are discarded.
struct ProMigrateResponse: Codable {
    let subscriptionsImported: Int
    let episodeActionsImported: Int
    let message: String?

    enum CodingKeys: String, CodingKey {
        case subscriptionsImported = "subscriptionsCount"
        case episodeActionsImported = "episodeActionsCount"
        case message
    }
}

// MARK: - Generic JSON Value

/// Type-erased Codable value for settings payloads that contain mixed types.
///
/// `.array` and `.object` exist because settings payloads carry ordered layout
/// arrays (`homeSections`, `navItems`). They are not optional niceties: the
/// server stores the payload as verbatim JSONB, so any client that cannot decode
/// a nested value fails the ENTIRE `GET /settings/profile` decode and silently
/// falls back to "no server view" — losing every setting, not just the new key.
///
/// `Sendable` is declared, not inferred. This enum is recursive, and the compiler's implicit
/// `Sendable` for it depended on how the build split files into compile jobs. On a bad split, a
/// clean build failed with `#MutableGlobalVariable` on `PodcastSettings.useDefaults` and
/// `LayoutItem.quickActions` (`ExplicitSendableGuardTests`).
enum AnyCodableValue: Codable, Hashable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null
    case array([AnyCodableValue])
    case object([String: AnyCodableValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        // Scalar probes first — unchanged order, so existing values decode
        // exactly as before. Collections are attempted only after every scalar
        // has been ruled out, and before the throw.
        if let v = try? container.decode(Bool.self) { self = .bool(v) }
        else if let v = try? container.decode(Int.self) { self = .int(v) }
        else if let v = try? container.decode(Double.self) { self = .double(v) }
        else if let v = try? container.decode(String.self) { self = .string(v) }
        else if container.decodeNil() { self = .null }
        else if let v = try? container.decode([AnyCodableValue].self) { self = .array(v) }
        else if let v = try? container.decode([String: AnyCodableValue].self) { self = .object(v) }
        else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported value type") }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .bool(let v): try container.encode(v)
        case .null: try container.encodeNil()
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        }
    }
}

extension AnyCodableValue {
    /// Numeric value as `Double` (representation-agnostic: `.int`/`.double`).
    var asDouble: Double? {
        switch self {
        case .int(let v): return Double(v)
        case .double(let v): return v
        default: return nil
        }
    }
    /// Numeric value as `Int`, rounding a `.double` to nearest. Out-of-range or
    /// non-finite doubles return `nil` (NOT a trap): `Int(_:)` of a double beyond
    /// `Int64`'s range is an uncatchable fatal error, and a hostile/buggy server
    /// number must never crash a sync (incl. background). `Int(exactly:)` of the
    /// already-rounded value is boundary-correct (handles ±inf, NaN, and the 2^63
    /// edge that a manual `<= Double(Int.max)` range check would miss).
    var asInt: Int? {
        switch self {
        case .int(let v): return v
        case .double(let v): return Int(exactly: v.rounded())
        default: return nil
        }
    }
}

// MARK: - Enriched 402 Response

/// Parsed body from a 402 Payment Required response.
///
/// Server returns this on Pro-gated **reads** for free-tier accounts.
/// Pro **writes** always succeed (data accumulates for upgrade).
struct PaymentRequiredInfo: Codable, Sendable, Equatable {
    /// The server action — e.g. "payment_required".
    let action: String?
    /// Account tier as reported by the server — e.g. "sync", "pro".
    let accountTier: String?
    /// The tier the refused route needs (e.g. `"pro"`). Lets a caller show the right
    /// upsell. Optional: older servers and plain 402s omit it.
    let requiredTier: String?
    /// URL to direct the user for upgrade.
    let upgradeUrl: String?
    /// Endpoints allowed at the current tier (everything else is gated).
    let allowedEndpoints: [String]?
    /// The machine word of a refusal that is not a paywall: `"credits_exhausted"` when an unlock needs
    /// more allowance than the account has left. Absent on every Pro 402.
    let reason: String?
    /// The account's allowance balance when it was refused. Any JSON number.
    let balance: Double?
    /// What the refused unlock would have used. Any JSON number; `UltraCreditsRefusal` rounds it up.
    let needed: Double?
    /// When the allowance renews, RFC 3339 (the wire's own name for it is `refillAt`). Read through
    /// `UltraTime.parse(_:)`.
    let refillAt: String?
}

extension PaymentRequiredInfo {
    /// The five paywall fields decode exactly as the synthesized `init(from:)` always did: a field of the
    /// wrong type fails the whole body. The four allowance fields decode leniently: a wrong-typed or
    /// overflowing value reads as nil. A body that failed to decode here would reach the Ultra store as
    /// `.subscriptionRequired(nil)`, which records a Pro verdict, and an allowance refusal is never evidence
    /// that Pro lapsed.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        action = try container.decodeIfPresent(String.self, forKey: .action)
        accountTier = try container.decodeIfPresent(String.self, forKey: .accountTier)
        requiredTier = try container.decodeIfPresent(String.self, forKey: .requiredTier)
        upgradeUrl = try container.decodeIfPresent(String.self, forKey: .upgradeUrl)
        allowedEndpoints = try container.decodeIfPresent([String].self, forKey: .allowedEndpoints)
        reason = try? container.decodeIfPresent(String.self, forKey: .reason)
        balance = try? container.decodeIfPresent(Double.self, forKey: .balance)
        needed = try? container.decodeIfPresent(Double.self, forKey: .needed)
        refillAt = try? container.decodeIfPresent(String.self, forKey: .refillAt)
    }
}

// MARK: - Annotations (Notes) Sync

/// Request item for `POST /annotations/sync` — matches server push schema.
/// Server upserts by client UUID — safe to retry (idempotent).
struct SyncAnnotationItem: Codable, Sendable {
    let id: String
    let episodeUrl: String
    let podcastUrl: String
    var episodeGuid: String?
    var timestampSec: Double
    var noteText: String
    var chapterTitle: String?
    var chapterStartSec: Double?
    var transcriptText: String?
    var transcriptStartSec: Double?
    var transcriptEndSec: Double?
    var color: String?
    var tags: [String]
    var deleted: Bool
    /// The moment the user last edited — or, for a tombstone, deleted — this note on this
    /// device. With it the server refuses a push older
    /// than its stored edit or delete and counts it in the response's `stale`. Non-optional:
    /// client rule 1 says every item carries it once any does, since a mixed batch makes the
    /// unconditional and the guarded write disagree about the same note. Encoded by
    /// `camelCaseEncoder()` as a fractional RFC 3339 string; a number would read as no stamp.
    let updatedAt: Date
    var snapshot: AnnotationSnapshotInfo?
}

/// Episode metadata snapshot — sent on first annotation for an episode.
/// Server stores in `episode_snapshots` table (deduped by episodeUrl).
struct AnnotationSnapshotInfo: Codable, Sendable {
    let podcastTitle: String
    let episodeTitle: String
    var artUrl: String?
    var description: String?
    var durationSec: Double?
    var transcriptUrl: String?
}

/// Response from `POST /annotations/sync` AND `GET /annotations?since=`.
///
/// Shape differs slightly between endpoints:
/// - POST includes `synced`, `dropped`, and `syncedAt`.
/// - GET may omit `syncedAt` (and always omits `synced`/`dropped`).
/// All fields that may be absent are optional.
///
/// **POST response returns FULL state** (all user annotations), not delta-since.
/// The `syncedAt` cursor (when present) is for subsequent `GET ?since=` pulls.
struct AnnotationSyncResponse: Codable, Sendable {
    let synced: Int?
    let dropped: Int?
    let annotations: [AnnotationDeltaItem]
    /// The delta cursor, kept as the server's own string. Never parse or
    /// re-format it: it carries fractional seconds and the `?since=` compare is
    /// inclusive, so a floored cursor re-serves the same page forever.
    let syncedAt: String?
    /// Whether the page was capped (1000 rows) and more rows are waiting past
    /// `syncedAt`. Absent on older servers,
    /// which is read as `false`. A `var` with a default so the memberwise init
    /// keeps working for callers that predate the field.
    var hasMore: Bool? = nil
    /// POST only (server 2026.9.332): how many pushed items the server refused because
    /// it holds a later edit or delete for them. Present only when > 0, like `dropped`; absent
    /// reads as none. A count, not ids: the refused notes are settled by adopting the server's
    /// copy, never by retrying them.
    var stale: Int? = nil
    /// POST only (newer servers): the items the server refused for the account's episode limit, as invalid, or
    /// on a store error, one entry each, in request order. Present only when at least one item was refused; absent reads as
    /// none. Items counted in `stale` or `dropped` are not named. It is the only source of "this note was not written": it
    /// is never reconciled against `annotations`, which is the server's full state, not a receipt for the push.
    var refused: [AnnotationRefusal]? = nil
}

/// One item of the `refused` list in a `POST /annotations/sync` answer.
///
/// `code` stays a string, because the server may add codes later: `AnnotationRefusalCode` names the three that exist, and
/// a client reads any other as `retry`.
struct AnnotationRefusal: Codable, Sendable, Equatable {
    /// The pushed note's id, in the server's canonical lowercase spelling. A malformed id is named as it was sent.
    let id: String
    let code: String
}

/// The `code` values of `AnnotationRefusal`.
enum AnnotationRefusalCode: String, Sendable {
    /// The note is on an episode past the listener's limit. Nothing was written. Keep it locally, unsynced, and push it
    /// again once a slot is freed.
    case episodeLimit = "episode_limit"
    /// A missing `id`, `episodeUrl` or `podcastUrl`, an `id` that is not a UUID, or a live item with empty `noteText`.
    /// Terminal for that body: it is not resent unchanged.
    case invalid
    /// A server-side failure writing that item. Resend it on a later push.
    case retry
}

/// A single item in the annotations delta array.
///
/// Both delta endpoints (`GET /annotations?since=` and `POST /annotations/sync`)
/// nest the body under the `"annotation"` key and omit it for a tombstone
/// (contract fixture `annotations-delta-response.json`), so a tombstone decodes
/// with `annotation == nil`. The decoder still reads a flat item, but only one
/// that carries a body field (`noteText`).
struct AnnotationDeltaItem: Codable, Sendable {
    let id: String
    let deleted: Bool
    let updatedAt: String?
    let episodeUrl: String?
    let annotation: AnnotationBody?

    init(id: String, deleted: Bool, updatedAt: String?, episodeUrl: String?, annotation: AnnotationBody?) {
        self.id = id
        self.deleted = deleted
        self.updatedAt = updatedAt
        self.episodeUrl = episodeUrl
        self.annotation = annotation
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
        episodeUrl = try c.decodeIfPresent(String.self, forKey: .episodeUrl)

        // Both delta endpoints (`GET /annotations?since=`, `POST /annotations/sync`) nest the body under
        // "annotation" and omit it for a tombstone (contract fixture `annotations-delta-response.json`).
        // A flat item is still read, but only when it carries a body field: a tombstone carries only `id`,
        // and decoding it flat would invent an empty note.
        if let nested = try c.decodeIfPresent(AnnotationBody.self, forKey: .annotation) {
            annotation = nested
        } else if (try? decoder.container(keyedBy: FlatBodyProbe.self))?.contains(.noteText) == true {
            annotation = try? AnnotationBody(from: decoder)
        } else {
            annotation = nil
        }
    }

    private enum FlatBodyProbe: String, CodingKey { case noteText }
}

/// Full annotation body (only present for live items, `nil` for tombstones).
struct AnnotationBody: Codable, Sendable {
    let id: String
    let timestampSec: Double
    let noteText: String
    var chapterTitle: String?
    var chapterStartSec: Double?
    var transcriptText: String?
    var transcriptStartSec: Double?
    var transcriptEndSec: Double?
    var color: String?
    var tags: [String]?
    let createdAt: String?
    let updatedAt: String?
    let episode: AnnotationEpisodeInfo?

    init(
        id: String, timestampSec: Double = 0, noteText: String = "",
        chapterTitle: String? = nil, chapterStartSec: Double? = nil,
        transcriptText: String? = nil, transcriptStartSec: Double? = nil, transcriptEndSec: Double? = nil,
        color: String? = nil, tags: [String]? = nil,
        createdAt: String? = nil, updatedAt: String? = nil,
        episode: AnnotationEpisodeInfo? = nil
    ) {
        self.id = id; self.timestampSec = timestampSec; self.noteText = noteText
        self.chapterTitle = chapterTitle; self.chapterStartSec = chapterStartSec
        self.transcriptText = transcriptText; self.transcriptStartSec = transcriptStartSec
        self.transcriptEndSec = transcriptEndSec; self.color = color; self.tags = tags
        self.createdAt = createdAt; self.updatedAt = updatedAt; self.episode = episode
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        timestampSec = try c.decodeIfPresent(Double.self, forKey: .timestampSec) ?? 0
        noteText = try c.decodeIfPresent(String.self, forKey: .noteText) ?? ""
        chapterTitle = try c.decodeIfPresent(String.self, forKey: .chapterTitle)
        chapterStartSec = try c.decodeIfPresent(Double.self, forKey: .chapterStartSec)
        transcriptText = try c.decodeIfPresent(String.self, forKey: .transcriptText)
        transcriptStartSec = try c.decodeIfPresent(Double.self, forKey: .transcriptStartSec)
        transcriptEndSec = try c.decodeIfPresent(Double.self, forKey: .transcriptEndSec)
        color = try c.decodeIfPresent(String.self, forKey: .color)
        tags = try c.decodeIfPresent([String].self, forKey: .tags)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
        episode = try c.decodeIfPresent(AnnotationEpisodeInfo.self, forKey: .episode)
    }
}

/// Nested episode metadata in delta response — flattened into local model on apply.
struct AnnotationEpisodeInfo: Codable, Sendable {
    let episodeUrl: String?
    let podcastUrl: String?
    var episodeTitle: String?
    var podcastTitle: String?
    var artUrl: String?
    var durationSec: Double?
    var transcriptUrl: String?

    init(
        episodeUrl: String? = nil, podcastUrl: String? = nil,
        episodeTitle: String? = nil, podcastTitle: String? = nil,
        artUrl: String? = nil, durationSec: Double? = nil, transcriptUrl: String? = nil
    ) {
        self.episodeUrl = episodeUrl; self.podcastUrl = podcastUrl
        self.episodeTitle = episodeTitle; self.podcastTitle = podcastTitle
        self.artUrl = artUrl; self.durationSec = durationSec; self.transcriptUrl = transcriptUrl
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        episodeUrl = try c.decodeIfPresent(String.self, forKey: .episodeUrl)
        podcastUrl = try c.decodeIfPresent(String.self, forKey: .podcastUrl)
        episodeTitle = try c.decodeIfPresent(String.self, forKey: .episodeTitle)
        podcastTitle = try c.decodeIfPresent(String.self, forKey: .podcastTitle)
        artUrl = try c.decodeIfPresent(String.self, forKey: .artUrl)
        durationSec = try c.decodeIfPresent(Double.self, forKey: .durationSec)
        transcriptUrl = try c.decodeIfPresent(String.self, forKey: .transcriptUrl)
    }
}

import Foundation

// ─── SavedListSyncCapable ─────────────────────────────────────────────────
// The list routes of the Pro client, behind a protocol so
// the saved-list sync engine can be tested without the concrete
// `YourPodsProClient` actor. `POST /lists/{id}/queue` is not here: iOS fills
// Up Next with `POST /queue/sync` and never calls it.
//
// Implemented by:
//   - YourPodsProClient (production)
//   - fakes in the engine's tests
// ─────────────────────────────────────────────────────────────────────────

/// Capability interface for the saved-list ("playlist") routes.
///
/// The routes sit behind the Pro read group, so a Sync-tier account gets the ordinary Pro `402`, which
/// reaches the caller as `.failed` like every other answer that is not one of the list refusals or systemic.
protocol SavedListSyncCapable: Sendable {
    /// `GET /api/yourpods/lists`: every live list's summary and every tombstone.
    func fetchLists() async throws(SavedListWireError) -> ServerListIndex

    /// `GET /api/yourpods/lists/{id}`: one list with its items in list order.
    func fetchList(id: String) async throws(SavedListWireError) -> ServerList

    /// `PUT /api/yourpods/lists/{id}`: creates the list with `items`, or renames it when `items` is nil.
    /// - Parameter clientUpdatedAt: when the listener named the list, an RFC 3339 string.
    func putList(id: String, name: String, clientUpdatedAt: String,
                 items: [ServerListItemInput]?) async throws(SavedListWireError) -> ServerListPutAnswer

    /// `DELETE /api/yourpods/lists/{id}`: `204` also for a list already deleted or never seen.
    func deleteList(id: String) async throws(SavedListWireError)

    /// `POST /api/yourpods/lists/{id}/items`, always at the end (`atTop: false`).
    func addListItem(listId: String, item: ServerListItemInput) async throws(SavedListWireError) -> ServerListAddAnswer

    /// `DELETE /api/yourpods/lists/{id}/items/{itemId}`; returns the answer's `version`.
    func removeListItem(listId: String, itemId: String) async throws(SavedListWireError) -> Int

    /// `POST /api/yourpods/lists/{id}/order`; returns the answer's `version`.
    func orderList(listId: String, itemIds: [String], baseVersion: Int) async throws(SavedListWireError) -> Int
}

/// One live list in `GET /lists`.
struct ServerListSummary: Decodable, Equatable, Sendable {
    let id: String
    let name: String
    let version: Int
    let itemCount: Int
    /// RFC 3339, kept as the server sent it.
    let updatedAt: String
}

/// The answer to `GET /lists`. There is no cursor: `timestamp` is the server's time of the read.
struct ServerListIndex: Decodable, Equatable, Sendable {
    let lists: [ServerListSummary]
    let deleted: [Tombstone]
    let timestamp: String

    /// A list deleted on any device, kept by the server for 400 days.
    struct Tombstone: Decodable, Equatable, Sendable {
        let id: String
        let deletedAt: String
    }
}

/// The answer to `GET /lists/{id}`, and the `list` of a reorder's `409`.
struct ServerList: Decodable, Equatable, Sendable {
    let id: String
    let name: String
    let version: Int
    let updatedAt: String
    /// In list order. The wire `Item` decodes as a `SavedListItem` whose `refused` is false: the server never
    /// sends it.
    let items: [SavedListItem]
}

/// An item as the client sends it: the add body without `atTop`, and one element of a create's `items`.
struct ServerListItemInput: Encodable, Equatable, Sendable {
    let id: String
    let podcastUrl: String
    let episodeUrl: String
    /// Encodes `null` when absent, never omitted and never `""`.
    let episodeGuid: String?
    let title: String
    let podcastTitle: String
    let artUrl: String
    /// Absent for an episode item. The server reads only the clip's id.
    let clip: ClipRef?

    /// The clip an item names: `ultra-moment:<uuid>` or `ultra-topic:<uuid>`.
    struct ClipRef: Encodable, Equatable, Sendable {
        let id: String
    }

    private enum CodingKeys: String, CodingKey {
        case id, podcastUrl, episodeUrl, episodeGuid, title, podcastTitle, artUrl, clip
    }

    /// Written by hand because the synthesized encoder omits a nil: `episodeGuid` is always sent, as `null` when nil,
    /// and `clip` only when there is one (`fixtures/list-put-request.json`, `list-item-add-request.json`).
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(podcastUrl, forKey: .podcastUrl)
        try container.encode(episodeUrl, forKey: .episodeUrl)
        try container.encode(episodeGuid, forKey: .episodeGuid)
        try container.encode(title, forKey: .title)
        try container.encode(podcastTitle, forKey: .podcastTitle)
        try container.encode(artUrl, forKey: .artUrl)
        try container.encodeIfPresent(clip, forKey: .clip)
    }
}

/// The answer to `PUT /lists/{id}`.
struct ServerListPutAnswer: Equatable, Sendable {
    /// `201`: this call created the list. A `200` to a create means the list already existed, and the caller
    /// must read it ("A client MUST read the list after a `200` to a create").
    let created: Bool
    let version: Int
    /// The stored name: the winner of last-writer-wins by `clientUpdatedAt`.
    let name: String
    let itemCount: Int
    /// The ids of the create's elements whose clip the server could not resolve. They were not stored.
    let refused: [String]
    /// The elements left out because an earlier element of the same body holds their `episodeUrl` and clip.
    let merged: [Merge]

    /// The dropped element `id`, and the id of the item stored in its place.
    struct Merge: Decodable, Equatable, Sendable {
        let id: String
        let into: String
    }
}

/// The answer to `POST /lists/{id}/items`.
struct ServerListAddAnswer: Equatable, Sendable {
    let version: Int
    /// `200`: the list already held this item, by id or by `episodeUrl` and clip, and `item` is the stored one,
    /// whose id replaces the client's.
    let existed: Bool
    let item: SavedListItem
}

/// How a list route failed, read from the status and the refusal's `error` word.
enum SavedListWireError: Error, Equatable {
    /// `404 list_not_found`, or `410` with any body: the list is gone on the server.
    case gone
    /// `404 clip not found` (with a space) on an add: the clip cannot be resolved for this account.
    case clipNotFound
    /// `409 list_full`: the list holds 500 items.
    case listFull
    /// `409 list_limit`: the account holds 100 live lists.
    case listLimit
    /// `409 list_version_conflict` on a reorder, with the current list. Nothing was changed.
    case versionConflict(ServerList)
    /// Any `400`: the word, and for `PUT`'s `invalid_item` the first offending element's `index` and, when its
    /// id parsed as a UUID, its `itemId`.
    case invalid(word: String, index: Int?, itemId: String?)
    /// Everything else: the network, `402`, a `403` that is not an account lock, a `404` with no known word, an answer
    /// that does not decode.
    case failed
    /// A failure every further request would meet (`YourPodsProError.isSystemic`): a `429`, a `5xx`, a locked account, a
    /// session the server refuses, or a sign-in token that cannot be refreshed. The engine ends its pass on it, with every
    /// edit pending (R38).
    case systemic
}

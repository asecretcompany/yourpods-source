import Foundation

// ─── TranslationSyncCapable ───────────────────────────────────────────────
// The three translation routes of the Pro client, behind a
// protocol so `ProSyncOrchestrator`'s translation step can be
// tested without the concrete `YourPodsProClient` actor.
//
// Implemented by:
//   - YourPodsProClient (production)
//   - fakes in the step's tests
// ─────────────────────────────────────────────────────────────────────────

/// Capability interface for the translation sync network calls.
///
/// The routes sit behind the Pro read group (`RequireProRead`), so a Sync-tier account gets the ordinary
/// Pro `402`. Callers never reach them below Pro.
protocol TranslationSyncCapable: Sendable {
    /// `GET /api/yourpods/translations?since=`: the records changed at or after the cursor, `nil` for a full pull.
    func pullTranslations(since: String?) async throws -> TranslationsDeltaResponse

    /// `GET /api/yourpods/translations/episode`: this listener's live records for one episode, with `cues`.
    func episodeTranslations(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> TranslationItemList

    /// `POST /api/yourpods/translations/sync`: push up to 20 records or tombstones.
    func pushTranslations(_ items: [TranslationRecord]) async throws -> TranslationsPushResponse
}

/// One page of `GET /api/yourpods/translations`. The items decode leniently through
/// `TranslationItemList`: a record that does not decode is counted in `skipped`, never fatal to the page.
struct TranslationsDeltaResponse: Decodable, Sendable {
    let items: [TranslationRecord]
    /// How many items on the page did not decode and were left out.
    let skipped: Int
    /// The server's cursor, verbatim: it keeps fractional seconds and is sent back exactly as given.
    let syncedAt: String?
    /// `true` means page again now; only `false` means caught up.
    let hasMore: Bool?

    init(items: [TranslationRecord], skipped: Int = 0, syncedAt: String?, hasMore: Bool?) {
        self.items = items
        self.skipped = skipped
        self.syncedAt = syncedAt
        self.hasMore = hasMore
    }

    private enum CodingKeys: String, CodingKey {
        case syncedAt, hasMore
    }

    init(from decoder: Decoder) throws {
        let list = try TranslationItemList(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(items: list.items, skipped: list.skipped,
                  syncedAt: try container.decodeIfPresent(String.self, forKey: .syncedAt),
                  hasMore: try container.decodeIfPresent(Bool.self, forKey: .hasMore))
    }
}

/// The reply to `POST /api/yourpods/translations/sync`. Every field is optional: a reply that omits one
/// is read as "nothing to say", never as a failure. Its `syncedAt` is not a pull cursor and is never stored.
struct TranslationsPushResponse: Decodable, Sendable, Equatable {
    /// A per-item refusal: the index into the pushed array, and the server's code for it.
    struct ItemError: Decodable, Sendable, Equatable {
        let index: Int
        let code: String
    }

    var synced: Int? = nil
    var stale: Int? = nil
    var dropped: Int? = nil
    var errors: [ItemError]? = nil
    var syncedAt: String? = nil
}

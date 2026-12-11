// ─── YourPods Pro ────────────────────────────────────────────────────────
// This client is used EXCLUSIVELY for YourPods Pro enhanced sync.
// It is NOT required to build or run the app — Vault Mode (local-only)
// and gPodder sync work without it.
//
// For up-to-date information on the app source and YourPods Pro
// spec/source, visit: https://opensource.yourpods.app
// ─────────────────────────────────────────────────────────────────────────

import Foundation
import os

/// A purchase proof for `POST /auth/sync-unlock`.
enum SyncUnlockProof: Sendable, Equatable {
    /// The Sync Unlock `Transaction`'s JWS. A courtesy revoke is the same case: the
    /// revoked transaction's payload carries `revocationDate`, and there is no flag.
    case transaction(jws: String)
    /// A pre-free buyer's `AppTransaction` JWS.
    case appTransaction(jws: String)
}

extension SyncUnlockProof: CustomStringConvertible, CustomDebugStringConvertible {
    /// Which proof it is, never the signed JWS: it is a credential our server accepts, and descriptions end up in logs.
    var description: String {
        switch self {
        case .transaction: "SyncUnlockProof.transaction(jws: <redacted>)"
        case .appTransaction: "SyncUnlockProof.appTransaction(jws: <redacted>)"
        }
    }
    var debugDescription: String { description }
}

/// The server's answer to a proof. None of these cases carries a JWS, so they are safe to log.
enum SyncUnlockProofResult: Equatable, Sendable {
    /// 200: the account's tier now (`sync`, `pro` or `pending`). The only verdict, including after a revoke
    /// and after a proof that changes nothing.
    case tier(String)
    /// 409: the purchase is already linked to the maximum number of accounts.
    case limitReached(limit: Int?)
    /// 422: the proof was refused. `reason` is for the log only: the UI shows one sentence for every reason.
    case rejected(reason: String?)

    /// Whether our server's answer to a proof stops a sign-in. Both sign-in screens use this one policy.
    ///
    /// Only an account that was `pending` when the session reported it can be refused: its proof is what would
    /// have unlocked it. A `sync` or `pro` account is never blocked, because a TestFlight build also sends a
    /// renewal for them, and a 409 or 422 on that renewal says nothing about the sign-in. A
    /// nil result (not delivered) and a verdict never block either.
    ///
    /// - Parameters:
    ///   - result: what `EntitlementStore.sendProofIfNeeded` returned.
    ///   - accountTier: the `accountTier` the session reported before the proof was sent.
    static func blocksSignIn(_ result: SyncUnlockProofResult?, accountTier: String?) -> Bool {
        guard accountTier == "pending" else { return false }
        switch result {
        case .limitReached, .rejected: return true
        case .tier, nil: return false
        }
    }
}

private struct SyncUnlockRequestBody: Encodable {
    let transactionJWS: String?
    let appTransactionJWS: String?
}

private struct SyncUnlockTierBody: Decodable { let accountTier: String }
private struct SyncUnlockRefusalBody: Decodable { let reason: String?; let limit: Int? }

/// Enhanced sync client for the YourPods Pro API (`/api/yourpods/`).
///
/// Supports all gPodder-compatible operations via `SyncClient` protocol,
/// plus queue sync, settings sync, and playback handoff that the gPodder
/// protocol does not support.
///
/// Authentication is delegated to an `AuthProvider` (Firebase, Supabase, etc.)
/// which supplies JWT Bearer tokens for each request.
actor YourPodsProClient: SyncClient, GroupsSyncCapable, AnnotationSyncCapable, TranslationSyncCapable {
    private let logger = Logger(subsystem: "com.yourpods", category: "YourPodsProClient")
    
    let baseUrl: String
    /// Told, from the response boundary (`validateResponse`), whenever the server answers 403
    /// `{"error":"account pending"}`: the account is locked whichever route the
    /// request was for. `PodcastManager.setSyncClient` installs the report to the Sync Unlock gate.
    nonisolated let accountLockHook = AccountLockHook()
    /// Told, from the same boundary, whenever the server answers 429 on a sync route (`/api/yourpods/*`): the
    /// seconds of its `Retry-After`. `PodcastManager.setSyncClient` installs the report to its `SyncBackoff`. Not told for
    /// the two Ultra fetch-limited routes (`isUltraFetchLimited`): that 429 is their own budget, not the household's.
    nonisolated let rateLimitHook = RateLimitHook()
    private let authProvider: any AuthProvider
    private let session: URLSession
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder
    
    init(baseUrl: String, authProvider: any AuthProvider, session: URLSession = .shared) {
        self.baseUrl = URLSanitizer.sanitize(baseUrl)
        self.authProvider = authProvider
        self.session = session
        
        self.decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        
        self.encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
    }

    /// JSON encoder for the Pro endpoints whose Go handlers decode **camelCase**.
    ///
    /// The Pro API's casing is per-endpoint, not global. `/subscriptions/*` and
    /// `/settings/*` decode snake_case and keep using the instance `encoder`
    /// (`keyEncodingStrategy = .convertToSnakeCase`) — that one is for those
    /// endpoints ONLY. Everything else decodes strict camelCase, and Go's
    /// `encoding/json` silently zero-fills unknown keys, so a snake_case body is
    /// not a helpful 400: it is a request whose fields all arrive empty and whose
    /// rows the handler then discards.
    ///
    /// A plain `JSONEncoder` already emits Swift property names verbatim, so this
    /// deliberately sets **no** `keyEncodingStrategy`; setting one would be the
    /// same bug in reverse. It formalises the bare `JSONEncoder()` already built
    /// inline at the queue-add and annotation call sites.
    ///
    /// `Date`s encode as fractional-second RFC 3339 strings. Foundation has no
    /// built-in fractional ISO-8601 strategy, and the default `.deferredToDate`
    /// emits a JSON *number* — which the server's string-only `parseTime` drops
    /// to nil. That was a shipped bug (`77374015`), so the strategy is set here
    /// once rather than remembered at each call site.
    ///
    /// Internal (not `private`) so wire-format tests can pin it directly.
    static func camelCaseEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        // The formatter is built *inside* the closure, not captured from here.
        // `.custom` takes a `@Sendable` closure and `ISO8601DateFormatter` is a
        // non-Sendable class, so capturing it is a concurrency violation. Every
        // payload through this encoder has at most one `Date`, so this costs the
        // same single allocation it did before. Output is unchanged — the
        // fractional-second RFC 3339 string is load-bearing (`.deferredToDate`
        // emits a JSON number the server's string-only `parseTime` drops to nil,
        // shipped bug `77374015`).
        encoder.dateEncodingStrategy = .custom { date, target in
            let rfc3339 = ISO8601DateFormatter()
            rfc3339.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = target.singleValueContainer()
            try container.encode(rfc3339.string(from: date))
        }
        return encoder
    }

    // MARK: - SyncClient Protocol
    
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { true }
    var supportsPlaybackReconciliation: Bool { true }
    var returnsFullSubscriptionList: Bool { true }
    
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] {
        // The server can never store an address this long, and in a batch it fails its whole chunk on every
        // sync. Only a pending add left by an older build can still be one.
        // A blank one (Go's strings.TrimSpace, on the server) fails its whole chunk with 400 "podcastUrl required",
        // and the next sync would resend that chunk.
        let adds = add.filter { url in
            guard !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                logger.error("Subscription add left out: the address is blank")
                return false
            }
            guard FeedURLLimit.isAcceptable(url) else {
                logger.error("Subscription add left out: the address is over \(FeedURLLimit.maxBytes) bytes: \(url, privacy: .private)")
                return false
            }
            return true
        }
        if adds.count == 1 {
            try await addSubscription(podcastUrl: adds[0])
        } else if adds.count > 1 {
            try await addSubscriptions(podcastUrls: adds)
        }
        for url in remove {
            try await removeSubscription(podcastUrl: url)
        }
        // YourPods Pro doesn't return URL rewrites — it's not a gPodder quirk
        return []
    }
    
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        // YourPods Pro returns a full list (not delta); timestamp is ISO8601 string
        let data = try await performGET(path: "/api/yourpods/subscriptions")
        
        struct SubsResponse: Codable {
            let subscriptions: [String]?
            let timestamp: String?  // ISO8601 from server
        }
        
        let response = try decoder.decode(SubsResponse.self, from: data)
        // Shared with the gPodder profile — one parser for both (Int → ISO8601
        // fractional → ISO8601 → timezone-less UTC → 0). The server marshals Go
        // `time.Now().UTC()` as RFC3339Nano, so a fractional part is the norm, not
        // the exception, and a bare ISO8601DateFormatter rejects all of it.
        //
        // Unparseable ⇒ 0, never wall clock. This value is the persisted
        // subscription cursor (PodcastManager), where 0 means "re-pull everything"
        // — the fail-safe direction. (Moot in practice: this endpoint returns a
        // full list and the client sends no `since` param.) A wall-clock cursor
        // would instead skip changes the client never saw.
        let ts = EpisodeAction.parseTimestamp(response.timestamp)
        return SubscriptionDelta(
            add: response.subscriptions ?? [],
            remove: [],
            timestamp: ts
        )
    }
    
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        _ = try await uploadEpisodeActionsRecordingVersions(actions)
        // No URL rewrites from YourPods Pro
        return []
    }

    /// The same batch, with the acks read back instead of thrown away. See the
    /// protocol requirement for why these pushes stay versionless but their answer cannot
    /// be discarded.
    func uploadEpisodeActionsRecordingVersions(
        _ actions: [EpisodeAction]
    ) async throws -> [ProPlaybackSyncResponse.Accepted]? {
        // Filter to play actions only; batch all into a single POST (server prefers this)
        let playActions = actions.filter { $0.action == "play" }
        // nil, not [] — no network call was made, so there is no accepted[]
        // to be authoritative about. `[]` here would tell the outbox flush "the
        // server accepted none of these", stranding every non-"play" entry in
        // the batch forever against its cap.
        guard !playActions.isEmpty else { return nil }

        let items = playActions.map { action in
            ProPlaybackSyncRequest(
                podcastUrl: action.podcast,
                episodeUrl: action.episode,
                episodeGuid: action.guid,
                positionSec: Double(action.position ?? 0),
                durationSec: action.total.map { Double($0) },
                nowPlaying: nil,
                completed: nil,
                deviceId: action.device,
                // The action already carries its own event time; sending it nil made an
                // iOS-origin write indistinguishable from a gPodder one, which is the gate
                // on the server's `position >= duration` auto-complete. With a frozen or
                // short duration that marks an episode paused near the end as played.
                //
                // The action's OWN timestamp, never now(): a re-sent outbox entry stamped
                // now() would beat newer server state. Omitted when there is no usable
                // timestamp — the epoch is not "unknown", it is an event time that loses
                // every comparison, which discards the push just as silently.
                clientUpdatedAt: action.timestamp > 0
                    ? Date(timeIntervalSince1970: TimeInterval(action.timestamp))
                    : nil,
                // Legacy last-write-wins: these are gPodder-shaped actions replayed from
                // the outbox, with no per-episode baseline to speak for.
                baseVersion: nil
            )
        }
        let body = try encoder.encode(items)   // encode as JSON array
        let data = try await performPOST(path: "/api/yourpods/playback/sync", body: body)
        logger.info("Batch uploaded \(items.count) playback positions")

        // A deployment predating versioned acks answers with no arrays, and a decode failure here
        // must not fail an upload the server already committed — the actions ARE pushed,
        // we simply learn nothing about versions. Same tolerance as the CAS seam.
        //
        // nil here too, not [] — a decode failure is "we don't know what was
        // accepted", not "nothing was accepted". Reading it as the latter is
        // exactly the bug: it would tell the outbox flush to retain every entry
        // in the chunk it just confirmed WAS pushed (the POST already succeeded;
        // only the answer failed to parse).
        guard let response = try? decoder.decode(ProPlaybackSyncResponse.self, from: data) else {
            logger.debug("Batch upload: no ack payload — versions not advanced")
            return nil
        }
        return response.accepted
    }
    
    /// Pages of `GET /playback/recent` Force Push reads, and follows with one more that must be empty, before it gives up on
    /// knowing what the server holds (500 rows a page, so 20,000 rows).
    private static let maxEventTimePages = 40

    /// Every playback row the server holds, as the event time of its last write (`SyncClient.serverEpisodeEventTimes`).
    ///
    /// `clientUpdatedAt` is the event time (gate on it, never on `updatedAt`, which the server bumps
    /// on every write, including one whose position the merge rejected). A legacy row with none falls back to `updatedAt`,
    /// its only time; a row with neither is `Int.max`: nothing this device holds can be shown newer than it. Times are
    /// floored to whole seconds, like the stamps of the local actions they are compared with.
    ///
    /// Follows the delta cursor (`timestamp`, passed back verbatim as `since`) while the server reports `hasMore`. A listing
    /// that cannot be finished throws: a partial one would let Force Push send over rows it never saw.
    ///
    /// A page is 500 rows, extended to every row that shares the last row's `updated_at`, and `hasMore` is
    /// `len(states) >= 500` on the server. So every page but the last holds at least 500 rows, and a last page that is exactly full still says
    /// `hasMore: true`. A listing that fills all `maxEventTimePages` pages is therefore complete only if the page after
    /// it comes back empty, which is why one more is read (up to `maxEventTimePages + 1` requests). A page 41 with any row is
    /// not accepted, whatever its `hasMore` says: the history is at least this long, and the listing is abandoned rather than
    /// returned short. (A page 41 that says `hasMore: false` may be the real last page of a history just over the cap, and
    /// merging it would complete the listing. It is rejected on purpose: Force Push sends nothing over a row it never saw, and
    /// a refusal costs one more tap.)
    func serverEpisodeEventTimes() async throws -> [String: Int] {
        struct Row: Decodable {
            let episodeUrl: String
            let clientUpdatedAt: String?
            let updatedAt: String?
        }
        struct Page: Decodable {
            let states: [Row]?
            let timestamp: String?
            let hasMore: Bool?
        }
        func eventTime(_ raw: String?) -> Int? {
            guard let raw else { return nil }
            let seconds = EpisodeAction.parseTimestamp(raw)
            return seconds > 0 ? seconds : nil
        }
        func fetchPage(since token: String?) async throws -> Page {
            var path = "/api/yourpods/playback/recent"
            if let token, let encoded = Self.encodedQueryValue(token) { path += "?since=\(encoded)" }
            return try JSONDecoder().decode(Page.self, from: try await performGET(path: path))
        }
        var times: [String: Int] = [:]
        var token: String?
        for _ in 0..<Self.maxEventTimePages {
            let page = try await fetchPage(since: token)
            for row in page.states ?? [] {
                let stamp = eventTime(row.clientUpdatedAt) ?? eventTime(row.updatedAt) ?? Int.max
                times[row.episodeUrl] = max(times[row.episodeUrl] ?? 0, stamp)
            }
            guard page.hasMore == true, let next = page.timestamp, !next.isEmpty, next != token else { return times }
            token = next
        }
        // Only reached when the last page said `hasMore: true` with a cursor to follow. A full last page says so too, so ask
        // for the page after it: empty (or no `states` at all) means the listing ended exactly at the cap.
        if let token {
            let afterTheCap = try await fetchPage(since: token)
            if (afterTheCap.states ?? []).isEmpty { return times }
        }
        logger.error("serverEpisodeEventTimes: still more rows after \(Self.maxEventTimePages + 1) pages — listing abandoned")
        throw YourPodsProError.invalidResponse
    }

    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] {
        // Protocol conformance — discard hidden + completed + uncompleted changes.
        // ⚠️ This signature must keep matching the `SyncClient` requirement EXACTLY:
        // an extra or defaulted parameter stops it witnessing and silently falls
        // through to the no-op protocol default (shipped regression, twice).
        //
        // The Int is the shared SyncClient Unix cursor, but the server parses
        // `?since=` as RFC3339 only and silently full-syncs
        // anything else — so convert rather than send an integer it will ignore.
        let token = since > 0
            ? Self.cursorFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(since)))
            : nil
        return try await getEpisodeActionsWithHiddenChanges(sinceToken: token).actions
    }

    /// Fetch episode actions AND hidden state changes from a single
    /// `GET /playback/recent` call. Eliminates the duplicate network
    /// round-trip that `getHiddenStateChanges(since:)` previously made
    /// to the same endpoint.
    ///
    /// - Parameter sinceToken: The `timestamp` from the previous response, passed
    ///   back **verbatim** as an opaque cursor. `nil` requests a full sync. Treating
    ///   it as opaque is deliberate: a cursor re-derived from action timestamps is a
    ///   *client* clock, and a device running fast would starve itself of changes.
    /// - Returns: the parsed changes plus the server's new cursor token.
    func getEpisodeActionsWithHiddenChanges(
        sinceToken: String?
    ) async throws -> (actions: [EpisodeAction], hiddenChanges: [HiddenStateChange], completedChanges: [CompletedStateChange], uncompletedChanges: [UncompletedStateChange], favoriteChanges: [FavoriteStateChange], versions: [PulledPlaybackVersion], serverToken: String?, hasMore: Bool) {
        // Server key is "states" (not "actions"); timestamp is ISO8601 string
        var path = "/api/yourpods/playback/recent"
        // `encodedQueryValue`, not `.urlQueryAllowed`: the token is opaque, and
        // an RFC3339 stamp with a positive UTC offset contains `+`, which Go's
        // `net/url` decodes as a SPACE. A cursor the server cannot parse
        // silently full-syncs (or errors) instead of returning the delta.
        if let sinceToken, !sinceToken.isEmpty,
           let encoded = Self.encodedQueryValue(sinceToken) {
            path += "?since=\(encoded)"
        }
        let data = try await performGET(path: path)
        let parsed = try Self.parseRecentResponse(data)
        return (actions: parsed.actions, hiddenChanges: parsed.hidden, completedChanges: parsed.completed, uncompletedChanges: parsed.uncompleted, favoriteChanges: parsed.favorited, versions: parsed.versions, serverToken: parsed.serverToken, hasMore: parsed.hasMore)
    }

    /// RFC3339 with fractional seconds — the only `?since=` form the server accepts.
    // Concurrency-safety: `ISO8601DateFormatter` is non-Sendable, so plain `nonisolated` is a
    // Swift 6 error. The instance is configured once in this initializer and never mutated; its
    // only use is `string(from:)`, which assumes a configured formatter is safe to share.
    nonisolated(unsafe) static let cursorFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// The time a pulled `/playback/recent` row is judged by: its
    /// `clientUpdatedAt`, the newest event time of any stamped write, when that reads as a time.
    /// A row with none (a bare star or hide created it, or it predates the column) falls back to
    /// `updatedAt`, its only time. Both unusable gives 0, which sorts the row oldest.
    ///
    /// It uses the same fallback order as `serverEpisodeEventTimes`, which reads the same rows, and returns 0 when neither
    /// time is usable (that one gives such a row `Int.max`).
    nonisolated static func eventTimestamp(clientUpdatedAt: String?, updatedAt: String?) -> Int {
        let eventTime = EpisodeAction.parseTimestamp(clientUpdatedAt)
        return eventTime > 0 ? eventTime : EpisodeAction.parseTimestamp(updatedAt)
    }

    /// Pure decode of a `GET /playback/recent` response into episode actions +
    /// hidden + completed side-channels. Extracted from
    /// `getEpisodeActionsWithHiddenChanges` so the decode is unit-testable
    /// without a network round-trip.
    nonisolated static func parseRecentResponse(
        _ data: Data
    ) throws -> (actions: [EpisodeAction], hidden: [HiddenStateChange], completed: [CompletedStateChange], uncompleted: [UncompletedStateChange], favorited: [FavoriteStateChange], versions: [PulledPlaybackVersion], serverToken: String?, hasMore: Bool) {
        struct RecentResponse: Codable {
            let states: [ProPlaybackAction]?   // key changed: actions → states
            let timestamp: String?
            /// `len(states) >= limit` (server page size 500). Absent on a
            /// server predating this field, which must read as "no more" — the
            /// older behavior (converge one page per cycle) — not as "keep
            /// looping forever" against a server that will never say otherwise.
            let hasMore: Bool?
        }
        struct ProPlaybackAction: Codable {
            let podcastUrl: String
            let episodeUrl: String
            let episodeGuid: String?
            let positionSec: Double
            let durationSec: Double?
            let updatedAt: String?
            let completed: Bool?
            let hidden: Bool?
            /// Absent means "no opinion", NOT `false`. Favorites sync is Pro-gated,
            /// so a non-Pro or lapsed account receives rows carrying no `favorited`
            /// key at all, and decoding that to `false` would clear every star the
            /// user owns on their own device — no action on their part, no way to
            /// tell it happened. `Bool?` is what keeps absent and false
            /// distinguishable: the same shape `hidden` uses one line above, for
            /// the same reason.
            let favorited: Bool?
            /// The row's own episode metadata — emitted only when the row holds it (a
            /// bare star from `POST /episodes/favorite` carries none). Decoded so a star
            /// arriving by sync remembers enough to be drawn after its feed entry is gone.
            let title: String?
            let podcastTitle: String?
            let artUrl: String?
            /// The row's *event* time — when a client asserted this state, as opposed to
            /// `updatedAt`, which is merely when the server last touched the row. Sent on
            /// every row since the CAS work; decoded here only now, which is what let a row
            /// with no event behind it pass as a deliberate un-complete below.
            let clientUpdatedAt: String?
            /// The CAS `version` this row carries (both reads emit it).
            /// `parseRecentResponse` returns it as `versions`, one entry per row that has one,
            /// and `EpisodeActionSyncService.seedPlaybackBaselines` records it as a baseline for each row
            /// this device agrees with once the window is applied.
            let version: Int64?
        }

        let response = try JSONDecoder().decode(RecentResponse.self, from: data)
        let states = response.states ?? []

        // Map episode actions.
        //
        // Each action is stamped with the row's EVENT time, `clientUpdatedAt` — when its
        // position was last heard — and not `updatedAt`, which is only when the server last
        // touched the row. The server bumps `updatedAt` on a write whose
        // position it rejected, on a bare star or hide, and on every merge, so gating on it made
        // a stale row look newer than this device's unpushed progress. `updatedAt` stays the
        // fallback for a row with no usable stamp (see `eventTimestamp`).
        //
        // Both originate from a Postgres `timestamptz` and marshal with microsecond precision, so
        // they are fractional except on an exact second. Parsing goes through the shared chain
        // (see pullSubscriptionChanges); an unreadable or null stamp yields 0 so the row sorts
        // OLDEST. A wall-clock stamp here would make every stale server row masquerade as
        // newest — overwriting newer local progress in EpisodeActionSyncService's
        // staleness guard, and dragging its since-cursor fallback to "now".
        //
        // `positionSec` / `durationSec` are unchecked doubles any writer can fill, and `Int(_: Double)` traps outside
        // `Int`'s range. A row whose position is not a usable number of seconds carries no play action; its hidden,
        // favorite and completed channels below are read from the row as before.
        let actions: [EpisodeAction] = states.compactMap { action in
            guard let position = EpisodeActionSyncService.wholeSeconds(fromWire: action.positionSec) else {
                Logger(subsystem: "com.yourpods", category: "YourPodsProClient")
                    .error("parseRecentResponse: dropped the position of a row whose positionSec is not a usable number of seconds")
                return nil
            }
            return EpisodeAction(
                podcast: action.podcastUrl,
                episode: action.episodeUrl,
                guid: action.episodeGuid,
                action: "play",
                timestamp: Self.eventTimestamp(clientUpdatedAt: action.clientUpdatedAt, updatedAt: action.updatedAt),
                position: position,
                started: 0,
                total: action.durationSec.flatMap(EpisodeActionSyncService.wholeSeconds(fromWire:)),
                device: nil
            )
        }

        // Extract hidden state changes from the same response
        let hidden: [HiddenStateChange] = states.compactMap { action in
            guard let hidden = action.hidden else { return nil }
            let guid = action.episodeGuid ?? action.episodeUrl
            return HiddenStateChange(guid: guid, hidden: hidden, episodeUrl: action.episodeUrl)
        }

        // Extract favorited (starred) state changes. Emits for an explicit `true`
        // OR an explicit `false` — an unstar on another device has to propagate — but
        // never for an absent field. Unlike the `completed` channel below, which
        // deliberately fails closed in one direction, favorites is symmetric: the
        // server is authoritative for the star in both directions, and the only value
        // that must not round-trip is the one the server never sent.
        //
        // A star also carries what the row knows about its episode, so a
        // star for an episode this device never fetched — or whose feed entry is gone — can
        // still be drawn and played. The server emits `title`/`podcastTitle`/`artUrl` only
        // when the row holds them; the audio URL is always there, because it is the key.
        let favorited: [FavoriteStateChange] = states.compactMap { action in
            guard let favorited = action.favorited else { return nil }
            let guid = action.episodeGuid ?? action.episodeUrl
            let podcastUrl = action.podcastUrl.isEmpty ? nil : action.podcastUrl
            let snapshot: FavoriteEpisodeSnapshot? = favorited
                ? FavoriteEpisodeSnapshot(
                    title: action.title,
                    podcastTitle: action.podcastTitle,
                    podcastUrl: podcastUrl,
                    artworkUrl: action.artUrl,
                    episodeUrl: action.episodeUrl.isEmpty ? nil : action.episodeUrl,
                    durationSeconds: action.durationSec.flatMap(EpisodeActionSyncService.wholeSeconds(fromWire:)).flatMap { $0 > 0 ? $0 : nil })
                : nil
            return FavoriteStateChange(guid: guid, favorited: favorited, snapshot: snapshot, podcastUrl: podcastUrl)
        }

        // Extract completed (finished) state changes. Emit ONLY for completed==true:
        // the server is authoritative for *completion*, and the pull side must never
        // un-complete an episode (that would re-introduce the resurrection bug).
        let completed: [CompletedStateChange] = states.compactMap { action in
            guard action.completed == true else { return nil }
            let guid = action.episodeGuid ?? action.episodeUrl
            return CompletedStateChange(guid: guid)
        }

        // Emit ONLY when position has been reset to zero. Genuine un-completes
        // (re-add / relisten) always reset position to 0 via the server's
        // MarkPlaybackUncompleted; a high-position completed:false row is a
        // "paused near the end" episode, and emitting for it would un-play an
        // episode the position>=threshold inference (applyActionsForPodcast) just
        // marked played — a played->unplayed regression.
        //
        // ...and ONLY when the row carries an event time. `completed == false &&
        // positionSec == 0` is not a statement of intent — it is also the default empty
        // state of a row, produced by at least three writers with nobody un-completing
        // anything: `HideEpisodesBatch` stubs, the gPodder bridge (which constructs
        // a playback row with no `completed` and no `clientUpdatedAt`, so an external
        // server reporting no position lands in exactly this shape), and rows predating
        // the column. Because `applyUncompletedChanges` compares no times at all — its
        // only guard is the completion outbox, which drains on ACK — every such row
        // silently un-played a finished episode on *every* sync, which put it back in
        // Up Next. Both writers that do mean it stamp a `clientUpdatedAt`: `/queue/add`
        // resolves `COALESCE(nil, NOW())`, and `/playback/uncomplete` carries the
        // client's own event time.
        //
        // This deliberately fails closed. The two error directions are not symmetric:
        // dropping a genuine un-complete leaves an episode marked played until the next
        // real playback event corrects it, while honouring a false one destroys a
        // completion the user earned and nothing corrects it.
        //
        // NOTE: this does not close arrival-time-wins. A genuine un-complete from another
        // device still applies even when local state is newer, because `Episode` carries
        // no completion timestamp to compare against — that needs a stored property and a
        // migration, not a parser change.
        let uncompleted: [UncompletedStateChange] = states.compactMap { action in
            guard action.completed == false, action.positionSec == 0 else { return nil }
            guard let eventTime = action.clientUpdatedAt, !eventTime.isEmpty else { return nil }
            let guid = action.episodeGuid ?? action.episodeUrl
            return UncompletedStateChange(guid: guid)
        }

        // The CAS version of every row that carries one. Absent on a server predating it, and then
        // the row simply seeds nothing: its first push keeps the `0` sentinel, as before. A row with no `completed`
        // seeds nothing either: absent is not `false`, and an entry that read "unfinished" would be compared with
        // the library as if the row had said so.
        let versions: [PulledPlaybackVersion] = states.compactMap { row in
            guard let version = row.version, let completed = row.completed else { return nil }
            return PulledPlaybackVersion(episodeUrl: row.episodeUrl, episodeGuid: row.episodeGuid, version: version,
                                         completed: completed, positionSec: row.positionSec)
        }

        // The server's own cursor. Surfaced verbatim — never re-derived from the action
        // timestamps above, which carry whichever client's clock wrote them.
        return (actions: actions, hidden: hidden, completed: completed, uncompleted: uncompleted, favorited: favorited, versions: versions, serverToken: response.timestamp, hasMore: response.hasMore ?? false)
    }
    
    @discardableResult
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        try await syncQueue(items: items, baseVersion: nil)
    }

    func syncQueue(items: [QueueSyncItem], baseVersion: Int64?) async throws -> QueueSyncResult {
        try await syncQueue(items: items, baseVersion: baseVersion, declaration: nil)
    }

    /// The push, with the declaration (when there is one) as two top-level booleans next to `items` and `base_version`.
    /// A `nil` declaration adds nothing to the body. Its signature is exactly the protocol requirement's, or the protocol's
    /// default would answer in its place and drop the declaration without a word.
    func syncQueue(items: [QueueSyncItem], baseVersion: Int64?, declaration: QueueClipDeclaration?) async throws -> QueueSyncResult {
        let proItems = items.map { item in
            ProQueueSyncItem(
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
        let request = ProQueueSyncRequest(items: proItems, baseVersion: baseVersion, declaration: declaration)
        let body = try encoder.encode(request)
        logger.info("Queue sync: pushing \(items.count) items (\(body.count) bytes, baseVersion=\(baseVersion.map(String.init) ?? "nil"))")
        let data = try await performPOST(path: "/api/yourpods/queue/sync", body: body)
        
        // Parse the server's authoritative response queue
        let response = try decoder.decode(ProQueueResponse.self, from: data)
        let droppedCount = response.droppedItems?.count ?? 0
        logger.info("Queue synced: pushed \(items.count) items, server returned \(response.queue.count) (explicitly dropped \(droppedCount))")
        
        // Diagnostic: detect items the server silently dropped (bug tracking)
        // Only count it as silently dropped if it's NOT in the explicit droppedItems list
        if response.queue.count + droppedCount < items.count {
            let responseGuids = Set(response.queue.compactMap(\.episodeGuid))
            let responseUrls = Set(response.queue.map(\.episodeUrl))
            let explicitDroppedGuids = Set(response.droppedItems?.compactMap(\.guid) ?? [])
            let explicitDroppedUrls = Set(response.droppedItems?.map(\.episodeUrl) ?? [])
            
            for pushed in items {
                let guidMatch = pushed.episodeGuid.map { responseGuids.contains($0) || explicitDroppedGuids.contains($0) } ?? false
                let urlMatch = responseUrls.contains(pushed.episodeUrl) || explicitDroppedUrls.contains(pushed.episodeUrl)
                if !guidMatch && !urlMatch {
                    logger.warning("Queue sync: SERVER SILENTLY DROPPED item: \(pushed.title ?? "nil") guid=\(pushed.episodeGuid ?? "nil") url=\(pushed.episodeUrl) sortOrder=\(pushed.sortOrder)")
                }
            }
        }
        
        let mappedItems = response.queue.compactMap(QueueSyncItem.init)
        
        let mappedDropped = response.droppedItems?.map(QueueDroppedItem.init) ?? []
        
        return QueueSyncResult(items: mappedItems, droppedItems: mappedDropped, version: response.version,
                               queueShown: response.queueShown)
    }

    func getQueue() async throws -> [QueueSyncItem] {
        try await getQueueWithVersion().items
    }

    func getQueueWithVersion() async throws -> QueueSyncPullResult {
        try await getQueueWithVersion(declaration: nil)
    }

    /// Asks the server to answer a queue pull from what it holds, without reading any queued show's feed (the server
    /// reads the exact string `cached`). A row's feed-derived
    /// `duration` and `pubDate` are then absent unless the server read that feed in the last 10 minutes; absent means "not known
    /// here", so a merge keeps what the device holds. A server before that build ignores the parameter and answers the slow way.
    /// Not part of `QueueClipDeclaration.pullQuery`: that constant is the clip declaration and stays exactly that.
    static let enrichCachedQuery = "enrich=cached"

    /// The pull; a declaration asks the server for clip and topic rows too (`QueueClipDeclaration.pullQuery`), and every pull asks
    /// for the cached answer (`enrichCachedQuery`). Its signature is exactly the protocol requirement's (see
    /// `syncQueue(items:baseVersion:declaration:)`).
    func getQueueWithVersion(declaration: QueueClipDeclaration?) async throws -> QueueSyncPullResult {
        // Any non-nil declaration sends the whole declaration: only `.declared` exists, and the server reads the exact string `1`.
        let parameters = declaration == nil ? [Self.enrichCachedQuery] : [QueueClipDeclaration.pullQuery, Self.enrichCachedQuery]
        let data = try await performGET(path: "/api/yourpods/queue?" + parameters.joined(separator: "&"))
        let response = try decoder.decode(ProQueueResponse.self, from: data)
        let items = response.queue.compactMap(QueueSyncItem.init)
        return QueueSyncPullResult(items: items, version: response.version)
    }
    
    /// Removes the server's queue row (and leaves its tombstone) for one episode.
    ///
    /// `encodedQueryValue`, not `.urlQueryAllowed`: an enclosure URL is a whole
    /// URL inside a query value and routinely ends in
    /// `?utm_source=rss&utm_medium=pod`. `.urlQueryAllowed` passes `?`, `&` and
    /// `=` through raw, so `Query().Get("episodeUrl")` returned the truncated
    /// prefix, the DELETE matched no row, and the episode came back on the next
    /// queue pull — the user removes it from Up Next and it keeps returning.
    func deleteQueueItem(episodeUrl: String) async throws {
        guard let encoded = Self.encodedQueryValue(episodeUrl) else {
            logger.error("Failed to encode episodeUrl for queue deletion: \(episodeUrl)")
            return
        }
        try await performDELETE(path: "/api/yourpods/queue?episodeUrl=\(encoded)")
        logger.info("Deleted queue item: \(episodeUrl)")
    }

    /// Removes one clip row (a moment or topic in Up Next) by its clip id, leaving the episode's own row and its
    /// other clip rows. The server answers `204 No Content`, which
    /// `validateResponse` accepts as any 2xx.
    ///
    /// Both values go through `encodedQueryValue` for the reason `deleteQueueItem` documents: the enclosure URL
    /// is a whole URL inside a query value, and a raw `&` or `?` truncates it.
    func deleteQueueClip(episodeUrl: String, clipId: String) async throws {
        guard let encodedUrl = Self.encodedQueryValue(episodeUrl),
              let encodedClip = Self.encodedQueryValue(clipId) else {
            logger.error("Failed to encode episodeUrl or clipId for clip row deletion: \(clipId)")
            return
        }
        try await performDELETE(path: "/api/yourpods/queue?episodeUrl=\(encodedUrl)&clipId=\(encodedClip)")
        logger.info("Deleted queue clip row: \(clipId)")
    }

    @discardableResult
    func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? {
        struct AddRequest: Encodable {
            let podcastUrl: String
            let episodeUrl: String
            let episodeGuid: String?
            let title: String?
            let podcastTitle: String?
            let artUrl: String?
            let addToTop: Bool
        }
        let req = AddRequest(
            podcastUrl: item.podcastUrl, episodeUrl: item.episodeUrl, episodeGuid: item.episodeGuid,
            title: item.title, podcastTitle: item.podcastTitle, artUrl: item.artworkUrl, addToTop: addToTop
        )
        // camelCase endpoint — do NOT use self.encoder (.convertToSnakeCase). The
        // server decodes json:"episodeUrl","addToTop", etc.; snake_case keys make
        // `EpisodeURL == ""` and the handler 400s "episodeUrl is required".
        //
        // `camelCaseEncoder()` rather than a bare `JSONEncoder()`: the keys are
        // identical either way (a plain encoder emits property names verbatim),
        // but a bare one has no `dateEncodingStrategy`, so the day someone adds
        // a `Date` to `AddRequest` it silently ships as a JSON number — the
        // shipped defect of 77374015. One encoder, one place to be right.
        let body = try Self.camelCaseEncoder().encode(req)
        let data = try await performPOST(path: "/api/yourpods/queue/add", body: body)
        logger.info("Added queue item on server (additive): \(item.episodeUrl)")
        struct AddResponse: Decodable {
            let version: Int?
        }
        return try? decoder.decode(AddResponse.self, from: data).version
    }

    // MARK: - Enhanced API (Non-Protocol)
    
    /// Validate the session and get user info.
    func validateSession() async throws -> ProSessionResponse {
        let data = try await performPOST(path: "/auth/session", body: nil)
        do {
            return try decoder.decode(ProSessionResponse.self, from: data)
        } catch {
            // The body carries the account email and an app password: log its shape (length and top-level key
            // names) to diagnose a mismatch, never its contents.
            let keys = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?.keys.sorted() ?? []
            logger.error("validateSession decode failed: bodyLen=\(data.count, privacy: .public) keys=[\(keys.joined(separator: ","), privacy: .public)] — \(error.localizedDescription)")
            throw error
        }
    }
    
    /// Permanently delete the user's YourPods Sync account and all associated data.
    ///
    /// The server handles Firebase Auth deletion via the Admin SDK — the iOS app
    /// must NOT call `user.delete()`. After a successful 200 response, call
    /// `Auth.auth().signOut()` locally and clear Keychain/profile data.
    ///
    /// - Parameter reason: Optional user feedback about why they're leaving.
    func deleteAccount(reason: String? = nil) async throws {
        struct DeleteRequest: Encodable {
            let confirmation: String
            let reason: String?
        }
        let request = DeleteRequest(confirmation: "DELETE", reason: reason)
        let body = try encoder.encode(request)
        try await performPOST(path: "/account/delete", body: body)
        logger.info("Server account and all data deleted")
    }

    /// Change the user's password. The server verifies the current password
    /// and updates to the new one. All refresh tokens are revoked server-side.
    ///
    /// After success, the caller should sign out locally and navigate to login.
    ///
    /// - Parameters:
    ///   - currentPassword: The user's current password (verified server-side).
    ///   - newPassword: The new password (min 6 characters, enforced server-side).
    func changePassword(currentPassword: String, newPassword: String) async throws {
        struct ChangePasswordRequest: Encodable {
            let currentPassword: String
            let newPassword: String
        }
        let request = ChangePasswordRequest(currentPassword: currentPassword, newPassword: newPassword)
        // camelCase: the handler decodes `currentPassword` / `newPassword` and Go
        // zero-fills anything else, so the shared snake_case `encoder` made every
        // change 400 on the first gate, "currentPassword is required".
        let body = try Self.camelCaseEncoder().encode(request)
        try await performPOST(path: "/account/change-password", body: body)
        logger.info("Password changed successfully")
    }


    /// Push current playback position to the server.
    ///
    /// ⚠️ This signature must keep matching the `SyncClient` requirement EXACTLY —
    /// including `baseVersion` and `metadata`, which are intentionally NOT defaulted here. A defaulted
    /// parameter changes the declaration name, stops it witnessing the requirement, and
    /// every `any SyncClient` call site silently reaches the no-op default instead. That
    /// exact failure has shipped twice (`getCurrentPlayback`, `uncompletePlayback`).
    @discardableResult
    func syncPlayback(
        podcastUrl: String,
        episodeUrl: String,
        episodeGuid: String?,
        positionSec: Double?,
        durationSec: Double?,
        nowPlaying: Bool?,
        completed: Bool?,
        deviceId: String?,
        clientUpdatedAt: Date?,
        baseVersion: Int64?,
        metadata: PlaybackRowMetadata?
    ) async throws -> ProPlaybackSyncResponse? {
        let request = ProPlaybackSyncRequest(
            podcastUrl: podcastUrl,
            episodeUrl: episodeUrl,
            episodeGuid: episodeGuid,
            positionSec: positionSec,
            durationSec: durationSec,
            nowPlaying: nowPlaying,
            completed: completed,
            deviceId: deviceId,
            clientUpdatedAt: clientUpdatedAt,
            baseVersion: baseVersion,
            title: metadata?.title,
            podcastTitle: metadata?.podcastTitle,
            artUrl: metadata?.artUrl
        )
        let body = try encoder.encode(request)
        let data = try await performPOST(path: "/api/yourpods/playback/sync", body: body)
        // `try?`, not `try`: the push itself already succeeded (non-2xx throws inside
        // performPOST). A body we cannot parse — an empty one, a proxy that stripped it,
        // a server predating CAS answers — means there is no CAS answer to act on, which is
        // not the same as a failed write and must not be reported as one.
        return try? decoder.decode(ProPlaybackSyncResponse.self, from: data)
    }

    var supportsPlaybackBatch: Bool { true }

    /// `POST /playback/sync` with `items` as one array body: the completion drain's batch.
    ///
    /// ⚠️ This signature must keep matching the `SyncClient` requirement EXACTLY, as `syncPlayback`'s must: a near miss
    /// stops it witnessing the requirement, and every `any SyncClient` caller reaches the no-op default.
    func syncPlaybackBatch(_ items: [ProPlaybackSyncRequest]) async throws -> ProPlaybackSyncResponse? {
        let body = try encoder.encode(items)
        let data = try await performPOST(path: "/api/yourpods/playback/sync", body: body)
        // As `syncPlayback`: the writes already succeeded, so an answer that cannot be read means no acks, not a failure.
        return try? decoder.decode(ProPlaybackSyncResponse.self, from: data)
    }
    
    /// Get the most recent playback state from the server.
    /// Server wraps the state in `{ "state": { ... } }`.
    // Signature MUST stay `getCurrentPlayback()` — exactly matching the
    // `SyncClient` protocol requirement. An extra (even defaulted) parameter
    // changes the declaration name to `getCurrentPlayback(episodeUrl:)`, which
    // no longer witnesses the requirement; every call site holds the client as
    // `any SyncClient`, so the call would silently dispatch to the protocol's
    // default no-op (`return nil`) and the now-playing read would vanish.
    func getCurrentPlayback() async throws -> ProPlaybackState? {
        let data = try await performGET(path: "/api/yourpods/playback/current")
        struct Wrapper: Codable { let state: ProPlaybackState? }
        // Diagnostic: a silent `try?` here was indistinguishable from "server has no
        // state." Log the decode outcome so a "device isn't pulling" report can be
        // pinned to decode-failure vs genuinely-empty vs a populated state.
        do {
            let state = try decoder.decode(Wrapper.self, from: data).state
            if let state {
                // Public: decode-shape booleans/ints (no PII). Private: the episode
                // title (user content — redacted in archived/exported logs).
                logger.info("getCurrentPlayback: decoded state nowPlaying=\(state.nowPlaying.map(String.init) ?? "nil", privacy: .public) completed=\(state.completed.map(String.init) ?? "nil", privacy: .public) pos=\(state.positionSec, format: .fixed(precision: 0), privacy: .public)s title='\(state.title ?? "?")'")
            } else {
                logger.info("getCurrentPlayback: server returned state=nil (no active playback)")
            }
            return state
        } catch {
            // Non-PII decode breadcrumb: the SET of top-level key names the body
            // carried (field names, not values) pinpoints a shape/rename mismatch
            // without logging any user content. Body length is public; the raw body
            // and decode-error text stay default-private (redacted in archived logs).
            var keyReport = "unparseable-json"
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let inner = (obj["state"] as? [String: Any]) ?? obj
                keyReport = inner.keys.sorted().joined(separator: ",")
            }
            let body = String(data: data.prefix(512), encoding: .utf8) ?? "<non-utf8>"
            logger.error("getCurrentPlayback: DECODE FAILED bodyLen=\(data.count, privacy: .public) keys=[\(keyReport, privacy: .public)] — \(error.localizedDescription) body=\(body)")
            return nil
        }
    }
    
    func uncompletePlayback(
        podcastUrl: String,
        episodeUrl: String,
        episodeGuid: String?,
        clientUpdatedAt: Date?
    ) async throws {
        struct UncompleteRequest: Encodable {
            let podcastUrl: String
            let episodeUrl: String
            let episodeGuid: String?
            /// A `Date`, formatted by the encoder rather than at this call site.
            /// The handler parses it with `time.Parse(time.RFC3339, …)` and
            /// falls back to server `now` on anything it cannot read, so the
            /// format is load-bearing: `now` would let a stale mark-unplayed
            /// beat a newer completion instead of being rejected by the
            /// `client_updated_at <=` guard in `MarkPlaybackUncompleted`.
            let clientUpdatedAt: Date?
        }
        let req = UncompleteRequest(
            podcastUrl: podcastUrl,
            episodeUrl: episodeUrl,
            episodeGuid: episodeGuid,
            clientUpdatedAt: clientUpdatedAt
        )
        // camelCase endpoint — do NOT use self.encoder (.convertToSnakeCase). The
        // server decodes json:"episodeUrl","clientUpdatedAt"; snake_case keys make
        // `EpisodeURL == ""` and the handler 400s "episodeUrl is required".
        //
        // `camelCaseEncoder()` emits the same keys a bare `JSONEncoder()` did AND
        // owns the fractional-RFC3339 `dateEncodingStrategy` this endpoint needs,
        // which is why the hand-rolled ISO8601 formatter that used to live here
        // is gone: two copies of that format is how one of them drifts.
        let body = try Self.camelCaseEncoder().encode(req)
        try await performPOST(path: "/api/yourpods/playback/uncomplete", body: body)
        logger.info("Un-completed episode on server: \(episodeUrl)")
    }

    /// Subscribe to a podcast.
    func addSubscription(podcastUrl: String) async throws {
        let request = ProSubscriptionAddRequest(podcastUrl: podcastUrl)
        let body = try encoder.encode(request)
        try await performPOST(path: "/api/yourpods/subscriptions/add", body: body)
    }

    /// The most adds one `POST /subscriptions/add` carries (agreed with the server).
    static let subscriptionAddChunkSize = 100

    /// Two or more adds, as JSON arrays of URL strings. Each chunk is all or nothing: a
    /// failure throws, so the caller keeps every add pending and the next sync resends them, which is safe.
    private func addSubscriptions(podcastUrls: [String]) async throws {
        for start in stride(from: 0, to: podcastUrls.count, by: Self.subscriptionAddChunkSize) {
            let chunk = Array(podcastUrls[start..<min(start + Self.subscriptionAddChunkSize, podcastUrls.count)])
            // A `[String]` has no keys, so casing doesn't apply. The snake_case `encoder` stays with its allowlisted
            // single-add callers (ProWireCasingAuditTests).
            let body = try Self.camelCaseEncoder().encode(chunk)
            try await performPOST(path: "/api/yourpods/subscriptions/add", body: body)
        }
    }
    
    /// Unsubscribe from a podcast.
    /// Server contract: POST /api/yourpods/subscriptions/remove
    /// Body: { "podcast_url": "..." } — server accepts podcastUrl, podcast_url, feedUrl, url, etc.
    func removeSubscription(podcastUrl: String) async throws {
        let request = ProSubscriptionRemoveRequest(podcastUrl: podcastUrl)
        let body = try encoder.encode(request)
        try await performPOST(path: "/api/yourpods/subscriptions/remove", body: body)
    }

    
    /// Bulk migrate local data to the server (first-time cloud-account connect).
    ///
    /// camelCase endpoint — do NOT use `self.encoder` (`.convertToSnakeCase`).
    /// The handler decodes `json:"episodeActions"` and, per item,
    /// `json:"podcastUrl"/"episodeUrl"/"episodeGuid"/"positionSec"/"totalSec"`.
    /// Under snake_case Go zero-fills the lot: `episode_actions` matches no
    /// field, so the slice decodes empty and the migration imports the
    /// subscriptions and none of the history, while still answering 200.
    ///
    /// The timestamp is an RFC 3339 **string** (`EpisodeAction.timestamp` is
    /// epoch seconds, so `isoWithTZ` — whole seconds — carries it exactly; no
    /// fourth formatter). Two separate reasons it cannot stay a number:
    /// `Timestamp` is a Go `string`, and `json.Decode` fails the *whole body* on
    /// a type mismatch — 400 "invalid body" before a single subscription is
    /// upserted. And any string the handler cannot parse falls back to
    /// `time.Now()`, re-dating the user's entire history to this instant.
    func migrate(subscriptions: [String], episodeActions: [EpisodeAction]) async throws -> ProMigrateResponse {
        let actions = episodeActions.map { action in
            ProMigrateAction(
                podcastUrl: action.podcast,
                episodeUrl: action.episode,
                episodeGuid: action.guid,
                action: action.action,
                positionSec: action.position,
                totalSec: action.total,
                timestamp: EpisodeAction.isoWithTZ.string(
                    from: Date(timeIntervalSince1970: TimeInterval(action.timestamp))
                )
            )
        }
        let request = ProMigrateRequest(subscriptions: subscriptions, episodeActions: actions)
        let body = try Self.camelCaseEncoder().encode(request)
        let data = try await performPOST(path: "/api/yourpods/migrate", body: body)
        let response = try decoder.decode(ProMigrateResponse.self, from: data)

        // A migration that drops the history is exactly what shipped, so a
        // zero-import is logged as its own line rather than folded into the
        // success one. `imported` counts only successful InsertEpisodeAction
        // calls, so this stays meaningful after the wire contract is correct.
        if !actions.isEmpty && response.episodeActionsImported == 0 {
            logger.error("Migration imported 0 of \(actions.count) episode actions (\(response.subscriptionsImported) subscriptions accepted) — listening history did NOT reach the server")
        } else {
            logger.info("Migration complete: \(response.subscriptionsImported) subscriptions, \(response.episodeActionsImported)/\(actions.count) episode actions imported")
        }
        return response
    }
    
    // ⚠️ v1 global settings endpoints (`/settings/global`, `/settings/podcasts`)
    // were removed — all settings sync uses v2 profile-scoped endpoints:
    //   GET/PATCH /settings/profile         → global profile settings
    //   GET/PATCH /settings/profile/podcasts → per-podcast overrides

    // MARK: - Profile Settings (v2)

    /// Get profile-level settings for the given profile name.
    func getProfileSettings(profileName: String) async throws -> ProProfileSettings? {
        guard let encoded = Self.encodedQueryValue(profileName) else {
            throw YourPodsProError.invalidURL
        }
        let data = try await performGET(path: "/api/yourpods/settings/profile?profileName=\(encoded)")
        return try? decoder.decode(ProProfileSettings.self, from: data)
    }

    /// Lower an `AnyCodableValue` to a `JSONSerialization`-compatible object.
    ///
    /// Recursive because layout keys are arrays of objects. Written as one
    /// function rather than inline in the loop so the array and object cases
    /// cannot drift apart from the scalar ones.
    private static func jsonObject(for value: AnyCodableValue) -> Any {
        switch value {
        case .string(let s): return s
        case .int(let i): return i
        case .double(let d): return d
        case .bool(let b): return b
        case .null: return NSNull()
        case .array(let items): return items.map { jsonObject(for: $0) }
        case .object(let dict): return dict.mapValues { jsonObject(for: $0) }
        }
    }

    /// Push profile-level settings to the server.
    func patchProfileSettings(profileName: String, payload: [String: AnyCodableValue]) async throws {
        // Build payload manually via JSONSerialization to handle mixed-type dict.
        // The envelope key must stay exactly `profileName`: the server's
        // PatchProfile uses a plain decoder, so `profile_name` decodes to an
        // empty string and canonicalizes to the DEFAULT profile — a
        // wrong-document write that returns no error.
        var dict: [String: Any] = ["profileName": profileName]
        var payloadDict: [String: Any] = [:]
        for (k, v) in payload {
            payloadDict[k] = Self.jsonObject(for: v)
        }
        dict["payload"] = payloadDict
        let data = try JSONSerialization.data(withJSONObject: dict)
        try await performPATCH(path: "/api/yourpods/settings/profile", body: data)
    }

    /// Get per-podcast overrides for the given profile.
    func getProfilePodcastSettings(profileName: String) async throws -> [ProPodcastSetting] {
        try await getProfilePodcastSettingsPage(profileName: profileName, since: nil).settings
    }

    /// `GET /settings/profile/podcasts`, with `?since=` when there is a cursor.
    ///
    /// `since` is the previous answer's `timestamp`, sent as given. The server parses it as RFC 3339 and, when it cannot,
    /// answers a full pull and says nothing, so it goes through `encodedQueryValue`: the `+` of a `+01:00` offset would
    /// otherwise reach the server as a space.
    func getProfilePodcastSettingsPage(profileName: String, since: String?) async throws -> PodcastSettingsPage {
        guard let encoded = Self.encodedQueryValue(profileName) else {
            throw YourPodsProError.invalidURL
        }
        var path = "/api/yourpods/settings/profile/podcasts?profileName=\(encoded)"
        if let since {
            guard let encodedSince = Self.encodedQueryValue(since) else { throw YourPodsProError.invalidURL }
            path += "&since=\(encodedSince)"
        }
        let data = try await performGET(path: path)
        struct Response: Decodable {
            let settings: [ProPodcastSetting]?
            let timestamp: String?

            enum CodingKeys: String, CodingKey { case settings, timestamp }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                settings = try container.decodeIfPresent([ProPodcastSetting].self, forKey: .settings)
                // A cursor of the wrong type is no cursor (the next pull is full); it must not fail the pull carrying the rows.
                timestamp = try? container.decodeIfPresent(String.self, forKey: .timestamp)
            }
        }
        let response = try decoder.decode(Response.self, from: data)
        return PodcastSettingsPage(settings: response.settings ?? [], timestamp: response.timestamp)
    }

    /// Upsert a per-podcast override for the given profile.
    func patchProfilePodcastSetting(profileName: String, podcastUrl: String, payload: [String: AnyCodableValue]) async throws {
        var dict: [String: Any] = ["profileName": profileName, "podcastUrl": podcastUrl]
        var payloadDict: [String: Any] = [:]
        for (k, v) in payload {
            payloadDict[k] = Self.jsonObject(for: v)
        }
        dict["payload"] = payloadDict
        let data = try JSONSerialization.data(withJSONObject: dict)
        try await performPATCH(path: "/api/yourpods/settings/profile/podcasts", body: data)
    }

    // MARK: - SyncClient Protocol: Per-Podcast Settings

    /// Protocol-conforming pull — delegates to `getProfilePodcastSettings`.
    /// The `since` parameter is not used: the delta cursor is the server's own `timestamp` string, which a `Date` would
    /// re-format. A delta pull goes through `pullPodcastSettingsPage`.
    func pullPodcastSettings(profileName: String, since: Date?) async throws -> [ProPodcastSetting] {
        try await getProfilePodcastSettings(profileName: profileName)
    }

    /// Protocol-conforming delta pull — delegates to `getProfilePodcastSettingsPage`.
    func pullPodcastSettingsPage(profileName: String, since: String?) async throws -> PodcastSettingsPage {
        try await getProfilePodcastSettingsPage(profileName: profileName, since: since)
    }

    /// Protocol-conforming push — delegates to `patchProfilePodcastSetting`.
    func pushPodcastSetting(profileName: String, podcastUrl: String, payload: [String: AnyCodableValue]) async throws {
        try await patchProfilePodcastSetting(profileName: profileName, podcastUrl: podcastUrl, payload: payload)
    }

    /// Batch push all per-podcast setting overrides in a single PATCH request.
    /// Uses `PATCH /api/yourpods/settings/profile/podcasts` with an `items` array body.
    /// Reduces N individual PATCH calls to 1 PATCH call, avoiding 429 rate limits.
    func pushPodcastSettingsBatch(
        profileName: String,
        items: [(podcastUrl: String, payload: [String: AnyCodableValue])]
    ) async throws {
        guard !items.isEmpty else { return }
        
        // Build batch payload: { "profileName": "...", "items": [ { "podcastUrl": "...", "payload": {...} }, ... ] }
        var batchItems: [[String: Any]] = []
        for item in items {
            var payloadDict: [String: Any] = [:]
            for (k, v) in item.payload {
                payloadDict[k] = Self.jsonObject(for: v)
            }
            batchItems.append([
                "podcastUrl": item.podcastUrl,
                "payload": payloadDict
            ])
        }
        
        let body: [String: Any] = [
            "profileName": profileName,
            "items": batchItems
        ]
        let data = try JSONSerialization.data(withJSONObject: body)
        
        try await performPATCH(path: "/api/yourpods/settings/profile/podcasts", body: data)
        logger.info("Batch pushed \(items.count) per-podcast settings in single PATCH request")
    }

    /// List all profile names for this user.
    func listProfiles() async throws -> [ProProfileInfo] {
        let data = try await performGET(path: "/api/yourpods/settings/profiles")
        struct Response: Codable { let profiles: [ProProfileInfo]? }
        let response = try? decoder.decode(Response.self, from: data)
        return response?.profiles ?? []
    }

    /// Fork the current profile into a new profile name, copying its settings
    /// and per-podcast overrides server-side.
    ///
    /// The field names are the whole point. The handler decodes
    ///
    /// ```go
    /// var body struct {
    ///     SourceProfile string `json:"sourceProfile"`
    ///     NewProfile    string `json:"newProfile"`
    /// }
    /// ```
    ///
    /// and this method used to send `{"from":…,"to":…}`. Neither key was a
    /// casing variant of the ones above, so no encoder strategy could have
    /// rescued it: Go ignored both, `NewProfile` arrived `""`, and the handler
    /// returned **400 "newProfile is required"** before the copy ever ran. Every fork since the feature
    /// shipped failed that way, silently, because the caller logs and continues.
    ///
    /// `sourceProfile` is canonicalised server-side,
    /// so it travels exactly as given. `newProfile` is **not** canonicalised by
    /// the handler — only checked for emptiness — which is why this method
    /// canonicalises the destination itself (see `canonicalProfileName`).
    ///
    /// Success is **201 Created**. A destination that already exists comes back
    /// as **409** (the copy rolls back on the unique-key violation, so the
    /// existing profile is untouched)
    /// — callers may treat that as benign, but nothing else.
    func forkProfile(from source: String, to destination: String) async throws {
        let canonicalDestination = Self.canonicalProfileName(destination)
        guard Self.canonicalProfileName(source) != canonicalDestination else {
            // Both names address the same server partition, so there is nothing
            // to copy: the server would answer 400 "source and new profile must
            // differ", which the caller would now (correctly) log as a failure.
            logger.info("Profile fork skipped: '\(source)' → '\(destination)' both resolve to the '\(canonicalDestination)' partition — nothing to copy")
            return
        }

        struct Request: Encodable {
            let sourceProfile: String
            let newProfile: String
        }
        // camelCase endpoint — do NOT use self.encoder (.convertToSnakeCase),
        // which would send source_profile/new_profile and reintroduce the same
        // zero-filled-fields 400.
        let body = try Self.camelCaseEncoder().encode(
            Request(sourceProfile: source, newProfile: canonicalDestination)
        )
        try await performPOST(path: "/api/yourpods/settings/profile/fork", body: body)
        logger.info("Profile forked: \(source) → \(canonicalDestination)")
    }

    /// Swift mirror of the server's canonical profile-name rule.
    ///
    /// The server keeps ONE settings partition per user regardless of tier, so
    /// `""`, the legacy Sync-tier name `"yourpodssync"` (which is also this
    /// client's default `proProfileName`) and `"yourpodspro"`
    /// (the server's default profile name) all address the same rows.
    /// Any other name is a genuine fork and is returned unchanged.
    ///
    /// Every *other* endpoint gets this for free: the handlers
    /// canonicalise the `profileName` they read. The fork endpoint applies it to `sourceProfile` only — `newProfile` is inserted verbatim —
    /// so a fork to a legacy tier name would create a real partition that no
    /// read path can ever address, and that a server startup task later merges
    /// into the canonical partition, right side winning. Mirroring the rule here
    /// is what keeps that partition from being created at all.
    ///
    /// Internal (not `private`) so wire-format tests can pin it directly.
    static func canonicalProfileName(_ requested: String) -> String {
        switch requested {
        case "", "yourpodssync", "yourpodspro": return "yourpodspro"
        default: return requested
        }
    }

    /// Percent-encodes a string for use as a query-string **value**.
    ///
    /// `.urlQueryAllowed` — which every `?profileName=` call site used to pass —
    /// is the set of characters legal *anywhere in a query string*, and a query
    /// string is where the separators live. It therefore leaves `&`, `=`, `+`
    /// and `?` untouched, which is correct for a whole query and a category
    /// error for one value inside it:
    ///
    /// * `Work & Home` → `profileName=Work & Home`, and
    ///   `r.URL.Query().Get("profileName")` returns `Work `.
    /// * `&shared` → `profileName=&shared`, and the handler reads `""` —
    ///   which `CanonicalProfileName` maps to the DEFAULT partition. The groups
    ///   endpoints are DELETE-then-INSERT full replaces, so that push deletes
    ///   the default profile's rows and replaces them with this device's.
    /// * `rock+pop` → `+` decodes to a space, silently merging two partitions.
    ///
    /// The right set for a value is RFC 3986's *unreserved* set
    /// (`ALPHA / DIGIT / "-" / "." / "_" / "~"`); everything else is escaped.
    /// It is deliberately stricter than necessary rather than an enumeration of
    /// the characters we happen to know are dangerous — that enumeration is what
    /// `.urlQueryAllowed` already was.
    ///
    /// Returns `nil` only when the string cannot be encoded at all (lone
    /// surrogates), which callers already treat as `invalidURL`.
    ///
    /// Internal (not `private`) so wire-format tests can pin it directly.
    static func encodedQueryValue(_ value: String) -> String? {
        value.addingPercentEncoding(withAllowedCharacters: unreservedCharacters)
    }

    /// Spelled out ASCII rather than `CharacterSet.alphanumerics`: that property
    /// is every Unicode letter and digit, so it would pass `família` through
    /// unescaped — and `URL(string:)` rejects a non-ASCII URL outright. RFC 3986
    /// unreserved is ASCII-only, and this is the one set that both survives the
    /// server's decode and keeps the encoding `.urlQueryAllowed` already gave
    /// every accented name.
    private static let unreservedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    // MARK: - Listening Stats (v2)

    /// Push a batch of listening/skip events to the server.
    /// The server accepts a raw JSON array of event objects per the API spec.
    /// Client batches via `StatsEventBuffer`.
    func pushStatsEvents(_ events: [ProStatsEvent]) async throws {
        guard !events.isEmpty else { return }
        // camelCase endpoint — do NOT use self.encoder (.convertToSnakeCase). The
        // server's eventItem decodes json:"episodeUrl","eventType", etc.; snake_case
        // keys zero-fill it, the handler drops every row on
        // `!validTypes[EventType] || EpisodeURL == ""`, and the batch 400s with
        // "no valid events" — which the orchestrator restores and re-POSTs forever.
        let body = try Self.camelCaseEncoder().encode(events)
        try await performPOST(path: "/api/yourpods/stats/events", body: body)
        logger.info("Pushed \(events.count) stats events to server")
    }

    /// Get aggregated listening stats for the current user.
    /// The `since` parameter uses ISO 8601 (RFC 3339) format per backend spec.
    func getStats(since: Date? = nil) async throws -> ProStatsResponse? {
        var path = "/api/yourpods/stats"
        if let since {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            // `encodedQueryValue`, not raw interpolation: this formatter defaults
            // to GMT so it never emits `+` today, but that made this the last
            // raw-interpolated `?since=` site — the other two (episode actions,
            // annotations) already route through encodedQueryValue because a
            // positive-offset stamp's `+` decodes to a space in Go's net/url.
            // Routing this one through the same encoder closes the gap before
            // anyone sets `formatter.timeZone` to a local offset.
            if let encoded = Self.encodedQueryValue(formatter.string(from: since)) {
                path += "?since=\(encoded)"
            }
        }
        let data = try await performGET(path: path)
        return try? decoder.decode(ProStatsResponse.self, from: data)
    }

    // MARK: - Groups Sync (v2)

    /// Pull the full groups list for the given profile.
    func getGroups(profileName: String) async throws -> ProGroupsResponse? {
        guard let encoded = Self.encodedQueryValue(profileName) else {
            throw YourPodsProError.invalidURL
        }
        let data = try await performGET(path: "/api/yourpods/groups?profileName=\(encoded)")
        return try? decoder.decode(ProGroupsResponse.self, from: data)
    }

    /// Full-replace sync: push all local groups to the server.
    /// The server replaces its groups list with the supplied array.
    ///
    /// The profile MUST travel in the query string: the handler partitions on
    /// the canonical form of the query's `profileName` and reads the
    /// `profileName` in the body never. Since this is a DELETE-then-INSERT full
    /// replace, a missing query param does not merely misfile the push — it
    /// destroys whichever partition `""` canonicalises to.
    ///
    /// Body is `{profileName, groups, baseVersion, allowEmpty}` — `baseVersion`
    /// omits itself from the wire when nil (Optional synthesized encoding), and
    /// `allowEmpty` is always sent explicitly (server default is `false`).
    ///
    /// This method does NOT route through the shared `performPOST`/`validateResponse`
    /// pair: a 409 here carries a structured body (`version_conflict` or
    /// `empty_replace_refused`) the caller needs verbatim — `groups`/`groupsVersion`/
    /// `count` — and the generic path only ever throws a bare `.conflict`. Every
    /// other status still routes through `validateResponse` so error classification
    /// (401/402/403/429/5xx/network) does not fork from the rest of the client.
    func syncGroups(
        profileName: String,
        groups: [ProGroup],
        baseVersion: Int64?,
        allowEmpty: Bool
    ) async throws -> GroupsSyncOutcome {
        guard let encoded = Self.encodedQueryValue(profileName) else {
            logger.error("Groups sync skipped: profile name is not URL-encodable — \(profileName)")
            throw YourPodsProError.invalidURL
        }
        struct Payload: Encodable {
            let profileName: String
            let groups: [ProGroup]
            let baseVersion: Int64?
            let allowEmpty: Bool
        }
        let payload = Payload(profileName: profileName, groups: groups, baseVersion: baseVersion, allowEmpty: allowEmpty)
        // camelCase endpoint — do NOT use self.encoder (.convertToSnakeCase). The
        // server's group row decodes json:"sortOrder","iconName","colorHex";
        // snake_case keys zero-fill it, so every group lands with sortOrder 0 and
        // NULL icon/colour. It never 400s — the rows are simply stored wrong, and
        // the pushing device's first-pull guard means it never sees them again.
        let data = try Self.camelCaseEncoder().encode(payload)

        var request = try await buildRequest(method: "POST", path: "/api/yourpods/groups/sync?profileName=\(encoded)")
        request.httpBody = data

        let (responseData, response) = try await send(request, path: "/api/yourpods/groups/sync")

        if let http = response as? HTTPURLResponse, http.statusCode == 409,
           let body = try? decoder.decode(GroupsSyncConflictBody.self, from: responseData) {
            if body.code == "version_conflict", let version = body.groupsVersion {
                // A body with no `groups` list is still this conflict, not an unknown 409: the caller confirms it with a read.
                logger.warning("Groups sync: 409 version_conflict at version \(version) — \(body.groups.map { "\($0.count) server group(s)" } ?? "no group list") returned")
                return .versionConflict(groupsVersion: version, serverGroups: body.groups)
            }
            if body.code == "empty_replace_refused", let version = body.groupsVersion {
                logger.warning("Groups sync: 409 empty_replace_refused — server holds \(body.count ?? -1) group(s), allowEmpty was \(allowEmpty)")
                return .emptyReplaceRefused(groupsVersion: version, count: body.count ?? 0)
            }
            // A 409 with an unrecognised/absent code falls through to the shared
            // classification below rather than being guessed at here.
        }

        try validateResponse(response, data: responseData, path: "/api/yourpods/groups/sync")

        let success = try? decoder.decode(GroupsSyncSuccessBody.self, from: responseData)
        logger.info("Groups synced: \(groups.count) groups pushed to server\(success?.groupsVersion.map { " (version \($0))" } ?? "")")
        return .success(groupsVersion: success?.groupsVersion)
    }

    /// Pull the full group assignment list for the given profile.
    func getGroupAssignments(profileName: String) async throws -> ProGroupAssignmentsResponse? {
        guard let encoded = Self.encodedQueryValue(profileName) else {
            throw YourPodsProError.invalidURL
        }
        let data = try await performGET(path: "/api/yourpods/groups/assignments?profileName=\(encoded)")
        return try? decoder.decode(ProGroupAssignmentsResponse.self, from: data)
    }

    /// Server cap on one `/groups/assignments/sync` body: over it the handler answers `400 invalid body` and changes
    /// nothing.
    nonisolated static let groupAssignmentsMaxBodyBytes = 1_048_576

    /// Full-replace sync: push the full set of group assignments (which folder each show is in).
    ///
    /// Body is `{assignments, baseVersion}` plus `allowEmpty: true` only when set: `false` is the server's default, and the
    /// flag stays absent from every push a person did not ask for. The profile travels in
    /// the query string, as for `syncGroups`; the server deletes the partition before it inserts.
    ///
    /// camelCase endpoint — do NOT use `self.encoder` (`.convertToSnakeCase`). The server's assignment row decodes
    /// `json:"podcastUrl","groupId"`; with snake_case keys every GroupID decodes nil, the insert loop skips every row on
    /// `if a.GroupID == nil { continue }`, and the DELETE that opened the transaction stands — one call wipes every server
    /// assignment. Pinned against the server's `groups-assignments-sync-request.json`.
    ///
    /// Like `syncGroups`, this does not route through `performPOST`: a 409 carries a structured body (`version_conflict` with
    /// the current `assignments`, or `empty_replace_refused` with a `count`) the caller needs verbatim. Every other status
    /// still goes through `validateResponse`.
    ///
    /// A body over `groupAssignmentsMaxBodyBytes` is not sent: the server would answer `400`, and a full replace cannot be
    /// split.
    func syncGroupAssignments(
        profileName: String,
        assignments: [ProGroupAssignment],
        baseVersion: Int64,
        allowEmpty: Bool
    ) async throws -> GroupAssignmentsSyncOutcome {
        guard let encoded = Self.encodedQueryValue(profileName) else {
            logger.error("Group assignments sync skipped: profile name is not URL-encodable — \(profileName)")
            throw YourPodsProError.invalidURL
        }
        struct Payload: Encodable {
            let assignments: [ProGroupAssignment]
            let baseVersion: Int64
            /// `true` or nil: Optional's synthesized encoding omits nil, so a routine push has no `allowEmpty` key.
            let allowEmpty: Bool?
        }
        let data = try Self.camelCaseEncoder().encode(
            Payload(assignments: assignments, baseVersion: baseVersion, allowEmpty: allowEmpty ? true : nil)
        )
        guard data.count <= Self.groupAssignmentsMaxBodyBytes else {
            logger.error("Group assignments sync not sent: \(assignments.count) assignments encode to \(data.count) bytes, over the server's \(Self.groupAssignmentsMaxBodyBytes)-byte cap")
            return .notSentBodyTooLarge(bytes: data.count)
        }

        var request = try await buildRequest(method: "POST", path: "/api/yourpods/groups/assignments/sync?profileName=\(encoded)")
        request.httpBody = data

        let (responseData, response) = try await send(request, path: "/api/yourpods/groups/assignments/sync")

        if let http = response as? HTTPURLResponse, http.statusCode == 409,
           let body = try? decoder.decode(GroupAssignmentsSyncConflictBody.self, from: responseData) {
            if body.code == "version_conflict", let version = body.assignmentsVersion, let serverAssignments = body.assignments {
                logger.warning("Group assignments sync: 409 version_conflict at version \(version) — \(serverAssignments.count) server row(s) returned for re-merge")
                return .versionConflict(assignmentsVersion: version, serverAssignments: serverAssignments)
            }
            if body.code == "empty_replace_refused", let version = body.assignmentsVersion {
                logger.warning("Group assignments sync: 409 empty_replace_refused — server holds \(body.count ?? -1) row(s), allowEmpty was \(allowEmpty)")
                return .emptyReplaceRefused(assignmentsVersion: version, count: body.count ?? 0)
            }
            // A 409 with an unrecognised/absent code falls through to the shared classification below.
        }

        try validateResponse(response, data: responseData, path: "/api/yourpods/groups/assignments/sync")

        let success = try? decoder.decode(GroupAssignmentsSyncSuccessBody.self, from: responseData)
        logger.info("Group assignments synced: \(assignments.count) assignments pushed to server\(success?.assignmentsVersion.map { " (version \($0))" } ?? "")")
        return .success(assignmentsVersion: success?.assignmentsVersion)
    }

    // MARK: - Hidden Episodes
    
    /// Hide episodes on the server.
    /// Sets hidden flag (and isPlayed = true) for the specified episodes.
    /// Accepts a single object or array body per the API spec.
    ///
    /// Chunked at the same `unhideChunkSize` as its `unhideEpisodes` sibling
    /// both hit the root router behind the same `MaxBytesReader(w,
    /// r.Body, 1<<20)` 1MB cap, and each `ProHideEpisodeRequest` carries a
    /// second URL (`podcastUrl`) on top of `episodeUrl`, so it is never bigger
    /// per-item than an unhide entry — the same chunk size is not looser here.
    /// Before this, a large batch (bulk-select hide, or the auto-hide push)
    /// could trip the cap and fail the whole batch instead of the excess only.
    func hideEpisodes(_ allEpisodes: [ProHideEpisodeRequest]) async throws {
        // A chunk whose items all have an empty `episodeUrl` is a permanent 400 "no valid episodes" (the server trims
        // with Go's strings.TrimSpace), which the pending-hide drain would resend forever, ahead of every later chunk.
        // A blank one can never be stored, so it is left out; if nothing is left there is no request, and the caller
        // clears the entries as pushed.
        let episodes = allEpisodes.filter { !$0.episodeUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if episodes.count < allEpisodes.count {
            logger.error("Hide push: left out \(allEpisodes.count - episodes.count) episode(s) with a blank address")
        }
        guard !episodes.isEmpty else { return }
        for start in stride(from: 0, to: episodes.count, by: Self.unhideChunkSize) {
            let chunk = Array(episodes[start ..< min(start + Self.unhideChunkSize, episodes.count)])
            // camelCase endpoint — do NOT use self.encoder (.convertToSnakeCase). The
            // server's hideReq decodes json:"episodeUrl","podcastUrl"; snake_case keys
            // zero-fill it, every item is filtered out on `it.EpisodeURL == ""`, and
            // the request 400s with "no valid episodes" — silently, since all call
            // sites push best-effort.
            let body = try Self.camelCaseEncoder().encode(chunk)
            try await performPOST(path: "/api/yourpods/episodes/hide", body: body)
        }
        logger.info("Hidden \(episodes.count) episode(s) on server")
    }

    /// Unhide a single episode on the server.
    func unhideEpisode(episodeUrl: String) async throws {
        struct UnhideRequest: Codable {
            let episodeUrl: String
        }
        // camelCase endpoint — see hideEpisodes. Unhide decodes a single object
        // with json:"episodeUrl" and rejects an empty one outright
        // ("episodeUrl required"), so snake_case never clears a hidden flag.
        let body = try Self.camelCaseEncoder().encode(UnhideRequest(episodeUrl: episodeUrl))
        try await performPOST(path: "/api/yourpods/episodes/unhide", body: body)
        logger.info("Unhidden episode on server: \(episodeUrl)")
    }

    /// How many episodes go in one `/episodes/unhide` request.
    ///
    /// The server wraps the ROOT router in
    /// `http.MaxBytesReader(w, r.Body, 1<<20)`, so a 1MB cap applies to every
    /// route, and the unhide handler reads the body with a plain `io.ReadAll` —
    /// when the reader trips, that returns an error and the handler answers
    /// **400 "invalid request body"**, which reads like malformed JSON rather
    /// than "too big". On this endpoint, whose history is camelCase-vs-snake_case
    /// 400s, that points at the wrong suspect.
    ///
    /// Whether a real unhide-all fits depends on URL length, which is the worst
    /// thing for it to depend on: ~300 bytes per URL is fine at any size, but
    /// ~1500 (chained tracking prefixes — common enough that this app ships a
    /// stripper for them) puts 665 episodes at ~1.01MB. It would pass on every
    /// test library and fail on somebody's real one. 200 stays far under the cap
    /// at any plausible URL length and still turns 665 sequential round trips
    /// into 4.
    private static let unhideChunkSize = 200

    /// Unhide a batch of episodes on the server.
    ///
    /// Signature matches the protocol declaration exactly — no extra parameter,
    /// no default value. A mismatch stops this method witnessing the requirement,
    /// and dispatch through `any SyncClient` then silently falls to the
    /// extension's default, which loops the singular call: no compile error, no
    /// runtime error, just the fan-out this method exists to remove.
    /// `ProHideWireFormatTests` counts requests through `any SyncClient` for
    /// exactly that reason.
    ///
    /// The response's `count` is deliberately not read. The server increments it
    /// once per statement that executed without error, not per row changed, so a
    /// URL with no `playback_states` row still counts — it always equals the
    /// request length and can never report a partial failure.
    func unhideEpisodes(_ episodeUrls: [String]) async throws {
        guard !episodeUrls.isEmpty else { return }

        struct UnhideRequest: Codable {
            let episodeUrl: String
        }

        for start in stride(from: 0, to: episodeUrls.count, by: Self.unhideChunkSize) {
            let chunk = episodeUrls[start ..< min(start + Self.unhideChunkSize, episodeUrls.count)]
            // camelCase endpoint — do NOT use self.encoder (.convertToSnakeCase);
            // see hideEpisodes. Each row is filtered independently on
            // `it.EpisodeURL == ""`, so a mis-spelled key unhides nothing and
            // still answers 200.
            let body = try Self.camelCaseEncoder().encode(chunk.map { UnhideRequest(episodeUrl: $0) })
            try await performPOST(path: "/api/yourpods/episodes/unhide", body: body)
        }
        logger.info("Unhidden \(episodeUrls.count) episode(s) on server")
    }

    // MARK: - Favorite Episodes

    /// Star episodes on the server.
    ///
    /// Signature matches the protocol declaration exactly — no extra parameter,
    /// no default. A mismatch stops this method witnessing the requirement and
    /// silently falls through to the no-op default in the protocol extension,
    /// which looks identical to working code from every call site.
    func favoriteEpisodes(_ episodes: [ProFavoriteEpisodeRequest]) async throws {
        // camelCase endpoint — see hideEpisodes for why self.encoder
        // (.convertToSnakeCase) must not be used here: the server decodes
        // json:"episodeUrl","podcastUrl" and snake_case keys zero-fill it.
        let body = try Self.camelCaseEncoder().encode(episodes)
        try await performPOST(path: "/api/yourpods/episodes/favorite", body: body)
        logger.info("Favorited \(episodes.count) episode(s) on server")
    }

    /// Unstar a single episode on the server.
    func unfavoriteEpisode(episodeUrl: String) async throws {
        struct UnfavoriteRequest: Codable {
            let episodeUrl: String
        }
        let body = try Self.camelCaseEncoder().encode(UnfavoriteRequest(episodeUrl: episodeUrl))
        try await performPOST(path: "/api/yourpods/episodes/unfavorite", body: body)
        logger.info("Unfavorited episode on server: \(episodeUrl)")
    }

    /// Unstar a batch of episodes on the server, `unhideChunkSize` to a request.
    ///
    /// The handler takes a single object or an array of `{ episodeUrl }`, skips an entry with an empty address, and answers 400 only for a body that is not JSON or
    /// names no address. Behind the same router-wide 1 MB body cap as the unhide, so the same chunk size.
    ///
    /// Signature matches the protocol declaration exactly — no extra parameter, no default value. A mismatch stops this
    /// method witnessing the requirement, and dispatch through `any SyncClient` then silently falls to the extension's
    /// default, which loops the singular call: the fan-out this method exists to remove.
    /// `ProUnfavoriteBatchWireTests` counts requests through `any SyncClient` for exactly that reason.
    func unfavoriteEpisodes(_ episodeUrls: [String]) async throws {
        guard !episodeUrls.isEmpty else { return }

        struct UnfavoriteRequest: Codable {
            let episodeUrl: String
        }

        for start in stride(from: 0, to: episodeUrls.count, by: Self.unhideChunkSize) {
            let chunk = episodeUrls[start ..< min(start + Self.unhideChunkSize, episodeUrls.count)]
            // camelCase endpoint — do NOT use self.encoder (.convertToSnakeCase); see hideEpisodes.
            let body = try Self.camelCaseEncoder().encode(chunk.map { UnfavoriteRequest(episodeUrl: $0) })
            try await performPOST(path: "/api/yourpods/episodes/unfavorite", body: body)
        }
        logger.info("Unfavorited \(episodeUrls.count) episode(s) on server")
    }

    // MARK: - Sync Conflicts

    /// Fetch all unresolved conflicts from the server.
    /// Returns position conflicts and URL-rewrite conflicts separately.
    func getSyncConflicts() async throws -> ProSyncConflictsResponse {
        let data = try await performGET(path: "/api/yourpods/sync-conflicts")
        return try decoder.decode(ProSyncConflictsResponse.self, from: data)
    }

    /// Resolve a single position conflict authoritatively — the
    /// explicit-position shape.
    ///
    /// **For a conflict the server never recorded only**. It sends
    /// the position itself, so it needs no stored row — but for the same reason it passes
    /// no revalidation and no compare-and-set: the server writes it unconditionally. A
    /// conflict from `GET /sync-conflicts` goes through `resolveConflict(episodeUrl:resolution:)`
    /// instead.
    ///
    /// The write is authoritative — no `GREATEST`, no `nowPlaying` gate — so resolving
    /// *backwards* (the phone is behind the server, the common reason the sheet appears)
    /// lands instead of being silently refused. Pass `duration` whenever it is known;
    /// without it the server cannot prove the position is short of the end and cannot
    /// clear a stale `completed`.
    ///
    /// Resolving on one device suppresses re-prompting on all other devices: the
    /// handler's closing act deletes the conflict, the only single-conflict delete
    /// the server has.
    ///
    /// **camelCase endpoint.** The handler decodes `episodeUrl`/`podcastUrl`/
    /// `position`/`duration` and rejects
    /// an empty `EpisodeURL` outright, so the shared `.convertToSnakeCase` encoder
    /// answered `400 episodeUrl required` for every request iOS ever sent and the
    /// delete never ran. The server now accepts both casings permanently
    /// because older builds send snake_case forever — but camelCase is the
    /// contract, and `ProWireCasingAuditTests` allowlists the shared encoder only
    /// for endpoints whose Go tags are genuinely snake_case. This one's are not.
    func resolveConflict(
        episodeUrl: String,
        podcastUrl: String?,
        position: Int,
        duration: Int?
    ) async throws {
        let request = ProResolveConflictRequest(
            episodeUrl: episodeUrl,
            podcastUrl: podcastUrl,
            position: position,
            duration: duration
        )
        let body = try Self.camelCaseEncoder().encode(request)
        try await performPOST(path: "/api/yourpods/sync-conflicts/resolve", body: body)
        logger.info("Resolved conflict for \(episodeUrl) at position \(position)")
    }

    /// Resolve a conflict the server RECORDED by naming a side.
    ///
    /// The server reads the value off its stored row, after re-pruning it against live
    /// `playback_states`: `"local"` writes the row's `localPosition` (its author's), and
    /// `"server"` writes the LIVE server position the prune just restamped — which can
    /// differ from what the sheet showed. The write is compare-and-set on the position it
    /// validated.
    ///
    /// - Throws: `.conflictStale` for `409 {"code":"conflict_stale"}` (the row went stale,
    ///   or moved between validation and write — nothing was written); `.httpError(404)`
    ///   when no conflict is pending for the episode any more. The 2xx body is
    ///   `{"message":"conflict resolved"}` and carries no position: read it back with
    ///   `getPlaybackState(episodeUrl:)`.
    func resolveConflict(episodeUrl: String, resolution: ConflictSide) async throws {
        let request = ProResolveConflictBySideRequest(episodeUrl: episodeUrl, resolution: resolution)
        let body = try Self.camelCaseEncoder().encode(request)
        try await performPOST(path: "/api/yourpods/sync-conflicts/resolve", body: body)
        logger.info("Resolved recorded conflict for \(episodeUrl) as \(resolution.rawValue, privacy: .public)")
    }

    /// The stored playback row for ONE episode — `GET /playback/current?episodeUrl=`.
    ///
    /// Scoped by `GetPlaybackState`, so it has no fallback: the bare `/playback/current`
    /// returns the newest-UNFINISHED row when nothing is playing (and marks it
    /// `fallback: true`), which is how clients walked a player backwards through history.
    /// Deliberately not a parameter on `getCurrentPlayback()`: an extra argument there
    /// stops that method witnessing the `SyncClient` requirement and silently turns every
    /// now-playing read into the protocol's no-op.
    ///
    /// Returns nil only when the server holds no row for the episode (a 200 with `state: null`). An episode URL that cannot
    /// be percent-encoded throws `.invalidURL` rather than answering nil, so a caller can tell "no row" from "not read": the
    /// read-first re-add (`PlayerManager.requeueUnlessFinished`) sends `/queue/add` on no row and never on a read it could not
    /// make. The other callers already treat a throw as they treat nil (the conflict reconcile keeps the loaded episode;
    /// `resolveRecordedConflict`'s read-back applies nothing).
    func getPlaybackState(episodeUrl: String) async throws -> ProPlaybackState? {
        guard let encoded = Self.encodedQueryValue(episodeUrl) else {
            logger.error("getPlaybackState: could not percent-encode the episode URL — not reading")
            throw YourPodsProError.invalidURL
        }
        let data = try await performGET(path: "/api/yourpods/playback/current?episodeUrl=\(encoded)")
        struct Wrapper: Codable { let state: ProPlaybackState? }
        return try decoder.decode(Wrapper.self, from: data).state
    }

    /// Bulk-resolve all conflicts with a single strategy ("local" or "server").
    ///
    /// The handler reads `strategy` and 400s anything else. This was never a
    /// casing bug — `resolution` has no camel hump, so `.convertToSnakeCase`
    /// left it verbatim and the wire key really was the wrong word.
    func resolveAllConflicts(strategy: String) async throws {
        let request = ProResolveAllConflictsRequest(strategy: strategy)
        let body = try Self.camelCaseEncoder().encode(request)
        try await performPOST(path: "/api/yourpods/sync-conflicts/resolve-all", body: body)
        logger.info("Resolved all conflicts with strategy: \(strategy)")
    }

    /// Resolve a URL rewrite conflict (CDN or feed-host change).
    ///
    /// The handler decodes `oldUrl` / `newUrl` / `accept` (camelCase) and 400s
    /// an empty `OldURL` before touching anything, so this must not go through
    /// the shared `.convertToSnakeCase` encoder. Go's decoder is case-insensitive
    /// but not punctuation-insensitive, so `old_url` matched nothing and every
    /// request answered `400 "oldUrl required"` before looking at the feed. The
    /// server now decodes both casings as a compatibility shim for shipped
    /// builds; camelCase is still the contract.
    ///
    /// With `accept` true it soft-deletes the old subscription and adds the new
    /// one; either way it deletes the `"url_rewrite:" + oldUrl` conflict, which
    /// is what stops the server re-reporting the rewrite on every subsequent sync.
    ///
    /// `accept` is explicit because `false` is not a harmless default here: it
    /// clears the conflict *without* swapping the subscription. Reject calls the
    /// endpoint too, so the server's durable rejection is recorded.
    ///
    /// Returns the handler's one-field acknowledgement (`"url rewrite accepted"`
    /// / `"… rejected"`) — there is no affected-row count to report.
    func resolveUrlRewrite(oldUrl: String, newUrl: String, accept: Bool) async throws -> ProResolveUrlRewriteResponse {
        let request = ProResolveUrlRewriteRequest(oldUrl: oldUrl, newUrl: newUrl, accept: accept)
        let body = try Self.camelCaseEncoder().encode(request)
        let data = try await performPOST(path: "/api/yourpods/sync-conflicts/resolve-url-rewrite", body: body)
        return try decoder.decode(ProResolveUrlRewriteResponse.self, from: data)
    }
    
    /// Extract hidden state changes from the delta sync response.
    /// Called by ProSyncOrchestrator after getEpisodeActions() to update
    /// the local hidden set without changing the SyncClient protocol.
    ///
    /// Returns tuples of (guid, hidden) for states where `hidden` is non-nil.
    func getHiddenStateChanges(since: Int) async throws -> [(guid: String, episodeUrl: String, hidden: Bool)] {
        let data = try await performGET(path: "/api/yourpods/playback/recent?since=\(since)")
        
        struct RecentResponse: Codable {
            let states: [HiddenCheckAction]?
        }
        struct HiddenCheckAction: Codable {
            let episodeUrl: String
            let episodeGuid: String?
            let hidden: Bool?
        }
        
        let response = try decoder.decode(RecentResponse.self, from: data)
        return (response.states ?? []).compactMap { action in
            guard let hidden = action.hidden else { return nil }
            let guid = action.episodeGuid ?? action.episodeUrl
            return (guid: guid, episodeUrl: action.episodeUrl, hidden: hidden)
        }
    }

    // MARK: - Telemetry

    /// Report a playback error to the server for ops visibility.
    ///
    /// Fire-and-forget: failures are silently ignored. Telemetry must never
    /// affect playback or user experience.
    func reportPlaybackError(
        episodeUrl: String?,
        episodeGuid: String?,
        podcastUrl: String?,
        errorDescription: String,
        recoveryAttempt: Int,
        deviceId: String?,
        platform: String = "ios"
    ) async {
        let payload: [String: Any] = [
            "episodeUrl": episodeUrl ?? "",
            "episodeGuid": episodeGuid ?? "",
            "podcastUrl": podcastUrl ?? "",
            "error": errorDescription,
            "recoveryAttempt": recoveryAttempt,
            "deviceId": deviceId ?? "",
            "platform": platform,
            "timestamp": ISO8601DateFormatter().string(from: Date())
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        do {
            try await performPOST(path: "/api/yourpods/telemetry/playback-error", body: body)
        } catch {
            // Silent — telemetry must never disrupt playback
        }
    }

    // MARK: - GDPR Data Export

    /// Download all user data from the server as JSON (GDPR export).
    ///
    /// Returns the raw JSON `Data` from `POST /account/export-data`.
    func exportAccountData() async throws -> Data {
        return try await performPOST(path: "/account/export-data", body: nil)
    }

    // MARK: - Annotations Sync

    /// Push dirty annotations to the server in a single batch.
    /// Server upserts by client UUID — safe to retry (idempotent).
    ///
    /// **Response returns FULL annotation state** (all user annotations),
    /// not a delta-since. The `syncedAt` cursor is for subsequent GET pulls.
    ///
    /// Sending an empty annotations array returns the full current state —
    /// usable as a "pull everything" shortcut for initial sync.
    func syncAnnotations(_ items: [SyncAnnotationItem]) async throws -> AnnotationSyncResponse {
        let body = try Self.encodeAnnotationSyncBody(items)
        let data = try await performPOST(path: "/api/yourpods/annotations/sync", body: body)
        return try decoder.decode(AnnotationSyncResponse.self, from: data)
    }

    /// Encode the `/annotations/sync` push body.
    ///
    /// Unlike every other endpoint on this client, the annotations API speaks a
    /// **camelCase** wire contract (see the server's JSON tags, the web
    /// `annotationStore`, and the server's annotations delta fixture).
    /// We therefore use the encoder's default keys here — NOT the shared
    /// `.convertToSnakeCase` encoder. Encoding snake_case made the server's
    /// required-field guard (`episodeUrl`/`podcastUrl`) drop every item, so
    /// pushed creates and deletes silently no-op'd (`synced: 0`).
    static func encodeAnnotationSyncBody(_ items: [SyncAnnotationItem]) throws -> Data {
        struct Payload: Encodable { let annotations: [SyncAnnotationItem] }
        // Default keys = camelCase, matching the server. Do NOT add
        // `.convertToSnakeCase` here, or the server drops every item.
        //
        // `camelCaseEncoder()` sets no `keyEncodingStrategy` either, so the bytes
        // are identical to the bare `JSONEncoder()` that used to be here; what it
        // adds is the fractional-RFC3339 `dateEncodingStrategy`, so a `Date` added
        // to `SyncAnnotationItem` later cannot silently ship as a number.
        return try camelCaseEncoder().encode(Payload(annotations: items))
    }

    /// Pull annotation changes since last sync.
    ///
    /// Unlike most `?since=` cursors on this client, the `since` KEY must
    /// always be sent — even empty — for a full sync. The server dispatches
    /// on the key's PRESENCE, not on whether its value is non-empty:
    /// omitting it entirely falls through to a legacy cursorless 50-item
    /// paginated branch (no cursor, no tombstones — the device sticks on
    /// page 1 forever), while an empty `?since=` is the sanctioned full-pull
    /// form the server's own tests exercise directly.
    /// Response shape is identical to the `annotations` array in the push response.
    func pullAnnotations(since: String?) async throws -> AnnotationSyncResponse {
        // Same `+`-decodes-to-space hazard as the playback cursor — see
        // `getEpisodeActionsWithHiddenChanges`.
        let encodedCursor = since.flatMap(Self.encodedQueryValue) ?? ""
        let path = "/api/yourpods/annotations?since=\(encodedCursor)"
        let data = try await performGET(path: path)
        return try decoder.decode(AnnotationSyncResponse.self, from: data)
    }

    // MARK: - Translations
    //
    // These routes sit behind the server's Pro read gate. A Sync-tier account gets the ordinary Pro `402`.

    /// `GET /api/yourpods/translations?since=`: the listener's records changed at or after the cursor, oldest first,
    /// transcripts without `cues`.
    ///
    /// The `since` KEY is always sent, empty for a full pull, as `pullAnnotations` does. A cursor goes through
    /// `encodedQueryValue` and is sent back exactly as the server gave it: it keeps fractional seconds, and the
    /// server answers `400` to anything that is not RFC 3339. The reply decodes with a plain
    /// `JSONDecoder()`; one record that does not decode is skipped and counted, never fatal to the page.
    func pullTranslations(since: String?) async throws -> TranslationsDeltaResponse {
        let encodedCursor = since.flatMap(Self.encodedQueryValue) ?? ""
        let data = try await performGET(path: "/api/yourpods/translations?since=\(encodedCursor)")
        return try JSONDecoder().decode(TranslationsDeltaResponse.self, from: data)
    }

    /// `GET /api/yourpods/translations/episode`: this listener's live records for one episode, WITH `cues`.
    ///
    /// `feedUrl` is always sent; `guid` and `enclosureUrl` only when the caller has them, because the server matches
    /// the episode by either and refuses a request with neither as `400`. Each value goes through
    /// `encodedQueryValue`: an enclosure URL is a whole URL with its own `?` and `&`.
    func episodeTranslations(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> TranslationItemList {
        guard let encodedFeed = Self.encodedQueryValue(feedUrl) else { throw YourPodsProError.invalidURL }
        var path = "/api/yourpods/translations/episode?feedUrl=\(encodedFeed)"
        if let guid {
            guard let encoded = Self.encodedQueryValue(guid) else { throw YourPodsProError.invalidURL }
            path += "&guid=\(encoded)"
        }
        if let enclosureUrl {
            guard let encoded = Self.encodedQueryValue(enclosureUrl) else { throw YourPodsProError.invalidURL }
            path += "&enclosureUrl=\(encoded)"
        }
        let data = try await performGET(path: path)
        return try JSONDecoder().decode(TranslationItemList.self, from: data)
    }

    /// `POST /api/yourpods/translations/sync`: push records or tombstones.
    ///
    /// The caller keeps to the caps (20 items, a 900 KiB body); this method sends what it is given. The reply's
    /// `syncedAt` is not a pull cursor.
    func pushTranslations(_ items: [TranslationRecord]) async throws -> TranslationsPushResponse {
        let body = try Self.encodeTranslationsSyncBody(items)
        let data = try await performPOST(path: "/api/yourpods/translations/sync", body: body)
        return try JSONDecoder().decode(TranslationsPushResponse.self, from: data)
    }

    /// Encode the `/translations/sync` push body: `{items: [record]}`, each record through
    /// `TranslationRecord.forPush`, so the server's cursor (`serverUpdatedAt`) is never sent back.
    ///
    /// `camelCaseEncoder()`, never the instance's snake_case `encoder`. The server's `decodeDualCaseBytes` also
    /// accepts snake_case, but the contract's request fixture is camelCase, and a nil field is omitted rather than
    /// sent as `null`.
    static func encodeTranslationsSyncBody(_ items: [TranslationRecord]) throws -> Data {
        struct Payload: Encodable { let items: [TranslationRecord] }
        return try camelCaseEncoder().encode(Payload(items: items.map(\.forPush)))
    }

    // MARK: - Sync Unlock proof

    /// The exact body for a proof: one camelCase field, `transactionJWS` or `appTransactionJWS`. The server
    /// also accepts the snake_case twin, and this never sends it. Synthesized `Encodable` omits the nil field.
    ///
    /// `camelCaseEncoder()`, never the instance's snake_case `encoder`: this route decodes camelCase.
    static func syncUnlockRequestBody(_ proof: SyncUnlockProof) throws -> Data {
        let body: SyncUnlockRequestBody
        switch proof {
        case .transaction(let jws): body = SyncUnlockRequestBody(transactionJWS: jws, appTransactionJWS: nil)
        case .appTransaction(let jws): body = SyncUnlockRequestBody(transactionJWS: nil, appTransactionJWS: jws)
        }
        return try camelCaseEncoder().encode(body)
    }

    /// `POST /auth/sync-unlock` — sends a purchase proof. A locked account can reach it.
    ///
    /// 200, 409 and 422 are answers. Anything else throws, so a caller can degrade to a no-op: that includes the
    /// 404 an older server gives for a route it does not have, a 400 (a malformed body, which is a client bug),
    /// and a 200 that carries no tier.
    func submitSyncUnlockProof(_ proof: SyncUnlockProof) async throws -> SyncUnlockProofResult {
        let path = "/auth/sync-unlock"
        var request = try await buildRequest(method: "POST", path: path)
        request.httpBody = try Self.syncUnlockRequestBody(proof)
        let (data, response) = try await send(request, path: path)
        if let http = response as? HTTPURLResponse {
            switch http.statusCode {
            case 200:
                guard let body = try? JSONDecoder().decode(SyncUnlockTierBody.self, from: data) else {
                    throw YourPodsProError.invalidResponse
                }
                return .tier(body.accountTier)
            case 409:
                return .limitReached(limit: (try? JSONDecoder().decode(SyncUnlockRefusalBody.self, from: data))?.limit)
            case 422:
                return .rejected(reason: (try? JSONDecoder().decode(SyncUnlockRefusalBody.self, from: data))?.reason)
            default:
                break
            }
        }
        try validateResponse(response, data: data, path: path)
        throw YourPodsProError.invalidResponse
    }

    /// The routes the sync pause covers (see `validateResponse`).
    private static let syncRoutePrefix = "/api/yourpods/"

    /// The two routes behind the server's `ultraFetchLimit`: `POST /ultra/episodes` and `PUT /ultra/follows`. Both make
    /// the server fetch a feed, so they share one budget (30 a minute per IP address and per account). Matched on method AND path, so
    /// `GET /ultra/episodes?feedUrl=` and `DELETE /ultra/follows` are not in it. A 429 from these two says "unlock or follow less
    /// often", not "the household's bucket is empty", so `ultraRequest` does not report it to `rateLimitHook`.
    static func isUltraFetchLimited(method: String, path: String) -> Bool {
        switch method {
        case "POST": return path == "/api/yourpods/ultra/episodes" || path.hasPrefix("/api/yourpods/ultra/episodes?")
        case "PUT": return path == "/api/yourpods/ultra/follows" || path.hasPrefix("/api/yourpods/ultra/follows?")
        default: return false
        }
    }

    /// A 429's wait: its `Retry-After` as RFC 9110 delta-seconds (`retryAfterSec`, digits only), 10 when the header is
    /// absent, signed, fractional or an HTTP-date. Unclamped: `validateResponse` clamps the household-bucket 429 to what
    /// `SyncBackoff` applies; the Ultra fetch-limited 429 keeps the server's value.
    private static func rateLimitSeconds(_ http: HTTPURLResponse) -> Int {
        retryAfterSec(http) ?? 10
    }

    // MARK: - Private HTTP Helpers

    private func performGET(path: String) async throws -> Data {
        let request = try await buildRequest(method: "GET", path: path)
        let (data, response) = try await send(request, path: path)
        try validateResponse(response, data: data, path: path)
        return data
    }
    
    @discardableResult
    private func performPOST(path: String, body: Data?) async throws -> Data {
        var request = try await buildRequest(method: "POST", path: path)
        request.httpBody = body
        let (data, response) = try await send(request, path: path)
        try validateResponse(response, data: data, path: path)
        return data
    }
    
    @discardableResult
    private func performPATCH(path: String, body: Data) async throws -> Data {
        var request = try await buildRequest(method: "PATCH", path: path)
        request.httpBody = body
        let (data, response) = try await send(request, path: path)
        try validateResponse(response, data: data, path: path)
        return data
    }
    
    @discardableResult
    private func performDELETE(path: String) async throws -> Data {
        let request = try await buildRequest(method: "DELETE", path: path)
        let (data, response) = try await send(request, path: path)
        try validateResponse(response, data: data, path: path)
        return data
    }

    
    // MARK: - Ultra requests

    /// The one request path for the Ultra routes.
    ///
    /// The request is every Pro call's (`buildRequest`: User-Agent and Bearer token) plus `body`. By status:
    /// - `2xx`: `(data, response)`; the caller reads `Retry-After` from the response.
    /// - `401`, `402`, `429`: `validateResponse` throws (`.unauthorized`, one of the three 402 cases, or
    ///   `.rateLimited`). The 429 body is plain text and is never decoded. The one exception is a 429 on the two fetch-limited
    ///   routes (`isUltraFetchLimited`): it throws `.rateLimited` right here, so it never reaches `rateLimitHook`.
    /// - Any other status: `UltraRefusal` when the body is `{error, reason}` with a non-empty `reason`,
    ///   else `validateResponse` throws as it does for every Pro route.
    ///
    /// Only the transport call sits inside the `do`. An `UltraRefusal` is not a `YourPodsProError`, so
    /// the catch-all of `performGET`'s shape would turn it into `.connectionFailed`.
    func ultraRequest(method: String, path: String, body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        var request = try await buildRequest(method: method, path: path)
        request.httpBody = body
        let (data, response) = try await send(request, path: path)
        guard let http = response as? HTTPURLResponse else {
            throw YourPodsProError.invalidResponse
        }
        if (200...299).contains(http.statusCode) { return (data, http) }
        // The Ultra feed-fetch budget is its own bucket. Its 429 is thrown here, with the wait `validateResponse` would read, but is not
        // reported to `rateLimitHook`, so unlocking or following too fast does not pause the library's sync.
        if http.statusCode == 429, Self.isUltraFetchLimited(method: method, path: path) {
            throw YourPodsProError.rateLimited(retryAfterSec: Self.rateLimitSeconds(http))
        }
        if ![401, 402, 429].contains(http.statusCode),
           let refusal = try? JSONDecoder().decode(UltraRefusalBody.self, from: data),
           let reason = refusal.reason, !reason.isEmpty {
            throw UltraRefusal(status: http.statusCode, reason: reason)
        }
        try validateResponse(http, data: data, path: path)
        // `validateResponse` throws for every status outside 2xx; this line is only for the compiler.
        throw YourPodsProError.httpError(http.statusCode)
    }

    /// Sends a built request. On a 401, asks for a force-refreshed token and resends the SAME request once (same URL,
    /// method, headers and body bytes; only the bearer token differs), returning the second answer as it comes for the
    /// caller's `validateResponse`: a second 401 is `.unauthorized` as before, and is not retried again.
    ///
    /// Transport errors are translated here (`translateNetworkError`). When the forced refresh fails, nothing is resent:
    /// a revoked session stays `.unauthorized` and cancellation stays cancellation, while any other failure becomes
    /// `.sessionRefreshFailed`, systemic like the 401 it follows (a drain stops at once, keeping its entries) but never
    /// read as "sign in again".
    private func send(_ request: URLRequest, path: String) async throws -> (Data, URLResponse) {
        let first = try await transport(request, path: path)
        guard (first.1 as? HTTPURLResponse)?.statusCode == 401 else { return first }
        logger.warning("401 on \(path): resending once with a force-refreshed sign-in token")
        let token: String
        do {
            token = try await validToken(path: path, forcingRefresh: true)
        } catch YourPodsProError.connectionFailed(let host, let reason) {
            logger.error("401 on \(path) and the forced token refresh failed (\(reason)): stopping as systemic, not as a sign-out")
            throw YourPodsProError.sessionRefreshFailed(host: host, reason: reason)
        }
        try throwIfCancelledAfterToken(path: path)
        var retry = request
        retry.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try await transport(retry, path: path)
    }

    /// Ends a request whose task was cancelled while its token was out, before it is handed to the transport, with the error a
    /// cancelled request ends with (`translateNetworkError`'s `.cancelled`), so every caller sees an outcome it already handles.
    ///
    /// A token fetch cannot always be cancelled (Firebase's `getIDToken` cannot be), so a task cancelled while it waits gets its token
    /// late, and URLSession starts the load of a task that was cancelled before the transport call all the same. Without this check a
    /// cancelled caller (an Ultra drain past the after-sync pass's budget, a displaced sync) would still send, possibly after the
    /// listener signed out or changed account. It reads only `Task.isCancelled`: a request whose task is not cancelled is never
    /// failed by it.
    ///
    /// A request already on the wire when its task is cancelled is cancelled by URLSession, and the server may or may not have
    /// received it. That is accepted: the callers that matter keep their entry when a request ends cancelled, and the routes they write
    /// are idempotent.
    private func throwIfCancelledAfterToken(path: String) throws {
        guard Task.isCancelled else { return }
        logger.debug("Request cancelled on \(path) after its token came back: not sent")
        throw YourPodsProError.requestCancelled
    }

    /// One request of the list routes: every Pro call's request (`buildRequest`) with `body`,
    /// sent by `send`, as `syncGroups` does. By status:
    /// - `2xx`: `(data, status)`.
    /// - `400`, `404`, `409`, `410`: the refusal's `{error, index?, itemId?, list?}` as `SavedListWireError`. A `410` is
    ///   `.gone` whatever its body; a `404` is `.gone` or `.clipNotFound` by its word, and `.failed` without one; a `409`
    ///   is `.listFull`, `.listLimit` or `.versionConflict` by its word, and `.failed` otherwise; any `400` is `.invalid`.
    /// - Any other status: `validateResponse` classifies it first, so the 401 refresh, the account lock and the 429
    ///   pause happen as on every Pro route; then `.systemic` when every further request would meet it
    ///   (`YourPodsProError.isSystemic`: a 429, a 5xx, a locked account, a refused session), else `.failed`. A request
    ///   that never reached the server is classified the same way: a failed token refresh (`sessionRefreshFailed`) or a
    ///   signed-out session is `.systemic`, the network `.failed`.
    private func listRequest(method: String, path: String, body: Data? = nil) async throws(SavedListWireError) -> (Data, Int) {
        let answer: (Data, URLResponse)
        do {
            var request = try await buildRequest(method: method, path: path)
            request.httpBody = body
            answer = try await send(request, path: path)
        } catch {
            logger.error("Lists: \(method) \(path) did not reach the server: \(error.localizedDescription)")
            throw Self.listFailure(error)
        }
        let (data, response) = answer
        guard let http = response as? HTTPURLResponse else {
            logger.error("Lists: \(method) \(path) got an answer that is not HTTP")
            throw .failed
        }
        let status = http.statusCode
        if (200...299).contains(status) { return (data, status) }

        if [400, 404, 409, 410].contains(status) {
            let refusal = try? JSONDecoder().decode(SavedListRefusalBody.self, from: data)
            let mapped: SavedListWireError
            switch (status, refusal?.error) {
            case (410, _), (404, "list_not_found"): mapped = .gone
            case (404, "clip not found"): mapped = .clipNotFound
            case (409, "list_full"): mapped = .listFull
            case (409, "list_limit"): mapped = .listLimit
            case (409, "list_version_conflict"): mapped = refusal?.list.map { .versionConflict($0) } ?? .failed
            case (400, let word): mapped = .invalid(word: word ?? "", index: refusal?.index, itemId: refusal?.itemId)
            default: mapped = .failed
            }
            logger.warning("Lists: \(method) \(path) answered \(status) \(refusal?.error ?? "(no word)")")
            throw mapped
        }

        do {
            try validateResponse(http, data: data, path: path)
        } catch {
            logger.error("Lists: \(method) \(path) answered \(status): \(error.localizedDescription)")
            throw Self.listFailure(error)
        }
        // `validateResponse` throws for every status outside 2xx; this line is only for the compiler.
        logger.error("Lists: \(method) \(path) answered \(status), which validateResponse let through")
        throw .failed
    }

    /// A list route's failure that is not one of its refusals: `.systemic` when every further request would meet it
    /// (`YourPodsProError.isSystemic`), so the engine ends its pass; `.failed` otherwise.
    private static func listFailure(_ error: Error) -> SavedListWireError {
        YourPodsProError.isSystemic(error) ? .systemic : .failed
    }

    /// The one `session.data(for:)` call in the client.
    private func transport(_ request: URLRequest, path: String) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch {
            throw translateNetworkError(error, path: path)
        }
    }

    private func buildRequest(method: String, path: String) async throws -> URLRequest {
        guard let url = URL(string: "\(baseUrl)\(path)") else {
            throw YourPodsProError.invalidURL
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.applyYourPodsUserAgent()
        
        // Get a valid JWT from the auth provider (auto-refreshes if expired)
        let token = try await validToken(path: path)
        try throwIfCancelledAfterToken(path: path)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        
        return request
    }
    
    /// The bearer token, with a failure classified as a `YourPodsProError` like any other request failure.
    ///
    /// A revoked or signed-out session is `.unauthorized`, so the cycle ends its server half and drains stop
    /// (`isSystemic`); an offline token refresh reads as the same connection failure a request would. Task
    /// cancellation stays cancellation.
    private func validToken(path: String, forcingRefresh: Bool = false) async throws -> String {
        do {
            return try await authProvider.getValidToken(forcingRefresh: forcingRefresh)
        } catch let error as CancellationError {
            throw error
        } catch AuthProviderError.notAuthenticated, AuthProviderError.invalidCredentials {
            logger.error("No valid sign-in token for \(path): session is signed out or revoked")
            throw YourPodsProError.unauthorized
        } catch AuthProviderError.networkError(let underlying) {
            if underlying is CancellationError { throw underlying }
            let cause = (underlying as NSError).userInfo[NSUnderlyingErrorKey] as? Error ?? underlying
            throw translateNetworkError(cause, path: path)
        } catch {
            throw translateNetworkError(error, path: path)
        }
    }

    /// - Parameter path: the route the response answers. A 429 is reported to `rateLimitHook` only for the sync routes.
    private func validateResponse(_ response: URLResponse, data: Data? = nil, path: String) throws {
        guard let http = response as? HTTPURLResponse else {
            throw YourPodsProError.invalidResponse
        }
        switch http.statusCode {
        case 200...299: return
        case 401: throw YourPodsProError.unauthorized
        case 402:
            // Three shapes share this status, told apart by one decode. An allowance refusal
            // wins over any `requiredTier`; else the Ultra gate; else the Pro paywall, exactly as before.
            let info = data.flatMap { try? JSONDecoder().decode(PaymentRequiredInfo.self, from: $0) }
            if let info, info.reason == "credits_exhausted" {
                throw YourPodsProError.ultraCreditsExhausted(UltraCreditsRefusal(info))
            }
            if let info, info.requiredTier == "ultra" {
                throw YourPodsProError.ultraRequired(info)
            }
            throw YourPodsProError.subscriptionRequired(info)
        case 403:
            if let data, (try? JSONDecoder().decode(ErrorNameBody.self, from: data))?.error == "account pending" {
                // Reported here, at the one place every route's response is classified, because the server
                // answers it on EVERY route behind RequireSync. The call site that happens to catch the error
                // (the subscription pull) must not be the only one that learns the account is locked.
                accountLockHook.fire()
                throw YourPodsProError.accountLocked
            }
            throw YourPodsProError.forbidden
        case 409:
            // Two different meanings behind one status code, told apart by the body's
            // `code` — which is why the server sends one:
            //
            //   • `conflict_stale` — the conflict row no longer describes current state
            //     and was NOT written. Refresh the list; retrying re-sends a row the
            //     server has already pruned and gets the same answer forever.
            //   • anything else — the queue version conflict (stale
            //     `baseVersion` on /queue/sync). Re-pull, re-merge intent, retry.
            //
            // Absent, unreadable, or differently-coded bodies keep the retryable meaning:
            // guessing the other way turns a recoverable queue push into a refresh that
            // never retries.
            if let data, let parsed = try? JSONDecoder().decode(ErrorCodeBody.self, from: data),
               parsed.code == "conflict_stale" {
                throw YourPodsProError.conflictStale
            }
            throw YourPodsProError.conflict
        case 429:
            // Clamped to the pause `SyncBackoff` actually applies, so the banner names the wait that runs.
            let seconds = min(max(Self.rateLimitSeconds(http), SyncBackoff.minimumSeconds), SyncBackoff.maximumSeconds)
            // Every 429 carries Retry-After, from the per-IP limiter that sits ahead of auth: the household's bucket is
            // empty, and sync traffic waits it out (`SyncBackoff`). Only the sync routes report it. `/account/*` has
            // its own tighter limiter, its calls are the user's own actions that surface their error and are never
            // retried or held back, and `/auth/*` is not sync traffic.
            if path.hasPrefix(Self.syncRoutePrefix) {
                rateLimitHook.fire(retryAfterSec: seconds)
            }
            throw YourPodsProError.rateLimited(retryAfterSec: seconds)
        case 500...599: throw YourPodsProError.serverError(http.statusCode)
        default: throw YourPodsProError.httpError(http.statusCode)
        }
    }
    
    // MARK: - Helpers

    // Server timestamps are parsed by `EpisodeAction.parseTimestamp`, shared with
    // the gPodder profile. The local helper that used to live here built a bare
    // `ISO8601DateFormatter`, which rejects the fractional seconds the Pro server
    // sends on essentially every response — do not reintroduce one.

    /// Translate a raw `URLError` or other network error into a `YourPodsProError.connectionFailed`
    /// with a message that names the host and distinguishes TLS failures from connectivity failures.
    private func translateNetworkError(_ error: Error, path: String) -> YourPodsProError {
        let host = URL(string: baseUrl)?.host ?? baseUrl
        if let urlError = error as? URLError {
            let reason: String
            switch urlError.code {
            case .secureConnectionFailed, .serverCertificateHasBadDate,
                 .serverCertificateUntrusted, .serverCertificateNotYetValid,
                 .serverCertificateHasUnknownRoot, .clientCertificateRejected,
                 .clientCertificateRequired:
                reason = SyncErrorCopy.reasonTLS
            case .notConnectedToInternet, .networkConnectionLost:
                reason = SyncErrorCopy.reasonOffline
            case .timedOut:
                reason = SyncErrorCopy.reasonTimedOut
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                reason = SyncErrorCopy.reasonHostNotFound
            case .cancelled:
                // Task cancellation from app lifecycle transitions (foreground → background).
                // This is NOT a connectivity failure — suppress from the user-facing banner.
                logger.info("Request cancelled on \(path) — expected lifecycle event, not a network error")
                return .requestCancelled
            default:
                reason = urlError.localizedDescription
            }
            logger.error("Network error on \(path): [\(urlError.code.rawValue)] \(urlError.localizedDescription)")
            return .connectionFailed(host: host, reason: reason)
        }
        logger.error("Unexpected error on \(path): \(error.localizedDescription)")
        return .connectionFailed(host: host, reason: error.localizedDescription)
    }

    /// Test-accessible wrapper for `translateNetworkError`.
    /// Allows unit tests to verify error classification without making the method non-private.
    func testTranslateNetworkError(_ error: Error, path: String) -> YourPodsProError {
        translateNetworkError(error, path: path)
    }
}

// MARK: - Errors

/// A replaceable callback that can be set from any thread and fired from the client's actor.
///
/// A class with a lock rather than a stored property on the actor so that installing it is synchronous: an actor
/// setter would need an `await` and a `Task`, leaving a window in which the first request is answered before the
/// hook exists.
final class AccountLockHook: Sendable {
    private let handler = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    /// Replaces the callback; nil removes it.
    func set(_ newHandler: (@Sendable () -> Void)?) {
        handler.withLock { $0 = newHandler }
    }

    /// Calls the callback, if one is installed. The lock is not held while it runs.
    func fire() {
        let current = handler.withLock { $0 }
        current?()
    }
}

/// Reports a 429's `Retry-After` (in seconds) from the client's response boundary, for a sync route only.
///
/// The same shape as `AccountLockHook` and for the same reason: the client is an actor and the owner of the policy
/// (`PodcastManager.syncBackoff`) is on the main actor, so installing the report must be synchronous.
final class RateLimitHook: Sendable {
    private let handler = OSAllocatedUnfairLock<(@Sendable (Int) -> Void)?>(initialState: nil)

    /// Replaces the callback; nil removes it.
    func set(_ newHandler: (@Sendable (Int) -> Void)?) {
        handler.withLock { $0 = newHandler }
    }

    /// Calls the callback, if one is installed. The lock is not held while it runs.
    func fire(retryAfterSec: Int) {
        let current = handler.withLock { $0 }
        current?(retryAfterSec)
    }
}

/// The "not before" a 429 sets for sync traffic (gap5-3).
///
/// The server answers every 429 with `Retry-After` (60 today) from one per-IP limiter that sits ahead of auth, so
/// a 429 says the whole household's bucket is empty: every further sync request is another 429 that keeps it empty
/// for the other devices behind the same address. Sync operations ask this before they send, and skip while it runs.
/// Nothing is lost by skipping: the entries stay queued, and the next trigger after the pause sends them.
///
/// Only the sync routes arm it (`YourPodsProClient.validateResponse`). The `/account/*` group has its own limiter
/// and its calls are the user's own actions: they neither arm this nor wait on it.
final class SyncBackoff: Sendable {
    /// A `Retry-After: 0` must still pause, and an absurd one must not freeze sync for a day.
    static let minimumSeconds = 1
    static let maximumSeconds = 300

    /// The pause and the moment it was noted. The pause is a wall-clock time, and a user can set the clock back: a clock that
    /// reads earlier than the moment the pause began cannot be inside it, so such a pause is over. (Clamping the remaining
    /// seconds to the maximum was not enough: after a one-hour set-back the pause held at its maximum for the whole hour.)
    private struct Pause: Sendable {
        let notedAt: Date
        let until: Date
    }

    private let pause = OSAllocatedUnfairLock<Pause?>(initialState: nil)

    init() {}

    /// Pauses sync until `now + Retry-After`, clamped to 1...300 seconds. Never shortens a pause already running.
    func note(retryAfterSec: Int, now: Date = Date()) {
        let seconds = min(max(retryAfterSec, Self.minimumSeconds), Self.maximumSeconds)
        let until = now.addingTimeInterval(TimeInterval(seconds))
        pause.withLock { current in
            // A pause noted before the clock was set back is stale: it does not outrank this one.
            if let existing = current, now >= existing.notedAt, existing.until >= until { return }
            current = Pause(notedAt: now, until: until)
        }
    }

    /// Seconds left before sync may resume; 0 when it may.
    func remaining(now: Date = Date()) -> TimeInterval {
        pause.withLock { current in
            guard let existing = current else { return 0 }
            // The clock reads earlier than when the pause began: it was set back, and the pause is over.
            if now < existing.notedAt { current = nil; return 0 }
            return max(0, existing.until.timeIntervalSince(now))
        }
    }

    func isBlocked(now: Date = Date()) -> Bool { remaining(now: now) > 0 }

    func clear() { pause.withLock { $0 = nil } }
}

/// The machine-readable half of an error body. Only `code` is read — the prose beside it
/// is for logs and changes without notice, so branching on it would be branching on copy.
private struct ErrorCodeBody: Decodable {
    let code: String?
}

/// The refusal envelope of the Ultra routes: `{error, reason}`. `ultraRequest`
/// reads only `reason`; a body without a non-empty one is not an Ultra refusal.
private struct UltraRefusalBody: Decodable {
    let error: String?
    let reason: String?
}

/// The `error` field of a 403 body. The server's sync gate answers `{"error":"account pending", …}`
/// to a locked account; only that value is read, never the prose `hint`.
private struct ErrorNameBody: Decodable {
    let error: String?
}

/// 409 body for `POST /groups/sync` — the groups CAS. `version_conflict`
/// and `empty_replace_refused` share one status code and are told apart by `code`;
/// one struct covers both shapes since the only difference is which optional
/// fields the server populates (`groups` for the former, `count` for the latter —
/// both always carry `groupsVersion`).
private struct GroupsSyncConflictBody: Decodable {
    let error: String?
    let code: String?
    let groupsVersion: Int64?
    let groups: [ProGroup]?
    let count: Int?
}

/// 200 body for `POST /groups/sync`: `{"message":"synced","count":3,"groupsVersion":8}`.
private struct GroupsSyncSuccessBody: Decodable {
    let message: String?
    let count: Int?
    let groupsVersion: Int64?
}

/// 409 body for `POST /groups/assignments/sync`: `version_conflict` carries `assignments`,
/// `empty_replace_refused` carries `count`, and both carry `assignmentsVersion`.
private struct GroupAssignmentsSyncConflictBody: Decodable {
    let error: String?
    let code: String?
    let assignmentsVersion: Int64?
    let assignments: [ProGroupAssignment]?
    let count: Int?
}

/// 200 body for `POST /groups/assignments/sync`: `{"message":"synced","count":3,"assignmentsVersion":8}`.
private struct GroupAssignmentsSyncSuccessBody: Decodable {
    let message: String?
    let count: Int?
    let assignmentsVersion: Int64?
}

enum YourPodsProError: LocalizedError, Equatable {
    case invalidURL
    case invalidResponse
    case unauthorized
    /// 403 — Firebase token is valid but Pro entitlement check failed.
    case forbidden
    /// 403 `{"error":"account pending"}` on a sync route: the server says this account's sync is locked.
    /// The app pauses that profile and keeps everything.
    case accountLocked
    case subscriptionRequired(PaymentRequiredInfo?)
    case serverError(Int)
    case httpError(Int)
    /// A URLSession-level failure (TLS, timeout, no network, DNS).
    case connectionFailed(host: String, reason: String)
    /// The request was cancelled (e.g. foreground sync task cancelled on backgrounding).
    /// This is an expected lifecycle event, NOT a connectivity failure.
    case requestCancelled
    /// Server returned 429 Too Many Requests. Client should back off.
    case rateLimited(retryAfterSec: Int)
    /// The server answered 401 and the forced token refresh that followed failed for a reason that does not say
    /// the session is gone (offline, a timeout, Firebase throttling or keychain trouble). Systemic like
    /// `.unauthorized`, so a drain stops and keeps its entries, but it reads as the connection failure it is,
    /// never "Session expired. Please sign in again."
    case sessionRefreshFailed(host: String, reason: String)
    /// 409 — queue version conflict. The client's `baseVersion` was
    /// stale; re-pull, re-merge intent, and retry the queue push.
    case conflict
    /// 409 `{"code":"conflict_stale"}` — the conflict row no longer describes current
    /// state and was not written. **Refresh the list, do not retry.**
    /// Shares a status code with `.conflict` and means the opposite thing about retrying:
    /// re-sending a pruned row gets the same answer forever.
    case conflictStale
    /// 402 `requiredTier: "ultra"` — this account's Ultra flag is off. Never the loss of Pro: the same
    /// account's Pro routes still work.
    case ultraRequired(PaymentRequiredInfo)
    /// 402 `reason: "credits_exhausted"` — not enough allowance for this unlock. Never a paywall.
    case ultraCreditsExhausted(UltraCreditsRefusal)

    /// The sentence a user reads when this failure surfaces.
    ///
    /// Non-optional on purpose. `errorDescription` is `String?` only because
    /// `LocalizedError` declares it that way; this switch is exhaustive and
    /// every arm returns something, which is why
    /// `error.errorDescription ?? someFallback` at a call site was dead code and
    /// why `account.error.unexpected` was unreachable from the day it was added.
    ///
    /// Localized here rather than at one call site because three screens read
    /// it: `PodcastManager.lastSyncError` (the red sync banner),
    /// `ChangePasswordView`, and `ProfileSelectionView`'s failed-connect
    /// message. All three render it with `Text(String)`, which does not
    /// localize — so English literals here were English on all three.
    var userMessage: String {
        switch self {
        case .invalidURL: return SyncErrorCopy.invalidServerURL
        case .invalidResponse: return SyncErrorCopy.invalidResponse
        // Its own key rather than reusing the Change Password screen's
        // near-identical "Your session has expired.": ProProfileForkWireFormatTests
        // pins this exact wording as what a 401 reports to the fork handler, and
        // moving English that another test asserts is a change to that test, not
        // to this string.
        case .unauthorized: return SyncErrorCopy.sessionExpired
        case .forbidden: return SyncErrorCopy.notAuthorized
        case .accountLocked: return SyncErrorCopy.accountLocked
        case .subscriptionRequired: return SyncErrorCopy.subscriptionRequired
        // The status code is an identifier, not a quantity — passed as a string
        // so no language is asked to pluralise it.
        case .serverError(let code): return SyncErrorCopy.serverError(String(code))
        case .httpError(let code): return SyncErrorCopy.requestFailed(String(code))
        case .connectionFailed(let host, let reason), .sessionRefreshFailed(let host, let reason):
            return SyncErrorCopy.couldNotConnect(host: host, reason: reason)
        case .requestCancelled:
            return SyncErrorCopy.interrupted
        case .rateLimited(let sec):
            return SyncErrorCopy.rateLimited(retryAfterSec: sec)
        case .conflict:
            return SyncErrorCopy.queueConflict
        case .conflictStale:
            return SyncErrorCopy.conflictStale
        case .ultraRequired:
            return SyncErrorCopy.ultraRequired
        case .ultraCreditsExhausted:
            return SyncErrorCopy.ultraAllowance
        }
    }

    var errorDescription: String? { userMessage }

    /// Structural, not `lhs.errorDescription == rhs.errorDescription`.
    ///
    /// Comparing the descriptions was serviceable while they were English
    /// literals. Now that they are localized, that comparison would make
    /// equality depend on the device's language: two cases whose sentences
    /// happen to collide in one translation would become equal in that language
    /// and nowhere else. Behaviour is otherwise identical to the string
    /// comparison it replaces, including `subscriptionRequired` ignoring its
    /// payload — the old descriptions did too.
    /// Payload-bearing cases compare their payloads; every other pair falls through to
    /// `discriminant`, which is exhaustive and so cannot silently omit a case.
    ///
    /// It used to enumerate the payload-free cases by hand and `default: return false`.
    /// That made a case added later unequal to *itself* — no compile error, no test
    /// failure anywhere near the change. `.conflictStale` landed in exactly that hole
    /// when it was added on one branch while this operator was being written on another,
    /// which is why the shape is now enforced by the compiler instead of by remembering.
    static func == (lhs: YourPodsProError, rhs: YourPodsProError) -> Bool {
        switch (lhs, rhs) {
        case (.serverError(let l), .serverError(let r)): return l == r
        case (.httpError(let l), .httpError(let r)): return l == r
        case (.connectionFailed(let lh, let lr), .connectionFailed(let rh, let rr)):
            return lh == rh && lr == rr
        case (.rateLimited(let l), .rateLimited(let r)): return l == r
        // `subscriptionRequired` deliberately ignores its payload, as the description
        // comparison this replaced did; the discriminant gives that for free.
        default: return lhs.discriminant == rhs.discriminant
        }
    }

    /// Case identity, ignoring payloads. Deliberately written without `default:` — adding
    /// a case to `YourPodsProError` must be a compile error here, not a silent inequality.
    private var discriminant: Int {
        switch self {
        case .invalidURL: return 0
        case .invalidResponse: return 1
        case .unauthorized: return 2
        case .forbidden: return 3
        case .subscriptionRequired: return 4
        case .serverError: return 5
        case .httpError: return 6
        case .connectionFailed: return 7
        case .requestCancelled: return 8
        case .rateLimited: return 9
        case .conflict: return 10
        case .conflictStale: return 11
        case .ultraRequired: return 12
        case .ultraCreditsExhausted: return 13
        case .accountLocked: return 14
        case .sessionRefreshFailed: return 15
        }
    }

    /// Convenience: true when this error is the Pro paywall `.subscriptionRequired` (any payload).
    /// The `.ultraRequired` and `.ultraCreditsExhausted` 402s are not included: neither is a Pro verdict.
    var isSubscriptionRequired: Bool {
        if case .subscriptionRequired = self { return true }
        return false
    }

    /// Extract the enriched 402 info of the Pro paywall `.subscriptionRequired`, if available.
    /// `.ultraRequired` and `.ultraCreditsExhausted` 402s are not included (nil for both).
    var paymentRequiredInfo: PaymentRequiredInfo? {
        if case .subscriptionRequired(let info) = self { return info }
        return nil
    }

    /// True when the server rejected the request *itself* — resending the same body
    /// gets the same answer forever, so an outbox must drop it rather than retry.
    ///
    /// Only the catch-all `.httpError` 4xx band qualifies (400 "no valid events", 422,
    /// …) minus 408 Request Timeout. 401/402/403/409/429 have their own cases because
    /// each of them CAN succeed later — a refreshed token, a purchase, a re-merge, a
    /// back-off — and 5xx / network / cancellation are transient by definition.
    static func isPermanentRejection(_ error: Error) -> Bool {
        guard case .httpError(let code) = error as? YourPodsProError else { return false }
        return (400..<500).contains(code) && code != 408
    }

    /// True when the server refused the contents of a request for good: 400, 404 or 422. Resending the same body gets the same
    /// answer, but it is not proof that THIS entry is the problem. `/playback/sync` answers 400 only for a whole-body problem (an
    /// unreadable or oversized body, invalid JSON, an empty array, no item with an episodeUrl) and skips a single bad item
    /// silently, so a refusal of a chunk means an encoding bug, a proxy or a server regression. Callers drop an entry on this
    /// only after a sibling request has landed, and stop after three in a row. A 408 is a timeout (transient); any other 4xx is
    /// not this episode's refusal either.
    static func isItemRefusal(_ error: Error) -> Bool {
        guard case .httpError(let code) = error as? YourPodsProError else { return false }
        return code == 400 || code == 404 || code == 422
    }

    /// True when the failure says every further request of the same drain would meet the same answer, so the drain
    /// stops at the first one instead of sending the rest: the account is locked or its session is refused, the
    /// per-IP bucket is empty (429), or the server is failing (5xx). A drain that continued sent one doomed request
    /// per queued entry (up to the outbox's cap) into the bucket the whole household shares. The entries stay queued
    /// for the next sync; a 429 additionally pauses sync traffic for its Retry-After (`SyncBackoff`).
    static func isSystemic(_ error: Error) -> Bool {
        switch error as? YourPodsProError {
        case .accountLocked, .unauthorized, .sessionRefreshFailed, .rateLimited, .serverError: return true
        default: return false
        }
    }
}

// MARK: - Saved lists

/// The list routes. Ids go into the path as the caller holds them (lowercase UUIDs). Bodies are camelCase
/// (`camelCaseEncoder()`), as the fixtures' `canonical`; answers are camelCase and read with a plain `JSONDecoder()`.
/// `POST /lists/{id}/queue` has no method: iOS fills Up Next with `POST /queue/sync`.
extension YourPodsProClient: SavedListSyncCapable {
    func fetchLists() async throws(SavedListWireError) -> ServerListIndex {
        let path = "/api/yourpods/lists"
        let (data, _) = try await listRequest(method: "GET", path: path)
        return try decodedListAnswer(ServerListIndex.self, from: data, path: path)
    }

    func fetchList(id: String) async throws(SavedListWireError) -> ServerList {
        let path = "/api/yourpods/lists/\(id)"
        let (data, _) = try await listRequest(method: "GET", path: path)
        return try decodedListAnswer(ServerList.self, from: data, path: path)
    }

    func putList(id: String, name: String, clientUpdatedAt: String,
                 items: [ServerListItemInput]?) async throws(SavedListWireError) -> ServerListPutAnswer {
        let path = "/api/yourpods/lists/\(id)"
        let body = try encodedListBody(SavedListPutBody(name: name, clientUpdatedAt: clientUpdatedAt, items: items), path: path)
        let (data, status) = try await listRequest(method: "PUT", path: path, body: body)
        let answer = try decodedListAnswer(SavedListPutAnswerBody.self, from: data, path: path)
        return ServerListPutAnswer(created: status == 201, version: answer.version, name: answer.name,
                                   itemCount: answer.itemCount, refused: answer.refused, merged: answer.merged)
    }

    func deleteList(id: String) async throws(SavedListWireError) {
        _ = try await listRequest(method: "DELETE", path: "/api/yourpods/lists/\(id)")
    }

    func addListItem(listId: String, item: ServerListItemInput) async throws(SavedListWireError) -> ServerListAddAnswer {
        let path = "/api/yourpods/lists/\(listId)/items"
        let body = try encodedListBody(SavedListAddBody(item: item, atTop: false), path: path)
        let (data, _) = try await listRequest(method: "POST", path: path, body: body)
        let answer = try decodedListAnswer(SavedListAddAnswerBody.self, from: data, path: path)
        return ServerListAddAnswer(version: answer.version, existed: answer.existed, item: answer.item)
    }

    func removeListItem(listId: String, itemId: String) async throws(SavedListWireError) -> Int {
        let path = "/api/yourpods/lists/\(listId)/items/\(itemId)"
        let (data, _) = try await listRequest(method: "DELETE", path: path)
        return try decodedListAnswer(SavedListVersionBody.self, from: data, path: path).version
    }

    func orderList(listId: String, itemIds: [String], baseVersion: Int) async throws(SavedListWireError) -> Int {
        let path = "/api/yourpods/lists/\(listId)/order"
        let body = try encodedListBody(SavedListOrderBody(itemIds: itemIds, baseVersion: baseVersion), path: path)
        let (data, _) = try await listRequest(method: "POST", path: path, body: body)
        return try decodedListAnswer(SavedListVersionBody.self, from: data, path: path).version
    }

    /// `body` as camelCase JSON; `.failed` in the impossible case that it does not encode.
    private func encodedListBody<Body: Encodable>(_ body: Body, path: String) throws(SavedListWireError) -> Data {
        do {
            return try Self.camelCaseEncoder().encode(body)
        } catch {
            logger.error("Lists: the body for \(path) did not encode: \(error.localizedDescription)")
            throw .failed
        }
    }

    /// A `2xx` answer read as `type`; `.failed` when it does not decode.
    private func decodedListAnswer<Answer: Decodable>(_ type: Answer.Type, from data: Data,
                                                      path: String) throws(SavedListWireError) -> Answer {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            logger.error("Lists: the answer to \(path) did not decode: \(error.localizedDescription)")
            throw .failed
        }
    }
}

/// `PUT /lists/{id}`: `items` only on a create; a rename sends no `items` key.
private struct SavedListPutBody: Encodable {
    let name: String
    let clientUpdatedAt: String
    let items: [ServerListItemInput]?
}

/// `POST /lists/{id}/items`: the item's keys plus `atTop`, never `POST /queue/add`'s `addToTop`.
private struct SavedListAddBody: Encodable {
    let item: ServerListItemInput
    let atTop: Bool

    private enum CodingKeys: String, CodingKey {
        case atTop
    }

    func encode(to encoder: Encoder) throws {
        try item.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(atTop, forKey: .atTop)
    }
}

/// `POST /lists/{id}/order`.
private struct SavedListOrderBody: Encodable {
    let itemIds: [String]
    let baseVersion: Int
}

/// The `PUT` answer's fields beside its status.
private struct SavedListPutAnswerBody: Decodable {
    let version: Int
    let name: String
    let itemCount: Int
    let refused: [String]
    let merged: [ServerListPutAnswer.Merge]
}

/// The add answer.
private struct SavedListAddAnswerBody: Decodable {
    let version: Int
    let existed: Bool
    let item: SavedListItem
}

/// The remove and reorder answers.
private struct SavedListVersionBody: Decodable {
    let version: Int
}

/// A list refusal: `{error}`, plus `index` and `itemId` on `PUT`'s `invalid_item` and `list` on the reorder's
/// `409`.
private struct SavedListRefusalBody: Decodable {
    let error: String
    let index: Int?
    let itemId: String?
    let list: ServerList?
}

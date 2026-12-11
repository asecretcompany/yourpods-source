import XCTest
@testable import YourPods

// MARK: - Pro API contract map
//
// The thing to grep before touching any Pro endpoint. Every server citation
// below was read first-hand from the server's handlers, and every client claim
// from the file named.
//
// ## The rule
//
// **The Pro API's casing is per-endpoint, not global.** Only the
// subscriptions/settings handlers accept snake_case; everything else decodes
// strict camelCase, and Go's `encoding/json` zero-fills a key it does not
// recognise rather than erroring. A wrong key is therefore not a 400 you can
// see — it is a request whose fields all arrive empty and whose rows the
// handler then discards, or stores wrong.
//
// **But casing is only one of four ways this contract breaks**, and the
// cheapest to spot. An earlier pass fixed nine defects across six endpoints;
// a casing-only sweep would have found five of them:
//
//   1. casing        — the shared `.convertToSnakeCase` encoder on a camelCase endpoint
//   2. wrong NAME    — `resolution` vs `strategy`, `from`/`to` vs `sourceProfile`/`newProfile`,
//                      `podcast`/`episode`/`guid` vs `podcastUrl`/`episodeUrl`/`episodeGuid`
//   3. wrong TYPE    — a `Date`/number where Go declares `string`; a `float64` decoded into `Int`.
//                      Go fails the WHOLE body on a type mismatch, not just the field
//   4. decode side   — a non-optional Swift property for a key the server has never sent,
//                      which makes a successful 200 throw `keyNotFound`
//
// Single lowercase words (`resolution`, `strategy`, `groups`, `confirmation`,
// `accept`) survive `.convertToSnakeCase` untouched, and already-camelCase keys
// survive `.convertFromSnakeCase` untouched. So **"the encoder is right" tells
// you nothing about whether the key is right.** Compare against the Go `json:`
// tag by NAME and by TYPE, in both directions.
//
// ## Coverage
//
// The map's own count: 43 request-issuing methods of `YourPodsProClient`, covering 37 distinct
// endpoint paths, plus `ShareClient`'s 2 methods on 1 path — 45 methods over 38
// paths. Response decoding is audited for every method that decodes one.
// Nothing the map counted was skipped.
//
// How the figures were taken: 40 methods over 34 paths when this map was
// written (measured: `grep -cE 'perform(GET|POST|PATCH|DELETE)\(path:'` = 44
// lines, of which 4 are the helper definitions), plus 3 methods on 3 paths for
// `pullTranslations`, `episodeTranslations` and `pushTranslations` (the push
// request and the two pull responses are pinned against
// the server's fixtures in `TranslationsFixtureWireTests`, and the push
// reply, for which the server has no fixture, by `TranslationsClientWireTests`).
//
// A fresh count, taken later with a script over the
// method declarations of `YourPodsProClient.swift`: 55 methods reach a request. 51
// of them call `perform(GET|POST|PATCH|DELETE)` (the grep above now reads 55 lines: those 51
// call sites and the 4 helper definitions; `resolveConflict` is two overloads), and 4 call
// `session.data` themselves (`syncGroups`, `syncGroupAssignments`, `submitSyncUnlockProof`
// and `ultraRequest`). So the map's 43 is not the client's current total: the routes added
// since the map was written were never folded into it. Read 43 / 37 as the map's own count.
//
// One method is outside that count, added later: `submitSyncUnlockProof` (POST
// `/auth/sync-unlock`) calls `session.data` itself instead of `performPOST`, because it must read
// 409 and 422 as answers before `validateResponse` would turn them into errors. The `perform*`
// grep above cannot see it; its row below is the audit, and `SyncUnlockProofWireTests` the pin.
//
// ## Requests
//
// | client method(s) | endpoint | encoder | server tags | verdict |
// |---|---|---|---|---|
// | `uploadEpisodeActionsRecordingVersions` (which `uploadEpisodeActions` now delegates to), `syncPlayback` | POST `/playback/sync` | shared snake_case | `playbackItemFromMap` reads BOTH cases for every field: `podcastUrl`/`podcast_url`, `episodeUrl`/`episode_url`, `positionSec`/`position_sec`, `durationSec`/`duration_sec`, `nowPlaying`/`now_playing`, `deviceId`/`device_id`, `clientUpdatedAt`/`client_updated_at` | **correct** — dual-alias, and `ProPlaybackSyncRequest.encode(to:)` already writes `clientUpdatedAt` as a fractional-RFC3339 string itself, so the shared encoder's missing `dateEncodingStrategy` cannot bite here. `syncPlayback` is pinned elsewhere; not touched. |
// | `syncQueue` | POST `/queue/sync` | shared snake_case | `strFrom(m, "podcastUrl", "podcast_url")`, `…("title","episode_title")`, `…("artUrl","artwork_url")`, `…("episodeGuid","episode_guid")`, `sortOrder`/`sort_order`; `baseVersion` with a `base_version` fallback | **correct, and camelCase would BREAK it** — the local property is `artworkUrl`; snake_case makes it `artwork_url`, which IS an accepted alias, while plain camelCase emits `artworkUrl`, which matches neither `artUrl` nor `artwork_url`. Flipping this encoder would silently drop queue artwork. `positionSec`/`durationSec` are ignored by the handler in either casing. A declared push adds the top-level booleans `clips` and `topics` (`Handler.SyncQueue`'s `raw.Clips`/`raw.Topics`, `json:"clips"`/`json:"topics"`; `topics` without `clips` is `400`), single lowercase words that `.convertToSnakeCase` leaves alone, and a clip row carries `clip.id` only. Pinned against the vendored `queue-sync-topic-row.json` by `QueueClipDeclarationTests`. |
// | `getQueueWithVersion(declaration:)` | GET `/queue?clips=1&topics=1&enrich=cached` (declared), `/queue?enrich=cached` (undeclared) | query string | `q.Get("clips") != "1"` and `q.Get("topics") != "1"` in `Handler.GetQueue`: the exact string `1`, and `topics=1` without `clips=1` is ignored. `enrich` is read the same way, as the exact string `cached`; any other value, or none, is today's pull (`Handler.GetQueue`, the sync contract) | **correct** — `QueueClipDeclaration.pullQuery` is sent only by a declared pull; every pull, declared or not, appends `enrich=cached` (its own constant, `YourPodsProClient.enrichCachedQuery`), so an undeclared pull is `?enrich=cached`, no longer bare. An older server ignores it. Pinned by `QueueClipDeclarationTests.test_aDeclaredPull_requestsClipsAndTopics_andAnUndeclaredOneDoesNot`. |
// | `deleteAccount` | POST `/account/delete` | shared snake_case | `Confirmation string json:"confirmation"`, `Reason string json:"reason"` | **correct** — both single lowercase words, untouched by `.convertToSnakeCase`. |
// | `addSubscription`, `removeSubscription` | POST `/subscriptions/{add,remove}` | shared snake_case | `knownKeys := []string{"podcastUrl","feedUrl","url","podcast_url","feed_url","feed"}` | **correct** — this is the endpoint pair the shared encoder exists for. |
// | `changePassword` | POST `/account/change-password` | `camelCaseEncoder()` | `currentPassword`, `newPassword` | correct |
// | `submitSyncUnlockProof` | POST `/auth/sync-unlock` | `camelCaseEncoder()`, through `syncUnlockRequestBody(_:)` | exactly one of `transactionJWS` / `appTransactionJWS`, both strings; the snake_case twins are accepted but never sent (where the route is not deployed, it answers 404 and the client treats that as "not delivered") | **correct, and pinned by the server's own fixtures** — `SyncUnlockProofWireTests` runs the real encoder against each `sync-unlock-request*.json` `canonical` body and every response in `sync-unlock-response.json` through the real method. 200/409/422 are answers; every other status throws. |
// | `migrate` | POST `/migrate` | `camelCaseEncoder()` | `subscriptions`, `episodeActions`, items `podcastUrl`/`episodeUrl`/`episodeGuid`/`action`/`positionSec`/`totalSec`/`timestamp` (**string**) | correct |
// | `forkProfile` | POST `/settings/profile/fork` | `camelCaseEncoder()` | `sourceProfile`, `newProfile` | correct |
// | `pushStatsEvents` | POST `/stats/events` | `camelCaseEncoder()` | `clientUuid`, `episodeUrl`, `eventType`, `fromPosSec`, `toPosSec`, `durationSec`, `contentSec`, `speed`, `deviceId`, `actuallyPlayed` | correct |
// | `syncGroups`, `syncGroupAssignments` | POST `/groups/sync`, `/groups/assignments/sync` | `camelCaseEncoder()` | `db.PodcastGroup` `{id,name,sortOrder,iconName,colorHex}`; `db.GroupAssignment` `{podcastUrl,groupId}`. Profile travels in the **query string** | correct |
// | `hideEpisodes`, `unhideEpisode` | POST `/episodes/{hide,unhide}` | `camelCaseEncoder()` | `episodeUrl`, `podcastUrl` | correct |
// | `favoriteEpisodes`, `unfavoriteEpisode`, `unfavoriteEpisodes` | POST `/episodes/{favorite,unfavorite}` | `camelCaseEncoder()` | `episodeUrl`, `podcastUrl` — same shape as the hide pair it mirrors; a star also carries `episodeGuid`, `title`, `podcastTitle`, `artUrl` when known, asserted against the server fixture by `FavoriteMetadataFixtureTests`; `unfavoriteEpisodes(_:)` is the batch the pending-unstar drain sends, up to 200 addresses a request (`episodeUrl` only), pinned by `ProUnfavoriteBatchWireTests`, which also holds the real encoder against the server's `episodes-unfavorite-request.json` (only `episodeUrl` is read) | correct. Note these two are **Pro-gated** while hide is sync-tier, so a 402 here is the expected non-Pro path rather than a fault |
// | `resolveConflict(episodeUrl:podcastUrl:position:duration:)` | POST `/sync-conflicts/resolve` | `camelCaseEncoder()` | `episodeUrl`, `podcastUrl`, `episodeGuid`, `position`, `duration` | correct. Explicit-position shape — locally-detected conflicts only |
// | `resolveConflict(episodeUrl:resolution:)` | POST `/sync-conflicts/resolve` | `camelCaseEncoder()` | `decodeResolveBody`: `episodeUrl`/`episode_url`, `resolution` | correct. Side-naming shape for rows from `GET /sync-conflicts`; the only shape the handler revalidates |
// | `resolveAllConflicts` | POST `/sync-conflicts/resolve-all` | `camelCaseEncoder()` | `strategy` | correct, but **unreachable**: nothing in the app calls this method. Its payload is right; it has never been exercised. Treat any behaviour claim about it as untested. |
// | `resolveUrlRewrite` | POST `/sync-conflicts/resolve-url-rewrite` | `camelCaseEncoder()` | `oldUrl`, `newUrl`, `accept` | correct |
// | `addToQueue` | POST `/queue/add` | `camelCaseEncoder()` (was a bare `JSONEncoder()`) | `podcastUrl`, `episodeUrl`, `episodeGuid`, `title`, `podcastTitle`, `artUrl`, `addToTop` | correct; consolidated — same bytes, plus a `dateEncodingStrategy` |
// | `uncompletePlayback` | POST `/playback/uncomplete` | `camelCaseEncoder()` (was a bare `JSONEncoder()` + a local ISO8601 formatter) | `episodeUrl`, `clientUpdatedAt` | correct; consolidated — the `Date` is now formatted by the shared encoder |
// | `syncAnnotations` | POST `/annotations/sync` | `camelCaseEncoder()` (was a bare `JSONEncoder()`) | `syncAnnotationItem` `{id,episodeUrl,podcastUrl,episodeGuid,timestampSec,noteText,chapterTitle,chapterStartSec,transcriptText,transcriptStartSec,transcriptEndSec,color,tags,deleted,updatedAt,snapshot}` under `annotations`; `updatedAt` = the local edit/delete time, an RFC 3339 string | correct; consolidated |
// | `pushTranslations` | POST `/translations/sync` | `camelCaseEncoder()`, through `encodeTranslationsSyncBody(_:)` | `{items:[record]}`, a record `{feedUrl,guid?,enclosureUrl?,kind,lang,sourceLang?,engine?,origin?,updatedAt?,source?,text?,durationSec?,cueCount?,cues?,deleted?}`; nil fields omitted, and the server's cursor `serverUpdatedAt` is never pushed (`Handler.TranslationRoutes`). The server's `decodeDualCaseBytes` also accepts snake_case; this never sends it | **correct** — fixture test: `TranslationsFixtureWireTests` (`translations-sync-request.json` `canonical`: the real `pushTranslations` encodes the fixture's records back to exactly `canonical`, and not to its `legacySnake` twin). `TranslationsClientWireTests` also pins the key set. |
// | `patchProfileSettings`, `patchProfilePodcastSetting`, `pushPodcastSettingsBatch` | PATCH/POST `/settings/profile{,/podcasts}` | `JSONSerialization` with **literal** camelCase keys | `profileName`, `payload`, `podcastUrl`, `items` | **correct** — these never went through an encoder, so no strategy could misspell them |
// | `reportPlaybackError` | POST `/telemetry/playback-error` | `JSONSerialization`, literal keys | handler stores the body as opaque `json.RawMessage` | **correct — vacuously**: no key is read, so no key can be wrong |
// | `validateSession`, `exportAccountData` | POST `/auth/session`, `/account/export-data` | no body | — | n/a |
// | `deleteQueueItem` | DELETE `/queue?episodeUrl=` | query string | `r.URL.Query().Get("episodeUrl")` | **correct** — percent-encoded, camelCase param |
// | `ShareClient.makeCreateRequest{,Authenticated}` | POST `/share/create` | `JSONSerialization`, literal keys | `kind`, `podcastUrl`, `episodeUrl`, `episodeGuid`, `startSec` | **correct** |
//
// ## Responses
//
// | client method | model | server keys | verdict |
// |---|---|---|---|
// | `getSyncConflicts` | `ProServerConflict`, `ProServerURLRewrite` | `{episodeUrl,episodeGuid?,podcastUrl,localPosition,serverPosition,duration,occurrenceCount,updatedAt,episodeTitle?,podcastTitle?,artUrl?}` and `{oldUrl,newUrl,occurrenceCount,updatedAt}` | **WAS BROKEN — fixed.** Non-optional `id` for a key no revision has ever sent ⇒ every non-empty response threw `keyNotFound`; `urlRewrites` decoded with the position-conflict model; `devicePosition`/`createdAt` were names the server does not use; `float64` positions were declared `Int?`. See `ProSyncConflictsWireFormatTests`. |
// | `syncQueue`, `getQueueWithVersion` | `ProQueueResponse`, `ProQueueItem` | `{queue,version,timestamp}` (+ `droppedItems`); items `{id,podcastUrl,episodeUrl,episodeGuid,sortOrder,updatedAt,title?,podcastTitle?,artUrl?,duration?,pubDate?,positionSec?,durationSec?,nowPlaying?}` | corrected: the model read `updatedAt` for the envelope's `timestamp` (unread, always nil), and required `queue`, which `SyncQueue`'s read-back-failure 200 omits. `ProQueueItem` already handles `artUrl`/`duration` via `FlexKeys`. |
// | `getEpisodeActionsWithHiddenChanges`, `getHiddenStateChanges` | inline structs | `{states:[{podcastUrl,episodeUrl,episodeGuid,positionSec,durationSec,nowPlaying,completed,hidden,updatedAt,title?,podcastTitle?,artUrl?}],timestamp}` | **correct** |
// | `getCurrentPlayback` | `ProPlaybackState` | same key set under `{"state": …}`, minus `hidden` | **correct** — `hidden` is optional, so its absence here is fine |
// | `getPlaybackState(episodeUrl:)` | `ProPlaybackState` | GET `/playback/current?episodeUrl=` — same `{"state": …}` envelope, scoped by `GetPlaybackState`, never a `fallback` row | correct (read-back) |
// | `pullSubscriptionChanges` | inline `SubsResponse` | `{subscriptions,timestamp}` | **correct** |
// | `validateSession` | `ProSessionResponse` | `{user:{id,email,firebaseUid},accountTier,isEarlyAdopter,isPro,earlyAdopterPricingEligible,deviceName,appPassword,isNewUser}` | **correct** |
// | `getProfileSettings`, `listProfiles`, `getProfilePodcastSettings` | `ProProfileSettings`, `ProProfileInfo`, `ProPodcastSetting` | `{profileName,payload,updatedAt}`, `{profileName,updatedAt}`, `{podcastUrl,payload,updatedAt}` | **correct** |
// | `getStats` | `ProStatsResponse`, `ProStats`, `ProTopPodcastStat`, `DailyTrendEntry` | `{tier,since,streak,stats,topPodcasts?,dailyTrend?}`; `db.ListeningStats`, `db.TopPodcast`, `db.DailyTrend` | **correct** — the Sync-tier `stats` map carries exactly the three non-optional fields |
// | `getGroups`, `getGroupAssignments` | `ProGroupsResponse`, `ProGroupAssignmentsResponse` | `{profileName,groups,groupsVersion,timestamp}`, `{profileName,assignments,assignmentsVersion,timestamp}` (`Handler.GetGroups`, `Handler.GetGroupAssignments`) | **correct** |
// | `syncGroupAssignments` | `GroupAssignmentsSyncOutcome` | 200 `{message,count,assignmentsVersion}`; 409 `{error,code,assignmentsVersion,assignments}` (`version_conflict`) or `{error,code,assignmentsVersion,count}` (`empty_replace_refused`) (`Handler.SyncGroupAssignments`) | **correct** — read like `syncGroups`; pinned by `ProGroupsWireFormatTests`. |
// | `migrate` | `ProMigrateResponse` | `{message,subscriptionsCount,episodeActionsCount}` | correct |
// | `resolveUrlRewrite` | `ProResolveUrlRewriteResponse` | `{message}` | correct |
// | `syncAnnotations`, `pullAnnotations` | `AnnotationSyncResponse`, `AnnotationDeltaItem`, `AnnotationBody`, `AnnotationEpisodeInfo` | `{synced,dropped?,stale?,annotations,syncedAt,hasMore}`; items `{id,deleted,updatedAt,episodeUrl,annotation?}` | **correct** — both endpoints nest the body and omit it for a tombstone; the decoder reads a flat item only when it carries `noteText` |
// | `pullTranslations` | `TranslationsDeltaResponse` (items and `skipped` through `TranslationItemList`) | `{items,syncedAt,hasMore}`; a tombstone is `{feedUrl,guid?,enclosureUrl?,kind,lang,deleted:true,serverUpdatedAt,updatedAt}` (`Handler.TranslationRoutes`) | **correct** — lenient per item: a record that does not decode is counted in `skipped`, never fatal to the page. `syncedAt` is kept verbatim. Fixture test: `TranslationsFixtureWireTests` (`translations-delta-response.json`, served as the server's bytes: a guid record, an enclosure-only transcript with `cueCount` and no `cues`, and a stamped tombstone) |
// | `episodeTranslations` | `TranslationItemList` | `{items}`, live records with `cues` | **correct** — lenient per item, as above. Fixture test: `TranslationsFixtureWireTests` (`translations-episode-response.json`: the translation, and the transcript with its `cues`) |
// | `pushTranslations` | `TranslationsPushResponse`, `TranslationsPushResponse.ItemError` | `{synced,stale?,dropped?,errors?:[{index,code}],syncedAt}` | **correct** — every field optional; its `syncedAt` is not a pull cursor. Pinned by `TranslationsClientWireTests` |
// | `ShareClient.parseCreateResponse` | inline | `{shareUrl}` | **correct** |
// | `hideEpisodes`, `unhideEpisode`, `syncGroups`, `resolveConflict`, `resolveAllConflicts`, `addToQueue`, `uncompletePlayback`, `deleteAccount`, `changePassword`, `pushStatsEvents`, `patch*` | — | bodies discarded | n/a |
//
// ## Known non-defects, recorded so they are not re-audited
//
// - `ProStatsEvent.timestamp` is NOT dead on the wire: the server stores it as the
//   event's time (`statsEventTime`, called by the stats-events ingest handler),
//   so a batch held across failed flushes still lands on
//   the day it was listened. A stamp ahead of the server's clock, a missing one and
//   one that is not RFC 3339 fall back to the time the batch arrived.
// - `EpisodeAction.started` has no counterpart in the migrate item struct.
//   Adding one is a server change.
// - `getStats`, `getGroups`, `getGroupAssignments`, `getProfileSettings` and
//   `listProfiles` decode with `try?`, so a future shape drift there is silent
//   in exactly the way this audit was chasing. Their shapes are correct today;
//   the swallowing is a separate hardening question, deliberately not changed
//   here.

/// Structural guards for the Pro wire contract.
///
/// # ⚠️ Read this before trusting the filename
///
/// **This file does not close the contract class on its own, and cannot.** It is
/// a *source scanner*: it can see how a request body is encoded, but it has no
/// access to the Go `json:` tags, so it cannot tell a right key name from a
/// wrong one, a `string` from a number, or a response model from the response.
/// Of the four failure modes in the map above it enforces exactly **one**:
///
/// | mode | enforced here? | what actually holds it |
/// |---|---|---|
/// | (1) casing — the shared `.convertToSnakeCase` encoder on a camelCase endpoint | **yes** — the allowlist + no-ad-hoc-encoders rules below | — |
/// | (2) wrong key *name* | **no** | the per-endpoint wire suites: `ProStatsWireFormatTests`, `ProHideWireFormatTests`, `ChangePasswordTests`, `ProGroupsWireFormatTests`, `ProProfileForkWireFormatTests`, `ProConflictWireFormatTests`, `ProUrlRewriteWireFormatTests`, `ProMigrateWireFormatTests`, `ProCamelCaseEncoderTests` |
/// | (3) wrong JSON *type* | **no** | the same wire suites (they assert values and types, not just presence) |
/// | (4) decode-side mismatch | **no** | `ProSyncConflictsWireFormatTests`, `ProMigrateWireFormatTests`, `ProUrlRewriteWireFormatTests` |
///
/// This was established by mutation, not by argument: a reviewer introduced
/// modes (2), (3) and (4) into the client and **this file stayed 9/9 green**
/// while the wire suites produced 10 failures. The class is closed by the
/// *combination* of this file and those suites — the map above is the thing that
/// tells you where to look, and it is the artifact to grep before touching an
/// endpoint. Adding an endpoint means adding a wire suite for it; this file will
/// not notice.
///
/// # What ships here
///
/// Two encoder rules and one test-shape rule, all three proven to fail by
/// mutation. A fourth rule — "an assertion's subject must be hard-unwrapped or
/// pinned by a prior assertion", enforced by flagging `if let` blocks — was
/// evaluated across all 18 sites in `YourPodsTests` and **rejected**:
///
/// - **4 genuinely unpinned** — `PerPodcastSettingsSyncTests:389` (proven vacuous
///   by mutation: with the spy recording an empty batch, the test passed),
///   `PlaybackSyncTests:1732`, `LibrarySearchServiceTests:206`,
///   `StartupOverlayEnvironmentTests:119`. All four fixed by hard-unwrapping.
/// - **3 conditional by design** — `EmbeddedChapterExtractorTests:115`
///   (table-driven with an `else` branch), `ProSyncOrchestratorTests:445` (push is
///   legitimately skipped when nothing is dirty), `StaleSyncConflictTests:156`
///   ("any conflict that DOES exist must…").
/// - **11 pinned by an immediately preceding assertion** — the four in
///   `ConflictResolutionTests`, plus `PerPodcastSettingsSyncTests:491`,
///   `PlaybackSyncTests:1780`, `QueueSyncTests:531`, `ReAddRelistenTests:151`,
///   `SameDeviceConflictSuppressionTests:178`, `StaleSyncConflictTests:305`,
///   `SubscriptionSyncTests:144`.
///
/// After the four fixes a syntactic rule would flag 14 sites and be right about
/// none. "Pinned by a prior assertion" is not decidable by grep — it needs to
/// know that `XCTAssertEqual(conflicts.count, 1)` makes `conflicts.first`
/// non-nil — so the rule would be either a 100% false-positive rate or an
/// allowlist of every site, which is a snapshot, not a contract. A guard nobody
/// trusts gets suppressed, and takes the three real ones down with it.
///
/// Every detector is exercised against synthetic violating and clean fixtures
/// in the "self-check" section, so a scanner that has been broken into a no-op
/// fails here rather than passing the repo scan by finding nothing.
final class ProWireCasingAuditTests: XCTestCase {

    // MARK: - Roots

    /// This file embeds violating snippets as string literals, so it is excluded
    /// from the repo scans below for the same reason
    /// `AVAssetSyncAccessGuardTests` excludes itself.
    private static let excludedFileName = "ProWireCasingAuditTests.swift"

    private func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/ThisFile.swift
        root.deleteLastPathComponent()               // …/YourPodsTests
        root.deleteLastPathComponent()               // repo root
        return root
    }

    private func proClientSource() throws -> [String] {
        let url = repoRoot().appendingPathComponent("YourPods/YourPods/Networking/YourPodsProClient.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertGreaterThan(
            text.count, 10_000,
            "YourPodsProClient.swift read as \(text.count) bytes — the path is wrong, and a guard that scans nothing passes"
        )
        return text.components(separatedBy: "\n")
    }

    // MARK: - Guard 1: the shared snake_case encoder has an allowlist

    /// The methods permitted to use the instance `encoder`
    /// (`keyEncodingStrategy = .convertToSnakeCase`).
    ///
    /// **This is a contract, not a snapshot.** Adding a name here is a claim
    /// that the endpoint's Go handler reads snake_case keys — verify it against
    /// the `json:` tags and record the citation next to the entry. Removing a
    /// name means switching that call site to
    /// `YourPodsProClient.camelCaseEncoder()`.
    private static let snakeCaseEncoderAllowlist: Set<String> = [
        // `strFrom(m, "podcastUrl", "podcast_url")` &c — `SyncQueue` accepts both
        // cases for every field it reads, and `artworkUrl` only matches through
        // the snake_case alias `artwork_url`. camelCase
        // here would drop queue artwork.
        "syncQueue",
        // `playbackItemFromMap` reads both cases for every field.
        // `uploadEpisodeActions` no longer encodes anything
        // itself — it delegates to the versioned variant, which owns the POST and so owns
        // this entry.
        "uploadEpisodeActionsRecordingVersions",
        "syncPlayback",
        // The same handler with an array body: `SyncPlayback` reads each element through `playbackItemFromMap` too.
        "syncPlaybackBatch",
        // `knownKeys` includes `podcast_url`.
        // These two are why the shared encoder exists.
        "addSubscription",
        "removeSubscription",
        // `json:"confirmation"` / `json:"reason"` — single lowercase words that
        // `.convertToSnakeCase` leaves alone.
        "deleteAccount",
    ]

    func test_sharedSnakeCaseEncoder_isUsedOnlyByAllowlistedMethods() throws {
        let uses = try Self.snakeCaseEncoderUses(in: proClientSource())

        XCTAssertFalse(
            uses.isEmpty,
            """
            Found zero uses of the shared snake_case `encoder` in \
            YourPodsProClient.swift. Either the detector is broken or the field \
            was renamed — either way this guard is no longer guarding anything.
            """
        )

        let offenders = uses.filter { !Self.snakeCaseEncoderAllowlist.contains($0.method) }
        XCTAssertTrue(offenders.isEmpty, """
            The shared `encoder` (keyEncodingStrategy = .convertToSnakeCase) is used by a \
            method that is not on the snake_case allowlist:

            \(offenders.map { "  YourPodsProClient.swift:\($0.line): \($0.method)" }.joined(separator: "\n"))

            The Pro API's casing is PER-ENDPOINT. Only the subscriptions, queue-sync, \
            playback-sync and account-delete handlers read snake_case; every other handler \
            decodes strict camelCase and Go zero-fills the keys it does not recognise — so \
            a snake_case body is not a visible 400, it is a request whose fields all arrive \
            empty and whose rows the handler discards.

            Use `YourPodsProClient.camelCaseEncoder()` instead. If this endpoint really is \
            snake_case, add it to `snakeCaseEncoderAllowlist` WITH the Go `json:` tags that \
            prove it — the allowlist is a contract, not a way to silence this test.
            """)
    }

    /// The allowlist must not rot into a list of names that no longer exist:
    /// a stale entry would silently permit nothing while looking like coverage.
    func test_everyAllowlistedMethodStillUsesTheSharedEncoder() throws {
        let used = Set(try Self.snakeCaseEncoderUses(in: proClientSource()).map(\.method))
        let stale = Self.snakeCaseEncoderAllowlist.subtracting(used).sorted()
        XCTAssertTrue(stale.isEmpty, """
            These methods are on the snake_case allowlist but no longer use the shared \
            encoder: \(stale.joined(separator: ", ")). Remove them — a stale allowlist \
            entry is an unreviewed licence for whoever next gives that name back.
            """)
    }

    // MARK: - Guard 2: no ad-hoc encoders in the Pro client

    /// The only two places a `JSONEncoder` may be constructed in
    /// `YourPodsProClient.swift`: the shared snake_case instance in `init`, and
    /// the one inside `camelCaseEncoder()`.
    ///
    /// A bare `JSONEncoder()` at a call site emits the right *keys* — Swift
    /// property names, verbatim — which is why three of them survived every
    /// casing review. What it lacks is a `dateEncodingStrategy`, so the day a
    /// `Date` is added to that request struct it ships as a JSON **number**,
    /// the server's string-only `parseTime` drops it to `nil`, and the write
    /// becomes indistinguishable from a gPodder-origin one. That is a defect
    /// that has shipped before, whose visible symptom was paused episodes being
    /// marked played.
    private static let blessedEncoderConstructions: Set<String> = [
        "self.encoder = JSONEncoder()",   // the shared snake_case instance
        "let encoder = JSONEncoder()",    // inside camelCaseEncoder()
    ]

    func test_proClient_constructsNoAdHocJsonEncoders() throws {
        let lines = try proClientSource()
        var blessedSeen: [String: Int] = [:]
        var offenders: [String] = []

        for (index, line) in lines.enumerated() {
            guard Self.isEncoderConstruction(line) else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if Self.blessedEncoderConstructions.contains(trimmed) {
                blessedSeen[trimmed, default: 0] += 1
            } else {
                offenders.append("  YourPodsProClient.swift:\(index + 1): \(trimmed)")
            }
        }

        XCTAssertTrue(offenders.isEmpty, """
            A `JSONEncoder` is being constructed outside the two blessed sites:

            \(offenders.joined(separator: "\n"))

            Use `Self.camelCaseEncoder()`. A bare `JSONEncoder()` emits the right keys but \
            has no dateEncodingStrategy, so any `Date` it is handed becomes a JSON number — \
            the server's parseTime takes strings only and silently drops it to nil (a defect \
            that has shipped before).
            """)

        for blessed in Self.blessedEncoderConstructions {
            XCTAssertEqual(
                blessedSeen[blessed], 1,
                """
                Expected exactly one `\(blessed)` in YourPodsProClient.swift, found \
                \(blessedSeen[blessed] ?? 0). The two encoders are meant to be built in \
                exactly one place each; if that changed on purpose, update \
                `blessedEncoderConstructions` deliberately.
                """
            )
        }
    }

    // MARK: - Guard 3: no assertions inside a mock request handler

    /// The shape that lets a wire test pass when **no request was sent at all**:
    /// the assertions live inside the stub's `startLoading()` or in a closure
    /// assigned to a request handler, so a client that never dispatches simply
    /// never runs them. Capture in the handler; assert in the test body, after
    /// `await`, against a hard-unwrapped capture.
    ///
    /// A scan of the repo found zero remaining instances, so this ships as
    /// a hard rule with no grandfathering — re-verified across all 291 test files
    /// the recursive scan sees, on every run.
    ///
    /// The pattern deliberately matches **any** property whose name ends in
    /// `handler`/`Handler`, not a list of spellings. The first version enumerated
    /// `requestHandler|responseHandler|onRequest` and was blind to
    /// `MockURLProtocol.handler = {`, which is this suite's dominant spelling
    /// (6 sites vs 1 `requestHandler`) — a reviewer put an assertion inside one
    /// of the six and this guard stayed green.
    func test_noAssertionsInsideMockRequestHandlers() throws {
        let root = repoRoot().appendingPathComponent("YourPodsTests")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != Self.excludedFileName } ?? []

        // The enumerator is RECURSIVE (`YourPodsTests/Fixtures`, `…/Intents`),
        // so this sees 291 files: 292 `.swift` under the tree minus this one.
        // The floor is set well below that and well above "a few", so a scan
        // misrooted to one leaf folder cannot pass by finding a handful.
        XCTAssertGreaterThan(
            files.count, 200,
            "found only \(files.count) test files under \(root.path) — implausibly low; the scan is misrooted and would pass by finding nothing"
        )

        var violations: [String] = []
        for file in files {
            guard let contents = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for violation in Self.handlerAssertionViolations(in: contents) {
                violations.append("  \(file.lastPathComponent):\(violation.line): \(violation.text)")
            }
        }

        XCTAssertTrue(violations.isEmpty, """
            Assertions found inside a mock request handler:

            \(violations.joined(separator: "\n"))

            An assertion inside `startLoading()`, or inside any `…handler = { … }` / \
            `onRequest = { … }` closure, only \
            runs if a request is actually dispatched — so the test passes when the client \
            sends NOTHING, which is the regression it exists to catch. Record the request in \
            the handler, then assert in the test body against a hard-unwrapped capture.
            """)
    }

    // MARK: - Detectors

    /// A use of the shared snake_case `encoder`, with the method it sits in.
    ///
    /// `camelCaseEncoder().encode(` cannot match: the text it contains is
    /// `encoder().encode(`, not `encoder.encode(`.
    static func snakeCaseEncoderUses(in lines: [String]) -> [(method: String, line: Int)] {
        var current = "<file scope>"
        var uses: [(String, Int)] = []
        for (index, line) in lines.enumerated() {
            if let name = functionName(of: line) { current = name }
            // Strip any trailing comment first, rather than skipping lines that
            // merely contain `//`. `uploadEpisodeActions` carries a trailing
            // `// encode as JSON array`, and a whole-line filter dropped it —
            // which made the busiest snake_case call site in the file invisible
            // to its own guard.
            let code = line.components(separatedBy: "//").first ?? line
            if code.contains("encoder.encode(") {
                uses.append((current, index + 1))
            }
        }
        return uses.map { (method: $0.0, line: $0.1) }
    }

    /// `func someName(` → `someName`, ignoring attributes and modifiers.
    static func functionName(of line: String) -> String? {
        guard let range = line.range(of: #"(?<![A-Za-z0-9_])func\s+[A-Za-z_][A-Za-z0-9_]*"#, options: .regularExpression)
        else { return nil }
        return String(line[range]).replacingOccurrences(of: "func", with: "").trimmingCharacters(in: .whitespaces)
    }

    /// A `JSONEncoder` *construction*, not a mention of the type in a comment
    /// or a doc string.
    static func isEncoderConstruction(_ line: String) -> Bool {
        let code = line.components(separatedBy: "//").first ?? line
        guard !code.trimmingCharacters(in: .whitespaces).hasPrefix("///") else { return false }
        return code.contains("JSONEncoder(")
    }

    /// Assertions lexically inside `override func startLoading()` or a closure
    /// assigned to a request-handler property.
    static func handlerAssertionViolations(in source: String) -> [(line: Int, text: String)] {
        let lines = source.components(separatedBy: "\n")
        var results: [(Int, String)] = []

        for (index, line) in lines.enumerated() {
            let opensHandler =
                line.contains("func startLoading()") ||
                // ANY property whose name ends in `handler`/`Handler`, not an
                // enumerated few. The first version of this listed
                // `requestHandler|responseHandler|onRequest` — and the suite's
                // dominant spelling is plain `MockURLProtocol.handler = {`,
                // which outnumbers `requestHandler` 6 to 1. A reviewer put an
                // `XCTAssertEqual` inside one of the six and this guard stayed
                // green. `\w*` matches zero characters, so bare `handler` is
                // covered by the same alternative as `requestHandler`.
                line.range(of: #"\b(?:\w*[Hh]andler|onRequest)\s*=\s*\{"#, options: .regularExpression) != nil
            guard opensHandler, line.contains("{") else { continue }

            var depth = 0
            var started = false
            for offset in index..<min(index + 200, lines.count) {
                let body = lines[offset]
                for character in body {
                    if character == "{" { depth += 1; started = true }
                    else if character == "}" { depth -= 1 }
                }
                if offset > index, body.contains("XCTAssert") || body.contains("XCTFail") || body.contains("XCTUnwrap") {
                    results.append((offset + 1, body.trimmingCharacters(in: .whitespaces)))
                }
                if started && depth <= 0 { break }
            }
        }
        return results
    }

    // MARK: - Self-checks (prove each detector can fail)

    func test_selfCheck_snakeCaseEncoderDetector() {
        let source = """
        func allowed() {
            let body = try encoder.encode(request)
        }
        func offender() {
            let body = try self.encoder.encode(request)
        }
        func withTrailingComment() {
            let body = try encoder.encode(items)   // encode as JSON array
        }
        func camelCaseUser() {
            let body = try Self.camelCaseEncoder().encode(request)
        }
        func commentedOut() {
            // let body = try encoder.encode(request)
        }
        """.components(separatedBy: "\n")

        let uses = Self.snakeCaseEncoderUses(in: source)
        XCTAssertEqual(
            uses.map(\.method), ["allowed", "offender", "withTrailingComment"],
            """
            The detector must attribute each shared-encoder use to its enclosing method; \
            must NOT be fooled by `camelCaseEncoder().encode(`; must NOT skip a line that \
            carries a trailing comment (`uploadEpisodeActions` does, and an earlier \
            whole-line `//` filter made it invisible); and must ignore a commented-out \
            use — got \(uses)
            """
        )
    }

    func test_selfCheck_encoderConstructionDetector() {
        let cases: [(line: String, isConstruction: Bool, why: String)] = [
            ("        let e = JSONEncoder()", true, "a plain construction at a call site"),
            ("        self.encoder = JSONEncoder()", true, "blessed, but still a construction — the allowlist decides, not the detector"),
            ("    /// A bare `JSONEncoder()` has no dateEncodingStrategy.", false, "a doc comment mentioning the type"),
            ("        let e = JSONDecoder()", false, "a decoder is a different question"),
            ("        let e = Self.camelCaseEncoder()  // not JSONEncoder() directly", false, "the type name appears only after a trailing //"),
        ]
        for testCase in cases {
            XCTAssertEqual(
                Self.isEncoderConstruction(testCase.line), testCase.isConstruction,
                "\(testCase.why): \(testCase.line)"
            )
        }
    }

    func test_selfCheck_handlerAssertionDetector_flagsAssertionsInsideAHandler() {
        let violating = """
        override func startLoading() {
            XCTAssertEqual(request.httpMethod, "POST")
            client?.urlProtocolDidFinishLoading(self)
        }
        """
        let found = Self.handlerAssertionViolations(in: violating)
        XCTAssertEqual(
            found.count, 1,
            "an XCTAssert inside startLoading() must be flagged — that assertion never runs if no request is dispatched"
        )

        // Every spelling of the closure-assigned form. `MockURLProtocol.handler`
        // is the DOMINANT one in this suite (6 sites vs 1 `requestHandler`), and
        // an earlier version of this detector — which enumerated
        // `requestHandler|responseHandler|onRequest` — was blind to it. A guard
        // that misses the majority spelling of the thing it guards is the same
        // defect class one level up, so each spelling is pinned individually.
        let spellings = [
            "MockURLProtocol.handler",
            "MockURLProtocol.requestHandler",
            "MockURLProtocol.responseHandler",
            "MockURLProtocol.onRequest",
            "handler",
        ]
        for spelling in spellings {
            let closureForm = """
            \(spelling) = { request in
                XCTAssertNotNil(request.httpBody)
                return (HTTPURLResponse(), Data())
            }
            """
            XCTAssertEqual(
                Self.handlerAssertionViolations(in: closureForm).count, 1,
                "`\(spelling) = { … }` must be flagged — an assertion in there never runs if no request is dispatched"
            )
        }
    }

    func test_selfCheck_handlerAssertionDetector_acceptsACapturingHandler() {
        let clean = """
        override func startLoading() {
            Self.requestBodies.append(request.httpBody ?? Data())
            client?.urlProtocolDidFinishLoading(self)
        }

        MockURLProtocol.handler = { request in
            captured.append(request)
            return (HTTPURLResponse(), Data())
        }

        WidgetPlaybackBridge.shared.handler = { rec.commands.append($0) }

        func test_something() {
            XCTAssertEqual(MockURLProtocol.requestBodies.count, 1)
        }
        """
        XCTAssertTrue(
            Self.handlerAssertionViolations(in: clean).isEmpty,
            """
            The correct shape — capture in the handler, assert in the test body — must not \
            be flagged, or the rule is unusable and gets suppressed. Widening the pattern to \
            every `…handler = {` spelling must not start flagging recorder closures that \
            merely record: `WidgetIntentTests` has five of those and none of them asserts.
            """
        )
    }
}

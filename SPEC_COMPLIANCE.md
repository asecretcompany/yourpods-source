# YourPods — Spec Compliance Tracker

> **Last Updated**: 2026-12-09 (release 26.11.0 — saved lists and translation sync (Pro API 49/49), YourPods Ultra routes in their own table, the one-time Sync Unlock, `podcast:person`, richer episode favorites)  
> **Previously**: 2026-10-01 (release 26.9.0 — episode favorites (Pro API 39/39), deliberate `itunes:title` handling, a durable "unplayed" marker for Nextcloud)  
> **Purpose**: Living document tracking YourPods support across podcast specs and sync protocols. Update when implementing features or when upstream specs change.

> **How sync is offered**: syncing with your own **gPodder or Nextcloud** server (or gpodder.net) is the core of YourPods and is never a subscription. From 26.11 the App Store app is a free download; Vault Mode (everything on the device) needs no account and no purchase, and own-server sync is a **one-time Sync Unlock**, included for everyone who bought the paid app. The Mac app's **Mac Extras** are a separate one-time Mac unlock, and they add no sync request. **YourPods Pro** and **YourPods Ultra** are optional subscriptions for people who would rather not run a server. Building YourPods from this repository is free under the GPL.

---

## RSS 2.0 Core

| Tag | Scope | Status | Impl File(s) |
|-----|-------|--------|-------------|
| `<title>` | Channel + Item | ✅ | `RSSService.swift` |
| `<description>` | Channel + Item | ✅ | `RSSService.swift` |
| `<link>` | Channel + Item | ✅ | `RSSService.swift` |
| `<pubDate>` | Item | ✅ | `RSSService.swift`, `FeedDateParser.swift` |
| `<guid>` | Item | ✅ | `RSSService.swift` — an item with neither a guid nor audio gets a stable `yourpods-synthetic:<hash>` identifier, so it keeps its identity across refreshes and devices |
| `<enclosure>` | Item | ✅ | `RSSService.swift` |
| `content:encoded` | Item | ✅ | `RSSService.swift` |
| `<language>` | Channel | ✅ | `RSSService.swift` |
| `<copyright>` | Channel | ✅ | `RSSService.swift` |
| `<managingEditor>` | Channel | ❌ | — |
| `<image>` (RSS native) | Channel | ❌ | — |
| `<category>` | Channel | ❌ | — |

**Score: 9/12**

---

## Apple itunes: 1.x Namespace

| Tag | Scope | Status | Impl File(s) |
|-----|-------|--------|-------------|
| `itunes:image` | Channel + Item | ✅ | `RSSService.swift` |
| `itunes:author` | Channel | ✅ | `RSSService.swift` |
| `itunes:duration` | Item | ✅ | `RSSService.swift` |
| `itunes:explicit` | Channel + Item | ✅ | `RSSService.swift` |
| `itunes:type` | Channel | ✅ | `RSSService.swift` |
| `itunes:season` | Item | ✅ | `RSSService.swift` |
| `itunes:episode` | Item | ✅ | `RSSService.swift` |
| `itunes:episodeType` | Item | ✅ | `RSSService.swift` |
| `itunes:category` | Channel | ✅ | `RSSService.swift` |
| `itunes:new-feed-url` | Channel | ✅ | `RSSService.swift`, `PodcastManager.swift` |
| `itunes:owner` | Channel | ❌ | — |
| `itunes:summary` | Channel + Item | ❌ | — |
| `itunes:subtitle` | Channel + Item | ❌ | — |
| `itunes:title` | Channel + Item | ✅ | `RSSService.swift` (`TitleCandidates`): a clean `itunes:title` wins over `<title>`, which takes over when it is empty or still holds an escaped entity, whatever the document order; `media:title` is ignored. The resolved title is the `title` the app sends on Pro `/queue/sync` and `/queue/add` |
| `itunes:complete` | Channel | ✅ | `RSSService.swift` |
| `itunes:block` | Channel + Item | ➖ | Publisher-only |

**Score: 12/15** (excluding publisher-only)

---

## Podcasting 2.0 Namespace

| Tag | Scope | Status | Impl File(s) |
|-----|-------|--------|-------------|
| `podcast:transcript` | Item | ✅ | `RSSService.swift`, `TranscriptService.swift`, `TranscriptListSheet.swift` — SRT, VTT (WebVTT `<v Name>` voice tags name the speaker, and cue markup is stripped), JSON (with speaker names), `text/plain`, `text/html`, `text/markdown`, `application/rtf` |
| `podcast:chapters` | Item | ✅ | `RSSService.swift`, `ChapterService.swift`, `ChapterListSheet.swift`. Chapters embedded in the audio file (ID3 `CHAP`/`CTOC`, MP4 chapter tracks) are also read, via `Services/Chapters/` |
| `podcast:guid` | Channel | ✅ | `RSSService.swift` |
| `podcast:funding` | Channel + Item | ✅ | `RSSService.swift` |
| `podcast:season` | Item | ✅ | `RSSService.swift` |
| `podcast:episode` | Item | ✅ | `RSSService.swift` |
| `podcast:person` | Channel + Item | ✅ | `RSSService.swift`, `FeedPerson.swift`, `FeedPersonsView.swift` — name, role, group, `img` and `href`, shown on a show's page and an episode's page. The tag is matched by the Podcasting 2.0 namespace URI or the `podcast:` qualified name, so a feed that binds the prefix to another URI still shows its credits. Credits stay on the device and are never sent in a synced payload |
| `podcast:image` | Channel + Item | ❌ | — |
| `podcast:publisher` | Channel | ✅ | `RSSService.swift` |
| `podcast:trailer` | Channel | ❌ | — |
| `podcast:soundbite` | Item | ❌ | — |
| `podcast:location` | Channel + Item | ❌ | — |
| `podcast:license` | Channel + Item | ❌ | — |
| `podcast:contentLink` | Item | ✅ | `RSSService.swift` (inside liveItem) |
| `podcast:podroll` | Channel | ❌ | — |
| `podcast:remoteItem` | Child of podroll | ❌ | — |
| `podcast:updateFrequency` | Channel | ❌ | — |
| `podcast:socialInteract` | Item | ❌ | — |
| `podcast:chat` | Channel + Item | ❌ | — |
| `podcast:alternateEnclosure` | Item | ❌ | — |
| `podcast:source` | Child of altEnc | ❌ | — |
| `podcast:integrity` | Child of altEnc | ❌ | — |
| `podcast:medium` | Channel | ❌ | — |
| `podcast:value` | Channel + Item | ✅ | `RSSService.swift` (presence flag) |
| `podcast:valueRecipient` | Child of value | ❌ | — |
| `podcast:valueTimeSplit` | Child of value | ❌ | — |
| `podcast:liveItem` | Channel | ✅ | `RSSService.swift` (display data). The live item's own `title`, `link`, `description`, image, `itunes:category`, `podcast:funding` and `podcast:value` stay with the live item and never overwrite the show's |
| `podcast:locked` | Channel | ➖ | Publisher-only |
| `podcast:block` | Channel | ➖ | Publisher-only |
| `podcast:txt` | Channel | ➖ | Publisher-only |
| `podcast:podping` | Channel | ➖ | Server-side |

**Score: 11/27** (excluding publisher/server-only)

> **Web API availability**: `podcast:soundbite`, `podcast:medium`, `podcast:trailer`, `podcast:podroll`, and `podcast:remoteItem` are parsed server-side and available via `GET /api/yourpods/library` and `GET /api/yourpods/podcast?feedUrl=`. iOS can display these from the API without adding them to `RSSService.swift`. `podcast:person` is no longer in that list: the app now reads it from the feed itself.

---

## gPodder Sync API v2

In the App Store app, a gPodder or Nextcloud profile syncs once the one-time Sync Unlock is owned (included for anyone who bought the paid app). A profile without it sends nothing until it is unlocked; what an unlocked profile sends is the same in every case below.

### P0 — Nextcloud gPodder Sync

| Endpoint | Status | Impl File(s) |
|----------|--------|-------------|
| HTTP Basic Auth | ✅ | `GPodderClient.swift` |
| Nextcloud Login Flow v2 | ✅ | `LoginFlowClient.swift`, `LoginFlowCoordinator.swift` — `POST /index.php/login/v2` + poll, `ASWebAuthenticationSession` browser |
| `GET subscriptions?since=` (delta) | ✅ | `GPodderClient.swift` |
| `POST subscription_change/create` (delta) | ✅ | `GPodderClient.swift` |
| `POST episode_action/create` | ✅ | `GPodderClient.swift`, `EpisodeAction.swift` — `timestamp` is when the action occurred: a progress `play` row is filed only for a position observed this launch; while paused, once per changed position, stamped at the pause, never over a newer row from another device and never after completion. A completion relayed from Apple Watch carries the watch's own send time, including one for an episode the iPhone had not seen yet (the watch found it by reading the feed itself): that completion is uploaded once the refresh that brings the episode in applies it, and a watch position for such an episode stays on the device. A finish is a `play` at `position` equal to `total`; undoing a bulk finish that was never sent restores the prior position with its own stamp. When a guid is shared by two podcasts, the action names the episode of the podcast it was given. An in-app pause flushes at once; a flush asked for mid-flight re-runs. The `device` field carries a per-install identifier; the device-addressed endpoints (`subscriptions`, `devices`) keep the profile's `deviceId` |
| `GET episode_action?since=` | ✅ | `GPodderClient.swift`, `EpisodeAction.swift` — the server's `timestamp` is taken verbatim as the next cursor. Nextcloud: the sync pull sends `since` − 72 h (floor 1; a full pull's 0 stays 0), at most once per 5 min, because Nextcloud filters on the uploader's event time; the stored cursor is unchanged. gpodder.net filters on arrival and gets no lookback. Foreground sync pulls before the RSS refresh, and newly inserted episodes take the pulled position. On iPhone and iPad, returning to the app inside the 5-minute full-sync window runs one incremental played-state pull, at most once per 60 s, leaving the cursor to the next full sync. Force Push to Server reads the newest `play` action per episode before it sends anything |
| Episode action: play | ✅ | `EpisodeAction.swift` — re-adding a played episode to Up Next also uploads `play` with `position` 0, `started` 0, `total` 0 (`PodcastManager.recordRelistenMarker`), stamped after the newest play-state action on record. It is a durable "unplayed" marker, because Nextcloud GPodderSync ≥3.13.3 keeps only `play` rows. `total` is 0 because Kasts reads `play@0` with `total > 0` and an unknown duration as played, and mygpo requires `started` and `total` together. The same marker is sent when the listener explicitly plays a finished episode of their own library (an Up Next row, CarPlay Up Next, Quick Actions, the Mac menu bar, the search preview or a shared episode), never on auto-advance, retry, restore or a sync adopt. On Nextcloud it is also what Mark Unplayed sends, and undoing a bulk Mark Played sends it on every gPodder flavor for each episode that was unplayed before. A pulled `play` implies completion against the longer of its `total` and the locally known duration (`positionImpliesCompletion`). Pulled `play` actions also drive a local-only Up Next prune (`PlayerManager.pruneFinishedFromUpNext`): an item is removed when it is locally played and its newest play-state action implies completion. The prune sends nothing, and it is off for Pro and Vault |
| Episode action: new | ✅ | `EpisodeAction.swift` — send side. A pulled `new` action is applied according to `syncConflictStrategy`. ⚠️ Nextcloud GPodderSync ≥3.13.3 accepts and then discards `new` (200, no row), so on a Nextcloud profile Mark Unplayed sends the "unplayed" marker (see the `play` row) instead; gpodder.net still gets `new` |
| Episode action: download | ✅ | `EpisodeAction.swift` — in the pulled action map, a `download`/`delete` row never displaces a `play`/`new` row for the same episode, and never makes an older one look stale (`EpisodeActionSyncService`), so a later download from another app cannot hide a finish |
| Episode action: delete | ✅ | `EpisodeAction.swift` — same merge rule as `download` |
| Handle `update_urls` response | ✅ | `GPodderClient.swift`, `PodcastManager.swift`, `SyncConflictSheet.swift` |

**P0 Score: 11/11** ✅

### P1 — Self-Hosted gPodder (GPodderSync-compatible)

Same API surface as P0. Any self-hosted gPodder-compatible server uses identical Nextcloud GPodderSync endpoints.

| Feature | Status |
|---------|--------|
| All P0 endpoints | ✅ |
| Server-specific extensions | N/A (none currently) |

**P1 Score: 10/10** ✅

### P2 — gpodder.net Full API

| API Group | Endpoint | Status | Impl File(s) |
|-----------|----------|--------|-------------|
| **Auth** | Session login | ✅ | `GPodderClient.swift` |
| | Session logout | ✅ | `GPodderClient.swift` |
| **Subscriptions** | Get subs of device (full) | ✅ | `GPodderClient.swift` |
| | Get all subs (no device) | ❌ | — |
| | Upload subs (full PUT) | ❌ | — |
| **Episode Actions** | `aggregated` param | ❌ | — |
| **Devices** | Register/update device | ✅ | `GPodderClient.swift` |
| | List devices | ✅ | `GPodderClient.swift` |
| | Get device updates | ❌ | — |
| **Settings** | Get settings | ❌ | — |
| | Save settings | ❌ | — |
| **Favorites** | Get favorites | ❌ | — |
| **Device Sync** | Get sync status | ❌ | — |
| | Start/stop sync | ❌ | — |
| **Directory** | All endpoints | ❌ | — |
| **Suggestions** | Get suggestions | ❌ | — |
| **Podcast Lists** | All endpoints | ❌ | — |
| **Client Config** | Get config | ❌ | — |

**P2 Score: 5/~18**

---

## Nextcloud Notes

Optional notes export to your own Nextcloud, using the credentials already saved for gPodder sync. Not part of the gPodder API and not counted in the scores above.

| Endpoint | Status | Impl File(s) |
|----------|--------|-------------|
| WebDAV `PUT` (one `.md` file per episode, default folder `Notes/YourPods`) | ✅ | `NextcloudNotesService.swift` |
| Nextcloud Notes API v1 `GET`/`POST`/`PUT /index.php/apps/notes/api/v1/notes` (category `YourPods/<Podcast>`) | ✅ | `NextcloudNotesAPIService.swift` |

---

## YourPods Pro API

YourPods Pro is an optional hosted sync backend for people who would rather not run a server; YourPods Ultra (below) is a separate optional subscription. Firebase is used for authentication only; the sync API is a REST protocol defined at [opensource.yourpods.app](https://opensource.yourpods.app). A Vault, gPodder or Nextcloud profile sends none of the requests in this section.

### Authentication

| Endpoint | Status | Impl File(s) |
|----------|--------|-------------|
| Firebase email/password sign-in | ✅ | `FirebaseAuthProvider.swift` |
| Firebase email/password account creation | ✅ | `FirebaseAuthProvider.swift` |
| JWT bearer token refresh | ✅ | `FirebaseAuthProvider.swift` |
| Sign in with Apple | ⏳ Planned | — |
| Sign in with Google | ⏳ Planned | — |

### Sync Endpoints

| Endpoint | Status | Impl File(s) |
|----------|--------|-------------|
| `POST /auth/session` | ✅ | `YourPodsProClient.swift`, `YourPodsProModels.swift` — the server's `isPro` is authoritative for entitlement; also decodes `earlyAdopterPricingEligible`, `user.firebaseUid`, the `ultra` flag, `ultraRatingsOpen` and `ultraPurgedAt`. After an in-app purchase the app asks again before it acts: a Vault upload waits until the account is no longer `pending`, the first sync waits until it is Pro, and an Ultra purchase counts only once the answer says `ultra: true` (five checks over about 47 seconds; the store receipt alone never turns Ultra on) |
| `GET /api/yourpods/subscriptions` | ✅ | `YourPodsProClient.swift` |
| `POST /api/yourpods/subscriptions/add` | ✅ | `YourPodsProClient.swift` — two or more adds go as a JSON array of URL strings, at most 100 per request; a single add keeps its object body. Blank addresses and addresses over 2,048 bytes are left out, pending adds the server already lists are cleared, and an unsubscribe clears its pending add |
| `POST /api/yourpods/subscriptions/remove` | ✅ | `YourPodsProClient.swift` (v2: POST body, replaces DELETE). A re-subscribe withdraws a pending removal |
| `POST /api/yourpods/playback/sync` (batch) | ✅ | `YourPodsProClient.swift`, `PlaybackBaselineStore.swift`, `PlaybackSyncCoordinator.swift`, `PlaybackReconciler.swift`, `PlayerManager.swift` — per-episode compare-and-set. The request carries a tri-state `baseVersion` (absent = last-writer-wins, `0` = "no row exists", `N` = last agreed); the response's `accepted[]` / `conflicts[]` is consumed and is **always HTTP 200** (per-episode partial success — 49 commits + 1 conflict is not a failed request). Baselines advance on an ack or an adopt, never on receipt of a conflict. An ack's `accepted[].positionSec` moves the local playhead only when the push carried a `baseVersion` and the ack differs by more than 5 s; a versionless ack records the version and adopts nothing. `clientUpdatedAt` is the instant the accompanying `positionSec` was observed, not when the request was built; an unknown position is omitted, never sent as 0. Besides full rows the body has two subsets: a stamped flags-only stop (`nowPlaying: false`, no position) and a positionless claim (`nowPlaying: true`). Stops wait in a durable outbox and are replayed with their original stamp until answered. A now-playing claim is withheld for an episode the library holds played unless the listener chose to listen again, and a stop or switch-away of such an episode carries `completed: true`. Completions (including ones relayed from Apple Watch, stamped when the watch saw them) drain through the array form, 50 items per request; an entry leaves the outbox only when `accepted` names it. `title`, `podcast_title` and `art_url` are sent when known (never a placeholder name, never `null`), and `episode_guid` is left out when it is empty or equal to the episode URL. Force Push to Server, a Vault library moving to an account and "Move my library to YourPods" send history as versionless arrays of at most 50 items or about 512 KiB, only for actions stamped strictly newer than the server's row, each with its original `clientUpdatedAt` and never with `nowPlaying`. Undo of Mark All as Played sends `/playback/uncomplete` first and then, for part-listened episodes only, a versionless push of the prior position one second later; it never sends `completed: false`. A `429` pauses Pro sync traffic for `Retry-After`. `deviceId` carries the per-install identity (`InstallIdentity.installId`), which the conflict sheet uses to tell this device's rows from another's |
| `GET /api/yourpods/playback/recent?since=` | ✅ | `YourPodsProClient.swift` — the response also yields hidden, completed, un-completed and favorited side-channels (no separate call). Completion is **bidirectional**: an un-complete (`completed:false` at `positionSec` 0) is applied only when the row carries a non-empty `clientUpdatedAt`, so a default row with no event time never un-plays a finished episode. Rows are judged on `clientUpdatedAt`, falling back to `updatedAt` only for a row with no stamp, and a row's `version` seeds a compare-and-set baseline for each row this device agrees with. A position or duration that is not finite or is out of range reads as no position. `favorited` is applied per row: an absent key means unknown (keep local state) and only an explicit `false` unstars; accounts without Pro receive no `favorited` key at all. (Other endpoints carry the flag as `isFavorited`, `omitempty`, where absent means false; iOS decodes only `favorited`.) In foreground syncs a YourPods profile also re-reads every row's `hidden` flag and applies the server's value in both directions, unless a hide or unhide is still owed or a local write happened after the page was requested; that re-read writes no cursor and sends nothing. **The cursor is the response's own RFC 3339 `timestamp`, round-tripped verbatim as an opaque token** — the server parses `?since=` as RFC 3339 only and full-syncs anything else; first and forced syncs omit `?since=`, and the cursor is removed with its store or profile. `hasMore` is decoded and the remaining pages are drained in the same sync (bounded, cancellation-gated; a withheld page ends the drain); the cursor is committed only once every apply for that window has persisted. The launch and episode-change pulls apply the window's completions and un-completes to Up Next at once; a completion older than a local relisten from the last 10 minutes is skipped. In the foreground the pull runs before the RSS refresh and newly inserted episodes take the pulled position; on iPhone and iPad, returning to the app inside the 5-minute full-sync window runs one incremental pull, at most once per 60 s |
| `GET /api/yourpods/playback/current` | ✅ | `YourPodsProClient.swift`, `PlayerManager.swift` — `version` and `clientUpdatedAt` are decoded. A pulled position is **adopted** when the row is not older than this device's last local change (judged on the event time, not `updatedAt`, which hide and favorite writes also move), backward included, and never re-asserted afterwards, including when the adopt switches to a different episode; an adopted read records a compare-and-set baseline. An episode restored at launch and not yet played or sought takes a strictly newer row's position under every conflict strategy; under Ask, a played or sought episode whose row differs by more than the reconcile gap raises the conflict sheet, once per row per launch. A row for a different episode replaces a paused local item only when it carries `nowPlaying: true`; the server's newest-unfinished fallback row (`nowPlaying: false`) is history, not a handoff, so it never walks a paused player back to an older episode. With `?episodeUrl=`, the loaded episode's own row is read before a re-add to Up Next and during reconcile; a strictly newer row that is not now-playing loads paused and claims nothing until the listener acts. The iPhone warm open and the Mac's refocus and menu-bar reads are bounded at 4 s, and a late answer is dropped. A reply that arrives after an account switch or sign-out is discarded |
| `POST /api/yourpods/playback/uncomplete` | ✅ | `YourPodsProClient.swift`, `SyncClient.swift`, `PodcastManager.swift` (`markEpisodeAsUnplayed`) — authoritative un-complete (clears completed and now-playing, resets the position to 0), event-time guarded. A relisten's un-complete keeps its tap-time `clientUpdatedAt`, and the episode's first now-playing push waits for it. An explicit play of a finished episode from Up Next, CarPlay Up Next, Quick Actions, the Mac menu bar, the search preview or a shared episode sends it too. An un-complete made offline, or owed by a deleted profile, is kept and replayed at its stamp. Undo of Mark All as Played paces these at most 5 per second. A free account sends it in place of `/queue/add` when re-queuing a completed episode |
| `GET /api/yourpods/queue` | ✅ | `YourPodsProClient.swift` — every pull asks for `enrich=cached`; an absent `duration` or `pubDate` keeps the local value. Rows removed from Up Next are held out of later merges until a confirmed `/queue/sync` omits them |
| `POST /api/yourpods/queue/sync` | ✅ | `YourPodsProClient.swift` — payload is Up Next only (1-based `sortOrder`); now-playing syncs via `/playback/current`. A versionless push (`baseVersion` absent, which the server treats as an unconditional replace) is refused until this device has completed a successful pull for the account. The full sync keeps an episode only one side holds right after the nearest episode above it that both sides hold (or at the top), so Play Next on one device does not land at the bottom on the others; episodes both sides hold follow the server's order. A blank title, show or artwork in a row reads as unknown. When a shared row is stale, the reconcile takes this device's position from its library episode, unless the row already agrees with the server. Every `droppedItems` entry is an explicit drop; an episode the response leaves out without listing it there is re-inserted where it was. Pro only (see **Free accounts** below); on becoming Pro, the device forgets its previous queue version and server snapshot, so it pulls before it pushes |
| `POST /api/yourpods/queue/add` | ✅ | `YourPodsProClient.swift` (additive `addToQueue`) — server-side un-completes, resets the position and clears the tombstone, so a re-added or relistened episode survives the completed-queue filter. Sent for a preview or shared episode added to Up Next, and once for each finished episode a saved list newly places in Up Next under Play Again (those adds go one at a time, honour `Retry-After` on a `429`, and retry a 5xx or network error up to 6 times). Pro only; a free account sends `POST /playback/uncomplete` instead, for completed episodes only. The re-add's now-playing push waits for it |
| `DELETE /api/yourpods/queue?episodeUrl=` | ✅ | `YourPodsProClient.swift`, `PlayerManager.swift` (queue tombstone). A clip row also carries `clipId`. Never sent from a free account, including Clear All |
| `GET /api/yourpods/settings/profile?profileName=` | ✅ | `YourPodsProClient.swift` (v2 — replaces v1 `/settings/global`). A wrong-type value for a translation or Ultra key reads as that key's default and is never rewritten |
| `PATCH /api/yourpods/settings/profile` | ✅ | `YourPodsProClient.swift`, `SettingsManager.swift` (v2 — replaces v1 `/settings/global`). Sparse push: a three-way merge sends only changed keys. The merge base belongs to one account: after an account switch the device sends nothing until that account's first successful read, takes the account's value for every key both hold, and keeps device-only keys unsent. A fresh device settles a key both hold by `syncConflictStrategy` and seeds only keys set on the device, never a built-in default. When the server holds no `syncConflictStrategy` for the default profile, the device's choice is sent once per account. A value this build does not recognise is held verbatim and never overwritten. Not sent while the account is free; edits stay pending and push on the first Pro sync. A Bool key with no base entry that is still at its factory default adopts the server value instead of pushing. See **Settings payload keys** below |
| `GET /api/yourpods/settings/profile/podcasts?profileName=` | ✅ | `YourPodsProClient.swift` (v2 — replaces v1 `/settings/podcasts`). The answer's `timestamp` is kept per profile and sent back verbatim (percent-encoded) as `since`; the pull is full when there is no cursor, when a subscribed show is new to the cursor, after store recovery, profile removal or Force Pull, and at least once a day |
| `PATCH /api/yourpods/settings/profile/podcasts` | ✅ | `YourPodsProClient.swift`, `PodcastSettingsPushPayload.swift` (v2 — replaces v1 `/settings/podcasts`). Sends only the keys this device changed, in chunks of 200 podcasts; each chunk is recorded as confirmed when it lands, and a failed chunk stays pending for the next sync. A setting turned back to Default, or Reset to Defaults, is sent as an explicit JSON `null` for each key the last confirmed push carried; on this endpoint a `null` deletes the key, while on the global `PATCH /settings/profile` it is stored as a null value. Only keys in `PodcastSettings.syncedWireKeys` are ever nulled, and a value this build cannot read (an out-of-range skip distance, an unknown `downloadCleanup` or `episodeSort` word) is left alone and never nulled. The confirmed-push record belongs to one account: a device with no record for the account pulls in full before its first push and then pushes only keys it alone holds. Not sent (nor its GET) while the account is free; overrides stay pending until Pro |
| `GET /api/yourpods/settings/profiles` | ✅ | `YourPodsProClient.swift` |
| `POST /api/yourpods/settings/profile/fork` | ✅ | `YourPodsProClient.swift`, `ProfileSelectionView.swift` — body is **camelCase** `sourceProfile`/`newProfile`. The destination is canonicalised client-side (`""` / `yourpodssync` / `yourpodspro` all address one partition) and a same-partition fork is skipped rather than sent. 201 = created, 409 = destination already exists (benign); every other failure is logged as a failure |
| `POST /api/yourpods/migrate` | ✅ | `YourPodsProClient.swift`, `OnboardingView.swift`, `ProfileSelectionView.swift` — first-connect bulk import. Outer key `episodeActions`; per-item keys `podcastUrl`/`episodeUrl`/`episodeGuid`/`positionSec`/`totalSec`; `timestamp` is an RFC 3339 **string** (a JSON number makes the server reject the whole body with 400). `ProMigrateResponse` decodes `subscriptionsImported`/`episodeActionsImported`. A Vault library moving to an account sends its subscriptions here and its listening history afterwards through `/playback/sync` |
| `POST /api/yourpods/stats/events` (batch) | ✅ | `YourPodsProClient.swift`, `StatsEventBuffer.swift`, `PlayerManager.swift` — raw JSON array of segment-based events, **camelCase**; the dedup key on the wire is `clientUuid`, which the client's `id` encodes to. Auto-flush at 50 events / 30s / pause / episode-end, min segment filter (contentSec > 1s, durationSec > 0.5s). The server reads `timestamp` as the event's time and falls back to arrival time for a missing, future or malformed stamp. Each profile's buffered events are uploaded only under that profile |
| `GET /api/yourpods/stats?since=ISO8601` | ✅ | `YourPodsProClient.swift`, `ProStatsView.swift` — tiered response: `tier=sync` (basic), `tier=pro` (full dashboard) |
| `GET /api/yourpods/groups` | ✅ | `YourPodsProClient.swift`, `PodcastManager.swift` — `?profileName=`; read before the first push for the account. A complete read removes a local group this device saw in an earlier read and the read now omits (absence is the delete); a group never seen is kept. Not sent while the account is free |
| `POST /api/yourpods/groups/sync` | ✅ | `YourPodsProClient.swift`, `PodcastManager.swift` — **camelCase** (`sortOrder`/`iconName`/`colorHex`). **`profileName` travels in the query string**: the server partitions on it and ignores the body's copy, and the push is a full replace. The wrapped body carries `baseVersion` and `allowEmpty`; `groupsVersion` is decoded. A device that has never completed a full read for the account reads first and pushes with that read's `baseVersion`; a failed or cancelled read pushes nothing. On a `version_conflict` the device re-merges from a non-empty conflict body, and confirms an empty one with a single `GET /groups`; `empty_replace_refused` is handled without saving its version. `allowEmpty` is set only by an explicit user deletion of the last group. A folder made by automatic genre filing that was never pushed folds into the account's same-name group. Groups state belongs to one account and local profile. Not sent while the account is free; the groups base advances only after a confirmed push |
| `GET /api/yourpods/groups/assignments` | ✅ | `YourPodsProClient.swift`, `PodcastManager.swift` — `?profileName=` |
| `POST /api/yourpods/groups/assignments/sync` | ✅ | `YourPodsProClient.swift`, `PodcastManager.swift` (`syncGroupAssignmentsPullMergePush`) — **camelCase** (`podcastUrl`/`groupId`), `profileName` in the query string, as for `groups/sync`. Pulled, merged and pushed after the groups sync. After the listener deletes a folder, the next push leaves out that folder's rows; `allowEmpty: true` is sent only when that deletion leaves nothing to keep, never on a periodic push. Assignments made by automatic genre filing are remembered, so a folder already chosen on another Pro client wins |
| `POST /api/yourpods/episodes/hide` | ✅ | `YourPodsProClient.swift`, `EpisodeActionSyncService.swift` (hidden set), `PodcastManager.swift` (auto-hide on subscribe, duration auto-hide, toggleHidden, hideEpisodes), `PodcastDetailView.swift`, `EpisodeDetailSheet.swift`, `HomeView.swift`, `QueueView.swift`, `NowPlayingBar.swift` — **camelCase** (`episodeUrl`/`podcastUrl`). Hidden and completed are independent: hiding never marks an episode played. Hides waiting to sync go 200 per request, a failed request leaves only its own entries pending, and a blank episode address is never sent. Only a YourPods profile queues these pushes; a Vault library moving to an account queues its hidden episodes for the first sync. An episode in Up Next is never auto-hidden |
| `POST /api/yourpods/episodes/unhide` | ✅ | `YourPodsProClient.swift`, `EpisodeActionSyncService.swift` (hidden set), `PodcastManager.swift` (toggleHidden, bulk unhide, undo-restore, undoAutoHide), `PodcastDetailView.swift`, `EpisodeDetailSheet.swift`, `HomeView.swift`, `QueueView.swift`, `NowPlayingBar.swift` — **camelCase**; the server accepts an array or a single object. `unhideEpisodes(_ [String])` sends the array, `unhideEpisode(episodeUrl:)` sends one object for the per-episode toggle. Undoing an auto-hide queues its unhide like any other, and undoing Mark as Played or Unplayed pushes none. ⚠️ **Chunked at 200**: the server caps request bodies at 1 MiB and answers an oversized batch with `400 "invalid request body"`, indistinguishable from malformed JSON; at ~1,500 bytes per URL an unchunked unhide-all of a large library would exceed it. ⚠️ **The response's `count` is not a confirmation** — it always equals the request length and cannot report partial failure; iOS does not read it |
| `POST /api/yourpods/episodes/favorite` | ✅ | `YourPodsProClient.swift`, `SyncClient.swift` (protocol + no-op default), `FavoriteEpisodesStore.swift`, `EpisodeActionSyncService.swift` (`isFavorite`, `applyFavoriteChanges`), `PodcastManager.swift` (`toggleFavorite`), `EpisodeRow.swift` (star + swipe), `LibraryEpisodeListView.swift`, `PodcastDetailView.swift`, `AllRecentEpisodesView.swift`, `EpisodePreviewSection.swift` — **camelCase** via `camelCaseEncoder()`, mirroring the hide pair. Accepts a single object or an array; stars waiting to sync go 200 per request. A star carries the episode's `episodeGuid`, `title`, `podcastTitle` and `artUrl` when known, so the web can list it; a key is left out when it is empty, whitespace or a placeholder name, `episodeGuid` is left out for a star kept under its audio URL, and nothing is sent as `null`. A blank episode address is never sent. **Pro-gated, unlike hide**, which sits in the Sync tier: a `402` settles the remaining stars unsent, and that is the designed path — the star is applied and persisted locally first and the push is best-effort, so favoriting works the same for a free account and for a Vault user with no account at all. Read back through `favorited` on `GET /playback/recent` (see that row). Known limit: the Favorites list is drawn from local episodes, so a starred episode that has left its feed is not listed, although the star itself is kept |
| `POST /api/yourpods/episodes/unfavorite` | ✅ | Same call sites. Body is `{episodeUrl}`, or an array of them, up to 200 per request; `podcastUrl` is accepted and ignored, the server keying on the episode URL. A blank address is settled unsent and a `402` settles the rest. A refused batch (400, 404 or 422) is resent one entry at a time: one refused alone is settled only once a sibling has landed, and three refused with none landed stop the drain with every entry kept. `count` in the response counts batch statements, not rows changed, so no client logic reads it as a changed-row count |

### Annotations (Notes Sync)

| Endpoint | Status | Impl File(s) |
|----------|--------|-------------|
| `POST /api/yourpods/annotations/sync` | ✅ | `YourPodsProClient.swift`, `ProSyncOrchestrator.swift`, `AnnotationService.swift`, `NotesLimitParking.swift` — batch push of dirty annotations; **camelCase** request body (`encodeAnnotationSyncBody`, not the shared `.convertToSnakeCase` encoder). The response includes `synced`, `dropped` (optional), `refused` (optional), `annotations`, `syncedAt`. The push is bounded at the server's 200-item cap and 512 KB (a larger note goes alone); the pushed id set is snapshotted before the request, and rows are marked clean only when the response reports nothing dropped. Every item carries `updatedAt` (RFC 3339, the local edit/delete time) and a truthful `deleted`; `stale` is decoded — a refused item settles to the server copy and a `GET ?since=` follows, and dirty notes are never superseded client-side (the server arbitrates). `refused` codes: `episode_limit` keeps the note dirty and parks its episode until a confirmed delete (the parked episode's live notes are left out of later pushes, tombstones always go), `retry` or an unknown code is resent, `invalid` is settled. Before pushing a partly edited note, the client pulls and keeps the server's value for every field this device did not edit. The capped full-state response is paged with `syncedAt` until `hasMore` is false, and a dirty note yields to a server copy only when that copy's `updatedAt` is strictly newer (whole-second compare). Not sent while the account is free |
| `GET /api/yourpods/annotations?since=` | ✅ | `YourPodsProClient.swift`, `ProSyncOrchestrator.swift`, `AnnotationService.swift` — delta pull; response includes `annotations`, `syncedAt` (no `synced`/`dropped` fields). Item bodies arrive flat here and nested under `annotation` on the POST response; the decoder accepts both. The `since` key is always sent, empty when there is no cursor (omitting it selects the server's cursorless paginated listing, which carries no cursor and no tombstones). The cursor is kept per sync profile, so a switched-to account pulls its own notes in full. Pages while `hasMore` is true, echoing `syncedAt` verbatim; stops on a non-advancing cursor or after 20 pages. Not sent while the account is free |

### Account Management

| Endpoint | Status | Impl File(s) |
|----------|--------|-------------|
| `POST /account/delete` | ✅ | `YourPodsProClient.swift`, `ProfileSelectionView.swift` (`EditProfileView`, typed DELETE confirmation). When the account's Ultra or Pro plan is billed by Apple, the confirmation warns that the subscription keeps renewing until it is cancelled in the App Store; the delete is never refused or delayed for it |
| `POST /account/export-data` | ✅ | `YourPodsProClient.swift`, `ProfileSelectionView.swift` (GDPR JSON export → share sheet on iPhone and iPad, save panel on the Mac via `FileExport.swift`) |
| `POST /account/change-password` | ✅ | `YourPodsProClient.swift`, `ChangePasswordView.swift` — body is **camelCase** `currentPassword`/`newPassword` |

### Sync Conflicts

Server-side conflict records are written only by the YourPods Pro server's own gPodder/Nextcloud bridge, a Pro feature. The four routes themselves sit in the Sync tier, so a Free Sync account calls `GET /sync-conflicts` on every cycle and correctly gets an empty list.

| Endpoint | Status | Impl File(s) |
|----------|--------|-------------|
| `GET /api/yourpods/sync-conflicts` | ✅ | `YourPodsProClient.swift`, `YourPodsProModels.swift`, `ProSyncOrchestrator.swift` (fetched on every sync, and for a compare-and-set divergence prompt) — `ProServerConflict` is modelled field for field on the server's response: no `id`, floating-point positions, `localPosition` and `updatedAt`, plus the server's RSS enrichment (`episodeTitle`/`podcastTitle`/`artUrl`). The `urlRewrites` array is a different shape (`oldUrl`/`newUrl`/`occurrenceCount`/`updatedAt`) and is decoded separately |
| `POST /api/yourpods/sync-conflicts/resolve` | ✅ | `YourPodsProClient.swift`, `EpisodeActionSyncService.swift` (single conflict) — a server-recorded conflict resolves with `{episodeUrl, resolution:"local"\|"server"}`, which the server revalidates and applies with a compare-and-set; `409 conflict_stale` or 404 refreshes the list and moves nothing, and after a 2xx the landed position is read back from `GET /playback/current?episodeUrl=`. A conflict detected only on the device (including the same-episode Ask prompt) sends the explicit-position body `{episodeUrl, podcastUrl, position, duration}`, camelCase via `YourPodsProClient.camelCaseEncoder()`, which the server writes as given before deleting the row. `episodeGuid` is deliberately **not** sent: the server keys on `episodeUrl`, and a stand-in GUID could overwrite a real stored one. `duration` is `nil` when unknown, never `0` — `0` is a duration every position exceeds and would re-arm the server's `position >= duration` auto-complete. The server also accepts snake_case from older app versions; camelCase is the contract |
| `POST /api/yourpods/sync-conflicts/resolve-all` | ✅ | `YourPodsProClient.swift` — camelCase `strategy` ("local"/"server"). **Unreachable: no app code calls this method** — the conflict sheet's resolve-all buttons loop the single-conflict path instead, so every episode carries its own position. Its wire format is pinned by tests but has not been exercised against a server |
| `POST /api/yourpods/sync-conflicts/resolve-url-rewrite` | ✅ | `YourPodsProClient.swift`, `PodcastManager.swift`, `SyncConflictSheet.swift`, `SyncClient.swift` — feed URL moves. Sends `{oldUrl, newUrl, accept}` camelCase and decodes `{message?, updated?}` tolerantly. The local rename is committed **only after** the server confirms, and Reject calls the endpoint too, so the server records the rejection durably. "Keep Local" also records a session-scoped suppression on `PlayerManager` so the sheet cannot re-pop mid-session even if the server call fails |

### Telemetry

| Endpoint | Status | Impl File(s) |
|----------|--------|-------------|
| `POST /api/yourpods/telemetry/playback-error` | ✅ | `YourPodsProClient.swift`, `AudioManager.swift`, `PlayerManager.swift` — fire-and-forget, never disrupts playback |

### Saved Lists

The listener's own lists of episodes, separate from Up Next. Pro only; gPodder, Nextcloud and Vault profiles never run the lists step. Play and Add to Up Next fill Up Next through the existing `/queue/sync` and `/queue/add`.

| Endpoint | Status | Impl File(s) |
|----------|--------|-------------|
| `GET /api/yourpods/lists` | ✅ | `YourPodsProClient.swift`, `SavedListSyncEngine.swift` — the index, read in every Pro sync pass before the queue push |
| `GET /api/yourpods/lists/{id}` | ✅ | `YourPodsProClient.swift`, `SavedListSyncEngine.swift` — read and merged before its changes are pushed; an unknown item kind decodes leniently and keeps its place |
| `PUT /api/yourpods/lists/{id}` | ✅ | `YourPodsProClient.swift`, `SavedListSyncEngine.swift` — a create carries `items`; a rename sends no `items` key; a retried create resends the same ids and `clientUpdatedAt` |
| `DELETE /api/yourpods/lists/{id}` | ✅ | `YourPodsProClient.swift`, `SavedListSyncEngine.swift` — a tombstone is kept until each account the list was synced with has received it |
| `POST /api/yourpods/lists/{id}/items` | ✅ | `YourPodsProClient.swift` — `atTop` (not `/queue/add`'s `addToTop`); an empty GUID goes as `episodeGuid: null` |
| `DELETE /api/yourpods/lists/{id}/items/{itemId}` | ✅ | `YourPodsProClient.swift`, `SavedListSyncEngine.swift` |
| `POST /api/yourpods/lists/{id}/order` | ✅ | `YourPodsProClient.swift`, `SavedListMerge.swift` — `itemIds` + `baseVersion`; on a `409` the server's order is taken and nothing more is pushed for that list in the pass |

### Translations

Episode translations made on the device, synced between the listener's devices. Pro only: a Sync-tier account gets the ordinary Pro `402` and sends nothing once its free verdict is known.

| Endpoint | Status | Impl File(s) |
|----------|--------|-------------|
| `GET /api/yourpods/translations?since=` | ✅ | `YourPodsProClient.swift`, `TranslationSyncCapable.swift`, `ProSyncOrchestrator.swift` — the delta, oldest first, transcripts without `cues`. The `since` key is always sent, empty for a full pull; the cursor is kept per profile and sent back exactly as the server gave it, and pages are read while `hasMore` is true. A record that does not decode is skipped and counted, never fatal to the page |
| `GET /api/yourpods/translations/episode` | ✅ | `YourPodsProClient.swift`, `ProSyncOrchestrator.swift` — this listener's live records for one episode, with `cues`; the read-back after a `stale` answer, where the server wins. `feedUrl` is always sent, `guid` and `enclosureUrl` when known |
| `POST /api/yourpods/translations/sync` | ✅ | `YourPodsProClient.swift`, `TranslationRecord.swift`, `ProSyncOrchestrator.swift` — `{items: [record]}`, **camelCase**, at most 20 items or 900 KiB, with `updatedAt` on every item; the server's own cursor field is never sent back. Dropped codes (including `translation_limit`) and a lone `413` are never retried unchanged. A Pro account without Ultra that translates a free example Ultra episode can include that episode's Ultra text with the record |

**Pro Score: 49/49 endpoints** ✅ (Firebase authentication rows not counted.) New in 26.11.0: the seven Saved Lists routes and the three translation routes. The Ultra routes and `POST /auth/sync-unlock` are tracked below and not counted here.

> **What ✅ means in the Pro tables:** the client calls the endpoint *and* its request body, query parameters and response model have been checked field by field against the server's handlers and, where the server publishes them, its request and response fixtures. It does not by itself mean every call has been exercised against a live server. One endpoint the app calls has no row yet: `POST /api/yourpods/share/create` (`ShareClient.swift`), which shares an episode, a clip or a note, never sends a private or paid feed's address, and asks for an enhanced Ultra share when the account's credits allow it; it is not counted above.

> **Free accounts:** on a YourPods account, queue sync, settings sync, groups sync, notes sync (the `/annotations` endpoints), episode favorites, saved lists and translations need Pro. None of this touches gPodder, Nextcloud (including Nextcloud Notes export) or Vault, which never need a subscription. The client treats an account as free when `/auth/session` says so or when its last settings or queue read returned 402; an unknown verdict never blocks by itself, and the verdict is scoped to one account. A 402 body is parsed as JSON (`accountTier`, `upgradeUrl`, `allowedEndpoints`). Edits made while free stay pending and push on the first Pro sync. A `403 {"error":"account pending"}` on any Pro request means the account is locked: sync stops and the client is detached, local data is untouched, and other `403`s stay generic. A Pro request answered `401` is resent once after a forced token refresh.

> **Settings payload keys:** the profile payload on `GET`/`PATCH /settings/profile` is a schemaless JSON object, and the client passes any key it does not recognise through untouched, array- and object-valued ones included. A key the listener never picked is left out rather than seeded. Keys beyond the basic playback settings:
> - `syncConflictStrategy`; `glassAppearance` (`regular` | `clear` | `highContrast` | `classic`); `completionRemainingSec` (int seconds, default 60 — how close to the end counts as finished); `trimSilence`, `volumeBoost`, `voiceBoost`, `normalizeLoudness` (booleans, also per podcast); `playlistSkipFinished` (Bool; absent or `false` means a saved list plays its finished episodes again); `translateAuto`, `translateTargetLanguage`; the automatic sleep timer (`sleepTimerAutoEnabled`, `sleepTimerAutoStartMinute`, `sleepTimerAutoEndMinute`, `sleepTimerAutoMinutes`, `sleepTimerAutoMode`, numbers sent as JSON integers); Ultra display keys such as `ultraGauge` and `ultraSponsorsCollapsed`; `ultraTranscriptSource` and `ultraChaptersSource` (also per podcast; an unpicked global is left out, and an unknown value reads as unset and is never rewritten).
> - Layout documents, each a JSON-encoded **string** (never a bare array; reads accept both): `homeSections` (which includes the `ultraAllowance` section), `navItems`, `carPlayControls` and `quickActionButtons`. An untouched layout is never pushed, and `quickActionButtons` enters the payload only after a deliberate edit of the Quick Actions row. Layouts are compared parsed, entries this build cannot model are carried verbatim, and the last device to push wins.
> - Per podcast (`/settings/profile/podcasts`): `autoHideUnplayedDays` (int, nullable: unset = global, 0 or less = off, a positive number applies even when the global switch is off), `episodeSort` (`newestFirst` | `oldestFirst` | `seasonEpisode` | `unplayedFirst`, omitted when unset), `skipForwardSec` and `skipBackwardSec` (whole seconds from 1 to 300; any other value reads as absent and is never echoed), `skipIntroSec` and `skipOutroSec`, `downloadCleanup`, the source keys above, plus the audio booleans above.

> **v1→v2 Migration Status**: Complete. All settings sync uses v2 profile-scoped endpoints exclusively; the v1 `/settings/global` and `/settings/podcasts` handlers are dead code on the iOS side.

---

## Sync Unlock

The one-time Sync Unlock is bought through the App Store. For a gPodder or Nextcloud profile it is checked on the device. For a YourPods account the purchase proof is also sent to the server, so the account can sync.

| Endpoint | Status | Impl File(s) |
|----------|--------|-------------|
| `POST /auth/sync-unlock` | ⚠️ | `YourPodsProClient.swift`, `SyncSetupConnector.swift`, `EntitlementStore.swift` — body is one **camelCase** field, `transactionJWS` or `appTransactionJWS`; a locked account can reach it. `200` carries the new `accountTier`, `409` means the unlock limit is reached, and `422` is a refusal with a reason. Anything else, including the `404` from a server that does not have the route yet, is logged and changes nothing. ⚠️ because this file has not confirmed the route against a deployed server; not counted in any score |

---

## YourPods Ultra

YourPods Ultra is an optional subscription that adds AI-made transcripts, chapters, topics and summaries for the episodes the listener chooses. Its routes are not counted in the Pro API score. A Vault, gPodder or Nextcloud profile sends none of them, and a private or paid feed never leaves the device for Ultra: the client refuses it before any request, except an unfollow, which must reach the server. Nothing is read while the account's Ultra flag is off, except the free examples described in the showcase row.

| Endpoint | Status | Impl File(s) |
|----------|--------|-------------|
| `GET /account/ultra` | ✅ | `YourPodsProClient+Ultra.swift`, `UltraAccountClient.swift`, `UltraOfferPolicy.swift`, `UltraOfferModel.swift` — what the account may buy or holds, read for the in-app purchase on iPhone, iPad and the Mac. Reads `appStoreSalesOpen`, `appStoreSandboxOk`, `appStoreSandboxProOk`, `appStoreYearlyOpen`, `proVia` and `subscription` (`status`, `renewsAt`, `cancelAtPeriodEnd`, `via`, `manageUrl`), and no other field; an absent, null or wrong-typed value reads as unknown or false, so no answer fails the decode. The server decides who has Ultra. Buy shows only when the product has loaded, both sales flags are present, the flag for this build's channel is true, `proVia` is null or `app_store`, and there is no subscription; the yearly plan also needs `appStoreYearlyOpen`. A TestFlight build sells Pro only when `appStoreSandboxProOk` is true, and the setup flow and the Pro sheet ask again right before buying. A plan billed on the web shows a "billed on the web" line instead of Buy. Billing place and Manage link are never guessed. Asked at most once a minute per account while Settings is open, once after a purchase is confirmed, and once each time the delete-account confirmation opens |
| `DELETE /account/ultra/history` | ✅ | `YourPodsProClient+Ultra.swift`, `UltraHistoryPurger.swift` — no body, no query; removes what the server holds that ties the account to Ultra episodes, for every tier. `ultraPurgedAt` is read from every `/auth/session` answer and from a foreground re-ask at most once per 10 minutes; a new time clears the local Ultra state, and queued ratings, done marks and unfollows stamped at or before it are dropped. A `5xx` means nothing was removed |
| `GET /api/yourpods/ultra/showcase` | ✅ | `YourPodsProClient+Ultra.swift`, `UltraStore.swift` — the free example podcasts, `{feeds: [{feedUrl, title}]}`, read once per `/auth/session` answer for an active YourPods account, with or without Ultra. Any failure reads as "no examples this session" and changes no verdict |
| `POST /api/yourpods/ultra/episodes` | ✅ | `YourPodsProClient+Ultra.swift`, `UltraStore.swift` — asks for Ultra results for an episode; `Retry-After` is carried in the answer |
| `GET /api/yourpods/ultra/episodes?feedUrl=` | ✅ | `YourPodsProClient+Ultra.swift`, `UltraStore.swift` — a feed's Ultra episodes. With the Ultra flag off it is asked only for a free example feed, and a refused read drops that feed from the session's examples |
| `GET /api/yourpods/ultra/episode` | ✅ | `YourPodsProClient+Ultra.swift`, `UltraModels.swift`, `UltraSponsorsSection.swift` — by `feedUrl` and `guid` and/or `enclosureUrl`; `404 not_unlocked` reads as no results and drops that episode's local Ultra state. Decodes the episode screen's optional fields, `ratingsOpen` and `feedback` while ratings are open, and `sponsors` (a sponsor with a missing or empty `name` is dropped alone) |
| `GET /api/yourpods/ultra/requests?limit=` | ✅ | `YourPodsProClient+Ultra.swift`, `UltraStore.swift`, `UltraRefreshScheduler.swift` — the account's Ultra requests, for the Ultra page and its notices; `Retry-After` is carried in the answer |
| `GET /api/yourpods/ultra/credits` | ✅ | `YourPodsProClient+Ultra.swift`, `UltraStore.swift`, `UltraRefreshScheduler.swift` — the allowance, shown as a percentage, and whether enhanced shares are available |
| `GET /api/yourpods/ultra/follows` | ✅ | `YourPodsProClient+Ultra.swift`, `UltraStore.swift`, `UltraRefreshScheduler.swift` — the podcasts set to automatic Ultra |
| `PUT /api/yourpods/ultra/follows` | ✅ | `YourPodsProClient+Ultra.swift`, `UltraFollowControl.swift` — from a library podcast's settings and the Ultra page; a podcast no longer in the library, an unsupported feed or no connection sends nothing |
| `DELETE /api/yourpods/ultra/follows?feedUrl=` | ✅ | `YourPodsProClient+Ultra.swift`, `UltraUnfollowOutbox.swift` — reads the server's `removed`. Unsubscribing from a podcast sends nothing: the server ends the follow itself when the podcast leaves the library |
| `POST /api/yourpods/ultra/clips/played` | ✅ | `YourPodsProClient+Ultra.swift`, `UltraPlayedOutbox.swift` — the done mark when a clip plays to its end: `momentId` or `topicId` by the id's prefix, and `clientUpdatedAt` as whole-second RFC 3339 (when the end was reached). Recorded first and posted second; a free example clip finished on an account without Ultra sends nothing |
| `POST /api/yourpods/ultra/feedback` | ✅ | `YourPodsProClient+Ultra.swift`, `UltraVoteOutbox.swift`, `UltraVote.swift` — a rating, **camelCase**, addressed by guid or else audio address, stamped with the tap's time; `shownLanguage` is sent per section. A thumbs-down is sent only with a non-blank reason of at most 280 characters. Votes drain from the YourPods Pro sync only; a 400, 402, 403, 404 or 409 drops the vote, and `403 ratings_closed` also hides the thumbs |
| `DELETE /api/yourpods/ultra/feedback` | ✅ | `YourPodsProClient+Ultra.swift`, `UltraVoteOutbox.swift` — the dated clear, its keys in the query string. A thumbs-down over a stored thumbs-up sends this clear at once, and the later `POST` is stamped at least one second after it |

**Ultra Score: 14/14 routes** ✅ (not part of the Pro API score)

---

## Overall Summary

| Spec | Supported | Total | Coverage |
|------|-----------|-------|----------|
| RSS 2.0 Core | 9 | 12 | 75% |
| Apple itunes: 1.x | 12 | 15 | 80% |
| Podcasting 2.0 | 11 | 27 | 41% |
| gPodder P0 (NC) | 11 | 11 | **100%** ✅ |
| gPodder P1 (Self-Hosted) | 10 | 10 | **100%** ✅ |
| gPodder P2 (full) | 5 | ~18 | ~28% |
| YourPods Pro API | 49 | 49 | **100%** ✅ |
| YourPods Ultra | 14 | 14 | **100%** ✅ |

---

## Changelog

_Per-release user-facing changes are in [RELEASE_NOTES.md](RELEASE_NOTES.md)._

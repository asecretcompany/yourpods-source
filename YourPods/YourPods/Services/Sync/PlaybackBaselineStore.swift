import Foundation
import OSLog

/// A stop (`nowPlaying: false`) this device owes the server. Kept until
/// the server has answered for it, and never aged out. A replay sends the episode, position, `completed` and stamp recorded
/// here. It is not byte-identical to the first attempt: `pushPlaybackWithCAS` derives the wire `completed` (the library
/// lookup) and the `baseVersion` again at replay time.
struct PlaybackStopEntry: Codable, Equatable, Sendable {
    /// `SettingsManager.activeProfileId` at the stop (`""` with none). Replayed only while that profile is active again: a
    /// `version` is a per-account row counter, and so is the row a stop clears.
    let owner: String
    /// Verbatim: the key an ack is mapped back by (the server echoes it).
    let episodeUrl: String
    let episodeGuid: String
    let podcastUrl: String
    let title: String
    let podcastTitle: String
    let artworkUrl: String?
    let durationSec: Double?
    /// `nil` when nothing this launch observed the episode: the position is then left off the wire.
    let positionSec: Double?
    /// What the stop site named, `nil` for nothing.
    let completed: Bool?
    /// `QueueItem.isPlayed` at the stop. `QueueItem`'s own coding leaves it out, and `pushPlaybackWithCAS` reads it.
    let isPlayed: Bool
    /// The stop's `clientUpdatedAt`, never recomputed: a replay carries the instant of the stop, not of the replay.
    let eventTime: Date

    init(owner: String, item: QueueItem, positionSec: Double?, durationSec: Double?, completed: Bool?, eventTime: Date) {
        self.owner = owner
        self.episodeUrl = item.audioUrl
        self.episodeGuid = item.id
        self.podcastUrl = item.podcastUrl
        self.title = item.title
        self.podcastTitle = item.podcastTitle
        self.artworkUrl = item.artworkUrl
        self.durationSec = durationSec
        self.positionSec = positionSec
        self.completed = completed
        self.isPlayed = item.isPlayed
        self.eventTime = eventTime
    }

    /// The episode as `pushPlaybackWithCAS` reads it. The duration travels as `durationSec`; with none, the stop sent none.
    var queueItem: QueueItem {
        var item = QueueItem(id: episodeGuid, title: title, podcastTitle: podcastTitle, audioUrl: episodeUrl,
                             artworkUrl: artworkUrl, durationSeconds: nil, podcastUrl: podcastUrl, pubDate: nil)
        item.isPlayed = isPlayed
        return item
    }
}

/// A server row this device adopted and the listener then declined: stopped, removed or cleared the episode before acting on it.
/// That stop sends nothing and keeps no stop, so nothing on the server or in the stop outbox says the
/// row was declined. Case 0 reads this to skip exactly that row until it changes. Local only: never sent.
struct DismissedAdopt: Codable, Equatable, Sendable {
    /// `PlayerManager.stopOutboxOwner` at the dismissal: the profile whose row it is.
    let owner: String
    /// Verbatim, as the stops and the baselines are keyed.
    let episodeUrl: String
    /// The row's CAS `version` (every read of a row carries it, and every write to the row
    /// moves it), which is the row's identity. `nil` for a deployment predating the field.
    let version: Int64?
    /// `clientUpdatedAt ?? updatedAt`: the identity only when a read carries no `version`.
    let rowStamp: Date?
    /// When the listener declined it, on the wall clock: the entry ages out a day later.
    let dismissedAt: Date

    init(owner: String, row: ProPlaybackState, dismissedAt: Date) {
        self.owner = owner
        self.episodeUrl = row.episodeUrl
        self.version = row.version
        self.rowStamp = row.clientUpdatedAtDate ?? row.updatedAtDate
        self.dismissedAt = dismissedAt
    }

    /// Whether `row` is the row that was declined: the same `version`, or, when either read carries none, the same stamp. A row
    /// with neither cannot be told from another one and is not it. Any change in the identity releases the dismissal. It does
    /// not say why the row changed, only that it is no longer the row the listener declined.
    func matches(_ row: ProPlaybackState) -> Bool {
        guard row.episodeUrl == episodeUrl else { return false }
        if let version, let rowVersion = row.version { return version == rowVersion }
        guard let rowStamp, let readStamp = row.clientUpdatedAtDate ?? row.updatedAtDate else { return false }
        return rowStamp == readStamp
    }
}

/// Per-episode CAS baseline persistence.
///
/// Answers exactly one question: **what `version` did this device last *agree* with the
/// server on for this episode?** That answer is what `baseVersion` carries on the next
/// push, and it is the entire basis of conflict detection.
///
/// "Agree" is narrow and load-bearing. A baseline is written on an **ack** (the server
/// committed our value and told us the resulting version) or on an **adopt** (we took the
/// server's value wholesale). It is never written on receipt of a `conflicts[]` entry:
/// that payload reports a value the server holds and we have *not* accepted, and recording
/// it would claim an agreement that does not exist — the next push would then match, the
/// write would land, and "each device keeps its own value" collapses into
/// last-write-wins churn with no error, no log line, and no failed request.
///
/// Keys are the `episodeUrl` **verbatim**, because the server echoes it back
/// byte-for-byte and it is the only key an ack can be mapped by. Normalizing it (percent
/// decoding, host case folding, dropping a query) sends the ack to a key nothing pushed,
/// leaves the real row's baseline stale, and re-conflicts it every cycle forever.
///
/// Scoped per profile for the same reason `actionMap` is: a `version` is a per-account row
/// counter, so one learned under another account is a meaningless integer that, if it
/// happens to match, authorizes a write this device never agreed to. The stops owed to the
/// server are not: every profile's share one file (`stopsFileName`), each entry tagged with its owner.
@MainActor
final class PlaybackBaselineStore {

    private let logger = Logger(subsystem: "com.yourpods", category: "sync")

    private let fileURL: URL
    private var baselines: [String: PlaybackBaseline] = [:]
    /// In memory only, and per launch: a restored item nothing has touched asserts no stamp at all, so
    /// nothing from a previous launch could be used.
    private var landedStamps: [String: Date] = [:]
    /// The stops owed to the server, keyed by owner and episode: the one stops file of every profile (`sharedStopsFileURL`) for a
    /// production store, whichever profile it was built for; beside its own baselines file for a store built from one.
    let stopsFileURL: URL
    private var stops: [String: PlaybackStopEntry] = [:]
    /// The adopts the listener declined, keyed by owner and episode: the one dismissed file of every profile
    /// (`sharedDismissedFileURL`) for a production store, beside its own baselines file for a store built from one. The stops'
    /// arrangement, for the stops' reason.
    let dismissedFileURL: URL
    private var dismissed: [String: DismissedAdopt] = [:]

    /// Profile-scoped path. The default (nil / "global") profile keeps the unsuffixed
    /// filename; named profiles get a `_<profileId>` suffix. Mirrors
    /// `EpisodeActionSyncService.actionMapFileURL(forProfile:)`.
    static func fileURL(forProfile profileId: String?) -> URL {
        let appSupport = URL.applicationSupportDirectory
        if let profileId, profileId != "global" {
            return appSupport.appendingPathComponent("playbackBaselines_\(profileId).json")
        }
        return appSupport.appendingPathComponent("playbackBaselines.json")
    }

    /// `stopsFileURL` nil keeps the stops beside `fileURL` (`<name>.stops.json`), so a store built from its own file shares
    /// nothing with another one in the same folder. `dismissedFileURL` nil does the same for the dismissed adopts
    /// (`<name>.dismissed.json`).
    init(fileURL: URL, stopsFileURL: URL? = nil, dismissedFileURL: URL? = nil) {
        self.fileURL = fileURL
        self.stopsFileURL = stopsFileURL ?? fileURL.deletingPathExtension().appendingPathExtension("stops.json")
        self.dismissedFileURL = dismissedFileURL ?? fileURL.deletingPathExtension().appendingPathExtension("dismissed.json")
        load()
        loadStops()
        loadDismissed()
    }

    convenience init(profileId: String?) {
        self.init(fileURL: Self.fileURL(forProfile: profileId), stopsFileURL: Self.sharedStopsFileURL,
                  dismissedFileURL: Self.sharedDismissedFileURL)
    }

    var count: Int { baselines.count }

    /// How many times the store has been written out. A test seam: a bulk action must write once, not once per episode.
    private(set) var persistCount = 0

    // MARK: - Reading

    /// `nil` means "never agreed on this episode" — the caller pushes the `0` sentinel and
    /// any resulting conflict is resolved by step (0), never prompted.
    func baseline(for episodeUrl: String) -> PlaybackBaseline? {
        baselines[episodeUrl]
    }

    // MARK: - Writing

    /// Record an agreement. Call on an **ack** or an **adopt** — never on a conflict.
    func recordAgreement(episodeUrl: String, version: Int64, completed: Bool) {
        // An empty key would collide across every episode whose feed carries no enclosure
        // URL, so one ack would silently authorize writes for all of them.
        guard !episodeUrl.isEmpty else {
            logger.debug("Skipped baseline for empty episodeUrl (version \(version))")
            return
        }
        baselines[episodeUrl] = PlaybackBaseline(syncedVersion: version, syncedCompleted: completed)
    }

    /// Advance the version of an **existing** baseline, keeping its `syncedCompleted`.
    ///
    /// For an ack from a push that said nothing about completion — the episode-action log,
    /// which replays gPodder-shaped `play` rows with `completed: nil`. Those writes still
    /// bump the row's `version`, so ignoring their acks leaves every baseline stale from
    /// the first progress ping onward: the next versioned push is refused, and the server
    /// persists a refusal as a conflict row. The device would raise a
    /// sheet against its own progress reporting, once per sync, for as long as it played.
    ///
    /// `syncedCompleted` is preserved rather than assumed, and the server's merge is what
    /// makes that true: an action push sends `nowPlaying` absent (→ `false`) and `completed`
    /// absent (→ `false`), so the merge's `completed` CASE lands on
    /// `GREATEST(stored, false)` — the stored flag, unchanged. Recording `false` instead
    /// would misattribute the next completion divergence in the reconciler's ladder, which
    /// is the one thing `syncedCompleted` exists to get right.
    ///
    /// **Does nothing when no baseline exists.** With no prior agreement there is no
    /// `syncedCompleted` to preserve, and inventing one is the same misattribution. The
    /// episode keeps pushing the `0` sentinel until an ack that *does* carry a flag —
    /// step (0) resolves that first conflict without ever prompting, which is exactly what
    /// it is for.
    func advanceVersion(episodeUrl: String, version: Int64) {
        guard let existing = baselines[episodeUrl] else { return }
        guard version > existing.syncedVersion else { return }
        baselines[episodeUrl] = PlaybackBaseline(
            syncedVersion: version,
            syncedCompleted: existing.syncedCompleted
        )
    }

    /// Seed — or correct — this baseline's `syncedCompleted` to
    /// the value observed immediately BEFORE a local `completed` transition (a tap on Mark
    /// Played / Mark Unplayed / relisten), so a LATER conflict's `resolveCompleted` can
    /// tell which side actually flipped the flag. Call this at the tap, before the network
    /// round-trip that might lose the push.
    ///
    /// Two cases, one fix:
    ///
    /// - **No baseline exists** (fresh install, or an episode never previously synced via
    ///   CAS). `PlaybackReconciler.resolve`'s step (0) treats a nil baseline as "never
    ///   agreed" and ORs `completed` unconditionally — the server's explicit exemption for
    ///   an unacked local transition ("wins outright") is not implemented there. Creating a
    ///   placeholder baseline at the `0` sentinel version — the SAME value
    ///   `baseVersionForPush` already sends for "no agreement" — changes nothing about the
    ///   wire, but routes the next conflict through the real `resolveCompleted` ladder
    ///   instead of the naive OR.
    /// - **A baseline already exists.** The pull path (`GET /playback/recent` →
    ///   `applyActionsForPodcast`) marks an episode played without ever calling
    ///   `recordAgreement`, so its baseline's `syncedCompleted` is frequently stale `false`
    ///   by the time a local action happens — `resolveCompleted` would then misattribute a
    ///   local un-complete to "the server changed it" and lose it the same way. Only
    ///   `syncedCompleted` is overwritten here; `syncedVersion` MUST survive untouched, or
    ///   the next ordinary push carries a stale version and gets refused for a reason that
    ///   has nothing to do with this seed.
    func seedCompleted(episodeUrl: String, preActionValue: Bool) {
        guard !episodeUrl.isEmpty else {
            logger.debug("Skipped completed-seed for empty episodeUrl")
            return
        }
        let version = baselines[episodeUrl]?.syncedVersion ?? 0
        baselines[episodeUrl] = PlaybackBaseline(syncedVersion: version, syncedCompleted: preActionValue)
        persist()
    }

    /// Remember the event time of a write the server acknowledged for `episodeUrl`, keeping the newest.
    ///
    /// Call with the very `Date` that was sent as `clientUpdatedAt`, never a copy: a later "stop" for the
    /// episode is compared with the stored row at microsecond precision, and equal is accepted while
    /// strictly older is dropped. The same `Date` through the same encoder is the same string, so the
    /// equality holds by construction; a value rounded to milliseconds or through a stored `TimeInterval`
    /// would not. (The wire format itself is millisecond RFC 3339, so the row holds the encoded value.)
    func recordLandedWrite(episodeUrl: String, stamp: Date) {
        guard !episodeUrl.isEmpty else { return }
        if let existing = landedStamps[episodeUrl], existing >= stamp { return }
        landedStamps[episodeUrl] = stamp
    }

    /// The newest stamp this device had acknowledged for `episodeUrl` this launch, if any.
    func lastLandedWrite(for episodeUrl: String) -> Date? { landedStamps[episodeUrl] }

    /// `seedCompleted` for many episodes at once (a bulk "Mark as Played"): the same seeding, one write for the lot instead of
    /// a full encode and atomic write of the whole file per episode, on the main actor.
    func seedCompleted(episodeUrls: [String], preActionValue: Bool) {
        var seeded = 0
        for episodeUrl in episodeUrls where !episodeUrl.isEmpty {
            let version = baselines[episodeUrl]?.syncedVersion ?? 0
            baselines[episodeUrl] = PlaybackBaseline(syncedVersion: version, syncedCompleted: preActionValue)
            seeded += 1
        }
        guard seeded > 0 else { return }
        persist()
    }

    // MARK: - Stops owed to the server

    /// The one stops file, for every profile, in the folder of the baselines files. The baselines stay per
    /// profile, but the stops cannot follow them: `PlayerManager.playbackBaselines` holds one profile's store at a time (it is
    /// rebuilt when the active profile changes), and a stop can be recorded for a profile other than the one whose store is
    /// held, so a stop written to a per-profile file was invisible after a relaunch with its owner active. Entries carry their owner, and
    /// `pendingStops(owner:)` and the drain read by owner.
    static let stopsFileName = "playbackBaselines.stops.json"

    /// The stops file of the production stores (`init(profileId:)`): `stopsFileName` in Application Support.
    static var sharedStopsFileURL: URL { URL.applicationSupportDirectory.appendingPathComponent(stopsFileName) }

    /// Keep `entry` until the server has answered for it, in place of any earlier stop of the same episode by the same profile.
    /// Written to disk at once: the caller is about to nil the item the stop describes.
    func recordStop(_ entry: PlaybackStopEntry) {
        guard !entry.episodeUrl.isEmpty else {
            logger.debug("Skipped a stop for an empty episodeUrl")
            return
        }
        stops[Self.stopKey(entry.episodeUrl, owner: entry.owner)] = entry
        persistStops()
    }

    /// The stops `owner` still owes the server, oldest first.
    func pendingStops(owner: String) -> [PlaybackStopEntry] {
        stops.values.filter { $0.owner == owner }.sorted { $0.eventTime < $1.eventTime }
    }

    /// The stop `owner` still owes the server for `episodeUrl`, or `nil` when none is owed. There is at most one: `recordStop`
    /// keeps the latest stop of an episode in place of the earlier. `episodeUrl` is the key verbatim, as for the baselines.
    func pendingStop(for episodeUrl: String, owner: String) -> PlaybackStopEntry? {
        stops[Self.stopKey(episodeUrl, owner: owner)]
    }

    /// The server answered for the stop stamped `stampedAt`. Removes it only if it is still the stop kept for the episode: the
    /// answer to an older stop never retires a newer one recorded while it was in flight.
    @discardableResult
    func retireStop(episodeUrl: String, owner: String, stampedAt: Date) -> Bool {
        let key = Self.stopKey(episodeUrl, owner: owner)
        guard stops[key]?.eventTime == stampedAt else { return false }
        stops.removeValue(forKey: key)
        persistStops()
        return true
    }

    /// A claim of the episode by this device landed, stamped `claimStamp`: a stop made strictly before it is obsolete. Replayed,
    /// it would be kept out by the claim and only bump the version. An equal stamp keeps the stop, which may be the later act.
    func supersedeStop(episodeUrl: String, owner: String, byClaimAt claimStamp: Date) {
        let key = Self.stopKey(episodeUrl, owner: owner)
        guard let stop = stops[key], stop.eventTime < claimStamp else { return }
        stops.removeValue(forKey: key)
        persistStops()
    }

    /// Forget every stop `owner` still owes the server: the profile is being removed, so nothing will ever drain them. Another
    /// owner's stops stay: every profile's stops share the one file, whichever profile this store was built for. The adopts it
    /// dismissed go with them (`DismissedAdopt`), by the same rule.
    func removeStops(owner: String) {
        let kept = dismissed.filter { $0.value.owner != owner }
        if kept.count != dismissed.count {
            dismissed = kept
            persistDismissed()
        }
        let owed = stops.count
        stops = stops.filter { $0.value.owner != owner }
        guard stops.count != owed else { return }
        logger.info("Dropped \(owed - self.stops.count) stops owed by a removed profile")
        persistStops()
    }

    private static func stopKey(_ episodeUrl: String, owner: String) -> String { owner + "\n" + episodeUrl }

    /// The default date coding (a `Double` of seconds) round-trips a `Date` exactly. ISO 8601 would round it to the
    /// millisecond, and the replayed stamp would no longer be the one the stop was made with. With no stop left the file goes
    /// too: `loadStops` reads a missing file as empty.
    private func persistStops() {
        guard !stops.isEmpty else {
            try? FileManager.default.removeItem(at: stopsFileURL)
            return
        }
        do {
            let data = try JSONEncoder().encode(Array(stops.values))
            try FileManager.default.createDirectory(
                at: stopsFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: stopsFileURL, options: .atomic)
        } catch {
            logger.error("Failed to persist the stops owed to the server: \(error.localizedDescription)")
        }
    }

    private func loadStops() {
        guard FileManager.default.fileExists(atPath: stopsFileURL.path) else { return }
        do {
            let entries = try JSONDecoder().decode([PlaybackStopEntry].self, from: Data(contentsOf: stopsFileURL))
            stops = Dictionary(entries.map { (Self.stopKey($0.episodeUrl, owner: $0.owner), $0) }, uniquingKeysWith: { $1 })
        } catch {
            logger.error("Failed to load the stops owed to the server, starting empty: \(error.localizedDescription)")
            stops = [:]
        }
    }

    // MARK: - Adopts the listener dismissed

    /// How long a dismissal is kept. Case 0 skips a row whose arrival time is over this old on its own
    /// (`PlayerManager.adoptServerNowPlayingIntoEmptyPlayer`), and a row is adopted before it is dismissed, so by then the
    /// dismissal has nothing left to do.
    static let dismissedAdoptMaxAge: TimeInterval = 24 * 3600

    /// The one dismissed file, for every profile, in the folder of the baselines files. Its own file, not the stops': the stops
    /// file holds only owed stops, and is deleted when none is left.
    static let dismissedFileName = "playbackBaselines.dismissed.json"

    /// The dismissed file of the production stores (`init(profileId:)`): `dismissedFileName` in Application Support.
    static var sharedDismissedFileURL: URL { URL.applicationSupportDirectory.appendingPathComponent(dismissedFileName) }

    /// Whether any dismissal is held: the push funnel asks this first, so a push with none to release reads nothing else.
    var hasDismissedAdopts: Bool { !dismissed.isEmpty }

    /// Remember that the listener declined `entry`'s row, in place of any earlier dismissal of the same episode by the same
    /// profile. Written to disk at once: a cold launch reaches Case 0 too.
    func recordDismissedAdopt(_ entry: DismissedAdopt) {
        guard !entry.episodeUrl.isEmpty else {
            logger.debug("Skipped a dismissed adopt for an empty episodeUrl")
            return
        }
        dismissed[Self.stopKey(entry.episodeUrl, owner: entry.owner)] = entry
        pruneDismissed()
        persistDismissed()
    }

    /// Whether `row` is the very row `owner` declined for its episode. Any other row of the episode, another episode and another
    /// profile's read are not.
    func isDismissed(_ row: ProPlaybackState, owner: String) -> Bool {
        dismissed[Self.stopKey(row.episodeUrl, owner: owner)]?.matches(row) ?? false
    }

    /// The listener acted on the episode here (this device claims it), so what was declined no longer stands in the way.
    func clearDismissedAdopt(episodeUrl: String, owner: String) {
        guard dismissed.removeValue(forKey: Self.stopKey(episodeUrl, owner: owner)) != nil else { return }
        persistDismissed()
    }

    private func pruneDismissed() {
        let now = Date()
        dismissed = dismissed.filter { now.timeIntervalSince($0.value.dismissedAt) <= Self.dismissedAdoptMaxAge }
    }

    /// The default date coding, as for the stops. With nothing left the file goes too: `loadDismissed` reads a missing file as
    /// empty.
    private func persistDismissed() {
        guard !dismissed.isEmpty else {
            try? FileManager.default.removeItem(at: dismissedFileURL)
            return
        }
        do {
            let data = try JSONEncoder().encode(Array(dismissed.values))
            try FileManager.default.createDirectory(
                at: dismissedFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: dismissedFileURL, options: .atomic)
        } catch {
            logger.error("Failed to persist the adopts the listener dismissed: \(error.localizedDescription)")
        }
    }

    /// A file that cannot be read starts empty: the worst that costs is one more adopt of a row the listener had declined.
    private func loadDismissed() {
        guard FileManager.default.fileExists(atPath: dismissedFileURL.path) else { return }
        do {
            let entries = try JSONDecoder().decode([DismissedAdopt].self, from: Data(contentsOf: dismissedFileURL))
            dismissed = Dictionary(entries.map { (Self.stopKey($0.episodeUrl, owner: $0.owner), $0) }, uniquingKeysWith: { $1 })
            pruneDismissed()
        } catch {
            logger.error("Failed to load the adopts the listener dismissed, starting empty: \(error.localizedDescription)")
            dismissed = [:]
        }
    }

    /// Drop every baseline — sign-out and profile switch. Versions must not outlive the
    /// account that issued them. The stops owed to the server go too, of every owner, and so do the adopts the listener
    /// dismissed (they name a row's version); to forget one profile's alone, use `removeStops(owner:)`.
    func clear() {
        baselines.removeAll()
        landedStamps.removeAll()
        persist()
        if !dismissed.isEmpty {
            dismissed.removeAll()
            persistDismissed()
        }
        guard !stops.isEmpty else { return }
        stops.removeAll()
        persistStops()
    }

    // MARK: - Persistence

    /// A baseline that only lives in memory is worse than none: the next cold start pushes
    /// `0`, the server conflicts, and step (0) resolves by legacy event-time semantics — so the
    /// feature silently degrades to what it replaced while looking correct in one session.
    func persist() {
        persistCount += 1
        do {
            let data = try JSONEncoder().encode(baselines)
            // Application Support may not exist yet on a fresh install, and an atomic write doesn't create a missing
            // parent directory. Mirrors `EpisodeActionSyncService.persistCompletionOutbox`.
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
        } catch {
            logger.error("Failed to persist playback baselines: \(error.localizedDescription)")
        }
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            baselines = try JSONDecoder().decode([String: PlaybackBaseline].self, from: data)
            logger.debug("Loaded \(self.baselines.count) playback baselines")
        } catch {
            // Degrade to legacy LWW rather than crash the sync. Every episode re-establishes
            // a baseline on its next ack.
            logger.error("Failed to load playback baselines, starting empty: \(error.localizedDescription)")
            baselines = [:]
        }
    }
}

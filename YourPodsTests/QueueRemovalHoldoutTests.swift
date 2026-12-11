import XCTest
import SwiftData
@testable import YourPods

/// The Up Next removal hold-out: the record of rows the listener
/// removed, held out of incoming queue pulls until a confirmed push carries the removal. The queue merge applies it;
/// these tests pin the record and its lifecycle.
///
/// The struct tests are pure. The PlayerManager tests drive the five recording paths, the two clear paths, a
/// relaunch and a profile switch on a real `SettingsManager` (over an isolated suite): with no settings manager
/// every owner is `""`, and a profile switch could not be told from no switch.
@MainActor
final class QueueRemovalHoldoutTests: XCTestCase {

    private let feedUrl = "https://example.com/feed.xml"
    private let momentA = "ultra-moment:3f1c0a52-0000-4000-8000-00000000000a"
    private let momentB = "ultra-moment:3f1c0a52-0000-4000-8000-00000000000b"
    private let ownerA = "holdout-profile-a"
    private let ownerB = "holdout-profile-b"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private var suiteName: String!
    private var settings: SettingsManager!

    override func setUp() async throws {
        try await super.setUp()
        clearStandardDefaults()
        suiteName = "QueueRemovalHoldoutTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let pro = ServerProfile(id: ownerA, name: "Pro A", baseUrl: "https://sync.yourpods.app", username: "a@example.com",
                                deviceId: "d", profileType: .yourpodsPro, proProfileName: "yourpodssync")
        let other = ServerProfile(id: ownerB, name: "Pro B", baseUrl: "https://sync.yourpods.app", username: "b@example.com",
                                  deviceId: "d", profileType: .yourpodsPro, proProfileName: "yourpodssync")
        defaults.set(try JSONEncoder().encode([pro, other]), forKey: "serverProfiles")
        settings = SettingsManager(defaults: defaults)
        settings.activeProfileId = ownerA
    }

    override func tearDown() async throws {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        settings = nil
        clearStandardDefaults()
        try await super.tearDown()
    }

    /// The hold-out lives in `UserDefaults.standard` (like every other queue-sync key `PlayerManager` keeps), under one key
    /// per owner. `""` is the owner of a player with no settings manager: no suite writes it any more (a hold needs an active
    /// profile), and it is cleared here only as stale-key cleanup, in case an older run left one behind.
    private func clearStandardDefaults() {
        for owner in [ownerA, ownerB, ""] {
            UserDefaults.standard.removeObject(forKey: QueueRemovalHoldout.defaultsKey(owner: owner))
        }
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Fixtures

    private func url(_ id: String) -> String { "https://example.com/\(id).mp3" }

    private func episodeRow(_ guid: String) -> QueueItem {
        QueueItem(id: guid, title: "Episode \(guid)", podcastTitle: "Podcast", audioUrl: url(guid), artworkUrl: nil,
                  durationSeconds: 3600, positionSeconds: 0, podcastUrl: feedUrl, pubDate: nil)
    }

    /// A clip row of the episode `guid`. It shares that episode's audio url.
    private func clipRow(_ id: String, of guid: String = "e1", audioOf episode: String = "e1") -> QueueItem {
        let clip = QueueClip(id: id, title: "Clip", startSec: 110, endSec: 420, parts: nil, episodeGuid: guid)!
        return QueueItem(id: clip.id, title: "Episode \(episode)", podcastTitle: "Podcast", audioUrl: url(episode),
                         artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0, podcastUrl: feedUrl, pubDate: nil,
                         queueClip: clip)
    }

    private func serverEpisode(_ guid: String?, urlOf episode: String, sortOrder: Int = 1) -> QueueSyncItem {
        QueueSyncItem(podcastUrl: feedUrl, episodeUrl: url(episode), episodeGuid: guid, sortOrder: sortOrder,
                      positionSec: 0, title: "Episode \(episode)", podcastTitle: "Podcast")
    }

    private func serverClip(_ id: String, urlOf episode: String = "e1", sortOrder: Int = 1) -> QueueSyncItem {
        QueueSyncItem(podcastUrl: feedUrl, episodeUrl: url(episode), episodeGuid: "e1", sortOrder: sortOrder,
                      positionSec: 0, title: "Clip", podcastTitle: "Podcast",
                      clip: QueueSyncClip(id: id, title: "Clip", startSec: 110, endSec: 420))
    }

    // MARK: - holds

    func test_holds_identity_table() {
        let cases: [(name: String, removed: QueueItem, row: QueueSyncItem, holds: Bool)] = [
            ("an episode entry holds the episode row with its url and no guid",
             episodeRow("e1"), serverEpisode(nil, urlOf: "e1"), true),
            ("an episode entry holds the episode row with its guid under another url",
             episodeRow("e1"), serverEpisode("e1", urlOf: "e1-moved"), true),
            ("an episode entry never holds a clip row of its url",
             episodeRow("e1"), serverClip(momentA), false),
            ("an episode entry does not hold another episode's row",
             episodeRow("e1"), serverEpisode("e2", urlOf: "e2"), false),
            ("a clip entry holds its clip row",
             clipRow(momentA), serverClip(momentA), true),
            ("a clip entry holds its clip under another url spelling",
             clipRow(momentA), serverClip(momentA, urlOf: "e1-alias"), true),
            ("a clip entry never holds its episode's row",
             clipRow(momentA), serverEpisode("e1", urlOf: "e1"), false),
            ("a clip entry does not hold another clip",
             clipRow(momentA), serverClip(momentB), false),
        ]
        for c in cases {
            var holdout = QueueRemovalHoldout()
            holdout.hold(c.removed, at: now)
            XCTAssertEqual(holdout.holds(c.row), c.holds, c.name)
        }
    }

    // MARK: - excludingHeld

    func test_excludingHeld_keepsARowTheListenerReAdded() {
        var holdout = QueueRemovalHoldout()
        for removed in [episodeRow("e1"), episodeRow("e2"), episodeRow("e4"), clipRow(momentA), clipRow(momentB)] {
            holdout.hold(removed, at: now)
        }
        let rows = [
            serverEpisode("e1", urlOf: "e1", sortOrder: 1),   // held, not live: excluded
            serverEpisode("e2", urlOf: "e2", sortOrder: 2),   // held, live by guid: kept
            serverEpisode("e3", urlOf: "e3", sortOrder: 3),   // never held: kept
            serverEpisode(nil, urlOf: "e4", sortOrder: 4),    // held, live by audio url (the row has no guid): kept
            serverClip(momentA, sortOrder: 5),                // held, live as a clip row: kept
            serverClip(momentB, sortOrder: 6),                // held; only its episode's own row is live: excluded
        ]
        let live = [episodeRow("e2"), episodeRow("e4"), clipRow(momentA), episodeRow("e1-different-guid-and-url")]

        let result = holdout.excludingHeld(rows, live: live)

        XCTAssertEqual(result.kept.map(\.sortOrder), [2, 3, 4, 5])
        XCTAssertEqual(result.held, 2)
    }

    func test_excludingHeld_aLiveEpisodeRowNeverReAddsAHeldClip_andAnEmptyHoldoutKeepsEverything() {
        var holdout = QueueRemovalHoldout()
        let rows = [serverEpisode("e1", urlOf: "e1", sortOrder: 1), serverClip(momentA, sortOrder: 2)]
        XCTAssertEqual(holdout.excludingHeld(rows, live: []).kept.count, 2, "an empty hold-out hides nothing")

        holdout.hold(clipRow(momentA), at: now)
        let result = holdout.excludingHeld(rows, live: [episodeRow("e1")])
        XCTAssertEqual(result.kept.map(\.sortOrder), [1], "the live episode row is not the held clip")
        XCTAssertEqual(result.held, 1)
    }

    // MARK: - retire

    func test_retire_table() {
        // Each row: the removed row, whether it was removed after the payload was built, whether the payload carries
        // the row, whether the push declared clips, and whether the entry retires.
        let cases: [(name: String, removed: QueueItem, afterBuild: Bool, carried: Bool, declared: Bool, retired: Bool)] = [
            ("an episode the payload omits: its tombstone settled the removal",
             episodeRow("e1"), false, false, false, true),
            ("an episode removed mid-flight is not retired by the earlier payload",
             episodeRow("e1"), true, true, false, false),
            ("a clip row an undeclared push could not remove stays held",
             clipRow(momentA), false, false, false, false),
            ("a clip row a declared push left out is retired",
             clipRow(momentA), false, false, true, true),
            ("an episode the payload carries was re-added: retired",
             episodeRow("e1"), false, true, false, true),
            ("a clip the declared payload carries was re-added: retired",
             clipRow(momentA), false, true, true, true),
            ("a clip removed mid-flight is not retired by a declared payload",
             clipRow(momentA), true, false, true, false),
        ]
        for c in cases {
            var holdout = QueueRemovalHoldout()
            holdout.hold(c.removed, at: now)
            let sequence = holdout.lastSequence
            let builtAt = c.afterBuild ? sequence - 1 : sequence
            let carriedRow = c.removed.isClipRow ? serverClip(momentA) : serverEpisode("e1", urlOf: "e1")
            let payload = c.carried ? [carriedRow] : [serverEpisode("other", urlOf: "other")]

            let retired = holdout.retire(afterConfirmedPush: payload, builtAt: builtAt, declared: c.declared)

            XCTAssertEqual(retired, c.retired ? 1 : 0, c.name)
            XCTAssertEqual(holdout.isEmpty, c.retired, c.name)
        }
    }

    func test_EDGE_retire_retiresPerEntry_andKeepsTheSequence() {
        var holdout = QueueRemovalHoldout()
        holdout.hold(episodeRow("e1"), at: now)       // sequence 1
        holdout.hold(episodeRow("e2"), at: now)       // sequence 2: removed after a payload built at 1

        let retired = holdout.retire(afterConfirmedPush: [], builtAt: 1, declared: false)

        XCTAssertEqual(retired, 1)
        XCTAssertEqual(holdout.entries.map(\.episodeGuid), ["e2"])
        XCTAssertEqual(holdout.lastSequence, 2, "a push built at 2 must still compare against later holds")
    }

    // MARK: - hold, dropExpired

    func test_hold_upsertsByIdentity_withANewSequence() {
        var holdout = QueueRemovalHoldout()
        holdout.hold(episodeRow("e1"), at: now)
        holdout.hold(clipRow(momentA), at: now)
        holdout.hold(episodeRow("e1"), at: now.addingTimeInterval(60))
        holdout.hold(clipRow(momentA, audioOf: "e1-alias"), at: now.addingTimeInterval(120))

        XCTAssertEqual(holdout.entries.count, 2, "one entry per row identity")
        let episode = holdout.entries.first { $0.clipId == nil }
        let clip = holdout.entries.first { $0.clipId == momentA }
        XCTAssertEqual(episode?.sequence, 3)
        XCTAssertEqual(episode?.removedAt, now.addingTimeInterval(60))
        XCTAssertEqual(clip?.sequence, 4)
        XCTAssertEqual(clip?.episodeUrl, url("e1-alias"), "the newest spelling is the one recorded")
        XCTAssertEqual(holdout.lastSequence, 4)
    }

    func test_hold_recordsTheRowsIdentity() {
        var holdout = QueueRemovalHoldout()
        holdout.hold(episodeRow("e1"), at: now)
        holdout.hold(clipRow(momentA), at: now)

        XCTAssertEqual(holdout.entries.map(\.episodeUrl), [url("e1"), url("e1")])
        XCTAssertEqual(holdout.entries.map(\.episodeGuid), ["e1", nil], "a clip entry carries no guid")
        XCTAssertEqual(holdout.entries.map(\.clipId), [nil, momentA], "an episode entry carries no clip id")
    }

    func test_dropExpired_dropsEntriesOlderThanMaxAge() {
        var holdout = QueueRemovalHoldout()
        holdout.hold(episodeRow("old"), at: now.addingTimeInterval(-QueueRemovalHoldout.maxAge - 1))
        holdout.hold(episodeRow("edge"), at: now.addingTimeInterval(-QueueRemovalHoldout.maxAge))
        holdout.hold(episodeRow("fresh"), at: now.addingTimeInterval(-60))

        XCTAssertEqual(holdout.dropExpired(now: now), 1)
        XCTAssertEqual(holdout.entries.map(\.episodeGuid), ["edge", "fresh"], "exactly maxAge is not yet older than it")
        XCTAssertEqual(holdout.lastSequence, 3)
        XCTAssertEqual(holdout.dropExpired(now: now), 0)
        XCTAssertEqual(QueueRemovalHoldout.maxAge, 24 * 3600)
    }

    // MARK: - load, save, clear

    func test_loadSave_roundTrips_andAnotherOwnerLoadsEmpty() {
        let suite = "QueueRemovalHoldoutTests.defaults.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var holdout = QueueRemovalHoldout()
        holdout.hold(episodeRow("e1"), at: now)
        holdout.hold(clipRow(momentA), at: now)
        XCTAssertEqual(holdout.entries.count, 2, "precondition: there is something to round-trip")

        holdout.save(owner: ownerA, to: defaults)
        XCTAssertNotNil(defaults.object(forKey: QueueRemovalHoldout.defaultsKey(owner: ownerA)))

        XCTAssertEqual(QueueRemovalHoldout.load(owner: ownerA, from: defaults), holdout)
        XCTAssertTrue(QueueRemovalHoldout.load(owner: ownerB, from: defaults).isEmpty, "each profile has its own key")
        XCTAssertNil(defaults.object(forKey: QueueRemovalHoldout.defaultsKey(owner: ownerB)))
        XCTAssertEqual(QueueRemovalHoldout.defaultsKey(owner: ownerA), "proQueueRemovalHoldoutV1.\(ownerA)")

        // An undecodable value reads as empty.
        defaults.set(Data("not json".utf8), forKey: QueueRemovalHoldout.defaultsKey(owner: ownerB))
        XCTAssertTrue(QueueRemovalHoldout.load(owner: ownerB, from: defaults).isEmpty)

        // Saving an emptied hold-out removes the key; so does clear.
        holdout.retire(afterConfirmedPush: [], builtAt: holdout.lastSequence, declared: true)
        XCTAssertTrue(holdout.isEmpty)
        holdout.save(owner: ownerA, to: defaults)
        XCTAssertNil(defaults.object(forKey: QueueRemovalHoldout.defaultsKey(owner: ownerA)))

        var again = QueueRemovalHoldout()
        again.hold(episodeRow("e9"), at: now)
        again.save(owner: ownerA, to: defaults)
        QueueRemovalHoldout.clear(owner: ownerA, from: defaults)
        XCTAssertNil(defaults.object(forKey: QueueRemovalHoldout.defaultsKey(owner: ownerA)))
    }

    // MARK: - PlayerManager fixtures

    private struct World {
        let audio: AudioManager
        let player: PlayerManager
    }

    /// A player over the isolated settings manager. With a client, the launch pull `setSyncClient` starts is drained
    /// first, so it cannot rewrite the queue a test then builds.
    private func makeWorld(client: (any SyncClient)? = nil) async throws -> World {
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio)
        player.settingsManager = settings
        if let client {
            player.setSyncClient(client, deviceId: "holdout-device")
            await player.playbackSyncTask?.value
        }
        return World(audio: audio, player: player)
    }

    private struct Held: Hashable {
        let url: String
        let guid: String?
        let clipId: String?
    }

    private func held(_ player: PlayerManager) -> Set<Held> {
        Set(player.queueRemovalHoldout.entries.map { Held(url: $0.episodeUrl, guid: $0.episodeGuid, clipId: $0.clipId) })
    }

    private func storedKeyExists(_ owner: String) -> Bool {
        UserDefaults.standard.object(forKey: QueueRemovalHoldout.defaultsKey(owner: owner)) != nil
    }

    private func storedHeld(_ owner: String) -> Set<Held> {
        Set(QueueRemovalHoldout.load(owner: owner, from: .standard).entries
            .map { Held(url: $0.episodeUrl, guid: $0.episodeGuid, clipId: $0.clipId) })
    }

    // MARK: - The five recording paths

    func test_eachRemovalPath_holdsItsRows() async throws {
        let e1 = episodeRow("e1"), e2 = episodeRow("e2"), current = episodeRow("current")
        let clip = clipRow(momentA)
        let segment = QueueItem(id: "playback-segment:s1", title: "A moment", podcastTitle: "Podcast",
                                audioUrl: url("segment-episode"), artworkUrl: nil, durationSeconds: 3600,
                                positionSeconds: 10, podcastUrl: feedUrl, pubDate: nil, startSec: 10, endSec: 70)
        let heldE1 = Held(url: url("e1"), guid: "e1", clipId: nil)
        let heldE2 = Held(url: url("e2"), guid: "e2", clipId: nil)
        let heldClip = Held(url: url("e1"), guid: nil, clipId: momentA)
        let heldCurrent = Held(url: url("current"), guid: "current", clipId: nil)

        let cases: [(name: String, queue: [QueueItem], current: QueueItem?, act: (PlayerManager) -> Void, expected: Set<Held>)] = [
            ("removeFromQueue(episode)", [e1, e2], nil, { $0.removeFromQueue(e1) }, [heldE1]),
            ("removeFromQueue(clip row) routes to the clip route", [e1, clip], nil, { $0.removeFromQueue(clip) }, [heldClip]),
            ("removeClipRow", [e1, clip], nil, { $0.removeClipRow(clip) }, [heldClip]),
            ("markClipRowDone", [e1, clip], nil, { $0.markClipRowDone(clip) }, [heldClip]),
            ("dropRowLocally", [e1, clip], nil, { $0.dropRowLocally(clip) }, [heldClip]),
            ("markQueuedEpisodeAsPlayed", [e1, e2], nil, { $0.markQueuedEpisodeAsPlayed(e2) }, [heldE2]),
            ("removeCurrentEpisodeFromQueue holds the playing episode", [e1], current,
             { $0.removeCurrentEpisodeFromQueue() }, [heldCurrent]),
            ("removeCurrentEpisodeFromQueue while a playlist moment plays holds nothing", [e1], segment,
             { $0.removeCurrentEpisodeFromQueue() }, []),
            ("clearAllQueue, 2 episodes and 1 clip, no current item", [e1, e2, clip], nil,
             { $0.clearAllQueue() }, [heldE1, heldE2, heldClip]),
            ("clearAllQueue, 2 episodes, 1 clip and a current episode", [e1, e2, clip], current,
             { $0.clearAllQueue() }, [heldE1, heldE2, heldClip, heldCurrent]),
            ("clearAllQueue while a playlist plays: Up Next rows only", [e1, e2, clip], segment,
             { $0.clearAllQueue() }, [heldE1, heldE2, heldClip]),
            // The "Clear Up Next" button: Up Next rows only, never the playing episode.
            ("clearUpNext, 2 episodes, 1 clip and a current episode", [e1, e2, clip], current,
             { $0.clearUpNext() }, [heldE1, heldE2, heldClip]),
            ("clearUpNext, no current item", [e1, e2, clip], nil, { $0.clearUpNext() }, [heldE1, heldE2, heldClip]),
        ]
        for c in cases {
            clearStandardDefaults()
            let w = try await makeWorld()
            w.audio.replaceQueue(c.queue)
            if let item = c.current { w.audio.currentItem = item }

            c.act(w.player)

            XCTAssertEqual(held(w.player), c.expected, c.name)
            XCTAssertEqual(storedHeld(ownerA), c.expected, "\(c.name): saved under the active profile's key")
            XCTAssertFalse(held(w.player).contains { $0.url == url("segment-episode") }, "\(c.name): a segment is never held")
        }
    }

    func test_removal_isRecordedOnEveryProfile_whateverTheClientCanDo() async throws {
        // Vault (no client) is the table above. A client whose queue writes are blocked records too: a paused or free
        // profile resumes with a full sync, and nothing reads the hold-out there until it does.
        let w = try await makeWorld(client: HoldoutSpyClient())
        settings.recordProVerdict(isPro: false, account: nil)
        XCTAssertTrue(w.player.queueWritesBlocked, "precondition: this account's queue writes are blocked")
        let e1 = episodeRow("e1")
        w.audio.replaceQueue([e1])

        w.player.removeFromQueue(e1)

        XCTAssertEqual(held(w.player), [Held(url: url("e1"), guid: "e1", clipId: nil)])
    }

    func test_clearUpNext_emptiesUpNext_andKeepsTheCurrentEpisode() async throws {
        let w = try await makeWorld()
        w.audio.replaceQueue([episodeRow("e1"), episodeRow("e2")])
        w.audio.currentItem = episodeRow("current")

        w.player.clearUpNext()

        XCTAssertTrue(w.audio.queue.isEmpty)
        XCTAssertEqual(w.audio.currentItem?.id, "current", "Clear Up Next does not touch the playing episode")
    }

    func test_clearAllQueue_holdsEachEpisodeOnce_withConsecutiveSequences() async throws {
        let w = try await makeWorld()
        w.audio.replaceQueue([episodeRow("e1"), episodeRow("e2")])

        w.player.clearAllQueue()

        XCTAssertEqual(w.player.queueRemovalHoldout.entries.map(\.sequence), [1, 2])
        XCTAssertEqual(w.player.queueRemovalHoldout.lastSequence, 2)
    }

    // MARK: - What must not hold

    func test_syncDrivenRemovals_holdNothing() async throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let podcast = Podcast(url: feedUrl, title: "Show")
        context.insert(podcast)
        let finished = Episode(guid: "finished", title: "Finished", audioUrl: url("finished"), pubDate: Date(),
                               durationSeconds: 3600, podcast: podcast)
        let unplayed = Episode(guid: "unplayed", title: "Unplayed", audioUrl: url("unplayed"), pubDate: Date(),
                               durationSeconds: 3600, podcast: podcast)
        context.insert(finished)
        context.insert(unplayed)
        finished.markPlayedIfNeeded()
        try context.save()
        let podcastManager = PodcastManager(modelContext: context)
        podcastManager.settingsManager = settings

        let w = try await makeWorld()
        w.player.podcastManager = podcastManager

        // Positive control: a listener removal is recorded, and it is the only thing that ever is.
        let control = episodeRow("control")
        w.audio.replaceQueue([control])
        let removed = await w.player.removeFromQueue(control).value
        XCTAssertTrue(removed)
        let recorded = w.player.queueRemovalHoldout.entries
        XCTAssertEqual(recorded.count, 1, "precondition: the listener's removal is held")

        // A finished episode pruned by a pull.
        let finishedRow = try XCTUnwrap(QueueItem.from(episode: finished))
        let unplayedRow = try XCTUnwrap(QueueItem.from(episode: unplayed))
        w.audio.replaceQueue([finishedRow, unplayedRow, clipRow(momentA)])
        w.player.pruneFinishedFromUpNext()
        XCTAssertEqual(w.audio.queue.map(\.id), ["unplayed", momentA], "positive control: the finished episode left Up Next")

        // Clip rows dropped because Ultra went off.
        w.player.dropClipRowsLocally()
        XCTAssertEqual(w.audio.queue.map(\.id), ["unplayed"], "positive control: the clip row left Up Next")

        // A queue adopted from the server.
        w.audio.replaceQueue([episodeRow("adopted")])
        XCTAssertEqual(w.audio.queue.map(\.id), ["adopted"], "positive control: the adopt replaced Up Next")

        XCTAssertEqual(w.player.queueRemovalHoldout.entries, recorded, "none of the sync-driven removals held a row")
    }

    // MARK: - Clearing

    func test_signOutAndLosingPro_clearTheHoldout() async throws {
        let cases: [(name: String, act: (PlayerManager) -> Void)] = [
            ("sign-out: setSyncClient(nil)", { $0.setSyncClient(nil, deviceId: "holdout-device") }),
            ("losing Pro: recordQueueEntitlement(isPro: false)", { $0.recordQueueEntitlement(isPro: false) }),
        ]
        for c in cases {
            clearStandardDefaults()
            let w = try await makeWorld(client: HoldoutSpyClient())
            let e1 = episodeRow("e1")
            w.audio.replaceQueue([e1])
            w.player.removeFromQueue(e1)
            XCTAssertFalse(w.player.queueRemovalHoldout.isEmpty, "\(c.name): precondition, a row is held")
            XCTAssertTrue(storedKeyExists(ownerA), "\(c.name): precondition, the key is written")

            c.act(w.player)
            await w.player.playbackSyncTask?.value

            XCTAssertTrue(w.player.queueRemovalHoldout.isEmpty, c.name)
            XCTAssertFalse(storedKeyExists(ownerA), "\(c.name): the key is gone")
        }
    }

    func test_signOutAfterARelaunch_clearsTheKeyBeforeAnythingReadIt() async throws {
        let first = try await makeWorld()
        let e1 = episodeRow("e1")
        first.audio.replaceQueue([e1])
        first.player.removeFromQueue(e1)
        XCTAssertTrue(storedKeyExists(ownerA), "precondition: the key is written")

        let relaunched = try await makeWorld()
        relaunched.player.setSyncClient(nil, deviceId: "holdout-device")

        XCTAssertFalse(storedKeyExists(ownerA), "the active profile's key goes though this process never loaded it")
        XCTAssertTrue(relaunched.player.queueRemovalHoldout.isEmpty)
    }

    func test_pausingAResigningAndRegainingPro_keepTheHoldout() async throws {
        let client = HoldoutSpyClient()
        let w = try await makeWorld(client: client)
        let e1 = episodeRow("e1")
        w.audio.replaceQueue([e1])
        w.player.removeFromQueue(e1)
        let expected = held(w.player)
        XCTAssertEqual(expected.count, 1, "precondition: a row is held")

        w.player.suspendSyncClient(deviceId: "holdout-device")
        XCTAssertEqual(held(w.player), expected, "a paused account resumes with a full sync: the hold stays")

        w.player.recordQueueEntitlement(isPro: true)
        XCTAssertEqual(held(w.player), expected, "gaining Pro does not forget it")

        w.player.setSyncClient(client, deviceId: "holdout-device")
        await w.player.playbackSyncTask?.value
        XCTAssertEqual(held(w.player), expected, "the same profile's client coming back does not forget it")
        XCTAssertEqual(storedHeld(ownerA), expected)
    }

    // MARK: - Lifecycle

    func test_aHoldoutSurvivesARelaunch_forTheSameProfile() async throws {
        let first = try await makeWorld()
        let e1 = episodeRow("e1"), clip = clipRow(momentA)
        first.audio.replaceQueue([e1, clip])
        first.player.removeFromQueue(e1)
        first.player.removeClipRow(clip)
        let before = first.player.queueRemovalHoldout.entries
        XCTAssertEqual(before.count, 2, "precondition: two rows are held")

        let relaunched = try await makeWorld()

        XCTAssertEqual(relaunched.player.queueRemovalHoldout.entries, before)
    }

    func test_reload_dropsExpiredEntries_andClearsTheKeyWhenNothingIsLeft() async throws {
        var stale = QueueRemovalHoldout()
        stale.hold(episodeRow("old"), at: Date().addingTimeInterval(-QueueRemovalHoldout.maxAge - 3600))
        stale.save(owner: ownerA, to: .standard)
        XCTAssertTrue(storedKeyExists(ownerA), "precondition: the stale hold-out is stored")

        let w = try await makeWorld()

        XCTAssertTrue(w.player.queueRemovalHoldout.isEmpty)
        XCTAssertFalse(storedKeyExists(ownerA), "an aged-out hold-out does not linger in defaults")
    }

    func test_aProfileSwitch_neitherCarriesNorLosesAHoldout() async throws {
        let w = try await makeWorld(client: HoldoutSpyClient())
        let e2 = episodeRow("e2"), e3 = episodeRow("e3")
        let heldE2 = Held(url: url("e2"), guid: "e2", clipId: nil)
        let heldE3 = Held(url: url("e3"), guid: "e3", clipId: nil)
        w.audio.replaceQueue([e2, e3])

        // Profile A removes e2.
        w.player.removeFromQueue(e2)
        XCTAssertEqual(held(w.player), [heldE2], "precondition: A holds e2")

        // The switch `activateProfile` makes: a new active profile and a new client, never through nil.
        settings.activeProfileId = ownerB
        w.player.setSyncClient(HoldoutSpyClient(), deviceId: "holdout-device")
        await w.player.playbackSyncTask?.value
        w.audio.replaceQueue([e3])
        XCTAssertTrue(w.player.queueRemovalHoldout.isEmpty, "A's holds do not apply to B's pulls")
        XCTAssertEqual(storedHeld(ownerA), [heldE2], "A's key is untouched by the switch")

        // Profile B removes e3.
        w.player.removeFromQueue(e3)
        XCTAssertEqual(held(w.player), [heldE3])
        XCTAssertEqual(storedHeld(ownerB), [heldE3], "B's removal is saved under B")
        XCTAssertEqual(storedHeld(ownerA), [heldE2], "and never under A")

        // Back to A.
        settings.activeProfileId = ownerA
        XCTAssertEqual(held(w.player), [heldE2], "A's hold-out comes back, without B's row")
    }

    func test_losingProOrSigningOut_afterADirectProfileSwitch_clearsTheActiveProfilesKey_notTheLoadedOne() async throws {
        let cases: [(name: String, act: (PlayerManager) -> Void)] = [
            ("recordQueueEntitlement(isPro: false), the queue-read 402 path's clear", { $0.recordQueueEntitlement(isPro: false) }),
            ("setSyncClient(nil)", { $0.setSyncClient(nil, deviceId: "holdout-device") }),
        ]
        for c in cases {
            clearStandardDefaults()
            settings.activeProfileId = ownerA
            let w = try await makeWorld(client: HoldoutSpyClient())
            let e2 = episodeRow("e2"), e3 = episodeRow("e3")
            let heldE2 = Held(url: url("e2"), guid: "e2", clipId: nil)
            w.audio.replaceQueue([e2, e3])
            w.player.removeFromQueue(e2)
            XCTAssertEqual(held(w.player), [heldE2], "\(c.name): precondition, A holds e2")

            // B already holds a row from an earlier session. Nothing has read B's hold-out yet, so the cache still names A
            // after the switch `activateProfile` makes: a new active profile and client, never through nil.
            var earlier = QueueRemovalHoldout()
            earlier.hold(e3, at: Date())
            earlier.save(owner: ownerB, to: .standard)
            settings.activeProfileId = ownerB
            w.player.setSyncClient(HoldoutSpyClient(), deviceId: "holdout-device")
            await w.player.playbackSyncTask?.value
            XCTAssertTrue(storedKeyExists(ownerB), "\(c.name): precondition, B holds e3")

            c.act(w.player)
            await w.player.playbackSyncTask?.value

            XCTAssertEqual(storedHeld(ownerA), [heldE2], "\(c.name): A's key is not the active profile's, so it stays")
            XCTAssertFalse(storedKeyExists(ownerB), "\(c.name): B's key is the one cleared")
            XCTAssertTrue(w.player.queueRemovalHoldout.isEmpty, c.name)
        }
    }

    func test_withNoActiveProfile_aRemovalHoldsNothing_andWritesNothing() async throws {
        // A player with no settings manager, and one whose settings have no active profile: the owner is "" for both. Pro queue
        // sync needs a `.yourpodsPro` profile id, so nothing reads that owner.
        let emptyKey = QueueRemovalHoldout.defaultsKey(owner: "")
        let cases: [(name: String, prepare: (PlayerManager) -> Void)] = [
            ("no settings manager", { $0.settingsManager = nil }),
            ("no active profile id", { _ in self.settings.activeProfileId = nil }),
        ]
        for c in cases {
            clearStandardDefaults()
            settings.activeProfileId = ownerA
            let w = try await makeWorld()
            c.prepare(w.player)
            let e1 = episodeRow("e1"), e2 = episodeRow("e2")
            w.audio.replaceQueue([e1, e2, clipRow(momentA)])

            w.player.removeFromQueue(e1)
            w.player.clearAllQueue()

            XCTAssertNil(UserDefaults.standard.object(forKey: emptyKey), "\(c.name): nothing is written under owner \"\"")
            XCTAssertTrue(w.player.queueRemovalHoldout.isEmpty, "\(c.name): nothing is held")
            XCTAssertEqual(w.audio.queue.count, 0, "\(c.name): positive control, the removals ran")
        }

        // Positive control: the same removals under an active profile are held.
        clearStandardDefaults()
        settings.activeProfileId = ownerA
        let w = try await makeWorld()
        w.audio.replaceQueue([episodeRow("e1")])
        w.player.removeFromQueue(episodeRow("e1"))
        XCTAssertEqual(w.player.queueRemovalHoldout.entries.count, 1)
    }

    func test_clearProfileData_removesTheDeletedProfilesHoldout_andOnlyThatOne() throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcastManager = PodcastManager(modelContext: container.mainContext)
        for owner in [ownerA, ownerB] {
            var holdout = QueueRemovalHoldout()
            holdout.hold(episodeRow("e1"), at: Date())
            holdout.save(owner: owner, to: .standard)
        }
        XCTAssertTrue(storedKeyExists(ownerA) && storedKeyExists(ownerB), "precondition: both profiles hold a row")

        podcastManager.clearProfileData(profileId: ownerB)

        XCTAssertFalse(storedKeyExists(ownerB), "the deleted profile's key would otherwise never be loaded, so never aged out")
        XCTAssertTrue(storedKeyExists(ownerA), "another profile's key stays")
    }

    // MARK: - clearProfileData and the stops a profile still owed

    private func makePodcastManager() throws -> PodcastManager {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return PodcastManager(modelContext: container.mainContext)
    }

    /// A stop is tagged with its owner, so a replay can never reach another profile's server. But nothing ever retires one
    /// whose profile is gone: it sits in the stops file, and answers a profile later created with the same id. Removing the
    /// profile takes its stops with it, as it does every other per-profile store, and leaves other profiles' stops alone.
    func test_clearProfileData_dropsTheProfilesQueuedStops_andKeepsOtherProfiles() async throws {
        let podcastManager = try makePodcastManager()
        let w = try await makeWorld()
        podcastManager.playerManager = w.player
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("holdout-stops-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let baselinesFile = directory.appendingPathComponent("playbackBaselines.json")
        w.player.playbackBaselines = PlaybackBaselineStore(fileURL: baselinesFile)
        let kept = PlaybackStopEntry.fixture(owner: ownerA, url: url("a-1"), at: now)
        w.player.playbackBaselines.recordStop(kept)
        w.player.playbackBaselines.recordStop(.fixture(owner: ownerB, url: url("b-1"), at: now))
        w.player.playbackBaselines.recordStop(.fixture(owner: ownerB, url: url("b-2"), at: now.addingTimeInterval(1)))

        podcastManager.clearProfileData(profileId: ownerB)

        XCTAssertEqual(w.player.playbackBaselines.pendingStops(owner: ownerB), [], "the removed profile owes its server nothing now")
        XCTAssertEqual(w.player.playbackBaselines.pendingStops(owner: ownerA), [kept], "another profile's stop is still owed")
        let reloaded = PlaybackBaselineStore(fileURL: baselinesFile)
        XCTAssertEqual(reloaded.pendingStops(owner: ownerB), [], "and the removal is on disk")
        XCTAssertEqual(reloaded.pendingStops(owner: ownerA), [kept])
    }

    /// Every profile's stops share one file, so removing a profile drops its stops wherever they were
    /// recorded. Here the removed profile's stop was recorded in a launch whose store was built for P1, beside P1's own stop,
    /// and the profile is removed in a later launch whose store was built for a third profile. The removed profile's stop
    /// leaves the file and P1's is still owed. With a stops file per profile, the stop stayed stranded in P1's file.
    func test_clearProfileData_dropsTheRemovedProfilesStops_whicheverProfilesStoreRecordedThem() async throws {
        let podcastManager = try makePodcastManager()
        let w = try await makeWorld()
        podcastManager.playerManager = w.player
        let p1 = "holdout-p1-\(UUID().uuidString)"
        let removed = "holdout-removed-\(UUID().uuidString)"
        let third = "holdout-third-\(UUID().uuidString)"
        let launchForP1 = PlaybackBaselineStore(profileId: p1)
        defer { for owner in [p1, removed] { PlaybackBaselineStore(profileId: p1).removeStops(owner: owner) } }
        let kept = PlaybackStopEntry.fixture(owner: p1, url: url("p1-1"), at: now)
        launchForP1.recordStop(kept)
        launchForP1.recordStop(.fixture(owner: removed, url: url("r-1"), at: now))
        w.player.playbackBaselines = PlaybackBaselineStore(profileId: third)   // a later launch, another profile active

        podcastManager.clearProfileData(profileId: removed)

        let reloaded = PlaybackBaselineStore(profileId: p1)
        XCTAssertEqual(reloaded.pendingStops(owner: removed), [],
                       "the removed profile's stop is gone, though another profile's store recorded it")
        XCTAssertEqual(reloaded.pendingStops(owner: p1), [kept], "another profile's stop is still owed")
    }

    /// EDGE: the player's store can be built for the removed profile while the stops file it holds also holds another profile's
    /// stops (every profile's stops share one file, and a switch does not swap the store). Only the removed profile's stops leave
    /// it.
    func test_EDGE_clearProfileData_keepsTheStopsFileThePlayerIsHolding_whenItHoldsAnotherProfilesStops() async throws {
        let podcastManager = try makePodcastManager()
        let w = try await makeWorld()
        podcastManager.playerManager = w.player
        let removed = "holdout-removed-\(UUID().uuidString)"
        let stopsFile = PlaybackBaselineStore.sharedStopsFileURL
        // The one stops file also holds what earlier tests' players left under `ownerA`: start from none.
        try? FileManager.default.removeItem(at: stopsFile)
        defer { try? FileManager.default.removeItem(at: stopsFile) }
        w.player.playbackBaselines = PlaybackBaselineStore(profileId: removed)
        let kept = PlaybackStopEntry.fixture(owner: ownerA, url: url("a-1"), at: now)
        w.player.playbackBaselines.recordStop(kept)
        w.player.playbackBaselines.recordStop(.fixture(owner: removed, url: url("r-1"), at: now))

        podcastManager.clearProfileData(profileId: removed)

        XCTAssertEqual(w.player.playbackBaselines.pendingStops(owner: removed), [])
        XCTAssertEqual(PlaybackBaselineStore(profileId: removed).pendingStops(owner: ownerA), [kept],
                       "the other profile's stop is still owed after a relaunch")
    }
}

// MARK: - Recording client

private actor HoldoutSpyClient: SyncClient {
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: items, droppedItems: [])
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

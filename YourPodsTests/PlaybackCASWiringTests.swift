/// Compare-and-set wiring — the push path actually sends a baseline and reads the answer.
///
/// `PlaybackReconciler` and `PlaybackSyncCoordinator` are both fully tested in isolation
/// and both were, until this commit, connected to nothing: every push site sent
/// `baseVersion: nil` (legacy last-write-wins) and the `/playback/sync` response was
/// discarded. The server's Channel B — which persists a sheet-worthy divergence so the
/// conflict UI can appear at all — is inert until a client sends a baseline, so "all the
/// unit tests pass" was true while the feature did nothing end to end.
///
/// These tests drive the real `PlayerManager` push method against a mock `SyncClient` and
/// assert on what went **out on the wire** and what changed **in the store** — the two
/// places the previous green suite could not see.
import XCTest
import SwiftData
@testable import YourPods

@MainActor
final class PlaybackCASWiringTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var podcastManager: PodcastManager!
    private var settingsManager: SettingsManager!
    private var tempDir: URL!
    private var store: PlaybackBaselineStore!

    private let epUrl = "https://cdn.example.com/ep1.mp3"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        // This class builds a `PlayerManager` (which restores the persisted current item)
        // and sets `currentItem` directly, so it is both a reader and a potential writer.
        clearAudioPersistenceDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext

        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        podcastManager = PodcastManager(modelContext: context)
        settingsManager = SettingsManager()
        playerManager.podcastManager = podcastManager
        playerManager.settingsManager = settingsManager

        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cas-wiring-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = PlaybackBaselineStore(fileURL: tempDir.appendingPathComponent("baselines.json"))
        playerManager.playbackBaselines = store
    }

    override func tearDown() async throws {
        clearTestDefaults()
        clearAudioPersistenceDefaults()
        try? FileManager.default.removeItem(at: tempDir)
        store = nil
        tempDir = nil
        settingsManager = nil
        podcastManager = nil
        playerManager = nil
        audioManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId", "syncConflictStrategy"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Helpers

    private func makeItem(url: String? = nil, position: Int = 828, isPlayed: Bool = false) -> QueueItem {
        var item = QueueItem(
            id: "guid-1",
            title: "Episode One",
            podcastTitle: "Test Pod",
            audioUrl: url ?? epUrl,
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: position,
            podcastUrl: "https://example.com/feed.xml",
            pubDate: nil
        )
        item.isPlayed = isPlayed
        return item
    }

    private func push(
        item: QueueItem,
        client: CASMockSyncClient,
        nowPlaying: Bool = false,
        completed: Bool? = nil,
        attempt: Int = 1
    ) async {
        await playerManager.pushPlaybackWithCAS(
            item: item,
            positionSec: Double(item.positionSeconds),
            nowPlaying: nowPlaying,
            completed: completed,
            client: client,
            eventTime: Date(timeIntervalSince1970: 1_700_000_000),
            attempt: attempt
        )
    }

    // MARK: - baseVersion goes out

    func test_push_carriesTheStoredBaselineAsBaseVersion() async {
        store.recordAgreement(episodeUrl: epUrl, version: 42, completed: false)
        let client = CASMockSyncClient()

        await push(item: makeItem(), client: client)

        let sent = await client.pushes
        XCTAssertEqual(sent.first?.baseVersion, 42)
    }

    /// `0` means "I believe no row exists" and conflicts; an **omitted** `baseVersion` is
    /// the legacy last-write-wins path. Sending `nil` here is what made every previous
    /// build silently opt out of the compare-and-set — the bug this exists to fix.
    func test_push_withNoBaseline_sendsTheZeroSentinel_notNil() async {
        let client = CASMockSyncClient()

        await push(item: makeItem(), client: client)

        let sent = await client.pushes
        XCTAssertEqual(sent.first?.baseVersion, 0)
        XCTAssertNotNil(sent.first?.baseVersion, "nil is legacy LWW — it opts this episode out of CAS entirely")
    }

    // MARK: - the flags go out explicitly

    /// A versioned push is written **verbatim** server-side — no merge, no
    /// event-time predicate — except that a push stamped strictly older than the row keeps the stored flag, and so does an
    /// OMITTED one: on a current server an omitted `completed` keeps the stored flag. On an older server an
    /// omitted key decoded as `false`, the same as the explicit `false` this rule replaces for a stop, so omitting is never
    /// worse than sending it.
    ///
    /// Fixture conformance: **a stop that isn't a finish never carries `completed`.** An explicit
    /// `false` on the versioned arm un-completes a newer-stamped completed row, and an ordinary stop (Clear Everything, Siri's
    /// stop, a switch-away clear, a parked return) says nothing about completion. The funnel used to send the unplayed
    /// snapshot (`false`) for every such stop. Only what a caller NAMES on its own behalf goes out as named: an explicit
    /// un-complete (`completed: false`, mark unplayed) stays `false`. A now-playing claim that claims nothing names no
    /// `completed` either, unless the baseline agrees a finish (`NowPlayingCompletionGateTests`). A stop that records
    /// a finish is the next test's.
    func test_aStop_thatIsNotAFinish_namesNoCompleted() async {
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        // positionSec nil is the flags-only stop: flags and the tap's stamp only.
        let rows: [(name: String, position: Double?, nowPlaying: Bool, named: Bool?, expected: Bool?)] = [
            ("an unplayed item's stop at a position", 828, false, nil, nil),
            ("a positionless stop of an unplayed item", nil, false, nil, nil),
            ("EDGE: at position 0", 0, false, nil, nil),
            ("an explicit un-complete (completed: false named) is still sent as false", 828, false, false, false),
            ("a now-playing claim that claims nothing names no completed either", 828, true, nil, nil),
        ]
        for row in rows {
            let client = CASMockSyncClient()

            await playerManager.pushPlaybackWithCAS(
                item: makeItem(isPlayed: false), positionSec: row.position, nowPlaying: row.nowPlaying, completed: row.named,
                client: client, eventTime: stamp, attempt: 1)

            let sent = await client.pushes
            guard sent.count == 1 else { XCTFail("\(row.name): one push expected: \(sent)"); continue }
            XCTAssertEqual(sent[0].completed, row.expected, row.name)
            XCTAssertEqual(sent[0].positionSec, row.position, "\(row.name): the position is as asserted")
            XCTAssertEqual(sent[0].clientUpdatedAt, stamp, "\(row.name): the stamp is present")
        }
    }

    /// A stop that names no `completed` for an item whose snapshot says played claims a
    /// finish, and the wire omits the key. `completed: true, nowPlaying: false` is what runs
    /// the server's now-playing exclusivity clear on every other episode of the user,
    /// so sending it ended whatever another device was playing. The server keeps its stored
    /// flag for an omitted key, and the completion outbox
    /// carries the `true`. The reconciler's `PlaybackSnapshot` still says completed (the
    /// `NowPlayingCompletionGateTests` table pins the baseline), so a conflict is still
    /// attributed to the right side. This test used to be
    /// `test_push_withNoExplicitCompleted_assertsTheItemsOwnPlayedState` and asserted `true`:
    /// it encoded the rule this reverses.
    func test_aStop_withNoExplicitCompleted_omitsItForAPlayedItem() async {
        let client = CASMockSyncClient()

        await push(item: makeItem(isPlayed: true), client: client, completed: nil)

        let sent = await client.pushes
        XCTAssertEqual(sent.count, 1)
        XCTAssertNil(sent.first?.completed,
                     "a stop that claims a finish names no completed on the wire: the server keeps its flag")
    }

    // MARK: - the answer comes back in

    func test_ack_advancesTheStoredBaseline() async {
        let client = CASMockSyncClient()
        await client.setResponse(ProPlaybackSyncResponse(
            count: 1,
            accepted: [.init(episodeUrl: epUrl, version: 43)],
            conflicts: []
        ))

        await push(item: makeItem(), client: client)

        XCTAssertEqual(store.baseline(for: epUrl)?.syncedVersion, 43)
    }

    /// Ladder (d) under `.ask` — the divergence reaches the user. This is the end the
    /// whole feature exists for, and it has never once run.
    func test_conflict_neitherPlaying_underAsk_reachesPendingConflicts() async {
        settingsManager.syncConflictStrategy = .ask
        store.recordAgreement(episodeUrl: epUrl, version: 5, completed: false)

        let client = CASMockSyncClient()
        await client.setResponse(ProPlaybackSyncResponse(
            count: 0,
            accepted: [],
            conflicts: [.init(episodeUrl: epUrl, server: .init(
                positionSec: 2167, completed: false, nowPlaying: false, version: 12))]
        ))

        await push(item: makeItem(position: 828), client: client)

        XCTAssertEqual(playerManager.pendingConflicts.count, 1)
        XCTAssertEqual(playerManager.pendingConflicts.first?.localPosition, 828)
        XCTAssertEqual(playerManager.pendingConflicts.first?.serverPosition, 2167)
        XCTAssertEqual(playerManager.pendingConflicts.first?.episodeGuid, "guid-1")
        // A client that is not `YourPodsProClient` has no conflict list to read, so the row stays the one this
        // device raised, resolved by position.
        XCTAssertEqual(playerManager.pendingConflicts.first?.isServerOriginated, false)
    }

    /// Under `.ask` a push prompts only where the server files a conflict row, judged
    /// with the duration the push sent. A 7 s gap, or both sides past 95% of the hour, resolves like ladder (a): the larger
    /// side, here the server's, with no sheet and no re-push.
    func test_conflict_underAsk_belowTheServersBar_resolvesWithoutAPrompt() async {
        settingsManager.syncConflictStrategy = .ask
        let rows: [(name: String, local: Int, server: Double)] = [
            ("7 s apart", 828, 835),
            ("both past 95% of the hour", 3500, 3550),
        ]
        for row in rows {
            playerManager.pendingConflicts = []
            store.recordAgreement(episodeUrl: epUrl, version: 5, completed: false)
            let client = CASMockSyncClient()
            await client.setResponse(ProPlaybackSyncResponse(
                count: 0,
                accepted: [],
                conflicts: [.init(episodeUrl: epUrl, server: .init(
                    positionSec: row.server, completed: false, nowPlaying: false, version: 12))]
            ))

            await push(item: makeItem(position: row.local), client: client)

            XCTAssertTrue(playerManager.pendingConflicts.isEmpty,
                          "\(row.name): the server files no row for this, so a prompt could only resolve by position")
            let pushes = await client.pushes
            XCTAssertEqual(pushes.count, 1, "\(row.name): the server's larger position is its own, so nothing is re-pushed")
        }
    }

    func test_conflict_resolvingToAdopt_writesThePositionLocally() async {
        store.recordAgreement(episodeUrl: epUrl, version: 5, completed: false)
        let item = makeItem(position: 828)
        audioManager.currentItem = item

        let client = CASMockSyncClient()
        // Within the 5s tolerance, server larger → adopt silently.
        await client.setResponse(ProPlaybackSyncResponse(
            count: 0,
            accepted: [],
            conflicts: [.init(episodeUrl: epUrl, server: .init(
                positionSec: 831, completed: false, nowPlaying: false, version: 12))]
        ))

        await push(item: item, client: client)

        XCTAssertEqual(audioManager.currentPosition, 831, accuracy: 0.01)
        XCTAssertEqual(store.baseline(for: epUrl)?.syncedVersion, 12)
    }

    /// An adopt that lands after the user has moved on must not write episode A's position
    /// onto episode B. Silent cross-episode position corruption is the exact defect class
    /// this contract exists to eliminate.
    func test_EDGE_adopt_doesNotWritePosition_whenTheItemChangedMidFlight() async {
        store.recordAgreement(episodeUrl: epUrl, version: 5, completed: false)
        let item = makeItem(position: 828)
        audioManager.currentItem = makeItem(url: "https://cdn.example.com/OTHER.mp3", position: 10)
        audioManager.currentPosition = 10

        let client = CASMockSyncClient()
        await client.setResponse(ProPlaybackSyncResponse(
            count: 0,
            accepted: [],
            conflicts: [.init(episodeUrl: epUrl, server: .init(
                positionSec: 831, completed: false, nowPlaying: false, version: 12))]
        ))

        await push(item: item, client: client)

        XCTAssertEqual(audioManager.currentPosition, 10, accuracy: 0.01,
                       "the now-playing episode changed — its position is not ours to overwrite")
    }

    /// The device won, so it must re-push with the version the *conflict* reported, and the
    /// baseline may only advance when that second push is acked.
    func test_conflict_resolvingToLocal_rePushesWithTheConflictVersion() async {
        settingsManager.syncConflictStrategy = .deviceWins
        store.recordAgreement(episodeUrl: epUrl, version: 5, completed: false)

        let client = CASMockSyncClient()
        await client.setResponses([
            ProPlaybackSyncResponse(count: 0, accepted: [], conflicts: [
                .init(episodeUrl: epUrl, server: .init(
                    positionSec: 2167, completed: false, nowPlaying: false, version: 12))
            ]),
            ProPlaybackSyncResponse(count: 1, accepted: [.init(episodeUrl: epUrl, version: 13)], conflicts: [])
        ])

        await push(item: makeItem(position: 828), client: client)

        let sent = await client.pushes
        XCTAssertEqual(sent.count, 2, "a local win must be re-pushed, not just decided")
        XCTAssertEqual(sent.last?.baseVersion, 12)
        XCTAssertEqual(sent.last?.positionSec, 828)
        XCTAssertEqual(store.baseline(for: epUrl)?.syncedVersion, 13, "advances on the re-push's ack")
    }

    // MARK: - a conflicted stop re-asserts its flag

    private let stopStamp = Date(timeIntervalSince1970: 1_700_000_000.25)

    /// A conflict answer, then the ack of the resolving re-push.
    private func conflictThenAck(serverNowPlaying: Bool) -> [ProPlaybackSyncResponse?] {
        [
            ProPlaybackSyncResponse(count: 0, accepted: [], conflicts: [
                .init(episodeUrl: epUrl, server: .init(
                    positionSec: 2167, completed: false, nowPlaying: serverNowPlaying, version: 12))
            ]),
            ProPlaybackSyncResponse(count: 1, accepted: [.init(episodeUrl: epUrl, version: 13)], conflicts: []),
        ]
    }

    /// A stop refused by a row that still shows the episode as now-playing is re-pushed
    /// with the conflict's version and the ORIGINAL stamp. Before, it settled to an adopt that `applyPlaybackAdopt`
    /// dropped (nothing is loaded after a stop), so the row stayed playing on every device. Ladder (b) gives the
    /// playing side's position; the stop re-asserts only its flag.
    func test_conflictedStop_isReasserted_withTheConflictVersion_andTheOriginalStamp() async {
        store.recordAgreement(episodeUrl: epUrl, version: 5, completed: false)
        let client = CASMockSyncClient()
        await client.setResponses(conflictThenAck(serverNowPlaying: true))

        await playerManager.pushPlaybackWithCAS(
            item: makeItem(position: 828), positionSec: 828, nowPlaying: false, completed: nil,
            client: client, eventTime: stopStamp, attempt: 1)

        let sent = await client.pushes
        guard sent.count == 2 else { return XCTFail("the conflicted stop must be re-pushed once: \(sent)") }
        let rePush = sent[1]
        XCTAssertEqual(rePush.nowPlaying, false)
        XCTAssertEqual(rePush.baseVersion, 12, "the conflict's version")
        XCTAssertEqual(rePush.clientUpdatedAt?.timeIntervalSinceReferenceDate.bitPattern,
                       stopStamp.timeIntervalSinceReferenceDate.bitPattern, "the original stamp, not a fresh one")
        XCTAssertEqual(rePush.positionSec, 2167, "ladder (b): the playing side's position")
        XCTAssertNil(sent[0].completed, "the first attempt: a stop that is not a finish names no completed")
        XCTAssertNil(rePush.completed, "and neither does its re-push")
        XCTAssertNil(audioManager.currentItem)
        XCTAssertEqual(store.baseline(for: epUrl)?.syncedVersion, 13, "advances on the re-push's ack")
    }

    /// A flags-only push stays flags-only through every resolving re-push: the server's
    /// position is not echoed back stamped with this device's time (an absent position keeps
    /// the stored one, an explicit `completed: true` is still assigned). That covers the conflicted stop and the
    /// existing "the device's finish still wins" re-push.
    func test_conflictedFlagsOnlyStop_isReasserted_withoutInventingAPosition() async {
        let rows: [(name: String, completed: Bool?, serverNowPlaying: Bool, expectedCompleted: Bool?)] = [
            // A stop that is not a finish names no `completed` on its re-push either: the re-push
            // carries `rePush.completed`, which is the claim's `false`, and sending that would un-complete a newer-stamped row.
            ("a stop against a row still showing now-playing", nil, true, nil),
            ("the device's finish still wins", true, false, true),
        ]
        for row in rows {
            store.recordAgreement(episodeUrl: epUrl, version: 5, completed: false)
            let client = CASMockSyncClient()
            await client.setResponses(conflictThenAck(serverNowPlaying: row.serverNowPlaying))

            await playerManager.pushPlaybackWithCAS(
                item: makeItem(position: 828), positionSec: nil, nowPlaying: false, completed: row.completed,
                client: client, eventTime: stopStamp, attempt: 1)

            let sent = await client.pushes
            guard sent.count == 2 else {
                XCTFail("\(row.name): the conflicted push must be re-pushed once: \(sent)")
                continue
            }
            let rePush = sent[1]
            XCTAssertNil(rePush.positionSec, "\(row.name): a flags-only push stays flags-only")
            XCTAssertEqual(rePush.nowPlaying, false, row.name)
            XCTAssertEqual(rePush.completed, row.expectedCompleted, row.name)
            XCTAssertEqual(rePush.baseVersion, 12, row.name)
            XCTAssertEqual(rePush.clientUpdatedAt, stopStamp, row.name)
        }
    }

    /// The minimal shape: a conflicted claim's device-wins re-push names the flags the ladder resolved. The first push
    /// names no completed; the re-push carries the resolved `false` at the conflict's version, which writes nothing new
    /// against a row whose `completed` is already false.
    func test_aConflictedClaimThatNamedNothing_rePushesTheResolvedFlag() async {
        store.recordAgreement(episodeUrl: epUrl, version: 5, completed: false)
        let client = CASMockSyncClient()
        await client.setResponses(conflictThenAck(serverNowPlaying: false))
        await playerManager.pushPlaybackWithCAS(item: makeItem(position: 828), positionSec: 828, nowPlaying: true, completed: nil,
                                                client: client, eventTime: Date(timeIntervalSince1970: 1_700_000_000), attempt: 1)
        let sent = await client.pushes
        XCTAssertEqual(sent.count, 2, "\(sent)")
        XCTAssertNil(sent.first?.completed, "the claim names no completed")
        XCTAssertEqual(sent.last?.nowPlaying, true)
        XCTAssertEqual(sent.last?.completed, false)
        XCTAssertEqual(sent.last?.baseVersion, 12)
    }

    /// A conflicted stop never re-asserts an UNSTAMPED stop. The versioned arm would land its NULL stamp
    /// verbatim (the flags-only hazard), so a conflicted stop with no `clientUpdatedAt` settles as before. Green by design:
    /// it pins that `pushPlaybackWithCAS` tells the reconciler the push was unstamped.
    func test_conflictedUnstampedStop_isNeverReasserted() async {
        store.recordAgreement(episodeUrl: epUrl, version: 5, completed: false)
        let client = CASMockSyncClient()
        await client.setResponses(conflictThenAck(serverNowPlaying: true))

        await playerManager.pushPlaybackWithCAS(
            item: makeItem(position: 828), positionSec: nil, nowPlaying: false, completed: nil,
            client: client, eventTime: nil, attempt: 1)

        let sent = await client.pushes
        XCTAssertEqual(sent.count, 1, "an unstamped stop is not re-pushed: \(sent)")
        XCTAssertEqual(store.baseline(for: epUrl)?.syncedVersion, 5)
    }

    // MARK: - an owed stop leaves the outbox once the server has answered for it

    /// Wires `client` in as the player's own, so the stop outbox has an owner, and waits out the launch task it starts.
    private func connect(_ client: CASMockSyncClient) async throws -> String {
        playerManager.setSyncClient(client, deviceId: "device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
        return try XCTUnwrap(playerManager.stopOutboxOwner, "precondition: a client that is not gPodder keeps stops")
    }

    /// The owed-stop rule as corrected: a stop whose `accepted[]` ack reads
    /// `nowPlaying: true` was kept out by a newer claim from another device.
    ///
    /// > An accepted stop whose ack reads `nowPlaying: true` is final: drop it from the outbox and never replay it. Record the
    /// > ack's version as the baseline only when the device applies the acked row's state (adopts it). Otherwise keep the prior
    /// > baseline.
    ///
    /// So the stop leaves the outbox (a replay would be accepted again and bump the version under the playing device, whose next
    /// push would then be refused), and the baseline keeps its prior version: the device stopped, so it does not hold the row's
    /// `now_playing = true`. Recording 13 would let this device's next push land verbatim over the playing device's claim, and
    /// the echo check would read the row at 13 as this device's own echo. The stop here is flags-only, so there is no position for
    /// an adopt either. A `conflicts[]` refusal still re-pushes with the conflict's version and the original stamp; the
    /// re-push is kept out the same way, its ack retires the stop, and the baseline stays where it was.
    func test_acceptedStop_whoseAckReadsNowPlayingTrue_isFinal_keepsThePriorBaseline_andIsNeverReplayed() async throws {
        let keptOut = ProPlaybackSyncResponse(
            count: 1, accepted: [.init(episodeUrl: epUrl, version: 13, positionSec: 2167.4, nowPlaying: true)], conflicts: [])
        let refusedThenKeptOut: [ProPlaybackSyncResponse?] = [
            ProPlaybackSyncResponse(count: 0, accepted: [], conflicts: [
                .init(episodeUrl: epUrl, server: .init(positionSec: 2167, completed: false, nowPlaying: true, version: 12))
            ]),
            ProPlaybackSyncResponse(count: 1, accepted: [.init(episodeUrl: epUrl, version: 13, nowPlaying: true)], conflicts: []),
        ]
        let rows: [(name: String, answers: [ProPlaybackSyncResponse?], pushes: Int)] = [
            ("accepted, kept out by a newer claim", [keptOut], 1),
            ("refused by a row still showing now-playing, then re-pushed and kept out", refusedThenKeptOut, 2),
        ]
        for row in rows {
            store.recordAgreement(episodeUrl: epUrl, version: 5, completed: false)
            let client = CASMockSyncClient()
            let owner = try await connect(client)
            store.recordStop(.fixture(owner: owner, url: epUrl, at: stopStamp))
            await client.setResponses(row.answers)

            await playerManager.drainStopOutbox(using: client)
            await playerManager.drainStopOutbox(using: client)

            let sent = await client.pushes
            XCTAssertEqual(sent.count, row.pushes, "\(row.name): answered once, never replayed: \(sent)")
            XCTAssertTrue(sent.allSatisfy { $0.nowPlaying == false && $0.clientUpdatedAt == stopStamp }, "\(row.name): \(sent)")
            XCTAssertEqual(store.pendingStops(owner: owner), [], "\(row.name): the stop leaves the outbox")
            XCTAssertEqual(store.baseline(for: epUrl)?.syncedVersion, 5,
                           "\(row.name): the prior baseline stays; the kept-out version is not recorded")
        }
    }

    /// An OBSERVED stop (it names a position) that a newer claim kept out. The ack reads `nowPlaying: true` and a position other
    /// than the one the stop asserted, so `PlaybackSyncCoordinator` turns it into an Adopt, and `applyPlaybackAdopt` has nothing
    /// to apply it to: a stop is made as `stop()` nils the item. The corrected owed-stop
    /// rule:
    ///
    /// > An accepted stop whose ack reads `nowPlaying: true` is final: drop it from the outbox and never replay it. Record the
    /// > ack's version as the baseline only when the device applies the acked row's state (adopts it). Otherwise keep the prior
    /// > baseline.
    ///
    /// So the stop leaves the outbox and the baseline keeps its prior version. Recording 13 would claim an agreement with a row
    /// whose position this device never took, and the next push, carrying 13, would be accepted again over the playing device's
    /// claim. The EDGE row is the same stop acked at its own position: there is no position to adopt, but the row is still
    /// another device's claim (`nowPlaying: true`), which this device does not hold, so it keeps the prior baseline too.
    func test_observedStop_whoseAckNamesAnotherPosition_isRetired_andKeepsThePriorBaseline() async throws {
        let rows: [(name: String, ackPosition: Double, baselineVersion: Int64)] = [
            ("kept out by a newer claim at another position: the adopt has nothing to land on", 2167.4, 5),
            ("EDGE: kept out at the stop's own position: nothing to adopt, and the row is still another device's claim", 828, 5),
        ]
        for row in rows {
            store.recordAgreement(episodeUrl: epUrl, version: 5, completed: false)
            let client = CASMockSyncClient()
            let owner = try await connect(client)
            store.recordStop(PlaybackStopEntry(
                owner: owner, item: makeItem(position: 828), positionSec: 828, durationSec: 3600, completed: nil, eventTime: stopStamp))
            await client.setResponse(ProPlaybackSyncResponse(
                count: 1, accepted: [.init(episodeUrl: epUrl, version: 13, positionSec: row.ackPosition, nowPlaying: true)], conflicts: []))

            await playerManager.drainStopOutbox(using: client)
            await playerManager.drainStopOutbox(using: client)

            let sent = await client.pushes
            XCTAssertEqual(sent.count, 1, "\(row.name): answered once, never replayed: \(sent)")
            XCTAssertEqual(sent.first?.positionSec, 828, "\(row.name): an observed stop names its position")
            XCTAssertEqual(sent.first?.nowPlaying, false, row.name)
            XCTAssertEqual(sent.first?.clientUpdatedAt, stopStamp, "\(row.name): the original stamp")
            XCTAssertEqual(store.pendingStops(owner: owner), [], "\(row.name): the stop leaves the outbox")
            XCTAssertEqual(store.baseline(for: epUrl)?.syncedVersion, row.baselineVersion,
                           "\(row.name): the ack's version is the baseline only when its state was applied")
            XCTAssertNil(audioManager.currentItem, "\(row.name): precondition: nothing loaded, so no adopt can apply")
        }
    }

    /// The same rule for every ack: its version becomes the baseline only when the
    /// row it names holds what this push asserted. An ack whose `nowPlaying` differs from the push's names a row this device does
    /// not hold: a stop kept out by a newer claim (`true`), or a claim kept out by a newer stop (`false`). The prior baseline then
    /// stays. An ack with no `nowPlaying` (a server before 2026.10.397) has no opinion and is recorded as before. Each push names
    /// its own position and the ack none, so no row adopts.
    func test_anAck_isTheBaseline_onlyWhenItsNowPlayingIsWhatThePushAsserted_table() async {
        let rows: [(name: String, pushedNowPlaying: Bool, ackNowPlaying: Bool?, baselineVersion: Int64)] = [
            ("a claim acked nowPlaying:true", true, true, 13),
            ("a stop acked nowPlaying:false", false, false, 13),
            ("a stop acked with no nowPlaying (a server before 2026.10.397)", false, nil, 13),
            ("a claim acked with no nowPlaying", true, nil, 13),
            ("a stop kept out by a newer claim: acked nowPlaying:true", false, true, 5),
            ("EDGE: a claim kept out by a newer stop: acked nowPlaying:false", true, false, 5),
        ]
        for row in rows {
            store.recordAgreement(episodeUrl: epUrl, version: 5, completed: false)
            let client = CASMockSyncClient()
            await client.setResponse(ProPlaybackSyncResponse(
                count: 1, accepted: [.init(episodeUrl: epUrl, version: 13, nowPlaying: row.ackNowPlaying)], conflicts: []))

            await playerManager.pushPlaybackWithCAS(
                item: makeItem(position: 828), positionSec: 828, nowPlaying: row.pushedNowPlaying, completed: nil,
                client: client, eventTime: stopStamp, attempt: 1)

            let sent = await client.pushes
            XCTAssertEqual(sent.count, 1, "\(row.name): one push, accepted: \(sent)")
            XCTAssertEqual(store.baseline(for: epUrl)?.syncedVersion, row.baselineVersion, row.name)
        }
    }

    /// The echo check's consequence. `EpisodeActionSyncService.isOwnPlaybackEcho` reads a pulled row at or below this
    /// device's baseline as this device's own state and suppresses its pull conflict. A flags-only stop that a newer claim kept out
    /// (ack `nowPlaying: true`, v13) leaves the row at v13 holding the other device's claim and position, so a pull of v13 must
    /// still be another device's row. The control: a row at the prior baseline's version is still this device's own echo.
    func test_F14_afterAKeptOutStop_aPullOfTheKeptOutVersion_isNotThisDevicesOwnEcho() async throws {
        store.recordAgreement(episodeUrl: epUrl, version: 5, completed: false)
        let client = CASMockSyncClient()
        let owner = try await connect(client)
        store.recordStop(.fixture(owner: owner, url: epUrl, at: stopStamp))
        await client.setResponse(ProPlaybackSyncResponse(
            count: 1, accepted: [.init(episodeUrl: epUrl, version: 13, nowPlaying: true)], conflicts: []))

        await playerManager.drainStopOutbox(using: client)

        XCTAssertEqual(store.pendingStops(owner: owner), [], "precondition: the kept-out stop was answered")
        let claimSecond = Int(stopStamp.timeIntervalSince1970) + 30   // the other device's later claim
        XCTAssertFalse(EpisodeActionSyncService.isOwnPlaybackEcho(
            rowVersion: 13, rowEventSecond: claimSecond,
            baseline: store.baseline(for: epUrl), lastLanded: store.lastLandedWrite(for: epUrl)),
                       "the kept-out version holds another device's claim: its pull conflict is not suppressed")
        XCTAssertTrue(EpisodeActionSyncService.isOwnPlaybackEcho(
            rowVersion: 5, rowEventSecond: claimSecond,
            baseline: store.baseline(for: epUrl), lastLanded: store.lastLandedWrite(for: epUrl)),
                      "control: a row at the prior baseline's version is still this device's own")
    }

    /// The network-regain trigger of the drain, untested until a review found it: when the network comes
    /// back while the app stays in the foreground, the stops that failed offline go out at once, not at the next sync. It lives in
    /// YourPodsApp's `.onChange(of: networkMonitor.isConnected)`, which has no seam, so this reads the handler's source, as
    /// `SyncLifecyclePolicyTests.test_activeHandler_carriesOutTheSharedForegroundAction` does. The drain runs only on a
    /// disconnected-to-connected change, and before the launch session check's own guard, which would otherwise gate it.
    func test_networkRegain_drainsTheStopOutbox_beforeTheSessionCheckGuard() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
        let handlerStart = try XCTUnwrap(source.range(of: ".onChange(of: networkMonitor.isConnected) { wasConnected, isConnected in"),
                                         "the connectivity handler")
        let handlerEnd = try XCTUnwrap(source.range(of: ".onChange(of:", range: handlerStart.upperBound..<source.endIndex),
                                       "the next handler")
        let handler = String(source[handlerStart.upperBound..<handlerEnd.lowerBound])
        let regained = try XCTUnwrap(handler.range(of: "guard !wasConnected, isConnected else { return }"), "only on a regain")
        let drain = try XCTUnwrap(handler.range(of: "Task { await playerManager.drainStopOutbox() }"),
                                  "the regain drains the stop outbox")
        let sessionGuard = try XCTUnwrap(handler.range(of: "guard launchSessionCheck.claimRetry() else { return }"),
                                         "the session check's guard")
        XCTAssertLessThan(regained.lowerBound, drain.lowerBound, "the drain runs on a regain only")
        XCTAssertLessThan(drain.lowerBound, sessionGuard.lowerBound, "the session check's guard does not gate the drain")
    }

    /// A claim this device landed for the episode after a stop it still owes makes the stop obsolete: replayed, the stop would
    /// be kept out by the claim and only bump the version. A claim stamped before the stop leaves it owed.
    func test_aClaimLandedAfterAnOwedStop_retiresIt_butAnOlderClaimDoesNot() async throws {
        let claimStamp = Date(timeIntervalSince1970: 1_700_000_000)   // the stamp `push(item:client:)` sends
        let rows: [(name: String, stopAfterClaim: TimeInterval, owed: Bool)] = [
            ("the stop came before the claim", -1, false),
            ("the stop came after the claim", 1, true),
        ]
        for (index, row) in rows.enumerated() {
            // An episode per row, so no row's stop is left for the next row's wire-up to replay or for its claim to supersede.
            let url = "https://cdn.example.com/claimed-\(index).mp3"
            let client = CASMockSyncClient()
            let owner = try await connect(client)
            store.recordStop(.fixture(owner: owner, url: url, at: claimStamp.addingTimeInterval(row.stopAfterClaim)))
            await client.setResponse(ProPlaybackSyncResponse(count: 1, accepted: [.init(episodeUrl: url, version: 3)], conflicts: []))

            await push(item: makeItem(url: url), client: client, nowPlaying: true)

            XCTAssertEqual(store.pendingStop(for: url, owner: owner) != nil, row.owed, row.name)
        }
    }

    /// A server that predates the compare-and-set answers with no arrays. That is not an error, and it
    /// must not be treated as one — otherwise upgrading the client breaks every push
    /// against a deployment that hasn't shipped yet.
    func test_serverWithNothingToSayAboutCAS_isNotAnError() async {
        let client = CASMockSyncClient()
        await client.setResponse(nil)

        await push(item: makeItem(), client: client)

        XCTAssertTrue(playerManager.pendingConflicts.isEmpty)
        XCTAssertNil(store.baseline(for: epUrl))
    }
}

// MARK: - Mock

/// Records what went out and replays a scripted sequence of answers.
actor CASMockSyncClient: SyncClient {

    struct Push: Equatable {
        let episodeUrl: String
        let positionSec: Double?
        let baseVersion: Int64?
        let nowPlaying: Bool?
        let completed: Bool?
        let clientUpdatedAt: Date?
        // The rest of the arguments, so a test can hold the whole call against a server fixture's keys.
        let podcastUrl: String
        let episodeGuid: String?
        let durationSec: Double?
        let deviceId: String?
        let metadata: PlaybackRowMetadata?
    }

    private(set) var pushes: [Push] = []
    private var responses: [ProPlaybackSyncResponse?] = []
    /// Thrown by every push while set, after the push is recorded: the request went out and no answer came back.
    private var failure: Error?

    func setResponse(_ response: ProPlaybackSyncResponse?) {
        responses = [response]
    }

    func setFailure(_ error: Error?) {
        failure = error
    }

    /// Holds the next push after it is recorded, until `releasePush()`: a request on the wire.
    private var holdsNextPush = false
    private var heldPush: CheckedContinuation<Void, Never>?
    var pushIsHeld: Bool { heldPush != nil }
    func holdNextPush() { holdsNextPush = true }
    func releasePush() {
        heldPush?.resume()
        heldPush = nil
    }

    func setResponses(_ list: [ProPlaybackSyncResponse?]) {
        responses = list
    }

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
        pushes.append(Push(
            episodeUrl: episodeUrl,
            positionSec: positionSec,
            baseVersion: baseVersion,
            nowPlaying: nowPlaying,
            completed: completed,
            clientUpdatedAt: clientUpdatedAt,
            podcastUrl: podcastUrl,
            episodeGuid: episodeGuid,
            durationSec: durationSec,
            deviceId: deviceId,
            metadata: metadata
        ))
        if holdsNextPush {
            holdsNextPush = false
            await withCheckedContinuation { heldPush = $0 }
        }
        if let failure { throw failure }
        guard !responses.isEmpty else { return nil }
        return responses.removeFirst()
    }

    // MARK: - Stubs

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    var supportsQueueSync: Bool { false }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: items, droppedItems: [])
    }
    var supportsSettingsSync: Bool { false }
}

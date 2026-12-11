import XCTest
import SwiftData
@testable import YourPods

/// The now-playing claim is withheld for an episode the server holds
/// finished, unless the listener chose to replay it.
///
/// The sync rules: a client MUST NOT push `nowPlaying:true` for a completed episode, and only
/// a play the listener chose is a relisten. `pushPlaybackWithCAS` builds
/// `completed: completed ?? item.isPlayed`, and `QueueItem.isPlayed` is a stale runtime flag, so
/// a web completion pulled while the episode was playing left the next pause pushing
/// `nowPlaying:true, completed:false` on the matching baseline: a CAS un-complete on every device.
///
/// The library row outranks the baseline (`withholdsNowPlayingClaim`): the relisten signals are
/// transient, and a relisten seeds the baseline's `syncedCompleted` to `true` until the
/// first acked push, so the baseline alone would silence a replayed episode indefinitely.
@MainActor
final class NowPlayingCompletionGateTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var recorder: NowPlayingPushRecorder!
    private var baselineFile: URL!

    private let testProfileId = "test-now-playing-completion-gate"
    private let feedUrl = "https://example.com/feed.xml"
    private let guid = "ep-1"
    private var audioUrl: String { "https://example.com/ep-1.mp3" }

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")

        manager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        settingsManager = SettingsManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.settingsManager = settingsManager
        manager.playerManager = playerManager
        manager.settingsManager = settingsManager
        baselineFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("now-playing-gate-baselines-\(UUID().uuidString).json")
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselineFile)
        recorder = NowPlayingPushRecorder()

        // `resolveEpisode` is subscription-scoped: the podcast must be subscribed.
        let podcast = Podcast(url: feedUrl, title: "Gate Show")
        context.insert(podcast)
        let episode = Episode(guid: guid, title: "Episode 1", audioUrl: audioUrl,
                              pubDate: Date(), durationSeconds: 3600, podcast: podcast)
        context.insert(episode)
        // A second library episode for the rows that must not inherit `ep-1`'s relisten (the in-memory `localRelistens`).
        context.insert(Episode(guid: "ep-3", title: "Episode 3", audioUrl: "https://example.com/ep-3.mp3",
                               pubDate: Date(), durationSeconds: 3600, podcast: podcast))
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()

        // Installing the client schedules the launch pull; drain it so the recorder only
        // ever sees what a test provokes.
        manager.setSyncClient(recorder, deviceId: "test-device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
        await recorder.reset()
    }

    override func tearDown() async throws {
        playerManager?.cancelInFlightPlaybackSync()
        manager?.clearProfileData(profileId: testProfileId)
        if let baselineFile { try? FileManager.default.removeItem(at: baselineFile) }
        recorder = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        context = nil
        container = nil
        baselineFile = nil
        clearTestDefaults()
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId", "subscriptionUrls_\(testProfileId)",
                    "lastEpisodeActionSync_\(testProfileId)", "episodeActionMap",
                    "syncConflictStrategy", SettingsManager.proServerVerdictKey, SettingsManager.proTierAccountKey] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    // MARK: - Helpers

    private func episode(guid: String? = nil) -> Episode {
        let guid = guid ?? self.guid
        return try! context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first!
    }

    private func setLibraryPlayed(_ played: Bool, guid: String? = nil) {
        episode(guid: guid).isPlayed = played
        try! context.save()
    }

    private func makeItem(id: String = "ep-1", isPlayed: Bool = false) -> QueueItem {
        var item = QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Gate Show",
                             audioUrl: "https://example.com/\(id).mp3", artworkUrl: nil,
                             durationSeconds: 3600, positionSeconds: 1200,
                             podcastUrl: feedUrl, pubDate: nil)
        item.isPlayed = isPlayed
        return item
    }

    /// The state after a web completion was pulled while this device was playing: the library row is
    /// played, the baseline was acked `(5, completed: true)`, and the loaded `QueueItem` still reads
    /// unplayed because its `isPlayed` is a stale runtime flag.
    private func arrangeEpisodeFinishedElsewhere() {
        setLibraryPlayed(true)
        playerManager.playbackBaselines.recordAgreement(episodeUrl: audioUrl, version: 5, completed: true)
        audioManager.currentItem = makeItem()
        audioManager.isPlaying = false
    }

    private func nowPlayingClaims(_ calls: [NowPlayingPushRecorder.Call]) -> [NowPlayingPushRecorder.Call] {
        calls.filter { $0.episodeUrl == audioUrl && $0.nowPlaying == true }
    }

    /// Polls without sleeping: the condition is re-read after every yield.
    private func waitUntil(_ what: String, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !(await condition()) {
            if Date() > deadline { XCTFail("timed out waiting for: \(what)"); return }
            await Task.yield()
        }
    }

    // MARK: - The decision

    func test_withholdsNowPlayingClaim_table() {
        // (nowPlaying, claimsCompleted, agreedFinished, playedLocally, relistenChosen) -> withheld
        let rows: [(String, Bool, Bool, Bool, Bool?, Bool, Bool)] = [
            ("no library row: the baseline decides", true, false, true, nil, false, true),
            ("the library holds it played, the baseline does not", true, false, false, true, false, true),
            ("library and baseline both hold it played", true, false, true, true, false, true),
            ("nothing says it is finished", true, false, false, nil, false, false),
            ("the library row is unplayed: a relisten that outlived its window (relisten-seeded baseline)",
             true, false, true, false, false, false),
            ("a relisten was chosen", true, false, true, true, true, false),
            ("a stop or clear is never withheld", false, false, true, true, false, false),
            ("the ladder's own re-push (matrix case 7) is untouched", true, true, true, true, false, false),
        ]
        for (name, nowPlaying, claimsCompleted, agreedFinished, playedLocally, relistenChosen, expected) in rows {
            XCTAssertEqual(
                PlayerManager.withholdsNowPlayingClaim(
                    nowPlaying: nowPlaying, claimsCompleted: claimsCompleted,
                    agreedFinished: agreedFinished, playedLocally: playedLocally,
                    relistenChosen: relistenChosen),
                expected, name)
        }
    }

    /// The one precedence the three decisions share: the library row outranks the baseline, and a chosen relisten wins over both.
    /// Over every input, each decision must also agree with it, so a change to one of them cannot leave the others behind.
    func test_finishedHereAndNotRelistened_table_andTheThreeDecisionsShareIt() {
        let playedLocallyValues: [Bool?] = [nil, false, true]
        for playedLocally in playedLocallyValues {
            for agreedFinished in [false, true] {
                for relistenChosen in [false, true] {
                    let expected = (playedLocally ?? agreedFinished) && !relistenChosen
                    let inputs = "playedLocally: \(String(describing: playedLocally)), agreedFinished: \(agreedFinished), relistenChosen: \(relistenChosen)"
                    XCTAssertEqual(
                        PlayerManager.finishedHereAndNotRelistened(
                            playedLocally: playedLocally, agreedFinished: agreedFinished, relistenChosen: relistenChosen),
                        expected, inputs)
                    XCTAssertEqual(
                        PlayerManager.withholdsNowPlayingClaim(
                            nowPlaying: true, claimsCompleted: false, agreedFinished: agreedFinished,
                            playedLocally: playedLocally, relistenChosen: relistenChosen),
                        expected, "withholdsNowPlayingClaim: \(inputs)")
                    XCTAssertEqual(
                        PlayerManager.stopCarriesCompleted(
                            nowPlaying: false, completedNamed: false, claimsCompleted: false, agreedFinished: agreedFinished,
                            playedLocally: playedLocally, relistenChosen: relistenChosen),
                        expected, "stopCarriesCompleted: \(inputs)")
                    XCTAssertEqual(
                        PlayerManager.parkedReturnSendsQueueAdd(
                            queueWritesBlocked: false, playedLocally: playedLocally, agreedFinished: agreedFinished,
                            relistenChosen: relistenChosen),
                        !expected, "parkedReturnSendsQueueAdd: \(inputs)")
                }
            }
        }
    }

    func test_stopCarriesCompleted_table() {
        // (nowPlaying, completedNamed, claimsCompleted, agreedFinished, playedLocally, relistenChosen) -> carries true
        let rows: [(String, Bool, Bool, Bool, Bool, Bool?, Bool, Bool)] = [
            ("a stop that named nothing, library says finished", false, false, false, false, true, false, true),
            ("a stop that named nothing, no library row: the baseline decides", false, false, false, true, nil, false, true),
            ("a stop that named nothing, no row, baseline unfinished", false, false, false, false, nil, false, false),
            ("the library row is unplayed: it outranks a stale finished baseline", false, false, false, true, false, false, false),
            ("a relisten was chosen", false, false, false, true, true, true, false),
            ("an explicit completed:false is an un-complete, never rewritten", false, true, false, true, true, false, false),
            ("the snapshot already reads played: nothing to add", false, false, true, true, true, false, false),
            ("a now-playing claim is withheld, never rewritten", true, false, false, true, true, false, false),
        ]
        for (name, nowPlaying, completedNamed, claimsCompleted, agreedFinished, playedLocally, relistenChosen, expected) in rows {
            XCTAssertEqual(
                PlayerManager.stopCarriesCompleted(
                    nowPlaying: nowPlaying, completedNamed: completedNamed, claimsCompleted: claimsCompleted,
                    agreedFinished: agreedFinished, playedLocally: playedLocally, relistenChosen: relistenChosen),
                expected, name)
        }
    }

    func test_wireCompleted_table() {
        // (nowPlaying, completedNamed, claimsCompleted, agreedFinished, positionSec) -> the `completed` on the wire (nil: the key
        // is omitted). A stop that is not a finish never carries `completed`: an explicit false on the versioned arm un-completes a
        // newer-stamped completed row. A stop that records a finish keeps its rule (omitted at a position > 0, true at 0
        // or with no position), and a now-playing claim that claims nothing names no `completed` either, unless the stored
        // baseline agrees the server holds it finished: then its `false` is the CAS un-complete.
        let rows: [(String, Bool, Bool, Bool, Bool, Double?, Bool?)] = [
            ("a claimed finish on a stop that named nothing: omitted", false, false, true, false, 1800, nil),
            ("EDGE: a position under a second is still a position", false, false, true, false, 0.5, nil),
            ("EDGE: at position 0 it is never omitted (0 with completed:false is the deliberate un-complete)",
             false, false, true, false, 0, true),
            ("EDGE: a flags-only stop (no position) is never omitted", false, false, true, false, nil, true),
            ("a stop that is not a finish names no completed: the server keeps its flag",
             false, false, false, false, 1800, nil),
            ("EDGE: a flags-only stop that is not a finish names no completed either", false, false, false, false, nil, nil),
            ("EDGE: at position 0 a stop that is not a finish still names none", false, false, false, false, 0, nil),
            ("an explicit completed:true is sent as named", false, true, true, false, 1800, true),
            ("an explicit completed:false (an un-complete) is sent as named", false, true, false, false, 1800, false),
            ("a now-playing push that claims nothing", true, false, false, false, 1800, nil),
            ("EDGE: the positionless claim that claims nothing", true, false, false, false, nil, nil),
            ("a claim that claims nothing against an AGREED finish: its false is the CAS un-complete",
             true, false, false, true, 1800, false),
            ("a now-playing push NAMING completed:false is sent as named", true, true, false, false, 1800, false),
            ("EDGE: a stop ignores agreedFinished", false, false, false, true, 1800, nil),
            ("EDGE: a claimed finish on a stop at 0 still sends true, agreed or not", false, false, true, true, 0, true),
            ("a now-playing push naming completed:true", true, true, true, false, 1800, true),
            ("a now-playing push that claims a finish is not a stop", true, false, true, false, 1800, true),
        ]
        for (name, nowPlaying, completedNamed, claimsCompleted, agreedFinished, positionSec, expected) in rows {
            XCTAssertEqual(
                PlayerManager.wireCompleted(
                    nowPlaying: nowPlaying, completedNamed: completedNamed, claimsCompleted: claimsCompleted,
                    agreedFinished: agreedFinished, positionSec: positionSec),
                expected, name)
        }
    }

    func test_parkedReturnSendsQueueAdd_table() {
        // (queueWritesBlocked, playedLocally, agreedFinished, relistenChosen) -> sends /queue/add
        let rows: [(String, Bool, Bool?, Bool, Bool, Bool)] = [
            ("queue writes are blocked: nothing is sent", true, false, false, false, false),
            ("EDGE: blocked outranks a chosen relisten", true, true, false, true, false),
            ("an unplayed library row outranks a finished baseline", false, false, true, false, true),
            ("the library row holds it played: the add would un-complete it everywhere", false, true, false, false, false),
            ("no library row, baseline finished: the baseline decides", false, nil, true, false, false),
            ("no library row, baseline unfinished", false, nil, false, false, true),
            ("a noted relisten wins over a played row", false, true, false, true, true),
        ]
        for (name, blocked, playedLocally, agreedFinished, relistenChosen, expected) in rows {
            XCTAssertEqual(
                PlayerManager.parkedReturnSendsQueueAdd(
                    queueWritesBlocked: blocked, playedLocally: playedLocally,
                    agreedFinished: agreedFinished, relistenChosen: relistenChosen),
                expected, name)
        }
    }

    // MARK: - A stop of an episode finished here

    /// A `nowPlaying: false` push that names no `completed` claims the `QueueItem.isPlayed` snapshot, and that snapshot is a
    /// durable value: a pulled completion updates only the library row, so while the episode plays it stays `false`. The
    /// relisten seed writes a matching `(version, completed: true)` baseline, so on the server's versioned arm a stop sending the snapshot
    /// would write `completed: false` verbatim and un-complete the episode on every device (an earlier fix made the stop claim
    /// `true` instead). This stops sending that `true` as well: `completed:true, nowPlaying:false` is what runs the server's
    /// now-playing exclusivity clear on every other episode of the user, so it ended whatever another device was
    /// playing. A stop that names no `completed` and claims a finish OMITS the key (the server keeps its flag), while
    /// `snapshot.completed` keeps the claim: the reconciler still resolves the push as a finish, and the ack's version is
    /// recorded with `completed: true`. Every row sets `answersAccepted` (an ack from a server predating the `completed`
    /// field), and the rows that omit the key assert the baseline holds the claim at the acked version.
    ///
    /// A stop that is NOT a finish omits the key too (an explicit `false` on the versioned arm
    /// un-completes a newer-stamped completed row). The rows with `claimsFinish: false` (a library row that says unplayed, no
    /// library row and an unfinished baseline, a noted relisten, a parked return of an unplayed episode) used to put `false`
    /// on the wire; they now omit it and the baseline holds the unplayed claim. Only a caller's own explicit `completed`
    /// (the two explicit rows) is sent as named.
    ///
    /// The earlier fix left one question open: a parked-episode return on a Pro profile first sends `/queue/add`, whose relisten fence
    /// made the parked push read as a chosen relisten and carry `completed: false`. This answers it by skipping the add for a
    /// finished episode (`parkedReturnSendsQueueAdd`), because the server's add-to-queue handler un-completes the episode unconditionally.
    ///
    /// Rows that stop an episode first arrange an observed position (a seek in place, and `trackPreviousItem` for the
    /// switch-away): a stop with no position, or at position 0, keeps sending `true` (see the flags-only test below). Not an
    /// adopt: a stop of an episode only adopted here sends nothing at all.
    /// Rows marked "direct" seed the baseline with `recordAgreement`: the real seed needs a library row that agrees with it,
    /// and these rows are the ones where the library holds none, or holds the episode unplayed.
    func test_aStopOfAnEpisodeFinishedHere_omitsCompleted_table() async {
        enum Act { case stop, switchAway, parkedReturn, explicitUncomplete, explicitComplete }
        enum Seed { case none, recentRow, direct(completed: Bool) }
        struct Row {
            let name: String
            /// `ep-1` and `ep-3` are library episodes; `ep-9` is not in the library.
            var itemId = "ep-1"
            /// The queue snapshot's `isPlayed`.
            var itemPlayed = false
            /// The library row's `isPlayed` for `itemId`; nil leaves the row as it is.
            let libraryPlayed: Bool?
            let seed: Seed
            let relisten: Bool
            let act: Act
            var queueWritesBlocked = false
            /// The `completed` on the wire; nil: the key is omitted.
            let wire: Bool?
            /// Whether the stop CLAIMS a finish, which the ack's baseline records when the ack names no `completed`. An
            /// omitted key is not always a claimed finish: a stop that is not a finish omits it too.
            var claimsFinish = true
            /// How many `/queue/add` calls go out.
            var queueAdds = 0
        }
        let rows: [Row] = [
            Row(name: "stop", libraryPlayed: true, seed: .recentRow, relisten: false, act: .stop, wire: nil),
            Row(name: "switch-away (clearingPrevious)", libraryPlayed: true, seed: .recentRow, relisten: false,
                act: .switchAway, wire: nil),
            Row(name: "parked-episode return (queue writes blocked: no /queue/add, no fence)", libraryPlayed: true,
                seed: .recentRow, relisten: false, act: .parkedReturn, queueWritesBlocked: true, wire: nil),
            Row(name: "parked-episode return on Pro (not blocked): a finished episode sends no /queue/add, so no fence",
                libraryPlayed: true, seed: .recentRow, relisten: false, act: .parkedReturn, wire: nil),
            Row(name: "no library row, baseline finished: the baseline decides", itemId: "ep-9", libraryPlayed: nil,
                seed: .direct(completed: true), relisten: false, act: .stop, wire: nil),
            Row(name: "the queue snapshot already says played: nothing to look up", itemPlayed: true, libraryPlayed: nil,
                seed: .none, relisten: false, act: .stop, wire: nil),
            Row(name: "an explicit completed:false (an un-complete) goes through", libraryPlayed: true, seed: .recentRow,
                relisten: false, act: .explicitUncomplete, wire: false),
            Row(name: "an explicit completed:true is sent as named", libraryPlayed: true, seed: .recentRow,
                relisten: false, act: .explicitComplete, wire: true),
            // Not a finish: no claim, so no key either. These rows sent `false` before.
            Row(name: "library row unplayed, stale finished baseline", libraryPlayed: false, seed: .direct(completed: true),
                relisten: false, act: .stop, wire: nil, claimsFinish: false),
            Row(name: "no library row, baseline unfinished", itemId: "ep-9", libraryPlayed: nil,
                seed: .direct(completed: false), relisten: false, act: .stop, wire: nil, claimsFinish: false),
            // Before the relisten row: a landed /queue/add confirms a relisten for its episode, so this one has its own.
            Row(name: "parked-episode return on Pro, library unplayed: /queue/add goes out once the server says it holds no row",
                itemId: "ep-3", libraryPlayed: false, seed: .none, relisten: false, act: .parkedReturn, wire: nil,
                claimsFinish: false, queueAdds: 1),
            // Last: a noted relisten lives in memory for the rest of this test instance.
            Row(name: "a relisten noted for it", libraryPlayed: true, seed: .recentRow, relisten: true, act: .stop,
                wire: nil, claimsFinish: false),
        ]
        for row in rows {
            await recorder.reset()
            await recorder.setAnswersAccepted(true)
            try? FileManager.default.removeItem(at: baselineFile)
            playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselineFile)
            let item = makeItem(id: row.itemId, isPlayed: row.itemPlayed)
            let url = item.audioUrl
            if let played = row.libraryPlayed { setLibraryPlayed(played, guid: row.itemId) }
            switch row.seed {
            case .none: break
            case .recentRow:
                // The relisten seed, end to end: the pulled row (v5, completed) agrees with the played library row.
                let window = [PulledPlaybackVersion(episodeUrl: url, episodeGuid: row.itemId, version: 5, completed: true,
                                                    positionSec: 3600)]
                XCTAssertEqual(manager.episodeActionSync.seedPlaybackBaselines(from: window, into: playerManager.playbackBaselines),
                               1, "[\(row.name)] precondition: the recent row seeds the baseline")
            case .direct(let completed):
                playerManager.playbackBaselines.recordAgreement(episodeUrl: url, version: 5, completed: completed)
            }
            // After the seed: the seed skips an episode with a relisten in flight.
            if row.relisten {
                XCTAssertFalse(manager.episodeActionSync.hasRecentLocalRelisten(guid: row.itemId, audioUrl: url),
                               "[\(row.name)] precondition: no relisten is left over from an earlier row")
                manager.episodeActionSync.noteLocalRelisten(guid: row.itemId, audioUrl: url)
            }
            if row.queueWritesBlocked { settingsManager.recordProVerdict(isPro: false, account: nil) }
            defer { if row.queueWritesBlocked { settingsManager.forgetProVerdict() } }
            XCTAssertEqual(item.isPlayed, row.itemPlayed, "[\(row.name)] precondition: the queue snapshot")

            switch row.act {
            case .stop:
                audioManager.currentItem = item
                audioManager.isPlaying = false
                // A position this launch observed: a stop with none asserts only the flags.
                audioManager.seek(to: 1200)
                await playerManager.syncNowPlayingToProServer(nowPlaying: false)?.value
            case .switchAway:
                audioManager.currentItem = item
                audioManager.seek(to: 1200)
                playerManager.trackPreviousItem(item)
                audioManager.currentItem = makeItem(id: "ep-2")
                await playerManager.syncNowPlayingToProServer(nowPlaying: true, clearingPrevious: item)?.value
                await waitUntil("[\(row.name)] the clear for the previous episode") {
                    await recorder.calls.contains { $0.episodeUrl == url && $0.nowPlaying == false }
                }
            case .parkedReturn:
                // The read-first re-add: a return the local gate lets through is re-added once the server's row says
                // the episode is not finished. The recorder's read answers that it holds no row.
                await recorder.setReadsPerEpisode(true)
                playerManager.returnParkedEpisodeToTop(UltraParkedEpisode(
                    item: item, position: 1200, playbackEventTime: Date(), observedThisLaunch: true))
                await waitUntil("[\(row.name)] the parked episode's push") {
                    await recorder.calls.contains { $0.episodeUrl == url && $0.nowPlaying == false }
                }
                // The add waits on the read, so it can land after the push.
                if row.queueAdds > 0 {
                    await waitUntil("[\(row.name)] the re-add") { await recorder.addedToQueue.count == row.queueAdds }
                }
            case .explicitUncomplete, .explicitComplete:
                await playerManager.pushPlaybackWithCAS(
                    item: item, positionSec: 1200, nowPlaying: false, completed: row.wire, client: recorder,
                    eventTime: nil, attempt: 1)
            }

            let stops = await recorder.calls.filter { $0.episodeUrl == url && $0.nowPlaying == false }
            XCTAssertEqual(stops.count, 1, "[\(row.name)] exactly one stop goes out: \(stops)")
            XCTAssertEqual(stops.first?.completed, row.wire, "[\(row.name)] completed on the wire")
            // Every row arranges a position of 1200 (the adopted playhead, the previous item's, the parked stash's, the explicit
            // one), so an omission is never explained by a missing position.
            XCTAssertEqual(stops.first?.positionSec, 1200, "[\(row.name)] the arranged position reaches the wire")
            if case .none = row.seed {} else {
                XCTAssertEqual(stops.first?.baseVersion, 5, "[\(row.name)] the stop rides the seeded baseline")
            }
            let added = await recorder.addedToQueue
            XCTAssertEqual(added.count, row.queueAdds, "[\(row.name)] /queue/add calls: \(added)")
            if row.wire == nil {
                // The ack names no `completed`, so the baseline holds what the push CLAIMED: the claim reached the reconciler.
                await waitUntil("[\(row.name)] the ack to reach the baseline") {
                    playerManager.playbackBaselines.baseline(for: url)?.syncedVersion == 6
                }
                XCTAssertEqual(playerManager.playbackBaselines.baseline(for: url)?.syncedCompleted, row.claimsFinish,
                               "[\(row.name)] the snapshot keeps the claim though the wire omits it")
            }
        }
    }

    /// A stop that shows no position keeps sending `completed: true`. With no row, or
    /// a row whose flag is still false (the completion outbox not drained), an omitted key reads as `completed: false`, and
    /// at position 0 that is the deliberate un-complete signature (the server's conflict exemption). Two pushes carry
    /// no position: a stop (or switch-away) of an item nothing this launch touched, and one whose observed playhead is
    /// 0, which the omission would turn into that signature. These rows run BEFORE anything observes a position: the engine's
    /// `playbackObservedThisLaunch` is set by the first seek and never cleared, so the order is the arrangement.
    func test_aStopThatShowsNoPosition_stillCarriesCompletedTrue_table() async {
        enum Act { case unobservedStop, unobservedSwitchAway, observedAtZero }
        let rows: [(name: String, act: Act, position: Double?)] = [
            ("a stop of an item nothing this launch touched", .unobservedStop, nil),
            ("a switch-away of an item nothing this launch touched", .unobservedSwitchAway, nil),
            ("a stop at an observed playhead of 0", .observedAtZero, 0),
        ]
        XCTAssertFalse(audioManager.playbackObservedThisLaunch, "precondition: nothing this launch has touched playback")
        for row in rows {
            await recorder.reset()
            await recorder.setAnswersAccepted(true)
            try? FileManager.default.removeItem(at: baselineFile)
            playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselineFile)
            let item = makeItem()
            let url = item.audioUrl
            setLibraryPlayed(true)
            let window = [PulledPlaybackVersion(episodeUrl: url, episodeGuid: guid, version: 5, completed: true, positionSec: 3600)]
            XCTAssertEqual(manager.episodeActionSync.seedPlaybackBaselines(from: window, into: playerManager.playbackBaselines),
                           1, "[\(row.name)] precondition: the recent row seeds the baseline")

            switch row.act {
            case .unobservedStop:
                audioManager.currentItem = item
                audioManager.isPlaying = false
                await playerManager.syncNowPlayingToProServer(nowPlaying: false)?.value
            case .unobservedSwitchAway:
                audioManager.currentItem = makeItem(id: "ep-2")
                await playerManager.syncNowPlayingToProServer(nowPlaying: true, clearingPrevious: item)?.value
                await waitUntil("[\(row.name)] the clear for the previous episode") {
                    await recorder.calls.contains { $0.episodeUrl == url && $0.nowPlaying == false }
                }
            case .observedAtZero:
                audioManager.currentItem = item
                audioManager.isPlaying = false
                audioManager.seek(to: 0)   // observed here, not adopted: a stop of an adopt-only episode sends nothing
                await playerManager.syncNowPlayingToProServer(nowPlaying: false)?.value
            }

            let stops = await recorder.calls.filter { $0.episodeUrl == url && $0.nowPlaying == false }
            XCTAssertEqual(stops.count, 1, "[\(row.name)] exactly one stop goes out: \(stops)")
            XCTAssertEqual(stops.first?.completed, true, "[\(row.name)] completed on the wire")
            // The arrangement itself: no position, or exactly 0, so a pass cannot come from a position the guard let through.
            XCTAssertEqual(stops.first?.positionSec, row.position, "[\(row.name)] the position the stop shows")
        }
    }

    // MARK: - The push paths

    func test_pause_onAnEpisodeFinishedElsewhere_claimsNoNowPlaying() async {
        arrangeEpisodeFinishedElsewhere()

        await playerManager.syncNowPlayingToProServer()?.value

        let calls = await recorder.calls
        XCTAssertTrue(nowPlayingClaims(calls).isEmpty,
                      "a pause must not claim now-playing for an episode the server holds finished: \(calls)")
    }

    func test_autoAdvance_intoAnEpisodeFinishedElsewhere_claimsNoNowPlaying() async {
        arrangeEpisodeFinishedElsewhere()
        let previous = makeItem(id: "ep-0")

        // The returned Task is ep-1's push. Awaiting it is what makes the absence real: a poll on
        // the clear alone can pass before ep-1's push reaches the recorder.
        await playerManager.syncNowPlayingToProServer(nowPlaying: true, clearingPrevious: previous)?.value
        await waitUntil("the clear for the previous episode") {
            await recorder.calls.contains { $0.episodeUrl == previous.audioUrl && $0.nowPlaying == false }
        }

        let calls = await recorder.calls
        XCTAssertTrue(calls.contains { $0.episodeUrl == previous.audioUrl && $0.nowPlaying == false },
                      "the previous episode's clear is never withheld: \(calls)")
        XCTAssertTrue(nowPlayingClaims(calls).isEmpty,
                      "auto-advance must not claim now-playing for an episode the server holds finished: \(calls)")
    }

    func test_relisten_ofAFinishedEpisode_stillPushesItsNowPlayingClaim() async {
        // Library row played with a relisten noted (the claim is the un-complete that carries the
        // listener's choice), and the row already un-played by the tap (what Play does).
        for libraryPlayed in [true, false] {
            await recorder.reset()
            arrangeEpisodeFinishedElsewhere()
            setLibraryPlayed(libraryPlayed)
            manager.episodeActionSync.noteLocalRelisten(guid: guid, audioUrl: audioUrl)

            await playerManager.syncNowPlayingToProServer()?.value

            let claims = nowPlayingClaims(await recorder.calls)
            XCTAssertEqual(claims.count, 1, "library played = \(libraryPlayed): \(claims)")
            XCTAssertEqual(claims.first?.completed, false, "library played = \(libraryPlayed)")
            XCTAssertEqual(claims.first?.baseVersion, 5, "library played = \(libraryPlayed)")
        }
    }

    func test_aPushThatWaitedForARelistenWrite_isNotWithheld() async {
        // The library row is still played (the write has not landed) and the QueueItem reads
        // unplayed, so the push claims `completed: false`. Only the relisten-wait loop says this
        // is a chosen relisten; without `waitedForRelisten` the claim would be withheld.
        arrangeEpisodeFinishedElsewhere()
        let write = WriteGate()
        playerManager.sendRelistenWrite(episodeUrl: audioUrl) { await write.wait() }

        let push = playerManager.syncNowPlayingToProServer()
        await waitUntil("the push to wait for the relisten write") {
            playerManager.episodesWaitingForRelistenWrite.contains(audioUrl)
        }
        let callsWhileWaiting = await recorder.calls
        XCTAssertTrue(callsWhileWaiting.isEmpty, "the push went out before the write landed: \(callsWhileWaiting)")

        write.release()
        await push?.value

        let claims = nowPlayingClaims(await recorder.calls)
        XCTAssertEqual(claims.count, 1, "the claim goes out after the write lands: \(claims)")
        XCTAssertEqual(claims.first?.completed, false)
        XCTAssertEqual(claims.first?.baseVersion, 5)
    }

    func test_EDGE_anUnfinishedEpisodeWithNoBaseline_claimsWithNoCompletedKey() async {
        audioManager.currentItem = makeItem()

        await playerManager.syncNowPlayingToProServer()?.value

        let claims = nowPlayingClaims(await recorder.calls)
        XCTAssertEqual(claims.count, 1)
        XCTAssertNil(claims.first?.completed, "no baseline agrees a finish, so there is nothing to un-complete")
        XCTAssertEqual(claims.first?.baseVersion, 0)
    }

    func test_EDGE_aRelistenThatOutlivedItsWindow_stillPushesItsNowPlayingClaim() async {
        // What a relisten tap leaves once its in-memory window has passed (or after a relaunch before
        // any ack): the library row is un-played, and the baseline is relisten-seeded `completed: true`.
        // Keying the gate on the baseline alone would silence this episode indefinitely.
        setLibraryPlayed(false)
        playerManager.playbackBaselines.recordAgreement(episodeUrl: audioUrl, version: 5, completed: true)
        playerManager.playbackBaselines.seedCompleted(episodeUrl: audioUrl, preActionValue: true)
        audioManager.currentItem = makeItem()

        await playerManager.syncNowPlayingToProServer()?.value

        let claims = nowPlayingClaims(await recorder.calls)
        XCTAssertEqual(claims.count, 1, "\(claims)")
        XCTAssertEqual(claims.first?.completed, false)
        XCTAssertEqual(claims.first?.baseVersion, 5)
    }

    // MARK: - A return to the top of Up Next is re-added only once the server says it isn't finished

    /// A parked episode set aside at 1200 s in this launch.
    private func parked(_ id: String) -> UltraParkedEpisode {
        UltraParkedEpisode(item: makeItem(id: id), position: 1200, playbackEventTime: Date(), observedThisLaunch: true)
    }

    /// Lets the tasks a call started run, so an absence is read after they had every chance to appear.
    private func letSpawnedTasksRun() async {
        for _ in 0..<2_000 { await Task.yield() }
    }

    /// A tapped run's hand-over finishes the episode it set aside when it was past its
    /// completion point (`completeParkedEpisode`): it is marked played, its completion goes to the outbox stamped now, and
    /// `DELETE /queue` takes its row, whether or not it is in Up Next. Nothing is read and nothing is re-added: `/queue/add`
    /// would un-complete it on every device, and no position goes out, because the completion carries it. Each row has its own
    /// library episode, since the outbox has no reset and a shared one would make the second row pass on the first row's entry.
    func test_completeParkedEpisode_marksItPlayed_deletesItsQueueRow_andNeitherReadsNorReAddsIt_table() async throws {
        // Completions queue only for a YourPods profile (audit 05.15).
        let profileId = "test-complete-parked-episode"
        activateYourPodsTestProfile(id: profileId, on: manager)
        defer {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
            UserDefaults.standard.removeObject(forKey: "serverProfiles")
            try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: profileId))
        }
        let podcast = try XCTUnwrap(episode(guid: "ep-3").podcast)
        context.insert(Episode(guid: "ep-4", title: "Episode 4", audioUrl: "https://example.com/ep-4.mp3",
                               pubDate: Date(), durationSeconds: 3600, podcast: podcast))
        try context.save()
        let rows: [(name: String, id: String, upNext: [String])] = [
            ("A is not in Up Next", "ep-3", []),
            ("A is also in Up Next", "ep-4", ["ep-4"]),
        ]
        for row in rows {
            await recorder.reset()
            await recorder.setReadsPerEpisode(true)
            audioManager.replaceQueue(row.upNext.map { makeItem(id: $0) })
            let url = "https://example.com/\(row.id).mp3"
            XCTAssertFalse(manager.pendingCompletionGuids().contains(row.id), "\(row.name): precondition: nothing is waiting in the outbox")
            XCTAssertFalse(episode(guid: row.id).isPlayed, "\(row.name): precondition: the library row is not played")

            playerManager.completeParkedEpisode(parked(row.id))
            await letSpawnedTasksRun()

            let deleted = await recorder.deletedFromQueue
            let added = await recorder.addedToQueue
            let reads = await recorder.readRequests
            let calls = await recorder.calls
            XCTAssertEqual(deleted, [url], "\(row.name): DELETE /queue takes the row")
            XCTAssertEqual(added, [], "\(row.name): /queue/add would un-complete it")
            XCTAssertEqual(reads, [], "\(row.name): nothing is read")
            XCTAssertFalse(audioManager.queue.contains { $0.id == row.id }, "\(row.name): it is out of Up Next")
            XCTAssertTrue(manager.pendingCompletionGuids().contains(row.id), "\(row.name): its completion waits in the outbox")
            XCTAssertTrue(episode(guid: row.id).isPlayed, "\(row.name): the library row is played")
            XCTAssertFalse(calls.contains { $0.episodeUrl == url && $0.completed == nil }, "\(row.name): no position push: \(calls)")
        }
    }

    /// Read-first re-add, as on the web. `/queue/add` un-completes the episode on every
    /// device unconditionally, and this device can be behind the server (another device finished the episode). So a return to
    /// the top of Up Next reads the server's row first (`GET /playback/current?episodeUrl=`) and sends the add only when the row
    /// says `completed: false`, or when there is no row (a 200 with `state: null`). On `completed: true` nothing is added, and the
    /// local return is undone while the episode is still where the return put it, so the membership push takes it off the
    /// server's queue as well. Anything else sends no add and keeps the local order: a failed read, a row that names no
    /// `completed` (absent is not false), or a client without the per-episode read. `/queue/sync` cannot un-complete, and the
    /// server filters completed rows out of queue answers, so a return nobody confirmed does no harm.
    ///
    /// `ep-3` is a library episode the listener has not finished here, so the local gate lets every row through to the read.
    /// Every row with a read holds it open first. The local return is already in place while the read is held, and nothing is
    /// added before it answers, so whatever the caller starts next (the next episode) never waits on the read.
    func test_parkedReturn_reAddsOnTheServer_onlyOnceTheServerSaysItIsNotFinished_table() async {
        struct Row {
            let name: String
            /// The client has the per-episode read.
            var reads = true
            let answer: NowPlayingPushRecorder.ReadAnswer
            /// The listener puts another episode at the top of Up Next while the read is held.
            var anotherRowGoesOnTopDuringTheRead = false
            /// Whether `/queue/add` goes out.
            let adds: Bool
            /// Up Next once the read has answered.
            let upNext: [String]
        }
        let rows: [Row] = [
            Row(name: "the server's row is not finished: the add goes out", answer: .row(completed: false), adds: true,
                upNext: ["ep-3"]),
            Row(name: "the server holds no row (200, state: null): the add goes out", answer: .noRow, adds: true,
                upNext: ["ep-3"]),
            Row(name: "the server's row is finished: no add, and the return is undone", answer: .row(completed: true),
                adds: false, upNext: []),
            Row(name: "EDGE: finished, but another episode went on top during the read: no add, and the episode stays put",
                answer: .row(completed: true), anotherRowGoesOnTopDuringTheRead: true, adds: false, upNext: ["ep-2", "ep-3"]),
            Row(name: "the read failed: offline", answer: .fails(URLError(.notConnectedToInternet)), adds: false,
                upNext: ["ep-3"]),
            Row(name: "the read failed: a 5xx", answer: .fails(YourPodsProError.serverError(503)), adds: false,
                upNext: ["ep-3"]),
            Row(name: "the read failed: a body that did not decode",
                answer: .fails(DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "not a playback answer"))),
                adds: false, upNext: ["ep-3"]),
            Row(name: "the read can't be made: an episode URL the client could not encode",
                answer: .fails(YourPodsProError.invalidURL), adds: false, upNext: ["ep-3"]),
            Row(name: "EDGE: a row that names no completed: absent is not false", answer: .row(completed: nil), adds: false,
                upNext: ["ep-3"]),
            Row(name: "a client without the per-episode read: nothing is read, nothing is added", reads: false, answer: .noRow,
                adds: false, upNext: ["ep-3"]),
        ]
        for row in rows {
            await recorder.reset()
            await recorder.setReadsPerEpisode(row.reads)
            await recorder.setReadAnswer(row.answer)
            await recorder.holdReads()
            audioManager.clearQueue()
            let episode = parked("ep-3")
            let url = episode.item.audioUrl

            playerManager.returnParkedEpisodeToTop(episode)

            XCTAssertEqual(audioManager.queue.map(\.id), ["ep-3"], "[\(row.name)] the local return is in place at once")
            if row.reads {
                await waitUntil("[\(row.name)] the read") { await recorder.readRequests == [url] }
                await letSpawnedTasksRun()
                let addedWhileHeld = await recorder.addedToQueue
                XCTAssertEqual(addedWhileHeld, [], "[\(row.name)] nothing is added before the server answers")
                XCTAssertEqual(audioManager.queue.map(\.id), ["ep-3"], "[\(row.name)] and the return does not wait on it")
                if row.anotherRowGoesOnTopDuringTheRead { audioManager.insertNext([makeItem(id: "ep-2")]) }
            }
            await recorder.releaseReads()
            if row.adds {
                await waitUntil("[\(row.name)] the re-add") { await recorder.addedToQueue.count == 1 }
            }
            await letSpawnedTasksRun()

            let reads = await recorder.readRequests
            XCTAssertEqual(reads, row.reads ? [url] : [], "[\(row.name)] the per-episode read")
            let added = await recorder.addedToQueue
            XCTAssertEqual(added, row.adds ? [url] : [], "[\(row.name)] /queue/add")
            XCTAssertEqual(audioManager.queue.map(\.id), row.upNext, "[\(row.name)] Up Next once the server has answered")
        }
    }

    /// The local gate (`parkedReturnSendsQueueAdd`) still decides first, and a return it stops reads nothing: a Sync-tier account
    /// may not write the server queue, and an episode finished here (the library row, else the agreed baseline) is never re-added.
    /// A noted relisten opens the gate as before, and then the read decides. The local return stays in every row.
    func test_parkedReturn_theLocalGateDecidesFirst_andAReturnItStopsReadsNothing_table() async {
        let rows: [(name: String, id: String, blocked: Bool, libraryPlayed: Bool?, agreedFinished: Bool, relisten: Bool,
                    readsAndAdds: Bool)] = [
            ("queue writes are blocked", "ep-1", true, false, false, false, false),
            ("finished here: the library row", "ep-1", false, true, false, false, false),
            ("finished here: no library row, the agreed baseline", "ep-9", false, nil, true, false, false),
            // Last: a noted relisten lives in memory for the rest of this test instance.
            ("control: a noted relisten opens the gate, and the read decides", "ep-1", false, true, false, true, true),
        ]
        for row in rows {
            await recorder.reset()
            await recorder.setReadsPerEpisode(true)
            await recorder.setReadAnswer(.row(completed: false))
            try? FileManager.default.removeItem(at: baselineFile)
            playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselineFile)
            audioManager.clearQueue()
            let episode = parked(row.id)
            let url = episode.item.audioUrl
            if let played = row.libraryPlayed { setLibraryPlayed(played, guid: row.id) }
            if row.agreedFinished { playerManager.playbackBaselines.recordAgreement(episodeUrl: url, version: 5, completed: true) }
            if row.relisten { manager.episodeActionSync.noteLocalRelisten(guid: row.id, audioUrl: url) }
            if row.blocked { settingsManager.recordProVerdict(isPro: false, account: nil) }
            defer { if row.blocked { settingsManager.forgetProVerdict() } }
            XCTAssertEqual(playerManager.queueWritesBlocked, row.blocked, "[\(row.name)] precondition: queue writes")

            playerManager.returnParkedEpisodeToTop(episode)

            if row.readsAndAdds {
                await waitUntil("[\(row.name)] the re-add") { await recorder.addedToQueue.count == 1 }
            }
            await letSpawnedTasksRun()
            let reads = await recorder.readRequests
            XCTAssertEqual(reads, row.readsAndAdds ? [url] : [], "[\(row.name)] the per-episode read")
            let added = await recorder.addedToQueue
            XCTAssertEqual(added, row.readsAndAdds ? [url] : [], "[\(row.name)] /queue/add")
            XCTAssertEqual(audioManager.queue.map(\.id), [row.id], "[\(row.name)] the local return stays")
        }
    }

    /// A client without the per-episode read (gPodder, and the protocol's default) can never use the answer, so a
    /// return to the top of Up Next asks the client first and looks nothing up: no main-actor SwiftData fetch for the local
    /// gate (`requeueGateLookups`), no read and no add. This runs on every Next that leaves an episode heard for 30 s or
    /// more, from the lock screen too. The control row is a client with the read: the gate looks the episode up once, then
    /// the read and the add go out as before.
    func test_parkedReturn_aClientWithoutThePerEpisodeRead_looksNothingUp_andReadsNothing_table() async {
        let rows: [(name: String, reads: Bool, lookups: Int)] = [
            ("a client without the per-episode read (gPodder): no gate lookup, no read", false, 0),
            ("control: a client with the read looks the episode up once, then reads and adds", true, 1),
        ]
        for row in rows {
            await recorder.reset()
            await recorder.setReadsPerEpisode(row.reads)
            await recorder.setReadAnswer(.row(completed: false))
            audioManager.clearQueue()
            let episode = parked("ep-3")
            let url = episode.item.audioUrl
            let lookupsBefore = playerManager.requeueGateLookups

            playerManager.returnParkedEpisodeToTop(episode)

            if row.reads {
                await waitUntil("[\(row.name)] the re-add") { await recorder.addedToQueue.count == 1 }
            }
            await letSpawnedTasksRun()
            XCTAssertEqual(playerManager.requeueGateLookups - lookupsBefore, row.lookups, "[\(row.name)] the local gate's lookups")
            let reads = await recorder.readRequests
            XCTAssertEqual(reads, row.reads ? [url] : [], "[\(row.name)] the per-episode read")
            let added = await recorder.addedToQueue
            XCTAssertEqual(added, row.reads ? [url] : [], "[\(row.name)] /queue/add")
            XCTAssertEqual(audioManager.queue.map(\.id), ["ep-3"], "[\(row.name)] the local return stays")
        }
    }

    // MARK: - Next that leaves an episode at the top re-adds it the same way

    /// Under the read-first rule: when Next leaves an episode heard for 30 s or more at the
    /// top of Up Next, the local return is immediate, and the server hears of it through the helper a parked return uses
    /// (`requeueUnlessFinished`): the local gate, the episode's own row, then `/queue/add` to the top only when that row says it
    /// is not finished (or there is none). On `completed: true` nothing is added and the return is undone, mark and all. An
    /// episode heard for less than 30 s is dropped as before: nothing is read and nothing is added. Next with nothing below
    /// pauses the episode in place and keeps the count, so once a row arrives the next Next leaves it the same way. Next onto a
    /// clip run is `UltraUpNextScenarioTests.test_Scenario_nextOntoAClipRow_returnsAHeardAOnTop_andTheRunContinuesBelowIt_table`.
    ///
    /// `ep-3` is a library episode the listener has not finished here, so the local gate lets it through to the read. The row
    /// below is a local file loaded paused, so the load needs no network.
    func test_nextThatLeavesAnEpisode_reAddsItOnlyOnceTheServerSaysItIsNotFinished_table() async throws {
        struct Row {
            let name: String
            let heard: TimeInterval
            /// Next first finds nothing below and pauses in place; the row below arrives before the Next under test.
            var nothingBelowFirst = false
            var answer: NowPlayingPushRecorder.ReadAnswer = .noRow
            let reads: Bool
            let adds: Bool
            /// Up Next once the server has answered.
            let upNext: [String]
        }
        let rows: [Row] = [
            Row(name: "heard 45 s, a row below: left at the top, read, then /queue/add", heard: 45, reads: true, adds: true,
                upNext: ["ep-3"]),
            Row(name: "heard 29.5 s: dropped as before, nothing read or added", heard: 29.5, reads: false, adds: false,
                upNext: []),
            Row(name: "heard 45 s, nothing below at first, then a row arrives and Next again: left, read, then /queue/add",
                heard: 45, nothingBelowFirst: true, reads: true, adds: true, upNext: ["ep-3"]),
            Row(name: "heard 45 s, the server says finished: no add, and the episode leaves the top again", heard: 45,
                answer: .row(completed: true), reads: true, adds: false, upNext: []),
        ]
        let media = try PlayableAudioFixture()
        defer { media.cleanUp() }
        for row in rows {
            audioManager.stop()
            audioManager.clearQueue()
            await recorder.reset()
            await recorder.setReadsPerEpisode(true)
            await recorder.setReadAnswer(row.answer)
            let left = makeItem(id: "ep-3")
            var below = makeItem(id: "ep-2")
            below.positionSeconds = 0
            below.localFileUrl = media.url
            audioManager.currentItem = left
            audioManager.testableSetPlaybackState(position: 30, duration: 3600)
            audioManager.setHeardSinceStartForTest(row.heard)
            if row.nothingBelowFirst {
                XCTAssertNil(audioManager.skipToNext(autoPlay: false, intent: .byPosition), "[\(row.name)] precondition: nothing below")
                XCTAssertEqual(audioManager.currentItem?.id, "ep-3", "[\(row.name)] precondition: paused in place")
            }
            audioManager.appendToQueue([below])

            await audioManager.skipToNext(autoPlay: false, intent: .byPosition)?.value

            XCTAssertEqual(audioManager.currentItem?.id, "ep-2", "[\(row.name)] the row below plays")
            if row.adds {
                await waitUntil("[\(row.name)] the re-add") { await recorder.addedToQueue.count == 1 }
            } else if row.reads {
                await waitUntil("[\(row.name)] the read") { await recorder.readRequests == [left.audioUrl] }
            }
            await letSpawnedTasksRun()
            let reads = await recorder.readRequests
            XCTAssertEqual(reads, row.reads ? [left.audioUrl] : [], "[\(row.name)] the per-episode read")
            let added = await recorder.addedToQueue
            XCTAssertEqual(added, row.adds ? [left.audioUrl] : [], "[\(row.name)] /queue/add")
            XCTAssertEqual(audioManager.queue.map(\.id), row.upNext, "[\(row.name)] Up Next once the server has answered")
            XCTAssertEqual(audioManager.leftByNext, Set(row.upNext), "[\(row.name)] the mark goes with the row")
        }
        audioManager.stop()
    }

    // MARK: - A parked episode returns its place if it was heard, and a stop with no position if it was only played

    /// A parked episode's place goes out on its
    /// return only if its playhead was heard in this launch: a play or a load stamps the launch observed before any
    /// audio, and a return must not push a snapshot the media never held. But a Play is a now-playing claim, and a
    /// clip run claims nothing for A, so an episode played and set aside before its audio started now returns with the flags-only stop:
    /// not playing, no position, no `completed`, stamped at the stash's instant, which the session's own pause of an episode
    /// meant to play stamps (the instant A was set aside). It used to push nothing, which left A's claim on the server for the
    /// whole run, and for good if nothing claimed after it. An episode nothing in this launch stamped, and one only adopted
    /// here, still push nothing and owe no stop (no claim of ours to end, whatever its playhead). A Play after an adopt
    /// is the listener's act, so that one returns with the stop.
    ///
    /// The verdict is built where the engine's stash is read (`parkedEpisode`), so this goes through a real session, read as
    /// the driver reads it once the run has started and returned as the driver returns it, after the session ends. The rows
    /// share the engine and a session's end puts its stash's flags back, so the row nothing stamped runs first. A Play is its
    /// intent (`setWantsPlaybackForTest(true)`) beside a playhead nobody heard: `play()` would start a cold-start load of a URL
    /// this class does not hold. The local return is the same in every row.
    func test_aParkedReturn_pushesItsPlaceOnlyIfItsPlayheadWasHeard_table() async throws {
        enum Push: Equatable {
            case nothing
            case place(TimeInterval)
            case stopWithNoPosition
        }
        struct Row {
            let name: String
            /// What this launch did to the episode before a clip set it aside.
            let arrange: @MainActor (AudioManager) -> Void
            /// The stash's "observed this launch": anything in this launch stamped the episode.
            let stamped: Bool
            /// Its playhead was heard.
            let heard: Bool
            let adoptedOnly: Bool
            let push: Push
        }
        let rows: [Row] = [
            Row(name: "never stamped: restored, nothing in this launch touched it",
                arrange: { $0.setPositionAwaitsObservationForTest(true) },
                stamped: false, heard: false, adoptedOnly: false, push: .nothing),
            Row(name: "played but never heard: Play pressed, its audio not started", arrange: {
                    $0.seek(to: 1200)   // a stamp in this launch
                    $0.setPositionAwaitsObservationForTest(true)   // beside a playhead nobody heard
                    $0.setWantsPlaybackForTest(true)   // the press: meant to play
                }, stamped: true, heard: false, adoptedOnly: false, push: .stopWithNoPosition),
            Row(name: "control: heard", arrange: { $0.seek(to: 1200) },
                stamped: true, heard: true, adoptedOnly: false, push: .place(1200)),
            Row(name: "adopt-only: another device's row, with the instant it was heard",
                arrange: { $0.adoptRemotePosition(1200, eventTime: Date(timeIntervalSinceNow: -60)) },
                stamped: true, heard: true, adoptedOnly: true, push: .nothing),
            Row(name: "EDGE: adopt-only over a playhead nobody heard (an adopt with no instant): adopt-only wins over the stop", arrange: {
                    $0.setPositionAwaitsObservationForTest(true)
                    $0.adoptRemotePosition(1200, eventTime: nil)
                }, stamped: true, heard: false, adoptedOnly: true, push: .nothing),
            Row(name: "adopted, then Play before any audio: the press is the listener's act", arrange: {
                    $0.setPositionAwaitsObservationForTest(true)
                    $0.adoptRemotePosition(1200, eventTime: nil)
                    $0.setWantsPlaybackForTest(true)
                }, stamped: true, heard: false, adoptedOnly: false, push: .stopWithNoPosition),
        ]
        for row in rows {
            audioManager.clearQueue()
            let item = makeItem(id: "ep-3")
            audioManager.currentItem = item
            row.arrange(audioManager)
            let sessionBegins = Date()
            audioManager.beginSegmentSession()
            XCTAssertEqual(audioManager.segmentSession?.playbackObservedThisLaunch, row.stamped,
                           "[\(row.name)] precondition: whether the stash says this launch stamped the episode")
            let parked = try XCTUnwrap(playerManager.parkedEpisode, "[\(row.name)] precondition: the session set the episode aside")
            audioManager.endSegmentSession(restoringParked: false)   // the run is over: the head is an episode
            await recorder.reset()

            playerManager.returnParkedEpisodeToTop(parked)
            if row.push != .nothing {
                await waitUntil("[\(row.name)] the parked episode's push") {
                    await recorder.calls.contains { $0.episodeUrl == item.audioUrl && $0.nowPlaying == false }
                }
            }
            await letSpawnedTasksRun()

            XCTAssertEqual(parked.observedThisLaunch, row.heard, "[\(row.name)] the parked verdict: heard")
            XCTAssertEqual(parked.claimedButUnheard, row.stamped && !row.heard, "[\(row.name)] the parked verdict: played but unheard")
            XCTAssertEqual(parked.adoptedOnly, row.adoptedOnly, "[\(row.name)] the parked verdict: only adopted here")
            let stops = await recorder.calls.filter { $0.episodeUrl == item.audioUrl && $0.nowPlaying == false }
            switch row.push {
            case .nothing:
                XCTAssertEqual(stops, [], "[\(row.name)] no claim of ours to end, so nothing is pushed")
                XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: playerManager.stopOutboxOwner ?? ""), [],
                               "[\(row.name)] and no stop is owed")
            case .place(let position):
                XCTAssertEqual(stops.map(\.positionSec), [position], "[\(row.name)] its place, once")
                XCTAssertEqual(stops.map(\.clientUpdatedAt), [parked.playbackEventTime], "[\(row.name)] at the stash's instant")
            case .stopWithNoPosition:
                XCTAssertEqual(stops.count, 1, "[\(row.name)] exactly one stop: \(stops)")
                XCTAssertEqual(stops.map(\.positionSec), [nil],
                               "[\(row.name)] no position: never the snapshot its media did not hold yet")
                XCTAssertEqual(stops.map(\.completed), [nil], "[\(row.name)] no completed: a stop that is not a finish")
                XCTAssertEqual(stops.map(\.clientUpdatedAt), [parked.playbackEventTime], "[\(row.name)] at the stash's instant")
                XCTAssertGreaterThanOrEqual(parked.playbackEventTime, sessionBegins,
                                            "[\(row.name)] the stash's instant is the session's own pause: the instant A was set aside")
            }
            XCTAssertEqual(audioManager.queue.map(\.id), ["ep-3"], "[\(row.name)] the local return is the same either way")
        }
    }
}

// MARK: - Test doubles

/// Records every `syncPlayback` call, and every `addToQueue` call (the episode URLs), and answers `nil` to a push (a server
/// with nothing to say about CAS) unless `answersAccepted` is set. With `readsPerEpisode` set it also has the per-episode read
/// (`GET /playback/current?episodeUrl=`), which records each request and gives `readAnswer`, held open while `holdReads()`.
actor NowPlayingPushRecorder: SyncClient {
    /// What the per-episode read answers.
    enum ReadAnswer: Sendable {
        /// The server's row, naming `completed` (nil: the row names no `completed`).
        case row(completed: Bool?)
        /// A 200 with `state: null`: the server holds no row for the episode.
        case noRow
        /// The read threw: offline, a 5xx, a body that did not decode, an episode URL the client could not encode.
        case fails(any Error)
    }
    struct Call: Equatable, CustomStringConvertible {
        let episodeUrl: String
        let nowPlaying: Bool?
        let completed: Bool?
        let baseVersion: Int64?
        let positionSec: Double?
        let clientUpdatedAt: Date?
        var description: String {
            "(\(episodeUrl), nowPlaying: \(String(describing: nowPlaying)), completed: \(String(describing: completed)), baseVersion: \(String(describing: baseVersion)), positionSec: \(String(describing: positionSec)), clientUpdatedAt: \(String(describing: clientUpdatedAt)))"
        }
    }

    private(set) var calls: [Call] = []
    /// The episode URLs sent to `addToQueue` (POST /queue/add), in order.
    private(set) var addedToQueue: [String] = []
    /// The episode URLs sent to `deleteQueueItem` (DELETE /queue), in order.
    private(set) var deletedFromQueue: [String] = []
    /// When true, `syncPlayback` acks the push at version 6 with no `completed` and no position: an ack from a server
    /// predating the `completed` field, so the coordinator records `ack.completed ?? local.completed`.
    private(set) var answersAccepted = false
    /// Whether this client has the per-episode read (`supportsPlaybackReconciliation`). Off by default: the protocol's own default.
    private(set) var readsPerEpisode = false
    /// The episode URLs `getPlaybackState(episodeUrl:)` was asked for, in order, recorded before a held read parks.
    private(set) var readRequests: [String] = []
    private var readAnswer: ReadAnswer = .noRow
    private var holdsReads = false
    private var heldReads: [CheckedContinuation<Void, Never>] = []
    func reset() {
        calls = []
        addedToQueue = []
        deletedFromQueue = []
        answersAccepted = false
        readsPerEpisode = false
        readRequests = []
        readAnswer = .noRow
        releaseReads()
    }
    func setAnswersAccepted(_ value: Bool) { answersAccepted = value }
    func setReadsPerEpisode(_ value: Bool) { readsPerEpisode = value }
    func setReadAnswer(_ answer: ReadAnswer) { readAnswer = answer }
    func holdReads() { holdsReads = true }
    func releaseReads() {
        holdsReads = false
        heldReads.forEach { $0.resume() }
        heldReads = []
    }

    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }
    var supportsPlaybackReconciliation: Bool { readsPerEpisode }

    /// Must stay byte-identical to the `SyncClient` requirement: any difference silently binds the protocol's `nil` default.
    func getPlaybackState(episodeUrl: String) async throws -> ProPlaybackState? {
        readRequests.append(episodeUrl)
        if holdsReads {
            await withCheckedContinuation { heldReads.append($0) }
        }
        switch readAnswer {
        case .noRow:
            return nil
        case .fails(let error):
            throw error
        case .row(let completed):
            return ProPlaybackState(
                podcastUrl: "https://example.com/feed.xml", episodeUrl: episodeUrl, episodeGuid: nil, positionSec: 1500,
                durationSec: 3600, title: nil, podcastTitle: nil, artUrl: nil, updatedAt: nil, nowPlaying: false,
                completed: completed, hidden: nil, version: 7)
        }
    }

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
        calls.append(Call(episodeUrl: episodeUrl, nowPlaying: nowPlaying, completed: completed, baseVersion: baseVersion,
                          positionSec: positionSec, clientUpdatedAt: clientUpdatedAt))
        guard answersAccepted else { return nil }
        return ProPlaybackSyncResponse(
            count: 1,
            accepted: [.init(episodeUrl: episodeUrl, version: 6, completed: nil, positionSec: nil)],
            conflicts: [])
    }

    @discardableResult
    func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? {
        addedToQueue.append(item.episodeUrl)
        return 1
    }

    // MARK: - Unused protocol stubs
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: items, droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func deleteQueueItem(episodeUrl: String) async throws { deletedFromQueue.append(episodeUrl) }
}

/// A relisten write the test releases: `sendRelistenWrite` holds every playback push for the
/// episode until it returns.
@MainActor
private final class WriteGate {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

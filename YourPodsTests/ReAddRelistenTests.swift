import XCTest
import SwiftData
@testable import YourPods

/// TDD tests for re-add un-completes (iOS) + mark-unplayed propagates to Pro.
///
/// Two paths wired:
/// A) Re-adding a played episode to the queue clears local played state and tells the
///    server additively via /queue/add (which server-side also un-completes the episode).
/// B) Standalone "mark unplayed" (PodcastManager.markEpisodeAsUnplayed) now fires an
///    uncompletePlayback POST to Pro so other devices pick up the cleared state.
///    (gPodder already gets an action:"new" outbox row — unchanged.)
///
/// Section C covers the *receiving* half of the gPodder story: a pulled
/// `action:"new"` must clear played state here, and must never undo newer local state.
@MainActor
final class ReAddRelistenTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var podcastManager: PodcastManager!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    private let testProfileId = "test-readdrelisten"
    private var originalSavedProfiles: Data?

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
        // Set active profile so loadSubscriptions works correctly
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        originalSavedProfiles = UserDefaults.standard.data(forKey: "serverProfiles")
        var profiles = ServerProfile.loadSaved().filter { $0.id != testProfileId }
        profiles.append(ServerProfile(id: testProfileId, name: "Relisten regression",
            baseUrl: "https://relisten.example.test", username: "listener", profileType: .yourpodsPro))
        UserDefaults.standard.set(try JSONEncoder().encode(profiles), forKey: "serverProfiles")
        // The completion outbox is persisted to a profile-scoped file and reloaded at
        // PodcastManager init. Section E asserts that a CarPlay replay leaves NOTHING in
        // it — an entry left behind by an earlier run of this class (which is exactly
        // what the pre-fix behaviour writes) would otherwise decide the assertion.
        try? FileManager.default.removeItem(
            at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: testProfileId)
        )
        // The baseline-seeding tests assert what got seeded into the CAS baseline store,
        // profile-scoped the same way — same leak risk as the two files above.
        try? FileManager.default.removeItem(
            at: PlaybackBaselineStore.fileURL(forProfile: testProfileId)
        )
        try? FileManager.default.removeItem(
            at: PlaybackBaselineStore.sharedStopsFileURL
        )
        try? FileManager.default.removeItem(
            at: PlaybackBaselineStore.sharedDismissedFileURL
        )
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        podcastManager = PodcastManager(modelContext: context)
        // The saved profile above is a YourPods one; completions queue only where the manager can see that (audit 05.15).
        podcastManager.settingsManager = SettingsManager()
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = podcastManager
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        UserDefaults.standard.set(originalSavedProfiles, forKey: "serverProfiles")
        originalSavedProfiles = nil
        UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(testProfileId)")
        UserDefaults.standard.removeObject(forKey: "lastEpisodeActionSync_\(testProfileId)")
        // Section C seeds the action map, which persists to a profile-scoped file.
        // Left behind it would leak into the next RUN of this class, not just the
        // next test — clear both the in-memory map and the file.
        podcastManager?.episodeActionSync.clearActionMapAndConflicts()
        try? FileManager.default.removeItem(
            at: EpisodeActionSyncService.actionMapFileURL(forProfile: testProfileId)
        )
        try? FileManager.default.removeItem(
            at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: testProfileId)
        )
        try? FileManager.default.removeItem(
            at: PlaybackBaselineStore.fileURL(forProfile: testProfileId)
        )
        try? FileManager.default.removeItem(
            at: PlaybackBaselineStore.sharedStopsFileURL
        )
        try? FileManager.default.removeItem(
            at: PlaybackBaselineStore.sharedDismissedFileURL
        )
        playerManager = nil
        audioManager = nil
        podcastManager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    /// Insert a podcast + episode into the SwiftData context and load it into PodcastManager.
    @discardableResult
    private func insertEpisode(
        guid: String = "ep-guid-1",
        isPlayed: Bool = false,
        listenedSeconds: Int = 0
    ) -> (Podcast, Episode) {
        let podcast = Podcast(url: "https://example.com/feed.xml", title: "Test Podcast")
        context.insert(podcast)
        let episode = Episode(
            guid: guid,
            title: "Test Episode \(guid)",
            audioUrl: "https://example.com/\(guid).mp3",
            durationSeconds: 3600,
            podcast: podcast
        )
        episode.isPlayed = isPlayed
        episode.listenedSeconds = listenedSeconds
        context.insert(episode)
        try! context.save()
        // Associate podcast with the active profile so loadSubscriptions includes it
        podcastManager.associateWithCurrentProfile(url: podcast.url)
        // Wire it into PodcastManager's in-memory subscriptions list
        podcastManager.loadSubscriptions()
        return (podcast, episode)
    }

    // MARK: - A: Re-add of played episode clears local played state

    /// Test A — re-adding a played episode must clear isPlayed and listenedSeconds locally.
    func test_addToQueue_playedEpisode_clearsLocalPlayed() {
        let (_, episode) = insertEpisode(isPlayed: true, listenedSeconds: 3600)
        XCTAssertTrue(episode.isPlayed, "Precondition: episode must start as played")

        playerManager.addToQueue(episode, playNext: false)

        XCTAssertFalse(episode.isPlayed,
                       "Re-adding a played episode must clear isPlayed")
        XCTAssertEqual(episode.listenedSeconds, 0,
                       "Re-adding a played episode must reset listenedSeconds to 0")
    }

    /// Test B — re-adding a played episode fires addToQueue on the Pro sync client.
    func test_addToQueue_playedEpisode_callsClientAddToQueue() async {
        let spy = ReAddSyncSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let (_, episode) = insertEpisode(guid: "ep-relisten-1", isPlayed: true, listenedSeconds: 3600)

        let expectation = XCTestExpectation(description: "spy.addToQueue called")
        await spy.setAddToQueueFulfillment(expectation)

        playerManager.addToQueue(episode, playNext: false)

        await fulfillment(of: [expectation], timeout: 2)

        let calledGuids = await spy.addedQueueGuids
        XCTAssertTrue(calledGuids.contains("ep-relisten-1"),
                      "addToQueue should call the sync client with the episode guid; got \(calledGuids)")
    }

    /// A relisten re-add on a profile with no queue sync (gPodder, Nextcloud) sends nothing, so
    /// its acknowledgement can never be consumed: only a canonical queue push drains them, and
    /// those are gated on `supportsQueueSync`. Each one would live for the whole process, holding
    /// the old client, and a later Pro profile's push would find the stale entries.
    func test_addToQueue_playedEpisode_onAClientWithoutQueueSync_leavesNoAcknowledgement() async throws {
        let client = CASMockSyncClient()   // supportsQueueSync == false, like GPodderClient
        playerManager.setSyncClient(client, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        let (_, episode) = insertEpisode(guid: "ep-gpodder-relisten", isPlayed: true, listenedSeconds: 3600)
        let audioUrl = try XCTUnwrap(episode.audioUrl)

        playerManager.addToQueue(episode, playNext: false)

        let deadline = Date().addingTimeInterval(5)
        while playerManager.hasPendingRelistenWrite(episodeUrl: audioUrl) && Date() < deadline {
            await Task.yield()
        }
        XCTAssertFalse(playerManager.hasPendingRelistenWrite(episodeUrl: audioUrl),
                       "precondition: the relisten write finished")
        XCTAssertEqual(playerManager.episodeAddAcknowledgementCount, 0,
                       "an acknowledgement nothing will ever consume was left behind")
    }

    /// Test C — re-adding an UNPLAYED episode must NOT fire addToQueue on the Pro sync client.
    func test_addToQueue_unplayedEpisode_doesNotCallClientAddToQueue() async {
        let spy = ReAddSyncSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")

        let (_, episode) = insertEpisode(guid: "ep-unplayed-1", isPlayed: false, listenedSeconds: 0)

        playerManager.addToQueue(episode, playNext: false)

        // No Task is created for unplayed episodes (the `if wasPlayed` guard short-circuits),
        // so no sleep is needed — the assertion is deterministically immediate.
        let calledGuids = await spy.addedQueueGuids
        XCTAssertTrue(calledGuids.isEmpty,
                      "addToQueue must NOT fire server call for an unplayed episode; got \(calledGuids)")
    }

    // MARK: - A2: a free account re-queues through /playback/uncomplete

    /// Queue sync is Pro-only (per the sync contract), so a free device may not call
    /// /queue/add — but completion state syncs on every tier, and the re-queue still
    /// has to un-complete the episode on the server. Free sends /playback/uncomplete,
    /// stamped with the moment of the re-queue, instead.
    func test_addToQueue_playedEpisode_onAFreeAccount_uncompletesInsteadOfQueueAdd() async {
        playerManager.settingsManager = SettingsManager()
        defer { UserDefaults.standard.removeObject(forKey: "proQueueServerVerdict") }
        let spy = ReAddSyncSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.recordQueueEntitlement(isPro: false)
        let (podcast, episode) = insertEpisode(guid: "ep-free-relisten", isPlayed: true, listenedSeconds: 3600)

        let uncompleted = XCTestExpectation(description: "uncompletePlayback")
        await spy.setUncompleteFulfillment(uncompleted)
        let before = Date()
        playerManager.addToQueue(episode, playNext: false)
        let after = Date()
        await fulfillment(of: [uncompleted], timeout: 2)

        let calls = await spy.uncompletePlaybackCalls
        XCTAssertEqual(calls.count, 1, "exactly one /playback/uncomplete")
        XCTAssertEqual(calls.first?.podcastUrl, podcast.url)
        XCTAssertEqual(calls.first?.episodeGuid, "ep-free-relisten")
        let stamp = try? XCTUnwrap(calls.first?.clientUpdatedAt, "clientUpdatedAt must be sent")
        if let stamp {
            XCTAssertTrue(stamp >= before && stamp <= after,
                          "clientUpdatedAt must be the moment of the re-queue; got \(stamp)")
        }
        let added = await spy.addedQueueGuids
        XCTAssertTrue(added.isEmpty, "a free account must never POST /queue/add; got \(added)")
    }

    /// EDGE: /playback/uncomplete zeroes the server playhead, so only a
    /// COMPLETED episode may take that path. A part-listened re-queue on a free
    /// account sends nothing and keeps its position.
    func test_addToQueue_partListenedEpisode_onAFreeAccount_sendsNothing_andKeepsPosition() async {
        playerManager.settingsManager = SettingsManager()
        defer { UserDefaults.standard.removeObject(forKey: "proQueueServerVerdict") }
        let spy = ReAddSyncSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.recordQueueEntitlement(isPro: false)
        let (_, episode) = insertEpisode(guid: "ep-free-partial", isPlayed: false, listenedSeconds: 600)

        let anyCall = XCTestExpectation(description: "no server call")
        anyCall.isInverted = true
        await spy.setUncompleteFulfillment(anyCall)
        playerManager.addToQueue(episode, playNext: false)
        await fulfillment(of: [anyCall], timeout: 0.5)

        let calls = await spy.uncompletePlaybackCalls
        let added = await spy.addedQueueGuids
        XCTAssertTrue(calls.isEmpty, "a part-listened episode must never be un-completed; got \(calls.count)")
        XCTAssertTrue(added.isEmpty, "a free account must never POST /queue/add; got \(added)")
        XCTAssertEqual(episode.listenedSeconds, 600, "the saved position must survive the re-queue")
    }

    /// Pro is unchanged: /queue/add alone (it un-completes server-side), no uncomplete.
    func test_addToQueue_playedEpisode_onAProAccount_usesQueueAdd_notUncomplete() async {
        playerManager.settingsManager = SettingsManager()
        defer { UserDefaults.standard.removeObject(forKey: "proQueueServerVerdict") }
        let spy = ReAddSyncSpy()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.recordQueueEntitlement(isPro: true)
        let (_, episode) = insertEpisode(guid: "ep-pro-relisten", isPlayed: true, listenedSeconds: 3600)

        let added = XCTestExpectation(description: "addToQueue")
        await spy.setAddToQueueFulfillment(added)
        playerManager.addToQueue(episode, playNext: false)
        await fulfillment(of: [added], timeout: 2)

        let guids = await spy.addedQueueGuids
        let calls = await spy.uncompletePlaybackCalls
        XCTAssertEqual(guids, ["ep-pro-relisten"])
        XCTAssertTrue(calls.isEmpty, "Pro must not double-POST uncomplete alongside /queue/add")
    }

    // MARK: - B: markEpisodeAsUnplayed propagates uncompletePlayback to Pro

    /// Test D — markEpisodeAsUnplayed must call uncompletePlayback on the sync client.
    func test_markEpisodeAsUnplayed_callsUncompletePlayback() async {
        let spy = ReAddSyncSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")

        let (podcast, episode) = insertEpisode(guid: "ep-unplay-1", isPlayed: true, listenedSeconds: 600)

        let expectation = XCTestExpectation(description: "spy.uncompletePlayback called")
        await spy.setUncompleteFulfillment(expectation)

        podcastManager.markEpisodeAsUnplayed(podcastUrl: podcast.url, episodeGuid: episode.guid)

        await fulfillment(of: [expectation], timeout: 2)

        let calls = await spy.uncompletePlaybackCalls
        XCTAssertFalse(calls.isEmpty, "uncompletePlayback must be called")
        if let call = calls.first {
            XCTAssertEqual(call.podcastUrl, podcast.url,
                           "uncompletePlayback podcastUrl must match")
            XCTAssertEqual(call.episodeGuid, episode.guid,
                           "uncompletePlayback episodeGuid must match")
        }
    }

    /// Test E — markEpisodeAsUnplayed must clear isPlayed and listenedSeconds locally.
    func test_markEpisodeAsUnplayed_clearsLocalState() {
        let (podcast, episode) = insertEpisode(isPlayed: true, listenedSeconds: 600)
        XCTAssertTrue(episode.isPlayed, "Precondition: episode is played")

        podcastManager.markEpisodeAsUnplayed(podcastUrl: podcast.url, episodeGuid: episode.guid)

        XCTAssertFalse(episode.isPlayed,
                       "markEpisodeAsUnplayed must clear isPlayed")
        XCTAssertEqual(episode.listenedSeconds, 0,
                       "markEpisodeAsUnplayed must reset listenedSeconds")
    }

    // MARK: - The tap seeds the CAS baseline's `completed` with the PRE-action value

    /// The sync contract's exemption: an unacked local `completed` transition must win
    /// outright on a later conflict. That only works if `resolveCompleted` can tell which
    /// side acted — which needs a baseline whose `syncedCompleted` reflects what was true
    /// BEFORE this tap, not after. Same back-reference note as the CarPlay test above:
    /// production wires this through `YourPodsApp`; the harness must do it explicitly.
    func test_markEpisodeAsUnplayed_seedsBaselineWithPreActionValue() {
        podcastManager.playerManager = playerManager
        let spy = ReAddSyncSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")

        let (podcast, episode) = insertEpisode(guid: "ep-seed-unplay", isPlayed: true, listenedSeconds: 600)
        let audioUrl = "https://example.com/ep-seed-unplay.mp3"

        XCTAssertNil(playerManager.playbackBaselines.baseline(for: audioUrl),
                    "precondition: no baseline yet")

        podcastManager.markEpisodeAsUnplayed(podcastUrl: podcast.url, episodeGuid: episode.guid)

        let baseline = playerManager.playbackBaselines.baseline(for: audioUrl)
        XCTAssertEqual(baseline?.syncedCompleted, true,
                       "seeded with the PRE-action value (still played when the tap happened) — a later conflict must attribute the un-complete to THIS device, not treat the baseline's absence as license to OR it back to true")
    }

    /// The mirror direction: marking an episode played seeds `false` (its pre-action
    /// state), so a later conflict attributes a lost completion push to this device too.
    func test_markEpisodeAsPlayed_seedsBaselineWithPreActionValue() {
        podcastManager.playerManager = playerManager
        let spy = ReAddSyncSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")

        let (podcast, episode) = insertEpisode(guid: "ep-seed-play", isPlayed: false, listenedSeconds: 0)
        let audioUrl = "https://example.com/ep-seed-play.mp3"

        podcastManager.markEpisodeAsPlayed(podcastUrl: podcast.url, episodeGuid: episode.guid)

        let baseline = playerManager.playbackBaselines.baseline(for: audioUrl)
        XCTAssertEqual(baseline?.syncedCompleted, false,
                       "seeded with the PRE-action value (still unplayed when the tap happened)")
    }

    /// Seeding must not fabricate a version: it is the SAME `0` sentinel
    /// `baseVersionForPush` already sends for "never agreed", so the wire behaviour of the
    /// next push is unchanged — only the LOCAL attribution on a future conflict differs.
    func test_markEpisodeAsUnplayed_seededBaseline_carriesTheZeroSentinelVersion() {
        podcastManager.playerManager = playerManager
        let spy = ReAddSyncSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")

        let (podcast, episode) = insertEpisode(guid: "ep-seed-version", isPlayed: true, listenedSeconds: 600)
        podcastManager.markEpisodeAsUnplayed(podcastUrl: podcast.url, episodeGuid: episode.guid)

        XCTAssertEqual(
            playerManager.playbackBaselines.baseline(for: "https://example.com/ep-seed-version.mp3")?.syncedVersion,
            0
        )
    }

    // MARK: - C: Pulled action:"new" clears played state (gPodder / Nextcloud)

    // Helpers for section C.

    /// Insert one podcast carrying `guids` as episodes, all played to the end.
    /// One podcast, N episodes — several podcasts sharing a URL would collide in
    /// the subscriptions list.
    @discardableResult
    private func insertPlayedEpisodes(_ guids: [String], feed: String = "https://example.com/feed.xml") -> Podcast {
        let podcast = Podcast(url: feed, title: "Test Podcast")
        context.insert(podcast)
        for guid in guids {
            let episode = Episode(
                guid: guid,
                title: "Test Episode \(guid)",
                audioUrl: "https://example.com/\(guid).mp3",
                durationSeconds: 3600,
                podcast: podcast
            )
            episode.isPlayed = true
            episode.listenedSeconds = 3600
            context.insert(episode)
        }
        try! context.save()
        podcastManager.associateWithCurrentProfile(url: podcast.url)
        podcastManager.loadSubscriptions()
        return podcast
    }

    /// The state the pull merge leaves behind: guid → latest known action.
    private func seedActionMap(_ entries: [String: EpisodeAction]) {
        podcastManager.episodeActionSync.replaceActionMap(entries)
    }

    private func action(
        _ verb: String,
        guid: String,
        timestamp: Int,
        position: Int? = nil,
        device: String = "other-device"
    ) -> EpisodeAction {
        EpisodeAction(
            podcast: "https://example.com/feed.xml",
            episode: "https://example.com/\(guid).mp3",
            guid: guid,
            action: verb,
            timestamp: timestamp,
            position: position,
            started: 0,
            total: 3600,
            device: device
        )
    }

    /// Re-read from the main context. The live apply path writes on SyncStore's
    /// background context, so assert on a fresh fetch rather than on the object
    /// reference captured at insert time.
    private func refetch(_ guid: String) -> Episode? {
        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })
        return (try? context.fetch(descriptor))?.first
    }

    /// The live apply path (`applyEpisodeActionsAsync` → SyncStore, which is
    /// what `GPodderSyncOrchestrator` runs) must honour a pulled `action:"new"`.
    /// Nextcloud's gpoddersync returns the verb uppercased, and omits `position`
    /// on a "new" row, so this is the exact wire shape.
    ///
    /// Strategy is `.ask` — the shipped default (`SettingsManager.syncConflictStrategy`).
    /// A "new" is an explicit un-complete, not a position report, so it must apply
    /// under every strategy; gating it on `.serverWins` would leave the default
    /// configuration broken.
    func test_pulledNewAction_marksEpisodeUnplayed_onLiveApplyPath() async {
        insertPlayedEpisodes(["ep-new-live"])
        seedActionMap(["ep-new-live": action("NEW", guid: "ep-new-live", timestamp: 2000)])

        _ = await podcastManager.applyEpisodeActionsAsync(strategy: .ask)

        let applied = refetch("ep-new-live")
        XCTAssertEqual(applied?.isPlayed, false,
                       "A pulled action:\"new\" must clear isPlayed — that is how mark-unplayed propagates")
        XCTAssertEqual(applied?.listenedSeconds, 0,
                       "A pulled action:\"new\" must reset the listen position to 0")
    }

    /// Same requirement on the main-context twin (`applyEpisodeActionsWithStats`),
    /// which runs whenever the cooperative/SyncStore route is not taken. Both
    /// copies of the apply loop have to agree or the behaviour depends on which
    /// entry point a caller happened to use.
    func test_pulledNewAction_marksEpisodeUnplayed_onMainContextApplyPath() {
        insertPlayedEpisodes(["ep-new-main"])
        seedActionMap(["ep-new-main": action("new", guid: "ep-new-main", timestamp: 2000)])

        _ = podcastManager.applyEpisodeActionsWithStats(strategy: .ask)

        let applied = refetch("ep-new-main")
        XCTAssertEqual(applied?.isPlayed, false,
                       "The main-context apply path must honour action:\"new\" too")
        XCTAssertEqual(applied?.listenedSeconds, 0,
                       "The main-context apply path must reset the listen position too")
    }

    /// Absence assertion with its positive control in the same apply run: only the
    /// "new" verb clears played state, in any casing, and nothing else does.
    /// Catches both directions — a case-sensitive `== "new"` comparison, and a
    /// branch that resets on every action it does not otherwise handle.
    func test_applyEpisodeActions_clearsPlayedState_forNewVerbsOnly() async {
        let cases: [(verb: String, expectStillPlayed: Bool)] = [
            ("new", false),
            ("NEW", false),
            ("New", false),
            ("play", true),
            ("download", true),
            ("delete", true),
        ]
        let guids = cases.map { "ep-verb-\($0.verb)" }
        insertPlayedEpisodes(guids)

        var map: [String: EpisodeAction] = [:]
        for (index, testCase) in cases.enumerated() {
            map[guids[index]] = action(testCase.verb, guid: guids[index], timestamp: 2000)
        }
        seedActionMap(map)

        _ = await podcastManager.applyEpisodeActionsAsync(strategy: .ask)

        for (index, testCase) in cases.enumerated() {
            let applied = refetch(guids[index])
            XCTAssertEqual(applied?.isPlayed, testCase.expectStillPlayed,
                           "action:\"\(testCase.verb)\" — expected isPlayed == \(testCase.expectStillPlayed)")
            XCTAssertEqual(applied?.listenedSeconds, testCase.expectStillPlayed ? 3600 : 0,
                           "action:\"\(testCase.verb)\" — listen position")
        }
    }

    /// The sharp edge: a "new" the server has been holding must not undo a newer
    /// local play. Drives the real pull (`syncEpisodeActions` → merge → apply) with
    /// a spy server, and covers both wire shapes of a stale "new" — `position: nil`
    /// (Nextcloud omits it) and `position: 0` (what this app pushes).
    ///
    /// Third episode is the positive control: a `new` that IS newer than the local
    /// action does clear, in the same sync cycle, so a green result here cannot mean
    /// "the harness never applies anything".
    func test_staleNewAction_doesNotUndoNewerLocalPlay() async throws {
        insertPlayedEpisodes(["ep-stale-nilpos", "ep-stale-zeropos", "ep-fresh-new"])

        // Local state: finished on this device at t=2000 (the two stale cases),
        // and at t=1000 for the control.
        seedActionMap([
            "ep-stale-nilpos": action("play", guid: "ep-stale-nilpos", timestamp: 2000, position: 3600, device: "this-device"),
            "ep-stale-zeropos": action("play", guid: "ep-stale-zeropos", timestamp: 2000, position: 3600, device: "this-device"),
            "ep-fresh-new": action("play", guid: "ep-fresh-new", timestamp: 1000, position: 3600, device: "this-device"),
        ])

        let spy = ReAddSyncSpy()
        await spy.setEpisodeActions([
            action("new", guid: "ep-stale-nilpos", timestamp: 1000, position: nil),
            action("new", guid: "ep-stale-zeropos", timestamp: 1000, position: 0),
            action("new", guid: "ep-fresh-new", timestamp: 2000, position: nil),
        ])
        podcastManager.setSyncClient(spy, deviceId: "this-device")

        _ = try await podcastManager.syncEpisodeActions(force: false, strategy: .ask)

        for guid in ["ep-stale-nilpos", "ep-stale-zeropos"] {
            let applied = refetch(guid)
            XCTAssertEqual(applied?.isPlayed, true,
                           "\(guid): a \"new\" older than the local play must not clear played state")
            XCTAssertEqual(applied?.listenedSeconds, 3600,
                           "\(guid): a \"new\" older than the local play must not reset the position")
            XCTAssertEqual(podcastManager.episodeActionSync.getLatestAction(for: guid)?.action, "play",
                           "\(guid): the stale \"new\" must not be seated in the action map either — it would be re-applied on every later cycle")
        }

        let control = refetch("ep-fresh-new")
        XCTAssertEqual(control?.isPlayed, false,
                       "positive control: a \"new\" newer than the local play MUST clear played state in this same cycle")
        XCTAssertEqual(control?.listenedSeconds, 0,
                       "positive control: a newer \"new\" MUST reset the position in this same cycle")
    }

    /// The conflict strategy IS honoured on this path, and `.deviceWins` is the
    /// setting that matters: a user who has said "this device is authoritative" must
    /// not have local played state and position discarded by a remote instruction.
    /// That is also the only lever against a marking device whose clock runs ahead,
    /// whose "new" would otherwise outrank a genuinely later local play.
    ///
    /// `.serverWins` and `.ask` both apply it — see the source comment for why `.ask`
    /// does not prompt (a "new" carries no competing position for the sheet to offer).
    func test_pulledNewAction_honoursConflictStrategy() async {
        let cases: [(strategy: SyncStrategy, expectStillPlayed: Bool)] = [
            (.serverWins, false),
            (.ask, false),
            (.deviceWins, true),
        ]
        let guids = cases.map { "ep-strategy-\($0.strategy.rawValue)" }
        insertPlayedEpisodes(guids)

        for (index, testCase) in cases.enumerated() {
            // Seed one entry at a time: an apply pass walks the whole map, so a
            // shared map would let the first strategy clear the later cases' episodes.
            seedActionMap([guids[index]: action("new", guid: guids[index], timestamp: 2000)])

            _ = await podcastManager.applyEpisodeActionsAsync(strategy: testCase.strategy)

            let applied = refetch(guids[index])
            XCTAssertEqual(applied?.isPlayed, testCase.expectStillPlayed,
                           "\(testCase.strategy.rawValue): expected isPlayed == \(testCase.expectStillPlayed)")
            XCTAssertEqual(applied?.listenedSeconds, testCase.expectStillPlayed ? 3600 : 0,
                           "\(testCase.strategy.rawValue): listen position")
        }
    }

    /// Same on the main-context twin — the strategy must not depend on which apply
    /// entry point a caller happened to use.
    func test_pulledNewAction_honoursConflictStrategy_onMainContextApplyPath() {
        insertPlayedEpisodes(["ep-strategy-main-device", "ep-strategy-main-server"])

        seedActionMap(["ep-strategy-main-device": action("new", guid: "ep-strategy-main-device", timestamp: 2000)])
        _ = podcastManager.applyEpisodeActionsWithStats(strategy: .deviceWins)
        XCTAssertEqual(refetch("ep-strategy-main-device")?.isPlayed, true,
                       "deviceWins must keep local played state on the main-context twin too")

        seedActionMap(["ep-strategy-main-server": action("new", guid: "ep-strategy-main-server", timestamp: 2000)])
        _ = podcastManager.applyEpisodeActionsWithStats(strategy: .serverWins)
        XCTAssertEqual(refetch("ep-strategy-main-server")?.isPlayed, false,
                       "positive control: serverWins still applies it on the same path")
    }

    /// A part-listened episode — never marked played, but with a position — must have
    /// that position reset. "Back to unplayed" is not only about the played flag, and
    /// nothing else in this suite covers an episode that was never played.
    func test_pulledNewAction_resetsPartiallyListenedEpisode_bothApplyPaths() async {
        insertPlayedEpisodes(["ep-partial-live", "ep-partial-main"])
        for guid in ["ep-partial-live", "ep-partial-main"] {
            let episode = refetch(guid)
            episode?.isPlayed = false
            episode?.listenedSeconds = 1200
        }
        try! context.save()

        seedActionMap(["ep-partial-live": action("new", guid: "ep-partial-live", timestamp: 2000)])
        _ = await podcastManager.applyEpisodeActionsAsync(strategy: .ask)
        XCTAssertEqual(refetch("ep-partial-live")?.listenedSeconds, 0,
                       "live path: a part-listened episode's position must be reset by a pulled \"new\"")

        seedActionMap(["ep-partial-main": action("new", guid: "ep-partial-main", timestamp: 2000)])
        _ = podcastManager.applyEpisodeActionsWithStats(strategy: .ask)
        XCTAssertEqual(refetch("ep-partial-main")?.listenedSeconds, 0,
                       "main-context path: same")
    }

    /// gpodder.net strips GUIDs, so its rows arrive keyed by episode URL with no guid
    /// at all. Both apply loops reach those through the `audioUrl` fallback lookup —
    /// exercise it rather than only the guid-keyed shape.
    func test_pulledGuidlessNewAction_appliesViaAudioUrlKey_bothApplyPaths() async {
        insertPlayedEpisodes(["ep-guidless-live", "ep-guidless-main"])

        func guidlessNew(forEpisode guid: String) -> [String: EpisodeAction] {
            let audioUrl = "https://example.com/\(guid).mp3"
            return [audioUrl: EpisodeAction(
                podcast: "https://example.com/feed.xml",
                episode: audioUrl,
                guid: nil,
                action: "new",
                timestamp: 2000,
                position: nil,
                started: 0,
                total: 3600,
                device: "other-device"
            )]
        }

        seedActionMap(guidlessNew(forEpisode: "ep-guidless-live"))
        _ = await podcastManager.applyEpisodeActionsAsync(strategy: .ask)
        XCTAssertEqual(refetch("ep-guidless-live")?.isPlayed, false,
                       "live path: a guid-less \"new\" keyed by audio URL must still apply")

        seedActionMap(guidlessNew(forEpisode: "ep-guidless-main"))
        _ = podcastManager.applyEpisodeActionsWithStats(strategy: .ask)
        XCTAssertEqual(refetch("ep-guidless-main")?.isPlayed, false,
                       "main-context path: same")
    }

    /// EDGE: equal timestamps. gPodder timestamps are second-granularity, so two
    /// actions on the same episode in the same second are genuinely ambiguous. This
    /// file's existing merge rule resolves that tie in the server's favour
    /// (`action.timestamp >= existing.timestamp` overwrites), and the position-less
    /// branch must resolve it the same way — pinning `<` rather than `<=` in the
    /// staleness guard.
    func test_EDGE_newActionWithEqualTimestamp_isSeatedAndApplied() async throws {
        insertPlayedEpisodes(["ep-tie"])
        seedActionMap([
            "ep-tie": action("play", guid: "ep-tie", timestamp: 2000, position: 3600, device: "this-device"),
        ])

        let spy = ReAddSyncSpy()
        await spy.setEpisodeActions([action("new", guid: "ep-tie", timestamp: 2000, position: nil)])
        podcastManager.setSyncClient(spy, deviceId: "this-device")

        _ = try await podcastManager.syncEpisodeActions(force: false, strategy: .ask)

        XCTAssertEqual(podcastManager.episodeActionSync.getLatestAction(for: "ep-tie")?.action, "new",
                       "a same-second server action must still be seated, matching the merge rule above it")
        XCTAssertEqual(refetch("ep-tie")?.isPlayed, false,
                       "and having been seated, it must be applied")
    }

    /// A "new" must never yank the position out from under the episode the user is
    /// listening to right now. The second episode is the positive control — same
    /// apply run, same map, no exclusion — so "nothing happened" cannot pass by
    /// accident.
    func test_pulledNewAction_neverResetsTheCurrentlyPlayingEpisode_liveApplyPath() async {
        insertPlayedEpisodes(["ep-playing-live", "ep-idle-live"])
        seedActionMap([
            "ep-playing-live": action("new", guid: "ep-playing-live", timestamp: 2000),
            "ep-idle-live": action("new", guid: "ep-idle-live", timestamp: 2000),
        ])
        podcastManager.episodeActionSync.currentlyPlayingGuidProvider = { "ep-playing-live" }

        _ = await podcastManager.applyEpisodeActionsAsync(strategy: .ask)

        XCTAssertEqual(refetch("ep-playing-live")?.listenedSeconds, 3600,
                       "the currently-playing episode's position must survive a pulled \"new\"")
        XCTAssertEqual(refetch("ep-idle-live")?.listenedSeconds, 0,
                       "positive control: any other episode IS reset by the same \"new\" in the same run")
    }

    /// Same rule on the main-context twin.
    func test_pulledNewAction_neverResetsTheCurrentlyPlayingEpisode_mainContextApplyPath() {
        insertPlayedEpisodes(["ep-playing-main", "ep-idle-main"])
        seedActionMap([
            "ep-playing-main": action("new", guid: "ep-playing-main", timestamp: 2000),
            "ep-idle-main": action("new", guid: "ep-idle-main", timestamp: 2000),
        ])
        podcastManager.episodeActionSync.currentlyPlayingGuidProvider = { "ep-playing-main" }

        _ = podcastManager.applyEpisodeActionsWithStats(strategy: .ask)

        XCTAssertEqual(refetch("ep-playing-main")?.listenedSeconds, 3600,
                       "the currently-playing episode's position must survive a pulled \"new\"")
        XCTAssertEqual(refetch("ep-idle-main")?.listenedSeconds, 0,
                       "positive control: any other episode IS reset by the same \"new\" in the same run")
    }

    // MARK: - D: Playing a played episode is a relisten

    /// Pressing Play on an already-played episode is a relisten, exactly like
    /// re-adding it to the queue — but `PlayerManager.playEpisode` never cleared
    /// `isPlayed`. The row stayed played, so the next Pro sync's
    /// `clearPlayedEpisodesFromQueue` saw a played current item and stopped the audio.
    ///
    /// The un-play has to go through `markEpisodeAsUnplayed`, the variant that also
    /// tells the server. `playEpisode` issues no `/queue/add` (that is precisely why
    /// `addToQueue` may use the local-only `markEpisodeAsUnplayedLocally` — its
    /// `/queue/add` un-completes server-side), so a local-only clear here would leave
    /// the server holding `completed=true`: the next pull re-marks the episode played
    /// and the state flaps every sync cycle. The `uncompletePlayback` assertion is what
    /// distinguishes the two functions — the local assertions alone pass with either.
    func test_playEpisode_playedEpisode_unplaysLocallyAndPropagatesToServer() async {
        let spy = ReAddSyncSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")

        let (podcast, episode) = insertEpisode(guid: "ep-relisten-play", isPlayed: true, listenedSeconds: 3600)
        XCTAssertTrue(episode.isPlayed, "Precondition: episode starts played")

        let expectation = XCTestExpectation(description: "spy.uncompletePlayback called")
        await spy.setUncompleteFulfillment(expectation)

        playerManager.playEpisode(episode)

        await fulfillment(of: [expectation], timeout: 2)

        XCTAssertFalse(episode.isPlayed,
                       "Playing a played episode must clear isPlayed — otherwise post-sync cleanup stops the relisten")
        XCTAssertEqual(episode.listenedSeconds, 0,
                       "Playing a played episode must reset the stored listen position")

        let calls = await spy.uncompletePlaybackCalls
        XCTAssertEqual(calls.count, 1,
                       "exactly one uncompletePlayback must reach the server; got \(calls.count)")
        XCTAssertEqual(calls.first?.episodeGuid, "ep-relisten-play",
                       "uncompletePlayback must carry the replayed episode's guid")
        XCTAssertEqual(calls.first?.podcastUrl, podcast.url,
                       "uncompletePlayback must carry the episode's feed URL")
    }

    /// The complement, and the reason the un-play is conditional: an episode that was
    /// never played must produce NO un-play at all. Unguarded, "clear isPlayed on play"
    /// becomes an `uncompletePlayback` POST plus a gPodder `action:"new"` outbox row on
    /// every single tap of Play.
    ///
    /// The played episode driven second is the positive control. The barrier un-play on
    /// a third episode is what makes the exact-list assertion an observation rather than
    /// a race: awaiting the FIRST call would return before a *second* call from the same
    /// tap could land, so a doubled un-play would read as a single one. All of these are
    /// dispatched with `Task { }` from the `@MainActor` PodcastManager and so start FIFO
    /// — once the barrier's call lands, every call dispatched before it has landed too.
    func test_playEpisode_firesTheUnplay_onlyWhenTheEpisodeWasPlayed() async {
        let spy = ReAddSyncSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")

        // One podcast, three episodes — separate insertEpisode calls would create two
        // Podcast rows sharing a URL and collide in the subscriptions list.
        let podcast = insertPlayedEpisodes(["ep-play-unplayed", "ep-play-played", "ep-play-barrier"])
        let unplayed = refetch("ep-play-unplayed")!
        unplayed.isPlayed = false
        unplayed.listenedSeconds = 0
        try! context.save()
        let played = refetch("ep-play-played")!

        // Authorization is awaited before the barrier: it may no longer be inferred from
        // FIFO scheduling at the synchronous request boundary. Drive both controls fully.
        await playerManager.playEpisode(unplayed)?.value
        await playerManager.playEpisode(played)?.value

        let barrier = XCTestExpectation(description: "spy.uncompletePlayback reached the barrier episode")
        await spy.setUncompleteFulfillment(barrier, forGuid: "ep-play-barrier")
        podcastManager.markEpisodeAsUnplayed(podcastUrl: podcast.url, episodeGuid: "ep-play-barrier")

        await fulfillment(of: [barrier], timeout: 2)

        let calls = await spy.uncompletePlaybackCalls
        XCTAssertEqual(calls.map { $0.episodeGuid }, ["ep-play-played", "ep-play-barrier"],
                       "only the already-played episode may produce an uncompletePlayback, and only once; got \(calls.map { $0.episodeGuid ?? "nil" })")
        XCTAssertFalse(played.isPlayed,
                       "positive control: the played episode IS un-played locally in the same run")
        XCTAssertEqual(played.listenedSeconds, 0,
                       "positive control: and its position is reset")
        XCTAssertFalse(unplayed.isPlayed,
                       "the never-played episode stays unplayed")
    }

    /// An episode with no reachable feed URL must produce NO un-play at all — not
    /// even the server half. `markEpisodeAsUnplayed` resolves the local row through
    /// `subscriptions.first { $0.url == podcastUrl }`, so an empty URL clears nothing
    /// locally, while the `uncompletePlayback` POST and the gPodder `action:"new"` row
    /// fire regardless. Firing only those would leave the server believing the episode
    /// is unplayed while this device still says played — the relisten bug's own
    /// divergence, inverted.
    ///
    /// The barrier episode is both the ordering guarantee and the positive control: it
    /// un-plays normally in the same run, so an empty call list cannot mean the spy was
    /// never wired or that nothing was dispatched yet.
    func test_playEpisode_playedEpisodeWithNoFeedUrl_firesNoUnplayAtAll() async {
        let spy = ReAddSyncSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")

        let podcast = insertPlayedEpisodes(["ep-orphan-barrier"])

        // Played, but with no podcast relationship — `episode.podcastUrl` is nil, and
        // QueueItem.from would coalesce it to "".
        let orphan = Episode(
            guid: "ep-orphan",
            title: "Orphaned Episode",
            audioUrl: "https://example.com/ep-orphan.mp3",
            durationSeconds: 3600
        )
        orphan.isPlayed = true
        orphan.listenedSeconds = 3600
        context.insert(orphan)
        try! context.save()
        XCTAssertNil(orphan.podcastUrl, "Precondition: the fixture has no reachable feed URL")

        await playerManager.playEpisode(orphan)?.value

        let barrier = XCTestExpectation(description: "spy.uncompletePlayback reached the barrier episode")
        await spy.setUncompleteFulfillment(barrier, forGuid: "ep-orphan-barrier")
        podcastManager.markEpisodeAsUnplayed(podcastUrl: podcast.url, episodeGuid: "ep-orphan-barrier")

        await fulfillment(of: [barrier], timeout: 2)

        let calls = await spy.uncompletePlaybackCalls
        XCTAssertEqual(calls.map { $0.episodeGuid }, ["ep-orphan-barrier"],
                       "an episode with no feed URL must send NO uncompletePlayback; got \(calls.map { $0.episodeGuid ?? "nil" })")
        XCTAssertFalse(calls.contains { $0.podcastUrl.isEmpty },
                       "no uncompletePlayback may be sent with an empty feed URL")
        XCTAssertTrue(orphan.isPlayed,
                      "and the episode keeps its played state — client and server stay in agreement, which is the whole point")
    }

    /// `EpisodeDetailSheet`'s "Replay Episode" button already calls
    /// `markEpisodeAsUnplayed` and then `playEpisode` (EpisodeDetailSheet.swift:386-388)
    /// — it is the shipped precedent for this exact user action, and the one call site
    /// where the new un-play inside `playEpisode` could double-POST. It does not: the
    /// local clear is synchronous, so `wasPlayed` reads false by the time `playEpisode`
    /// runs. Pinning that sequence means a later change to either half cannot start
    /// sending the server two un-completes for one tap.
    ///
    /// The barrier un-play on a second episode is what makes "no second call" an
    /// observation: it is dispatched after the replay sequence, and all three would
    /// start FIFO from the `@MainActor` PodcastManager, so a spurious second call is
    /// already in the list by the time the barrier's own call lands. Awaiting the FIRST
    /// call instead would return before a second could arrive — which is exactly how an
    /// earlier draft of this test passed under the mutation it was written to catch.
    func test_replaySequence_markUnplayedThenPlay_sendsExactlyOneUncomplete() async {
        let spy = ReAddSyncSpy()
        podcastManager.setSyncClient(spy, deviceId: "test-device")

        let podcast = insertPlayedEpisodes(["ep-replay-button", "ep-replay-barrier"])
        let episode = refetch("ep-replay-button")!

        // Exactly what the Replay Episode button does.
        podcastManager.markEpisodeAsUnplayed(podcastUrl: podcast.url, episodeGuid: episode.guid)
        await playerManager.playEpisode(episode, position: 0)?.value

        let barrier = XCTestExpectation(description: "spy.uncompletePlayback reached the barrier episode")
        await spy.setUncompleteFulfillment(barrier, forGuid: "ep-replay-barrier")
        podcastManager.markEpisodeAsUnplayed(podcastUrl: podcast.url, episodeGuid: "ep-replay-barrier")

        await fulfillment(of: [barrier], timeout: 2)

        let calls = await spy.uncompletePlaybackCalls
        XCTAssertEqual(calls.map { $0.episodeGuid }, ["ep-replay-button", "ep-replay-barrier"],
                       "the Replay button must send ONE uncompletePlayback, not one per half; got \(calls.map { $0.episodeGuid ?? "nil" })")
        XCTAssertFalse(episode.isPlayed, "and the episode ends up unplayed either way")
    }

    // MARK: - E: A CarPlay replay must not re-complete the episode

    /// Insert one podcast carrying several episodes with independent played/position
    /// state. Section D's helpers fix both, and Section E needs them to vary per row.
    @discardableResult
    private func insertEpisodes(
        _ rows: [(guid: String, isPlayed: Bool, listenedSeconds: Int)],
        feed: String = "https://example.com/feed.xml"
    ) -> Podcast {
        let podcast = Podcast(url: feed, title: "Test Podcast")
        context.insert(podcast)
        for row in rows {
            let episode = Episode(
                guid: row.guid,
                title: "Test Episode \(row.guid)",
                audioUrl: "https://example.com/\(row.guid).mp3",
                durationSeconds: 3600,
                podcast: podcast
            )
            episode.isPlayed = row.isPlayed
            episode.listenedSeconds = row.listenedSeconds
            context.insert(episode)
        }
        try! context.save()
        podcastManager.associateWithCurrentProfile(url: podcast.url)
        podcastManager.loadSubscriptions()
        return podcast
    }

    /// Poll (never sleep) until `condition` holds or the deadline passes.
    /// `AudioManager.playEpisode` is driven from an unstructured `Task` inside
    /// `PlayerManager.playEpisode`, so the caller returns before the player has adopted
    /// the item; yielding lets that task run on the main actor.
    private func poll(
        untilTrue condition: () -> Bool,
        timeout: TimeInterval = 10
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            await Task.yield()
        }
    }

    /// The position seam CarPlay reads at `CarPlayService.swift:397`, table-driven.
    ///
    /// Mark-played sets `listenedSeconds = durationSeconds`, so "resume where the user
    /// left off" pointed a finished episode at its own end. The played flag — not the
    /// stored position — decides, which is why the second row matters: an episode marked
    /// played from another device can carry any position at all.
    func test_resumePosition_replaysPlayedEpisodesFromTheStart() {
        let cases: [(guid: String, isPlayed: Bool, listenedSeconds: Int, expected: TimeInterval?, why: String)] = [
            ("ep-cp-finished",  true,  3600, nil,
             "a finished episode (listenedSeconds == duration) must replay from the start, not from its end"),
            ("ep-cp-played-mid", true, 1200, nil,
             "the played flag decides, not the position — a cross-device mark-played can leave any position behind"),
            ("ep-cp-partway",   false, 600,  600,
             "an unfinished episode still resumes exactly where the user left off"),
            ("ep-cp-untouched", false, 0,    nil,
             "a never-started episode passes no explicit position and falls through to the shared queue-item rule"),
        ]
        insertEpisodes(cases.map { ($0.guid, $0.isPlayed, $0.listenedSeconds) })

        for c in cases {
            let episode = refetch(c.guid)!
            XCTAssertEqual(CarPlayService.resumePosition(for: episode), c.expected,
                           "\(c.guid): \(c.why)")
        }
    }

    /// **The CarPlay-replay gate.** A CarPlay tap on a played episode must leave it un-played and
    /// must NOT re-complete it.
    ///
    /// The defect was a flap, not a wrong seek: the relisten fix made pressing Play on a
    /// finished episode clear the played mark and POST `uncompletePlayback`, but CarPlay then
    /// handed playback the position it had captured — the episode's own end — so the
    /// very next end-of-item report re-completed it. One tap emitted an un-complete and
    /// a completion for a state that lasted about a second. So this asserts the END
    /// STATE after the completion pipeline has had its chance, not the seek target: a
    /// test that only checked which position was passed would pass while the flap ships.
    ///
    /// Nothing here builds a twin of the values under test. The position and duration
    /// the completion guard reads are whatever `AudioManager.playEpisode` seeded from
    /// the `QueueItem` that `PlayerManager.playEpisode` built — the test never calls
    /// `testableSetPlaybackState`. `testableSetTransitionState(false)` only closes the
    /// async-load window (an end-of-item report really does arrive after the load
    /// settles) and touches neither position nor duration.
    ///
    /// The unplayed-but-nearly-finished episode driven FIRST is the positive control,
    /// and it is load-bearing: it proves this harness can complete an episode at all, so
    /// "no completion" for the replayed episode is an observation rather than a drive
    /// that quietly no-opped. It is also the regression guard for ordinary CarPlay
    /// resume — the case the fix must not disturb. It runs first because its completion
    /// empties the queue and clears `currentItem`, leaving the replay a clean slate.
    func test_carPlayTapOnPlayedEpisode_leavesItUnplayed_andDoesNotReComplete() async {
        let spy = ReAddSyncSpy()
        // Production wires PlayerManager's client THROUGH PodcastManager; the harness
        // doesn't set that back-reference, and without it PlayerManager.syncClient stays
        // nil and `syncCompletedEpisodeToProServer` returns before touching the outbox —
        // the completion assertions below would then hold for the wrong reason.
        podcastManager.playerManager = playerManager
        podcastManager.setSyncClient(spy, deviceId: "test-device")

        insertEpisodes([
            ("ep-cp-control", false, 3595),   // control: unfinished, 5s from the end
            ("ep-cp-replay",  true,  3600),   // subject: finished, replayed from CarPlay
        ])

        // ── Positive control: ordinary CarPlay resume, 5s from the end. ──
        let control = refetch("ep-cp-control")!
        playerManager.playEpisode(control, position: CarPlayService.resumePosition(for: control))
        await poll { self.audioManager.currentItem?.id == "ep-cp-control" }
        XCTAssertEqual(audioManager.currentItem?.id, "ep-cp-control",
                       "precondition: the player must have adopted the control episode")
        XCTAssertEqual(audioManager.currentPosition, 3595, accuracy: 0.5,
                       "precondition: ordinary CarPlay resume must still hand over the stored position")
        audioManager.testableSetTransitionState(false)
        audioManager.testableHandlePlaybackCompleted()

        XCTAssertTrue(control.isPlayed,
                      "positive control: an episode resumed 5s from its end DOES complete through this exact drive — so a missing completion below is a real absence, not a no-op")

        // ── Subject: the CarPlay tap on a played episode (CarPlayService.swift:397-398). ──
        let replay = refetch("ep-cp-replay")!
        let uncompleted = XCTestExpectation(description: "uncompletePlayback for the replayed episode")
        await spy.setUncompleteFulfillment(uncompleted, forGuid: "ep-cp-replay")

        let position = CarPlayService.resumePosition(for: replay)
        playerManager.playEpisode(replay, position: position)

        await fulfillment(of: [uncompleted], timeout: 5)
        await poll { self.audioManager.currentItem?.id == "ep-cp-replay" }
        XCTAssertEqual(audioManager.currentItem?.id, "ep-cp-replay",
                       "precondition: the player must have adopted the replayed episode")

        audioManager.testableSetTransitionState(false)
        audioManager.testableHandlePlaybackCompleted()

        // End state — what the user and the other devices are left with.
        XCTAssertFalse(replay.isPlayed,
                       "a CarPlay replay must leave the episode UNPLAYED; re-completing it is the flap this test exists to prevent")
        XCTAssertEqual(replay.listenedSeconds, 0,
                       "and it must be back at the start, not parked at its own end")

        let pending = podcastManager.episodeActionSync.pendingCompletionGuids()
        XCTAssertFalse(pending.contains("ep-cp-replay"),
                       "no completion may be queued for the replayed episode — that push is what would re-mark it played on the user's other devices; outbox held \(pending.sorted())")
        XCTAssertTrue(pending.contains("ep-cp-control"),
                      "positive control: the genuinely-finished episode IS queued in the same outbox, so the assertion above can fail")

        let calls = await spy.uncompletePlaybackCalls
        XCTAssertEqual(calls.map { $0.episodeGuid }, ["ep-cp-replay"],
                       "exactly one uncompletePlayback, for the replayed episode only; got \(calls.map { $0.episodeGuid ?? "nil" })")
    }
}

// MARK: - Spy SyncClient

/// Spy that records addToQueue and uncompletePlayback calls for assertion.
private actor ReAddSyncSpy: SyncClient {

    // MARK: - Captured calls

    var addedQueueGuids: [String] = []

    struct UncompleteCall {
        let podcastUrl: String
        let episodeUrl: String
        let episodeGuid: String?
        var clientUpdatedAt: Date? = nil
    }
    var uncompletePlaybackCalls: [UncompleteCall] = []

    /// Actions this stand-in server hands back from `getEpisodeActions`.
    /// The protocol's default `getEpisodeActionsPage` wraps this method, so the
    /// pull path under test reads exactly these rows.
    private var episodeActions: [EpisodeAction] = []

    func setEpisodeActions(_ actions: [EpisodeAction]) {
        episodeActions = actions
    }

    // MARK: - Fulfillment hooks

    private var addToQueueExpectation: XCTestExpectation?
    private var uncompleteExpectation: XCTestExpectation?
    /// When set, only an uncomplete for THIS guid fulfils the expectation. Lets a test
    /// use a later, distinct un-play as an ordering barrier: once the barrier's call has
    /// landed, every call dispatched before it has landed too (they start FIFO from the
    /// `@MainActor` PodcastManager), so "no second call arrived" is an observation rather
    /// than a race. `nil` — the default — keeps the fulfil-on-first-call behaviour the
    /// other tests in this file rely on.
    private var uncompleteExpectationGuid: String?

    func setAddToQueueFulfillment(_ exp: XCTestExpectation) {
        addToQueueExpectation = exp
    }

    func setUncompleteFulfillment(_ exp: XCTestExpectation, forGuid guid: String? = nil) {
        uncompleteExpectation = exp
        uncompleteExpectationGuid = guid
    }

    // MARK: - SyncClient conformance

    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }
    var supportsPlaybackReconciliation: Bool { false }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { episodeActions }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: [], droppedItems: [])
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func deleteQueueItem(episodeUrl: String) async throws {}

    func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? {
        addedQueueGuids.append(item.episodeGuid ?? item.episodeUrl)
        addToQueueExpectation?.fulfill()
        addToQueueExpectation = nil
        return nil
    }

    func uncompletePlayback(
        podcastUrl: String,
        episodeUrl: String,
        episodeGuid: String?,
        clientUpdatedAt: Date?
    ) async throws {
        uncompletePlaybackCalls.append(UncompleteCall(
            podcastUrl: podcastUrl,
            episodeUrl: episodeUrl,
            episodeGuid: episodeGuid,
            clientUpdatedAt: clientUpdatedAt
        ))
        guard uncompleteExpectationGuid == nil || uncompleteExpectationGuid == episodeGuid else { return }
        uncompleteExpectation?.fulfill()
        uncompleteExpectation = nil
        uncompleteExpectationGuid = nil
    }
}

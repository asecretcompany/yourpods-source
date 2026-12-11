import XCTest
@testable import YourPods

/// A queue pull skips the rows the listener removed, and a confirmed push
/// retires them. `QueueRemovalHoldoutTests` pins the record and its lifecycle; these tests drive the sync that applies it.
///
/// Every player here has a real `SettingsManager` over an isolated suite with an active profile: with no active profile the
/// owner is `""`, which holds nothing, so a bare `PlayerManager` could never go green. The server is `QueueDeclarationSpy`,
/// which never sees `DELETE /queue` (the protocol default is a no-op), standing for a DELETE that has not landed yet.
@MainActor
final class QueueRemovalHoldoutSyncTests: XCTestCase {

    private let feedUrl = "https://example.com/feed.xml"
    private let momentA = "ultra-moment:3f1c0a52-0000-4000-8000-00000000000a"
    private let ownerA = "holdout-sync-profile-a"

    private let defaultsKeys = ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "proQueueVersion",
                                "hasCompletedInitialQueuePull", "proQueueReadGated", "proQueueSyncCompleted",
                                PlayerManager.proQueueSyncServerGuidsKey]

    private var suiteName: String!
    private var settings: SettingsManager!

    override func setUp() async throws {
        try await super.setUp()
        clearStandardDefaults()
        suiteName = "QueueRemovalHoldoutSyncTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let pro = ServerProfile(id: ownerA, name: "Pro A", baseUrl: "https://sync.yourpods.app", username: "a@example.com",
                                deviceId: "d", profileType: .yourpodsPro, proProfileName: "yourpodssync")
        defaults.set(try JSONEncoder().encode([pro]), forKey: "serverProfiles")
        settings = SettingsManager(defaults: defaults)
        settings.activeProfileId = ownerA
    }

    override func tearDown() async throws {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        settings = nil
        clearStandardDefaults()
        try await super.tearDown()
    }

    /// The hold-out lives in `UserDefaults.standard` under one key per owner, and every test class that sets an owner writes
    /// one that survives the run on the simulator: sweep the whole prefix, not just the keys this class names.
    private func clearStandardDefaults() {
        defaultsKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        UserDefaults.standard.removeObject(forKey: QueueRemovalHoldout.defaultsKey(owner: ownerA))
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(QueueRemovalHoldout.defaultsKeyPrefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Fixtures

    private func url(_ id: String) -> String { "https://example.com/\(id).mp3" }

    private func episodeRow(_ guid: String, position: Int = 0) -> QueueItem {
        QueueItem(id: guid, title: "Episode \(guid)", podcastTitle: "Podcast", audioUrl: url(guid), artworkUrl: nil,
                  durationSeconds: 3600, positionSeconds: position, podcastUrl: feedUrl, pubDate: nil)
    }

    /// A clip row of the episode `e1`. It shares that episode's audio url.
    private func clipRow(_ id: String) -> QueueItem {
        let clip = QueueClip(id: id, title: "Clip", startSec: 110, endSec: 420, parts: nil, episodeGuid: "e1")!
        return QueueItem.clipRow(clip, source: UltraRunSource(
            episodeGuid: "e1", podcastUrl: feedUrl, audioUrl: url("e1"), episodeTitle: "Episode e1",
            podcastTitle: "Podcast", artworkUrl: nil, durationSeconds: 3600))
    }

    private func serverEpisode(_ guid: String, sortOrder: Int, position: Double = 0) -> QueueSyncItem {
        QueueSyncItem(podcastUrl: feedUrl, episodeUrl: url(guid), episodeGuid: guid, sortOrder: sortOrder,
                      positionSec: position, title: "Episode \(guid)", podcastTitle: "Podcast")
    }

    private func serverClip(_ id: String, sortOrder: Int) -> QueueSyncItem {
        QueueSyncItem(podcastUrl: feedUrl, episodeUrl: url("e1"), episodeGuid: "e1", sortOrder: sortOrder,
                      positionSec: nil, title: "Episode e1", podcastTitle: "Podcast",
                      clip: QueueSyncClip(id: id, title: "Clip", startSec: 110, endSec: 420))
    }

    private struct World {
        let audio: AudioManager
        let player: PlayerManager
        let spy: QueueDeclarationSpy
    }

    /// A player over the isolated settings and `spy`, with its launch pull drained so it cannot rewrite the queue a test then
    /// builds, and `local` as its Up Next. A declared player sends the clip declaration; an undeclared one does not.
    private func makeWorld(spy: QueueDeclarationSpy, local: [QueueItem], declared: Bool = true) async -> World {
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        player.settingsManager = settings
        player.clipDeclarationSwitch = { declared }
        player.ultraIsEnabled = { declared }
        player.queuePushDebounce = .zero
        player.setSyncClient(spy, deviceId: "holdout-sync-device")
        await player.playbackSyncTask?.value
        audio.replaceQueue(local)
        return World(audio: audio, player: player, spy: spy)
    }

    private func keys(_ rows: [QueueSyncItem]) -> [String] { rows.map { QueueRowKey.of($0) } }

    /// The row identities the player's hold-out holds: an episode's guid, a clip's id.
    private func held(_ player: PlayerManager) -> [String] {
        player.queueRemovalHoldout.entries.compactMap { $0.clipId ?? $0.episodeGuid }
    }

    // MARK: - Episodes

    func test_anEpisodeRemovedBeforeItsPushLands_staysGone_acrossAFullSync() async {
        let e1 = episodeRow("e1"), e2 = episodeRow("e2"), e3 = episodeRow("e3")
        let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2),
                                             serverEpisode("e3", sortOrder: 3)], version: 5)
        let w = await makeWorld(spy: spy, local: [e1, e2, e3])
        await w.player.syncQueueWithServer()   // the version is known
        w.player.removeFromQueue(e2)
        XCTAssertEqual(held(w.player), ["e2"], "precondition: the removal is held")

        await w.player.syncQueueWithServer()

        XCTAssertEqual(w.audio.queue.map(\.id), ["e1", "e3"], "the removed episode did not come back from the pull")
        let pushes = await spy.pushes
        XCTAssertEqual(pushes.last.map { keys($0.items) }, ["e1", "e3"])
        let serverRows = await spy.serverRows
        XCTAssertEqual(keys(serverRows), ["e1", "e3"], "the push carried the removal")
        XCTAssertTrue(w.player.queueRemovalHoldout.isEmpty, "and the confirmed push retired the hold")
    }

    func test_aRemovalDuringAnInFlightPush_staysGone_andTheNextPushRetiresIt() async {
        let e1 = episodeRow("e1"), e2 = episodeRow("e2"), e3 = episodeRow("e3")
        let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2),
                                             serverEpisode("e3", sortOrder: 3)], version: 5)
        let w = await makeWorld(spy: spy, local: [e1, e2, e3])
        let player = w.player
        await spy.setOnPush { player.removeFromQueue(e2) }

        await player.syncQueueWithServer()
        await spy.setOnPush {}   // the hook is not one-shot: disarm it before the next push

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.first.map { keys($0.items) }, ["e1", "e2", "e3"], "precondition: that push carried e2")
        XCTAssertEqual(w.audio.queue.map(\.id), ["e1", "e3"], "the response carried e2, and the adopt left it out")
        XCTAssertEqual(held(player), ["e2"], "that push was built before the removal, so it settled nothing")

        await player.pushQueueToProServer()

        let afterwards = await spy.pushes
        XCTAssertEqual(afterwards.count, 2)
        XCTAssertEqual(afterwards.last.map { keys($0.items) }, ["e1", "e3"], "the next push omits e2")
        XCTAssertTrue(player.queueRemovalHoldout.isEmpty, "and its confirmation retires the hold")
    }

    func test_aPushAnsweredWithNoQueue_stillRetires_andItsStandInAdoptKeepsAnInFlightRemovalOut() async {
        // The write committed and the read-back failed: a 200 with a version and no `queue`. It confirms the payload, and the
        // stand-in the sync adopts (the payload itself) goes through the same filter as a real response.
        let e1 = episodeRow("e1"), e2 = episodeRow("e2"), e3 = episodeRow("e3")
        let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2),
                                             serverEpisode("e3", sortOrder: 3)], version: 5)
        let w = await makeWorld(spy: spy, local: [e1, e2, e3])
        let player = w.player
        player.removeFromQueue(e3)   // held before the payload is built
        await spy.omitQueueInNextDeclaredResponseOnce()
        await spy.setOnPush { player.removeFromQueue(e2) }   // removed while the push is in flight

        await player.syncQueueWithServer()

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.first.map { keys($0.items) }, ["e1", "e2"], "precondition: the payload carried e2 and not e3")
        XCTAssertEqual(w.audio.queue.map(\.id), ["e1"], "the stand-in adopt left the in-flight removal out")
        XCTAssertEqual(held(player), ["e2"], "e3 was carried by the payload and retired; e2 was removed after it")
    }

    func test_a409ReMerge_keepsTheRemovedEpisodeOut() async {
        let e1 = episodeRow("e1"), e2 = episodeRow("e2"), e3 = episodeRow("e3")
        let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2),
                                             serverEpisode("e3", sortOrder: 3)], version: 5, conflicts: 1)
        let w = await makeWorld(spy: spy, local: [e1, e2, e3])
        w.player.removeFromQueue(e2)

        await w.player.syncQueueWithServer()

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.count, 2, "the first push 409'd and the re-merge pushed again")
        XCTAssertEqual(pushes.map { keys($0.items) }, [["e1", "e3"], ["e1", "e3"]], "neither payload carries e2")
        XCTAssertEqual(w.audio.queue.map(\.id), ["e1", "e3"])
        XCTAssertTrue(w.player.queueRemovalHoldout.isEmpty)
    }

    func test_theLastUpNextRowRemoved_isNotAFreshDevice_andThePushCarriesTheRemoval() async {
        let e1 = episodeRow("e1")
        let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1)], version: 5)
        let w = await makeWorld(spy: spy, local: [e1])
        await w.player.syncQueueWithServer()   // local [e1], no current item
        // Another device's row, which this device has not pulled. It is what makes the filtered pull non-empty.
        await spy.appendServerRow(serverEpisode("e2", sortOrder: 2))
        w.player.removeFromQueue(e1)
        XCTAssertTrue(w.audio.queue.isEmpty, "precondition: Up Next is empty")
        let pushesBefore = await spy.pushes.count

        await w.player.syncQueueWithServer()

        XCTAssertEqual(w.audio.queue.map(\.id), ["e2"])
        let newPushes = await spy.pushes.dropFirst(pushesBefore)
        XCTAssertEqual(newPushes.count, 1, "the merge path pushed; a fresh-device adopt would not")
        XCTAssertEqual(newPushes.first.map { keys($0.items) }, ["e2"])
        XCTAssertNotNil(newPushes.first?.baseVersion)
        XCTAssertTrue(w.player.queueRemovalHoldout.isEmpty)
    }

    func test_clearUpNext_withNoCurrentItem_isNotAFreshDeviceAdopt_theClearedRowsStayGone() async {
        // "Clear Up Next" with nothing playing leaves an empty player and an empty Up Next, which the next pull reads as a
        // fresh device and refills from the server. The hold-out is what keeps the cleared rows out.
        for (name, clear) in [("clearUpNext", { (w: World) in w.player.clearUpNext() }),
                              ("audioManager.clearQueue (the old button: nothing held)", { (w: World) in w.audio.clearQueue() })] {
            clearStandardDefaults()
            let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2)], version: 5)
            let w = await makeWorld(spy: spy, local: [episodeRow("e1"), episodeRow("e2")])
            await w.player.syncQueueWithServer()   // the version is known
            clear(w)
            XCTAssertTrue(w.audio.queue.isEmpty, "\(name): precondition: Up Next is empty")
            XCTAssertNil(w.audio.currentItem, "\(name): precondition: nothing is playing")

            await w.player.syncQueueWithServer()

            let isClearUpNext = name == "clearUpNext"
            XCTAssertEqual(w.audio.queue.map(\.id), isClearUpNext ? [] : ["e1", "e2"],
                           isClearUpNext ? "\(name): the cleared rows stay out of the pull" : "\(name): control: unheld rows come back")
        }
    }

    func test_oneSidedRowsKeepTheirPlace_aroundAHeldRemoval() async {
        let e1 = episodeRow("e1"), e2 = episodeRow("e2"), e3 = episodeRow("e3"), x = episodeRow("x")
        let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2),
                                             serverEpisode("e3", sortOrder: 3)], version: 5)
        let w = await makeWorld(spy: spy, local: [e1, e2, e3])
        w.player.removeFromQueue(e2)
        w.audio.appendToQueue([x])
        w.audio.moveQueueItems(from: IndexSet(integer: 2), to: 1)   // [e1, x, e3]
        XCTAssertEqual(w.audio.queue.map(\.id), ["e1", "x", "e3"], "precondition: x, local only, follows e1")

        await w.player.syncQueueWithServer()

        XCTAssertEqual(w.audio.queue.map(\.id), ["e1", "x", "e3"], "the held e2 was never a row to place x beside")
    }

    func test_aHeldRow_raisesNoConflict_andTakesNoPosition_underEveryStrategy() async {
        for strategy in [SyncStrategy.serverWins, .deviceWins, .ask] {
            clearStandardDefaults()
            settings.syncConflictStrategy = strategy
            let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2, position: 900),
                                                 serverEpisode("e3", sortOrder: 3)], version: 5)
            let e2 = episodeRow("e2", position: 300)
            let w = await makeWorld(spy: spy, local: [episodeRow("e1"), e2, episodeRow("e3")])
            w.player.removeFromQueue(e2)

            let conflicts = await w.player.syncQueueWithServer()

            // The conflict half is structural: a held row is filtered out of the pull before Step 2a compares positions, so
            // it never reaches a strategy. The absence assertions below are the real check.
            XCTAssertTrue(conflicts.isEmpty, "\(strategy): a held row raises no conflict")
            XCTAssertEqual(w.audio.queue.map(\.id), ["e1", "e3"], "\(strategy): e2 is absent")
            let pushes = await spy.pushes
            XCTAssertEqual(pushes.last.map { keys($0.items) }, ["e1", "e3"], "\(strategy): and the push omits it")
        }
    }

    func test_aRowTheListenerReAdded_isKeptFromTheServer_andRetiresItsHold() async {
        let e1 = episodeRow("e1"), e2 = episodeRow("e2"), e3 = episodeRow("e3")
        let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2),
                                             serverEpisode("e3", sortOrder: 3)], version: 5)
        let w = await makeWorld(spy: spy, local: [e1, e2, e3])
        await w.player.syncQueueWithServer()   // the prune baseline holds e2, so a broken live rule would drop it
        w.player.removeFromQueue(e2)
        w.audio.appendToQueue([e2])   // the listener queued it again
        XCTAssertEqual(held(w.player), ["e2"], "precondition: the removal is still held")

        await w.player.syncQueueWithServer()

        XCTAssertEqual(w.audio.queue.filter { $0.id == "e2" }.count, 1, "e2 is present once")
        XCTAssertTrue(w.player.queueRemovalHoldout.isEmpty, "the push carried the re-added row, so the hold is over")
    }

    func test_Scenario_aHoldoutSurvivesARelaunch_untilAPushCarriesTheRemoval() async throws {
        let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2),
                                             serverEpisode("e3", sortOrder: 3)], version: 5)
        let fixture = try AudioPersistenceFixture()
        defer { try? fixture.cleanUp() }
        let first = try await fixture.makeManager()
        let player1 = PlayerManager(audioManager: first)
        player1.settingsManager = settings
        first.replaceQueue([episodeRow("e1"), episodeRow("e2"), episodeRow("e3")])
        player1.removeFromQueue(episodeRow("e2"))   // no sync: the push never left

        _ = try await first.flushQueuePersistence()
        let second = try await fixture.makeManager()
        try await second.restoreQueue()
        let player2 = PlayerManager(audioManager: second)
        player2.settingsManager = settings
        player2.clipDeclarationSwitch = { true }
        player2.ultraIsEnabled = { true }
        XCTAssertEqual(second.queue.map(\.id), ["e1", "e3"], "precondition: the queue came back from defaults")
        XCTAssertEqual(held(player2), ["e2"], "precondition: so did the hold-out")
        player2.setSyncClient(spy, deviceId: "holdout-sync-device")
        await player2.playbackSyncTask?.value

        await player2.syncQueueWithServer()

        XCTAssertEqual(second.queue.map(\.id), ["e1", "e3"], "e2 did not come back after the relaunch")
        XCTAssertTrue(player2.queueRemovalHoldout.isEmpty, "the push carried the removal")
        let serverRows = await spy.serverRows
        XCTAssertEqual(keys(serverRows), ["e1", "e3"])
    }

    func test_EDGE_aFailedPush_retiresNothing() async {
        let e1 = episodeRow("e1"), e2 = episodeRow("e2"), e3 = episodeRow("e3")
        let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2),
                                             serverEpisode("e3", sortOrder: 3)], version: 5)
        let w = await makeWorld(spy: spy, local: [e1, e2, e3])
        w.player.removeFromQueue(e2)
        await spy.failNextPushOnce()

        await w.player.syncQueueWithServer()

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.count, 1, "precondition: the push was attempted")
        let serverRows = await spy.serverRows
        XCTAssertEqual(keys(serverRows), ["e1", "e2", "e3"], "precondition: the server stored nothing")
        XCTAssertEqual(held(w.player), ["e2"], "the removal is still held")
    }

    func test_aRemovalTheServerAlreadyHolds_retiresInTheSkippedPushBranch() async {
        // The server holds exactly the merged queue and this device confirmed it: the full sync skips its push, and the pull made
        // moments ago is the proof that the removal is carried.
        let e1 = episodeRow("e1"), e2 = episodeRow("e2"), e3 = episodeRow("e3")
        let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverEpisode("e3", sortOrder: 2)], version: 5)
        let w = await makeWorld(spy: spy, local: [e1, e3])
        await w.player.syncQueueWithServer()   // confirms [e1, e3]
        w.audio.appendToQueue([e2])
        w.player.removeFromQueue(e2)
        XCTAssertEqual(held(w.player), ["e2"], "precondition: the removal is held")

        await w.player.syncQueueWithServer()

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.count, 1, "precondition: the second sync skipped its push")
        XCTAssertTrue(w.player.queueRemovalHoldout.isEmpty, "the pull shows the server holds the payload without e2")
    }

    func test_aHeldRowThePullStillShows_isPushedAway_notSkippedAsMergedEqualsPulled() async {
        // The push-skip compare is against the RAW pull. Against the filtered rows, "merged equals pulled" would hold here (both
        // [e1, e3], and this device confirmed [e1, e3]), the removal would never be pushed, and the server would keep e2.
        let e1 = episodeRow("e1"), e2 = episodeRow("e2"), e3 = episodeRow("e3")
        let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverEpisode("e3", sortOrder: 2)], version: 5)
        let w = await makeWorld(spy: spy, local: [e1, e3])
        await w.player.syncQueueWithServer()   // confirms [e1, e3]
        w.audio.appendToQueue([e2])
        w.player.removeFromQueue(e2)
        await spy.appendServerRow(serverEpisode("e2", sortOrder: 3))   // another device queued e2 meanwhile
        let pushesBefore = await spy.pushes.count

        await w.player.syncQueueWithServer()

        let newPushes = await spy.pushes.dropFirst(pushesBefore)
        XCTAssertEqual(newPushes.count, 1, "the removal was pushed, not skipped")
        let serverRows = await spy.serverRows
        XCTAssertEqual(keys(serverRows), ["e1", "e3"], "so the server no longer holds e2")
        XCTAssertEqual(w.audio.queue.map(\.id), ["e1", "e3"])
        XCTAssertTrue(w.player.queueRemovalHoldout.isEmpty)
    }

    func test_aStandalonePush_thatIsSkippedBecauseTheServerHoldsItsQueue_retiresNothing() async {
        // That skip compares against a remembered payload, not a server read: the server can hold a row the payload never
        // carried, and its DELETE may not have landed.
        let e1 = episodeRow("e1"), e2 = episodeRow("e2"), e3 = episodeRow("e3")
        let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverEpisode("e3", sortOrder: 2)], version: 5)
        let w = await makeWorld(spy: spy, local: [e1, e3])
        await w.player.syncQueueWithServer()   // confirms [e1, e3]
        w.audio.appendToQueue([e2])
        w.player.removeFromQueue(e2)

        await w.player.pushQueueToProServer()

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.count, 1, "precondition: the standalone push was skipped")
        XCTAssertEqual(held(w.player), ["e2"], "a remembered payload settles nothing")
    }

    // MARK: - Clip rows

    func test_aClipRemovedBeforeItsPushLands_staysGone_andOnlyADeclaredPushRetiresIt() async {
        let serverRows = [serverEpisode("e1", sortOrder: 1), serverClip(momentA, sortOrder: 2)]
        let clip = clipRow(momentA)

        // Declared run: the push carries the removal.
        do {
            clearStandardDefaults()
            let spy = QueueDeclarationSpy(rows: serverRows, version: 5)
            let w = await makeWorld(spy: spy, local: [episodeRow("e1"), clip])
            await w.player.syncQueueWithServer()   // local [e1, momentA] after one declared sync
            XCTAssertEqual(w.audio.queue.map(\.id), ["e1", momentA], "precondition")
            w.player.removeClipRow(clip)

            await w.player.syncQueueWithServer()

            XCTAssertEqual(w.audio.queue.map(\.id), ["e1"], "declared: the clip row did not come back")
            let last = await spy.pushes.last
            XCTAssertEqual(last?.declaration, .declared)
            XCTAssertEqual(last.map { keys($0.items) }, ["e1"], "declared: the push is without momentA")
            XCTAssertTrue(w.player.queueRemovalHoldout.isEmpty, "declared: the hold is over")
        }

        // Undeclared run: an undeclared push cannot remove a clip row, so the hold stays.
        clearStandardDefaults()
        let spy = QueueDeclarationSpy(rows: serverRows, version: 5)
        let w = await makeWorld(spy: spy, local: [episodeRow("e1"), clip])
        await w.player.syncQueueWithServer()
        w.player.clipDeclarationSwitch = { false }
        w.player.removeClipRow(clip)

        await w.player.syncQueueWithServer()

        XCTAssertEqual(w.audio.queue.map(\.id), ["e1"], "undeclared: the clip row is gone locally")
        let last = await spy.pushes.last
        XCTAssertNil(last?.declaration, "precondition: that push was undeclared")
        let stored = await spy.serverRows
        XCTAssertTrue(stored.contains { $0.clip?.id == momentA }, "precondition: the server kept the clip row")
        XCTAssertEqual(held(w.player), [momentA], "undeclared: the hold stays")

        // The refresh that follows an undeclared push must not bring it back.
        w.player.clipDeclarationSwitch = { true }
        await w.player.refreshClipRowsAfterUndeclaredPush()
        XCTAssertEqual(w.audio.queue.map(\.id), ["e1"], "the post-undeclared-push clip refresh left the held clip row out")
    }

    func test_EDGE_theClipRefreshAfterAnUndeclaredPush_stillBringsBackAClipRowNobodyHolds() async {
        // Positive control for the refresh filter: with no hold the same refresh does bring the clip row back.
        let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverClip(momentA, sortOrder: 2)], version: 5)
        let w = await makeWorld(spy: spy, local: [episodeRow("e1"), clipRow(momentA)])
        await w.player.syncQueueWithServer()
        w.audio.replaceQueue([episodeRow("e1")])   // dropped by a sync-driven path: nothing is held
        w.player.clipDeclarationSwitch = { false }
        await w.player.pushQueueToProServer()
        w.player.clipDeclarationSwitch = { true }
        XCTAssertTrue(w.player.queueRemovalHoldout.isEmpty, "precondition: nothing is held")

        await w.player.refreshClipRowsAfterUndeclaredPush()

        XCTAssertEqual(w.audio.queue.map(\.id), ["e1", momentA], "with no hold the refresh brings the server's clip row back")
    }

    // MARK: - Lifetime of a hold-out

    func test_EDGE_aPushBuiltBeforeAHoldoutClear_retiresNothingRecordedAfterIt() async {
        // A clear (a sign-out and in, a lost and regained Pro, a profile switch) starts a new hold-out whose sequence numbers
        // restart. A payload built before it carries rows the new hold-out names, and its confirmation must not retire them.
        let e1 = episodeRow("e1"), e2 = episodeRow("e2"), e3 = episodeRow("e3")
        let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2),
                                             serverEpisode("e3", sortOrder: 3)], version: 5)
        let w = await makeWorld(spy: spy, local: [e1, e2, e3])
        let player = w.player
        player.removeFromQueue(e2)   // sequence 1: the payload below is built at 1 and carries e3
        await spy.setOnPush {
            player.setSyncClient(nil, deviceId: "holdout-sync-device")
            player.setSyncClient(spy, deviceId: "holdout-sync-device")
            player.removeFromQueue(e3)   // sequence 1 again, in the new hold-out
        }

        await player.syncQueueWithServer()
        await player.playbackSyncTask?.value

        let pushes = await spy.pushes
        XCTAssertEqual(pushes.first.map { keys($0.items) }, ["e1", "e3"], "precondition: the in-flight payload carried e3")
        XCTAssertEqual(held(player), ["e3"], "the payload was built before the clear: it retires nothing recorded after it")
        XCTAssertFalse(w.audio.queue.contains { $0.id == "e3" }, "and the removed episode stays out of the adopt")
    }

    func test_dropExpiredQueueRemovals_dropsWhatIsOlderThanMaxAge_andSavesTheResult() async {
        let spy = QueueDeclarationSpy(rows: [], version: 5)
        let w = await makeWorld(spy: spy, local: [episodeRow("e1"), episodeRow("e2")])
        w.player.removeFromQueue(episodeRow("e1"))
        let key = QueueRemovalHoldout.defaultsKey(owner: ownerA)

        w.player.dropExpiredQueueRemovals(now: Date().addingTimeInterval(QueueRemovalHoldout.maxAge - 3600))
        XCTAssertEqual(held(w.player), ["e1"], "inside the age limit it stays")

        w.player.dropExpiredQueueRemovals(now: Date().addingTimeInterval(QueueRemovalHoldout.maxAge + 3600))
        XCTAssertTrue(w.player.queueRemovalHoldout.isEmpty)
        XCTAssertNil(UserDefaults.standard.object(forKey: key), "and the aged-out hold-out is not left in defaults")
    }

    // MARK: - Owner ""

    func test_aPlayerWithNoActiveProfile_readsAnEmptyHoldout_whateverAStaleKeyHolds() async {
        // Owner "" holds nothing, but a run of an earlier build can have left its key behind: it must not filter a no-profile
        // player's pulls for the next 24 hours.
        var stale = QueueRemovalHoldout()
        stale.hold(episodeRow("e2"), at: Date())
        stale.save(owner: "", to: .standard)
        XCTAssertFalse(QueueRemovalHoldout.load(owner: "", from: .standard).isEmpty, "precondition: the stale key is there")
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)

        XCTAssertTrue(player.queueRemovalHoldout.isEmpty, "no settings manager: nothing is held")

        let spy = QueueDeclarationSpy(rows: [serverEpisode("e1", sortOrder: 1), serverEpisode("e2", sortOrder: 2)], version: 5)
        player.setSyncClient(spy, deviceId: "holdout-sync-device")
        await player.playbackSyncTask?.value
        audio.replaceQueue([episodeRow("e1")])
        await player.syncQueueWithServer()
        XCTAssertEqual(audio.queue.map(\.id), ["e1", "e2"], "the stale key did not filter the pull")
    }
}

import XCTest
import SwiftData
@testable import YourPods

/// Tests for `ProSyncOrchestrator` — full sync cycle including Pro-only steps.
///
/// The Pro orchestrator runs all sync steps: settings push/pull, subscriptions,
/// RSS refresh, auto-queue/download, episode actions, stats flush, groups sync,
/// and queue sync. Every step must be called.
@MainActor
final class ProSyncOrchestratorTests: XCTestCase {
    func test_pro_factoryPreservesEarlyRelistenDropPlacement() async throws {
        try await assertRelistenQueueFenceProfile(.yourpodsPro, publicEntry: false)
    }

    // MARK: - Field merge: the pull before a push of a partly edited note

    /// A note edited in some of its fields (a partial set) can take the server's value for the others, so the sync pulls
    /// `GET /annotations?since=` once BEFORE its push. A new note, which goes out whole, does not. However many notes are
    /// partly edited the pull is one request, since the per-IP budget is shared.
    func test_syncAnnotations_pullsFirst_onlyWhenAnEditCanMerge() async {
        enum Kind { case partlyEdited, new }
        let rows: [(name: String, notes: [Kind], calls: [String])] = [
            ("a partly edited note", [.partlyEdited], ["pull", "push"]),
            ("a new note", [.new], ["push"]),
            ("two partly edited notes: one pull, not two", [.partlyEdited, .partlyEdited], ["pull", "push"]),
            ("one partly edited note and one new note", [.partlyEdited, .new], ["pull", "push"]),
        ]
        for row in rows {
            let device = NotesDevice()
            defer { device.tearDown() }
            let server = FakeAnnotationServer(clock: Date())
            // The partly edited notes were synced once, then changed here; the new ones never were.
            let synced = row.notes.enumerated().filter { $0.element == .partlyEdited }.map { device.writeNote($0.offset + 1, text: "Original").annotationId }
            device.service.markAllClean()
            for id in synced {
                XCTAssertTrue(device.service.updateAnnotation(id: id, noteText: "Edited", color: nil, tags: []), row.name)
            }
            for (index, kind) in row.notes.enumerated() where kind == .new {
                device.writeNote(index + 1, text: "Original")
            }
            await server.setClock(Date().addingTimeInterval(120))

            await device.sync(server)

            let calls = await server.calls
            XCTAssertEqual(calls, row.calls, row.name)
            XCTAssertTrue(device.service.dirtyAnnotations().isEmpty, "\(row.name): everything went out")
        }
    }

    /// A failed pre-pull holds back ONLY the notes that needed the merge (dirty, live, partial set, not parked): pushed
    /// without the server's fields they would put the old values back. Everything that goes out whole still goes: a new
    /// note, a delete, a note of unknown edits (set 0). The held note stays dirty with its set and is retried next sync.
    func test_syncAnnotations_holdsBackOnlyTheMergeNotes_whenThePullBeforeItFails() async throws {
        let device = NotesDevice()
        defer { device.tearDown() }
        let server = FakeAnnotationServer(clock: Date())
        let held = device.writeNote(1, text: "Original").annotationId
        let unknown = device.writeNote(2, text: "Original").annotationId
        let deleted = device.writeNote(3, text: "Original").annotationId
        device.service.markAllClean()
        await server.seed(id: deleted, text: "Original")
        XCTAssertTrue(device.service.updateAnnotation(id: held, noteText: "Edited", color: nil, tags: []))
        XCTAssertTrue(device.service.updateAnnotation(id: unknown, noteText: "Edited", color: nil, tags: []))
        try XCTUnwrap(device.note(unknown)).editedFieldsRaw = 0   // dirtied by an older build: pushed whole
        XCTAssertTrue(device.service.deleteAnnotation(id: deleted))
        let new = device.writeNote(4, text: "New").annotationId
        await server.setClock(Date().addingTimeInterval(120))
        await server.failPulls(true)

        await device.sync(server)

        var calls = await server.calls
        XCTAssertEqual(calls, ["pull", "push"], "the pull failed; the whole-row notes still went out")
        var chunks = await server.pushedChunks
        XCTAssertEqual(Set(chunks.flatMap { $0.map(\.id) }), [new, deleted, unknown], "the new note, the delete and the unknown-set note")
        XCTAssertEqual(device.note(held)?.isDirty, true, "the note that needed the merge stays dirty")
        XCTAssertEqual(device.note(held)?.editedFields, [.text], "with its set")

        await server.failPulls(false)
        await device.sync(server)

        calls = await server.calls
        XCTAssertEqual(calls.suffix(2), ["pull", "push"], "the next sync pulls, merges and pushes the held note")
        chunks = await server.pushedChunks
        XCTAssertEqual(chunks.last?.map(\.id), [held])
        XCTAssertEqual(device.note(held)?.isDirty, false)
    }

    /// When the only dirty note is the one held back, the sync does not ask again after the failed pre-pull: one request
    /// that failed is enough for this cycle.
    func test_syncAnnotations_doesNotPullAgain_whenOnlyAHeldBackNoteIsDirty() async {
        let device = NotesDevice()
        defer { device.tearDown() }
        let server = FakeAnnotationServer(clock: Date())
        let id = device.writeNote(1, text: "Original").annotationId
        device.service.markAllClean()
        XCTAssertTrue(device.service.updateAnnotation(id: id, noteText: "Edited", color: nil, tags: []))
        await server.failPulls(true)

        await device.sync(server)

        let calls = await server.calls
        XCTAssertEqual(calls, ["pull"], "one failed pull, no second try and no push")
        XCTAssertEqual(device.note(id)?.isDirty, true)
    }

    /// A pre-pull that stops short of the end of the delta counts as failed for the merge, like a thrown error: the server
    /// may hold the newer edit on a page not read. The cap (20 pages with `hasMore` still true) and a cursor that does not
    /// advance both leave the partial note held while a new note goes out.
    func test_syncAnnotations_holdsBackThePartialNote_whenThePullBeforeItIsCutShort() async throws {
        let stuck = "2026-10-25T10:00:00.000001Z"
        let rows: [(name: String, respond: @Sendable (Int) -> AnnotationSyncResponse, pulls: Int)] = [
            ("20 pages and hasMore still true", { call in
                AnnotationSyncResponse(synced: nil, dropped: nil, annotations: [],
                                       syncedAt: String(format: "2026-10-25T10:00:00.%06dZ", call + 1), hasMore: true)
            }, ProSyncOrchestrator.maxAnnotationPagesPerCycle),
            ("hasMore with a cursor that does not advance", { _ in
                AnnotationSyncResponse(synced: nil, dropped: nil, annotations: [], syncedAt: stuck, hasMore: true)
            }, 2),
        ]
        for row in rows {
            let device = NotesDevice()
            defer { device.tearDown() }
            let held = device.writeNote(1, text: "Original").annotationId
            device.service.markAllClean()
            XCTAssertTrue(device.service.updateAnnotation(id: held, noteText: "Edited", color: nil, tags: []), row.name)
            let new = device.writeNote(2, text: "New").annotationId
            let client = ParkingAnnotationClient(
                onPush: { _, items in AnnotationSyncResponse(synced: items.count, dropped: 0, annotations: [],
                                                             syncedAt: "2026-10-25T11:00:00Z") },
                onPull: row.respond)

            await device.sync(client)

            let pulls = await client.pullCount
            XCTAssertEqual(pulls, row.pulls, "\(row.name): the pre-pull ran to its stop")
            let chunks = await client.pushedChunks
            XCTAssertEqual(chunks.flatMap { $0.map(\.id) }, [new], "\(row.name): only the new note went out")
            XCTAssertEqual(device.note(held)?.isDirty, true, "\(row.name): the partial note is held")
            XCTAssertEqual(device.note(held)?.editedFields, [.text], "\(row.name): with its set")
        }
    }

    /// The held-back set is read from the parked episodes AFTER the pre-pull, not before: a delete in a page already applied
    /// releases a park, and the note it freed is then a note that needs the merge. Read before, it would be pushed whole while
    /// the pull that failed may have left the server's newer values unread.
    func test_syncAnnotations_holdsBackANoteWhosePark_aPulledDeleteReleased_beforeTheCutShortPullEnded() async throws {
        let device = NotesDevice()
        let parking = device.service.limitParking
        parking.releaseEverything()
        defer { parking.releaseEverything(); device.tearDown() }
        let parked = device.writeNote(1, text: "Original")
        let parkedId = parked.annotationId
        let other = device.writeNote(2, text: "Original").annotationId
        device.service.markAllClean()
        for id in [parkedId, other] {
            XCTAssertTrue(device.service.updateAnnotation(id: id, noteText: "Edited", color: nil, tags: []))
        }
        parking.park(episodeUrls: ["https://example.com/ep1.mp3"], profileId: "notes-device")
        XCTAssertEqual(parking.parkedEpisodeUrls(profileId: "notes-device"), ["https://example.com/ep1.mp3"], "precondition")
        let cursor = "2026-10-25T10:00:00.000001Z"
        let client = ParkingAnnotationClient(
            onPush: { _, items in AnnotationSyncResponse(synced: items.count, dropped: 0, annotations: [], syncedAt: "2026-10-25T11:00:00Z") },
            onPull: { _ in
                // Page 1 carries a delete (news: no cursor was stored) and says more is coming; page 2 repeats the cursor, which
                // cuts the pull short.
                AnnotationSyncResponse(
                    synced: nil, dropped: nil,
                    annotations: [AnnotationDeltaItem(id: "99999999-9999-9999-9999-999999999999", deleted: true, updatedAt: cursor,
                                                      episodeUrl: "https://example.com/ep9.mp3", annotation: nil)],
                    syncedAt: cursor, hasMore: true)
            })

        await device.sync(client)

        let pulls = await client.pullCount
        XCTAssertEqual(pulls, 2, "precondition: the pull applied page 1 and was cut short on page 2")
        XCTAssertEqual(parking.parkedEpisodeUrls(profileId: "notes-device"), [], "precondition: the pulled delete released the park")
        let chunks = await client.pushedChunks
        XCTAssertEqual(chunks.flatMap { $0.map(\.id) }, [], "the note the delete freed needs the merge too: neither partial note is pushed")
        XCTAssertEqual(device.note(parkedId)?.isDirty, true)
        XCTAssertEqual(device.note(other)?.isDirty, true)
    }

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private var baselineDir: URL!
    private let testProfileId = "test-profile-pro-orch"

    override func setUp() async throws {
        try await super.setUp()
        ScriptedURLProtocol.reset()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, Annotation.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        
        // Set up a Pro profile for settings sync
        let proProfile = ServerProfile(
            id: testProfileId,
            name: "Pro Test",
            baseUrl: "https://api.yourpods.app",
            username: "test",
            deviceId: "test-device",
            profileType: .yourpodsPro,
            proProfileName: "testpro"
        )
        // Store profile in UserDefaults the way the real app does
        let profiles = try! JSONEncoder().encode([proProfile])
        UserDefaults.standard.set(profiles, forKey: "serverProfiles")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        settingsManager = SettingsManager.withTestAccounts()
        downloadManager = DownloadManager()
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager

        // Step 5d now pushes under CAS, so the sync reads and writes the per-episode
        // baseline store. Left on its default it is a real profile-scoped file in the
        // container, shared with every other run of this class.
        baselineDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pro-orch-baselines-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: baselineDir, withIntermediateDirectories: true)
        playerManager.playbackBaselines = PlaybackBaselineStore(
            fileURL: baselineDir.appendingPathComponent("baselines.json")
        )
    }

    override func tearDown() async throws {
        // The stub's storage is `static`, so anything a test seeds outlives it. A populated
        // `bodiesByPath` left behind lets the NEXT test be served a body it never seeded —
        // the same wrong-caller-gets-the-body failure path routing was added to prevent,
        // sourced from a previous test rather than a concurrent request.
        ScriptedURLProtocol.reset()
        clearTestDefaults()
        try? FileManager.default.removeItem(at: baselineDir)
        baselineDir = nil
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        let keys = [
            "activeProfileId",
            "subscriptionUrls_\(testProfileId)",
            "lastSubscriptionSync_\(testProfileId)",
            "lastEpisodeActionSync_\(testProfileId)",
            "pendingSubscriptionAdds_\(testProfileId)",
            "pendingSubscriptionRemovals_\(testProfileId)",
            "pendingSubscriptionFetches_\(testProfileId)",
            "pendingFavoritePushes_\(testProfileId)",
            "pendingFavoritePushes_global",
            "episodeActionMap",
            "savedQueue",
            "savedCurrentItem",
            "savedCurrentPosition",
            "serverProfiles",
            "proFirstSyncCompleted_testpro",
            "proSettingsBase_testpro",
            "proSettingsBaseAccount_testpro",
            "proFirstReconcileOwedAfterSwitch_testpro",
            "proPodcastSettingsAccountChanged_testpro",
            "proSettingsCarriedFromAnotherAccount_testpro",
            "proFirstSyncGuardBeforeThisBuild_testpro",
            "proPodcastSettingsBaseAccount_testpro",
            "proPodcastSettingsFirstPullOwed_testpro",
            "proPodcastSettingsFirstPullAfterSwitch_testpro",
            "proPodcastSettingsCarriedFromAnotherAccount_testpro",
            // Group sync: the groups pull bookkeeping and the assignment base the Pro sync leaves behind, and the
            // tier verdict the group-assignments test seeds.
            "groupsBase_testpro",
            "groupsPullCompleted_testpro",
            "groupsVersion_testpro",
            "groupsStateOwner_testpro",
            "groupsSeenFromServer_test-profile-pro-orch_testpro",
            "groupAssignmentsBase_test-profile-pro-orch_testpro",
            "groupAssignmentsDeliberatelyEmptied_test-profile-pro-orch",
            "podcastGroups_test-profile-pro-orch",
            // The per-podcast settings delta cursor. Durable by design, so the next test's first pull would send it.
            "podcastSettingsCursor_test-profile-pro-orch_testpro",
            // The notes the server refused for the episode limit, and the notes cursor the sync that refused them stores
            // (per profile).
            NotesLimitParking.defaultsKey,
            SettingsManager.annotationsCursorKey(profileId: "test-profile-pro-orch"),
            // The translations cursor (the spy answers `syncedAt: since`, so none is stored today).
            SettingsManager.translationsCursorKey(profileId: "test-profile-pro-orch"),
            SettingsManager.proServerVerdictKey,
            SettingsManager.proSettingsReadGatedKey,
            SettingsManager.proQueueReadGatedKey,
            SettingsManager.proTierAccountKey,
            // The first-sync settings test adopts the server's auto-queue mode. Left set, it
            // outlives the run on this simulator and auto-queues episodes in the next run's
            // queue-asserting tests.
            "defaultAutoQueueMode",
            // The push tests' customization. Left set, it makes every later run's settings
            // look customized, which hid that the pull-before-push test seeded none.
            "playbackSpeed",
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }

        // The mid-sync switch test's second profile (id `test-profile-pro-orch-other`, name `otherpro`): the background half of that test
        // leaves keys of its own (`proSettingsBase_otherpro`, `proFirstSyncCompleted_otherpro`, the subscription keys scoped
        // by the id). Their names end in the profile name or carry the id, so they go by match, not by a list that can drift.
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.hasSuffix("_otherpro") || key.contains("test-profile-pro-orch-other") {
            UserDefaults.standard.removeObject(forKey: key)
        }

        // The delta cursor, cleared by PREFIX rather than by an exact key. It is durable
        // by design — that is the whole point of the fix — so a cursor committed by one
        // test is still there for the next, and the following `?since=` then asks the
        // server for changes after that window, which a stub answers with nothing. The
        // precondition then fails in the SECOND test to run, whichever that is, which is
        // why these two looked mutually exclusive.
        //
        // By prefix because the scoping id is not necessarily `testProfileId`: the service
        // scopes by its effective profile, and this codebase has more than one notion of
        // "the profile" — a UUID and a Pro profile NAME. Guessing which one is in the key
        // is how the group-sync wipe happened; matching the family avoids repeating it.
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.hasPrefix("lastEpisodeActionSyncToken_")
            || key.hasPrefix(EpisodeActionSyncService.hiddenRereadDoneKeyPrefix)
            || key.hasPrefix(EpisodeActionSyncService.hiddenRereadCursorKeyPrefix)
            || key.hasPrefix(EpisodeActionSyncService.hiddenRereadBindingKeyPrefix)
            || key.hasPrefix("pendingHiddenPushes_") || key == "hiddenEpisodeGuids" {
            UserDefaults.standard.removeObject(forKey: key)
        }

        // The completion outbox persists to a FILE, not UserDefaults, and survives the
        // whole test run. An `enqueueCompletion` from an earlier test therefore adds an
        // extra outbox drain here — one extra network request — which shifts every
        // subsequent response off by one against a stubbed transport. That is the actual
        // cause of the "mysterious second /playback/recent request" and of these two tests
        // being mutually flaky: whichever ran second inherited the other's outbox. It was
        // never a timing race.
        for profile in [testProfileId, nil] {
            let url = EpisodeActionSyncService.completionOutboxFileURL(forProfile: profile)
            try? FileManager.default.removeItem(at: url)
            // The stops owed to the server persist the same way, in the one stops file: one a test left there
            // would be replayed first in the next test's playback chain, a call that test never stubbed.
            try? FileManager.default.removeItem(at: PlaybackBaselineStore.sharedStopsFileURL)
            try? FileManager.default.removeItem(at: PlaybackBaselineStore.sharedDismissedFileURL)
        }
    }

    // MARK: - Positive: All Pro steps run

    /// The end-of-import sync sends every pending add in ONE push; the client then batches it.
    func test_pro_pendingAdds_goUpInOnePush() async {
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let adds = ["https://a.example.com/feed", "https://b.example.com/feed", "https://c.example.com/feed"]
        for url in adds { manager.addPendingSubscriptionAdd(url) }

        _ = await ProSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        let pushed = await spy.pushedAdds
        XCTAssertEqual(pushed.count, 1, "one push for all pending adds")
        XCTAssertEqual(Set(pushed.first ?? []), Set(adds))
    }

    /// Pro sync must sync subscriptions via the Pro client.
    func test_pro_syncsSubscriptions() async {
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: spy)

        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let wasCalled = await spy.pullSubscriptionsCalled
        XCTAssertTrue(wasCalled,
                      "Pro orchestrator must sync subscriptions")
    }

    /// Which folder a show is in syncs after the groups pull: the Pro cycle asks for
    /// `GET /groups/assignments` once `GET /groups` has answered.
    func test_pro_syncsGroupAssignments_afterTheGroupsPull() async throws {
        settingsManager.recordProVerdict(isPro: true)
        XCTAssertFalse(settingsManager.proSyncWritesBlocked, "precondition: a Pro account may sync groups")
        ScriptedURLProtocol.reset()
        let proClient = Self.makeScriptedProClient()
        manager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        // One body that decodes as both groups responses: no groups, no assignments.
        ScriptedURLProtocol.stickyBodiesByPath = [
            "/groups": Data(#"{"profileName":"testpro","groups":[],"groupsVersion":1,"assignments":[],"assignmentsVersion":1}"#.utf8),
        ]
        ScriptedURLProtocol.requestCountReset()

        _ = await ProSyncOrchestrator(client: proClient).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let paths = ScriptedURLProtocol.requestPaths
        let groupsPull = try XCTUnwrap(paths.firstIndex(of: "/api/yourpods/groups"), "precondition: the groups pull ran — \(paths)")
        let assignmentsPull = try XCTUnwrap(paths.firstIndex(of: "/api/yourpods/groups/assignments"),
                                            "the assignments pull must run — \(paths)")
        XCTAssertGreaterThan(assignmentsPull, groupsPull, "the assignments pull follows the groups pull")
    }

    // MARK: - Listening stats go out only under the identity the sync started with (audit 03.7)

    private func statsListen(_ guid: String) -> ProStatsEvent {
        ProStatsEvent(podcastUrl: "https://example.com/feed", episodeUrl: "https://example.com/\(guid).mp3", episodeGuid: guid,
                      eventType: .listen, fromPosSec: 0, toPosSec: 60, durationSec: 60, contentSec: 60, speed: 1, deviceId: "d")
    }

    private var statsPosts: Int { ScriptedURLProtocol.requestPaths.filter { $0.hasSuffix("/stats/events") }.count }

    private func runProSync(_ client: YourPodsProClient) async {
        _ = await ProSyncOrchestrator(client: client).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)
    }

    /// The Pro cycle uploads the listening this profile buffered, through the client the sync runs with.
    func test_pro_uploadsTheActiveProfilesBufferedListeningStats() async throws {
        settingsManager.recordProVerdict(isPro: true)
        playerManager.settingsManager = settingsManager
        ScriptedURLProtocol.reset()
        let proClient = Self.makeScriptedProClient()
        manager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        await playerManager.statsBuffer.record(statsListen("stats-1"))
        ScriptedURLProtocol.requestCountReset()

        await runProSync(proClient)

        XCTAssertEqual(statsPosts, 1, "the stats step posts the buffered event — \(ScriptedURLProtocol.requestPaths)")
        let left = await playerManager.statsBuffer.pending
        XCTAssertTrue(left.isEmpty, "an uploaded batch leaves the buffer")
    }

    /// The server dedupes listening events on `clientUuid` across accounts, and a request's token is the signed-in
    /// account's at send time. A sync that began under profile A therefore sends nothing once A is no longer active: not
    /// the active profile's buffer through A's client, and not A's buffer either. Both wait for their owner.
    func test_pro_leavesListeningStatsForTheirOwners_whenTheProfileChangesMidSync() async throws {
        settingsManager.recordProVerdict(isPro: true)
        playerManager.settingsManager = settingsManager
        let otherId = "test-profile-pro-orch-other"
        var saved = ServerProfile.loadSaved()
        saved.append(ServerProfile(id: otherId, name: "Other Pro", baseUrl: "https://api.yourpods.app", username: "other",
                                   deviceId: "other-device", profileType: .yourpodsPro, proProfileName: "testpro"))
        UserDefaults.standard.set(try JSONEncoder().encode(saved), forKey: "serverProfiles")
        ScriptedURLProtocol.reset()
        let proClient = Self.makeScriptedProClient()
        manager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        let buffersA = playerManager.statsBuffer
        let heardUnderA = statsListen("a-1")
        await buffersA.record(heardUnderA)
        ScriptedURLProtocol.requestCountReset()
        ScriptedURLProtocol.heldPathFragments = ["/subscriptions"]

        let sync = Task { await runProSync(proClient) }
        let deadline = Date().addingTimeInterval(10)
        while ScriptedURLProtocol.heldCount == 0 && Date() < deadline { await Task.yield() }
        XCTAssertGreaterThan(ScriptedURLProtocol.heldCount, 0, "precondition: the sync is on the wire, before its stats step")

        UserDefaults.standard.set(otherId, forKey: "activeProfileId")
        playerManager.setSyncClient(Self.makeScriptedProClient(), deviceId: "other-device")
        await drainWireUpPlaybackSync()
        await playerManager.statsBufferRewire?.value
        let buffersB = playerManager.statsBuffer
        let heardUnderB = statsListen("b-1")
        await buffersB.record(heardUnderB)
        ScriptedURLProtocol.releaseHeld()
        await sync.value

        XCTAssertEqual(statsPosts, 0, "a sync that began under A posted listening stats after A stopped being active")
        let stillA = await buffersA.pending
        XCTAssertEqual(stillA.map(\.id), [heardUnderA.id], "A's events wait for A")
        let stillB = await buffersB.pending
        XCTAssertEqual(stillB.map(\.id), [heardUnderB.id], "B's events are not A's sync's to send")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        playerManager.cancelInFlightPlaybackSync()
    }

    /// A whole Pro cycle against the wire. The server answers the notes push with a `refused`
    /// list; the refused note is not marked synced, and its episode is parked so the next push leaves it out.
    func test_pro_aNoteTheServerRefusedForTheLimit_staysDirty_andItsEpisodeIsParked() async throws {
        settingsManager.recordProVerdict(isPro: true)
        let episodeUrl = "https://example.com/over-the-limit.mp3"
        let note = try XCTUnwrap(manager.annotationService.createAnnotation(
            episodeUrl: episodeUrl, podcastUrl: "https://example.com/feed.xml", timestampSec: 1, noteText: "Over the limit"))
        let id = note.annotationId
        ScriptedURLProtocol.reset()
        let proClient = Self.makeScriptedProClient()
        manager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        ScriptedURLProtocol.stickyBodiesByPath = [
            "/annotations/sync": Data(#"{"synced":0,"annotations":[],"syncedAt":"2026-10-23T00:00:00Z","refused":[{"id":"\#(id)","code":"episode_limit"}]}"#.utf8),
        ]
        ScriptedURLProtocol.requestCountReset()

        _ = await ProSyncOrchestrator(client: proClient).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        XCTAssertEqual(ScriptedURLProtocol.requestCount(forPathContaining: "/annotations/sync"), 1,
                       "precondition: the cycle pushed the note — \(ScriptedURLProtocol.requestPaths)")
        XCTAssertTrue(note.isDirty, "a note refused for the limit is not marked synced")
        XCTAssertEqual(manager.annotationService.limitParking.parkedEpisodeUrls(profileId: testProfileId), [episodeUrl],
                       "its episode is parked for the profile that was syncing")

        ScriptedURLProtocol.requestCountReset()
        _ = await ProSyncOrchestrator(client: proClient).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )
        XCTAssertEqual(ScriptedURLProtocol.requestCount(forPathContaining: "/annotations/sync"), 0,
                       "the next cycle does not push the parked note again — \(ScriptedURLProtocol.requestPaths)")
        XCTAssertTrue(note.isDirty)
    }

    /// Pro sync must fetch episode actions.
    func test_pro_syncsEpisodeActions() async {
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: spy)

        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let wasCalled = await spy.getEpisodeActionsCalled
        XCTAssertTrue(wasCalled,
                      "Pro orchestrator must sync episode actions")
    }

    /// Pending unstars go up in one batch request, not one request each. The spy records `unfavoriteEpisodes`: the
    /// protocol's default would loop the singular call and the batch would never be seen.
    func test_pro_drainsPendingUnstarsInOneBatch() async throws {
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let urls = (1...3).map { "https://cdn.example.com/u\($0).mp3" }
        manager.episodeActionSync.recordPendingFavoritePushes(urls.enumerated().map {
            (guid: "u\($0.offset)", episodeUrl: $0.element, podcastUrl: "https://feeds.example.com/show.xml", favorited: false)
        })
        XCTAssertEqual(manager.episodeActionSync.pendingFavoritePushes().count, 3, "precondition")

        _ = await ProSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        let batches = await spy.unfavoriteBatches
        XCTAssertEqual(batches.count, 1, "one request for all pending unstars")
        XCTAssertEqual(Set(batches.first ?? []), Set(urls))
        XCTAssertTrue(manager.episodeActionSync.pendingFavoritePushes().isEmpty, "every unstar is settled")
    }

    /// A pending star goes up with what its snapshot remembers about its episode, so the web can
    /// name a starred episode that has left its feed. The spy records `favoriteEpisodes`: the protocol's default swallows it.
    func test_pro_drainsPendingStarsWithTheirSnapshot() async throws {
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let sync: EpisodeActionSyncService = manager.episodeActionSync
        sync.setFavorite(guid: "ep-42-guid", favorited: true, snapshot: FavoriteEpisodeSnapshot(
            title: "Episode 42", podcastTitle: "Example Show", artworkUrl: "https://cdn.example.com/art.jpg"))
        sync.recordPendingFavoritePush(guid: "ep-42-guid", episodeUrl: "https://cdn.example.com/ep-42.mp3",
                                       podcastUrl: "https://feeds.example.com/show.xml", favorited: true)

        _ = await ProSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        let batches = await spy.favoriteBatches
        XCTAssertEqual(batches.count, 1, "one request for the pending star")
        let sent = try XCTUnwrap(batches.first?.first)
        XCTAssertEqual(sent.episodeUrl, "https://cdn.example.com/ep-42.mp3")
        XCTAssertEqual(sent.title, "Episode 42")
        XCTAssertEqual(sent.podcastTitle, "Example Show")
        XCTAssertEqual(sent.artUrl, "https://cdn.example.com/art.jpg")
        XCTAssertEqual(sent.episodeGuid, "ep-42-guid")
        XCTAssertTrue(sync.pendingFavoritePushes().isEmpty, "the star is settled")
    }

    // MARK: - Ultra done marks

    private static let doneMoment = "ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11"
    private static let doneTopic = "ultra-topic:11111111-1111-4111-8111-111111111111"

    /// A Pro sync replays the done marks a failed post left behind: Step 9 of the foreground cycle (after the annotation
    /// sync) and, in the background cycle, right after the queue sync (a tiny idempotent request belongs early in a short
    /// budget). Each cycle gets its own outbox and spy.
    func test_pro_syncReplaysThePendingUltraDoneMarks_inTheForegroundAndTheBackgroundCycle() async throws {
        for background in [false, true] {
            let label = background ? "background" : "foreground"
            let spy = ProOrchestratorSpy()
            let outbox = try UltraDoneMarkTestSupport.makeOutbox(self, pending: [Self.doneMoment, Self.doneTopic])
            playerManager.ultraPlayedOutbox = outbox
            manager.setSyncClient(spy, deviceId: "test-device")
            // `PodcastManager.setSyncClient` forwards to `PlayerManager`, so the line above has already spawned the launch
            // pulls; the wire-up below replaces that task and drops the only handle to it. Drain after EVERY wire-up, or a
            // launch pull still in flight lands its calls in `callOrder` inside the cycle this test reads the order of.
            await drainWireUpPlaybackSync()
            playerManager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()

            _ = await ProSyncOrchestrator(client: spy).sync(
                podcastManager: manager,
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                conflictStrategy: .serverWins,
                isBackground: background
            )

            let posted = await spy.clipPlayedIds
            XCTAssertEqual(posted, [Self.doneMoment, Self.doneTopic], "[\(label)] each pending mark is posted once, in order")
            XCTAssertEqual(outbox.pending, [], "[\(label)] a 204 drops the entries")
            let order = await spy.callOrder
            let marks = order.indices.filter { order[$0] == "clipPlayed" }
            XCTAssertEqual(marks.count, 2, "[\(label)] precondition: both posts reached the client")
            let first = try XCTUnwrap(marks.first)
            // `order[first - 1]` below traps on 0 (and a trap wedges xcodebuild), so this is a guard, not an assert.
            guard first > 0 else {
                XCTFail("[\(label)] the cycle made no calls before the done marks: \(order)")
                continue
            }
            XCTAssertEqual(marks, [first, first + 1], "[\(label)] the two posts are one run of calls")
            if background {
                // Priority 2b: right after the queue sync, early in a short budget, with the rest of the cycle still to come.
                XCTAssertTrue(["getQueue", "syncQueue"].contains(order[first - 1]),
                              "[background] the done marks follow the queue sync directly; the call before them was \(order[first - 1])")
                XCTAssertNotEqual(order.last, "clipPlayed", "[background] the cycle goes on after the done marks")
            } else {
                // Step 9: the last thing the foreground cycle does, so nothing after it reaches the client.
                XCTAssertEqual(Array(order.suffix(2)), ["clipPlayed", "clipPlayed"], "[foreground] the done marks are the last two calls")
            }
        }
    }

    /// The after-sync pass is `refreshAndSync`'s, not this orchestrator's. In an
    /// Ultra-only world (a gPodder profile syncing, the YourPods account saved for Ultra) with a mark and a vote owed and the pass
    /// wired on the manager, this orchestrator's own `sync` sends the Ultra-only account's server nothing. Its own drain goes through
    /// the client it holds, and no owed entry is on the player manager here, so nothing goes through the account's client.
    func test_sync_makesNoUltraCall_fromInsideTheOrchestrator_evenInUltraOnlyMode() async throws {
        UltraPassURLProtocol.reset()
        defer { UltraPassURLProtocol.reset() }
        let rig = try UltraAfterSyncRig(test: self, active: UltraOnlyWireWorld.gPodder, mode: UltraOnlyWireWorld.yourPods.id,
                                        marks: 1, votes: 1)
        manager.afterSyncPass = { await rig.pass.run() }
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await drainWireUpPlaybackSync()

        _ = await ProSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        XCTAssertEqual(UltraPassURLProtocol.calls, [], "a Pro sync sends the Ultra-only account's server nothing: the pass is refreshAndSync's")
        // Control: the same world's pass does send, so the empty list above is the orchestrator's doing.
        await rig.pass.run()
        XCTAssertEqual(UltraPassURLProtocol.calls, ["clipPlayed", "submitVote"])
    }

    /// Under a YourPods profile the server prunes follows itself, so a server removal reaches the hook
    /// (the control) and records no unfollow, whether the mode is absent or names this very profile.
    func test_aServerRemoval_underAYourPodsProfile_queuesNoUnfollow() async throws {
        let follows = try JSONDecoder().decode(UltraFollowsAnswer.self, from: UltraFixtures.data("ultra-follows-response")).follows
        let show = try XCTUnwrap(follows.first?.feedUrl, "the fixture's followed show")
        let pro = ServerProfile(id: testProfileId, name: "Pro Test", baseUrl: "https://api.yourpods.app", username: "test",
                                deviceId: "test-device", profileType: .yourpodsPro, proProfileName: "testpro")
        for (name, mode) in [("mode absent", nil), ("the mode names this profile", pro.id)] as [(String, String?)] {
            try await tearDown()
            try await setUp()
            UltraPassURLProtocol.reset()
            context.insert(Podcast(url: show, title: "Show"))
            try context.save()
            manager.associateWithCurrentProfile(url: show)
            UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
            let rig = try UltraAfterSyncRig(test: self, active: pro, mode: mode, marks: 0, votes: 0)
            rig.inputs.follows = follows
            XCTAssertNil(rig.resolver.ultraOnlyAccount, "precondition, \(name): not Ultra-only")
            var fired: [[String]] = []
            rig.observeRemovals(on: manager) { fired.append($0) }
            manager.afterSyncPass = { await rig.pass.run() }
            let spy = ProOrchestratorSpy()
            await spy.setSubscriptionDelta(add: [], remove: [show])
            manager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()
            playerManager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()
            manager.loadSubscriptions()

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            XCTAssertEqual(fired, [[show]], "\(name): control: the removal reached the hook")
            XCTAssertEqual(rig.unfollows.pending, [], "\(name): no unfollow is recorded")
            XCTAssertEqual(UltraPassURLProtocol.calls, [], "\(name): nothing reaches the Ultra server")
            playerManager.cancelInFlightPlaybackSync()
            manager.afterSyncPass = nil
        }
        UltraPassURLProtocol.reset()
    }

    // MARK: - Un-completes owed to the server

    /// An un-mark this device could not send (offline, paused, or before a relaunch) is replayed by the Pro sync at the tap's stamp.
    /// No show is inserted: the drain sends from the entry alone, and a library show would make the sync's RSS step fetch its feed.
    func test_pro_refreshAndSync_replaysAnOwedUncomplete_atTheTapsStamp() async throws {
        let feed = "https://pro-owed.example.com/feed", audioUrl = "https://pro-owed.example.com/ep.mp3"
        defer { UserDefaults.standard.removeObject(forKey: "pendingUncompletes_\(testProfileId)") }
        let unmarkedAt = Date().addingTimeInterval(-3600)
        manager.episodeActionSync.recordPendingUncomplete(guid: "pro-owed-ep", .init(
            podcastUrl: feed, episodeUrl: audioUrl, stamp: unmarkedAt, restoredPosition: nil, restoredTotal: nil, restoredTimestamp: nil))
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value

        _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                         settingsManager: settingsManager, strategy: .serverWins)

        let sent = await spy.uncompletes
        XCTAssertEqual(sent.map(\.url), [audioUrl])
        XCTAssertEqual(sent.first?.stamp, unmarkedAt, "replayed at the tap's stamp, never re-stamped")
        XCTAssertTrue(manager.episodeActionSync.pendingUncompletes().isEmpty, "a 2xx clears it")
    }

    /// Step 5e: the window was pulled before this cycle's drain delivered the owed un-complete, so it cannot speak for the
    /// episode. A page pulled after the landing can: a genuine newer finish elsewhere still applies.
    func test_pro_applyPulledWindow_anOwedUncompleteLandsFirst_andOnlyALaterWindowsCompletionApplies_table() async throws {
        let rows: [(name: String, pulledAfterTheLanding: Bool, expectedPlayed: Bool)] = [
            ("the window this cycle pulled before the un-complete landed", false, false),
            ("a page pulled after it landed: a genuine newer finish", true, true),
        ]
        defer { UserDefaults.standard.removeObject(forKey: "pendingUncompletes_\(testProfileId)") }
        manager.episodeActionSync.uncompleteMinInterval = 0   // the pace is tested with a fake clock; no row waits for it
        for (n, row) in rows.enumerated() {
            let guid = "pro-owed-window-\(n)", feed = "https://pro-owed.example.com/feed-\(n)"
            let audioUrl = "https://pro-owed.example.com/\(guid).mp3"
            try insertSeedableEpisode(feedUrl: feed, guid: guid, audioUrl: audioUrl)   // unplayed at 10:00: the row after the un-mark
            manager.episodeActionSync.recordPendingUncomplete(guid: guid, .init(
                podcastUrl: feed, episodeUrl: audioUrl, stamp: Date().addingTimeInterval(-3600),
                restoredPosition: nil, restoredTotal: nil, restoredTimestamp: nil))
            let spy = ProOrchestratorSpy()
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")
            playerManager.cancelInFlightPlaybackSync()
            await playerManager.playbackSyncTask?.value
            let orchestrator = ProSyncOrchestrator(client: spy)
            func window() -> EpisodeActionSyncService.PulledWindow {
                .init(hidden: [], favorite: [], completed: [CompletedStateChange(guid: guid)], uncompleted: [],
                      hasMore: false, cursor: nil, pulledAt: Date())
            }
            if row.pulledAfterTheLanding {
                await orchestrator.applyPulledWindowAndCommitCursor(window: .empty, podcastManager: manager,
                                                                    playerManager: playerManager, logLabel: "test")
            }
            await orchestrator.applyPulledWindowAndCommitCursor(window: window(), podcastManager: manager,
                                                                playerManager: playerManager, logLabel: "test")

            let sent = await spy.uncompletes.map(\.url)
            XCTAssertEqual(sent, [audioUrl], "[\(row.name)] the owed un-complete went out first")
            let played = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first?.isPlayed
            XCTAssertEqual(played, row.expectedPlayed, row.name)
        }
    }

    // MARK: - Stops owed to the server

    /// A stop that failed to reach the server goes out first in the playback chain, in the foreground and the background cycle
    /// alike, before Step 5b reads the server's now-playing: the read, and the reconcile behind it, must see the stop landed.
    /// The spy answers `nil` (a server with nothing to say about CAS), which is an answer, so the stop is retired.
    func test_pro_playbackChain_replaysAPendingStop_beforeReadingTheServersNowPlaying_inForegroundAndBackground() async throws {
        let stopped = "https://example.com/stopped.mp3"
        for background in [false, true] {
            let label = background ? "background" : "foreground"
            let spy = ProOrchestratorSpy()
            playerManager.settingsManager = settingsManager
            manager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()
            playerManager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()
            // Seeded after the wire-up: the launch task replays stops too, and would send it before the cycle under test.
            let owner = try XCTUnwrap(playerManager.stopOutboxOwner, "[\(label)] precondition: a YourPods profile keeps its stops")
            playerManager.playbackBaselines.recordStop(.fixture(owner: owner, url: stopped, at: Date(timeIntervalSince1970: 1_700_000_000)))
            let callsBefore = await spy.callOrder.count

            _ = await ProSyncOrchestrator(client: spy).sync(
                podcastManager: manager,
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                conflictStrategy: .serverWins,
                isBackground: background
            )

            let calls = await spy.syncPlaybackCalls
            XCTAssertTrue(calls.contains { $0.episodeUrl == stopped && $0.nowPlaying == false },
                          "[\(label)] the stop is replayed: \(calls.map(\.episodeUrl))")
            XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: owner), [], "[\(label)] and the answer retires it")
            let order = Array(await spy.callOrder.dropFirst(callsBefore))
            let stop = try XCTUnwrap(order.firstIndex(of: "syncPlayback"), "[\(label)] the stop reached the client: \(order)")
            let read = try XCTUnwrap(order.firstIndex(of: "getCurrentPlayback"), "[\(label)] precondition: Step 5b ran: \(order)")
            XCTAssertLessThan(stop, read, "[\(label)] the stop goes out before the server's now-playing is read: \(order)")
        }
    }

    // MARK: - Step 5a while Up Next is unavailable

    /// Step 5a replays the stops this device owes; it reads nothing from Up Next. While the queue restore is `.failed` it was
    /// skipped with the rest of step 5. Steps 5b–5e still wait: they clear finished items from Up Next and reconcile against it.
    func test_pro_playbackChain_stillDrainsOwedStops_whenTheQueueCouldNotBeRestored() async throws {
        clearAudioPersistenceDefaults()
        audioManager = AudioManager(queueSnapshotStore: QueueSnapshotStore(
            fileURL: baselineDir.appendingPathComponent("queue-failed.json"), beforeLoad: { throw SnapshotTestError.diskFull }))
        do { try await audioManager.awaitQueueRestoration(); XCTFail("precondition: the restore fails") } catch { }
        XCTAssertEqual(audioManager.queueRestorationState, .failed)
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselineDir.appendingPathComponent("baselines-failed.json"))
        let spy = ProOrchestratorSpy()
        await wireDirectPlaybackChain(spy)   // sets settingsManager and the client, drains the launch task, clears the spy
        let stopped = "https://example.com/stopped-while-unavailable.mp3"
        let owner = try XCTUnwrap(playerManager.stopOutboxOwner, "precondition: a YourPods profile keeps its stops")
        let observedAt = Date(timeIntervalSince1970: 1_700_000_000)
        playerManager.playbackBaselines.recordStop(.fixture(owner: owner, url: stopped, at: observedAt))

        await ProSyncOrchestrator(client: spy).syncPlaybackChain(playerManager: playerManager, podcastManager: manager)

        let calls = await spy.syncPlaybackCalls
        XCTAssertTrue(calls.contains { $0.episodeUrl == stopped && $0.nowPlaying == false },
                      "5a does not wait for Up Next: \(calls.map(\.episodeUrl))")
        XCTAssertEqual(calls.filter { $0.episodeUrl == stopped }.map(\.positionSec), [nil],
                       "sent once, and a stop that names no position asserts none")
        XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: owner), [], "and the answer retires it")
        let order = await spy.callOrder
        XCTAssertFalse(order.contains("getCurrentPlayback"), "5b–5e still wait for the queue: \(order)")
    }

    /// A playlist add still pending for an episode holds the full sync's Group B pushes for that episode only
    /// `playlistLaneFenceDeadline`; then that push is skipped for this pass. Step 5a's owed stop stays owed, and step 5d's
    /// now-playing push goes out on the next pass. The chain itself completes. Here the loaded episode's add is in flight (held),
    /// and the stopped episode's is queued behind it.
    func test_pro_playbackChain_skipsAPushWhoseEpisodeHasAPlaylistAddPending_andLeavesItOwed() async throws {
        let spy = ProOrchestratorSpy()
        await wireDirectPlaybackChain(spy)
        setupCurrentItem(guid: "lane-current", isPlayed: false)
        let current = try XCTUnwrap(audioManager.currentItem)
        playerManager.playlistLaneFenceDeadline = .zero
        let owner = try XCTUnwrap(playerManager.stopOutboxOwner, "precondition: a YourPods profile keeps its stops")
        let stopped = "https://example.com/stopped-lane.mp3"
        let stop = PlaybackStopEntry.fixture(owner: owner, url: stopped, at: Date(timeIntervalSince1970: 1_700_000_000))
        playerManager.playbackBaselines.recordStop(stop)
        await spy.holdQueueAdds()
        await playerManager.sendPlaylistQueueAdd(current, playNext: false)
        await playerManager.sendPlaylistQueueAdd(stop.queueItem, playNext: false)
        XCTAssertTrue(playerManager.hasPendingRelistenWrite(episodeUrl: current.audioUrl), "precondition: the loaded episode's add is pending")
        XCTAssertTrue(playerManager.hasPendingRelistenWrite(episodeUrl: stopped), "precondition: the stopped episode's add is pending")
        await spy.resetPlaybackObservations()

        @MainActor final class Done { var value = false }
        let done = Done()
        let player = playerManager!, podcasts = manager!
        let chain = Task { @MainActor in
            await ProSyncOrchestrator(client: spy).syncPlaybackChain(playerManager: player, podcastManager: podcasts)
            done.value = true
        }
        let limit = Date().addingTimeInterval(10)
        while !done.value && Date() < limit { await Task.yield() }
        let completedWhileHeld = done.value
        if !completedWhileHeld { await spy.releaseQueueAdds() }   // unblock a chain that waits for the adds
        await chain.value
        XCTAssertTrue(completedWhileHeld, "Group B completed while the playlist adds were still pending")

        let calls = await spy.syncPlaybackCalls
        XCTAssertFalse(calls.contains { $0.episodeUrl == stopped }, "5a skipped the stop: \(calls.map(\.episodeUrl))")
        XCTAssertFalse(calls.contains { $0.episodeUrl == current.audioUrl }, "5d skipped the claim: \(calls.map(\.episodeUrl))")
        XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: owner).map(\.episodeUrl), [stopped], "the stop stays owed")
        let order = await spy.callOrder
        XCTAssertTrue(order.contains("getCurrentPlayback"), "Group B went on past 5a: \(order)")

        await spy.releaseQueueAdds()
        let deadline = Date().addingTimeInterval(10)
        while (playerManager.hasPendingRelistenWrite(episodeUrl: current.audioUrl)
               || playerManager.hasPendingRelistenWrite(episodeUrl: stopped)) && Date() < deadline { await Task.yield() }
        await spy.resetPlaybackObservations()
        await ProSyncOrchestrator(client: spy).syncPlaybackChain(playerManager: playerManager, podcastManager: manager)

        let next = await spy.syncPlaybackCalls
        XCTAssertTrue(next.contains { $0.episodeUrl == stopped && $0.nowPlaying == false }, "the next pass sends the owed stop: \(next.map(\.episodeUrl))")
        XCTAssertTrue(next.contains { $0.episodeUrl == current.audioUrl }, "and the claim: \(next.map(\.episodeUrl))")
    }

    /// An owed stop whose POST fails for a reason that may pass (offline, a timeout, a 5xx) stays owed, and the next cycle
    /// sends it again with the stamp it was made with. One failed attempt never drops it (server review of 18.1).
    func test_pro_playbackChain_keepsAnOwedStopWhosePostFailed_andRetriesItNextCycle() async throws {
        let spy = ProOrchestratorSpy()
        await wireDirectPlaybackChain(spy)
        let stopped = "https://example.com/stopped-post-fails.mp3"
        let owner = try XCTUnwrap(playerManager.stopOutboxOwner, "precondition: a YourPods profile keeps its stops")
        let observedAt = Date(timeIntervalSince1970: 1_700_000_000)
        playerManager.playbackBaselines.recordStop(.fixture(owner: owner, url: stopped, at: observedAt))
        let orchestrator = ProSyncOrchestrator(client: spy)

        await spy.setSyncPlaybackError(URLError(.notConnectedToInternet))
        await orchestrator.syncPlaybackChain(playerManager: playerManager, podcastManager: manager)

        let failedAttempts = await spy.syncPlaybackCalls.filter { $0.episodeUrl == stopped }.count
        XCTAssertGreaterThan(failedAttempts, 0, "precondition: the stop was attempted")
        XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: owner).map(\.episodeUrl), [stopped],
                       "a failed POST leaves the stop owed")

        await spy.setSyncPlaybackError(nil)
        await orchestrator.syncPlaybackChain(playerManager: playerManager, podcastManager: manager)

        let calls = await spy.syncPlaybackCalls
        let stamps = await spy.syncPlaybackStamps
        let stopIndexes = calls.indices.filter { calls[$0].episodeUrl == stopped }
        XCTAssertEqual(stopIndexes.count, failedAttempts + 1, "the next cycle sends it again, once")
        XCTAssertTrue(stopIndexes.allSatisfy { calls[$0].nowPlaying == false && stamps[$0] == observedAt },
                      "every attempt is the same stop, stamped when the listener stopped: \(stopIndexes.map { stamps[$0] })")
        XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: owner), [], "and the answer retires it")
    }

    /// A relaunch replays the stops still owed before the launch task reads the server's now-playing for the empty player
    /// (the outbox drains before the cold-start claim). The read, and the adopt behind it, see it landed.
    func test_launch_replaysAnOwedStop_beforeReadingTheServersNowPlaying() async throws {
        let stopped = "https://example.com/stopped.mp3"
        playerManager.settingsManager = settingsManager
        let owner = try XCTUnwrap(playerManager.stopOutboxOwner, "precondition: a YourPods profile keeps its stops")
        playerManager.playbackBaselines.recordStop(.fixture(owner: owner, url: stopped, at: Date(timeIntervalSince1970: 1_700_000_000)))
        let spy = ProOrchestratorSpy()

        playerManager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value

        let order = await spy.callOrder
        let stop = try XCTUnwrap(order.firstIndex(of: "syncPlayback"), "the owed stop goes out at launch: \(order)")
        let read = try XCTUnwrap(order.firstIndex(of: "getCurrentPlayback"), "precondition: the launch read the now-playing: \(order)")
        XCTAssertLessThan(stop, read, "the stop goes out before the server's now-playing is read: \(order)")
        XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: owner), [], "and the answer retires it")
    }

    // MARK: - Translations

    /// A Pro sync pulls the translations delta and pushes this profile's records: Step 8b of the foreground cycle (after the
    /// annotation sync, before the Ultra done marks) and Priority 8 of the background cycle (the last server step). Each cycle gets
    /// its own library, record and spy.
    func test_pro_syncRunsTheTranslationsStep_inTheForegroundAndTheBackgroundCycle() async throws {
        for background in [false, true] {
            let label = background ? "background" : "foreground"
            let spy = ProOrchestratorSpy()
            let outbox = try UltraDoneMarkTestSupport.makeOutbox(self, pending: [Self.doneMoment])
            playerManager.ultraPlayedOutbox = outbox
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pro-orch-translations-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let library = TranslationLibrary(store: TranslationRecordStore(directory: directory), settings: settingsManager)
            manager.translations = library
            await library.save(TranslationRecord(
                feedUrl: "https://feeds.example.com/show.xml", guid: "ep-1", enclosureUrl: "https://cdn.example.com/1.mp3",
                kind: .translation, lang: "nl", updatedAt: "2026-10-16T18:00:00.000Z", text: TranslationText(title: "Titel")))
            manager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()
            playerManager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()

            _ = await ProSyncOrchestrator(client: spy).sync(
                podcastManager: manager,
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                conflictStrategy: .serverWins,
                isBackground: background
            )

            let order = await spy.callOrder
            let pull = try XCTUnwrap(order.firstIndex(of: "pullTranslations"), "[\(label)] the delta is pulled: \(order)")
            let push = try XCTUnwrap(order.firstIndex(of: "pushTranslations"), "[\(label)] the record goes up: \(order)")
            XCTAssertLessThan(pull, push, "[\(label)] pull, then push")
            let pending = await library.pending(binding: testProfileId)
            XCTAssertEqual(pending, [], "[\(label)] the push settled the record")
            if background {
                XCTAssertEqual(Array(order.suffix(2)), ["pullTranslations", "pushTranslations"], "[background] the last server calls")
            } else {
                let lastQueueCall = try XCTUnwrap(order.lastIndex { $0 == "syncQueue" || $0 == "getQueue" }, "[foreground] precondition: the queue synced")
                let firstDoneMark = try XCTUnwrap(order.firstIndex(of: "clipPlayed"), "[foreground] precondition: the done mark replayed")
                XCTAssertGreaterThan(pull, lastQueueCall, "[foreground] after the queue and annotation steps")
                XCTAssertLessThan(push, firstDoneMark, "[foreground] before the Ultra done marks")
            }
        }
    }

    /// The client the orchestrator holds belongs to the profile that was active when the sync started. If the listener switches
    /// to another YourPods profile mid-sync, that profile's translations must not go out through the old profile's client.
    /// The switch happens inside the cycle, at the queue sync, in both cycles; both profiles are valid Pro profiles,
    /// so a step that read the active profile at its own call time instead of the one captured at the start would carry on.
    func test_pro_syncDoesNotSyncTranslationsThroughTheClient_whenTheProfileChangedAfterTheSyncStarted() async throws {
        let otherProfile = ServerProfile(id: "test-profile-pro-orch-other", name: "Other", baseUrl: "https://api.yourpods.app",
                                         username: "other", deviceId: "test-device", profileType: .yourpodsPro, proProfileName: "otherpro")
        let startingProfile = ServerProfile(id: testProfileId, name: "Pro Test", baseUrl: "https://api.yourpods.app",
                                 username: "test", deviceId: "test-device", profileType: .yourpodsPro, proProfileName: "testpro")
        for background in [false, true] {
            let label = background ? "background" : "foreground"
            UserDefaults.standard.set(try JSONEncoder().encode([startingProfile, otherProfile]), forKey: "serverProfiles")
            UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
            let spy = ProOrchestratorSpy()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pro-orch-translations-switch-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let library = TranslationLibrary(store: TranslationRecordStore(directory: directory), settings: settingsManager)
            manager.translations = library
            await library.save(TranslationRecord(
                feedUrl: "https://feeds.example.com/show.xml", guid: "ep-1", enclosureUrl: "https://cdn.example.com/1.mp3",
                kind: .translation, lang: "nl", updatedAt: "2026-10-16T18:00:00.000Z", text: TranslationText(title: "Titel")))
            manager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()
            playerManager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()
            await spy.setOnQueueCall { UserDefaults.standard.set("test-profile-pro-orch-other", forKey: "activeProfileId") }

            _ = await ProSyncOrchestrator(client: spy).sync(
                podcastManager: manager,
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                conflictStrategy: .serverWins,
                isBackground: background
            )

            XCTAssertEqual(settingsManager.activeProfileId, "test-profile-pro-orch-other", "[\(label)] precondition: the profile switched in the middle of the sync")
            let order = await spy.callOrder
            XCTAssertFalse(order.contains("pullTranslations") || order.contains("pushTranslations"),
                           "[\(label)] a translation call went out through the client of a profile that was no longer active: \(order)")
            let pending = await library.pending(binding: testProfileId)
            XCTAssertEqual(pending.count, 1, "[\(label)] and the record is still waiting for its own profile's sync")
        }
    }

    /// The client the orchestrator holds belongs to the account that was active when the sync started. If the listener switches
    /// account mid-sync, the done marks of the NEW active account must not go out through the OLD account's client;
    /// they wait for their own account's next sync. The switch happens inside the cycle, after the queue sync and before
    /// the done marks, in both cycles. The marks are the second account's: it is the one active when the drain would run.
    func test_pro_syncDoesNotReplayDoneMarksThroughTheClient_whenTheAccountChangedAfterTheSyncStarted() async throws {
        let startingAccount = UltraDoneMarkTestSupport.account
        let laterAccount = "someone.else@example.com"
        for background in [false, true] {
            let label = background ? "background" : "foreground"
            let spy = ProOrchestratorSpy()
            let box = UltraAccountBox(laterAccount)
            // The marks belong to the later account: recorded while it is the active one, then the starting account signs in.
            let outbox = try UltraDoneMarkTestSupport.makeOutbox(self, pending: [Self.doneMoment, Self.doneTopic],
                                                                  liveAccount: { box.value })
            box.value = startingAccount
            playerManager.ultraPlayedOutbox = outbox
            manager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()
            playerManager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()
            await spy.setOnQueueCall { box.value = laterAccount }

            _ = await ProSyncOrchestrator(client: spy).sync(
                podcastManager: manager,
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                conflictStrategy: .serverWins,
                isBackground: background
            )

            XCTAssertEqual(box.value, laterAccount, "[\(label)] precondition: the account switched in the middle of the sync")
            let posted = await spy.clipPlayedIds
            XCTAssertEqual(posted, [], "[\(label)] a mark went out through the client of an account that was no longer active")
            XCTAssertEqual(outbox.pending.map(\.clipId), [Self.doneMoment, Self.doneTopic],
                           "[\(label)] and the marks are still waiting for their own account's sync")
        }
    }

    /// An account switch is detected at the start of the Pro sync, before any
    /// step reads the strategy. The background path's queue step runs before its settings step, and already sees `ask`.
    func test_pro_anAccountSwitch_putsTheDeviceOnAsk_beforeAnyStepOfThatSyncReadsTheStrategy() async throws {
        let defaults = UserDefaults.standard
        let savedStrategy = defaults.object(forKey: "syncConflictStrategy")
        defer {
            if let savedStrategy { defaults.set(savedStrategy, forKey: "syncConflictStrategy") }
            else { defaults.removeObject(forKey: "syncConflictStrategy") }
        }
        settingsManager.syncConflictStrategy = .deviceWins
        // The settings base on this wire name belongs to another account; the active profile signs in as `uid-test`.
        defaults.set(SettingsManager.testAccountKey("someone-else"), forKey: "proSettingsBaseAccount_testpro")
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        final class StrategyBox: @unchecked Sendable { var value: SyncStrategy? }
        let seen = StrategyBox()
        let settings = try XCTUnwrap(settingsManager)
        await spy.setOnQueueCall { seen.value = settings.syncConflictStrategy }

        _ = await ProSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .deviceWins, isBackground: true)

        XCTAssertEqual(seen.value, .ask, "the queue step, before the settings step, already runs on `ask`")
        XCTAssertEqual(settingsManager.syncConflictStrategy, .ask)
    }

    func test_pro_syncPostsNoUltraDoneMark_whenNothingIsPending_orThereIsNoOutbox() async throws {
        for withOutbox in [true, false] {
            let spy = ProOrchestratorSpy()
            playerManager.ultraPlayedOutbox = withOutbox ? try UltraDoneMarkTestSupport.makeOutbox(self, pending: []) : nil
            manager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()   // after every wire-up: see the replay test above
            playerManager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()

            _ = await ProSyncOrchestrator(client: spy).sync(
                podcastManager: manager,
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                conflictStrategy: .serverWins
            )

            let posted = await spy.clipPlayedIds
            XCTAssertEqual(posted, [], "outbox present: \(withOutbox)")
        }
    }

    // MARK: - Ultra votes

    /// A Pro sync sends the votes the listener still owes, right after the done marks: in the foreground cycle that is the last
    /// step, and in the background cycle it follows the queue sync, with the rest of the cycle still to come. There is no
    /// done-mark outbox here: the vote drain does not depend on one (it is bound to the votes' own account). Each cycle gets its
    /// own outbox and spy.
    func test_pro_syncDrainsTheOwedUltraVotes_rightAfterTheDoneMarks_inTheForegroundAndTheBackgroundCycle() async throws {
        for background in [false, true] {
            let label = background ? "background" : "foreground"
            let spy = ProOrchestratorSpy()
            let outbox = try UltraVoteTestSupport.makeOutbox(self, pending: [.summary, .moments])
            playerManager.ultraVoteOutbox = outbox
            manager.setSyncClient(spy, deviceId: "test-device")
            // `PodcastManager.setSyncClient` forwards to `PlayerManager`, so the line above has already spawned the launch
            // pulls; the wire-up below replaces that task and drops the only handle to it. Drain after EVERY wire-up, or a
            // launch pull still in flight lands its calls in `callOrder` inside the cycle this test reads the order of.
            await drainWireUpPlaybackSync()
            playerManager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()

            _ = await ProSyncOrchestrator(client: spy).sync(
                podcastManager: manager,
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                conflictStrategy: .serverWins,
                isBackground: background
            )

            let sent = await spy.submittedVotes
            XCTAssertEqual(sent.map(\.target.kind), [.summary, .moments], "[\(label)] each owed vote is sent once, oldest first")
            XCTAssertEqual(outbox.book.pendingVotes(account: UltraVoteTestSupport.account), [], "[\(label)] an answer settles each vote")
            let order = await spy.callOrder
            let votes = order.indices.filter { order[$0] == "submitVote" }
            XCTAssertEqual(votes.count, 2, "[\(label)] precondition: both votes reached the client")
            let first = try XCTUnwrap(votes.first)
            // `order[first - 1]` below traps on 0 (and a trap wedges xcodebuild), so this is a guard, not an assert.
            guard first > 0 else {
                XCTFail("[\(label)] the cycle made no calls before the votes: \(order)")
                continue
            }
            XCTAssertEqual(votes, [first, first + 1], "[\(label)] the two votes are one run of calls")
            if background {
                // Priority 2b: right after the queue sync, early in a short budget, with the rest of the cycle still to come.
                XCTAssertTrue(["getQueue", "syncQueue"].contains(order[first - 1]),
                              "[background] the votes follow the queue sync directly; the call before them was \(order[first - 1])")
                XCTAssertNotEqual(order.last, "submitVote", "[background] the cycle goes on after the votes")
            } else {
                // Step 9: the last thing the foreground cycle does, so nothing after it reaches the client.
                XCTAssertEqual(Array(order.suffix(2)), ["submitVote", "submitVote"], "[foreground] the votes are the last two calls")
            }
        }
    }

    /// The client the orchestrator holds belongs to the account that was active when the sync started. If the listener switches
    /// account mid-sync, the votes of the NEW active account must not go out through the OLD account's client; they wait for
    /// their own account's next sync. The switch happens inside the cycle, after the queue sync and before the votes, in both
    /// cycles. The votes are the second account's: it is the one active when the drain would run.
    func test_pro_syncDoesNotDrainVotesThroughTheClient_whenTheAccountChangedAfterTheSyncStarted() async throws {
        let startingAccount = UltraVoteTestSupport.account
        let laterAccount = "someone.else@example.com"
        for background in [false, true] {
            let label = background ? "background" : "foreground"
            let spy = ProOrchestratorSpy()
            let box = UltraAccountBox(laterAccount)
            // The votes belong to the later account: written while it is the active one, then the starting account signs in.
            let outbox = try UltraVoteTestSupport.makeOutbox(self, pending: [.summary, .moments], liveAccount: { box.value })
            box.value = startingAccount
            playerManager.ultraVoteOutbox = outbox
            manager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()
            playerManager.setSyncClient(spy, deviceId: "test-device")
            await drainWireUpPlaybackSync()
            await spy.setOnQueueCall { box.value = laterAccount }

            _ = await ProSyncOrchestrator(client: spy).sync(
                podcastManager: manager,
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                conflictStrategy: .serverWins,
                isBackground: background
            )

            XCTAssertEqual(box.value, laterAccount, "[\(label)] precondition: the account switched in the middle of the sync")
            let sent = await spy.submittedVotes
            XCTAssertEqual(sent, [], "[\(label)] a vote went out through the client of an account that was no longer active")
            XCTAssertEqual(outbox.book.pendingVotes(account: laterAccount).map(\.target.kind), [.summary, .moments],
                           "[\(label)] and the votes are still waiting for their own account's sync")
        }
    }

    // MARK: - Remote removal keeps the download

    /// A server removal reaches the shared subscription step (`syncSubscriptionsBody`) through this orchestrator's
    /// `syncSubscriptionsWithRecovery()`. The removed show's download stays, with a record that names it: the show's
    /// episode rows are cascade-deleted, and without the record the file would be an unknown file.
    /// - Step 3: an incremental sync whose delta names the show in `remove`.
    /// - Step 5b: a first sync whose full list leaves the show out.
    func test_pro_remoteRemoval_keepsTheFileAndItsRecord() async throws {
        let cases: [(name: String, lastSync: Int, listsTheKeptShow: Bool, removesThisShow: Bool)] = [
            ("Pro, Step 3 (delta.remove)", 1, false, true),
            ("Pro, Step 5b (full list)", 0, true, false),
        ]
        for row in cases {
            let removed = try await RemovedShowDownloadFixture.make(context: context, manager: manager, tag: "pro")
            UserDefaults.standard.set(row.lastSync, forKey: "lastSubscriptionSync_\(testProfileId)")
            let spy = ProOrchestratorSpy()
            await spy.setSubscriptionDelta(add: row.listsTheKeptShow ? [removed.keptUrl] : [], remove: row.removesThisShow ? [removed.podcastUrl] : [])
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")

            _ = await ProSyncOrchestrator(client: spy).sync(
                podcastManager: manager, playerManager: playerManager, downloadManager: removed.downloads,
                settingsManager: settingsManager, conflictStrategy: .serverWins)

            let pulled = await spy.pullSubscriptionsCalled
            XCTAssertTrue(pulled, "[\(row.name)] precondition: the subscription step ran")
            XCTAssertFalse(manager.subscriptions.contains { $0.url == removed.podcastUrl },
                           "[\(row.name)] precondition: the show left the library")
            try await removed.assertKept(row.name)
            await removed.remove()
        }
    }

    // MARK: - Positive: our server says the account is locked

    /// A 403 `{"error":"account pending"}` on the subscription pull is fatal for this sync and is
    /// reported to the gate exactly once: nothing after the pull may run, and the banner reads the
    /// locked sentence rather than "your subscription may have lapsed".
    func test_accountPending_stopsTheSync_andReportsTheLockOnce() async {
        let admission = LockCountingAdmission()
        manager.syncAdmission = admission
        let spy = ProOrchestratorSpy()
        await spy.setPullSubscriptionsError(YourPodsProError.accountLocked)
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await manager.refreshAndSync(
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            strategy: .serverWins
        )

        let pulled = await spy.pullSubscriptionsCalled
        XCTAssertTrue(pulled, "precondition: the sync reached the subscription pull")
        XCTAssertEqual(admission.lockedReports, 1,
                       "the lock is reported to the gate once, not once per retry")
        // `playerManager.setSyncClient` starts the launch pulls (one reads episode actions) before the
        // orchestrator runs, so the assertion is about what follows the failed subscription pull.
        let order = await spy.callOrder
        let afterThePull = order.drop(while: { $0 != "pullSubscriptionChanges" }).dropFirst()
        let episodeActionCalls = afterThePull.filter { $0 == "getEpisodeActions" || $0 == "uploadEpisodeActions" }
        XCTAssertTrue(episodeActionCalls.isEmpty,
                      "a locked account must not go on to the episode-action step; calls: \(order)")
        XCTAssertEqual(manager.lastSyncError, YourPodsProError.accountLocked.errorDescription)
    }

    /// The background Pro sync reaches the same subscription pull after its episode-action step, and
    /// stops there on the same answer.
    func test_accountPending_inTheBackgroundSync_reportsTheLockOnce() async {
        let admission = LockCountingAdmission()
        manager.syncAdmission = admission
        let spy = ProOrchestratorSpy()
        await spy.setPullSubscriptionsError(YourPodsProError.accountLocked)
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await manager.refreshAndSync(
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            strategy: .serverWins,
            isBackground: true
        )

        let pulled = await spy.pullSubscriptionsCalled
        XCTAssertTrue(pulled, "precondition: the background sync reached the subscription pull")
        XCTAssertEqual(admission.lockedReports, 1)
        XCTAssertEqual(manager.lastSyncError, YourPodsProError.accountLocked.errorDescription)
    }

    // MARK: - A fatal subscription-auth answer ends the server half of the cycle, not the library's (gap5-7)

    /// The Pro cycle's server steps: after a fatal answer on the subscription pull none of them may run.
    private static let proServerSteps: Set<String> = [
        "getEpisodeActions", "uploadEpisodeActions", "syncQueue", "getQueue", "syncPlayback", "getCurrentPlayback",
    ]

    /// A manager over `feedUrl` with a fetcher that logs, wired to `spy`, with the launch pulls already finished.
    private func prepareFatalAuthCycle(feedUrl: String, spy: ProOrchestratorSpy) async -> OrderLoggingFeedFetcher {
        let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
        manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        context.insert(Podcast(url: feedUrl, title: "Fatal Auth Show"))
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        // `setSyncClient` starts the launch pulls; let them finish so what follows the failed pull is the orchestrator's.
        await playerManager.playbackSyncTask?.value
        return fetcher
    }

    /// A 401/403 on the subscription pull (the web password changed and the cached ID token is refused for up to an
    /// hour, or the account is locked) used to abandon the whole cycle: no feed refresh, no auto-queue, no
    /// auto-download, no notifications, for as long as it lasted, while a gPodder profile on the same library kept
    /// refreshing. RSS needs no account. Only the server steps stop, and a cycle whose server half failed does not
    /// stamp the foreground debounce, or the next automatic sync would be suppressed for minutes.
    func test_pro_fatalSubscriptionAuth_stillRefreshesFeeds_skipsTheServerSteps_andDoesNotStampTheDebounce() async {
        let errors: [YourPodsProError] = [.unauthorized, .forbidden, .accountLocked]
        for isBackground in [false, true] {
            for error in errors {
                let label = "\(isBackground ? "background" : "foreground") / \(error)"
                let feedUrl = "https://pro-fatal-auth-\(UUID().uuidString).example.com/feed"
                let spy = ProOrchestratorSpy()
                await spy.setPullSubscriptionsError(error)
                let fetcher = await prepareFatalAuthCycle(feedUrl: feedUrl, spy: spy)

                let outcome = await manager.refreshAndSyncReportingOutcome(
                    playerManager: playerManager, downloadManager: downloadManager,
                    settingsManager: settingsManager, strategy: .serverWins, isBackground: isBackground)

                let pulled = await spy.pullSubscriptionsCalled
                XCTAssertTrue(pulled, "[\(label)] precondition: the cycle reached the subscription pull")
                XCTAssertTrue(fetcher.log.entries.contains("rss:\(feedUrl)"),
                              "[\(label)] the library's feeds still refresh; RSS needs no account")
                let order = await spy.callOrder
                let afterThePull = order.drop(while: { $0 != "pullSubscriptionChanges" }).dropFirst()
                XCTAssertTrue(afterThePull.filter(Self.proServerSteps.contains).isEmpty,
                              "[\(label)] no server step may follow the refused pull; calls: \(order)")
                XCTAssertFalse(outcome.completed,
                               "[\(label)] a cycle whose server half failed must not stamp lastForegroundSyncDate")
                XCTAssertTrue(outcome.serverHalfFailed, "[\(label)] and says why: the server half failed, not a cancellation")
            }
        }
    }

    /// The control for the test above: the same cycle with a pull that works refreshes feeds and IS completed.
    func test_pro_aWorkingCycle_refreshesFeeds_andIsCompleted() async {
        for isBackground in [false, true] {
            let feedUrl = "https://pro-ok-\(UUID().uuidString).example.com/feed"
            let spy = ProOrchestratorSpy()
            let fetcher = await prepareFatalAuthCycle(feedUrl: feedUrl, spy: spy)

            let outcome = await manager.refreshAndSyncReportingOutcome(
                playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, strategy: .serverWins, isBackground: isBackground)

            XCTAssertTrue(fetcher.log.entries.contains("rss:\(feedUrl)"), "background: \(isBackground)")
            XCTAssertTrue(outcome.completed, "a cycle that completed stamps the debounce (background: \(isBackground))")
            XCTAssertFalse(outcome.serverHalfFailed, "background: \(isBackground)")
        }
    }

    // MARK: - A 429's Retry-After pauses the server half of the cycle (gap5-3)

    /// While the pause a 429 set is running, a refresh asks the server for nothing: the cycle is the same local
    /// half a refused subscription pull leaves (feeds, auto-queue, auto-download), and it does not stamp the
    /// foreground debounce, or the next automatic sync would be suppressed for minutes when the pause is over in
    /// one. Every queued entry is still queued: nothing was sent, so nothing was lost.
    func test_pro_aRateLimitPause_skipsTheServerHalf_stillRefreshesFeeds_andIsNotCompleted() async {
        for isBackground in [false, true] {
            let label = isBackground ? "background" : "foreground"
            let feedUrl = "https://pro-paused-\(UUID().uuidString).example.com/feed"
            let spy = ProOrchestratorSpy()
            let fetcher = await prepareFatalAuthCycle(feedUrl: feedUrl, spy: spy)
            let callsBefore = await spy.callOrder.count
            manager.syncBackoff.note(retryAfterSec: 60)

            let outcome = await manager.refreshAndSyncReportingOutcome(
                playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, strategy: .serverWins, isBackground: isBackground)

            let order = Array(await spy.callOrder.dropFirst(callsBefore))
            let serverSteps = Self.proServerSteps.union(["pullSubscriptionChanges", "getProfileSettings", "patchProfileSettings"])
            XCTAssertTrue(order.filter(serverSteps.contains).isEmpty,
                          "[\(label)] no server request while the Retry-After runs; calls: \(order)")
            XCTAssertTrue(fetcher.log.entries.contains("rss:\(feedUrl)"), "[\(label)] the feeds still refresh; RSS needs no account")
            XCTAssertFalse(outcome.completed, "[\(label)] a cycle that skipped its server half must not stamp the debounce")
            XCTAssertTrue(outcome.serverHalfFailed, "[\(label)] and is reported as a server-half skip, not a cancellation")
            XCTAssertNotNil(manager.lastSyncError, "[\(label)] the listener is told the server is busy")
            manager.syncBackoff.clear()
        }
    }

    /// The control: once the pause is lifted the same cycle talks to the server and completes.
    func test_pro_afterTheRateLimitPause_theCycleRunsInFull() async {
        let feedUrl = "https://pro-unpaused-\(UUID().uuidString).example.com/feed"
        let spy = ProOrchestratorSpy()
        _ = await prepareFatalAuthCycle(feedUrl: feedUrl, spy: spy)
        manager.syncBackoff.note(retryAfterSec: 60)
        manager.syncBackoff.clear()

        let outcome = await manager.refreshAndSyncReportingOutcome(
            playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, strategy: .serverWins, isBackground: false)

        let pulled = await spy.pullSubscriptionsCalled
        XCTAssertTrue(pulled)
        XCTAssertTrue(outcome.completed)
    }

    // MARK: - Positive: kept Watch actions (shared step in refreshAllFeeds)

    /// Scenario: a Watch completion kept for an episode the iPhone had not seen is applied when this
    /// profile's refresh brings the episode in.
    func test_pro_appliesAKeptWatchAction_toTheEpisodeTheRefreshBrings() async {
        UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
        let feedUrl = "https://pro-watch.example.com/feed"
        let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
        manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        let pendingDefaults = UserDefaults(suiteName: "ProKeptWatchActions")!
        pendingDefaults.removePersistentDomain(forName: "ProKeptWatchActions")
        defer { pendingDefaults.removePersistentDomain(forName: "ProKeptWatchActions") }
        manager.pendingWatchActions = PendingWatchActionStore(defaults: pendingDefaults)
        context.insert(Podcast(url: feedUrl, title: "Pro Watch Show"))
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
        XCTAssertTrue(manager.rememberWatchAction(PendingWatchAction(kind: .markAsPlayed, guid: "pro-watch-1", feedUrl: feedUrl,
                                                       position: nil, eventTime: Date().addingTimeInterval(-60))), "precondition: the action was kept")
        fetcher.stubbedResults[feedUrl] = (
            podcast: ParsedPodcast(title: "Pro Watch Show"),
            episodes: [ParsedEpisode(guid: "pro-watch-1", title: "Ep", audioUrl: "https://pro-watch.example.com/1.mp3",
                                     pubDate: Date(), durationSeconds: 1800)]
        )
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        _ = await ProSyncOrchestrator(client: spy).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let episode = try? context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == "pro-watch-1" })).first
        XCTAssertNotNil(episode, "precondition: the refresh inserted the episode")
        XCTAssertEqual(episode?.isPlayed, true, "Pro applies a kept Watch completion after its refresh")
    }

    /// Pro sync must push queue to server.
    func test_pro_syncsQueue() async {
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: spy)

        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let syncCalled = await spy.syncQueueCalled
        let getCalled = await spy.getQueueCalled
        XCTAssertTrue(syncCalled,
                      "Pro orchestrator must push queue to server")
        XCTAssertTrue(getCalled,
                      "Pro orchestrator must pull queue from server")
    }

    /// Pro sync must return conflicts from episode action sync.
    func test_pro_returnsConflictsFromEpisodeActions() async {
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: spy)

        // Sync with stubs — conflicts come from syncEpisodeActions
        let conflicts = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        // With empty server data, conflicts should be empty
        XCTAssertTrue(conflicts.isEmpty,
                      "Empty server data should produce no conflicts")
    }
    /// Pro sync must push profile settings to the server when the device has a
    /// customization (sparse push — a fresh all-defaults device with no server view
    /// pushes nothing, by design).
    func test_pro_pushesProfileSettings() async {
        settingsManager.playbackSpeed = 1.7   // a customization to push

        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: spy)

        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let wasCalled = await spy.patchProfileSettingsCalled
        XCTAssertTrue(wasCalled,
                      "Pro orchestrator must push global profile settings to server")
    }

    /// Pro sync must push the 'autopilot' key using server values (not Swift rawValues).
    func test_pro_pushesAutopilotKeyWithServerValue() async {
        // Set global autopilot to "Add Next" (.priority)
        settingsManager.defaultAutoQueueMode = .priority

        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: spy)

        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let payload = await spy.lastPatchProfilePayload
        XCTAssertNotNil(payload, "Profile settings payload must not be nil")

        // Key must be "autopilot" (not "autoQueueMode")
        guard case .string(let value) = payload?["autopilot"] else {
            XCTFail("Payload must contain 'autopilot' key with a string value, got: \(String(describing: payload))")
            return
        }
        // Value must be server format "playNext" (not Swift rawValue "priority")
        XCTAssertEqual(value, "playNext",
                       "autopilot value for .priority must be 'playNext' (server format)")
    }

    /// Pro sync must push autopilot "addToQueue" for .normal mode.
    func test_pro_pushesAutopilotAddToQueue() async {
        settingsManager.defaultAutoQueueMode = .normal

        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: spy)

        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let payload = await spy.lastPatchProfilePayload
        guard case .string(let value) = payload?["autopilot"] else {
            XCTFail("Payload must contain 'autopilot' key")
            return
        }
        XCTAssertEqual(value, "addToQueue",
                       "autopilot value for .normal must be 'addToQueue'")
    }

    /// Pro sync must pull profile settings from the server.
    func test_pro_pullsProfileSettings() async {
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: spy)

        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let wasCalled = await spy.getProfileSettingsCalled
        XCTAssertTrue(wasCalled,
                      "Pro orchestrator must pull global profile settings from server")
    }

    /// First sync must apply server autopilot value using server format.
    func test_pro_appliesServerAutopilotOnFirstSync() async {
        // Server returns autopilot: "playNext" — must be parsed via fromServerValue
        let spy = ProOrchestratorSpy()
        await spy.setProfileSettingsResponse(ProProfileSettings(
            profileName: "testpro",
            payload: ["autopilot": .string("playNext")],
            updatedAt: nil
        ))
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: spy)

        // Ensure first sync flag is NOT set
        UserDefaults.standard.removeObject(forKey: "proFirstSyncCompleted_testpro")

        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        XCTAssertEqual(settingsManager.defaultAutoQueueMode, .priority,
                       "Server 'playNext' must be applied as .priority on first sync")
    }

    // MARK: - Step ordering invariants

    /// Helper: run a full sync against a fresh spy and return its call order.
    private func runSyncAndCaptureOrder() async -> [String] {
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: spy)
        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )
        return await spy.callOrder
    }

    /// Pull-before-push contract for profile settings (ProSyncOrchestrator Step 1).
    /// Pulling first lets the three-way merge detect genuine same-key conflicts before
    /// our own push masks them; the push that follows is SPARSE (only changed keys), so
    /// pulling first no longer risks a stale server value overwriting a local edit.
    func test_pro_pullsProfileSettingsBeforePush() async {
        // A customization to push. Without one there is no PATCH at all (a fresh device
        // with no server view pushes only customized keys), and this test used to pass
        // only on a simulator where an earlier run had leaked `playbackSpeed`.
        settingsManager.playbackSpeed = 1.7
        let order = await runSyncAndCaptureOrder()
        guard let pullIdx = order.firstIndex(of: "getProfileSettings"),
              let pushIdx = order.firstIndex(of: "patchProfileSettings") else {
            XCTFail("Expected both getProfileSettings and patchProfileSettings, got: \(order)")
            return
        }
        XCTAssertLessThan(pullIdx, pushIdx,
                          "Profile settings pull must precede push (merge detects conflicts; push is sparse)")
    }

    /// Pre-fetch-before-queue contract: server playback state is captured
    /// (Step 5b-read) before queue sync (Step 7) adopts merged queue state.
    func test_pro_prefetchesPlaybackBeforeQueueSync() async {
        let order = await runSyncAndCaptureOrder()
        guard let playbackIdx = order.firstIndex(of: "getCurrentPlayback"),
              let queueIdx = order.firstIndex(of: "getQueue") else {
            XCTFail("Expected both getCurrentPlayback and getQueue, got: \(order)")
            return
        }
        XCTAssertLessThan(playbackIdx, queueIdx,
                          "Playback pre-fetch must precede queue sync")
    }

    /// Episode actions (Step 5) must precede the playback chain (Step 5b)
    /// so reconciliation sees applied positions.
    func test_pro_syncsEpisodeActionsBeforePlaybackChain() async {
        let order = await runSyncAndCaptureOrder()
        guard let actionsIdx = order.firstIndex(of: "getEpisodeActions"),
              let playbackIdx = order.firstIndex(of: "getCurrentPlayback") else {
            XCTFail("Expected both getEpisodeActions and getCurrentPlayback, got: \(order)")
            return
        }
        XCTAssertLessThan(actionsIdx, playbackIdx,
                          "Episode action sync must precede playback reconciliation")
    }

    // MARK: - Saved lists: the step before the queue push

    /// The account key the lists step syncs under here: the test profile's server host and the support engine's UID.
    private static let savedListKey = "sync.yourpods.app/\(SavedListTestSupport.firebaseUID)"   // api. keys as sync.

    /// A list spy wired as this profile's client, with the launch pulls the wire-up starts drained and the order cleared, so
    /// `callOrder` holds only what the cycle under test does.
    private func wireSavedListSpy() async -> ProOrchestratorSpy {
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        await spy.resetPlaybackObservations()
        return spy
    }

    /// A pass pushes the list writes before the queue push. The device holds one list no account has synced, so the step
    /// reads the index and uploads it; both come before the queue step's first request.
    private func assertSavedListsGoBeforeTheQueuePush(background: Bool) async throws {
        let label = background ? "background" : "foreground"
        let (engine, list) = try await SavedListTestSupport.makeEngine(self)
        playerManager.savedListEngine = engine
        let spy = await wireSavedListSpy()

        _ = await ProSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins, isBackground: background)

        let order = await spy.callOrder
        let index = try XCTUnwrap(order.firstIndex(of: "fetchLists"), "[\(label)] the lists step read the index: \(order)")
        let upload = try XCTUnwrap(order.firstIndex(of: "putList"), "[\(label)] and uploaded the pending list: \(order)")
        let queuePull = try XCTUnwrap(order.firstIndex(of: "getQueue"), "[\(label)] precondition: the queue step ran: \(order)")
        let queuePush = try XCTUnwrap(order.firstIndex(of: "syncQueue"), "[\(label)] precondition: the queue was pushed: \(order)")
        XCTAssertLessThan(index, upload, "[\(label)]")
        XCTAssertLessThan(upload, queuePull, "[\(label)] the lists step ends before the queue step starts: \(order)")
        XCTAssertLessThan(upload, queuePush, "[\(label)] the list's write goes before POST /queue/sync: \(order)")
        XCTAssertNotNil(SavedListTestSupport.record(list.id, in: engine)?.bases[Self.savedListKey],
                        "[\(label)] the upload's answer is applied under the account the sync started with")
    }

    func test_pro_syncsSavedListsBeforeTheQueuePush_foreground() async throws {
        try await assertSavedListsGoBeforeTheQueuePush(background: false)
    }

    func test_pro_syncsSavedListsBeforeTheQueuePush_background() async throws {
        try await assertSavedListsGoBeforeTheQueuePush(background: true)
    }

    /// Lists sync is Pro in both directions. While `proSyncWritesBlocked` the step neither reads nor sends, and the list
    /// stays pending for the first Pro sync. A free account's Pro-only reads are answered `402`, as the server answers them (a
    /// `2xx` settings read is a Pro verdict, and would lift the gate before the step). The first row is the control: the same
    /// cycle for a Pro account does sync it.
    func test_pro_savedListsStep_skippedWhenProWritesBlocked() async throws {
        let rows: [(name: String, background: Bool, isPro: Bool)] = [
            ("the control: a Pro account, foreground", false, true),
            ("a free account, foreground", false, false),
            ("a free account, background", true, false),
        ]
        for row in rows {
            let (engine, list) = try await SavedListTestSupport.makeEngine(self)
            playerManager.savedListEngine = engine
            settingsManager.recordProVerdict(isPro: row.isPro)
            XCTAssertEqual(settingsManager.proSyncWritesBlocked, !row.isPro, "[\(row.name)] precondition")
            let spy = await wireSavedListSpy()
            if !row.isPro { await spy.setProfileSettingsError(YourPodsProError.subscriptionRequired(nil)) }

            _ = await ProSyncOrchestrator(client: spy).sync(
                podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, conflictStrategy: .serverWins, isBackground: row.background)

            let calls = await spy.listCalls
            let record = SavedListTestSupport.record(list.id, in: engine)
            if row.isPro {
                XCTAssertEqual(calls, ["fetchLists", "putList"], "[\(row.name)] the step reads the index and uploads the list")
                XCTAssertNotNil(record?.bases[Self.savedListKey], "[\(row.name)]")
            } else {
                XCTAssertEqual(calls, [], "[\(row.name)] nothing is read or sent while Pro writes are blocked")
                XCTAssertEqual(record?.bases, [:], "[\(row.name)] the list stays pending")
                XCTAssertNil(record?.createSentTo, "[\(row.name)] and no create was started")
            }
        }
    }

    /// A cancelled cycle (an expired BGTask, the app going to the background) starts no list request: the step is behind its
    /// own cancellation gate. A cancellation during the step also stops the cycle before the queue step. The cancellation
    /// lands at the last request before the step in each pass: the playback chain in the foreground, the episode-action pull in
    /// the background. The first row is the control: the same cycle uncancelled reaches both steps.
    func test_pro_cancelledBeforeSavedLists_sendsNoListRequest() async throws {
        let rows: [(name: String, background: Bool, cancelAt: String?, listCalls: [String], reachesQueue: Bool)] = [
            ("the control: not cancelled", false, nil, ["fetchLists", "putList"], true),
            ("foreground, cancelled in the playback chain", false, "getCurrentPlayback", [], false),
            ("background, cancelled in the episode-action pull", true, "getEpisodeActions", [], false),
            ("foreground, cancelled during the index read", false, "fetchLists", ["fetchLists"], false),
            ("background, cancelled during the index read", true, "fetchLists", ["fetchLists"], false),
        ]
        for row in rows {
            let (engine, list) = try await SavedListTestSupport.makeEngine(self)
            playerManager.savedListEngine = engine
            let spy = await wireSavedListSpy()
            let canceller = SyncTaskCanceller()
            let cancelAt = row.cancelAt
            await spy.setOnNamedCall { name in
                if name == cancelAt { await canceller.cancel() }
            }
            let orchestrator = ProSyncOrchestrator(client: spy)
            let sync = Task {
                await orchestrator.sync(
                    podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                    settingsManager: settingsManager, conflictStrategy: .serverWins, isBackground: row.background)
            }
            canceller.task = sync
            _ = await sync.value

            let order = await spy.callOrder
            if let cancelAt = row.cancelAt {
                XCTAssertTrue(order.contains(cancelAt), "[\(row.name)] precondition: the cycle reached \(cancelAt): \(order)")
            }
            let calls = await spy.listCalls
            XCTAssertEqual(calls, row.listCalls, "[\(row.name)] the list requests: \(order)")
            XCTAssertEqual(order.contains("getQueue") || order.contains("syncQueue"), row.reachesQueue,
                           "[\(row.name)] whether the queue step ran: \(order)")
            if row.listCalls.contains("putList") {
                XCTAssertNotNil(SavedListTestSupport.record(list.id, in: engine)?.bases[Self.savedListKey], "[\(row.name)]")
            } else {
                XCTAssertNil(SavedListTestSupport.record(list.id, in: engine)?.createSentTo,
                             "[\(row.name)] no create was started")
            }
        }
    }

    /// The step syncs under the account key: the active profile's server host and the Firebase UID signed in as the sync
    /// starts, which is the account the client's token names. With no Firebase user the step reads and sends nothing (the list
    /// stays pending). Another Firebase account signed in during the pass stops it after the request that was out: nothing more
    /// is sent, and nothing is applied under either account. The first row is the control.
    func test_pro_savedListsStep_isKeyedByServerAndFirebaseUID() async throws {
        @MainActor final class Session { var uid: String? }
        let rows: [(name: String, uid: String?, switchDuringIndex: Bool, listCalls: [String], bases: [String])] = [
            ("the control: signed in", "uid-A", false, ["fetchLists", "putList"], ["sync.yourpods.app/uid-A"]),
            ("no Firebase user", nil, false, [], []),
            ("another Firebase account signs in during the index read", "uid-A", true, ["fetchLists"], []),
        ]
        for row in rows {
            let session = Session()
            session.uid = row.uid
            let (engine, list) = try await SavedListTestSupport.makeEngine(self, firebaseUID: { session.uid })
            playerManager.savedListEngine = engine
            let spy = await wireSavedListSpy()
            if row.switchDuringIndex {
                await spy.setOnNamedCall { name in
                    if name == "fetchLists" { await MainActor.run { session.uid = "uid-B" } }
                }
            }

            _ = await ProSyncOrchestrator(client: spy).sync(
                podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, conflictStrategy: .serverWins, isBackground: false)

            let calls = await spy.listCalls
            XCTAssertEqual(calls, row.listCalls, "[\(row.name)] the list requests")
            let record = try XCTUnwrap(SavedListTestSupport.record(list.id, in: engine), "[\(row.name)] the list is kept")
            XCTAssertEqual(record.bases.keys.sorted(), row.bases, "[\(row.name)] the accounts it is synced with")
            XCTAssertNil(record.createSentTo, "[\(row.name)] no create is left unanswered")
        }
    }

    // MARK: - Fix C: stop the resurrection push

    private func runSync(spy: ProOrchestratorSpy) async {
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: spy)
        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )
    }

    /// - Parameter touched: whether this launch has touched playback. A seek stands in for the
    ///   listener's last action (a pause on an idle item changes nothing and touches nothing); `false` is an item restored
    ///   from disk and left alone.
    private func setupCurrentItem(guid: String, isPlayed: Bool, touched: Bool = true, artworkUrl: String? = nil) {
        let podcast = Podcast(url: "https://example.com/pod", title: "Pod")
        context.insert(podcast)
        let ep = Episode(
            guid: guid,
            title: "Ep \(guid)",
            audioUrl: "https://example.com/\(guid).mp3",
            pubDate: Date(),
            durationSeconds: 3600
        )
        ep.podcast = podcast
        ep.isPlayed = isPlayed
        context.insert(ep)
        podcast.episodes = [ep]
        manager.subscriptions = [podcast]
        audioManager.currentItem = QueueItem(
            id: guid,
            title: "Ep \(guid)",
            podcastTitle: "Pod",
            audioUrl: "https://example.com/\(guid).mp3",
            artworkUrl: artworkUrl,
            durationSeconds: 3600,
            positionSeconds: 100,
            podcastUrl: "https://example.com/pod",
            pubDate: nil
        )
        if touched { audioManager.seek(to: 100) }   // the listener touched it this launch, where it was
    }

    /// A finished current item (server already says completed → Episode.isPlayed)
    /// must NOT be re-pushed as nowPlaying:true, and must be cleared from the player.
    func test_pro_finishedCurrentItem_doesNotResurrectAsNowPlaying() async {
        setupCurrentItem(guid: "fin-1", isPlayed: true)
        let spy = ProOrchestratorSpy()
        await runSync(spy: spy)

        let calls = await spy.syncPlaybackCalls
        XCTAssertFalse(
            calls.contains { $0.episodeUrl == "https://example.com/fin-1.mp3" && $0.nowPlaying == true },
            "A finished current item must NOT be pushed as nowPlaying:true (resurrection)"
        )
        XCTAssertNil(audioManager.currentItem, "Finished current item should be cleared from the now-playing player")
    }

    /// Guard regression: an unplayed current item must STILL push nowPlaying:true
    /// (gate is on isPlayed, not isPlaying) so cross-device handoff keeps working.
    func test_pro_unplayedCurrentItem_stillPushesNowPlaying() async {
        setupCurrentItem(guid: "live-1", isPlayed: false)
        let spy = ProOrchestratorSpy()
        await runSync(spy: spy)

        let calls = await spy.syncPlaybackCalls
        XCTAssertTrue(
            calls.contains { $0.episodeUrl == "https://example.com/live-1.mp3" && $0.nowPlaying == true },
            "An unplayed current item must still push nowPlaying:true for handoff"
        )
    }

    /// The sync contract: an item restored from disk and untouched since has no observation
    /// of this launch behind its position, and the stamp beside it is the previous launch's
    /// last transition. Step 5d pushed it anyway as `nowPlaying: true`, and CAS applies a push
    /// verbatim — in production it rewound a newer conflict resolution (2026-10-06).
    func test_pro_untouchedCurrentItem_isNotPushed() async {
        setupCurrentItem(guid: "untouched-1", isPlayed: false, touched: false)
        let spy = ProOrchestratorSpy()
        await runSync(spy: spy)

        let calls = await spy.syncPlaybackCalls
        XCTAssertFalse(
            calls.contains { $0.episodeUrl == "https://example.com/untouched-1.mp3" },
            "nothing this launch observed this playhead, so step 5d has nothing to report: \(calls)"
        )
    }

    /// After a cold start, or a queue row's load at its saved place, the episode has been acted
    /// on but its playhead is still a snapshot nobody heard. Step 5d still claims it (the listener is on it), stamped at the
    /// act, but names no position: the server keeps its own until this device has heard audio. Pro only: gPodder pushes no
    /// playback rows at all (`GPodderSyncOrchestratorTests.test_gPodder_neverPushesPlaybackRows`), and Vault has no client.
    func test_pro_playbackPush_omitsAPositionNobodyHeard() async {
        let rows: [(name: String, guid: String, heard: Bool, position: Double?)] = [
            ("acted on, playhead not heard yet", "snap-1", false, nil),
            ("control: the playhead was heard", "snap-2", true, 100),
        ]
        for row in rows {
            setupCurrentItem(guid: row.guid, isPlayed: false)
            if !row.heard { audioManager.setPositionAwaitsObservationForTest(true) }
            let spy = ProOrchestratorSpy()
            await runSync(spy: spy)

            let calls = await spy.syncPlaybackCalls
            let claim = calls.first { $0.episodeUrl == "https://example.com/\(row.guid).mp3" && $0.nowPlaying == true }
            XCTAssertNotNil(claim, "[\(row.name)] step 5d still claims the episode: \(calls)")
            XCTAssertEqual(claim?.positionSec, row.position, "[\(row.name)] a position only once it was heard")
        }
    }

    // MARK: - Step 5e does not walk the player back to an older flag

    /// The audit's single-device repro. Offline, the listener left Z for Y and paused, so the server still flags Z. On
    /// reconnect, step 5b reads that row, 5d pushes Y, and 5e reconciles against the 5b snapshot, taken BEFORE the push: a
    /// paused player switched back to Z. Z's flag is older than the listener's last act on Y, so it is not a handoff.
    func test_Scenario_offlineSwitchThenReconnect_aPrePushSnapshotOfTheOldFlag_doesNotWalkThePlayerBack() async {
        let spy = ProOrchestratorSpy()
        await wireDirectPlaybackChain(spy)
        audioManager.networkMonitor = MockNetworkMonitor(isConnected: false)   // a walk-back's load resolves no URL
        setupCurrentItem(guid: "y-ep", isPlayed: false, touched: false)
        audioManager.seek(to: 100)   // the listener's last act on Y, stamped now (a seek: an idle pause stamps nothing)
        let wire = ISO8601DateFormatter()
        wire.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let tenMinutesAgo = wire.string(from: Date().addingTimeInterval(-600))
        await spy.setCurrentPlayback(ProPlaybackState(
            podcastUrl: "https://example.com/pod", episodeUrl: "https://example.com/z-ep.mp3", episodeGuid: "z-ep",
            positionSec: 0, durationSec: 3600, title: "Ep z-ep", podcastTitle: "Pod", artUrl: nil,
            updatedAt: tenMinutesAgo, nowPlaying: true, completed: false, hidden: nil,
            clientUpdatedAt: tenMinutesAgo, version: nil
        ))

        let orchestrator = ProSyncOrchestrator(client: spy)
        await orchestrator.syncPlaybackChain(playerManager: playerManager, podcastManager: manager)

        let calls = await spy.syncPlaybackCalls
        XCTAssertTrue(calls.contains { $0.episodeUrl == "https://example.com/y-ep.mp3" && $0.nowPlaying == true },
                      "precondition: 5d pushed Y: \(calls)")
        XCTAssertEqual(audioManager.currentItem?.audioUrl, "https://example.com/y-ep.mp3",
                       "5e must not walk back to Z from the snapshot taken before 5d's push")
    }

    // MARK: - An episode whose only observation is an adopt makes no step-5d claim

    /// A new engine and player for one row: "observed this launch" never resets, so a row's adopt must be the first thing its
    /// player sees. The settings manager is the class's, whose active profile is YourPods Pro.
    private func freshPlayer() async throws {
        clearAudioPersistenceDefaults()
        audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.settingsManager = settingsManager
        playerManager.playbackBaselines = PlaybackBaselineStore(
            fileURL: baselineDir.appendingPathComponent("baselines-\(UUID().uuidString).json"))
    }

    private func wireDirectPlaybackChain(_ spy: ProOrchestratorSpy) async {
        playerManager.settingsManager = settingsManager
        playerManager.setSyncClient(spy, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        await spy.resetPlaybackObservations()
    }

    /// A `/playback/current` row for one of `setupCurrentItem`'s episodes, its times written as the wire writes them.
    private func playbackRow(guid: String, position: Double, nowPlaying: Bool, stampedAt stamp: Date) -> ProPlaybackState {
        let wire = ISO8601DateFormatter()
        wire.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return ProPlaybackState(
            podcastUrl: "https://example.com/pod", episodeUrl: "https://example.com/\(guid).mp3", episodeGuid: guid,
            positionSec: position, durationSec: 3600, title: "Ep \(guid)", podcastTitle: "Pod", artUrl: nil,
            updatedAt: wire.string(from: stamp), nowPlaying: nowPlaying, completed: false, hidden: nil,
            clientUpdatedAt: wire.string(from: stamp), version: nil
        )
    }

    /// The Pro positive: step 5d's only gate was "observed this launch", and every adopt sets it, so 5d claimed an
    /// episode this device had only taken from another device's row, at that row's stamp: the newer row adopted for the restored
    /// episode (here one the web had stopped), the Watch's relay, and the episode the previous cycle's 5e loaded into an empty
    /// player (Case 0). The control acts after its adopt. gPodder pushes no playback rows at all
    /// (`GPodderSyncOrchestratorTests.test_gPodder_neverPushesPlaybackRows`), and Vault has no client.
    func test_pro_stepFiveD_makesNoNowPlayingClaim_forAnItemWhoseOnlyObservationIsAnAdopt_table() async throws {
        let rows: [(name: String, guid: String,
                    arrange: @MainActor (ProSyncOrchestratorTests, ProOrchestratorSpy, ProSyncOrchestrator) async -> Void,
                    claims: Int)] = [
            ("fix B: a newer row for the restored episode, which the web had stopped", "q6-fixb", { t, _, _ in
                t.setupCurrentItem(guid: "q6-fixb", isPlayed: false, touched: false)
                await t.playerManager.reconcileNowPlayingWithServer(preFetchedState: t.playbackRow(
                    guid: "q6-fixb", position: 1500, nowPlaying: false, stampedAt: Date().addingTimeInterval(1)))
                XCTAssertEqual(t.audioManager.currentPosition, 1500, accuracy: 0.5, "precondition: fix B took the row")
            }, 0),
            ("the Watch's relay of a listen there", "q6-watch", { t, _, _ in
                t.setupCurrentItem(guid: "q6-watch", isPlayed: false, touched: false)
                t.playerManager.updateProgress(episodeId: "q6-watch", position: 1500, observedAt: Date())
                XCTAssertEqual(t.audioManager.currentPosition, 1500, accuracy: 0.5, "precondition: the Watch's position was adopted")
            }, 0),
            ("Case 0, loaded by the previous cycle's 5e", "q6-c0", { t, spy, orchestrator in
                t.audioManager.networkMonitor = MockNetworkMonitor(isConnected: false)   // the load resolves no URL
                await spy.setCurrentPlayback(t.playbackRow(guid: "q6-c0", position: 0, nowPlaying: true, stampedAt: Date()))
                await orchestrator.syncPlaybackChain(playerManager: t.playerManager, podcastManager: t.manager)
                XCTAssertEqual(t.audioManager.currentItem?.audioUrl, "https://example.com/q6-c0.mp3",
                               "precondition: 5e loaded the row's episode into the empty player")
            }, 0),
            ("control: an adopt, then the listener seeks", "q6-touched", { t, _, _ in
                t.setupCurrentItem(guid: "q6-touched", isPlayed: false, touched: false)
                t.audioManager.adoptRemotePosition(1500, eventTime: Date())
                t.audioManager.seek(to: 1500)
            }, 1),
        ]
        for row in rows {
            try await freshPlayer()
            let spy = ProOrchestratorSpy()
            await wireDirectPlaybackChain(spy)
            let orchestrator = ProSyncOrchestrator(client: spy)
            await row.arrange(self, spy, orchestrator)
            let before = await spy.syncPlaybackCalls.count

            await orchestrator.syncPlaybackChain(playerManager: playerManager, podcastManager: manager)

            let claims = await spy.syncPlaybackCalls.dropFirst(before)
                .filter { $0.episodeUrl == "https://example.com/\(row.guid).mp3" && $0.nowPlaying == true }
            XCTAssertEqual(claims.count, row.claims, "[\(row.name)] step 5d's claims: \(Array(claims))")
        }
    }

    /// The Pro positive: the versionless "play" row the paused tick (`syncProgress`) and the
    /// pause/background flush (`forceSyncProgress`) file is withheld while it would only echo a SERVER row this device adopted
    /// and has not acted on since. On a YourPods profile that row bumps the episode's version under the device that is playing
    /// it. The Watch's relay is not a server row: its position still goes out. The control acts after its adopt. The
    /// gPodder negative is `GPodderSyncOrchestratorTests.test_gPodder_progressRow_afterAServerAdopt_stillFiles`.
    func test_pro_progressRow_isWithheld_whileItOnlyEchoesAServerAdopt_table() async throws {
        let rows: [(name: String, guid: String, adopt: @MainActor (ProSyncOrchestratorTests) -> Void, files: Bool)] = [
            ("a server adopt (a CAS adopt, the Server Wins catch-up, fix B)", "q6-d5-server", { t in
                t.audioManager.adoptRemotePosition(1500, eventTime: Date())
            }, false),
            ("the Watch's relay of a listen there", "q6-d5-watch", { t in
                t.playerManager.updateProgress(episodeId: "q6-d5-watch", position: 1500, observedAt: Date())
            }, true),
            ("control: a server adopt, then the listener seeks", "q6-d5-touched", { t in
                t.audioManager.adoptRemotePosition(1500, eventTime: Date())
                t.audioManager.seek(to: 1500)
            }, true),
        ]
        for row in rows {
            try await freshPlayer()
            XCTAssertEqual(settingsManager.activeProfile?.profileType, .yourpodsPro, "[\(row.name)] precondition: a YourPods profile")
            setupCurrentItem(guid: row.guid, isPlayed: false, touched: false)
            row.adopt(self)
            let item = try XCTUnwrap(audioManager.currentItem, "[\(row.name)] precondition")
            XCTAssertEqual(audioManager.currentPosition, 1500, accuracy: 0.5, "[\(row.name)] precondition: at the adopted place")

            XCTAssertEqual(playerManager.progressActionTimestamp(item: item, position: 1500) != nil, row.files,
                           "[\(row.name)] the paused tick's and the flush's stamp")
            playerManager.forceSyncProgress()
            let filed = manager.episodeActionSync.newestPlayStateAction(guid: row.guid, audioUrl: item.audioUrl)
            XCTAssertEqual(filed?.device == InstallIdentity.installId && filed?.position == 1500, row.files,
                           "[\(row.name)] the flush's progress row: \(String(describing: filed))")
        }
    }

    // MARK: - Step 5d carries the CAS baseline

    /// The periodic playback push is the one the reconciler's conflicts come back to, and
    /// it was the last high-frequency site still sending `baseVersion: nil`. A versionless
    /// push merges server-side, so it is not destructive — but it can never be *refused*,
    /// and only a refusal produces the `conflicts[]` entry that becomes a `sync_conflicts`
    /// row and reaches the sheet. Divergence arriving on this path was therefore invisible
    /// to the whole conflict feature, no matter how correct the reconciler was.
    ///
    /// `0` is the right value with no stored baseline — "I believe no row exists" — and is
    /// a positive claim. `nil` is the legacy opt-out, which is what this asserts against.
    func test_pro_playbackPush_carriesACASBaseline() async {
        setupCurrentItem(guid: "cas-1", isPlayed: false)
        let spy = ProOrchestratorSpy()
        await runSync(spy: spy)

        let calls = await spy.syncPlaybackCalls
        let push = calls.first { $0.episodeUrl == "https://example.com/cas-1.mp3" }
        XCTAssertNotNil(push, "the current item must be pushed")
        XCTAssertNotNil(
            push?.baseVersion,
            "an omitted baseVersion is legacy last-write-wins — the server cannot refuse it, "
            + "so a divergence on this path never becomes a conflict row and never reaches the sheet"
        )
    }

    /// Once the push is versioned the server stops merging and writes the value columns
    /// verbatim, so `completed: nil` — which Go reads as `false` — silently un-completes the
    /// episode. Step 5d sent exactly that for every unplayed item (`isPlayed ? true : nil`).
    func test_pro_playbackPush_sendsExplicitCompleted() async {
        setupCurrentItem(guid: "flag-1", isPlayed: false)
        let spy = ProOrchestratorSpy()
        await runSync(spy: spy)

        let calls = await spy.syncPlaybackCalls
        let push = calls.first { $0.episodeUrl == "https://example.com/flag-1.mp3" }
        XCTAssertEqual(push?.completed, false,
                       "a versioned push must state the flag it is asserting, not leave it to the decoder's zero value")
    }

    /// The row the periodic push writes names its episode, its show and its artwork, so the web
    /// player can list it. They come from the item the player holds.
    func test_pro_playbackPush_carriesTheEpisodeMetadata() async {
        setupCurrentItem(guid: "meta-1", isPlayed: false, artworkUrl: "https://example.com/meta-1.jpg")
        let spy = ProOrchestratorSpy()
        await runSync(spy: spy)

        let calls = await spy.syncPlaybackCalls
        let push = calls.first { $0.episodeUrl == "https://example.com/meta-1.mp3" }
        XCTAssertNotNil(push, "the current item must be pushed")
        XCTAssertEqual(push?.rowMetadata,
                       PlaybackRowMetadata(title: "Ep meta-1", podcastTitle: "Pod", artUrl: "https://example.com/meta-1.jpg"),
                       "the push names its episode, its show and its artwork")
    }

    /// Per-podcast settings push-then-pull contract (Step 1b).
    /// When dirty settings exist, push MUST precede pull to prevent stale
    /// server values from overwriting local edits.
    /// When no dirty settings exist, push is skipped but pull still runs.
    func test_pro_pushesPerPodcastSettingsBeforePull() async {
        let order = await runSyncAndCaptureOrder()
        let pushIdx = order.firstIndex(of: "pushPodcastSettingsBatch")
        let pullIdx = order.firstIndex(of: "pullPodcastSettings")
        
        // Pull must always be called
        XCTAssertNotNil(pullIdx, "pullPodcastSettings must be called during sync, got: \(order)")
        
        // When push happens, it must be before pull
        if let pushIdx, let pullIdx {
            XCTAssertLessThan(pushIdx, pullIdx,
                              "Per-podcast settings push must precede pull")
        }
    }

    /// The per-podcast settings pull is a delta. The first sync has no cursor and pulls in full; the answer's
    /// `timestamp` is stored, and the second sync sends it back as `since`.
    func test_pro_secondSync_pullsPerPodcastSettingsSinceTheCursor() async throws {
        let spy = ProOrchestratorSpy()
        await spy.setPodcastSettingsPages([
            PodcastSettingsPage(settings: [], timestamp: "2026-10-22T10:00:00.123456Z"),
            PodcastSettingsPage(settings: [], timestamp: "2026-10-22T10:05:00.5Z"),
        ])

        await runSync(spy: spy)
        await runSync(spy: spy)

        let sent = await spy.podcastSettingsSinceRequests
        XCTAssertEqual(sent, [nil, "2026-10-22T10:00:00.123456Z"],
                       "the first sync pulls in full; the second sends the first answer's timestamp unchanged")
    }

    // MARK: - Incremental episode-action pull (anti-thrash)

    /// Regression: a routine Pro sync must pull episode actions INCREMENTALLY from
    /// the persisted cursor — not re-pull the entire history (`since=0`) every time.
    ///
    /// The Pro orchestrator was calling `syncEpisodeActions(strategy:)` without
    /// `force:`, which defaults to `force: true` → `since=0`. On a large library that
    /// re-fetches + re-applies the full action history every sync, blowing the iOS
    /// disk-write budget and stranding the sync in a never-completes loop (the
    /// "feeds not updating" root cause). gPodder already passes `force: false`.
    func test_pro_routineSync_pullsEpisodeActionsIncrementally_fromCursor() async {
        // Simulate a prior completed sync that advanced the cursor.
        let priorCursor = 1_750_000_000
        UserDefaults.standard.set(priorCursor, forKey: "lastEpisodeActionSync_\(testProfileId)")

        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: spy)

        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )

        let since = await spy.lastGetEpisodeActionsSince
        XCTAssertEqual(since, priorCursor,
                       "Pro routine sync must pull episode actions incrementally from the persisted cursor, not re-pull all history (since=0) every sync")
    }

    // MARK: - Cancellation

    /// A sync task that is already cancelled at the point it checks
    /// should not perform the full pipeline.
    func test_pro_cancelledBeforeStart_doesNotCompleteFullPipeline() async {
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: spy)

        let syncTask = Task {
            await orchestrator.sync(
                podcastManager: manager,
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                conflictStrategy: .serverWins
            )
        }
        syncTask.cancel()
        _ = await syncTask.value

        let order = await spy.callOrder
        // Cancelled task should NOT reach the end of the pipeline
        // (getQueue = last step). Some early steps may have started
        // before the cancellation check on @MainActor.
        XCTAssertFalse(order.contains("getQueue"),
                       "Cancelled sync must not reach queue sync, but called: \(order)")
    }

    // MARK: - The delta cursor is committed only when the window was fully applied

    /// A cancellation landing during the completion-outbox drain — the one network
    /// await between the last `Task.isCancelled` guard and the old unconditional
    /// `commitCursorToken()` call — must leave the cursor uncommitted. Before this fix,
    /// `applyCompletedChanges`/`applyUncompletedChanges` correctly skipped their
    /// `safeSave()` in this situation, but the orchestrator committed the cursor
    /// anyway: the server never resends an acknowledged window (`>` is exclusive),
    /// so the unsaved `isPlayed` flip is lost the instant the process dies.
    ///
    /// `ScriptedURLProtocol.onRequest` fires synchronously inside `startLoading`,
    /// before the response is delivered — the only place a test can land a real
    /// cancellation precisely inside that specific network await without a
    /// real-time sleep (see `SyncWriteCancellationGateTests.CancelOnPullSyncClient`
    /// for the same technique against a plain `SyncClient` mock).
    func test_applyPulledWindowAndCommitCursor_withholdsCursor_whenCancelledDuringOutboxDrain() async throws {
        ScriptedURLProtocol.reset()
        ScriptedURLProtocol.bodies = [Self.recentWindowBody, Self.syncPlaybackAckBody]

        let proClient = Self.makeScriptedProClient()
        manager.setSyncClient(proClient, deviceId: "test-device")
        // `PodcastManager.setSyncClient` already forwards to `PlayerManager`, so the line
        // ABOVE has spawned a `playbackSyncTask` too. The wire-up below cancel-and-replaces
        // it, which drops the only handle to it. `syncPlaybackState()` now gates on
        // `Task.isCancelled` at entry, so an orphan that has not started yet stops there —
        // but one already past the gate is still in flight and unreachable, and its
        // `/playback/recent` response would land after `requestCountReset()`, inside the
        // window this test measures. Drain it here, while its handle still exists.
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        // Two independent protections, because the wire-up sync defeats either one alone.
        //
        // (1) Drain it. `setSyncClient` spawns `playbackSyncTask` (`syncPlaybackState()`
        //     then `restoreNowPlayingFromProServer()`) against this same mocked session.
        //     Awaiting the handle is exact; a sleep would be a guess and would exclude this
        //     class from the fast Smoke plan.
        // (2) Route by PATH rather than by request index, and reset the counter afterwards.
        //     A sequential stub hands whichever request arrives first the body this test
        //     seeded for its own pull — and the symptom is a body reaching the wrong caller,
        //     which reads exactly like the production bug these tests exist to catch.
        await drainWireUpPlaybackSync()
        ScriptedURLProtocol.stickyBodiesByPath = [
            "/playback/recent": Self.recentWindowBody,
            "/playback/sync": Self.syncPlaybackAckBody,
        ]
        ScriptedURLProtocol.bodies = []
        ScriptedURLProtocol.requestCountReset()

        // Request #1 (GET /playback/recent): populates the pending cursor + the
        // completed-change window `applyPulledWindowAndCommitCursor` will apply.
        _ = try await manager.syncEpisodeActions(force: false, strategy: .serverWins)
        XCTAssertTrue(manager.episodeActionSync.hasPendingCursorToken, "precondition: the pull must leave a pending cursor — paths served: \(ScriptedURLProtocol.requestPaths)")
        XCTAssertEqual(manager.episodeActionSync.lastFetchedCompletedChanges.map(\.guid), ["ep-completed-elsewhere"])

        // Queue a completion so the outbox drain (request #2) makes a network call —
        // that call is where the cancellation has to land.
        manager.enqueueCompletion(PendingCompletion(
            podcastUrl: "https://feeds.example.com/show.xml",
            episodeUrl: "https://cdn.example.com/other-ep.mp3",
            episodeGuid: "other-ep",
            durationSec: 100,
            eventTime: Date()
        ))

        let orchestrator = ProSyncOrchestrator(client: proClient)
        var capturedTask: Task<Void, Never>?
        // Cancel only when the OUTBOX DRAIN goes out — `POST /playback/sync` — which is
        // what this test's name claims. Cancelling on any request let an unrelated pull
        // trip it, and `capturedTask` is implicitly unwrapped, so a request arriving before
        // the assignment below would have unwrapped nil.
        ScriptedURLProtocol.onRequest = { path in
            guard path.contains("/playback/sync") else { return }
            capturedTask?.cancel()
        }
        capturedTask = Task {
            await orchestrator.applyPulledWindowAndCommitCursor(
                window: manager.episodeActionSync.lastPulledWindow,
                podcastManager: manager, playerManager: playerManager, logLabel: "test"
            )
        }
        _ = await capturedTask?.value

        XCTAssertTrue(
            manager.episodeActionSync.hasPendingCursorToken,
            "a cancellation landing during the outbox drain must withhold the cursor commit — "
            + "the window's completed change was never confirmed saved"
        )
    }

    /// Control for the test above: with nothing cancelling it, the same window
    /// commits the cursor normally. Without this, a helper that ALWAYS withholds
    /// the cursor would also pass the withholding test above.
    func test_applyPulledWindowAndCommitCursor_commitsCursor_whenNotCancelled() async throws {
        ScriptedURLProtocol.reset()
        ScriptedURLProtocol.bodies = [Self.recentWindowBody, Self.syncPlaybackAckBody]

        let proClient = Self.makeScriptedProClient()
        manager.setSyncClient(proClient, deviceId: "test-device")
        // `PodcastManager.setSyncClient` already forwards to `PlayerManager`, so the line
        // ABOVE has spawned a `playbackSyncTask` too. The wire-up below cancel-and-replaces
        // it, which drops the only handle to it. `syncPlaybackState()` now gates on
        // `Task.isCancelled` at entry, so an orphan that has not started yet stops there —
        // but one already past the gate is still in flight and unreachable, and its
        // `/playback/recent` response would land after `requestCountReset()`, inside the
        // window this test measures. Drain it here, while its handle still exists.
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        // Two independent protections, because the wire-up sync defeats either one alone.
        //
        // (1) Drain it. `setSyncClient` spawns `playbackSyncTask` (`syncPlaybackState()`
        //     then `restoreNowPlayingFromProServer()`) against this same mocked session.
        //     Awaiting the handle is exact; a sleep would be a guess and would exclude this
        //     class from the fast Smoke plan.
        // (2) Route by PATH rather than by request index, and reset the counter afterwards.
        //     A sequential stub hands whichever request arrives first the body this test
        //     seeded for its own pull — and the symptom is a body reaching the wrong caller,
        //     which reads exactly like the production bug these tests exist to catch.
        await drainWireUpPlaybackSync()
        ScriptedURLProtocol.stickyBodiesByPath = [
            "/playback/recent": Self.recentWindowBody,
            "/playback/sync": Self.syncPlaybackAckBody,
        ]
        ScriptedURLProtocol.bodies = []
        ScriptedURLProtocol.requestCountReset()

        _ = try await manager.syncEpisodeActions(force: false, strategy: .serverWins)
        XCTAssertTrue(manager.episodeActionSync.hasPendingCursorToken, "precondition — paths served: \(ScriptedURLProtocol.requestPaths)")

        manager.enqueueCompletion(PendingCompletion(
            podcastUrl: "https://feeds.example.com/show.xml",
            episodeUrl: "https://cdn.example.com/other-ep.mp3",
            episodeGuid: "other-ep",
            durationSec: 100,
            eventTime: Date()
        ))

        let orchestrator = ProSyncOrchestrator(client: proClient)
        await orchestrator.applyPulledWindowAndCommitCursor(
            window: manager.episodeActionSync.lastPulledWindow,
            podcastManager: manager, playerManager: playerManager, logLabel: "test"
        )

        XCTAssertFalse(manager.episodeActionSync.hasPendingCursorToken,
                       "an uncancelled window must commit its cursor")
        XCTAssertEqual(
            UserDefaults.standard.string(forKey: "lastEpisodeActionSyncToken_\(testProfileId)"),
            "2026-08-02T01:00:00Z"
        )
    }

    // MARK: - A window's versions seed playback baselines

    /// A library show with one episode this device holds at 10:00, subscribed under the test profile.
    private func insertSeedableEpisode(feedUrl: String, guid: String, audioUrl: String) throws {
        let podcast = Podcast(url: feedUrl, title: "Seed Show")
        context.insert(podcast)
        let episode = Episode(guid: guid, title: "Episode", audioUrl: audioUrl, pubDate: Date(),
                              durationSeconds: 3600, podcast: podcast)
        episode.listenedSeconds = 600
        context.insert(episode)
        try context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
    }

    private func seedingWindow(audioUrl: String, guid: String, cursor: String) -> EpisodeActionSyncService.PulledWindow {
        EpisodeActionSyncService.PulledWindow(
            hidden: [], favorite: [], completed: [], uncompleted: [], hasMore: false,
            cursor: EpisodeActionSyncService.CursorToken(token: cursor, profileId: testProfileId), pulledAt: nil,
            versions: [PulledPlaybackVersion(episodeUrl: audioUrl, episodeGuid: guid, version: 7,
                                             completed: false, positionSec: 603)])
    }

    /// `playback_states` is keyed by account, and a baseline that matches another account's row by coincidence is a
    /// silent overwrite. A sync whose client is no longer the player's (the active profile changed while it pulled) must
    /// not seed the window's versions into the store the player holds now, which is the next profile's.
    func test_applyPulledWindow_seedsNothing_whenThePlayerIsBoundToAnotherClient() async throws {
        let audioUrl = "https://pro-seed.example.com/other-binding.mp3"
        try insertSeedableEpisode(feedUrl: "https://pro-seed.example.com/other-feed", guid: "pro-seed-other", audioUrl: audioUrl)
        let playersClient = ProOrchestratorSpy()
        await wireDirectPlaybackChain(playersClient)
        let syncsClient = ProOrchestratorSpy()          // the client of a sync that began before the switch

        await ProSyncOrchestrator(client: syncsClient).applyPulledWindowAndCommitCursor(
            window: seedingWindow(audioUrl: audioUrl, guid: "pro-seed-other", cursor: "2026-10-22T01:00:00Z"),
            podcastManager: manager, playerManager: playerManager, logLabel: "test"
        )

        XCTAssertNil(playerManager.playbackBaselines.baseline(for: audioUrl),
                     "another binding's row version was seeded as this player's baseline")
    }

    // MARK: - The window is applied only while the sync still owns the binding, checked after each await

    private func waitUntil(_ what: String, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if await condition() { return }
            await Task.yield()
        }
        XCTFail("precondition: timed out waiting for \(what)")
    }

    /// The completion-outbox drain is a network await. A profile switch that cancels nothing can land during it, and the
    /// window's completions are the previous account's: they must not mark the library the next profile now shows.
    func test_applyPulledWindow_appliesNoCompletion_whenTheBindingChangedDuringTheCompletionDrain() async throws {
        let guid = "pro-late-complete", audioUrl = "https://pro-late.example.com/ep.mp3"
        try insertSeedableEpisode(feedUrl: "https://pro-late.example.com/feed", guid: guid, audioUrl: audioUrl)
        defer { try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: testProfileId)) }
        let client = CASMockSyncClient()
        playerManager.settingsManager = settingsManager
        playerManager.setSyncClient(client, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        manager.episodeActionSync.enqueueCompletion(PendingCompletion(
            podcastUrl: "https://pro-late.example.com/other.xml", episodeUrl: "https://pro-late.example.com/other.mp3",
            episodeGuid: "pro-late-other", durationSec: 1800, eventTime: Date(timeIntervalSince1970: 1_700_000_000)))
        await client.holdNextPush()
        let window = EpisodeActionSyncService.PulledWindow(
            hidden: [], favorite: [], completed: [CompletedStateChange(guid: guid)], uncompleted: [],
            hasMore: false, cursor: nil, pulledAt: Date())
        let orchestrator = ProSyncOrchestrator(client: client)
        let apply = Task {
            await orchestrator.applyPulledWindowAndCommitCursor(
                window: window, podcastManager: manager, playerManager: playerManager, logLabel: "test")
        }
        await waitUntil("the completion drain to be on the wire") { await client.pushIsHeld }

        playerManager.setSyncClient(ProOrchestratorSpy(), deviceId: "other-device")     // the binding changed; nothing cancelled the sync
        await drainWireUpPlaybackSync()
        await client.releasePush()
        let mayPage = await apply.value

        let played = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first?.isPlayed
        XCTAssertEqual(played, false, "the previous binding's completion marked the library after the binding changed")
        XCTAssertFalse(mayPage, "a window that was not applied is not acknowledged")
    }

    /// The pending hide and favorite drain is a network await too, and its pending set is the active profile's. A sync that
    /// no longer owns the binding sends none of it through its own client, and a window's hides are not applied after a
    /// switch that landed before the apply began or during that drain.
    func test_applyPulledWindow_appliesNoHide_whenTheBindingChangedBeforeOrDuringThePendingHideDrain() async throws {
        let sync = try XCTUnwrap(manager.episodeActionSync)
        for duringTheDrain in [false, true] {
            let label = duringTheDrain ? "during the pending-hide drain" : "before the apply began"
            let guid = "pro-late-hide-\(duringTheDrain)", owed = "pro-owed-hide-\(duringTheDrain)"
            let feed = "https://pro-late-hide.example.com/feed-\(duringTheDrain)"
            try insertSeedableEpisode(feedUrl: feed, guid: guid, audioUrl: "https://pro-late-hide.example.com/\(guid).mp3")
            defer {
                _ = sync.applyHiddenChanges([HiddenStateChange(guid: guid, hidden: false)], origin: .serverDelta)
                sync.clearPendingHiddenPushes(guids: [owed])
            }
            ScriptedURLProtocol.reset()
            let proClient = Self.makeScriptedProClient()
            playerManager.settingsManager = settingsManager
            playerManager.setSyncClient(proClient, deviceId: "test-device")
            await drainWireUpPlaybackSync()
            sync.recordPendingHiddenPush(guid: owed, episodeUrl: "https://pro-late-hide.example.com/\(owed).mp3", podcastUrl: feed, hidden: true)
            let window = EpisodeActionSyncService.PulledWindow(
                hidden: [HiddenStateChange(guid: guid, hidden: true)], favorite: [], completed: [], uncompleted: [],
                hasMore: false, cursor: nil, pulledAt: Date())
            let orchestrator = ProSyncOrchestrator(client: proClient)
            ScriptedURLProtocol.requestCountReset()

            if duringTheDrain {
                ScriptedURLProtocol.heldPathFragments = ["/episodes/hide"]
                let apply = Task {
                    await orchestrator.applyPulledWindowAndCommitCursor(
                        window: window, podcastManager: manager, playerManager: playerManager, logLabel: "test")
                }
                await waitUntil("the pending-hide drain to be on the wire") { ScriptedURLProtocol.heldCount > 0 }
                playerManager.setSyncClient(ProOrchestratorSpy(), deviceId: "other-device")
                await drainWireUpPlaybackSync()
                ScriptedURLProtocol.releaseHeld()
                _ = await apply.value
            } else {
                playerManager.setSyncClient(ProOrchestratorSpy(), deviceId: "other-device")
                await drainWireUpPlaybackSync()
                await orchestrator.applyPulledWindowAndCommitCursor(
                    window: window, podcastManager: manager, playerManager: playerManager, logLabel: "test")
                XCTAssertEqual(ScriptedURLProtocol.requestCount(forPathContaining: "/episodes/hide"), 0,
                               "[\(label)] the pending hides went out through a client that no longer owns the binding")
            }

            XCTAssertFalse(sync.isHidden(guid: guid), "[\(label)] the previous binding's hide was applied")
        }
    }

    /// A stop is replayed through the client the player is bound to. A caller holding another client (a sync that began
    /// before the profile changed) sends nothing, and the stop stays owed for the next drain.
    func test_stopDrain_sendsNothingThroughAClientThatIsNotThePlayers() async throws {
        let playersClient = ProOrchestratorSpy()
        await wireDirectPlaybackChain(playersClient)
        let stopped = "https://example.com/stopped-under-another-client.mp3"
        let owner = try XCTUnwrap(playerManager.stopOutboxOwner, "precondition: a YourPods profile keeps its stops")
        playerManager.playbackBaselines.recordStop(.fixture(owner: owner, url: stopped, at: Date(timeIntervalSince1970: 1_700_000_000)))
        let stale = ProOrchestratorSpy()

        await playerManager.drainStopOutbox(using: stale)

        let sent = await stale.syncPlaybackCalls
        XCTAssertTrue(sent.isEmpty, "a stop went out through a client the player is not bound to: \(sent.map(\.episodeUrl))")
        XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: owner).map(\.episodeUrl), [stopped], "and it stays owed")
    }

    /// The row says v7, unfinished, at 10:03; this device holds the episode at 10:00 unfinished. It agrees, so the
    /// window's baseline lands, and seeding never touches the cursor decision.
    func test_applyPulledWindow_seedsBaselines_fromItsVersions() async throws {
        let audioUrl = "https://pro-seed.example.com/ep.mp3"
        try insertSeedableEpisode(feedUrl: "https://pro-seed.example.com/feed", guid: "pro-seed-ep", audioUrl: audioUrl)
        // The orchestrator's client is the one the player is bound to: a sync that does not own the binding commits nothing.
        let spy = ProOrchestratorSpy()
        await wireDirectPlaybackChain(spy)

        await ProSyncOrchestrator(client: spy).applyPulledWindowAndCommitCursor(
            window: seedingWindow(audioUrl: audioUrl, guid: "pro-seed-ep", cursor: "2026-10-22T01:00:00Z"),
            podcastManager: manager, playerManager: playerManager, logLabel: "test"
        )

        XCTAssertEqual(playerManager.playbackBaselines.baseline(for: audioUrl),
                       PlaybackBaseline(syncedVersion: 7, syncedCompleted: false))
        XCTAssertEqual(
            UserDefaults.standard.string(forKey: "lastEpisodeActionSyncToken_\(testProfileId)"),
            "2026-10-22T01:00:00Z",
            "seeding must not stand in the way of the cursor commit"
        )
    }

    /// A cancellation landing during the completion-outbox drain means the window may not have been applied, so
    /// agreeing with it would be agreeing with nothing: nothing is seeded. (The technique is the delta-cursor test's above.)
    func test_applyPulledWindow_seedsNothing_whenCancelledDuringTheOutboxDrain() async throws {
        let audioUrl = "https://pro-seed.example.com/cancelled.mp3"
        try insertSeedableEpisode(feedUrl: "https://pro-seed.example.com/cancelled-feed", guid: "pro-seed-cancelled", audioUrl: audioUrl)
        // The orchestrator's client is the one the player is bound to: a sync that does not own the binding does not drain.
        let proClient = Self.makeScriptedProClient()
        playerManager.settingsManager = settingsManager
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        ScriptedURLProtocol.reset()
        ScriptedURLProtocol.stickyBodiesByPath = ["/playback/sync": Self.syncPlaybackAckBody]
        manager.enqueueCompletion(PendingCompletion(
            podcastUrl: "https://feeds.example.com/show.xml",
            episodeUrl: "https://cdn.example.com/other-ep.mp3",
            episodeGuid: "other-ep",
            durationSec: 100,
            eventTime: Date()
        ))

        let orchestrator = ProSyncOrchestrator(client: proClient)
        var capturedTask: Task<Void, Never>?
        ScriptedURLProtocol.onRequest = { path in
            guard path.contains("/playback/sync") else { return }
            capturedTask?.cancel()
        }
        let window = seedingWindow(audioUrl: audioUrl, guid: "pro-seed-cancelled", cursor: "2026-10-22T02:00:00Z")
        capturedTask = Task {
            await orchestrator.applyPulledWindowAndCommitCursor(
                window: window, podcastManager: manager, playerManager: playerManager, logLabel: "test"
            )
        }
        _ = await capturedTask?.value

        XCTAssertGreaterThan(ScriptedURLProtocol.requestCount(forPathContaining: "/playback/sync"), 0,
                             "precondition: the outbox drain reached the network, where the cancellation lands")
        XCTAssertNil(playerManager.playbackBaselines.baseline(for: audioUrl),
                     "a cancelled sync must not seed baselines")
    }

    // MARK: - This device's own echo raises no pull conflict (shared block, Pro positive)

    /// Cycle 3 under Ask: the previous cycle's step 5d push of this loaded episode landed at 12:30 (v2, stamped T2), but
    /// the action map and the saved place still hold 12:00, the cycle before's echo. This cycle's pull returns the push's own
    /// row. The loaded episode is excluded from the store's apply, so the pull site is the only producer left, and it
    /// asked the listener about their own progress. The row's version is the one this device agreed on: no conflict.
    func test_Scenario_C1_thisDevicesOwnStepFiveDEcho_raisesNoConflict_underAsk() async throws {
        UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
        let feedUrl = "https://pro-echo.example.com/feed"
        let audioUrl = "https://pro-echo.example.com/ep.mp3"
        let guid = "pro-echo-ep"
        try insertSeedableEpisode(feedUrl: feedUrl, guid: guid, audioUrl: audioUrl)
        let episode = try XCTUnwrap(context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first)
        episode.listenedSeconds = 720
        try context.save()

        ScriptedURLProtocol.reset()
        let proClient = Self.makeScriptedProClient()
        manager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        // The store's apply skips only the episode the player names as loaded.
        manager.playerManager = playerManager

        audioManager.currentItem = QueueItem(
            id: guid, title: "Episode", podcastTitle: "Seed Show", audioUrl: audioUrl, artworkUrl: nil,
            durationSeconds: 3600, positionSeconds: 750, podcastUrl: feedUrl, pubDate: nil
        )
        audioManager.seek(to: 750)   // the listener touched it this launch, where it was

        let t1 = Int(Date().timeIntervalSince1970) - 120
        let t2 = t1 + 30
        playerManager.playbackBaselines.recordAgreement(episodeUrl: audioUrl, version: 2, completed: false)
        playerManager.playbackBaselines.recordLandedWrite(episodeUrl: audioUrl, stamp: Date(timeIntervalSince1970: TimeInterval(t2)))
        manager.episodeActionSync.sendActionLocally(EpisodeAction(
            podcast: feedUrl, episode: audioUrl, guid: guid, action: "play",
            timestamp: t1, position: 720, started: 0, total: 3600, device: nil
        ))

        let stamp = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(t2)))
        ScriptedURLProtocol.stickyBodiesByPath = [
            "/playback/recent": Data("""
            {"states": [{"podcastUrl": "\(feedUrl)", "episodeUrl": "\(audioUrl)", "episodeGuid": "\(guid)",
                         "positionSec": 750, "durationSec": 3600, "completed": false, "nowPlaying": true, "version": 2,
                         "clientUpdatedAt": "\(stamp)", "updatedAt": "\(stamp)"}],
             "timestamp": "\(stamp)"}
            """.utf8),
            "/playback/sync": Data(#"{"count":1,"accepted":[{"episodeUrl":"\#(audioUrl)","version":3}],"conflicts":[]}"#.utf8),
        ]
        ScriptedURLProtocol.requestCountReset()

        let conflicts = await ProSyncOrchestrator(client: proClient).sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .ask
        )

        XCTAssertGreaterThan(ScriptedURLProtocol.requestCount(forPathContaining: "/playback/recent"), 0,
                             "precondition: the cycle pulled — \(ScriptedURLProtocol.requestPaths)")
        XCTAssertEqual(manager.episodeActionSync.actionMap[guid]?.position, 750, "precondition: the echo is seated")
        XCTAssertTrue(conflicts.filter { $0.episodeGuid == guid }.isEmpty,
                      "this device's own acked write must not be put to the listener: \(conflicts.map { "\($0.episodeGuid) \($0.localPosition)/\($0.serverPosition)" })")
    }

    // MARK: - hasMore drains additional delta pages

    /// The core mechanism: a first page reporting `hasMore: true` must pull and
    /// apply a second page in the SAME sync cycle, and the committed cursor must
    /// end up at the SECOND page's token — proving the loop actually advanced
    /// past page 1 rather than just re-committing the same window. Each page's
    /// completed change targets a different (non-existent) episode guid, so a
    /// spy that only ever serves one canned window could not distinguish "page
    /// 2 ran" from "page 1 ran twice".
    func test_drainAdditionalDeltaPages_pullsAndCommits_aSecondPage_whenFirstPageHasMore() async throws {
        ScriptedURLProtocol.reset()
        ScriptedURLProtocol.bodies = [Self.recentWindowBodyPage1HasMore, Self.recentWindowBodyPage2NoMore]

        let proClient = Self.makeScriptedProClient()
        manager.setSyncClient(proClient, deviceId: "test-device")
        // `PodcastManager.setSyncClient` already forwards to `PlayerManager`, so the line
        // ABOVE has spawned a `playbackSyncTask` too. The wire-up below cancel-and-replaces
        // it, which drops the only handle to it. `syncPlaybackState()` now gates on
        // `Task.isCancelled` at entry, so an orphan that has not started yet stops there —
        // but one already past the gate is still in flight and unreachable, and its
        // `/playback/recent` response would land after `requestCountReset()`, inside the
        // window this test measures. Drain it here, while its handle still exists.
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        // Two independent protections, because the wire-up sync defeats either one alone.
        //
        // (1) Drain it. `setSyncClient` spawns `playbackSyncTask` (`syncPlaybackState()`
        //     then `restoreNowPlayingFromProServer()`) against this same mocked session.
        //     Awaiting the handle is exact; a sleep would be a guess and would exclude this
        //     class from the fast Smoke plan.
        // (2) Route by PATH rather than by request index, and reset the counter afterwards.
        //     A sequential stub hands whichever request arrives first the body this test
        //     seeded for its own pull — and the symptom is a body reaching the wrong caller,
        //     which reads exactly like the production bug these tests exist to catch.
        await drainWireUpPlaybackSync()
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": ScriptedURLProtocol.bodies]
        ScriptedURLProtocol.bodies = []
        ScriptedURLProtocol.requestCountReset()

        // Page 1 pull (request #1) — the caller's own responsibility, mirroring
        // the orchestrator's Step 5 pull before Step 5e applies+commits it.
        _ = try await manager.syncEpisodeActions(force: false, strategy: .serverWins)
        XCTAssertTrue(manager.episodeActionSync.lastFetchedHasMore, "precondition: page 1 must report hasMore")

        let orchestrator = ProSyncOrchestrator(client: proClient)
        await orchestrator.applyPulledWindowAndCommitCursor(
            window: manager.episodeActionSync.lastPulledWindow,
            podcastManager: manager, playerManager: playerManager, logLabel: "test"
        )
        XCTAssertFalse(manager.episodeActionSync.hasPendingCursorToken, "page 1 must commit before the drain even starts")

        var conflicts: [SyncConflict] = []
        await orchestrator.drainAdditionalDeltaPages(
            after: manager.episodeActionSync.lastPulledWindow,
            podcastManager: manager,
            playerManager: playerManager,
            conflictStrategy: .serverWins,
            conflicts: &conflicts,
            logLabel: "test"
        )

        XCTAssertFalse(manager.episodeActionSync.lastFetchedHasMore, "page 2 must report no more")
        XCTAssertFalse(manager.episodeActionSync.hasPendingCursorToken, "page 2 must also commit its own cursor")
        XCTAssertEqual(
            UserDefaults.standard.string(forKey: "lastEpisodeActionSyncToken_\(testProfileId)"),
            "2026-08-02T02:00:00Z",
            "the committed cursor must be page 2's token — page 1's alone would mean the drain never actually pulled page 2"
        )
    }

    /// Scenario (server review of 05.1): a reset cursor (nil) meets an account larger than one cycle drains. Page 1 is over the
    /// 500-row cap and ends in a tie group (an exclusive page is extended to the end of its last timestamp), and every
    /// page says `hasMore`. The cycle stops at the 20-page cap. The next cycle must resume from the last committed cursor: a
    /// pull that sent no `since` again would restart the account from its first row every cycle and never finish.
    func test_nilCursor_drainedToThePageCap_resumesFromTheLastCommittedCursor_neverFromNil() async throws {
        ScriptedURLProtocol.reset()
        let proClient = Self.makeScriptedProClient()
        manager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()

        func token(_ page: Int) -> String { String(format: "2026-08-02T01:%02d:00.123456Z", page) }
        func row(_ name: String, updatedAt: String) -> String {
            """
            {"podcastUrl": "https://feeds.example.com/big.xml", "episodeUrl": "https://cdn.example.com/\(name).mp3",
             "episodeGuid": "\(name)", "positionSec": 30, "durationSec": 600, "updatedAt": "\(updatedAt)"}
            """
        }
        func page(_ number: Int, rows: [String]) -> Data {
            Data("{\"states\": [\(rows.joined(separator: ","))], \"timestamp\": \"\(token(number))\", \"hasMore\": true}".utf8)
        }
        // Page 1: 500 rows under their own stamps, then a tie group of three more sharing the last stamp.
        let firstPageRows = (0..<500).map { row("big-\($0)", updatedAt: String(format: "2026-08-02T00:%02d:%02d.000001Z", $0 / 60, $0 % 60)) }
            + (0..<3).map { row("big-tie-\($0)", updatedAt: "2026-08-02T00:08:19.000001Z") }
        let pages = [page(1, rows: firstPageRows)]
            + (2...22).map { page($0, rows: [row("later-\($0)", updatedAt: token($0))]) }
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": pages]
        ScriptedURLProtocol.requestCountReset()
        let tokenKey = "lastEpisodeActionSyncToken_\(testProfileId)"
        XCTAssertNil(UserDefaults.standard.string(forKey: tokenKey), "precondition: the cursor was reset")
        let orchestrator = ProSyncOrchestrator(client: proClient)

        func runCycle() async throws {
            _ = try await manager.syncEpisodeActions(force: false, strategy: .serverWins)
            let window = manager.episodeActionSync.lastPulledWindow
            await orchestrator.applyPulledWindowAndCommitCursor(window: window, podcastManager: manager,
                                                                playerManager: playerManager, logLabel: "test")
            var conflicts: [SyncConflict] = []
            await orchestrator.drainAdditionalDeltaPages(after: window, podcastManager: manager, playerManager: playerManager,
                                                         conflictStrategy: .serverWins, conflicts: &conflicts, logLabel: "test")
        }
        func sentSinces() -> [String?] {
            ScriptedURLProtocol.requestURLs.filter { $0.path.contains("/playback/recent") }.map {
                URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "since" })?.value
            }
        }

        try await runCycle()

        XCTAssertEqual(manager.episodeActionSync.actionMap.keys.filter { $0.hasPrefix("big-") }.count, 503,
                       "precondition: the over-cap first page, tie group included, was taken whole")
        XCTAssertEqual(sentSinces(), [nil] + (1...19).map { token($0) },
                       "one cycle: the full pull, then 19 more pages, each from the cursor the page before it committed")
        XCTAssertEqual(UserDefaults.standard.string(forKey: tokenKey), token(20), "the cap stops the cycle at page 20's cursor")

        _ = try await manager.syncEpisodeActions(force: false, strategy: .serverWins)

        let sinces = sentSinces()
        XCTAssertEqual(sinces.count, 21)
        XCTAssertEqual(sinces.last ?? nil, token(20), "the next cycle resumes from the last committed cursor")
        XCTAssertEqual(sinces.filter { $0 == nil }.count, 1, "only the very first pull omits since")
    }

    /// A page whose save failed is withheld, and `withholdCursorToken` commits past a window only after five withholds, which
    /// its doc counts in sync cycles. The drain must stop at a withheld page: looping on `hasMore` re-pulled the same window
    /// from the unmoved cursor, withheld it five times within one cycle, and committed past changes that were never saved
    /// (audit 05.8).
    func test_pageDrain_stopsAtAWithheldPage_andDoesNotEscapeCommitInOneCycle() async throws {
        ScriptedURLProtocol.reset()
        // A store whose health check fails: every side-channel save is refused, without cancellation.
        manager = PodcastManager(modelContext: context, storeURLProvider: { nil }, storeHealthCheck: { false })
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        let proClient = Self.makeScriptedProClient()
        manager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        ScriptedURLProtocol.stickyBodiesByPath = ["/playback/recent": Data("""
        {"states": [{"podcastUrl": "https://feeds.example.com/show.xml", "episodeUrl": "https://cdn.example.com/withheld.mp3",
                     "episodeGuid": "ep-withheld", "positionSec": 0, "durationSec": 600,
                     "updatedAt": "2026-08-02T00:59:00Z", "hidden": true}],
         "timestamp": "W1", "hasMore": true}
        """.utf8)]

        _ = try await manager.syncEpisodeActions(force: false, strategy: .serverWins)
        let orchestrator = ProSyncOrchestrator(client: proClient)
        let first = manager.episodeActionSync.lastPulledWindow
        XCTAssertTrue(first.hasMore, "precondition: the first page says more is waiting")
        let committed = await orchestrator.applyPulledWindowAndCommitCursor(window: first, podcastManager: manager,
                                                                            playerManager: playerManager, logLabel: "test")
        ScriptedURLProtocol.requestCountReset()
        var conflicts: [SyncConflict] = []
        await orchestrator.drainAdditionalDeltaPages(after: first, firstPageCommitted: committed, podcastManager: manager,
                                                     playerManager: playerManager, conflictStrategy: .serverWins,
                                                     conflicts: &conflicts, logLabel: "test")

        XCTAssertNil(UserDefaults.standard.string(forKey: "lastEpisodeActionSyncToken_\(testProfileId)"),
                     "a window that failed to save must not be force-committed inside one cycle")
        XCTAssertEqual(ScriptedURLProtocol.requestCount(forPathContaining: "/playback/recent"), 0,
                       "a withheld page must not be re-pulled by the same drain")
    }

    /// The window apply awaits the network (the pending-push and completion-outbox drains) before it commits. A sync whose
    /// client was replaced in that time, even under the same profile id (a re-sign-in, a tier change), no longer owns the
    /// binding: it must not acknowledge the window for it (server review of 05.1).
    func test_windowApply_doesNotCommitTheCursor_whenTheClientWasRebound() async throws {
        ScriptedURLProtocol.reset()
        let proClient = Self.makeScriptedProClient()
        manager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        ScriptedURLProtocol.stickyBodiesByPath = ["/playback/recent": Self.recentWindowBody]
        _ = try await manager.syncEpisodeActions(force: false, strategy: .serverWins)
        let window = manager.episodeActionSync.lastPulledWindow
        XCTAssertNotNil(window.cursor, "precondition: the window carries a cursor")

        // The binding changes: same profile, another client.
        playerManager.setSyncClient(Self.makeScriptedProClient(), deviceId: "test-device")
        await drainWireUpPlaybackSync()
        let committed = await ProSyncOrchestrator(client: proClient).applyPulledWindowAndCommitCursor(
            window: window, podcastManager: manager, playerManager: playerManager, logLabel: "test")

        XCTAssertFalse(committed)
        XCTAssertNil(UserDefaults.standard.string(forKey: "lastEpisodeActionSyncToken_\(testProfileId)"),
                     "a sync that no longer owns the binding acknowledges nothing; the window is re-delivered")
    }

    /// The background order re-applies a cycle's completions to the episodes its refresh inserts (audit 05.4). Only what
    /// still stands at the end of the cycle, and only for those episodes: a key a later page un-completed is dropped, and
    /// an episode that already existed when its window was applied is not touched again.
    func test_completionsToReapply_keepsWhatStillStands_forNewEpisodesOnly() throws {
        let podcast = Podcast(url: "https://feeds.example.com/reapply.xml", title: "Reapply")
        context.insert(podcast)
        func insert(_ guid: String) -> Episode {
            let episode = Episode(guid: guid, title: guid, audioUrl: "https://cdn.example.com/\(guid).mp3",
                                  pubDate: Date(), durationSeconds: 1800, podcast: podcast)
            context.insert(episode)
            return episode
        }
        let newEpisodes = ["new-by-guid", "new-by-url", "new-undone"].map(insert)
        _ = insert("existing")
        try context.save()
        func window(completed: [String], uncompleted: [String] = []) -> EpisodeActionSyncService.PulledWindow {
            .init(hidden: [], favorite: [], completed: completed.map { CompletedStateChange(guid: $0) },
                  uncompleted: uncompleted.map { UncompletedStateChange(guid: $0) }, hasMore: false, cursor: nil, pulledAt: nil)
        }

        let reapplied = ProSyncOrchestrator.completionsToReapply(from: [
            window(completed: ["new-by-guid", "https://cdn.example.com/new-by-url.mp3", "new-undone", "existing", "unknown"]),
            window(completed: [], uncompleted: ["new-undone"]),
        ], to: newEpisodes)

        XCTAssertEqual(reapplied.map(\.guid).sorted(), ["https://cdn.example.com/new-by-url.mp3", "new-by-guid"])
        XCTAssertTrue(ProSyncOrchestrator.completionsToReapply(from: [window(completed: ["new-by-guid"])], to: []).isEmpty,
                      "no new episode: nothing to re-apply")
    }

    /// Without a second page, the drain must not make any further network call
    /// at all — the loop's exit condition, stated as an absence.
    func test_drainAdditionalDeltaPages_pullsNothing_whenFirstPageHasNoMore() async throws {
        ScriptedURLProtocol.reset()
        ScriptedURLProtocol.bodies = [Self.recentWindowBody]   // hasMore: absent → false

        let proClient = Self.makeScriptedProClient()
        manager.setSyncClient(proClient, deviceId: "test-device")
        // `PodcastManager.setSyncClient` already forwards to `PlayerManager`, so the line
        // ABOVE has spawned a `playbackSyncTask` too. The wire-up below cancel-and-replaces
        // it, which drops the only handle to it. `syncPlaybackState()` now gates on
        // `Task.isCancelled` at entry, so an orphan that has not started yet stops there —
        // but one already past the gate is still in flight and unreachable, and its
        // `/playback/recent` response would land after `requestCountReset()`, inside the
        // window this test measures. Drain it here, while its handle still exists.
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        // Two independent protections, because the wire-up sync defeats either one alone.
        //
        // (1) Drain it. `setSyncClient` spawns `playbackSyncTask` (`syncPlaybackState()`
        //     then `restoreNowPlayingFromProServer()`) against this same mocked session.
        //     Awaiting the handle is exact; a sleep would be a guess and would exclude this
        //     class from the fast Smoke plan.
        // (2) Route by PATH rather than by request index, and reset the counter afterwards.
        //     A sequential stub hands whichever request arrives first the body this test
        //     seeded for its own pull — and the symptom is a body reaching the wrong caller,
        //     which reads exactly like the production bug these tests exist to catch.
        await drainWireUpPlaybackSync()
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": ScriptedURLProtocol.bodies]
        ScriptedURLProtocol.bodies = []
        ScriptedURLProtocol.requestCountReset()

        _ = try await manager.syncEpisodeActions(force: false, strategy: .serverWins)
        XCTAssertFalse(manager.episodeActionSync.lastFetchedHasMore, "precondition: no more pages")

        let orchestrator = ProSyncOrchestrator(client: proClient)
        var conflicts: [SyncConflict] = []
        await orchestrator.drainAdditionalDeltaPages(
            after: manager.episodeActionSync.lastPulledWindow,
            podcastManager: manager,
            playerManager: playerManager,
            conflictStrategy: .serverWins,
            conflicts: &conflicts,
            logLabel: "test"
        )

        XCTAssertEqual(ScriptedURLProtocol.requestCount(forPathContaining: "/playback/recent"), 1,
                       "with hasMore false, the drain must not issue any further delta pull")
    }

    // MARK: - A completion ack another device's claim kept playing

    /// Step 5e's completion drain, through the orchestrator's seam: an ack reading `nowPlaying: true` keeps the prior baseline and
    /// still retires the entry. The drain is a step of this orchestrator alone (`test_parity_completionMetadata_reachesProOnly`).
    func test_pro_applyPulledWindow_aCompletionAckReadingNowPlaying_keepsThePriorBaseline() async {
        let url = "https://pro-b3.example.com/ep.mp3"
        defer { try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: testProfileId)) }
        playerManager.playbackBaselines.recordAgreement(episodeUrl: url, version: 40, completed: false)
        manager.episodeActionSync.enqueueCompletion(PendingCompletion(
            podcastUrl: "https://pro-b3.example.com/feed.xml", episodeUrl: url, episodeGuid: "pro-b3-ep",
            durationSec: 1800, eventTime: Date(timeIntervalSince1970: 1_700_000_000)))
        let client = CASMockSyncClient()
        // The orchestrator's client is the one the player is bound to: a sync that does not own the binding does not drain.
        playerManager.settingsManager = settingsManager
        playerManager.setSyncClient(client, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        await client.setResponse(ProPlaybackSyncResponse(count: 1, accepted: [
            .init(episodeUrl: url, version: 43, completed: true, nowPlaying: true)], conflicts: []))

        await ProSyncOrchestrator(client: client).applyPulledWindowAndCommitCursor(
            window: .empty, podcastManager: manager, playerManager: playerManager, logLabel: "test")

        XCTAssertEqual(playerManager.playbackBaselines.baseline(for: url)?.syncedVersion, 40,
                       "another device's claim keeps the row playing: no agreement to record")
        XCTAssertTrue(manager.episodeActionSync.completionOutbox.isEmpty, "accepted[] names it, so it leaves the outbox")
    }

    // MARK: - Window integrity: commit only the window that was applied

    /// The orchestrator pulls window O, then awaits the completion-outbox drain. An
    /// episode change pulls window P during that await — the play-time pull applies no
    /// hidden or favorite changes and leaves its cursor pending. The orchestrator must
    /// then acknowledge O, the window it applied, and never P: committing P marks P's
    /// hidden change consumed, so the server never sends it again.
    func test_playTimePullDuringOutboxDrain_commitsOnlyTheWindowTheOrchestratorApplied() async throws {
        ScriptedURLProtocol.reset()
        let proClient = Self.makeScriptedProClient()
        manager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        ScriptedURLProtocol.stickyBodiesByPath = [
            "/playback/recent": Self.recentWindowBody,
            "/playback/sync": Self.syncPlaybackAckBody,
        ]
        ScriptedURLProtocol.requestCountReset()

        _ = try await manager.syncEpisodeActions(force: false, strategy: .serverWins)
        let window = manager.episodeActionSync.lastPulledWindow
        XCTAssertEqual(window.cursor?.token, "2026-08-02T01:00:00Z", "precondition: window O carries its own cursor")

        manager.enqueueCompletion(PendingCompletion(
            podcastUrl: "https://feeds.example.com/show.xml",
            episodeUrl: "https://cdn.example.com/other-ep.mp3",
            episodeGuid: "other-ep",
            durationSec: 100,
            eventTime: Date()
        ))
        ScriptedURLProtocol.heldPathFragments = ["/playback/sync"]

        let orchestrator = ProSyncOrchestrator(client: proClient)
        let apply = Task {
            await orchestrator.applyPulledWindowAndCommitCursor(
                window: window, podcastManager: manager, playerManager: playerManager, logLabel: "test"
            )
        }
        for _ in 0..<5_000 where ScriptedURLProtocol.heldCount == 0 { await Task.yield() }
        XCTAssertEqual(ScriptedURLProtocol.heldCount, 1, "precondition: the outbox drain must be on the wire")

        // The episode-change pull lands while the drain is in flight.
        ScriptedURLProtocol.stickyBodiesByPath["/playback/recent"] = Self.playTimeHiddenWindowBody
        await playerManager.syncPlaybackState()
        XCTAssertTrue(ScriptedURLProtocol.requestPaths.filter { $0.contains("/playback/recent") }.count >= 2,
                      "precondition: the play-time pull must reach the server — paths: \(ScriptedURLProtocol.requestPaths)")

        ScriptedURLProtocol.releaseHeld()
        await apply.value

        XCTAssertEqual(
            UserDefaults.standard.string(forKey: "lastEpisodeActionSyncToken_\(testProfileId)"),
            "2026-08-02T01:00:00Z",
            "the orchestrator applied window O, so O's cursor is the one to commit — committing the "
            + "play-time window's cursor drops its hidden change for good"
        )
    }

    /// A response with no cursor must not leave an older window's cursor pending, or
    /// the next commit pairs that older cursor with data it never described.
    func test_tokenlessPull_neverLeavesAnOlderCursorPending() async throws {
        ScriptedURLProtocol.reset()
        let proClient = Self.makeScriptedProClient()
        manager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [Self.recentWindowBody, Self.tokenlessWindowBody]]
        ScriptedURLProtocol.requestCountReset()

        _ = try await manager.syncEpisodeActions(force: false, strategy: .serverWins)
        XCTAssertTrue(manager.episodeActionSync.hasPendingCursorToken, "precondition: the first pull leaves a cursor")
        _ = try await manager.syncEpisodeActions(force: false, strategy: .serverWins)

        XCTAssertNil(manager.episodeActionSync.lastPulledWindow.cursor,
                     "a tokenless window has nothing to acknowledge")
        XCTAssertFalse(manager.episodeActionSync.hasPendingCursorToken,
                       "the older window's cursor must not survive a newer, tokenless pull")
    }

    /// Drains the playback sync that `setSyncClient` spawns, so nothing it puts on the
    /// wire can land inside the window a test is measuring.
    ///
    /// Call this after EVERY wire-up, not just the last one — see the comment at each
    /// call site for why the first task is the dangerous one.
    // MARK: - One-time hidden re-read (audit 10.1 follow-up)
    //
    // Until audit 10.1, undoing a bulk Mark as Played/Unplayed rewrote hidden flags locally and pushed nothing, so a device
    // that ran it can disagree with the server for good. Each YourPods profile re-reads every row's `hidden` once.

    private var rereadDoneKey: String { EpisodeActionSyncService.hiddenRereadDoneKeyPrefix + testProfileId }
    private var rereadCursorKey: String { EpisodeActionSyncService.hiddenRereadCursorKeyPrefix + testProfileId }
    private var rereadBindingKey: String { EpisodeActionSyncService.hiddenRereadBindingKeyPrefix + testProfileId }
    private var deltaCursorKey: String { "lastEpisodeActionSyncToken_\(testProfileId)" }
    private static let storedDeltaCursor = "2026-08-01T00:00:00.000001Z"
    private static let rereadFeed = "https://reread.example.com/feed.xml"
    private static func rereadUrl(_ guid: String) -> String { "https://reread.example.com/\(guid).mp3" }
    private var rereadDone: Bool { UserDefaults.standard.bool(forKey: rereadDoneKey) }
    private var rereadResume: String? { UserDefaults.standard.string(forKey: rereadCursorKey) }
    /// The account binding `sync()` plans the re-read under.
    private var rereadBinding: String {
        EpisodeDiscoveryOwner.key(profile: settingsManager.activeProfile, activeProfileID: settingsManager.activeProfileId)
    }

    /// A wired Pro client on the scripted session, a stored delta cursor (a profile that has synced before), and the
    /// request log cleared.
    private func wireUpForHiddenReread(storedCursor: String? = storedDeltaCursor) async -> (client: YourPodsProClient, orchestrator: ProSyncOrchestrator) {
        ScriptedURLProtocol.reset()
        let proClient = Self.makeScriptedProClient()
        playerManager.settingsManager = settingsManager
        manager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        playerManager.setSyncClient(proClient, deviceId: "test-device")
        await drainWireUpPlaybackSync()
        if let storedCursor { UserDefaults.standard.set(storedCursor, forKey: deltaCursorKey) }
        ScriptedURLProtocol.requestCountReset()
        return (proClient, ProSyncOrchestrator(client: proClient))
    }

    private func clearHiddenRereadState() {
        for key in [rereadDoneKey, rereadCursorKey, rereadBindingKey] { UserDefaults.standard.removeObject(forKey: key) }
    }

    private struct RereadRow {
        var guid: String?
        var url: String
        var hidden: Bool
        var updatedAt = "2026-07-01T00:00:00.000001Z"
        var extra = ""
    }

    private static func rereadRow(_ guid: String, hidden: Bool) -> RereadRow {
        RereadRow(guid: guid, url: rereadUrl(guid), hidden: hidden)
    }

    private static func rereadPage(_ rows: [RereadRow], timestamp: String, hasMore: Bool) -> Data {
        let states = rows.map { row -> String in
            let guid = row.guid.map { "\"episodeGuid\": \"\($0)\", " } ?? ""
            return "{\"podcastUrl\": \"\(rereadFeed)\", \"episodeUrl\": \"\(row.url)\", \(guid)\"positionSec\": 0, "
                + "\"durationSec\": 600, \"updatedAt\": \"\(row.updatedAt)\", \"hidden\": \(row.hidden)\(row.extra)}"
        }
        return Data("{\"states\": [\(states.joined(separator: ","))], \"timestamp\": \"\(timestamp)\", \"hasMore\": \(hasMore)}".utf8)
    }

    /// The `since` of every `/playback/recent` request, in order (`nil`: none was sent).
    private func recentSinces() -> [String?] {
        ScriptedURLProtocol.requestURLs.filter { $0.path.contains("/playback/recent") }.map {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "since" })?.value
        }
    }

    /// Episodes of one subscribed show, each at `rereadUrl(guid)`; `withoutAudio` ones have no audio address.
    @discardableResult
    private func insertRereadEpisodes(_ guids: [String], withoutAudio: Set<String> = [], feed: String = rereadFeed) throws -> [String: Episode] {
        let podcast = Podcast(url: feed, title: "Reread Show")
        context.insert(podcast)
        var byGuid: [String: Episode] = [:]
        for guid in guids {
            let episode = Episode(guid: guid, title: guid, audioUrl: withoutAudio.contains(guid) ? nil : Self.rereadUrl(guid),
                                  pubDate: Date(), durationSeconds: 600, podcast: podcast)
            context.insert(episode)
            byGuid[guid] = episode
        }
        try context.save()
        manager.associateWithCurrentProfile(url: feed)
        manager.loadSubscriptions()
        return byGuid
    }

    /// Hidden here as the result of an earlier sync: no push owed, no local write recorded.
    private func seedHidden(_ guids: [String]) {
        XCTAssertTrue(manager.episodeActionSync.applyHiddenChanges(guids.map { HiddenStateChange(guid: $0, hidden: true) },
                                                                   origin: .serverDelta))
    }

    /// One sync's re-read step: planned as `sync()` plans it, then run.
    private func runHiddenReread(_ orchestrator: ProSyncOrchestrator, binding: String? = nil) async {
        let plan = manager.episodeActionSync.planHiddenReread(binding: binding ?? rereadBinding)
        await orchestrator.rereadHiddenFlagsOnce(plan: plan, podcastManager: manager, playerManager: playerManager, logLabel: "test")
    }

    /// The core: a profile that has synced before and has no done flag takes the server's `hidden` for every episode it
    /// disagrees on, in both directions, and a row a hide created (no guid, keyed by its URL) is matched to its episode.
    /// The walk sends nothing at all but its own reads, even with a star, a hide and an un-complete owed (the cycle's own
    /// window apply drains those; a re-sent hide would bump the row's `updated_at` and resurface it on every device). It
    /// writes nothing but hidden flags: the delta cursor, positions, played state and stars stay as they were. Then the
    /// flag is set, and no later sync reads the account whole again.
    func test_hiddenReread_takesTheServersValueBothWays_sendsAndWritesNothingElse_andRunsOnce() async throws {
        let episodes = try insertRereadEpisodes(["shown-here", "hidden-here", "url-keyed", "agrees", "owes"])
        let sync = manager.episodeActionSync!
        seedHidden(["hidden-here"])
        let (_, orchestrator) = await wireUpForHiddenReread()
        // A non-empty outbox: none of it is the walk's to send.
        sync.recordPendingFavoritePush(guid: "owes", episodeUrl: Self.rereadUrl("owes"), podcastUrl: Self.rereadFeed, favorited: true)
        sync.recordPendingHiddenPush(guid: "owes", episodeUrl: Self.rereadUrl("owes"), podcastUrl: Self.rereadFeed, hidden: true)
        sync.recordPendingUncomplete(guid: "owes", .init(podcastUrl: Self.rereadFeed, episodeUrl: Self.rereadUrl("owes"), stamp: Date(),
                                                         restoredPosition: nil, restoredTotal: nil, restoredTimestamp: nil))
        defer {
            UserDefaults.standard.removeObject(forKey: "pendingUncompletes_\(testProfileId)")
            UserDefaults.standard.removeObject(forKey: "pendingFavoritePushes_\(testProfileId)")
        }
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [Self.rereadPage([
            RereadRow(guid: "shown-here", url: Self.rereadUrl("shown-here"), hidden: true,
                      extra: ", \"favorited\": true, \"completed\": true, \"version\": 9"),
            Self.rereadRow("hidden-here", hidden: false),
            RereadRow(guid: nil, url: Self.rereadUrl("url-keyed"), hidden: true),
            Self.rereadRow("agrees", hidden: false),
        ], timestamp: "2026-08-02T03:00:00.000001Z", hasMore: false)]]

        await runHiddenReread(orchestrator)

        XCTAssertTrue(sync.isHidden(guid: "shown-here"), "the server says hidden: hidden here")
        XCTAssertFalse(sync.isHidden(guid: "hidden-here"), "the server says not hidden: shown here")
        XCTAssertTrue(sync.isHidden(guid: "url-keyed"), "a guid-less row is matched by its URL and hides the episode under its own guid")
        XCTAssertFalse(sync.isHidden(guid: Self.rereadUrl("url-keyed")), "never banked under the raw URL")
        XCTAssertFalse(sync.isHidden(guid: "agrees"))
        XCTAssertTrue(rereadDone, "a complete walk sets the flag")
        XCTAssertNil(rereadResume, "and leaves no resume point")
        XCTAssertEqual(recentSinces(), [nil], "one read of the whole account")
        XCTAssertEqual(ScriptedURLProtocol.requestPaths.filter { !$0.contains("/playback/recent") }, [],
                       "the walk sends nothing, whatever is owed: \(ScriptedURLProtocol.requestPaths)")
        XCTAssertEqual(Array(sync.pendingHiddenPushes().keys), ["owes"], "what is owed stays owed for the cycle's own drain")
        XCTAssertEqual(UserDefaults.standard.string(forKey: deltaCursorKey), Self.storedDeltaCursor, "the delta cursor is not the re-read's")
        XCTAssertFalse(sync.hasPendingCursorToken, "no window is left pending for the normal pull to commit")
        XCTAssertTrue(sync.lastPulledWindow.hidden.isEmpty, "the normal pull's slots are not the re-read's")
        XCTAssertNil(sync.actionMap["shown-here"], "no position is taken from the rows")
        XCTAssertEqual(episodes["shown-here"]?.isPlayed, false, "no completion is taken from the rows")
        XCTAssertFalse(sync.favoriteEpisodeGuids.contains("shown-here"), "no star is taken from the rows")
        XCTAssertNil(playerManager.playbackBaselines.baseline(for: Self.rereadUrl("shown-here")), "no baseline is seeded")

        ScriptedURLProtocol.requestCountReset()
        await runHiddenReread(orchestrator)

        XCTAssertNil(sync.planHiddenReread(binding: rereadBinding), "a done profile plans no re-read")
        XCTAssertEqual(ScriptedURLProtocol.requestPaths, [], "and a later sync reads nothing")
    }

    /// An episode with a hide or unhide still owed keeps its local value, however its row is matched to the pending push:
    /// by the row's own guid, by the URL the push sent (the key the server stores the row under), or by the episode the row
    /// resolves to when the push went out under another URL than the row's.
    func test_hiddenReread_leavesAnEpisodeWithAPushStillOwed() async throws {
        try insertRereadEpisodes(["owed-by-guid", "owed-by-wire-url", "owed-by-resolved-guid", "owed-unhide"])
        let sync = manager.episodeActionSync!
        seedHidden(["owed-by-guid", "owed-by-wire-url", "owed-by-resolved-guid"])
        let (_, orchestrator) = await wireUpForHiddenReread()
        sync.recordPendingHiddenPush(guid: "owed-by-guid", episodeUrl: "https://wire.example.com/a.mp3", podcastUrl: Self.rereadFeed, hidden: true)
        sync.recordPendingHiddenPush(guid: "pending-under-another-key", episodeUrl: Self.rereadUrl("owed-by-wire-url"),
                                     podcastUrl: Self.rereadFeed, hidden: true)
        sync.recordPendingHiddenPush(guid: "owed-by-resolved-guid", episodeUrl: "https://wire.example.com/c.mp3", podcastUrl: Self.rereadFeed, hidden: true)
        sync.recordPendingHiddenPush(guid: "owed-unhide", episodeUrl: Self.rereadUrl("owed-unhide"), podcastUrl: Self.rereadFeed, hidden: false)
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [Self.rereadPage([
            Self.rereadRow("owed-by-guid", hidden: false),
            RereadRow(guid: nil, url: Self.rereadUrl("owed-by-wire-url"), hidden: false),
            RereadRow(guid: nil, url: Self.rereadUrl("owed-by-resolved-guid"), hidden: false),
            Self.rereadRow("owed-unhide", hidden: true),
        ], timestamp: "2026-08-02T03:00:00.000001Z", hasMore: false)]]

        await runHiddenReread(orchestrator)

        XCTAssertTrue(sync.isHidden(guid: "owed-by-guid"), "matched by the row's guid")
        XCTAssertTrue(sync.isHidden(guid: "owed-by-wire-url"), "matched by the URL the push sent")
        XCTAssertTrue(sync.isHidden(guid: "owed-by-resolved-guid"), "matched by the episode the row resolves to")
        XCTAssertFalse(sync.isHidden(guid: "owed-unhide"), "an owed unhide is not re-hidden")
        XCTAssertEqual(sync.pendingHiddenPushes().count, 4, "every push stays owed")
        XCTAssertEqual(ScriptedURLProtocol.requestPaths.filter { !$0.contains("/playback/recent") }, [], "and the walk sends none of them")
        XCTAssertTrue(rereadDone)
    }

    /// A hide or unhide of an episode with no pushable address could never be sent, so the local flag is the only record
    /// of it. Its row is left alone in both directions: the server's `false` does not clear the hide, and the server's
    /// `true` does not re-hide an episode unhidden here.
    func test_hiddenReread_leavesAnEpisodeWhoseHideCouldNeverBeSent_bothWays() async throws {
        try insertRereadEpisodes(["no-audio-hidden", "no-audio-shown"], withoutAudio: ["no-audio-hidden", "no-audio-shown"])
        let sync = manager.episodeActionSync!
        seedHidden(["no-audio-hidden"])
        let (_, orchestrator) = await wireUpForHiddenReread()
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [Self.rereadPage([
            Self.rereadRow("no-audio-hidden", hidden: false),
            Self.rereadRow("no-audio-shown", hidden: true),
        ], timestamp: "2026-08-02T03:00:00.000001Z", hasMore: false)]]

        await runHiddenReread(orchestrator)

        XCTAssertTrue(sync.isHidden(guid: "no-audio-hidden"), "a hide that could never be pushed is not cleared by the server's false")
        XCTAssertFalse(sync.isHidden(guid: "no-audio-shown"), "an unhide that could never be pushed is not undone by the server's true")
        XCTAssertTrue(rereadDone)
    }

    /// The server keys a row by `(user, episode_url)`, so one episode can have two rows in one page: an older one under a
    /// previous URL that carries the guid, and a newer one a hide created under the current URL. A page is in `updated_at`
    /// order, so the last row for an episode is the one that stands; the older row must neither be applied nor make the
    /// newer one look like agreement.
    func test_hiddenReread_twoRowsForOneEpisode_theNewerRowStands() async throws {
        try insertRereadEpisodes(["stays-hidden", "stays-shown", "becomes-hidden", "becomes-shown"])
        let sync = manager.episodeActionSync!
        seedHidden(["stays-hidden", "becomes-shown"])
        let (_, orchestrator) = await wireUpForHiddenReread()
        func pair(_ guid: String, older: Bool, newer: Bool) -> [RereadRow] {
            [RereadRow(guid: guid, url: "https://old-cdn.example.com/\(guid).mp3", hidden: older, updatedAt: "2026-06-01T00:00:00.000001Z"),
             RereadRow(guid: nil, url: Self.rereadUrl(guid), hidden: newer, updatedAt: "2026-07-01T00:00:00.000001Z")]
        }
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [Self.rereadPage(
            pair("stays-hidden", older: false, newer: true) + pair("stays-shown", older: true, newer: false)
                + pair("becomes-hidden", older: false, newer: true) + pair("becomes-shown", older: true, newer: false),
            timestamp: "2026-08-02T03:00:00.000001Z", hasMore: false)]]

        await runHiddenReread(orchestrator)

        XCTAssertTrue(sync.isHidden(guid: "stays-hidden"), "the older row's false must not unhide an episode the newer row hides")
        XCTAssertFalse(sync.isHidden(guid: "stays-shown"), "the older row's true must not hide an episode the newer row shows")
        XCTAssertTrue(sync.isHidden(guid: "becomes-hidden"), "the newer row is the one applied")
        XCTAssertFalse(sync.isHidden(guid: "becomes-shown"), "the newer row is the one applied")
        XCTAssertTrue(rereadDone)
    }

    /// The normal delta resolves a row whose key differs from an episode's guid only in letter case (its last rung; common
    /// where a feed uses the enclosure URL as the guid and the row is guid-less). The re-read must resolve no less: if it
    /// missed that row while an older row for the same episode resolved exactly, the older row would stand, and its `false`
    /// would un-hide an episode that is hidden on the server and here. In one page the newer row is the one compared; across
    /// pages the newer row is applied when its page comes.
    func test_hiddenReread_resolvesARowThatDiffersOnlyInCase_soAnOlderRowDoesNotWin() async throws {
        for acrossPages in [false, true] {
            let label = acrossPages ? "[across pages]" : "[one page]"
            let guid = "https://CDN.example.com/Show/Ep-\(acrossPages).MP3"   // the feed's guid is its enclosure URL, in the feed's casing
            let feed = "https://reread.example.com/case-\(acrossPages).xml"
            try insertRereadEpisodes([guid], feed: feed)
            let sync = manager.episodeActionSync!
            let (_, orchestrator) = await wireUpForHiddenReread()
            clearHiddenRereadState()
            seedHidden([guid])
            let newerKey = guid.lowercased()
            XCTAssertEqual(sync.episodesForSideChannelKeys([newerKey])[newerKey]?.guid, guid,
                           "\(label) precondition: the normal delta resolves the newer row's key, by case-folded guid")
            let scansBefore = sync.caseFoldedGuidLookupCount
            let older = RereadRow(guid: guid, url: "https://old-cdn.example.com/ep-\(acrossPages).mp3", hidden: false, updatedAt: "2026-06-01T00:00:00.000001Z")
            let newer = RereadRow(guid: nil, url: newerKey, hidden: true, updatedAt: "2026-07-01T00:00:00.000001Z")
            ScriptedURLProtocol.bodiesByPath = ["/playback/recent": acrossPages
                ? [Self.rereadPage([older], timestamp: "2026-08-02T03:00:00.000001Z", hasMore: true),
                   Self.rereadPage([newer], timestamp: "2026-08-02T04:00:00.000002Z", hasMore: false)]
                : [Self.rereadPage([older, newer], timestamp: "2026-08-02T03:00:00.000001Z", hasMore: false)]]

            await runHiddenReread(orchestrator)

            XCTAssertTrue(sync.isHidden(guid: guid), "\(label) hidden on the server and here: the older row's false must not stand")
            XCTAssertFalse(sync.isHidden(guid: newerKey), "\(label) never banked under the row's raw key")
            XCTAssertEqual(sync.caseFoldedGuidLookupCount, scansBefore, "\(label) matched from the walk's map, with no per-key scan")
            XCTAssertTrue(rereadDone, label)
        }
    }

    /// Most rows of an account are for episodes this library does not hold (an unsubscribed show, an episode gone from
    /// its feed). The walk resolves in batches only, by exact guid and exact audio URL: the per-key case-folded scan the
    /// normal apply falls back to would run once per such row on the main actor, for up to 20 pages a sync. A row that
    /// does not resolve is left alone, which only means no repair for that episode.
    func test_hiddenReread_resolvesInBatchesOnly_andLeavesARowItCannotResolve() async throws {
        try insertRereadEpisodes(["resolves"])
        let sync = manager.episodeActionSync!
        let (_, orchestrator) = await wireUpForHiddenReread()
        let strangers = (0..<300).map { "not-in-this-library-\($0)" }
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [Self.rereadPage(
            strangers.map { RereadRow(guid: $0, url: "https://elsewhere.example.com/\($0).mp3", hidden: true) }
                + [Self.rereadRow("resolves", hidden: true)],
            timestamp: "2026-08-02T03:00:00.000001Z", hasMore: false)]]
        let scansBefore = sync.caseFoldedGuidLookupCount
        let buildsBefore = sync.hiddenRereadCaseFoldBuildCount

        await runHiddenReread(orchestrator)

        XCTAssertEqual(sync.caseFoldedGuidLookupCount, scansBefore, "no per-key case-folded scan for a row that does not resolve")
        XCTAssertEqual(sync.hiddenRereadCaseFoldBuildCount, buildsBefore + 1,
                       "the rows that missed both exact lookups are matched by case-folded guid from one map, built once for the walk")
        XCTAssertTrue(sync.isHidden(guid: "resolves"))
        XCTAssertEqual(strangers.filter(sync.isHidden(guid:)).count, 0, "a row for an episode this library does not hold is left alone")
        XCTAssertTrue(rereadDone)
    }

    /// A hide or unhide made here while a page was on the wire is pushed and acknowledged outside the outbox, so it is no
    /// longer owed when the page lands, and the page was read before it. The same goes for a push that was owed when the
    /// page was requested and acknowledged since. The page's value for such an episode is stale in either direction and is
    /// skipped; the rest of the page applies and the walk completes.
    func test_hiddenReread_skipsAnEpisodeWrittenHere_whileItsPageWasOnTheWire() async throws {
        try insertRereadEpisodes(["hidden-meanwhile", "unhidden-meanwhile", "untouched", "hide-acked-meanwhile", "unhide-acked-meanwhile"])
        let sync = manager.episodeActionSync!
        seedHidden(["unhidden-meanwhile", "hide-acked-meanwhile"])
        let (_, orchestrator) = await wireUpForHiddenReread()
        // Tapped before the walk, their own pushes still on the wire when the page is requested.
        sync.recordPendingHiddenPush(guid: "hide-acked-meanwhile", episodeUrl: Self.rereadUrl("hide-acked-meanwhile"),
                                     podcastUrl: Self.rereadFeed, hidden: true)
        sync.recordPendingHiddenPush(guid: "unhide-acked-meanwhile", episodeUrl: Self.rereadUrl("unhide-acked-meanwhile"),
                                     podcastUrl: Self.rereadFeed, hidden: false)
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [Self.rereadPage([
            Self.rereadRow("hidden-meanwhile", hidden: false),
            Self.rereadRow("unhidden-meanwhile", hidden: true),
            Self.rereadRow("untouched", hidden: true),
            Self.rereadRow("hide-acked-meanwhile", hidden: false),
            Self.rereadRow("unhide-acked-meanwhile", hidden: true),
        ], timestamp: "2026-08-02T03:00:00.000001Z", hasMore: false)]]
        ScriptedURLProtocol.heldPathFragments = ["/playback/recent"]

        let walk = Task { await runHiddenReread(orchestrator) }
        await waitUntil("the page request to be on the wire") { ScriptedURLProtocol.heldCount > 0 }
        // The listener's taps, already pushed and acknowledged: applied here, nothing left pending.
        sync.applyHiddenChanges([HiddenStateChange(guid: "hidden-meanwhile", hidden: true),
                                 HiddenStateChange(guid: "unhidden-meanwhile", hidden: false)], origin: .localUserAction)
        // The pushes that were owed when the page was requested are acknowledged while it is on the wire.
        sync.clearPendingHiddenPushes(guids: ["hide-acked-meanwhile", "unhide-acked-meanwhile"])
        XCTAssertTrue(sync.pendingHiddenPushes().isEmpty, "precondition: nothing is owed when the page lands")
        ScriptedURLProtocol.releaseHeld()
        await walk.value

        XCTAssertTrue(sync.isHidden(guid: "hide-acked-meanwhile"),
                      "a hide owed when the page was requested and acknowledged since: the page predates it, so its false is stale")
        XCTAssertFalse(sync.isHidden(guid: "unhide-acked-meanwhile"),
                       "an unhide owed when the page was requested and acknowledged since: the page's true is stale")
        XCTAssertTrue(sync.isHidden(guid: "hidden-meanwhile"), "a stale false must not revert a hide made after the page was requested")
        XCTAssertFalse(sync.isHidden(guid: "unhidden-meanwhile"), "a stale true must not re-hide an episode unhidden after the page was requested")
        XCTAssertTrue(sync.isHidden(guid: "untouched"), "the rest of the page applies")
        XCTAssertTrue(rereadDone)
    }

    /// Every page is applied, each read from the `timestamp` the page before it returned, verbatim. A walk that is
    /// cancelled, or whose binding changes, applies nothing further, sets no flag, and leaves the resume point at the
    /// last page it still owned after applying it; the next sync resumes there (reading the page it stopped in again)
    /// and finishes.
    func test_hiddenReread_pagesToTheEnd_andAStoppedWalkResumesFromItsLastWholePage() async throws {
        let first = "2026-08-02T03:00:00.000001+02:00", second = "2026-08-02T04:00:00.000002Z"
        enum Stop: String, CaseIterable { case none, cancelled, rebound }
        for stop in Stop.allCases {
            let label = "[\(stop.rawValue)]"
            let (proClient, orchestrator) = await wireUpForHiddenReread()
            let sync = manager.episodeActionSync!
            clearHiddenRereadState()
            let guids = (1...3).map { "paged-\(stop.rawValue)-\($0)" }
            try insertRereadEpisodes(guids, feed: "https://reread.example.com/paged-\(stop.rawValue).xml")
            ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [
                Self.rereadPage([Self.rereadRow(guids[0], hidden: true)], timestamp: first, hasMore: true),
                Self.rereadPage([Self.rereadRow(guids[1], hidden: true)], timestamp: second, hasMore: true),
                Self.rereadPage([Self.rereadRow(guids[2], hidden: true)], timestamp: "2026-08-02T05:00:00.000003Z", hasMore: false),
            ]]
            var walk: Task<Void, Never>?
            var applies = 0
            sync.onHiddenChanged = { [playerManager] in
                applies += 1
                guard applies == 2 else { return }   // inside page 2's apply: page 1 is whole and recorded, page 2 is not
                switch stop {
                case .none: break
                case .cancelled: walk?.cancel()
                case .rebound: playerManager?.setSyncClient(ProOrchestratorSpy(), deviceId: "other-device")
                }
            }
            walk = Task { await runHiddenReread(orchestrator) }
            await walk?.value
            sync.onHiddenChanged = nil

            if stop == .none {
                XCTAssertEqual(recentSinces(), [nil, first, second], "\(label) each page is read from the one before it, verbatim")
                XCTAssertEqual(guids.map(sync.isHidden(guid:)), [true, true, true], "\(label) every page is applied")
                XCTAssertTrue(rereadDone, label)
                XCTAssertNil(rereadResume, label)
                continue
            }
            XCTAssertEqual(guids.map(sync.isHidden(guid:)), [true, true, false], "\(label) nothing after the stop is applied")
            XCTAssertFalse(rereadDone, "\(label) a walk cut short sets no flag")
            XCTAssertEqual(rereadResume, first, "\(label) the resume point is the last page the walk still owned once it had applied it")

            // The next sync, owning the binding again.
            await drainWireUpPlaybackSync()
            playerManager.setSyncClient(proClient, deviceId: "test-device")
            await drainWireUpPlaybackSync()
            ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [
                Self.rereadPage([Self.rereadRow(guids[1], hidden: true)], timestamp: second, hasMore: true),
                Self.rereadPage([Self.rereadRow(guids[2], hidden: true)], timestamp: "2026-08-02T05:00:00.000003Z", hasMore: false),
            ]]
            ScriptedURLProtocol.requestCountReset()
            await runHiddenReread(orchestrator)

            XCTAssertEqual(recentSinces(), [first, second], "\(label) the next sync resumes, it does not start over")
            XCTAssertEqual(guids.map(sync.isHidden(guid:)), [true, true, true], label)
            XCTAssertTrue(rereadDone, label)
            XCTAssertNil(rereadResume, label)
        }
    }

    /// A page that fails (a 429, with its Retry-After; a server error) ends the walk with no flag and the resume point at
    /// the last page applied in full. While the Retry-After runs the next sync asks for nothing; after it, the walk
    /// resumes and finishes.
    func test_hiddenReread_aFailedPage_setsNoFlag_andTheWalkResumes() async throws {
        let first = "2026-08-02T03:00:00.000001Z"
        for status in [429, 500] {
            let label = "[\(status)]"
            let (_, orchestrator) = await wireUpForHiddenReread()
            let sync = manager.episodeActionSync!
            manager.syncBackoff.clear()
            clearHiddenRereadState()
            let guids = ["failed-\(status)-1", "failed-\(status)-2"]
            try insertRereadEpisodes(guids, feed: "https://reread.example.com/failed-\(status).xml")
            ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [
                Self.rereadPage([Self.rereadRow(guids[0], hidden: true)], timestamp: first, hasMore: true),
                Self.rereadPage([Self.rereadRow(guids[1], hidden: true)], timestamp: "2026-08-02T04:00:00.000002Z", hasMore: false),
            ]]
            ScriptedURLProtocol.statusCodesByPath = ["/playback/recent": [200, status]]

            await runHiddenReread(orchestrator)

            XCTAssertEqual(recentSinces(), [nil, first], label)
            XCTAssertEqual(guids.map(sync.isHidden(guid:)), [true, false], label)
            XCTAssertFalse(rereadDone, "\(label) a failed page sets no flag")
            XCTAssertEqual(rereadResume, first, "\(label) the resume point stays at the last page applied in full")

            if status == 429 {
                XCTAssertTrue(manager.syncBackoff.isBlocked(), "precondition: the 429 set its pause")
                ScriptedURLProtocol.requestCountReset()
                await runHiddenReread(orchestrator)
                XCTAssertEqual(ScriptedURLProtocol.requestPaths, [], "no request while the Retry-After runs")
                XCTAssertFalse(rereadDone, label)
                manager.syncBackoff.clear()
            }
            ScriptedURLProtocol.requestCountReset()
            await runHiddenReread(orchestrator)

            XCTAssertEqual(recentSinces(), [first], "\(label) the walk resumes from the page it stopped before")
            XCTAssertEqual(guids.map(sync.isHidden(guid:)), [true, true], label)
            XCTAssertTrue(rereadDone, label)
        }
    }

    /// A chunk that is not saved (the store is unhealthy) ends the walk like any other failure: no flag, and the resume
    /// point stays at the page before, so the page is read again.
    func test_hiddenReread_aChunkThatIsNotSaved_setsNoFlag_andKeepsTheResumePointAtThePageBefore() async throws {
        let store = RereadStoreHealth()
        manager = PodcastManager(modelContext: context, storeURLProvider: { nil }, storeHealthCheck: { store.healthy })
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        try insertRereadEpisodes(["saved", "not-saved"])
        let sync = manager.episodeActionSync!
        let (_, orchestrator) = await wireUpForHiddenReread()
        let first = "2026-08-02T03:00:00.000001Z"
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [
            Self.rereadPage([Self.rereadRow("saved", hidden: true)], timestamp: first, hasMore: true),
            Self.rereadPage([Self.rereadRow("not-saved", hidden: true)], timestamp: "2026-08-02T04:00:00.000002Z", hasMore: false),
        ]]
        sync.onHiddenChanged = { store.healthy = false }   // after page 1's save
        defer { sync.onHiddenChanged = nil }

        await runHiddenReread(orchestrator)

        XCTAssertEqual(recentSinces(), [nil, first], "precondition: page 2 was read")
        XCTAssertFalse(rereadDone, "a chunk that was not saved sets no flag")
        XCTAssertEqual(rereadResume, first, "the resume point stays at the page before")
    }

    /// A page whose episodes could not be looked up (the store threw) is not a page of episodes this library does not
    /// hold. The walk stops for this sync without recording the page, so no flag is set over rows nobody compared, and the
    /// next sync reads the page again.
    func test_hiddenReread_aPageWhoseLookupFails_setsNoFlag_andIsReadAgain() async throws {
        try insertRereadEpisodes(["looked-up", "lookup-failed"])
        let sync = manager.episodeActionSync!
        let (_, orchestrator) = await wireUpForHiddenReread()
        let first = "2026-08-02T03:00:00.000001Z"
        let lastPage = Self.rereadPage([Self.rereadRow("lookup-failed", hidden: true)], timestamp: "2026-08-02T04:00:00.000002Z", hasMore: false)
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [
            Self.rereadPage([Self.rereadRow("looked-up", hidden: true)], timestamp: first, hasMore: true), lastPage,
        ]]
        sync.onHiddenChanged = { sync.failsBatchedEpisodeFetchesForTesting = true }   // after page 1's apply
        defer { sync.onHiddenChanged = nil; sync.failsBatchedEpisodeFetchesForTesting = false }

        await runHiddenReread(orchestrator)

        XCTAssertEqual(recentSinces(), [nil, first], "precondition: page 2 was read")
        XCTAssertTrue(sync.isHidden(guid: "looked-up"))
        XCTAssertFalse(rereadDone, "a page nobody could compare sets no flag")
        XCTAssertEqual(rereadResume, first, "the resume point stays at the page before")

        sync.onHiddenChanged = nil
        sync.failsBatchedEpisodeFetchesForTesting = false
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [lastPage]]
        ScriptedURLProtocol.requestCountReset()
        await runHiddenReread(orchestrator)

        XCTAssertEqual(recentSinces(), [first], "the next sync reads that page again")
        XCTAssertTrue(sync.isHidden(guid: "lookup-failed"))
        XCTAssertTrue(rereadDone)
    }

    /// One hide request stamps all its rows alike, and a page is extended over its last stamp's whole group, so a single
    /// page can be thousands of rows. It is applied in bounded chunks. The resume point is the page's `timestamp`, stored
    /// only once every chunk has applied: the server's `since` is exclusive, so a resume point set mid-page would skip the
    /// rest of the group for good. A walk interrupted mid-page re-reads that whole page.
    func test_hiddenReread_appliesALargeOneStampPageInChunks_andRereadsItWholeWhenInterruptedMidPage() async throws {
        let chunk = EpisodeActionSyncService.hiddenRereadChunkSize
        let guids = (0..<(chunk * 2 + 200)).map { "tie-\($0)" }
        try insertRereadEpisodes(guids + ["after-the-tie"])
        let (_, orchestrator) = await wireUpForHiddenReread()
        let sync = manager.episodeActionSync!
        let tiePage = Self.rereadPage(guids.map { Self.rereadRow($0, hidden: true) }, timestamp: "2026-07-01T00:00:00.000001Z", hasMore: true)
        let lastPage = Self.rereadPage([Self.rereadRow("after-the-tie", hidden: true)], timestamp: "2026-08-02T04:00:00.000002Z", hasMore: false)
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [tiePage]]
        var walk: Task<Void, Never>?
        var applies = 0
        sync.onHiddenChanged = {
            applies += 1
            if applies == 1 { walk?.cancel() }   // after the first chunk
        }
        walk = Task { await runHiddenReread(orchestrator) }
        await walk?.value

        XCTAssertEqual(applies, 1, "the walk stops at the chunk boundary")
        XCTAssertEqual(guids.filter(sync.isHidden(guid:)).count, chunk, "precondition: one chunk of the page was applied")
        XCTAssertNil(rereadResume, "a page interrupted mid-way is not a resume point")
        XCTAssertFalse(rereadDone)

        applies = 0
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [tiePage, lastPage]]
        ScriptedURLProtocol.requestCountReset()
        await runHiddenReread(orchestrator)
        sync.onHiddenChanged = nil

        XCTAssertEqual(recentSinces(), [nil, "2026-07-01T00:00:00.000001Z"], "the interrupted page is read again, whole")
        XCTAssertEqual(guids.filter(sync.isHidden(guid:)).count, guids.count, "every row of the group is applied")
        XCTAssertEqual(applies, 3, "two chunks still to change, then the last page; the chunk already applied writes nothing")
        XCTAssertTrue(sync.isHidden(guid: "after-the-tie"))
        XCTAssertTrue(rereadDone)
    }

    /// The walk is bounded per sync and never spins: it stops at the page budget with `hasMore` still true, and at a page
    /// whose `timestamp` did not move past the `since` it was read from. Neither sets the flag; the budget's resume point is
    /// the last page read.
    func test_hiddenReread_stopsAtThePageBudget_andAtACursorThatDoesNotAdvance() async throws {
        func token(_ page: Int) -> String { String(format: "2026-08-02T01:%02d:00.123456Z", page) }
        let budget = ProSyncOrchestrator.maxHiddenRereadPagesPerCycle
        try insertRereadEpisodes((1...(budget + 2)).map { "budget-\($0)" })
        var (_, orchestrator) = await wireUpForHiddenReread()
        ScriptedURLProtocol.bodiesByPath = ["/playback/recent": (1...(budget + 2)).map {
            Self.rereadPage([Self.rereadRow("budget-\($0)", hidden: true)], timestamp: token($0), hasMore: true)
        }]

        await runHiddenReread(orchestrator)

        XCTAssertEqual(recentSinces(), [nil] + (1..<budget).map { token($0) }, "one sync reads the page budget and no more")
        XCTAssertEqual(rereadResume, token(budget), "the next sync resumes after the last page read")
        XCTAssertFalse(rereadDone)

        (_, orchestrator) = await wireUpForHiddenReread()
        let stuck = token(budget)
        ScriptedURLProtocol.stickyBodiesByPath = ["/playback/recent": Self.rereadPage([], timestamp: stuck, hasMore: true)]

        await runHiddenReread(orchestrator)

        XCTAssertEqual(recentSinces(), [stuck], "a page that does not move the cursor is not asked for again in the same sync")
        XCTAssertEqual(rereadResume, stuck)
        XCTAssertFalse(rereadDone)
    }

    /// A profile with no stored delta cursor is already reading the account whole on its normal pull, and that read applies
    /// every row's `hidden`. It is marked done without a second read, so a profile created on this build never walks.
    func test_hiddenReread_aProfileWithNoStoredCursor_isMarkedDoneWithoutAWalk() async throws {
        let (_, orchestrator) = await wireUpForHiddenReread(storedCursor: nil)
        UserDefaults.standard.set("left-by-an-earlier-walk", forKey: rereadCursorKey)
        UserDefaults.standard.set(rereadBinding, forKey: rereadBindingKey)

        XCTAssertNil(manager.episodeActionSync.planHiddenReread(binding: rereadBinding))
        XCTAssertTrue(rereadDone)
        XCTAssertNil(rereadResume, "a resume point left behind goes with it")
        // The normal pull then commits a cursor; the profile stays done.
        UserDefaults.standard.set(Self.storedDeltaCursor, forKey: deltaCursorKey)
        await runHiddenReread(orchestrator)

        XCTAssertEqual(ScriptedURLProtocol.requestPaths, [], "no walk")
    }

    /// Editing a profile can point it at another account and keep its id, and nothing clears the re-read's keys then. The
    /// flag and the resume point belong to the account they were made under: under another binding (or with none recorded)
    /// both are dropped, and the walk starts again from the first row for the account the profile is bound to now.
    func test_hiddenReread_aProfileReboundToAnotherAccount_startsAgainFromTheFirstRow() async throws {
        try insertRereadEpisodes(["a-1", "a-2", "b-1"])
        let sync = manager.episodeActionSync!
        let first = "2026-08-02T03:00:00.000001Z"
        let rows: [(name: String, finishesUnderA: Bool, bindingRecorded: Bool)] = [
            ("a walk cut short under A", false, true), ("done under A", true, true), ("done, with no binding recorded", true, false),
        ]
        for row in rows {
            let label = "[\(row.name)]"
            let (_, orchestrator) = await wireUpForHiddenReread()
            clearHiddenRereadState()
            _ = sync.applyHiddenChanges(["a-1", "a-2", "b-1"].map { HiddenStateChange(guid: $0, hidden: false) }, origin: .serverDelta)
            ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [
                Self.rereadPage([Self.rereadRow("a-1", hidden: true)], timestamp: first, hasMore: true),
                row.finishesUnderA
                    ? Self.rereadPage([Self.rereadRow("a-2", hidden: true)], timestamp: "2026-08-02T04:00:00.000002Z", hasMore: false)
                    : Self.rereadPage([], timestamp: first, hasMore: true),   // stops: the cursor did not move
            ]]
            await runHiddenReread(orchestrator, binding: "binding-A")
            XCTAssertEqual(rereadDone, row.finishesUnderA, "\(label) precondition")
            XCTAssertEqual(rereadResume, row.finishesUnderA ? nil : first, "\(label) precondition")
            XCTAssertEqual(UserDefaults.standard.string(forKey: rereadBindingKey), "binding-A", "\(label) the binding is recorded beside the keys")
            if !row.bindingRecorded { UserDefaults.standard.removeObject(forKey: rereadBindingKey) }

            // The same binding plans the same thing.
            if row.bindingRecorded {
                XCTAssertEqual(sync.planHiddenReread(binding: "binding-A") == nil, row.finishesUnderA, "\(label) unchanged under the same binding")
                XCTAssertEqual(rereadResume, row.finishesUnderA ? nil : first, label)
            }

            ScriptedURLProtocol.bodiesByPath = ["/playback/recent": [
                Self.rereadPage([Self.rereadRow("b-1", hidden: true)], timestamp: "2026-09-01T00:00:00.000001Z", hasMore: false),
            ]]
            ScriptedURLProtocol.requestCountReset()
            await runHiddenReread(orchestrator, binding: "binding-B")

            XCTAssertEqual(recentSinces(), [nil], "\(label) the walk starts again from the first row")
            XCTAssertTrue(sync.isHidden(guid: "b-1"), "\(label) for the account the profile is bound to now")
            XCTAssertTrue(rereadDone, label)
            XCTAssertEqual(UserDefaults.standard.string(forKey: rereadBindingKey), "binding-B", label)
        }
    }

    /// Where it runs: reached through a FOREGROUND `sync()`, after the cycle's own pull and delta drain have applied their
    /// windows. It is planned under the active profile's account binding, and once done no later sync reads the account whole.
    func test_sync_runsTheHiddenRereadOnce_afterItsOwnPull_inTheForeground() async throws {
        let guid = "cycle-foreground"
        try insertRereadEpisodes([guid])
        let (_, orchestrator) = await wireUpForHiddenReread()
        let sync = manager.episodeActionSync!
        ScriptedURLProtocol.stickyBodiesByPath = ["/playback/recent": Self.rereadPage(
            [Self.rereadRow(guid, hidden: true)], timestamp: Self.storedDeltaCursor, hasMore: false)]

        _ = await orchestrator.sync(podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                                    settingsManager: settingsManager, conflictStrategy: .serverWins, isBackground: false)

        let recent = ScriptedURLProtocol.requestURLs.enumerated().filter { $0.element.path.contains("/playback/recent") }
        let whole = recent.filter { !($0.element.query ?? "").contains("since=") }.map(\.offset)
        XCTAssertEqual(whole.count, 1, "one read of the whole account — \(ScriptedURLProtocol.requestURLs)")
        let firstDelta = try XCTUnwrap(recent.first { ($0.element.query ?? "").contains("since=") }?.offset)
        XCTAssertGreaterThan(try XCTUnwrap(whole.first), firstDelta, "after the cycle's own pull")
        XCTAssertTrue(sync.isHidden(guid: guid))
        XCTAssertTrue(rereadDone)
        XCTAssertEqual(UserDefaults.standard.string(forKey: rereadBindingKey), rereadBinding, "planned under the profile's account binding")

        ScriptedURLProtocol.requestCountReset()
        _ = await orchestrator.sync(podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                                    settingsManager: settingsManager, conflictStrategy: .serverWins, isBackground: false)

        XCTAssertEqual(recentSinces().filter { $0 == nil }.count, 0, "the next sync reads no whole account")
    }

    /// A background sync never plans or walks the re-read. The walk resolves up to 20 pages of rows and may fault the
    /// whole library on the main actor, which a background refresh must not do, and a one-time repair gains nothing
    /// there. It leaves the flag, the resume point and the binding exactly as they were, whether the profile owes a walk,
    /// is part-way through one, or has no stored cursor; the next foreground sync does the work.
    func test_backgroundSync_neverPlansOrWalksTheHiddenReread_andTheNextForegroundSyncDoes() async throws {
        let guid = "cycle-background"
        try insertRereadEpisodes([guid])
        let resume = "2026-07-15T00:00:00.000001Z"
        let rows: [(name: String, storedCursor: String?, resume: String?)] = [
            ("owes a walk", Self.storedDeltaCursor, nil), ("part-way through a walk", Self.storedDeltaCursor, resume),
            ("no stored cursor", nil, nil),
        ]
        for row in rows {
            let label = "[\(row.name)]"
            let (_, orchestrator) = await wireUpForHiddenReread(storedCursor: row.storedCursor)
            let sync = manager.episodeActionSync!
            clearHiddenRereadState()
            if row.storedCursor == nil { UserDefaults.standard.removeObject(forKey: deltaCursorKey) }
            if let resume = row.resume {
                UserDefaults.standard.set(resume, forKey: rereadCursorKey)
                UserDefaults.standard.set(rereadBinding, forKey: rereadBindingKey)
            }
            _ = sync.applyHiddenChanges([HiddenStateChange(guid: guid, hidden: true)], origin: .serverDelta)
            // The server says not hidden. Only a walk would take it: the cycle's own window carries no row for the episode.
            ScriptedURLProtocol.stickyBodiesByPath = ["/playback/recent": Self.rereadPage([], timestamp: Self.storedDeltaCursor, hasMore: false)]

            _ = await orchestrator.sync(podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                                        settingsManager: settingsManager, conflictStrategy: .serverWins, isBackground: true)

            XCTAssertGreaterThan(ScriptedURLProtocol.requestCount(forPathContaining: "/playback/recent"), 0, "\(label) precondition: the cycle pulled")
            XCTAssertEqual(recentSinces().filter { $0 == nil }.count, row.storedCursor == nil ? 1 : 0,
                           "\(label) no read of the whole account beyond the cycle's own pull — \(recentSinces())")
            XCTAssertEqual(recentSinces().filter { $0 == resume }.count, 0, "\(label) and no resumed page")
            XCTAssertNil(UserDefaults.standard.object(forKey: rereadDoneKey), "\(label) the flag is untouched")
            XCTAssertEqual(rereadResume, row.resume, "\(label) the resume point is untouched")
            XCTAssertEqual(UserDefaults.standard.string(forKey: rereadBindingKey), row.resume == nil ? nil : rereadBinding, "\(label) the binding is untouched")
            XCTAssertTrue(sync.isHidden(guid: guid), "\(label) nothing was re-read")

            // The next foreground sync does the work.
            ScriptedURLProtocol.stickyBodiesByPath = ["/playback/recent": Self.rereadPage(
                [Self.rereadRow(guid, hidden: false)], timestamp: Self.storedDeltaCursor, hasMore: false)]
            ScriptedURLProtocol.requestCountReset()
            _ = await orchestrator.sync(podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                                        settingsManager: settingsManager, conflictStrategy: .serverWins, isBackground: false)

            XCTAssertTrue(rereadDone, "\(label) the next foreground sync finishes the re-read")
            XCTAssertFalse(sync.isHidden(guid: guid), label)
        }
    }

    /// `sync()` asks whether the profile owes a re-read BEFORE its normal pull, which commits a cursor. Asked after, a
    /// profile that started with none would look like one that had synced before and walk the account a second time.
    func test_sync_plansTheHiddenReread_beforeItsOwnPullCommitsACursor() async throws {
        let (_, orchestrator) = await wireUpForHiddenReread(storedCursor: nil)
        UserDefaults.standard.removeObject(forKey: deltaCursorKey)
        ScriptedURLProtocol.stickyBodiesByPath = ["/playback/recent": Self.rereadPage([], timestamp: Self.storedDeltaCursor, hasMore: false)]

        _ = await orchestrator.sync(podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                                    settingsManager: settingsManager, conflictStrategy: .serverWins, isBackground: false)

        XCTAssertEqual(UserDefaults.standard.string(forKey: deltaCursorKey), Self.storedDeltaCursor, "precondition: the pull committed a cursor")
        XCTAssertTrue(rereadDone, "a profile that started with no cursor is done")
        XCTAssertEqual(recentSinces().filter { $0 == nil }.count, 1, "the normal pull's full read is the only one — \(recentSinces())")
    }

    /// A profile that goes away takes its flag, resume point and binding with it: one recreated under the same id starts clean.
    func test_deleteProfileFiles_removesTheHiddenRereadKeys() {
        UserDefaults.standard.set(true, forKey: rereadDoneKey)
        UserDefaults.standard.set("2026-08-02T03:00:00.000001Z", forKey: rereadCursorKey)
        UserDefaults.standard.set("binding-A", forKey: rereadBindingKey)

        manager.episodeActionSync.deleteProfileFiles(forProfileId: testProfileId)

        XCTAssertNil(UserDefaults.standard.object(forKey: rereadDoneKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: rereadCursorKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: rereadBindingKey))
    }

    private func drainWireUpPlaybackSync() async {
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
    }

    // MARK: - Delta-cursor test fixtures

    private static let recentWindowBody = Data("""
    {
      "states": [
        {
          "podcastUrl": "https://feeds.example.com/show.xml",
          "episodeUrl": "https://cdn.example.com/ep1.mp3",
          "episodeGuid": "ep-completed-elsewhere",
          "positionSec": 2280,
          "durationSec": 2280,
          "updatedAt": "2026-08-02T00:59:00Z",
          "completed": true
        }
      ],
      "timestamp": "2026-08-02T01:00:00Z"
    }
    """.utf8)

    private static let syncPlaybackAckBody = Data(
        """
        {"count":1,"accepted":[],"conflicts":[]}
        """.utf8
    )

    /// Window P: another device hid an episode. A newer cursor than window O's.
    private static let playTimeHiddenWindowBody = Data("""
    {
      "states": [
        {
          "podcastUrl": "https://feeds.example.com/show.xml",
          "episodeUrl": "https://cdn.example.com/hidden.mp3",
          "episodeGuid": "ep-hidden-elsewhere",
          "positionSec": 0,
          "durationSec": 600,
          "updatedAt": "2026-08-02T02:59:00Z",
          "hidden": true
        }
      ],
      "timestamp": "2026-08-02T03:00:00Z"
    }
    """.utf8)

    /// A server predating the cursor: no `timestamp`.
    private static let tokenlessWindowBody = Data("""
    {"states": []}
    """.utf8)

    // MARK: - hasMore test fixtures

    private static let recentWindowBodyPage1HasMore = Data("""
    {
      "states": [
        {
          "podcastUrl": "https://feeds.example.com/show.xml",
          "episodeUrl": "https://cdn.example.com/page1.mp3",
          "episodeGuid": "ep-page-one",
          "positionSec": 100,
          "durationSec": 100,
          "updatedAt": "2026-08-02T00:59:00Z",
          "completed": true
        }
      ],
      "timestamp": "2026-08-02T01:00:00Z",
      "hasMore": true
    }
    """.utf8)

    private static let recentWindowBodyPage2NoMore = Data("""
    {
      "states": [
        {
          "podcastUrl": "https://feeds.example.com/show.xml",
          "episodeUrl": "https://cdn.example.com/page2.mp3",
          "episodeGuid": "ep-page-two",
          "positionSec": 200,
          "durationSec": 200,
          "updatedAt": "2026-08-02T01:59:00Z",
          "completed": true
        }
      ],
      "timestamp": "2026-08-02T02:00:00Z",
      "hasMore": false
    }
    """.utf8)

    private static func makeScriptedProClient() -> YourPodsProClient {
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [ScriptedURLProtocol.self]
        return YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: OrchestratorStubAuthProvider(),
            session: URLSession(configuration: sessionConfig)
        )
    }

    // MARK: - A show added while the add push is in flight

    /// Adds a show the way the importer does: pending add first, then the background persist.
    /// Main-actor isolated, like the class, so only the store call needs `await`.
    private static func addLikeTheImporter(_ url: String, to manager: PodcastManager, store: SyncStore) async {
        manager.addPendingSubscriptionAdd(url)
        _ = await store.persistNewPodcasts([NewPodcastPayload(url: url, parsed: ParsedPodcast(title: url),
                                                             episodes: [], sortOrder: 0)])
        manager.reconcileAfterBackgroundWrites()
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()
    }

    func test_pro_showAddedDuringTheAddPush_staysInTheLibrary() async {
        let spy = ProOrchestratorSpy()
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let a = "https://a.example.com/feed", b = "https://b.example.com/feed"
        let manager = self.manager!, store = self.manager.syncStore
        await Self.addLikeTheImporter(a, to: manager, store: store)
        await spy.setOnPush { await Self.addLikeTheImporter(b, to: manager, store: store) }

        _ = await ProSyncOrchestrator(client: spy).sync(
            podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
            settingsManager: settingsManager, conflictStrategy: .serverWins)

        XCTAssertTrue(manager.subscriptions.contains { $0.url == b }, "B was added mid-push; it is a local add, not a remote deletion")
        XCTAssertTrue(manager.pendingSubscriptionAdds().contains(b), "B goes up with the next sync")
    }

    // MARK: - A new show this device failed to store

    /// A full-list client names the show on every sync: the pending record and the list meet, and the show is fetched once
    /// by the subscription step. (The full-list rule itself and the dedupe against `delta.add` are pinned in
    /// `SubscriptionFetchRetryTests`; this one pins the Pro cycle's record and single fetch.)
    func test_pro_fullList_stillFetchesAFailedShowOnTheNextSync() async {
        let feeds = ScriptedFeedFetcher()
        manager = PodcastManager(modelContext: context, feedFetcher: feeds)
        manager.setProbeForSubscriptionStep(into: feeds)
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
        let spy = ProOrchestratorSpy()
        await spy.setReturnsFullSubscriptionList(true)
        let url = "https://retry-pro.example.com/feed"
        await spy.setSubscriptionDelta(add: [url], remove: [])
        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: spy)

        feeds.fail([url])
        _ = await orchestrator.sync(podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                                    settingsManager: settingsManager, conflictStrategy: .serverWins)
        XCTAssertFalse(manager.subscriptions.contains { $0.url == url }, "precondition: the first fetch failed")
        XCTAssertEqual(manager.pendingSubscriptionFetches(), [url])

        feeds.succeedEverywhere()
        let subscriptionStepFetchesBefore = feeds.subscriptionStepFetchCount(of: url)
        _ = await orchestrator.sync(podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                                    settingsManager: settingsManager, conflictStrategy: .serverWins)

        XCTAssertTrue(manager.subscriptions.contains { $0.url == url }, "the full list brings the show in")
        XCTAssertEqual(feeds.subscriptionStepFetchCount(of: url) - subscriptionStepFetchesBefore, 1,
                       "listed by the server and pending here, it is still fetched once")
        XCTAssertEqual(manager.pendingSubscriptionFetches(), [])
    }

    // MARK: - A pending add the server already lists

    /// A manager whose feed fetches answer at once with nothing, so the syncs below never reach the network.
    private func useAnOfflineFeedFetcher() {
        manager = PodcastManager(modelContext: context, feedFetcher: OrderLoggingFeedFetcher(log: OrderLog()))
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
        playerManager.podcastManager = manager
    }

    /// A pending add the server already lists is a confirmed follow. Step 5a leaves it out of the push (pending minus the
    /// server's list), so Step 5c has to clear it or nothing ever does. Left pending it blocks Step 5b's remote deletion
    /// for good, and once the server drops the show (a web unsubscribe) Step 5a pushes it straight back.
    /// - Step 5b: the later sync is a full pull whose list leaves the show out (`since` 0: this spy is a delta client).
    /// - Step 3: the later sync's delta names the show in `remove`.
    func test_pro_pendingAddTheServerAlreadyLists_isCleared_andNotRePushedAfterAWebUnsubscribe() async {
        useAnOfflineFeedFetcher()
        let rows: [(name: String, serverDropsViaRemove: Bool)] = [
            ("Step 5b, the full list leaves it out", false),
            ("Step 3, delta.remove names it", true),
        ]
        for (index, row) in rows.enumerated() {
            let url = "https://listed-\(index).example.com/feed", kept = "https://kept-\(index).example.com/feed"
            let spy = ProOrchestratorSpy()
            await spy.setSubscriptionDelta(add: [kept, url], remove: [])
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")
            let manager = self.manager!, store = self.manager.syncStore
            // A second show the server keeps listing: without it the library empties, and an emptied profile re-adopts the store.
            context.insert(Podcast(url: kept, title: "Kept"))
            try! context.save()
            manager.associateWithCurrentProfile(url: kept)
            await Self.addLikeTheImporter(url, to: manager, store: store)   // the show is local and its add is pending
            UserDefaults.standard.set(0, forKey: "lastSubscriptionSync_\(testProfileId)")

            // First sync: the server already lists the show.
            _ = await ProSyncOrchestrator(client: spy).sync(
                podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, conflictStrategy: .serverWins)

            let firstPush = await spy.pushedAdds
            XCTAssertTrue(firstPush.isEmpty, "[\(row.name)] precondition: the server has it, so there is nothing to send")
            XCTAssertTrue(manager.subscriptions.contains { $0.url == url }, "[\(row.name)] precondition: the show stays while the server lists it")
            XCTAssertFalse(manager.pendingSubscriptionAdds().contains(url),
                           "[\(row.name)] the server lists it, which confirms the add as surely as a 201: it leaves the pending set")

            // The listener unsubscribes in the web player; this device syncs next.
            await spy.setSubscriptionDelta(add: [kept], remove: row.serverDropsViaRemove ? [url] : [])
            if !row.serverDropsViaRemove { UserDefaults.standard.set(0, forKey: "lastSubscriptionSync_\(testProfileId)") }
            _ = await ProSyncOrchestrator(client: spy).sync(
                podcastManager: manager, playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, conflictStrategy: .serverWins)

            let pushed = await spy.pushedAdds
            XCTAssertTrue(pushed.isEmpty, "[\(row.name)] the web unsubscribe is not undone: the show is never pushed back")
            XCTAssertFalse(manager.subscriptions.contains { $0.url == url }, "[\(row.name)] the remote deletion applies here")
        }
    }
}

// MARK: - Delta-cursor test doubles

private final class OrchestratorStubAuthProvider: AuthProvider, @unchecked Sendable {
    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { "test@example.com" }
    func signIn(email: String, password: String) async throws -> String { "stub-token" }
    func createUser(email: String, password: String) async throws -> String { "stub-token" }
    func getValidToken() async throws -> String { "stub-token" }
    func signOut() async {}
}

/// A store health verdict a test can flip mid-run.
private final class RereadStoreHealth: @unchecked Sendable {
    var healthy = true
}

/// Serves a scripted sequence of response bodies, one per request in call order,
/// and runs `onRequest` synchronously before each response is delivered. Used to
/// land a cancellation precisely inside a specific network await.
private final class ScriptedURLProtocol: URLProtocol {
    nonisolated(unsafe) static var bodies: [Data] = []
    /// Fired synchronously inside `startLoading`, with the request's path.
    ///
    /// The path argument is load-bearing, not diagnostic. A callback that fires on ANY
    /// request cancels on whatever arrives next, and `/playback/recent` has more than one
    /// caller — so a test meaning "cancel during the outbox drain" could instead cancel
    /// during an unrelated pull, or fire before the task it cancels has been assigned.
    /// That made the cancellation depend on request ordering the test does not control.
    nonisolated(unsafe) static var onRequest: ((String) -> Void)?
    nonisolated(unsafe) private static var requestCount = 0

    /// Test-observable request count — how many times `startLoading` has fired
    /// since the last `reset()`.
    static var requestCountForTests: Int { requestCount }

    /// Status codes for the requests to a matching path, consumed in order; 200 once the queue is empty. A request answered
    /// with anything else gets an empty body (a 429 also a `Retry-After`) and consumes no seeded body.
    nonisolated(unsafe) static var statusCodesByPath: [String: [Int]] = [:]

    static func reset() {
        bodies = []
        bodiesByPath = [:]
        statusCodesByPath = [:]
        stickyBodiesByPath = [:]
        onRequest = nil
        requestCount = 0
        requestPaths = []
        requestURLs = []
        heldPathFragments = []
        held = []
    }

    /// Requests whose path contains one of these are parked, not answered, until
    /// `releaseHeld()`. Lets a test run other work while a request is on the wire.
    nonisolated(unsafe) static var heldPathFragments: Set<String> = []
    nonisolated(unsafe) private static var held: [(proto: ScriptedURLProtocol, thread: Thread)] = []
    static var heldCount: Int { held.count }

    /// Answers every parked request, each on the loading thread that received it.
    static func releaseHeld() {
        let parked = held
        held = []
        heldPathFragments = []
        for entry in parked {
            entry.proto.perform(#selector(deliverParked), on: entry.thread, with: nil, waitUntilDone: false)
        }
    }

    @objc private func deliverParked() { deliver() }

    /// Zero the request counter without disturbing seeded bodies — for tests that count
    /// requests and must not include the wire-up sync in that count.
    static func requestCountReset() { requestCount = 0; requestPaths = []; requestURLs = [] }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    /// Path-keyed bodies, consumed in order per key. When a request's path contains a
    /// key, it is served from that key's queue and the sequential `bodies` array is left
    /// alone.
    ///
    /// Sequential-index routing is not safe for any test that wires a `PlayerManager`:
    /// `setSyncClient` fires its own playback sync on every wire-up, against this same
    /// mocked session, so an unrelated background request consumes the index the test
    /// meant for its own pull. The symptom is a body arriving at the wrong caller — the
    /// window decodes empty while the cursor still lands, which reads exactly like the
    /// production bug these tests exist to catch. Keying by path makes a test immune to
    /// racing requests it does not control, rather than immune to the one we happened to
    /// find.
    nonisolated(unsafe) static var bodiesByPath: [String: [Data]] = [:]

    /// Bodies that answer EVERY request to a matching path and are never consumed.
    ///
    /// A consuming queue assumes the test controls how many requests reach a path. It does
    /// not: `/playback/recent` has more than one caller — the explicit pull, and the
    /// protocol's plain `getEpisodeActions` (`YourPodsProClient.swift:200`) reached from
    /// the wire-up sync — so a concurrent pull can take the one seeded window and leave the
    /// test's own pull an empty `{}`. That reads as "the pull produced no cursor", which is
    /// the exact failure the test exists to detect, so the false negative is
    /// indistinguishable from the real bug. Sticky bodies make the count irrelevant: these
    /// tests assert what the cursor DOES, not how many times it was fetched.
    nonisolated(unsafe) static var stickyBodiesByPath: [String: Data] = [:]

    /// Every path served since the last reset, in order. Lets a test assert on the
    /// requests IT caused rather than a global count the wire-up playback sync also bumps.
    nonisolated(unsafe) static var requestPaths: [String] = []

    /// Every URL served since the last reset, in order, query included (the `?since=` a pull sent).
    nonisolated(unsafe) static var requestURLs: [URL] = []

    static func requestCount(forPathContaining fragment: String) -> Int {
        requestPaths.filter { $0.contains(fragment) }.count
    }

    override func startLoading() {
        let index = Self.requestCount
        Self.requestCount += 1
        Self.requestPaths.append(request.url?.path ?? "")
        if let url = request.url { Self.requestURLs.append(url) }
        Self.onRequest?(request.url?.path ?? "")
        if let path = request.url?.path, Self.heldPathFragments.contains(where: { path.contains($0) }) {
            Self.held.append((self, Thread.current))
            return
        }
        deliver(index: index)
    }

    private func deliver(index: Int = Int.max) {
        if let path = request.url?.path,
           let key = Self.statusCodesByPath.keys.first(where: { path.contains($0) }),
           var queued = Self.statusCodesByPath[key], !queued.isEmpty {
            let status = queued.removeFirst()
            Self.statusCodesByPath[key] = queued
            if status != 200 {
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                               headerFields: status == 429 ? ["Retry-After": "30"] : [:])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data())
                client?.urlProtocolDidFinishLoading(self)
                return
            }
        }
        let body: Data
        if let path = request.url?.path,
           let key = Self.stickyBodiesByPath.keys.first(where: { path.contains($0) }),
           let sticky = Self.stickyBodiesByPath[key] {
            body = sticky
        } else if !Self.bodiesByPath.isEmpty,
           let path = request.url?.path,
           let key = Self.bodiesByPath.keys.first(where: { path.contains($0) }),
           var queued = Self.bodiesByPath[key], !queued.isEmpty {
            body = queued.removeFirst()
            Self.bodiesByPath[key] = queued
        } else {
            body = index < Self.bodies.count ? Self.bodies[index] : Data("{}".utf8)
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - Spy SyncClient for Pro Orchestrator Tests

/// This spy conforms to `SyncClient` and implements the protocol methods
/// including `patchProfileSettings` and `getProfileSettings`, so the
/// ProSyncOrchestrator's settings push/pull path is properly exercised.
actor ProOrchestratorSpy: SyncClient {
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { true }

    var syncQueueCalled = false
    var getQueueCalled = false
    var getEpisodeActionsCalled = false
    var lastGetEpisodeActionsSince: Int?
    var uploadEpisodeActionsCalled = false
    var pushSubscriptionsCalled = false
    var pullSubscriptionsCalled = false
    var patchProfileSettingsCalled = false
    var getProfileSettingsCalled = false
    var pushStatsEventsCalled = false
    var lastPatchProfilePayload: [String: AnyCodableValue]?
    private var profileSettingsResponse: ProProfileSettings?
    private var pullSubscriptionsError: Error?
    private var subscriptionDelta: (add: [String], remove: [String])?

    /// Makes `pullSubscriptionChanges` answer with this delta: a server removal, or the full list a first sync gets.
    func setSubscriptionDelta(add: [String], remove: [String]) {
        subscriptionDelta = (add, remove)
    }

    /// Makes this spy a full-list client, as `YourPodsProClient` is: every pull's `add` is the whole list.
    private var fullList = false
    func setReturnsFullSubscriptionList(_ value: Bool) { fullList = value }
    var returnsFullSubscriptionList: Bool { fullList }

    /// Ordered names of every client call, for step-ordering assertions.
    var callOrder: [String] = []

    /// Runs when the queue sync (`getQueue` / `syncQueue`) reaches this client: a point in the middle of every Pro cycle, before
    /// the done marks, where a test can change the world (the signed-in account) under a sync that has already started.
    private var onQueueCall: (@Sendable () -> Void)?
    func setOnQueueCall(_ hook: (@Sendable () -> Void)?) { onQueueCall = hook }

    /// The clips whose done mark reached this client (the `UltraAPI` extension below).
    private(set) var clipPlayedIds: [String] = []

    /// The votes that reached this client (the `UltraVoteAPI` extension below).
    private(set) var submittedVotes: [UltraVote] = []

    /// The saved-list routes that reached this client, by name (the `SavedListRecordingSpy` extension below). Each is in
    /// `callOrder` too.
    private(set) var listCalls: [String] = []

    /// Runs, with the call's name, when `getEpisodeActions`, `getCurrentPlayback` or a saved-list route reaches this client:
    /// a test's way to cancel the sync at a chosen point.
    private var onNamedCall: (@Sendable (String) async -> Void)?
    func setOnNamedCall(_ hook: (@Sendable (String) async -> Void)?) { onNamedCall = hook }

    func setProfileSettingsResponse(_ response: ProProfileSettings) {
        profileSettingsResponse = response
    }

    /// Makes every `pullSubscriptionChanges` throw `error` — the way a server answer reaches the orchestrator.
    func setPullSubscriptionsError(_ error: Error?) {
        pullSubscriptionsError = error
    }

    // MARK: - Global Profile Settings

    func patchProfileSettings(profileName: String, payload: [String: AnyCodableValue]) async throws {
        callOrder.append("patchProfileSettings")
        patchProfileSettingsCalled = true
        lastPatchProfilePayload = payload
    }

    func getProfileSettings(profileName: String) async throws -> ProProfileSettings? {
        callOrder.append("getProfileSettings")
        getProfileSettingsCalled = true
        if let profileSettingsError { throw profileSettingsError }
        return profileSettingsResponse
    }

    /// Makes every `getProfileSettings` throw `error`: a `402` is how the server answers this Pro-only read for a free account.
    private var profileSettingsError: Error?
    func setProfileSettingsError(_ error: Error?) { profileSettingsError = error }

    // MARK: - Per-Podcast Settings

    func pushPodcastSettingsBatch(
        profileName: String,
        items: [(podcastUrl: String, payload: [String: AnyCodableValue])]
    ) async throws {
        callOrder.append("pushPodcastSettingsBatch")
    }

    func pullPodcastSettings(profileName: String, since: Date?) async throws -> [ProPodcastSetting] {
        callOrder.append("pullPodcastSettings")
        return []
    }

    /// Every `since` the delta pull was sent, in call order. The orchestrator pulls through this method.
    private(set) var podcastSettingsSinceRequests: [String?] = []
    private var podcastSettingsPages: [PodcastSettingsPage] = []
    func setPodcastSettingsPages(_ pages: [PodcastSettingsPage]) { podcastSettingsPages = pages }

    /// Keeps the `"pullPodcastSettings"` label: it is the step the ordering tests look for, whichever method pulled.
    func pullPodcastSettingsPage(profileName: String, since: String?) async throws -> PodcastSettingsPage {
        callOrder.append("pullPodcastSettings")
        podcastSettingsSinceRequests.append(since)
        return podcastSettingsPages.isEmpty ? PodcastSettingsPage(settings: [], timestamp: nil) : podcastSettingsPages.removeFirst()
    }

    // MARK: - Playback

    /// What `getCurrentPlayback` answers: step 5b's read, which step 5e reconciles against. nil (no server state) unless set.
    private var currentPlaybackState: ProPlaybackState?
    func setCurrentPlayback(_ state: ProPlaybackState?) { currentPlaybackState = state }

    func getCurrentPlayback() async throws -> ProPlaybackState? {
        callOrder.append("getCurrentPlayback")
        await onNamedCall?("getCurrentPlayback")
        return currentPlaybackState
    }

    // MARK: - Queue

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        callOrder.append("syncQueue")
        syncQueueCalled = true
        onQueueCall?()
        return QueueSyncResult(items: items, droppedItems: [])
    }

    func getQueue() async throws -> [QueueSyncItem] {
        callOrder.append("getQueue")
        getQueueCalled = true
        onQueueCall?()
        return []
    }

    // MARK: - Subscriptions

    /// Every `favoriteEpisodes` batch, in call order. The protocol's default is a no-op and would swallow it.
    private(set) var favoriteBatches: [[ProFavoriteEpisodeRequest]] = []

    func favoriteEpisodes(_ episodes: [ProFavoriteEpisodeRequest]) async throws {
        callOrder.append("favoriteEpisodes")
        favoriteBatches.append(episodes)
    }

    /// Every `unfavoriteEpisodes` batch, in call order. The protocol's default would loop the singular call and swallow it.
    private(set) var unfavoriteBatches: [[String]] = []

    func unfavoriteEpisodes(_ episodeUrls: [String]) async throws {
        callOrder.append("unfavoriteEpisodes")
        unfavoriteBatches.append(episodeUrls)
    }

    /// Every non-empty `add` list pushed, in call order.
    private(set) var pushedAdds: [[String]] = []
    /// Runs inside `pushSubscriptions`, while the orchestrator awaits it: a test's way to act mid-push.
    private var onPush: (@Sendable () async -> Void)?
    func setOnPush(_ hook: (@Sendable () async -> Void)?) { onPush = hook }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] {
        callOrder.append("pushSubscriptions")
        pushSubscriptionsCalled = true
        if !add.isEmpty { pushedAdds.append(add) }
        await onPush?()
        return []
    }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        callOrder.append("pullSubscriptionChanges")
        pullSubscriptionsCalled = true
        if let pullSubscriptionsError { throw pullSubscriptionsError }
        return SubscriptionDelta(add: subscriptionDelta?.add ?? [], remove: subscriptionDelta?.remove ?? [],
                                 timestamp: Int(Date().timeIntervalSince1970))
    }

    // MARK: - Episode Actions

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        callOrder.append("uploadEpisodeActions")
        uploadEpisodeActionsCalled = true
        return []
    }

    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] {
        callOrder.append("getEpisodeActions")
        getEpisodeActionsCalled = true
        lastGetEpisodeActionsSince = since
        await onNamedCall?("getEpisodeActions")
        return []
    }

    /// Every `/playback/uncomplete` that reached this client. The protocol's default is a no-op and would swallow it. The
    /// signature must match the protocol requirement exactly, or the default binds instead.
    private(set) var uncompletes: [(url: String, stamp: Date?)] = []

    func uncompletePlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?, clientUpdatedAt: Date?) async throws {
        callOrder.append("uncompletePlayback")
        uncompletes.append((episodeUrl, clientUpdatedAt))
    }

    // MARK: - Playback push (Fix C observability)

    /// Records every now-playing/completed push so tests can assert a finished
    /// current item is NOT re-asserted as nowPlaying:true (resurrection).
    var syncPlaybackCalls: [(episodeUrl: String, positionSec: Double?, nowPlaying: Bool?, completed: Bool?, baseVersion: Int64?,
                             rowMetadata: PlaybackRowMetadata?)] = []

    func resetPlaybackObservations() {
        callOrder.removeAll()
        syncPlaybackCalls.removeAll()
        syncPlaybackStamps.removeAll()
    }

    // A playlist add (`POST /queue/add`) that can be held in flight.
    private var holdsQueueAdds = false
    private var parkedQueueAdds: [CheckedContinuation<Void, Never>] = []
    func holdQueueAdds() { holdsQueueAdds = true }
    func releaseQueueAdds() { holdsQueueAdds = false; parkedQueueAdds.forEach { $0.resume() }; parkedQueueAdds = [] }
    func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? {
        if holdsQueueAdds { await withCheckedContinuation { parkedQueueAdds.append($0) } }
        return nil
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
        callOrder.append("syncPlayback")
        syncPlaybackCalls.append((episodeUrl: episodeUrl, positionSec: positionSec, nowPlaying: nowPlaying,
                                  completed: completed, baseVersion: baseVersion, rowMetadata: metadata))
        syncPlaybackStamps.append(clientUpdatedAt)
        if let syncPlaybackError { throw syncPlaybackError }
        return nil
    }

    /// The `clientUpdatedAt` of each `syncPlayback` call, in call order.
    var syncPlaybackStamps: [Date?] = []
    /// When set, `syncPlayback` records the call and then throws this.
    private var syncPlaybackError: Error?
    func setSyncPlaybackError(_ error: Error?) { syncPlaybackError = error }
}

// MARK: - The spy as an Ultra client

/// The spy is also an `UltraAPI`, so a test can see whether a done mark reached the client the orchestrator holds.
/// `clipPlayed` records; the other nine methods are not scripted and throw.
extension ProOrchestratorSpy: UltraAPI {
    func clipPlayed(clipId: String, at: Date) async throws {
        callOrder.append("clipPlayed")
        clipPlayedIds.append(clipId)
    }
    func unlock(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer { throw UltraSpyUnusedCall() }
    func feedEpisodes(feedUrl: String) async throws -> UltraFeedEpisodes { throw UltraSpyUnusedCall() }
    func episode(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer? { throw UltraSpyUnusedCall() }
    func requests(limit: Int) async throws -> UltraRequestsAnswer { throw UltraSpyUnusedCall() }
    func credits() async throws -> UltraCredits { throw UltraSpyUnusedCall() }
    func follows() async throws -> [UltraFollow] { throw UltraSpyUnusedCall() }
    func follow(feedUrl: String) async throws -> UltraFollow { throw UltraSpyUnusedCall() }
    func unfollow(feedUrl: String) async throws -> Bool { throw UltraSpyUnusedCall() }
    func showcase() async throws -> [UltraShowcaseFeed] { throw UltraSpyUnusedCall() }
}

// MARK: - The spy as an Ultra votes client

/// The spy is also an `UltraVoteAPI`, so a test can see whether a vote reached the client the orchestrator holds. `submitVote`
/// records, and answers as a server that stored the vote exactly as sent.
extension ProOrchestratorSpy: UltraVoteAPI {
    func submitVote(_ vote: UltraVote) async throws -> UltraFeedbackVote {
        callOrder.append("submitVote")
        submittedVotes.append(vote)
        return UltraFeedbackVote(kind: vote.target.kind, rating: vote.rating, comment: vote.comment, clientUpdatedAt: vote.updatedAt)
    }
}

// MARK: - The spy as a translations client

/// The spy is also a `TranslationSyncCapable` client, so a test can see the order in which the translations step reaches it.
/// Each method answers an empty page or a clean push.
extension ProOrchestratorSpy: TranslationSyncCapable {
    func pullTranslations(since: String?) async throws -> TranslationsDeltaResponse {
        callOrder.append("pullTranslations")
        return TranslationsDeltaResponse(items: [], syncedAt: since, hasMore: false)
    }
    func episodeTranslations(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> TranslationItemList {
        callOrder.append("episodeTranslations")
        return TranslationItemList(items: [])
    }
    func pushTranslations(_ items: [TranslationRecord]) async throws -> TranslationsPushResponse {
        callOrder.append("pushTranslations")
        return TranslationsPushResponse(synced: items.count)
    }
}

/// Holds a running sync's task, so a spy's hook can cancel the whole cycle from inside one of its requests.
@MainActor
private final class SyncTaskCanceller {
    var task: Task<[SyncConflict], Never>?
    func cancel() { task?.cancel() }
}

// MARK: - The spy as a saved-list client

/// The spy is also a `SavedListSyncCapable` client, answering as an account with no lists, so a test can see where in the cycle
/// the lists step reaches it.
extension ProOrchestratorSpy: SavedListRecordingSpy {
    func recordListCall(_ name: String) async {
        callOrder.append(name)
        listCalls.append(name)
        await onNamedCall?(name)
    }
}

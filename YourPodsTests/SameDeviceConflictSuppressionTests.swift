import XCTest
import SwiftData
import os
@testable import YourPods

/// TDD tests for same-device conflict suppression.
///
/// Bug: After a crash during DriftOff background playback, the app shows a
/// false sync conflict (8+ minute gap) even though only ONE device is active.
///
/// Root cause: iOS RunLoop throttling in the background causes the SwiftData
/// disk save (60s throttle) to lag far behind the actionMap (UserDefaults,
/// updated on every syncProgress). After a crash, applyActionsForPodcast()
/// compares the stale SwiftData position with the actionMap position and
/// detects a "conflict" that both originated from this device.
///
/// Fix: When `action.device == deviceId`, the gap is a persistence artifact —
/// silently adopt max(local, server) instead of generating a conflict.
@MainActor
final class SameDeviceConflictSuppressionTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let testProfileId = "test-same-device"
    private let thisDeviceId = "my-iphone-15"

    /// Wiring-test scaffolding — nil for the injected-service tests above.
    private var wiredAudio: AudioManager!
    private var wiredPlayer: PlayerManager!

    /// A profile deviceId: `ServerProfile`'s own default, the gpodder.net device id
    /// that `setSyncClient(_:deviceId:)` carries, and the value every action-creation
    /// site used to stamp.
    private let profileDeviceId = "yourpods-ios"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        // The wiring tests drive real creation sites, which persist the action map to a
        // profile-scoped file. Left behind, that file is what a later run would load.
        wiredPlayer?.cancelInFlightPlaybackSync()
        wiredPlayer = nil
        wiredAudio = nil
        clearTestDefaults()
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
            "episodeActionMap",
            "syncConflictCounts",
            // Legacy compatibility keys only. Ordinary test managers have isolated stores;
            // explicit restart fixtures below also clean their authoritative temporary file.
            "savedQueue",
            "savedCurrentItem",
            "savedCurrentPosition",
        ]
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
        let mapURL = EpisodeActionSyncService.actionMapFileURL(forProfile: testProfileId)
        try? FileManager.default.removeItem(at: mapURL)
        try? FileManager.default.removeItem(at: mapURL.appendingPathExtension("bak"))
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        try? FileManager.default.removeItem(at: appSupport.appendingPathComponent("pendingActionOutbox.json"))
    }

    // MARK: - Helpers

    @discardableResult
    private func insertPodcast(url: String, title: String = "Test Podcast", episodeCount: Int = 1) -> Podcast {
        let podcast = Podcast(url: url, title: title)
        context.insert(podcast)
        for i in 1...episodeCount {
            let ep = Episode(
                guid: "ep-\(i)-\(url.hashValue)",
                title: "Episode \(i)",
                audioUrl: "https://example.com/ep\(i)-\(url.hashValue).mp3",
                pubDate: Date().addingTimeInterval(Double(-i * 86400)),
                durationSeconds: 3600,
                podcast: podcast
            )
            context.insert(ep)
        }
        try! context.save()
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()
        return podcast
    }

    private func seedActionMap(_ entries: [String: EpisodeAction]) {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: "episodeActionMap")
        }
        manager.loadActionMap()
    }

    private func makeService(deviceId: String? = nil) -> EpisodeActionSyncService {
        let devId = deviceId ?? thisDeviceId
        return EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [weak self] in self?.manager.subscriptions ?? [] },
            syncClientProvider: { nil },
            profileIdProvider: { self.testProfileId },
            deviceIdProvider: { devId }
        )
    }

    private func buildAction(
        for episode: Episode,
        podcast: Podcast,
        position: Int,
        device: String?,
        timestamp: Int? = nil
    ) -> EpisodeAction {
        EpisodeAction(
            podcast: podcast.url,
            episode: episode.audioUrl ?? "",
            guid: episode.guid,
            action: "play",
            timestamp: timestamp ?? Int(Date().timeIntervalSince1970),
            position: position,
            started: 0,
            total: episode.durationSeconds ?? 3600,
            device: device
        )
    }

    // MARK: - Test 1: Same device → suppress conflict, adopt max

    /// When the actionMap entry was written by THIS device (action.device == deviceId),
    /// applyActionsForPodcast must NOT generate a conflict. Instead, it should
    /// silently adopt max(localPosition, serverPosition).
    ///
    /// Scenario: DriftOff crash — SwiftData has 200s (stale), actionMap has 680s
    /// (from this device's syncProgress), delta = 480s > 10s threshold.
    func test_applyActions_sameDevice_silentlyAdoptsMax() {
        let podcast = insertPodcast(url: "https://example.com/same-device")
        let episode = podcast.episodes.first!

        // Simulate stale SwiftData position (last disk save before crash)
        episode.listenedSeconds = 200
        try! context.save()

        // ActionMap has much newer position from THIS device's syncProgress
        let action = buildAction(for: episode, podcast: podcast, position: 680, device: thisDeviceId)
        seedActionMap([episode.guid: action])

        // Create service with the SAME device ID as the action
        let service = makeService(deviceId: thisDeviceId)
        service.loadActionMap()

        let conflicts = service.applyEpisodeActions(strategy: .ask)

        // MUST NOT generate a conflict — both positions are from this device
        XCTAssertTrue(conflicts.isEmpty,
                      "Same-device position gap must NOT generate a conflict (got \(conflicts.count))")

        // MUST adopt the higher position (the more recent one)
        XCTAssertEqual(episode.listenedSeconds, 680,
                       "Same-device: must adopt max(200, 680) = 680")
    }

    // MARK: - Test 2: Different device → DOES generate conflict (preserve existing behavior)

    /// When the actionMap entry was written by a DIFFERENT device,
    /// the conflict must still be generated (real cross-device conflict).
    func test_applyActions_differentDevice_generatesConflict() {
        let podcast = insertPodcast(url: "https://example.com/diff-device")
        let episode = podcast.episodes.first!

        episode.listenedSeconds = 200
        try! context.save()

        // ActionMap has position from a DIFFERENT device
        let action = buildAction(for: episode, podcast: podcast, position: 680, device: "other-ipad")
        seedActionMap([episode.guid: action])

        // Service is running on thisDeviceId — different from action's device
        let service = makeService(deviceId: thisDeviceId)
        service.loadActionMap()

        let conflicts = service.applyEpisodeActions(strategy: .ask)

        // MUST generate a conflict — positions are from different devices
        XCTAssertEqual(conflicts.count, 1,
                       "Cross-device position gap MUST generate a conflict")

        if let conflict = conflicts.first {
            XCTAssertEqual(conflict.localPosition, 200)
            XCTAssertEqual(conflict.serverPosition, 680)
        }

        // Episode position must NOT be changed (unresolved)
        XCTAssertEqual(episode.listenedSeconds, 200,
                       "Unresolved conflict: position must stay at local value")
    }

    // MARK: - Test 3: nil device → DOES generate conflict (gPodder compat)

    /// When the action has device=nil (e.g., gPodder server that doesn't echo device),
    /// the conflict must still be generated — we can't prove it's from this device.
    func test_applyActions_nilDevice_generatesConflict() {
        let podcast = insertPodcast(url: "https://example.com/nil-device")
        let episode = podcast.episodes.first!

        episode.listenedSeconds = 200
        try! context.save()

        // ActionMap entry has NO device field (nil)
        let action = buildAction(for: episode, podcast: podcast, position: 680, device: nil)
        seedActionMap([episode.guid: action])

        let service = makeService(deviceId: thisDeviceId)
        service.loadActionMap()

        let conflicts = service.applyEpisodeActions(strategy: .ask)

        // MUST generate a conflict — nil device can't be proven same-device
        XCTAssertEqual(conflicts.count, 1,
                       "nil device MUST generate a conflict (gPodder compat)")
    }

    // MARK: - Test 4: syncEpisodeActions path — same device actionMap entry, no conflict

    /// When syncEpisodeActions pulls a server action that matches an existing
    /// actionMap entry, and both are from this device, no conflict should be generated.
    func test_syncActions_sameDevice_existingAction_noConflict() async throws {
        let podcast = insertPodcast(url: "https://example.com/sync-same")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 200
        try! context.save()

        // Seed actionMap with position from THIS device (e.g., sent during syncProgress)
        let existingAction = buildAction(
            for: episode, podcast: podcast, position: 680,
            device: thisDeviceId, timestamp: 1000
        )
        seedActionMap([episode.guid: existingAction])

        // Server returns an older action from this same device at position 200
        // (e.g., the forceSyncProgress position from background transition)
        let mockClient = SameDeviceMockSyncClient()
        let serverAction = buildAction(
            for: episode, podcast: podcast, position: 200,
            device: thisDeviceId, timestamp: 500
        )
        await mockClient.setActions([serverAction])

        let service = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [weak self] in self?.manager.subscriptions ?? [] },
            syncClientProvider: { mockClient },
            profileIdProvider: { self.testProfileId },
            deviceIdProvider: { self.thisDeviceId }
        )
        service.loadActionMap()

        let conflicts = try await service.syncEpisodeActions(force: true, strategy: .ask)

        // MUST NOT generate any conflicts — both positions from this device
        XCTAssertTrue(conflicts.isEmpty,
                      "Same-device actionMap vs server pull must NOT conflict (got \(conflicts.count))")
    }

    // MARK: - Test 5: syncEpisodeActions path — different device DOES conflict

    /// When the existing actionMap entry is from this device but the server
    /// returns an action from a DIFFERENT device, a conflict MUST be generated.
    func test_syncActions_differentDevice_existingAction_generatesConflict() async throws {
        let podcast = insertPodcast(url: "https://example.com/sync-diff")
        let episode = podcast.episodes.first!
        episode.listenedSeconds = 680
        try! context.save()

        // Seed actionMap with position from THIS device
        let existingAction = buildAction(
            for: episode, podcast: podcast, position: 680,
            device: thisDeviceId, timestamp: 1000
        )
        seedActionMap([episode.guid: existingAction])

        // Server returns an action from a DIFFERENT device at a different position
        let mockClient = SameDeviceMockSyncClient()
        let serverAction = buildAction(
            for: episode, podcast: podcast, position: 200,
            device: "other-ipad", timestamp: 2000
        )
        await mockClient.setActions([serverAction])

        let service = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [weak self] in self?.manager.subscriptions ?? [] },
            syncClientProvider: { mockClient },
            profileIdProvider: { self.testProfileId },
            deviceIdProvider: { self.thisDeviceId }
        )
        service.loadActionMap()

        let conflicts = try await service.syncEpisodeActions(force: true, strategy: .ask)

        // MUST generate a conflict — the server action is from a different device
        XCTAssertFalse(conflicts.isEmpty,
                       "Cross-device actionMap vs server pull MUST generate a conflict")
    }

    // MARK: - Wiring: one install presents one device stamp
    //
    // Every test above INJECTS `deviceIdProvider` and hand-builds the action, so it
    // hands the same value to both sides of the comparison. Production never does:
    // `PodcastManager.init` pins the provider to `InstallIdentity.installId`, while
    // each action-creation site stamped the PROFILE deviceId that
    // `setSyncClient(_:deviceId:)` carries. Those two strings can never be equal, so
    // the branches the tests above cover were dead in the shipped app and `.ask`
    // users were prompted to resolve their own echoes.
    //
    // These tests drive the real creation sites through the real managers and assert
    // on the stamp that lands in the real action map.

    /// Wires PlayerManager ⇄ PodcastManager as `YourPodsApp.init` does, then activates a
    /// profile through the one API that carries a profile deviceId into both managers
    /// (`YourPodsApp.swift:322`, `ProfileSelectionView`, `OnboardingView`).
    @discardableResult
    private func wirePlayer(audio suppliedAudio: AudioManager? = nil) -> PlayerManager {
        let audio = suppliedAudio ?? AudioManager()
        let player = PlayerManager(audioManager: audio)
        manager.playerManager = player
        player.podcastManager = manager
        manager.setSyncClient(nil, deviceId: profileDeviceId)
        wiredAudio = audio
        wiredPlayer = player
        return player
    }

    private func makeQueueItem(for episode: Episode, podcast: Podcast) -> QueueItem {
        QueueItem(
            id: episode.guid,
            title: episode.title,
            podcastTitle: podcast.title,
            audioUrl: episode.audioUrl ?? "",
            artworkUrl: nil,
            durationSeconds: episode.durationSeconds,
            positionSeconds: 0,
            podcastUrl: podcast.url,
            pubDate: nil
        )
    }

    /// Yields until the action map has an entry for `guid`. The creation sites that push
    /// asynchronously spawn `Task { … }` from a `@MainActor` type, so those tasks inherit
    /// this executor and yielding is enough to let them run — no real-time sleep, so this
    /// class stays in the Smoke plan.
    private func awaitAction(for guid: String) async -> EpisodeAction? {
        for _ in 0..<500 {
            if let action = manager.getLatestAction(for: guid) { return action }
            await Task.yield()
        }
        return nil
    }

    /// Asserts the stamp that reached the action map is this install's identity — and,
    /// separately, that it is NOT the profile deviceId. Both matter: a mutation that
    /// stamped a *concatenation* of the two would satisfy the first assertion alone.
    private func assertStamp(
        _ action: EpisodeAction?,
        from site: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let action else {
            XCTFail("\(site) put no action in the map — nothing to assert a stamp on", file: file, line: line)
            return
        }
        XCTAssertEqual(action.device, InstallIdentity.installId,
                       "\(site) must stamp InstallIdentity.installId — that is the only value " +
                       "the same-device suppression compares against",
                       file: file, line: line)
        XCTAssertNotEqual(action.device, profileDeviceId,
                          "\(site) must NOT stamp the profile deviceId: it is shared by every " +
                          "install on the profile and never equals the installId the suppression tests",
                          file: file, line: line)
    }

    /// `PlayerManager.forceSyncProgress` — the backgrounding/pause flush.
    func test_wiring_forceSyncProgress_stampsInstallId() {
        let podcast = insertPodcast(url: "https://example.com/wiring-force")
        let episode = podcast.episodes.first!
        let player = wirePlayer()
        wiredAudio.currentItem = makeQueueItem(for: episode, podcast: podcast)
        wiredAudio.currentPosition = 680
        wiredAudio.seek(to: 680)   // the listener touched it here: only a position observed this launch publishes

        player.forceSyncProgress()

        assertStamp(manager.getLatestAction(for: episode.guid), from: "forceSyncProgress")
    }

    /// `PlayerManager.syncProgress` — the periodic in-playback push.
    func test_wiring_syncProgress_stampsInstallId() async {
        let podcast = insertPodcast(url: "https://example.com/wiring-progress")
        let episode = podcast.episodes.first!
        let player = wirePlayer()
        wiredAudio.currentItem = makeQueueItem(for: episode, podcast: podcast)
        wiredAudio.currentPosition = 680
        wiredAudio.seek(to: 680)   // the listener touched it here: only a position observed this launch publishes

        player.syncProgress()

        assertStamp(await awaitAction(for: episode.guid), from: "syncProgress")
    }

    /// `PlayerManager.handleEpisodeCompleted`, reached the way AudioManager reaches it.
    func test_wiring_episodeCompleted_stampsInstallId() async {
        let podcast = insertPodcast(url: "https://example.com/wiring-complete")
        let episode = podcast.episodes.first!
        wirePlayer()
        let item = makeQueueItem(for: episode, podcast: podcast)
        wiredAudio.currentItem = item

        wiredAudio.onEpisodeCompleted?(item)

        assertStamp(await awaitAction(for: episode.guid), from: "handleEpisodeCompleted")
    }

    /// `PodcastManager.markEpisodeAsPlayed` — swipe/menu mark-played.
    func test_wiring_markEpisodeAsPlayed_stampsInstallId() async {
        let podcast = insertPodcast(url: "https://example.com/wiring-played")
        let episode = podcast.episodes.first!
        wirePlayer()

        manager.markEpisodeAsPlayed(podcastUrl: podcast.url, episodeGuid: episode.guid)

        assertStamp(await awaitAction(for: episode.guid), from: "markEpisodeAsPlayed")
    }

    /// `PodcastManager.markEpisodeAsUnplayed` — the gPodder `action:"new"` producer.
    func test_wiring_markEpisodeAsUnplayed_stampsInstallId() async {
        let podcast = insertPodcast(url: "https://example.com/wiring-unplayed")
        let episode = podcast.episodes.first!
        wirePlayer()

        manager.markEpisodeAsUnplayed(podcastUrl: podcast.url, episodeGuid: episode.guid)

        let action = await awaitAction(for: episode.guid)
        XCTAssertEqual(action?.action, "new", "markEpisodeAsUnplayed must emit action:\"new\"")
        assertStamp(action, from: "markEpisodeAsUnplayed")
    }

    /// `PodcastManager.markAllEpisodesAsPlayed` — the batch path.
    func test_wiring_markAllEpisodesAsPlayed_stampsInstallId() {
        let podcast = insertPodcast(url: "https://example.com/wiring-all", episodeCount: 2)
        wirePlayer()

        manager.markAllEpisodesAsPlayed(for: podcast)

        for episode in podcast.episodes {
            assertStamp(manager.getLatestAction(for: episode.guid), from: "markAllEpisodesAsPlayed")
        }
    }

    // MARK: - Wiring: the suppression actually fires end to end

    /// The bug this suppression exists for, driven end to end: this install records 680s
    /// through the real progress path, the SwiftData disk save lags behind it (the
    /// DriftOff crash — iOS background RunLoop throttling), and the apply pass then
    /// compares 200s of model state against this install's own 680s action.
    ///
    /// That is not a cross-device disagreement and must not be presented as one.
    func test_wiring_ownActionDoesNotConflictWithItself_afterStaleDiskSave() {
        let podcast = insertPodcast(url: "https://example.com/wiring-echo")
        let episode = podcast.episodes.first!
        let player = wirePlayer()
        wiredAudio.currentItem = makeQueueItem(for: episode, podcast: podcast)
        wiredAudio.currentPosition = 680
        wiredAudio.seek(to: 680)   // the listener touched it here: only a position observed this launch publishes
        player.forceSyncProgress()

        // The disk save that lagged: the model is back at the last save before the crash.
        episode.listenedSeconds = 200
        try! context.save()

        let conflicts = manager.applyEpisodeActions(strategy: .ask)

        XCTAssertTrue(conflicts.isEmpty,
                      "This install's own action must not conflict with this install's own " +
                      "stale model state (got \(conflicts.count) conflict(s))")
        XCTAssertEqual(episode.listenedSeconds, 680,
                       "Suppressed same-install gap must adopt max(200, 680) — 200 here means " +
                       "the apply pass never ran, which would make the assertion above vacuous")
    }

    /// Positive control for the test above, in the identical window: same manager, same
    /// positions, same `applyEpisodeActions(strategy: .ask)` call — only the stamp differs.
    /// Without this, "no conflicts" is equally consistent with a harness that can't see one.
    ///
    /// The second row is the migration case. An install upgrading into this fix has an
    /// action map (and server history) stamped with the profile deviceId. Those rows must
    /// keep behaving exactly as they do today — which is *as another device's*, because the
    /// comparison side has always been `InstallIdentity.installId`. Being unrecognised
    /// costs a prompt; it never re-applies anything, because neither suppression branch
    /// gates application.
    func test_wiring_stampsThisInstallCannotClaim_stillConflict() {
        let stamps = [
            (label: "another device", value: "other-ipad"),
            (label: "a pre-fix row stamped with the profile deviceId", value: profileDeviceId),
        ]

        for (index, stamp) in stamps.enumerated() {
            let podcast = insertPodcast(url: "https://example.com/wiring-foreign-\(index)")
            let episode = podcast.episodes.first!
            wirePlayer()
            episode.listenedSeconds = 200
            try! context.save()

            manager.queueEpisodeAction(EpisodeAction(
                podcast: podcast.url,
                episode: episode.audioUrl ?? "",
                guid: episode.guid,
                action: "play",
                timestamp: Int(Date().timeIntervalSince1970),
                position: 680,
                started: 0,
                total: episode.durationSeconds ?? 3600,
                device: stamp.value
            ))

            let conflicts = manager.applyEpisodeActions(strategy: .ask)
                .filter { $0.episodeGuid == episode.guid }

            XCTAssertEqual(conflicts.count, 1,
                           "\(stamp.label): MUST still conflict over the same gap — this window " +
                           "can see conflicts, so the suppression test above is not vacuous")
            XCTAssertEqual(episode.listenedSeconds, 200,
                           "\(stamp.label): an unresolved conflict must leave the local position alone")
        }
    }

    /// Interaction with the earlier pull-merge work: making an action recognisable as this
    /// install's own must not weaken the pull merge's staleness rule. The suppression sits *after* the
    /// timestamp gate and removes only the prompt — a same-install row the server has been
    /// holding since before the map entry must still be refused its seat, exactly as a
    /// foreign stale row is. If it were seated, the now-live suppression would hide the
    /// downgrade instead of surfacing it.
    /// Covers both staleness branches of the merge: the position-bearing one and the
    /// position-less one added for pulled `"new"` rows (a Nextcloud `"new"` carries no
    /// position at all).
    func test_wiring_staleSameInstallEcho_isStillRefusedASeatInTheMap() async throws {
        let cases: [(label: String, action: String, position: Int?)] = [
            ("a stale play", "play", 100),
            ("a stale position-less \"new\"", "new", nil),
        ]

        for (index, testCase) in cases.enumerated() {
            let podcast = insertPodcast(url: "https://example.com/wiring-stale-echo-\(index)")
            let episode = podcast.episodes.first!
            // Deliberately no PlayerManager: `setSyncClient` would forward and start a
            // background playback sync that races this test's explicit pull.
            let mockClient = SameDeviceMockSyncClient()
            manager.setSyncClient(mockClient, deviceId: profileDeviceId)

            // This install's newest action.
            manager.queueEpisodeAction(buildAction(
                for: episode, podcast: podcast, position: 680,
                device: InstallIdentity.installId, timestamp: 2000
            ))
            // …and the server handing back this install's own older row.
            await mockClient.setActions([EpisodeAction(
                podcast: podcast.url,
                episode: episode.audioUrl ?? "",
                guid: episode.guid,
                action: testCase.action,
                timestamp: 1000,
                position: testCase.position,
                started: 0,
                total: episode.durationSeconds,
                device: InstallIdentity.installId
            )])

            let conflicts = try await manager.syncEpisodeActions(force: true, strategy: .ask)

            XCTAssertTrue(conflicts.isEmpty,
                          "\(testCase.label): this install's own echo must not prompt " +
                          "(got \(conflicts.count) conflict(s))")
            let seated = manager.getLatestAction(for: episode.guid)
            XCTAssertEqual(seated?.position, 680,
                           "\(testCase.label) must not take the map seat — suppression removes " +
                           "the prompt, not the staleness rule")
            XCTAssertEqual(seated?.action, "play",
                           "\(testCase.label) must not displace the newer play in the map")
        }
    }

    /// forceSyncProgress must request a durable snapshot itself. A fresh manager restores the
    /// shared test file; ordinary default test managers remain isolated from that explicit store.
    func test_wiring_persistedQueueSurvivesIntoAFreshPlayerManager() async throws {
        let fixture = try AudioPersistenceFixture()
        defer { try? fixture.cleanUp() }
        let podcast = insertPodcast(url: "https://example.com/wiring-persist")
        let episode = podcast.episodes.first!
        let guid = episode.guid
        let committedPosition = expectation(description: "forceSyncProgress staged this episode at 680")
        let notified = OSAllocatedUnfairLock(initialState: false)
        let store = QueueSnapshotStore(fileURL: fixture.fileURL, writeStaged: { data, target in
            let snapshot = try JSONDecoder().decode(QueueSnapshot.self, from: data)
            try data.write(to: target)
            if snapshot.currentItem?.id == guid, snapshot.position == 680,
               snapshot.currentItem?.positionSeconds == 680,
               notified.withLock({ seen in if seen { return false }; seen = true; return true }) {
                committedPosition.fulfill()
            }
        })
        // An earlier position-zero commit cannot satisfy the observer above.
        _ = try await store.write(QueueSnapshot(revision: 1, queue: [],
                                               currentItem: makeQueueItem(for: episode, podcast: podcast), position: 0,
                                               playbackEventTime: .distantPast, heardSinceStart: 0, leftByNext: []))
        let audio = AudioManager(queueDefaults: fixture.defaults, queueSnapshotStore: store)
        try await audio.awaitQueueRestoration()
        let player = wirePlayer(audio: audio)
        // Wiring can start privacy repair and retain its completed task handle. Join it
        // and commit the position-zero setup before introducing the tested observation.
        await audio.feedPrivacyTask?.value
        _ = try await audio.flushQueuePersistence()
        audio.currentPosition = 680
        XCTAssertFalse(audio.isPlaying)
        XCTAssertFalse(audio.testShouldTimerPersist(), "an idle, clean snapshot gives the timer no independent write")

        player.forceSyncProgress()   // the only request for the changed position; no test flush follows

        await fulfillment(of: [committedPosition], timeout: 5)
        // writeStaged runs inside the actor's nonsuspending commit; load joins its file replacement/update.
        let committed = try await store.load()
        XCTAssertEqual(committed?.position, 680)
        let restored = try await fixture.makeManager()
        _ = PlayerManager(audioManager: restored)
        XCTAssertEqual(restored.currentItem?.id, episode.guid,
                       "a fresh player restores the explicitly shared authoritative file")
        XCTAssertEqual(restored.currentPosition, 680)

        let unrelated = AudioManager()
        try await unrelated.awaitQueueRestoration()
        XCTAssertNil(unrelated.currentItem, "ordinary test managers do not inherit another fixture's store")
        try fixture.cleanUp()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.fileURL.path), "cleanup removes the authority, not only its defaults mirror")
        let afterCleanup = try await fixture.makeManager()
        _ = PlayerManager(audioManager: afterCleanup)
        XCTAssertNil(afterCleanup.currentItem, "the cleaned private defaults cannot remigrate a removed snapshot")
    }

    // MARK: - The pull-merge branch (syncEpisodeActions), covered directly

    /// `EpisodeActionSyncService.syncEpisodeActions`'s own suppression — a *different*
    /// branch from the apply one above, and one nothing in the suite reached: disabling it
    /// left this class, the Smoke plan and the Full plan entirely green.
    ///
    /// `test_syncActions_sameDevice_existingAction_noConflict` looks like its coverage and
    /// is not: its server action is OLDER than the map entry, so the merge takes the
    /// staleness `continue` long before the device comparison.
    ///
    /// Reaching it needs every one of: an existing entry with a position, a server action
    /// with a *different* position (else the echo guard), a *newer* timestamp (else the
    /// staleness gate), an existing position > 0, and a gap over the threshold.
    func test_syncActions_sameDevice_newerServerAction_suppressesPullConflict() async throws {
        let stamps = [
            (label: "both sides this install", mapDevice: InstallIdentity.installId, expected: 0),
            (label: "map entry from another device", mapDevice: "other-ipad", expected: 1),
        ]

        for (index, stamp) in stamps.enumerated() {
            let podcast = insertPodcast(url: "https://example.com/pull-merge-\(index)")
            let episode = podcast.episodes.first!
            episode.listenedSeconds = 200
            try! context.save()

            // The map entry: position 200, older.
            seedActionMap([episode.guid: buildAction(
                for: episode, podcast: podcast, position: 200,
                device: stamp.mapDevice, timestamp: 1000
            )])

            // The server's answer: position 680, NEWER, stamped by this install.
            let mockClient = SameDeviceMockSyncClient()
            await mockClient.setActions([buildAction(
                for: episode, podcast: podcast, position: 680,
                device: InstallIdentity.installId, timestamp: 2000
            )])

            let service = EpisodeActionSyncService(
                modelContext: context,
                subscriptionsProvider: { [weak self] in self?.manager.subscriptions ?? [] },
                syncClientProvider: { mockClient },
                profileIdProvider: { self.testProfileId },
                deviceIdProvider: { InstallIdentity.installId }
            )
            service.loadActionMap()

            let conflicts = try await service.syncEpisodeActions(force: true, strategy: .ask)
                .filter { $0.episodeGuid == episode.guid }

            XCTAssertEqual(conflicts.count, stamp.expected, "\(stamp.label): expected \(stamp.expected) conflict(s)")
            XCTAssertEqual(service.getLatestAction(for: episode.guid)?.position, 680,
                           "\(stamp.label): the newer server action must have taken the map seat — " +
                           "if it did not, the merge stopped before the branch under test")
        }
    }

    // MARK: - Guard: no creation site may stamp anything else

    /// What this guard covers: every `device:` argument written in `PlayerManager.swift`
    /// and `PodcastManager.swift` — the two files that build `EpisodeAction`s for upload.
    /// It is here because one of those sites (`seekAndSync`) can only be reached through a
    /// 1.5s production debounce, which no Smoke-plan test may wait on.
    ///
    /// What it does NOT cover: `EpisodeActionSyncService.resolveConflict` (already stamps
    /// the installId, and is exercised behaviourally by `ConflictResolutionTests`), the
    /// `deviceId:` API parameters of the gPodder and Pro clients (those must stay the
    /// profile deviceId), and any creation site added in a third file.
    func test_guard_everyDeviceStampInTheCreationFilesIsTheInstallId() throws {
        for fileName in ["PlayerManager.swift", "PodcastManager.swift"] {
            let url = Self.stateSourceDirectory().appendingPathComponent(fileName)
            let source = try String(contentsOf: url, encoding: .utf8)
            XCTAssertGreaterThan(source.count, 10_000,
                                 "\(fileName) read back implausibly small — the path is wrong")

            let stamps = Self.deviceStampArguments(in: source)
            XCTAssertGreaterThanOrEqual(stamps.count, 3,
                                        "found only \(stamps.count) `device:` argument(s) in \(fileName) — " +
                                        "the scanner is not seeing the creation sites")
            for stamp in stamps {
                XCTAssertEqual(stamp.value, "InstallIdentity.installId",
                               "\(fileName):\(stamp.line) stamps `device: \(stamp.value)`. Actions must " +
                               "carry the per-install identity; the profile deviceId is shared across " +
                               "installs and never matches the value the suppression compares against.")
            }
        }
    }

    /// Proves the scanner can fail. Each row is a spelling the guard claims to catch; the
    /// **same-line** rows are here because an earlier version of this scanner matched only a
    /// line-initial `device:`, and the original bug was reinstated verbatim — on the one
    /// site with no behavioural test — merely by moving the argument up onto the previous
    /// line. It went 16/16 green. A guard that cannot fail is worse than no guard.
    func test_guard_scannerDetectsTheFormsItClaimsTo() {
        let fixture = """
            device: deviceId
                device: self.deviceId
                    device: InstallIdentity.installId
            total: 3600, device: deviceId
            total: 3600, device: deviceId, started: 0
            EpisodeAction(guid: g, device: self.deviceId)
            deviceId: device,
            reportPlaybackError(deviceId: self.deviceId)
            device: nil
            // device: deviceId — a comment, not a call site
            """
        XCTAssertEqual(Self.deviceStampArguments(in: fixture).map(\.value),
                       ["deviceId", "self.deviceId", "InstallIdentity.installId",
                        "deviceId", "deviceId", "self.deviceId", "nil"],
                       "the scanner must read every `device:` argument wherever on the line it " +
                       "sits, skip `deviceId:` API parameters, and ignore comments")
    }

    /// `…/YourPods/YourPods/State`, reached from this test file's own location.
    private static func stateSourceDirectory() -> URL {
        var root = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/<this file>.swift
        root.deleteLastPathComponent()               // …/YourPodsTests
        root.deleteLastPathComponent()               // repo root
        return root.appendingPathComponent("YourPods/YourPods/State")
    }

    /// Every `device:` argument in `source`, with its 1-based line number — wherever on the
    /// line it appears, so a site folded onto a neighbouring argument's line is still seen.
    ///
    /// `deviceId:` is deliberately not matched: it is an API parameter (gPodder path
    /// component, Pro `deviceId` field) and must stay the profile value. Line comments are
    /// stripped first so prose about `device:` cannot register as a call site — which does
    /// mean a `device:` inside a string literal containing `//` would be missed.
    private static func deviceStampArguments(in source: String) -> [(line: Int, value: String)] {
        var found: [(line: Int, value: String)] = []
        for (index, raw) in source.components(separatedBy: .newlines).enumerated() {
            let code = raw.components(separatedBy: "//").first ?? raw
            var searchStart = code.startIndex
            while let range = code.range(of: "device:", range: searchStart..<code.endIndex) {
                searchStart = range.upperBound
                // Reject a match that is the tail of a longer identifier (`myDevice:`) and,
                // by the same rule, never fires on `deviceId:` — which does not contain
                // "device:" at all, but the check keeps the intent explicit.
                if range.lowerBound > code.startIndex {
                    let previous = code[code.index(before: range.lowerBound)]
                    if previous.isLetter || previous.isNumber || previous == "_" { continue }
                }
                let rest = code[range.upperBound...]
                let value = rest.prefix { $0 != "," && $0 != ")" }
                    .trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { found.append((index + 1, value)) }
            }
        }
        return found
    }
}

// MARK: - Mock SyncClient

actor SameDeviceMockSyncClient: SyncClient {
    private var actions: [EpisodeAction] = []

    func setActions(_ actions: [EpisodeAction]) { self.actions = actions }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { actions }
    var supportsQueueSync: Bool { false }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: [], droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    var supportsSettingsSync: Bool { false }
}

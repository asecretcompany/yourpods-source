import XCTest
import SwiftData
@testable import YourPods

/// A8 / SL-8: an un-complete this device owes the server (Mark as Unplayed, a relisten that un-completes) is kept
/// durably at its tap and replayed at the tap's stamp, whether the network failed, the profile was paused, or the app
/// was killed first. Before this, every path was fire-and-forget with a log-only catch.
@MainActor
final class OfflineUnmarkDurabilityTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!
    private var settingsManager: SettingsManager!
    private var podcast: Podcast!
    private var spy: OfflineUncompleteSpy!

    private let profileId = "offline-unmark-profile"
    private let feedUrl = "https://offline-unmark.example.com/feed.xml"
    private let guid = "offline-unmark-ep"
    private var audioUrl: String { "https://offline-unmark.example.com/\(guid).mp3" }

    override func setUp() async throws {
        try await super.setUp()
        clearTestState()
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")

        manager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        manager.playerManager = playerManager

        podcast = Podcast(url: feedUrl, title: "Offline Unmark Show")
        context.insert(podcast)
        let played = Episode(guid: guid, title: "Heard it", audioUrl: audioUrl, pubDate: Date(),
                             durationSeconds: 3600, podcast: podcast)
        played.isPlayed = true
        played.listenedSeconds = 1800
        context.insert(played)
        try context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()

        useProfile(.yourpodsPro)
        manager.episodeActionSync.uncompleteMinInterval = 0   // the pace is tested with a fake clock; no test waits for it
        spy = OfflineUncompleteSpy()
        manager.setSyncClient(spy, deviceId: "offline-device")
        // The client starts a launch pass, which must not run alongside the test.
        playerManager.cancelInFlightPlaybackSync()
        await playerManager.playbackSyncTask?.value
    }

    override func tearDown() async throws {
        playerManager?.cancelInFlightPlaybackSync()
        manager?.syncAdmission = nil
        spy = nil
        podcast = nil
        playerManager = nil
        audioManager = nil
        settingsManager = nil
        manager = nil
        context = nil
        container = nil
        clearTestState()
        try await super.tearDown()
    }

    private func clearTestState() {
        for key in ["activeProfileId", "serverProfiles", "pendingUncompletes_\(profileId)", "subscriptionUrls_\(profileId)",
                    "proQueueServerVerdict", "episodeActionMap"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        try? FileManager.default.removeItem(at: EpisodeActionSyncService.completionOutboxFileURL(forProfile: profileId))
        try? FileManager.default.removeItem(at: PlaybackBaselineStore.fileURL(forProfile: profileId))
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: appSupport.appendingPathComponent("pendingActionOutbox.json"))
        }
        clearAudioPersistenceDefaults()
    }

    /// Saves one active profile of `type`: completion authority, and whether anything drains the owed store, follow it.
    private func useProfile(_ type: ProfileType) {
        let profile = ServerProfile(id: profileId, name: "Offline \(type.rawValue)", baseUrl: "https://sync.example.com",
                                    username: "user", deviceId: "offline-device", profileType: type)
        UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
        settingsManager = SettingsManager.withTestAccounts()
        manager.settingsManager = settingsManager
        playerManager.settingsManager = settingsManager
    }

    private func episode() -> Episode {
        let guid = guid
        return try! context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first!
    }

    /// Polls without sleeping: the condition is re-read after every yield.
    private func waitForRelistenWrite(_ url: String? = nil) async {
        let target = url ?? audioUrl
        let deadline = Date().addingTimeInterval(10)
        while playerManager.hasPendingRelistenWrite(episodeUrl: target) {
            if Date() > deadline { XCTFail("timed out waiting for the relisten write for \(target)"); return }
            await Task.yield()
        }
    }

    /// What a relaunch reads back.
    private func storedOwed() -> [String: EpisodeActionSyncService.PendingUncomplete] {
        guard let data = UserDefaults.standard.data(forKey: "pendingUncompletes_\(profileId)") else { return [:] }
        return (try? JSONDecoder().decode([String: EpisodeActionSyncService.PendingUncomplete].self, from: data)) ?? [:]
    }

    private func owedEntry(_ stamp: Date) -> EpisodeActionSyncService.PendingUncomplete {
        .init(podcastUrl: feedUrl, episodeUrl: audioUrl, stamp: stamp,
              restoredPosition: nil, restoredTotal: nil, restoredTimestamp: nil)
    }

    // MARK: - Kept at the tap, replayed at its stamp

    func test_aMarkAsUnplayedMadeOffline_isKept_andTheNextSyncSendsItAtTheTapsStamp() async throws {
        let before = Date()
        manager.markEpisodeAsUnplayed(podcastUrl: feedUrl, episodeGuid: guid)
        let after = Date()
        await waitForRelistenWrite()

        let owed = try XCTUnwrap(storedOwed()[guid], "the un-complete the offline tap owed is kept, durably")
        XCTAssertEqual(owed.episodeUrl, audioUrl)
        XCTAssertEqual(owed.podcastUrl, feedUrl)
        XCTAssertTrue((before...after).contains(owed.stamp), "stamped at the tap")
        XCTAssertNil(owed.restoredPosition, "Mark as Unplayed resets to 0: nothing to restore after it")

        await spy.setOffline(false)
        await manager.drainPendingHiddenAndFavoritePushes(using: spy)

        let landed = await spy.landedUncompletes
        XCTAssertEqual(landed.map(\.url), [audioUrl])
        XCTAssertEqual(landed.first?.stamp, owed.stamp, "replayed at the tap's stamp, never re-stamped")
        XCTAssertTrue(manager.episodeActionSync.pendingUncompleteGuids().isEmpty)
    }

    func test_everyOtherUncompletePath_madeOffline_isKeptForTheNextSync_table() async throws {
        let paths: [(name: String, act: @MainActor (OfflineUnmarkDurabilityTests) async -> Void)] = [
            ("multi-select Mark as Unplayed", { t in t.manager.markEpisodesAsUnplayed([t.episode()], for: t.podcast) }),
            ("Sync-tier re-queue of a played episode", { t in
                t.playerManager.recordQueueEntitlement(isPro: false)
                t.playerManager.addToQueue(t.episode(), playNext: false)
            }),
            // Last: it leaves the episode loaded. Today this path is covered only by code identity (PlayerManager ~2352).
            // `playEpisode` prepares in a task (the listener-selection fence): await it, or the record is read before it is made.
            ("Play on a played episode", { t in await t.playerManager.playEpisode(t.episode())?.value }),
        ]
        for path in paths {
            episode().isPlayed = true
            try context.save()
            UserDefaults.standard.removeObject(forKey: "pendingUncompletes_\(profileId)")
            await spy.reset()

            await path.act(self)
            await waitForRelistenWrite()

            let owed = try XCTUnwrap(storedOwed()[guid], "[\(path.name)] the offline un-complete is kept")
            XCTAssertEqual(owed.episodeUrl, audioUrl, path.name)
            await spy.setOffline(false)
            await manager.drainPendingHiddenAndFavoritePushes(using: spy)
            let stamps = await spy.landedUncompletes.filter { $0.url == audioUrl }.map(\.stamp)
            XCTAssertEqual(stamps, [owed.stamp], "[\(path.name)] sent once, at the tap's stamp")
            XCTAssertTrue(manager.episodeActionSync.pendingUncompleteGuids().isEmpty, path.name)
        }
    }

    func test_aLiveSendThatLands_leavesNothingOwed() async {
        await spy.setOffline(false)
        manager.markEpisodeAsUnplayed(podcastUrl: feedUrl, episodeGuid: guid)
        await waitForRelistenWrite()
        let landed = await spy.landedUncompletes
        XCTAssertEqual(landed.count, 1)
        XCTAssertTrue(storedOwed().isEmpty, "a 2xx clears the entry it recorded")
    }

    // MARK: - A newer tap's entry survives an older send's clear

    func test_EDGE_clearingAnOlderSend_keepsANewerTapsEntry() {
        let sync = manager.episodeActionSync!
        let first = Date(), second = first.addingTimeInterval(5)
        sync.recordPendingUncomplete(guid: guid, owedEntry(first))
        sync.recordPendingUncomplete(guid: guid, owedEntry(second))
        sync.clearPendingUncomplete(guid: guid, stamp: first)
        XCTAssertEqual(sync.pendingUncompletes()[guid]?.stamp, second, "the first send's success must not clear the second tap")
        sync.clearPendingUncomplete(guid: guid, stamp: second)
        XCTAssertNil(sync.pendingUncompletes()[guid])
    }

    /// The drain read its snapshot at the start of the pass; a tap recorded while the snapshot's entry is on the wire is newer.
    func test_EDGE_aDrainThatDeliveredAnOlderEntry_keepsANewerTapsEntry() async {
        let sync = manager.episodeActionSync!
        let first = Date(), newer = owedEntry(first.addingTimeInterval(5))
        sync.recordPendingUncomplete(guid: guid, owedEntry(first))
        let g = guid
        await spy.setOnUncomplete { sync.recordPendingUncomplete(guid: g, newer) }   // the second tap, while the first is on the wire
        await spy.setOffline(false)

        await manager.drainPendingHiddenAndFavoritePushes(using: spy)

        XCTAssertEqual(sync.pendingUncompletes()[guid]?.stamp, newer.stamp,
                       "the pass delivered the first tap's entry; the second's is still owed")
    }

    // MARK: - Only a profile whose sync drains the store records

    func test_aGPodderProfile_recordsNoOwedUncomplete() async {
        useProfile(.gpodder)
        manager.markEpisodeAsUnplayed(podcastUrl: feedUrl, episodeGuid: guid)
        await waitForRelistenWrite()
        XCTAssertTrue(storedOwed().isEmpty,
                      "only ProSyncOrchestrator drains the store; on gPodder an entry would block pulled completions for 30 days")
    }

    /// The Sync Unlock gate pauses the profile: no client is wired, but plays are still recorded for it (spec 4.7). An un-mark made
    /// meanwhile is owed to the server exactly like an offline one.
    func test_onAPausedProfile_theUncompleteStaysOwed_andTheResumedSyncSendsIt_table() async throws {
        let acts: [(name: String, act: @MainActor (OfflineUnmarkDurabilityTests) -> Void)] = [
            ("Mark as Unplayed", { t in t.manager.markEpisodeAsUnplayed(podcastUrl: t.feedUrl, episodeGuid: t.guid) }),
            ("Sync-tier re-queue of a played episode", { t in
                t.playerManager.recordQueueEntitlement(isPro: false)
                t.playerManager.addToQueue(t.episode(), playNext: false)
            }),
        ]
        for row in acts {
            episode().isPlayed = true
            try context.save()
            UserDefaults.standard.removeObject(forKey: "pendingUncompletes_\(profileId)")
            await spy.reset()
            let gate = PausingAdmission()
            manager.syncAdmission = gate
            manager.setSyncClient(spy, deviceId: "offline-device")
            XCTAssertTrue(manager.isSyncPaused, "[\(row.name)] precondition: the gate paused the profile")

            row.act(self)

            let owed = try XCTUnwrap(storedOwed()[guid], "[\(row.name)] a paused profile keeps the un-complete for when sync resumes")
            gate.admit = true
            manager.setSyncClient(spy, deviceId: "offline-device")
            playerManager.cancelInFlightPlaybackSync()
            await playerManager.playbackSyncTask?.value
            await spy.setOffline(false)
            await manager.drainPendingHiddenAndFavoritePushes(using: spy)
            let stamps = await spy.landedUncompletes.filter { $0.url == audioUrl }.map(\.stamp)
            XCTAssertEqual(stamps, [owed.stamp], "[\(row.name)] the resumed sync sends it at the tap's stamp")
            XCTAssertTrue(storedOwed().isEmpty, row.name)
            manager.syncAdmission = nil
        }
    }

    // MARK: - rvb-5: one write per batch

    /// rvb-5: a multi-select is recorded in one write and cleared in one, never one write per episode.
    func test_aMultiSelectMarkAsUnplayed_recordsInOneWrite_andClearsWhatLandedInOne() async throws {
        let urls = (1...4).map { "https://offline-unmark.example.com/also-\($0).mp3" }
        let others = urls.enumerated().map { n, url -> Episode in
            let other = Episode(guid: "offline-unmark-\(n)", title: "Also heard \(n)", audioUrl: url, pubDate: Date(),
                                durationSeconds: 3600, podcast: podcast)
            other.isPlayed = true
            context.insert(other)
            return other
        }
        try context.save()
        manager.loadSubscriptions()
        await spy.setOffline(false)
        let sync = manager.episodeActionSync!
        let before = sync.pendingUncompleteWriteCount

        manager.markEpisodesAsUnplayed([episode()] + others, for: podcast)

        XCTAssertEqual(sync.pendingUncompleteWriteCount - before, 1, "five episodes recorded in one write")
        for url in [audioUrl] + urls { await waitForRelistenWrite(url) }
        let landed = await spy.landedUncompletes
        XCTAssertEqual(landed.count, 5)
        XCTAssertEqual(sync.pendingUncompleteWriteCount - before, 2, "and the five that landed cleared in one more")
        XCTAssertTrue(storedOwed().isEmpty)
    }

    // MARK: - Ordering against a later Mark as Played

    func test_Scenario_unmarkThenMarkPlayedOffline_bothReplayWithTheirOwnStamps() async throws {
        manager.markEpisodeAsUnplayed(podcastUrl: feedUrl, episodeGuid: guid)
        await waitForRelistenWrite()
        let unmarkedAt = try XCTUnwrap(storedOwed()[guid]?.stamp)
        let playedAt = unmarkedAt.addingTimeInterval(60)
        // Queued in the completion outbox: its gate is `recordsPlayStateForUpload` (a wired client), whatever the network does.
        manager.markEpisodeAsPlayed(podcastUrl: feedUrl, episodeGuid: guid, eventTime: playedAt)

        await spy.setOffline(false)
        await manager.drainPendingHiddenAndFavoritePushes(using: spy)
        await manager.drainCompletionOutbox(using: spy, baselines: playerManager.playbackBaselines)

        let uncompleteStamp = await spy.landedUncompletes.first { $0.url == audioUrl }?.stamp
        let completionStamp = await spy.completions.first { $0.url == audioUrl }?.stamp
        XCTAssertEqual(uncompleteStamp, unmarkedAt)
        XCTAssertEqual(completionStamp, playedAt, "the server orders the two by stamp, so played (the later act) stands")
    }

    // MARK: - A window pulled before the landing cannot speak for the episode

    /// After a relaunch (or once the ten-minute relisten note has lapsed) the owed entry is the only record of an offline un-mark.
    /// This cycle's window was pulled before the un-complete landed, so its completion is the state the un-mark takes back:
    /// neither Step 3b (before the refresh) nor Step 5e (after the drain delivered it) may re-mark it played or prune it.
    func test_Scenario_afterARelaunch_aWindowPulledBeforeTheUnmarkLanded_neverReMarksItPlayed() async throws {
        let unmarkedAt = Date().addingTimeInterval(-3600)
        manager.markEpisodeAsUnplayedLocally(podcastUrl: feedUrl, episodeGuid: guid)   // the row the tap left; no relisten note
        manager.episodeActionSync.recordPendingUncomplete(guid: guid, owedEntry(unmarkedAt))  // what the relaunch reads back
        audioManager.replaceQueueWithoutMembershipChange([try XCTUnwrap(QueueItem.from(episode: episode()))])
        let window = EpisodeActionSyncService.PulledWindow(hidden: [], favorite: [], completed: [CompletedStateChange(guid: guid)],
                                                           uncompleted: [], hasMore: false, cursor: nil, pulledAt: Date())

        playerManager.applyPulledWindowToUpNext(window)                                  // Step 3b
        XCTAssertFalse(episode().isPlayed, "Step 3b: its un-complete is still owed")
        XCTAssertEqual(audioManager.queue.map(\.id), [guid], "Step 3b: it stays in Up Next")

        await spy.setOffline(false)
        await ProSyncOrchestrator(client: spy).applyPulledWindowAndCommitCursor(
            window: window, podcastManager: manager, playerManager: playerManager, logLabel: "test")   // Step 5e
        let stamps = await spy.landedUncompletes.map(\.stamp)
        XCTAssertEqual(stamps, [unmarkedAt], "Step 5e's drain sent the owed un-complete first, at the tap's stamp")
        XCTAssertFalse(episode().isPlayed, "Step 5e: the window predates the landing, so its completion stays off")
    }
}

// MARK: - Test doubles

/// Admits a client only once `admit` is set: the Sync Unlock gate, paused until then.
private final class PausingAdmission: SyncAdmission {
    var admit = false
    func admits(_ client: any SyncClient) -> Bool { admit }
    func serverReportedAccountLocked() {}
}

/// A client whose `/playback/uncomplete` and `/playback/sync` fail as an offline device's do, until it is set online.
private actor OfflineUncompleteSpy: SyncClient {
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }

    private var offline = true
    /// Every `/playback/uncomplete` that reached the server, with the event time it carried.
    private(set) var landedUncompletes: [(url: String, guid: String?, stamp: Date?)] = []
    /// Every completed `/playback/sync` that reached the server.
    private(set) var completions: [(url: String, stamp: Date?)] = []
    private var onUncomplete: (@Sendable @MainActor () -> Void)?

    func setOffline(_ value: Bool) { offline = value }
    func reset() {
        offline = true
        landedUncompletes.removeAll()
        completions.removeAll()
        onUncomplete = nil
    }
    /// Runs once, inside the next `uncompletePlayback`, before it answers: a test's way to act while the request is on the wire.
    func setOnUncomplete(_ hook: (@Sendable @MainActor () -> Void)?) { onUncomplete = hook }

    func uncompletePlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?,
                            clientUpdatedAt: Date?) async throws {
        if let hook = onUncomplete {
            onUncomplete = nil
            await hook()
        }
        if offline { throw URLError(.notConnectedToInternet) }
        landedUncompletes.append((url: episodeUrl, guid: episodeGuid, stamp: clientUpdatedAt))
    }

    @discardableResult
    func syncPlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?,
                      positionSec: Double?, durationSec: Double?, nowPlaying: Bool?,
                      completed: Bool?, deviceId: String?, clientUpdatedAt: Date?,
                      baseVersion: Int64?, metadata: PlaybackRowMetadata?) async throws -> ProPlaybackSyncResponse? {
        if offline { throw URLError(.notConnectedToInternet) }
        if completed == true { completions.append((url: episodeUrl, stamp: clientUpdatedAt)) }
        return nil
    }

    func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? { nil }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: items, droppedItems: [])
    }
    func getQueue() async throws -> [QueueSyncItem] { [] }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
}

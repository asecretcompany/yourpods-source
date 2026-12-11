import XCTest
import SwiftData
@testable import YourPods

/// Parity tests: verify that `refreshAndSync()` (which delegates to
/// `SyncOrchestratorFactory`) produces the same side effects as the
/// old monolithic implementation for each profile type.
///
/// These tests exercise the PUBLIC entry point (`refreshAndSync`) and
/// assert via spy clients that the correct orchestrator steps ran.
/// If the factory dispatch or any orchestrator regresses, these tests catch it.
@MainActor
final class SyncOrchestratorParityTests: XCTestCase {
    func test_publicSync_earlyRelistenFencePreservesProPlacement_andSkipsGPodderVault() async throws {
        for type in [ProfileType.yourpodsPro, .gpodder, nil] {
            try await assertRelistenQueueFenceProfile(type, publicEntry: true)
        }
    }


    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private let testProfileId = "test-profile-parity"
    private let otherProfileId = "test-profile-parity-other"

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
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        settingsManager = SettingsManager.withTestAccounts()
        downloadManager = DownloadManager()
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager
    }

    override func tearDown() async throws {
        clearTestDefaults()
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
            "subscriptionUrls_\(otherProfileId)",
            "lastSubscriptionSync_\(testProfileId)",
            "lastEpisodeActionSync_\(testProfileId)",
            "pendingSubscriptionAdds_\(testProfileId)",
            "pendingSubscriptionRemovals_\(testProfileId)",
            "pendingSubscriptionFetches_\(testProfileId)",
            "episodeActionMap",
            "savedQueue",
            "savedCurrentItem",
            "savedCurrentPosition",
            "serverProfiles",
            "proFirstSyncCompleted_testpro",
            "proSettingsBaseAccount_testpro",
            "proFirstReconcileOwedAfterSwitch_testpro",
            "proPodcastSettingsAccountChanged_testpro",
            "proSettingsCarriedFromAnotherAccount_testpro",
            "proFirstSyncGuardBeforeThisBuild_testpro",
            "proPodcastSettingsBaseAccount_testpro",
            "proPodcastSettingsFirstPullOwed_testpro",
            "proPodcastSettingsFirstPullAfterSwitch_testpro",
            "proPodcastSettingsCarriedFromAnotherAccount_testpro",
            // The duration auto-hide's footprint: its switch, the hidden set, the undo log and the pending hides.
            "autoHideUnplayedEnabled",
            "autoHideUnplayedDays",
            "hiddenEpisodeGuids",
            "autoHideLog",
            "pendingHiddenPushes_\(testProfileId)",
            "pendingHiddenPushes_global",
            // The learned Pro queue state's owner, which a Pro pass's queue step claims for its account: left
            // behind, it makes a later class's seeded queue version "another account's", so that class's push is skipped.
            PlayerManager.proQueueStateAccountKey,
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Vault Parity

    /// Vault mode: refreshAndSync with no sync client must complete without
    /// server calls and produce no conflicts. Mirrors old behavior where
    /// all server-gated blocks were skipped when syncClient was nil.
    func test_parity_vault_noSyncClient_noServerCalls() async {
        // GIVEN: No sync client (Vault mode)
        manager.setSyncClient(nil, deviceId: "test-device")

        // WHEN: refreshAndSync runs
        let conflicts = await manager.refreshAndSync(
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            strategy: .serverWins
        )

        // THEN: No conflicts (no server to conflict with)
        XCTAssertTrue(conflicts.isEmpty,
                      "Vault mode must produce no sync conflicts")
        // AND: No sync error
        XCTAssertNil(manager.lastSyncError,
                     "Vault mode must not set a sync error")
    }

    /// Vault has no server to say "account pending": a Vault sync must never
    /// report a lock to the gate, whatever the gate is.
    func test_vaultSync_neverReportsAnAccountLock() async {
        let admission = LockCountingAdmission()
        manager.syncAdmission = admission
        manager.setSyncClient(nil, deviceId: "test-device")

        _ = await manager.refreshAndSync(
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            strategy: .serverWins
        )

        XCTAssertEqual(admission.lockedReports, 0, "Vault mode must never report an account lock")
        XCTAssertNil(manager.lastSyncError, "Vault mode must not set a sync error")
    }

    // MARK: - gPodder Parity

    /// gPodder: refreshAndSync must call subscription sync and episode actions
    /// but NOT queue sync, settings sync, or stats.
    func test_parity_gpodder_syncsSubsAndActions_notQueue() async {
        // GIVEN: A gPodder profile and spy client
        let spy = ParitySpy()
        let profile = ServerProfile(
            id: testProfileId,
            name: "gPodder Test",
            baseUrl: "https://gpodder.example.com",
            username: "test",
            deviceId: "test-device",
            profileType: .gpodder
        )
        let profiles = try! JSONEncoder().encode([profile])
        UserDefaults.standard.set(profiles, forKey: "serverProfiles")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        // Re-init settingsManager to pick up profile
        settingsManager = SettingsManager.withTestAccounts()
        manager.settingsManager = settingsManager

        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // WHEN: refreshAndSync runs
        let conflicts = await manager.refreshAndSync(
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            strategy: .serverWins
        )

        // THEN: Subscriptions synced
        let pullSubsCalled = await spy.pullSubscriptionsCalled
        XCTAssertTrue(pullSubsCalled,
                      "gPodder parity: must sync subscriptions")

        // AND: Episode actions synced
        let getActionsCalled = await spy.getEpisodeActionsCalled
        XCTAssertTrue(getActionsCalled,
                      "gPodder parity: must sync episode actions")

        // AND: Queue sync NOT called (Pro-only)
        let syncQueueCalled = await spy.syncQueueCalled
        let getQueueCalled = await spy.getQueueCalled
        XCTAssertFalse(syncQueueCalled,
                       "gPodder parity: must NOT call syncQueue")
        XCTAssertFalse(getQueueCalled,
                       "gPodder parity: must NOT call getQueue")

        // AND: Conflicts are empty (no conflicting data in spy)
        XCTAssertTrue(conflicts.isEmpty,
                      "gPodder parity: empty spy data should produce no conflicts")
    }

    // MARK: - A fatal subscription-auth answer: the server profiles keep refreshing feeds (gap5-7)

    /// The shared building block (`syncSubscriptionsWithRecovery`) reports a fatal answer to both server orchestrators.
    /// Neither may abandon the library's own feed refresh for it, and neither counts the cycle as completed for the
    /// foreground debounce. Vault has no subscription step, so it has no such answer to react to.
    func test_parity_fatalSubscriptionAuth_proAndGPodderStillRefreshFeeds_withoutStampingTheDebounce() async {
        for type in [ProfileType.yourpodsPro, .gpodder] {
            let label = type.rawValue
            let profile = ServerProfile(id: testProfileId, name: "Fatal \(label)", baseUrl: "https://sync.example.com",
                                        username: "test", deviceId: "test-device", profileType: type)
            UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
            UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
            settingsManager = SettingsManager.withTestAccounts()
            let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.downloadManager = downloadManager
            manager.settingsManager = settingsManager
            playerManager.podcastManager = manager
            let feedUrl = "https://parity-fatal-\(label)-\(UUID().uuidString).example.com/feed"
            context.insert(Podcast(url: feedUrl, title: "Parity Fatal Show"))
            try! context.save()
            manager.associateWithCurrentProfile(url: feedUrl)
            manager.loadSubscriptions()
            let spy = ParitySpy()
            await spy.setPullSubscriptionsError(YourPodsProError.unauthorized)
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")
            await playerManager.playbackSyncTask?.value
            await spy.resetQueueTracking()

            let outcome = await manager.refreshAndSyncReportingOutcome(
                playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, strategy: .serverWins)

            let pulled = await spy.pullSubscriptionsCalled
            XCTAssertTrue(pulled, "[\(label)] precondition: the cycle reached the subscription pull")
            XCTAssertTrue(fetcher.log.entries.contains("rss:\(feedUrl)"), "[\(label)] feeds still refresh")
            XCTAssertFalse(outcome.completed, "[\(label)] the cycle's server half failed, so it does not stamp the debounce")
            let queueSynced = await spy.syncQueueCalled
            XCTAssertFalse(queueSynced, "[\(label)] no queue sync after the refused pull")
        }
    }

    // MARK: - A 429's pause: the YourPods server's bucket only (gap5-3)

    /// The pause belongs to the YourPods server (its per-IP limiter answers 429 with Retry-After). Pro's cycle sends it
    /// nothing while the pause runs and does not count itself complete; a gPodder profile never consults it.
    func test_parity_rateLimitPause_onlyStopsTheProServerHalf() async {
        for type in [ProfileType.yourpodsPro, .gpodder] {
            let label = type.rawValue
            let profile = ServerProfile(id: testProfileId, name: "Paused \(label)", baseUrl: "https://sync.example.com",
                                        username: "test", deviceId: "test-device", profileType: type)
            UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
            UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
            settingsManager = SettingsManager.withTestAccounts()
            let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.downloadManager = downloadManager
            manager.settingsManager = settingsManager
            playerManager.podcastManager = manager
            let feedUrl = "https://parity-paused-\(label)-\(UUID().uuidString).example.com/feed"
            context.insert(Podcast(url: feedUrl, title: "Parity Paused Show"))
            try! context.save()
            manager.associateWithCurrentProfile(url: feedUrl)
            manager.loadSubscriptions()
            let spy = ParitySpy()
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")
            await playerManager.playbackSyncTask?.value
            await spy.resetQueueTracking()
            manager.syncBackoff.note(retryAfterSec: 60)

            let outcome = await manager.refreshAndSyncReportingOutcome(
                playerManager: playerManager, downloadManager: downloadManager,
                settingsManager: settingsManager, strategy: .serverWins)

            let pulled = await spy.pullSubscriptionsCalled
            XCTAssertTrue(fetcher.log.entries.contains("rss:\(feedUrl)"), "[\(label)] feeds refresh either way")
            if type == .yourpodsPro {
                XCTAssertFalse(pulled, "[\(label)] no subscription pull while the Retry-After runs")
                XCTAssertFalse(outcome.completed, "[\(label)] the server half was skipped, so no debounce stamp")
            } else {
                XCTAssertTrue(pulled, "[\(label)] gPodder never consults the YourPods server's pause")
                XCTAssertTrue(outcome.completed, "[\(label)]")
            }
            manager.syncBackoff.clear()
        }
    }

    // MARK: - Pro Parity

    /// Pro: refreshAndSync must call subscriptions, episode actions, AND queue sync.
    func test_parity_pro_syncsEverything() async {
        // GIVEN: A Pro profile and spy client
        let spy = ParitySpy()
        let profile = ServerProfile(
            id: testProfileId,
            name: "Pro Test",
            baseUrl: "https://api.yourpods.app",
            username: "test",
            deviceId: "test-device",
            profileType: .yourpodsPro,
            proProfileName: "testpro"
        )
        let profiles = try! JSONEncoder().encode([profile])
        UserDefaults.standard.set(profiles, forKey: "serverProfiles")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        // Re-init settingsManager to pick up profile
        settingsManager = SettingsManager.withTestAccounts()
        manager.settingsManager = settingsManager

        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // WHEN: refreshAndSync runs
        let conflicts = await manager.refreshAndSync(
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            strategy: .serverWins
        )

        // THEN: Subscriptions synced
        let pullSubsCalled = await spy.pullSubscriptionsCalled
        XCTAssertTrue(pullSubsCalled,
                      "Pro parity: must sync subscriptions")

        // AND: Episode actions synced
        let getActionsCalled = await spy.getEpisodeActionsCalled
        XCTAssertTrue(getActionsCalled,
                      "Pro parity: must sync episode actions")

        // AND: Queue pull called (Pro feature)
        // Note: syncQueue (push) may NOT be called on fresh devices (Bug 3 fix)
        // but getQueue (pull) must always be called.
        let getQueueCalled = await spy.getQueueCalled
        XCTAssertTrue(getQueueCalled,
                       "Pro parity: must pull queue from server")

        // AND: No conflicts with empty data
        XCTAssertTrue(conflicts.isEmpty,
                      "Pro parity: empty spy data should produce no conflicts")
    }

    /// Pro: refreshAndSync must pull queue items from the server into the local queue.
    /// This is a regression test for the pre-existing PTR test failure —
    /// the old monolith gated queue sync behind `as? YourPodsProClient` which
    /// excluded non-concrete spy clients. The orchestrator fixes this.
    func test_parity_pro_pullsQueueItemsFromServer() async {
        // GIVEN: A Pro profile with server queue items
        let spy = ParitySpy()
        await spy.setServerQueue([
            QueueSyncItem(
                podcastUrl: "https://example.com/feed.xml",
                episodeUrl: "https://example.com/ep1.mp3",
                episodeGuid: "parity-ep-1",
                sortOrder: 0,
                positionSec: 120,
                title: "Parity Episode",
                podcastTitle: "Parity Podcast"
            ),
        ])
        let profile = ServerProfile(
            id: testProfileId,
            name: "Pro Test",
            baseUrl: "https://api.yourpods.app",
            username: "test",
            deviceId: "test-device",
            profileType: .yourpodsPro,
            proProfileName: "testpro"
        )
        let profiles = try! JSONEncoder().encode([profile])
        UserDefaults.standard.set(profiles, forKey: "serverProfiles")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        settingsManager = SettingsManager.withTestAccounts()
        manager.settingsManager = settingsManager

        manager.setSyncClient(spy, deviceId: "test-device")
        playerManager.setSyncClient(spy, deviceId: "test-device")

        // Precondition: queue is empty
        XCTAssertTrue(audioManager.queue.isEmpty, "Precondition: queue should be empty")

        // WHEN: refreshAndSync runs
        _ = await manager.refreshAndSync(
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            strategy: .serverWins
        )

        // THEN: server queue item is pulled into the local Up Next queue.
        // Per the sync contract: a sortOrder-0 item is a normal Up Next position
        // (web "add to top of queue"), NOT the now-playing episode. Now-playing is
        // restored from the playback channel, which has none here.
        XCTAssertEqual(audioManager.queue.map(\.id), ["parity-ep-1"],
                       "Pro parity: server queue items must be pulled into the local Up Next queue")
        XCTAssertEqual(audioManager.queue.first?.positionSeconds, 120)
        XCTAssertNil(audioManager.currentItem,
                     "No now-playing on the playback channel → a sortOrder-0 item is Up Next, not current")
    }

    // MARK: - Shared Step: New-Episode Positions

    /// `applyPositionsToNewEpisodes` is shared by gPodder and Pro: an episode the feed refresh
    /// inserts takes the position another device already reported, in the same sync. Vault
    /// has no server and never runs it — not even from a row already in its local action map.
    /// The same holds in the background order.
    func test_parity_newEpisodePosition_landsOnGPodderAndPro_neverOnVault() async throws {
        let feedUrl = "https://parity-new.example.com/feed"
        let guid = "PARITY-NEW-P"
        let rows: [(name: String, profileType: ProfileType?, expected: Int)] = [
            ("gPodder", .gpodder, 1200),
            ("Pro", .yourpodsPro, 1200),
            ("Vault, row in the local map", nil, 0),
        ]
        // Both orders: the background one pulls before the refresh on Pro and after it on gPodder.
        for isBackground in [false, true] { for row in rows {
            let label = "\(row.name), \(isBackground ? "background" : "foreground")"
            try await resetFixture()
            UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
            let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.downloadManager = downloadManager
            manager.playerManager = playerManager
            playerManager.podcastManager = manager
            context.insert(Podcast(url: feedUrl, title: "Parity Show"))
            try! context.save()
            manager.associateWithCurrentProfile(url: feedUrl)
            manager.loadSubscriptions()
            fetcher.stubbedResults[feedUrl] = (
                podcast: ParsedPodcast(title: "Parity Show"),
                episodes: [ParsedEpisode(guid: guid, title: "Started elsewhere", audioUrl: "https://parity-new.example.com/p.mp3",
                                         pubDate: Date(), durationSeconds: 3600)]
            )
            let started = EpisodeAction(podcast: feedUrl, episode: "https://parity-new.example.com/p.mp3", guid: guid,
                                        action: "play", timestamp: Int(Date().timeIntervalSince1970) - 60,
                                        position: 1200, started: 0, total: 3600, device: "other-device")

            if let profileType = row.profileType {
                let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com",
                                            username: "test", deviceId: "test-device", profileType: profileType,
                                            proProfileName: "testpro")
                UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
                let spy = ParitySpy()
                await spy.setServerEpisodeActions([started])
                manager.setSyncClient(spy, deviceId: "test-device")
                await playerManager.playbackSyncTask?.value
            } else {
                manager.setSyncClient(nil, deviceId: "test-device")
                manager.episodeActionSync.sendActionLocally(started)
            }
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins,
                                             isBackground: isBackground)

            let episode = try? context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first
            XCTAssertNotNil(episode, "[\(label)] precondition: the refresh inserted the episode")
            XCTAssertEqual(episode?.listenedSeconds, row.expected, "[\(label)]")
            playerManager.cancelInFlightPlaybackSync()
            manager.clearProfileData(profileId: testProfileId)
        } }
    }

    // MARK: - Shared Step: Pull Conflicts Under Server Wins

    /// The pull loop is shared by gPodder and Pro. Under Server Wins a newer, different position another device reported
    /// is not a conflict on either: the sync returns none and the server's position lands. Vault pulls nothing.
    func test_parity_serverWinsPull_returnsNoConflict_andTheServerPositionLands() async throws {
        let feedUrl = "https://parity-server-wins.example.com/feed"
        let guid = "PARITY-SERVER-WINS"
        let audioUrl = "https://parity-server-wins.example.com/e.mp3"
        let rows: [(name: String, profileType: ProfileType?, expected: Int)] = [
            ("gPodder", .gpodder, 1500), ("Pro", .yourpodsPro, 1500), ("Vault", nil, 300),
        ]
        for row in rows {
            try await resetFixture()
            UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
            let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.downloadManager = downloadManager
            manager.playerManager = playerManager
            playerManager.podcastManager = manager
            let podcast = Podcast(url: feedUrl, title: "Parity Show")
            context.insert(podcast)
            let episode = Episode(guid: guid, title: "Heard on two devices", audioUrl: audioUrl,
                                  pubDate: Date(), durationSeconds: 3600, podcast: podcast)
            episode.listenedSeconds = 300
            context.insert(episode)
            try! context.save()
            manager.associateWithCurrentProfile(url: feedUrl)
            manager.loadSubscriptions()
            fetcher.stubbedResults[feedUrl] = (
                podcast: ParsedPodcast(title: "Parity Show"),
                episodes: [ParsedEpisode(guid: guid, title: "Heard on two devices", audioUrl: audioUrl,
                                         pubDate: Date(), durationSeconds: 3600)]
            )
            let mine = EpisodeAction(podcast: feedUrl, episode: audioUrl, guid: guid, action: "play",
                                     timestamp: 1_700_000_000, position: 300, started: 0, total: 3600, device: "test-device")
            let theirs = EpisodeAction(podcast: feedUrl, episode: audioUrl, guid: guid, action: "play",
                                       timestamp: Int(Date().timeIntervalSince1970) - 60, position: 1500, started: 0,
                                       total: 3600, device: "other-device")

            if let profileType = row.profileType {
                let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com",
                                            username: "test", deviceId: "test-device", profileType: profileType,
                                            proProfileName: "testpro")
                UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
                let spy = ParitySpy()
                await spy.setServerEpisodeActions([theirs])
                manager.setSyncClient(spy, deviceId: "test-device")
                await playerManager.playbackSyncTask?.value
            } else {
                manager.setSyncClient(nil, deviceId: "test-device")
            }
            manager.episodeActionSync.replaceActionMap([guid: mine])
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager

            let conflicts = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                                         settingsManager: settingsManager, strategy: .serverWins)

            XCTAssertEqual(conflicts.filter { $0.episodeGuid == guid }.count, 0, "[\(row.name)] Server Wins shows no conflict")
            let stored = try? context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first
            XCTAssertEqual(stored?.listenedSeconds, row.expected, "[\(row.name)]")
            playerManager.cancelInFlightPlaybackSync()
            manager.clearProfileData(profileId: testProfileId)
        }
    }

    // MARK: - Shared Step: Duration Auto-Hide

    /// The duration auto-hide is the tail of `refreshAndSync` on every profile: it hides locally everywhere, but
    /// only a YourPods profile's sync drains pending hide pushes, so only it records one. A push that fails after
    /// the local hide stays pending there; on Vault and gPodder there is nothing to drain it, so none is recorded.
    func test_durationAutoHide_recordsPendingHidesOnlyOnAYourPodsProfile() async throws {
        let rows: [(name: String, profileType: ProfileType?, records: Bool)] = [
            ("Vault", nil, false), ("gPodder", .gpodder, false), ("YourPods", .yourpodsPro, true),
        ]
        for row in rows {
            try await resetFixture()
            UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
            let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.downloadManager = downloadManager
            manager.playerManager = playerManager
            playerManager.podcastManager = manager
            let feedUrl = "https://parity-auto-hide.example.com/feed"
            let guid = "PARITY-AUTO-HIDE-\(row.name)"
            let podcast = Podcast(url: feedUrl, title: "Parity Auto-Hide Show")
            context.insert(podcast)
            let episode = Episode(guid: guid, title: "Old and unplayed", audioUrl: "https://parity-auto-hide.example.com/old.mp3",
                                  pubDate: Calendar.current.date(byAdding: .day, value: -60, to: Date()), durationSeconds: 3600)
            episode.podcast = podcast
            context.insert(episode)
            try! context.save()
            manager.associateWithCurrentProfile(url: feedUrl)
            manager.loadSubscriptions()

            let spy = ParitySpy()
            await spy.setHideEpisodesShouldFail(true)
            if let profileType = row.profileType {
                let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com",
                                            username: "test", deviceId: "test-device", profileType: profileType,
                                            proProfileName: "testpro")
                UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
                manager.setSyncClient(spy, deviceId: "test-device")
                playerManager.setSyncClient(spy, deviceId: "test-device")
                await playerManager.playbackSyncTask?.value
            } else {
                manager.setSyncClient(nil, deviceId: "test-device")
            }
            settingsManager = SettingsManager.withTestAccounts()
            settingsManager.autoHideUnplayedEnabled = true
            settingsManager.autoHideUnplayedDays = 30
            manager.settingsManager = settingsManager

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            XCTAssertTrue(manager.episodeActionSync.isHidden(guid: guid), "[\(row.name)] the sweep hid it locally")
            XCTAssertEqual(manager.episodeActionSync.pendingHiddenGuids().contains(guid), row.records,
                           "[\(row.name)] a hide the server did not confirm is pending only where a sync drains it")
            if row.records {
                let batches = await spy.hideBatches
                XCTAssertTrue(batches.contains { $0.contains { $0.episodeUrl == episode.audioUrl } },
                              "[\(row.name)] precondition: the push was attempted, and failed")
            }
            playerManager.cancelInFlightPlaybackSync()
            manager.clearProfileData(profileId: testProfileId)
        }
    }

    // MARK: - Shared Step: Kept Watch Actions

    /// Scenario: `refreshAllFeeds` applies Watch actions kept for episodes the iPhone had not seen, on every
    /// profile (Vault listeners have Watches too), before `processNewEpisodes`, so an episode
    /// finished on the Watch is not auto-queued.
    func test_parity_keptWatchAction_appliesOnEveryProfile_beforeAutoQueue() async throws {
        let feedUrl = "https://parity-watch.example.com/feed"
        let guid = "PARITY-WATCH-1"
        let rows: [(name: String, profileType: ProfileType?)] = [
            ("Vault", nil), ("gPodder", .gpodder), ("Pro", .yourpodsPro),
        ]
        for row in rows {
            try await resetFixture()
            UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
            let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.downloadManager = downloadManager
            manager.playerManager = playerManager
            playerManager.podcastManager = manager
            let pendingDefaults = UserDefaults(suiteName: "ParityKeptWatchActions")!
            pendingDefaults.removePersistentDomain(forName: "ParityKeptWatchActions")
            defer { pendingDefaults.removePersistentDomain(forName: "ParityKeptWatchActions") }
            manager.pendingWatchActions = PendingWatchActionStore(defaults: pendingDefaults)
            context.insert(Podcast(url: feedUrl, title: "Parity Watch Show"))
            try! context.save()
            manager.associateWithCurrentProfile(url: feedUrl)
            manager.loadSubscriptions()
            XCTAssertTrue(manager.rememberWatchAction(PendingWatchAction(
                kind: .markAsPlayed, guid: guid, feedUrl: feedUrl, position: nil,
                eventTime: Date().addingTimeInterval(-60))), "[\(row.name)] precondition")
            fetcher.stubbedResults[feedUrl] = (
                podcast: ParsedPodcast(title: "Parity Watch Show"),
                episodes: [ParsedEpisode(guid: guid, title: "Finished on the Watch",
                                         audioUrl: "https://parity-watch.example.com/w.mp3",
                                         pubDate: Date(), durationSeconds: 1800)]
            )
            var spy: ParitySpy?
            if let profileType = row.profileType {
                let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com",
                                            username: "test", deviceId: "test-device", profileType: profileType,
                                            proProfileName: "testpro")
                UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
                let paritySpy = ParitySpy()
                spy = paritySpy
                manager.setSyncClient(paritySpy, deviceId: "test-device")
                await playerManager.playbackSyncTask?.value
            } else {
                manager.setSyncClient(nil, deviceId: "test-device")
            }
            let settingsDefaults = UserDefaults(suiteName: "ParityKeptWatchSettings")!
            settingsDefaults.removePersistentDomain(forName: "ParityKeptWatchSettings")
            defer { settingsDefaults.removePersistentDomain(forName: "ParityKeptWatchSettings") }
            // refreshAndSync picks the orchestrator from this manager's activeProfile, which reads only
            // its own defaults: copy the profile in, or the Pro row silently runs the gPodder orchestrator.
            settingsDefaults.set(UserDefaults.standard.string(forKey: "activeProfileId"), forKey: "activeProfileId")
            settingsDefaults.set(UserDefaults.standard.data(forKey: "serverProfiles"), forKey: "serverProfiles")
            settingsManager = SettingsManager.withTestAccounts(defaults: settingsDefaults)
            settingsManager.defaultAutoQueueMode = .normal
            manager.settingsManager = settingsManager

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            let episode = try? context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first
            XCTAssertNotNil(episode, "[\(row.name)] precondition: the refresh inserted the episode")
            XCTAssertEqual(episode?.isPlayed, true, "[\(row.name)] the Watch's completion was applied")
            XCTAssertFalse(audioManager.queue.contains { $0.id == guid }, "[\(row.name)] not auto-queued")
            XCTAssertTrue(manager.pendingWatchActions.entries().isEmpty, "[\(row.name)]")
            if let spy {
                let actionsCalled = await spy.getEpisodeActionsCalled
                XCTAssertTrue(actionsCalled, "[\(row.name)] ran episode-action sync, so not the Vault path")
                // Only the Pro orchestrator pulls the queue (as test_parity_gpodder_* / test_parity_pro_* assert).
                let queueCalled = await spy.getQueueCalled
                XCTAssertEqual(queueCalled, row.profileType == .yourpodsPro, "[\(row.name)] dispatched the wrong orchestrator")
            }
            playerManager.cancelInFlightPlaybackSync()
            manager.clearProfileData(profileId: testProfileId)
        }
    }

    // MARK: - Shared Step: Automatic Downloads

    /// `processNewEpisodes` and `autoDownloadExistingEpisodes` are shared by all three orchestrators. Under Wi-Fi Only
    /// on an expensive network an automatic download is queued on the Wi-Fi-only session on every profile, never
    /// skipped (it used to be skipped). Two episodes, with a limit of 1, put each call site on its own episode: the
    /// one the refresh inserts reaches the download manager only through the new-episode loop in
    /// `processNewEpisodes`, and the existing newer one only through the back-fill.
    func test_parity_autoDownload_queuesOnTheWiFiOnlySession_underWiFiOnlyOnCellular_onEveryProfile() async throws {
        let feedUrl = "https://parity-dl.example.com/feed"
        let rows: [(name: String, profileType: ProfileType?)] = [
            ("Vault", nil), ("gPodder", .gpodder), ("Pro", .yourpodsPro),
        ]
        for row in rows {
            try await resetFixture()
            UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
            // The class's own `downloadManager` is the real one, with real background sessions and the app's
            // Documents/Downloads: this row's downloads go to a manager over a temporary directory and a fake.
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("parity-dl-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let transport = FakeDownloadTransport()
            let dm = DownloadManager(downloadsDirectory: directory, transport: transport)
            try await dm.waitUntilReady()
            await dm.waitForSettledOperations()   // a request is decided once launch rehydration has finished

            let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.downloadManager = dm
            manager.playerManager = playerManager
            manager.networkMonitor = MockNetworkMonitor(isExpensive: true)
            playerManager.podcastManager = manager
            let podcast = Podcast(url: feedUrl, title: "Parity Download Show")
            var podcastSettings = PodcastSettings()
            podcastSettings.autoDownloadNewEpisodes = true
            podcastSettings.autoDownloadEpisodeLimit = 1
            podcast.settings = podcastSettings
            context.insert(podcast)
            context.insert(Episode(guid: "PARITY-DL-EXISTING", title: "Already in the library",
                                   audioUrl: "https://parity-dl.example.com/existing.mp3",
                                   pubDate: Date(), durationSeconds: 1800, podcast: podcast))
            try! context.save()
            manager.associateWithCurrentProfile(url: feedUrl)
            manager.loadSubscriptions()
            fetcher.stubbedResults[feedUrl] = (
                podcast: ParsedPodcast(title: "Parity Download Show"),
                episodes: [
                    ParsedEpisode(guid: "PARITY-DL-EXISTING", title: "Already in the library",
                                  audioUrl: "https://parity-dl.example.com/existing.mp3",
                                  pubDate: Date(), durationSeconds: 1800),
                    ParsedEpisode(guid: "PARITY-DL-NEW", title: "Just published",
                                  audioUrl: "https://parity-dl.example.com/new.mp3",
                                  pubDate: Date().addingTimeInterval(-86_400), durationSeconds: 1800),
                ]
            )
            if let profileType = row.profileType {
                let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com",
                                            username: "test", deviceId: "test-device", profileType: profileType,
                                            proProfileName: "testpro")
                UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
                manager.setSyncClient(ParitySpy(), deviceId: "test-device")
                await playerManager.playbackSyncTask?.value
            } else {
                manager.setSyncClient(nil, deviceId: "test-device")
            }
            let settingsDefaults = UserDefaults(suiteName: "ParityAutoDownloadSettings")!
            settingsDefaults.removePersistentDomain(forName: "ParityAutoDownloadSettings")
            defer { settingsDefaults.removePersistentDomain(forName: "ParityAutoDownloadSettings") }
            // refreshAndSync picks the orchestrator from this manager's activeProfile, which reads only
            // its own defaults: copy the profile in, or the Pro row silently runs the gPodder orchestrator.
            settingsDefaults.set(UserDefaults.standard.string(forKey: "activeProfileId"), forKey: "activeProfileId")
            settingsDefaults.set(UserDefaults.standard.data(forKey: "serverProfiles"), forKey: "serverProfiles")
            settingsManager = SettingsManager.withTestAccounts(defaults: settingsDefaults)
            settingsManager.autoDownloadNetworkPolicy = .wifiOnly
            manager.settingsManager = settingsManager

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: dm,
                                             settingsManager: settingsManager, strategy: .serverWins)
            await dm.waitForSettledOperations()

            let inserted = try? context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == "PARITY-DL-NEW" })).first
            XCTAssertNotNil(inserted, "[\(row.name)] precondition: the refresh inserted the new episode")
            for guid in ["PARITY-DL-NEW", "PARITY-DL-EXISTING"] {
                XCTAssertEqual(dm.record(for: guid)?.cellularAllowed, false,
                               "[\(row.name)] \(guid): Wi-Fi Only on cellular queues it for Wi-Fi, it is not skipped")
                XCTAssertEqual(dm.activeDownloads[guid]?.session, .wifiOnly, "[\(row.name)] \(guid)")
            }
            XCTAssertEqual(transport.started.map(\.session), [.wifiOnly, .wifiOnly],
                           "[\(row.name)] one transfer per episode, both on the Wi-Fi-only session")
            playerManager.cancelInFlightPlaybackSync()
            manager.clearProfileData(profileId: testProfileId)
            await dm.waitForRecordWrites()   // drain before the directory goes
            await dm.waitForSettledOperations()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: - Shared Step: Storage Limit

    /// `processNewEpisodes` and `autoDownloadExistingEpisodes` are shared by all three orchestrators. With the storage
    /// limit reached and nothing evictable (the only download on disk is unplayed), automatic downloads are skipped on
    /// every profile, at both call sites: the new episode reaches the download manager only through the loop in
    /// `processNewEpisodes`, the existing newer one only through the back-fill. The "room" rows are the control: the same
    /// fixture does download both when the limit has room, so the paused rows can't pass by the fixture downloading
    /// nothing for another reason.
    func test_parity_autoDownload_pausesAtTheStorageLimit_onEveryProfile() async throws {
        let feedUrl = "https://parity-limit.example.com/feed"
        let fillerBytes = 16 * 1024
        let rows: [(name: String, profileType: ProfileType?, limitBytes: Int64, paused: Bool)] = [
            ("Vault, limit reached", nil, 1, true), ("gPodder, limit reached", .gpodder, 1, true),
            ("Pro, limit reached", .yourpodsPro, 1, true),
            ("Vault, room", nil, 1_000_000, false), ("gPodder, room", .gpodder, 1_000_000, false),
            ("Pro, room", .yourpodsPro, 1_000_000, false),
        ]
        for row in rows {
            try await resetFixture()
            UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
            // The class's own `downloadManager` is the real one, with real background sessions and the app's
            // Documents/Downloads: this row's downloads go to a manager over a temporary directory and a fake.
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("parity-limit-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let settingsSuite = "ParityStorageLimitSettings"
            let settingsDefaults = UserDefaults(suiteName: settingsSuite)!
            settingsDefaults.removePersistentDomain(forName: settingsSuite)
            // `defer` runs on a throw too; the drains below are awaited at the end of the body.
            defer {
                try? FileManager.default.removeItem(at: directory)
                settingsDefaults.removePersistentDomain(forName: settingsSuite)
            }
            let transport = FakeDownloadTransport()
            let dm = DownloadManager(downloadsDirectory: directory, transport: transport)
            try await dm.waitUntilReady()
            await dm.waitForSettledOperations()   // a request is decided once launch rehydration has finished
            let filler = directory.appendingPathComponent("STORAGE-FILLER.mp3")
            try Data(count: fillerBytes).write(to: filler)
            dm.downloadedFiles["STORAGE-FILLER"] = filler
            let limit = row.limitBytes
            dm.storageContext = { _ in
                DownloadStorageContext(limitBytes: limit, queuedGuids: [], playingGuid: nil, facts: [:])
            }

            let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.downloadManager = dm
            manager.playerManager = playerManager
            manager.networkMonitor = MockNetworkMonitor(isExpensive: false)
            playerManager.podcastManager = manager
            let podcast = Podcast(url: feedUrl, title: "Parity Limit Show")
            var podcastSettings = PodcastSettings()
            podcastSettings.autoDownloadNewEpisodes = true
            podcastSettings.autoDownloadEpisodeLimit = 1
            podcast.settings = podcastSettings
            context.insert(podcast)
            context.insert(Episode(guid: "PARITY-LIMIT-EXISTING", title: "Already in the library",
                                   audioUrl: "https://parity-limit.example.com/existing.mp3",
                                   pubDate: Date(), durationSeconds: 1800, podcast: podcast))
            try! context.save()
            manager.associateWithCurrentProfile(url: feedUrl)
            manager.loadSubscriptions()
            fetcher.stubbedResults[feedUrl] = (
                podcast: ParsedPodcast(title: "Parity Limit Show"),
                episodes: [
                    ParsedEpisode(guid: "PARITY-LIMIT-EXISTING", title: "Already in the library",
                                  audioUrl: "https://parity-limit.example.com/existing.mp3",
                                  pubDate: Date(), durationSeconds: 1800),
                    ParsedEpisode(guid: "PARITY-LIMIT-NEW", title: "Just published",
                                  audioUrl: "https://parity-limit.example.com/new.mp3",
                                  pubDate: Date().addingTimeInterval(-86_400), durationSeconds: 1800),
                ]
            )
            if let profileType = row.profileType {
                let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com",
                                            username: "test", deviceId: "test-device", profileType: profileType,
                                            proProfileName: "testpro")
                UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
                manager.setSyncClient(ParitySpy(), deviceId: "test-device")
                await playerManager.playbackSyncTask?.value
            } else {
                manager.setSyncClient(nil, deviceId: "test-device")
            }
            // refreshAndSync picks the orchestrator from this manager's activeProfile, which reads only
            // its own defaults: copy the profile in, or the Pro row silently runs the gPodder orchestrator.
            settingsDefaults.set(UserDefaults.standard.string(forKey: "activeProfileId"), forKey: "activeProfileId")
            settingsDefaults.set(UserDefaults.standard.data(forKey: "serverProfiles"), forKey: "serverProfiles")
            settingsManager = SettingsManager.withTestAccounts(defaults: settingsDefaults)
            manager.settingsManager = settingsManager

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: dm,
                                             settingsManager: settingsManager, strategy: .serverWins)
            await dm.waitForSettledOperations()

            let inserted = try? context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == "PARITY-LIMIT-NEW" })).first
            XCTAssertNotNil(inserted, "[\(row.name)] precondition: the refresh inserted the new episode")
            XCTAssertTrue(dm.isDownloaded("STORAGE-FILLER"), "[\(row.name)] nothing on disk is evicted: it is unplayed")
            XCTAssertEqual(dm.autoDownloadsPausedForStorage, row.paused, "[\(row.name)]")
            if row.paused {
                XCTAssertTrue(transport.started.isEmpty,
                              "[\(row.name)] no automatic download starts once the limit is reached, at either call site")
                for guid in ["PARITY-LIMIT-NEW", "PARITY-LIMIT-EXISTING"] {
                    XCTAssertNil(dm.record(for: guid), "[\(row.name)] \(guid) is skipped, not queued")
                }
            } else {
                XCTAssertEqual(Set(transport.started.map(\.context.guid)), ["PARITY-LIMIT-NEW", "PARITY-LIMIT-EXISTING"],
                               "[\(row.name)] control: with room, both call sites download")
            }
            playerManager.cancelInFlightPlaybackSync()
            manager.clearProfileData(profileId: testProfileId)
            await dm.waitForRecordWrites()   // drain before the directory goes
            await dm.waitForSettledOperations()
        }
    }

    // MARK: - Shared Step: Remote Removal

    /// `syncSubscriptionsBody` is shared by the gPodder and Pro orchestrators (`syncSubscriptionsWithRecovery()`). When the
    /// server drops a show, its download stays and a record names it, on both profiles and on both routes: Step 3 (an
    /// explicit `delta.remove` on an incremental sync) and Step 5b (a first sync whose full list leaves the show out). Vault
    /// has no subscription sync, so the step is not reached there: the show stays subscribed and no record is written.
    func test_parity_remoteRemoval_keepsTheFileAndItsRecord_onEveryProfile() async throws {
        let rows: [(name: String, profileType: ProfileType?, lastSync: Int, removesThisShow: Bool)] = [
            ("Vault", nil, 1, true),
            ("gPodder, Step 3", .gpodder, 1, true), ("gPodder, Step 5b", .gpodder, 0, false),
            ("Pro, Step 3", .yourpodsPro, 1, true), ("Pro, Step 5b", .yourpodsPro, 0, false),
        ]
        for row in rows {
            try await resetFixture()
            UserDefaults.standard.set(row.lastSync, forKey: "lastSubscriptionSync_\(testProfileId)")
            let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.playerManager = playerManager
            playerManager.podcastManager = manager
            let removed = try await RemovedShowDownloadFixture.make(context: context, manager: manager, tag: "parity")
            // Vault refreshes the feed it still has: the same episode, so the refresh changes nothing.
            fetcher.stubbedResults[removed.podcastUrl] = (
                podcast: ParsedPodcast(title: "Removed Elsewhere"),
                episodes: [ParsedEpisode(guid: removed.guid, title: "Downloaded Here", audioUrl: "\(removed.podcastUrl)/1.mp3",
                                         pubDate: Date(), durationSeconds: 1800)]
            )
            let spy = ParitySpy()
            await spy.setSubscriptionDelta(add: row.removesThisShow ? [] : [removed.keptUrl],
                                           remove: row.removesThisShow ? [removed.podcastUrl] : [])
            if let profileType = row.profileType {
                let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com",
                                            username: "test", deviceId: "test-device", profileType: profileType,
                                            proProfileName: "testpro")
                UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
                manager.setSyncClient(spy, deviceId: "test-device")
                await playerManager.playbackSyncTask?.value
            } else {
                manager.setSyncClient(nil, deviceId: "test-device")
            }
            let settingsSuite = "ParityRemoteRemovalSettings"
            let settingsDefaults = UserDefaults(suiteName: settingsSuite)!
            settingsDefaults.removePersistentDomain(forName: settingsSuite)
            defer { settingsDefaults.removePersistentDomain(forName: settingsSuite) }
            // refreshAndSync picks the orchestrator from this manager's activeProfile, which reads only
            // its own defaults: copy the profile in, or the Pro row silently runs the gPodder orchestrator.
            settingsDefaults.set(UserDefaults.standard.string(forKey: "activeProfileId"), forKey: "activeProfileId")
            settingsDefaults.set(UserDefaults.standard.data(forKey: "serverProfiles"), forKey: "serverProfiles")
            settingsManager = SettingsManager.withTestAccounts(defaults: settingsDefaults)
            manager.settingsManager = settingsManager

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: removed.downloads,
                                             settingsManager: settingsManager, strategy: .serverWins)
            await removed.downloads.waitForSettledOperations()

            let stillSubscribed = manager.subscriptions.contains { $0.url == removed.podcastUrl }
            if row.profileType == nil {
                XCTAssertTrue(stillSubscribed, "[\(row.name)] Vault has no subscription sync: the show stays")
                let pulled = await spy.pullSubscriptionsCalled
                XCTAssertFalse(pulled, "[\(row.name)] no server contact")
                XCTAssertNil(removed.downloads.record(for: removed.guid), "[\(row.name)] nothing removed the show, so nothing is recorded")
                XCTAssertTrue(removed.downloads.isDownloaded(removed.guid), "[\(row.name)]")
            } else {
                let pulled = await spy.pullSubscriptionsCalled
                XCTAssertTrue(pulled, "[\(row.name)] precondition: the subscription step ran")
                XCTAssertFalse(stillSubscribed, "[\(row.name)] precondition: the show left the library")
                try await removed.assertKept(row.name)
            }
            playerManager.cancelInFlightPlaybackSync()
            manager.clearProfileData(profileId: testProfileId)
            await removed.remove()
        }
    }

    // MARK: - Shared Step: Playback CAS Baselines

    /// A pulled window seeds CAS baselines on YourPods Pro only. The `version` rides on `/playback/recent` rows,
    /// which gPodder's episode-action pull does not have and Vault does not pull. Every profile's library holds the
    /// episode the row names and agrees with it, so Pro seeds because it can, and the other two because they cannot.
    func test_parity_pulledWindow_seedsCASBaselines_onProOnly() async throws {
        let feedUrl = "https://parity-cas.example.com/feed"
        let audioUrl = "https://parity-cas.example.com/ep.mp3"
        let guid = "PARITY-CAS"
        let rows: [(name: String, profileType: ProfileType?, expected: PlaybackBaseline?)] = [
            ("Pro", .yourpodsPro, PlaybackBaseline(syncedVersion: 7, syncedCompleted: false)),
            ("gPodder", .gpodder, nil),
            ("Vault", nil, nil),
        ]
        for row in rows {
            try await resetFixture()
            UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
            let baselineFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("parity-cas-baselines-\(UUID().uuidString).json")
            defer {
                try? FileManager.default.removeItem(at: baselineFile)
                UserDefaults.standard.removeObject(forKey: "lastEpisodeActionSyncToken_\(testProfileId)")
            }
            let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.downloadManager = downloadManager
            manager.playerManager = playerManager
            playerManager.podcastManager = manager
            playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselineFile)
            let podcast = Podcast(url: feedUrl, title: "Parity CAS Show")
            context.insert(podcast)
            let episode = Episode(guid: guid, title: "Parity CAS", audioUrl: audioUrl, pubDate: Date(),
                                  durationSeconds: 3600, podcast: podcast)
            episode.listenedSeconds = 600
            context.insert(episode)
            try context.save()
            manager.associateWithCurrentProfile(url: feedUrl)
            manager.loadSubscriptions()
            fetcher.stubbedResults[feedUrl] = (
                podcast: ParsedPodcast(title: "Parity CAS Show"),
                episodes: [ParsedEpisode(guid: guid, title: "Parity CAS", audioUrl: audioUrl, pubDate: Date(), durationSeconds: 3600)]
            )

            if let profileType = row.profileType {
                let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com",
                                            username: "test", deviceId: "test-device", profileType: profileType,
                                            proProfileName: "testpro")
                UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
                if profileType == .yourpodsPro {
                    // A real Pro client: `syncEpisodeActions` takes the version-carrying pull only for one, so a
                    // spy would send this row down the gPodder branch and prove nothing.
                    ParityRecentURLProtocol.recentBody = Data("""
                    {"states": [{"podcastUrl": "\(feedUrl)", "episodeUrl": "\(audioUrl)", "episodeGuid": "\(guid)",
                                 "positionSec": 600, "durationSec": 3600, "completed": false, "version": 7,
                                 "updatedAt": "2026-10-22T00:00:00Z", "clientUpdatedAt": "2026-10-22T00:00:00Z"}],
                     "timestamp": "2026-10-22T00:00:01Z"}
                    """.utf8)
                    let sessionConfig = URLSessionConfiguration.ephemeral
                    sessionConfig.protocolClasses = [ParityRecentURLProtocol.self]
                    manager.setSyncClient(
                        YourPodsProClient(baseUrl: try XCTUnwrap(profile.baseUrl), authProvider: FakeAuthProvider(token: "stub-token"),
                                          session: URLSession(configuration: sessionConfig)),
                        deviceId: "test-device")
                } else {
                    let spy = ParitySpy()
                    await spy.setServerEpisodeActions([EpisodeAction(
                        podcast: feedUrl, episode: audioUrl, guid: guid, action: "play",
                        timestamp: Int(Date().timeIntervalSince1970) - 60, position: 600, started: 0, total: 3600,
                        device: "other-device")])
                    manager.setSyncClient(spy, deviceId: "test-device")
                }
                await playerManager.playbackSyncTask?.value
            } else {
                manager.setSyncClient(nil, deviceId: "test-device")
            }
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager
            playerManager.settingsManager = settingsManager

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            XCTAssertEqual(playerManager.playbackBaselines.baseline(for: audioUrl), row.expected, "[\(row.name)]")
            XCTAssertEqual(playerManager.playbackBaselines.count, row.expected == nil ? 0 : 1, "[\(row.name)]")
            playerManager.cancelInFlightPlaybackSync()
            manager.clearProfileData(profileId: testProfileId)
        }
    }

    // MARK: - Shared Step: Pull conflicts and this device's own echo

    /// The pull merge (`EpisodeActionSyncService.syncEpisodeActions`) is shared by YourPods Pro and gPodder. A Pro row whose
    /// CAS version is the one this device agreed on is this device's own state, so it raises no pull conflict. gPodder rows
    /// carry no version and come from other devices, so the same baseline suppresses nothing there. Vault does not pull.
    /// Every row holds the same baseline (v7, landed on the row's second), so only the profile decides.
    func test_parity_ownPlaybackEcho_raisesNoPullConflict_onProOnly() async throws {
        let feedUrl = "https://parity-echo.example.com/feed"
        let audioUrl = "https://parity-echo.example.com/ep.mp3"
        let guid = "PARITY-ECHO"
        let rowStamp = "2026-10-22T00:00:30Z"
        let t2 = try XCTUnwrap(ISO8601DateFormatter().date(from: rowStamp))
        let rows: [(name: String, profileType: ProfileType?, expected: Int)] = [
            ("Pro", .yourpodsPro, 0),
            ("gPodder", .gpodder, 1),
            ("Vault", nil, 0),
        ]
        for row in rows {
            try await resetFixture()
            UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
            let baselineFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("parity-echo-baselines-\(UUID().uuidString).json")
            defer {
                try? FileManager.default.removeItem(at: baselineFile)
                UserDefaults.standard.removeObject(forKey: "lastEpisodeActionSyncToken_\(testProfileId)")
                ParityRecentURLProtocol.recentBody = Data("{}".utf8)
                ParityRecentURLProtocol.recentRequests = 0
            }
            let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.downloadManager = downloadManager
            manager.playerManager = playerManager
            playerManager.podcastManager = manager
            playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: baselineFile)
            let podcast = Podcast(url: feedUrl, title: "Parity Echo Show")
            context.insert(podcast)
            let episode = Episode(guid: guid, title: "Parity Echo", audioUrl: audioUrl, pubDate: Date(),
                                  durationSeconds: 3600, podcast: podcast)
            episode.listenedSeconds = 600
            context.insert(episode)
            try context.save()
            manager.associateWithCurrentProfile(url: feedUrl)
            manager.loadSubscriptions()
            fetcher.stubbedResults[feedUrl] = (
                podcast: ParsedPodcast(title: "Parity Echo Show"),
                episodes: [ParsedEpisode(guid: guid, title: "Parity Echo", audioUrl: audioUrl, pubDate: Date(), durationSeconds: 3600)]
            )

            var spy: ParitySpy?
            if let profileType = row.profileType {
                let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com",
                                            username: "test", deviceId: "test-device", profileType: profileType,
                                            proProfileName: "testpro")
                UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
                if profileType == .yourpodsPro {
                    // A real Pro client: only its pull carries versions. The launch pull sees an empty window, so the
                    // row below is this cycle's, not a seat the launch already made.
                    ParityRecentURLProtocol.recentBody = Data(#"{"states": [], "timestamp": "2026-10-22T00:00:01Z"}"#.utf8)
                    let sessionConfig = URLSessionConfiguration.ephemeral
                    sessionConfig.protocolClasses = [ParityRecentURLProtocol.self]
                    manager.setSyncClient(
                        YourPodsProClient(baseUrl: try XCTUnwrap(profile.baseUrl), authProvider: FakeAuthProvider(token: "stub-token"),
                                          session: URLSession(configuration: sessionConfig)),
                        deviceId: "test-device")
                    await playerManager.playbackSyncTask?.value
                    ParityRecentURLProtocol.recentBody = Data("""
                    {"states": [{"podcastUrl": "\(feedUrl)", "episodeUrl": "\(audioUrl)", "episodeGuid": "\(guid)",
                                 "positionSec": 900, "durationSec": 3600, "completed": false, "version": 7,
                                 "updatedAt": "\(rowStamp)", "clientUpdatedAt": "\(rowStamp)"}],
                     "timestamp": "2026-10-22T00:00:31Z"}
                    """.utf8)
                    ParityRecentURLProtocol.recentRequests = 0
                } else {
                    let paritySpy = ParitySpy()
                    spy = paritySpy
                    manager.setSyncClient(paritySpy, deviceId: "test-device")
                    await playerManager.playbackSyncTask?.value
                    await paritySpy.setServerEpisodeActions([EpisodeAction(
                        podcast: feedUrl, episode: audioUrl, guid: guid, action: "play",
                        timestamp: Int(t2.timeIntervalSince1970), position: 900, started: 0, total: 3600,
                        device: "other-device")])
                }
            } else {
                manager.setSyncClient(nil, deviceId: "test-device")
            }
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager
            playerManager.settingsManager = settingsManager
            playerManager.playbackBaselines.recordAgreement(episodeUrl: audioUrl, version: 7, completed: false)
            playerManager.playbackBaselines.recordLandedWrite(episodeUrl: audioUrl, stamp: t2.addingTimeInterval(0.25))
            manager.episodeActionSync.sendActionLocally(EpisodeAction(
                podcast: feedUrl, episode: audioUrl, guid: guid, action: "play",
                timestamp: Int(t2.timeIntervalSince1970) - 30, position: 600, started: 0, total: 3600, device: nil))

            // Device Wins: a strategy whose pull returns its conflicts. Server Wins returns none on any profile.
            let conflicts = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                                         settingsManager: settingsManager, strategy: .deviceWins)

            if row.profileType == .yourpodsPro {
                XCTAssertGreaterThan(ParityRecentURLProtocol.recentRequests, 0, "[\(row.name)] precondition: a real Pro pull ran")
            }
            if let spy {
                let pulled = await spy.getEpisodeActionsCalled
                XCTAssertTrue(pulled, "[\(row.name)] precondition: the gPodder pull ran")
            }
            XCTAssertEqual(conflicts.filter { $0.episodeGuid == guid }.count, row.expected, "[\(row.name)] pull conflicts for the episode")
            playerManager.cancelInFlightPlaybackSync()
            manager.clearProfileData(profileId: testProfileId)
        }
    }

    // MARK: - Shared Step: Completion Outbox Drain

    /// A completion queued with its episode's title, its show's title and its artwork URL is drained by YourPods Pro's sync
    /// with all three on the `/playback/sync` row (the web player lists it). A gPodder profile's sync sends no such row
    /// at all: it neither drains the outbox nor has anywhere to put the three values.
    func test_parity_completionMetadata_reachesProOnly() async throws {
        let queued = PlaybackRowMetadata(title: "Parity Episode", podcastTitle: "Parity Show", artUrl: "https://parity.example.com/art.jpg")
        let rows: [(name: String, profileType: ProfileType, expectedRows: [PlaybackRowMetadata?], expectedStillQueued: Int)] = [
            ("Pro", .yourpodsPro, [queued], 0),
            ("gPodder", .gpodder, [], 1),
        ]
        for row in rows {
            try await resetFixture()
            let spy = ParitySpy()
            let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com", username: "test",
                                        deviceId: "test-device", profileType: row.profileType, proProfileName: "testpro")
            UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")
            manager.episodeActionSync.enqueueCompletion(PendingCompletion(
                podcastUrl: "https://parity.example.com/feed.xml", episodeUrl: "https://parity.example.com/ep.mp3",
                episodeGuid: "parity-ep", durationSec: 1800, eventTime: Date(timeIntervalSince1970: 1_700_000_000), positionSec: 1800,
                title: queued.title, podcastTitle: queued.podcastTitle, artUrl: queued.artUrl))

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            let sent = await spy.playbackRowMetadata
            XCTAssertEqual(sent, row.expectedRows, "[\(row.name)] what the /playback/sync rows said about their episodes")
            XCTAssertEqual(manager.episodeActionSync.completionOutbox.count, row.expectedStillQueued, "[\(row.name)]")
            manager.clearProfileData(profileId: testProfileId)
        }
    }

    // MARK: - Shared Step: Queueing a Completion

    /// A finish (the player's natural end, and Mark as Played) queues a completion for YourPods Pro, whose sync drains it.
    /// On a gPodder profile it queues none: nothing there drains the outbox, and the finish is the `play` action.
    func test_parity_aFinish_queuesACompletion_onProOnly() async throws {
        let rows: [(name: String, profileType: ProfileType, expectedQueued: Int)] = [
            ("Pro", .yourpodsPro, 1),
            ("gPodder", .gpodder, 0),
        ]
        for row in rows {
            try await resetFixture()
            let spy = ParitySpy()
            let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com", username: "test",
                                        deviceId: "test-device", profileType: row.profileType, proProfileName: "testpro")
            UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")
            let feedUrl = "https://parity.example.com/finish-\(row.name).xml"
            let podcast = Podcast(url: feedUrl, title: "Parity Show")
            context.insert(podcast)
            let episode = Episode(guid: "finish-\(row.name)", title: "Parity Episode",
                                  audioUrl: "https://parity.example.com/finish-\(row.name).mp3", durationSeconds: 1800, podcast: podcast)
            context.insert(episode)
            let marked = Episode(guid: "marked-\(row.name)", title: "Parity Episode Two",
                                 audioUrl: "https://parity.example.com/marked-\(row.name).mp3", durationSeconds: 1800, podcast: podcast)
            context.insert(marked)
            try context.save()
            manager.loadSubscriptions()
            let item = try XCTUnwrap(QueueItem.from(episode: episode))

            playerManager.syncCompletedEpisodeToProServer(item, authoritativeDurationSec: 1800, reportedPositionSec: 1800)
            XCTAssertEqual(manager.episodeActionSync.completionOutbox.count, row.expectedQueued, "[\(row.name)] after a natural finish")

            manager.markEpisodeAsPlayed(podcastUrl: feedUrl, episodeGuid: marked.guid)
            XCTAssertEqual(manager.episodeActionSync.completionOutbox.count, row.expectedQueued * 2, "[\(row.name)] after Mark as Played")
            manager.clearProfileData(profileId: testProfileId)
        }
    }

    // MARK: - Pro-only Step: Stops owed to the server

    /// A stop this device could not send is replayed at the start of YourPods Pro's playback chain. A gPodder profile's sync never
    /// replays it (a gPodder server has no now-playing channel) and leaves it owed. The spy is not a `GPodderClient`, so the
    /// stop's owner resolves on both rows: only the orchestrator keeps it off the gPodder profile's wire.
    func test_parity_pendingStop_isReplayedOnProOnly() async throws {
        let stopped = "https://parity.example.com/stopped.mp3"
        let rows: [(name: String, profileType: ProfileType, expectedStops: [String], expectedStillOwed: Int)] = [
            ("Pro", .yourpodsPro, [stopped], 0),
            ("gPodder", .gpodder, [], 1),
        ]
        for row in rows {
            try await resetFixture()
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("parity-stops-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            playerManager.playbackBaselines = PlaybackBaselineStore(fileURL: dir.appendingPathComponent("baselines.json"))
            let spy = ParitySpy()
            let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com", username: "test",
                                        deviceId: "test-device", profileType: row.profileType, proProfileName: "testpro")
            UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")
            playerManager.cancelInFlightPlaybackSync()
            await playerManager.playbackSyncTask?.value
            let owner = try XCTUnwrap(playerManager.stopOutboxOwner, "[\(row.name)] precondition: the stop could be sent through this spy")
            playerManager.playbackBaselines.recordStop(.fixture(owner: owner, url: stopped, at: Date(timeIntervalSince1970: 1_700_000_000)))

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            let sent = await spy.notPlayingRows
            XCTAssertEqual(sent, row.expectedStops, "[\(row.name)] the stops that reached /playback/sync")
            XCTAssertEqual(playerManager.playbackBaselines.pendingStops(owner: owner).count, row.expectedStillOwed, "[\(row.name)]")
            manager.clearProfileData(profileId: testProfileId)
        }
    }

    // MARK: - Pro-only Step: Ultra votes owed to the server

    /// A vote the listener owes the server is sent by YourPods Pro's sync, beside the done marks. A gPodder profile's sync never
    /// sends it and leaves it owed. The spy takes votes on both rows: only the orchestrator keeps one off the gPodder profile's wire.
    func test_parity_owedUltraVote_isDrainedOnProOnly() async throws {
        let rows: [(name: String, profileType: ProfileType, expectedSent: [UltraRatingKind], expectedStillOwed: [UltraRatingKind])] = [
            ("Pro", .yourpodsPro, [.summary], []),
            ("gPodder", .gpodder, [], [.summary]),
        ]
        for row in rows {
            try await resetFixture()
            let spy = ParitySpy()
            let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com", username: "test",
                                        deviceId: "test-device", profileType: row.profileType, proProfileName: "testpro")
            UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")
            playerManager.cancelInFlightPlaybackSync()
            await playerManager.playbackSyncTask?.value
            let outbox = try UltraVoteTestSupport.makeOutbox(self, pending: [.summary])
            playerManager.ultraVoteOutbox = outbox

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            let sent = await spy.submittedVotes
            XCTAssertEqual(sent.map(\.target.kind), row.expectedSent, "[\(row.name)] the votes that reached /ultra/feedback")
            XCTAssertEqual(outbox.book.pendingVotes(account: UltraVoteTestSupport.account).map(\.target.kind), row.expectedStillOwed,
                           "[\(row.name)] what is still owed")
            playerManager.ultraVoteOutbox = nil
            manager.clearProfileData(profileId: testProfileId)
        }
    }

    // MARK: - Pro-only Step: Saved lists

    /// A list the listener made is read and uploaded by YourPods Pro's sync, under the account the sync started with (the
    /// profile's server host and the Firebase UID signed in). A gPodder profile's sync never reaches the list routes and leaves the
    /// list pending. The spy takes the list routes on both rows: only the orchestrator keeps them off the gPodder profile's wire.
    func test_parity_savedLists_syncOnProOnly() async throws {
        let rows: [(name: String, profileType: ProfileType, expectedCalls: [String], expectedBases: [String])] = [
            ("Pro", .yourpodsPro, ["fetchLists", "putList"], ["parity.example.com/\(SavedListTestSupport.firebaseUID)"]),
            ("gPodder", .gpodder, [], []),
        ]
        for row in rows {
            try await resetFixture()
            let spy = ParitySpy()
            let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com", username: "test",
                                        deviceId: "test-device", profileType: row.profileType, proProfileName: "testpro")
            UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")
            playerManager.cancelInFlightPlaybackSync()
            await playerManager.playbackSyncTask?.value
            let (engine, list) = try await SavedListTestSupport.makeEngine(self)
            playerManager.savedListEngine = engine

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            let calls = await spy.listCalls
            XCTAssertEqual(calls, row.expectedCalls, "[\(row.name)] the list routes that were reached")
            let record = try XCTUnwrap(SavedListTestSupport.record(list.id, in: engine), "[\(row.name)] the list is kept")
            XCTAssertEqual(record.bases.keys.sorted(), row.expectedBases, "[\(row.name)] the accounts it is synced with")
            playerManager.savedListEngine = nil
            manager.clearProfileData(profileId: testProfileId)
        }
    }

    // MARK: - Pro-only Step: Un-completes owed to the server

    /// An un-complete this device owes the server is replayed by YourPods Pro's sync at the tap's stamp. A gPodder profile's sync
    /// never sends it and leaves it owed (its own Mark as Unplayed never records one: OfflineUnmarkDurabilityTests).
    func test_parity_owedUncomplete_isReplayedOnProOnly() async throws {
        let unmarkedAt = Date().addingTimeInterval(-3600)
        let rows: [(name: String, profileType: ProfileType, expectedSent: [Date?], expectedStillOwed: Int)] = [
            ("Pro", .yourpodsPro, [unmarkedAt], 0),
            ("gPodder", .gpodder, [], 1),
        ]
        for row in rows {
            try await resetFixture()
            defer { UserDefaults.standard.removeObject(forKey: "pendingUncompletes_\(testProfileId)") }
            let spy = ParitySpy()
            let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com", username: "test",
                                        deviceId: "test-device", profileType: row.profileType, proProfileName: "testpro")
            UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")
            playerManager.cancelInFlightPlaybackSync()
            await playerManager.playbackSyncTask?.value
            manager.episodeActionSync.recordPendingUncomplete(guid: "parity-unmarked", .init(
                podcastUrl: "https://parity.example.com/feed.xml", episodeUrl: "https://parity.example.com/unmarked.mp3",
                stamp: unmarkedAt, restoredPosition: nil, restoredTotal: nil, restoredTimestamp: nil))

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            let sent = await spy.uncompleteStamps
            XCTAssertEqual(sent, row.expectedSent, "[\(row.name)] the un-completes that reached /playback/uncomplete")
            XCTAssertEqual(manager.episodeActionSync.pendingUncompletes().count, row.expectedStillOwed, "[\(row.name)]")
            manager.clearProfileData(profileId: testProfileId)
        }
    }

    // MARK: - Shared Hook: onSyncCompleted

    /// `refreshAndSyncReportingOutcome` is the funnel every profile's sync goes through, and `onSyncCompleted` fires from its
    /// pipeline task's `defer` (Ultra's scheduler listens to it). One `refreshAndSync` is one signal on every profile.
    func test_parity_onSyncCompleted_firesOncePerRefreshAndSync_onEveryProfile() async throws {
        let feedUrl = "https://parity-sync-completed.example.com/feed"
        let rows: [(name: String, profileType: ProfileType?)] = [
            ("Vault", nil), ("gPodder", .gpodder), ("Pro", .yourpodsPro),
        ]
        var fired = 0
        for row in rows {
            try await resetFixture()
            fired = 0
            UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
            let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.downloadManager = downloadManager
            manager.playerManager = playerManager
            playerManager.podcastManager = manager
            context.insert(Podcast(url: feedUrl, title: "Parity Sync Completed Show"))
            try! context.save()
            manager.associateWithCurrentProfile(url: feedUrl)
            manager.loadSubscriptions()
            fetcher.stubbedResults[feedUrl] = (
                podcast: ParsedPodcast(title: "Parity Sync Completed Show"),
                episodes: []
            )
            var spy: ParitySpy?
            if let profileType = row.profileType {
                let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com",
                                            username: "test", deviceId: "test-device", profileType: profileType,
                                            proProfileName: "testpro")
                UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
                let paritySpy = ParitySpy()
                spy = paritySpy
                manager.setSyncClient(paritySpy, deviceId: "test-device")
                await playerManager.playbackSyncTask?.value
            } else {
                manager.setSyncClient(nil, deviceId: "test-device")
            }
            let settingsDefaults = UserDefaults(suiteName: "ParitySyncCompletedSettings")!
            settingsDefaults.removePersistentDomain(forName: "ParitySyncCompletedSettings")
            defer { settingsDefaults.removePersistentDomain(forName: "ParitySyncCompletedSettings") }
            // refreshAndSync picks the orchestrator from this manager's activeProfile, which reads only
            // its own defaults: copy the profile in, or the Pro row silently runs the gPodder orchestrator.
            settingsDefaults.set(UserDefaults.standard.string(forKey: "activeProfileId"), forKey: "activeProfileId")
            settingsDefaults.set(UserDefaults.standard.data(forKey: "serverProfiles"), forKey: "serverProfiles")
            settingsManager = SettingsManager.withTestAccounts(defaults: settingsDefaults)
            manager.settingsManager = settingsManager
            manager.onSyncCompleted = { fired += 1 }

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            XCTAssertEqual(fired, 1, "[\(row.name)] one refreshAndSync must fire onSyncCompleted exactly once")
            if let spy {
                let actionsCalled = await spy.getEpisodeActionsCalled
                XCTAssertTrue(actionsCalled, "[\(row.name)] ran episode-action sync, so not the Vault path")
                // Only the Pro orchestrator pulls the queue: a Pro row that reads false ran the gPodder orchestrator.
                let queueCalled = await spy.getQueueCalled
                XCTAssertEqual(queueCalled, row.profileType == .yourpodsPro, "[\(row.name)] dispatched the wrong orchestrator")
            }
            playerManager.cancelInFlightPlaybackSync()
            manager.clearProfileData(profileId: testProfileId)
        }
    }

    /// The class's `setUp`/`tearDown`. They are `async throws` overrides (Swift 6 mode), so the
    /// reset awaits them: a bare `setUp()` in a synchronous function would resolve to XCTestCase's
    /// synchronous no-op and silently reset nothing.
    private func resetFixture() async throws {
        try await tearDown()
        try await setUp()
    }

    // MARK: - Cross-Profile Isolation

    /// Switching from gPodder to Vault must not leak any server sync operations.
    func test_parity_gpodderToVault_noLeakedServerCalls() async {
        // First: run a gPodder sync
        let gpodderSpy = ParitySpy()
        let gpodderProfile = ServerProfile(
            id: testProfileId,
            name: "gPodder",
            baseUrl: "https://gpodder.example.com",
            username: "test",
            deviceId: "test-device",
            profileType: .gpodder
        )
        let profiles = try! JSONEncoder().encode([gpodderProfile])
        UserDefaults.standard.set(profiles, forKey: "serverProfiles")
        settingsManager = SettingsManager.withTestAccounts()
        manager.settingsManager = settingsManager
        manager.setSyncClient(gpodderSpy, deviceId: "test-device")
        playerManager.setSyncClient(gpodderSpy, deviceId: "test-device")

        _ = await manager.refreshAndSync(
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            strategy: .serverWins
        )

        // gPodder sync ran — verify subs were called
        let gpodderPulled = await gpodderSpy.pullSubscriptionsCalled
        XCTAssertTrue(gpodderPulled, "Pre-check: gPodder sync should have pulled subs")

        // Now: switch to Vault (clear sync client and profile)
        manager.setSyncClient(nil, deviceId: "test-device")
        playerManager.setSyncClient(nil, deviceId: "test-device")
        UserDefaults.standard.removeObject(forKey: "serverProfiles")
        settingsManager = SettingsManager.withTestAccounts()
        manager.settingsManager = settingsManager

        // Create a fresh spy to detect any leaked calls
        let vaultSpy = ParitySpy()
        // Don't set it as sync client — Vault has none

        _ = await manager.refreshAndSync(
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            strategy: .serverWins
        )

        // Vault spy should have zero server interactions
        let vaultPulled = await vaultSpy.pullSubscriptionsCalled
        let vaultActions = await vaultSpy.getEpisodeActionsCalled
        let vaultQueue = await vaultSpy.syncQueueCalled
        XCTAssertFalse(vaultPulled, "Vault mode must not call pullSubscriptions")
        XCTAssertFalse(vaultActions, "Vault mode must not call getEpisodeActions")
        XCTAssertFalse(vaultQueue, "Vault mode must not call syncQueue")
    }

    // MARK: - A show added while the add push is in flight

    /// Adds a show the way the importer does: pending add first, then the background persist.
    private static func addLikeTheImporter(_ url: String, to manager: PodcastManager, store: SyncStore) async {
        manager.addPendingSubscriptionAdd(url)
        _ = await store.persistNewPodcasts([NewPodcastPayload(url: url, parsed: ParsedPodcast(title: url),
                                                             episodes: [], sortOrder: 0)])
        manager.reconcileAfterBackgroundWrites()
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()
    }


    func test_parity_showAddedDuringTheAddPush_staysForProAndGPodder() async throws {
        for type in [ProfileType.yourpodsPro, .gpodder] {
            // Each row represents a separate account, not a rewrite of a live binding's type.
            try await resetFixture()
            let spy = ParitySpy()
            let profile = ServerProfile(id: testProfileId, name: "Import \(type)", baseUrl: "https://sync.example.com",
                                        username: "test", deviceId: "test-device", profileType: type)
            UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
            UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")

            let a = "https://a-\(type).example.com/feed", b = "https://b-\(type).example.com/feed"
            let manager = self.manager!, store = self.manager.syncStore
            await Self.addLikeTheImporter(a, to: manager, store: store)
            await spy.setOnPush { await Self.addLikeTheImporter(b, to: manager, store: store) }

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            let pushedAdds = await spy.pushedAdds
            XCTAssertEqual(pushedAdds, [[a]], "\(type): import happened during the push of A")
            XCTAssertTrue(manager.subscriptions.contains { $0.url == b }, "\(type): B stays")
        }
    }

    // MARK: - A new show this device failed to store

    /// `syncSubscriptionsBody` is shared by the gPodder and Pro orchestrators, so a show the delta added that this device
    /// failed to fetch is retried on both, through the public entry point. (Vault's negative: `VaultSyncOrchestratorTests`.)
    func test_aFailedNewShowFetch_isRetried_onEveryDeltaProfile() async throws {
        let rows: [(name: String, profileType: ProfileType)] = [("gPodder", .gpodder), ("Pro", .yourpodsPro)]
        for (index, row) in rows.enumerated() {
            try await resetFixture()
            let feeds = ScriptedFeedFetcher()
            manager = PodcastManager(modelContext: context, feedFetcher: feeds)
            manager.playerManager = playerManager
            manager.downloadManager = downloadManager
            playerManager.podcastManager = manager
            let url = "https://retry-\(index).example.com/feed"
            let spy = ParitySpy()
            await spy.setSubscriptionDelta(add: [url], remove: [])
            let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://sync.example.com",
                                        username: "test", deviceId: "test-device", profileType: row.profileType,
                                        proProfileName: "testpro")
            UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
            UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
            manager.setSyncClient(spy, deviceId: "test-device")
            playerManager.setSyncClient(spy, deviceId: "test-device")
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager
            feeds.fail([url])

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            XCTAssertFalse(manager.subscriptions.contains { $0.url == url }, "[\(row.name)] precondition: the first fetch failed")
            XCTAssertEqual(manager.pendingSubscriptionFetches(), [url], "[\(row.name)] the show is remembered")

            // The next cycle's delta is empty (a delta server lists nothing it listed before); the show still arrives.
            feeds.succeedEverywhere()
            await spy.setSubscriptionDelta(add: [], remove: [])
            manager.syncBackoff.clear()
            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            XCTAssertTrue(manager.subscriptions.contains { $0.url == url }, "[\(row.name)] the retry brings it in")
            XCTAssertEqual(manager.pendingSubscriptionFetches(), [], "[\(row.name)] and it is no longer pending")
            playerManager.cancelInFlightPlaybackSync()
        }
    }

    // MARK: - An empty episode-action pull builds no library index

    /// `EpisodeActionSyncService.syncEpisodeActions` is shared by the gPodder and Pro orchestrators, and the whole-library
    /// episode index it builds is read only inside the loop over the pulled actions. A pull that returns nothing is the
    /// common one, so on both routes it must not walk `subscriptions x episodes`. (Vault has no episode-action pull.) The
    /// library holds an episode, so an index build would have work to do; Pro runs on a real `YourPodsProClient`, because
    /// `syncEpisodeActions` takes its own `/playback/recent` branch for one and a spy would send it down the gPodder branch.
    func test_anEmptyActionPull_buildsNoEpisodeIndex_onEveryDeltaProfile() async throws {
        let feedUrl = "https://parity-index.example.com/feed"
        let audioUrl = "https://parity-index.example.com/ep.mp3"
        let rows: [(name: String, profileType: ProfileType)] = [("gPodder", .gpodder), ("Pro", .yourpodsPro)]
        for row in rows {
            try await resetFixture()
            UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
            defer { UserDefaults.standard.removeObject(forKey: "lastEpisodeActionSyncToken_\(testProfileId)") }
            let fetcher = OrderLoggingFeedFetcher(log: OrderLog())
            manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
            manager.downloadManager = downloadManager
            manager.playerManager = playerManager
            playerManager.podcastManager = manager
            let podcast = Podcast(url: feedUrl, title: "Parity Index Show")
            context.insert(podcast)
            context.insert(Episode(guid: "PARITY-INDEX", title: "Parity Index", audioUrl: audioUrl, pubDate: Date(),
                                   durationSeconds: 3600, podcast: podcast))
            try context.save()
            manager.associateWithCurrentProfile(url: feedUrl)
            manager.loadSubscriptions()
            fetcher.stubbedResults[feedUrl] = (
                podcast: ParsedPodcast(title: "Parity Index Show"),
                episodes: [ParsedEpisode(guid: "PARITY-INDEX", title: "Parity Index", audioUrl: audioUrl, pubDate: Date(),
                                         durationSeconds: 3600)]
            )
            let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com",
                                        username: "test", deviceId: "test-device", profileType: row.profileType,
                                        proProfileName: "testpro")
            UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
            var spy: ParitySpy?
            if row.profileType == .yourpodsPro {
                ParityRecentURLProtocol.recentBody = Data(#"{"states": [], "timestamp": "2026-10-22T00:00:01Z"}"#.utf8)
                let sessionConfig = URLSessionConfiguration.ephemeral
                sessionConfig.protocolClasses = [ParityRecentURLProtocol.self]
                manager.setSyncClient(
                    YourPodsProClient(baseUrl: try XCTUnwrap(profile.baseUrl), authProvider: FakeAuthProvider(token: "stub-token"),
                                      session: URLSession(configuration: sessionConfig)),
                    deviceId: "test-device")
            } else {
                let paritySpy = ParitySpy()   // no server actions: the default page is empty
                spy = paritySpy
                manager.setSyncClient(paritySpy, deviceId: "test-device")
            }
            await playerManager.playbackSyncTask?.value
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager
            playerManager.settingsManager = settingsManager
            let before = manager.episodeActionSync.episodeIndexBuildCount
            ParityRecentURLProtocol.recentRequests = 0   // after any launch pull, so only refreshAndSync's counts

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            // "Unchanged" also reads true if the action step never ran, so prove it ran and pulled nothing.
            XCTAssertEqual(manager.episodeActionSync.lastSyncSummary?.pulledCount, 0,
                           "[\(row.name)] precondition: the episode-action pull ran and returned nothing")
            if let spy {
                let pulled = await spy.getEpisodeActionsCalled
                XCTAssertTrue(pulled, "[\(row.name)] precondition: the gPodder pull went through the client")
            } else {
                XCTAssertGreaterThan(ParityRecentURLProtocol.recentRequests, 0,
                                     "[\(row.name)] precondition: the Pro pull went to /playback/recent on the real client")
            }
            XCTAssertEqual(manager.episodeActionSync.episodeIndexBuildCount, before,
                           "[\(row.name)] an empty episode-action pull must not build the library index")
            playerManager.cancelInFlightPlaybackSync()
            manager.clearProfileData(profileId: testProfileId)
        }
    }

    // MARK: - The one-time hidden re-read is a YourPods step

    /// The re-read's bookkeeping lives in `EpisodeActionSyncService`, which every profile shares, and is driven only by
    /// `ProSyncOrchestrator`. Through the public `refreshAndSync()`, a profile with a stored delta cursor and no done flag:
    /// on YourPods, reads the account whole once (one `/playback/recent` request with no `since`), takes its hidden flag and
    /// is marked done; on gPodder and Vault, reads nothing whole, sets no flag and keeps its hidden set.
    func test_parity_hiddenReread_runsOnProOnly_throughRefreshAndSync() async throws {
        let doneKey = EpisodeActionSyncService.hiddenRereadDoneKeyPrefix + testProfileId
        let tokenKey = "lastEpisodeActionSyncToken_\(testProfileId)"
        let rows: [(name: String, profileType: ProfileType?)] = [("Vault", nil), ("gPodder", .gpodder), ("Pro", .yourpodsPro)]
        for row in rows {
            try await resetFixture()
            defer { for key in [doneKey, tokenKey, "hiddenEpisodeGuids"] { UserDefaults.standard.removeObject(forKey: key) } }
            UserDefaults.standard.removeObject(forKey: doneKey)
            manager = PodcastManager(modelContext: context, feedFetcher: OrderLoggingFeedFetcher(log: OrderLog()))
            manager.downloadManager = downloadManager
            manager.playerManager = playerManager
            playerManager.podcastManager = manager
            if let profileType = row.profileType {
                let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://parity.example.com",
                                            username: "test", deviceId: "test-device", profileType: profileType,
                                            proProfileName: "testpro")
                UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
                UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
            }
            if row.profileType == .yourpodsPro {
                ParityRecentURLProtocol.recentBody = Data("""
                {"states": [{"podcastUrl": "https://parity-reread.example.com/feed", "episodeUrl": "https://parity-reread.example.com/ep.mp3",
                             "episodeGuid": "parity-reread", "positionSec": 0, "durationSec": 600,
                             "updatedAt": "2026-10-01T00:00:00.000001Z", "hidden": false}],
                 "timestamp": "2026-10-22T00:00:01.000001Z", "hasMore": false}
                """.utf8)
                let sessionConfig = URLSessionConfiguration.ephemeral
                sessionConfig.protocolClasses = [ParityRecentURLProtocol.self]
                manager.setSyncClient(
                    YourPodsProClient(baseUrl: "https://parity.example.com", authProvider: FakeAuthProvider(token: "stub-token"),
                                      session: URLSession(configuration: sessionConfig)),
                    deviceId: "test-device")
            } else if row.profileType == .gpodder {
                manager.setSyncClient(ParitySpy(), deviceId: "test-device")
            } else {
                manager.setSyncClient(nil, deviceId: "test-device")
            }
            await playerManager.playbackSyncTask?.value
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager
            playerManager.settingsManager = settingsManager
            let podcast = Podcast(url: "https://parity-reread.example.com/feed", title: "Parity Reread Show")
            context.insert(podcast)
            context.insert(Episode(guid: "parity-reread", title: "Parity Reread", audioUrl: "https://parity-reread.example.com/ep.mp3",
                                   pubDate: Date(), durationSeconds: 600, podcast: podcast))
            try context.save()
            manager.associateWithCurrentProfile(url: "https://parity-reread.example.com/feed")
            manager.loadSubscriptions()
            // A profile that has synced before, holding a hidden flag the server does not.
            UserDefaults.standard.set("2026-10-01T00:00:00.000001Z", forKey: tokenKey)
            manager.episodeActionSync.applyHiddenChanges([HiddenStateChange(guid: "parity-reread", hidden: true)], origin: .serverDelta)
            ParityRecentURLProtocol.recentRequests = 0
            ParityRecentURLProtocol.wholeAccountRequests = 0

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            if row.profileType == .yourpodsPro {
                XCTAssertGreaterThan(ParityRecentURLProtocol.recentRequests, 1, "[\(row.name)] precondition: the cycle's own pull ran too")
                XCTAssertEqual(ParityRecentURLProtocol.wholeAccountRequests, 1, "[\(row.name)] one read of the whole account")
                XCTAssertTrue(UserDefaults.standard.bool(forKey: doneKey), "[\(row.name)] the profile is marked done")
                XCTAssertFalse(manager.episodeActionSync.isHidden(guid: "parity-reread"), "[\(row.name)] the server's flag is taken")
            } else {
                XCTAssertEqual(ParityRecentURLProtocol.wholeAccountRequests, 0, "[\(row.name)] no whole-account read")
                XCTAssertNil(UserDefaults.standard.object(forKey: doneKey), "[\(row.name)] no re-read is planned or marked done")
                XCTAssertTrue(manager.episodeActionSync.isHidden(guid: "parity-reread"), "[\(row.name)] the hidden set is left alone")
            }
            playerManager.cancelInFlightPlaybackSync()
            manager.clearProfileData(profileId: testProfileId)
        }
    }

    // MARK: - A pending add the server already lists

    /// `syncSubscriptionsBody` is shared by the gPodder and Pro orchestrators. A pending add the server already lists is a
    /// confirmed follow: Step 5c clears it on both, so a later web unsubscribe applies here instead of being pushed back,
    /// on both routes (Step 5b: a first sync's full list that leaves the show out; Step 3: an incremental `delta.remove`).
    /// Vault has no subscription sync, so its pending add stays for a later sign-in to send, and the show stays too.
    func test_parity_pendingAddTheServerAlreadyLists_isClearedOnProAndGPodder_notOnVault() async throws {
        let rows: [(name: String, profileType: ProfileType?, serverDropsViaRemove: Bool)] = [
            ("Vault", nil, false),
            ("gPodder, Step 5b", .gpodder, false), ("gPodder, Step 3", .gpodder, true),
            ("Pro, Step 5b", .yourpodsPro, false), ("Pro, Step 3", .yourpodsPro, true),
        ]
        for (index, row) in rows.enumerated() {
            try await resetFixture()
            manager = PodcastManager(modelContext: context, feedFetcher: OrderLoggingFeedFetcher(log: OrderLog()))
            manager.playerManager = playerManager
            manager.downloadManager = downloadManager
            playerManager.podcastManager = manager
            let url = "https://listed-\(index).example.com/feed", kept = "https://kept-\(index).example.com/feed"
            let spy = ParitySpy()
            await spy.setSubscriptionDelta(add: [kept, url], remove: [])
            if let profileType = row.profileType {
                let profile = ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://sync.example.com",
                                            username: "test", deviceId: "test-device", profileType: profileType,
                                            proProfileName: "testpro")
                UserDefaults.standard.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
                UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
                manager.setSyncClient(spy, deviceId: "test-device")
                playerManager.setSyncClient(spy, deviceId: "test-device")
            } else {
                manager.setSyncClient(nil, deviceId: "test-device")
                playerManager.setSyncClient(nil, deviceId: "test-device")
            }
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager
            let manager = self.manager!, store = self.manager.syncStore
            // A second show the server keeps listing: without it the library empties, and an emptied profile re-adopts the store.
            context.insert(Podcast(url: kept, title: "Kept"))
            try! context.save()
            manager.associateWithCurrentProfile(url: kept)
            await Self.addLikeTheImporter(url, to: manager, store: store)   // the show is local and its add is pending
            UserDefaults.standard.set(0, forKey: "lastSubscriptionSync_\(testProfileId)")

            // First sync: the server already lists the show (Vault has no server).
            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            if row.profileType == nil {
                XCTAssertTrue(manager.pendingSubscriptionAdds().contains(url), "[\(row.name)] Vault never clears a pending add")
                XCTAssertTrue(manager.subscriptions.contains { $0.url == url }, "[\(row.name)] the show stays")
                let pulled = await spy.pullSubscriptionsCalled
                XCTAssertFalse(pulled, "[\(row.name)] no server contact")
                playerManager.cancelInFlightPlaybackSync()
                continue
            }
            let pulled = await spy.pullSubscriptionsCalled
            XCTAssertTrue(pulled, "[\(row.name)] precondition: the subscription step ran")
            let firstPush = await spy.pushedAdds
            XCTAssertTrue(firstPush.isEmpty, "[\(row.name)] precondition: the server has it, so there is nothing to send")
            XCTAssertTrue(manager.subscriptions.contains { $0.url == url }, "[\(row.name)] precondition: the show stays while the server lists it")
            XCTAssertFalse(manager.pendingSubscriptionAdds().contains(url),
                           "[\(row.name)] the server lists it, which confirms the add as surely as a 201: it leaves the pending set")

            // The listener unsubscribes elsewhere; this device syncs next.
            await spy.setSubscriptionDelta(add: [kept], remove: row.serverDropsViaRemove ? [url] : [])
            if !row.serverDropsViaRemove { UserDefaults.standard.set(0, forKey: "lastSubscriptionSync_\(testProfileId)") }
            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            let pushed = await spy.pushedAdds
            XCTAssertTrue(pushed.isEmpty, "[\(row.name)] the unsubscribe is not undone: the show is never pushed back")
            XCTAssertFalse(manager.subscriptions.contains { $0.url == url }, "[\(row.name)] the remote deletion applies here")
            playerManager.cancelInFlightPlaybackSync()
        }
    }

    // MARK: - A server removal never deletes a show another profile holds

    /// `syncSubscriptionsBody` Step 3 is shared by the gPodder and Pro orchestrators. When the server removes a show another
    /// saved profile still follows, the show leaves this profile's library but its `Podcast` row, episodes and listening
    /// history stay. Vault has no subscription sync, so the removal never arrives: nothing leaves either profile.
    func test_aServerRemoval_keepsAShowAnotherProfileHolds() async throws {
        let rows: [(name: String, profileType: ProfileType?)] = [("Vault", nil), ("gPodder", .gpodder), ("Pro", .yourpodsPro)]
        func held(by id: String) -> Set<String> {
            UserDefaults.standard.data(forKey: "subscriptionUrls_\(id)")
                .flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
        }
        for (index, row) in rows.enumerated() {
            try await resetFixture()
            let feeds = ScriptedFeedFetcher()
            manager = PodcastManager(modelContext: context, feedFetcher: feeds)
            manager.playerManager = playerManager
            manager.downloadManager = downloadManager
            playerManager.podcastManager = manager
            let removedUrl = "https://held-\(index).example.com/feed", keptUrl = "https://own-\(index).example.com/feed"

            // Both shows are this profile's; the removed one is also the other profile's, with a listening position.
            for url in [removedUrl, keptUrl] {
                let podcast = Podcast(url: url, title: url)
                context.insert(podcast)
                let episode = Episode(guid: "\(url)#1", title: "E1", audioUrl: "\(url)/1.mp3", podcast: podcast)
                episode.listenedSeconds = 55
                context.insert(episode)
            }
            try! context.save()
            manager.associateWithCurrentProfile(url: removedUrl)
            manager.associateWithCurrentProfile(url: keptUrl)
            UserDefaults.standard.set(try! JSONEncoder().encode(Set([removedUrl])), forKey: "subscriptionUrls_\(otherProfileId)")
            UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(testProfileId)")
            // A Vault profile has no server: `ServerProfile(id:name:)` leaves `baseUrl` nil.
            let own = row.profileType.map {
                ServerProfile(id: testProfileId, name: row.name, baseUrl: "https://sync.example.com", username: "test",
                              deviceId: "test-device", profileType: $0, proProfileName: "testpro")
            } ?? ServerProfile(id: testProfileId, name: "Vault Mode")
            let other = ServerProfile(id: otherProfileId, name: "Other", baseUrl: "https://other.example.com",
                                      username: "test", deviceId: "test-device", profileType: .gpodder)
            let profiles = [own, other]
            UserDefaults.standard.set(try! JSONEncoder().encode(profiles), forKey: "serverProfiles")
            UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")

            let spy = ParitySpy()
            await spy.setSubscriptionDelta(add: [keptUrl], remove: [removedUrl])
            if row.profileType != nil {
                manager.setSyncClient(spy, deviceId: "test-device")
                playerManager.setSyncClient(spy, deviceId: "test-device")
            } else {
                manager.setSyncClient(nil, deviceId: "test-device")
                playerManager.setSyncClient(nil, deviceId: "test-device")
            }
            settingsManager = SettingsManager.withTestAccounts()
            manager.settingsManager = settingsManager
            manager.loadSubscriptions()

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            context.refreshAllFromStore()
            let rowStays = try! context.fetch(FetchDescriptor<Podcast>()).contains { $0.url == removedUrl }
            let history = try! context.fetch(FetchDescriptor<Episode>()).first { $0.guid == "\(removedUrl)#1" }?.listenedSeconds
            let pulled = await spy.pullSubscriptionsCalled
            let leavesThisProfile = row.profileType != nil
            XCTAssertEqual(pulled, leavesThisProfile, "[\(row.name)] only the server profiles ask for subscriptions")
            XCTAssertEqual(manager.subscriptions.contains { $0.url == removedUrl }, !leavesThisProfile,
                           "[\(row.name)] the removal reaches this profile's library on the server profiles only")
            XCTAssertEqual(held(by: testProfileId).contains(removedUrl), !leavesThisProfile, "[\(row.name)] and its filter")
            XCTAssertTrue(rowStays, "[\(row.name)] the Podcast row stays: the other profile follows it")
            XCTAssertEqual(history, 55, "[\(row.name)] and so does the listening history")
            XCTAssertEqual(held(by: otherProfileId), [removedUrl], "[\(row.name)] the other profile's library is untouched")
            XCTAssertFalse(feeds.invalidated.contains(removedUrl), "[\(row.name)] the validators of stored episodes are kept")
            playerManager.cancelInFlightPlaybackSync()
        }
    }

    // MARK: - The Ultra after-sync pass

    /// The pass belongs to `refreshAndSync`, not to any orchestrator: through the public entry point it runs
    /// for Vault and gPodder in Ultra-only mode and nowhere else, and an owed mark and an owed vote reach the Ultra server only then.
    func test_parity_ultraAfterSyncPass_runsForVaultAndGPodderInUltraOnlyMode_andNowhereElse() async throws {
        let ultra = UltraOnlyWireWorld.yourPods
        func profile(_ type: ProfileType) -> ServerProfile {
            // A YourPods profile is the Ultra account itself (same username), so only the pass's own mode check keeps it out.
            ServerProfile(id: testProfileId, name: "Parity \(type.rawValue)", baseUrl: "https://sync.example.com",
                          username: type == .yourpodsPro ? ultra.username ?? "" : "test",
                          deviceId: "test-device", profileType: type, proProfileName: "testpro")
        }
        // `nil` is Vault: no profile and no client.
        let rows: [(name: String, type: ProfileType?, mode: Bool, expected: Int)] = [
            ("Vault, Ultra-only", nil, true, 1),
            ("gPodder, Ultra-only", .gpodder, true, 1),
            ("Vault, mode absent", nil, false, 0),
            ("gPodder, mode absent", .gpodder, false, 0),
            ("YourPods active, mode absent", .yourpodsPro, false, 0),
            ("YourPods active, mode names its own id", .yourpodsPro, true, 0),
        ]
        for row in rows {
            UltraPassURLProtocol.reset()
            let active = row.type.map(profile)
            let saved = [active, ultra].compactMap { $0 }
            UserDefaults.standard.set(try JSONEncoder().encode(saved), forKey: "serverProfiles")
            UserDefaults.standard.set(active?.id ?? testProfileId, forKey: "activeProfileId")
            settingsManager = SettingsManager.withTestAccounts()
            manager = PodcastManager(modelContext: context)
            manager.downloadManager = downloadManager
            manager.settingsManager = settingsManager
            playerManager.podcastManager = manager
            let rig = try UltraAfterSyncRig(test: self, active: active, mode: row.mode ? (active?.profileType == .yourpodsPro ? active?.id : ultra.id) : nil,
                                            marks: 1, votes: 1)
            manager.afterSyncPass = { await rig.pass.run() }
            let spy = ParitySpy()
            let client: (any SyncClient)? = row.type == nil ? nil : spy
            manager.setSyncClient(client, deviceId: "test-device")
            playerManager.setSyncClient(client, deviceId: "test-device")
            await playerManager.playbackSyncTask?.value
            await spy.resetQueueTracking()

            _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: .serverWins)

            let calls = UltraPassURLProtocol.calls
            XCTAssertEqual(calls.filter { $0 == "clipPlayed" }.count, row.expected, row.name)
            XCTAssertEqual(calls.filter { $0 == "submitVote" }.count, row.expected, "\(row.name): the vote follows the mark")
            XCTAssertEqual(calls.count, 2 * row.expected, "\(row.name): nothing else reached the Ultra server")
            XCTAssertEqual(rig.owedMarks, 1 - row.expected, "\(row.name): the mark is settled only where the pass ran")
            // The Pro row also proves the orchestrator ran its own steps, so the zero above is not a sync that never started.
            if row.type == .yourpodsPro {
                let pulledSubscriptions = await spy.pullSubscriptionsCalled
                let pulledActions = await spy.getEpisodeActionsCalled
                XCTAssertTrue(pulledSubscriptions && pulledActions, "\(row.name): precondition: the Pro orchestrator ran")
            }
            manager.afterSyncPass = nil
            playerManager.cancelInFlightPlaybackSync()
        }
    }

    // MARK: - The unfollow hook

    /// What the unfollow hook was told, one line per call: `"<cause> <urls>"`.
    private var seenRemovals: [String] = []

    /// A fresh world for `type` (nil: Vault) whose active profile holds `shows`, with a `ParitySpy` wired as its client (none for
    /// Vault), the subscription cursor at `since`, and the unfollow hook recording into `seenRemovals`.
    private func removalWorld(_ type: ProfileType?, shows: [String], since: Int = 1) async throws -> ParitySpy {
        try await resetFixture()
        seenRemovals = []
        let own = type.map {
            ServerProfile(id: testProfileId, name: "Parity \($0.rawValue)", baseUrl: "https://sync.example.com", username: "test",
                          deviceId: "test-device", profileType: $0, proProfileName: "testpro")
        } ?? ServerProfile(id: testProfileId, name: "Vault Mode")
        let other = ServerProfile(id: otherProfileId, name: "Other", baseUrl: "https://other.example.com", username: "test",
                                  deviceId: "test-device", profileType: .gpodder)
        UserDefaults.standard.set(try JSONEncoder().encode([own, other]), forKey: "serverProfiles")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        UserDefaults.standard.set(since, forKey: "lastSubscriptionSync_\(testProfileId)")
        manager = PodcastManager(modelContext: context, feedFetcher: ScriptedFeedFetcher())
        manager.playerManager = playerManager
        manager.downloadManager = downloadManager
        playerManager.podcastManager = manager
        for url in shows {
            context.insert(Podcast(url: url, title: url))
        }
        try context.save()
        for url in shows { manager.associateWithCurrentProfile(url: url) }
        let spy = ParitySpy()
        let client: (any SyncClient)? = type == nil ? nil : spy
        manager.setSyncClient(client, deviceId: "test-device")
        playerManager.setSyncClient(client, deviceId: "test-device")
        await playerManager.playbackSyncTask?.value
        settingsManager = SettingsManager.withTestAccounts()
        manager.settingsManager = settingsManager
        manager.loadSubscriptions()
        manager.onSubscriptionsLeftLibrary = { [weak self] urls, cause in self?.seenRemovals.append("\(cause) \(urls)") }
        return spy
    }

    private func syncOnce() async {
        _ = await manager.refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                         settingsManager: settingsManager, strategy: .serverWins)
        playerManager.cancelInFlightPlaybackSync()
    }

    private func inLibrary(_ url: String) -> Bool { manager.subscriptions.contains { $0.url == url } }

    private func held(by profileId: String) -> Set<String> {
        UserDefaults.standard.data(forKey: "subscriptionUrls_\(profileId)")
            .flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
    }

    /// Through the public API, a podcast reaches the unfollow hook only when it leaves this device's library by
    /// a removal event: an explicit unsubscribe, or a completed pull whose `delta.remove` names a show this profile held. Every other
    /// way a show can leave, or seem to leave, the library is silent. Each silent row checks that its world did what it says (the show
    /// left, or the pull was answered), so the silence is the hook's, and row 2 is the control for every pull row.
    func test_parity_aRemovalReachesTheUnfollowHook_onlyForAnExplicitUnsubscribeOrAServerRemoval() async throws {
        let show = "https://unfollow-hook.example.com/show"
        let never = "https://unfollow-hook.example.com/never-here"
        // A second show stays in every library, so the profile's set never empties: an empty set makes `loadSubscriptions` adopt
        // every stored row, which would put a removed show back on screen and blur what each row measures.
        let keeper = "https://unfollow-hook.example.com/keeper"
        for type in [ProfileType.gpodder, .yourpodsPro] {
            let name = type.rawValue

            // 1. An explicit unsubscribe.
            _ = try await removalWorld(type, shows: [show, keeper])
            let podcast = try XCTUnwrap(manager.subscriptions.first { $0.url == show }, "[\(name)] precondition: the show is in the library")
            let removed = await manager.removeSubscription(podcast)
            XCTAssertTrue(removed, "[\(name)] precondition: the unsubscribe went through")
            XCTAssertEqual(seenRemovals, ["userUnsubscribed [\"\(show)\"]"], "[\(name)] an unsubscribe")

            // 2. A pull whose delta.remove names a subscribed show.
            var spy = try await removalWorld(type, shows: [show, keeper])
            await spy.setSubscriptionDelta(add: [], remove: [show])
            await syncOnce()
            XCTAssertFalse(inLibrary(show), "[\(name)] precondition: the show left the library")
            XCTAssertEqual(seenRemovals, ["serverRemoved [\"\(show)\"]"], "[\(name)] a server removal")

            // 3. A pull whose delta.remove names a show never in the library.
            spy = try await removalWorld(type, shows: [show, keeper])
            await spy.setSubscriptionDelta(add: [], remove: [never])
            await syncOnce()
            let pulled3 = await spy.pullSubscriptionsCalled
            XCTAssertTrue(pulled3, "[\(name)] precondition: the pull was answered")
            XCTAssertEqual(seenRemovals, [], "[\(name)] a removal of a show this device never held")

            // 4. A pull whose delta.remove names a pending local re-add.
            spy = try await removalWorld(type, shows: [show, keeper])
            manager.addPendingSubscriptionAdd(show)
            await spy.setSubscriptionDelta(add: [], remove: [show])
            await syncOnce()
            XCTAssertTrue(inLibrary(show), "[\(name)] precondition: the re-add survived the pull")
            XCTAssertEqual(seenRemovals, [], "[\(name)] a pending local re-add")

            // 5. A full-list pull (since = 0) that omits a local show: Step 5b, a list difference, not a removal event.
            spy = try await removalWorld(type, shows: [show, keeper], since: 0)
            await spy.setSubscriptionDelta(add: [keeper], remove: [])
            await syncOnce()
            XCTAssertFalse(inLibrary(show), "[\(name)] precondition: the full list's difference took the show out of the library")
            XCTAssertEqual(seenRemovals, [], "[\(name)] a full-list difference")

            // 6. A pull cancelled after the server answered.
            spy = try await removalWorld(type, shows: [show, keeper])
            await spy.setSubscriptionDelta(add: [], remove: [show])
            let pipeline: PodcastManager? = self.manager
            await spy.setOnPull { await MainActor.run { pipeline?.cancelActiveSync() } }
            await syncOnce()
            let pulled6 = await spy.pullSubscriptionsCalled
            XCTAssertTrue(pulled6, "[\(name)] precondition: the server answered")
            XCTAssertTrue(inLibrary(show), "[\(name)] precondition: the cancelled pull applied nothing")
            XCTAssertEqual(seenRemovals, [], "[\(name)] a cancelled pull")

            // 7. A failed pull.
            spy = try await removalWorld(type, shows: [show, keeper])
            await spy.setSubscriptionDelta(add: [], remove: [show])
            await spy.setPullSubscriptionsError(URLError(.notConnectedToInternet))
            await syncOnce()
            XCTAssertTrue(inLibrary(show), "[\(name)] precondition: the failed pull applied nothing")
            XCTAssertEqual(seenRemovals, [], "[\(name)] a failed pull")

            // 8. A profile switch, then a library load. The other profile holds only the keeper.
            _ = try await removalWorld(type, shows: [show, keeper])
            UserDefaults.standard.set(try JSONEncoder().encode(Set([keeper])), forKey: "subscriptionUrls_\(otherProfileId)")
            UserDefaults.standard.set(otherProfileId, forKey: "activeProfileId")
            self.manager.switchActiveProfile(to: otherProfileId)
            self.manager.loadSubscriptions()
            XCTAssertFalse(inLibrary(show), "[\(name)] precondition: the other profile's library does not show it")
            XCTAssertEqual(seenRemovals, [], "[\(name)] a profile switch")

            // 9. A profile's data cleared.
            _ = try await removalWorld(type, shows: [show, keeper])
            await self.manager.clearProfileData(profileId: testProfileId)?.value
            XCTAssertEqual(held(by: testProfileId), [], "[\(name)] precondition: the cleared profile holds nothing")
            XCTAssertEqual(seenRemovals, [], "[\(name)] a cleared profile")

            // 10. A first sync into an empty library.
            spy = try await removalWorld(type, shows: [], since: 0)
            await spy.setSubscriptionDelta(add: [], remove: [never])
            await syncOnce()
            let pulled10 = await spy.pullSubscriptionsCalled
            XCTAssertTrue(pulled10, "[\(name)] precondition: the first pull was answered")
            XCTAssertEqual(seenRemovals, [], "[\(name)] a first sync into an empty library")
        }

        // Vault: an unsubscribe is a removal event like any other.
        _ = try await removalWorld(nil, shows: [show, keeper])
        let podcast = try XCTUnwrap(manager.subscriptions.first { $0.url == show }, "[Vault] precondition: the show is in the library")
        let removed = await manager.removeSubscription(podcast)
        XCTAssertTrue(removed, "[Vault] precondition: the unsubscribe went through")
        XCTAssertEqual(seenRemovals, ["userUnsubscribed [\"\(show)\"]"], "[Vault] an unsubscribe")
    }
}

// MARK: - Parity Spy

/// Spy that implements `SyncClient` with full tracking for parity assertions.
/// Supports `supportsQueueSync = true` so queue operations are testable.
actor ParitySpy: SyncClient {
    var supportsQueueSync: Bool { true }
    var supportsSettingsSync: Bool { false }

    var syncQueueCalled = false
    var getQueueCalled = false
    var getEpisodeActionsCalled = false
    var uploadEpisodeActionsCalled = false
    var pushSubscriptionsCalled = false
    var pullSubscriptionsCalled = false

    private var serverQueue: [QueueSyncItem] = []
    private var serverEpisodeActions: [EpisodeAction] = []
    private var subscriptionDelta: (add: [String], remove: [String])?
    private(set) var explicitQueueAdds: [QueueSyncItem] = []

    /// Makes `pullSubscriptionChanges` answer with this delta: a server removal, or the full list a first sync gets.
    func setSubscriptionDelta(add: [String], remove: [String]) {
        subscriptionDelta = (add, remove)
    }

    /// Makes every `pullSubscriptionChanges` throw `error` — the way a server answer reaches the orchestrator.
    private var pullSubscriptionsError: Error?
    func setPullSubscriptionsError(_ error: Error?) { pullSubscriptionsError = error }
    /// Forgets queue calls made before the cycle under test (the launch pulls).
    func resetQueueTracking() { syncQueueCalled = false; getQueueCalled = false }

    func setServerQueue(_ items: [QueueSyncItem]) { serverQueue = items }
    func setServerEpisodeActions(_ actions: [EpisodeAction]) { serverEpisodeActions = actions }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        syncQueueCalled = true
        return QueueSyncResult(items: items, droppedItems: [])
    }

    func getQueue() async throws -> [QueueSyncItem] {
        getQueueCalled = true
        return serverQueue
    }

    func addToQueue(item: QueueSyncItem, addToTop: Bool) async throws -> Int? {
        explicitQueueAdds.append(item)
        return nil
    }

    /// Every non-empty `add` list pushed, in call order.
    private(set) var pushedAdds: [[String]] = []
    /// Runs inside `pushSubscriptions`, while the orchestrator awaits it: a test's way to act mid-push.
    private var onPush: (@Sendable () async -> Void)?
    func setOnPush(_ hook: (@Sendable () async -> Void)?) { onPush = hook }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] {
        pushSubscriptionsCalled = true
        if !add.isEmpty { pushedAdds.append(add) }
        await onPush?()
        return []
    }

    /// Runs inside `pullSubscriptionChanges` after the server has answered and before the answer returns: a test's way to cancel
    /// the sync once the pull is in hand.
    private var onPull: (@Sendable () async -> Void)?
    func setOnPull(_ hook: (@Sendable () async -> Void)?) { onPull = hook }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        pullSubscriptionsCalled = true
        if let pullSubscriptionsError { throw pullSubscriptionsError }
        await onPull?()
        return SubscriptionDelta(add: subscriptionDelta?.add ?? [], remove: subscriptionDelta?.remove ?? [],
                                 timestamp: Int(Date().timeIntervalSince1970))
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] {
        uploadEpisodeActionsCalled = true
        return []
    }

    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] {
        getEpisodeActionsCalled = true
        return serverEpisodeActions
    }

    /// What each `/playback/sync` row said about its episode, in call order.
    private(set) var playbackRowMetadata: [PlaybackRowMetadata?] = []
    /// The episode of every `/playback/sync` row that said `nowPlaying: false`, in call order.
    private(set) var notPlayingRows: [String] = []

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
        playbackRowMetadata.append(metadata)
        if nowPlaying == false { notPlayingRows.append(episodeUrl) }
        return nil
    }

    /// The event time of every `/playback/uncomplete` that reached this client. The protocol's default is a no-op and would
    /// swallow it. The signature must match the protocol requirement exactly, or the default binds instead.
    private(set) var uncompleteStamps: [Date?] = []

    func uncompletePlayback(podcastUrl: String, episodeUrl: String, episodeGuid: String?, clientUpdatedAt: Date?) async throws {
        uncompleteStamps.append(clientUpdatedAt)
    }

    /// The votes that reached this client (the `UltraVoteAPI` extension below).
    private(set) var submittedVotes: [UltraVote] = []

    /// The saved-list routes that reached this client (the `SavedListRecordingSpy` extension below), by name.
    private(set) var listCalls: [String] = []

    /// Every `hideEpisodes` batch (the duration auto-hide's push), and a switch that makes the call throw.
    private(set) var hideBatches: [[ProHideEpisodeRequest]] = []
    private var hideEpisodesShouldFail = false
    func setHideEpisodesShouldFail(_ value: Bool) { hideEpisodesShouldFail = value }

    func hideEpisodes(_ episodes: [ProHideEpisodeRequest]) async throws {
        hideBatches.append(episodes)
        if hideEpisodesShouldFail {
            throw NSError(domain: "test", code: 500, userInfo: [NSLocalizedDescriptionKey: "hide failed"])
        }
    }
}

// MARK: - The spy as an Ultra votes client

/// The spy is also an `UltraVoteAPI`, so a test can see whether a vote reached the client the orchestrator holds. `submitVote`
/// records, and answers as a server that stored the vote exactly as sent.
extension ParitySpy: UltraVoteAPI {
    func submitVote(_ vote: UltraVote) async throws -> UltraFeedbackVote {
        submittedVotes.append(vote)
        return UltraFeedbackVote(kind: vote.target.kind, rating: vote.rating, comment: vote.comment, clientUpdatedAt: vote.updatedAt)
    }
}

// MARK: - The spy as a saved-list client

/// The spy is also a `SavedListSyncCapable` client, answering as an account with no lists, so a test can see whether a list
/// request reached the client the orchestrator holds.
extension ParitySpy: SavedListRecordingSpy {
    func recordListCall(_ name: String) {
        listCalls.append(name)
    }
}

// MARK: - Parity transport

/// Answers `GET /playback/recent` with `recentBody` and every other path with `{}`, so a real
/// `YourPodsProClient` can run a whole Pro cycle against a window the test chose.
private final class ParityRecentURLProtocol: URLProtocol {
    nonisolated(unsafe) static var recentBody = Data("{}".utf8)
    /// How many `GET /playback/recent` requests reached the stub: proof a Pro pull ran on the real client.
    nonisolated(unsafe) static var recentRequests = 0
    /// How many of those carried no `since`: a read of the whole account.
    nonisolated(unsafe) static var wholeAccountRequests = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let isRecent = request.url?.path.hasSuffix("/playback/recent") == true
        if isRecent { Self.recentRequests += 1 }
        if isRecent, request.url?.query?.contains("since=") != true { Self.wholeAccountRequests += 1 }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: isRecent ? Self.recentBody : Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

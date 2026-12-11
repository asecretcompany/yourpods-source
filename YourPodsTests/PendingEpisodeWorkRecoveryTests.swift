import XCTest
import SwiftData
import UserNotifications
@testable import YourPods

@MainActor
final class PendingEpisodeWorkRecoveryTests: XCTestCase {
    func test_committedDiscoverySurvivesCancellationAndFreshManagers_whenRetryReturns304() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DiscoveryRecovery-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("recovery.store")
        let profileID = "test-discovery-recovery-\(UUID())"
        let previousProfile = UserDefaults.standard.string(forKey: "activeProfileId")
        UserDefaults.standard.set(profileID, forKey: "activeProfileId")
        defer {
            UserDefaults.standard.set(previousProfile, forKey: "activeProfileId")
            for key in ["subscriptionUrls_", "pendingSubscriptionAdds_", "pendingSubscriptionFetches_", "pendingSubscriptionRemovals_"] {
                UserDefaults.standard.removeObject(forKey: key + profileID)
            }
        }
        let first = try await discoverThenCancel(storeURL: url)
        let reopened = try ModelContainer(for: Podcast.self, Episode.self,
                                          configurations: ModelConfiguration(url: url))
        let manager = PodcastManager(modelContext: reopened.mainContext, feedFetcher: DiscoveryRecoveryFetcher(unchanged: true))
        manager.loadSubscriptions()
        let newlyFetched = await manager.refreshAllFeeds()
        XCTAssertTrue(newlyFetched.isEmpty, "the retry receives 304 and cannot rediscover the committed episodes")
        let pending = await manager.syncStore.pendingEpisodeWork(owner: first.owner, limit: 100)
        XCTAssertEqual(pending.map(\.episodeGUID), ["fresh-first", "fresh-second"])
        XCTAssertEqual(pending.map(\.eventID), first.events, "fresh managers recover the original event identities")
        let allRows = try reopened.mainContext.fetch(FetchDescriptor<Episode>())
        XCTAssertEqual(allRows.count, 3)
        XCTAssertNil(allRows.first { $0.guid == "historic" }?.pendingDiscoveryData)
    }

    func test_cancelRestart304_drainsPendingQueueIntentThroughVaultFactory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DiscoveryDrain-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("recovery.store")
        let profileID = "test-discovery-drain-\(UUID())"
        let previousProfile = UserDefaults.standard.string(forKey: "activeProfileId")
        UserDefaults.standard.set(profileID, forKey: "activeProfileId")
        defer {
            UserDefaults.standard.set(previousProfile, forKey: "activeProfileId")
            UserDefaults.standard.removeObject(forKey: "subscriptionUrls_" + profileID)
        }

        let committed = try await discoverThenCancel(storeURL: storeURL)
        let suiteName = "DiscoveryDrainQueue-\(UUID())"
        let queueDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { queueDefaults.removePersistentDomain(forName: suiteName) }
        queueDefaults.set(profileID, forKey: "activeProfileId")
        queueDefaults.removeObject(forKey: "serverProfiles")
        let settings = SettingsManager.withTestAccounts(defaults: queueDefaults)
        settings.defaultAutoQueueMode = .priority
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(url: storeURL))
        let manager = PodcastManager(modelContext: container.mainContext,
                                     feedFetcher: DiscoveryRecoveryFetcher(unchanged: true))
        manager.settingsManager = settings
        XCTAssertEqual(manager.discoveryOwnerKey, committed.owner,
                       "both sides of restart must capture the same saved binding")
        manager.loadSubscriptions()
        let work = await manager.syncStore.pendingEpisodeWork(owner: committed.owner, limit: 100)
        XCTAssertEqual(work.map(\.eventID), committed.events)
        let prepared = await manager.syncStore.prepareAutomaticQueueIntents(work)
        XCTAssertTrue(prepared, "the queue action intent is committed before replay can interact with an episode")

        // Refresh registered models after the background intent save before the main-context interaction save.
        container.mainContext.refreshAllFromStore()
        manager.loadSubscriptions()
        for snapshot in work {
            manager.markEpisodeAsInteracted(snapshot.feedURL, snapshot.episodeGUID)
        }

        let queueURL = directory.appendingPathComponent("queue-v1.json")
        let audio = AudioManager(queueDefaults: queueDefaults,
                                 queueSnapshotStore: QueueSnapshotStore(fileURL: queueURL))
        let player = PlayerManager(audioManager: audio)
        player.podcastManager = manager
        let downloadManager = DownloadManager(downloadsDirectory: directory.appendingPathComponent("downloads"))
        manager.downloadManager = downloadManager

        // Download and notification are disabled in this fixture, so only queue work is eligible.
        let outcome = await manager.refreshAndSyncReportingOutcome(playerManager: player,
            downloadManager: downloadManager, settingsManager: settings, isBackground: true)
        XCTAssertTrue(outcome.completed)
        let queueReceipt = try await audio.flushQueuePersistence()
        XCTAssertGreaterThan(queueReceipt.revision, 0)
        XCTAssertEqual(queueReceipt.includedDiscoveryEventIDs, Set(committed.events),
                       "the persisted queue receipt must name the exact discoveries it contains")
        XCTAssertEqual(Set(queueReceipt.includedDiscoveryEvents.map(\.eventID)), Set(committed.events))
        XCTAssertEqual(Set(queueReceipt.includedDiscoveryEvents.map(\.feedURL)), [DiscoveryRecoveryFetcher.feed])
        XCTAssertEqual(player.queue.map(\.id), ["fresh-first", "fresh-second"],
                       "normal Vault factory recovery preserves feed order and queues each exact event once")
        XCTAssertEqual(Set(player.queue.map(\.podcastUrl)), [DiscoveryRecoveryFetcher.feed])

        let after = await SyncStore(container: container).pendingEpisodeWork(owner: committed.owner, limit: 100)
        XCTAssertTrue(after.isEmpty, "queue acceptance and disabled download/alerts make the work terminal")
    }

    func test_304PendingDiscoveryReplaysThroughEveryFactoryProfile() async throws {
        let priorID = UserDefaults.standard.object(forKey: "activeProfileId")
        let priorProfiles = UserDefaults.standard.object(forKey: "serverProfiles")
        let priorQueueMode = UserDefaults.standard.object(forKey: "defaultAutoQueueMode")
        let priorAutoDownload = UserDefaults.standard.object(forKey: "defaultAutoDownload")
        let priorNotifications = UserDefaults.standard.object(forKey: "newEpisodeNotificationsEnabled")
        let rows: [(name: String, type: ProfileType?)] = [
            ("Vault", nil), ("gPodder", .gpodder), ("Pro", .yourpodsPro)
        ]
        defer {
            UserDefaults.standard.set(priorID, forKey: "activeProfileId")
            UserDefaults.standard.set(priorProfiles, forKey: "serverProfiles")
            UserDefaults.standard.set(priorQueueMode, forKey: "defaultAutoQueueMode")
            UserDefaults.standard.set(priorAutoDownload, forKey: "defaultAutoDownload")
            UserDefaults.standard.set(priorNotifications, forKey: "newEpisodeNotificationsEnabled")
            for row in rows {
                let id = "pending-replay-\(row.name)"
                UserDefaults.standard.removeObject(forKey: "subscriptionUrls_" + id)
                UserDefaults.standard.removeObject(forKey: "pendingSubscriptionAdds_" + id)
                UserDefaults.standard.removeObject(forKey: "pendingSubscriptionFetches_" + id)
                UserDefaults.standard.removeObject(forKey: "pendingSubscriptionRemovals_" + id)
            }
        }

        for row in rows {
            let id = "pending-replay-\(row.name)"
            let profile = row.type.map {
                ServerProfile(id: id, name: row.name, baseUrl: "https://\(row.name.lowercased()).example.test",
                              username: "listener", deviceId: "test-device", profileType: $0)
            }
            UserDefaults.standard.set(id, forKey: "activeProfileId")
            if let profile {
                UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
            } else {
                UserDefaults.standard.removeObject(forKey: "serverProfiles")
            }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PendingReplay-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let storeURL = directory.appendingPathComponent("library.store")
            let spy = ParitySpy()
            await spy.setSubscriptionDelta(add: [DiscoveryRecoveryFetcher.feed], remove: [])

            // First launch commits two discoveries, then stops before processing them.
            do {
                let seed = try ModelContainer(for: Podcast.self, Episode.self,
                                              configurations: ModelConfiguration(url: storeURL))
                let podcast = Podcast(url: DiscoveryRecoveryFetcher.feed, title: "Recovery")
                seed.mainContext.insert(podcast)
                seed.mainContext.insert(Episode(guid: "historic", title: "Historic", podcast: podcast))
                try seed.mainContext.save()
                let seedManager = PodcastManager(modelContext: seed.mainContext,
                                                feedFetcher: DiscoveryRecoveryFetcher(unchanged: false))
                seedManager.settingsManager = SettingsManager.withTestAccounts()
                seedManager.setSyncClient(profile == nil ? nil : spy, deviceId: "test-device")
                seedManager.associateWithCurrentProfile(url: podcast.url)
                seedManager.loadSubscriptions()
                let found = await seedManager.refreshAllFeeds()
                XCTAssertEqual(Set(found.map(\.guid)), ["fresh-first", "fresh-second"], "[\(row.name)]")
                let owner = try XCTUnwrap(seedManager.captureDiscoveryLease()?.ownerKey, "[\(row.name)]")
                let pending = await seedManager.syncStore.pendingEpisodeWork(owner: owner, limit: 100)
                XCTAssertEqual(pending.count, 2, "[\(row.name)] pending intent committed before interruption")
            }

            // A fresh manager receives 304, so only the durable pending worker can enqueue the two episodes.
            let reopened = try ModelContainer(for: Podcast.self, Episode.self,
                                              configurations: ModelConfiguration(url: storeURL))
            let settings = SettingsManager.withTestAccounts()
            settings.defaultAutoQueueMode = .priority
            settings.defaultAutoDownload = false
            settings.newEpisodeNotificationsEnabled = false
            let manager = PodcastManager(modelContext: reopened.mainContext,
                                         feedFetcher: DiscoveryRecoveryFetcher(unchanged: true))
            manager.settingsManager = settings
            manager.setSyncClient(profile == nil ? nil : spy, deviceId: "test-device")
            manager.loadSubscriptions()
            let queueSuite = "PendingReplayQueue-\(UUID())"
            let queueDefaults = try XCTUnwrap(UserDefaults(suiteName: queueSuite))
            defer { queueDefaults.removePersistentDomain(forName: queueSuite) }
            let audio = AudioManager(queueDefaults: queueDefaults,
                                     queueSnapshotStore: QueueSnapshotStore(fileURL: directory.appendingPathComponent("queue.json")))
            try await audio.awaitQueueRestoration()
            let player = PlayerManager(audioManager: audio)
            player.podcastManager = manager
            player.settingsManager = settings
            let downloads = DownloadManager(downloadsDirectory: directory.appendingPathComponent("downloads"))
            manager.downloadManager = downloads

            let expectedOwner = try XCTUnwrap(manager.captureDiscoveryLease()?.ownerKey)
            XCTAssertEqual(manager.discoveryOwnerKey, expectedOwner, "[\(row.name)] coherent owner")
            let outcome = await manager.refreshAndSyncReportingOutcome(playerManager: player, downloadManager: downloads,
                                                                       settingsManager: settings, isBackground: true)
            XCTAssertTrue(outcome.completed, "[\(row.name)] the factory run completed")
            let receipt = try await audio.flushQueuePersistence()
            XCTAssertEqual(receipt.includedDiscoveryEventIDs.count, 2, "[\(row.name)] durable queue receipt")
            XCTAssertEqual(player.queue.map(\.id), ["fresh-first", "fresh-second"], "[\(row.name)] exact feed order")
            let owner = try XCTUnwrap(manager.captureDiscoveryLease()?.ownerKey)
            let remaining = await manager.syncStore.pendingEpisodeWork(owner: owner, limit: 100)
            XCTAssertTrue(remaining.isEmpty, "[\(row.name)] disabled download/alerts retire only after the queue receipt")
            let explicitAdds = await spy.explicitQueueAdds
            XCTAssertTrue(explicitAdds.isEmpty, "[\(row.name)] recovery must not issue an explicit server relisten/add")
        }
    }

    func test_priorityDrainPagesOver100PreserveFullFeedOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DiscoveryPriority-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profileID = "test-discovery-priority-\(UUID())"
        let oldProfileID = UserDefaults.standard.object(forKey: "activeProfileId")
        let oldSubscriptions = UserDefaults.standard.object(forKey: "subscriptionUrls_\(profileID)")
        UserDefaults.standard.set(profileID, forKey: "activeProfileId")
        defer {
            UserDefaults.standard.set(oldProfileID, forKey: "activeProfileId")
            if let oldSubscriptions { UserDefaults.standard.set(oldSubscriptions, forKey: "subscriptionUrls_\(profileID)") }
            else { UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(profileID)") }
        }

        let suite = "DiscoveryPriorityQueue-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(profileID, forKey: "activeProfileId")
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        settings.defaultAutoQueueMode = .priority
        settings.defaultAutoDownload = false

        let container = try ModelContainer(for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        context.autosaveEnabled = false
        let podcast = Podcast(url: DiscoveryRecoveryFetcher.feed, title: "Priority recovery")
        context.insert(podcast)
        try context.save()
        let manager = PodcastManager(modelContext: context, feedFetcher: DiscoveryRecoveryFetcher(unchanged: true),
                                     storeURLProvider: { nil }, storeHealthCheck: { true })
        manager.settingsManager = settings
        manager.associateWithCurrentProfile(url: podcast.url)
        manager.loadSubscriptions()
        let owner = try XCTUnwrap(manager.discoveryOwnerKey)

        var parsedPodcast = ParsedPodcast()
        parsedPodcast.title = "Priority recovery"
        let parsedEpisodes = (0..<205).map { index -> ParsedEpisode in
            var episode = ParsedEpisode()
            episode.guid = String(format: "priority-%03d", index)
            episode.title = episode.guid
            episode.audioUrl = "https://cdn.example.test/priority-\(index).mp3"
            // Ties force the cursor to preserve the full pubDate/season/episode/feed-index/GUID comparator.
            episode.pubDate = Date(timeIntervalSince1970: Double(index / 16))
            episode.seasonNumber = (index / 8) % 2
            episode.episodeNumber = Double((index / 4) % 2)
            episode.feedItemIndex = index / 2
            return episode
        }
        let applied = await manager.syncStore.applyFeedResults([
            FeedFetchResult(url: DiscoveryRecoveryFetcher.feed, authHeader: nil,
                parsed: parsedPodcast, episodes: parsedEpisodes)
        ], discoveryOwner: owner)
        XCTAssertTrue(applied.persisted)
        context.refreshAllFromStore()
        manager.loadSubscriptions()

        let audio = AudioManager(queueDefaults: defaults,
            queueSnapshotStore: QueueSnapshotStore(fileURL: directory.appendingPathComponent("queue-v1.json")))
        let player = PlayerManager(audioManager: audio, migrationDefaults: defaults, allowsLaunchMigrations: false)
        player.podcastManager = manager
        manager.playerManager = player
        let download = DownloadManager(downloadsDirectory: directory.appendingPathComponent("downloads"))
        manager.downloadManager = download

        // A 304 has no newEpisodes; recovery must page through durable work only.
        let newlyFetched = await manager.refreshAllFeeds()
        XCTAssertTrue(newlyFetched.isEmpty)
        await manager.processNewEpisodes(newlyFetched, playerManager: player,
            downloadManager: download, settingsManager: settings)

        let expected = parsedEpisodes.sorted { left, right in
            let leftDate = left.pubDate ?? .distantPast
            let rightDate = right.pubDate ?? .distantPast
            if leftDate != rightDate { return leftDate > rightDate }
            if (left.seasonNumber ?? -1) != (right.seasonNumber ?? -1) {
                return (left.seasonNumber ?? -1) > (right.seasonNumber ?? -1)
            }
            if (left.episodeNumber ?? -1) != (right.episodeNumber ?? -1) {
                return (left.episodeNumber ?? -1) > (right.episodeNumber ?? -1)
            }
            if (left.feedItemIndex ?? Int.max) != (right.feedItemIndex ?? Int.max) {
                return (left.feedItemIndex ?? Int.max) < (right.feedItemIndex ?? Int.max)
            }
            return left.guid < right.guid
        }.map(\.guid)
        XCTAssertEqual(player.queue.map(\.id), expected,
            "reverse priority page processing preserves the original full-feed order")
        XCTAssertEqual(player.queue.count, 205, "every captured page contributes exactly once")
        XCTAssertEqual(Set(player.queue.map(\.id)).count, 205)
        let receipt = try await audio.flushQueuePersistence()
        XCTAssertEqual(receipt.includedDiscoveryEvents.count, 205,
            "each page's exact source/event proof reaches the durable queue snapshot")
        let remaining = await SyncStore(container: container).pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertTrue(remaining.allSatisfy { $0.work.queue == .accepted && $0.work.automaticQueueIntent == $0.eventID })
    }

    func test_clientWithoutSavedProfileHasStableRemoteOwner_distinctFromVaultAndOtherBindings() throws {
        let previousID = UserDefaults.standard.object(forKey: "activeProfileId")
        let previousProfiles = UserDefaults.standard.object(forKey: "serverProfiles")
        defer {
            UserDefaults.standard.set(previousID, forKey: "activeProfileId")
            UserDefaults.standard.set(previousProfiles, forKey: "serverProfiles")
        }
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        UserDefaults.standard.removeObject(forKey: "serverProfiles")
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let manager = PodcastManager(modelContext: container.mainContext)
        let vaultOwner = manager.discoveryOwnerKey
        let client = GPodderClient(baseUrl: "https://one.example.test", username: "alice", password: "first-secret", deviceId: "test")
        manager.setSyncClient(client, deviceId: "test")
        XCTAssertTrue(SyncOrchestratorFactory.make(profile: nil, podcastManager: manager, syncClient: client) is GPodderSyncOrchestrator,
                      "the supported profileless route uses remote sync, not Vault")
        let remoteOwner = manager.discoveryOwnerKey
        XCTAssertNotEqual(remoteOwner, vaultOwner, "remote discoveries must never become legacy Vault work")
        manager.setSyncClient(GPodderClient(baseUrl: "https://one.example.test", username: "alice", password: "changed-secret", deviceId: "other-device"), deviceId: "other-device")
        XCTAssertEqual(manager.discoveryOwnerKey, remoteOwner, "credential/device rotation does not rebind discovery work")
        let variants: [(String, String, GPodderClient.ServerFlavor)] = [
            ("https://two.example.test", "alice", .nextcloud),
            ("https://one.example.test", "bob", .nextcloud),
            ("https://one.example.test", "alice", .gpodderNet)
        ]
        for (address, username, flavor) in variants {
            manager.setSyncClient(GPodderClient(baseUrl: address, username: username, password: "irrelevant", deviceId: "test", flavor: flavor), deviceId: "test")
            XCTAssertNotEqual(manager.discoveryOwnerKey, remoteOwner,
                              "a different endpoint/account/backend must not share pending work")
        }
    }

    func test_mismatchedActiveProfileAndClientRefusesFeedPublication_untilRewired() async throws {
        let previousID = UserDefaults.standard.object(forKey: "activeProfileId")
        let previousProfiles = UserDefaults.standard.object(forKey: "serverProfiles")
        let first = ServerProfile(id: "discovery-owner-A", name: "A", baseUrl: "https://one.example.test", username: "alice")
        let second = ServerProfile(id: "discovery-owner-B", name: "B", baseUrl: "https://two.example.test", username: "bob")
        defer {
            UserDefaults.standard.set(previousID, forKey: "activeProfileId")
            UserDefaults.standard.set(previousProfiles, forKey: "serverProfiles")
            UserDefaults.standard.removeObject(forKey: "subscriptionUrls_" + first.id)
        }
        UserDefaults.standard.set(try JSONEncoder().encode([first, second]), forKey: "serverProfiles")
        UserDefaults.standard.set(first.id, forKey: "activeProfileId")
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        context.insert(Podcast(url: DiscoveryRecoveryFetcher.feed, title: "Recovery"))
        try context.save()
        let manager = PodcastManager(modelContext: context, feedFetcher: DiscoveryRecoveryFetcher(unchanged: false))
        manager.associateWithCurrentProfile(url: DiscoveryRecoveryFetcher.feed)
        manager.loadSubscriptions()
        manager.setSyncClient(GPodderClient(baseUrl: "https://one.example.test", username: "alice", password: "secret", deviceId: "test"), deviceId: "test")
        UserDefaults.standard.set(second.id, forKey: "activeProfileId")
        let fetched = await manager.refreshAllFeeds()
        XCTAssertTrue(fetched.isEmpty, "an old client/new profile mismatch must wait for binding resolution")
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<Episode>()), 0,
                       "no feed discovery may be committed with an owner from a different live binding")
        let secondOwner = EpisodeDiscoveryOwner.key(profile: second, activeProfileID: second.id)
        let mislabeled = await manager.syncStore.pendingEpisodeWork(owner: secondOwner, limit: 100)
        XCTAssertTrue(mislabeled.isEmpty, "old-client work cannot be labeled with the new active profile")

        let suiteName = "DiscoveryOwnerOutcome-\(UUID())"
        let queueDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { queueDefaults.removePersistentDomain(forName: suiteName) }
        let downloadDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        defer { try? FileManager.default.removeItem(at: downloadDirectory) }
        let player = PlayerManager(audioManager: AudioManager(queueDefaults: queueDefaults))
        let download = DownloadManager(downloadsDirectory: downloadDirectory)
        let settings = SettingsManager.withTestAccounts()
        manager.settingsManager = settings
        let incomplete = await manager.refreshAndSyncReportingOutcome(playerManager: player, downloadManager: download,
                                                                     settingsManager: settings, isBackground: true)
        XCTAssertFalse(incomplete.completed, "unresolved binding is not a successful empty refresh")
        XCTAssertFalse(Task.isCancelled, "the owned run must not cancel its direct caller")
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        manager.setSyncClient(nil, deviceId: "local")
        manager.subscriptions = []
        let recovered = await manager.refreshAndSyncReportingOutcome(playerManager: player, downloadManager: download,
                                                                    settingsManager: settings, isBackground: true)
        XCTAssertTrue(recovered.completed, "valid rewiring starts a fresh run; the old mismatch cannot poison it")
    }

    func test_savedRemoteProfilePausedByAdmission_keepsLocalFeedDiscoveryCapable() async throws {
        let suiteName = "PausedDiscoveryBinding-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profile = ServerProfile(id: suiteName, name: "Paused account", baseUrl: "https://paused.example.test", username: "listener")
        defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        defaults.set(profile.id, forKey: "activeProfileId")
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcast = Podcast(url: DiscoveryRecoveryFetcher.feed, title: "Recovery")
        container.mainContext.insert(podcast)
        try container.mainContext.save()
        let manager = PodcastManager(modelContext: container.mainContext, feedFetcher: DiscoveryRecoveryFetcher(unchanged: false))
        manager.settingsManager = settings
        manager.subscriptions = [podcast]
        let admission = DiscoveryRejectingAdmission()
        manager.syncAdmission = admission
        manager.setSyncClient(GPodderClient(baseUrl: "https://paused.example.test", username: "listener", password: "secret", deviceId: "test"), deviceId: "test")
        XCTAssertTrue(manager.isSyncPaused, "precondition: the production admission path unwired the client")
        let owner = EpisodeDiscoveryOwner.key(profile: profile, activeProfileID: profile.id)
        XCTAssertEqual(manager.discoveryOwnerKey, owner, "paused sync retains the saved binding, never legacy Vault")
        let fetched = await manager.refreshAllFeeds()
        XCTAssertEqual(fetched.count, 3, "paused remote sync must not disable local RSS refresh")
        let pending = await manager.syncStore.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(pending.count, 3, "local discovery remains durable for this paused account")
    }

    func test_feedFetchFromPriorLifetimeCannotCommitAfterReturningToSameOwner() async throws {
        let suite = "FeedLeaseReturn-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let previousID = UserDefaults.standard.object(forKey: "activeProfileId")
        let a = ServerProfile(name: "Vault A")
        let b = ServerProfile(name: "Vault B")
        defaults.set(try JSONEncoder().encode([a, b]), forKey: "serverProfiles")
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        settings.activeProfileId = a.id
        UserDefaults.standard.set(a.id, forKey: "activeProfileId")
        defer {
            UserDefaults.standard.set(previousID, forKey: "activeProfileId")
            UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(a.id)")
            defaults.removePersistentDomain(forName: suite)
        }
        let container = try ModelContainer(for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let feed = Podcast(url: DiscoveryRecoveryFetcher.feed, title: "Recovery")
        context.insert(feed)
        try context.save()
        let fetched = expectation(description: "old feed fetch entered")
        let switched = expectation(description: "binding publication never waits for feed network")
        let gate = DiscoveryProcessingGate()
        let manager = PodcastManager(modelContext: context,
            feedFetcher: ParkedDiscoveryRecoveryFetcher(gate: gate, entered: fetched))
        manager.settingsManager = settings
        manager.associateWithCurrentProfile(url: feed.url)
        manager.loadSubscriptions()
        let oldLease = try XCTUnwrap(manager.captureDiscoveryLease())
        let refresh = Task { await manager.refreshAllFeeds().isEmpty }
        await fulfillment(of: [fetched], timeout: 5)
        let publication = Task {
            defer { switched.fulfill() }
            for profile in [b, a] {
                try await manager.withDiscoveryBindingPublication(profile: profile, activeProfileID: profile.id, client: nil) {
                    settings.activeProfileId = profile.id
                    UserDefaults.standard.set(profile.id, forKey: "activeProfileId")
                }
            }
        }
        await fulfillment(of: [switched], timeout: 5)
        await gate.release()
        try await publication.value
        let returnedLease = try XCTUnwrap(manager.captureDiscoveryLease())
        XCTAssertEqual(returnedLease.ownerKey, oldLease.ownerKey)
        XCTAssertNotEqual(returnedLease.generation, oldLease.generation)
        let resultWasEmpty = await refresh.value
        XCTAssertTrue(resultWasEmpty, "a fetch started in an older lifetime is discarded even when A returns")
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<Episode>()), 0)
        let stale = await manager.syncStore.pendingEpisodeWork(owner: oldLease.ownerKey, limit: 100)
        XCTAssertTrue(stale.isEmpty, "no event may be written after a newer binding was published")
    }

    func test_discoveryDownloadAcceptanceStaysIndependentOfQueueInteractionAndFailedSnapshot() async throws {
        for refusesSnapshot in [false, true] {
            let suite = "DiscoveryQueueAndDownload-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            let container = try ModelContainer(for: Podcast.self, Episode.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let context = container.mainContext
            let feed = DiscoveryRecoveryFetcher.feed
            let podcast = Podcast(url: feed, title: "Discovery")
            context.insert(podcast)
            try context.save()
            let manager = PodcastManager(modelContext: context, storeURLProvider: { nil }, storeHealthCheck: { true })
            let settings = SettingsManager.withTestAccounts(defaults: defaults)
            settings.defaultAutoQueueMode = .priority
            settings.defaultAutoDownload = true
            settings.newEpisodeNotificationsEnabled = false
            manager.settingsManager = settings
            manager.subscriptions = [podcast]
            let owner = try XCTUnwrap(manager.discoveryOwnerKey)
            var parsed = ParsedPodcast(); parsed.title = podcast.title
            var row = ParsedEpisode(); row.guid = "recovered"; row.title = "Recovered"
            row.audioUrl = "https://download.example.test/recovered.mp3"
            let store = SyncStore(container: container)
            let apply = await store.applyFeedResults([FeedFetchResult(url: feed, authHeader: nil,
                parsed: parsed, episodes: [row])], discoveryOwner: owner)
            XCTAssertTrue(apply.persisted)
            let seed = await store.pendingEpisodeWork(owner: owner, limit: 100)
            let event = try XCTUnwrap(seed.first)
            let queueFile = directory.appendingPathComponent("queue.json")
            let snapshotStore = QueueSnapshotStore(fileURL: queueFile, writeStaged: { data, url in
                if refusesSnapshot { throw SnapshotTestError.diskFull }
                try data.write(to: url)
            })
            let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: snapshotStore)
            try await audio.awaitQueueRestoration()
            let player = PlayerManager(audioManager: audio, migrationDefaults: defaults, allowsLaunchMigrations: false)
            player.settingsManager = settings
            player.podcastManager = manager
            manager.playerManager = player
            let downloadDirectory = directory.appendingPathComponent("downloads")
            let metadata = DownloadSourceMetadataStore(directory: downloadDirectory)
            let transport = FakeDownloadTransport()
            let downloads = DownloadManager(downloadsDirectory: downloadDirectory, sourceMetadataStore: metadata,
                transport: transport)
            manager.downloadManager = downloads
            try await downloads.waitUntilReady()
            await downloads.waitForSettledOperations()

            await manager.processNewEpisodes([], playerManager: player, downloadManager: downloads, settingsManager: settings)
            await downloads.waitForSettledOperations()
            let pending = await SyncStore(container: container).pendingEpisodeWork(owner: owner, limit: 100)
            let result = try XCTUnwrap(pending.first { $0.eventID == event.eventID })
            XCTAssertEqual(result.work.queue, refusesSnapshot ? .pending : .accepted)
            XCTAssertEqual(result.work.automaticQueueIntent, event.eventID)
            XCTAssertEqual(result.isInteracted, !refusesSnapshot)
            XCTAssertEqual(result.work.download, .accepted, "queue interaction or a queue file failure never consumes the download")
            XCTAssertEqual(result.work.notification, .pending)
            let receipt = try await metadata.acceptedRequest(guid: row.guid)
            XCTAssertEqual(receipt?.payload.origin, DownloadDiscoveryOrigin(ownerKey: owner, eventID: event.eventID))
            XCTAssertEqual(receipt?.payload.context.originalAudioURL, row.audioUrl)
            XCTAssertEqual(transport.started.count, 1)
            await downloads.waitForRecordWrites()
        }
    }

    /// The Ultra after-sync pass is the last thing a cycle does, so a slow Ultra server cannot hold back the
    /// alert a listener is waiting for: by the time the pass starts, this cycle's alert has been handed to the system.
    func test_ultraAfterSyncPass_startsOnlyAfterAlertDelivery() async throws {
        let fixture = try NotificationRecoveryFixture()
        let profile = ServerProfile(id: "AlertOrder-\(fixture.suite)", name: "Alert order")
        defer {
            UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(profile.id)")
            fixture.cleanUp()
        }
        let roster = try JSONEncoder().encode([profile])
        fixture.defaults.set(roster, forKey: "serverProfiles")
        fixture.defaults.set(profile.id, forKey: "activeProfileId")
        UserDefaults.standard.set(roster, forKey: "serverProfiles")
        UserDefaults.standard.set(profile.id, forKey: "activeProfileId")
        fixture.settings.activeProfileId = profile.id
        let owner = EpisodeDiscoveryOwner.key(profile: profile, activeProfileID: profile.id)
        _ = try await fixture.seed(count: 1, owner: owner)
        let container = try ModelContainer(for: Podcast.self, Episode.self, configurations: ModelConfiguration(url: fixture.storeURL))
        let storeURL = fixture.storeURL
        let center = fixture.center
        let manager = PodcastManager(modelContext: container.mainContext, feedFetcher: DiscoveryRecoveryFetcher(unchanged: true),
                                     storeURLProvider: { storeURL }, storeHealthCheck: { center.storeIsHealthy })
        fixture.settings.defaultAutoDownload = false
        manager.settingsManager = fixture.settings
        manager.episodeNotificationService = fixture.service
        manager.subscriptions = try container.mainContext.fetch(FetchDescriptor<Podcast>())
        manager.associateWithCurrentProfile(url: NotificationRecoveryFixture.feed)
        manager.loadSubscriptions()
        XCTAssertEqual(manager.discoveryOwnerKey, owner, "precondition: the fixture's settings, saved profile and manager share one owner")
        let queueSuite = "UltraPassAlertOrder-\(UUID())"
        let queueDefaults = try XCTUnwrap(UserDefaults(suiteName: queueSuite))
        defer { queueDefaults.removePersistentDomain(forName: queueSuite) }
        let audio = AudioManager(queueDefaults: queueDefaults,
                                 queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.directory.appendingPathComponent("queue.json")))
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio)
        player.podcastManager = manager
        player.settingsManager = fixture.settings
        let downloads = DownloadManager(downloadsDirectory: fixture.directory.appendingPathComponent("downloads"))
        manager.downloadManager = downloads
        XCTAssertEqual(center.addCallCount, 0, "precondition: no alert has been handed to the system yet")

        var alertsAtThePassStart: [Int] = []
        manager.afterSyncPass = { alertsAtThePassStart.append(center.addCallCount) }
        _ = await manager.refreshAndSyncReportingOutcome(playerManager: player, downloadManager: downloads,
                                                         settingsManager: fixture.settings, isBackground: true)

        XCTAssertEqual(center.addCallCount, 1, "precondition: the cycle delivered the pending alert")
        XCTAssertEqual(alertsAtThePassStart, [1], "the alert had been delivered when the pass started")
    }

    func test_listenerSuppressionPreservesSystemAcceptanceEvidence() async throws {
        for feedOnly in [false, true] {
            let fixture = try NotificationRecoveryFixture()
            defer { fixture.cleanUp() }
            let owner = EpisodeDiscoveryOwner.key(profile: nil, activeProfileID: nil)
            let seeded = try await fixture.seed(count: 1, owner: owner)
            let row = try XCTUnwrap(seeded.first)
            fixture.center.refuseAcknowledgementAfterAdd = true
            try await fixture.drain()
            let afterAdd = try await fixture.rows(owner: owner)
            let frozen = try XCTUnwrap(afterAdd.first?.work.notificationEnvelope)
            fixture.center.refuseAcknowledgementAfterAdd = false
            fixture.center.allowStore()
            let receipt = try await fixture.suppress(row, owner: owner, feedOnly: feedOnly)
            XCTAssertEqual(receipt?.rows.count, 1)
            let afterSuppression = try await fixture.rows(owner: owner)
            XCTAssertEqual(afterSuppression.first?.work.notification, .pending)
            XCTAssertEqual(afterSuppression.first?.work.notificationEnvelope, frozen,
                           "system acceptance must remain recoverable after listener action")
            fixture.center.markDelivered()
            try await fixture.drain()
            let reconciled = try await fixture.rows(owner: owner)
            XCTAssertTrue(reconciled.isEmpty, "system evidence settles the last remaining work")
            XCTAssertEqual(fixture.center.addCallCount, 1)
        }
    }

    func test_listenerSuppressionDoesNotRetryAnUnsentFrozenNotification() async throws {
        for feedOnly in [false, true] {
            let fixture = try NotificationRecoveryFixture()
            defer { fixture.cleanUp() }
            let owner = EpisodeDiscoveryOwner.key(profile: nil, activeProfileID: nil)
            let seeded = try await fixture.seed(count: 1, owner: owner)
            let row = try XCTUnwrap(seeded.first)
            fixture.center.failAdds = true
            try await fixture.drain()
            fixture.center.failAdds = false
            let receipt = try await fixture.suppress(row, owner: owner, feedOnly: feedOnly)
            XCTAssertEqual(receipt?.rows.count, 1)
            let afterSuppression = try await fixture.rows(owner: owner)
            XCTAssertEqual(afterSuppression.first?.work.notification, .pending)
            XCTAssertNotNil(afterSuppression.first?.work.notificationEnvelope)
            try await fixture.drain()
            let reconciled = try await fixture.rows(owner: owner)
            XCTAssertTrue(reconciled.isEmpty, "unsent work is suppressed and settled")
            XCTAssertEqual(fixture.center.addCallCount, 1, "listener action prevents an unsent retry")
        }
    }

    func test_failedAlertThenSystemAcceptanceSurvivesRestartWithoutRepeating() async throws {
        let fixture = try NotificationRecoveryFixture()
        defer { fixture.cleanUp() }
        let owner = EpisodeDiscoveryOwner.key(profile: nil, activeProfileID: nil)
        let seeds = try await fixture.seed(count: 1, owner: owner)
        let neighboringOwner = "another-alert-owner"
        let neighbor = try await fixture.seed(count: 1, owner: neighboringOwner, feed: "https://neighbor.example.test/feed")
        let original = try XCTUnwrap(seeds.first)
        let request = fixture.center

        request.failAdds = true
        try await fixture.drain()
        let afterFailure = try await fixture.rows(owner: owner)
        let pending = try XCTUnwrap(afterFailure.first)
        let envelope = try XCTUnwrap(pending.work.notificationEnvelope)
        XCTAssertEqual(pending.work.notification, .pending)
        XCTAssertEqual(envelope.memberEventIDs, [original.eventID])
        XCTAssertEqual(request.addCallCount, 1)

        request.failAdds = false
        request.refuseAcknowledgementAfterAdd = true
        try await fixture.drain()
        let afterAdd = try await fixture.rows(owner: owner)
        XCTAssertEqual(afterAdd.first?.work.notification, .pending)
        XCTAssertEqual(afterAdd.first?.work.notificationEnvelope, envelope)
        XCTAssertEqual(request.addCallCount, 2)

        // Model a restart after the alert moved from pending to visible. System evidence
        // must settle exactly the frozen events, even if the listener now disables alerts.
        request.refuseAcknowledgementAfterAdd = false
        request.allowStore()
        request.markDelivered()
        fixture.settings.newEpisodeNotificationsEnabled = false
        try await fixture.drain()
        let afterRestart = try await fixture.rows(owner: owner)
        XCTAssertEqual(afterRestart.first?.work.notification, .accepted)
        XCTAssertEqual(afterRestart.first?.work.queue, .pending)
        XCTAssertEqual(afterRestart.first?.work.download, .pending)
        XCTAssertNil(afterRestart.first?.work.notificationEnvelope)
        XCTAssertEqual(request.addCallCount, 2)
        XCTAssertEqual(request.attemptedRequests.map(\.identifier),
                       Array(repeating: "new-episode-\(envelope.requestID.uuidString)", count: 2))
        XCTAssertEqual(request.attemptedRequests.map(\.content.body), Array(repeating: envelope.body, count: 2))
        let otherRows = try await fixture.rows(owner: neighboringOwner)
        XCTAssertEqual(otherRows.map(\.work), neighbor.map(\.work), "another owner's work is untouched")
        XCTAssertEqual(otherRows.map(\.feedURL), neighbor.map(\.feedURL), "a shared GUID keeps its exact feed")
    }

    func test_deliveredPageCannotAcknowledgeSecondPageOrNewArrival() async throws {
        let fixture = try NotificationRecoveryFixture()
        defer { fixture.cleanUp() }
        let owner = EpisodeDiscoveryOwner.key(profile: nil, activeProfileID: nil)
        let original = try await fixture.seed(count: 105, owner: owner)
        fixture.center.failAdds = true
        try await fixture.drain()
        let pending = try await fixture.rows(owner: owner)
        let first = try XCTUnwrap(pending.first?.work.notificationEnvelope)
        let byEnvelope = Dictionary(grouping: pending, by: { $0.work.notificationEnvelope?.requestID })
        XCTAssertEqual(byEnvelope.values.map(\.count).sorted(), [5, 100])
        XCTAssertEqual(Set(pending.map(\.eventID)), Set(original.map(\.eventID)))
        XCTAssertEqual(fixture.center.addCallCount, 2)
        fixture.center.setDelivered(["new-episode-\(first.requestID.uuidString)"])

        _ = try await fixture.seed(count: 106, owner: owner)
        try await fixture.drain()
        let after = try await fixture.rows(owner: owner)
        let settled = Set(after.filter { $0.work.notification == .accepted }.map(\.eventID))
        XCTAssertEqual(settled, Set(first.memberEventIDs))
        XCTAssertEqual(fixture.center.addCallCount, 4,
                       "retry only the unaccepted page and a distinct new envelope for the late discovery")
        let stillPending = after.filter { $0.work.notification == .pending }
        let oldWork = pending.filter { !settled.contains($0.eventID) }
        let oldByID = Dictionary(uniqueKeysWithValues: oldWork.map { ($0.eventID, $0.work.notificationEnvelope) })
        for row in stillPending where oldByID.keys.contains(row.eventID) {
            XCTAssertEqual(row.work.notificationEnvelope, oldByID[row.eventID] ?? nil,
                           "a later arrival cannot change the frozen envelope")
        }
        XCTAssertEqual(stillPending.filter { oldByID[$0.eventID] == nil }.count, 1)
    }

    func test_retryReplacesFrozenMembershipAfterListenerStateChanges() async throws {
        let fixture = try NotificationRecoveryFixture()
        defer { fixture.cleanUp() }
        let owner = EpisodeDiscoveryOwner.key(profile: nil, activeProfileID: nil)
        _ = try await fixture.seed(count: 4, owner: owner)
        fixture.center.failAdds = true
        try await fixture.drain()
        let frozen = try await fixture.rows(owner: owner)
        let old = try XCTUnwrap(frozen.first?.work.notificationEnvelope)
        XCTAssertEqual(old.memberEventIDs.count, 4)

        try fixture.markListenerStatesForRetry()
        fixture.center.failAdds = false
        try await fixture.drain(hiddenGUID: "alert-3")
        let rows = try await fixture.rows(owner: owner)
        let byGUID = Dictionary(uniqueKeysWithValues: rows.map { ($0.episodeGUID, $0) })
        XCTAssertEqual(byGUID["alert-0"]?.work.notification, .suppressed, "played")
        XCTAssertEqual(byGUID["alert-1"]?.work.notification, .suppressed, "explicit interaction")
        XCTAssertEqual(byGUID["alert-2"]?.work.notification, .accepted, "automatic queue interaction")
        XCTAssertEqual(byGUID["alert-3"]?.work.notification, .suppressed, "hidden")
        let replacement = try XCTUnwrap(fixture.center.attemptedRequests.last)
        XCTAssertNotEqual(replacement.identifier, "new-episode-\(old.requestID.uuidString)")
        XCTAssertEqual(replacement.content.body, "Episode 2")
    }

    func test_foregroundPolicyChangeReplacesFrozenMembership() async throws {
        let fixture = try NotificationRecoveryFixture()
        defer { fixture.cleanUp() }
        let owner = EpisodeDiscoveryOwner.key(profile: nil, activeProfileID: nil)
        _ = try await fixture.seed(count: 2, owner: owner)
        fixture.center.failAdds = true
        try await fixture.drain()
        let frozen = try await fixture.rows(owner: owner)
        let old = try XCTUnwrap(frozen.first?.work.notificationEnvelope)
        XCTAssertEqual(old.memberEventIDs.count, 2)

        fixture.service.applicationStateProvider = { .active }
        fixture.center.failAdds = false
        try await fixture.drain()
        let rows = try await fixture.rows(owner: owner)
        let aged = try XCTUnwrap(rows.first { $0.episodeGUID == "alert-0" })
        let fresh = try XCTUnwrap(rows.first { $0.episodeGUID == "alert-1" })
        XCTAssertEqual(aged.work.notification, .accepted)
        XCTAssertEqual(fresh.work.notification, .suppressed)
        XCTAssertEqual(fixture.center.addCallCount, 2)
        let latest = try XCTUnwrap(fixture.center.attemptedRequests.last)
        XCTAssertNotEqual(latest.identifier, "new-episode-\(old.requestID.uuidString)")
        XCTAssertEqual(latest.content.body, "Episode 0")
    }

    #if DEBUG
    func test_bindingPublicationJoinsNoncooperativeAlertAdd_thenOriginalOwnerReconcilesEvidence() async throws {
        let fixture = try NotificationRecoveryFixture()
        defer {
            for id in ["AlertOwnerA-\(fixture.suite)", "AlertOwnerB-\(fixture.suite)"] {
                UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(id)")
            }
            fixture.cleanUp()
        }

        let profileA = ServerProfile(id: "AlertOwnerA-\(fixture.suite)", name: "Alert owner A")
        let profileB = ServerProfile(id: "AlertOwnerB-\(fixture.suite)", name: "Alert owner B")
        let roster = try JSONEncoder().encode([profileA, profileB])
        fixture.defaults.set(roster, forKey: "serverProfiles")
        fixture.defaults.set(profileA.id, forKey: "activeProfileId")
        UserDefaults.standard.set(roster, forKey: "serverProfiles")
        UserDefaults.standard.set(profileA.id, forKey: "activeProfileId")
        fixture.settings.activeProfileId = profileA.id

        let ownerA = EpisodeDiscoveryOwner.key(profile: profileA, activeProfileID: profileA.id)
        let ownerB = EpisodeDiscoveryOwner.key(profile: profileB, activeProfileID: profileB.id)
        let aSeed = try await fixture.seed(count: 1, owner: ownerA)
        let bFeed = "https://other-alerts.example.test/feed"
        let bSeed = try await fixture.seed(count: 1, owner: ownerB, feed: bFeed)
        let aEvent = try XCTUnwrap(aSeed.first?.eventID)
        let bEvent = try XCTUnwrap(bSeed.first?.eventID)

        let container = try ModelContainer(for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(url: fixture.storeURL))
        let storeURL = fixture.storeURL
        let manager = PodcastManager(modelContext: container.mainContext,
            storeURLProvider: { storeURL }, storeHealthCheck: { true })
        manager.settingsManager = fixture.settings
        manager.episodeNotificationService = fixture.service
        let shows = try container.mainContext.fetch(FetchDescriptor<Podcast>())
        manager.subscriptions = shows
        manager.associateWithCurrentProfile(url: NotificationRecoveryFixture.feed)
        manager.loadSubscriptions()
        XCTAssertEqual(manager.discoveryOwnerKey, ownerA, "fixture settings, saved profile and manager must share owner A")

        let addEntered = expectation(description: "system accepted add entered but has not returned")
        let center = NoncooperativeNotificationAddCenter(entered: addEntered)
        fixture.service.notificationCenter = center
        let oldLease = try XCTUnwrap(manager.captureDiscoveryLease())
        let oldDrain = Task {
            await manager.drainPendingNotificationWork(lease: oldLease, settingsManager: fixture.settings)
        }
        let addResult = await XCTWaiter.fulfillment(of: [addEntered], timeout: 2)
        let observedRequestID = await center.firstRequestIdentifier()
        guard addResult == .completed, let requestID = observedRequestID else {
            await center.releaseAdd()
            await oldDrain.value
            XCTFail("notification add never entered")
            return
        }
        let afterEnvelopeSave: [PendingEpisodeWorkSnapshot]
        do {
            afterEnvelopeSave = try await fixture.rows(owner: ownerA)
        } catch {
            await center.releaseAdd()
            await oldDrain.value
            throw error
        }
        guard let frozenA = afterEnvelopeSave.first?.work.notificationEnvelope else {
            await center.releaseAdd()
            await oldDrain.value
            XCTFail("the exact notification envelope must be durable before system add")
            return
        }
        XCTAssertEqual(requestID, frozenA.systemIdentifier)

        var bDidPublish = false
        let publicationEntered = expectation(description: "binding publication requested while add is still parked")
        manager.discoveryCoordinator.publicationRequested = { _ in publicationEntered.fulfill() }
        let publishB = Task {
            try await manager.withDiscoveryBindingPublication(profile: profileB, activeProfileID: profileB.id, client: nil) {
                fixture.defaults.set(roster, forKey: "serverProfiles")
                fixture.defaults.set(profileB.id, forKey: "activeProfileId")
                UserDefaults.standard.set(roster, forKey: "serverProfiles")
                UserDefaults.standard.set(profileB.id, forKey: "activeProfileId")
                fixture.settings.activeProfileId = profileB.id
                manager.switchActiveProfile(to: profileB.id)
                manager.setSyncClient(nil, deviceId: profileB.deviceId)
                manager.subscriptions = []
                bDidPublish = true
            }
        }
        let publicationRequestResult = await XCTWaiter.fulfillment(of: [publicationEntered], timeout: 2)
        XCTAssertEqual(publicationRequestResult, .completed)
        manager.discoveryCoordinator.publicationRequested = nil
        XCTAssertFalse(bDidPublish, "publication must join the noncooperative add before exposing owner B")
        XCTAssertEqual(fixture.settings.activeProfileId, profileA.id)
        XCTAssertNil(manager.captureDiscoveryLease(), "A is closed while publication is waiting")

        await center.releaseAdd()
        let publicationResult = await publishB.result
        await oldDrain.value
        try publicationResult.get()
        XCTAssertTrue(bDidPublish)
        XCTAssertEqual(fixture.settings.activeProfileId, profileB.id)
        let afterB = try await fixture.rows(owner: ownerA)
        XCTAssertEqual(afterB.first?.eventID, aEvent)
        XCTAssertEqual(afterB.first?.work.notification, .pending,
                       "the cancelled A delivery cannot acknowledge its event after B publishes")
        XCTAssertEqual(afterB.first?.work.notificationEnvelope, frozenA,
                       "the exact request remains recoverable by its original owner")
        let bStillPending = try await fixture.rows(owner: ownerB)
        XCTAssertEqual(bStillPending.map(\.eventID), [bEvent])
        XCTAssertEqual(bStillPending.first?.work.notification, .pending,
                       "an old-owner result cannot acknowledge B's event")
        let systemPending = await center.pendingNotificationRequests()
        XCTAssertEqual(systemPending.map(\.identifier), [requestID],
                       "the noncooperative platform add completed after cancellation")

        // Return to A. Its new lease must reconcile the platform's positive evidence without adding again.
        let publishA = Task {
            try await manager.withDiscoveryBindingPublication(profile: profileA, activeProfileID: profileA.id, client: nil) {
                fixture.defaults.set(roster, forKey: "serverProfiles")
                fixture.defaults.set(profileA.id, forKey: "activeProfileId")
                UserDefaults.standard.set(roster, forKey: "serverProfiles")
                UserDefaults.standard.set(profileA.id, forKey: "activeProfileId")
                fixture.settings.activeProfileId = profileA.id
                manager.switchActiveProfile(to: profileA.id)
                manager.setSyncClient(nil, deviceId: profileA.deviceId)
                manager.loadSubscriptions()
            }
        }
        try await publishA.value
        let newALease = try XCTUnwrap(manager.captureDiscoveryLease())
        XCTAssertEqual(newALease.ownerKey, ownerA)
        XCTAssertNotEqual(newALease, oldLease)
        await manager.drainPendingNotificationWork(lease: newALease, settingsManager: fixture.settings)

        let reconciledA = try await fixture.rows(owner: ownerA)
        XCTAssertEqual(reconciledA.first?.eventID, aEvent)
        XCTAssertEqual(reconciledA.first?.work.notification, .accepted)
        XCTAssertNil(reconciledA.first?.work.notificationEnvelope)
        XCTAssertEqual(reconciledA.first?.work.queue, .pending)
        XCTAssertEqual(reconciledA.first?.work.download, .pending)
        let untouchedB = try await fixture.rows(owner: ownerB)
        XCTAssertEqual(untouchedB.map(\.eventID), [bEvent])
        XCTAssertEqual(untouchedB.first?.work.notification, .pending)
        let totalAdds = await center.addCallCount
        XCTAssertEqual(totalAdds, 1, "A's later pass uses pending system evidence rather than adding a duplicate")
    }

    #endif

    private func discoverThenCancel(storeURL: URL) async throws -> (owner: String, events: [UUID]) {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(url: storeURL))
        let context = container.mainContext
        context.autosaveEnabled = false
        let podcast = Podcast(url: DiscoveryRecoveryFetcher.feed, title: "Recovery")
        context.insert(podcast)
        context.insert(Episode(guid: "historic", title: "Historic", podcast: podcast))
        try context.save()
        let manager = PodcastManager(modelContext: context, feedFetcher: DiscoveryRecoveryFetcher(unchanged: false))
        manager.associateWithCurrentProfile(url: podcast.url)
        manager.loadSubscriptions()
        let committed = expectation(description: "feed committed before processing")
        let gate = DiscoveryProcessingGate()
        let task = Task {
            _ = await manager.refreshAllFeeds()
            await gate.wait(entered: committed)
            guard !Task.isCancelled else { return }
            XCTFail("processing must not start after this refresh was cancelled")
        }
        await fulfillment(of: [committed], timeout: 10)
        task.cancel()
        await gate.release()
        await task.value
        context.refreshAllFromStore()
        let episodes = try context.fetch(FetchDescriptor<Episode>())
        XCTAssertEqual(episodes.count, 3, "feed insertion completed before cancellation")
        let owner = try XCTUnwrap(episodes.first { $0.guid == "fresh-first" }?.pendingDiscoveryOwnerKey,
                                 "committed feed discoveries need durable ownership before processing begins")
        let pending = await manager.syncStore.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(pending.count, 2)
        return (owner, pending.map(\.eventID))
    }
}

private actor DiscoveryProcessingGate {
    private var continuation: CheckedContinuation<Void, Never>?
    func wait(entered: XCTestExpectation) async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            entered.fulfill()
        }
    }
    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private struct DiscoveryRecoveryFetcher: FeedFetching {
    static let feed = "https://recovery.example.test/feed.xml"
    let unchanged: Bool
    func fetchFeed(url: String, authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        guard !unchanged else { return nil }
        var podcast = ParsedPodcast()
        podcast.title = "Recovery"
        let episodes = ["fresh-first", "historic", "fresh-second"].enumerated().map { index, guid in
            var episode = ParsedEpisode()
            episode.guid = guid
            episode.title = guid
            episode.audioUrl = "https://cdn.example.test/\(guid).mp3"
            episode.feedItemIndex = index
            return episode
        }
        return (podcast, episodes)
    }
}

private struct ParkedDiscoveryRecoveryFetcher: FeedFetching {
    let gate: DiscoveryProcessingGate
    let entered: XCTestExpectation
    func fetchFeed(url: String, authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        await gate.wait(entered: entered)
        return try await DiscoveryRecoveryFetcher(unchanged: false).fetchFeed(url: url, authHeader: authHeader)
    }
}

@MainActor
private final class DiscoveryRejectingAdmission: SyncAdmission {
    func admits(_ client: any SyncClient) -> Bool { false }
    func serverReportedAccountLocked() {}
}

@MainActor
private final class NotificationRecoveryFixture {
    static let feed = "https://alerts.example.test/feed"

    let directory: URL
    let storeURL: URL
    let suite: String
    let defaults: UserDefaults
    let settings: SettingsManager
    let service = NewEpisodeNotificationService()
    let center = RecoveryNotificationCenter()
    let originalProfileID: Any?
    let originalProfiles: Any?

    init() throws {
        suite = "DurableAlertRecovery-\(UUID())"
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        storeURL = directory.appendingPathComponent("library.store")
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        settings = SettingsManager.withTestAccounts(defaults: defaults)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        originalProfileID = UserDefaults.standard.object(forKey: "activeProfileId")
        originalProfiles = UserDefaults.standard.object(forKey: "serverProfiles")
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        UserDefaults.standard.removeObject(forKey: "serverProfiles")
        settings.newEpisodeNotificationsEnabled = true
        service.notificationCenter = center
        service.applicationStateProvider = { .background }
    }

    func cleanUp() {
        UserDefaults.standard.set(originalProfileID, forKey: "activeProfileId")
        UserDefaults.standard.set(originalProfiles, forKey: "serverProfiles")
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    private func open() throws -> ModelContainer {
        try ModelContainer(for: Podcast.self, Episode.self, configurations: ModelConfiguration(url: storeURL))
    }

    func seed(count: Int, owner: String, feed: String = NotificationRecoveryFixture.feed) async throws -> [PendingEpisodeWorkSnapshot] {
        let container = try open()
        let context = container.mainContext
        if try context.fetch(FetchDescriptor<Podcast>()).allSatisfy({ $0.url != feed }) {
            let show = Podcast(url: feed, title: "Alerts")
            var policy = show.effectiveSettings
            policy.notificationsEnabled = true
            show.effectiveSettings = policy
            context.insert(show)
            try context.save()
        }
        var parsed = ParsedPodcast()
        parsed.title = "Alerts"
        let episodes = (0..<count).map { index in
            var episode = ParsedEpisode()
            episode.guid = "alert-\(index)"
            episode.title = "Episode \(index)"
            episode.audioUrl = "https://alerts.example.test/\(index).mp3"
            episode.feedItemIndex = index
            episode.pubDate = index == 0 ? Date(timeIntervalSince1970: 1) : Date()
            return episode
        }
        let writer = SyncStore(container: container, storeURL: storeURL, storeHealthCheck: { true })
        let applied = await writer.applyFeedResults([FeedFetchResult(url: feed, authHeader: nil,
            parsed: parsed, episodes: episodes)], discoveryOwner: owner)
        XCTAssertTrue(applied.persisted)
        return try await rows(owner: owner)
    }

    func rows(owner: String) async throws -> [PendingEpisodeWorkSnapshot] {
        let reader = SyncStore(container: try open(), storeURL: storeURL, storeHealthCheck: { true })
        let captured = await reader.capturePendingEpisodeWorkCursor(owner: owner)
        var cursor = try XCTUnwrap(captured)
        var result: [PendingEpisodeWorkSnapshot] = []
        while !cursor.isExhausted {
            let page = await reader.pendingEpisodeWork(owner: owner, episodeIDs: cursor.nextPage())
            result += try XCTUnwrap(page)
        }
        return result
    }

    func markListenerStatesForRetry() throws {
        let container = try open()
        let context = container.mainContext
        let episodes = try context.fetch(FetchDescriptor<Episode>())
        for episode in episodes {
            switch episode.guid {
            case "alert-0": episode.isPlayed = true
            case "alert-1": episode.isInteracted = true
            case "alert-2":
                episode.isInteracted = true
                var work = try JSONDecoder().decode(PendingEpisodeWork.self, from: XCTUnwrap(episode.pendingDiscoveryData))
                work.automaticQueueIntent = work.eventID
                episode.pendingDiscoveryData = try JSONEncoder().encode(work)
            default: break
            }
        }
        try context.save()
    }

    func suppress(_ row: PendingEpisodeWorkSnapshot, owner: String,
                  feedOnly: Bool) async throws -> EpisodeDiscoverySuppressionReceipt? {
        let container = try open()
        let store = SyncStore(container: container, storeURL: storeURL)
        if feedOnly { return await store.suppressPendingEpisodeWork(feedURL: row.feedURL, ownerKey: owner) }
        let target = EpisodeDiscoveryTarget(episodeID: nil, feedURL: row.feedURL,
            episodeGUID: row.episodeGUID, audioURL: row.sourceAudioURL)
        return await store.suppressPendingEpisodeWork([target], ownerKey: owner)
    }

    func drain(hiddenGUID: String? = nil) async throws {
        let container = try open()
        let request = center
        let database = storeURL
        let manager = PodcastManager(modelContext: container.mainContext, storeURLProvider: { database },
                                     storeHealthCheck: { request.storeIsHealthy })
        manager.settingsManager = settings
        manager.subscriptions = try container.mainContext.fetch(FetchDescriptor<Podcast>())
        manager.episodeNotificationService = service
        if let hiddenGUID {
            manager.episodeActionSync.applyHiddenChanges([HiddenStateChange(guid: hiddenGUID, hidden: true)],
                                                         origin: .localUserAction, holdingWrite: true)
        }
        let lease = try XCTUnwrap(manager.captureDiscoveryLease())
        await manager.drainPendingNotificationWork(lease: lease, settingsManager: settings)
    }
}

private final class RecoveryNotificationCenter: NotificationCenterProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var requests: [UNNotificationRequest] = []
    private var pending: [UNNotificationRequest] = []
    private var delivered: Set<String> = []
    private var fail = false
    private var refuseOnAdd = false
    private var healthy = true

    var addCallCount: Int { lock.withLock { calls } }
    var attemptedRequests: [UNNotificationRequest] { lock.withLock { requests } }
    var storeIsHealthy: Bool { lock.withLock { healthy } }
    var failAdds: Bool {
        get { lock.withLock { fail } }
        set { lock.withLock { fail = newValue } }
    }
    var refuseAcknowledgementAfterAdd: Bool {
        get { lock.withLock { refuseOnAdd } }
        set { lock.withLock { refuseOnAdd = newValue } }
    }

    func allowStore() { lock.withLock { healthy = true } }
    func setDelivered(_ identifiers: Set<String>) { lock.withLock { delivered = identifiers } }
    func markDelivered() {
        lock.withLock {
            delivered.formUnion(pending.map(\.identifier))
            pending.removeAll()
        }
    }

    func add(_ request: UNNotificationRequest) async throws {
        try lock.withLock {
            calls += 1
            requests.append(request)
            if fail { throw CocoaError(.fileWriteUnknown) }
            pending.append(request)
            if refuseOnAdd { healthy = false }
        }
    }
    func pendingNotificationRequests() async -> [UNNotificationRequest] { lock.withLock { pending } }
    func deliveredNotificationIdentifiers() async -> Set<String> { lock.withLock { delivered } }
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        XCTFail("background delivery must never ask for permission")
        return false
    }
    func isAuthorized() async -> Bool { true }
}

#if DEBUG
/// `add` parks on an unstructured continuation and deliberately ignores caller cancellation.
/// The publication test releases and joins the exact add/drain/publication tasks before teardown.
private final class NoncooperativeNotificationAddCenter: NotificationCenterProtocol {
    private actor Gate {
        let entered: XCTestExpectation
        var firstIdentifier: String?
        var releaseContinuation: CheckedContinuation<Void, Never>?
        var released = false
        var pending: [String] = []
        var calls = 0

        init(entered: XCTestExpectation) { self.entered = entered }

        func add(identifier: String) async {
            calls += 1
            if firstIdentifier == nil {
                firstIdentifier = identifier
                entered.fulfill()
            }
            if !released {
                await withCheckedContinuation { releaseContinuation = $0 }
            }
            pending.append(identifier)
        }

        func release() {
            released = true
            releaseContinuation?.resume()
            releaseContinuation = nil
        }
    }

    private let gate: Gate
    init(entered: XCTestExpectation) { gate = Gate(entered: entered) }
    var addCallCount: Int { get async { await gate.calls } }
    func firstRequestIdentifier() async -> String? { await gate.firstIdentifier }
    func add(_ request: UNNotificationRequest) async throws { await gate.add(identifier: request.identifier) }
    func releaseAdd() async { await gate.release() }
    func pendingNotificationRequests() async -> [UNNotificationRequest] {
        await gate.pending.map { UNNotificationRequest(identifier: $0, content: UNMutableNotificationContent(), trigger: nil) }
    }
    func deliveredNotificationIdentifiers() async -> Set<String> { [] }
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool { false }
    func isAuthorized() async -> Bool { true }
}
#endif

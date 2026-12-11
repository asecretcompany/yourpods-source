import XCTest
import SwiftData
@testable import YourPods

@MainActor
final class DownloadCleanupTests: XCTestCase {
    
    // MARK: - PodcastSettings migration
    
    func test_podcastSettings_migratesLegacyBoolTrue() async throws {
        // GIVEN: JSON with the old removeDownloadAfterPlay = true
        let json = """
        {"removeDownloadAfterPlay": true}
        """
        let data = json.data(using: .utf8)!
        
        // WHEN: Decoded as PodcastSettings
        let settings = try JSONDecoder().decode(PodcastSettings.self, from: data)
        
        // THEN: Should migrate to .oncePlayed
        XCTAssertEqual(settings.downloadCleanupPolicy, .oncePlayed)
    }
    
    func test_podcastSettings_migratesLegacyBoolFalse() async throws {
        // GIVEN: JSON with the old removeDownloadAfterPlay = false
        let json = """
        {"removeDownloadAfterPlay": false}
        """
        let data = json.data(using: .utf8)!
        
        // WHEN: Decoded
        let settings = try JSONDecoder().decode(PodcastSettings.self, from: data)
        
        // THEN: Should be nil (use global default)
        XCTAssertNil(settings.downloadCleanupPolicy)
    }
    
    func test_podcastSettings_decodesNewPolicy() async throws {
        // GIVEN: JSON with the new downloadCleanupPolicy
        let json = """
        {"downloadCleanupPolicy": "afterOneWeek"}
        """
        let data = json.data(using: .utf8)!
        
        // WHEN: Decoded
        let settings = try JSONDecoder().decode(PodcastSettings.self, from: data)
        
        // THEN: Should decode correctly
        XCTAssertEqual(settings.downloadCleanupPolicy, .afterOneWeek)
    }
    
    func test_podcastSettings_newPolicyTakesPrecedenceOverLegacy() async throws {
        // GIVEN: JSON with BOTH old and new keys (shouldn't happen, but defensive)
        let json = """
        {"removeDownloadAfterPlay": true, "downloadCleanupPolicy": "never"}
        """
        let data = json.data(using: .utf8)!
        
        // WHEN: Decoded
        let settings = try JSONDecoder().decode(PodcastSettings.self, from: data)
        
        // THEN: New key should win
        XCTAssertEqual(settings.downloadCleanupPolicy, .never)
    }
    
    func test_podcastSettings_encodesNewKeyOnly() async throws {
        // GIVEN: Settings with a cleanup policy
        var settings = PodcastSettings()
        settings.downloadCleanupPolicy = .afterOneMonth
        
        // WHEN: Encoded
        let data = try JSONEncoder().encode(settings)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        
        // THEN: Should use new key, not legacy
        XCTAssertEqual(json["downloadCleanupPolicy"] as? String, "afterOneMonth")
        XCTAssertNil(json["removeDownloadAfterPlay"])
    }
    
    // MARK: - DownloadCleanupPolicy display names
    
    func test_policyDisplayNames() async throws {
        XCTAssertEqual(DownloadCleanupPolicy.oncePlayed.displayName, "Once Played")
        XCTAssertEqual(DownloadCleanupPolicy.afterOneWeek.displayName, "After 1 Week")
        XCTAssertEqual(DownloadCleanupPolicy.afterOneMonth.displayName, "After 1 Month")
        XCTAssertEqual(DownloadCleanupPolicy.never.displayName, "Never")
    }
    
    // MARK: - DownloadManager.cleanupExpiredDownloads
    
    func test_cleanupExpiredDownloads_deletesWeekOld() async throws {
        // GIVEN: A download manager with a download played 8 days ago
        let guid = "test-ep-1"
        
        // Simulate a downloaded file
        let testDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: testDir, withIntermediateDirectories: true)
        let dm = DownloadManager(downloadsDirectory: testDir)
        try await dm.waitUntilReady()
        let testFile = testDir.appendingPathComponent("test.mp3")
        try? Data("fake audio".utf8).write(to: testFile)
        dm.downloadedFiles[guid] = testFile
        
        // Set played date to 8 days ago
        dm.playedDates[guid] = Date().addingTimeInterval(-8 * 24 * 3600)
        
        // WHEN: Cleanup runs with afterOneWeek policy
        dm.cleanupExpiredDownloads(globalPolicy: .afterOneWeek, podcastPolicies: [:])
        await dm.waitForSettledOperations()
        
        // THEN: Download should be removed
        XCTAssertNil(dm.downloadedFiles[guid], "Week-old download should be cleaned up")
        XCTAssertNil(dm.playedDates[guid], "Played date should be cleaned up")
        
        // Cleanup
        try? FileManager.default.removeItem(at: testDir)
    }
    
    func test_cleanupExpiredDownloads_keepsRecentDownload() async throws {
        // GIVEN: A download manager with a download played 3 days ago
        let guid = "test-ep-2"
        
        let testDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: testDir, withIntermediateDirectories: true)
        let dm = DownloadManager(downloadsDirectory: testDir)
        try await dm.waitUntilReady()
        let testFile = testDir.appendingPathComponent("test2.mp3")
        try? Data("fake audio".utf8).write(to: testFile)
        dm.downloadedFiles[guid] = testFile
        
        dm.playedDates[guid] = Date().addingTimeInterval(-3 * 24 * 3600)
        
        // WHEN: Cleanup runs with afterOneWeek policy
        dm.cleanupExpiredDownloads(globalPolicy: .afterOneWeek, podcastPolicies: [:])
        await dm.waitForSettledOperations()
        
        // THEN: Download should be kept (only 3 days old)
        XCTAssertNotNil(dm.downloadedFiles[guid], "3-day-old download should be kept under 1-week policy")
        
        // Cleanup
        try? FileManager.default.removeItem(at: testDir)
    }
    
    func test_cleanupExpiredDownloads_perPodcastOverridesGlobal() async throws {
        // GIVEN: Global policy is .never, but per-podcast is .oncePlayed
        let guid = "test-ep-3"
        
        let testDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: testDir, withIntermediateDirectories: true)
        let dm = DownloadManager(downloadsDirectory: testDir)
        try await dm.waitUntilReady()
        let testFile = testDir.appendingPathComponent("test3.mp3")
        try? Data("fake audio".utf8).write(to: testFile)
        dm.downloadedFiles[guid] = testFile
        
        dm.playedDates[guid] = Date() // Just played
        
        // WHEN: Cleanup with global=never but per-podcast=oncePlayed
        dm.cleanupExpiredDownloads(
            globalPolicy: .never,
            podcastPolicies: [guid: .oncePlayed]
        )
        await dm.waitForSettledOperations()
        
        // THEN: Per-podcast policy wins — download should be deleted
        XCTAssertNil(dm.downloadedFiles[guid], "Per-podcast .oncePlayed should override global .never")
        
        try? FileManager.default.removeItem(at: testDir)
    }
    
    func test_cleanupExpiredDownloads_neverPolicyKeepsEverything() async throws {
        // GIVEN: A download played months ago with .never policy
        let guid = "test-ep-4"
        
        let testDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: testDir, withIntermediateDirectories: true)
        let dm = DownloadManager(downloadsDirectory: testDir)
        try await dm.waitUntilReady()
        let testFile = testDir.appendingPathComponent("test4.mp3")
        try? Data("fake audio".utf8).write(to: testFile)
        dm.downloadedFiles[guid] = testFile
        
        dm.playedDates[guid] = Date().addingTimeInterval(-365 * 24 * 3600) // 1 year ago
        
        // WHEN: Cleanup with .never
        dm.cleanupExpiredDownloads(globalPolicy: .never, podcastPolicies: [:])
        await dm.waitForSettledOperations()
        
        // THEN: Should not delete
        XCTAssertNotNil(dm.downloadedFiles[guid], "Never policy should keep downloads forever")
        
        try? FileManager.default.removeItem(at: testDir)
    }
    
    // MARK: - markPlayed guard
    
    func test_markPlayed_ignoresNonDownloadedEpisode() async throws {
        // GIVEN: A download manager with no downloads
        let dm = DownloadManager()
        try await dm.waitUntilReady()
        
        // WHEN: markPlayed is called for a non-downloaded episode
        dm.markPlayed(guid: "not-downloaded")
        
        // THEN: Should not track it
        XCTAssertNil(dm.playedDates["not-downloaded"])
    }

    // MARK: - A download that lands after its episode was played (final review M6)

    /// What an episode's cleanup policy does to a download that finishes after the episode has been played. An
    /// automatic download can wait hours on the Wi-Fi-only session: the user streams the episode meanwhile, and
    /// the file then lands under a policy that fires only when something is played. Only a play that happened
    /// while the download was pending counts: a user who downloads an episode they already played wants the file.
    func test_aDownloadThatLandsAfterItsEpisodeWasPlayed_getsTheCleanupPolicy() async throws {
        enum Moment { case playedBeforeRequest, playedWhilePending, playedThenUnplayedWhilePending, neverPlayed }
        let cases: [(name: String, policy: DownloadCleanupPolicy, moment: Moment, kept: Bool, playedDateRecorded: Bool)] = [
            ("played while pending, delete once played", .oncePlayed, .playedWhilePending, false, false),
            ("played while pending, keep a month", .afterOneMonth, .playedWhilePending, true, true),
            ("played while pending, keep a week", .afterOneWeek, .playedWhilePending, true, true),
            ("played while pending, never delete", .never, .playedWhilePending, true, false),
            ("played, then marked unplayed, while pending", .oncePlayed, .playedThenUnplayedWhilePending, true, false),
            ("played before the download was requested", .oncePlayed, .playedBeforeRequest, true, false),
            ("never played", .oncePlayed, .neverPlayed, true, false),
        ]
        let profileId = "test-profile-landed-downloads"
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        defer {
            for key in ["activeProfileId", "subscriptionUrls_\(profileId)", "lastSubscriptionSync_\(profileId)",
                        "pendingSubscriptionRemovals_\(profileId)"] {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        for row in cases {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("dm-landed-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let transport = FakeDownloadTransport()
            let dm = DownloadManager(downloadsDirectory: directory, transport: transport)
            try await dm.waitUntilReady()
            await dm.waitForSettledOperations()   // a request is decided once launch rehydration has finished

            let container = try ModelContainer(for: Podcast.self, Episode.self,
                                               configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let pm = PodcastManager(modelContext: container.mainContext)
            pm.downloadManager = dm
            let podcast = Podcast(url: "https://landed.example/feed-\(UUID().uuidString)", title: "Landing")
            var settings = PodcastSettings()
            settings.downloadCleanupPolicy = row.policy
            podcast.settings = settings
            container.mainContext.insert(podcast)
            let episode = Episode(guid: "landed-\(UUID().uuidString)", title: "Late", audioUrl: "https://landed.example/1.mp3",
                                  podcast: podcast)
            container.mainContext.insert(episode)
            pm.associateWithCurrentProfile(url: podcast.url)
            pm.loadSubscriptions()
            XCTAssertEqual(pm.subscriptions.count, 1, "[\(row.name)] precondition: the show is subscribed")

            if row.moment == .playedBeforeRequest {
                pm.markEpisodePlayedLocally(podcastUrl: podcast.url, episodeGuid: episode.guid)
            }
            dm.download(try XCTUnwrap(DownloadRequest.make(episode: episode, p3Default: false)))
            await dm.waitForSettledOperations()
            let started = try transport.lastStart(of: episode.guid)
            switch row.moment {
            case .playedWhilePending:
                pm.markEpisodePlayedLocally(podcastUrl: podcast.url, episodeGuid: episode.guid)
            case .playedThenUnplayedWhilePending:
                pm.markEpisodePlayedLocally(podcastUrl: podcast.url, episodeGuid: episode.guid)
                pm.markEpisodeAsUnplayedLocally(podcastUrl: podcast.url, episodeGuid: episode.guid)
            case .playedBeforeRequest, .neverPlayed:
                break
            }
            XCTAssertFalse(dm.isDownloaded(episode.guid), "[\(row.name)] precondition: still pending")

            dm.handleTaskFinished(taskIdentifier: started.taskIdentifier, context: started.context,
                                  location: try DownloadTestFiles.episodeFile(), responseStatus: 200, requestURL: started.url)
            await dm.waitForSettledOperations()
            await dm.waitForRecordWrites()

            XCTAssertEqual(dm.isDownloaded(episode.guid), row.kept, "[\(row.name)]")
            XCTAssertEqual(dm.playedDates[episode.guid] != nil, row.playedDateRecorded,
                           "[\(row.name)] a deferred policy starts its clock when the file lands")
            XCTAssertEqual(dm.record(for: episode.guid) != nil, row.kept, "[\(row.name)] a deleted download leaves no record")
            await dm.waitForRecordWrites()
            await dm.waitForSettledOperations()
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(profileId)")
        }
    }

    // MARK: - Before launch repair has found the downloads (audit downloads-1)

    /// `playedDates` is loaded synchronously by `init`, while `downloadedFiles` is only filled by launch repair.
    /// A sweep that runs in between read "not downloaded" as "already removed" and dropped every retention clock,
    /// so the downloads were never expired. The sweep waits for readiness and then runs.
    func test_cleanupExpiredDownloads_beforeTheManagerIsReady_keepsEveryPlayedDate_andSweepsOnceReady() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let guid = "played-long-ago"
        try fixture.oldBytes.write(to: fixture.audio)
        try fixture.write([guid: fixture.audio.lastPathComponent], to: fixture.manifestURL)
        // A previous launch recorded the play, eight days ago, under the one-week policy.
        let earlier = DownloadManager(downloadsDirectory: fixture.directory, transport: FakeDownloadTransport())
        try await earlier.waitUntilReady()
        earlier.markPlayed(guid: guid, policy: .afterOneWeek)
        earlier.playedDates[guid] = Date().addingTimeInterval(-8 * 24 * 3600)
        earlier.savePlayedDates()
        await earlier.waitForSettledOperations()

        let dm = DownloadManager(downloadsDirectory: fixture.directory, transport: FakeDownloadTransport())
        XCTAssertFalse(dm.isReady, "precondition: launch repair has not found the downloads yet")
        XCTAssertNotNil(dm.playedDates[guid], "precondition: the retention clock was loaded synchronously")

        dm.cleanupExpiredDownloads(globalPolicy: .afterOneWeek, podcastPolicies: [:])

        XCTAssertNotNil(dm.playedDates[guid], "an unknown download is not a removed one: the retention clock stays")
        XCTAssertNotNil(dm.playedDatePolicies[guid])
        try await dm.waitUntilReady()
        await dm.waitForSettledOperations()
        XCTAssertFalse(dm.isDownloaded(guid), "the sweep ran once the manager knew the file, and the week-old play expired it")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.audio.path))
    }

    // MARK: - An episode played before launch repair (audit gap4-8)

    /// An episode finished on the Watch while the phone app was dead reaches the phone before launch repair has
    /// found its download. The cleanup policy applies once the manager is ready, instead of being skipped for good.
    func test_playedBeforeTheManagerIsReady_stillAppliesTheCleanupPolicyOnceReady() async throws {
        let rows: [(name: String, policy: DownloadCleanupPolicy, kept: Bool, playedDateRecorded: Bool)] = [
            ("delete once played", .oncePlayed, false, false),
            ("keep a week", .afterOneWeek, true, true),
            ("never delete", .never, true, false),
        ]
        let profileId = "test-profile-played-before-ready"
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        defer {
            for key in ["activeProfileId", "subscriptionUrls_\(profileId)", "lastSubscriptionSync_\(profileId)",
                        "pendingSubscriptionRemovals_\(profileId)"] {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        for row in rows {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            try fixture.oldBytes.write(to: fixture.audio)
            try fixture.write([fixture.guid: fixture.audio.lastPathComponent], to: fixture.manifestURL)
            let dm = DownloadManager(downloadsDirectory: fixture.directory, transport: FakeDownloadTransport())
            let container = try ModelContainer(for: Podcast.self, Episode.self,
                                               configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let pm = PodcastManager(modelContext: container.mainContext)
            pm.downloadManager = dm
            let podcast = Podcast(url: fixture.feed, title: "Show")
            var settings = PodcastSettings()
            settings.downloadCleanupPolicy = row.policy
            podcast.settings = settings
            container.mainContext.insert(podcast)
            container.mainContext.insert(Episode(guid: fixture.guid, title: "Watched", audioUrl: fixture.audioURL, podcast: podcast))
            pm.associateWithCurrentProfile(url: podcast.url)
            pm.loadSubscriptions()
            XCTAssertFalse(dm.isReady, "[\(row.name)] precondition: launch repair has not run")

            XCTAssertTrue(pm.markEpisodeAsPlayedByGuid(fixture.guid), "[\(row.name)] the Watch's mark_as_played")
            try await dm.waitUntilReady()
            await dm.waitForSettledOperations()

            XCTAssertEqual(dm.isDownloaded(fixture.guid), row.kept, "[\(row.name)]")
            XCTAssertEqual(dm.playedDates[fixture.guid] != nil, row.playedDateRecorded, "[\(row.name)]")
            await dm.waitForRecordWrites()
            UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(profileId)")
        }
    }

    // MARK: - A corrupt state file keeps its evidence (old STORE-11)

    func test_undecodableStateFiles_areKeptAsEvidence_beforeTheNextSaveReplacesThem() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dm-corrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let garbage = Data("{".utf8)
        try garbage.write(to: dir.appendingPathComponent("_played_dates.json"))
        try garbage.write(to: dir.appendingPathComponent("_pending.json"))

        let dm = DownloadManager(downloadsDirectory: dir, transport: FakeDownloadTransport())
        try await dm.waitUntilReady()
        await dm.waitForSettledOperations()
        let file = dir.appendingPathComponent("p.mp3")
        try Data(count: 1024).write(to: file)
        dm.downloadedFiles["p"] = file
        dm.markPlayed(guid: "p")                       // rewrites _played_dates.json from the empty map

        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        for prefix in [".download-corrupt-played-dates-", ".download-corrupt-pending-"] {
            let evidence = try XCTUnwrap(names.first { $0.hasPrefix(prefix) }, "no evidence copy: \(prefix)")
            XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(evidence)), garbage, prefix)
        }
    }

    /// Evidence copies can hold a private feed's tokenized URL: only the newest few per kind are kept.
    func test_evidenceCopies_areCappedToTheNewestThreePerKind() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dm-corrupt-cap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for age in 1...4 {
            let old = dir.appendingPathComponent(".download-corrupt-pending-old\(age).json")
            try Data("old\(age)".utf8).write(to: old)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: TimeInterval(-3600 * age))],
                                                  ofItemAtPath: old.path)
        }
        try Data("{".utf8).write(to: dir.appendingPathComponent("_pending.json"))

        let dm = DownloadManager(downloadsDirectory: dir, transport: FakeDownloadTransport())
        try await dm.waitUntilReady()
        await dm.waitForSettledOperations()

        let evidence = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix(".download-corrupt-pending-") })
        XCTAssertEqual(evidence.count, 3, "\(evidence)")
        XCTAssertTrue(evidence.contains(".download-corrupt-pending-old1.json"))
        XCTAssertTrue(evidence.contains(".download-corrupt-pending-old2.json"))
        XCTAssertEqual(evidence.filter { !$0.contains("-old") }.count, 1, "the new copy is kept")
    }
}
